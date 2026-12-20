#if DEBUG
import Foundation
import MM2TApp
import MM2TCore

/// Records a replayed meeting the way a user would and logs every caption change and processing
/// step against the replay clock. Runs only with an isolated fixture and `MM2TReplayAudio`.
@MainActor
enum ReplayBenchmarkRunner {
    static var output: URL? {
        guard AssistantScenarioRunner.fixtureRoot != nil, UserDefaults.standard.bool(forKey: "MM2TReplayAudio"),
              let path = UserDefaults.standard.string(forKey: "MM2TReplayBenchmark") else { return nil }
        return URL(filePath: path)
    }

    static func run(_ app: AppController) async {
        guard let output, let root = AssistantScenarioRunner.fixtureRoot else { return }
        try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let log = output.appending(path: "events.jsonl")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: log) else { return }
        var origin = Date()
        func write(_ kind: String, _ fields: [String: Any] = [:]) {
            var record = fields
            record["kind"] = kind
            record["t"] = Date().timeIntervalSince(origin)
            record["wall"] = Date().timeIntervalSince1970
            if let data = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]) {
                handle.write(data + Data("\n".utf8))
            }
        }
        write("launched", ["service": app.settings.settings.transcriptionService.rawValue,
                           "localModel": app.settings.settings.localSpeechModel?.rawValue ?? ""])
        let delay = UserDefaults.standard.object(forKey: "MM2TReplayStartDelay") as? Double ?? 30
        try? await Task.sleep(for: .seconds(delay))
        let started = root.appending(path: "replay-started"), ended = root.appending(path: "replay-ended")
        try? FileManager.default.removeItem(at: started)
        try? FileManager.default.removeItem(at: ended)
        write("start_requested")
        await app.capture.startNow(title: "Replay benchmark")
        write("state", ["state": String(describing: app.capture.state)])
        while !FileManager.default.fileExists(atPath: started.path) { try? await Task.sleep(for: .milliseconds(5)) }
        if let text = try? String(contentsOf: started, encoding: .utf8), let wall = Double(text) {
            origin = Date(timeIntervalSince1970: wall)
        }
        write("replay_started")
        let captions = app.capture.captions
        var partial = "", lastSegment = -1, status = ""
        var interrupted = false
        while !FileManager.default.fileExists(atPath: ended.path) {
            // Someone stopped the recording from the app: keep what it measured and process it.
            if !app.capture.state.isCapturing { interrupted = true; break }
            if captions.partial != partial {
                partial = captions.partial
                write("partial", ["text": partial])
            }
            for segment in captions.segments where segment.id > lastSegment {
                lastSegment = segment.id
                write("final", ["text": segment.text, "id": segment.id])
            }
            let current = String(describing: captions.status)
            if current != status { status = current; write("caption_status", ["status": current]) }
            try? await Task.sleep(for: .milliseconds(20))
        }
        write(interrupted ? "interrupted" : "replay_ended")
        let stopping = Task { if !interrupted { await app.capture.stop() } }
        while app.capture.lastSavedMeeting == nil { try? await Task.sleep(for: .milliseconds(20)) }
        let id = app.capture.lastSavedMeeting!
        write("saved", ["meeting": id.description])
        var lastStatus = "", transcribed = false
        while true {
            if let meeting = try? await app.library.meeting(id) {
                let current = String(describing: meeting.status)
                if current != lastStatus { lastStatus = current; write("processing", ["status": current]) }
                if !transcribed, let transcription = meeting.transcription {
                    transcribed = true
                    write("transcribed", ["meWords": transcription.me.words.count, "remoteWords": transcription.remote.words.count])
                }
                if case .completed = meeting.status { break }
                if case .failed = meeting.status { break }
                if case .pending(next: let step) = meeting.status, step > .diarize, transcribed,
                   UserDefaults.standard.bool(forKey: "MM2TReplayStopAfterDiarize") { break }
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
        write("done")
        _ = stopping
        try? handle.close()
        exit(0)
    }
}
#endif
