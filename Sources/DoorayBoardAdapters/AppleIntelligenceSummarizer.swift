import DoorayBoardCore
import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Optional on-device summarization backed by Apple Intelligence (`FoundationModels`) on macOS 26+.
/// Falls back cleanly to `isAvailable == false` on older SDKs / OS versions or unsupported hardware.
public final class AppleIntelligenceSummarizer: MessageSummarizerPort, @unchecked Sendable {
    private let logger: (any LoggerPort)?
    private let lock = NSLock()
    private var inFlightTasks: [String: Task<Void, Never>] = [:]

    public init(logger: (any LoggerPort)? = nil) {
        self.logger = logger
    }

    public var isAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            return SystemLanguageModel.default.availability == .available
        }
        #endif
        return false
    }

    public static func buildPrompt(for card: ChannelCard) -> String {
        let recentChronological = Array(card.messages.prefix(6).reversed())
        var lines: [String] = ["대화방: \(card.title)", "메시지:"]
        for msg in recentChronological {
            let sender = (msg.sender?.isEmpty == false) ? msg.sender! : "참여자"
            let rawBody = msg.cleanBody.trimmingCharacters(in: .whitespacesAndNewlines)
            let clippedBody = rawBody.count > 220 ? String(rawBody.prefix(219)) + "…" : rawBody
            var entry = "- \(sender): \(clippedBody)"
            if let att = msg.attachment, att.hasContent {
                let attParts = [att.title, att.text]
                    .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: " / ")
                if !attParts.isEmpty {
                    let clippedAtt = attParts.count > 180 ? String(attParts.prefix(179)) + "…" : attParts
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
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *), isAvailable {
            let prompt = Self.buildPrompt(for: card)
            _ = lock.withLock { () -> Bool in
                if inFlightTasks[fingerprint] != nil {
                    return false
                }
                let task = Task(priority: .utility) { [weak self] in
                    var result: String?
                    do {
                        let session = LanguageModelSession(
                            instructions: "사내 업무 메신저 대화 알림의 핵심 업무 내용을 한국어 1~2문장(최대 90자)으로 객관적이고 간결하게 요약하세요. 마크다운이나 머리말 없이 요약 문장만 출력하세요."
                        )
                        let options = GenerationOptions(temperature: 0.2, maximumResponseTokens: 120)
                        let response = try await session.respond(to: prompt, options: options)
                        if !Task.isCancelled {
                            result = CardSummaryPolicy.sanitizeSummary(response.content)
                        }
                    } catch is CancellationError {
                        result = nil
                    } catch {
                        self?.logger?.log("[ai] summary failed: \(error.localizedDescription)")
                        result = nil
                    }
                    self?.removeInFlightTask(for: fingerprint)
                    completion(cardId, fingerprint, result)
                }
                inFlightTasks[fingerprint] = task
                return true
            }
            return
        }
        #endif
        completion(cardId, fingerprint, nil)
    }

    private func removeInFlightTask(for fingerprint: String) {
        lock.withLock {
            _ = inFlightTasks.removeValue(forKey: fingerprint)
        }
    }

    public func purgeCachesOnMemoryPressure(critical: Bool) {
        guard critical else { return }
        let tasks = lock.withLock {
            let values = Array(inFlightTasks.values)
            inFlightTasks.removeAll()
            return values
        }
        for task in tasks {
            task.cancel()
        }
    }
}
