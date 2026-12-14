import Foundation
import MM2TCore
import MM2TProviders
import Observation

public struct SpeakerRow: Hashable, Sendable, Identifiable {
    public enum Suggestion: Hashable, Sendable {
        case voiceprint(name: String, similarity: Double)
        /// `reason` already has speaker tokens replaced with names.
        case inferred(name: String, reason: String)

        public var name: String {
            switch self {
            case .voiceprint(let name, _), .inferred(let name, _): name
            }
        }
    }

    public let id: SpeakerID
    public let label: String
    public let displayName: String
    public let person: PersonID?
    public let suggestion: Suggestion?
    /// Whether the meeting heard enough of them to keep a voiceprint from.
    public let hasVoice: Bool
    /// Whether their person's voiceprint still lacks some of this meeting's voice.
    public let canLearnVoice: Bool
    /// Whether their person's voiceprint holds some of this meeting's voice.
    public let canForgetVoice: Bool

    /// The recording's owner, who has no voice of their own to rename or merge.
    public var isMe: Bool { id == .me }
}

@MainActor @Observable
public final class MeetingDetailModel {
    public let id: MeetingID
    public var selectedView: TranscriptView = .summary
    /// The utterance a jump landed on, for the transcript to scroll to and mark.
    public private(set) var focusedUtterance: UtteranceID?
    public private(set) var trackPreview: [Utterance] = []
    public private(set) var meeting: Meeting?
    public private(set) var names: [PersonID: String] = [:]
    public private(set) var people: [Person] = [] {
        didSet { appearanceDirectory = SpeakerAppearanceDirectory(people) }
    }
    private var appearanceDirectory = SpeakerAppearanceDirectory([])
    public private(set) var errorMessage: String?

    public private(set) var openingRoom = false
    public private(set) var openRoomFailed = false
    @ObservationIgnored private let account: CollabAccount?
    @ObservationIgnored private let library: MeetingLibrary
    @ObservationIgnored private let voiceprints: VoiceprintStore
    @ObservationIgnored private let queue: ProcessingQueue
    @ObservationIgnored private let labels: PresentationLabels
    @ObservationIgnored private let player: (any MeetingPlayback)?
    public private(set) var hasAudio = false
    public private(set) var canProcess = false
    public var playback: (any MeetingPlayback)? { hasAudio ? player : nil }
    @ObservationIgnored private var loadedAudio = false
    @ObservationIgnored private let learn: @MainActor (String) -> Bool
    /// Brief confirmations of what a correction changed beyond the line the user edited, oldest first.
    public private(set) var notices: [EditNotice] = []
    @ObservationIgnored var noticeDuration: Duration = .seconds(5)
    @ObservationIgnored private var undos: [UUID: NoticeUndo] = [:]
    /// While the pointer rests on the notices they stay; those that ran out leave shortly after it moves away.
    @ObservationIgnored private var noticesHeld = false
    @ObservationIgnored private var expiredNotices: Set<UUID> = []
    @ObservationIgnored private let unlearn: @MainActor (String) -> Void
    @ObservationIgnored private var correctionRevisions: [CorrectionTarget: UUID] = [:]
    @ObservationIgnored public let todos: TodoStatus?
    @ObservationIgnored public let reminders: RemindersSync?

    /// `learn` receives the names and terms corrected in a saved transcript passage and answers
    /// whether the term was new to the vocabulary; `unlearn` takes such a term back out.
    public init(id: MeetingID, library: MeetingLibrary, voiceprints: VoiceprintStore, queue: ProcessingQueue,
                labels: PresentationLabels, playback: (any MeetingPlayback)?,
                todos: TodoStatus? = nil, reminders: RemindersSync? = nil, account: CollabAccount? = nil,
                learn: @escaping @MainActor (String) -> Bool = { _ in false },
                unlearn: @escaping @MainActor (String) -> Void = { _ in }) {
        self.account = account
        self.learn = learn
        self.unlearn = unlearn
        self.todos = todos
        self.reminders = reminders
        self.id = id
        self.library = library
        self.voiceprints = voiceprints
        self.queue = queue
        self.labels = labels
        self.player = playback
    }

    public var canOpenRoom: Bool {
        guard let room = meeting?.room else { return false }
        return account?.owns(room) == true
    }

    public func openRoom(using open: (URL) -> Bool) async {
        guard let account, let room = meeting?.room, account.owns(room), !openingRoom else { return }
        openingRoom = true
        openRoomFailed = false
        defer { openingRoom = false }
        do { try await account.openHostBrowser(for: room, using: open) }
        catch { openRoomFailed = account.owns(room) }
    }

    public func load(at utterance: UtteranceID? = nil) async {
        do {
            let meeting = try await library.meeting(id)
            if self.meeting?.status != meeting.status || self.meeting?.transcription != meeting.transcription
                || self.meeting?.utterances.isEmpty != meeting.utterances.isEmpty || self.meeting?.metadata.duration != meeting.metadata.duration {
                trackPreview = meeting.rawTrackPreview
            }
            self.meeting = meeting
            hasAudio = await library.hasAudio(meeting)
            canProcess = await library.canProcess(meeting)
            names = await voiceprints.names()
            people = await voiceprints.allPersons().sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            if !loadedAudio, let playback {
                // Queue updates can reenter load while playback is still opening its tracks.
                loadedAudio = true
                await playback.load(mic: await library.audioURL(meeting, track: .me),
                              remote: await library.audioURL(meeting, track: .remote))
            }
            await reminders?.fillMissingDeadlines(reminderDrafts())
            if !Task.isCancelled, let utterance, let source = meeting.utterance(utterance) {
                jump(to: JumpTarget(utterance: source.id, time: source.range.start))
            }
        } catch {
            errorMessage = String(describing: error)
        }
    }

    public var presentation: MeetingPresentation? {
        meeting.map { MeetingPresentation(meeting: $0, names: names, labels: labels, trackPreview: trackPreview) }
    }

    public var job: JobState? { queue.jobs[id] }

    /// The pipeline rewrites the document after every step, so edits wait until it is done.
    public var isProcessing: Bool {
        if queue.isBusy(id) { return true }
        if case .pending = meeting?.status { return true }
        return false
    }

    private var isEditingSpeakers = false
    private var isRegenerating = false
    public var canEditSpeakers: Bool { meeting != nil && !isProcessing && !isEditingSpeakers && !isRegenerating }
    public var canRegenerate: Bool { canEditSpeakers }

    /// Whether "this is me" applies: only a voice the mic heard can be the user.
    public func canClaimAsMe(_ speaker: SpeakerID) -> Bool {
        guard canEditSpeakers, let meeting else { return false }
        return meeting.separatedTrack == .me || meeting.micSegments?.contains { $0.speaker == speaker } == true
    }

    /// Generated views were written for speakers that a merge or re-separation has since changed.
    public var isStale: Bool {
        guard let meeting else { return false }
        return meeting.outputs.isStale || meeting.suggestions.isStale
    }

    /// The failure that left speakers unseparated or without voiceprints; nil when separation worked
    /// or simply had no source, where re-running cannot help.
    public var separationFailure: String? {
        switch meeting?.attribution {
        case .unseparated(.failed(let reason)), .transcription(voiceprintsUnavailable: .failed(let reason)): reason
        default: nil
        }
    }

    public var canReseparate: Bool { hasAudio && meeting?.transcription != nil && meeting?.status == .completed && canEditSpeakers }

    /// Re-separation rebuilds speakers, dropping names the user assigned and merges they made.
    public var reseparationDiscardsEdits: Bool {
        guard let meeting else { return false }
        return !meeting.mergedSpeakers.isEmpty || meeting.speakers.contains { $0.person != nil }
    }

    /// Everyone who spoke, the user first when the mic heard them.
    public func appearance(for speaker: SpeakerID) -> SpeakerAppearance {
        guard let meeting else { return SpeakerAppearance(key: speaker.rawValue) }
        return appearanceDirectory.appearance(for: speaker, in: meeting)
    }

    public var speakers: [SpeakerRow] {
        guard let meeting, let presentation else { return [] }
        let me = meeting.utterances.contains { meeting.resolve($0.speaker) == .me }
            ? [SpeakerRow(id: .me, label: "", displayName: presentation.speakerName(.me), person: nil, suggestion: nil,
                          hasVoice: false, canLearnVoice: false, canForgetVoice: false)]
            : []
        return me + meeting.speakers.map { speaker in
            let suggestion = meeting.suggestions.items.first { $0.speaker == speaker.id }.flatMap { item -> SpeakerRow.Suggestion? in
                switch item.source {
                case .voiceprint(let person, let similarity):
                    names[person].map { .voiceprint(name: $0, similarity: similarity) }
                case .inferred(let name, let reason):
                    .inferred(name: name, reason: presentation.substitute(reason))
                }
            }
            let stored = people.first { $0.id == speaker.person }?.embeddings
            let voice = speaker.learnableEmbeddings
            let learned = voice.filter { stored?.contains($0) == true }.count
            return SpeakerRow(id: speaker.id, label: speaker.label, displayName: presentation.speakerName(speaker.id),
                              person: speaker.person, suggestion: suggestion, hasVoice: !voice.isEmpty,
                              canLearnVoice: stored != nil && learned < voice.count, canForgetVoice: learned > 0)
        }
    }

    // MARK: To-dos

    /// The to-do id of a row of `presentation.summary.actionItems`; nil for any other row.
    public func todoID(_ row: SourcedRow) -> String? {
        guard row.id.hasPrefix("action-"), let index = Int(row.id.dropFirst("action-".count)) else { return nil }
        return TodoStatus.id(meeting: id, index: index)
    }

    public func markKey(_ row: SourcedRow) -> String? {
        guard let index = Int(row.id.dropFirst("action-".count)), let items = meeting?.outputs.summary?.actionItems,
              items.indices.contains(index) else { return nil }
        guard let meeting else { return nil }
        return AssistantTaskRef.markKey(in: meeting, at: index, fingerprint: AssistantTaskRef.fingerprint(items[index]))
    }

    public func isPersonal(_ row: SourcedRow) -> Bool {
        guard let meeting, let index = Int(row.id.dropFirst("action-".count)), let items = meeting.outputs.summary?.actionItems,
              items.indices.contains(index) else { return false }
        return AssistantTaskRef.isPersonal(owner: items[index].owner, in: meeting, user: people.first { $0.isUser == true }?.id)
    }

    public func isDone(_ row: SourcedRow) -> Bool {
        todoID(row).map { todos?.isDone($0) ?? false } ?? false
    }

    public func visibleActionItems(_ rows: [SourcedRow]) -> [SourcedRow] {
        func marked(_ row: SourcedRow, _ mark: TodoStatus.Mark) -> Bool {
            guard let key = markKey(row) else { return false }
            return todos?.marks[key]?.contains(mark) == true
        }
        return rows.filter { !marked($0, .deleted) }.sorted { marked($0, .pinned) && !marked($1, .pinned) }
    }

    public func toggleDone(_ row: SourcedRow) {
        guard let id = todoID(row), let index = Int(row.id.dropFirst("action-".count)),
              let items = meeting?.outputs.summary?.actionItems, items.indices.contains(index) else { return }
        todos?.toggle(id, anchor: AssistantTaskRef.fingerprint(items[index]))
        if let error = todos?.storageError { errorMessage = error }
    }

    public func isInReminders(_ row: SourcedRow) -> Bool {
        todoID(row).map { reminders?.isLinked($0) ?? false } ?? false
    }

    /// Nil when this model has no Reminders sync to offer.
    public var remindersAccess: RemindersAccess? { reminders?.access }

    /// Creates reminders for `rows` (every action item when nil) that do not have one yet.
    public func addToReminders(_ rows: [SourcedRow]? = nil) async {
        await reminders?.add(reminderDrafts(rows))
    }

    private func reminderDrafts(_ rows: [SourcedRow]? = nil) -> [ReminderDraft] {
        guard let meeting, let all = presentation?.summary?.actionItems else { return [] }
        let date = meeting.metadata.startedAt.formatted(date: .abbreviated, time: .shortened)
        return (rows ?? all).compactMap { row -> ReminderDraft? in
            guard let id = todoID(row), let key = markKey(row), todos?.marks[key]?.contains(.deleted) != true else { return nil }
            let owner = row.speakerName.map { "\($0)\n" } ?? ""
            return ReminderDraft(todoID: id, title: row.text, notes: "\(owner)\(meeting.metadata.title), \(date)", due: row.due)
        }
    }

    public func requestRemindersAccess() async { await reminders?.requestAccess() }

    // MARK: Actions

    public func regenerate() async {
        guard canRegenerate else { return }
        isRegenerating = true
        defer { isRegenerating = false }
        await documentWriter?.value
        guard documentDrafts.isEmpty, !isProcessing else { return }
        for task in documentLearning.values { task.cancel() }
        documentBaselines = [:]
        await queue.run(.regenerate, on: id)
        await load()
    }

    public func reseparate() async {
        guard canReseparate else { return }
        await queue.run(.reseparate, on: id)
        await load()
    }

    public func retry() async {
        guard let stored = try? await library.meeting(id), await library.canProcess(stored) else { return }
        await queue.run(.process, on: id)
        await load()
    }

    /// Stops this meeting's job; it waits as not processed until the user processes it again.
    public func cancelProcessing() {
        queue.cancel(id)
    }

    /// Shows the original utterance and plays from the original time.
    public func jump(to target: JumpTarget) {
        selectedView = .raw
        focusedUtterance = target.utterance
        playback?.play(from: target.time)
    }

    /// Plays from `time` in the view on screen, the way a synced lyric line does.
    public func play(at time: TimeInterval) {
        focusedUtterance = nil
        playback?.play(from: time)
    }

    public func play(_ row: UtteranceRow) {
        focusedUtterance = row.id
        playback?.play(from: row.start)
    }

    /// `learn` also teaches the person's voiceprint this meeting's voice; off, the speaker is only labelled.
    public func rename(_ speaker: SpeakerID, to target: SpeakerEditing.Target, learn: Bool = true) async {
        await edit { try await $0.rename(speaker, in: self.id, to: target, learn: learn) }
    }

    public func learnVoice(of speaker: SpeakerID) async {
        await edit {
            try await $0.learnVoice(of: speaker, in: self.id)
            return try await self.library.meeting(self.id)
        }
    }

    public func forgetVoice(of speaker: SpeakerID) async {
        await edit {
            try await $0.forgetVoice(of: speaker, in: self.id)
            return try await self.library.meeting(self.id)
        }
    }

    public func acceptSuggestion(for speaker: SpeakerID) async {
        await edit { try await $0.acceptSuggestion(for: speaker, in: self.id) }
    }

    public func merge(_ source: SpeakerID, into target: SpeakerID) async {
        await edit { try await $0.merge(source, into: target, in: self.id) }
    }

    public func restoreBackground(_ speaker: SpeakerID) async {
        await edit { try await $0.restoreBackground(speaker, in: self.id) }
    }

    public func delete(_ speaker: SpeakerID) async {
        await edit { try await $0.delete(speaker, in: self.id) }
    }

    /// "This is me": the speaker's speech becomes the user's and teaches their voiceprint.
    public func claimAsMe(_ speaker: SpeakerID) async {
        await edit { try await $0.claimAsMe(speaker, in: self.id) }
    }

    public private(set) var translationProgress: Int?
    public private(set) var translationTotal = 0
    public var translationError: String?

    public func translate(target: CaptionTarget, engine: CaptionEngine,
                          catalog: any ProviderCatalog) async {
        guard canEditSpeakers, translationProgress == nil, let source = meeting?.outputs.cleaned,
              let rows = presentation?.cleaned, !rows.isEmpty else { return }
        translationTotal = rows.count
        translationProgress = 0
        translationError = nil
        defer { translationProgress = nil }
        var results: [Int: String] = [:]
        var translators: [CaptionLanguage: any CaptionTranslator] = [:]
        do {
            for index in rows.indices {
                var outputs: [String] = []
                let passages = TranscriptTranslation.passages(rows[index].text)
                guard !passages.isEmpty else { throw CocoaError(.formatting) }
                for text in passages {
                    var output = text
                    if let language = CaptionLanguage.of(text) {
                        switch target.route(from: language, engine: engine) {
                        case .none: break
                        case .simplify: output = TraditionalChinese.simplified(text)
                        case .models(let path):
                            if translators[language] == nil {
                                translators[language] = await catalog.captionTranslator(for: target, engine: engine, source: language)
                            }
                            guard let translator = translators[language] else {
                                translationError = String(localized: "Download the translation model in Settings first.")
                                return
                            }
                            output = try await translator.translate(text, through: path)
                        }
                    }
                    output = output.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !output.isEmpty else { throw CocoaError(.formatting) }
                    outputs.append(target == .traditionalChinese ? TraditionalChinese.convert(output) : output)
                }
                results[index] = outputs.joined(separator: "\n\n")
                translationProgress = results.count
                await Task.yield()
            }
            meeting = try await library.saveTranslation(.init(target: target.id, source: source, paragraphs: results), for: id)
        } catch { translationError = error.localizedDescription }
    }

    private struct DocumentDraft {
        var text: String
        var original: Meeting
        var failure: String?
    }

    private var documentDrafts: [MeetingDocumentKind: DocumentDraft] = [:]
    @ObservationIgnored private var documentWriter: Task<Void, Never>?

    public func updateDocument(_ text: String, kind: MeetingDocumentKind) {
        guard let meeting, canEditSpeakers else { return }
        if documentBaselines[kind] == nil { documentBaselines[kind] = export(kind.view, as: .markdown) }
        documentLearning[kind]?.cancel()
        correctionRevisions[.document(kind)] = nil
        let original = documentDrafts[kind]?.original ?? meeting
        documentDrafts[kind] = DocumentDraft(text: text, original: original)
        writePendingDocuments()
    }

    public func documentSaveFailure(_ kind: MeetingDocumentKind) -> String? { documentDrafts[kind]?.failure }

    public func retryDocumentSave(_ kind: MeetingDocumentKind) {
        documentDrafts[kind]?.failure = nil
        writePendingDocuments()
    }

    /// Coalesce edits made while an atomic write is in flight. Navigation can release the
    /// page immediately: this task owns the pending writes until they have finished.
    private func writePendingDocuments() {
        guard documentWriter == nil else { return }
        documentWriter = Task {
            defer { documentWriter = nil }
            while let (kind, draft) = documentDrafts.first(where: { $0.value.failure == nil }) {
                do {
                    guard !isProcessing, !isEditingSpeakers else { throw TranscriptEditError.meetingIsProcessing }
                    meeting = try await library.saveMarkdown(draft.text, kind: kind, editing: draft.original)
                    if documentDrafts[kind]?.text == draft.text {
                        documentDrafts[kind] = nil
                        scheduleDocumentLearning(kind)
                    } else if let meeting {
                        documentDrafts[kind]?.original = meeting
                    }
                } catch {
                    documentDrafts[kind]?.failure = error.localizedDescription
                }
            }
        }
    }

    @ObservationIgnored private var documentBaselines: [MeetingDocumentKind: String] = [:]
    @ObservationIgnored private var documentLearning: [MeetingDocumentKind: Task<Void, Never>] = [:]
    /// How long typing in a document must pause before its corrections are learned and carried elsewhere.
    @ObservationIgnored var documentLearningDelay: Duration = .seconds(1.5)

    /// Once the user stops typing, the words they corrected in the document are fixed everywhere else too.
    private func scheduleDocumentLearning(_ kind: MeetingDocumentKind) {
        documentLearning[kind]?.cancel()
        documentLearning[kind] = Task {
            try? await Task.sleep(for: documentLearningDelay)
            // A draft saved meanwhile schedules its own learning.
            guard !Task.isCancelled, documentDrafts[kind] == nil, let baseline = documentBaselines[kind] else { return }
            guard let saved = meeting?.editedMarkdown(kind),
                  let passage = VocabularyLearning.changedPassage(from: baseline, to: saved) else {
                documentBaselines[kind] = nil
                return
            }
            let revision = UUID()
            correctionRevisions[.document(kind)] = revision
            await learnAndPropagate(from: passage.old, to: passage.new, target: .document(kind), savedText: saved, revision: revision)
            // Typing again cancels this; the next pause then compares against the same baseline, so
            // this burst's correction is not lost.
            if !Task.isCancelled { documentBaselines[kind] = nil }
        }
    }

    public func saveDocument(_ text: String, kind: MeetingDocumentKind, editing original: Meeting) async throws {
        guard canEditSpeakers else { throw TranscriptEditError.meetingIsProcessing }
        meeting = try await library.saveMarkdown(text, kind: kind, editing: original)
    }

    public func export(_ view: TranscriptView, as format: ExportFormat, includeTranslation: Bool = false) -> String? {
        if let kind = view.document, let draft = documentDrafts[kind] {
            return format == .markdown ? draft.text : MeetingMarkdown.attributed(draft.text).string
        }
        guard let presentation else { return nil }
        if view == .summary, format == .markdown, presentation.meeting.summaryMarkdown == nil,
           let summary = presentation.summary {
            let rows = visibleActionItems(summary.actionItems)
            return presentation.documentMarkdown(.summary, actionItems: rows, completed: Set(rows.filter(isDone).map(\.id)))
        }
        return presentation.export(view, as: format, includeTranslation: includeTranslation)
    }

    /// SubRip text; nil for the views that are not a timed transcript.
    public func subtitles(_ view: TranscriptView, includeTranslation: Bool = false) -> String? {
        guard let meeting, let presentation else { return nil }
        let headings = includeTranslation ? presentation.translationHeadings(view) : [:]
        if !headings.isEmpty {
            let rows: [(TimeRange, String, String, String?)]
            if view == .raw {
                rows = presentation.raw.map { (TimeRange(start: $0.start, end: $0.end), $0.speakerName, $0.text, headings[$0.id.rawValue]) }
            } else {
                rows = (presentation.cleaned ?? []).compactMap { row in
                    guard let start = row.jump?.time, let end = row.end else { return nil }
                    let text = headings[row.id].map { translated in
                        TranscriptTranslation.pairs(original: row.text, translated: translated)
                            .map { $0.translated + "\n" + $0.original }.joined(separator: "\n")
                    } ?? row.text
                    return (TimeRange(start: start, end: end), row.speakerName ?? "", text, nil)
                }
            }
            return Subtitles.bilingual(rows)
        }
        if view == .raw {
            return Subtitles.srt(lines: presentation.raw.map {
                (TimeRange(start: $0.start, end: $0.end), $0.speakerName, $0.text)
            })
        }
        return Subtitles.srt(meeting, view: view, name: presentation.speakerName)
    }

    /// Corrects one line of the raw transcript and learns the term the correction introduced.
    public func edit(_ utterance: UtteranceID, to text: String) async {
        guard let old = meeting?.utterance(utterance)?.text else { return }
        await editTranscript(from: old, to: text, target: .raw(utterance)) { try await $0.edit(utterance, in: self.id, to: text) }
    }

    /// `row` is a row of `presentation.cleaned`.
    public func editCleaned(_ row: SourcedRow, to text: String) async {
        guard let index = presentation?.cleaned?.firstIndex(where: { $0.id == row.id }) else { return }
        await editTranscript(from: row.text, to: text, target: .cleaned(index)) { try await $0.editCleaned(paragraph: index, in: self.id, to: text) }
    }

    /// A cleaned paragraph rewritten the way `instruction` asks, for the user to review and save.
    public func rewrite(_ text: String, instruction: String) async throws -> String {
        try await HostedRequestGroup.$current.withValue(UUID()) {
            try await queue.rewrite(text, instruction: instruction)
        }
    }

    public func rename(to title: String) async {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let old = meeting?.metadata.title, !title.isEmpty, title != old else { return }
        await editTranscript(from: old, to: title, target: .title) { try await $0.rename(self.id, to: title) }
    }

    private enum CorrectionTarget: Hashable {
        case raw(UtteranceID)
        case cleaned(Int)
        case title
        case document(MeetingDocumentKind)

        func text(in meeting: Meeting) -> String? {
            switch self {
            case .title: return meeting.metadata.title
            case .document(let kind): return meeting.editedMarkdown(kind)
            case .raw(let id): return meeting.utterance(id)?.text
            case .cleaned(let index):
                guard let paragraphs = meeting.outputs.cleaned?.paragraphs, paragraphs.indices.contains(index) else { return nil }
                return paragraphs[index].text
            }
        }
    }

    private func editTranscript(from old: String, to new: String, target: CorrectionTarget? = nil, _ change: (TranscriptEditing) async throws -> Meeting) async {
        guard canEditSpeakers else { return }
        let revision = UUID()
        if let target { correctionRevisions[target] = revision }
        do {
            meeting = try await change(TranscriptEditing(library: library))
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        guard let target, let saved = meeting, let savedText = target.text(in: saved), !old.isEmpty, old != new else { return }
        await learnAndPropagate(from: old, to: new, target: target, savedText: savedText, revision: revision)
    }

    /// Learns the terms `old` → `new` corrected and fixes the same misheard terms everywhere else in the
    /// meeting, unless `target` changed again while the model was answering.
    private func learnAndPropagate(from old: String, to new: String, target: CorrectionTarget, savedText: String, revision: UUID) async {
        // The edit is already durable. A model failure must not undo it or turn into a save error.
        guard let corrections = try? await queue.vocabularyCorrections(from: old, to: new),
              let current = try? await library.meeting(id),
              target.text(in: current) == savedText,
              correctionRevisions[target] == revision, !Task.isCancelled else { return }
        let validated = VocabularyLearning.validated(corrections, from: old, to: new)
        var terms: [String] = []
        for term in validated.map(\.correct) where !terms.contains(term) { terms.append(term) }
        let learned = terms.filter { learn($0) }
        defer { post(.learned, terms: learned, undo: .learned(learned)) }
        guard !validated.isEmpty, canEditSpeakers else { return }
        do {
            let propagation = try await TranscriptEditing(library: library)
                .propagate(validated, in: id, leaving: Set(documentDrafts.keys))
            replaceMeeting(current, with: propagation.meeting)
            if propagation.meeting != current { post(.synced, terms: terms, undo: .synced(propagation)) }
        } catch TranscriptEditError.meetingIsProcessing {
            // Processing started after the user's edit was saved; that edit stands on its own.
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Shows `new`, a version of the meeting saved by carrying or taking back a correction.
    private func replaceMeeting(_ old: Meeting, with new: Meeting) {
        carryActionItemState(from: old, to: new)
        meeting = new
        // A draft begun meanwhile was based on the older document; the user's words win.
        for kind in documentDrafts.keys {
            documentDrafts[kind]?.original = new
            documentDrafts[kind]?.failure = nil
        }
        if !documentDrafts.isEmpty { writePendingDocuments() }
    }

    private enum NoticeUndo {
        case synced(TermPropagation)
        case learned([String])
    }

    private func post(_ kind: EditNotice.Kind, terms: [String], undo: NoticeUndo) {
        guard !terms.isEmpty else { return }
        let notice = EditNotice(kind: kind, terms: terms)
        notices.append(notice)
        undos[notice.id] = undo
        expire(notice.id, after: noticeDuration)
    }

    private func expire(_ id: UUID, after delay: Duration) {
        Task {
            try? await Task.sleep(for: delay)
            guard !noticesHeld else { expiredNotices.insert(id); return }
            notices.removeAll { $0.id == id }
            undos[id] = nil
        }
    }

    public func holdNotices(_ held: Bool) {
        noticesHeld = held
        guard !held else { return }
        for id in expiredNotices { expire(id, after: noticeDuration / 3) }
        expiredNotices = []
    }

    /// Takes back what `notice` announced: the other places go back to their old wording, or the
    /// term leaves the vocabulary and is not learned again.
    public func undo(_ notice: EditNotice) async {
        notices.removeAll { $0.id == notice.id }
        guard let undo = undos.removeValue(forKey: notice.id) else { return }
        switch undo {
        case .learned(let terms):
            for term in terms { unlearn(term) }
        case .synced(let propagation):
            guard canEditSpeakers else { return }
            do {
                let current = try await library.meeting(id)
                let reverted = try await TranscriptEditing(library: library).revert(propagation, in: id)
                replaceMeeting(current, with: reverted)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func carryActionItemState(from old: Meeting, to new: Meeting) {
        guard let todos, let before = old.outputs.summary?.actionItems, let after = new.outputs.summary?.actionItems,
              before.count == after.count else { return }
        for index in before.indices where before[index] != after[index] {
            let oldPrint = AssistantTaskRef.fingerprint(before[index]), newPrint = AssistantTaskRef.fingerprint(after[index])
            todos.carry(TodoStatus.id(meeting: id, index: index),
                        marksFrom: AssistantTaskRef.markKey(in: old, at: index, fingerprint: oldPrint),
                        to: AssistantTaskRef.markKey(in: new, at: index, fingerprint: newPrint),
                        anchor: newPrint, replacing: oldPrint)
        }
    }

    public func dismissError() { errorMessage = nil }

    private func edit(_ change: (SpeakerEditing) async throws -> Meeting) async {
        guard canEditSpeakers else { return }
        isEditingSpeakers = true
        defer { isEditingSpeakers = false }
        do {
            meeting = try await change(SpeakerEditing(library: library, voiceprints: voiceprints))
            errorMessage = nil
        } catch {
            errorMessage = String(describing: error)
        }
        await load()
    }
}

/// A correction reaching past the line the user edited: the term was fixed elsewhere in the meeting,
/// or added to the vocabulary.
public struct EditNotice: Identifiable, Equatable, Sendable {
    public enum Kind: Sendable { case synced, learned }
    public let id = UUID()
    public let kind: Kind
    public let terms: [String]
}
