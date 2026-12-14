import Foundation
@testable import MM2TApp
@testable import MM2TCore
import Testing

@MainActor @Suite struct MbotRelayTests {
    @Test func readsTheFullEventTimestampIncludingItsTimeZone() throws {
        let data = Data(#"{"seq":7,"kind":"chat","sender":"A","text":"Mbot","at":"2026-12-14T09:42:57.942Z"}"#.utf8)
        let entry = try JSONDecoder().decode(MbotAttendances.Entry.self, from: data)
        let date = try #require(entry.date)
        #expect(abs(date.timeIntervalSince1970 - 1797241377.942) < 0.001)
    }

    private struct Sent: Sendable { let path: [String]; let body: Data }
    private struct Report {
        let path: [String]
        let body: [String: Any]
    }
    private func reports(_ backend: Backend) async -> [Report] {
        await backend.sent.map { Report(path: $0.path, body: (try? JSONSerialization.jsonObject(with: $0.body)) as? [String: Any] ?? [:]) }
    }

    private actor Backend: MbotHTTP {
        private(set) var sent: [Sent] = []
        private var pending: [String]
        var lastMeeting = ""
        func setMeeting(_ id: String) { lastMeeting = id }

        private var failReports: Int
        private var redeliver: [String] = []

        init(commands: [String], failReports: Int = 0) { pending = commands; self.failReports = failReports }

        func mbotRequest(_ method: String, path: [String], query: [URLQueryItem], body: Data?, owner: String) async throws -> (Data, Int) {
            if path.contains("audio"), let last = path.last, let byte = UInt8(last) { return (Data([byte]), 200) }
            if method == "GET" {
                let page = "{\"commands\":[\((pending + redeliver).joined(separator: ","))]}"
                pending = []
                redeliver = []
                return (Data(page.utf8), 200)
            }
            if failReports > 0 {
                // The report is lost, and the backend hands the command out again later.
                failReports -= 1
                if let id = path.last { redeliver.append("{\"commandId\":\"\(id)\",\"kind\":\"action_item_create\",\"args\":{\"meetingId\":\"\(lastMeeting)\",\"text\":\"寄報價單\",\"folderIds\":null}}") }
                throw URLError(.timedOut)
            }
            sent.append(Sent(path: path, body: body ?? Data()))
            return (Data("{}".utf8), 200)
        }
    }

    private final class Calls {
        var renamed: [(MeetingID, SpeakerID, String)] = []
        var corrected: [(UtteranceID?, String, String)] = []
        var started = 0
        var added: [(String, String?, ActionDeadline?)] = []
    }

    private func handlers(_ calls: Calls, folder: UUID?) -> MacCommandHandlers {
        MacCommandHandlers(
            recordingStart: { _ in calls.started += 1; return ["recording": .bool(true)] },
            recordingStop: { ["recording": .bool(false)] },
            recordingStatus: { ["recording": .bool(false)] },
            speakerRename: { meeting, speaker, name in calls.renamed.append((meeting, speaker, name)); return ["name": .string(name)] },
            speakerLearnVoice: { _, _, _ in throw SpeakerEditError.unnamed(SpeakerID("S1")) },
            vocabularyAdd: { term in ["term": .string(term)] },
            transcriptCorrect: { _, utterance, from, to in calls.corrected.append((utterance, from, to)); return ["changedUtterances": .int(5)] },
            actionItemCreate: { _, text, owner, due in calls.added.append((text, owner, due)); return ["text": .string(text)] },
            folder: { _ in folder })
    }

    private func command(_ id: String, _ kind: String, _ args: String) -> String {
        "{\"commandId\":\"\(id)\",\"kind\":\"\(kind)\",\"args\":\(args)}"
    }

    @Test func importsPartsInOrderAndCleansUpOnlyTheStagingFile() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        var actions = handlers(Calls(), folder: nil)
        actions.importRoot = root
        actions.recordingImport = { file, meeting in
            #expect(file.lastPathComponent == "訪談.wav")
            let contents = try Data(contentsOf: file)
            #expect(contents == Data([0, 1]))
            #expect(meeting.rawValue == id)
            return ["jobId": .string(id.uuidString)]
        }
        let relay = MbotRelay(http: Backend(commands: []), owner: { "alice" }, handlers: actions)
        func run(_ name: String) async throws -> (String, MacResult) {
            let raw = command(id.uuidString, "recording_import", "{\"filename\":\"\(name)\",\"parts\":2}")
            return await relay.run(try JSONDecoder().decode(MacCommand.self, from: Data(raw.utf8)))
        }
        let invalid = try await run("../secret.wav")
        #expect(invalid.0 == "failed")
        let result = try await run("訪談.wav")
        #expect(result.1["jobId"] == .string(id.uuidString))
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        let pending = MbotRelay.importProgress(MeetingID(id), job: .needsSetup([]), status: .pending(next: .transcribe))
        #expect(pending["state"] == .string("needs_setup"))
        #expect(pending["url"] == nil)
        let done = MbotRelay.importProgress(MeetingID(id), job: nil, status: .completed)
        #expect(done["url"] == .string("mm2t://meeting/" + id.uuidString))
    }

    @Test func runsEachCommandOnceAndReportsWhatHappened() async throws {
        let meeting = UUID().uuidString
        let folder = UUID()
        let backend = Backend(commands: [
            command("c1", "recording_start", "{\"title\":\"訪談\",\"folderIds\":null}"),
            command("c2", "speaker_rename", "{\"meetingId\":\"\(meeting)\",\"speaker\":\"S2\",\"name\":\"王經理\",\"folderIds\":[\"\(folder.uuidString)\"]}"),
            command("c3", "transcript_correct", "{\"meetingId\":\"\(meeting)\",\"scope\":\"meeting\",\"from\":\"星河二號\",\"to\":\"星河二代\",\"folderIds\":null}"),
            command("c4", "speaker_learn_voice", "{\"meetingId\":\"\(meeting)\",\"speaker\":\"S1\",\"person\":\"阿明\",\"folderIds\":null}"),
            command("c5", "format_disk", "{}"),
        ])
        let calls = Calls()
        let relay = MbotRelay(http: backend, owner: { "user-1" }, handlers: handlers(calls, folder: folder), device: "Test Mac")
        await relay.poll()
        let reports = await reports(backend)
        #expect(reports.map { $0.path.last! } == ["c1", "c2", "c3", "c4", "c5"])
        #expect(reports.map { $0.body["status"] as? String } == ["done", "done", "done", "failed", "failed"])
        #expect(calls.started == 1)
        #expect(calls.renamed.map(\.2) == ["王經理"])
        #expect(calls.corrected.first?.0 == nil)
        #expect((reports[2].body["result"] as? [String: Any])?["changedUtterances"] as? Int == 5)
        #expect((reports[3].body["result"] as? [String: Any])?["error"] as? String == "speaker_unnamed")
        #expect((reports[4].body["result"] as? [String: Any])?["error"] as? String == "unsupported_command")
        // A second round has nothing new to run.
        await relay.poll()
        #expect(await backend.sent.count == 5)
    }

    @Test func aRelayCorrectionRefreshesOpenViewsAndCarriesActionItemState() async throws {
        let url = try #require(URL(string: "https://mbot.invalid"))
        let world = try World(collabConfiguration: .init(apiURL: url, webURL: url))
        let account = try #require(world.app.collabAccount)
        let relay = world.app.makeMbotRelay(account: account, title: "測試", store: world.defaults)
        var meeting = try await world.recordedMeeting()
        meeting.utterances[0].text = "小林負責交稿"
        meeting.outputs.summary = Summary(headline: "小林交稿", decisions: [], discussionPoints: [],
            actionItems: [.init(text: "小林交稿", owner: .me, sources: [meeting.utterances[0].id])])
        try await world.library.save(meeting)
        let detail = world.detail(meeting.id)
        await detail.load()
        let first = try #require(detail.presentation?.summary?.actionItems.first)
        let oldKey = try #require(detail.markKey(first))
        let todos = world.app.todoStatus
        todos.set(.pinned, for: oldKey, enabled: true)
        detail.toggleDone(first)

        let revision = world.queue.revision
        let raw = command("c1", "transcript_correct",
                          #"{"meetingId":"\#(meeting.id.rawValue)","scope":"meeting","from":"小林","to":"林經理"}"#)
        let correction = try JSONDecoder().decode(MacCommand.self, from: Data(raw.utf8))
        let result = await relay.run(correction)
        #expect(result.0 == "done")
        #expect(world.queue.revision == revision + 1)
        await detail.load()
        await world.app.meetings.reload()
        #expect(world.app.meetings.rows.first?.headline == "林經理交稿")
        let moved = try #require(detail.presentation?.summary?.actionItems.first)
        let newKey = try #require(detail.markKey(moved))
        #expect(newKey != oldKey)
        #expect(todos.marks[newKey] == [.pinned])
        #expect(todos.marks[oldKey] == nil)
        #expect(detail.isDone(moved))
        let unchanged = await relay.run(correction)
        #expect(unchanged.1["changedUtterances"] == .int(0))
        #expect(world.queue.revision == revision + 1)
    }

    @Test func keepsFolderLimitedAgentsInsideTheirFolders() async throws {
        let meeting = UUID().uuidString
        let backend = Backend(commands: [
            command("c1", "speaker_rename", "{\"meetingId\":\"\(meeting)\",\"speaker\":\"S2\",\"name\":\"王經理\",\"folderIds\":[\"\(UUID().uuidString)\"]}"),
            command("c2", "transcript_correct", "{\"meetingId\":\"\(meeting)\",\"scope\":\"utterance\",\"from\":\"三米\",\"to\":\"三毫米\",\"folderIds\":null}"),
        ])
        let calls = Calls()
        let relay = MbotRelay(http: backend, owner: { "user-1" }, handlers: handlers(calls, folder: nil), device: "Test Mac")
        await relay.poll()
        let reports = await reports(backend)
        #expect(calls.renamed.isEmpty)
        #expect(calls.corrected.isEmpty)
        #expect((reports[0].body["result"] as? [String: Any])?["error"] as? String == "not_found")
        #expect((reports[1].body["result"] as? [String: Any])?["error"] as? String == "invalid_request")
    }

    @Test func staysQuietWhenSignedOut() async {
        let backend = Backend(commands: [command("c1", "recording_start", "{}")])
        let relay = MbotRelay(http: backend, owner: { nil }, handlers: handlers(Calls(), folder: nil), device: "Test Mac")
        await relay.poll()
        #expect(await backend.sent.isEmpty)
    }

    @Test func addsAnActionItemWithAnOptionalOwnerAndDeadline() async throws {
        let meeting = UUID().uuidString
        let backend = Backend(commands: [
            command("c1", "action_item_create", "{\"meetingId\":\"\(meeting)\",\"text\":\"週五前寄新版報價給客戶\",\"owner\":null,\"due\":\"2026-12-19\",\"timeZone\":\"Asia/Taipei\",\"folderIds\":null}"),
            command("c2", "action_item_create", "{\"meetingId\":\"\(meeting)\",\"text\":\"  \",\"folderIds\":null}"),
            command("c3", "action_item_create", "{\"meetingId\":\"\(meeting)\",\"text\":\"x\",\"due\":\"next friday\",\"folderIds\":null}"),
        ])
        let calls = Calls()
        let relay = MbotRelay(http: backend, owner: { "user-1" }, handlers: handlers(calls, folder: nil), device: "Test Mac")
        await relay.poll()
        let reports = await reports(backend)
        #expect(reports.map { $0.body["status"] as? String } == ["done", "failed", "failed"])
        let added = try #require(calls.added.first)
        #expect(added.0 == "週五前寄新版報價給客戶")
        #expect(added.1 == nil)
        let due = try #require(added.2)
        #expect(!due.hasTime && due.timeZoneIdentifier == "Asia/Taipei")
        #expect(due.dateComponents.year == 2026 && due.dateComponents.month == 12 && due.dateComponents.day == 19)
        #expect(calls.added.count == 1)
    }

    @Test func aCommandWhoseReportWasLostIsReportedAgainNotRunTwice() async throws {
        let meeting = UUID().uuidString
        let backend = Backend(commands: [
            command("c1", "action_item_create", "{\"meetingId\":\"\(meeting)\",\"text\":\"寄報價單\",\"folderIds\":null}"),
        ], failReports: 1)
        await backend.setMeeting(meeting)
        let calls = Calls()
        let relay = MbotRelay(http: backend, owner: { "user-1" }, handlers: handlers(calls, folder: nil), device: "Test Mac")
        await relay.poll()
        await relay.poll()
        await relay.poll()
        #expect(calls.added.count == 1)
        let reports = await reports(backend)
        #expect(reports.map { $0.path.last! }.allSatisfy { $0 == "c1" })
        #expect(!reports.isEmpty && reports.allSatisfy { $0.body["status"] as? String == "done" })
    }

    @Test func aRelaunchedMacStillKnowsWhatItRanAndForgetsItOnAccountSwitch() async throws {
        let defaults = try #require(UserDefaults(suiteName: "mbot-relay-test-\(UUID().uuidString)"))
        let meeting = UUID().uuidString
        let item = command("c1", "action_item_create", "{\"meetingId\":\"\(meeting)\",\"text\":\"寄報價單\",\"folderIds\":null}")
        // The report is lost and the app quits before the next round.
        let first = Backend(commands: [item], failReports: 1)
        await first.setMeeting(meeting)
        let calls = Calls()
        await MbotRelay(http: first, owner: { "user-1" }, handlers: handlers(calls, folder: nil), device: "Mac", store: defaults).poll()
        #expect(calls.added.count == 1)

        // Relaunched, it reports the earlier outcome when the command comes back, without running it again.
        let second = Backend(commands: [item])
        let relaunched = MbotRelay(http: second, owner: { "user-1" }, handlers: handlers(calls, folder: nil), device: "Mac", store: defaults)
        await relaunched.poll()
        #expect(calls.added.count == 1)
        // It may resend the saved report and answer the redelivery too; the backend keeps the first.
        let resent = await second.sent.map(\.path.last)
        #expect(!resent.isEmpty && resent.allSatisfy { $0 == "c1" })

        // Under another account the same command id is new work.
        let third = Backend(commands: [item])
        await MbotRelay(http: third, owner: { "user-2" }, handlers: handlers(calls, folder: nil), device: "Mac", store: defaults).poll()
        #expect(calls.added.count == 2)
    }
}
