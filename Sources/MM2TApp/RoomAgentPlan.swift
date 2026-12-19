import Foundation
import MM2TCore
import MM2TProviders

/// Validate the entire turn before emitting any writes. The model never supplies the receipt.
struct RoomAgentPlan {
    private struct Payload: Decodable {
        let more: Bool?
        let ops: [CollabOp]?
        let comment: String?
        let answer: String?
    }

    let ops: [CollabOp]
    let more: Bool
    let deferredLinks: Bool
    let comment: String?
    let answer: String?
    private let titles: [String]
    private let changes: [String]
    private let english: Bool

    init(_ response: String, components: [CollabComponent], question: String?, captions: String = "", continuing: Bool = false) throws {
        let invalid = CollabModelWork.Failure.invalidOutput
        var json = response.trimmingCharacters(in: .whitespacesAndNewlines)
        if json.hasPrefix("```"), json.hasSuffix("```"), let newline = json.firstIndex(of: "\n") {
            json = String(json[json.index(after: newline)...].dropLast(3))
        }
        let data = Data(json.utf8)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys).isSubset(of: ["ops", "answer", "comment", "more"]) else { throw invalid }
        let payload = try JSONDecoder().decode(Payload.self, from: data)
        let observing = question == nil
        let request = question?.lowercased() ?? ""
        english = !request.isEmpty && request.allSatisfy { $0.isASCII }
        answer = payload.answer?.trimmingCharacters(in: .whitespacesAndNewlines)
        comment = payload.comment?.trimmingCharacters(in: .whitespacesAndNewlines)
        var proposed = payload.ops ?? []
        guard proposed.count <= 200, (comment?.utf16.count ?? 0) <= 4000, comment != "",
              (answer?.utf16.count ?? 0) <= 16000, answer != "",
              answer == nil || (!observing && proposed.isEmpty && comment == nil),
              observing || continuing || answer != nil || !proposed.isEmpty || comment != nil else { throw invalid }
        if !observing && (comment != nil || !proposed.isEmpty) {
            guard request.firstMatch(of: /不要|先別|別去|不用改|有白板嗎|有沒有白板|只問|只看|只擬|do not|don't|don’t/) == nil else { throw invalid }
            if comment != nil && request.firstMatch(of: /留言|評論|註解|批註|comment|post a note/) == nil { throw invalid }
        }
        // A model may try to guess the links before it sees the persisted cards.
        // Defer them to a fresh decision based on the actual board and its order.
        let needsLinks = !continuing && (question ?? captions).lowercased().firstMatch(of: /連到|連起|連在|連接|連線|相連|連回|接到|箭頭|串起|→|connect|link|arrow/) != nil &&
            proposed.contains { op in
                guard case .upsertItem(let id, .nodes, let fields) = op, case .string(let key) = fields["id"] else { return false }
                return components.first { $0.id == id }?.itemsByWireID[.nodes]?[Data(key.utf8)] == nil
            }
        if needsLinks {
            proposed.removeAll { if case .upsertItem(_, .edges, _) = $0 { true } else { false } }
        }
        deferredLinks = needsLinks
        more = needsLinks || payload.more == true
        guard !more || answer == nil else { throw invalid }
        let deletion = request.firstMatch(of: /移除|刪掉|刪除|拿掉|remove|delete|erase/) != nil
        var routes: [String: CollabGeneration] = [:]
        var order: [String] = []
        var approved: [CollabOp] = []
        var boardExists = components.contains { $0.kind == .whiteboard }
        for op in proposed {
            let current = components.first { $0.id == op.id }
            if current?.kind == .experimental || current?.building == true { throw invalid }
            if observing && current?.kind == .poll { throw invalid }
            switch op {
            case .create(_, let kind, _, _):
                guard current == nil, kind != .experimental, !observing || kind == .whiteboard else { throw invalid }
                if kind == .whiteboard {
                    guard !boardExists else { throw invalid }
                    boardExists = true
                }
            case .pin:
                guard !observing, request.firstMatch(of: /釘|貼到|放到|放上|pin/) != nil else { throw invalid }
            case .remove, .done: throw invalid
            case .removeItem(_, let collection, let key):
                guard deletion, current?.itemsByWireID[collection]?[Data(key.utf8)] != nil else { throw invalid }
            case .removeElement:
                guard deletion else { throw invalid }
            case .replaceText, .setElement:
                guard !observing else { throw invalid }
            case .set(_, let field, let value):
                if current?.fields[field.rawValue] == value { continue }
            case .upsertItem(_, let collection, let patch):
                if case .string(let key) = patch["id"], let old = current?.itemsByWireID[collection]?[Data(key.utf8)],
                   patch.allSatisfy({ old[$0.key] == $0.value }) { continue }
            case .appendText: break
            }
            if routes[op.id] == nil {
                order.append(op.id)
                routes[op.id] = CollabGeneration(components: components, newID: UUID().uuidString.lowercased(), source: .command)
            }
            guard let accepted = try routes[op.id]?.accept(op) else { throw invalid }
            approved.append(accepted)
        }
        for key in order {
            guard let done = try routes[key]?.accept(.done(id: key)) else { throw invalid }
            approved.append(done)
        }
        guard approved.count <= 200 else { throw invalid }
        ops = approved
        changes = approved.compactMap { op -> String? in
            switch op {
            case .upsertItem(let id, .edges, let fields):
                let board = components.first { $0.id == id }
                guard case .string(let key) = fields["id"] else { return nil }
                let old = board?.itemsByWireID[.edges]?[Data(key.utf8)]
                func name(_ field: String) -> String? {
                    guard case .string(let node) = fields[field] ?? old?[field] else { return nil }
                    if case .string(let label) = board?.itemsByWireID[.nodes]?[Data(node.utf8)]?["label"] { return label }
                    return node
                }
                if let from = name("from"), let to = name("to") { return from + " → " + to }
            case .upsertItem(_, _, let fields):
                for field in ["label", "name", "task", "owner", "due", "start", "end", "status"] {
                    if case .string(let value) = fields[field] { return value }
                }
                if case .number(let budget) = fields["budget"] { return budget.formatted() }
            case .setElement(_, _, _, let text, _, _): return text
            case .set(_, .question, .string(let value)): return value
            default: break
            }
            return nil
        }.prefix(4).map { String($0.prefix(80)) }
        titles = order.compactMap { routes[$0]?.title }.map { String($0.prefix(80)) }
    }

    private static func elements(_ board: CollabComponent) -> [String: [String: CollabJSON]] {
        guard case .object(let elements) = board.fields["elements"] else { return [:] }
        return elements.compactMapValues { encoded in
            guard case .string(let raw) = encoded else { return nil }
            return try? JSONDecoder().decode([String: CollabJSON].self, from: Data(raw.utf8))
        }
    }

    /// Check the server snapshot, including both endpoints, before advancing.
    func matches(_ components: [CollabComponent]) -> Bool {
        for op in ops {
            guard let component = components.first(where: { $0.id == op.id }), !component.building else { return false }
            switch op {
            case .upsertItem(_, let collection, let patch):
                guard case .string(let key) = patch["id"],
                      let item = component.itemsByWireID[collection]?[Data(key.utf8)],
                      patch.allSatisfy({ item[$0.key] == $0.value }) else { return false }
                if collection == .edges {
                    for endpoint in ["from", "to"] {
                        guard case .string(let node) = item[endpoint],
                              component.itemsByWireID[.nodes]?[Data(node.utf8)] != nil else { return false }
                    }
                }
            case .removeItem(_, let collection, let key):
                if component.itemsByWireID[collection]?[Data(key.utf8)] != nil { return false }
            case .pin(_, let module):
                guard Self.elements(component).values.contains(where: {
                    $0["type"] == .string("embeddable") && $0["isDeleted"] != .bool(true) && $0["link"] == .string("mm2t://component/" + module)
                }) else { return false }
            case .removeElement(_, let id):
                guard Self.elements(component)[id]?["isDeleted"] == .bool(true) else { return false }
            case .setElement(_, let id, let shape, let text, let stroke, let background):
                let elements = Self.elements(component)
                guard let item = elements[id], item["isDeleted"] != .bool(true) else { return false }
                if let shape, item["type"] != .string(shape.rawValue) { return false }
                if let stroke, item["strokeColor"] != .string(stroke) { return false }
                if let background, item["backgroundColor"] != .string(background) { return false }
                if let text, item["text"] != .string(text), !elements.values.contains(where: {
                    $0["containerId"] == .string(id) && $0["text"] == .string(text) && $0["isDeleted"] != .bool(true)
                }) { return false }
            case .set(_, let field, let value):
                if component.fields[field.rawValue] != value { return false }
            default: break
            }
        }
        return true
    }

    func receipt(comment: String?) -> String {
        var parts: [String] = []
        if !titles.isEmpty {
            parts.append((english ? "Updated " : "已更新 ") + titles.joined(separator: english ? ", " : "、"))
        }
        if !changes.isEmpty { parts.append(changes.joined(separator: english ? ", " : "、")) }
        if let comment { parts.append((english ? "Comment posted — " : "已留言「") + comment + (english ? "" : "」")) }
        return parts.joined(separator: "\n")
    }
}
