import AppKit
import DoorayBoardCore
import DoorayBoardUI
import Foundation

// MARK: - Menu Actions & Modal Prompts

extension AppDelegate {
    @objc func openSettingsWindow() {
        quickControlPanel?.dismiss()
        if settingsWindowController == nil {
            settingsWindowController = SettingsWindowController(
                state: buildQuickControlState(),
                callbacks: buildSettingsWindowCallbacks()
            )
        } else {
            settingsWindowController?.refresh(state: buildQuickControlState())
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindowController?.showWindow(nil)
        settingsWindowController?.window?.orderFrontRegardless()
    }

    @objc func openFullDiskAccessSettings() {
        sessionCoordinator.openFullDiskAccessSettings()
    }

    @objc func sendTestToast() {
        sessionCoordinator.sendTestToast()
    }

    @objc func replayLatest() {
        sessionCoordinator.replayLatest()
    }

    @objc func replayRecentNotificationMenu(_ sender: NSMenuItem) {
        guard let uuidStr = sender.representedObject as? String,
              let id = UUID(uuidString: uuidStr) else { return }
        sessionCoordinator.replayNotification(id: id)
    }

    @objc func replayAllDisappearedMenu() {
        sessionCoordinator.replayAllDisappeared()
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

    @objc func toggleLaunchAtLogin() {
        switch sessionCoordinator.toggleLaunchAtLogin() {
        case .updated, .requiresApproval:
            break
        case .blockedByLocation:
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "응용 프로그램(/Applications) 폴더 이동 필요"
            alert.informativeText = "DMG 이미지나 임시(AppTranslocation) 경로에서는 '로그인 시 자동 시작'을 등록할 수 없습니다.\nDoorayBoard.app을 응용 프로그램(/Applications) 폴더로 옮긴 뒤 실행해 설정해 주세요."
            alert.alertStyle = .informational
            alert.addButton(withTitle: "확인")
            alert.window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 2)
            alert.runModal()
        case .legacyLaunchAgentActive(let plistPath):
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "기존 LaunchAgent가 활성화되어 있습니다"
            alert.informativeText = "현재 LaunchAgent(\(plistPath))로 자동 시작이 관리되고 있습니다.\n'로그인 시 자동 시작(SMAppService)'으로 전환하려면 아래 명령으로 LaunchAgent를 해제한 뒤 다시 선택해 주세요:\n\nlaunchctl bootout gui/$(id -u)/\(AppConstants.bundleID)\nrm \"\(plistPath)\""
            alert.alertStyle = .informational
            alert.addButton(withTitle: "확인")
            alert.window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 2)
            alert.runModal()
        case .failed(let message):
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "로그인 시 자동 시작 설정 실패"
            alert.informativeText = "시스템 설정에서 로그인 항목 권한을 확인해 주세요.\n(\(message))"
            alert.alertStyle = .warning
            alert.addButton(withTitle: "시스템 설정 열기")
            alert.addButton(withTitle: "닫기")
            alert.window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 2)
            if alert.runModal() == .alertFirstButtonReturn {
                loginItemManager.openSystemSettingsLoginItems()
            }
        }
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

    @objc func checkForUpdatesManually() {
        sessionCoordinator.checkForUpdates(userInitiated: true) { [weak self] status in
            guard let self else { return }
            switch status {
            case .updateAvailable(let release):
                self.presentUpdateChoiceAlert(for: release)
            case .upToDate(let version):
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.messageText = "최신 버전입니다"
                alert.informativeText = "현재 DoorayBoard v\(version) 최신 버전을 사용 중입니다."
                alert.alertStyle = .informational
                alert.addButton(withTitle: "확인")
                alert.window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 2)
                alert.runModal()
            case .failed(let message):
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.messageText = "업데이트 확인 실패"
                alert.informativeText = message
                alert.alertStyle = .warning
                alert.addButton(withTitle: "GitHub 릴리즈 열기")
                alert.addButton(withTitle: "닫기")
                alert.window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 2)
                if alert.runModal() == .alertFirstButtonReturn,
                   let fallbackURL = URL(string: "https://github.com/DdangJin/dooray-board/releases/latest") {
                    _ = self.workspace.openURL(fallbackURL)
                }
            case .idle, .checking, .installing:
                break
            }
        }
    }

    @objc func presentAvailableUpdatePrompt() {
        if case .updateAvailable(let release) = sessionCoordinator.updateStatus {
            presentUpdateChoiceAlert(for: release)
        }
    }

    private func presentUpdateChoiceAlert(for release: AppReleaseInfo) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "새 버전 DoorayBoard v\(release.version) 사용 가능"
        let current = updater.currentVersion
        let inAppSupported = updater.canInstallInPlace && release.dmgDownloadURL != nil && release.sha256SumsURL != nil
        if inAppSupported {
            alert.informativeText = "현재 버전: v\(current) → 새 버전: v\(release.version)\n\n• 기본(권장): GitHub 릴리즈 페이지를 열어 직접 .dmg로 업데이트합니다.\n• 앱 내 업데이트: SHA-256 검증 후 /Applications/DoorayBoard.app을 바로 교체·재실행합니다. (무료 배포본은 교체 후 전체 디스크 접근 권한 재허용이 필요할 수 있음)"
        } else {
            alert.informativeText = "현재 버전: v\(current) → 새 버전: v\(release.version)\n\nGitHub 릴리즈 페이지에서 최신 .dmg를 내려받아 응용 프로그램 폴더로 덮어써 주세요."
        }
        alert.alertStyle = .informational
        alert.addButton(withTitle: "릴리즈 페이지 열기 (권장)")
        if inAppSupported {
            alert.addButton(withTitle: "앱에서 바로 업데이트")
        }
        alert.addButton(withTitle: "나중에")
        alert.window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 2)

        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            _ = sessionCoordinator.openReleasePage(for: release)
            return
        }
        guard inAppSupported, response == .alertSecondButtonReturn else { return }

        sessionCoordinator.installUpdateInApp(release) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let installed):
                NSApp.activate(ignoringOtherApps: true)
                let done = NSAlert()
                done.messageText = "DoorayBoard v\(installed.installedVersion) 설치 완료"
                done.informativeText = installed.mayNeedTCCRegrant
                    ? "확인을 누르면 새 버전으로 재시작합니다.\n(무료 배포본 특성상 재시작 후 ⚠️ 권한 필요가 보이면 전체 디스크 접근 권한에서 '-' 제거 후 '+'로 다시 추가해 주세요.)"
                    : "확인을 누르면 새 버전으로 바로 재시작합니다."
                done.alertStyle = .informational
                done.addButton(withTitle: "지금 재시작")
                done.window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 2)
                done.runModal()
                self.relaunchAfterInAppUpdate(bundlePath: installed.bundlePath)
            case .failure(let err):
                NSApp.activate(ignoringOtherApps: true)
                let fail = NSAlert()
                fail.messageText = "앱 내 업데이트 실패"
                fail.informativeText = "\(err.userMessage)\n\n대신 GitHub 릴리즈 페이지에서 .dmg를 직접 내려받아 설치할 수 있습니다."
                fail.alertStyle = .warning
                fail.addButton(withTitle: "릴리즈 페이지 열기")
                fail.addButton(withTitle: "닫기")
                fail.window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 2)
                if fail.runModal() == .alertFirstButtonReturn {
                    _ = self.sessionCoordinator.openReleasePage(for: release)
                }
            }
        }
    }

    private func relaunchAfterInAppUpdate(bundlePath: String) {
        if loginItemManager.legacyLaunchAgentPath == nil {
            let pid = ProcessInfo.processInfo.processIdentifier
            let helper = Process()
            helper.executableURL = URL(fileURLWithPath: "/bin/sh")
            helper.arguments = [
                "-c",
                "PID=\"$1\"; APP=\"$2\"; i=0; while kill -0 \"$PID\" 2>/dev/null && [ $i -lt 50 ]; do sleep 0.2; i=$((i + 1)); done; open \"$APP\"",
                "_",
                "\(pid)",
                bundlePath,
            ]
            try? helper.run()
        }
        NSApp.terminate(nil)
    }

    @objc func quitApp() {
        NSApp.terminate(nil)
    }
}
