import AppKit
import Foundation

final class ToastManager {
    private let maxVisibleToasts = 4
    private let maxBoardGroups = 30
    private let maxMessagesPerGroup = 8
    private let maxDismissedHistory = 15
    private let margin: CGFloat = 16
    private let gap: CGFloat = 10

    private var activePanels: [ToastPanel] = []
    private var boardPanel: DedicatedBoardPanel?
    private(set) var boardGroups: [ChannelCardGroup] = []
    private(set) var snoozedCards: [(group: ChannelCardGroup, wakeAt: Date)] = []
    private var snoozedWakeTimer: Timer?
    private(set) var dismissedHistory: [ChannelCardGroup] = []
    private var lastWatcherStatus: WatcherStatus = .initializing
    private(set) var recentTitles: [String] = []
    private(set) var isScreenLocked = false
    private var isDisplaySleeping = false
    private var dailyHandledCount = 0
    private var dailyCountDayKey = ""
    private var lastHandledDate: Date?
    private var countedHandledMessageIds: Set<UUID> = []
    private var countedHandledMessageOrder: [UUID] = []

    private static let dayKeyFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        df.locale = Locale(identifier: "en_US_POSIX")
        return df
    }()

    var onActiveCountChanged: ((Int) -> Void)?
    var onPromotedToMention: (() -> Void)?
    var resolveMemberId: (() -> String?)?
    var resolveActiveChannelId: (() -> String?)?
    var openURLHandler: ((URL) -> Bool)?
    var activateAppHandler: (() -> Void)?
    var isDoorayRunningProvider: (() -> Bool)?
    var onSelectDisplayRequested: ((String, UInt32?) -> Void)?
    var onPromptCustomDisplayRequested: (() -> Void)?
    var onOpenSettingsMenuRequested: ((NSView) -> Void)?
    var onOpenFullDiskAccessRequested: (() -> Void)?
    var onTogglePauseRequested: (() -> Void)?
    var onResetFilterToAllRequested: (() -> Void)?
    var onHideBoardRequested: (() -> Void)?
    var onPauseStateTransitionRequested: (() -> Void)?

    private var dailySummaryText: String? {
        let today = ToastManager.dayKeyFormatter.string(from: Date())
        guard dailyCountDayKey == today, dailyHandledCount > 0, let lastHandledDate else {
            return nil
        }
        return "오늘 확인한 알림 \(dailyHandledCount)건 · 마지막 \(toastTimeFormatter.string(from: lastHandledDate))"
    }

    private func recordHandledMessages(_ messages: [DoorayNotification]) {
        let now = Date()
        let today = ToastManager.dayKeyFormatter.string(from: now)
        if dailyCountDayKey != today {
            dailyCountDayKey = today
            dailyHandledCount = 0
            countedHandledMessageIds.removeAll(keepingCapacity: false)
            countedHandledMessageOrder.removeAll(keepingCapacity: false)
        }
        var added = 0
        for msg in messages where !msg.isTest {
            if countedHandledMessageIds.insert(msg.id).inserted {
                countedHandledMessageOrder.append(msg.id)
                added += 1
            }
        }
        if countedHandledMessageOrder.count > 2000 {
            let excess = countedHandledMessageOrder.count - 2000
            for oldId in countedHandledMessageOrder.prefix(excess) {
                countedHandledMessageIds.remove(oldId)
            }
            countedHandledMessageOrder.removeFirst(excess)
        }
        guard added > 0 else { return }
        dailyHandledCount += added
        lastHandledDate = now
    }

    func purgeCachesOnMemoryPressure(critical: Bool) {
        let maxHistory = critical ? 5 : 8
        if dismissedHistory.count > maxHistory {
            dismissedHistory = Array(dismissedHistory.prefix(maxHistory))
        }
        let maxHandledIds = critical ? 500 : 1000
        if countedHandledMessageOrder.count > maxHandledIds {
            let excess = countedHandledMessageOrder.count - maxHandledIds
            for oldId in countedHandledMessageOrder.prefix(excess) {
                countedHandledMessageIds.remove(oldId)
            }
            countedHandledMessageOrder.removeFirst(excess)
        }
        if critical && recentTitles.count > 5 {
            recentTitles = Array(recentTitles.prefix(5))
        }
    }

    func stop() {
        snoozedWakeTimer?.invalidate()
        snoozedWakeTimer = nil
    }

    var totalHighPriorityRoomCount: Int {
        if Preferences.shared.displayStyle == .dedicatedBoard {
            return boardGroups.filter { $0.highestPriority.isHighPriority }.count
        }
        return activePanels.filter { $0.notification.priority.isHighPriority }.count
    }

    var hasPinnedGroups: Bool {
        Preferences.shared.displayStyle == .dedicatedBoard && boardGroups.contains { $0.isPinned }
    }

    var hasUnpinnedGroups: Bool {
        Preferences.shared.displayStyle == .dedicatedBoard
            ? boardGroups.contains { !$0.isPinned }
            : !activePanels.isEmpty
    }

    func cachedAttachment(forNotificationId id: UUID) -> NotificationAttachment? {
        for grp in boardGroups {
            if let att = grp.messages.first(where: { $0.id == id })?.attachment {
                return att
            }
        }
        for entry in snoozedCards {
            if let att = entry.group.messages.first(where: { $0.id == id })?.attachment {
                return att
            }
        }
        if let att = activePanels.first(where: { $0.notification.id == id })?.notification.attachment {
            return att
        }
        for grp in dismissedHistory {
            if let att = grp.messages.first(where: { $0.id == id })?.attachment {
                return att
            }
        }
        return nil
    }

    var activePanelsCountForTesting: Int { activePanels.count }
    var visibleCount: Int {
        Preferences.shared.displayStyle == .dedicatedBoard ? boardGroups.count : activePanels.count
    }

    var visibleHighPriorityCount: Int {
        if Preferences.shared.displayStyle == .dedicatedBoard {
            return boardGroups.reduce(0) { acc, grp in
                acc + grp.messages.filter { $0.priority.isHighPriority }.count
            }
        }
        return activePanels.filter { $0.notification.priority.isHighPriority }.count
    }

    var activeCount: Int { visibleCount }

    var activeHighPriorityItems: [(id: UUID, title: String, priority: NotificationPriority, snippet: String)] {
        if Preferences.shared.displayStyle == .dedicatedBoard {
            return boardGroups
                .filter { $0.highestPriority.isHighPriority }
                .prefix(6)
                .map { grp in
                    let raw = grp.messages.first?.attachment?.title ?? grp.messages.first?.cleanBody ?? ""
                    let clean = raw.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                    return (id: grp.id, title: grp.title, priority: grp.highestPriority, snippet: clean)
                }
        }
        return activePanels.reversed()
            .filter { $0.notification.priority.isHighPriority }
            .prefix(6)
            .map { p in
                let raw = p.notification.attachment?.title ?? p.notification.cleanBody
                let clean = raw.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                return (id: p.notification.id, title: p.notification.title, priority: p.notification.priority, snippet: clean)
            }
    }

    private var currentSnoozedSummaries: [(id: UUID, title: String, wakeAt: Date)] {
        snoozedCards
            .sorted { $0.wakeAt < $1.wakeAt }
            .map { (id: $0.group.id, title: $0.group.title, wakeAt: $0.wakeAt) }
    }

    private func updateBoardPanel(highlightedGroupId: UUID? = nil, pulseHighPriority: Bool = false) {
        boardPanel?.update(
            groups: boardGroups,
            watcherStatus: lastWatcherStatus,
            highlightedGroupId: highlightedGroupId,
            pulseHighPriority: pulseHighPriority,
            undoTitle: dismissedHistory.first?.title,
            snoozedSummaries: currentSnoozedSummaries
        )
    }

    func syncBoardHeaderHover() {
        boardPanel?.syncHeaderHoverFromCursor()
    }

    func setDisplaySleeping(_ sleeping: Bool) {
        guard isDisplaySleeping != sleeping else { return }
        isDisplaySleeping = sleeping
        boardPanel?.setDisplaySleeping(sleeping)
    }

    func setScreenLocked(_ locked: Bool) {
        guard isScreenLocked != locked else { return }
        isScreenLocked = locked
        if locked {
            closeBoardPanel()
            dismissAllBanners(animated: false, countAsHandled: false)
            logMessage("[app] screen locked; overlay panels hidden")
        } else {
            pruneExpiredNotifications()
            wakeDueSnoozedGroups()
            ensureBoardVisibleIfNeeded()
            refreshPauseState()
            logMessage("[app] screen unlocked; overlay panels restored")
        }
    }

    func refreshSharingType() {
        boardPanel?.updateSharingType()
        for p in activePanels {
            p.updateSharingType()
        }
    }

    func ensureBoardVisibleIfNeeded(refreshHeader: Bool = true) {
        let targetName = Preferences.shared.targetDisplayName
        guard !isScreenLocked,
              Preferences.shared.displayStyle == .dedicatedBoard,
              !Preferences.shared.isBoardHidden else {
            closeBoardPanel()
            return
        }
        guard let screen = ScreenResolver.resolveTargetScreen(named: targetName) else {
            closeBoardPanel()
            return
        }

        if let existing = boardPanel {
            existing.updateSharingType()
            existing.updateBoardFrame(screen.frame)
            if refreshHeader {
                existing.refreshHeaderFilterPill()
            }
            existing.orderFrontRegardless()
            return
        }

        let panel = DedicatedBoardPanel(frame: screen.frame)
        panel.onGroupActivate = { [weak self] id, optionPressed in
            self?.activateBoardGroup(id: id, optionPressed: optionPressed)
        }
        panel.onGroupDismiss = { [weak self] id in
            self?.removeBoardGroup(id: id)
        }
        panel.onGroupMute = { [weak self] title in
            self?.muteRoom(title: title)
        }
        panel.onGroupTogglePin = { [weak self] id in
            self?.togglePin(id: id)
        }
        panel.onGroupSnooze = { [weak self] id, duration in
            self?.snoozeGroup(id: id, duration: duration)
        }
        panel.onWakeSnoozedGroup = { [weak self] id in
            self?.wakeSnoozedGroup(id: id)
        }
        panel.onWakeAllSnoozed = { [weak self] in
            self?.wakeAllSnoozedGroups()
        }
        panel.onGroupOpenLink = { [weak self] id, url in
            self?.openGroupAttachmentLink(id: id, url: url)
        }
        panel.onDismissBotGroups = { [weak self] in
            self?.dismissBotGroups()
        }
        panel.onHideBoard = { [weak self] in
            self?.onHideBoardRequested?()
        }
        panel.onSelectDisplay = { [weak self] name, displayId in
            self?.onSelectDisplayRequested?(name, displayId)
        }
        panel.onPromptCustomDisplay = { [weak self] in
            self?.onPromptCustomDisplayRequested?()
        }
        panel.onOpenSettingsMenu = { [weak self] anchor in
            self?.onOpenSettingsMenuRequested?(anchor)
        }
        panel.onOpenFullDiskAccess = { [weak self] in
            self?.onOpenFullDiskAccessRequested?()
        }
        panel.onTogglePause = { [weak self] in
            self?.onTogglePauseRequested?()
        }
        panel.onResetFilterToAll = { [weak self] in
            self?.onResetFilterToAllRequested?()
        }
        panel.onPauseStateTransition = { [weak self] in
            self?.onPauseStateTransitionRequested?()
        }
        panel.onUndoDismissed = { [weak self] in
            _ = self?.restoreLastDismissed()
        }
        panel.onClearAll = { [weak self] in
            self?.clearBoard()
        }
        panel.dailySummaryProvider = { [weak self] in
            self?.dailySummaryText
        }
        panel.setDisplaySleeping(isDisplaySleeping)
        panel.update(
            groups: boardGroups,
            watcherStatus: lastWatcherStatus,
            highlightedGroupId: nil,
            pulseHighPriority: false,
            undoTitle: dismissedHistory.first?.title,
            snoozedSummaries: currentSnoozedSummaries
        )
        panel.orderFrontRegardless()
        boardPanel = panel
        logMessage("[board] opened always-on board on '\(screen.localizedName)' frame=\(NSStringFromRect(screen.frame))")
    }

    func updateWatcherStatus(_ status: WatcherStatus) {
        lastWatcherStatus = status
        boardPanel?.updateWatcherStatus(status)
    }

    private func recordRecentTitle(_ title: String) {
        recentTitles.removeAll { $0 == title }
        recentTitles.insert(title, at: 0)
        if recentTitles.count > 15 {
            recentTitles = Array(recentTitles.prefix(15))
        }
    }

    func show(_ notification: DoorayNotification, bypassFilter: Bool = false) {
        showBatch([notification], bypassFilter: bypassFilter)
    }

    func showBatch(_ notifications: [DoorayNotification], bypassFilter: Bool = false) {
        guard !notifications.isEmpty else { return }

        if Preferences.shared.displayStyle != .dedicatedBoard {
            for notification in notifications {
                showBanner(notification, bypassFilter: bypassFilter)
            }
            return
        }

        var acceptedCount = 0
        var lastTargetGroupId: UUID?
        var anyHighPriority = false
        var lastTitle = ""
        var lastPriority: NotificationPriority = .group
        var lastMsgCount = 0
        var wokeSnoozed = false

        for notification in notifications {
            recordRecentTitle(notification.title)
            if !bypassFilter && Preferences.shared.isMuted(notification.title) {
                logMessage("[board] muted title='\(notification.title)'; skipping")
                continue
            }
            if !bypassFilter && Preferences.shared.filterMode == .dmAndMentionOnly && !notification.priority.isHighPriority {
                logMessage("[board] filtered out (\(notification.priority.logLabel)) title='\(notification.title)'")
                continue
            }
            if wakeMatchingSnoozedGroupIfNeeded(channelId: notification.channelId, title: notification.title) {
                wokeSnoozed = true
            }
            let (groupId, msgCount) = upsertBoardNotification(notification)
            acceptedCount += 1
            lastTargetGroupId = groupId
            lastTitle = notification.title
            lastPriority = notification.priority
            lastMsgCount = msgCount
            if notification.priority.isHighPriority {
                anyHighPriority = true
            }
        }

        guard acceptedCount > 0 else { return }
        if wokeSnoozed {
            scheduleSnoozedWakeTimer()
        }

        for p in activePanels {
            dismiss(p, animated: false, countAsHandled: false, relayout: false)
        }

        sortAndCapGroups()
        onActiveCountChanged?(visibleCount)

        let targetName = Preferences.shared.targetDisplayName
        let resolvedScreen = ScreenResolver.resolveTargetScreen(named: targetName)

        if isScreenLocked || Preferences.shared.isBoardHidden {
            logMessage("[board] \(isScreenLocked ? "screen locked" : "board hidden"); queued batch=\(acceptedCount) groups=\(boardGroups.count) last='\(lastTitle)'")
            return
        }

        guard let screen = resolvedScreen else {
            logMessage("[board] target display '\(targetName)' disconnected; queued batch=\(acceptedCount) groups=\(boardGroups.count) last='\(lastTitle)'")
            return
        }

        ensureBoardVisibleIfNeeded(refreshHeader: false)
        updateBoardPanel(highlightedGroupId: lastTargetGroupId, pulseHighPriority: anyHighPriority)
        if acceptedCount == 1 {
            logMessage("[board] groups=\(boardGroups.count) msgs=\(lastMsgCount) prio=\(lastPriority.logLabel) on '\(screen.localizedName)' title='\(lastTitle)'")
        } else {
            logMessage("[board] coalesced batch=\(acceptedCount) groups=\(boardGroups.count) on '\(screen.localizedName)' last='\(lastTitle)'")
        }
    }

    private func wakeMatchingSnoozedGroupIfNeeded(channelId: String?, title: String) -> Bool {
        var wokeAny = false
        while let idx = snoozedCards.firstIndex(where: { entry in
            if let chId = channelId, !chId.isEmpty {
                return entry.group.channelId == chId || (entry.group.channelId == nil && entry.group.title == title)
            }
            return entry.group.title == title
        }) {
            let entry = snoozedCards.remove(at: idx)
            _ = mergeRestoredOrWokenGroup(entry.group)
            wokeAny = true
            logMessage("[board] auto-woke snoozed room '\(entry.group.title)' on new message")
        }
        return wokeAny
    }

    private func upsertBoardNotification(_ notification: DoorayNotification) -> (UUID, Int) {
        if let existingIdx = findGroupIndex(channelId: notification.channelId, title: notification.title) {
            var incoming = notification
            if let dupIdx = boardGroups[existingIdx].messages.firstIndex(where: { $0.id == incoming.id }) {
                let prev = boardGroups[existingIdx].messages[dupIdx]
                if incoming.attachment == nil { incoming.attachment = prev.attachment }
                if incoming.channelId == nil { incoming.channelId = prev.channelId }
                if incoming.priority != .mention, let att = incoming.attachment {
                    let combined = [att.title ?? "", att.text ?? ""].joined(separator: "\n")
                    if NotificationClassifier.containsMentionKeyword(in: combined) {
                        incoming.priority = .mention
                    }
                }
                boardGroups[existingIdx].messages[dupIdx] = incoming
            } else {
                boardGroups[existingIdx].messages.append(incoming)
            }
            boardGroups[existingIdx].messages.sort { $0.deliveredDate > $1.deliveredDate }
            if boardGroups[existingIdx].messages.count > maxMessagesPerGroup {
                boardGroups[existingIdx].messages = Array(boardGroups[existingIdx].messages.prefix(maxMessagesPerGroup))
            }
            if boardGroups[existingIdx].messages.first?.id == incoming.id {
                boardGroups[existingIdx].title = incoming.title
            }
            if boardGroups[existingIdx].channelId == nil, let chId = incoming.channelId {
                boardGroups[existingIdx].channelId = chId
                for j in boardGroups[existingIdx].messages.indices where boardGroups[existingIdx].messages[j].channelId == nil {
                    boardGroups[existingIdx].messages[j].channelId = chId
                }
            }
            return (boardGroups[existingIdx].id, boardGroups[existingIdx].messages.count)
        } else {
            let newGroup = ChannelCardGroup(
                channelId: notification.channelId,
                title: notification.title,
                messages: [notification]
            )
            boardGroups.insert(newGroup, at: 0)
            return (newGroup.id, 1)
        }
    }

    private func showBanner(_ notification: DoorayNotification, bypassFilter: Bool) {
        recordRecentTitle(notification.title)

        if !bypassFilter && Preferences.shared.isMuted(notification.title) {
            logMessage("[toast] muted title='\(notification.title)'; skipping")
            return
        }
        if !bypassFilter && Preferences.shared.filterMode == .dmAndMentionOnly && !notification.priority.isHighPriority {
            logMessage("[toast] filtered out (\(notification.priority.logLabel)) title='\(notification.title)'")
            return
        }

        if wakeMatchingSnoozedGroupIfNeeded(channelId: notification.channelId, title: notification.title) {
            scheduleSnoozedWakeTimer()
            sortAndCapGroups()
        }

        let targetName = Preferences.shared.targetDisplayName
        let resolvedScreen = ScreenResolver.resolveTargetScreen(named: targetName)

        if isScreenLocked {
            logMessage("[toast] screen locked; skipping banner '\(notification.title)'")
            return
        }

        guard let screen = resolvedScreen else {
            logMessage("[toast] target display '\(targetName)' not connected; skipping banner '\(notification.title)'")
            return
        }

        // Banner mode: ensure dedicated board panel is closed
        closeBoardPanel()

        if let existingPanel = activePanels.first(where: { $0.notification.id == notification.id }) {
            existingPanel.update(with: notification)
            relayoutIfNeeded()
            existingPanel.scheduleDismiss(after: Preferences.shared.toastDuration)
            logMessage("[toast] updated existing banner title='\(notification.title)'")
            return
        }

        // Enforce max visible stack
        while activePanels.count >= maxVisibleToasts, let oldest = activePanels.first {
            dismiss(oldest, animated: false, countAsHandled: false)
        }

        let panel = ToastPanel(notification: notification)
        panel.onDismissRequested = { [weak self] p in
            self?.dismiss(p, animated: true)
        }
        panel.onActivateRequested = { [weak self] p, optionPressed in
            self?.activateDoorayAndDismiss(p, optionPressed: optionPressed)
        }
        panel.onOpenAttachmentLinkRequested = { [weak self] p, url in
            NSWorkspace.shared.open(url)
            self?.dismiss(p, animated: true)
            logMessage("[toast] opened banner attachment link: \(url.absoluteString)")
        }

        activePanels.append(panel)
        onActiveCountChanged?(activeCount)

        let frames = computeFrames(for: activePanels, on: screen)
        guard let newFrame = frames.last else { return }

        if MotionPreferences.shouldReduceMotion {
            for (idx, p) in activePanels.enumerated() where idx < frames.count {
                p.setFrame(frames[idx], display: true)
            }
            panel.alphaValue = 1.0
            panel.orderFrontRegardless()
        } else {
            let position = Preferences.shared.toastPosition
            let startOffset: CGFloat = (position == .bottomRight) ? -14 : 14
            let initialFrame = newFrame.offsetBy(dx: 0, dy: startOffset)

            panel.alphaValue = 0
            panel.setFrame(initialFrame, display: false)
            panel.orderFrontRegardless()

            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                for (idx, p) in activePanels.enumerated() {
                    if idx < frames.count {
                        p.animator().setFrame(frames[idx], display: true)
                    }
                }
                panel.animator().alphaValue = 1.0
            }
        }

        panel.scheduleDismiss(after: Preferences.shared.toastDuration)
        logMessage("[toast] shown on '\(screen.localizedName)' frame=\(NSStringFromRect(newFrame)) title='\(notification.title)'")
    }

    private func findGroupIndex(channelId: String?, title: String) -> Int? {
        if let chId = channelId, !chId.isEmpty {
            if let idx = boardGroups.firstIndex(where: { $0.channelId == chId }) {
                return idx
            }
        }
        return boardGroups.firstIndex(where: { $0.title == title && ($0.channelId == nil || channelId == nil || $0.channelId == channelId) })
    }

    private func sortAndCapGroups() {
        boardGroups.sort { a, b in
            if a.isPinned != b.isPinned {
                return a.isPinned
            }
            if a.highestPriority != b.highestPriority {
                return a.highestPriority < b.highestPriority
            }
            return a.latestDate > b.latestDate
        }
        if boardGroups.count > maxBoardGroups {
            boardGroups = Array(boardGroups.prefix(maxBoardGroups))
        }
    }

    func switchDisplayStyle() {
        if Preferences.shared.displayStyle == .dedicatedBoard {
            dismissAllBanners(animated: true, countAsHandled: false)
            ensureBoardVisibleIfNeeded()
        } else {
            closeBoardPanel()
        }
        onActiveCountChanged?(visibleCount)
    }

    func activateGroupOrBanner(id: UUID, optionPressed: Bool = false) {
        if boardGroups.contains(where: { $0.id == id }) {
            activateBoardGroup(id: id, optionPressed: optionPressed)
            return
        }
        if let panel = activePanels.first(where: { $0.notification.id == id }) {
            activateDoorayAndDismiss(panel, optionPressed: optionPressed)
        }
    }

    func relayoutIfNeeded() {
        ensureBoardVisibleIfNeeded()

        guard !activePanels.isEmpty else { return }
        let targetName = Preferences.shared.targetDisplayName
        guard let screen = ScreenResolver.resolveTargetScreen(named: targetName) else {
            dismissAllBanners(animated: false, countAsHandled: false)
            return
        }

        let frames = computeFrames(for: activePanels, on: screen)
        if MotionPreferences.shouldReduceMotion {
            for (idx, p) in activePanels.enumerated() where idx < frames.count {
                p.setFrame(frames[idx], display: true)
            }
        } else {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                for (idx, p) in activePanels.enumerated() {
                    if idx < frames.count {
                        p.animator().setFrame(frames[idx], display: true)
                    }
                }
            }
        }
    }

    func clearBoard(includePinned: Bool = false) {
        let hasUnpinned = boardGroups.contains { !$0.isPinned }
        if !includePinned && hasUnpinned {
            for grp in boardGroups where !grp.isPinned {
                recordHandledMessages(grp.messages)
            }
            for grp in boardGroups.reversed() where !grp.isPinned {
                archiveDismissed(grp)
            }
            boardGroups.removeAll { !$0.isPinned }
            logMessage("[board] cleared unpinned cards (pinned preserved=\(boardGroups.count))")
        } else {
            for grp in boardGroups {
                recordHandledMessages(grp.messages)
            }
            for grp in boardGroups.reversed() {
                archiveDismissed(grp)
            }
            boardGroups.removeAll()
            logMessage("[board] cleared")
        }
        updateBoardPanel()
        onActiveCountChanged?(visibleCount)
    }

    func applyFilterChanges() {
        if Preferences.shared.filterMode == .dmAndMentionOnly {
            var filtered: [ChannelCardGroup] = []
            var removedOriginals: [ChannelCardGroup] = []
            for var grp in boardGroups {
                if grp.isPinned {
                    filtered.append(grp)
                    continue
                }
                let original = grp
                grp.messages.removeAll { !$0.priority.isHighPriority && !$0.isTest }
                if grp.messages.isEmpty {
                    removedOriginals.append(original)
                } else {
                    filtered.append(grp)
                }
            }
            for original in removedOriginals.reversed() {
                archiveDismissed(original)
            }
            boardGroups = filtered

            var filteredSnoozed: [(group: ChannelCardGroup, wakeAt: Date)] = []
            var snoozedChanged = false
            for var entry in snoozedCards {
                if entry.group.isPinned {
                    filteredSnoozed.append(entry)
                    continue
                }
                let beforeCount = entry.group.messages.count
                entry.group.messages.removeAll { !$0.priority.isHighPriority && !$0.isTest }
                if entry.group.messages.count != beforeCount {
                    snoozedChanged = true
                }
                if !entry.group.messages.isEmpty {
                    filteredSnoozed.append(entry)
                }
            }
            if snoozedChanged {
                snoozedCards = filteredSnoozed
                scheduleSnoozedWakeTimer()
            }

            let filteredBanners = activePanels.filter { !$0.notification.priority.isHighPriority && !$0.notification.isTest }
            for p in filteredBanners {
                dismiss(p, animated: true, countAsHandled: false)
            }
        }
        sortAndCapGroups()
        updateBoardPanel()
        boardPanel?.refreshHeaderFilterPill()
        onActiveCountChanged?(visibleCount)
    }

    private func reclassifyNotification(_ msg: DoorayNotification) -> DoorayNotification {
        var updated = msg
        var prio = NotificationClassifier.classify(title: updated.title, rawBody: updated.cleanBody, parsedSender: updated.sender)
        if let att = updated.attachment, prio != .mention {
            let combined = [att.title ?? "", att.text ?? ""].joined(separator: "\n")
            if NotificationClassifier.containsMentionKeyword(in: combined) {
                prio = .mention
            }
        }
        updated.priority = prio
        return updated
    }

    func reclassifyAllAndRefresh() {
        for gIdx in boardGroups.indices {
            for mIdx in boardGroups[gIdx].messages.indices {
                boardGroups[gIdx].messages[mIdx] = reclassifyNotification(boardGroups[gIdx].messages[mIdx])
            }
        }
        for sIdx in snoozedCards.indices {
            for mIdx in snoozedCards[sIdx].group.messages.indices {
                snoozedCards[sIdx].group.messages[mIdx] = reclassifyNotification(snoozedCards[sIdx].group.messages[mIdx])
            }
        }
        for p in activePanels {
            p.update(with: reclassifyNotification(p.notification))
        }
        applyFilterChanges()
    }

    func refreshPauseState() {
        boardPanel?.refreshPauseState()
    }

    func refreshClock() {
        boardPanel?.refreshClock()
    }

    func refreshAppearance() {
        boardPanel?.refreshAppearance()
        for p in activePanels {
            p.update(with: p.notification)
        }
    }

    func pruneExpiredNotifications(now: Date = Date()) {
        let expireOpt = Preferences.shared.autoExpireOption
        guard expireOpt != .off else { return }
        let cutoff = now.addingTimeInterval(-expireOpt.seconds)
        let keepP1 = Preferences.shared.keepHighPriorityOnAutoExpire

        var removedMessages = 0
        for idx in boardGroups.indices {
            if boardGroups[idx].isPinned { continue }
            let beforeCount = boardGroups[idx].messages.count
            boardGroups[idx].messages.removeAll { msg in
                if msg.isTest { return false }
                if keepP1 && msg.priority.isHighPriority { return false }
                return msg.deliveredDate < cutoff
            }
            removedMessages += (beforeCount - boardGroups[idx].messages.count)
        }
        let beforeGroups = boardGroups.count
        boardGroups.removeAll { $0.messages.isEmpty }
        let removedGroups = beforeGroups - boardGroups.count

        if removedMessages > 0 || removedGroups > 0 {
            sortAndCapGroups()
            updateBoardPanel()
            onActiveCountChanged?(visibleCount)
            logMessage("[board] auto-expired \(removedMessages) message(s), \(removedGroups) group(s) (ttl=\(expireOpt.rawValue)m, keepP1=\(keepP1))")
        }
    }

    func muteRoom(title: String) {
        Preferences.shared.muteTitle(title)
        boardGroups.removeAll { $0.title == title }
        let beforeSnoozed = snoozedCards.count
        snoozedCards.removeAll { $0.group.title == title }
        if snoozedCards.count != beforeSnoozed {
            scheduleSnoozedWakeTimer()
        }
        let matchingBanners = activePanels.filter { $0.notification.title == title }
        for p in matchingBanners {
            dismiss(p, animated: true, countAsHandled: false)
        }
        updateBoardPanel()
        onActiveCountChanged?(visibleCount)
        logMessage("[board] muted room '\(title)'")
    }

    @discardableResult
    func backfillChannelId(title: String, channelId: String) -> [DoorayNotification] {
        var backfilled: [DoorayNotification] = []
        var updated = false
        for i in boardGroups.indices where !boardGroups[i].containsOnlyTest {
            if boardGroups[i].channelId == nil && boardGroups[i].title == title {
                boardGroups[i].channelId = channelId
                for j in boardGroups[i].messages.indices {
                    if boardGroups[i].messages[j].channelId == nil {
                        boardGroups[i].messages[j].channelId = channelId
                        backfilled.append(boardGroups[i].messages[j])
                    }
                }
                updated = true
            }
        }
        for i in snoozedCards.indices where !snoozedCards[i].group.containsOnlyTest {
            if snoozedCards[i].group.channelId == nil && snoozedCards[i].group.title == title {
                snoozedCards[i].group.channelId = channelId
                for j in snoozedCards[i].group.messages.indices where snoozedCards[i].group.messages[j].channelId == nil {
                    snoozedCards[i].group.messages[j].channelId = channelId
                    backfilled.append(snoozedCards[i].group.messages[j])
                }
            }
        }
        if updated {
            // Merge groups that now share the same channelId
            var merged: [ChannelCardGroup] = []
            for grp in boardGroups {
                if let chId = grp.channelId, let existingIdx = merged.firstIndex(where: { $0.channelId == chId }) {
                    merged[existingIdx].isPinned = merged[existingIdx].isPinned || grp.isPinned
                    for msg in grp.messages where !merged[existingIdx].messages.contains(where: { $0.id == msg.id }) {
                        merged[existingIdx].messages.append(msg)
                    }
                    merged[existingIdx].messages.sort { $0.deliveredDate > $1.deliveredDate }
                    if merged[existingIdx].messages.count > maxMessagesPerGroup {
                        merged[existingIdx].messages = Array(merged[existingIdx].messages.prefix(maxMessagesPerGroup))
                    }
                    if let newestTitle = merged[existingIdx].messages.first?.title {
                        merged[existingIdx].title = newestTitle
                    }
                } else {
                    merged.append(grp)
                }
            }
            boardGroups = merged
            sortAndCapGroups()
            updateBoardPanel()
            onActiveCountChanged?(visibleCount)
            logMessage("[board] backfilled channelId=\(channelId) for title='\(title)'")
        }
        for p in activePanels where !p.notification.isTest {
            if p.notification.channelId == nil && p.notification.title == title {
                p.notification.channelId = channelId
                backfilled.append(p.notification)
            }
        }
        return backfilled
    }

    @discardableResult
    func applyAttachment(notificationId: UUID, attachment: NotificationAttachment) -> Bool {
        guard attachment.hasContent else { return false }

        let combined = [attachment.title ?? "", attachment.text ?? ""].joined(separator: "\n")
        let mentionsUser = NotificationClassifier.containsMentionKeyword(in: combined)

        for gIdx in boardGroups.indices {
            if let mIdx = boardGroups[gIdx].messages.firstIndex(where: { $0.id == notificationId }) {
                boardGroups[gIdx].messages[mIdx].attachment = attachment
                var upgradedToMention = false
                if boardGroups[gIdx].messages[mIdx].priority != .mention && mentionsUser {
                    boardGroups[gIdx].messages[mIdx].priority = .mention
                    upgradedToMention = true
                }
                let groupId = boardGroups[gIdx].id
                let roomTitle = boardGroups[gIdx].title
                sortAndCapGroups()
                updateBoardPanel(
                    highlightedGroupId: upgradedToMention ? groupId : nil,
                    pulseHighPriority: upgradedToMention
                )
                let attTitle = attachment.title ?? ""
                logMessage("[enrich] attached title='\(attTitle)' to '\(roomTitle)' (promotedToMention=\(upgradedToMention))")
                if upgradedToMention {
                    onPromotedToMention?()
                }
                return true
            }
        }

        for sIdx in snoozedCards.indices {
            if let mIdx = snoozedCards[sIdx].group.messages.firstIndex(where: { $0.id == notificationId }) {
                snoozedCards[sIdx].group.messages[mIdx].attachment = attachment
                var upgradedToMention = false
                if snoozedCards[sIdx].group.messages[mIdx].priority != .mention && mentionsUser {
                    snoozedCards[sIdx].group.messages[mIdx].priority = .mention
                    upgradedToMention = true
                }
                let attTitle = attachment.title ?? ""
                let roomTitle = snoozedCards[sIdx].group.title
                if upgradedToMention {
                    let entry = snoozedCards.remove(at: sIdx)
                    scheduleSnoozedWakeTimer()
                    let wokenGroupId = mergeRestoredOrWokenGroup(entry.group)
                    sortAndCapGroups()
                    if Preferences.shared.displayStyle == .dedicatedBoard {
                        updateBoardPanel(highlightedGroupId: wokenGroupId, pulseHighPriority: true)
                    } else if let latestMsg = entry.group.messages.first {
                        showBanner(latestMsg, bypassFilter: true)
                    }
                    onActiveCountChanged?(visibleCount)
                    logMessage("[enrich] attached & auto-woke snoozed room '\(roomTitle)' title='\(attTitle)' (promotedToMention=true)")
                    onPromotedToMention?()
                } else {
                    logMessage("[enrich] attached title='\(attTitle)' to snoozed room '\(roomTitle)' (promotedToMention=false)")
                }
                return true
            }
        }

        for p in activePanels where p.notification.id == notificationId {
            var updated = p.notification
            updated.attachment = attachment
            var upgradedToMention = false
            if updated.priority != .mention && mentionsUser {
                updated.priority = .mention
                upgradedToMention = true
            }
            p.update(with: updated)
            relayoutIfNeeded()
            let attTitle = attachment.title ?? ""
            logMessage("[enrich] attached to banner title='\(attTitle)' room='\(updated.title)' (promotedToMention=\(upgradedToMention))")
            if upgradedToMention {
                onPromotedToMention?()
            }
            return true
        }

        return false
    }

    func markChannelRead(channelId: String, knownTitles: Set<String>) {
        let removedGroups = boardGroups.filter { grp in
            grp.channelId == channelId || (grp.channelId == nil && !grp.containsOnlyTest && knownTitles.contains(grp.title))
        }
        for grp in removedGroups {
            recordHandledMessages(grp.messages)
        }
        let beforeBoard = boardGroups.count
        boardGroups.removeAll { grp in
            grp.channelId == channelId || (grp.channelId == nil && !grp.containsOnlyTest && knownTitles.contains(grp.title))
        }
        let removedBoard = beforeBoard - boardGroups.count

        let removedSnoozedEntries = snoozedCards.filter { entry in
            let grp = entry.group
            return grp.channelId == channelId || (grp.channelId == nil && !grp.containsOnlyTest && knownTitles.contains(grp.title))
        }
        for entry in removedSnoozedEntries {
            recordHandledMessages(entry.group.messages)
        }
        let beforeSnoozed = snoozedCards.count
        snoozedCards.removeAll { entry in
            let grp = entry.group
            return grp.channelId == channelId || (grp.channelId == nil && !grp.containsOnlyTest && knownTitles.contains(grp.title))
        }
        let removedSnoozed = beforeSnoozed - snoozedCards.count
        if removedSnoozed > 0 {
            scheduleSnoozedWakeTimer()
        }

        let matchingBanners = activePanels.filter { p in
            p.notification.channelId == channelId || (p.notification.channelId == nil && !p.notification.isTest && knownTitles.contains(p.notification.title))
        }
        for p in matchingBanners {
            dismiss(p, animated: true, countAsHandled: true)
        }

        if removedBoard > 0 || removedSnoozed > 0 {
            updateBoardPanel()
            onActiveCountChanged?(visibleCount)
        }
        let totalRemoved = removedBoard + removedSnoozed + matchingBanners.count
        if totalRemoved > 0 {
            logMessage("[board] auto-dismissed \(totalRemoved) read group(s) for channel \(channelId) (remaining=\(boardGroups.count))")
        }
    }

    func markAllRead(includeTest: Bool = false) {
        let beforeBoard = boardGroups.count
        var removedMessages = 0
        for idx in boardGroups.indices {
            let toRemove = boardGroups[idx].messages.filter { includeTest || !$0.isTest }
            recordHandledMessages(toRemove)
            let beforeMsgs = boardGroups[idx].messages.count
            boardGroups[idx].messages.removeAll { includeTest || !$0.isTest }
            removedMessages += (beforeMsgs - boardGroups[idx].messages.count)
        }
        boardGroups.removeAll { $0.messages.isEmpty }
        let removedBoard = beforeBoard - boardGroups.count

        let beforeSnoozed = snoozedCards.count
        for idx in snoozedCards.indices {
            let toRemove = snoozedCards[idx].group.messages.filter { includeTest || !$0.isTest }
            recordHandledMessages(toRemove)
            let beforeMsgs = snoozedCards[idx].group.messages.count
            snoozedCards[idx].group.messages.removeAll { includeTest || !$0.isTest }
            removedMessages += (beforeMsgs - snoozedCards[idx].group.messages.count)
        }
        snoozedCards.removeAll { $0.group.messages.isEmpty }
        let removedSnoozed = beforeSnoozed - snoozedCards.count
        if removedSnoozed > 0 {
            scheduleSnoozedWakeTimer()
        }

        let matchingBanners = activePanels.filter { p in
            includeTest || !p.notification.isTest
        }
        for p in matchingBanners {
            dismiss(p, animated: true, countAsHandled: true)
        }

        if removedMessages > 0 || removedBoard > 0 || removedSnoozed > 0 {
            sortAndCapGroups()
            updateBoardPanel()
            onActiveCountChanged?(visibleCount)
        }
        let totalRemoved = removedBoard + removedSnoozed + matchingBanners.count
        if totalRemoved > 0 {
            logMessage("[board] auto-dismissed \(totalRemoved) group(s) (unread=0, remaining=\(boardGroups.count))")
        }
    }

    func dismissVisible() {
        if Preferences.shared.displayStyle == .dedicatedBoard {
            clearBoard()
        } else {
            dismissAllBanners(animated: true, countAsHandled: true)
        }
    }

    func dismissAll() {
        if !snoozedCards.isEmpty {
            snoozedCards.removeAll()
            scheduleSnoozedWakeTimer()
        }
        clearBoard(includePinned: true)
        dismissAllBanners(animated: true, countAsHandled: true)
    }

    private func dismissAllBanners(animated: Bool = true, countAsHandled: Bool = false) {
        let copy = activePanels
        for p in copy {
            dismiss(p, animated: animated, countAsHandled: countAsHandled)
        }
    }

    private func archiveDismissed(_ group: ChannelCardGroup) {
        guard !group.messages.isEmpty else { return }
        var copy = group
        copy.isPinned = false
        dismissedHistory.removeAll { $0.id == copy.id }
        dismissedHistory.insert(copy, at: 0)
        if dismissedHistory.count > maxDismissedHistory {
            dismissedHistory = Array(dismissedHistory.prefix(maxDismissedHistory))
        }
    }

    func togglePin(id: UUID) {
        guard let idx = boardGroups.firstIndex(where: { $0.id == id }) else { return }
        boardGroups[idx].isPinned.toggle()
        let pinned = boardGroups[idx].isPinned
        let title = boardGroups[idx].title
        sortAndCapGroups()
        updateBoardPanel()
        logMessage("[board] \(pinned ? "pinned" : "unpinned") room '\(title)'")
    }

    func snoozeGroup(id: UUID, duration: TimeInterval) {
        guard let idx = boardGroups.firstIndex(where: { $0.id == id }) else { return }
        var grp = boardGroups.remove(at: idx)
        let wakeAt = Date().addingTimeInterval(max(60, duration))
        if let existingSnoozedIdx = snoozedCards.firstIndex(where: { entry in
            if entry.group.id == grp.id { return true }
            if let chId = grp.channelId, !chId.isEmpty {
                return entry.group.channelId == chId
            }
            return entry.group.title == grp.title && (entry.group.channelId == nil || grp.channelId == nil)
        }) {
            let existing = snoozedCards.remove(at: existingSnoozedIdx).group
            grp.isPinned = grp.isPinned || existing.isPinned
            if grp.channelId == nil { grp.channelId = existing.channelId }
            for msg in existing.messages where !grp.messages.contains(where: { $0.id == msg.id }) {
                grp.messages.append(msg)
            }
            grp.messages.sort { $0.deliveredDate > $1.deliveredDate }
            if grp.messages.count > maxMessagesPerGroup {
                grp.messages = Array(grp.messages.prefix(maxMessagesPerGroup))
            }
        }
        snoozedCards.append((group: grp, wakeAt: wakeAt))
        snoozedCards.sort { $0.wakeAt < $1.wakeAt }
        scheduleSnoozedWakeTimer()
        updateBoardPanel()
        onActiveCountChanged?(visibleCount)
        logMessage("[board] snoozed room '\(grp.title)' until \(ContextualSnoozeHelper.formatWakeTime(wakeAt))")
    }

    func wakeSnoozedGroup(id: UUID) {
        guard let idx = snoozedCards.firstIndex(where: { $0.group.id == id }) else { return }
        let entry = snoozedCards.remove(at: idx)
        let targetId = mergeRestoredOrWokenGroup(entry.group)
        scheduleSnoozedWakeTimer()
        sortAndCapGroups()
        if Preferences.shared.displayStyle == .dedicatedBoard {
            updateBoardPanel(
                highlightedGroupId: targetId,
                pulseHighPriority: entry.group.highestPriority.isHighPriority
            )
        } else if let latestMsg = entry.group.messages.first {
            showBanner(latestMsg, bypassFilter: true)
        }
        onActiveCountChanged?(visibleCount)
        logMessage("[board] woke snoozed room '\(entry.group.title)'")
    }

    func wakeAllSnoozedGroups() {
        guard !snoozedCards.isEmpty else { return }
        let all = snoozedCards
        snoozedCards.removeAll()
        scheduleSnoozedWakeTimer()
        for entry in all {
            _ = mergeRestoredOrWokenGroup(entry.group)
        }
        sortAndCapGroups()
        if Preferences.shared.displayStyle == .dedicatedBoard {
            updateBoardPanel()
        } else {
            for entry in all {
                if let latestMsg = entry.group.messages.first {
                    showBanner(latestMsg, bypassFilter: true)
                }
            }
        }
        onActiveCountChanged?(visibleCount)
        logMessage("[board] woke all snoozed groups (\(all.count))")
    }

    func wakeDueSnoozedGroups(now: Date = Date()) {
        guard !snoozedCards.isEmpty else {
            scheduleSnoozedWakeTimer()
            return
        }
        let due = snoozedCards.filter { $0.wakeAt <= now }
        guard !due.isEmpty else {
            scheduleSnoozedWakeTimer()
            return
        }
        snoozedCards.removeAll { $0.wakeAt <= now }
        scheduleSnoozedWakeTimer()
        var lastId: UUID?
        var anyHighPriority = false
        for entry in due {
            lastId = mergeRestoredOrWokenGroup(entry.group)
            if entry.group.highestPriority.isHighPriority {
                anyHighPriority = true
            }
        }
        sortAndCapGroups()
        if Preferences.shared.displayStyle == .dedicatedBoard {
            updateBoardPanel(highlightedGroupId: lastId, pulseHighPriority: anyHighPriority)
        } else {
            for entry in due {
                if let latestMsg = entry.group.messages.first {
                    showBanner(latestMsg, bypassFilter: true)
                }
            }
        }
        onActiveCountChanged?(visibleCount)
        logMessage("[board] auto-woke \(due.count) due snoozed group(s)")
    }

    @discardableResult
    func openTopPriorityRoom(optionPressed: Bool = false) -> Bool {
        if Preferences.shared.displayStyle == .dedicatedBoard {
            guard let target = boardGroups.first(where: { $0.highestPriority.isHighPriority }) ?? boardGroups.first else {
                return false
            }
            activateBoardGroup(id: target.id, optionPressed: optionPressed)
            return true
        }
        guard let panel = activePanels.reversed().first(where: { $0.notification.priority.isHighPriority }) ?? activePanels.last else {
            return false
        }
        activateDoorayAndDismiss(panel, optionPressed: optionPressed)
        return true
    }

    private func scheduleSnoozedWakeTimer() {
        snoozedWakeTimer?.invalidate()
        snoozedWakeTimer = nil
        guard let earliest = snoozedCards.map({ $0.wakeAt }).min() else { return }
        let interval = max(0.5, earliest.timeIntervalSinceNow)
        let timer = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            self?.wakeDueSnoozedGroups()
        }
        timer.tolerance = 1.0
        RunLoop.main.add(timer, forMode: .common)
        snoozedWakeTimer = timer
    }

    private func mergeRestoredOrWokenGroup(_ grp: ChannelCardGroup) -> UUID {
        if let existingIdx = findGroupIndex(channelId: grp.channelId, title: grp.title) {
            boardGroups[existingIdx].isPinned = boardGroups[existingIdx].isPinned || grp.isPinned
            for msg in grp.messages where !boardGroups[existingIdx].messages.contains(where: { $0.id == msg.id }) {
                boardGroups[existingIdx].messages.append(msg)
            }
            boardGroups[existingIdx].messages.sort { $0.deliveredDate > $1.deliveredDate }
            if boardGroups[existingIdx].messages.count > maxMessagesPerGroup {
                boardGroups[existingIdx].messages = Array(boardGroups[existingIdx].messages.prefix(maxMessagesPerGroup))
            }
            if boardGroups[existingIdx].channelId == nil, let chId = grp.channelId {
                boardGroups[existingIdx].channelId = chId
                for j in boardGroups[existingIdx].messages.indices where boardGroups[existingIdx].messages[j].channelId == nil {
                    boardGroups[existingIdx].messages[j].channelId = chId
                }
            }
            return boardGroups[existingIdx].id
        } else {
            boardGroups.insert(grp, at: 0)
            return grp.id
        }
    }

    @discardableResult
    func restoreLastDismissed() -> String? {
        guard let first = dismissedHistory.first else { return nil }
        return restoreDismissed(id: first.id)
    }

    @discardableResult
    func restoreDismissed(id: UUID) -> String? {
        guard let idx = dismissedHistory.firstIndex(where: { $0.id == id }) else { return nil }
        let restored = dismissedHistory.remove(at: idx)
        let targetGroupId = mergeRestoredOrWokenGroup(restored)
        sortAndCapGroups()
        updateBoardPanel(highlightedGroupId: targetGroupId, pulseHighPriority: false)
        onActiveCountChanged?(visibleCount)
        logMessage("[board] restored dismissed card '\(restored.title)'")
        return restored.title
    }

    private func removeBoardGroup(id: UUID) {
        if let idx = boardGroups.firstIndex(where: { $0.id == id }) {
            recordHandledMessages(boardGroups[idx].messages)
            archiveDismissed(boardGroups[idx])
            boardGroups.remove(at: idx)
        }
        updateBoardPanel()
        onActiveCountChanged?(visibleCount)
    }

    private func dismissBotGroups() {
        let targets = boardGroups.filter { !$0.isPinned && $0.highestPriority == .bot }
        guard !targets.isEmpty else { return }
        for grp in targets {
            recordHandledMessages(grp.messages)
        }
        for grp in targets.reversed() {
            archiveDismissed(grp)
        }
        boardGroups.removeAll { !$0.isPinned && $0.highestPriority == .bot }
        updateBoardPanel()
        onActiveCountChanged?(visibleCount)
        logMessage("[board] dismissed \(targets.count) bot group(s)")
    }

    private func closeBoardPanel() {
        guard let panel = boardPanel else { return }
        boardPanel = nil
        panel.orderOut(nil)
        panel.close()
    }

    private func dismiss(_ panel: ToastPanel, animated: Bool, countAsHandled: Bool = true, relayout: Bool = true) {
        guard let idx = activePanels.firstIndex(where: { $0 === panel }) else { return }
        if countAsHandled {
            recordHandledMessages([panel.notification])
        }
        panel.markClosing()
        activePanels.remove(at: idx)
        onActiveCountChanged?(visibleCount)

        let finishClose: () -> Void = {
            panel.orderOut(nil)
            panel.close()
        }

        if animated && !MotionPreferences.shouldReduceMotion {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
                panel.animator().alphaValue = 0
            }, completionHandler: finishClose)
            if relayout { relayoutIfNeeded() }
        } else {
            finishClose()
            if relayout { relayoutIfNeeded() }
        }
    }

    static func shouldUseDeepLink(
        channelId: String?,
        activeChannelId: String?,
        isDoorayRunning: Bool,
        preferDeepLink: Bool,
        optionPressed: Bool
    ) -> Bool {
        guard DoorayDeepLinkResolver.isStrictAsciiDigits(channelId), let chId = channelId else {
            return false
        }
        if isDoorayRunning, activeChannelId == chId {
            return false
        }
        if !isDoorayRunning {
            return true
        }
        return optionPressed ? !preferDeepLink : preferDeepLink
    }

    func activateBoardGroup(id: UUID, optionPressed: Bool = false) {
        guard let grp = boardGroups.first(where: { $0.id == id }) else { return }
        openDoorayApp(channelId: grp.channelId, optionPressed: optionPressed)
    }

    func openGroupAttachmentLink(id: UUID, url: URL) {
        _ = openURLHandler?(url) ?? NSWorkspace.shared.open(url)
        logMessage("[board] opened attachment link: \(url.absoluteString)")
    }

    private func openDoorayApp(channelId: String? = nil, optionPressed: Bool = false) {
        let isRunning = isDoorayRunningProvider?()
            ?? !NSRunningApplication.runningApplications(withBundleIdentifier: Constants.doorayBundleID).isEmpty
        let activeCh = resolveActiveChannelId?()

        if ToastManager.shouldUseDeepLink(
            channelId: channelId,
            activeChannelId: activeCh,
            isDoorayRunning: isRunning,
            preferDeepLink: Preferences.shared.useDeepLinkOnCardClick,
            optionPressed: optionPressed
        ), let url = DoorayDeepLinkResolver.buildChannelURL(channelId: channelId, memberId: resolveMemberId?()) {
            logMessage("[toast] opening Dooray deep link: \(url.absoluteString)")
            let opened = openURLHandler?(url) ?? NSWorkspace.shared.open(url)
            if opened {
                return
            }
        }
        if let activateAppHandler {
            logMessage("[toast] activating Dooray Messenger without reload")
            activateAppHandler()
            return
        }
        let appURL = URL(fileURLWithPath: Constants.doorayAppPath)
        if FileManager.default.fileExists(atPath: appURL.path) {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            logMessage("[toast] activating Dooray Messenger without reload")
            NSWorkspace.shared.openApplication(at: appURL, configuration: config) { _, err in
                if let err {
                    logMessage("[toast] failed to open Dooray Messenger: \(err)")
                }
            }
        }
    }

    private func activateDoorayAndDismiss(_ panel: ToastPanel, optionPressed: Bool = false) {
        openDoorayApp(channelId: panel.notification.channelId, optionPressed: optionPressed)
        dismiss(panel, animated: true)
    }

    private func computeFrames(for panels: [ToastPanel], on screen: NSScreen) -> [NSRect] {
        let vf = screen.visibleFrame
        let position = Preferences.shared.toastPosition

        // Newest toast is at the edge (closest to anchor), older ones stack away
        var result = Array(repeating: NSRect.zero, count: panels.count)

        switch position {
        case .topRight, .topLeft, .topCenter:
            var cursorY = vf.maxY - margin
            for i in stride(from: panels.count - 1, through: 0, by: -1) {
                let size = panels[i].cardSize
                let x: CGFloat
                switch position {
                case .topRight:
                    x = vf.maxX - size.width - margin
                case .topLeft:
                    x = vf.minX + margin
                case .topCenter:
                    x = vf.midX - size.width / 2.0
                case .bottomRight:
                    x = vf.maxX - size.width - margin
                }
                let y = cursorY - size.height
                result[i] = NSRect(x: x, y: y, width: size.width, height: size.height)
                cursorY = y - gap
            }
        case .bottomRight:
            var cursorY = vf.minY + margin
            for i in stride(from: panels.count - 1, through: 0, by: -1) {
                let size = panels[i].cardSize
                let x = vf.maxX - size.width - margin
                let y = cursorY
                result[i] = NSRect(x: x, y: y, width: size.width, height: size.height)
                cursorY = y + size.height + gap
            }
        }

        return result
    }
}

