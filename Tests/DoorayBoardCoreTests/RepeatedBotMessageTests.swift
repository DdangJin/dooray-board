@testable import DoorayBoardCore
import Foundation
import Testing

@Suite("Repeated bot messages")
struct RepeatedBotMessageTests {
    private static let host = "board.example.invalid"
    private let now = Date(timeIntervalSince1970: 1_796_173_200)

    private func makeEngine() -> BoardEngine {
        let clock = FakeClock(initialDate: now)
        return BoardEngine(
            clock: clock, calendar: FakeCalendar(),
            settingsStore: InMemorySettingsStore(initial: SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .priorityAll)),
            scheduler: FakeScheduler(clock: clock)
        )
    }

    private func alert(_ seq: Int64, after seconds: TimeInterval? = nil, body: String = "디스크 사용량 90% 초과") -> DoorayNotification {
        var item = DoorayNotification(
            title: "서버 알람", subtitle: nil, body: body, sender: "알람봇", priority: .bot,
            deliveredDate: now.addingTimeInterval(seconds ?? Double(seq)), isTest: false, channelId: "101", channelSeq: seq, botSenderID: "777"
        )
        item.tenantHost = Self.host
        item.roomReadAccountGeneration = 1
        return item
    }

    private func counts(_ engine: BoardEngine) -> [Int] {
        engine.snapshot.cards.flatMap(\.messages).map(\.repeatCount)
    }

    @Test("Identical bot messages within five minutes share one row")
    func foldsServerMessages() {
        let engine = makeEngine()
        engine.showBatch([alert(1), alert(2), alert(3)], bypassFilter: false)
        #expect(counts(engine) == [3])

        engine.showBatch([alert(4, body: "디스크 사용량 95% 초과"), alert(5, after: 400)], bypassFilter: false)
        #expect(counts(engine) == [1, 1, 3])
    }

    @Test("Reading up to one of the repeats leaves only the later ones")
    func readsEachRepeat() {
        let engine = makeEngine()
        engine.showBatch([alert(1), alert(2), alert(3)], bypassFilter: false)
        engine.markRoomsRead([RoomReadReceipt(channelId: "101", through: 2)], tenantHost: Self.host, accountGeneration: 1)
        #expect(counts(engine) == [1])
        engine.markRoomsRead([RoomReadReceipt(channelId: "101", through: 3)], tenantHost: Self.host, accountGeneration: 1)
        #expect(engine.snapshot.cards.isEmpty)
    }

    @Test("A repeat that arrives twice is counted once")
    func countsEachMessageOnce() {
        let engine = makeEngine()
        engine.showBatch([alert(1), alert(2)], bypassFilter: false)
        engine.showBatch([alert(2)], bypassFilter: false)
        #expect(counts(engine) == [2])
    }

    @Test("An edited repeat leaves the shared row", arguments: [Int64(1), 2, 3])
    func editSeparatesRepeat(edited: Int64) {
        let engine = makeEngine()
        engine.showBatch([alert(1), alert(2), alert(3)], bypassFilter: false)
        engine.applyMessageChange(
            MessageChange(channelId: "101", seq: edited, kind: .edited("디스크 정리 완료")), tenantHost: Self.host, accountGeneration: 1
        )
        let rows = engine.snapshot.cards.flatMap(\.messages)
        #expect(rows.map(\.repeatCount).sorted() == [1, 2])
        #expect(rows.first { $0.repeatCount == 1 }?.revision?.editedText == "디스크 정리 완료")
        #expect(rows.first { $0.repeatCount == 1 }?.channelSeq == edited)
        #expect(rows.first { $0.repeatCount == 2 }?.revision == nil)

        // Its own read position still applies.
        engine.markRoomsRead([RoomReadReceipt(channelId: "101", through: 3)], tenantHost: Self.host, accountGeneration: 1)
        #expect(engine.snapshot.cards.isEmpty)
    }

    @Test("Every repeat is checked for changes missed while disconnected")
    func reportsEverySequence() {
        let engine = makeEngine()
        engine.showBatch([alert(1), alert(2), alert(3)], bypassFilter: false)
        #expect(engine.retainedMessageSequences(tenantHost: Self.host, accountGeneration: 1) == ["101": [1, 2, 3]])
    }
}
