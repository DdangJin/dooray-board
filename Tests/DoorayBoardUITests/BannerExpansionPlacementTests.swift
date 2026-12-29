import AppKit
import DoorayBoardCore
@testable import DoorayBoardUI
import XCTest

@MainActor
final class BannerExpansionPlacementTests: XCTestCase {
    func testPhotoCollapseWhenNeighborExpands() throws {
        for position in [BannerPosition.topLeft, .topCenter, .topRight, .bottomRight] {
            for scale in [70, 100, 160] {
                for reduced in [false, true] {
                    let f = Fixture(position: position, scale: scale, duration: 0)
                    f.reduced = reduced
                    defer { f.coordinator.stop() }
                    var photo = f.message(3, room: "Photos")
                    photo.attachment = NotificationAttachment(title: nil, text: nil, titleLink: nil, colorHex: nil,
                                                              previewData: Data(base64Encoded: BannerMediaTests.photo))
                    let dm = (4...9).map { f.message($0, room: "DM", priority: .dm) }
                    f.coordinator.apply(([f.message(1, room: "Photos"), f.message(2, room: "Photos"), photo] + dm).map { .showBanner($0) })
                    let panels = f.coordinator.activeBannerPanelsForTesting
                    let p = try XCTUnwrap(panels.first { $0.notification.title == "Photos" })
                    let other = try XCTUnwrap(panels.first { $0 !== p })
                    let size = p.cardSize
                    for _ in 0..<2 {
                        p.onToggleExpansionRequested?(p)
                        XCTAssertTrue(p.isExpanded)
                        other.onToggleExpansionRequested?(other)
                        XCTAssertFalse(p.isExpanded)
                        XCTAssertTrue(other.isExpanded)
                        assertFrames(panels, fit: f.rect)
                        XCTAssertEqual(p.cardSize, size)
                        XCTAssertEqual(p.frame.size, size)
                        XCTAssertEqual(p.contentView?.bounds.size, size)
                        XCTAssertEqual(try XCTUnwrap(p.contentView?.subviews.map(\.frame.height).max()), size.height - 8, accuracy: 1)
                        XCTAssertEqual(try XCTUnwrap(p.contentBottomInsetForTesting), 14, accuracy: 1)
                    }
                }
            }
        }
    }

    func testFullWidthBannerKeepsItsFrameAndControlsOnTheTargetDisplay() throws {
        for position in BannerPosition.allCases {
            let fixture = Fixture(position: position, duration: 0)
            fixture.width = 360
            let coordinator = fixture.coordinator
            defer { coordinator.stop() }
            coordinator.apply((1...2).map { .showBanner(fixture.message($0, room: "Group")) })
            let panel = try XCTUnwrap(coordinator.activeBannerPanelsForTesting.last)
            let visible = NSRect(displayRect: fixture.rect)

            for expanded in [false, true, false] {
                if panel.isExpanded != expanded { panel.onToggleExpansionRequested?(panel) }
                XCTAssertEqual(panel.isExpanded, expanded)
                XCTAssertTrue(panel.isVisible)
                XCTAssertEqual(panel.frame.width, BannerPanel.cardWidth)
                XCTAssertFalse(panel.canBecomeKey)
                XCTAssertFalse(panel.canBecomeMain)
                let card = try XCTUnwrap(panel.contentView as? BannerCardView)
                card.layoutSubtreeIfNeeded()
                let context = "\(position), expanded: \(expanded)"
                XCTAssertTrue(visible.contains(panel.frame), "\(context): \(panel.frame) outside \(visible)")
                XCTAssertFalse(card.actionButtons.isEmpty)
                for button in card.actionButtons where !button.isHiddenOrHasHiddenAncestor {
                    let onScreen = panel.convertToScreen(button.convert(button.bounds, to: nil))
                    XCTAssertTrue(visible.contains(onScreen), "\(context): \(button.toolTip ?? "button") outside \(visible): \(onScreen)")
                }
            }
        }
    }

    func testNarrowDisplayKeepsBannerAndActionsOutOfAdjacentDisplays() throws {
        for position in BannerPosition.allCases {
            let fixture = Fixture(position: position, scale: 160, duration: 0)
            fixture.includeAdjacentDisplays = true
            fixture.settings.targetDisplayName = "TestDisplay"
            fixture.settings.targetDisplayId = 1
            fixture.settings.useDeepLinkOnCardClick = false
            let coordinator = fixture.coordinator
            defer { coordinator.stop() }
            coordinator.onCardSnooze = { _, _ in }
            var latest = fixture.message(2, room: "A long conversation title that needs to truncate", priority: .mention)
            latest.thread = ThreadIdentity(channelId: "300300", parentRoom: latest.title, topic: "A long thread topic")
            latest.attachment = NotificationAttachment(title: "Attached note", text: "Details",
                                                       titleLink: "https://example.com/note", colorHex: nil)
            var first = fixture.message(1, room: latest.title, priority: .mention)
            first.thread = latest.thread
            coordinator.apply([.showBanner(first), .showBanner(latest)])
            let panel = try XCTUnwrap(coordinator.activeBannerPanelsForTesting.last)
            let card = try XCTUnwrap(panel.contentView as? BannerCardView)

            var wideFrame: NSRect?
            for (width, expanded) in [(640.0, true), (320, true), (320, false), (320, true), (640, true)] {
                fixture.width = width
                coordinator.relayoutIfNeeded()
                if panel.isExpanded != expanded { panel.onToggleExpansionRequested?(panel) }
                XCTAssertEqual(panel.isExpanded, expanded)
                XCTAssertTrue(panel.isVisible)
                XCTAssertTrue(coordinator.activeBannerPanelsForTesting.last === panel)
                card.layoutSubtreeIfNeeded()
                let context = "\(position), target width: \(width), expanded: \(expanded)"
                let target = NSRect(displayRect: fixture.rect)
                if width < BannerPanel.cardWidth {
                    XCTAssertEqual(panel.frame.width, width, context)
                } else if let wideFrame {
                    XCTAssertEqual(panel.frame, wideFrame, context)
                } else {
                    wideFrame = panel.frame
                }
                XCTAssertTrue(target.contains(panel.frame), "\(context): panel outside target: \(panel.frame)")
                for neighbor in fixture.adjacentRects {
                    XCTAssertFalse(NSRect(displayRect: neighbor).intersects(panel.frame), "\(context): panel overlaps an adjacent monitor")
                }

                let buttons = card.actionButtons.filter { !$0.isHiddenOrHasHiddenAncestor }
                XCTAssertEqual(buttons.count, expanded ? 6 : 3, context)
                for button in buttons {
                    let inCard = button.convert(button.bounds, to: card)
                    let onScreen = panel.convertToScreen(button.convert(button.bounds, to: nil))
                    XCTAssertGreaterThan(inCard.width, 0, context)
                    XCTAssertGreaterThan(inCard.height, 0, context)
                    XCTAssertTrue(card.bounds.contains(inCard), "\(context): \(button.toolTip ?? "button") outside panel: \(inCard)")
                    XCTAssertTrue(target.contains(onScreen), "\(context): \(button.toolTip ?? "button") outside target: \(onScreen)")
                    let center = card.convert(NSPoint(x: inCard.midX, y: inCard.midY), to: card.superview)
                    let hit = card.hitTest(center)
                    XCTAssertTrue(hit === button || hit?.isDescendant(of: button) == true,
                                  "\(context): \(button.toolTip ?? "button") cannot be hit")
                }
                if expanded {
                    let list = try XCTUnwrap(card.messageList)
                    XCTAssertTrue(card.bounds.contains(list.convert(list.bounds, to: card)), context)
                    XCTAssertFalse(list.hasHorizontalScroller, context)
                    XCTAssertLessThanOrEqual(try XCTUnwrap(list.documentView).frame.width, list.contentView.bounds.width + 0.5,
                                             "\(context): message rows must wrap to the visible viewport")
                }
            }
        }
    }

    func testExpandedStackFitsEveryAnchorAndFontScale() throws {
        for position in [BannerPosition.topLeft, .topCenter, .topRight, .bottomRight] {
            for scale in [70, 100, 160] {
                let fixture = Fixture(position: position, scale: scale, duration: 0)
                let coordinator = fixture.coordinator
                defer { coordinator.stop() }
                fixture.populateStack()
                let panels = coordinator.activeBannerPanelsForTesting
                let expanded = try XCTUnwrap(panels.last)
                let collapsedFrame = expanded.frame
                expanded.onToggleExpansionRequested?(expanded)

                XCTAssertTrue(expanded.isExpanded)
                XCTAssertFalse(expanded.canBecomeKey)
                XCTAssertGreaterThan(expanded.frame.height, collapsedFrame.height)
                XCTAssertLessThanOrEqual(expanded.frame.height, 480 * max(1, CGFloat(scale) / 100))
                XCTAssertEqual(position == .bottomRight ? expanded.frame.minY : expanded.frame.maxY,
                               position == .bottomRight ? collapsedFrame.minY : collapsedFrame.maxY, accuracy: 0.5)
                XCTAssertEqual(expanded.frame.minX, collapsedFrame.minX, accuracy: 0.5)
                XCTAssertEqual(panels.filter(\.isVisible).count, 4)
                XCTAssertFalse(panels.contains(where: \.hasDismissTimerForTesting))
                assertFrames(panels, fit: fixture.rect)
            }
        }
    }

    func testFourGroupedBannersKeepHeaderAndActionsOutsideViewport() throws {
        for position in BannerPosition.allCases {
            for scale in [70, 100, 160] {
                let fixture = Fixture(position: position, scale: scale)
                let overlay = fixture.coordinator
                defer { overlay.stop() }
                fixture.height = 600
                for i in 0..<4 {
                    let notes = (1...3).map { fixture.message(i * 10 + $0, room: "Group \(i)") }
                    overlay.apply(notes.map(BoardEffect.showBanner))
                }
                let panels = overlay.activeBannerPanelsForTesting
                let panel = try XCTUnwrap(panels.last)
                panel.onToggleExpansionRequested?(panel)
                for height: CGFloat in [600, 875] {
                    fixture.height = height
                    overlay.relayoutIfNeeded()
                    assertFrames(panels.filter(\.isVisible), fit: fixture.rect)
                    let card = try XCTUnwrap(panel.contentView as? BannerCardView)
                    let list = try XCTUnwrap(card.messageList)
                    let viewport = list.convert(list.bounds, to: card)
                    let header = try XCTUnwrap(card.expansionHeader)
                    let open = try XCTUnwrap(card.actionButtons.first { $0.toolTip == "대화방 열기" })
                    XCTAssertGreaterThanOrEqual(viewport.height, 95.5)
                    XCTAssertLessThanOrEqual(viewport.maxY, header.convert(header.bounds, to: card).minY)
                    XCTAssertGreaterThanOrEqual(viewport.minY, open.convert(open.bounds, to: card).maxY)
                    XCTAssertTrue(card.bounds.contains(open.convert(open.bounds, to: card)))
                    XCTAssertFalse(list.hasHorizontalScroller)
                }
                panel.onToggleExpansionRequested?(panel)
                XCTAssertTrue(panels.allSatisfy(\.isVisible))
            }
        }
    }

    func testCollapsedOverflowHidesOldestAndRestoresSurvivor() throws {
        for position in [BannerPosition.topRight, .bottomRight] {
            let fixture = Fixture(position: position, duration: 30)
            fixture.width = 640
            let coordinator = fixture.coordinator
            defer { coordinator.stop() }
            let notes = (1...4).map { fixture.message($0, room: "Room \($0)") }
            coordinator.apply(notes.map(BoardEffect.showBanner))
            let panels = coordinator.activeBannerPanelsForTesting
            let oldest = try XCTUnwrap(panels.first)
            let newest = try XCTUnwrap(panels.last)
            XCTAssertEqual(panels.map(\.notification.id), notes.map(\.id))
            XCTAssertTrue(panels.allSatisfy { $0.isVisible && !$0.isExpanded && $0.hasDismissTimerForTesting })
            assertFrames(panels, fit: fixture.rect)

            fixture.uptime += 6
            fixture.height = 340
            coordinator.relayoutIfNeeded()
            coordinator.bringBannersToFrontIfNeeded()

            let visible = panels.filter(\.isVisible)
            XCTAssertEqual(visible.map(\.notification.id), notes.dropFirst().map(\.id))
            XCTAssertTrue(oldest.isSpaceHidden)
            XCTAssertFalse(oldest.hasDismissTimerForTesting)
            XCTAssertEqual(coordinator.activeBannerCount, 4)
            assertFrames(visible, fit: fixture.rect)

            fixture.uptime += 4
            coordinator.apply([.dismissBanner(newest.notification.id)])

            let survivors = coordinator.activeBannerPanelsForTesting
            XCTAssertEqual(survivors.map(\.notification.id), notes.dropLast().map(\.id))
            XCTAssertTrue(survivors.first === oldest)
            XCTAssertTrue(survivors.allSatisfy { $0.isVisible && !$0.isExpanded })
            XCTAssertFalse(oldest.isSpaceHidden)
            XCTAssertTrue(oldest.hasDismissTimerForTesting)
            XCTAssertEqual(oldest.progressRemainingFractionForTesting, 0.8, accuracy: 0.01)
            assertFrames(survivors, fit: fixture.rect)
        }
    }

    func testVoiceOverAndExpansionRestoreSpaceHiddenBannerWithoutSpendingLifetime() throws {
        let fixture = Fixture(duration: 30)
        fixture.width = 640
        let coordinator = fixture.coordinator
        defer { coordinator.stop() }
        coordinator.apply((1...4).map { .showBanner(fixture.message($0, room: "Room \($0)")) })
        coordinator.apply([.showBanner(fixture.message(5, room: "Room 4"))])
        let panels = coordinator.activeBannerPanelsForTesting
        let oldest = try XCTUnwrap(panels.first)
        let newest = try XCTUnwrap(panels.last)

        fixture.uptime += 6
        fixture.height = 340
        coordinator.relayoutIfNeeded()
        XCTAssertTrue(oldest.isSpaceHidden)

        let button = try XCTUnwrap(coordinator.beginBannerNavigation())
        XCTAssertTrue(coordinator.takeBannerFocusTarget(applicationActive: true) === button)
        XCTAssertTrue(button.window === newest)
        newest.onToggleExpansionRequested?(newest)
        XCTAssertTrue(newest.isExpanded)
        XCTAssertTrue(oldest.isSpaceHidden)
        assertFrames(panels.filter(\.isVisible), fit: fixture.rect)

        fixture.uptime += 4
        fixture.height = 875
        coordinator.relayoutIfNeeded()
        XCTAssertTrue(panels.allSatisfy { $0.isVisible && !$0.isSpaceHidden && !$0.hasDismissTimerForTesting })
        XCTAssertTrue(coordinator.bannerAccessibilityFocus === button)
        assertFrames(panels, fit: fixture.rect)

        newest.onToggleExpansionRequested?(newest)
        coordinator.endBannerNavigation()
        XCTAssertTrue(panels.allSatisfy(\.hasDismissTimerForTesting))
        XCTAssertEqual(oldest.progressRemainingFractionForTesting, 0.8, accuracy: 0.01)
    }

    func testSpaceHiddenSiblingsRestoreInOrderWithoutResettingLifetime() throws {
        let fixture = Fixture(scale: 160, duration: 30)
        let coordinator = fixture.coordinator
        defer { coordinator.stop() }
        fixture.populateStack(detailedSiblings: true)
        let panels = coordinator.activeBannerPanelsForTesting
        let expanded = try XCTUnwrap(panels.last)
        let initialHeight = expanded.expansionMinimumHeight
        fixture.height = initialHeight + 32 + panels[2].cardSize.height + 10
        fixture.uptime += 6
        expanded.onToggleExpansionRequested?(expanded)

        let hidden = panels.filter(\.isSpaceHidden)
        XCTAssertFalse(hidden.isEmpty)
        XCTAssertEqual(hidden.map(\.notification.id), panels.prefix(hidden.count).map(\.notification.id))
        XCTAssertEqual(coordinator.activeBannerCount, 4)
        coordinator.bringBannersToFrontIfNeeded()
        XCTAssertTrue(hidden.allSatisfy { !$0.isVisible && !$0.hasDismissTimerForTesting })
        assertFrames(panels.filter(\.isVisible), fit: fixture.rect)

        fixture.uptime += 4
        fixture.height = 875
        coordinator.relayoutIfNeeded()
        expanded.onToggleExpansionRequested?(expanded)
        XCTAssertEqual(coordinator.activeBannerPanelsForTesting.map(\.notification.id), panels.map(\.notification.id))
        for panel in hidden + [expanded] {
            XCTAssertTrue(panel.isVisible)
            XCTAssertTrue(panel.hasDismissTimerForTesting)
            XCTAssertEqual(panel.progressRemainingFractionForTesting, 0.8, accuracy: 0.01)
        }
        assertFrames(panels, fit: fixture.rect)
    }

    func testVoiceOverKeepsExistingTargetsAndDistinguishesPendingPresentation() throws {
        let fixture = Fixture(scale: 160)
        let coordinator = fixture.coordinator
        defer { coordinator.stop() }
        fixture.populateStack(detailedSiblings: true)
        let panels = coordinator.activeBannerPanelsForTesting
        let naturalSiblingSizes = panels.dropLast().map(\.cardSize)
        let expanded = try XCTUnwrap(panels.last)
        let navButton = try XCTUnwrap(coordinator.beginBannerNavigation())
        fixture.height = 600
        expanded.onToggleExpansionRequested?(expanded)
        XCTAssertTrue(expanded.isExpanded)
        XCTAssertTrue(panels.allSatisfy { $0.navigating && $0.isVisible && !$0.isSpaceHidden })
        XCTAssertTrue(navButton.window === expanded)
        assertFrames(panels, fit: fixture.rect)
        fixture.height = 875
        coordinator.relayoutIfNeeded()
        XCTAssertEqual(panels.dropLast().map(\.cardSize), naturalSiblingSizes)
        fixture.height = 600
        coordinator.relayoutIfNeeded()

        let fresh = fixture.message(100, room: "New room", priority: .mention)
        coordinator.apply([.showBanner(fresh)])
        let pending = try XCTUnwrap(coordinator.activeBannerPanelsForTesting.last)
        XCTAssertTrue(pending.awaitingPresentation)
        XCTAssertFalse(pending.isSpaceHidden)
        XCTAssertFalse(pending.isVisible)
        let expandedIDs = expanded.groupedNotifications.map(\.id)
        coordinator.apply(expandedIDs.map { .dismissBanner($0) })
        XCTAssertFalse(expanded.isExpanded)
        XCTAssertTrue(expanded.isVisible, "VoiceOver keeps the navigation-end surface")
        XCTAssertTrue(navButton.window === expanded)
        coordinator.endBannerNavigation()
        XCTAssertFalse(expanded.isVisible)
        XCTAssertTrue(pending.isVisible)
        XCTAssertTrue(pending.hasDismissTimerForTesting)
    }

    func testOutsideClickDefersSiblingUntilMouseUpAndDoesNotConsumeEvent() async throws {
        let fixture = Fixture()
        let coordinator = fixture.coordinator
        defer { coordinator.stop() }
        fixture.populateStack()
        coordinator.apply([.showBanner(fixture.message(90, room: "Room 3"))])
        let panels = coordinator.activeBannerPanelsForTesting
        let first = panels[2]
        let second = panels[3]
        first.onToggleExpansionRequested?(first)
        let siblingDown = try mouseEvent(.leftMouseDown, in: second)
        XCTAssertTrue(coordinator.handleBannerExpansionClick(siblingDown) === siblingDown)
        XCTAssertTrue(first.isExpanded)
        let siblingUp = try mouseEvent(.leftMouseUp, in: second)
        XCTAssertTrue(coordinator.handleBannerExpansionClick(siblingUp) === siblingUp)
        XCTAssertTrue(first.isExpanded)
        second.onToggleExpansionRequested?(second) // The sibling's own mouseUp handler runs now.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertFalse(first.isExpanded)
        XCTAssertTrue(second.isExpanded, "The queued original collapse must not close a new expansion")

        _ = coordinator.handleBannerExpansionClick(try mouseEvent(.leftMouseDown, in: first))
        _ = coordinator.handleBannerExpansionClick(try mouseEvent(.leftMouseUp, in: first))
        XCTAssertTrue(second.isExpanded)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertFalse(second.isExpanded)
        second.onToggleExpansionRequested?(second)

        let inside = try mouseEvent(.leftMouseDown, in: second)
        XCTAssertTrue(coordinator.handleBannerExpansionClick(inside) === inside)
        XCTAssertTrue(second.isExpanded)
        let outside = NSWindow(contentRect: NSRect(x: -7000, y: -7000, width: 100, height: 100),
                               styleMask: .borderless, backing: .buffered, defer: false)
        outside.isReleasedWhenClosed = false
        defer { outside.orderOut(nil); outside.close() }
        outside.orderFrontRegardless()
        let outsideDown = try mouseEvent(.leftMouseDown, in: outside)
        second.setContextMenuOpenForTesting(true)
        XCTAssertTrue(coordinator.handleBannerExpansionClick(outsideDown) === outsideDown)
        XCTAssertTrue(second.isExpanded)
        second.setContextMenuOpenForTesting(false)
        XCTAssertTrue(coordinator.handleBannerExpansionClick(outsideDown) === outsideDown)
        XCTAssertFalse(second.isExpanded)
        XCTAssertFalse(coordinator.isMonitoringBannerExpansion)
    }

    func testUpdatesPreserveCountdownAndTeardownReleasesExpansion() throws {
        for transition in ["remaining message", "lock", "sleep", "privacy", "mode", "display gone", "stop"] {
            let fixture = Fixture()
            let coordinator = fixture.coordinator
            defer { coordinator.stop() }
            let first = fixture.message(1, room: "Room")
            let second = fixture.message(2, room: "Room")
            coordinator.apply([.showBanner(first), .showBanner(second)])
            let panel = try XCTUnwrap(coordinator.activeBannerPanelsForTesting.first)
            fixture.now.addTimeInterval(3_606)
            fixture.uptime += 6
            panel.onToggleExpansionRequested?(panel)
            XCTAssertTrue(coordinator.isMonitoringBannerExpansion)
            var update = second
            update.cleanBody = "Edited message"
            coordinator.apply([.showBanner(update), .updateBanner(update)])
            XCTAssertFalse(panel.hasDismissTimerForTesting)
            XCTAssertEqual(panel.progressRemainingFractionForTesting, 0.8, accuracy: 0.01)

            switch transition {
            case "remaining message": coordinator.apply([.dismissBanner(first.id)])
            case "lock": coordinator.setScreenLocked(true)
            case "sleep": coordinator.setDisplaySleeping(true)
            case "privacy":
                fixture.settings.privacyModeEnabled = true
                coordinator.refreshAppearance()
            case "mode":
                fixture.settings.displayMode = .dedicatedBoard
                coordinator.relayoutIfNeeded()
            case "display gone":
                fixture.displayAvailable = false
                coordinator.relayoutIfNeeded()
            default: coordinator.stop()
            }
            XCTAssertFalse(panel.isExpanded, transition)
            XCTAssertFalse(coordinator.isMonitoringBannerExpansion, transition)
            if transition == "sleep" || transition == "display gone" {
                if transition == "display gone" { XCTAssertFalse(panel.isVisible) }
                XCTAssertFalse(panel.hasDismissTimerForTesting)
                fixture.uptime += 60
                fixture.displayAvailable = true
                coordinator.setDisplaySleeping(false)
                coordinator.relayoutIfNeeded()
                XCTAssertTrue(panel.isVisible)
                XCTAssertTrue(panel.hasDismissTimerForTesting)
                XCTAssertEqual(panel.progressRemainingFractionForTesting, 0.8, accuracy: 0.01)
            }
        }
    }

    func testNewDeliveryResetsPausedLifetimeAndMenuKeepsItPausedAfterCollapse() throws {
        let fixture = Fixture()
        let coordinator = fixture.coordinator
        defer { coordinator.stop() }
        let first = fixture.message(1, room: "Room")
        let second = fixture.message(2, room: "Room")
        coordinator.apply([.showBanner(first), .showBanner(second)])
        let panel = try XCTUnwrap(coordinator.activeBannerPanelsForTesting.first)
        fixture.uptime += 6
        panel.onToggleExpansionRequested?(panel)

        let duplicate = fixture.message(2, room: "Room")
        coordinator.apply([.showBanner(duplicate)])
        XCTAssertEqual(panel.progressRemainingFractionForTesting, 0.8, accuracy: 0.01)

        let fresh = fixture.message(3, room: "Room")
        coordinator.apply([.showBanner(fresh), .dismissBanner(first.id)])
        XCTAssertTrue(panel.isExpanded)
        XCTAssertEqual(panel.progressRemainingFractionForTesting, 1, accuracy: 0.01)
        XCTAssertFalse(panel.hasDismissTimerForTesting)

        panel.setContextMenuOpenForTesting(true)
        panel.onToggleExpansionRequested?(panel)
        XCTAssertFalse(panel.isExpanded)
        XCTAssertFalse(panel.hasDismissTimerForTesting)
        panel.setContextMenuOpenForTesting(false)
        XCTAssertTrue(panel.hasDismissTimerForTesting)
    }

    private func mouseEvent(_ type: NSEvent.EventType, in window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: 10, y: 10), modifierFlags: [],
                                        timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                        eventNumber: 1, clickCount: 1, pressure: 1))
    }

    private func assertFrames(_ panels: [BannerPanel], fit rect: DisplayRect,
                              file: StaticString = #filePath, line: UInt = #line) {
        let frames = panels.map { panel in
            panel.contentView?.layoutSubtreeIfNeeded()
            return panel.frame
        }.sorted { $0.minY < $1.minY }
        for frame in frames {
            XCTAssertTrue(NSRect(displayRect: rect).contains(frame), "\(frame) outside \(rect)", file: file, line: line)
        }
        for (lower, upper) in zip(frames, frames.dropFirst()) {
            XCTAssertEqual(upper.minY - lower.maxY, 10, accuracy: 0.5, file: file, line: line)
        }
    }

    @MainActor
    private final class Fixture {
        var settings: SettingsSnapshot
        var now = Date(timeIntervalSince1970: 1_796_173_260)
        var width: CGFloat = 1280
        var uptime: TimeInterval = 0
        var height: CGFloat = 875
        var displayAvailable = true
        var reduced = true
        var includeAdjacentDisplays = false
        var rect: DisplayRect { DisplayRect(x: -5000, y: -5000, width: Double(width), height: Double(height)) }
        var adjacentRects: [DisplayRect] {
            [
                DisplayRect(x: rect.x - 640, y: rect.y, width: 640, height: rect.height),
                DisplayRect(x: rect.x + rect.width, y: rect.y, width: 640, height: rect.height),
            ]
        }
        lazy var coordinator = OverlayCoordinator(
            displaysProvider: { [unowned self] in
                guard displayAvailable else { return [] }
                let target = DisplayDescriptor(displayId: 1, name: "TestDisplay", frame: rect, visibleFrame: rect, isPrimary: true)
                guard includeAdjacentDisplays else { return [target] }
                return [target] + adjacentRects.enumerated().map { index, adjacent in
                    DisplayDescriptor(displayId: UInt32(index + 2), name: "Adjacent \(index)", frame: adjacent,
                                      visibleFrame: adjacent, isPrimary: false)
                }
            },
            settingsProvider: { [unowned self] in settings },
            motionInputProvider: { [unowned self] in
                AccessibilityMotionInput(reduceMotion: reduced, increaseContrast: reduced, reduceTransparency: reduced)
            },
            nowProvider: { [unowned self] in now },
            bannerUptimeProvider: { [unowned self] in uptime }
        )

        init(position: BannerPosition = .topRight, scale: Int = 100, duration: Double = 30) {
            _ = NSApplication.shared.setActivationPolicy(.prohibited)
            settings = SettingsSnapshot(displayMode: .banner, toastDuration: duration,
                                        bannerPosition: position, fontScalePercent: scale)
        }

        func populateStack(detailedSiblings: Bool = false) {
            let siblings = (1...3).map { message($0, room: "Room \($0)", detailed: detailedSiblings) }
            let group = (4...12).map { message($0, room: "Group") }
            coordinator.apply((siblings + group).map { .showBanner($0) })
        }

        func message(_ id: Int, room: String, detailed: Bool = false, priority: PriorityTier = .group) -> DoorayNotification {
            let attachment = detailed ? NotificationAttachment(title: "Attached note", text: "First line\nSecond line\nThird line",
                                                               titleLink: nil, colorHex: nil) : nil
            let body = detailed ? "A longer message with details.\nThe second detail line.\nThe third detail line." : "Message \(id)"
            return DoorayNotification(title: room, subtitle: nil, body: body, priority: priority,
                                      deliveredDate: now.addingTimeInterval(Double(id)), isTest: false,
                                      channelId: room, attachment: attachment, channelSeq: Int64(id))
        }
    }
}
