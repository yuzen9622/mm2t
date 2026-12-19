import Foundation
import MM2TCore
import MM2TProviders
import MM2TSystem

extension CollabAccount {
    func mbotSpeakerTurns(_ attendance: String, owner: String) async throws -> [MeetingSpeakerTurn] {
        let (data, status) = try await service.mbotRequest("GET", path: ["mbot", "attendances", attendance, "speakers"],
                                                           query: [], body: nil, owner: owner)
        guard status == 200, user?.id == owner else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode([MeetingSpeakerTurn].self, from: data)
    }
}

extension AppController {
    private struct MeetingTask: Decodable { let id: UUID; let text: String }

    /// The attendance UUID is stable across retries. Never send a local job through the current default cloud route.
    func processMbot(_ item: MbotAttendances.Attendance, owner: String) async throws {
        guard let account = collabAccount, account.user?.id == owner else { throw CollabError.notSignedIn }
        try await processMbot(item, accountURL: account.configuration.apiURL, valid: { account.user?.id == owner },
            speakers: { try await account.mbotSpeakerTurns(item.id, owner: owner) },
            download: { try await account.service.downloadMbotRecording(item.id, owner: owner, to: $0) })
        guard let uuid = UUID(uuidString: item.id), account.user?.id == owner else { throw CollabError.notSignedIn }
        let (data, status) = try await account.service.mbotRequest("GET", path: ["mbot", "attendances", item.id, "actions"],
                                                                 query: [], body: nil, owner: owner)
        guard status == 200, account.user?.id == owner else { throw URLError(.badServerResponse) }
        let tasks = try JSONDecoder().decode([MeetingTask].self, from: data)
        if !tasks.isEmpty {
            try Task.checkCancellation()
            try await library.mergeMeetingTasks(tasks.map { ($0.id, $0.text) }, into: MeetingID(uuid))
            queue.meetingDidChange()
        }
    }

    func processMbot(_ item: MbotAttendances.Attendance, accountURL: URL, valid: () -> Bool,
                     speakers: () async throws -> [MeetingSpeakerTurn], download: (URL) async throws -> Void) async throws {
        guard !item.live, let uuid = UUID(uuidString: item.id), valid() else { throw CollabError.notSignedIn }
        let id = MeetingID(uuid)
        guard importingMbot.insert(id).inserted else { throw URLError(.resourceUnavailable) }
        defer { importingMbot.remove(id) }
        if (try? await library.meeting(id))?.transcription != nil { return }
        let turns = try await speakers()
        if !FileManager.default.fileExists(atPath: paths.meetings.appending(path: id.description).path) {
            let directory = paths.root.appending(path: "Imports").appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let source = directory.appending(path: "Mbot-" + item.platform + ".wav")
            try await download(source)
            let decoded = try await Task.detached { try RecordingImport.decode(source, in: directory) }.value
            guard valid(), !Task.isCancelled else { throw CancellationError() }
            let metadata = MeetingMetadata(title: decoded.metadata.title, startedAt: item.scheduledDate ?? decoded.metadata.startedAt,
                                           duration: decoded.metadata.duration)
            let recording = Recording(micTrack: decoded.micTrack, remoteTrack: decoded.remoteTrack, highlights: [], metadata: metadata)
            _ = try await library.create(recording, id: id)
            await meetings.reload()
        }
        guard valid(), !Task.isCancelled else { throw CancellationError() }
        var prefs = settings.settings
        if item.postMode == "mm2t" { prefs.transcriptionService = .mm2t }
        else if ![.local, .qwenASR, .cohere].contains(prefs.transcriptionService) { prefs.transcriptionService = .local }
        guard case .ready(var pipeline) = try pipelineSetup.build(prefs, accountURL: accountURL,
            hostedPieceSeconds: HostedTranscription.recordingPieceSeconds, mbotAttendance: item.id) else {
            throw URLError(.resourceUnavailable)
        }
        pipeline.meetingSpeakers = turns
        if item.platform == "meet" {
            pipeline.meetingOwnerName = collabAccount?.user?.name
            pipeline.liveOwnerSources = Set(turns.compactMap { turn in
                mbotIdentities.profile(meeting: item.id, speaker: turn.speakerId)?.appearance.isUser == true ? turn.source : nil
            })
        }
        await queue.run(.process, on: id, using: pipeline)
        guard try await library.meeting(id).transcription != nil else { throw URLError(.cannotDecodeContentData) }
    }
}
