import Carbon.HIToolbox
import DoorayBoardCore
import Foundation

public final class GlobalHotKeyManager: @unchecked Sendable, HotKeyPort {
    private static let signature: OSType = 0x4442_484B // 'DBHK'

    private let settingsStore: (any SettingsStorePort)?
    private let logger: (any LoggerPort)?
    private let isScreenLocked: @Sendable () -> Bool

    private final class CallbackBox: @unchecked Sendable {
        weak var manager: GlobalHotKeyManager?
        init(_ manager: GlobalHotKeyManager) { self.manager = manager }
    }

    private let lock = NSLock()
    private var hotKeyRefs: [EventHotKeyRef] = []
    private var eventHandler: EventHandlerRef?
    private var callbackBox: CallbackBox?
    private var _onAction: (@Sendable (HotKeyAction) -> Void)?

    public var onAction: (@Sendable (HotKeyAction) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onAction
        }
        set {
            lock.lock()
            _onAction = newValue
            lock.unlock()
        }
    }

    public init(
        settingsStore: (any SettingsStorePort)? = nil,
        logger: (any LoggerPort)? = nil,
        isScreenLocked: @escaping @Sendable () -> Bool = { false }
    ) {
        self.settingsStore = settingsStore
        self.logger = logger
        self.isScreenLocked = isScreenLocked
    }

    deinit {
        unregisterAll()
    }

    public func registerAll() {
        unregisterAll()

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let box = CallbackBox(self)
        let userData = Unmanaged.passRetained(box).toOpaque()
        var installedHandler: EventHandlerRef?
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, theEvent, userData -> OSStatus in
                guard let userData, let theEvent else { return OSStatus(eventNotHandledErr) }
                var hotKeyID = EventHotKeyID()
                let status = GetEventParameter(
                    theEvent,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard status == noErr, hotKeyID.signature == GlobalHotKeyManager.signature else {
                    return OSStatus(eventNotHandledErr)
                }
                let box = Unmanaged<CallbackBox>.fromOpaque(userData).takeUnretainedValue()
                let id = hotKeyID.id
                DispatchQueue.main.async {
                    box.manager?.handleHotKey(id: id)
                }
                return noErr
            },
            1,
            &eventType,
            userData,
            &installedHandler
        )
        guard installStatus == noErr else {
            Unmanaged.passUnretained(box).release()
            logger?.log("[hotkey] failed to install Carbon event handler: \(installStatus)")
            return
        }

        lock.lock()
        eventHandler = installedHandler
        callbackBox = box
        lock.unlock()

        let modifiers = UInt32(cmdKey | optionKey | controlKey)
        let mappings: [(id: UInt32, keyCode: UInt32)] = [
            (1, UInt32(kVK_ANSI_B)),
            (2, UInt32(kVK_ANSI_P)),
            (3, UInt32(kVK_ANSI_C)),
            (4, UInt32(kVK_ANSI_Z)),
            (5, UInt32(kVK_ANSI_O)),
        ]
        var registeredRefs: [EventHotKeyRef] = []
        for entry in mappings {
            var ref: EventHotKeyRef?
            let hkID = EventHotKeyID(signature: Self.signature, id: entry.id)
            let status = RegisterEventHotKey(
                entry.keyCode,
                modifiers,
                hkID,
                GetApplicationEventTarget(),
                0,
                &ref
            )
            if status == noErr, let ref {
                registeredRefs.append(ref)
            } else {
                logger?.log("[hotkey] could not register hotkey id=\(entry.id) (status=\(status))")
            }
        }
        if registeredRefs.isEmpty {
            unregisterAll()
            logger?.log("[hotkey] no global hotkeys could be registered; removed handler")
            return
        }

        lock.lock()
        hotKeyRefs = registeredRefs
        lock.unlock()
        logger?.log("[hotkey] registered \(registeredRefs.count)/\(mappings.count) global hotkeys (Ctrl+Opt+Cmd+B/P/C/Z/O)")
    }

    public func unregisterAll() {
        lock.lock()
        let refs = hotKeyRefs
        let handler = eventHandler
        let box = callbackBox
        hotKeyRefs.removeAll()
        eventHandler = nil
        callbackBox = nil
        lock.unlock()

        for ref in refs {
            UnregisterEventHotKey(ref)
        }
        if let handler {
            RemoveEventHandler(handler)
            if let box {
                Unmanaged.passUnretained(box).release()
            }
        }
    }

    public func dispatchHotKeyForTesting(id: UInt32) {
        dispatchIfAllowed(id: id, requireRegisteredRefs: false)
    }

    private func handleHotKey(id: UInt32) {
        dispatchIfAllowed(id: id, requireRegisteredRefs: true)
    }

    private func dispatchIfAllowed(id: UInt32, requireRegisteredRefs: Bool) {
        lock.lock()
        let hasRefs = !hotKeyRefs.isEmpty
        let handler = _onAction
        lock.unlock()

        if requireRegisteredRefs && !hasRefs {
            return
        }
        guard !isScreenLocked() else { return }
        if let settingsStore, !settingsStore.load().enableGlobalHotKeys {
            return
        }
        guard let action = Self.action(forHotKeyId: id) else { return }
        handler?(action)
    }

    public static func action(forHotKeyId id: UInt32) -> HotKeyAction? {
        switch id {
        case 1: return .toggleHideBoard
        case 2: return .togglePause
        case 3: return .clearBoard
        case 4: return .undoDismissed
        case 5: return .openTopPriorityRoom
        default: return nil
        }
    }
}
