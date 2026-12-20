import Darwin
@testable import DoorayBoardAdapters
import DoorayBoardCore
import Foundation
import Testing

struct OperationMemoryTests {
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
                DoorayNotification(recId: 1, title: "private-room", subtitle: nil, body: "private-body",
                                   deliveredDate: Date(), isTest: false)
            ])
            let outcome: CardSummaryOutcome = await withCheckedContinuation { continuation in
                summarizer.summarizeWithOutcome(card: card, fingerprint: "private-key") { _, _, result in
                    continuation.resume(returning: result)
                }
            }
            guard case .failed = outcome else { Issue.record("Expected inference failure"); return }
            logger.flush()
            let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
            let records = lines.filter { $0.contains("[memory]") && $0.contains("operation=aiInference") }
            #expect(records.count == 1)
            let record = try #require(records.first)
            #expect(record.contains("pid=\(getpid())"))
            #expect(record.contains("beforeKiB=") && record.contains("afterKiB=") && record.contains("sampleMaxKiB="))
            #expect(!record.contains("private-") && !record.contains("9876543210"))
        }
    }
}
