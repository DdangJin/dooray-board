import AppKit
import DoorayBoardCore
import DoorayBoardUI
import Foundation

// MARK: - Status Bar Icon & Menu Construction

extension AppDelegate {
    func updateStatusIcon() {
        guard let button = statusItem?.button else { return }
        let availableUpdateVersion: String?
        if case .updateAvailable(let release) = sessionCoordinator.updateStatus {
            availableUpdateVersion = release.version
        } else {
            availableUpdateVersion = nil
        }
        let viewState = StatusIconPresenter.build(
            settings: settingsStore.load(),
            watcherStatus: engine.snapshot.watcherStatus,
            visibleCount: engine.visibleCount,
            visibleHighPriorityCount: engine.visibleHighPriorityCount,
            now: clock.now(),
            calendar: calendar.calendar,
            availableUpdateVersion: availableUpdateVersion
        )

        if let image = NSImage(systemSymbolName: viewState.symbolName, accessibilityDescription: viewState.tooltip) {
            image.isTemplate = true
            button.image = image
            button.title = viewState.countTitle
            button.imagePosition = viewState.countTitle.isEmpty ? .imageOnly : .imageLeading
        } else {
            button.title = viewState.countTitle.isEmpty ? "D" : "D\(viewState.countTitle)"
        }
        button.toolTip = viewState.tooltip
    }

    public func menuWillOpen(_ menu: NSMenu) {
        populateMenu(menu)
    }

    func openBoardSettingsMenu(from anchorView: NSView) {
        let menu = NSMenu()
        populateMenu(menu)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: anchorView)
        (anchorView as? PillActionButton)?.syncHoverFromCursor()
        overlayCoordinator.syncBoardHeaderHover()
    }

    private func populateMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let settings = settingsStore.load()
        let now = clock.now()
        let cal = calendar.calendar
        let snapshot = engine.snapshot
        let displays = ScreenBridge.descriptors()
        let targetName = settings.cliDisplayOverride
            ?? settings.targetDisplayName
            ?? ScreenMatcher.defaultDisplayName(from: displays)
        let resolvedDisplay = ScreenMatcher.resolveTargetDisplay(
            named: targetName,
            preferredDisplayId: settings.effectiveTargetDisplayId,
            in: displays
        )

        let monitorText: String
        if let d = resolvedDisplay {
            monitorText = "모니터: \(d.name) (연결됨 · \(Int(d.frame.width))×\(Int(d.frame.height)))"
        } else {
            monitorText = "모니터: \(targetName) (미연결)"
        }
        let monitorItem = NSMenuItem(title: monitorText, action: nil, keyEquivalent: "")
        monitorItem.isEnabled = false
        menu.addItem(monitorItem)

        let watcherItem = NSMenuItem(title: snapshot.watcherStatus.menuDescription, action: nil, keyEquivalent: "")
        watcherItem.isEnabled = false
        menu.addItem(watcherItem)

        if snapshot.watcherStatus.isPermissionDenied {
            let fdaItem = NSMenuItem(
                title: "전체 디스크 접근 권한 설정 열기",
                action: #selector(openFullDiskAccessSettings),
                keyEquivalent: ""
            )
            fdaItem.target = self
            menu.addItem(fdaItem)
        }

        menu.addItem(.separator())

        let showHints = settings.enableGlobalHotKeys
        let p1Items = engine.activeHighPriorityItems
        if !p1Items.isEmpty {
            let p1Hint = showHints ? " (⌃⌥⌘O)" : ""
            let p1Header = NSMenuItem(title: "⚡ 중요 알림 바로 이동 (\(engine.totalHighPriorityRoomCount))\(p1Hint)", action: nil, keyEquivalent: "")
            p1Header.isEnabled = false
            menu.addItem(p1Header)
            for p1 in p1Items {
                let tag = p1.priority == .mention ? "@멘션" : "DM"
                let snippetText = p1.snippet.isEmpty ? "" : " — \(String(p1.snippet.prefix(26)))"
                let item = NSMenuItem(
                    title: "[\(tag)] \(p1.title)\(snippetText)",
                    action: #selector(jumpToGroupMenu(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = p1.id.uuidString
                menu.addItem(item)
            }
            menu.addItem(.separator())
        }

        let testItem = NSMenuItem(title: "테스트 알림 보내기", action: #selector(sendTestToast), keyEquivalent: "")
        testItem.target = self
        menu.addItem(testItem)

        let recentItems = sessionCoordinator.recentNotificationMenuItems()
        let disappearedItems = recentItems.filter { !$0.isCurrentlyVisible }
        let replayTitle = disappearedItems.isEmpty
            ? "최근 알림 다시 보기"
            : "최근 알림 다시 보기 (사라진 \(disappearedItems.count)건)"
        let replayItem = NSMenuItem(title: replayTitle, action: #selector(replayLatest), keyEquivalent: "")
        replayItem.target = self
        replayItem.isEnabled = !recentItems.isEmpty
        menu.addItem(replayItem)

        if !recentItems.isEmpty {
            let recentMenu = NSMenu()
            for entry in recentItems.prefix(15) {
                let badge = entry.priority.badgeText ?? "일반"
                let snippetText = entry.snippet.isEmpty ? "" : " — \(String(entry.snippet.prefix(26)))"
                let timeText = BoardFormatters.formatTime(entry.deliveredDate, calendar: cal)
                let item = NSMenuItem(
                    title: "[\(badge)] \(entry.title)\(snippetText) (\(timeText))",
                    action: #selector(replayRecentNotificationMenu(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = entry.id.uuidString
                item.state = entry.isCurrentlyVisible ? .on : .off
                recentMenu.addItem(item)
            }
            if disappearedItems.count >= 2 {
                recentMenu.addItem(.separator())
                let recallAllCount = min(disappearedItems.count, 5)
                let recallAllItem = NSMenuItem(
                    title: "사라진 최근 알림 모두 다시 보기 (\(recallAllCount)건)",
                    action: #selector(replayAllDisappearedMenu),
                    keyEquivalent: ""
                )
                recallAllItem.target = self
                recentMenu.addItem(recallAllItem)
            }
            let recentRoot = NSMenuItem(title: "최근 알림 기록 (\(recentItems.count))", action: nil, keyEquivalent: "")
            recentRoot.submenu = recentMenu
            menu.addItem(recentRoot)
        }

        let dismissed = snapshot.dismissedHistory
        if settings.displayMode == .dedicatedBoard, let latestDismissed = dismissed.first {
            let undoHint = showHints ? " (⌃⌥⌘Z)" : ""
            let undoTitle = "↩ 방금 닫은 카드 되돌리기 (\(String(latestDismissed.title.prefix(24))))\(undoHint)"
            let undoItem = NSMenuItem(title: undoTitle, action: #selector(restoreLastDismissedMenu), keyEquivalent: "")
            undoItem.target = self
            menu.addItem(undoItem)

            let historyMenu = NSMenu()
            for entry in dismissed {
                let timeText = BoardFormatters.formatTime(entry.latestDate ?? now, calendar: cal)
                let label = "\(entry.title) (\(entry.messages.count)건 · \(timeText))"
                let item = NSMenuItem(title: label, action: #selector(restoreDismissedMenu(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = entry.id.uuidString
                historyMenu.addItem(item)
            }
            let historyRoot = NSMenuItem(title: "최근 닫은 알림 (\(dismissed.count))", action: nil, keyEquivalent: "")
            historyRoot.submenu = historyMenu
            menu.addItem(historyRoot)
        }

        let snoozed = snapshot.snoozedCards.sorted { $0.wakeAt < $1.wakeAt }
        if !snoozed.isEmpty {
            let snoozedMenu = NSMenu()
            for entry in snoozed {
                let timeStr = ContextualSnoozeHelper.formatWakeTime(entry.wakeAt, relativeTo: now, calendar: cal)
                let item = NSMenuItem(
                    title: "\(entry.card.title) (\(timeStr) 복귀 · 지금 보기)",
                    action: #selector(wakeSnoozedFromMenu(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = entry.card.id.uuidString
                snoozedMenu.addItem(item)
            }
            if snoozed.count > 1 {
                snoozedMenu.addItem(.separator())
                let wakeAllItem = NSMenuItem(title: "모든 보류 알림 지금 보기", action: #selector(wakeAllSnoozedFromMenu), keyEquivalent: "")
                wakeAllItem.target = self
                snoozedMenu.addItem(wakeAllItem)
            }
            let snoozedRoot = NSMenuItem(title: "⏰ 보류 중인 알림 (\(snoozed.count))", action: nil, keyEquivalent: "")
            snoozedRoot.submenu = snoozedMenu
            menu.addItem(snoozedRoot)
        }

        let hasPinned = settings.displayMode == .dedicatedBoard && snapshot.cards.contains(where: \.isPinned)
        let hasUnpinned = settings.displayMode == .dedicatedBoard && snapshot.cards.contains(where: { !$0.isPinned })
        let clearHint = showHints ? " (⌃⌥⌘C)" : ""
        let clearMenuTitle: String
        if hasPinned && hasUnpinned {
            clearMenuTitle = "고정 제외 알림 지우기\(clearHint)"
        } else if hasPinned {
            clearMenuTitle = "고정 포함 알림 지우기\(clearHint)"
        } else {
            clearMenuTitle = "표시 중인 알림 모두 지우기\(clearHint)"
        }
        let dismissAllItem = NSMenuItem(title: clearMenuTitle, action: #selector(dismissAllToasts), keyEquivalent: "")
        dismissAllItem.target = self
        dismissAllItem.isEnabled = (engine.visibleCount > 0)
        menu.addItem(dismissAllItem)

        menu.addItem(.separator())

        if settings.displayMode == .dedicatedBoard {
            let hideHint = showHints ? " (⌃⌥⌘B)" : ""
            let hideTitle = (settings.isBoardHidden ? "👁 보드 다시 보이기" : "보드 일시 숨기기") + hideHint
            let hideItem = NSMenuItem(title: hideTitle, action: #selector(toggleHideBoard), keyEquivalent: "")
            hideItem.target = self
            hideItem.state = settings.isBoardHidden ? .on : .off
            menu.addItem(hideItem)
        }

        // Pause / Snooze submenu
        let pauseMenu = NSMenu()
        if settings.isEffectivelyPaused(at: now, calendar: cal) {
            let isQuietOrFocus = settings.isQuietHoursActive(at: now, calendar: cal) || settings.isFocusSyncPauseActive(at: now)
            let resumeTitle = isQuietOrFocus ? "▶ 1시간 동안 알림 재개" : "▶ 지금 재개"
            let resumeItem = NSMenuItem(title: resumeTitle, action: #selector(resumePauseMenu), keyEquivalent: "")
            resumeItem.target = self
            pauseMenu.addItem(resumeItem)
            pauseMenu.addItem(.separator())
        }
        for (label, mins) in [("15분 일시정지", 15), ("30분 일시정지", 30), ("1시간 일시정지", 60)] {
            let item = NSMenuItem(title: label, action: #selector(snoozeMinutesMenu(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mins
            pauseMenu.addItem(item)
        }
        pauseMenu.addItem(.separator())
        let manualPauseItem = NSMenuItem(title: "직접 해제할 때까지", action: #selector(toggleManualPauseMenu), keyEquivalent: "")
        manualPauseItem.target = self
        manualPauseItem.state = settings.isPaused ? .on : .off
        pauseMenu.addItem(manualPauseItem)

        pauseMenu.addItem(.separator())
        let quietMenu = NSMenu()
        for opt in QuietHoursOption.allCases {
            let item = NSMenuItem(title: opt.displayTitle, action: #selector(selectQuietHours(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = opt.rawValue
            item.state = (settings.quietHoursOption == opt) ? .on : .off
            quietMenu.addItem(item)
        }
        let quietRootTitle = settings.quietHoursOption == .off
            ? "방해 금지 스케줄"
            : "방해 금지 스케줄 (\(settings.quietHoursOption.displayTitle))"
        let quietRoot = NSMenuItem(title: quietRootTitle, action: nil, keyEquivalent: "")
        quietRoot.submenu = quietMenu
        pauseMenu.addItem(quietRoot)

        pauseMenu.addItem(.separator())
        let focusSyncItem = NSMenuItem(
            title: "macOS 집중 모드(방해 금지) 자동 연동",
            action: #selector(toggleSyncWithMacOSFocus),
            keyEquivalent: ""
        )
        focusSyncItem.target = self
        focusSyncItem.state = settings.syncWithMacOSFocus ? .on : .off
        pauseMenu.addItem(focusSyncItem)

        let pauseTitle: String
        if let text = settings.pauseStatusText(at: now, calendar: cal) {
            pauseTitle = text + (showHints ? " (⌃⌥⌘P)" : "")
        } else {
            pauseTitle = "일시정지" + (showHints ? " (⌃⌥⌘P)" : "")
        }
        let pauseRoot = NSMenuItem(title: pauseTitle, action: nil, keyEquivalent: "")
        pauseRoot.submenu = pauseMenu
        menu.addItem(pauseRoot)

        // On-device AI Summary top-level toggle (1-click access)
        if summarizer.isAvailable {
            let summaryItem = NSMenuItem(
                title: "✨ AI 요약 (Apple Intelligence)",
                action: #selector(toggleEnableOnDeviceSummary),
                keyEquivalent: ""
            )
            summaryItem.target = self
            summaryItem.state = settings.enableOnDeviceSummary ? .on : .off
            summaryItem.toolTip = "메시지가 2건 이상이거나 긴 대화방·첨부 카드 상단에 온디바이스 AI 요약을 자동 표시합니다"
            menu.addItem(summaryItem)
        } else {
            let unavailableItem = NSMenuItem(
                title: "✨ AI 요약 (Apple Intelligence 필요)",
                action: nil,
                keyEquivalent: ""
            )
            unavailableItem.isEnabled = false
            unavailableItem.toolTip = "macOS 26 이상 및 Apple Intelligence 활성화 기기에서 사용할 수 있습니다"
            menu.addItem(unavailableItem)
        }

        // Filter submenu
        let filterMenu = NSMenu()
        for mode in FilterMode.allCases {
            let item = NSMenuItem(title: mode.displayTitle, action: #selector(selectFilterMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = (settings.filterMode == mode) ? .on : .off
            filterMenu.addItem(item)
        }
        filterMenu.addItem(.separator())
        let channelMentionItem = NSMenuItem(
            title: "@Channel / @All도 멘션 포함",
            action: #selector(toggleChannelMention),
            keyEquivalent: ""
        )
        channelMentionItem.target = self
        channelMentionItem.state = settings.includeChannelMention ? .on : .off
        filterMenu.addItem(channelMentionItem)

        let keywords = settings.mentionKeywords
        let kwSummary = keywords.isEmpty ? "미설정" : keywords.joined(separator: ", ")
        let kwItem = NSMenuItem(
            title: "멘션 키워드 설정... (\(kwSummary))",
            action: #selector(promptMentionKeywords),
            keyEquivalent: ""
        )
        kwItem.target = self
        filterMenu.addItem(kwItem)

        filterMenu.addItem(.separator())
        let soundItem = NSMenuItem(
            title: "중요 알림(@멘션 · DM) 사운드 재생",
            action: #selector(togglePlaySoundOnHighPriority),
            keyEquivalent: ""
        )
        soundItem.target = self
        soundItem.state = settings.playSoundOnHighPriority ? .on : .off
        filterMenu.addItem(soundItem)

        let filterRoot = NSMenuItem(title: "알림 필터", action: nil, keyEquivalent: "")
        filterRoot.submenu = filterMenu
        menu.addItem(filterRoot)

        // Auto-expire submenu
        let expireMenu = NSMenu()
        for opt in AutoExpireOption.allCases {
            let item = NSMenuItem(title: opt.displayTitle, action: #selector(selectAutoExpire(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = opt.rawValue
            item.state = (settings.autoExpireOption == opt) ? .on : .off
            expireMenu.addItem(item)
        }
        expireMenu.addItem(.separator())
        let keepP1Item = NSMenuItem(
            title: "P1 (@멘션 · DM)은 자동 정리 제외",
            action: #selector(toggleKeepHighPriorityOnAutoExpire),
            keyEquivalent: ""
        )
        keepP1Item.target = self
        keepP1Item.state = settings.keepHighPriorityOnAutoExpire ? .on : .off
        expireMenu.addItem(keepP1Item)
        let expireRootTitle = settings.autoExpireOption == .off
            ? "오래된 알림 자동 정리"
            : "오래된 알림 자동 정리 (\(settings.autoExpireOption.displayTitle))"
        let expireRoot = NSMenuItem(title: expireRootTitle, action: nil, keyEquivalent: "")
        expireRoot.submenu = expireMenu
        menu.addItem(expireRoot)

        // Hidden channels submenu
        let muteMenu = NSMenu()
        let mutedList = Array(settings.hiddenChannelTitles).sorted()
        if mutedList.isEmpty {
            let emptyItem = NSMenuItem(title: "숨긴 대화방 없음", action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            muteMenu.addItem(emptyItem)
        } else {
            for title in mutedList {
                let item = NSMenuItem(title: "\(title) (해제)", action: #selector(unmuteRoomMenu(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = title
                item.state = .on
                muteMenu.addItem(item)
            }
        }
        let unmutedRecent = engine.recentTitles.filter { !settings.hiddenChannelTitles.contains($0) }
        if !unmutedRecent.isEmpty {
            muteMenu.addItem(.separator())
            let recentMuteSub = NSMenu()
            for title in unmutedRecent {
                let item = NSMenuItem(title: title, action: #selector(muteRoomMenu(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = title
                recentMuteSub.addItem(item)
            }
            let recentMuteRoot = NSMenuItem(title: "최근 대화방 숨기기", action: nil, keyEquivalent: "")
            recentMuteRoot.submenu = recentMuteSub
            muteMenu.addItem(recentMuteRoot)
        }
        let muteRootTitle = mutedList.isEmpty ? "숨긴 대화방 관리" : "숨긴 대화방 관리 (\(mutedList.count))"
        let muteRoot = NSMenuItem(title: muteRootTitle, action: nil, keyEquivalent: "")
        muteRoot.submenu = muteMenu
        menu.addItem(muteRoot)

        // Display style submenu
        let styleMenu = NSMenu()
        for style in DisplayMode.allCases {
            let item = NSMenuItem(title: style.displayTitle, action: #selector(selectDisplayStyle(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = style.rawValue
            item.state = (settings.displayMode == style) ? .on : .off
            styleMenu.addItem(item)
        }
        let styleRoot = NSMenuItem(title: "표시 방식", action: nil, keyEquivalent: "")
        styleRoot.submenu = styleMenu
        menu.addItem(styleRoot)

        // Font scale submenu
        let fontMenu = NSMenu()
        for opt in FontScaleOption.allCases {
            let item = NSMenuItem(title: opt.displayTitle, action: #selector(selectFontScale(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = opt.rawValue
            item.state = (settings.fontScale == opt) ? .on : .off
            fontMenu.addItem(item)
        }
        let fontRoot = NSMenuItem(title: "보드 글자 크기", action: nil, keyEquivalent: "")
        fontRoot.submenu = fontMenu
        fontRoot.isEnabled = (settings.displayMode == .dedicatedBoard)
        menu.addItem(fontRoot)

        // Backdrop opacity submenu
        let opacityMenu = NSMenu()
        for opt in BackdropOpacityOption.allCases {
            let item = NSMenuItem(title: opt.displayTitle, action: #selector(selectBackdropOpacity(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = opt.rawValue
            item.state = (settings.backdropOpacity == opt) ? .on : .off
            opacityMenu.addItem(item)
        }
        let opacityRoot = NSMenuItem(title: "보드 배경 투명도", action: nil, keyEquivalent: "")
        opacityRoot.submenu = opacityMenu
        opacityRoot.isEnabled = (settings.displayMode == .dedicatedBoard)
        menu.addItem(opacityRoot)

        let dimStandbyItem = NSMenuItem(
            title: "대기 화면 어둡게 (눈부심 방지)",
            action: #selector(toggleDimStandbyMode),
            keyEquivalent: ""
        )
        dimStandbyItem.target = self
        dimStandbyItem.state = settings.dimStandbyMode ? .on : .off
        dimStandbyItem.isEnabled = (settings.displayMode == .dedicatedBoard)
        menu.addItem(dimStandbyItem)

        let sharePrivacyItem = NSMenuItem(
            title: "화면 공유·녹화에서 보드 숨기기",
            action: #selector(toggleHideFromScreenSharing),
            keyEquivalent: ""
        )
        sharePrivacyItem.target = self
        sharePrivacyItem.state = settings.hideFromScreenSharing ? .on : .off
        menu.addItem(sharePrivacyItem)

        let hotKeyItem = NSMenuItem(
            title: "글로벌 단축키 사용 (⌃⌥⌘B/P/C/Z/O)",
            action: #selector(toggleEnableGlobalHotKeys),
            keyEquivalent: ""
        )
        hotKeyItem.target = self
        hotKeyItem.state = settings.enableGlobalHotKeys ? .on : .off
        menu.addItem(hotKeyItem)

        let deepLinkClickItem = NSMenuItem(
            title: "카드 클릭 시 대화방 딥링크 이동 (재로딩 발생)",
            action: #selector(toggleUseDeepLinkOnCardClick),
            keyEquivalent: ""
        )
        deepLinkClickItem.target = self
        deepLinkClickItem.state = settings.useDeepLinkOnCardClick ? .on : .off
        menu.addItem(deepLinkClickItem)

        // Duration submenu (banner mode only)
        let durationMenu = NSMenu()
        let durations: [(String, Double)] = [
            ("4초", 4.0),
            ("6초", 6.0),
            ("10초", 10.0),
            ("직접 닫을 때까지", 0.0),
        ]
        for (label, sec) in durations {
            let item = NSMenuItem(title: label, action: #selector(selectDuration(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = sec
            item.state = (settings.toastDuration == sec) ? .on : .off
            durationMenu.addItem(item)
        }
        let durationRoot = NSMenuItem(title: "표시 시간 (배너 전용)", action: nil, keyEquivalent: "")
        durationRoot.submenu = durationMenu
        durationRoot.isEnabled = (settings.displayMode == .banner)
        menu.addItem(durationRoot)

        // Position submenu (banner mode only)
        let posMenu = NSMenu()
        for pos in BannerPosition.allCases {
            let item = NSMenuItem(title: pos.displayTitle, action: #selector(selectPosition(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = pos.rawValue
            item.state = (settings.bannerPosition == pos) ? .on : .off
            posMenu.addItem(item)
        }
        let posRoot = NSMenuItem(title: "배너 표시 위치", action: nil, keyEquivalent: "")
        posRoot.submenu = posMenu
        posRoot.isEnabled = (settings.displayMode == .banner)
        menu.addItem(posRoot)

        // Target display submenu
        let screenMenu = NSMenu()
        let resolvedId = resolvedDisplay?.displayId
        for display in displays {
            let w = Int(display.frame.width)
            let h = Int(display.frame.height)
            let mainTag = display.isPrimary ? " · 주 모니터" : ""
            let item = NSMenuItem(
                title: "\(display.name) (\(w)×\(h)\(mainTag))",
                action: #selector(selectDisplay(_:)),
                keyEquivalent: ""
            )
            item.target = self
            let payload: [String: Any] = ["name": display.name, "id": display.displayId]
            item.representedObject = payload
            let isMatched: Bool = resolvedId.map { $0 == display.displayId } ?? (display.name == resolvedDisplay?.name)
            item.state = isMatched ? .on : .off
            screenMenu.addItem(item)
        }
        screenMenu.addItem(.separator())
        let customDisplayItem = NSMenuItem(
            title: "모니터 이름 직접 입력...",
            action: #selector(promptCustomDisplayName),
            keyEquivalent: ""
        )
        customDisplayItem.target = self
        screenMenu.addItem(customDisplayItem)
        let screenRoot = NSMenuItem(title: "대상 모니터", action: nil, keyEquivalent: "")
        screenRoot.submenu = screenMenu
        menu.addItem(screenRoot)

        menu.addItem(.separator())

        let updateMenuItem: NSMenuItem
        switch sessionCoordinator.updateStatus {
        case .updateAvailable(let release):
            updateMenuItem = NSMenuItem(
                title: "🆕 새 버전 v\(release.version) 업데이트…",
                action: #selector(presentAvailableUpdatePrompt),
                keyEquivalent: ""
            )
            updateMenuItem.target = self
        case .installing(let version):
            updateMenuItem = NSMenuItem(
                title: "업데이트 설치 중 (v\(version))…",
                action: nil,
                keyEquivalent: ""
            )
            updateMenuItem.isEnabled = false
        case .checking:
            updateMenuItem = NSMenuItem(
                title: "업데이트 확인 중…",
                action: nil,
                keyEquivalent: ""
            )
            updateMenuItem.isEnabled = false
        case .idle, .upToDate, .failed:
            updateMenuItem = NSMenuItem(
                title: "업데이트 확인…",
                action: #selector(checkForUpdatesManually),
                keyEquivalent: ""
            )
            updateMenuItem.target = self
        }
        menu.addItem(updateMenuItem)

        if let loginState = sessionCoordinator.loginItemMenuState() {
            let loginItem = NSMenuItem(
                title: loginState.title,
                action: #selector(toggleLaunchAtLogin),
                keyEquivalent: ""
            )
            loginItem.target = self
            loginItem.state = loginState.isMixed ? .mixed : (loginState.isChecked ? .on : .off)
            loginItem.isEnabled = loginState.isEnabled
            loginItem.toolTip = loginState.toolTip
            menu.addItem(loginItem)
        }
        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "종료", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }
}
