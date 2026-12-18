import Foundation
import MM2TCore
import MM2TProviders

/// Validate the entire turn before emitting any writes. The model never supplies the receipt.
struct RoomAgentPlan {
    private struct Payload: Decodable {
        let ops: [CollabOp]?
        let comment: String?
        let answer: String?
    }

    let ops: [CollabOp]
    let comment: String?
    let answer: String?
    private let titles: [String]
    private let changes: [String]
    private let english: Bool

    init(_ response: String, components: [CollabComponent], question: String?) throws {
        let invalid = CollabModelWork.Failure.invalidOutput
        var json = response.trimmingCharacters(in: .whitespacesAndNewlines)
        if json.hasPrefix("```"), json.hasSuffix("```"), let newline = json.firstIndex(of: "\n") {
            json = String(json[json.index(after: newline)...].dropLast(3))
        }
        let data = Data(json.utf8)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys).isSubset(of: ["ops", "answer", "comment"]) else { throw invalid }
        let payload = try JSONDecoder().decode(Payload.self, from: data)
        let observing = question == nil
        let request = question?.lowercased() ?? ""
        english = !request.isEmpty && request.allSatisfy { $0.isASCII }
        answer = payload.answer?.trimmingCharacters(in: .whitespacesAndNewlines)
        comment = payload.comment?.trimmingCharacters(in: .whitespacesAndNewlines)
        let proposed = payload.ops ?? []
        guard proposed.count <= 200, (comment?.utf16.count ?? 0) <= 4000, comment != "",
              (answer?.utf16.count ?? 0) <= 16000, answer != "",
              answer == nil || (!observing && proposed.isEmpty && comment == nil),
              observing || answer != nil || !proposed.isEmpty || comment != nil else { throw invalid }
        if !observing && (comment != nil || !proposed.isEmpty) {
            guard request.firstMatch(of: /不要|先別|別去|不用改|不要改|do not|don't|don’t/) == nil else { throw invalid }
            if comment != nil && request.firstMatch(of: /留言|評論|註解|批註|comment|post a note/) == nil { throw invalid }
        }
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
