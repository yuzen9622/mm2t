import Foundation

/// What the recorder hands over when a meeting ends.
public struct Recording: Sendable {
    public let micTrack: URL
    public let remoteTrack: URL
    public let highlights: [Highlight]
    public let metadata: MeetingMetadata

    public init(micTrack: URL, remoteTrack: URL, highlights: [Highlight], metadata: MeetingMetadata) {
        self.micTrack = micTrack
        self.remoteTrack = remoteTrack
        self.highlights = highlights
        self.metadata = metadata
    }
}

public enum LibraryError: Error, Equatable {
    case transcriptChanged
    case unknownMeeting(MeetingID)
}

/// One directory per meeting under `root`, holding `meeting.json` and both audio tracks.
public actor MeetingLibrary {
    public let root: URL
    private let files = FileManager.default
    private var observer: (@Sendable (MeetingID) -> Void)?
    private var syncObserver: (@Sendable (MeetingID, Bool) -> Void)?

    package func observeLocalChanges(_ observer: @escaping @Sendable (MeetingID, Bool) -> Void) {
        syncObserver = observer
    }

    public struct IndexRecord: Sendable {
        public let meeting: Meeting
        public let modified: Date
    }

    public func observe(_ observer: @escaping @Sendable (MeetingID) -> Void) {
        self.observer = observer
    }

    public func indexRecords() throws -> [IndexRecord] {
        try list().map { try indexRecord($0) }
    }

    public func indexRecord(_ id: MeetingID) throws -> IndexRecord? {
        guard files.fileExists(atPath: documentURL(id).path) else { return nil }
        return try indexRecord(meeting(id))
    }

    private func indexRecord(_ meeting: Meeting) throws -> IndexRecord {
        let values = try documentURL(meeting.id).resourceValues(forKeys: [.contentModificationDateKey])
        return IndexRecord(meeting: meeting, modified: values.contentModificationDate ?? .distantPast)
    }

    public init(root: URL) {
        self.root = root
    }

    /// Moves the track files into the meeting's directory, so the library owns them from here on.
    public func create(_ recording: Recording, room: MeetingRoom? = nil, id: MeetingID = MeetingID()) throws -> Meeting {
        let directory = self.directory(id)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let audio = RecordingAudio(
            micFile: "mic." + recording.micTrack.pathExtension,
            remoteFile: "remote." + recording.remoteTrack.pathExtension)
        let routeChanges = try OutputRouteChanges.read(beside: recording.micTrack)
        if !routeChanges.isEmpty {
            try OutputRouteChanges.write(routeChanges, beside: directory.appending(path: audio.micFile))
        }
        try files.moveItem(at: recording.micTrack, to: directory.appending(path: audio.micFile))
        try files.moveItem(at: recording.remoteTrack, to: directory.appending(path: audio.remoteFile))
        let meeting = Meeting(id: id, metadata: recording.metadata, audio: audio, highlights: recording.highlights, room: room)
        try save(meeting)
        return meeting
    }

    /// Gives a meeting that has not been transcribed the words heard while it was being recorded,
    /// so processing starts at speaker separation. A meeting past that point is left alone.
    @discardableResult
    public func attach(_ transcription: Transcription, to id: MeetingID) throws -> Meeting {
        var meeting = try meeting(id)
        guard meeting.status == .pending(next: .transcribe) else { return meeting }
        meeting.transcription = Transcription(me: transcription.me.inTraditionalChinese, remote: transcription.remote.inTraditionalChinese)
        meeting.status = .pending(next: .diarize)
        try save(meeting)
        return meeting
    }

    public func meeting(_ id: MeetingID) throws -> Meeting {
        let url = documentURL(id)
        guard files.fileExists(atPath: url.path) else { throw LibraryError.unknownMeeting(id) }
        return try JSONFile.read(Meeting.self, from: url)
    }

    public func save(_ meeting: Meeting) throws {
        try JSONFile.write(meeting, to: documentURL(meeting.id))
        observer?(meeting.id)
        syncObserver?(meeting.id, false)
    }

    public func saveMarkdown(_ text: String, kind: MeetingDocumentKind, editing original: Meeting) throws -> Meeting {
        var current = try meeting(original.id)
        if case .pending = current.status { throw TranscriptEditError.meetingIsProcessing }
        guard current.editedMarkdown(kind) == original.editedMarkdown(kind) else { throw LibraryError.transcriptChanged }
        switch kind {
        case .summary:
            guard current.outputs.summary == original.outputs.summary else { throw LibraryError.transcriptChanged }
            current.summaryMarkdown = text
        case .perPerson:
            guard current.outputs.digests == original.outputs.digests else { throw LibraryError.transcriptChanged }
            current.perPersonMarkdown = text
        }
        try save(current)
        return current
    }

    public func saveTranslation(_ translation: TranscriptTranslation, for id: MeetingID) throws -> Meeting {
        var current = try meeting(id)
        guard current.outputs.cleaned == translation.source else { throw LibraryError.transcriptChanged }
        current.translation = translation
        try save(current)
        return current
    }

    package func restoreCloudDocument(_ document: Meeting, editedAt: Date, replacing expected: Date?) throws -> Bool {
        let local = try indexRecord(document.id)
        guard local?.modified == expected else { return false }
        var meeting = document.cloudDocument(names: [:])
        if let local { meeting.preserveLocalAudioAndVoiceprints(from: local.meeting) }
        guard [meeting.audio.micFile, meeting.audio.remoteFile].allSatisfy({
            !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") && $0 != "meeting.json"
        }) else { throw CocoaError(.fileReadCorruptFile) }
        let url = documentURL(meeting.id)
        try JSONFile.write(meeting, to: url, modified: editedAt)
        observer?(meeting.id)
        return true
    }

    public func hasAudio(_ meeting: Meeting) -> Bool {
        Track.allCases.allSatisfy { track in
            (try? audioURL(meeting, track: track).resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
    }

    /// Steps from name inference on read only the transcript, so a meeting synced without its
    /// recording can still finish them.
    public func canProcess(_ meeting: Meeting) -> Bool {
        guard let step = meeting.status.resumeStep else { return false }
        return step >= .inferNames || hasAudio(meeting)
    }

    public func audioURL(_ meeting: Meeting, track: Track) -> URL {
        directory(meeting.id).appending(path: track == .me ? meeting.audio.micFile : meeting.audio.remoteFile)
    }

    /// Newest first.
    public func list() throws -> [Meeting] {
        guard files.fileExists(atPath: root.path) else { return [] }
        return try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { files.fileExists(atPath: $0.appending(path: "meeting.json").path) }
            .map { try JSONFile.read(Meeting.self, from: $0.appending(path: "meeting.json")) }
            .sorted { $0.metadata.startedAt > $1.metadata.startedAt }
    }

    /// Matches title, raw and cleaned transcript text, and the names of people in the meeting.
    public func search(_ query: String, names: [PersonID: String]) throws -> [Meeting] {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return try list() }
        return try list().filter { meeting in
            let haystack = [meeting.metadata.title]
                + meeting.utterances.map(\.text)
                + (meeting.outputs.cleaned?.paragraphs.map(\.text) ?? [])
                + meeting.speakers.compactMap { $0.person.flatMap { names[$0] } }
            return haystack.contains { $0.localizedStandardContains(query) }
        }
    }

    /// Removes the document and both audio tracks.
    public func delete(_ id: MeetingID) throws {
        guard files.fileExists(atPath: documentURL(id).path) else { throw LibraryError.unknownMeeting(id) }
        try files.removeItem(at: directory(id))
        observer?(id)
        syncObserver?(id, true)
    }

    package func deleteCloudDocument(_ id: MeetingID, replacing expected: Date) throws -> Bool {
        guard try indexRecord(id)?.modified == expected else { return false }
        try Task.checkCancellation()
        try files.trashItem(at: directory(id), resultingItemURL: nil)
        observer?(id)
        return true
    }

    private func directory(_ id: MeetingID) -> URL { root.appending(path: id.description) }
    private func documentURL(_ id: MeetingID) -> URL { directory(id).appending(path: "meeting.json") }
}
