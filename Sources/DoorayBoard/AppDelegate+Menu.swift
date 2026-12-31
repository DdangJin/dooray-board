import AppKit
import DoorayBoardCore
import DoorayBoardUI
import Foundation

// MARK: - Status Bar Icon, Quick Control Panel & Right-Click Menu

extension AppDelegate {
    func updateStatusIcon() {
        guard let button = statusItem?.button else {
            refreshControlSurfacesIfVisible()
            return
        }
        let availableUpdateVersion: String?
        if case .updateAvailable(let release) = sessionCoordinator.updateStatus {
            availableUpdateVersion = release.version
        } else {
            availableUpdateVersion = nil
        }
        let snapshot = engine.snapshot
        let topUnreadTitles: [String]
        let highestPrio: PriorityTier?
        if snapshot.displayMode == .dedicatedBoard {
            topUnreadTitles = snapshot.cards.prefix(2).map(\.title)
            highestPrio = snapshot.cards.map(\.highestPriority).min()
        } else {
            let items = engine.activeHighPriorityItems
            topUnreadTitles = items.prefix(2).map(\.title)
            highestPrio = items.map(\.priority).min()
        }
        let settings = settingsStore.load()
        let viewState = StatusIconPresenter.build(
            settings: settings,
            connectionStatus: snapshot.connectionStatus,
            visibleCount: engine.visibleStatusCount,
            visibleHighPriorityCount: engine.visibleHighPriorityCount,
            pausedArrivalCount: snapshot.pausedArrivalCount,
            now: clock.now(),
            calendar: calendar.calendar,
            availableUpdateVersion: availableUpdateVersion,
            highestPriority: highestPrio,
            topUnreadTitles: topUnreadTitles,
            differentiateWithoutColor: workspace.accessibilityMotionInput().differentiateWithoutColor
        )

        if viewState != lastStatusIconViewState {
            lastStatusIconViewState = viewState
            if let baseImage = NSImage(systemSymbolName: viewState.symbolName, accessibilityDescription: viewState.tooltip) {
                switch viewState.badgeTint {
                case .mention:
                    let cfg = NSImage.SymbolConfiguration(paletteColors: [.systemOrange, .labelColor])
                    let img = baseImage.withSymbolConfiguration(cfg) ?? baseImage
                    img.isTemplate = false
                    button.image = img
                case .dm:
                    let cfg = NSImage.SymbolConfiguration(paletteColors: [.systemBlue, .labelColor])
                    let img = baseImage.withSymbolConfiguration(cfg) ?? baseImage
                    img.isTemplate = false
                    button.image = img
                case .warning:
                    let cfg = NSImage.SymbolConfiguration(paletteColors: [.systemYellow, .labelColor])
                    let img = baseImage.withSymbolConfiguration(cfg) ?? baseImage
                    img.isTemplate = false
                    button.image = img
                case .neutral:
                    baseImage.isTemplate = true
                    button.image = baseImage
                }
                button.font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .medium)
                button.title = viewState.countTitle
                button.imagePosition = viewState.countTitle.isEmpty ? .imageOnly : .imageLeading
            } else {
                button.title = viewState.countTitle.isEmpty ? "D" : "D\(viewState.countTitle)"
            }
            button.toolTip = viewState.tooltip
            button.setAccessibilityLabel(viewState.tooltip)
            button.setAccessibilityHelp("클릭하면 빠른 제어, 우클릭하면 작업 메뉴를 엽니다.")
        }
        if let deferredControlRefreshMask {
            guard settings.masksNotificationContent != deferredControlRefreshMask else { return }
            // A nested AppKit modal can receive a mask change before the action returns.
            self.deferredControlRefreshMask = settings.masksNotificationContent
        }
        refreshControlSurfacesIfVisible()
    }

    @objc func statusItemClicked(_ sender: NSStatusBarButton) {
        let currentEvent = NSApp.currentEvent
        let isRightClick = currentEvent?.type == .rightMouseUp
            || currentEvent?.modifierFlags.contains(.control) == true

        if isRightClick {
            quickControlPanel?.dismiss()
            let menu = NSMenu()
            menu.autoenablesItems = false
            populateRightClickMenu(menu)
            if NSWorkspace.shared.isVoiceOverEnabled, let window = sender.window {
                // End menu tracking before VoiceOver routes back into the app's floating panels.
                let rect = window.convertToScreen(sender.convert(sender.bounds, to: nil))
                menu.popUp(positioning: nil, at: NSPoint(x: rect.minX, y: rect.minY), in: nil)
                return
            }
            statusItem?.menu = menu
            sender.performClick(nil)
            statusItem?.menu = nil
            return
        }

        let rectInWindow = sender.convert(sender.bounds, to: nil)
        let anchorScreenRect = sender.window?.convertToScreen(rectInWindow)
            ?? NSRect(x: 0, y: 0, width: 32, height: 24)
        toggleQuickControlPanel(anchorScreenRect: anchorScreenRect, anchorView: nil)
    }

    public func menuWillOpen(_ menu: NSMenu) {
        populateRightClickMenu(menu)
    }

    func openBoardSettingsMenu(from anchorView: NSView) {
        let rectInWindow = anchorView.convert(anchorView.bounds, to: nil)
        let anchorScreenRect = anchorView.window?.convertToScreen(rectInWindow)
            ?? NSRect(x: 0, y: 0, width: 80, height: 28)
        toggleQuickControlPanel(anchorScreenRect: anchorScreenRect, anchorView: anchorView)
    }

    private func toggleQuickControlPanel(anchorScreenRect: NSRect, anchorView: NSView?) {
        guard !engine.snapshot.isScreenLocked, !engine.snapshot.isDisplaySleeping else { return }
        if let existing = quickControlPanel, existing.isVisible {
            existing.dismiss()
            (anchorView as? PillActionButton)?.syncHoverFromCursor()
            overlayCoordinator.syncBoardHeaderHover()
            return
        }
        let state = buildQuickControlState()
        if quickControlPanel == nil {
            quickControlPanel = QuickControlPanel(
                callbacks: buildQuickControlCallbacks(),
                nowProvider: { [clock] in clock.now() },
                registerEscapeDismiss: { [weak self] onEscape in
                    guard let self else { return {} }
                    return self.hotKeyManager.registerTransientEscape {
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated {
                                onEscape()
                            }
                        }
                    }
                },
                onDismiss: { [weak self] in
                    self?.overlayCoordinator.syncBoardHeaderHover()
                }
            )
        }
        quickControlPanel?.show(anchoredTo: anchorScreenRect, state: state)
        (anchorView as? PillActionButton)?.syncHoverFromCursor()
        overlayCoordinator.syncBoardHeaderHover()
    }

    func refreshControlSurfacesIfVisible() {
        let refreshQuick = quickControlPanel?.isVisible == true
        let refreshSettings = settingsWindowController?.window?.isVisible == true
        guard refreshQuick || refreshSettings else { return }
        let state = buildQuickControlState()
        if refreshQuick {
            quickControlPanel?.update(state: state)
        }
        if refreshSettings {
            settingsWindowController?.refresh(state: state)
        }
    }

    // MARK: - Compact Right-Click Context Menu

    private func populateRightClickMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let settings = settingsStore.load()
        let now = clock.now()
        let cal = calendar.calendar
        let recentItems = sessionCoordinator.recentNotificationMenuItems()
        let disappearedCount = recentItems.lazy.filter(\.isReplayLatestCandidate).count

        let isPaused = settings.isEffectivelyPaused(at: now, calendar: cal)
        let mode = settings.displayMode == .banner ? "배너" : (settings.isBoardHidden ? "보드 숨김" : "전용 보드")
        menu.addItem(.sectionHeader(title: "DoorayBoard · \(mode)"))
        let pauseItem = makeSymbolMenuItem(
            title: isPaused ? "일시정지 해제" : "알림 일시정지",
            symbolName: isPaused ? "play.circle" : "pause.circle",
            action: isPaused ? #selector(resumeNotifications) : #selector(pauseNotifications),
            badge: isPaused ? NSMenuItemBadge(string: "중지됨") : nil
        )
        menu.addItem(pauseItem)

        if settings.displayMode == .dedicatedBoard {
            menu.addItem(makeSymbolMenuItem(
                title: settings.isBoardHidden ? "보드 다시 보기" : "보드 숨기기",
                symbolName: settings.isBoardHidden ? "eye" : "eye.slash",
                action: settings.isBoardHidden ? #selector(showBoard) : #selector(hideBoard)
            ))
        } else {
            let hidden = engine.snapshot.isBannerStackHidden
            let item = makeSymbolMenuItem(
                title: hidden ? "가린 배너 다시 보기" : "새 알림까지 모두 가리기",
                symbolName: hidden ? "eye" : "eye.slash",
                action: hidden ? #selector(revealBannerStack) : #selector(hideBannerStack)
            )
            item.isEnabled = hidden || engine.visibleCount > 0
            menu.addItem(item)
        }

        let switchModeItem = makeSymbolMenuItem(
            title: settings.displayMode == .dedicatedBoard ? "배너 모드로 전환" : "전용 보드로 전환",
            symbolName: settings.displayMode == .dedicatedBoard ? "rectangle.topthird.inset.filled" : "macwindow",
            action: #selector(switchDisplayMode)
        )
        menu.addItem(switchModeItem)

        let enablePrivacy = !settings.privacyModeEnabled
        let privacyItem = makeSymbolMenuItem(
            title: enablePrivacy ? "프라이버시 모드 켜기" : "프라이버시 모드 끄기",
            symbolName: enablePrivacy ? "lock.open" : "lock.fill",
            action: #selector(setPrivacyModeFromMenu(_:))
        )
        privacyItem.representedObject = enablePrivacy
        menu.addItem(privacyItem)

        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "알림 관리"))
        if NSWorkspace.shared.isVoiceOverEnabled, overlayCoordinator.activeBannerCount > 0 {
            menu.addItem(makeSymbolMenuItem(
                title: "VoiceOver로 배너 탐색",
                symbolName: "speaker.wave.2",
                action: #selector(exploreBannerWithVoiceOver)
            ))
        }
        let replayBadge = disappearedCount > 0 ? NSMenuItemBadge(count: disappearedCount) : nil
        let replayItem = makeSymbolMenuItem(
            title: "최근 알림 다시 보기",
            symbolName: "arrow.counterclockwise.circle",
            action: #selector(replayLatest),
            badge: replayBadge
        )
        replayItem.isEnabled = settings.displayMode == .banner ? disappearedCount > 0 : !recentItems.isEmpty
        menu.addItem(replayItem)

        let cards = engine.snapshot.cards
        let hasPinned = cards.contains(where: { $0.isPinned })
        let hasUnpinned = cards.contains(where: { !$0.isPinned })
        let includePinned = settings.displayMode == .dedicatedBoard && hasPinned && !hasUnpinned
        let clearTitle: String
        let clearSymbol: String
        if settings.displayMode == .dedicatedBoard && hasPinned && hasUnpinned {
            clearTitle = "고정 제외 지우기"
            clearSymbol = "checkmark.circle"
        } else if includePinned {
            clearTitle = "고정 포함 지우기"
            clearSymbol = "trash"
        } else {
            clearTitle = "표시 중인 알림 지우기"
            clearSymbol = "xmark.circle"
        }
        let clearItem = makeSymbolMenuItem(
            title: clearTitle,
            symbolName: clearSymbol,
            action: includePinned ? #selector(dismissVisibleIncludingPins) : #selector(dismissAllToasts)
        )
        clearItem.isEnabled = engine.visibleCount > 0
        menu.addItem(clearItem)

        menu.addItem(.separator())

        let updateBadge: NSMenuItemBadge?
        if case .updateAvailable = sessionCoordinator.updateStatus {
            updateBadge = .updates(count: 1)
        } else {
            updateBadge = nil
        }
        let settingsItem = makeSymbolMenuItem(
            title: "세부 설정…",
            symbolName: "gearshape.fill",
            action: #selector(openSettingsWindow),
            keyEquivalent: ",",
            badge: updateBadge
        )
        menu.addItem(settingsItem)

        let testItem = makeSymbolMenuItem(
            title: "테스트 알림 보내기",
            symbolName: "bell.badge",
            action: #selector(sendTestToast)
        )
        menu.addItem(testItem)

        menu.addItem(.separator())

        let quitItem = makeSymbolMenuItem(
            title: "종료",
            symbolName: "power",
            action: #selector(quitApp),
            keyEquivalent: "q"
        )
        menu.addItem(quitItem)
    }

    private func makeSymbolMenuItem(
        title: String,
        symbolName: String,
        action: Selector,
        keyEquivalent: String = "",
        badge: NSMenuItemBadge? = nil
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
        item.target = self
        if let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: title) {
            image.isTemplate = true
            item.image = image
        }
        item.badge = badge
        return item
    }

    // MARK: - State & Callback Builders

    private func makeControlSurfaceHostActions() -> ControlSurfaceHostActions {
        ControlSurfaceHostActions(
            onPromptCustomDisplay: { [weak self] in
                self?.promptCustomDisplayName()
            },
            onOpenSettingsWindow: { [weak self] in
                self?.openSettingsWindow()
            },
            onPresentUpdate: { [weak self] in
                self?.presentAvailableUpdatePrompt()
            },
            onToggleLaunchAtLogin: { [weak self] in
                self?.toggleLaunchAtLogin()
            },
            onCheckForUpdates: { [weak self] in
                self?.checkForUpdatesManually()
            },
            onRestartUpdatedApp: { [weak self] installed in
                self?.presentUpdateRestartAlert(for: installed)
            },
            onOpenFullDiskAccess: { [weak self] in
                self?.sessionCoordinator.openFullDiskAccessSettings()
            },
            onOpenLogFile: {
                let logPath = (NSHomeDirectory() as NSString).appendingPathComponent(AppConstants.appLogFileRelativePath)
                let url = URL(fileURLWithPath: logPath)
                if FileManager.default.fileExists(atPath: logPath) {
                    NSWorkspace.shared.open(url)
                } else {
                    NSWorkspace.shared.open(url.deletingLastPathComponent())
                }
            },
            onQuit: { [weak self] in
                self?.quitApp()
            }
        )
    }

    func buildQuickControlState() -> QuickControlState {
        sessionCoordinator.buildQuickControlState(displays: overlayCoordinator.currentDisplays())
    }

    private func performControlAction(_ action: () -> Void) {
        guard deferredControlRefreshMask == nil else {
            action()
            return
        }
        deferredControlRefreshMask = settingsStore.load().masksNotificationContent
        defer {
            deferredControlRefreshMask = nil
            refreshControlSurfacesIfVisible()
        }
        action()
    }

    func buildQuickControlCallbacks(hostActions: ControlSurfaceHostActions? = nil) -> QuickControlCallbacks {
        sessionCoordinator.buildQuickControlCallbacks(
            hostActions: hostActions ?? makeControlSurfaceHostActions(),
            performAction: { [weak self] action in
                self?.performControlAction(action)
            }
        )
    }

    func buildSettingsWindowCallbacks() -> SettingsWindowCallbacks {
        sessionCoordinator.buildSettingsWindowCallbacks(
            hostActions: makeControlSurfaceHostActions(),
            performAction: { [weak self] action in
                self?.performControlAction(action)
            }
        )
    }
}
