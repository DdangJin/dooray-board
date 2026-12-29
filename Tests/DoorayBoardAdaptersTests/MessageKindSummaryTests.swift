@testable import DoorayBoardAdapters
import DoorayBoardCore
import Foundation
import Testing

@Test func botRepeatsRequireSameServerSenderAndVisibleContent() {
    let clock = FakeClock()
    let engine = BoardEngine(clock: clock, calendar: SystemCalendar(),
                             settingsStore: InMemorySettingsStore(initial: SettingsSnapshot(displayMode: .dedicatedBoard)),
                             scheduler: FakeScheduler(clock: clock))
    func send(_ seq: Int64, _ sender: String?, hidden: Bool = false) {
        let row = DoorayChannelLogEntry(
            id: String(seq), channelId: "42", seq: seq, type: 2, senderId: sender, senderName: "Build",
            sentAt: clock.now().addingTimeInterval(Double(seq)), text: hidden ? "Hidden \(seq)" : "Build failed",
            isBotMessage: true, attachment: nil
        )
        let message = ServerMessageFactory.notification(
            for: row, title: "Team", thread: nil, isDirect: false, viewerId: "9", sender: row.senderName,
            mentionRule: MentionRule(), scope: .init(tenantHost: nil, accountGeneration: nil,
                                                     tenantDiscriminator: nil, accountDiscriminator: nil),
            visibility: hidden ? .senderOnly : .everything
        )
        engine.show(message)
    }
    send(1, "7")
    send(2, "7")
    send(3, "8")
    send(4, nil)
    send(5, nil)
    send(6, "7", hidden: true)
    send(7, "7", hidden: true)
    #expect(engine.snapshot.cards.flatMap(\.messages).map(\.repeatCount).sorted() == [1, 1, 1, 1, 1, 2])
}

@Test func mixedSummaryKeepsBotAttributionAfterMention() {
    var bot = DoorayNotification(title: "Team", subtitle: nil, body: "Build failed", priority: .bot,
                                 deliveredDate: .distantPast, isTest: false, channelId: "42", channelSeq: 1)
    bot.priority = .mention
    let human = DoorayNotification(title: "Team", subtitle: nil, body: "Checking the build",
                                   deliveredDate: .distantPast, isTest: false, channelId: "42", channelSeq: 2)
    let card = ChannelCard(channelId: "42", title: "Team", messages: [human, bot])
    for compact in [true, false] {
        let prompt = AppleIntelligenceSummarizer.buildPrompt(for: card, compact: compact)
        #expect(prompt.contains("- 봇: Build failed [멘션]"))
        #expect(prompt.contains("- 참여자: Checking the build"))
    }
}
