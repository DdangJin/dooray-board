import AppKit
import DoorayBoardCore
@testable import DoorayBoardUI
import ObjectiveC
import XCTest

@MainActor
private final class PasteboardDouble: NSObject {
    var text: String?

    @objc func clearContents() -> Int {
        text = nil
        return 0
    }

    @objc(setString:forType:)
    func setString(_ value: String, forType type: String) -> Bool {
        guard type == NSPasteboard.PasteboardType.string.rawValue else { return false }
        text = value
        return true
    }
}

private final class SilentHapticFeedback: NSObject {
    @objc(performFeedbackPattern:performanceTime:)
    func perform(_ pattern: Int, performanceTime: Int) {}
}

@MainActor
final class MessageCopyMenuTests: XCTestCase {
    private let link = "https://example.com/review/77"
    private let message = "[Review Room] Taylor: Please review the draft.\nDraft\nRevision two"

    private func notification(link: String?) -> DoorayNotification {
        DoorayNotification(
            recId: 77, title: "Review Room", subtitle: nil, body: "Taylor: Please review the draft.",
            sender: "Taylor", cleanBody: "Please review the draft.", priority: .group,
            deliveredDate: Date(timeIntervalSince1970: 1_000), isTest: true, channelId: "77",
            attachment: NotificationAttachment(title: "Draft", text: "Revision two", titleLink: link, colorHex: nil)
        )
    }

    static func copiedText(_ action: () throws -> Void) throws -> String? {
        var text: String?
        try Self.withPasteboardDouble { pasteboard in
            try action()
            text = pasteboard.text
        }
        return text
    }

    private static func withPasteboardDouble(_ test: (PasteboardDouble) throws -> Void) throws {
        let pasteboard = PasteboardDouble()
        try Self.substituteClassGetter(on: NSPasteboard.self, selector: "generalPasteboard", returning: pasteboard) {
            try Self.withSilentHaptics { try test(pasteboard) }
        }
    }

    static func withSilentHaptics(_ test: () throws -> Void) throws {
        try substituteClassGetter(on: NSHapticFeedbackManager.self, selector: "defaultPerformer",
                                  returning: SilentHapticFeedback(), test)
    }

    private static func substituteClassGetter(on type: AnyClass, selector: String, returning value: AnyObject,
                                              _ test: () throws -> Void) throws {
        let getter = try XCTUnwrap(class_getClassMethod(type, NSSelectorFromString(selector)))
        // The original getter is never invoked, including during setup and restoration.
        let block: @convention(block) (AnyObject) -> AnyObject = { _ in value }
        let replacement = imp_implementationWithBlock(block)
        let original = method_setImplementation(getter, replacement)
        defer {
            method_setImplementation(getter, original)
            imp_removeBlock(replacement)
        }
        try test()
    }

    private func perform(_ title: String, in menu: NSMenu, capturing pasteboard: PasteboardDouble) throws -> String? {
        pasteboard.text = nil
        let index = try XCTUnwrap(menu.items.firstIndex { $0.title == title })
        menu.performActionForItem(at: index)
        return pasteboard.text
    }

    private func copyUsingVoiceOver(from card: NSView, capturing pasteboard: PasteboardDouble) throws -> String? {
        pasteboard.text = nil
        let action = try XCTUnwrap(card.accessibilityCustomActions()?.first { $0.name == "메시지 복사" })
        XCTAssertTrue(action.handler?() == true)
        return pasteboard.text
    }

    private func makeBoardCard(link: String?) -> BoardCardView {
        let card = ChannelCard(channelId: "77", title: "Review Room", messages: [notification(link: link)])
        return BoardCardView(
            frame: NSRect(x: 0, y: 0, width: 420, height: 260), card: card, isHighlighted: false, scale: .medium,
            onActivate: { _ in }, onDismiss: {}, onMute: { _ in }, onTogglePin: {}, onSnooze: { _ in },
            onOpenAttachmentLink: { _ in }, onToggleExpand: {}
        )
    }

    func testConversationCopyIncludesTextOnlyAttachment() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let first = notification(link: nil)
        let attachmentOnly = DoorayNotification(
            recId: 78, title: first.title, subtitle: nil, body: "",
            sender: first.sender, cleanBody: "", priority: .group,
            deliveredDate: first.deliveredDate.addingTimeInterval(1), isTest: true, channelId: first.channelId,
            attachment: NotificationAttachment(title: nil, text: "Approved without changes", titleLink: nil, colorHex: nil)
        )
        let channel = ChannelCard(channelId: "77", title: first.title, messages: [attachmentOnly, first])
        let board = BoardCardView(
            frame: NSRect(x: 0, y: 0, width: 420, height: 260), card: channel, isHighlighted: false, scale: .medium,
            onActivate: { _ in }, onDismiss: {}, onMute: { _ in }, onTogglePin: {}, onSnooze: { _ in },
            onOpenAttachmentLink: { _ in }, onToggleExpand: {}
        )
        let panel = BannerPanel(notification: first, settings: SettingsSnapshot(displayMode: .banner, toastDuration: 0))
        defer { panel.close() }
        panel.coalesce(attachmentOnly)
        panel.setExpanded(true, maxHeight: 220)
        let card = try XCTUnwrap(panel.contentView as? BannerCardView)
        let document = try XCTUnwrap(card.messageList?.documentView)
        XCTAssertTrue(document.subviews.contains {
            $0.accessibilityLabel()?.contains("Approved without changes") == true
        }, "The text is available in the expanded conversation")

        try Self.withPasteboardDouble { pasteboard in
            let expected = "[Review Room]\n(테스트) Taylor: Please review the draft.\nDraft\nRevision two\n(테스트) Taylor: Approved without changes"
            for (menu, all) in [(board.contextMenuForTesting(), "전체 대화 복사"),
                                (panel.contextMenuForTesting(), "묶인 메시지 모두 복사 (2건)")] {
                XCTAssertEqual(try perform("메시지 복사", in: menu, capturing: pasteboard),
                               "[Review Room] Taylor\nApproved without changes")
                XCTAssertEqual(try perform(all, in: menu, capturing: pasteboard), expected, all)
            }
        }
    }

    private func makeOverflowingBoardCard(newestFirst numbers: [Int]) -> BoardCardView {
        let messages = numbers.map { number in
            let attachment = number == 1
                ? NotificationAttachment(title: "Revision note", text: "Approved without changes", titleLink: nil, colorHex: nil)
                : nil
            return DoorayNotification(
                recId: Int64(number), title: "Review Room", subtitle: nil, body: "Update \(number)",
                sender: "Taylor", cleanBody: "Update \(number)", priority: .group,
                deliveredDate: Date(timeIntervalSince1970: Double(1_000 + number)),
                isTest: true, channelId: "77", attachment: attachment
            )
        }
        var card = ChannelCard(channelId: "77", title: "Review Room", messages: messages)
        card.messageDisplayLimit = 8
        return BoardCardView(
            frame: NSRect(x: 0, y: 0, width: 420, height: 260), card: card, isHighlighted: false,
            scale: .medium, isExpanded: true, onActivate: { _ in }, onDismiss: {}, onMute: { _ in }, onTogglePin: {},
            onSnooze: { _ in }, onOpenAttachmentLink: { _ in }, onToggleExpand: {}
        )
    }

    private func boardText(in view: NSView) -> [String] {
        let labels = view.subviews.compactMap { ($0 as? NSTextField)?.stringValue }
        return labels + view.subviews.flatMap { boardText(in: $0) }
    }

    private func expectedConversation(through latest: Int) -> String {
        let oldest = "[Review Room]\n(테스트) Taylor: Update 1\nRevision note\nApproved without changes"
        return oldest + (2...latest).map { "\n(테스트) Taylor: Update \($0)" }.joined()
    }

    func testBoardCopiesRetainedConversationWithoutDisplayingOverflow() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let board = makeOverflowingBoardCard(newestFirst: Array((1...9).reversed()))
        let labels = boardText(in: board)
        XCTAssertTrue(labels.contains("이전 메시지 1건 생략됨"))
        XCTAssertTrue(labels.contains { $0.contains("Update 2") })
        XCTAssertFalse(labels.contains { $0.contains("Update 1") || $0.contains("Approved without changes") })

        try Self.withPasteboardDouble { pasteboard in
            let menu = board.contextMenuForTesting()
            XCTAssertEqual(try perform("전체 대화 복사", in: menu, capturing: pasteboard),
                           expectedConversation(through: 9))
            XCTAssertEqual(try perform("메시지 복사", in: menu, capturing: pasteboard), "[Review Room] Taylor: Update 9")
        }
    }

    func testBoardCopiesRetainedConversationChronologicallyAfterReplay() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        // Replay reserves the last visible slot for Update 1, displacing Update 3 into overflow.
        let board = makeOverflowingBoardCard(newestFirst: [10, 9, 8, 7, 6, 5, 4, 1, 3, 2])
        let labels = boardText(in: board)
        XCTAssertTrue(labels.contains("이전 메시지 2건 생략됨"))
        XCTAssertTrue(labels.contains { $0.contains("Approved without changes") })
        XCTAssertFalse(labels.contains { $0.contains("Update 3") })

        try Self.withPasteboardDouble { pasteboard in
            XCTAssertEqual(try perform("전체 대화 복사", in: board.contextMenuForTesting(), capturing: pasteboard),
                           expectedConversation(through: 10))
        }
    }

    func testBoardMessageCopyMenuSeparatesTextFromAttachmentLink() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        try Self.withPasteboardDouble { pasteboard in
            let linkedCard = makeBoardCard(link: link)
            let menu = linkedCard.contextMenuForTesting()
            let toolbar = try XCTUnwrap(linkedCard.actionButtonsForTesting.first { $0.toolTip == "첨부 링크 복사" })
            XCTAssertTrue(toolbar.accessibilityPerformPress())
            XCTAssertEqual(pasteboard.text, link, "Toolbar remains link-first")
            XCTAssertEqual(try perform("첨부 링크 복사", in: menu, capturing: pasteboard), link)
            XCTAssertEqual(try perform("메시지 복사", in: menu, capturing: pasteboard), message)

            let unlinkedCard = makeBoardCard(link: nil)
            XCTAssertEqual(try perform("메시지 복사", in: unlinkedCard.contextMenuForTesting(), capturing: pasteboard), message)
            XCTAssertEqual(try copyUsingVoiceOver(from: unlinkedCard, capturing: pasteboard), message)
            XCTAssertEqual(try copyUsingVoiceOver(from: linkedCard, capturing: pasteboard), message,
                           "VoiceOver's 메시지 복사 must match the same-named menu action")
        }
    }

    func testBannerCopyFeedbackRestoresAfterNotificationUpdate() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let note = notification(link: link)
        let panel = BannerPanel(notification: note, motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) })
        defer { panel.close() }
        let card = try XCTUnwrap(panel.contentView as? BannerCardView)
        let button = try XCTUnwrap(card.actionButtons.compactMap { $0 as? PillActionButton }.first {
            $0.leadingSymbolNameForTesting == "doc.on.doc"
        })
        try Self.withPasteboardDouble { pasteboard in
            XCTAssertTrue(button.accessibilityPerformPress())
            XCTAssertEqual(pasteboard.text, link)
        }
        XCTAssertEqual(button.leadingSymbolNameForTesting, "checkmark")

        var enriched = note
        enriched.attachment = NotificationAttachment(title: "Draft", text: "Revision three", titleLink: link, colorHex: nil)
        panel.update(with: enriched, settings: SettingsSnapshot(displayMode: .banner))
        try await Task.sleep(for: .milliseconds(1_500))
        XCTAssertEqual(button.leadingSymbolNameForTesting, "doc.on.doc",
                       "An in-place enrichment must not leave copy feedback on the reused button.")
    }

    func testBannerMessageCopyMenuSeparatesTextFromAttachmentLink() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        try Self.withPasteboardDouble { pasteboard in
            let panel = BannerPanel(notification: notification(link: link))
            defer { panel.close() }
            let menu = panel.contextMenuForTesting()
            let card = try XCTUnwrap(panel.contentView as? BannerCardView)
            let toolbar = try XCTUnwrap(card.actionButtons.compactMap { $0 as? PillActionButton }
                .first { $0.toolTip == "첨부 링크 복사" })
            XCTAssertTrue(toolbar.accessibilityPerformPress())
            XCTAssertEqual(pasteboard.text, link, "Toolbar remains link-first")
            XCTAssertEqual(try perform("첨부 링크 복사", in: menu, capturing: pasteboard), link)
            XCTAssertEqual(try perform("메시지 복사", in: menu, capturing: pasteboard), message)
            XCTAssertEqual(try copyUsingVoiceOver(from: card, capturing: pasteboard), message,
                           "VoiceOver's 메시지 복사 must match the same-named menu action")

            panel.update(with: notification(link: nil), settings: SettingsSnapshot(displayMode: .banner))
            XCTAssertEqual(try perform("메시지 복사", in: panel.contextMenuForTesting(), capturing: pasteboard), message)
            XCTAssertEqual(try copyUsingVoiceOver(from: card, capturing: pasteboard), message)
        }
    }
}
