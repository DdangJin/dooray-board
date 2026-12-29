import Darwin
@testable import DoorayBoardAdapters
import DoorayBoardCore
import Foundation
import Testing

struct OperationMemoryTests {
    @Test("Idle sampling captures missed peaks, stays quiet on stable readings and resets across sleep")
    func idleSampling() {
        let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 0))
        let scheduler = FakeScheduler(clock: clock)
        let peak = LockedBox<UInt64>(20_000)
        let meter = OperationMemoryMeter(scheduler: scheduler, uptime: {
            UInt64(clock.now().timeIntervalSince1970 * 1_000_000_000)
        }, read: { .init(footprintKiB: 10_000, rssKiB: 50_000, processPeakKiB: peak.value) })
        let records = LockedArray<String>()
        for _ in 0..<2 { meter.startMonitoring { records.append($0.message) } }
        #expect(scheduler.pendingCount == 1)
        scheduler.advance(by: 5)
        #expect(records.isEmpty)
        peak.value = 100_000
        scheduler.advance(by: 10)
        #expect(records.count == 1)
        #expect(records.last?.contains("event=unscoped ") == true)
        let finish = meter.begin(.aiInference) { records.append($0.message) }
        peak.value = 150_000
        scheduler.advance(by: 6)
        finish?()
        scheduler.advance(by: 5)
        #expect(records.elements.filter { $0.contains("event=unscoped ") }.count == 1)
        meter.stopMonitoring()
        #expect(scheduler.pendingCount == 0)
        peak.value = 200_000
        meter.startMonitoring { records.append($0.message) }
        scheduler.advance(by: 5)
        #expect(records.count == 2)
        meter.stopMonitoring()
    }

    @Test("Routine scans are rate limited, but transient growth and new lifetime peaks are always recorded")
    func volumeLimit() {
        let value = LockedBox<UInt64>(10_000)
        let meter = OperationMemoryMeter(scheduler: FakeScheduler(clock: FakeClock()), read: {
            .init(footprintKiB: value.value, rssKiB: 50_000, processPeakKiB: 100_000)
        })
        let records = LockedArray<String>()
        for _ in 0..<100 { meter.begin(.channelLogsRequest) { records.append($0.message) }?() }
        #expect(records.count == 1)
        let finish = meter.begin(.channelLogsRequest) { records.append($0.message) }
        value.value += 2048
        finish?()
        #expect(records.count == 2)
        #expect(records.last?.contains("suppressed=99") == true)
        #expect(records.last?.contains("deltaKiB=2048 ") == true)
    }

    @Test("Polling captures rises and falls between operations without assigning them to a request")
    func idleDeltasAndCleanup() {
        let scheduler = FakeScheduler(clock: FakeClock())
        let value = LockedBox<UInt64>(10_000)
        let records = LockedArray<String>()
        weak var released: OperationMemoryMeter?
        do {
            let meter = OperationMemoryMeter(scheduler: scheduler, read: {
                .init(footprintKiB: value.value, rssKiB: 40_000, processPeakKiB: 90_000)
            })
            released = meter
            meter.startMonitoring { records.append($0.message) }
            value.value += 4096
            scheduler.advance(by: 5)
            value.value -= 4096
            scheduler.advance(by: 5)
            #expect(records.count == 2)
            #expect(records.elements.first?.contains("deltaKiB=4096 ") == true)
            #expect(records.last?.contains("deltaKiB=-4096 ") == true)
            meter.stopMonitoring()
            #expect(scheduler.pendingCount == 0)
            meter.startMonitoring { records.append($0.message) }
        }
        #expect(released == nil)
        #expect(scheduler.pendingCount == 0)
    }

    @Test("A peak between completed operations is not attributed to the next operation")
    func betweenOperations() {
        let scheduler = FakeScheduler(clock: FakeClock())
        let peak = LockedBox<UInt64>(12_000)
        let meter = OperationMemoryMeter(scheduler: scheduler, read: {
            .init(footprintKiB: 11_000, rssKiB: 40_000, processPeakKiB: peak.value)
        })
        let records = LockedArray<String>()
        meter.begin(.aiPrompt) { records.append($0.message) }?()
        peak.value = 90_000
        meter.begin(.boardRender) { records.append($0.message) }?()
        meter.begin(.boardRender) { records.append($0.message) }?()
        let gaps = records.elements.filter { $0.contains("event=unscoped") }
        #expect(gaps.count == 1)
        #expect(gaps.first?.contains("processPeakAfterKiB=90000") == true)
        #expect(gaps.first?.contains("deltaKiB=0 ") == true)
        #expect(gaps.first?.contains("operation=") == false)
        #expect(scheduler.pendingCount == 0)
    }

    @Test("A photo preview cannot change the text selected for summary or its fingerprint")
    func previewIndependentSelection() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        var photo = DoorayNotification(title: "Sample", subtitle: nil, body: "확인", cleanBody: "확인",
                                       deliveredDate: date, isTest: false, channelId: "1", channelSeq: 2)
        photo.isCaptionedPhoto = true
        let text = DoorayNotification(title: "Sample", subtitle: nil, body: "Review the release schedule.",
                                      deliveredDate: date, isTest: false, channelId: "1", channelSeq: 1)
        var card = ChannelCard(channelId: "1", title: "Sample", messages: [photo, text])
        let fingerprint = CardSummaryPolicy.fingerprint(for: card)
        card.messages[0].attachment = NotificationAttachment(title: nil, text: nil, titleLink: nil, colorHex: nil,
                                                            previewData: Data([1]))
        #expect(CardSummaryPolicy.fingerprint(for: card) == fingerprint)
        let input = CardSummaryPolicy.inferenceCard(card)
        for compact in [true, false] {
            let prompt = AppleIntelligenceSummarizer.buildPrompt(for: card, compact: compact)
            #expect(prompt == AppleIntelligenceSummarizer.buildPrompt(for: input, compact: compact))
            #expect(prompt.contains("Review the release schedule."))
        }
    }

    @Test("Queued prompts keep the six selected messages beyond the display limit", arguments: [1, 8])
    func retainedSummaryWindow(displayLimit: Int) async throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let attachment = NotificationAttachment(title: "Report", text: "Review", titleLink: nil, colorHex: nil,
                                                previewData: Data([1, 2, 3]))
        // A card lists its newest message first.
        let rows = (1...15).map { (index: Int) -> DoorayNotification in
            let body = index <= 8 ? "OK" : "Release step \(index)"
            let priority: PriorityTier = index == 1 ? .mention : .bot
            return DoorayNotification(title: "Sample", subtitle: nil,
                                      body: body, priority: priority, deliveredDate: date, isTest: false,
                                      channelId: "1", attachment: index == 9 ? attachment : nil, channelSeq: Int64(16 - index))
        }
        var card = ChannelCard(channelId: "1", title: "Sample", messages: rows)
        card.messageDisplayLimit = displayLimit
        let input = card
        let ai = AppleIntelligenceSummarizer(availabilityOverride: .available, inferencer: { request, _ in
            #expect(request.card.messages.map(\.channelSeq) == [7, 6, 5, 4, 3, 2])
            #expect(request.card.overflowMessageCount == 0)
            #expect(request.card.messages.allSatisfy { $0.attachment?.previewData == nil })
            #expect(request.priority == .mention)
            #expect(request.prompt == AppleIntelligenceSummarizer.buildPrompt(for: input))
            #expect(request.compactPrompt == AppleIntelligenceSummarizer.buildPrompt(for: input, compact: true))
            #expect(request.compactPrompt.contains("Report") == (displayLimit == 1))
            return "Review requested"
        })
        let result = await withCheckedContinuation { continuation in
            ai.summarizeWithOutcome(card: input, fingerprint: CardSummaryPolicy.fingerprint(for: input)) {
                _, _, value in continuation.resume(returning: value)
            }
        }
        guard case .success = result else { Issue.record("Missing result"); return }
    }

    @Test("Summary workers keep text and identity but never hold a preview or hidden rows")
    func summaryPayload() async throws {
        let attachment = NotificationAttachment(title: "Report", text: "Review", titleLink: nil, colorHex: nil,
                                                previewData: Data(repeating: 7, count: 65_536))
        let msg = DoorayNotification(title: "Sample", subtitle: nil, body: "Review this item.",
                                     deliveredDate: Date(), isTest: true, attachment: attachment)
        var card = ChannelCard(channelId: "1", title: "Sample", messages: [msg, msg])
        card.messageDisplayLimit = 1
        let input = card
        let ai = AppleIntelligenceSummarizer(availabilityOverride: .available, inferencer: { request, _ in
            #expect(request.card.id == input.id)
            #expect(request.card.overflowMessageCount == 0)
            #expect(request.card.messages.first?.attachment?.previewData == nil)
            #expect(request.prompt == AppleIntelligenceSummarizer.buildPrompt(for: input))
            #expect(request.compactPrompt == AppleIntelligenceSummarizer.buildPrompt(for: input, compact: true))
            return "Review requested"
        })
        let result = await withCheckedContinuation { continuation in
            ai.summarizeWithOutcome(card: input, fingerprint: "test") { _, _, value in continuation.resume(returning: value) }
        }
        guard case .success = result else { Issue.record("Missing result"); return }
        #expect(card.messages.first?.attachment?.previewData?.count == 65_536)
    }

    @Test("Post-render measurements capture delayed graphics growth and stop without another UI event",
          arguments: [MemoryOperation.boardFullScreenSettle, .boardOpenFollowUp, .boardCloseFollowUp, .boardRelayoutFollowUp])
    func delayedGraphics(operation: MemoryOperation) throws {
        let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 0))
        let scheduler = FakeScheduler(clock: clock)
        let graphics = LockedBox<UInt64>(10)
        let meter = OperationMemoryMeter(scheduler: scheduler, uptime: {
            UInt64(clock.now().timeIntervalSince1970 * 1_000_000_000)
        }, graphics: { graphics.value }, read: {
            .init(footprintKiB: 100 + graphics.value, rssKiB: 400, processPeakKiB: 900)
        })
        let records = LockedArray<String>()
        let stop = meter.begin(operation) { records.append($0.message) }
        scheduler.advance(by: 6.4)
        graphics.value = 200
        scheduler.advance(by: 0.2)
        graphics.value = 20
        scheduler.advance(by: 3.3)
        #expect(records.isEmpty)
        scheduler.advance(by: 0.3)
        #expect(scheduler.pendingCount == 1)
        #expect(records.count == 1)
        let line = try #require(records.last)
        #expect(line.contains("event=interval ") && line.contains("operation=\(operation.rawValue)"))
        #expect(line.contains("sampleMaxKiB=300") && line.contains("afterKiB=120"))
        #expect(line.contains("graphicsBeforeKiB=10") && line.contains("graphicsAfterKiB=20"))
        #expect(line.contains("graphicsMaxKiB=200") && line.contains("graphicsAtMaxKiB=200"))
        #expect(line.contains("processPeakAfterKiB=900"))
        graphics.value = 12
        scheduler.advance(by: 20)
        stop?()
        #expect(scheduler.pendingCount == 0)
        #expect(records.count == 2)
        #expect(records.last?.contains("event=recovery ") == true)
        #expect(records.last?.contains("footprintKiB=112") == true)
        #expect(records.last?.contains("graphicsKiB=12") == true)
        #expect(records.last?.contains("interval=1 ") == true)
    }

    @Test("Local placement records include real graphics ledger readings even when the value is zero")
    func placementLedger() throws {
        let meter = OperationMemoryMeter()
        let records = LockedArray<String>()
        let cancel = try #require(meter.begin(.boardWindowSettle) { records.append($0.message) })
        cancel()
        let line = try #require(records.last)
        #expect(line.contains("graphicsBeforeKiB="))
        #expect(line.contains("graphicsAfterKiB="))
        #expect(line.contains("sampleMaxAtUs="))
    }

    @Test("Rapid reversal separates placements and preserves unrelated measurements")
    func interruptedPlacement() {
        let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 0))
        let scheduler = FakeScheduler(clock: clock)
        let meter = OperationMemoryMeter(scheduler: scheduler, uptime: {
            UInt64(clock.now().timeIntervalSince1970 * 1_000_000_000)
        }, graphics: { nil })
        let records = LockedArray<String>()
        let ai = meter.begin(.aiInference) { records.append($0.message) }
        let cancel = meter.begin(.boardFullScreenSettle) { records.append($0.message) }
        scheduler.advance(by: 0.5)
        cancel?()
        #expect(records.last?.contains("event=interrupted ") == true)
        let stop = meter.begin(.boardWindowSettle) { records.append($0.message) }
        scheduler.advance(by: 10.2)
        #expect(records.count == 2)
        #expect(records.last?.contains("operation=boardWindowSettle") == true)
        #expect(records.last?.contains("overlap=true") == true)
        #expect(records.last?.contains("graphicsMaxKiB=") == false)
        #expect(scheduler.pendingCount == 2)
        ai?()
        stop?()
        scheduler.advance(by: 21)
        #expect(scheduler.pendingCount == 0)
        #expect(records.count == 3)
    }

    @Test("A worker that never returns cannot keep diagnostics sampling indefinitely")
    func stalledInference() {
        let clock = FakeClock()
        let scheduler = FakeScheduler(clock: clock)
        let meter = OperationMemoryMeter(scheduler: scheduler, uptime: {
            UInt64(clock.now().timeIntervalSince1970 * 1_000_000_000)
        })
        let records = LockedArray<String>()
        let late = meter.begin(.aiInference) { records.append($0.message) }
        scheduler.advance(by: 16)
        #expect(scheduler.pendingCount == 1)
        scheduler.advance(by: 45)
        #expect(scheduler.pendingCount == 0)
        #expect(records.count == 1)
        #expect(records.last?.contains("event=expired") == true)
        late?()
        #expect(records.count == 1)
    }

    @Test("Capacity limits do not evict existing work and a completed interval releases its slot")
    func boundedIntervals() {
        let scheduler = FakeScheduler(clock: FakeClock())
        let meter = OperationMemoryMeter(scheduler: scheduler)
        let records = LockedArray<String>()
        let ends = (0..<33).map { _ in meter.begin(.imageDownload) { records.append($0.message) } }
        #expect(records.count == 1)
        #expect(records.last?.contains("event=skipped") == true)
        ends[0]?()
        let last = meter.begin(.boardOpen) { records.append($0.message) }
        for end in ends.dropFirst() { end?() }
        last?()
        #expect(records.elements.filter { $0.contains("event=interval ") }.count == 33)
        #expect(records.last?.contains("operation=boardOpen") == true)
        #expect(scheduler.pendingCount == 0)
    }

    @Test("Shared samples see transient growth, negative deltas and overlapping work without attributing lifetime peaks")
    func concurrentIntervals() {
        let scheduler = FakeScheduler(clock: FakeClock())
        let sample = LockedBox<UInt64>(100)
        let meter = OperationMemoryMeter(scheduler: scheduler, read: {
            .init(footprintKiB: sample.value, rssKiB: 800, processPeakKiB: 900)
        })
        let records = LockedArray<String>()
        let first = meter.begin(.imageDownload) { records.append($0.message) }
        sample.value = 120
        let second = meter.begin(.boardRender) { records.append($0.message) }
        #expect(scheduler.pendingCount == 1)
        sample.value = 300
        scheduler.advance(by: 0.11)
        sample.value = 80
        second?()
        #expect(scheduler.pendingCount == 1)
        sample.value = 90
        first?()
        #expect(scheduler.pendingCount == 0)
        let lines = records.elements
        #expect(lines.count == 2)
        #expect(lines.allSatisfy { $0.contains("overlap=true") && $0.contains("sampleMaxKiB=300") })
        #expect(lines.contains { $0.contains("operation=boardRender") && $0.contains("deltaKiB=-40 ") })
        #expect(lines.contains { $0.contains("operation=imageDownload") && $0.contains("deltaKiB=-10 ") })
        #expect(lines.allSatisfy { $0.contains("processPeakBeforeKiB=900") && $0.contains("processPeakAfterKiB=900") })
    }

    @Test("An unavailable reading cannot masquerade as a drop to zero or keep the timer alive")
    func unavailableSample() {
        let scheduler = FakeScheduler(clock: FakeClock())
        let ok = LockedBox(true)
        let meter = OperationMemoryMeter(scheduler: scheduler, read: {
            ok.value ? .init(footprintKiB: 123, rssKiB: 456, processPeakKiB: 789) : nil
        })
        let records = LockedArray<String>()
        let end = meter.begin(.boardClose) { records.append($0.message) }
        ok.value = false
        end?()
        #expect(records.elements.first?.contains("event=unavailable") == true)
        #expect(records.elements.first?.contains("deltaKiB=") == false)
        #expect(scheduler.pendingCount == 0)
    }

    @Test("The meter and its timer do not retain one another when a caller drops its owner")
    func meterLifetime() {
        let scheduler = FakeScheduler(clock: FakeClock())
        weak var released: OperationMemoryMeter?
        do {
            let meter = OperationMemoryMeter(scheduler: scheduler)
            released = meter
            _ = meter.begin(.aiPrewarm) { _ in }
        }
        #expect(released == nil)
        #expect(scheduler.pendingCount == 0)
    }

    @Test("Summary attempts log process memory even on failure, without prompt or identifiers")
    func summaryMemory() async throws {
        try await withTempDirectoryAsync { dir in
            let file = dir.appendingPathComponent("memory.log")
            let logger = ConsoleLogger(filePath: file.path)
            let summarizer = AppleIntelligenceSummarizer(logger: logger, availabilityOverride: .available,
                inferencer: { _, _ in throw URLError(.cannotLoadFromNetwork) })
            let card = ChannelCard(channelId: "9876543210", title: "private-room", messages: [
                DoorayNotification(title: "private-room", subtitle: nil, body: "private-body",
                                   deliveredDate: Date(), isTest: false, channelId: "9876543210", channelSeq: 1)
            ])
            let outcome: CardSummaryOutcome = await withCheckedContinuation { continuation in
                summarizer.summarizeWithOutcome(card: card, fingerprint: "private-key") { _, _, result in
                    continuation.resume(returning: result)
                }
            }
            guard case .failed = outcome else { Issue.record("Expected inference failure"); return }
            logger.flush()
            let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
            #expect(lines.contains { $0.contains("operation=aiPrompt ") })
            #expect(lines.contains { $0.contains("event=inferenceStarted") && $0.contains("first=true") })
            let records = lines.filter { $0.contains("[memory]") && $0.contains("operation=aiInference") }
            #expect(records.count == 1)
            let record = try #require(records.first)
            #expect(record.contains("pid=\(getpid())"))
            #expect(record.contains("beforeKiB=") && record.contains("afterKiB=") && record.contains("sampleMaxKiB="))
            #expect(!record.contains("private-") && !record.contains("9876543210"))
        }
    }
}
