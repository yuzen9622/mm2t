import Foundation
import MM2TCore

@MainActor enum MbotLocalRead {
    static func deadline(_ value: ActionDeadline) -> String {
        if value.hasTime { return ISO8601DateFormatter().string(from: value.date) }
        let day = value.dateComponents
        return String(format: "%04d-%02d-%02d", day.year ?? 0, day.month ?? 0, day.day ?? 0)
    }

    static func run(_ command: MacCommand, library: MeetingLibrary, capture: CaptureController,
                    folders: MeetingFolders, todos: TodoStatus, names: [PersonID: String]) async throws -> MacResult {
        let args = command.args
        let active = capture.state.isCapturing ? capture.recordingID : nil
        func permitted(_ id: MeetingID) -> Bool {
            guard let grant = args.folderIds else { return true }
            guard let folder = folders.folder(of: id) else { return false }
            return grant.contains { $0.lowercased() == folder.uuidString.lowercased() }
        }
        if command.kind == "meetings_search" {
            let query = args.query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let from = args.from.flatMap(MbotAttendances.date) ?? .distantPast
            let to = args.to.flatMap(MbotAttendances.date) ?? .distantFuture
            func matches(_ text: String) -> Bool { query.isEmpty || text.localizedStandardContains(query) }
            var results: [MacValue] = []
            if args.actionsOnly == true {
                let snapshot = todos.snapshot
                for meeting in try await library.list() where permitted(meeting.id) {
                    guard let items = meeting.outputs.summary?.actionItems, !items.isEmpty else { continue }
                    let renderer = MeetingRenderer(meeting: meeting, names: names)
                    for (index, item) in items.enumerated() where matches(item.text) {
                        let fingerprint = AssistantTaskRef.fingerprint(item)
                        let mark = AssistantTaskRef.markKey(in: meeting, at: index, fingerprint: fingerprint)
                        let done = snapshot.done.contains(TodoStatus.id(meeting: meeting.id, index: index))
                        guard !snapshot.deleted.contains(mark), !done || args.includeDone == true else { continue }
                        var row: MacResult = ["meetingId": .string(meeting.id.description.lowercased()),
                            "index": .int(index), "meeting": .string(meeting.metadata.title),
                            "date": .string(meeting.metadata.startedAt.ISO8601Format()), "text": .string(item.text),
                            "done": .bool(done), "fingerprint": .string(fingerprint)]
                        if let folder = folders.folder(of: meeting.id) { row["folderId"] = .string(folder.uuidString.lowercased()) }
                        if let due = item.due { row["due"] = .string(deadline(due)) }
                        if let owner = item.owner, meeting.resolve(owner) != .sharedAudio {
                            row["owner"] = .string(renderer.displayName(meeting.resolve(owner)))
                        }
                        results.append(.object(row))
                        if results.count >= 500 { return ["items": .list(results), "truncated": .bool(true)] }
                    }
                }
                return ["items": .list(results)]
            }
            if let active, permitted(active) {
                let started = Date().addingTimeInterval(-capture.meters.elapsed)
                let title = capture.state.target?.name ?? ""
                let lines = capture.transcript.lines.filter { matches($0.text) }
                if started >= from && started <= to && (matches(title) || !lines.isEmpty) {
                    results.append(.object(["meetingId": .string(active.description.lowercased()), "title": .string(title),
                        "startedAt": .string(started.ISO8601Format()), "matchingLines": .list(lines.prefix(3).map {
                            .object(["seconds": .seconds($0.start), "text": .string($0.text)])
                        })]))
                }
            }
            for meeting in try await library.list() {
                guard permitted(meeting.id), meeting.metadata.startedAt >= from, meeting.metadata.startedAt <= to else { continue }
                let summary = meeting.outputs.summary
                let lines = meeting.utterances.filter { matches($0.text) }
                guard !lines.isEmpty || matches(meeting.metadata.title) || matches(summary?.headline ?? "") ||
                    summary?.decisions.contains(where: { matches($0.text) }) == true ||
                    summary?.actionItems.contains(where: { matches($0.text) }) == true else { continue }
                var row: MacResult = ["meetingId": .string(meeting.id.description.lowercased()), "title": .string(meeting.metadata.title),
                                      "startedAt": .string(meeting.metadata.startedAt.ISO8601Format()),
                                      "matchingLines": .list(lines.prefix(3).map {
                                          .object(["seconds": .seconds($0.range.start), "text": .string($0.text)])
                                      })]
                if let folder = folders.folder(of: meeting.id) { row["folderId"] = .string(folder.uuidString.lowercased()) }
                if let summary {
                    row["matchingDecisions"] = .list(summary.decisions.filter { matches($0.text) }.prefix(3).map { .string($0.text) })
                }
                if let headline = summary?.headline { row["headline"] = .string(headline) }
                results.append(.object(row))
                if results.count >= (args.limit ?? 20) { break }
            }
            return ["results": .list(results)]
        }
        guard let raw = args.meetingId, let uuid = UUID(uuidString: raw) else { throw MacRefusal("invalid_request") }
        let id = MeetingID(uuid)
        guard permitted(id) else { throw MacRefusal("not_found") }
        let lower = args.fromSeconds ?? 0, upper = args.toSeconds ?? .infinity
        let limit = args.limit ?? 300
        var lines: [MacValue] = []
        var version: String?
        let through: Double
        if active == id {
            // Exclude uncommitted microphone words and partial caption hypotheses.
            let committed = capture.transcript.lines
            through = committed.map(\.end).max() ?? 0
            for line in committed where line.start >= lower && line.start <= upper && lines.count < limit {
                let speaker: String = switch line.speaker {
                case .me: "me"
                case .person(let name), .unnamed(let name): name
                }
                lines.append(.object(["id": .string("live-\(line.id)"), "speaker": .string(speaker),
                                      "seconds": .seconds(line.start), "text": .string(line.text)]))
            }
        } else {
            let meeting = try await library.meeting(id)
            guard permitted(id) else { throw MacRefusal("not_found") }
            if args.metadataOnly == true {
                guard let folder = folders.folder(of: id) else { throw MacRefusal("not_found") }
                return ["meetingId": .string(raw), "folderId": .string(folder.uuidString.lowercased())]
            }
            if args.decisionsOnly == true {
                let summary = meeting.outputs.summary
                let source = Dictionary(meeting.utterances.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                func points(_ entries: [SourcedText]) -> MacValue {
                    .list(entries.prefix(200).map { entry in
                        .object(["text": .string(entry.text), "sources": .list(entry.sources.prefix(50).compactMap { key in
                            guard let line = source[key] else { return nil }
                            return .object(["id": .string(key.rawValue), "text": .string(line.text),
                                            "seconds": .seconds(line.range.start)])
                        })])
                    })
                }
                var result: MacResult = ["meetingId": .string(raw), "title": .string(meeting.metadata.title),
                                         "startedAt": .string(meeting.metadata.startedAt.ISO8601Format()),
                                         "decisions": points(summary?.decisions ?? []),
                                         "discussionPoints": points(summary?.discussionPoints ?? []),
                                         "actionItems": points(summary?.actionItems.map { SourcedText(text: $0.text, sources: $0.sources) } ?? [])]
                if let folder = folders.folder(of: id) { result["folderId"] = .string(folder.uuidString.lowercased()) }
                if let headline = summary?.headline { result["headline"] = .string(headline) }
                return result
            }
            version = TranscriptRevision.of(meeting.utterances)
            through = meeting.utterances.map(\.range.end).max() ?? 0
            let renderer = MeetingRenderer(meeting: meeting, names: names)
            for line in meeting.utterances where line.range.start >= lower && line.range.start <= upper && lines.count < limit {
                let speaker = meeting.resolve(line.speaker)
                lines.append(.object(["id": .string(line.id.rawValue), "speaker": .string(renderer.displayName(speaker)), "speakerId": .string(speaker.rawValue),
                                      "seconds": .seconds(line.range.start), "text": .string(line.text)]))
            }
        }
        var result: MacResult = ["meetingId": .string(raw), "recording": .bool(active == id), "throughSeconds": .seconds(through), "lines": .list(lines)]
        if let version { result["version"] = .string(version) }
        return result
    }
}
