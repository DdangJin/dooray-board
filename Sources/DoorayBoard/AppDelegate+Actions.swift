import AppKit
import DoorayBoardCore
import DoorayBoardUI
import Foundation

// MARK: - Menu Actions & Modal Prompts

extension AppDelegate {
    @objc func openFullDiskAccessSettings() {
        sessionCoordinator.openFullDiskAccessSettings()
    }

    @objc func sendTestToast() {
        sessionCoordinator.sendTestToast()
    }

    @objc func replayLatest() {
        sessionCoordinator.replayLatest()
    }

    @objc func dismissAllToasts() {
        sessionCoordinator.dismissVisible()
    }

    @objc func toggleHideBoard() {
        sessionCoordinator.toggleHideBoard()
    }

    @objc func toggleDimStandbyMode() {
        sessionCoordinator.toggleDimStandbyMode()
    }

    @objc func toggleSyncWithMacOSFocus() {
        sessionCoordinator.toggleSyncWithMacOSFocus()
    }

    @objc func toggleHideFromScreenSharing() {
        sessionCoordinator.toggleHideFromScreenSharing()
    }

    @objc func toggleEnableGlobalHotKeys() {
        sessionCoordinator.toggleEnableGlobalHotKeys()
    }

    @objc func toggleUseDeepLinkOnCardClick() {
        sessionCoordinator.toggleUseDeepLinkOnCardClick()
    }

    @objc func restoreLastDismissedMenu() {
        sessionCoordinator.restoreLastDismissed()
    }

    @objc func restoreDismissedMenu(_ sender: NSMenuItem) {
        guard let uuidStr = sender.representedObject as? String,
              let id = UUID(uuidString: uuidStr) else { return }
        sessionCoordinator.restoreDismissed(cardId: id)
    }

    @objc func wakeSnoozedFromMenu(_ sender: NSMenuItem) {
        guard let uuidStr = sender.representedObject as? String,
              let id = UUID(uuidString: uuidStr) else { return }
        sessionCoordinator.wakeSnoozed(cardId: id)
    }

    @objc func wakeAllSnoozedFromMenu() {
        sessionCoordinator.wakeAllSnoozed()
    }

    @objc func jumpToGroupMenu(_ sender: NSMenuItem) {
        guard let uuidStr = sender.representedObject as? String,
              let id = UUID(uuidString: uuidStr) else { return }
        let optionPressed = NSApp.currentEvent?.modifierFlags.contains(.option) == true
        sessionCoordinator.activateCardFromMenu(cardId: id, optionPressed: optionPressed)
    }

    @objc func selectQuietHours(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let opt = QuietHoursOption(rawValue: raw) else { return }
        sessionCoordinator.selectQuietHours(opt)
    }

    @objc func togglePause() {
        sessionCoordinator.togglePause()
    }

    @objc func resumePauseMenu() {
        sessionCoordinator.resumePause()
    }

    @objc func toggleManualPauseMenu() {
        sessionCoordinator.toggleManualPause()
    }

    @objc func snoozeMinutesMenu(_ sender: NSMenuItem) {
        guard let mins = sender.representedObject as? Int, mins > 0 else { return }
        sessionCoordinator.snooze(minutes: mins)
    }

    @objc func togglePlaySoundOnHighPriority() {
        sessionCoordinator.togglePlaySoundOnHighPriority()
    }

    @objc func toggleEnableOnDeviceSummary() {
        sessionCoordinator.toggleEnableOnDeviceSummary()
    }

    @objc func selectAutoExpire(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? Int,
              let opt = AutoExpireOption(rawValue: raw) else { return }
        sessionCoordinator.selectAutoExpire(opt)
    }

    @objc func toggleKeepHighPriorityOnAutoExpire() {
        sessionCoordinator.toggleKeepHighPriorityOnAutoExpire()
    }

    @objc func selectFontScale(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let opt = FontScaleOption(rawValue: raw) else { return }
        sessionCoordinator.selectFontScale(opt)
    }

    @objc func selectBackdropOpacity(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let opt = BackdropOpacityOption(rawValue: raw) else { return }
        sessionCoordinator.selectBackdropOpacity(opt)
    }

    @objc func selectFilterMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = FilterMode(rawValue: raw) else { return }
        sessionCoordinator.selectFilterMode(mode)
    }

    @objc func toggleChannelMention() {
        sessionCoordinator.toggleChannelMention()
    }

    @objc func promptMentionKeywords() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "멘션 키워드 설정"
        alert.informativeText = "본인 멘션으로 강조(P1)할 키워드를 쉼표(,)로 구분해 입력하세요.\n비워두면 직접 멘션 감지를 비활성화합니다.\n예: @홍길동, @닉네임, 긴급"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "저장")
        alert.addButton(withTitle: "취소")

        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        input.stringValue = settingsStore.load().mentionKeywords.joined(separator: ", ")
        input.placeholderString = "예: @홍길동, @닉네임, 긴급"
        alert.accessoryView = input
        alert.window.initialFirstResponder = input
        alert.window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 2)
        alert.window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]

        if alert.runModal() == .alertFirstButtonReturn {
            let parsed = input.stringValue
                .components(separatedBy: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            sessionCoordinator.updateMentionKeywords(parsed)
        }
    }

    @objc func muteRoomMenu(_ sender: NSMenuItem) {
        guard let title = sender.representedObject as? String else { return }
        sessionCoordinator.muteRoom(title: title)
    }

    @objc func unmuteRoomMenu(_ sender: NSMenuItem) {
        guard let title = sender.representedObject as? String else { return }
        sessionCoordinator.unmuteRoom(title: title)
    }

    @objc func selectDisplayStyle(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = DisplayMode(rawValue: raw) else { return }
        sessionCoordinator.selectDisplayMode(mode)
    }

    @objc func selectDuration(_ sender: NSMenuItem) {
        guard let sec = sender.representedObject as? Double else { return }
        sessionCoordinator.selectDuration(sec)
    }

    @objc func selectPosition(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let pos = BannerPosition(rawValue: raw) else { return }
        sessionCoordinator.selectPosition(pos)
    }

    @objc func selectDisplay(_ sender: NSMenuItem) {
        if let info = sender.representedObject as? [String: Any],
           let name = info["name"] as? String {
            let dispId = info["id"] as? UInt32
            sessionCoordinator.applyDisplaySelection(name, displayId: dispId)
            return
        }
        guard let name = sender.representedObject as? String else { return }
        sessionCoordinator.applyDisplaySelection(name, displayId: nil)
    }

    @objc func promptCustomDisplayName() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "대상 모니터 지정"
        alert.informativeText = "알림 보드를 띄울 모니터 이름(또는 일부 문자열)을 입력하세요.\n예: TYPE-C, DELL U2723QE, HP E243i"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "적용")
        alert.addButton(withTitle: "취소")

        let displays = ScreenBridge.descriptors()
        let currentTarget = settingsStore.load().targetDisplayName
            ?? ScreenMatcher.defaultDisplayName(from: displays)
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        input.stringValue = currentTarget
        input.placeholderString = "예: TYPE-C"
        alert.accessoryView = input
        alert.window.initialFirstResponder = input
        alert.window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 2)
        alert.window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]

        if alert.runModal() == .alertFirstButtonReturn {
            sessionCoordinator.applyDisplaySelection(input.stringValue, displayId: nil)
        }
    }

    @objc func quitApp() {
        NSApp.terminate(nil)
    }
}
