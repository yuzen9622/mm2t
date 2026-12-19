import Foundation
import MM2TCore
import MM2TProviders
import Observation

@MainActor @Observable
public final class LiveAssistant {
    public struct Turn: Identifiable, Equatable {
        fileprivate let value: RoomTurn
        public var id: UUID { value.id }
        public var author: String { value.author }
        public var question: String { value.question }
        public var answer: String? { value.answer }
        public var failed: Bool { value.failed }
    }

    public let timeline = AssistantTimeline()
    public var isRunning: Bool { generation != nil }
    public private(set) var turns: [Turn] = []
    public var draft = ""
    public private(set) var sending = false
    public private(set) var sendFailed = false
    public private(set) var offline = false
    public private(set) var ready = true
    public private(set) var needsModel = false
    public private(set) var providerError: ProviderError?
    public internal(set) var agentStep: String?
    public internal(set) var agentStage: String?
    public var shared: Bool { room != nil }
    public var canSend: Bool {
        ready && !sending && !offline && (shared || generation == nil) &&
        !question.isEmpty && question.utf16.count <= 2000
    }
    private var question: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var room: String?
    private var generation: Task<Void, Never>?
    @ObservationIgnored private var polling: Task<Void, Never>?
    @ObservationIgnored private var pollDelay: Task<Void, Never>?
    @ObservationIgnored private var submission: Task<Void, Never>?
    @ObservationIgnored private var enqueue: ((UUID, String) async throws -> Void)?
    @ObservationIgnored private var retry: (id: UUID, question: String)?
    typealias PrivateOperation = @MainActor (UUID, String) async throws -> String
    @ObservationIgnored private var operation: PrivateOperation?
    @ObservationIgnored private var completed: RoomTurn?
    @ObservationIgnored private var preview: ((UUID, String) async throws -> Void)?
    @ObservationIgnored var agent: LiveRoomAgent?
    @ObservationIgnored var context: () -> String = { "" }

    /// A line typed in a meeting's chat, with Mbot's reply when it answered one.
    public struct MeetingTurn: Sendable {
        public let key: String
        public let author: String
        public let text: String
        public let reply: String?
        public let at: Date
        public init(key: String, author: String, text: String, reply: String?, at: Date) {
            self.key = key; self.author = author; self.text = text; self.reply = reply; self.at = at
        }
    }

    @ObservationIgnored private var meetingTurns: [String: UUID] = [:]

    /// Shows the meeting's chat in this thread: each line as its author's question, Mbot's reply as the answer.
    /// New lines go at the end, so an answer being written here keeps its place.
    public func showMeeting(_ items: [MeetingTurn]) {
        for item in items.sorted(by: { $0.at < $1.at }) {
            let answer = item.reply ?? ""
            if let id = meetingTurns[item.key], let index = timeline.turns.firstIndex(where: { $0.id == id }) {
                guard timeline.turns[index].answer.text != answer else { continue }
                timeline.turns[index].answer = AssistantBatcher()
                timeline.turns[index].answer.append(answer)
                timeline.turns[index].answer.flush(at: Date(), force: true)
                continue
            }
            let id = UUID()
            meetingTurns[item.key] = id
            var turn = AssistantTurn(id: id, author: item.author, question: item.text)
            turn.createdAt = item.at
            if !answer.isEmpty {
                turn.answer.append(answer)
                turn.answer.flush(at: Date(), force: true)
            }
            turn.state = .finished
            turn.activityExpanded = false
            timeline.turns.append(turn)
        }
    }

    public func stopAnswer() {
        guard generation != nil else { return }
        generation?.cancel()
        if let index = timeline.turns.firstIndex(where: { $0.state == .running }) {
            timeline.stop(at: index)
        }
    }

    public func retryLast(ask: () -> Void) {
        guard ready, !sending, !offline, !isRunning, let last = turns.last else { return }
        if !shared {
            turns.removeLast()
            timeline.turns.removeAll { $0.id == last.id }
            if operation != nil && last.failed { retry = (last.id, last.question) }
        }
        let saved = draft
        draft = last.question
        ask()
        if !saved.isEmpty { draft = saved }
    }

    func stop() {
        agent?.stop()
        polling?.cancel()
        pollDelay?.cancel()
        stopAnswer()
        submission?.cancel()
        ready = false
    }

    func send() {
        guard canSend, let enqueue else { return }
        let text = question
        let id = retry.flatMap { $0.question == text ? $0.id : nil } ?? UUID()
        sendFailed = false
        sending = true
        submission = Task {
            defer { sending = false }
            do {
                try await enqueue(id, text)
                retry = nil
                if !Task.isCancelled && question == text { draft = "" }
            } catch {
                retry = (id, text)
                sendFailed = true
            }
        }
    }

    func askPrivately(operation: PrivateOperation? = nil, build: @escaping () throws -> LLMBuild) {
        guard canSend, !shared else { return }
        self.operation = operation
        let id = retry.flatMap { $0.question == question ? $0.id : nil } ?? UUID()
        retry = nil
        let value = RoomTurn(id: id, author: "", question: question)
        draft = ""
        turns.append(Turn(value: value))
        timeline.turns.append(AssistantTurn(id: value.id, question: value.question))
        generation = Task {
            defer { generation = nil }
            let reply = await answer(value, build: build)
            guard ready else { return }
            turns[turns.count - 1] = Turn(value: reply)
        }
    }

    func connect(room: String, owner: String, service: CollabService, build: @escaping () throws -> LLMBuild) {
        self.room = room
        ready = false
        enqueue = { try await service.ask(in: room, owner: owner, id: $0, question: $1) }
        preview = { try await service.preview(in: room, owner: owner, id: $0, text: $1) }
        polling = Task { [weak self] in
            var revision = -1
            while !Task.isCancelled {
                do {
                    if let reply = self?.completed {
                        try await service.reply(in: room, owner: owner, turn: reply)
                        self?.completed = nil
                    }
                    let idle = revision >= 0 && self?.generation == nil && self?.completed == nil
                    let snapshot = try await service.syncChat(in: room, owner: owner, revision: revision, wait: idle)
                    guard !Task.isCancelled, let self else { return }
                    offline = false
                    ready = true
                    revision = snapshot.revision
                    if let values = snapshot.turns {
                        merge(values)
                        if generation == nil, completed == nil,
                           let next = values.first(where: { !$0.failed && $0.stopped != true && $0.answer == nil }) {
                            generation = Task {
                                completed = await answer(next, build: build)
                                generation = nil
                                pollDelay?.cancel()
                            }
                        }
                    }
                    if generation == nil { continue }
                } catch {
                    self?.offline = true
                    if error as? CollabError == .roomEnded {
                        self?.stop()
                        return
                    }
                }
                guard !Task.isCancelled else { return }
                let delay = self?.offline == true ? 5 : 1
                let timer = Task<Void, Never> { try? await Task.sleep(for: .seconds(delay)) }
                self?.pollDelay = timer
                await timer.value
                self?.pollDelay = nil
            }
        }
    }

    // The server owns ordering. Keep presentation state and the in-flight batch when a new
    // participant queues a question, or when our own finished answer is acknowledged.
    private func merge(_ values: [RoomTurn]) {
        let previous = Dictionary(uniqueKeysWithValues: timeline.turns.map { ($0.id, $0) })
        turns = values.map(Turn.init)
        timeline.turns = values.map { value in
            var turn = previous[value.id] ?? AssistantTurn(id: value.id, author: value.author, question: value.question)
            guard turn.state == .running, value.failed || value.answer != nil || value.stopped == true else { return turn }
            if let seconds = value.thoughtSeconds {
                turn.steps.append(.init(id: UUID(), kind: .plan, duration: Double(seconds), state: .done))
            }
            if let read = value.readTranscript {
                turn.steps.append(.init(id: UUID(), kind: .read, result: .init(count: read ? 1 : 0), state: .done))
            }
            if let text = value.answer {
                turn.answer = AssistantBatcher()
                turn.answer.append(text)
                turn.answer.flush(at: Date(), force: true)
            }
            turn.state = value.stopped == true ? .stopped : value.failed ? .failed(String(localized: "Couldn’t answer this question.")) : .finished
            turn.activityExpanded = false
            return turn
        }
        if previous.isEmpty { timeline.scroll = .opening(timeline.turns) }
    }

    private func answer(_ turn: RoomTurn, build: () throws -> LLMBuild) async -> RoomTurn {
        var reply = turn
        reply.failed = true
        guard let index = timeline.turns.firstIndex(where: { $0.id == turn.id }) else { return reply }
        timeline.scroll = index == 0 ? .top : .init(holding: turn.id)
        let started = Date()
        let updates = preview.map { publish in
            Task {
                var sent = ""
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                    guard timeline.turns.indices.contains(index), timeline.turns[index].id == turn.id else { return }
                    let text = timeline.turns[index].answer.text
                    if text != sent {
                        do { try await publish(turn.id, text); sent = text }
                        catch { /* A later preview or the final answer supersedes this one. */ }
                    }
                }
            }
        }
        defer { updates?.cancel() }
        needsModel = false
        providerError = nil
        do {
            try Task.checkCancellation()
            if turn.host == true, let control = agent?.control(turn.question) {
                timeline.receive(.answerDelta(control), at: index)
                timeline.receive(.finished(sources: []), at: index)
                reply.answer = control
                reply.failed = false
                return reply
            }
            if !shared, let operation {
                timeline.receive(.planStarted, at: index)
                let text = try await operation(turn.id, turn.question)
                try Task.checkCancellation()
                timeline.receive(.planFinished(reasoning: "", duration: Date().timeIntervalSince(started)), at: index)
                timeline.receive(.answerDelta(text), at: index)
                timeline.receive(.finished(sources: []), at: index)
                reply.answer = text
                reply.failed = false
                return reply
            }
            guard case .ready(let llm) = try build() else {
                needsModel = true
                timeline.turns[index].state = .needsSetup
                return reply
            }
            timeline.receive(.planStarted, at: index)
            let provider = await llm.forGeneration()
            try Task.checkCancellation()
            let read = UUID()
            timeline.receive(.toolStarted(id: read, kind: .read, arguments: .init()), at: index)
            let limit = (provider as? any AssistantInputLimiting)?.assistantInputLimit ?? 54000
            var remaining = max(0, limit - turn.question.count - 512)
            var history: [(question: String, answer: String)] = []
            for previous in turns.prefix(while: { $0.id != turn.id }).reversed() {
                guard !previous.failed, previous.value.stopped != true, let answer = previous.answer else { continue }
                let excerpt = String(answer.prefix(1500))
                let size = previous.question.count + excerpt.count + 48
                guard history.count < 8, remaining - size >= min(2000, limit / 3) else { break }
                remaining -= size
                history.append((previous.question, excerpt))
            }
            let transcript = String(context().suffix(min(24000, remaining)))
            reply.readTranscript = !transcript.isEmpty
            timeline.receive(.toolFinished(id: read, summary: .init(count: transcript.isEmpty ? 0 : 1)), at: index)
            var text = ""
            let input = AssistantGeneration.liveInput(transcript: transcript, history: history.reversed(), question: turn.question)
            let stream: AsyncThrowingStream<String, Error>
            if turn.host == true, let agent, !LiveRoomAgent.readOnlyQuestion(turn.question) {
                let message = try await HostedRequestGroup.$current.withValue(UUID()) {
                    try await agent.request(id: turn.id, question: turn.question, context: input, provider: provider)
                }
                stream = AsyncThrowingStream { $0.yield(message); $0.finish() }
            } else {
                let rules = shared && turn.host != true ? "\n只能回答問題。若要求改工作空間或留言，請說明需要由主持人提出，禁止聲稱已修改。" : ""
                stream = HostedRequestGroup.$current.withValue(UUID()) {
                    provider.streamText(system: AssistantGeneration.livePrompt + rules, input: input)
                }
            }
            for try await chunk in stream {
                try Task.checkCancellation()
                guard !chunk.isEmpty else { continue }
                if text.isEmpty {
                    let duration = max(0, Date().timeIntervalSince(started))
                    reply.thoughtSeconds = Int(duration.rounded())
                    timeline.receive(.planFinished(reasoning: "", duration: duration), at: index)
                }
                text += chunk
                guard text.utf16.count <= 16000 else { throw CollabModelWork.Failure.invalidOutput }
                timeline.receive(.answerDelta(chunk), at: index)
            }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            try Task.checkCancellation()
            guard !text.isEmpty else { throw CollabModelWork.Failure.invalidOutput }
            timeline.receive(.finished(sources: []), at: index)
            reply.answer = text
            reply.failed = false
        } catch where Task.isCancelled {
            reply.failed = false
            reply.stopped = true
            let partial = timeline.turns[index].answer.text.trimmingCharacters(in: .whitespacesAndNewlines)
            reply.answer = partial.isEmpty ? nil : partial
        } catch {
            providerError = error as? ProviderError
            let reason = providerError?.description ?? String(localized: "Couldn’t answer this question.")
            timeline.receive(.failed(reason: reason), at: index)
        }
        return reply
    }
}
