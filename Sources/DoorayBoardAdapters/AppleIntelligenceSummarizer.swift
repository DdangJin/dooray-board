import DoorayBoardCore
import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Optional on-device summarization backed by Apple Intelligence (`FoundationModels`) on macOS 26+.
/// Uses a priority-ordered single-worker queue, 15s inference timeout, Low Power / thermal guards,
/// context-window compact-prompt retry, and per-card cancellation.
public final class AppleIntelligenceSummarizer: MessageSummarizerPort, @unchecked Sendable {
    public struct InferenceRequest: Sendable {
        public let cardId: UUID
        public let fingerprint: String
        public let prompt: String
        public let compactPrompt: String
        public let priority: PriorityTier
    }

    private struct PendingEntry {
        let request: InferenceRequest
        let enqueuedAt: Date
        let completion: @Sendable (_ cardId: UUID, _ fingerprint: String, _ summary: String?) -> Void
    }

    private struct ActiveWork {
        let cardId: UUID
        let fingerprint: String
        let task: Task<Void, Never>
        var cancelled: Bool = false
    }

    private static let inferenceInstructions =
        "사내 업무 메신저 대화 알림의 핵심 업무 내용을 한국어 1~2문장(최대 90자)으로 객관적이고 간결하게 요약하세요. 마크다운이나 머리말 없이 요약 문장만 출력하세요."

    private let logger: (any LoggerPort)?
    private let lock = NSLock()
    private let timeoutSeconds: TimeInterval
    private let overrideAvailability: SummarizerAvailability?
    private let customInferencer: (@Sendable (InferenceRequest, Bool) async throws -> String?)?
    private var pendingQueue: [PendingEntry] = []
    private var activeWork: ActiveWork?
    private var didPrewarm = false

    public init(logger: (any LoggerPort)? = nil) {
        self.logger = logger
        self.timeoutSeconds = 15.0
        self.overrideAvailability = nil
        self.customInferencer = nil
    }

    public init(
        logger: (any LoggerPort)? = nil,
        timeoutSeconds: TimeInterval = 15.0,
        availabilityOverride: SummarizerAvailability? = nil,
        inferencer: (@Sendable (InferenceRequest, Bool) async throws -> String?)? = nil
    ) {
        self.logger = logger
        self.timeoutSeconds = max(0.05, timeoutSeconds)
        self.overrideAvailability = availabilityOverride
        self.customInferencer = inferencer
    }

    deinit {
        purgeCachesOnMemoryPressure(critical: true)
    }

    public var isAvailable: Bool {
        availability.isAvailable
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
        if #available(macOS 26.0, *), customInferencer == nil {
            let shouldStart = lock.withLock { () -> Bool in
                guard !didPrewarm else { return false }
                didPrewarm = true
                return true
            }
            guard shouldStart else { return }
            Task(priority: .background) {
                let session = LanguageModelSession(instructions: Self.inferenceInstructions)
                session.prewarm()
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
        let recentChronological = Array(card.messages.prefix(maxMessages).reversed())
        var lines: [String] = ["대화방: \(card.title)", "메시지:"]
        for msg in recentChronological {
            let sender = (msg.sender?.isEmpty == false) ? msg.sender! : "참여자"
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
        lines.append("위 대화를 한국어 한 줄(최대 90자)로 핵심 행동/이슈만 요약하세요.")
        return lines.joined(separator: "\n")
    }

    public func summarize(
        card: ChannelCard,
        fingerprint: String,
        completion: @escaping @Sendable (_ cardId: UUID, _ fingerprint: String, _ summary: String?) -> Void
    ) {
        let cardId = card.id
        guard availability.isAvailable else {
            completion(cardId, fingerprint, nil)
            return
        }
        if Self.shouldThrottleInference() && customInferencer == nil {
            completion(cardId, fingerprint, nil)
            return
        }

        let request = InferenceRequest(
            cardId: cardId,
            fingerprint: fingerprint,
            prompt: Self.buildPrompt(for: card, compact: false),
            compactPrompt: Self.buildPrompt(for: card, compact: true),
            priority: card.highestPriority
        )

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
        if pendingQueue.contains(where: { $0.request.cardId == cardId && $0.request.fingerprint == fingerprint }) {
            lock.unlock()
            return
        }
        pendingQueue.removeAll { entry in
            if entry.request.cardId == cardId {
                superseded.append(entry)
                return true
            }
            return false
        }
        pendingQueue.append(PendingEntry(request: request, enqueuedAt: Date(), completion: completion))
        pendingQueue.sort { lhs, rhs in
            if lhs.request.priority != rhs.request.priority {
                return lhs.request.priority < rhs.request.priority
            }
            return lhs.enqueuedAt < rhs.enqueuedAt
        }
        startNextIfIdleLocked()
        lock.unlock()

        taskToCancel?.cancel()
        for entry in superseded {
            entry.completion(entry.request.cardId, entry.request.fingerprint, nil)
        }
    }

    public func cancelSummary(forCardId cardId: UUID) {
        var cancelledPending: [PendingEntry] = []
        var activeTaskToCancel: Task<Void, Never>?

        lock.lock()
        pendingQueue.removeAll { entry in
            if entry.request.cardId == cardId {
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
            entry.completion(entry.request.cardId, entry.request.fingerprint, nil)
        }
    }

    public func purgeCachesOnMemoryPressure(critical: Bool) {
        guard critical else { return }
        var droppedPending: [PendingEntry] = []
        var activeTaskToCancel: Task<Void, Never>?

        lock.lock()
        droppedPending = pendingQueue
        pendingQueue.removeAll()
        if let active = activeWork {
            activeWork?.cancelled = true
            activeTaskToCancel = active.task
        }
        lock.unlock()

        activeTaskToCancel?.cancel()
        for entry in droppedPending {
            entry.completion(entry.request.cardId, entry.request.fingerprint, nil)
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

    private func startNextIfIdleLocked() {
        guard activeWork == nil, !pendingQueue.isEmpty else { return }
        let next = pendingQueue.removeFirst()
        let timeoutNs = UInt64(max(0.05, timeoutSeconds) * 1_000_000_000)
        let custom = customInferencer

        let task = Task(priority: .utility) { [weak self] in
            var resolved: String?
            do {
                let raw = try await Self.runWithTimeout(nanoseconds: timeoutNs) {
                    if let custom {
                        return try await custom(next.request, false)
                    }
                    return try await Self.runOnDeviceInference(request: next.request)
                }
                if let raw, !Task.isCancelled {
                    resolved = CardSummaryPolicy.sanitizeSummary(raw)
                }
            } catch is CancellationError {
                resolved = nil
            } catch {
                self?.logger?.log("[ai] summary failed: \(error.localizedDescription)")
                resolved = nil
            }

            guard let self else {
                next.completion(next.request.cardId, next.request.fingerprint, nil)
                return
            }
            let wasCancelled: Bool = self.lock.withLock {
                let cancelled = (self.activeWork?.fingerprint == next.request.fingerprint && self.activeWork?.cancelled == true)
                self.activeWork = nil
                self.startNextIfIdleLocked()
                return cancelled
            }
            next.completion(next.request.cardId, next.request.fingerprint, wasCancelled ? nil : resolved)
        }
        activeWork = ActiveWork(cardId: next.request.cardId, fingerprint: next.request.fingerprint, task: task)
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
                throw CancellationError()
            }
            guard let first = try await group.next() else {
                throw CancellationError()
            }
            group.cancelAll()
            return first
        }
    }

    private static func runOnDeviceInference(request: InferenceRequest) async throws -> String? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            let options = GenerationOptions(temperature: 0.2, maximumResponseTokens: 120)
            do {
                let session = LanguageModelSession(instructions: Self.inferenceInstructions)
                let response = try await session.respond(to: request.prompt, options: options)
                return response.content
            } catch LanguageModelSession.GenerationError.exceededContextWindowSize {
                guard !Task.isCancelled else { return nil }
                let compactSession = LanguageModelSession(instructions: Self.inferenceInstructions)
                let compactResponse = try await compactSession.respond(to: request.compactPrompt, options: options)
                return compactResponse.content
            }
        }
        #endif
        return nil
    }
}
