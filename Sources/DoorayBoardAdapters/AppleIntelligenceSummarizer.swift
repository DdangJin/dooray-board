import DoorayBoardCore
import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

#if canImport(FoundationModels)
@available(macOS 26.0, *)
@Generable
private struct GeneratedCardSummary {
    @Guide(description: "핵심 업무 내용이나 이슈를 한국어 한 문장(최대 75자)으로 객관적이고 간결하게 요약")
    var summary: String

    @Guide(description: """
        아직 남은 명시적 요청 중 가장 최근 행동 하나(답장 필요, 확인 요청, 승인 요청, 장애 대응)를 선택하세요.
        단순 공지는 일정 공유 또는 참고입니다. 확정한 기존 일정의 변경만 일정 변경, 조치가 끝났다는 명시적 보고만 완료입니다.
        미확정 질문·제안·예정 또는 불분명한 경우 반드시 빈 문자열을 반환하세요.
        """)
    var actionTag: String
}
#endif

/// Optional on-device summarization backed by Apple Intelligence (`FoundationModels`) on macOS 26+.
/// Uses a priority-ordered single-worker queue, 15s inference timeout, Low Power / thermal guards,
/// structured `@Generable` output with action tags, standby session prewarming, and per-card cancellation.
public final class AppleIntelligenceSummarizer: MessageSummarizerPort, @unchecked Sendable {
    public struct InferenceRequest: Sendable {
        public let cardId: UUID
        public let fingerprint: String
        public let card: ChannelCard
        public let prompt: String
        public let compactPrompt: String
        public let isBotAlert: Bool
        public let priority: PriorityTier
        fileprivate let includeCompactAttachments: Bool
    }

    private struct PendingEntry {
        let card: ChannelCard
        let priority: PriorityTier
        let includeCompactAttachments: Bool
        let fingerprint: String
        let enqueuedAt: TimeInterval
        let readyAt: TimeInterval
        var completions: [@Sendable (_ cardId: UUID, _ fingerprint: String, _ outcome: CardSummaryOutcome) -> Void]
    }

    private final class StandbySessionBox: @unchecked Sendable {
        let value: AnyObject
        init(_ value: AnyObject) { self.value = value }
    }

    private final class TimeoutRaceState<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Value, any Error>?
        private var resolved = false
        private var pendingResult: Result<Value, any Error>?
        private var tasks: [Task<Void, Never>] = []

        func install(continuation: CheckedContinuation<Value, any Error>, tasks: [Task<Void, Never>]) {
            var tasksToCancel: [Task<Void, Never>] = []
            var immediateResult: Result<Value, any Error>?
            lock.lock()
            if resolved {
                tasksToCancel = tasks
                immediateResult = pendingResult
                pendingResult = nil
            } else {
                self.continuation = continuation
                self.tasks = tasks
            }
            lock.unlock()
            for t in tasksToCancel { t.cancel() }
            if let immediateResult {
                continuation.resume(with: immediateResult)
            }
        }

        func resolve(_ result: Result<Value, any Error>) {
            var cont: CheckedContinuation<Value, any Error>?
            var tasksToCancel: [Task<Void, Never>] = []
            lock.lock()
            if !resolved {
                resolved = true
                if let existingCont = continuation {
                    cont = existingCont
                    continuation = nil
                } else {
                    pendingResult = result
                }
                tasksToCancel = tasks
                tasks.removeAll()
            }
            lock.unlock()
            for t in tasksToCancel { t.cancel() }
            cont?.resume(with: result)
        }
    }

    private struct SummaryTimeoutError: Error {}

    private struct ActiveWork {
        let cardId: UUID
        let fingerprint: String
        let task: Task<Void, Never>
        var completions: [@Sendable (_ cardId: UUID, _ fingerprint: String, _ outcome: CardSummaryOutcome) -> Void]
        var cancelled: Bool = false

        func complete(with outcome: CardSummaryOutcome) {
            for completion in completions {
                completion(cardId, fingerprint, outcome)
            }
        }
    }

    private static let tagInstructions = """

        actionTag는 대화 주제가 아니라 마지막 메시지의 근거로 판단하세요.
        - 변경 또는 완료를 묻거나 제안하는 경우("옮길까요?", "끝났나요?"), 예정·검토 중인 경우: 빈 문자열.
        - 기존 일정의 변경을 확정한 경우("내일로 변경했습니다"): 일정 변경.
        - 작업이나 후속 조치를 이미 마친 경우("처리 완료", "조치를 완료했습니다"): 완료.
        - 명시적 행동 요청이 남아 있으면 가장 최근 요청에 맞는 태그 하나를 선택하세요.
        """
    private static let humanInstructions =
        "사내 업무 메신저 대화의 핵심 업무 내용과 필요한 행동을 한국어로 객관적이고 간결하게 요약하세요. 마크다운이나 머리말 없이 요약만 작성하세요." + tagInstructions
    private static let botInstructions =
        "사내 업무 알림·봇·모니터링 메시지의 핵심 상태, 대상, 오류/작업 결과를 한국어로 객관적이고 간결하게 요약하세요. 마크다운이나 머리말 없이 요약만 작성하세요." + tagInstructions

    private let logger: (any LoggerPort)?
    private let lock = NSLock()
    private static let systemUptime: @Sendable () -> TimeInterval = {
        Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
    }

    private let timeoutSeconds: TimeInterval
    private let debounceSeconds: TimeInterval
    private let queueUptime: @Sendable () -> TimeInterval
    private let overrideAvailability: SummarizerAvailability?
    private let customInferencer: (@Sendable (InferenceRequest, Bool) async throws -> String?)?
    private let structuredInferencer: (@Sendable (InferenceRequest, Bool) async throws -> CardSummaryResult?)?
    private let observeStandbyReservation: (@Sendable () -> Void)?
    private let isInferenceThrottled: @Sendable () -> Bool
    private var pendingQueue: [PendingEntry] = []
    private var activeWork: ActiveWork?
    private var debounceWorkItem: DispatchWorkItem?
    private var recentCardSummaryAt: [UUID: TimeInterval] = [:]
    private var standbySessionObj: AnyObject?
    private var isPrewarming = false
    private var hasStartedInference = false
    private var purgeGeneration: UInt64 = 0

    public init(logger: (any LoggerPort)? = nil) {
        self.logger = logger
        self.timeoutSeconds = 15.0
        self.debounceSeconds = 4.0
        self.queueUptime = Self.systemUptime
        self.overrideAvailability = nil
        self.customInferencer = nil
        self.structuredInferencer = nil
        self.observeStandbyReservation = nil
        self.isInferenceThrottled = Self.shouldThrottleInference
    }

    public convenience init(
        logger: (any LoggerPort)? = nil,
        timeoutSeconds: TimeInterval = 15.0,
        debounceSeconds: TimeInterval = 0.0,
        availabilityOverride: SummarizerAvailability? = nil,
        inferencer: (@Sendable (InferenceRequest, Bool) async throws -> String?)? = nil,
        structuredInferencer: (@Sendable (InferenceRequest, Bool) async throws -> CardSummaryResult?)? = nil
    ) {
        self.init(
            logger: logger,
            timeoutSeconds: timeoutSeconds,
            debounceSeconds: debounceSeconds,
            availabilityOverride: availabilityOverride,
            inferencer: inferencer,
            structuredInferencer: structuredInferencer,
            observeStandbyReservation: nil
        )
    }

    init(
        logger: (any LoggerPort)? = nil,
        timeoutSeconds: TimeInterval = 15.0,
        debounceSeconds: TimeInterval = 0.0,
        availabilityOverride: SummarizerAvailability? = nil,
        inferencer: (@Sendable (InferenceRequest, Bool) async throws -> String?)? = nil,
        structuredInferencer: (@Sendable (InferenceRequest, Bool) async throws -> CardSummaryResult?)? = nil,
        observeStandbyReservation: (@Sendable () -> Void)? = nil,
        throttleOverride: (@Sendable () -> Bool)? = nil,
        queueUptime: @escaping @Sendable () -> TimeInterval = AppleIntelligenceSummarizer.systemUptime
    ) {
        self.logger = logger
        self.timeoutSeconds = max(0.05, timeoutSeconds)
        self.debounceSeconds = max(0.0, debounceSeconds)
        self.queueUptime = queueUptime
        self.overrideAvailability = availabilityOverride
        self.customInferencer = inferencer
        self.structuredInferencer = structuredInferencer
        self.observeStandbyReservation = observeStandbyReservation
        self.isInferenceThrottled = throttleOverride ?? {
            inferencer == nil && structuredInferencer == nil && Self.shouldThrottleInference()
        }
    }

    deinit {
        purgeCachesOnMemoryPressure(critical: true)
        // The worker can no longer promote its weak reference to deliver these.
        activeWork?.complete(with: .transientSkip)
    }

    public var isAvailable: Bool {
        availability.isAvailable
    }

    public var isThrottled: Bool {
        Self.shouldThrottleInference()
    }

    public var availability: SummarizerAvailability {
        if let overrideAvailability {
            return overrideAvailability
        }
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            switch SystemLanguageModel.default.availability {
            case .available:
                return .available
            case .unavailable(let reason):
                switch reason {
                case .appleIntelligenceNotEnabled:
                    return .appleIntelligenceNotEnabled
                case .deviceNotEligible:
                    return .deviceNotEligible
                case .modelNotReady:
                    return .modelNotReady
                @unknown default:
                    return .unavailable("Apple Intelligence를 사용할 수 없습니다.")
                }
            @unknown default:
                return .unavailable("Apple Intelligence를 사용할 수 없습니다.")
            }
        }
        #endif
        return .unsupportedOS
    }

    public func prewarm() {
        prewarm(expectedGeneration: nil)
    }

    private func prewarm(expectedGeneration: UInt64?) {
        if let observeStandbyReservation, let expectedGeneration {
            if lock.withLock({ canReplenishStandbyLocked(generation: expectedGeneration, cancelled: false) }) {
                observeStandbyReservation()
            }
            return
        }
        guard availability.isAvailable, !Self.shouldThrottleInference() else { return }
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *), customInferencer == nil, structuredInferencer == nil {
            let genAtStart = lock.withLock { () -> UInt64? in
                if let expectedGeneration {
                    guard canReplenishStandbyLocked(generation: expectedGeneration, cancelled: false) else { return nil }
                } else {
                    guard standbySessionObj == nil, !isPrewarming else { return nil }
                }
                isPrewarming = true
                return purgeGeneration
            }
            guard let genAtStart else { return }
            let automatic = expectedGeneration != nil
            Task(priority: .background) { [weak self] in
                guard self?.shouldStartReservedPrewarm(generation: genAtStart, automatic: automatic) == true else { return }
                let created = self?.logger?.beginMemoryMeasurement(.aiSessionCreate)
                let session = LanguageModelSession(instructions: Self.humanInstructions)
                created?()
                let finish = self?.logger?.beginMemoryMeasurement(.aiPrewarm)
                session.prewarm(promptPrefix: Prompt("대화방:"))
                finish?()
                guard let self else { return }
                self.lock.withLock {
                    self.isPrewarming = false
                    if self.purgeGeneration == genAtStart, self.standbySessionObj == nil {
                        self.standbySessionObj = session
                    }
                }
            }
        }
        #endif
    }

    func canReplenishStandbyLocked(generation: UInt64, cancelled: Bool) -> Bool {
        !cancelled && generation == purgeGeneration && activeWork == nil && pendingQueue.isEmpty
            && standbySessionObj == nil && !isPrewarming
    }

    private func shouldStartReservedPrewarm(generation: UInt64, automatic: Bool) -> Bool {
        lock.withLock {
            guard generation == purgeGeneration, !automatic || (activeWork == nil && pendingQueue.isEmpty) else {
                isPrewarming = false
                return false
            }
            return true
        }
    }

    public static func buildPrompt(for card: ChannelCard) -> String {
        buildPrompt(for: card, compact: false)
    }

    public static func buildPrompt(for card: ChannelCard, compact: Bool) -> String {
        buildPrompt(title: card.title, messages: CardSummaryPolicy.promptMessages(for: card),
                    compact: compact, isBotCard: card.highestPriority == .bot,
                    includeCompactAttachments: CardSummaryPolicy.includesCompactAttachments(card))
    }

    private static func buildPrompt(
        title: String, messages: [DoorayNotification], compact: Bool, isBotCard: Bool, includeCompactAttachments: Bool
    ) -> String {
        let maxBodyChars = compact ? 120 : 220
        let maxAttChars = compact ? 80 : 180
        let window = compact ? messages.prefix(CardSummaryPolicy.compactPromptMessageLimit) : messages[...]

        var lines: [String] = ["대화방: \(CardSummaryPolicy.sanitizeForPrompt(title))", "메시지:"]
        for msg in window.reversed() {
            let sender = CardSummaryPolicy.promptSender(msg.sender, isBotCard: isBotCard)
            let rawBody = CardSummaryPolicy.sanitizeForPrompt(msg.currentBody)
            let clippedBody = rawBody.count > maxBodyChars ? String(rawBody.prefix(maxBodyChars - 1)) + "…" : rawBody
            var entry = "- \(sender): \(clippedBody)"
            if msg.repeatCount > 1 {
                entry += " (×\(msg.repeatCount)회 반복)"
            }
            if !compact || includeCompactAttachments, let att = msg.attachment, att.hasContent {
                let attParts = [att.title, att.text]
                    .compactMap { $0.map(CardSummaryPolicy.sanitizeForPrompt) }
                    .filter { !$0.isEmpty }
                    .joined(separator: " / ")
                if !attParts.isEmpty {
                    let clippedAtt = attParts.count > maxAttChars ? String(attParts.prefix(maxAttChars - 1)) + "…" : attParts
                    entry += " [첨부: \(clippedAtt)]"
                }
            }
            if msg.revision?.isDeleted == true { entry += " [삭제됨]" }
            if msg.priority == .mention {
                entry += " [멘션]"
            } else if CardSummaryPolicy.promptBodyIndicatesIssue(rawBody) {
                entry += " [장애/오류]"
            }
            lines.append(entry)
        }
        if isBotCard {
            lines.append("위 봇/모니터링 알림의 핵심 상태와 대상/오류를 한국어 한 줄(최대 75자)로 요약하세요.")
        } else {
            lines.append("위 대화를 한국어 한 줄(최대 75자)로 핵심 행동/이슈만 요약하세요.")
        }
        return lines.joined(separator: "\n")
    }

    public func summarize(
        card: ChannelCard,
        fingerprint: String,
        completion: @escaping @Sendable (_ cardId: UUID, _ fingerprint: String, _ summary: String?) -> Void
    ) {
        summarizeWithOutcome(card: card, fingerprint: fingerprint) { cardId, fp, outcome in
            switch outcome {
            case .success(let res):
                completion(cardId, fp, res.text)
            case .transientSkip, .failed, .timedOut:
                completion(cardId, fp, nil)
            }
        }
    }

    public func summarizeWithOutcome(
        card: ChannelCard,
        fingerprint: String,
        completion: @escaping @Sendable (_ cardId: UUID, _ fingerprint: String, _ outcome: CardSummaryOutcome) -> Void
    ) {
        let cardId = card.id
        guard availability.isAvailable else {
            completion(cardId, fingerprint, .transientSkip)
            return
        }
        if isInferenceThrottled() {
            completion(cardId, fingerprint, .transientSkip)
            return
        }

        var superseded: [PendingEntry] = []
        var taskToCancel: Task<Void, Never>?

        lock.lock()
        if let active = activeWork, active.cardId == cardId, !active.cancelled {
            if active.fingerprint == fingerprint {
                activeWork?.completions.append(completion)
                lock.unlock()
                return
            }
            activeWork?.cancelled = true
            taskToCancel = active.task
        }
        if let existingPendingIdx = pendingQueue.firstIndex(where: { $0.card.id == cardId && $0.fingerprint == fingerprint }) {
            pendingQueue[existingPendingIdx].completions.append(completion)
            lock.unlock()
            return
        }
        pendingQueue.removeAll { entry in
            if entry.card.id == cardId {
                superseded.append(entry)
                return true
            }
            return false
        }

        // Readiness and burst windows use the same elapsed time as the dispatch wake.
        let now = queueUptime()
        let isBurstUpdate = debounceSeconds > 0
            && (recentCardSummaryAt[cardId].map { now - $0 < debounceSeconds * 2.0 } ?? false)
        let readyAt = isBurstUpdate ? now + debounceSeconds : now
        recentCardSummaryAt[cardId] = now
        if recentCardSummaryAt.count > 100 {
            recentCardSummaryAt = recentCardSummaryAt.filter { now - $0.value < 600 }
        }

        pendingQueue.append(
            PendingEntry(
                card: CardSummaryPolicy.inferenceCard(card),
                priority: card.highestPriority,
                includeCompactAttachments: CardSummaryPolicy.includesCompactAttachments(card),
                fingerprint: fingerprint,
                enqueuedAt: now,
                readyAt: readyAt,
                completions: [completion]
            )
        )
        pendingQueue.sort { lhs, rhs in
            if lhs.priority != rhs.priority {
                return lhs.priority < rhs.priority
            }
            return lhs.enqueuedAt < rhs.enqueuedAt
        }
        let throttled = startNextIfIdleLocked(now: now)
        lock.unlock()

        taskToCancel?.cancel()
        Self.completeSkipped(superseded)
        Self.completeSkipped(throttled)
    }

    public func cancelSummary(forCardId cardId: UUID) {
        var cancelledPending: [PendingEntry] = []
        var activeTaskToCancel: Task<Void, Never>?

        lock.lock()
        pendingQueue.removeAll { entry in
            if entry.card.id == cardId {
                cancelledPending.append(entry)
                return true
            }
            return false
        }
        if activeWork?.cardId == cardId {
            activeWork?.cancelled = true
            activeTaskToCancel = activeWork?.task
        }
        lock.unlock()

        activeTaskToCancel?.cancel()
        Self.completeSkipped(cancelledPending)
    }

    public func purgeCachesOnMemoryPressure(critical: Bool) {
        var droppedPending: [PendingEntry] = []
        var activeTaskToCancel: Task<Void, Never>?
        var debounceToCancel: DispatchWorkItem?

        lock.lock()
        purgeGeneration &+= 1
        standbySessionObj = nil
        if critical {
            droppedPending = pendingQueue
            pendingQueue.removeAll()
            recentCardSummaryAt.removeAll()
            debounceToCancel = debounceWorkItem
            debounceWorkItem = nil
            if let active = activeWork {
                activeWork?.cancelled = true
                activeTaskToCancel = active.task
            }
        }
        lock.unlock()

        debounceToCancel?.cancel()
        activeTaskToCancel?.cancel()
        Self.completeSkipped(droppedPending)
    }

    private static func completeSkipped(_ entries: [PendingEntry]) {
        for entry in entries {
            for cb in entry.completions {
                cb(entry.card.id, entry.fingerprint, .transientSkip)
            }
        }
    }

    private static func shouldThrottleInference() -> Bool {
        let info = ProcessInfo.processInfo
        if info.isLowPowerModeEnabled {
            return true
        }
        let thermal = info.thermalState
        return thermal == .serious || thermal == .critical
    }

    // Detach throttled entries under the lock; their callers must be completed outside it.
    private func startNextIfIdleLocked(now: TimeInterval) -> [PendingEntry] {
        guard activeWork == nil else { return [] }
        if !pendingQueue.isEmpty, !isInferenceThrottled() {
            if let readyIdx = pendingQueue.firstIndex(where: { $0.readyAt <= now }) {
                debounceWorkItem?.cancel()
                debounceWorkItem = nil
                startInferenceLocked(pendingQueue.remove(at: readyIdx))
            } else if let earliestReady = pendingQueue.lazy.map(\.readyAt).min() {
                scheduleDebounceWakeLocked(at: earliestReady, now: now)
            }
            return []
        }

        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        let throttled = pendingQueue
        pendingQueue = []
        return throttled
    }

    private func startInferenceLocked(_ next: PendingEntry) {
        let generation = purgeGeneration
        let timeoutNs = UInt64(max(0.05, timeoutSeconds) * 1_000_000_000)
        let custom = customInferencer
        let structured = structuredInferencer
        let card = next.card
        let fingerprint = next.fingerprint
        let priority = next.priority
        let includeCompactAttachments = next.includeCompactAttachments
        let isBotAlert = priority == .bot
        let first = !hasStartedInference
        hasStartedInference = true
        let takenStandby = (!isBotAlert && custom == nil && structured == nil) ? takeStandbySessionLocked() : nil

        let task = Task(priority: .utility) { [weak self] in
            self?.logger?.log("ai", "inferenceStarted", level: .debug, fields: [
                "first": .bool(first), "prewarmed": .bool(takenStandby != nil), "bot": .bool(isBotAlert),
            ])
            let prepared = self?.logger?.beginMemoryMeasurement(.aiPrompt)
            let request = InferenceRequest(
                cardId: card.id,
                fingerprint: fingerprint,
                card: card,
                prompt: Self.buildPrompt(title: card.title, messages: card.messages, compact: false,
                                         isBotCard: isBotAlert, includeCompactAttachments: includeCompactAttachments),
                compactPrompt: (custom != nil || structured != nil)
                    ? Self.buildPrompt(title: card.title, messages: card.messages, compact: true,
                                       isBotCard: isBotAlert, includeCompactAttachments: includeCompactAttachments) : "",
                isBotAlert: isBotAlert,
                priority: priority,
                includeCompactAttachments: includeCompactAttachments
            )
            prepared?()

            var outcome: CardSummaryOutcome = .failed
            let inferenceStart = ContinuousClock.now
            do {
                // The inference may outlive its timeout; measure the worker, not the waiter.
                let rawResult = try await Self.runWithTimeout(nanoseconds: timeoutNs) { [weak self] in
                    if let structured {
                        let finish = self?.logger?.beginMemoryMeasurement(.aiInference)
                        defer { finish?() }
                        return try await structured(request, false)
                    }
                    if let custom {
                        let finish = self?.logger?.beginMemoryMeasurement(.aiInference)
                        defer { finish?() }
                        let text = try await custom(request, false)
                        return text.map { CardSummaryResult(text: $0, actionTag: nil) }
                    }
                    return try await Self.runOnDeviceInference(request: request, prewarmedSessionObj: takenStandby, logger: self?.logger)
                }
                if Task.isCancelled {
                    outcome = .transientSkip
                } else if let rawResult, let cleanText = CardSummaryPolicy.sanitizeSummary(rawResult.text) {
                    let cleanTag = CardSummaryPolicy.sanitizeActionTag(rawResult.actionTag)
                    outcome = .success(CardSummaryResult(text: cleanText, actionTag: cleanTag))
                } else {
                    outcome = .failed
                }
            } catch is CancellationError {
                outcome = .transientSkip
            } catch is SummaryTimeoutError {
                self?.logSummaryFailure(reason: "timeout", since: inferenceStart)
                outcome = .timedOut
            } catch {
                self?.logSummaryFailure(reason: "inference", since: inferenceStart)
                outcome = .failed
            }

            guard let self else { return }
            let (active, throttled, shouldReplenishStandby) = self.lock.withLock {
                // Only this worker clears its installed active slot while the owner is alive.
                let active = self.activeWork!
                self.activeWork = nil
                let throttled = self.startNextIfIdleLocked(now: self.queueUptime())
                let replenish = self.canReplenishStandbyLocked(generation: generation, cancelled: active.cancelled)
                return (active, throttled, replenish)
            }
            if shouldReplenishStandby {
                self.prewarm(expectedGeneration: generation)
            }
            active.complete(with: active.cancelled ? .transientSkip : outcome)
            Self.completeSkipped(throttled)
        }
        activeWork = ActiveWork(
            cardId: card.id,
            fingerprint: fingerprint,
            task: task,
            completions: next.completions
        )
    }

    private func scheduleDebounceWakeLocked(at targetUptime: TimeInterval, now: TimeInterval) {
        debounceWorkItem?.cancel()
        let delay = max(0.05, targetUptime - now)
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let throttled = self.lock.withLock {
                self.debounceWorkItem = nil
                return self.startNextIfIdleLocked(now: self.queueUptime())
            }
            Self.completeSkipped(throttled)
        }
        debounceWorkItem = item
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func takeStandbySessionLocked() -> StandbySessionBox? {
        let session = standbySessionObj
        standbySessionObj = nil
        return session.map { StandbySessionBox($0) }
    }

    private func logSummaryFailure(reason: LogValue, since start: ContinuousClock.Instant) {
        guard let logger else { return }
        var fields = SystemLoad.logFields()
        fields["reason"] = reason
        fields["elapsedMs"] = .number(Int((ContinuousClock.now - start) / .milliseconds(1)))
        logger.log("ai", "summaryFailed", level: .warning, fields: fields)
    }

    private static func runWithTimeout<T: Sendable>(
        nanoseconds: UInt64,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let race = TimeoutRaceState<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let opTask = Task.detached(priority: .utility) {
                    do {
                        let val = try await operation()
                        race.resolve(.success(val))
                    } catch {
                        race.resolve(.failure(error))
                    }
                }
                let timeoutTask = Task.detached(priority: .utility) {
                    do {
                        try await Task.sleep(nanoseconds: nanoseconds)
                        race.resolve(.failure(SummaryTimeoutError()))
                    } catch {
                        // Cancelled cleanly when operation won or caller cancelled.
                    }
                }
                race.install(continuation: continuation, tasks: [opTask, timeoutTask])
            }
        } onCancel: {
            race.resolve(.failure(CancellationError()))
        }
    }

    private static func runOnDeviceInference(
        request: InferenceRequest,
        prewarmedSessionObj: StandbySessionBox?,
        logger: (any LoggerPort)?
    ) async throws -> CardSummaryResult? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            let instructions = request.isBotAlert ? Self.botInstructions : Self.humanInstructions
            let options = GenerationOptions(temperature: 0.2, maximumResponseTokens: 140)
            do {
                let session: LanguageModelSession
                if let reused = prewarmedSessionObj?.value as? LanguageModelSession {
                    session = reused
                } else {
                    let created = logger?.beginMemoryMeasurement(.aiSessionCreate)
                    session = LanguageModelSession(instructions: instructions)
                    created?()
                }
                let finish = logger?.beginMemoryMeasurement(.aiInference)
                defer { finish?() }
                let response = try await session.respond(
                    to: request.prompt,
                    generating: GeneratedCardSummary.self,
                    options: options
                )
                return CardSummaryResult(
                    text: response.content.summary,
                    actionTag: response.content.actionTag
                )
            } catch LanguageModelSession.GenerationError.exceededContextWindowSize {
                guard !Task.isCancelled else { throw CancellationError() }
                let prepared = logger?.beginMemoryMeasurement(.aiCompactPrompt)
                let compactPrompt = Self.buildPrompt(
                    title: request.card.title, messages: request.card.messages, compact: true,
                    isBotCard: request.isBotAlert, includeCompactAttachments: request.includeCompactAttachments
                )
                prepared?()
                let created = logger?.beginMemoryMeasurement(.aiSessionCreate)
                let compactSession = LanguageModelSession(instructions: instructions)
                created?()
                let finish = logger?.beginMemoryMeasurement(.aiCompactInference)
                defer { finish?() }
                let compactResponse = try await compactSession.respond(
                    to: compactPrompt,
                    generating: GeneratedCardSummary.self,
                    options: options
                )
                return CardSummaryResult(
                    text: compactResponse.content.summary,
                    actionTag: compactResponse.content.actionTag
                )
            }
        }
        #endif
        _ = prewarmedSessionObj
        return nil
    }
}
