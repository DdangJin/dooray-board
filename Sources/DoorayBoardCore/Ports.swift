import Foundation

// MARK: - Deterministic Time, Calendar & Scheduling Ports

public protocol ClockPort: Sendable {
    func now() -> Date
}

/// Elapsed time from a fixed, process-local origin; independent of system date corrections.
public protocol MonotonicClockPort: Sendable {
    func elapsed() -> Duration
}

public protocol CalendarPort: Sendable {
    var calendar: Calendar { get }
}

public protocol SchedulerToken: Sendable {
    func cancel()
}

public protocol SchedulerPort: Sendable {
    @discardableResult
    func scheduleOnce(
        after delay: TimeInterval,
        action: @escaping @Sendable () -> Void
    ) -> any SchedulerToken

    @discardableResult
    func scheduleRepeating(
        interval: TimeInterval,
        action: @escaping @Sendable () -> Void
    ) -> any SchedulerToken
}

// MARK: - Settings & Logging Ports

public protocol SettingsStorePort: Sendable {
    func load() -> SettingsSnapshot
    func save(_ snapshot: SettingsSnapshot)
    @discardableResult
    func update(_ mutate: (inout SettingsSnapshot) -> Void) -> SettingsSnapshot
}

public enum MemoryOperation: String, Sendable {
    case aiPrewarm, aiPrompt, aiSessionCreate, aiInference, aiCompactPrompt, aiCompactInference
    case imageDownload, imageDecode
    case threadDetailRequest, channelLogsRequest, memberRequest, socketAuthorization, wapiParse
    case boardOpenFollowUp, boardCloseFollowUp, boardRelayoutFollowUp
    case boardOpen, boardRender, boardClose, bannerShow, bannerUpdate, bannerClose
    case boardFullScreenSettle, boardWindowSettle
}

public protocol LoggerPort: Sendable {
    func log(_ event: LogEvent)
    func beginMemoryMeasurement(_ operation: MemoryOperation) -> (@Sendable () -> Void)?
}

public extension LoggerPort {
    func beginMemoryMeasurement(_ operation: MemoryOperation) -> (@Sendable () -> Void)? { nil }
}

// MARK: - Server & Integration Ports

public protocol ConnectionStatusPort: AnyObject, Sendable {
    var currentStatus: ServerConnectionStatus { get }
    var onStatusChanged: (@Sendable (ServerConnectionStatus) -> Void)? { get set }
}

public struct ChannelTransitionRecord: Equatable, Sendable {
    public let fromChannelId: String?
    public let toChannelId: String

    public init(fromChannelId: String?, toChannelId: String) {
        self.fromChannelId = fromChannelId
        self.toChannelId = toChannelId
    }
}

public enum ReadSyncEvent: Equatable, Sendable {
    case channelRead(channelId: String, observedAt: Date, tenantHost: String? = nil,
                     accountGeneration: UInt64? = nil, readClockGeneration: UInt64? = nil)
    case roomsRead([RoomReadReceipt], tenantHost: String?, accountGeneration: UInt64, replacesDirectory: Bool = false)
    case allRead
    case allReadBefore(Date, tenantHost: String? = nil, accountGeneration: UInt64? = nil, readClockGeneration: UInt64? = nil)
    case channelTransition(ChannelTransitionRecord)
    case unreadCountIncreased(oldCount: Int, newCount: Int)
    case threadsOverviewUnreadDecreased
}

public protocol ThreadReplyWatcherPort: AnyObject {
    var recentNotifications: [DoorayNotification] { get }
    var onNotifications: (@Sendable ([DoorayNotification]) -> Void)? { get set }
    var onThreadsConfirmed: (@Sendable (_ threads: [ThreadIdentity], _ tenantHost: String?, _ accountGeneration: UInt64?) -> Void)? { get set }
    var onMessageChange: (@Sendable (_ change: MessageChange, _ tenantHost: String?, _ accountGeneration: UInt64?) -> Void)? { get set }
    var onThreadReadThrough: (@Sendable (_ channelId: String, _ seq: Int64, _ tenantHost: String?, _ accountGeneration: UInt64?) -> Void)? { get set }

    func start()
    func stop()
    func setDisplaySleeping(_ sleeping: Bool)
    func seedRecentTransitions(_ transitions: [ChannelTransitionRecord], activeChannelId: String?)
    func recordChannelTransition(_ transition: ChannelTransitionRecord, activeChannelId: String?)
    func recordUnreadCountIncreased(activeChannelId: String?)
    func recordUnreadCountIncreased(delta: Int, activeChannelId: String?)
    func recordThreadsOverviewUnreadDecreased()
    func recordChannelRead(channelId: String, at observedAt: Date, tenantHost: String?, accountGeneration: UInt64?,
                           originatingClockGeneration: UInt64?)
    func recordAllRead(before cutoff: Date, tenantHost: String?, accountGeneration: UInt64?, originatingClockGeneration: UInt64?)
    /// Publishes any change to `recentNotifications` before returning so controls can refresh immediately.
    func purgeCachesOnMemoryPressure(critical: Bool)
}

public extension ThreadReplyWatcherPort {
    var recentNotifications: [DoorayNotification] { [] }

    var onMessageChange: (@Sendable (_ change: MessageChange, _ tenantHost: String?, _ accountGeneration: UInt64?) -> Void)? {
        get { nil }
        set {}
    }

    func recordUnreadCountIncreased(delta: Int, activeChannelId: String?) {
        _ = delta
        recordUnreadCountIncreased(activeChannelId: activeChannelId)
    }

    func recordThreadsOverviewUnreadDecreased() {}
    func recordAllRead(before cutoff: Date, tenantHost: String?, accountGeneration: UInt64?, originatingClockGeneration: UInt64?) {}
}

public struct SimulatedChannelRead: Sendable {
    public let tenantHost: String
    public let accountGeneration: UInt64
    public let observedAt: Date
    public let clockGeneration: UInt64

    public init(tenantHost: String, accountGeneration: UInt64, observedAt: Date, clockGeneration: UInt64) {
        self.tenantHost = tenantHost
        self.accountGeneration = accountGeneration
        self.observedAt = observedAt
        self.clockGeneration = clockGeneration
    }
}

public protocol ReadSyncWatcherPort: AnyObject {
    var activeChannelId: String? { get }
    /// A passive check of the account that owns the routing data.
    func isCurrentRoutingAccount(tenantHost: String?, accountGeneration: UInt64?) -> Bool
    var onEvent: (@Sendable (ReadSyncEvent) -> Void)? { get set }

    func start()
    func stop()
    func setDisplaySleeping(_ sleeping: Bool)
    func setLowPowerMode(_ enabled: Bool)
    /// Whether another listed room uses this title, or the room list cannot rule it out.
    func isRoomTitleShared(_ title: String, besides channelId: String?) -> Bool
    /// Returns the account and clock that owned a simulated channel read, if known.
    @discardableResult
    func recordSimulatedRead(channelId: String?) -> SimulatedChannelRead?
    func captureReadClockGeneration() -> UInt64
}

public extension ReadSyncWatcherPort {
    func isCurrentRoutingAccount(tenantHost: String?, accountGeneration: UInt64?) -> Bool { accountGeneration == nil }
    func isRoomTitleShared(_ title: String, besides channelId: String?) -> Bool { false }
}

/// Supplies the messages of ordinary rooms.
public protocol RoomFeedPort: AnyObject {
    /// The latest messages, including those from before the app started.
    var recentNotifications: [DoorayNotification] { get }
    /// Receives new messages as the server recorded them.
    var onNotifications: (@Sendable ([DoorayNotification]) -> Void)? { get set }
    var onMessageChange: (@Sendable (_ change: MessageChange, _ tenantHost: String?, _ accountGeneration: UInt64?) -> Void)? { get set }
}

public struct FocusModeObservation: Sendable {
    public let isActive: Bool
    /// Advances when an active observation ends or the first read confirms Focus is inactive.
    public let deactivationCount: UInt64

    public init(isActive: Bool, deactivationCount: UInt64) {
        self.isActive = isActive
        self.deactivationCount = deactivationCount
    }
}

public protocol FocusModeWatcherPort: AnyObject {
    var focusObservation: FocusModeObservation { get }
    var onFocusStateChanged: (@Sendable (Bool) -> Void)? { get set }
    /// Whether macOS keeps the Focus state from this app.
    var isAccessDenied: Bool { get }

    /// Takes the initial snapshot before returning; change callbacks may arrive later.
    func start()
    func stop()
    /// Refreshes the snapshot before returning; change callbacks may arrive later.
    func refreshFocusState() -> Bool
    func checkNow()
    func checkIfChanged()
    func setDisplaySleeping(_ sleeping: Bool)
    func setSyncEnabled(_ enabled: Bool)
}

public extension FocusModeWatcherPort {
    var isFocusActive: Bool { focusObservation.isActive }
    var isAccessDenied: Bool { false }

    func checkIfChanged() {
        checkNow()
    }
    func setDisplaySleeping(_ sleeping: Bool) {}
    func setSyncEnabled(_ enabled: Bool) {}
}

public protocol DeepLinkResolverPort: Sendable {
    var apiHost: String? { get }
    func buildChannelURL(channelId: String?, memberId: String?) -> URL?
}

public protocol AttachmentEnricherPort: AnyObject {
    func shouldEnrich(_ notification: DoorayNotification) -> Bool
    func enrich(
        notification: DoorayNotification,
        channelId: String,
        completion: @escaping @Sendable (UUID, NotificationAttachment?) -> Void
    )
    func probeLatestAttachment(channelId: String) -> (summary: String, attachment: NotificationAttachment)?
    func purgeCachesOnMemoryPressure(critical: Bool)
}

public protocol MessageSummarizerPort: Sendable {
    var isAvailable: Bool { get }
    var isThrottled: Bool { get }
    var availability: SummarizerAvailability { get }
    func prewarm()
    func summarize(
        card: ChannelCard,
        fingerprint: String,
        completion: @escaping @Sendable (_ cardId: UUID, _ fingerprint: String, _ summary: String?) -> Void
    )
    func summarizeWithOutcome(
        card: ChannelCard,
        fingerprint: String,
        completion: @escaping @Sendable (_ cardId: UUID, _ fingerprint: String, _ outcome: CardSummaryOutcome) -> Void
    )
    func cancelSummary(forCardId cardId: UUID)
    func purgeCachesOnMemoryPressure(critical: Bool)
}

public extension MessageSummarizerPort {
    var isThrottled: Bool { false }

    var availability: SummarizerAvailability {
        isAvailable ? .available : .unsupportedOS
    }

    func prewarm() {}

    func summarizeWithOutcome(
        card: ChannelCard,
        fingerprint: String,
        completion: @escaping @Sendable (_ cardId: UUID, _ fingerprint: String, _ outcome: CardSummaryOutcome) -> Void
    ) {
        summarize(card: card, fingerprint: fingerprint) { cardId, fp, text in
            if let text, let clean = CardSummaryPolicy.sanitizeSummary(text) {
                completion(cardId, fp, .success(CardSummaryResult(text: clean, actionTag: nil)))
            } else {
                completion(cardId, fp, .failed)
            }
        }
    }

    func cancelSummary(forCardId cardId: UUID) {}
}

public protocol LoginItemPort: Sendable {
    var status: LoginItemStatus { get }
    var locationState: LoginItemLocationState { get }
    /// Path to a legacy automatic-start configuration; does not imply a loaded or running job.
    var legacyLaunchAgentPath: String? { get }
    func register() throws
    func unregister() throws
    func openSystemSettingsLoginItems()
}

public protocol AppUpdaterPort: Sendable {
    var currentVersion: String { get }
    /// Current refusal based on where the app is installed and whether its parent directory can be written.
    var inPlaceInstallRefusal: AppUpdateError? { get }
    func checkLatestRelease(
        completion: @escaping @Sendable (Result<AppReleaseInfo?, AppUpdateError>) -> Void
    )
    func installUpdate(
        release: AppReleaseInfo,
        completion: @escaping @Sendable (Result<AppUpdateInstallResult, AppUpdateError>) -> Void
    )
}

public protocol HotKeyPort: AnyObject {
    var onAction: (@Sendable (HotKeyAction) -> Void)? { get set }

    func registerAll()
    func unregisterAll()
}

public protocol WorkspacePort: Sendable {
    func isDoorayMessengerRunning() -> Bool
    func activateDoorayMessenger() -> Bool
    func openURL(_ url: URL) -> Bool
    func accessibilityMotionInput() -> AccessibilityMotionInput
    func playHighPrioritySound()
    func playHighPrioritySound(named soundName: String)
}

public extension WorkspacePort {
    func playHighPrioritySound(named soundName: String) {
        if soundName != "None" && !soundName.isEmpty {
            playHighPrioritySound()
        }
    }
}
