import Foundation
import MM2TCore
import Observation

public struct MeetingRow: Hashable, Sendable, Identifiable {
    public enum Status: Hashable, Sendable {
        case notProcessed
        case processing(ProcessingStep?)
        case needsSetup
        case failed(String)
        case completed
    }

    public let id: MeetingID
    public let title: String
    public let startedAt: Date
    public let duration: TimeInterval
    public let platform: MeetingPlatform?
    public let status: Status
    public let canProcess: Bool
    /// The summary's one-line preview with speaker names filled in; nil until a summary exists.
    public let headline: String?
    public let participants: [Participant]

    public struct Participant: Hashable, Sendable, Identifiable {
        public let id: SpeakerID
        public let name: String
        public let isNamed: Bool
        public let appearance: SpeakerAppearance
    }
}

@MainActor @Observable
public final class MeetingListModel {
    public private(set) var rows: [MeetingRow] = []
    public private(set) var errorMessage: String?
    /// How the mic speaker is named in previews and avatars; the app sets its localized word.
    public var meLabel = "Me"

    @ObservationIgnored private let library: MeetingLibrary
    @ObservationIgnored private let voiceprints: VoiceprintStore
    @ObservationIgnored private let queue: ProcessingQueue

    public init(library: MeetingLibrary, voiceprints: VoiceprintStore, queue: ProcessingQueue) {
        self.library = library
        self.voiceprints = voiceprints
        self.queue = queue
    }

    /// Lists every meeting, newest first.
    public func reload() async {
        do {
            let people = await voiceprints.allPersons()
            let names = Dictionary(uniqueKeysWithValues: people.map { ($0.id, $0.name) })
            let directory = SpeakerAppearanceDirectory(people)
            let meetings = try await library.list()
            var loaded: [MeetingRow] = []
            let owner = people.first { $0.isUser == true }?.id
            for stored in meetings {
                let meeting = stored.displayingMbotOwner(owner)
                let presentation = MeetingPresentation(meeting: meeting, names: names, labels: Self.labels(me: meLabel))
                let status = Self.status(meeting.status, job: queue.jobs[meeting.id])
                let canProcess = await library.canProcess(meeting)
                loaded.append(MeetingRow(
                    id: meeting.id, title: meeting.metadata.title, startedAt: meeting.metadata.startedAt,
                    duration: meeting.metadata.duration, platform: meeting.metadata.platform,
                    status: status, canProcess: canProcess,
                    headline: meeting.outputs.summary?.headline.map(presentation.substitute),
                    participants: Self.participants(meeting, presentation, directory: directory)))
            }
            rows = loaded
            errorMessage = nil
        } catch {
            errorMessage = String(describing: error)
        }
    }

    /// Removes the document and both audio tracks. A meeting being processed cannot be deleted.
    @discardableResult public func delete(_ id: MeetingID) async -> Bool {
        guard !queue.isBusy(id) else { return false }
        do { try await library.delete(id); queue.remove(id) }
        catch { errorMessage = String(describing: error); return false }
        await reload()
        return true
    }

    func removeCloudMeeting(_ id: MeetingID, replacing expected: Date) async throws -> Bool {
        guard !queue.isBusy(id), try await library.deleteCloudDocument(id, replacing: expected) else { return false }
        queue.remove(id)
        return true
    }

    public func process(_ id: MeetingID) async {
        guard let meeting = try? await library.meeting(id), await library.canProcess(meeting) else { return }
        await queue.run(.process, on: id)
        await reload()
    }

    /// Everyone who spoke, the user first, then remote speakers in order of first appearance.
    static func participants(_ meeting: Meeting, _ presentation: MeetingPresentation,
                             directory: SpeakerAppearanceDirectory) -> [MeetingRow.Participant] {
        var seen: [SpeakerID] = []
        for utterance in meeting.utterances {
            let id = meeting.resolve(utterance.speaker)
            if id != .sharedAudio, !seen.contains(id) { seen.append(id) }
        }
        let linked = meeting.speakers.reduce(into: [SpeakerID: PersonID]()) { $0[$1.id] = $1.person }
        return (seen.filter { $0 == .me } + seen.filter { $0 != .me }).map {
            .init(id: $0, name: presentation.speakerName($0), isNamed: $0 == .me || linked[$0] != nil,
                  appearance: directory.appearance(for: $0, in: meeting))
        }
    }

    /// Only the mic speaker's name is rendered from a list row, so the other labels stay empty.
    private static func labels(me: String) -> PresentationLabels {
        PresentationLabels(me: me, viewTitle: { _ in "" }, overlapping: "", notGenerated: "", stale: "",
                           decisions: "", discussionPoints: "", actionItems: "", owner: { $0 })
    }

    static func status(_ status: ProcessingStatus, job: JobState?) -> MeetingRow.Status {
        switch job {
        case .queued: return .processing(nil)
        case .running(let step): return .processing(step)
        case .needsSetup: return .needsSetup
        case .failed(_, let reason): return .failed(reason)
        case .completed, nil: break
        }
        switch status {
        case .completed: return .completed
        case .failed(_, let reason): return .failed(reason)
        case .pending: return .notProcessed
        }
    }
}
