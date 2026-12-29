@testable import DoorayBoardCore
import Foundation
import Testing

@Suite("Long notifications stored cut")
struct CutNotificationTests {
    private let now = Date(timeIntervalSince1970: 1_796_173_200)
    private static let prefix = "배포 봇: "

    private func server(_ text: String) -> DoorayNotification {
        NotificationClassifier.makeNotification(
            recId: 0, title: "운영 알림", subtitle: nil, body: text, deliveredDate: now, isTest: false, channelId: "201",
            rule: MentionRule(), explicitSender: "배포 봇", inferSenderFromBody: false, channelLogId: "m5", channelSeq: 5
        )
    }

    /// macOS cuts the text first and then drops the blanks at its end.
    private func delivery(of text: String, length: Int = 1024) -> DoorayNotification {
        let body = String(decoding: Array((Self.prefix + text).utf16.prefix(length)), as: UTF16.self)
        return NotificationClassifier.makeNotification(
            recId: 7, title: "운영 알림", subtitle: nil, body: body.trimmingCharacters(in: .whitespacesAndNewlines),
            deliveredDate: now, isTest: false, rule: MentionRule()
        )
    }

    private static func text(_ shape: String) -> String {
        let room = 1024 - prefix.utf16.count
        switch shape {
        case "code": return "```\n[ 서버 ] 목록\n\n* 대상\n" + (1...200).map { "node-\($0)" }.joined(separator: "\n") + "\n```"
        case "prose": return (1...200).map { "\($0)번 항목을 확인했습니다" }.joined(separator: " ")
        // The cut falls inside the padding of a table row.
        case "table": return "```\n" + String(repeating: "a", count: room - 70) + String(repeating: " ", count: 90) + "| 다음 칸\n```"
        // The cut falls inside a surrogate pair.
        case "emoji": return String(repeating: "가", count: room - 1) + "🔔 이후 내용"
        // The cut falls inside the closing fence.
        case "fence": return "```\n" + String(repeating: "a", count: room - 7) + "\n```\n이후 내용"
        default: preconditionFailure(shape)
        }
    }

    @Test("A cut notification matches its whole message and then shows all of it",
          arguments: ["code", "prose", "table", "emoji", "fence"])
    func cutBodyMatches(shape: String) {
        let text = Self.text(shape)
        let (message, cut) = (server(text), delivery(of: text))
        #expect(cut.matchesDelivery(of: message))
        #expect(message.matchesDelivery(of: cut))
        #expect(cut.mergingDelivery(message, rule: MentionRule()).cleanBody == message.cleanBody)
        #expect(message.mergingDelivery(cut, rule: MentionRule()).cleanBody == message.cleanBody)
    }

    @Test("Text that merely starts alike is a different message")
    func onlyACutMayDiffer() {
        let text = Self.text("prose")
        #expect(!delivery(of: text, length: 1000).matchesDelivery(of: server(text)))
        #expect(!delivery(of: Self.text("table"), length: 960).matchesDelivery(of: server(Self.text("table").replacingOccurrences(of: "a ", with: "a b"))))
        #expect(!delivery(of: text).matchesDelivery(of: server(text.replacingOccurrences(of: "3번 항목", with: "3번 결과"))))
        #expect(!delivery(of: text).matchesDelivery(of: server(String(text.prefix(300)))))
        var other = server(text)
        other.sender = "다른 봇"
        #expect(!delivery(of: text).matchesDelivery(of: other))
    }

    @Test("A name announcing an attachment is not kept as the message's text")
    func senderNameIsNotText() {
        let message = server("")
        let named = NotificationClassifier.makeNotification(
            recId: 7, title: "운영 알림", subtitle: nil, body: "배포 봇", deliveredDate: now, isTest: false, rule: MentionRule()
        )
        #expect(named.matchesDelivery(of: message) && message.matchesDelivery(of: named))
        for merged in [named.mergingDelivery(message, rule: MentionRule()), message.mergingDelivery(named, rule: MentionRule())] {
            #expect(merged.cleanBody.isEmpty && merged.sender == "배포 봇" && merged.recId == 7)
        }
    }
}
