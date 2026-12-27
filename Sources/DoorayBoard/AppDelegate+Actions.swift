import AppKit
import DoorayBoardAdapters
import DoorayBoardCore
import DoorayBoardUI
import Foundation

// MARK: - Menu Actions & Modal Prompts

extension AppDelegate {
    @objc func openSettingsWindow() {
        overlayCoordinator.endBannerNavigation()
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

    @objc func exploreBannerWithVoiceOver() {
        BannerVoiceOverNavigation.explore(overlayCoordinator)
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

    @objc func dismissVisibleIncludingPins() {
        sessionCoordinator.dismissVisible(includePinned: true)
    }

    @objc func hideBannerStack() {
        sessionCoordinator.setBannerStackHidden(true)
    }

    @objc func revealBannerStack() {
        sessionCoordinator.setBannerStackHidden(false)
    }

    @objc func hideBoard() {
        sessionCoordinator.setBoardHidden(true)
    }

    @objc func showBoard() {
        sessionCoordinator.setBoardHidden(false)
    }

    @objc func switchDisplayMode() {
        sessionCoordinator.switchDisplayMode()
    }

    @objc func setPrivacyModeFromMenu(_ sender: NSMenuItem) {
        guard let enabled = sender.representedObject as? Bool else { return }
        sessionCoordinator.setPrivacyMode(enabled)
    }

    @objc func pauseNotifications() {
        sessionCoordinator.pause(minutes: -1)
    }

    @objc func resumeNotifications() {
        sessionCoordinator.resumePause()
    }

    func toggleLaunchAtLogin() {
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
        case .legacyLaunchAgentConfigured(let plistPath):
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "기존 LaunchAgent 자동 시작 설정이 있습니다"
            alert.informativeText = Self.legacyLaunchAgentMigrationInstructions(plistPath: plistPath)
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

    static func legacyLaunchAgentMigrationInstructions(plistPath: String) -> String {
        let domain = "gui/$(id -u)"
        let service = "\(domain)/\(AppConstants.bundleID)"
        return """
            설정 파일을 찾았지만 LaunchAgent의 등록·실행 상태는 확인하지 않았습니다. 터미널에서 sudo 없이 먼저 등록 상태를 조회하세요.

            launchctl print \(service)

            등록된 작업의 path가 아래 설정 파일을 가리키는지 확인하세요.
            설정 파일: \(plistPath)

            등록된 작업의 program(없으면 arguments의 첫 항목)과 설정 파일의 Program(없으면 ProgramArguments의 첫 항목)이 같은 설치본의 DoorayBoard.app/Contents/MacOS/DoorayBoard를 가리키는지도 확인하세요. Label이나 설정 파일만 보고 판단하지 마세요.

            경로가 다르거나 확인할 수 없으면 등록을 해제하지 마세요. 작업이 없다는 결과가 나왔을 때는 launchctl print \(domain)도 성공해야 미등록으로 판단할 수 있습니다.

            등록된 작업의 두 경로가 모두 일치함을 확인한 경우에만 다음 명령을 실행하세요.

            launchctl bootout \(service)

            등록 해제 명령을 실행했다면 위 조회 명령으로 다시 미등록 상태를 확인하세요. 미등록을 확인한 경우에만 Finder에서 설정 파일을 LaunchAgents 폴더 밖으로 옮긴 뒤 앱에서 ‘로그인 시 자동 시작’을 다시 선택하세요.
            """
    }

    func promptCustomDisplayName() {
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

    func checkForUpdatesManually() {
        guard !isPresentingManualUpdateResult else { return }
        isPresentingManualUpdateResult = true
        sessionCoordinator.checkForUpdates(userInitiated: true) { [weak self] status in
            guard let self else { return }
            defer { self.isPresentingManualUpdateResult = false }
            switch status {
            case .updateAvailable(let release):
                self.presentUpdateChoiceAlert(for: release)
            case .restartRequired(let installed):
                self.presentUpdateRestartAlert(for: installed)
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

    func presentAvailableUpdatePrompt() {
        if case .updateAvailable(let release) = sessionCoordinator.updateStatus {
            presentUpdateChoiceAlert(for: release)
        }
    }

    private func presentUpdateChoiceAlert(for release: AppReleaseInfo) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "새 버전 DoorayBoard v\(release.version) 사용 가능"
        let (inAppSupported, text) = Self.updateChoiceContent(
            for: release, currentVersion: updater.currentVersion, refusal: updater.inPlaceInstallRefusal
        )
        alert.informativeText = text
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
                self.presentUpdateRestartAlert(for: installed)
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

    static func updateChoiceContent(
        for release: AppReleaseInfo,
        currentVersion: String,
        refusal: AppUpdateError?,
        bundlePath: String = Bundle.main.bundlePath
    ) -> (allowsInPlaceInstall: Bool, informativeText: String) {
        let heading = "현재 버전: v\(currentVersion) → 새 버전: v\(release.version)\n\n"
        if refusal == nil, release.dmgDownloadURL != nil, release.sha256SumsURL != nil {
            return (true, heading + "• 기본(권장): GitHub 릴리즈 페이지를 열어 직접 .dmg로 업데이트합니다.\n• 앱 내 업데이트: SHA-256 검증 후 현재 실행 중인 앱(\(bundlePath))을 교체·재실행합니다. (무료 배포본은 교체 후 전체 디스크 접근 권한 재허용이 필요할 수 있음)")
        }
        let reason = refusal.map { "\($0.userMessage)\n\n" } ?? ""
        return (false, heading + reason + "GitHub 릴리즈 페이지에서 이 Mac과 호환되는 .dmg를 찾아 설치하세요. 호환되는 파일이 없으면 현재 버전을 계속 사용하세요.")
    }

    func presentUpdateRestartAlert(for installed: AppUpdateInstallResult) {
        guard !isPresentingUpdateRestart else { return }
        isPresentingUpdateRestart = true
        NSApp.activate(ignoringOtherApps: true)
        let done = NSAlert()
        done.messageText = "DoorayBoard v\(installed.installedVersion) 설치 완료"
        if installed.requiresRelaunch {
            done.informativeText = installed.mayNeedTCCRegrant
                ? "새 버전을 사용하려면 앱을 재시작하세요.\n재시작 후 권한이 필요하면 전체 디스크 접근 권한에서 앱을 제거한 뒤 다시 추가해 주세요."
                : "새 버전을 사용하려면 앱을 재시작하세요."
            done.addButton(withTitle: "지금 재시작")
            done.addButton(withTitle: "나중에")
        } else {
            done.addButton(withTitle: "확인")
        }
        if let retainedPath = installed.retainedWorkspacePath {
            let separator = done.informativeText.isEmpty ? "" : "\n\n"
            done.informativeText += "\(separator)이전 앱 파일 일부를 삭제하지 못했습니다. 새 버전이 정상적으로 열리면 다음 폴더를 삭제해도 됩니다.\n\(retainedPath)"
        }
        let level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 2)
        done.window.level = level
        guard done.runModal() == .alertFirstButtonReturn, installed.requiresRelaunch else {
            isPresentingUpdateRestart = false
            return
        }
        Task {
            defer { isPresentingUpdateRestart = false }
            do {
                try await relaunchAfterInAppUpdate(installed)
            } catch {
                let failed = NSAlert()
                failed.messageText = "자동 재시작 실패"
                switch error as? UpdateRestartError {
                case .supersededByInstall:
                    failed.informativeText = "다른 버전의 설치가 시작되어 이전 재시작 요청을 취소했습니다. 설치 상태를 확인한 뒤 다시 시도해 주세요."
                case .changedTarget:
                    failed.informativeText = "설치 위치에서 업데이트한 DoorayBoard를 확인할 수 없습니다. 설치 상태를 확인한 뒤 다시 시도해 주세요.\n\n\(installed.bundlePath)"
                case .unsupportedLaunchAgentProgram:
                    failed.informativeText = "기존 LaunchAgent가 업데이트한 실행 파일을 직접 가리키지 않아 앱을 종료하지 않았습니다. 등록 상태를 확인한 뒤 다시 시도해 주세요."
                case nil:
                    failed.informativeText = "새 버전은 설치되었습니다. DoorayBoard를 종료한 뒤 다음 위치의 앱을 다시 열어 주세요.\n\n\(installed.bundlePath)"
                }
                failed.alertStyle = .warning
                failed.addButton(withTitle: "확인")
                failed.window.level = level
                failed.runModal()
            }
        }
    }

    private enum UpdateRestartError: Error {
        case supersededByInstall
        case changedTarget
        case unsupportedLaunchAgentProgram
    }

    private enum UpdateRestartJob {
        case noOwningKeepAlive
        case owningKeepAlive(program: String?)
    }

    private static func matchesInstalledUpdate(_ installed: AppUpdateInstallResult) -> Bool {
        let bundle = URL(fileURLWithPath: installed.bundlePath)
        let contents = bundle.appendingPathComponent("Contents")
        let metadata = contents.appendingPathComponent("Info.plist")
        let macOS = contents.appendingPathComponent("MacOS")
        let executable = macOS.appendingPathComponent("DoorayBoard")
        var entry = stat()
        func hasType(_ url: URL, _ type: mode_t) -> Bool {
            lstat(url.path, &entry) == 0 && entry.st_mode & S_IFMT == type
        }
        guard hasType(bundle, S_IFDIR), hasType(contents, S_IFDIR), hasType(metadata, S_IFREG),
              hasType(macOS, S_IFDIR),
              let data = try? Data(contentsOf: metadata),
              let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              plist["CFBundleIdentifier"] as? String == AppConstants.bundleID,
              plist["CFBundleShortVersionString"] as? String == installed.installedVersion,
              plist["CFBundleVersion"] as? String == installed.installedVersion,
              plist["CFBundleExecutable"] as? String == "DoorayBoard",
              UpdateExecutableEvidence.token(at: executable) == installed.executableEvidence,
              hasType(bundle, S_IFDIR) else { return false }
        return "\(entry.st_dev):\(entry.st_ino):\(entry.st_birthtimespec.tv_sec)" == installed.bundleFileIdentity
    }

    func relaunchAfterInAppUpdate(
        _ installed: AppUpdateInstallResult,
        runLookup: @escaping @Sendable (Process) throws -> Void = { try $0.run() },
        runHelper: (Process) throws -> Void = { try $0.run() },
        terminate: () -> Void = { NSApp.terminate(nil) }
    ) async throws {
        if case .installing = sessionCoordinator.updateStatus { throw UpdateRestartError.supersededByInstall }
        let installGeneration = sessionCoordinator.updateInstallGeneration
        let pid = ProcessInfo.processInfo.processIdentifier
        let job = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: Self.lookupUpdateRestartJob(pid: pid, run: runLookup))
            }
        }
        // A newer install invalidates this request even if it already failed.
        guard installGeneration == sessionCoordinator.updateInstallGeneration else {
            throw UpdateRestartError.supersededByInstall
        }
        guard Self.matchesInstalledUpdate(installed) else { throw UpdateRestartError.changedTarget }
        switch job {
        case .owningKeepAlive(let program):
            // Terminating could start the loaded program even if we also start a helper.
            let executablePath = "\(installed.bundlePath)/Contents/MacOS/DoorayBoard"
            guard program?.utf8.elementsEqual(executablePath.utf8) == true else {
                throw UpdateRestartError.unsupportedLaunchAgentProgram
            }
        case .noOwningKeepAlive:
            let helper = Process()
            helper.executableURL = URL(fileURLWithPath: "/bin/bash")
            helper.arguments = [
                "-c",
                """
                set -o pipefail

                wait_for_exit() {
                    i=0
                    while kill -0 "$1" 2>/dev/null; do
                        [ "$i" -lt 50 ] || return 1
                        /bin/sleep 0.2
                        i=$((i + 1))
                    done
                }
                plist_string_matches() {
                    # Compare raw bytes; command substitution strips trailing newlines.
                    /usr/bin/plutil -extract "$2" raw -expect string -n -o - "$1" 2>/dev/null |
                        /usr/bin/cmp -s - <(printf '%s' "$3")
                }
                matches_executable() {
                    local executable=$1 evidence=$2 digest
                    local identity=${evidence%:*}
                    [ -f "$executable" ] && [ ! -L "$executable" ] && [ -x "$executable" ] &&
                    [ "$(/usr/bin/stat -f '%d:%i:%B' "$executable" 2>/dev/null)" = "$identity" ] &&
                        digest=$(/usr/bin/shasum -a 256 < "$executable") &&
                        [ "${digest%% *}" = "${evidence##*:}" ] &&
                        [ "$(/usr/bin/stat -f '%d:%i:%B' "$executable" 2>/dev/null)" = "$identity" ] &&
                        [ -f "$executable" ] && [ ! -L "$executable" ] && [ -x "$executable" ]
                }
                matches_install() {
                    local app=$1 identity=$2 version=$3 bundle_id=$4 evidence=$5
                    local contents=$app/Contents plist=$app/Contents/Info.plist
                    local macos=$app/Contents/MacOS executable=$app/Contents/MacOS/DoorayBoard
                    [ -d "$app" ] && [ ! -L "$app" ] &&
                        [ -d "$contents" ] && [ ! -L "$contents" ] &&
                        [ -d "$macos" ] && [ ! -L "$macos" ] &&
                        [ -f "$plist" ] && [ ! -L "$plist" ] &&
                        plist_string_matches "$plist" CFBundleIdentifier "$bundle_id" &&
                        plist_string_matches "$plist" CFBundleShortVersionString "$version" &&
                        plist_string_matches "$plist" CFBundleVersion "$version" &&
                        plist_string_matches "$plist" CFBundleExecutable DoorayBoard &&
                        matches_executable "$executable" "$evidence" &&
                        [ "$(/usr/bin/stat -f '%d:%i:%B' "$app" 2>/dev/null)" = "$identity" ]
                }

                parent_exited=false
                wait_for_exit "$1" && parent_exited=true
                guidance="기존 앱을 종료한 뒤 다음 위치의 DoorayBoard를 직접 열어 주세요."
                if ! matches_install "$2" "$3" "$4" "$5" "$6"; then
                    guidance="설치 위치에서 업데이트한 DoorayBoard를 확인할 수 없습니다. 설치 상태를 확인한 뒤 다시 시도해 주세요."
                elif [ "$parent_exited" = true ]; then
                    /usr/bin/open "$2" && exit 0
                fi
                printf '자동 재시작 실패. %s: %s\\n' "$guidance" "$2" >&2
                /usr/bin/osascript -e 'on run argv' \
                    -e 'display alert "DoorayBoard 자동 재시작 실패" message (item 1 of argv & return & item 2 of argv) as warning giving up after 60' \
                    -e 'end run' "$guidance" "$2" >/dev/null
                exit 1
                """,
                "_",
                "\(pid)",
                installed.bundlePath,
                installed.bundleFileIdentity,
                installed.installedVersion,
                AppConstants.bundleID,
                installed.executableEvidence,
            ]
            try runHelper(helper)
        }
        terminate()
    }

    nonisolated private static func lookupUpdateRestartJob(pid: Int32, run: (Process) throws -> Void) -> UpdateRestartJob {
        // A matching PID establishes ownership, not restart policy or the next executable.
        let lookup = Process()
        let output = Pipe()
        lookup.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        lookup.arguments = ["print", "gui/\(getuid())/\(AppConstants.bundleID)"]
        lookup.standardOutput = output
        lookup.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        lookup.terminationHandler = { _ in exited.signal() }
        let reader = output.fileHandleForReading
        defer {
            try? reader.close()
            // Never signal the owning job; only stop the diagnostic child we started.
            if lookup.isRunning { lookup.terminate() }
        }

        let deadline = DispatchTime.now() + .seconds(1)
        do { try run(lookup) } catch { return .noOwningKeepAlive }
        guard let jobs = readLaunchAgentOutput(reader.fileDescriptor, deadline: deadline),
              exited.wait(timeout: deadline) == .success, lookup.terminationStatus == 0 else {
            return .noOwningKeepAlive
        }
        var ownsProcess = false
        var keepsAlive = false
        var program: Substring?
        var firstArgument: Substring?
        var expectsFirstArgument = false
        for row in String(decoding: jobs, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false) {
            if expectsFirstArgument {
                if row.hasPrefix("\t\t") { firstArgument = row.dropFirst(2) }
                expectsFirstArgument = false
            }
            // Read only job-level fields, not settings or arguments that look like fields.
            guard row.hasPrefix("\t"), !row.hasPrefix("\t\t"), let separator = row.range(of: " = ") else { continue }
            let value = row[separator.upperBound...]
            switch row[..<separator.lowerBound] {
            case "\tpid":
                ownsProcess = Int32(value) == pid
            case "\tproperties":
                keepsAlive = value.split(separator: "|").contains { $0.trimmingCharacters(in: .whitespaces) == "keepalive" }
            case "\tprogram":
                program = value
            case "\targuments":
                expectsFirstArgument = value == "{"
            default:
                break
            }
        }
        guard ownsProcess && keepsAlive else { return .noOwningKeepAlive }
        return .owningKeepAlive(program: (program ?? firstArgument).map(String.init))
    }

    nonisolated private static func readLaunchAgentOutput(_ fd: Int32, deadline: DispatchTime) -> Data? {
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        // The pipe has one reader. POLLIN or POLLHUP makes the next read nonblocking,
        // including when a writer holds the pipe open without emitting any bytes.
        let deadlineNanos = deadline.uptimeNanoseconds
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadlineNanos else { return nil }
            let milliseconds = Int32((deadlineNanos - now + 999_999) / 1_000_000)
            let ready = poll(&descriptor, 1, milliseconds)
            if ready == -1, errno == EINTR { continue }
            guard ready > 0, descriptor.revents & Int16(POLLIN | POLLHUP) != 0 else { return nil }

            let count = Darwin.read(fd, &buffer, buffer.count)
            if count == -1, errno == EINTR { continue }
            if count == 0 { return output }
            guard count > 0, output.count + count <= 64 * 1024 else { return nil }
            output.append(contentsOf: buffer.prefix(count))
        }
    }

    @objc func quitApp() {
        NSApp.terminate(nil)
    }
}
