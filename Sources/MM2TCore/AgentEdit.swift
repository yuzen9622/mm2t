import CryptoKit
import Foundation

package enum TranscriptRevision {
    package enum Conflict: Error { case stale }

    /// Each field is framed by its UTF-8 byte count. Match transcriptVersion in the MCP server.
    package static func of(_ lines: [Utterance]) -> String {
        var hash = SHA256()
        for line in lines {
            for value in [line.id.rawValue, line.text] {
                hash.update(data: Data("\(value.utf8.count):".utf8))
                hash.update(data: Data(value.utf8))
            }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

package struct AgentEdit: Codable, Hashable, Sendable {
    let changes: [MeetingTextChange]
    let original: String?
    package let conflicts: [UtteranceID]
    package var ids: [UtteranceID] {
        changes.filter { $0.field.area == "utterance" }.compactMap { $0.field.sources.first }
    }
}

extension MeetingLibrary {
    /// Keep the receipt with the action list so an interrupted import cannot add the same task twice.
    package func mergeMeetingTasks(_ tasks: [(UUID, String)], into id: MeetingID) throws {
        var record = try meeting(id)
        if case .pending = record.status { throw TranscriptEditError.meetingIsProcessing }
        var seen = record.importedTaskIDs ?? []
        let summary = record.outputs.summary
        var items = summary?.actionItems ?? []
        for (key, text) in tasks where seen.insert(key).inserted {
            if !items.contains(where: { $0.text == text }) {
                items.append(Summary.ActionItem(text: text, owner: nil, sources: [], due: nil))
            }
        }
        guard seen != record.importedTaskIDs else { return }
        record.importedTaskIDs = seen
        record.outputs.summary = Summary(headline: summary?.headline, title: summary?.title, terms: summary?.terms,
            formattedMarkdown: summary?.formattedMarkdown, decisions: summary?.decisions ?? [],
            discussionPoints: summary?.discussionPoints ?? [], actionItems: items)
        try save(record)
    }

    /// Runs entirely on the library actor. A redelivered command returns the first committed result.
    package func correctFromAgent(_ id: MeetingID, commandID: String, undo: String?,
                                  utterance: UtteranceID?, from: String?, to: String?, expectedVersion: String? = nil) throws -> AgentEdit? {
        var current = try meeting(id)
        if let prior = current.agentEdits?[commandID] { return prior }
        if case .pending = current.status { throw TranscriptEditError.meetingIsProcessing }
        if let expectedVersion {
            let lines = utterance.map { id in current.utterances.filter { $0.id == id } } ?? current.utterances
            guard !lines.isEmpty, TranscriptRevision.of(lines) == expectedVersion else {
                throw TranscriptRevision.Conflict.stale
            }
        }
        let changes: [MeetingTextChange]
        var conflicts: [UtteranceID] = []
        if let undo {
            guard let original = current.agentEdits?[undo], original.original == nil,
                  current.agentEdits?.values.contains(where: { $0.original == undo }) != true else { return nil }
            conflicts = current.conflicts(original.changes).sorted { $0.rawValue < $1.rawValue }
            changes = current.undo(original.changes)
        } else {
            guard let from, !from.isEmpty, let to, from != to else { return nil }
            if let utterance {
                guard let line = current.utterances.first(where: { $0.id == utterance }), line.text.contains(from) else { return nil }
                guard current.resolve(line.speaker) != .sharedAudio else { throw TranscriptEditError.readOnlySharedAudio }
                let new = line.text.replacingOccurrences(of: from, with: to)
                let references = current.correctReferences(to: utterance, from: line.text, to: new)
                changes = references + current.transformText { field, text in
                    field.area == "utterance" && field.sources == [utterance] ? new : text
                }
            } else {
                let correction = VocabularyCorrection(incorrect: from, correct: to)
                changes = current.transformText { _, text in TermReplacement.apply([correction], to: text) }
            }
            guard !changes.isEmpty else { return nil }
        }
        let result = AgentEdit(changes: changes, original: undo, conflicts: conflicts)
        if current.agentEdits == nil { current.agentEdits = [:] }
        current.agentEdits?[commandID] = result
        try save(current)
        return result
    }
}
