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

package protocol DisplayProfileStorePort: SettingsStorePort {
    func activateDisplayProfile(for displays: [DisplayDescriptor]) -> SettingsSnapshot?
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

public protocol ThreadReplyWatcherPort: AnyObject {
    var recentNotifications: [DoorayNotification] { get }
    var onNotifications: (@Sendable ([DoorayNotification]) -> Void)? { get set }
    var onThreadsConfirmed: (@Sendable (_ threads: [ThreadIdentity], _ tenantHost: String?, _ accountGeneration: UInt64?) -> Void)? { get set }
    var onMessageChange: (@Sendable (_ change: MessageChange, _ tenantHost: String?, _ accountGeneration: UInt64?) -> Void)? { get set }
    var onThreadReadThrough: (@Sendable (_ channelId: String, _ seq: Int64, _ tenantHost: String?, _ accountGeneration: UInt64?) -> Void)? { get set }
    /// The account was just seen reading a thread up to here, whether or not the position is new.
    var onThreadReadObserved: (@Sendable (_ channelId: String, _ seq: Int64, _ tenantHost: String?, _ accountGeneration: UInt64?) -> Void)? { get set }

    func start()
    func stop()
    func setDisplaySleeping(_ sleeping: Bool)
    /// Withholds replies sent before a simulated read that have not arrived yet.
    func recordSimulatedRead(channelId: String, _ read: SimulatedChannelRead)
    func recordSimulatedReadOfAll(at observedAt: Date)
    /// Publishes any change to `recentNotifications` before returning so controls can refresh immediately.
    func purgeCachesOnMemoryPressure(critical: Bool)
}

public extension ThreadReplyWatcherPort {
    var recentNotifications: [DoorayNotification] { [] }

    var onMessageChange: (@Sendable (_ change: MessageChange, _ tenantHost: String?, _ accountGeneration: UInt64?) -> Void)? {
        get { nil }
        set {}
    }

    var onThreadReadObserved: (@Sendable (_ channelId: String, _ seq: Int64, _ tenantHost: String?, _ accountGeneration: UInt64?) -> Void)? {
        get { nil }
        set {}
    }
}

public struct SimulatedChannelRead: Sendable {
    public let tenantHost: String
    public let accountGeneration: UInt64
    public let observedAt: Date

    public init(tenantHost: String, accountGeneration: UInt64, observedAt: Date) {
        self.tenantHost = tenantHost
        self.accountGeneration = accountGeneration
        self.observedAt = observedAt
    }
}

public struct RoomRuleOption: Equatable, Sendable {
    public let key: String
    public let title: String

    public init(key: String, title: String) {
        self.key = key
        self.title = title
    }
}

/// Answers questions about the rooms the server last listed.
public protocol RoomDirectoryPort: AnyObject {
    /// Receives read positions the server confirmed. A full list replaces what earlier lists said.
    var onRoomsRead: (@Sendable (
        _ receipts: [RoomReadReceipt], _ tenantHost: String?, _ accountGeneration: UInt64, _ replacesDirectory: Bool
    ) -> Void)? { get set }

    /// A passive check of the account that owns the routing data.
    func isCurrentRoutingAccount(tenantHost: String?, accountGeneration: UInt64?) -> Bool
    /// The verified account that owns persisted room rules, if currently known.
    var currentRoomRuleAccount: String? { get }
    /// The current account's rooms, keyed by verified identity.
    var ruleRooms: [RoomRuleOption] { get }
    /// A read of a room by the current account at this moment, if that account is confirmed.
    func simulateRead() -> SimulatedChannelRead?
}

public extension RoomDirectoryPort {
    func isCurrentRoutingAccount(tenantHost: String?, accountGeneration: UInt64?) -> Bool { accountGeneration == nil }
    var currentRoomRuleAccount: String? { nil }
    var ruleRooms: [RoomRuleOption] { [] }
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
    /// A matching on-disk startup configuration exists; the job need not be loaded or running.
    var launchAgentConfigured: Bool { get }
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
