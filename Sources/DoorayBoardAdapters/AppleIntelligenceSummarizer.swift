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

    @Guide(description: "가장 적절한 행동 태그 1개(답장 필요, 확인 요청, 승인 요청, 장애 대응, 일정 공유, 참고 중 택 1, 해당 없으면 빈 문자열)")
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
    }

    private struct PendingEntry {
        let card: ChannelCard
        let fingerprint: String
        let enqueuedAt: Date
        let readyAt: Date
        let completion: @Sendable (_ cardId: UUID, _ fingerprint: String, _ outcome: CardSummaryOutcome) -> Void
    }

    private final class StandbySessionBox: @unchecked Sendable {
        let value: AnyObject
        init(_ value: AnyObject) { self.value = value }
    }

    private struct SummaryTimeoutError: Error {}

    private struct ActiveWork {
        let cardId: UUID
        let fingerprint: String
        let task: Task<Void, Never>
        var cancelled: Bool = false
    }

    private static let humanInstructions =
        "사내 업무 메신저 대화의 핵심 업무 내용과 필요한 행동을 한국어로 객관적이고 간결하게 요약하세요. 마크다운이나 머리말 없이 요약만 작성하세요."
    private static let botInstructions =
        "사내 업무 알림·봇·모니터링 메시지의 핵심 상태, 대상, 오류/작업 결과를 한국어로 객관적이고 간결하게 요약하세요. 마크다운이나 머리말 없이 요약만 작성하세요."

    private let logger: (any LoggerPort)?
    private let lock = NSLock()
    private let timeoutSeconds: TimeInterval
    private let debounceSeconds: TimeInterval
    private let overrideAvailability: SummarizerAvailability?
    private let customInferencer: (@Sendable (InferenceRequest, Bool) async throws -> String?)?
    private let structuredInferencer: (@Sendable (InferenceRequest, Bool) async throws -> CardSummaryResult?)?
    private var pendingQueue: [PendingEntry] = []
    private var activeWork: ActiveWork?
    private var debounceWorkItem: DispatchWorkItem?
    private var recentCardSummaryAt: [UUID: Date] = [:]
    private var standbySessionObj: AnyObject?
    private var isPrewarming = false

    public init(logger: (any LoggerPort)? = nil) {
        self.logger = logger
        self.timeoutSeconds = 15.0
        self.debounceSeconds = 4.0
        self.overrideAvailability = nil
        self.customInferencer = nil
        self.structuredInferencer = nil
    }

    public init(
        logger: (any LoggerPort)? = nil,
        timeoutSeconds: TimeInterval = 15.0,
        debounceSeconds: TimeInterval = 0.0,
        availabilityOverride: SummarizerAvailability? = nil,
        inferencer: (@Sendable (InferenceRequest, Bool) async throws -> String?)? = nil,
        structuredInferencer: (@Sendable (InferenceRequest, Bool) async throws -> CardSummaryResult?)? = nil
    ) {
        self.logger = logger
        self.timeoutSeconds = max(0.05, timeoutSeconds)
        self.debounceSeconds = max(0.0, debounceSeconds)
        self.overrideAvailability = availabilityOverride
        self.customInferencer = inferencer
        self.structuredInferencer = structuredInferencer
    }

    deinit {
        purgeCachesOnMemoryPressure(critical: true)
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
        guard availability.isAvailable, !Self.shouldThrottleInference() else { return }
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *), customInferencer == nil, structuredInferencer == nil {
            let shouldStart = lock.withLock { () -> Bool in
                guard standbySessionObj == nil, !isPrewarming else { return false }
                isPrewarming = true
                return true
            }
            guard shouldStart else { return }
            Task(priority: .background) { [weak self] in
                let session = LanguageModelSession(instructions: Self.humanInstructions)
                session.prewarm(promptPrefix: Prompt("대화방:"))
                guard let self else { return }
                self.lock.withLock {
                    self.isPrewarming = false
                    if self.standbySessionObj == nil {
                        self.standbySessionObj = session
                    }
                }
            }
        }
        #endif
    }

    public static func buildPrompt(for card: ChannelCard) -> String {
        buildPrompt(for: card, compact: false)
    }

    public static func buildPrompt(for card: ChannelCard, compact: Bool) -> String {
        let maxMessages = compact ? 3 : 6
        let maxBodyChars = compact ? 120 : 220
        let maxAttChars = compact ? 80 : 180
        let rawChronological = Array(card.messages.prefix(maxMessages).reversed())
        let filteredChronological: [DoorayNotification]
        if rawChronological.count > 1 {
            let meaningful = rawChronological.filter { msg in
                if msg.attachment?.hasContent == true { return true }
                return !isTrivialAckBody(msg.cleanBody)
            }
            filteredChronological = meaningful.isEmpty ? rawChronological : meaningful
        } else {
            filteredChronological = rawChronological
        }

        let isBotCard = (card.highestPriority == .bot)
        let fallbackSender = isBotCard ? "봇" : "참여자"
        var lines: [String] = ["대화방: \(card.title)", "메시지:"]
        for msg in filteredChronological {
            let sender = (msg.sender?.isEmpty == false) ? msg.sender! : fallbackSender
            let rawBody = CardSummaryPolicy.sanitizeForPrompt(msg.cleanBody)
            let clippedBody = rawBody.count > maxBodyChars ? String(rawBody.prefix(maxBodyChars - 1)) + "…" : rawBody
            var entry = "- \(sender): \(clippedBody)"
            if !compact || card.messages.count == 1, let att = msg.attachment, att.hasContent {
                let attParts = [att.title, att.text]
                    .compactMap { $0.map(CardSummaryPolicy.sanitizeForPrompt) }
                    .filter { !$0.isEmpty }
                    .joined(separator: " / ")
                if !attParts.isEmpty {
                    let clippedAtt = attParts.count > maxAttChars ? String(attParts.prefix(maxAttChars - 1)) + "…" : attParts
                    entry += " [첨부: \(clippedAtt)]"
                }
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

    private static let trivialAckBodies: Set<String> = [
        "네", "넵", "네네", "ㅇㅇ", "웅", "응", "ok", "okay", "confirmed",
        "확인", "확인했습니다", "확인했어요", "확인요", "감사합니다", "감사해요", "고맙습니다", "수고하셨습니다"
    ]

    private static func isTrivialAckBody(_ body: String) -> Bool {
        let trimmed = body
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters).union(.symbols))
            .lowercased()
        guard !trimmed.isEmpty, trimmed.count <= 14 else { return false }
        return trivialAckBodies.contains(trimmed)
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
            case .transientSkip, .failed:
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
        if Self.shouldThrottleInference() && customInferencer == nil && structuredInferencer == nil {
            completion(cardId, fingerprint, .transientSkip)
            return
        }

        let now = Date()
        var superseded: [PendingEntry] = []
        var taskToCancel: Task<Void, Never>?

        lock.lock()
        if let active = activeWork, active.cardId == cardId {
            if active.fingerprint == fingerprint {
                lock.unlock()
                return
            }
            activeWork?.cancelled = true
            taskToCancel = active.task
        }
        if pendingQueue.contains(where: { $0.card.id == cardId && $0.fingerprint == fingerprint }) {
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

        let isBurstUpdate = debounceSeconds > 0
            && (recentCardSummaryAt[cardId].map { now.timeIntervalSince($0) < debounceSeconds * 2.0 } ?? false)
        let readyAt = isBurstUpdate ? now.addingTimeInterval(debounceSeconds) : now
        recentCardSummaryAt[cardId] = now
        if recentCardSummaryAt.count > 100 {
            recentCardSummaryAt = recentCardSummaryAt.filter { now.timeIntervalSince($0.value) < 600 }
        }

        pendingQueue.append(
            PendingEntry(
                card: card,
                fingerprint: fingerprint,
                enqueuedAt: now,
                readyAt: readyAt,
                completion: completion
            )
        )
        pendingQueue.sort { lhs, rhs in
            if lhs.card.highestPriority != rhs.card.highestPriority {
                return lhs.card.highestPriority < rhs.card.highestPriority
            }
            return lhs.enqueuedAt < rhs.enqueuedAt
        }
        startNextIfIdleLocked(now: now)
        lock.unlock()

        taskToCancel?.cancel()
        for entry in superseded {
            entry.completion(entry.card.id, entry.fingerprint, .transientSkip)
        }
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
        for entry in cancelledPending {
            entry.completion(entry.card.id, entry.fingerprint, .transientSkip)
        }
    }

    public func purgeCachesOnMemoryPressure(critical: Bool) {
        var droppedPending: [PendingEntry] = []
        var activeTaskToCancel: Task<Void, Never>?
        var debounceToCancel: DispatchWorkItem?

        lock.lock()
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
        for entry in droppedPending {
            entry.completion(entry.card.id, entry.fingerprint, .transientSkip)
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

    private func startNextIfIdleLocked(now: Date = Date()) {
        guard activeWork == nil, !pendingQueue.isEmpty else {
            if activeWork == nil && pendingQueue.isEmpty {
                debounceWorkItem?.cancel()
                debounceWorkItem = nil
            }
            return
        }
        guard let readyIdx = pendingQueue.firstIndex(where: { $0.readyAt <= now }) else {
            if let earliestReady = pendingQueue.map(\.readyAt).min() {
                scheduleDebounceWakeLocked(at: earliestReady, now: now)
            }
            return
        }
        debounceWorkItem?.cancel()
        debounceWorkItem = nil

        let next = pendingQueue.remove(at: readyIdx)
        let timeoutNs = UInt64(max(0.05, timeoutSeconds) * 1_000_000_000)
        let custom = customInferencer
        let structured = structuredInferencer
        let isBotAlert = (next.card.highestPriority == .bot)
        let takenStandby = (!isBotAlert && custom == nil && structured == nil) ? takeStandbySessionLocked() : nil

        let task = Task(priority: .utility) { [weak self] in
            let request = InferenceRequest(
                cardId: next.card.id,
                fingerprint: next.fingerprint,
                card: next.card,
                prompt: Self.buildPrompt(for: next.card, compact: false),
                compactPrompt: (custom != nil || structured != nil) ? Self.buildPrompt(for: next.card, compact: true) : "",
                isBotAlert: isBotAlert,
                priority: next.card.highestPriority
            )

            var outcome: CardSummaryOutcome = .failed
            do {
                let rawResult = try await Self.runWithTimeout(nanoseconds: timeoutNs) {
                    if let structured {
                        return try await structured(request, false)
                    }
                    if let custom {
                        let text = try await custom(request, false)
                        return text.map { CardSummaryResult(text: $0, actionTag: nil) }
                    }
                    return try await Self.runOnDeviceInference(request: request, prewarmedSessionObj: takenStandby)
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
                self?.logger?.log("[ai] summary timed out")
                outcome = .failed
            } catch {
                self?.logger?.log("[ai] summary failed: \(error.localizedDescription)")
                outcome = .failed
            }

            guard let self else {
                next.completion(next.card.id, next.fingerprint, .transientSkip)
                return
            }
            var shouldReplenishStandby = false
            let wasCancelled: Bool = self.lock.withLock {
                let cancelled = (self.activeWork?.fingerprint == next.fingerprint && self.activeWork?.cancelled == true)
                self.activeWork = nil
                self.startNextIfIdleLocked(now: Date())
                if self.activeWork == nil && self.pendingQueue.isEmpty && self.standbySessionObj == nil {
                    shouldReplenishStandby = true
                }
                return cancelled
            }
            if shouldReplenishStandby {
                self.prewarm()
            }
            next.completion(next.card.id, next.fingerprint, wasCancelled ? .transientSkip : outcome)
        }
        activeWork = ActiveWork(cardId: next.card.id, fingerprint: next.fingerprint, task: task)
    }

    private func scheduleDebounceWakeLocked(at targetDate: Date, now: Date) {
        debounceWorkItem?.cancel()
        let delay = max(0.05, targetDate.timeIntervalSince(now))
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.debounceWorkItem = nil
            self.startNextIfIdleLocked(now: Date())
            self.lock.unlock()
        }
        debounceWorkItem = item
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func takeStandbySessionLocked() -> StandbySessionBox? {
        let session = standbySessionObj
        standbySessionObj = nil
        return session.map { StandbySessionBox($0) }
    }

    private static func runWithTimeout<T: Sendable>(
        nanoseconds: UInt64,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await operation()
            }
            group.addTask {
                try await Task.sleep(nanoseconds: nanoseconds)
                throw SummaryTimeoutError()
            }
            guard let first = try await group.next() else {
                throw CancellationError()
            }
            group.cancelAll()
            return first
        }
    }

    private static func runOnDeviceInference(
        request: InferenceRequest,
        prewarmedSessionObj: StandbySessionBox?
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
                    session = LanguageModelSession(instructions: instructions)
                }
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
                let compactPrompt = Self.buildPrompt(for: request.card, compact: true)
                let compactSession = LanguageModelSession(instructions: instructions)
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
