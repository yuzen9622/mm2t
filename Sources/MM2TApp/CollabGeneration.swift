import Foundation
import MM2TCore
import MM2TProviders
import OSLog

struct CollabGeneration: Sendable {
    private enum Mode: Sendable { case command(newID: String, source: CollabSource), update }
    private let mode: Mode
    private let components: [CollabComponent]
    private var kind: CollabComponentKind?
    private var modelID: String?
    private var items: [CollabOp.Collection: [Data: [String: CollabJSON]]] = [:]
    private var changed = false
    private(set) var removed = false
    private(set) var target: String?
    private(set) var title: String?
    private(set) var created = false
    private(set) var finished = false
    private(set) var rejected = 0
    var needsCleanup: Bool { changed }

    init(components: [CollabComponent], newID: String, source: CollabSource, retrying: CollabComponent? = nil) {
        self.components = components
        mode = .command(newID: newID, source: source)
        if let retrying { select(retrying) }
    }

    init(updating component: CollabComponent) {
        mode = .update
        components = []
        select(component)
    }

    mutating func accept(_ op: CollabOp) throws -> CollabOp? {
        if finished { rejected += 1; return nil }
        let wireOp: CollabOp
        if case .create(_, let kind, let title, _) = op, case .command(let newID, let source) = mode {
            wireOp = .create(id: newID, kind: kind, title: title, source: source)
        } else {
            wireOp = op.targeting(target ?? op.id)
        }
        if case .appendText = op { return route(op) }
        guard try CollabOpSender.fits(wireOp) else {
            rejected += 1
            return nil
        }
        return route(op)
    }

    private mutating func route(_ op: CollabOp) -> CollabOp? {
        if case .create(let id, let kind, let title, _) = op {
            guard target == nil, case .command(let newID, let source) = mode, !title.isEmpty else { rejected += 1; return nil }
            if kind == .whiteboard, let board = components.first(where: { $0.kind == .whiteboard }) {
                guard source == .command else { rejected += 1; return nil }
                select(board)
                modelID = id
                return nil
            }
            modelID = id
            target = newID
            self.kind = kind
            self.title = title
            changed = true
            created = true
            return .create(id: newID, kind: kind, title: title, source: source)
        }
        if target == nil, case .command(_, .command) = mode, let existing = components.first(where: { $0.id == op.id }),
           allowed(op, for: existing.kind) {
            var candidate = self
            candidate.select(existing)
            let approved = candidate.route(op)
            guard candidate.rejected == rejected else { rejected += 1; return nil }
            self = candidate
            return approved
        }
        guard let target, let kind, op.id == modelID, allowed(op, for: kind) else { rejected += 1; return nil }
        switch op {
        case .done:
            finished = true
            return changed && !removed ? op.targeting(target) : nil
        case .upsertItem(_, let collection, let fields):
            guard case .string(let itemID) = fields["id"] else { rejected += 1; return nil }
            let key = Data(itemID.utf8)
            let merged = (items[collection]?[key] ?? [:]).merging(fields) { _, patch in patch }
            guard collection.validates(merged) else { rejected += 1; return nil }
            items[collection, default: [:]][key] = merged
        case .removeItem(_, let collection, let itemID):
            items[collection]?.removeValue(forKey: Data(itemID.utf8))
        case .remove:
            removed = true
        case .set(_, .title, .string(let title)):
            self.title = title
        default: break
        }
        changed = true
        return op.targeting(target)
    }

    private mutating func select(_ component: CollabComponent) {
        modelID = component.id
        target = component.id
        kind = component.kind
        title = component.title
        items = component.itemsByWireID
    }

    private func allowed(_ op: CollabOp, for kind: CollabComponentKind) -> Bool {
        if removed { if case .done = op { return true }; return false }
        switch op {
        case .create: return false
        case .remove:
            if case .command(let newID, .command) = mode { return target != newID }
            return false
        case .done: return true
        case .set(_, let field, _): return field == .title || kind == .poll
        case .upsertItem(_, let collection, _), .removeItem(_, let collection, _):
            switch (kind, collection) {
            case (.whiteboard, .nodes), (.whiteboard, .edges), (.poll, .options), (.gantt, .tasks), (.actions, .rows): return true
            default: return false
            }
        case .pin(_, let module):
            guard case .command(_, .command) = mode, kind == .whiteboard else { return false }
            return components.contains { $0.id == module && !$0.building && [.actions,.poll,.gantt,.document].contains($0.kind) }
        case .setElement, .removeElement:
            if case .command(_, .command) = mode { return kind == .whiteboard && !created }
            return false
        case .appendText(_, let field, _):
            if case .update = mode { return false }
            return Self.allows(field, for: kind)
        case .replaceText(_, let field, _): return Self.allows(field, for: kind)
        }
    }

    private static func allows(_ field: CollabOp.TextField, for kind: CollabComponentKind) -> Bool {
        (kind == .document && field == .markdown) || (kind == .experimental && field == .html)
    }
}

actor CollabModelWork {
    enum Failure: Error { case modelNotConfigured, invalidOutput }

    private struct SuggestionResponse: Decodable {
        let suggestion: CollabSuggestion?
        private enum Key: String, CodingKey { case suggest }
        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: Key.self)
            suggestion = try c.decode(Bool.self, forKey: .suggest) ? CollabSuggestion(from: decoder) : nil
        }
    }

    private static let logger = Logger(subsystem: "dev.mm2t.app", category: "Collaboration")
    private let makeLLM: @Sendable () throws -> LLMBuild
    private(set) var generation: CollabGeneration?

    init(makeLLM: @escaping @Sendable () throws -> LLMBuild) {
        self.makeLLM = makeLLM
    }

    static func promptFields(_ component: CollabComponent) -> [String: CollabJSON] {
        var fields = component.fields.filter { !["votes", "elements", "aiCursor", "createdAt", "updatedAt", "rev", "building"].contains($0.key) }
        for (collection, items) in component.itemsByWireID {
            fields[collection.rawValue] = .array(items.sorted { $0.key.lexicographicallyPrecedes($1.key) }.map { .object($0.value) })
        }
        if component.kind == .whiteboard { fields["drawn"] = .array(drawnElements(component.fields["elements"])) }
        return fields
    }

    private static func drawnElements(_ field: CollabJSON?) -> [CollabJSON] {
        guard case .object(let encoded) = field else { return [] }
        let decoder = JSONDecoder()
        let elements = encoded.compactMapValues { value -> [String: CollabJSON]? in
            guard case .string(let json) = value, let element = try? decoder.decode([String: CollabJSON].self, from: Data(json.utf8)),
                  case .string = element["type"], element["isDeleted"] != .bool(true) else { return nil }
            return element
        }
        var labels: [String: (id: String, text: CollabJSON)] = [:]
        for id in elements.keys.sorted() {
            guard let element = elements[id], element["type"] == .string("text"),
                  case .string(let container) = element["containerId"],
                  case .array(let bindings) = elements[container]?["boundElements"],
                  bindings.contains(where: { binding in
                      guard case .object(let ref) = binding else { return false }
                      return ref["id"] == .string(id) && ref["type"] == .string("text")
                  }), let text = element["originalText"] ?? element["text"] else { continue }
            labels[container] = (id, text)
        }
        let folded = Set(labels.values.map(\.id))
        return elements.keys.sorted().compactMap { id in
            guard !folded.contains(id), let element = elements[id], case .string(let type) = element["type"] else { return nil }
            var summary: [String: CollabJSON] = ["id": .string(id), "type": .string(type)]
            for (key, source) in [("x", "x"), ("y", "y"), ("w", "width"), ("h", "height")] {
                guard case .number(let number) = element[source] else { return nil }
                summary[key] = .number(number.rounded())
            }
            if let label = labels[id] {
                summary["text"] = label.text
                summary["inside"] = .string(id)
            } else if type == "text" { summary["text"] = element["originalText"] ?? element["text"] }
            return .object(summary)
        }
    }

    private func provider() async throws -> any LLMProvider {
        try Task.checkCancellation()
        guard case .ready(let provider) = try makeLLM() else { throw Failure.modelNotConfigured }
        return await provider.forGeneration()
    }

    func suggestion(input: @Sendable () -> [String: CollabJSON]) async throws -> CollabSuggestion? {
        let provider = try await provider()
        let payload = try CollabPrompts.input(input())
        try Task.checkCancellation()
        var answer = ""
        for try await fragment in provider.streamText(system: CollabPrompts.suggestion, input: payload) {
            try Task.checkCancellation()
            answer += fragment
        }
        return try JSONDecoder().decode(SuggestionResponse.self, from: Data(answer.utf8)).suggestion
    }

    func stream(system: String, route makeRoute: @Sendable () -> CollabGeneration,
                input: @Sendable () -> [String: CollabJSON], sender: CollabOpSender,
                onTitle: @MainActor @Sendable (String?) -> Void) async throws -> CollabGeneration {
        var route = makeRoute()
        var parser = CollabOpStreamParser()
        var oversized = 0
        var rejectedBeforeDone = 0
        defer {
            generation = route
            let discarded = parser.rejectedLines + route.rejected + oversized
            if discarded > 0 { Self.logger.notice("Discarded collaboration op lines: \(discarded, privacy: .public)") }
        }
        let provider = try await provider()
        let payload = try CollabPrompts.input(input())
        try Task.checkCancellation()
        var previousTitle: String?
        var fragments = provider.streamText(system: system, input: payload).makeAsyncIterator()
        while true {
            try Task.checkCancellation()
            let fragment = try await fragments.next()
            let ops = fragment.map { parser.feedWithRejections($0) } ?? (parser.finishWithRejections().map { [$0] } ?? [])
            for parsed in ops {
                try Task.checkCancellation()
                let op = parsed.op
                let wasFinished = route.finished
                let beforeAppend: CollabGeneration? = if case .appendText = op, !wasFinished { route } else { nil }
                if let approved = try route.accept(op), try await !sender.append(approved) {
                    if let beforeAppend { route = beforeAppend }
                    oversized += 1
                }
                if !wasFinished, route.finished {
                    rejectedBeforeDone = parsed.precedingRejectedLines + route.rejected + oversized
                }
                if route.title != previousTitle {
                    previousTitle = route.title
                    await onTitle(route.title)
                }
            }
            if fragment == nil { break }
        }
        guard route.finished, route.needsCleanup || rejectedBeforeDone == 0 else {
            throw Failure.invalidOutput
        }
        try Task.checkCancellation()
        try await sender.finish()
        try Task.checkCancellation()
        return route
    }
}
