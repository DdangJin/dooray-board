import AppKit
import DoorayBoardCore
import Foundation

@MainActor
public struct SettingsWindowCallbacks {
    public var onSelectFilterMode: (FilterMode) -> Void = { _ in }
    public var onToggleChannelMention: () -> Void = {}
    public var onUpdateMentionKeywords: ([String]) -> Void = { _ in }
    public var onUpdateMutedKeywords: ([String]) -> Void = { _ in }
    public var onTogglePlaySound: () -> Void = {}
    public var onSelectAlertSound: (String) -> Void = { _ in }
    public var onToggleOnDeviceSummary: () -> Void = {}
    public var onSelectAutoExpire: (AutoExpireOption) -> Void = { _ in }
    public var onToggleKeepP1AutoExpire: () -> Void = {}
    public var onSelectQuietHours: (QuietHoursOption) -> Void = { _ in }
    public var onUpdateCustomQuietHours: (Int, Int, Bool) -> Void = { _, _, _ in }
    public var onToggleFocusSync: () -> Void = {}

    public var onSelectDisplayMode: (DisplayMode) -> Void = { _ in }
    public var onSelectDisplay: (String, UInt32?, String?) -> Void = { _, _, _ in }
    public var onPromptCustomDisplay: () -> Void = {}
    public var onSelectBoardPlacement: (BoardPlacement) -> Void = { _ in }
    public var onToggleBoardWindowAlwaysOnTop: () -> Void = {}
    public var onResetBoardWindowFrame: () -> Void = {}
    public var onSelectFontScalePercent: (Int) -> Void = { _ in }
    public var onSelectBackdropOpacity: (BackdropOpacityOption) -> Void = { _ in }
    public var onToggleDimStandby: () -> Void = {}
    public var onSelectDuration: (Double) -> Void = { _ in }
    public var onSelectBannerPosition: (BannerPosition) -> Void = { _ in }
    public var onToggleHideFromScreenSharing: () -> Void = {}
    public var onTogglePrivacyMode: (() -> Void)? = nil

    public var onMuteRoom: (String) -> Void = { _ in }
    public var onUnmuteRoom: (String) -> Void = { _ in }
    public var onUnmuteTemporaryRoom: (String) -> Void = { _ in }
    var onUnmuteConversation: (String, Bool) -> Void = { _, _ in }
    public var onUnmuteAllRooms: () -> Void = {}
    public var onAddVIPRoom: (String) -> Void = { _ in }
    var onSetRecentTitleRule: (BoardEngine.RoomMuteSource, _ vip: Bool) -> Void = { _, _ in }
    public var onToggleVIPRoom: (String) -> Void = { _ in }

    public var onToggleGlobalHotKeys: () -> Void = {}
    public var onToggleDeepLinkOnCardClick: () -> Void = {}
    public var onToggleLaunchAtLogin: () -> Void = {}
    public var onCheckForUpdates: () -> Void = {}
    var onRestartUpdatedApp: () -> Void = {}
    public var onSendTestToast: () -> Void = {}
    public var onOpenFullDiskAccess: () -> Void = {}
    public var onOpenLogFile: () -> Void = {}

    public init() {}
}

@MainActor
public final class SettingsWindowController: NSWindowController, NSSearchFieldDelegate, NSToolbarDelegate {
    private enum Page: String, CaseIterable {
        case notifications, display, rooms, system

        var identifier: NSToolbarItem.Identifier { NSToolbarItem.Identifier(rawValue) }

        var presentation: (title: String, subtitle: String, symbol: String) {
            switch self {
            case .notifications:
                ("알림 · 필터", "표시할 메시지를 고르고 알림 소리와 방해 금지 시간을 정합니다.", "bell.badge")
            case .display:
                ("화면 · 보드", "보드와 배너의 위치, 글자 크기, 화면 공유 보호를 정합니다.", "macwindow")
            case .rooms:
                ("숨긴 대화방", "숨긴 대화방과 VIP 대화방을 이름으로 찾아 관리합니다.", "bell.slash.fill")
            case .system:
                ("동작 · 시스템", "단축키, 자동 시작, 권한과 업데이트를 관리합니다.", "gearshape")
            }
        }
    }

    private enum NotificationSection: Int, CaseIterable {
        case filter, sound, quietHours

        var presentation: (link: String, heading: String) {
            switch self {
            case .filter: ("필터 및 키워드", "필터 및 키워드")
            case .sound: ("소리 및 요약", "중요 알림 소리 및 AI 요약")
            case .quietHours: ("방해 금지", "자동 정리 및 방해 금지")
            }
        }
    }

    private final class SettingsWindow: NSWindow {
        var onSelectPage: ((Page) -> Void)?

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
            if modifiers == .command,
               let key = event.charactersIgnoringModifiers,
               let number = Int(key),
               (1...Page.allCases.count).contains(number),
               let onSelectPage {
                onSelectPage(Page.allCases[number - 1])
                return true
            }
            return super.performKeyEquivalent(with: event)
        }
    }

    private static let contentSize = NSSize(width: 640, height: 560)
    private static let tabIdentifiers = Page.allCases.map(\.identifier)

    private struct RoomsRenderKey: Equatable {
        struct TitleRow: Equatable {
            let key: String
            let label: String
        }
        struct Rule: Equatable {
            let title: String
            let target: RoomMuteTarget
        }
        struct TempMute: Equatable {
            let rule: Rule
            let remaining: String
        }
        struct RecentRoom: Equatable {
            let room: TitleRow
            let source: BoardEngine.RoomMuteSource?
            let canMarkVIP: Bool
        }

        let hiddenCount: Int
        let vipCount: Int
        let tempMuteCount: Int
        let hidden: [Rule]
        let vip: [TitleRow]
        let tempMutes: [TempMute]
        let recent: [RecentRoom]
        let isSearching: Bool
    }

    private var state: QuickControlState
    private let callbacks: SettingsWindowCallbacks
    private let confirmUnmuteAll: @MainActor () -> Bool

    private let tabView = NSTabView()
    private let pageTitle = NSTextField(labelWithString: "")
    private let pageSubtitle = NSTextField(wrappingLabelWithString: "")
    private let notificationLinks = NSStackView()
    private var notificationDestinations: [NotificationSection: (heading: NSTextField, control: NSControl)] = [:]
    private let durationValues: [Double] = [4.0, 6.0, 10.0, 0.0]

    // Tab 0 controls ("알림 · 필터")
    private let filterModePopup = NSPopUpButton()
    private let channelMentionCheckbox = NSButton(checkboxWithTitle: "@channel / @all 전체 멘션 포함", target: nil, action: nil)
    private let mentionKeywordsField = NSTextField()
    private let mentionKeywordsSaveButton = NSButton(title: "저장", target: nil, action: nil)
    private let mentionKeywordsSavedLabel = NSTextField(labelWithString: "저장됨 ✓")
    private let keywordAutoSaveWorkItem = WorkItemBox()
    private let keywordSavedFadeWorkItem = WorkItemBox()
    private var lastCommittedMentionKeywords: [String] = []
    private let mutedKeywordsField = NSTextField()
    private let mutedKeywordsSaveButton = NSButton(title: "저장", target: nil, action: nil)
    private let mutedKeywordsSavedLabel = NSTextField(labelWithString: "저장됨 ✓")
    private let mutedKeywordAutoSaveWorkItem = WorkItemBox()
    private let mutedKeywordSavedFadeWorkItem = WorkItemBox()
    private var lastCommittedMutedKeywords: [String] = []
    private let aiSummaryCheckbox = NSButton(checkboxWithTitle: "AI 요약 (Apple Intelligence)", target: nil, action: nil)
    private let aiSummaryStatusLabel = NSTextField(labelWithString: "")
    private let soundCheckbox = NSButton(checkboxWithTitle: "중요 알림(P1) 수신 시 사운드 재생", target: nil, action: nil)
    private let alertSoundPopup = NSPopUpButton()
    private let alertSoundValues: [(title: String, value: String)] = [
        ("Glass (기본)", "Glass"),
        ("Pop", "Pop"),
        ("Ping", "Ping"),
        ("Basso", "Basso"),
        ("Hero", "Hero"),
        ("Submarine", "Submarine"),
        ("Tink", "Tink"),
        ("무음", "none"),
    ]
    private let autoExpirePopup = NSPopUpButton()
    private let keepP1AutoExpireCheckbox = NSButton(checkboxWithTitle: "자동 정리 시 중요 알림(P1)은 보드에 유지", target: nil, action: nil)
    private let quietHoursPopup = NSPopUpButton()
    private let customQuietStartHourPopup = NSPopUpButton()
    private let customQuietStartMinutePopup = NSPopUpButton()
    private let customQuietEndHourPopup = NSPopUpButton()
    private let customQuietEndMinutePopup = NSPopUpButton()
    private let customQuietWeekdaysCheckbox = NSButton(checkboxWithTitle: "평일(월~금)만 적용", target: nil, action: nil)
    private var customQuietRowView: NSView?
    private let focusSyncCheckbox = NSButton(checkboxWithTitle: "macOS 집중 모드 연동 (방해 금지 시 알림 일시 중지)", target: nil, action: nil)

    // Tab 1 controls ("화면 · 보드")
    private let displayModePopup = NSPopUpButton()
    private let targetDisplayPopup = NSPopUpButton()
    private let boardPlacementPopup = NSPopUpButton()
    private let boardAlwaysOnTopCheckbox = NSButton(checkboxWithTitle: "창 모드에서 항상 위에 표시", target: nil, action: nil)
    private let boardWindowResetButton = NSButton(title: DedicatedBoardPanel.resetWindowFrameTitle, target: nil, action: nil)
    private let fontScaleSlider = NSSlider(
        value: Double(FontScale.defaultPercent),
        minValue: Double(FontScale.minPercent),
        maxValue: Double(FontScale.maxPercent),
        target: nil,
        action: nil
    )
    private let fontScaleStepper = NSStepper()
    private let fontScaleValueLabel = NSTextField(labelWithString: FontScale.displayText(forPercent: FontScale.defaultPercent))
    private let fontScaleResetButton = NSButton(title: FontScale.displayText(forPercent: FontScale.defaultPercent), target: nil, action: nil)
    private let fontScaleCommitWorkItem = WorkItemBox()
    /// Unrelated refreshes must not overwrite a drag that has not yet been committed.
    private var pendingFontScalePercent: Int?
    var scheduleFontScaleCommit: (DispatchWorkItem) -> Void = { item in
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: item)
    }
    private let backdropOpacityPopup = NSPopUpButton()
    private let dimStandbyCheckbox = NSButton(checkboxWithTitle: "대기 화면 어둡게 (보드 전용 · 눈부심 방지)", target: nil, action: nil)
    private let durationPopup = NSPopUpButton()
    private let bannerPositionPopup = NSPopUpButton()
    private let hideFromScreenSharingCheckbox = NSButton(checkboxWithTitle: "화면 공유 보호 (내 화면에서도 알림 내용 가리기)", target: nil, action: nil)
    private let privacyModeCheckbox = NSButton(checkboxWithTitle: "프라이버시 모드 (메시지 내용 가리기)", target: nil, action: nil)

    public var privacyModeCheckboxForTesting: NSButton { privacyModeCheckbox }
    public var boardPlacementPopupForTesting: NSPopUpButton { boardPlacementPopup }
    public var boardAlwaysOnTopCheckboxForTesting: NSButton { boardAlwaysOnTopCheckbox }
    public var boardWindowResetButtonForTesting: NSButton { boardWindowResetButton }
    public var fontScaleResetButtonForTesting: NSButton { fontScaleResetButton }
    public var mentionKeywordsSaveButtonForTesting: NSButton { mentionKeywordsSaveButton }
    public var mutedKeywordsSaveButtonForTesting: NSButton { mutedKeywordsSaveButton }
    public var toolbarTabImagesForTesting: [String: NSImage] {
        guard let toolbar = window?.toolbar else { return [:] }
        var result: [String: NSImage] = [:]
        for id in Self.tabIdentifiers {
            if let img = toolbar.delegate?.toolbar?(toolbar, itemForItemIdentifier: id, willBeInsertedIntoToolbar: false)?.image {
                result[id.rawValue] = img
            }
        }
        return result
    }

    // Tab 2 controls ("숨긴 대화방")
    private let addRoomField = NSTextField()
    private let addRoomButton = NSButton(title: "추가", target: nil, action: nil)
    private let unmuteAllButton = NSButton(title: "모두 해제", target: nil, action: nil)
    private let roomsSearchField = NSSearchField()
    private let roomsScrollView = NSScrollView()
    private let roomsDocumentView = FlippedView()
    private let roomsStackView = NSStackView()
    private var unmuteRuleByButtonId: [ObjectIdentifier: RoomMuteTarget] = [:]
    private var unmuteTempRuleByButtonId: [ObjectIdentifier: RoomMuteTarget] = [:]
    private var recentTitleSourceByButtonId: [ObjectIdentifier: BoardEngine.RoomMuteSource] = [:]
    private var vipTitleByButtonId: [ObjectIdentifier: String] = [:]
    private let addVIPField = NSTextField()
    private let addVIPButton = NSButton(title: "VIP 추가", target: nil, action: nil)
    private var lastRoomsRenderKey: RoomsRenderKey?

    // Tab 3 controls ("동작 · 시스템")
    private let globalHotKeysCheckbox = NSButton(checkboxWithTitle: "글로벌 단축키 사용 (⌃⌥⌘B/P/C/Z/O)", target: nil, action: nil)
    private let deepLinkCheckbox = NSButton(checkboxWithTitle: "카드 클릭 시 대화방 딥링크 이동 (재로딩 발생)", target: nil, action: nil)
    private let launchAtLoginCheckbox = NSButton(checkboxWithTitle: "로그인 시 자동 시작", target: nil, action: nil)
    private let focusAccessLabel = NSTextField(labelWithString: "")
    private let focusAccessRow = NSStackView()
    private let openFdaButton = NSButton(title: "전체 디스크 접근 권한 열기", target: nil, action: nil)
    private let openLogButton = NSButton(title: "로그 파일 열기", target: nil, action: nil)
    private let updateCheckButton = NSButton(title: "업데이트 확인…", target: nil, action: nil)
    private let restartUpdateButton = NSButton(title: "", target: nil, action: nil)
    private let testToastButton = NSButton(title: "테스트 알림 보내기", target: nil, action: nil)
    private let footerStatusLabel = NSTextField(labelWithString: "")

    private enum DisplayPopupAction {
        case display(DisplayDescriptor)
        case customName(String)
        case customPrompt
    }

    public init(
        state: QuickControlState,
        callbacks: SettingsWindowCallbacks,
        confirmUnmuteAll: (@MainActor () -> Bool)? = nil
    ) {
        self.state = state
        self.callbacks = callbacks
        self.confirmUnmuteAll = confirmUnmuteAll ?? {
            if NSApp.activationPolicy() == .prohibited {
                return true
            }
            let alert = NSAlert()
            alert.messageText = "숨긴 대화방을 모두 해제할까요?"
            alert.informativeText = "영구 숨김과 일시 알림 끄기 목록이 모두 초기화됩니다."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "모두 해제")
            alert.addButton(withTitle: "취소")
            return alert.runModal() == .alertFirstButtonReturn
        }

        let window = SettingsWindow(
            contentRect: NSRect(origin: .zero, size: Self.contentSize),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "DoorayBoard 설정"
        window.isReleasedWhenClosed = false
        window.level = .normal
        window.toolbarStyle = .preference
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]

        super.init(window: window)
        window.onSelectPage = { [weak self] in self?.selectPage($0) }
        configureToolbar(for: window)
        window.center()
        if let visibleFrame = (window.screen ?? NSScreen.main)?.visibleFrame {
            let frame = Self.clampedTabFrame(currentFrame: window.frame, targetSize: window.frame.size, visibleFrame: visibleFrame)
            window.setFrame(frame, display: false)
        }
        buildUI(in: window)
        refresh(state: state)
    }

    deinit {
        keywordAutoSaveWorkItem.cancel()
        mutedKeywordAutoSaveWorkItem.cancel()
        keywordSavedFadeWorkItem.cancel()
        mutedKeywordSavedFadeWorkItem.cancel()
        fontScaleCommitWorkItem.cancel()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func refresh(state: QuickControlState) {
        if state.settings.masksNotificationContent && !self.state.settings.masksNotificationContent {
            roomsSearchField.abortEditing()
            roomsSearchField.stringValue = ""
        }
        if pendingFontScalePercent != nil && self.state.settings.fontScalePercent != state.settings.fontScalePercent {
            fontScaleCommitWorkItem.cancel()
            pendingFontScalePercent = nil
        }
        self.state = state
        let s = state.settings

        // Tab 0: 알림 · 필터
        if let filterIdx = FilterMode.allCases.firstIndex(of: s.filterMode) {
            filterModePopup.selectItem(at: filterIdx)
        }
        channelMentionCheckbox.state = s.includeChannelMention ? .on : .off
        lastCommittedMentionKeywords = s.mentionKeywords
        let keywordsJoined = s.mentionKeywords.joined(separator: ", ")
        if window?.firstResponder !== mentionKeywordsField.currentEditor() {
            mentionKeywordsField.stringValue = keywordsJoined
        }

        lastCommittedMutedKeywords = s.mutedKeywords
        let mutedJoined = s.mutedKeywords.joined(separator: ", ")
        if window?.firstResponder !== mutedKeywordsField.currentEditor() {
            mutedKeywordsField.stringValue = mutedJoined
        }

        aiSummaryCheckbox.state = s.enableOnDeviceSummary ? .on : .off
        aiSummaryCheckbox.isEnabled = state.summarizerAvailability.isAvailable
        if state.summarizerAvailability.isAvailable {
            aiSummaryStatusLabel.stringValue = "대화 3건 이상 또는 긴 메시지에 1줄 요약 제공"
            aiSummaryStatusLabel.textColor = .secondaryLabelColor
        } else {
            aiSummaryStatusLabel.stringValue = state.summarizerAvailability.userDescription
            aiSummaryStatusLabel.textColor = .systemOrange
        }

        soundCheckbox.state = s.playSoundOnHighPriority ? .on : .off
        let soundIdx = alertSoundValues.firstIndex(where: { $0.value.caseInsensitiveCompare(s.alertSoundName) == .orderedSame }) ?? 0
        alertSoundPopup.selectItem(at: soundIdx)
        alertSoundPopup.isEnabled = s.playSoundOnHighPriority

        if let expireIdx = AutoExpireOption.allCases.firstIndex(of: s.autoExpireOption) {
            autoExpirePopup.selectItem(at: expireIdx)
        }
        keepP1AutoExpireCheckbox.state = s.keepHighPriorityOnAutoExpire ? .on : .off
        keepP1AutoExpireCheckbox.isEnabled = s.autoExpireOption != .off

        if let quietIdx = QuietHoursOption.allCases.firstIndex(of: s.quietHoursOption) {
            quietHoursPopup.selectItem(at: quietIdx)
        }
        showCustomQuietTimes(startMinute: s.customQuietStartMinute, endMinute: s.customQuietEndMinute)
        customQuietWeekdaysCheckbox.state = s.customQuietWeekdaysOnly ? .on : .off
        customQuietRowView?.isHidden = (s.quietHoursOption != .custom)
        focusSyncCheckbox.state = s.syncWithMacOSFocus ? .on : .off

        // Tab 1: 화면 · 보드
        if let modeIdx = DisplayMode.allCases.firstIndex(of: s.displayMode) {
            displayModePopup.selectItem(at: modeIdx)
        }
        rebuildTargetDisplayPopup()
        if let placementIdx = BoardPlacement.allCases.firstIndex(of: s.boardPlacement) {
            boardPlacementPopup.selectItem(at: placementIdx)
        }
        boardPlacementPopup.isEnabled = true
        boardAlwaysOnTopCheckbox.state = s.boardWindowAlwaysOnTop ? .on : .off
        boardAlwaysOnTopCheckbox.isEnabled = s.boardPlacement == .window
        boardWindowResetButton.isEnabled = state.canResetBoardWindowFrame

        if pendingFontScalePercent == nil {
            showFontScale(s.fontScalePercent)
        }
        if let opacityIdx = BackdropOpacityOption.allCases.firstIndex(of: s.backdropOpacity) {
            backdropOpacityPopup.selectItem(at: opacityIdx)
        }
        backdropOpacityPopup.isEnabled = true
        dimStandbyCheckbox.state = s.dimStandbyMode ? .on : .off
        dimStandbyCheckbox.isEnabled = true

        let closestDurationIdx = durationValues.enumerated().min(by: {
            abs($0.element - s.toastDuration) < abs($1.element - s.toastDuration)
        })?.offset ?? 1
        durationPopup.selectItem(at: closestDurationIdx)
        durationPopup.isEnabled = true

        if let posIdx = BannerPosition.allCases.firstIndex(of: s.bannerPosition) {
            bannerPositionPopup.selectItem(at: posIdx)
        }
        bannerPositionPopup.isEnabled = true
        hideFromScreenSharingCheckbox.state = s.hideFromScreenSharing ? .on : .off
        privacyModeCheckbox.state = s.privacyModeEnabled ? .on : .off

        // Tab 2: 숨긴 대화방
        rebuildRoomsList()

        // Tab 3: 동작 · 시스템
        globalHotKeysCheckbox.state = s.enableGlobalHotKeys ? .on : .off
        deepLinkCheckbox.state = s.useDeepLinkOnCardClick ? .on : .off

        if let loginState = state.loginItemState {
            launchAtLoginCheckbox.title = loginState.title
            launchAtLoginCheckbox.allowsMixedState = loginState.isMixed
            if loginState.isMixed {
                launchAtLoginCheckbox.state = .mixed
            } else {
                launchAtLoginCheckbox.state = loginState.isChecked ? .on : .off
            }
            launchAtLoginCheckbox.isEnabled = loginState.isEnabled
            launchAtLoginCheckbox.toolTip = loginState.toolTip
        } else {
            launchAtLoginCheckbox.title = "로그인 시 자동 시작"
            launchAtLoginCheckbox.allowsMixedState = false
            launchAtLoginCheckbox.state = .off
            launchAtLoginCheckbox.isEnabled = false
        }

        switch state.updateStatus {
        case .checking:
            updateCheckButton.title = "업데이트 확인 중… (결과 보기)"
            updateCheckButton.isEnabled = true
        case .updateAvailable(let release):
            updateCheckButton.title = "업데이트 확인 (v\(release.version) 가능)"
            updateCheckButton.isEnabled = true
        case .installing(let version):
            updateCheckButton.title = "업데이트 설치 중 (v\(version))…"
            updateCheckButton.isEnabled = false
        case .idle, .upToDate, .restartRequired, .failed:
            updateCheckButton.title = "업데이트 확인…"
            updateCheckButton.isEnabled = true
        }

        if let installed = state.restartableInstalledUpdate {
            restartUpdateButton.title = "v\(installed.installedVersion) 재시작…"
            restartUpdateButton.isHidden = false
        } else {
            restartUpdateButton.isHidden = true
        }

        // Only the Focus state is kept behind Full Disk Access.
        focusAccessRow.isHidden = !s.syncWithMacOSFocus
        focusAccessLabel.stringValue = state.isFocusAccessDenied
            ? "집중 모드 상태를 읽으려면 전체 디스크 접근 권한이 필요합니다" : "집중 모드 상태를 읽고 있습니다"
        focusAccessLabel.textColor = state.isFocusAccessDenied ? .systemOrange : .secondaryLabelColor
        openFdaButton.isHidden = !state.isFocusAccessDenied

        let hasAnyMuted = s.hiddenRoomRuleCount > 0 || s.activeTemporaryMuteCount(at: state.now) > 0
        unmuteAllButton.isEnabled = hasAnyMuted

        let connectionText = state.connectionStatus.menuDescription
        footerStatusLabel.stringValue = "DoorayBoard v\(state.appVersion) · \(connectionText) · 대상: \(state.targetDisplayName)"
    }

    // MARK: - Testing Hooks

    public var tabViewForTesting: NSTabView { tabView }

    public var tabTitlesForTesting: [String] {
        tabView.tabViewItems.map { $0.label }
    }

    public var mentionKeywordsFieldValueForTesting: String {
        mentionKeywordsField.stringValue
    }

    public var isDurationValuesForTesting: [Double] {
        durationValues
    }

    public var isMentionSavedBadgeVisibleForTesting: Bool {
        !mentionKeywordsSavedLabel.isHidden
    }

    public var fontScaleSliderForTesting: NSSlider { fontScaleSlider }
    public var fontScaleStepperForTesting: NSStepper { fontScaleStepper }
    public var fontScaleValueTextForTesting: String { fontScaleValueLabel.stringValue }
    public var isFontScaleCommitPendingForTesting: Bool { pendingFontScalePercent != nil }

    public func dragFontScaleSliderForTesting(to value: Double) {
        fontScaleSlider.doubleValue = value
        handleFontScaleInput(value, isDragging: true)
    }

    public func endFontScaleSliderDragForTesting(at value: Double) {
        fontScaleSlider.doubleValue = value
        handleFontScaleInput(value, isDragging: false)
    }

    public func clickFontScaleStepperForTesting(to value: Double) {
        fontScaleStepper.doubleValue = value
        fontScaleStepperChanged(fontScaleStepper)
    }

    public var isBackdropOpacityEnabledForTesting: Bool {
        backdropOpacityPopup.isEnabled
    }

    public var isDurationPopupEnabledForTesting: Bool {
        durationPopup.isEnabled
    }

    public var isBannerPositionPopupEnabledForTesting: Bool {
        bannerPositionPopup.isEnabled
    }

    public var isAISummaryCheckboxEnabledForTesting: Bool {
        aiSummaryCheckbox.isEnabled
    }

    public var roomsSearchFieldForTesting: NSSearchField {
        roomsSearchField
    }

    public var hiddenRoomRowTitlesForTesting: [String] {
        roomsStackView.arrangedSubviews.compactMap { row -> String? in
            guard let stack = row as? NSStackView,
                  let btn = stack.arrangedSubviews.last as? NSButton,
                  btn.title == "해제",
                  let lbl = stack.arrangedSubviews.first as? NSTextField else {
                return nil
            }
            return lbl.stringValue
        }
    }

    public func setMentionKeywordsTextAndSaveForTesting(_ raw: String) {
        mentionKeywordsField.stringValue = raw
        saveMentionKeywords()
    }

    public func setMutedKeywordsTextAndSaveForTesting(_ raw: String) {
        mutedKeywordsField.stringValue = raw
        saveMutedKeywords()
    }

    public func selectAlertSoundForTesting(_ soundName: String) {
        if let idx = alertSoundValues.firstIndex(where: { $0.value.caseInsensitiveCompare(soundName) == .orderedSame }) {
            alertSoundPopup.selectItem(at: idx)
            alertSoundChanged(alertSoundPopup)
        } else {
            callbacks.onSelectAlertSound(soundName)
        }
    }

    public func setCustomQuietHoursForTesting(startMinute: Int, endMinute: Int, weekdaysOnly: Bool) {
        showCustomQuietTimes(startMinute: startMinute, endMinute: endMinute)
        customQuietWeekdaysCheckbox.state = weekdaysOnly ? .on : .off
        customQuietHoursChanged()
    }

    public func setRoomsSearchQueryForTesting(_ query: String) {
        roomsSearchField.stringValue = query
        lastRoomsRenderKey = nil
        rebuildRoomsList()
    }

    public func selectTabForTesting(index: Int) {
        guard Page.allCases.indices.contains(index) else { return }
        selectPage(Page.allCases[index])
    }

    public func addDirectMutedRoomForTesting(_ title: String) {
        addRoomField.stringValue = title
        addDirectMutedRoomClicked()
    }

    public func triggerUnmuteAllForTesting() {
        unmuteAllRoomsClicked()
    }

    // MARK: - Toolbar Setup

    private func configureToolbar(for window: NSWindow) {
        let toolbar = NSToolbar(identifier: "DoorayBoardSettingsToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        toolbar.selectedItemIdentifier = Page.notifications.identifier
    }

    public func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        Self.tabIdentifiers
    }

    public func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        Self.tabIdentifiers
    }

    public func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        Self.tabIdentifiers
    }

    public func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        guard let page = Page(rawValue: itemIdentifier.rawValue),
              let index = Self.tabIdentifiers.firstIndex(of: itemIdentifier) else { return nil }
        let presentation = page.presentation
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        item.target = self
        item.action = #selector(toolbarTabSelected(_:))
        item.label = presentation.title
        item.image = NSImage(systemSymbolName: presentation.symbol, accessibilityDescription: presentation.title)
        item.toolTip = "\(presentation.title) (⌘\(index + 1))"
        return item
    }

    @objc private func toolbarTabSelected(_ sender: NSToolbarItem) {
        guard let page = Page(rawValue: sender.itemIdentifier.rawValue) else { return }
        selectPage(page)
    }

    public static func clampedTabFrame(
        currentFrame: NSRect,
        targetSize: NSSize,
        visibleFrame: NSRect
    ) -> NSRect {
        let inset = visibleFrame.insetBy(dx: 8, dy: 8)
        let safe = (inset.width > 120 && inset.height > 120) ? inset : visibleFrame
        let clampedH = min(targetSize.height, safe.height)
        let clampedW = min(targetSize.width, safe.width)
        var originY = currentFrame.maxY - clampedH
        if originY < safe.minY {
            originY = safe.minY
        }
        if originY + clampedH > safe.maxY {
            originY = safe.maxY - clampedH
        }
        let maxX = max(safe.minX, safe.maxX - clampedW)
        let originX = min(maxX, max(safe.minX, currentFrame.origin.x))
        return NSRect(x: originX, y: originY, width: clampedW, height: clampedH)
    }

    private func selectPage(_ page: Page) {
        guard let window else { return }
        let previous = tabView.selectedTabViewItem
        if previous?.identifier as? String != page.rawValue {
            // Let active editors finish and save while their controls are still visible.
            if let responder = window.firstResponder as? NSView,
               let previousView = previous?.view,
               (responder.isDescendant(of: previousView) || (responder as? NSTextView)?.isFieldEditor == true),
               !window.makeFirstResponder(nil) {
                if let rawValue = previous?.identifier as? String {
                    window.toolbar?.selectedItemIdentifier = Page(rawValue: rawValue)?.identifier
                }
                return
            }
            tabView.selectTabViewItem(withIdentifier: page.rawValue)
        }
        window.toolbar?.selectedItemIdentifier = page.identifier
        let presentation = page.presentation
        window.title = "DoorayBoard 설정 — \(presentation.title)"
        pageTitle.stringValue = presentation.title
        pageSubtitle.stringValue = presentation.subtitle
        notificationLinks.isHidden = page != .notifications
        window.recalculateKeyViewLoop()
    }

    @objc private func jumpToNotificationSection(_ sender: NSButton) {
        guard let section = NotificationSection(rawValue: sender.tag),
              let destination = notificationDestinations[section],
              let scroll = destination.heading.enclosingScrollView,
              let doc = scroll.documentView,
              let window else { return }

        _ = window.makeFirstResponder(destination.control)
        window.contentView?.layoutSubtreeIfNeeded()
        let top = max(0, doc.convert(destination.heading.bounds, from: destination.heading).minY - 12)
        let height = min(scroll.contentView.bounds.height, doc.bounds.maxY - top)
        _ = doc.scrollToVisible(NSRect(x: 0, y: top, width: 1, height: height))
    }

    // MARK: - UI Construction

    private func buildUI(in window: NSWindow) {
        let root = NSView(frame: NSRect(origin: .zero, size: window.contentRect(forFrameRect: window.frame).size))
        window.contentView = root

        pageTitle.font = NSFont.systemFont(ofSize: 25, weight: .bold)
        pageSubtitle.font = NSFont.systemFont(ofSize: 13, weight: .regular)
        pageSubtitle.textColor = .secondaryLabelColor

        notificationLinks.orientation = .horizontal
        notificationLinks.alignment = .centerY
        notificationLinks.spacing = 8
        for section in NotificationSection.allCases {
            let button = NSButton(title: section.presentation.link, target: self, action: #selector(jumpToNotificationSection(_:)))
            button.tag = section.rawValue
            button.bezelStyle = .rounded
            button.toolTip = "\(section.presentation.heading) 설정으로 이동"
            button.setAccessibilityHelp(button.toolTip)
            notificationLinks.addArrangedSubview(button)
        }

        let heading = NSStackView(views: [pageTitle, pageSubtitle, notificationLinks])
        heading.orientation = .vertical
        heading.alignment = .leading
        heading.spacing = 6
        heading.setCustomSpacing(12, after: pageSubtitle)
        heading.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(heading)

        let divider = NSBox()
        divider.boxType = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(divider)

        tabView.translatesAutoresizingMaskIntoConstraints = false
        tabView.tabViewType = .noTabsNoBorder
        root.addSubview(tabView)

        NSLayoutConstraint.activate([
            heading.topAnchor.constraint(equalTo: root.topAnchor, constant: 22),
            heading.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 34),
            heading.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -34),
            pageSubtitle.widthAnchor.constraint(equalTo: heading.widthAnchor),
            divider.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 14),
            divider.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: heading.trailingAnchor),

            tabView.topAnchor.constraint(equalTo: divider.bottomAnchor),
            tabView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            tabView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            tabView.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14),
        ])

        for page in Page.allCases {
            let item = NSTabViewItem(identifier: page.rawValue)
            item.label = page.presentation.title
            switch page {
            case .notifications: item.view = buildNotificationsTab()
            case .display: item.view = buildDisplayTab()
            case .rooms: item.view = buildHiddenRoomsTab()
            case .system: item.view = buildSystemTab()
            }
            tabView.addTabViewItem(item)
        }
        selectPage(.notifications)
    }

    private func makeScrollablePage() -> (container: NSView, stack: NSStackView) {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 540, height: 440))
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder

        let doc = FlippedView(frame: container.bounds)
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)
        scroll.documentView = doc
        container.addSubview(scroll)

        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: container.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor),

            doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.topAnchor.constraint(equalTo: doc.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -18),
            stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor, constant: -16),
        ])
        return (container, stack)
    }

    private func makeSectionHeader(_ title: String) -> NSTextField {
        let label = NSTextField(labelWithString: title)
        label.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        label.textColor = .labelColor
        return label
    }

    private func addNotificationSection(_ section: NotificationSection, firstControl: NSControl, to stack: NSStackView) {
        let heading = makeSectionHeader(section.presentation.heading)
        stack.addArrangedSubview(heading)
        notificationDestinations[section] = (heading, firstControl)
    }

    private func makeLabeledRow(label title: String, control: NSView) -> NSStackView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12

        let lbl = NSTextField(labelWithString: title)
        lbl.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        lbl.textColor = .labelColor
        lbl.alignment = .right
        lbl.translatesAutoresizingMaskIntoConstraints = false
        lbl.widthAnchor.constraint(equalToConstant: 148).isActive = true

        control.translatesAutoresizingMaskIntoConstraints = false
        if let popup = control as? NSPopUpButton {
            popup.widthAnchor.constraint(greaterThanOrEqualToConstant: 260).isActive = true
        }
        control.setAccessibilityTitleUIElement(lbl)

        row.addArrangedSubview(lbl)
        row.addArrangedSubview(control)
        return row
    }

    private func makeCheckboxRow(_ checkbox: NSButton) -> NSStackView {
        makeIndentedRow(checkbox)
    }

    private func makeIndentedRow(_ view: NSView) -> NSStackView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12

        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.widthAnchor.constraint(equalToConstant: 148).isActive = true
        row.addArrangedSubview(spacer)
        row.addArrangedSubview(view)
        return row
    }

    private func addDivider(to stack: NSStackView) {
        let box = NSBox()
        box.boxType = .separator
        box.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(box)
        box.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    private func buildNotificationsTab() -> NSView {
        let (container, stack) = makeScrollablePage()

        addNotificationSection(.filter, firstControl: filterModePopup, to: stack)

        filterModePopup.removeAllItems()
        for mode in FilterMode.allCases {
            filterModePopup.addItem(withTitle: mode.displayTitle)
        }
        filterModePopup.target = self
        filterModePopup.action = #selector(filterModeChanged(_:))
        stack.addArrangedSubview(makeLabeledRow(label: "표시 필터", control: filterModePopup))

        channelMentionCheckbox.target = self
        channelMentionCheckbox.action = #selector(channelMentionToggled)
        stack.addArrangedSubview(makeCheckboxRow(channelMentionCheckbox))

        let keywordRow = NSStackView()
        keywordRow.orientation = .horizontal
        keywordRow.alignment = .centerY
        keywordRow.spacing = 12

        let kwLabel = NSTextField(labelWithString: "멘션 키워드")
        kwLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        kwLabel.alignment = .right
        kwLabel.translatesAutoresizingMaskIntoConstraints = false
        kwLabel.widthAnchor.constraint(equalToConstant: 148).isActive = true

        mentionKeywordsField.placeholderString = "예: @이름, 장애, 긴급 (쉼표 구분)"
        mentionKeywordsField.translatesAutoresizingMaskIntoConstraints = false
        mentionKeywordsField.widthAnchor.constraint(equalToConstant: 210).isActive = true
        mentionKeywordsField.delegate = self
        mentionKeywordsField.target = self
        mentionKeywordsField.action = #selector(saveMentionKeywordsAction)
        mentionKeywordsField.setAccessibilityTitleUIElement(kwLabel)

        mentionKeywordsSaveButton.bezelStyle = .rounded
        mentionKeywordsSaveButton.setAccessibilityLabel("멘션 키워드 저장")
        mentionKeywordsSaveButton.target = self
        mentionKeywordsSaveButton.action = #selector(saveMentionKeywordsAction)

        mentionKeywordsSavedLabel.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        mentionKeywordsSavedLabel.textColor = .systemGreen
        mentionKeywordsSavedLabel.isHidden = true

        keywordRow.addArrangedSubview(kwLabel)
        keywordRow.addArrangedSubview(mentionKeywordsField)
        keywordRow.addArrangedSubview(mentionKeywordsSaveButton)
        keywordRow.addArrangedSubview(mentionKeywordsSavedLabel)
        stack.addArrangedSubview(keywordRow)

        let mutedKeywordRow = NSStackView()
        mutedKeywordRow.orientation = .horizontal
        mutedKeywordRow.alignment = .centerY
        mutedKeywordRow.spacing = 12

        let mutedKwLabel = NSTextField(labelWithString: "제외 키워드")
        mutedKwLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        mutedKwLabel.alignment = .right
        mutedKwLabel.translatesAutoresizingMaskIntoConstraints = false
        mutedKwLabel.widthAnchor.constraint(equalToConstant: 148).isActive = true

        mutedKeywordsField.placeholderString = "예: [staging], QA봇, 테스트 (쉼표 구분)"
        mutedKeywordsField.translatesAutoresizingMaskIntoConstraints = false
        mutedKeywordsField.widthAnchor.constraint(equalToConstant: 210).isActive = true
        mutedKeywordsField.delegate = self
        mutedKeywordsField.target = self
        mutedKeywordsField.action = #selector(saveMutedKeywordsAction)
        mutedKeywordsField.setAccessibilityTitleUIElement(mutedKwLabel)
        mutedKeywordsField.setAccessibilityLabel("제외 키워드")

        mutedKeywordsSaveButton.bezelStyle = .rounded
        mutedKeywordsSaveButton.setAccessibilityLabel("제외 키워드 저장")
        mutedKeywordsSaveButton.target = self
        mutedKeywordsSaveButton.action = #selector(saveMutedKeywordsAction)

        mutedKeywordsSavedLabel.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        mutedKeywordsSavedLabel.textColor = .systemGreen
        mutedKeywordsSavedLabel.isHidden = true

        mutedKeywordRow.addArrangedSubview(mutedKwLabel)
        mutedKeywordRow.addArrangedSubview(mutedKeywordsField)
        mutedKeywordRow.addArrangedSubview(mutedKeywordsSaveButton)
        mutedKeywordRow.addArrangedSubview(mutedKeywordsSavedLabel)
        stack.addArrangedSubview(mutedKeywordRow)

        addDivider(to: stack)
        addNotificationSection(.sound, firstControl: soundCheckbox, to: stack)

        aiSummaryCheckbox.target = self
        aiSummaryCheckbox.action = #selector(onDeviceSummaryToggled)
        stack.addArrangedSubview(makeCheckboxRow(aiSummaryCheckbox))

        aiSummaryStatusLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        aiSummaryStatusLabel.textColor = .secondaryLabelColor
        aiSummaryStatusLabel.lineBreakMode = .byWordWrapping
        aiSummaryStatusLabel.preferredMaxLayoutWidth = 340
        aiSummaryStatusLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        stack.addArrangedSubview(makeIndentedRow(aiSummaryStatusLabel))

        soundCheckbox.target = self
        soundCheckbox.action = #selector(playSoundToggled)
        stack.addArrangedSubview(makeCheckboxRow(soundCheckbox))

        alertSoundPopup.removeAllItems()
        for item in alertSoundValues {
            alertSoundPopup.addItem(withTitle: item.title)
        }
        alertSoundPopup.target = self
        alertSoundPopup.action = #selector(alertSoundChanged(_:))
        stack.addArrangedSubview(makeLabeledRow(label: "알림 사운드", control: alertSoundPopup))

        addDivider(to: stack)
        addNotificationSection(.quietHours, firstControl: quietHoursPopup, to: stack)

        autoExpirePopup.removeAllItems()
        for option in AutoExpireOption.allCases {
            autoExpirePopup.addItem(withTitle: option.displayTitle)
        }
        autoExpirePopup.target = self
        autoExpirePopup.action = #selector(autoExpireChanged(_:))
        stack.addArrangedSubview(makeLabeledRow(label: "오래된 알림 자동 정리", control: autoExpirePopup))

        keepP1AutoExpireCheckbox.target = self
        keepP1AutoExpireCheckbox.action = #selector(keepP1AutoExpireToggled)
        stack.addArrangedSubview(makeCheckboxRow(keepP1AutoExpireCheckbox))

        quietHoursPopup.removeAllItems()
        for option in QuietHoursOption.allCases {
            quietHoursPopup.addItem(withTitle: option.displayTitle)
        }
        quietHoursPopup.target = self
        quietHoursPopup.action = #selector(quietHoursChanged(_:))
        stack.addArrangedSubview(makeLabeledRow(label: "자동 방해 금지", control: quietHoursPopup))

        for popup in [customQuietStartHourPopup, customQuietEndHourPopup] {
            popup.removeAllItems()
            for hour in 0..<24 {
                popup.addItem(withTitle: String(format: "%02d시", hour))
            }
            popup.target = self
            popup.action = #selector(customQuietHoursChanged)
        }
        for popup in [customQuietStartMinutePopup, customQuietEndMinutePopup] {
            popup.target = self
            popup.action = #selector(customQuietHoursChanged)
        }
        customQuietWeekdaysCheckbox.target = self
        customQuietWeekdaysCheckbox.action = #selector(customQuietHoursChanged)

        let customRowContainer = NSStackView()
        customRowContainer.orientation = .vertical
        customRowContainer.alignment = .leading
        customRowContainer.spacing = 6

        let timeControls = NSStackView(views: [
            customQuietStartHourPopup,
            customQuietStartMinutePopup,
            NSTextField(labelWithString: "~"),
            customQuietEndHourPopup,
            customQuietEndMinutePopup,
        ])
        timeControls.orientation = .horizontal
        timeControls.alignment = .centerY
        timeControls.spacing = 4
        let customLabeledRow = makeLabeledRow(label: "사용자 시간", control: timeControls)
        if let customLabel = customLabeledRow.arrangedSubviews.first {
            customQuietStartHourPopup.setAccessibilityTitleUIElement(customLabel)
            customQuietStartMinutePopup.setAccessibilityTitleUIElement(customLabel)
            customQuietEndHourPopup.setAccessibilityTitleUIElement(customLabel)
            customQuietEndMinutePopup.setAccessibilityTitleUIElement(customLabel)
        }
        customQuietStartHourPopup.setAccessibilityLabel("방해 금지 시작 시")
        customQuietStartMinutePopup.setAccessibilityLabel("방해 금지 시작 분")
        customQuietEndHourPopup.setAccessibilityLabel("방해 금지 종료 시")
        customQuietEndMinutePopup.setAccessibilityLabel("방해 금지 종료 분")
        customRowContainer.addArrangedSubview(customLabeledRow)
        customRowContainer.addArrangedSubview(makeCheckboxRow(customQuietWeekdaysCheckbox))
        self.customQuietRowView = customRowContainer
        stack.addArrangedSubview(customRowContainer)

        focusSyncCheckbox.target = self
        focusSyncCheckbox.action = #selector(focusSyncToggled)
        stack.addArrangedSubview(makeCheckboxRow(focusSyncCheckbox))
        focusAccessLabel.font = NSFont.systemFont(ofSize: 11)
        openFdaButton.bezelStyle = .rounded
        openFdaButton.controlSize = .small
        openFdaButton.target = self
        openFdaButton.action = #selector(openFullDiskAccessClicked)
        focusAccessRow.orientation = .horizontal
        focusAccessRow.alignment = .centerY
        focusAccessRow.spacing = 8
        focusAccessRow.setViews([focusAccessLabel, openFdaButton], in: .leading)
        stack.addArrangedSubview(focusAccessRow)

        return container
    }

    private func buildDisplayTab() -> NSView {
        let (container, stack) = makeScrollablePage()

        stack.addArrangedSubview(makeSectionHeader("표시 방식 & 모니터"))

        displayModePopup.removeAllItems()
        for mode in DisplayMode.allCases {
            displayModePopup.addItem(withTitle: mode.displayTitle)
        }
        displayModePopup.target = self
        displayModePopup.action = #selector(displayModeChanged(_:))
        stack.addArrangedSubview(makeLabeledRow(label: "표시 방식", control: displayModePopup))

        targetDisplayPopup.target = self
        targetDisplayPopup.action = #selector(targetDisplayChanged(_:))
        stack.addArrangedSubview(makeLabeledRow(label: "대상 모니터", control: targetDisplayPopup))

        boardPlacementPopup.removeAllItems()
        for placement in BoardPlacement.allCases {
            boardPlacementPopup.addItem(withTitle: placement.displayTitle)
        }
        boardPlacementPopup.target = self
        boardPlacementPopup.action = #selector(boardPlacementChanged(_:))
        boardPlacementPopup.toolTip = "창 모드: 크기 조절·드래그로 원하는 모니터에 배치"
        stack.addArrangedSubview(makeLabeledRow(label: "보드 배치 (보드 전용)", control: boardPlacementPopup))

        boardAlwaysOnTopCheckbox.target = self
        boardAlwaysOnTopCheckbox.action = #selector(boardAlwaysOnTopToggled)
        stack.addArrangedSubview(makeCheckboxRow(boardAlwaysOnTopCheckbox))

        boardWindowResetButton.bezelStyle = .rounded
        boardWindowResetButton.controlSize = .small
        boardWindowResetButton.toolTip = "창 모드 보드를 대상 모니터 가운데에 기본 크기로 되돌립니다"
        boardWindowResetButton.target = self
        boardWindowResetButton.action = #selector(boardWindowResetClicked)
        stack.addArrangedSubview(makeIndentedRow(boardWindowResetButton))

        addDivider(to: stack)
        stack.addArrangedSubview(makeSectionHeader("표시 외관"))

        stack.addArrangedSubview(makeLabeledRow(label: "글자 크기", control: makeFontScaleControl()))

        backdropOpacityPopup.removeAllItems()
        for option in BackdropOpacityOption.allCases {
            backdropOpacityPopup.addItem(withTitle: option.displayTitle)
        }
        backdropOpacityPopup.target = self
        backdropOpacityPopup.action = #selector(backdropOpacityChanged(_:))
        stack.addArrangedSubview(makeLabeledRow(label: "보드 배경 투명도 (보드 전용)", control: backdropOpacityPopup))

        dimStandbyCheckbox.target = self
        dimStandbyCheckbox.action = #selector(dimStandbyToggled)
        stack.addArrangedSubview(makeCheckboxRow(dimStandbyCheckbox))

        addDivider(to: stack)
        stack.addArrangedSubview(makeSectionHeader("배너 옵션 & 화면 보안"))

        durationPopup.removeAllItems()
        for sec in durationValues {
            durationPopup.addItem(withTitle: sec == 0 ? "직접 닫을 때까지 유지" : "\(Int(sec))초")
        }
        durationPopup.target = self
        durationPopup.action = #selector(durationChanged(_:))
        stack.addArrangedSubview(makeLabeledRow(label: "표시 시간 (배너 전용)", control: durationPopup))

        bannerPositionPopup.removeAllItems()
        for pos in BannerPosition.allCases {
            bannerPositionPopup.addItem(withTitle: pos.displayTitle)
        }
        bannerPositionPopup.target = self
        bannerPositionPopup.action = #selector(bannerPositionChanged(_:))
        stack.addArrangedSubview(makeLabeledRow(label: "배너 표시 위치 (배너 전용)", control: bannerPositionPopup))

        hideFromScreenSharingCheckbox.target = self
        hideFromScreenSharingCheckbox.action = #selector(hideFromScreenSharingToggled)
        stack.addArrangedSubview(makeCheckboxRow(hideFromScreenSharingCheckbox))

        privacyModeCheckbox.target = self
        privacyModeCheckbox.action = #selector(privacyModeToggled)
        privacyModeCheckbox.setAccessibilityLabel("프라이버시 모드 (메시지 내용 가리기)")
        stack.addArrangedSubview(makeCheckboxRow(privacyModeCheckbox))

        return container
    }

    private func buildHiddenRoomsTab() -> NSView {
        let container = NSView()

        let intro = NSTextField(wrappingLabelWithString: "이름으로 숨기면 이름이 같은 모든 대화방에 적용됩니다. 카드나 배너에서 이 대화방만 숨긴 경우 여기에서 개별 해제할 수 있습니다.")
        intro.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        intro.textColor = .secondaryLabelColor
        intro.preferredMaxLayoutWidth = 500
        intro.setContentCompressionResistancePriority(.required, for: .vertical)
        intro.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(intro)

        addRoomField.placeholderString = "숨길 대화방 이름 직접 입력…"
        addRoomField.translatesAutoresizingMaskIntoConstraints = false
        addRoomField.target = self
        addRoomField.action = #selector(addDirectMutedRoomClicked)
        addRoomField.setAccessibilityLabel("숨길 대화방 이름 입력")

        addRoomButton.bezelStyle = .rounded
        addRoomButton.target = self
        addRoomButton.action = #selector(addDirectMutedRoomClicked)

        unmuteAllButton.bezelStyle = .rounded
        unmuteAllButton.target = self
        unmuteAllButton.action = #selector(unmuteAllRoomsClicked)

        let directRow = NSStackView(views: [addRoomField, addRoomButton, unmuteAllButton])
        directRow.translatesAutoresizingMaskIntoConstraints = false
        directRow.orientation = .horizontal
        directRow.alignment = .centerY
        directRow.spacing = 8
        container.addSubview(directRow)

        addVIPField.placeholderString = "VIP 대화방 이름 직접 입력…"
        addVIPField.translatesAutoresizingMaskIntoConstraints = false
        addVIPField.target = self
        addVIPField.action = #selector(addVIPRoomClicked)
        addVIPField.setAccessibilityLabel("VIP 대화방 이름 입력")

        addVIPButton.bezelStyle = .rounded
        addVIPButton.target = self
        addVIPButton.action = #selector(addVIPRoomClicked)

        let vipRow = NSStackView(views: [addVIPField, addVIPButton])
        vipRow.translatesAutoresizingMaskIntoConstraints = false
        vipRow.orientation = .horizontal
        vipRow.alignment = .centerY
        vipRow.spacing = 8
        container.addSubview(vipRow)

        roomsSearchField.placeholderString = "대화방 이름 검색…"
        roomsSearchField.translatesAutoresizingMaskIntoConstraints = false
        roomsSearchField.delegate = self
        roomsSearchField.sendsSearchStringImmediately = true
        roomsSearchField.setAccessibilityLabel("대화방 목록 검색")
        container.addSubview(roomsSearchField)

        roomsScrollView.hasVerticalScroller = true
        roomsScrollView.drawsBackground = true
        roomsScrollView.backgroundColor = NSColor.controlBackgroundColor
        roomsScrollView.borderType = .bezelBorder
        roomsScrollView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(roomsScrollView)

        roomsDocumentView.translatesAutoresizingMaskIntoConstraints = false
        roomsScrollView.documentView = roomsDocumentView

        roomsStackView.orientation = .vertical
        roomsStackView.alignment = .leading
        roomsStackView.spacing = 8
        roomsStackView.translatesAutoresizingMaskIntoConstraints = false
        roomsDocumentView.addSubview(roomsStackView)

        NSLayoutConstraint.activate([
            intro.topAnchor.constraint(equalTo: container.topAnchor, constant: 16),
            intro.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 18),
            intro.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -18),

            directRow.topAnchor.constraint(equalTo: intro.bottomAnchor, constant: 10),
            directRow.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 18),
            directRow.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -18),

            vipRow.topAnchor.constraint(equalTo: directRow.bottomAnchor, constant: 8),
            vipRow.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 18),
            vipRow.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -18),

            roomsSearchField.topAnchor.constraint(equalTo: vipRow.bottomAnchor, constant: 8),
            roomsSearchField.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 18),
            roomsSearchField.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -18),

            roomsScrollView.topAnchor.constraint(equalTo: roomsSearchField.bottomAnchor, constant: 10),
            roomsScrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 18),
            roomsScrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -18),
            roomsScrollView.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -16),

            roomsDocumentView.leadingAnchor.constraint(equalTo: roomsScrollView.contentView.leadingAnchor),
            roomsDocumentView.trailingAnchor.constraint(equalTo: roomsScrollView.contentView.trailingAnchor),
            roomsDocumentView.topAnchor.constraint(equalTo: roomsScrollView.contentView.topAnchor),
            roomsDocumentView.widthAnchor.constraint(equalTo: roomsScrollView.contentView.widthAnchor),

            roomsStackView.topAnchor.constraint(equalTo: roomsDocumentView.topAnchor, constant: 10),
            roomsStackView.leadingAnchor.constraint(equalTo: roomsDocumentView.leadingAnchor, constant: 12),
            roomsStackView.trailingAnchor.constraint(equalTo: roomsDocumentView.trailingAnchor, constant: -12),
            roomsStackView.bottomAnchor.constraint(equalTo: roomsDocumentView.bottomAnchor, constant: -10),
        ])

        return container
    }

    private func buildSystemTab() -> NSView {
        let (container, stack) = makeScrollablePage()

        stack.addArrangedSubview(makeSectionHeader("단축키 & 카드 동작"))

        globalHotKeysCheckbox.target = self
        globalHotKeysCheckbox.action = #selector(globalHotKeysToggled)
        stack.addArrangedSubview(makeCheckboxRow(globalHotKeysCheckbox))

        let hotkeyHelp = NSTextField(wrappingLabelWithString: "⌃⌥⌘B 보드 표시/숨김 · ⌃⌥⌘P 일시정지 · ⌃⌥⌘C 알림 지우기 · ⌃⌥⌘Z 다시 보기 · ⌃⌥⌘O 중요 이동")
        hotkeyHelp.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        hotkeyHelp.textColor = .secondaryLabelColor
        hotkeyHelp.preferredMaxLayoutWidth = 500
        hotkeyHelp.setContentCompressionResistancePriority(.required, for: .vertical)
        stack.addArrangedSubview(hotkeyHelp)
        hotkeyHelp.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor).isActive = true

        deepLinkCheckbox.target = self
        deepLinkCheckbox.action = #selector(deepLinkToggled)
        stack.addArrangedSubview(makeCheckboxRow(deepLinkCheckbox))

        addDivider(to: stack)
        stack.addArrangedSubview(makeSectionHeader("실행 & 진단"))

        launchAtLoginCheckbox.target = self
        launchAtLoginCheckbox.action = #selector(launchAtLoginToggled)
        stack.addArrangedSubview(makeCheckboxRow(launchAtLoginCheckbox))

        openLogButton.bezelStyle = .rounded
        openLogButton.controlSize = .small
        openLogButton.target = self
        openLogButton.action = #selector(openLogFileClicked)

        let diagRow = NSStackView(views: [openLogButton])
        diagRow.orientation = .horizontal
        diagRow.alignment = .centerY
        diagRow.spacing = 8
        stack.addArrangedSubview(diagRow)

        let buttonRow = NSStackView()
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 10

        updateCheckButton.bezelStyle = .rounded
        updateCheckButton.target = self
        updateCheckButton.action = #selector(checkForUpdatesClicked)

        restartUpdateButton.bezelStyle = .rounded
        restartUpdateButton.target = self
        restartUpdateButton.action = #selector(restartUpdateClicked)

        testToastButton.bezelStyle = .rounded
        testToastButton.target = self
        testToastButton.action = #selector(sendTestToastClicked)

        buttonRow.addArrangedSubview(updateCheckButton)
        buttonRow.addArrangedSubview(restartUpdateButton)
        buttonRow.addArrangedSubview(testToastButton)
        stack.addArrangedSubview(buttonRow)

        addDivider(to: stack)

        footerStatusLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        footerStatusLabel.textColor = .secondaryLabelColor
        footerStatusLabel.lineBreakMode = .byTruncatingMiddle
        stack.addArrangedSubview(footerStatusLabel)

        return container
    }

    private func rebuildTargetDisplayPopup() {
        targetDisplayPopup.removeAllItems()
        guard let menu = targetDisplayPopup.menu else { return }

        // NSPopUpButton.addItem(withTitle:) replaces existing items with the same title.
        func addItem(_ title: String, action: DisplayPopupAction? = nil) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            if let action {
                item.representedObject = action
            }
            menu.addItem(item)
            return item
        }

        let matchedDisplay = state.resolvedDisplay

        var selectedItem: NSMenuItem?
        for display in state.displays {
            let name = ScreenBridge.selectionName(for: display, among: state.displays)
            let roleTag = display.isPrimary ? " [주 모니터]" : ""
            let sizeTag = "\(Int(display.frame.width))×\(Int(display.frame.height))"
            let item = addItem(
                "\(name)\(roleTag) (\(sizeTag))",
                action: .display(display)
            )
            if matchedDisplay == display {
                selectedItem = item
            }
        }

        if state.displays.isEmpty {
            selectedItem = addItem("연결된 모니터 없음 (\(state.targetDisplayName))")
        } else if matchedDisplay == nil, state.settings.targetDisplayId != nil, state.settings.cliDisplayOverride == nil {
            selectedItem = addItem("모니터 연결 끊김 (\(state.targetDisplayName))")
        } else if matchedDisplay == nil || (state.settings.targetDisplayId == nil && !state.targetDisplayName.isEmpty && !state.displays.contains(where: { $0.name == state.targetDisplayName })) {
            selectedItem = addItem(
                "사용자 지정: \(state.targetDisplayName)",
                action: .customName(state.targetDisplayName)
            )
        }

        menu.addItem(.separator())
        _ = addItem("모니터 이름 직접 입력…", action: .customPrompt)

        if let selectedItem {
            targetDisplayPopup.select(selectedItem)
        }
    }

    private func rebuildRoomsList() {
        let query = roomsSearchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let settings = state.settings
        let now = state.now
        let calendar = state.calendar

        func matchesQuery(_ title: String) -> Bool {
            query.isEmpty || title.localizedCaseInsensitiveContains(query)
        }

        func titleOrder(_ lhs: String, _ rhs: String) -> Bool {
            let order = lhs.localizedStandardCompare(rhs)
            return order == .orderedAscending || (order == .orderedSame && lhs < rhs)
        }

        let masked = settings.masksNotificationContent
        func titleRows(_ keys: some Sequence<String>) -> [RoomsRenderKey.TitleRow] {
            let rows = keys.map { key in
                let label: String
                if masked, let parent = state.settingsThreadParents[key] {
                    label = ChannelTitleMatcher.displayTitle(parent)
                } else {
                    label = ChannelTitleMatcher.displayTitle(key, hidingThreadTopic: masked)
                }
                return RoomsRenderKey.TitleRow(key: key, label: label)
            }.sorted { lhs, rhs in
                lhs.label == rhs.label ? titleOrder(lhs.key, rhs.key) : titleOrder(lhs.label, rhs.label)
            }
            guard masked else { return rows }
            // Disambiguate before filtering so search does not rename a control.
            var index = 0
            return rows.indices.map { i in
                let row = rows[i]
                let previousMatches = i > 0 && rows[i - 1].label == row.label
                let nextMatches = i + 1 < rows.count && rows[i + 1].label == row.label
                guard previousMatches || nextMatches else { return row }
                index = previousMatches ? index + 1 : 1
                return RoomsRenderKey.TitleRow(key: row.key, label: "\(row.label) (\(index))")
            }
        }

        var hidden = titleRows(settings.hiddenChannelTitles).map {
            RoomsRenderKey.Rule(title: $0.label, target: .title($0.key))
        }
        let activeTitleKeys = settings.mutedUntilByTitle.lazy.filter { $0.value > now }.map(\.key)
        var activeTempMutes = titleRows(activeTitleKeys).compactMap { room in
            settings.mutedUntilByTitle[room.key].map {
                (rule: RoomsRenderKey.Rule(title: room.label, target: .title(room.key)), until: $0)
            }
        }
        let activeIdMutes = settings.mutedUntilByChannelId.filter { $0.value > now }
        let targetedIds = settings.hiddenChannelIds.union(activeIdMutes.keys).sorted()
        for (index, id) in targetedIds.enumerated() {
            let scope = "개별 대화방 \(index + 1)"
            let label = (!masked ? state.mutedConversationTitles[id] : nil)
                .map { "\(ChannelTitleMatcher.displayTitle($0)) (\(scope))" } ?? scope
            let rule = RoomsRenderKey.Rule(title: label, target: .conversation(id))
            if settings.hiddenChannelIds.contains(id) { hidden.append(rule) }
            if let until = activeIdMutes[id] { activeTempMutes.append((rule, until)) }
        }
        let tempMutes = activeTempMutes.lazy.filter { matchesQuery($0.rule.title) }
            .sorted { titleOrder($0.rule.title, $1.rule.title) }
            .map {
                RoomsRenderKey.TempMute(
                    rule: $0.rule,
                    remaining: BoardFormatters.formatWakeTime($0.until, relativeTo: now, calendar: calendar)
                )
            }
        let recent = titleRows(state.recentTitles.lazy.filter { !settings.isChannelMuted($0, at: now) })
            .lazy.filter { matchesQuery($0.label) }.map {
                let source = self.state.recentTitleRuleSources[$0.key]
                return RoomsRenderKey.RecentRoom(
                    room: $0, source: source, canMarkVIP: source != nil && !settings.isVIPChannel(title: $0.key)
                )
            }
        let renderKey = RoomsRenderKey(
            hiddenCount: hidden.count,
            vipCount: settings.vipChannelTitles.count,
            tempMuteCount: tempMutes.isEmpty ? 0 : activeTempMutes.count,
            hidden: hidden.lazy.filter { matchesQuery($0.title) }.sorted { titleOrder($0.title, $1.title) },
            vip: titleRows(settings.vipChannelTitles).filter { matchesQuery($0.label) },
            tempMutes: tempMutes,
            recent: Array(recent),
            isSearching: !query.isEmpty
        )
        if let lastRoomsRenderKey, lastRoomsRenderKey == renderKey {
            return
        }
        lastRoomsRenderKey = renderKey

        for arranged in roomsStackView.arrangedSubviews {
            roomsStackView.removeArrangedSubview(arranged)
            arranged.removeFromSuperview()
        }
        unmuteRuleByButtonId.removeAll()
        unmuteTempRuleByButtonId.removeAll()
        recentTitleSourceByButtonId.removeAll()
        vipTitleByButtonId.removeAll()

        let vipHeader = makeSectionHeader("VIP 대화방 (\(renderKey.vipCount)개)")
        roomsStackView.addArrangedSubview(vipHeader)
        if renderKey.vip.isEmpty {
            let emptyVIP = NSTextField(labelWithString: renderKey.isSearching ? "검색 조건과 일치하는 VIP 대화방이 없습니다." : "등록된 VIP 대화방이 없습니다.")
            emptyVIP.font = NSFont.systemFont(ofSize: 12, weight: .regular)
            emptyVIP.textColor = .secondaryLabelColor
            roomsStackView.addArrangedSubview(emptyVIP)
        } else {
            for room in renderKey.vip {
                let row = makeRoomRow(title: room.label, buttonTitle: "VIP 해제", action: #selector(vipRoomToggleClicked(_:)))
                if let btn = row.arrangedSubviews.last as? NSButton {
                    vipTitleByButtonId[ObjectIdentifier(btn)] = room.key
                }
                roomsStackView.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: roomsStackView.widthAnchor).isActive = true
            }
        }
        addDivider(to: roomsStackView)

        let hiddenHeader = makeSectionHeader("숨긴 대화방 (\(renderKey.hiddenCount)개)")
        roomsStackView.addArrangedSubview(hiddenHeader)

        if renderKey.hidden.isEmpty {
            let emptyLabel = NSTextField(labelWithString: renderKey.isSearching ? "검색 조건과 일치하는 숨긴 대화방이 없습니다." : "숨긴 대화방이 없습니다.")
            emptyLabel.font = NSFont.systemFont(ofSize: 12, weight: .regular)
            emptyLabel.textColor = .secondaryLabelColor
            roomsStackView.addArrangedSubview(emptyLabel)
        } else {
            for rule in renderKey.hidden {
                let row = makeRoomRow(title: rule.title, buttonTitle: "해제", action: #selector(unmuteRoomClicked(_:)))
                if let btn = row.arrangedSubviews.last as? NSButton {
                    unmuteRuleByButtonId[ObjectIdentifier(btn)] = rule.target
                }
                roomsStackView.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: roomsStackView.widthAnchor).isActive = true
            }
        }

        if !renderKey.tempMutes.isEmpty {
            addDivider(to: roomsStackView)
            roomsStackView.addArrangedSubview(makeSectionHeader("일시 알림 끄기 (\(renderKey.tempMuteCount)개)"))
            for mute in renderKey.tempMutes {
                let row = makeRoomRow(
                    title: "\(mute.rule.title) (\(mute.remaining)까지)",
                    buttonTitle: "일시 해제",
                    action: #selector(unmuteTempRoomClicked(_:))
                )
                if let btn = row.arrangedSubviews.last as? NSButton {
                    unmuteTempRuleByButtonId[ObjectIdentifier(btn)] = mute.rule.target
                }
                roomsStackView.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: roomsStackView.widthAnchor).isActive = true
            }
        }

        addDivider(to: roomsStackView)

        let recentHeader = makeSectionHeader("최근 대화방")
        roomsStackView.addArrangedSubview(recentHeader)

        if renderKey.recent.isEmpty {
            let emptyLabel = NSTextField(labelWithString: renderKey.isSearching ? "검색 조건과 일치하는 최근 대화방이 없습니다." : "최근 대화방이 없습니다.")
            emptyLabel.font = NSFont.systemFont(ofSize: 12, weight: .regular)
            emptyLabel.textColor = .secondaryLabelColor
            roomsStackView.addArrangedSubview(emptyLabel)
        } else {
            for recent in renderKey.recent {
                let room = recent.room
                let row = makeRoomRow(title: room.label)
                if let source = recent.source {
                    if recent.canMarkVIP {
                        let vipBtn = makeRoomButton(title: "VIP 지정", roomLabel: room.label, action: #selector(vipRecentRoomAddClicked(_:)))
                        recentTitleSourceByButtonId[ObjectIdentifier(vipBtn)] = source
                        row.addArrangedSubview(vipBtn)
                    }
                    let muteBtn = makeRoomButton(title: "숨기기", roomLabel: room.label, action: #selector(muteRoomClicked(_:)))
                    recentTitleSourceByButtonId[ObjectIdentifier(muteBtn)] = source
                    row.addArrangedSubview(muteBtn)
                }
                roomsStackView.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: roomsStackView.widthAnchor).isActive = true
            }
        }
    }

    private func makeRoomRow(title: String, buttonTitle: String? = nil, action: Selector? = nil) -> NSStackView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false

        let label = NSTextField(labelWithString: title)
        label.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        label.lineBreakMode = .byTruncatingMiddle
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        row.addArrangedSubview(label)
        row.addArrangedSubview(spacer)
        if let buttonTitle, let action {
            row.addArrangedSubview(makeRoomButton(title: buttonTitle, roomLabel: title, action: action))
        }
        return row
    }

    private func makeRoomButton(title: String, roomLabel: String, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.setAccessibilityLabel("\(roomLabel), \(title)")
        return button
    }

    private func saveMentionKeywords(onlyIfChanged: Bool = false) {
        keywordAutoSaveWorkItem.cancel()
        let parsed = mentionKeywordsField.stringValue
            .split(whereSeparator: { $0 == "," || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if onlyIfChanged && parsed == lastCommittedMentionKeywords {
            return
        }
        lastCommittedMentionKeywords = parsed
        callbacks.onUpdateMentionKeywords(parsed)
        showSavedKeywordFeedback()
    }

    private func saveMutedKeywords(onlyIfChanged: Bool = false) {
        mutedKeywordAutoSaveWorkItem.cancel()
        let parsed = mutedKeywordsField.stringValue
            .split(whereSeparator: { $0 == "," || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if onlyIfChanged && parsed == lastCommittedMutedKeywords {
            return
        }
        lastCommittedMutedKeywords = parsed
        callbacks.onUpdateMutedKeywords(parsed)
        mutedKeywordSavedFadeWorkItem.cancel()
        mutedKeywordsSavedLabel.isHidden = false
        let hideItem = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.mutedKeywordsSavedLabel.isHidden = true
            }
        }
        mutedKeywordSavedFadeWorkItem.replace(with: hideItem)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8, execute: hideItem)
    }

    private func showSavedKeywordFeedback() {
        keywordSavedFadeWorkItem.cancel()
        mentionKeywordsSavedLabel.isHidden = false
        let hideItem = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.mentionKeywordsSavedLabel.isHidden = true
            }
        }
        keywordSavedFadeWorkItem.replace(with: hideItem)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8, execute: hideItem)
    }

    public func controlTextDidChange(_ obj: Notification) {
        guard let control = obj.object as? NSTextField else { return }
        if control === roomsSearchField {
            rebuildRoomsList()
        } else if control === mentionKeywordsField {
            keywordAutoSaveWorkItem.cancel()
            let saveItem = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    self?.saveMentionKeywords()
                }
            }
            keywordAutoSaveWorkItem.replace(with: saveItem)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: saveItem)
        } else if control === mutedKeywordsField {
            mutedKeywordAutoSaveWorkItem.cancel()
            let saveItem = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    self?.saveMutedKeywords()
                }
            }
            mutedKeywordAutoSaveWorkItem.replace(with: saveItem)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: saveItem)
        }
    }

    public func controlTextDidEndEditing(_ obj: Notification) {
        guard let control = obj.object as? NSTextField else { return }
        if control === mentionKeywordsField {
            saveMentionKeywords(onlyIfChanged: true)
        } else if control === mutedKeywordsField {
            saveMutedKeywords(onlyIfChanged: true)
        }
    }

    // MARK: - Actions

    @objc private func filterModeChanged(_ sender: NSPopUpButton) {
        let idx = sender.indexOfSelectedItem
        guard FilterMode.allCases.indices.contains(idx) else { return }
        callbacks.onSelectFilterMode(FilterMode.allCases[idx])
    }

    @objc private func channelMentionToggled() {
        callbacks.onToggleChannelMention()
    }

    @objc private func saveMentionKeywordsAction() {
        saveMentionKeywords()
    }

    @objc private func saveMutedKeywordsAction() {
        saveMutedKeywords()
    }

    @objc private func onDeviceSummaryToggled() {
        callbacks.onToggleOnDeviceSummary()
    }

    @objc private func playSoundToggled() {
        callbacks.onTogglePlaySound()
    }

    @objc private func alertSoundChanged(_ sender: NSPopUpButton) {
        let idx = sender.indexOfSelectedItem
        guard alertSoundValues.indices.contains(idx) else { return }
        callbacks.onSelectAlertSound(alertSoundValues[idx].value)
    }

    @objc private func autoExpireChanged(_ sender: NSPopUpButton) {
        let idx = sender.indexOfSelectedItem
        guard AutoExpireOption.allCases.indices.contains(idx) else { return }
        callbacks.onSelectAutoExpire(AutoExpireOption.allCases[idx])
    }

    @objc private func keepP1AutoExpireToggled() {
        callbacks.onToggleKeepP1AutoExpire()
    }

    @objc private func quietHoursChanged(_ sender: NSPopUpButton) {
        let idx = sender.indexOfSelectedItem
        guard QuietHoursOption.allCases.indices.contains(idx) else { return }
        callbacks.onSelectQuietHours(QuietHoursOption.allCases[idx])
    }

    private func showCustomQuietTimes(startMinute: Int, endMinute: Int) {
        func showTime(_ time: Int, hour: NSPopUpButton, minute: NSPopUpButton) {
            let time = min(1439, max(0, time))
            hour.selectItem(at: time / 60)

            let selectedMinute = time % 60
            guard minute.selectedItem?.tag != selectedMinute else { return }
            var minutes = [0, 15, 30, 45]
            // Keep the compact choices without rounding a saved off-quarter value.
            if !selectedMinute.isMultiple(of: 15) {
                minutes.insert(selectedMinute, at: selectedMinute / 15 + 1)
            }
            let menu = NSMenu()
            var selectedItem: NSMenuItem?
            for value in minutes {
                let item = NSMenuItem(title: String(format: "%02d분", value), action: nil, keyEquivalent: "")
                item.tag = value
                menu.addItem(item)
                if value == selectedMinute { selectedItem = item }
            }
            minute.menu = menu
            minute.select(selectedItem)
        }

        showTime(startMinute, hour: customQuietStartHourPopup, minute: customQuietStartMinutePopup)
        showTime(endMinute, hour: customQuietEndHourPopup, minute: customQuietEndMinutePopup)
    }

    @objc private func customQuietHoursChanged() {
        let sH = max(0, customQuietStartHourPopup.indexOfSelectedItem)
        let sM = customQuietStartMinutePopup.selectedItem?.tag ?? 0
        let eH = max(0, customQuietEndHourPopup.indexOfSelectedItem)
        let eM = customQuietEndMinutePopup.selectedItem?.tag ?? 0
        let weekdaysOnly = (customQuietWeekdaysCheckbox.state == .on)
        callbacks.onUpdateCustomQuietHours(sH * 60 + sM, eH * 60 + eM, weekdaysOnly)
    }

    @objc private func focusSyncToggled() {
        callbacks.onToggleFocusSync()
    }

    @objc private func displayModeChanged(_ sender: NSPopUpButton) {
        let idx = sender.indexOfSelectedItem
        guard DisplayMode.allCases.indices.contains(idx) else { return }
        callbacks.onSelectDisplayMode(DisplayMode.allCases[idx])
    }

    @objc private func targetDisplayChanged(_ sender: NSPopUpButton) {
        guard let action = sender.selectedItem?.representedObject as? DisplayPopupAction else { return }
        switch action {
        case .display(let display):
            callbacks.onSelectDisplay(display.name, display.displayId, display.uuid)
        case .customName(let name):
            callbacks.onSelectDisplay(name, nil, nil)
        case .customPrompt:
            callbacks.onPromptCustomDisplay()
        }
    }

    @objc private func boardPlacementChanged(_ sender: NSPopUpButton) {
        let idx = sender.indexOfSelectedItem
        guard BoardPlacement.allCases.indices.contains(idx) else { return }
        callbacks.onSelectBoardPlacement(BoardPlacement.allCases[idx])
    }

    @objc private func boardAlwaysOnTopToggled() {
        callbacks.onToggleBoardWindowAlwaysOnTop()
    }

    @objc private func boardWindowResetClicked() {
        callbacks.onResetBoardWindowFrame()
    }

    private func makeFontScaleControl() -> NSView {
        let presetSpacing = FontScale.presetPercents[1] - FontScale.presetPercents[0]
        fontScaleSlider.numberOfTickMarks = (FontScale.maxPercent - FontScale.minPercent) / presetSpacing + 1
        fontScaleSlider.allowsTickMarkValuesOnly = false
        fontScaleSlider.isContinuous = true
        fontScaleSlider.altIncrementValue = Double(FontScale.stepPercent)
        fontScaleSlider.target = self
        fontScaleSlider.action = #selector(fontScaleSliderChanged(_:))
        fontScaleSlider.setAccessibilityLabel("글자 크기")
        fontScaleSlider.translatesAutoresizingMaskIntoConstraints = false
        fontScaleSlider.widthAnchor.constraint(equalToConstant: 176).isActive = true

        fontScaleStepper.minValue = Double(FontScale.minPercent)
        fontScaleStepper.maxValue = Double(FontScale.maxPercent)
        fontScaleStepper.increment = Double(FontScale.stepPercent)
        fontScaleStepper.valueWraps = false
        fontScaleStepper.autorepeat = true
        fontScaleStepper.target = self
        fontScaleStepper.action = #selector(fontScaleStepperChanged(_:))
        fontScaleStepper.setAccessibilityLabel("글자 크기")

        fontScaleValueLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .medium)
        fontScaleValueLabel.alignment = .right
        fontScaleValueLabel.translatesAutoresizingMaskIntoConstraints = false
        fontScaleValueLabel.widthAnchor.constraint(equalToConstant: 44).isActive = true
        fontScaleValueLabel.setAccessibilityElement(false)

        fontScaleResetButton.bezelStyle = .rounded
        fontScaleResetButton.controlSize = .small
        fontScaleResetButton.toolTip = "글자 크기를 기본값(\(FontScale.displayText(forPercent: FontScale.defaultPercent)))으로 되돌립니다"
        fontScaleResetButton.setAccessibilityLabel("글자 크기 기본값 100%로 되돌리기")
        fontScaleResetButton.target = self
        fontScaleResetButton.action = #selector(fontScaleResetClicked)

        let row = NSStackView(views: [fontScaleSlider, fontScaleValueLabel, fontScaleStepper, fontScaleResetButton])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.setAccessibilityElement(false)
        return row
    }

    private func showFontScale(_ percent: Int, dragging: Bool = false) {
        let normalized = FontScale.normalized(percent)
        if !dragging && fontScaleSlider.doubleValue != Double(normalized) {
            fontScaleSlider.doubleValue = Double(normalized)
        }
        fontScaleStepper.doubleValue = Double(normalized)
        fontScaleValueLabel.stringValue = FontScale.displayText(forPercent: normalized)
        fontScaleResetButton.isEnabled = (normalized != FontScale.defaultPercent)
        let spoken = FontScale.accessibilityValue(forPercent: normalized)
        fontScaleSlider.setAccessibilityValueDescription(spoken)
        fontScaleStepper.setAccessibilityValueDescription(spoken)
    }

    @objc private func fontScaleResetClicked() {
        handleFontScaleInput(Double(FontScale.defaultPercent), isDragging: false)
    }

    @objc private func fontScaleSliderChanged(_ sender: NSSlider) {
        handleFontScaleInput(sender.doubleValue, isDragging: NSApp.currentEvent?.type == .leftMouseDragged)
    }

    @objc private func fontScaleStepperChanged(_ sender: NSStepper) {
        handleFontScaleInput(sender.doubleValue, isDragging: false)
    }

    /// Drags only refresh the label and debounce the commit; any non-drag input (mouse-up, keyboard, VoiceOver, stepper) commits at once.
    private func handleFontScaleInput(_ value: Double, isDragging: Bool) {
        let percent = FontScale.normalized(value)
        showFontScale(percent, dragging: isDragging)
        guard isDragging else {
            commitFontScale(percent)
            return
        }
        pendingFontScalePercent = percent
        let commitItem = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let pending = self.pendingFontScalePercent else { return }
                self.commitFontScale(pending)
            }
        }
        fontScaleCommitWorkItem.replace(with: commitItem)
        scheduleFontScaleCommit(commitItem)
    }

    private func commitFontScale(_ percent: Int) {
        fontScaleCommitWorkItem.cancel()
        pendingFontScalePercent = nil
        callbacks.onSelectFontScalePercent(percent)
    }

    @objc private func backdropOpacityChanged(_ sender: NSPopUpButton) {
        let idx = sender.indexOfSelectedItem
        guard BackdropOpacityOption.allCases.indices.contains(idx) else { return }
        callbacks.onSelectBackdropOpacity(BackdropOpacityOption.allCases[idx])
    }

    @objc private func dimStandbyToggled() {
        callbacks.onToggleDimStandby()
    }

    @objc private func durationChanged(_ sender: NSPopUpButton) {
        let idx = sender.indexOfSelectedItem
        guard durationValues.indices.contains(idx) else { return }
        callbacks.onSelectDuration(durationValues[idx])
    }

    @objc private func bannerPositionChanged(_ sender: NSPopUpButton) {
        let idx = sender.indexOfSelectedItem
        guard BannerPosition.allCases.indices.contains(idx) else { return }
        callbacks.onSelectBannerPosition(BannerPosition.allCases[idx])
    }

    @objc private func hideFromScreenSharingToggled() {
        callbacks.onToggleHideFromScreenSharing()
    }

    @objc private func privacyModeToggled() {
        callbacks.onTogglePrivacyMode?()
    }

    @objc private func addDirectMutedRoomClicked() {
        let trimmed = addRoomField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        addRoomField.stringValue = ""
        callbacks.onMuteRoom(trimmed)
    }

    @objc private func addVIPRoomClicked() {
        let trimmed = addVIPField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        addVIPField.stringValue = ""
        callbacks.onAddVIPRoom(trimmed)
    }

    @objc private func vipRecentRoomAddClicked(_ sender: NSButton) {
        guard let source = recentTitleSourceByButtonId[ObjectIdentifier(sender)] else { return }
        callbacks.onSetRecentTitleRule(source, true)
    }

    @objc private func vipRoomToggleClicked(_ sender: NSButton) {
        guard let title = vipTitleByButtonId[ObjectIdentifier(sender)] else { return }
        callbacks.onToggleVIPRoom(title)
    }

    @objc private func unmuteAllRoomsClicked() {
        guard confirmUnmuteAll() else { return }
        callbacks.onUnmuteAllRooms()
    }

    @objc private func unmuteRoomClicked(_ sender: NSButton) {
        switch unmuteRuleByButtonId[ObjectIdentifier(sender)] {
        case .title(let title): callbacks.onUnmuteRoom(title)
        case .conversation(let id): callbacks.onUnmuteConversation(id, false)
        case nil: break
        }
    }

    @objc private func unmuteTempRoomClicked(_ sender: NSButton) {
        switch unmuteTempRuleByButtonId[ObjectIdentifier(sender)] {
        case .title(let title): callbacks.onUnmuteTemporaryRoom(title)
        case .conversation(let id): callbacks.onUnmuteConversation(id, true)
        case nil: break
        }
    }

    @objc private func muteRoomClicked(_ sender: NSButton) {
        guard let source = recentTitleSourceByButtonId[ObjectIdentifier(sender)] else { return }
        callbacks.onSetRecentTitleRule(source, false)
    }

    @objc private func openFullDiskAccessClicked() {
        callbacks.onOpenFullDiskAccess()
    }

    @objc private func openLogFileClicked() {
        callbacks.onOpenLogFile()
    }

    @objc private func globalHotKeysToggled() {
        callbacks.onToggleGlobalHotKeys()
    }

    @objc private func deepLinkToggled() {
        callbacks.onToggleDeepLinkOnCardClick()
    }

    @objc private func launchAtLoginToggled() {
        callbacks.onToggleLaunchAtLogin()
    }

    @objc private func checkForUpdatesClicked() {
        callbacks.onCheckForUpdates()
    }

    @objc private func restartUpdateClicked() {
        callbacks.onRestartUpdatedApp()
    }

    @objc private func sendTestToastClicked() {
        callbacks.onSendTestToast()
    }
}
