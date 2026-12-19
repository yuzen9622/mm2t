import Foundation
import MM2TCore
import MM2TProviders

/// A room has one observer. Explicit requests preempt planning, but never interrupt a commit.
@MainActor
final class LiveRoomAgent {
    typealias Read = () async throws -> CollabRoomComponents
    typealias Write = (CollabOpBatch) async throws -> CollabOpsResult
    typealias Activity = @MainActor @Sendable (String) async -> Void
    private let read: Read
    private let write: Write
    private let activity: Activity
    var updateObservation: ((Bool) -> Void)?
    var onStep: ((String?) -> Void)?
    private let build: () throws -> LLMBuild
    private var timer: Task<Void, Never>?
    private var observation: Task<Void, Never>?
    private var pending: [String] = []
    private var recent: [String] = []
    private var comments: [String] = []
    private var lastChanges: [String] = []
    private var suspensions = 0
    private var enabled = true
    private var urgentTimer = false
    private var generation = 0
    private var failures = 0
    private var committing = false
    private var stopped = false
    private var lastReview: ContinuousClock.Instant?
    private var ready = false
    private let delay: Duration

    init(delay: Duration = .seconds(30), read: @escaping Read, write: @escaping Write,
         activity: @escaping Activity, build: @escaping () throws -> LLMBuild) {
        self.delay = delay
        self.read = read
        self.write = write
        self.activity = activity
        self.build = build
    }

    /// Keep conversational questions on the streaming path. Ambiguous follow-ups go to the planner.
    static func readOnlyQuestion(_ question: String) -> Bool {
        let text = question.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if text.firstMatch(of: /白板|文件|甘特|待辦|投票|留言|卡片|創建|連到|連起|連在|連接|相連|連線|連回|箭頭|串起|connect|link|arrow|任務|改|畫|寫|補|移|建立|新增|刪|調整|更新|board|document|gantt|todo|poll|comment|task|card|edit|change|make|add|put|move|update|create|delete|write|draw|replace|rename|assign|set\s/) != nil { return false }
        return text.hasSuffix("?") || text.hasSuffix("？") || text.firstMatch(of: /什麼|怎麼|為什麼|何時|哪裡|誰|幾點|多少|嗎$/) != nil
    }

    func control(_ input: String) -> String? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = text.wholeMatch(of: /(?:請|幫我|請幫我)?(開始|開啟|暫停|恢復|繼續|停止|取消)(?:持續|自動|即時|背景)(?:整理|更新)(?:白板|工作空間|逐字稿)?[。！!]*/) else { return nil }
        let enabled = ["開始","開啟","恢復","繼續"].contains(String(match.1))
        setEnabled(enabled)
        updateObservation?(enabled)
        return enabled ? "已啟用持續整理，從下一段定稿開始。" : match.1 == "暫停" ? "已暫停持續整理。" : "已停止持續整理。"
    }

    func stop() {
        stopped = true
        timer?.cancel()
        observation?.cancel()
        pending.removeAll()
    }

    func pauseForCommand() {
        suspensions += 1
        if !committing { observation?.cancel() }
    }

    func resume() {
        suspensions -= 1
        schedule()
    }

    func setEnabled(_ value: Bool) {
        guard enabled != value else { return }
        enabled = value
        generation += 1
        timer?.cancel()
        timer = nil
        ready = false
        pending.removeAll()
        recent.removeAll()
        if !committing { observation?.cancel() }
        if !value { Task { await activity("paused") } }
    }

    func observe(_ text: String) {
        guard enabled, !stopped, !text.isEmpty else { return }
        pending.append(text)
        // Bound the backlog even while the model or network is unavailable.
        if pending.count > 100 { pending.removeFirst() }
        schedule()
    }

    private func schedule() {
        guard enabled, !stopped, suspensions == 0, observation == nil, !pending.isEmpty else { return }
        if ready {
            ready = false
            let epoch = generation
            let lines = pending
            pending.removeAll()
            lastReview = .now
            observation = Task { [weak self] in
                guard let self else { return }
                defer {
                    observation = nil
                    schedule()
                }
                do {
                    try Task.checkCancellation()
                    guard case .ready(let llm) = try build() else { throw CollabModelWork.Failure.modelNotConfigured }
                    let provider = await llm.forGeneration()
                    let id = UUID()
                    _ = try await HostedRequestGroup.$current.withValue(id) {
                        try await run(id: id, question: nil, captions: lines.joined(separator: "\n"),
                                      context: recent.joined(separator: "\n"), provider: provider)
                    }
                    failures = 0
                    if generation == epoch { recent = Array((recent + lines).suffix(12)) }
                } catch let error where Task.isCancelled || error is CancellationError {
                    if !stopped && generation == epoch { pending = Array((lines + pending).suffix(100)) }
                } catch {
                    failures = min(4, failures + 1)
                    await activity("failed")
                }
            }
            return
        }
        // Advance a scheduled review for a short correction, without continually resetting the timer.
        let urgent = pending.suffix(3).contains {
            $0.lowercased().firstMatch(of: /白板|卡片|創建|連到|連起|連在|連接|相連|連線|連回|箭頭|串起|connect|link|arrow|留言|改成|改為|改到|修正|更正|決定|確定|定案|負責|更新|新增|補上|記下|待辦|board|comment|change|update|decided|assigned|deadline/) != nil
        }
        guard timer == nil || (urgent && !urgentTimer) else { return }
        timer?.cancel()
        urgentTimer = urgent
        let elapsed = lastReview?.duration(to: .now) ?? delay
        let interval = failures > 0 ? delay * failures : (urgent ? min(delay, .seconds(3)) : delay)
        let wait = max(min(delay, .milliseconds(1200)), interval - elapsed)
        timer = Task { [weak self] in
            do { try await Task.sleep(for: wait) } catch { return }
            self?.timer = nil
            self?.ready = true
            self?.schedule()
        }
    }

    func request(id: UUID, question: String, context: String, provider: any LLMProvider) async throws -> String {
        pauseForCommand()
        defer { resume() }
        await observation?.value
        do {
            return try await run(id: id, question: question, captions: "", context: context, provider: provider)
        } catch {
            if !stopped { await activity(Task.isCancelled ? "paused" : "failed") }
            throw error
        }
    }

    private func run(id: UUID, question: String?, captions: String, context: String, provider: any LLMProvider) async throws -> String {
        let observing = question == nil
        let system = CollabPrompts.roomAgent(observing: observing)
        let limit = (provider as? any AssistantInputLimiting)?.assistantInputLimit ?? 54000
        var completed: [String] = []
        var awaitingLinks = false
        var posted = Set<String>()
        var attempted = Set<String>()
        var correction: String?
        var batchID = id
        let english = question?.allSatisfy(\.isASCII) == true
        let epoch = generation
        onStep?(nil)
        func checkActive() throws {
            try Task.checkCancellation()
            guard !stopped, !observing || (generation == epoch && suspensions == 0 && enabled) else { throw CancellationError() }
        }
        func summary(_ tail: String? = nil) -> String {
            (completed + [tail].compactMap { $0 }).joined(separator: "\n")
        }
        do {
            try checkActive()
            async let progress: Void = activity("reviewing")
            var snapshot = try await read()
            await progress
            for round in 1...6 {
                try checkActive()
                guard snapshot.status == .live else { throw CollabError.roomEnded }
                guard let version = snapshot.version else { throw CollabError.server(status: 409) }
                let components = snapshot.components.filter { !$0.building && $0.kind != .experimental }
                let input = try await Self.input(components, question: question, context: context, captions: captions,
                                                 comments: comments, lastChanges: lastChanges, completed: completed,
                                                 correction: correction, limit: limit)
                try checkActive()
                var result = ""
                for try await part in provider.streamText(system: system, input: input) {
                    try checkActive()
                    result += part
                    guard result.utf8.count <= 262144 else { throw CollabError.invalidBatch }
                }
                try checkActive()
                let plan: RoomAgentPlan
                do {
                    plan = try RoomAgentPlan(result, components: components, question: question, captions: captions, continuing: !completed.isEmpty)
                } catch {
                    guard correction == nil, round < 6 else { throw error }
                    correction = "上次格式或目標無效，未寫入。重新核對 id 及操作格式，若無法確定請追問或略過。"
                    snapshot = try await read()
                    continue
                }
                let comment = plan.comment.flatMap { posted.contains($0) || (observing && comments.contains($0)) ? nil : $0 }
                let writesLinks = plan.ops.contains { if case .upsertItem(_, .edges, _) = $0 { true } else { false } }
                if awaitingLinks && !writesLinks && !plan.more {
                    await activity("unchanged")
                    return summary(plan.answer ?? (english ? "Links unconfirmed. Which cards should I connect?" : "尚未確認連線。請指定要連接的起點與終點。"))
                }
                guard !plan.ops.isEmpty || comment != nil else {
                    if plan.more { throw CollabModelWork.Failure.invalidOutput }
                    await activity("unchanged")
                    if !completed.isEmpty { return summary(plan.answer.map { String($0.prefix(500)) }) }
                    return plan.answer ?? (english ? "No changes needed." : "沒有需要更新的內容。")
                }
                guard !attempted.contains(result) else { throw CollabModelWork.Failure.invalidOutput }
                let batch = CollabOpBatch(plan.ops, batchId: batchID, version: version, comment: comment)
                await activity("saving")
                try checkActive()
                do {
                    committing = true
                    defer { committing = false }
                    let receipt: CollabOpsResult
                    do { receipt = try await write(batch) }
                    catch CollabError.unreachable {
                        try checkActive()
                        receipt = try await write(batch)
                    }
                    guard receipt.applied == plan.ops.count else { throw CollabError.invalidBatch }
                } catch CollabError.server(let status) where (status == 409 || status == 400) && correction == nil && round < 6 {
                    correction = status == 409 ? "其他人剛編輯過，請依新版本重新判斷，保留其他人的變更。" : "伺服器拒絕操作，請修正無效的欄位、項目或關聯。"
                    try checkActive()
                    snapshot = try await read()
                    continue
                }
                if let comment {
                    posted.insert(comment)
                    comments = Array((comments + [comment]).suffix(12))
                }
                try checkActive()
                snapshot = try await read()
                try checkActive()
                guard plan.matches(snapshot.components) else {
                    await activity("failed")
                    return summary(english ? "Readback failed. Stopped." : "無法核對這一步的儲存結果，已停止。請檢查工作空間。")
                }
                let message = String(plan.receipt(comment: comment).prefix(800))
                lastChanges = Array((lastChanges + [String(message.prefix(500))]).suffix(4))
                attempted.insert(result)
                let numbered = plan.more || !completed.isEmpty ? "\(completed.count + 1). " + message : message
                completed.append(numbered)
                onStep?(numbered)
                if plan.deferredLinks { awaitingLinks = true }
                if writesLinks { awaitingLinks = false }
                guard plan.more else {
                    await activity("saved")
                    return summary()
                }
                guard round < 6 else {
                    await activity("failed")
                    return summary(english ? "Step limit reached. Remaining work paused." : "已達本次處理上限，剩餘步驟已暫停。")
                }
                correction = nil
                batchID = UUID()
                await activity("reviewing")
            }
            throw CollabModelWork.Failure.invalidOutput
        } catch {
            if stopped || Task.isCancelled || error is CancellationError || completed.isEmpty { throw error }
            await activity("failed")
            return summary(english ? "Stopped. Check the workspace before continuing." : "後續操作或結果核對未完成，已停止。請檢查白板。")
        }
    }

    @concurrent private static func input(_ components: [CollabComponent], question: String?, context: String, captions: String,
                                          comments: [String], lastChanges: [String], completed: [String], correction: String?, limit: Int) async throws -> String {
        var fields: [String: CollabJSON] = [
            "date": .string(Date.now.formatted(.iso8601)), "timeZone": .string(TimeZone.current.identifier),
            "completedSteps": .array(completed.map { .string(String($0.prefix(250))) }),
            "recentChanges": .array(lastChanges.map(CollabJSON.string)),
            "recentComments": .array(comments.suffix(4).map { .string(String($0.prefix(400))) }),
            "newCaptions": .string(String(captions.suffix(6000))),
        ]
        if let question { fields["question"] = .string(question) }
        if let correction { fields["correction"] = .string(correction) }
        var remaining = limit - (try CollabPrompts.input(fields)).count - 256
        var workspace: [CollabJSON] = []
        for component in components.sorted(by: { $0.kind == .whiteboard && $1.kind != .whiteboard }) {
            let detail = CollabModelWork.promptFields(component)
            let size = try CollabPrompts.input(detail).count
            if size <= remaining - min(1500, limit / 4) {
                workspace.append(.object(detail))
                remaining -= size + 1
            } else {
                let summary = detail.filter { ["id", "title", "kind"].contains($0.key) }
                let size = try CollabPrompts.input(summary).count
                guard size <= remaining else { break }
                workspace.append(.object(summary.merging(["incomplete": .bool(true)]) { _, v in v }))
                remaining -= size + 20
            }
        }
        fields["workspace"] = .array(workspace)
        fields["context"] = .string(String(context.suffix(max(0, remaining))))
        return try CollabPrompts.input(fields)
    }
}
