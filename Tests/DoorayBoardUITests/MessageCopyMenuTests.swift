import AppKit
import DoorayBoardCore
@testable import DoorayBoardUI
import ObjectiveC
import XCTest

@MainActor
private final class PasteboardDouble {
    // AppKit also accesses the general pasteboard while dispatching menu actions.
    let board = NSPasteboard.withUniqueName()

    var text: String? {
        get { board.string(forType: .string) }
        set {
            board.clearContents()
            if let newValue { XCTAssertTrue(board.setString(newValue, forType: .string)) }
        }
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

    private func notification(link: String?, recId: Int64 = 77) -> DoorayNotification {
        DoorayNotification(
            recId: recId, title: "Review Room", subtitle: nil, body: "Taylor: Please review the draft.",
            sender: "Taylor", cleanBody: "Please review the draft.", priority: .group,
            deliveredDate: Date(timeIntervalSince1970: Double(923 + recId)), isTest: true, channelId: "77",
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
        defer { pasteboard.board.releaseGlobally() }
        try Self.substituteClassGetter(on: NSPasteboard.self, selector: "generalPasteboard", returning: pasteboard.board) {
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

    func testMaskingBlocksCurrentAndPreviouslyOfferedCopies() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let thread = ThreadIdentity(channelId: "77", parentRoom: "Review Room", topic: "Draft Approval")
        func reply(_ id: Int64, body: String) -> DoorayNotification {
            DoorayNotification(
                recId: id, title: "Review Room > Draft Approval", subtitle: nil, body: body,
                sender: "Taylor", cleanBody: body, priority: .group,
                deliveredDate: Date(timeIntervalSince1970: Double(id)), isTest: true, channelId: thread.channelId,
                attachment: NotificationAttachment(title: "Draft", text: "Revision two", titleLink: link, colorHex: nil),
                thread: thread
            )
        }
        let first = reply(77, body: "Read the original draft.")
        let latest = reply(78, body: "Review the new draft.")
        let channel = ChannelCard(channelId: thread.channelId, title: latest.title,
                                  messages: [latest, first], summaryText: "Needs review")
        let frame = NSRect(x: 0, y: 0, width: 420, height: 260)
        let board = BoardCardView(
            frame: frame, card: channel, isHighlighted: false, scale: .medium,
            onActivate: { _ in }, onDismiss: {}, onMute: { _ in }, onTogglePin: {}, onSnooze: { _ in },
            onOpenAttachmentLink: { _ in }, onToggleExpand: {}
        )
        let panel = BannerPanel(notification: first, settings: SettingsSnapshot(displayMode: .banner, toastDuration: 0))
        defer { panel.close() }
        panel.coalesce(latest)
        let banner = try XCTUnwrap(panel.contentView as? BannerCardView)
        let surfaces: [(view: NSView, menu: () -> NSMenu, buttons: () -> [NSView], copyTitles: [String])] = [
            (board, board.contextMenuForTesting, { board.actionButtonsForTesting },
             ["메시지 복사", "전체 대화 복사", "첨부 링크 복사", "AI 요약 복사"]),
            (banner, panel.contextMenuForTesting, { banner.actionButtons },
             ["메시지 복사", "묶인 메시지 모두 복사 (2건)", "첨부 링크 복사"]),
        ]
        func apply(_ settings: SettingsSnapshot) {
            board.configure(
                frame: frame, card: channel, isHighlighted: false, scale: .medium, isDense: false,
                isExpanded: false, fontMultiplier: 1, useDeepLinkOnCardClick: true,
                privacyModeEnabled: settings.masksNotificationContent,
                mentionMatcher: DefaultMentionRangeMatcher(), mentionRule: MentionRule()
            )
            panel.updateSettings(settings)
        }

        try Self.withPasteboardDouble { pasteboard in
            let clear = SettingsSnapshot(displayMode: .banner, toastDuration: 0)
            let sentinel = "Existing clipboard entry"
            for setting in [\SettingsSnapshot.privacyModeEnabled, \.hideFromScreenSharing] {
                apply(clear)
                let offered = try surfaces.map { surface in
                    let menu = surface.menu()
                    let items = try surface.copyTitles.map { title in
                        let item = try XCTUnwrap(menu.items.first { $0.title == title })
                        XCTAssertTrue(item.isEnabled, title)
                        pasteboard.text = nil
                        // Dispatch directly: this loop checks copy and revocation, not AppKit's menu flash.
                        let action = try XCTUnwrap(item.action)
                        let target = try XCTUnwrap(item.target)
                        XCTAssertTrue(NSApp.sendAction(action, to: target, from: item), title)
                        XCTAssertNotNil(pasteboard.text, title)
                        return item
                    }
                    let voiceOver = try XCTUnwrap(surface.view.accessibilityCustomActions()?.first { $0.name == "메시지 복사" })
                    let toolbar = try XCTUnwrap(surface.buttons().compactMap { $0 as? PillActionButton }
                        .first { $0.toolTip == "첨부 링크 복사" && !$0.isHidden })
                    XCTAssertTrue(toolbar.accessibilityPerformPress())
                    XCTAssertEqual(pasteboard.text, link)
                    return (items: items, voiceOver: voiceOver, toolbar: toolbar)
                }

                var masked = clear
                masked[keyPath: setting] = true
                apply(masked)

                for (surface, stale) in zip(surfaces, offered) {
                    let menu = surface.menu()
                    XCTAssertTrue(menu.items.contains { $0.title.hasSuffix("열기") && $0.action != nil },
                                  "Opening the original remains supported")
                    for title in surface.copyTitles {
                        let item = try XCTUnwrap(menu.items.first { $0.title == title })
                        XCTAssertFalse(item.isEnabled, title)
                        pasteboard.text = sentinel
                        menu.performActionForItem(at: menu.index(of: item))
                        XCTAssertEqual(pasteboard.text, sentinel, title)
                    }
                    XCTAssertFalse(surface.view.accessibilityCustomActions()?.contains { $0.name == "메시지 복사" } == true)
                    let toolbar = try XCTUnwrap(surface.buttons().compactMap { $0 as? PillActionButton }
                        .first { $0.toolTip == "첨부 링크 복사" })
                    XCTAssertFalse(toolbar.accessibilityPerformPress())

                    for item in stale.items {
                        pasteboard.text = sentinel
                        let action = try XCTUnwrap(item.action)
                        let target = try XCTUnwrap(item.target)
                        XCTAssertTrue(NSApp.sendAction(action, to: target, from: item))
                        XCTAssertEqual(pasteboard.text, sentinel, item.title)
                    }
                    pasteboard.text = sentinel
                    XCTAssertEqual(stale.voiceOver.handler?(), false)
                    XCTAssertEqual(pasteboard.text, sentinel, "VoiceOver action captured before masking")
                    _ = stale.toolbar.accessibilityPerformPress()
                    XCTAssertEqual(pasteboard.text, sentinel, "Copy button captured before masking")
                }

                apply(clear)
                for surface in surfaces {
                    let copied = try perform("메시지 복사", in: surface.menu(), capturing: pasteboard)
                    XCTAssertTrue(copied?.contains("Review the new draft.") == true)
                }
            }
        }
    }

    private func verifyCopyRevocation(
        view: NSView, menu: NSMenu, toolbar: PillActionButton, copyTitles: [String],
        revoke: () -> Void, mask: () -> Void
    ) throws {
        let voiceOver = try XCTUnwrap(view.accessibilityCustomActions()?.first { $0.name == "메시지 복사" })
        let items = try copyTitles.map { title in try XCTUnwrap(menu.items.first { $0.title == title }) }
        try Self.withPasteboardDouble { pasteboard in
            for title in copyTitles {
                XCTAssertNotNil(try perform(title, in: menu, capturing: pasteboard), title)
            }
            XCTAssertTrue(voiceOver.handler?() == true)
            XCTAssertEqual(pasteboard.text, message)
            XCTAssertTrue(toolbar.accessibilityPerformPress())
            XCTAssertEqual(pasteboard.text, link)

            let sentinel = "Existing clipboard entry"
            for masked in [false, true] {
                if masked { mask() } else { revoke() }
                for item in items {
                    pasteboard.text = sentinel
                    XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: try XCTUnwrap(item.target), from: item))
                    XCTAssertEqual(pasteboard.text, sentinel, item.title)
                }
                pasteboard.text = sentinel
                XCTAssertEqual(voiceOver.handler?(), false)
                XCTAssertEqual(pasteboard.text, sentinel, "Previously offered VoiceOver copy")
                pasteboard.text = sentinel
                XCTAssertFalse(toolbar.accessibilityPerformPress())
                XCTAssertEqual(pasteboard.text, sentinel, "Previously offered toolbar copy")
            }
        }
    }

    func testDetachedBoardCardRejectsPreviouslyOfferedCopies() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let panel = DedicatedBoardPanel(frame: NSRect(x: -5000, y: -5000, width: 1000, height: 600))
        defer { panel.close() }
        let card = ChannelCard(channelId: "77", title: "Review Room", messages: [notification(link: link)],
                               summaryText: "Needs review")
        let other = ChannelCard(channelId: "80", title: "Other Room", messages: [
            DoorayNotification(recId: 80, title: "Other Room", subtitle: nil, body: "Other notification",
                               deliveredDate: Date(timeIntervalSince1970: 1_000), isTest: true, channelId: "80"),
        ])
        panel.update(snapshot: BoardSnapshot(cards: [card, other]), settings: SettingsSnapshot())
        panel.showWithoutActivating()
        XCTAssertTrue(panel.isVisible)
        let view = try XCTUnwrap(panel.cardViewsForTesting.first { $0.displayedTitleTextForTesting == card.title })
        XCTAssertTrue(view.window === panel)
        let toolbar = try XCTUnwrap(view.actionButtonsForTesting.first { $0.toolTip == "첨부 링크 복사" })
        try verifyCopyRevocation(
            view: view, menu: view.contextMenuForTesting(), toolbar: toolbar,
            copyTitles: ["메시지 복사", "전체 대화 복사", "첨부 링크 복사", "AI 요약 복사"],
            revoke: {
                panel.update(snapshot: BoardSnapshot(cards: [other]), settings: SettingsSnapshot())
                XCTAssertNil(view.window)
                XCTAssertEqual(panel.cardViewsForTesting.count, 1)
            },
            mask: {
                panel.update(snapshot: BoardSnapshot(cards: [other]), settings: SettingsSnapshot(privacyModeEnabled: true))
            }
        )
    }

    func testHiddenBannerRejectsPreviouslyOfferedCopies() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let panel = BannerPanel(notification: notification(link: link),
                                settings: SettingsSnapshot(displayMode: .banner, toastDuration: 0))
        defer { panel.close() }
        panel.coalesce(notification(link: nil, recId: 76))
        panel.setFrameOrigin(NSPoint(x: -5000, y: -5000))
        panel.showWithoutActivating()
        XCTAssertTrue(panel.isVisible)
        let view = try XCTUnwrap(panel.contentView as? BannerCardView)
        let toolbar = try XCTUnwrap(view.actionButtons.compactMap { $0 as? PillActionButton }
            .first { $0.toolTip == "첨부 링크 복사" })
        try verifyCopyRevocation(
            view: view, menu: panel.contextMenuForTesting(), toolbar: toolbar,
            copyTitles: ["메시지 복사", "묶인 메시지 모두 복사 (2건)", "첨부 링크 복사"],
            revoke: {
                panel.setSpaceHidden(true)
                panel.orderOut(nil)
                XCTAssertFalse(panel.isVisible)
            },
            mask: { panel.updateSharingType(hideFromScreenSharing: true) }
        )
        panel.updateSettings(SettingsSnapshot(displayMode: .banner, toastDuration: 0))
        panel.setSpaceHidden(false)
        panel.showWithoutActivating()
        try Self.withPasteboardDouble { pasteboard in
            XCTAssertEqual(try perform("메시지 복사", in: panel.contextMenuForTesting(), capturing: pasteboard), message)
        }
    }

    func testBannerCopyFeedbackRestoresAfterNotificationUpdate() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let note = notification(link: link)
        let panel = BannerPanel(notification: note, motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) })
        panel.copyFeedbackDuration = 0.02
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
        let deadline = Date().addingTimeInterval(30)
        while panel.isCopyFeedbackPendingForTesting, Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(button.leadingSymbolNameForTesting, "doc.on.doc",
                       "An in-place enrichment must not leave copy feedback on the reused button.")
    }

    func testReversedBannerDeliveryKeepsCopyAndVoiceOverInDisplayOrder() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let newest = notification(link: link)
        let tied = DoorayNotification(
            recId: 78, title: newest.title, subtitle: nil, body: "Ready for review.", sender: "Jordan",
            cleanBody: "Ready for review.", deliveredDate: newest.deliveredDate, isTest: true, channelId: newest.channelId
        )
        let earlier = DoorayNotification(
            recId: 79, title: newest.title, subtitle: nil, body: "First draft.", sender: "Avery",
            cleanBody: "First draft.", deliveredDate: newest.deliveredDate.addingTimeInterval(-60), isTest: true,
            channelId: newest.channelId,
            attachment: NotificationAttachment(title: "First file", text: nil, titleLink: "https://example.com/old", colorHex: nil)
        )
        let panel = BannerPanel(notification: newest, motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) })
        defer { panel.close() }
        panel.coalesce(earlier)
        let card = try XCTUnwrap(panel.contentView as? BannerCardView)

        XCTAssertEqual(panel.bodyTextForTesting, "Taylor: Please review the draft.")
        XCTAssertTrue(card.accessibilityLabel()?.contains("Taylor") == true)
        XCTAssertTrue(panel.attachmentTitleForTesting?.hasPrefix("Draft") == true)
        try Self.withPasteboardDouble { pasteboard in
            let menu = panel.contextMenuForTesting()
            let toolbar = try XCTUnwrap(card.actionButtons.compactMap { $0 as? PillActionButton }
                .first { $0.toolTip == "첨부 링크 복사" })
            XCTAssertTrue(toolbar.accessibilityPerformPress())
            XCTAssertEqual(pasteboard.text, link)
            XCTAssertEqual(try perform("첨부 링크 복사", in: menu, capturing: pasteboard), link)
            XCTAssertEqual(try perform("메시지 복사", in: menu, capturing: pasteboard), message)
            XCTAssertEqual(try copyUsingVoiceOver(from: card, capturing: pasteboard), message)

            panel.coalesce(tied)
            var enrichedEarlier = earlier
            enrichedEarlier.attachment = NotificationAttachment(title: "First file revised", text: nil,
                                                                 titleLink: earlier.attachment?.titleLink, colorHex: nil)
            panel.update(with: enrichedEarlier)
            XCTAssertEqual(panel.bodyTextForTesting, "Jordan: Ready for review.")
            XCTAssertTrue(card.accessibilityLabel()?.contains("Jordan") == true)
            XCTAssertNil(panel.attachmentTitleForTesting)
            let updatedMenu = panel.contextMenuForTesting()
            XCTAssertFalse(updatedMenu.items.contains { $0.title == "첨부 링크 복사" })
            XCTAssertEqual(try copyUsingVoiceOver(from: card, capturing: pasteboard),
                           "[Review Room] Jordan: Ready for review.")
            XCTAssertEqual(try perform("묶인 메시지 모두 복사 (3건)", in: updatedMenu, capturing: pasteboard),
                           "[Review Room]\n(테스트) Avery: First draft.\nFirst file revised\n(테스트) Taylor: Please review the draft.\nDraft\nRevision two\n(테스트) Jordan: Ready for review.")

            panel.setExpanded(true, maxHeight: 420)
            let document = try XCTUnwrap(card.messageList?.documentView)
            let labels = (document.accessibilityChildren() ?? []).compactMap { ($0 as? NSView)?.accessibilityLabel() }
            XCTAssertEqual(labels.count, 3)
            XCTAssertEqual(labels.map { $0.components(separatedBy: ", ").first }, ["Avery", "Taylor", "Jordan"])
            XCTAssertTrue(labels.first?.contains("First file revised") == true)
        }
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

    func testOpenBannerAndCardContextMenusWithdrawWhenPrivacyTurnsOn() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let first = notification(link: link)
        let second = notification(link: nil, recId: 76)

        // 1. BannerPanel withdraws open trackingContextMenu when privacyModeEnabled becomes true.
        let panel = BannerPanel(notification: first, settings: SettingsSnapshot(displayMode: .banner, toastDuration: 0))
        defer { panel.close() }
        panel.coalesce(second)
        let bannerMenu = panel.contextMenuForTesting()
        XCTAssertFalse(bannerMenu.items.isEmpty)
        panel.setTrackingContextMenuForTesting(bannerMenu)
        panel.updateSettings(SettingsSnapshot(displayMode: .banner, toastDuration: 0, privacyModeEnabled: true))
        XCTAssertTrue(bannerMenu.items.isEmpty)

        // 2. BoardCardView withdraws open trackingContextMenu on privacy mask and blocks contextToggleExpand.
        let card = ChannelCard(channelId: "77", title: "Review Room", messages: [second, first])
        let cardView = BoardCardView(
            frame: NSRect(x: 0, y: 0, width: 420, height: 300),
            card: card,
            isHighlighted: false,
            scale: .medium,
            onActivate: { _ in },
            onDismiss: {},
            onMute: { _ in },
            onTogglePin: {},
            onOpenAttachmentLink: { _ in }
        )
        let cardMenu = cardView.contextMenuForTesting()
        XCTAssertFalse(cardMenu.items.isEmpty)
        cardView.setTrackingContextMenuForTesting(cardMenu)
        cardView.configure(
            frame: cardView.frame,
            card: card,
            isHighlighted: false,
            scale: .medium,
            isDense: false,
            isExpanded: false,
            fontMultiplier: 1.0,
            useDeepLinkOnCardClick: true,
            privacyModeEnabled: true,
            mentionMatcher: DefaultMentionRangeMatcher(),
            mentionRule: MentionRule()
        )
        XCTAssertTrue(cardMenu.items.isEmpty)
        cardView.performContextToggleExpandForTesting()
        XCTAssertFalse(cardView.isExpandedForTesting)
    }
}
