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
    case notificationDB, threadDetailRequest, channelLogsRequest, memberRequest, socketAuthorization, wapiParse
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

// MARK: - OS Watcher & Integration Ports

public enum NotificationFeedEvent: Equatable, Sendable {
    case notifications([DoorayNotification])
    case statusChanged(WatcherStatus)
}

public protocol NotificationWatcherPort: AnyObject {
    var currentStatus: WatcherStatus { get }
    var latestNotification: DoorayNotification? { get }
    var recentNotifications: [DoorayNotification] { get }
    var onEvent: (@Sendable (NotificationFeedEvent) -> Void)? { get set }

    func start()
    func stop()
    func setDisplaySleeping(_ sleeping: Bool)
    func setLowPowerMode(_ enabled: Bool)
}

public extension NotificationWatcherPort {
    var recentNotifications: [DoorayNotification] {
        latestNotification.map { [$0] } ?? []
    }
}

public struct ChannelTransitionRecord: Equatable, Sendable {
    public let fromChannelId: String?
    public let toChannelId: String
    public let fromTitle: String?
    public let toKnownTitles: Set<String>

    public init(
        fromChannelId: String?,
        toChannelId: String,
        fromTitle: String?,
        toKnownTitles: Set<String>
    ) {
        self.fromChannelId = fromChannelId
        self.toChannelId = toChannelId
        self.fromTitle = fromTitle
        self.toKnownTitles = toKnownTitles
    }
}

public enum ReadSyncEvent: Equatable, Sendable {
    case channelMappingDiscovered(title: String, channelId: String, tenantHost: String? = nil, accountGeneration: UInt64? = nil)
    case channelRead(channelId: String, knownTitles: Set<String>, observedAt: Date, tenantHost: String? = nil,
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
    var onDeliveryMatched: (@Sendable (DoorayNotification, UUID) -> Void)? { get set }
    var onThreadRead: (@Sendable (_ channelId: String, _ seq: Int64, _ knownTitles: Set<String>, _ unsequencedCutoff: Date, _ tenantHost: String?, _ accountGeneration: UInt64?) -> Void)? { get set }
    var onMessageChange: (@Sendable (_ change: MessageChange, _ tenantHost: String?, _ accountGeneration: UInt64?) -> Void)? { get set }
    var onThreadReadThrough: (@Sendable (_ channelId: String, _ seq: Int64, _ tenantHost: String?, _ accountGeneration: UInt64?) -> Void)? { get set }

    func start()
    func stop()
    func setDisplaySleeping(_ sleeping: Bool)
    func setLowPowerMode(_ enabled: Bool)
    func seedRecentTransitions(_ transitions: [ChannelTransitionRecord], activeChannelId: String?)
    func recordChannelTransition(_ transition: ChannelTransitionRecord, activeChannelId: String?)
    func recordUnreadCountIncreased(activeChannelId: String?)
    func recordUnreadCountIncreased(delta: Int, activeChannelId: String?)
    func recordThreadsOverviewUnreadDecreased()
    func recordOSNotificationDelivered(_ notification: DoorayNotification)
    func recordChannelRead(channelId: String, at observedAt: Date, tenantHost: String?, accountGeneration: UInt64?,
                           originatingClockGeneration: UInt64?)
    func recordAllRead(before cutoff: Date, tenantHost: String?, accountGeneration: UInt64?, originatingClockGeneration: UInt64?)
    /// Publishes any change to `recentNotifications` before returning so controls can refresh immediately.
    func purgeCachesOnMemoryPressure(critical: Bool)
}

public extension ThreadReplyWatcherPort {
    var recentNotifications: [DoorayNotification] { [] }

    var onThreadRead: (@Sendable (_ channelId: String, _ seq: Int64, _ knownTitles: Set<String>, _ unsequencedCutoff: Date, _ tenantHost: String?, _ accountGeneration: UInt64?) -> Void)? {
        get { nil }
        set {}
    }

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
    /// The watcher validates title mappings against the current account, including cache hits.
    var ownsTitleMappingCache: Bool { get }
    /// A passive check of the account that owns the routing data.
    func isCurrentRoutingAccount(tenantHost: String?, accountGeneration: UInt64?) -> Bool
    var onEvent: (@Sendable (ReadSyncEvent) -> Void)? { get set }

    func start()
    func stop()
    func setDisplaySleeping(_ sleeping: Bool)
    func setLowPowerMode(_ enabled: Bool)
    func lookupChannelId(forTitle title: String) -> String?
    func isTitleMappingAmbiguous(_ title: String) -> Bool
    func isAlreadyRead(channelId: String?, title: String, deliveredDate: Date, tenantHost: String?, accountGeneration: UInt64?) -> Bool
    /// Checks local room and all-read records without using server cutoffs for unsequenced deliveries.
    func isAlreadyReadLocally(channelId: String, deliveredDate: Date, tenantHost: String?, accountGeneration: UInt64?) -> Bool
    /// Checks explicit local channel reads and all-read records, not automatic room evidence.
    func isAlreadyReadInVerifiedThread(channelId: String, deliveredDate: Date, tenantHost: String?, accountGeneration: UInt64?) -> Bool
    /// Returns the account and clock that owned a simulated channel read, if known.
    @discardableResult
    func recordSimulatedRead(channelId: String?) -> SimulatedChannelRead?
    func captureReadClockGeneration() -> UInt64
}

public extension ReadSyncWatcherPort {
    func isCurrentRoutingAccount(tenantHost: String?, accountGeneration: UInt64?) -> Bool { accountGeneration == nil }
    func isTitleMappingAmbiguous(_ title: String) -> Bool { false }
    func isAlreadyReadLocally(channelId: String, deliveredDate: Date, tenantHost: String?, accountGeneration: UInt64?) -> Bool {
        false
    }
    func isAlreadyReadInVerifiedThread(channelId: String, deliveredDate: Date, tenantHost: String?, accountGeneration: UInt64?) -> Bool {
        // Without separate channel evidence, only a global read can cover a verified thread.
        isAlreadyRead(channelId: nil, title: "", deliveredDate: deliveredDate,
                      tenantHost: tenantHost, accountGeneration: accountGeneration)
    }
    var ownsTitleMappingCache: Bool { false }
}

/// Supplies the messages of ordinary rooms, and the message behind an OS delivery that carries no room ID.
public protocol RoomFeedPort: AnyObject {
    /// Receives new messages as the server recorded them.
    var onNotifications: (@Sendable ([DoorayNotification]) -> Void)? { get set }
    /// Receives the message as the server recorded it, and the ID of the delivery it identifies.
    var onResolved: (@Sendable (DoorayNotification, UUID) -> Void)? { get set }
    var onMessageChange: (@Sendable (_ change: MessageChange, _ tenantHost: String?, _ accountGeneration: UInt64?) -> Void)? { get set }
    func resolve(_ delivery: DoorayNotification)
}

/// Recognizes macOS notifications of messages the server already supplied.
public protocol DeliveryPairingPort: AnyObject, Sendable {
    /// Returns the delivery with the identity of the message it announces, or unchanged if none is known yet.
    func identify(_ delivery: DoorayNotification) -> DoorayNotification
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
