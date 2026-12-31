import CoreFoundation
import DoorayBoardCore
import Foundation

public final class UserDefaultsSettingsStore: @unchecked Sendable, DisplayProfileStorePort {
    private static let profilesKey = "displayProfilesV1"
    private static let legacyProfileKey = "@legacy"
    private static let knownThreadsKey = "knownThreads"
    private let defaults: UserDefaults
    private let lock = NSRecursiveLock()
    private var cachedSnapshot: SettingsSnapshot?
    private var changeObserver: NSObjectProtocol?
    private var isApplyingInternalWrite = false
    private var cliDisplayOverride: String?
    private var isMacOSFocusActive: Bool = false
    private var activeDisplayProfileKey: String?
    private var isDisplayProfileSuspended = false

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.changeObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: defaults,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.lock.lock()
            if !self.isApplyingInternalWrite {
                self.cachedSnapshot = nil
            }
            self.lock.unlock()
        }
    }

    deinit {
        if let changeObserver {
            NotificationCenter.default.removeObserver(changeObserver)
        }
    }

    public func load() -> SettingsSnapshot {
        lock.lock()
        defer { lock.unlock() }
        if var cached = cachedSnapshot {
            cached.cliDisplayOverride = cliDisplayOverride
            cached.isMacOSFocusActive = isMacOSFocusActive
            return cached
        }
        let loaded = loadLocked()
        cachedSnapshot = loaded
        return loaded
    }

    public func save(_ snapshot: SettingsSnapshot) {
        lock.lock()
        defer { lock.unlock() }
        var normalized = snapshot
        if isDisplayProfileSuspended {
            Self.copyDisplaySettings(from: cachedSnapshot ?? loadLocked(), to: &normalized)
        }
        normalize(&normalized, previous: nil)
        saveLocked(normalized, previous: nil)
        cachedSnapshot = normalized
    }

    @discardableResult
    public func update(_ mutate: (inout SettingsSnapshot) -> Void) -> SettingsSnapshot {
        lock.lock()
        defer { lock.unlock() }
        var previous: SettingsSnapshot
        if var cached = cachedSnapshot {
            cached.cliDisplayOverride = cliDisplayOverride
            cached.isMacOSFocusActive = isMacOSFocusActive
            previous = cached
        } else {
            previous = loadLocked()
        }
        var snapshot = previous
        mutate(&snapshot)
        // Flat settings are also the source of the next profile write. Never
        // replace the chosen screen or geometry with a partial observation.
        if isDisplayProfileSuspended { Self.copyDisplaySettings(from: previous, to: &snapshot) }
        normalize(&snapshot, previous: previous)
        cliDisplayOverride = snapshot.cliDisplayOverride
        isMacOSFocusActive = snapshot.isMacOSFocusActive
        if hasPersistentChanges(from: previous, to: snapshot) {
            saveLocked(snapshot, previous: previous)
        }
        cachedSnapshot = snapshot
        return snapshot
    }

    package func activateDisplayProfile(for displays: [DisplayDescriptor]) -> SettingsSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        guard let key = ScreenMatcher.configurationKey(for: displays),
              let target = ScreenMatcher.defaultDisplay(from: displays) else {
            isDisplayProfileSuspended = true
            return nil
        }
        isDisplayProfileSuspended = false
        guard key != activeDisplayProfileKey else { return nil }

        let current = loadLocked()
        var profiles = defaults.dictionary(forKey: Self.profilesKey) ?? [:]
        var restored = current
        let existing = profiles[key] as? [String: Any]
        if let existing, Self.isUsableDisplayProfile(existing) {
            Self.readDisplaySettings(into: &restored) { existing[$0] }
        } else {
            Self.readDisplaySettings(into: &restored) { _ in nil }
            restored.displayMode = displays.count == 1 ? .banner : .dedicatedBoard
            restored.targetDisplayName = target.name
            restored.targetDisplayId = target.displayId
            restored.targetDisplayUUID = target.uuid

            if defaults.object(forKey: Self.profilesKey) == nil {
                let legacy = Self.displayFields.reduce(into: [String: Any]()) { record, field in
                    record[field.key] = defaults.object(forKey: field.key)
                }
                if !legacy.isEmpty { profiles[Self.legacyProfileKey] = legacy }
            }
            if let legacy = profiles[Self.legacyProfileKey] as? [String: Any] {
                let name = Self.nonEmptyString(legacy[SettingsKey.targetDisplayName.rawValue])
                let id = Self.displayID(legacy[SettingsKey.targetDisplayId.rawValue])
                let uuid = Self.nonEmptyString(legacy[SettingsKey.targetDisplayUUID.rawValue])
                let hasTarget = name != nil || id != nil || uuid != nil
                let matched = hasTarget ? ScreenMatcher.resolveTargetDisplay(
                    named: name, preferredDisplayId: id, preferredDisplayUUID: uuid, in: displays
                ) : target
                if let matched {
                    let defaultMode = restored.displayMode
                    Self.readDisplaySettings(into: &restored) { legacy[$0] }
                    restored.displayMode = Self.displayMode(legacy[SettingsKey.displayStyle.rawValue]) ?? defaultMode
                    if name == nil && id == nil {
                        restored.targetDisplayName = matched.name
                        restored.targetDisplayId = matched.displayId
                        restored.targetDisplayUUID = matched.uuid
                    }
                    profiles.removeValue(forKey: Self.legacyProfileKey)
                }
            }
        }

        activeDisplayProfileKey = key
        saveLocked(restored, previous: current, activatingProfiles: profiles)
        cachedSnapshot = restored
        return restored
    }

    // The cache and the next process must see exactly the same rules.
    private func normalize(_ snapshot: inout SettingsSnapshot, previous: SettingsSnapshot?) {
        func keywords(_ values: [String]) -> [String] {
            values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        if snapshot.boardWindowFrame == nil { snapshot.boardWindowReferenceVisibleFrame = nil }
        if previous?.mentionKeywords != snapshot.mentionKeywords {
            snapshot.mentionKeywords = keywords(snapshot.mentionKeywords)
        }
        if previous?.mutedKeywords != snapshot.mutedKeywords {
            snapshot.mutedKeywords = keywords(snapshot.mutedKeywords)
        }
        if previous?.hiddenChannelIds != snapshot.hiddenChannelIds {
            snapshot.hiddenChannelIds = snapshot.hiddenChannelIds.filter(RoomRuleTarget.isValidConversationKey)
        }
        if previous?.mutedUntilByChannelId != snapshot.mutedUntilByChannelId {
            snapshot.mutedUntilByChannelId = snapshot.mutedUntilByChannelId.filter {
                RoomRuleTarget.isValidConversationKey($0.key) && $0.value.timeIntervalSince1970.isFinite
                    && $0.value.timeIntervalSince1970 > 0
            }
        }
        if previous?.vipChannelIds != snapshot.vipChannelIds {
            snapshot.vipChannelIds = snapshot.vipChannelIds.filter(RoomRuleTarget.isValidConversationKey)
        }
    }

    private func hasPersistentChanges(from old: SettingsSnapshot, to new: SettingsSnapshot) -> Bool {
        var lhs = old
        lhs.cliDisplayOverride = nil
        lhs.isMacOSFocusActive = false
        var rhs = new
        rhs.cliDisplayOverride = nil
        rhs.isMacOSFocusActive = false
        return lhs != rhs
    }

    private func loadLocked() -> SettingsSnapshot {
        let filterMode = defaults.string(forKey: SettingsKey.filterMode.rawValue)
            .flatMap(FilterMode.init(rawValue:)) ?? .priorityAll
        let includeChannelMention = defaults.bool(forKey: SettingsKey.includeChannelMention.rawValue)
        let mentionKeywords = (defaults.stringArray(forKey: SettingsKey.mentionKeywords.rawValue) ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        func loadTemporaryMutes() -> [String: Date] {
            guard let rawDict = defaults.dictionary(forKey: SettingsKey.mutedUntilByChannelId.rawValue) else {
                return [:]
            }
            var parsed: [String: Date] = [:]
            for (key, rawVal) in rawDict where RoomRuleTarget.isValidConversationKey(key) {
                if let num = rawVal as? NSNumber {
                    let ts = num.doubleValue
                    if ts.isFinite, ts > 0 {
                        parsed[key] = Date(timeIntervalSince1970: ts)
                    }
                }
            }
            return parsed
        }
        let doorayMemberId = defaults.string(forKey: SettingsKey.doorayMemberId.rawValue)

        let isPaused = defaults.bool(forKey: SettingsKey.isPaused.rawValue)
        let pausedUntil = readOptionalDate(forKey: SettingsKey.pausedUntil.rawValue)
        let quietHoursOption = defaults.string(forKey: SettingsKey.quietHoursOption.rawValue)
            .flatMap(QuietHoursOption.init(rawValue:)) ?? .off
        let quietHoursOverrideUntil = readOptionalDate(forKey: SettingsKey.quietHoursOverrideUntil.rawValue)
        let focusSyncOverrideUntil = readOptionalDate(forKey: SettingsKey.focusSyncOverrideUntil.rawValue)
        let syncWithMacOSFocus = defaults.bool(forKey: SettingsKey.syncWithMacOSFocus.rawValue)

        let autoExpireOption: AutoExpireOption = {
            guard defaults.object(forKey: SettingsKey.autoExpireMinutes.rawValue) != nil else { return .off }
            return AutoExpireOption(rawValue: defaults.integer(forKey: SettingsKey.autoExpireMinutes.rawValue)) ?? .off
        }()
        let keepHighPriorityOnAutoExpire = readBool(forKey: SettingsKey.keepHighPriorityOnAutoExpire.rawValue, defaultValue: true)
        let playSoundOnHighPriority = defaults.bool(forKey: SettingsKey.playSoundOnHighPriority.rawValue)
        let isBoardHidden = defaults.bool(forKey: SettingsKey.isBoardHidden.rawValue)
        let hideFromScreenSharing = defaults.bool(forKey: SettingsKey.hideFromScreenSharing.rawValue)
        let enableGlobalHotKeys = readBool(forKey: SettingsKey.enableGlobalHotKeys.rawValue, defaultValue: true)
        let useDeepLinkOnCardClick = readBool(forKey: SettingsKey.useDeepLinkOnCardClick.rawValue, defaultValue: true)
        let enableOnDeviceSummary = readBool(forKey: SettingsKey.enableOnDeviceSummary.rawValue, defaultValue: true)
        let vipChannelIds = Set((defaults.stringArray(forKey: SettingsKey.vipChannelIds.rawValue) ?? [])
            .filter(RoomRuleTarget.isValidConversationKey))
        let privacyModeEnabled = defaults.bool(forKey: SettingsKey.privacyModeEnabled.rawValue)
        let mutedKeywords = (defaults.stringArray(forKey: SettingsKey.mutedKeywords.rawValue) ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let alertSoundName = defaults.string(forKey: SettingsKey.alertSoundName.rawValue) ?? "Glass"
        let customQuietStartMinute = defaults.object(forKey: SettingsKey.customQuietStartMinute.rawValue) as? Int ?? (19 * 60)
        let customQuietEndMinute = defaults.object(forKey: SettingsKey.customQuietEndMinute.rawValue) as? Int ?? (9 * 60)
        let customQuietWeekdaysOnly = defaults.bool(forKey: SettingsKey.customQuietWeekdaysOnly.rawValue)

        var snapshot = SettingsSnapshot(
            filterMode: filterMode,
            includeChannelMention: includeChannelMention,
            mentionKeywords: mentionKeywords,
            hiddenChannelIds: Set((defaults.stringArray(forKey: SettingsKey.mutedChannelIds.rawValue) ?? [])
                .filter(RoomRuleTarget.isValidConversationKey)),
            mutedUntilByChannelId: loadTemporaryMutes(),
            doorayMemberId: doorayMemberId,
            isPaused: isPaused,
            pausedUntil: pausedUntil,
            quietHoursOption: quietHoursOption,
            quietHoursOverrideUntil: quietHoursOverrideUntil,
            focusSyncOverrideUntil: focusSyncOverrideUntil,
            syncWithMacOSFocus: syncWithMacOSFocus,
            autoExpireOption: autoExpireOption,
            keepHighPriorityOnAutoExpire: keepHighPriorityOnAutoExpire,
            playSoundOnHighPriority: playSoundOnHighPriority,
            isBoardHidden: isBoardHidden,
            hideFromScreenSharing: hideFromScreenSharing,
            enableGlobalHotKeys: enableGlobalHotKeys,
            useDeepLinkOnCardClick: useDeepLinkOnCardClick,
            enableOnDeviceSummary: enableOnDeviceSummary,
            vipChannelIds: vipChannelIds,
            privacyModeEnabled: privacyModeEnabled,
            mutedKeywords: mutedKeywords,
            alertSoundName: alertSoundName,
            customQuietStartMinute: customQuietStartMinute,
            customQuietEndMinute: customQuietEndMinute,
            customQuietWeekdaysOnly: customQuietWeekdaysOnly,
            cliDisplayOverride: cliDisplayOverride,
            isMacOSFocusActive: isMacOSFocusActive
        )
        Self.readDisplaySettings(into: &snapshot, valueForKey: defaults.object(forKey:))
        if let encoded = defaults.dictionary(forKey: Self.knownThreadsKey),
           let account = encoded["accountDiscriminator"] as? String {
            snapshot.knownThreads = KnownThreads(
                accountDiscriminator: account, activityById: encoded["activityById"] as? [String: Date] ?? [:]
            )
        }
        return snapshot
    }

    private func saveLocked(
        _ snapshot: SettingsSnapshot, previous: SettingsSnapshot?, activatingProfiles: [String: Any]? = nil
    ) {
        let profileKey = isDisplayProfileSuspended ? nil : activeDisplayProfileKey
        let profilePrevious = profileKey == nil ? nil : (previous ?? cachedSnapshot ?? loadLocked())
        isApplyingInternalWrite = true
        defer { isApplyingInternalWrite = false }

        if !isDisplayProfileSuspended {
            for field in Self.displayFields where previous.map({ field.differs($0, snapshot) }) ?? true {
                defaults.set(field.encode(snapshot), forKey: field.key)
            }
        }
        if let profileKey, let profilePrevious,
           activatingProfiles != nil || Self.displayFields.contains(where: { $0.differs(profilePrevious, snapshot) }) {
            var profiles = activatingProfiles ?? defaults.dictionary(forKey: Self.profilesKey) ?? [:]
            profiles[profileKey] = Self.displayFields.reduce(into: [String: Any]()) { record, field in
                record[field.key] = field.encode(snapshot)
            }
            defaults.set(profiles, forKey: Self.profilesKey)
        }
        if previous == nil || previous?.filterMode != snapshot.filterMode {
            defaults.set(snapshot.filterMode.rawValue, forKey: SettingsKey.filterMode.rawValue)
        }
        if previous == nil || previous?.includeChannelMention != snapshot.includeChannelMention {
            defaults.set(snapshot.includeChannelMention, forKey: SettingsKey.includeChannelMention.rawValue)
        }
        if previous?.mentionKeywords != snapshot.mentionKeywords {
            defaults.set(snapshot.mentionKeywords, forKey: SettingsKey.mentionKeywords.rawValue)
        }
        if previous == nil || previous?.hiddenChannelIds != snapshot.hiddenChannelIds {
            defaults.set(snapshot.hiddenChannelIds.sorted(),
                         forKey: SettingsKey.mutedChannelIds.rawValue)
        }
        if previous == nil || previous?.mutedUntilByChannelId != snapshot.mutedUntilByChannelId {
            let encoded = snapshot.mutedUntilByChannelId.mapValues { $0.timeIntervalSince1970 }
            defaults.set(encoded, forKey: SettingsKey.mutedUntilByChannelId.rawValue)
        }
        if previous == nil || previous?.knownThreads != snapshot.knownThreads {
            if let threads = snapshot.knownThreads {
                defaults.set(["accountDiscriminator": threads.accountDiscriminator, "activityById": threads.activityById] as [String: Any],
                             forKey: Self.knownThreadsKey)
            } else {
                defaults.removeObject(forKey: Self.knownThreadsKey)
            }
        }
        if previous == nil || previous?.doorayMemberId != snapshot.doorayMemberId {
            writeOptionalString(snapshot.doorayMemberId, forKey: SettingsKey.doorayMemberId.rawValue)
        }
        if previous == nil || previous?.isPaused != snapshot.isPaused {
            defaults.set(snapshot.isPaused, forKey: SettingsKey.isPaused.rawValue)
        }
        if previous == nil || previous?.pausedUntil != snapshot.pausedUntil {
            writeOptionalDate(snapshot.pausedUntil, forKey: SettingsKey.pausedUntil.rawValue)
        }
        if previous == nil || previous?.quietHoursOption != snapshot.quietHoursOption {
            defaults.set(snapshot.quietHoursOption.rawValue, forKey: SettingsKey.quietHoursOption.rawValue)
        }
        if previous == nil || previous?.quietHoursOverrideUntil != snapshot.quietHoursOverrideUntil {
            writeOptionalDate(snapshot.quietHoursOverrideUntil, forKey: SettingsKey.quietHoursOverrideUntil.rawValue)
        }
        if previous == nil || previous?.focusSyncOverrideUntil != snapshot.focusSyncOverrideUntil {
            writeOptionalDate(snapshot.focusSyncOverrideUntil, forKey: SettingsKey.focusSyncOverrideUntil.rawValue)
        }
        if previous == nil || previous?.syncWithMacOSFocus != snapshot.syncWithMacOSFocus {
            defaults.set(snapshot.syncWithMacOSFocus, forKey: SettingsKey.syncWithMacOSFocus.rawValue)
        }
        if previous == nil || previous?.autoExpireOption != snapshot.autoExpireOption {
            defaults.set(snapshot.autoExpireOption.rawValue, forKey: SettingsKey.autoExpireMinutes.rawValue)
        }
        if previous == nil || previous?.keepHighPriorityOnAutoExpire != snapshot.keepHighPriorityOnAutoExpire {
            defaults.set(snapshot.keepHighPriorityOnAutoExpire, forKey: SettingsKey.keepHighPriorityOnAutoExpire.rawValue)
        }
        if previous == nil || previous?.playSoundOnHighPriority != snapshot.playSoundOnHighPriority {
            defaults.set(snapshot.playSoundOnHighPriority, forKey: SettingsKey.playSoundOnHighPriority.rawValue)
        }
        if previous == nil || previous?.isBoardHidden != snapshot.isBoardHidden {
            defaults.set(snapshot.isBoardHidden, forKey: SettingsKey.isBoardHidden.rawValue)
        }
        if previous == nil || previous?.hideFromScreenSharing != snapshot.hideFromScreenSharing {
            defaults.set(snapshot.hideFromScreenSharing, forKey: SettingsKey.hideFromScreenSharing.rawValue)
        }
        if previous == nil || previous?.enableGlobalHotKeys != snapshot.enableGlobalHotKeys {
            defaults.set(snapshot.enableGlobalHotKeys, forKey: SettingsKey.enableGlobalHotKeys.rawValue)
        }
        if previous == nil || previous?.useDeepLinkOnCardClick != snapshot.useDeepLinkOnCardClick {
            defaults.set(snapshot.useDeepLinkOnCardClick, forKey: SettingsKey.useDeepLinkOnCardClick.rawValue)
        }
        if previous == nil || previous?.enableOnDeviceSummary != snapshot.enableOnDeviceSummary {
            defaults.set(snapshot.enableOnDeviceSummary, forKey: SettingsKey.enableOnDeviceSummary.rawValue)
        }
        if previous == nil || previous?.vipChannelIds != snapshot.vipChannelIds {
            defaults.set(snapshot.vipChannelIds.sorted(),
                         forKey: SettingsKey.vipChannelIds.rawValue)
        }
        if previous == nil || previous?.privacyModeEnabled != snapshot.privacyModeEnabled {
            defaults.set(snapshot.privacyModeEnabled, forKey: SettingsKey.privacyModeEnabled.rawValue)
        }
        if previous == nil || previous?.mutedKeywords != snapshot.mutedKeywords {
            defaults.set(snapshot.mutedKeywords, forKey: SettingsKey.mutedKeywords.rawValue)
        }
        if previous == nil || previous?.alertSoundName != snapshot.alertSoundName {
            defaults.set(snapshot.alertSoundName, forKey: SettingsKey.alertSoundName.rawValue)
        }
        if previous == nil || previous?.customQuietStartMinute != snapshot.customQuietStartMinute {
            defaults.set(snapshot.customQuietStartMinute, forKey: SettingsKey.customQuietStartMinute.rawValue)
        }
        if previous == nil || previous?.customQuietEndMinute != snapshot.customQuietEndMinute {
            defaults.set(snapshot.customQuietEndMinute, forKey: SettingsKey.customQuietEndMinute.rawValue)
        }
        if previous == nil || previous?.customQuietWeekdaysOnly != snapshot.customQuietWeekdaysOnly {
            defaults.set(snapshot.customQuietWeekdaysOnly, forKey: SettingsKey.customQuietWeekdaysOnly.rawValue)
        }
        cliDisplayOverride = snapshot.cliDisplayOverride
        isMacOSFocusActive = snapshot.isMacOSFocusActive
    }

    private func readBool(forKey key: String, defaultValue: Bool) -> Bool {
        if defaults.object(forKey: key) == nil {
            return defaultValue
        }
        return defaults.bool(forKey: key)
    }

    private func readOptionalDate(forKey key: String) -> Date? {
        let ts = defaults.double(forKey: key)
        return ts > 0 ? Date(timeIntervalSince1970: ts) : nil
    }

    private func writeOptionalDate(_ date: Date?, forKey key: String) {
        if let date {
            defaults.set(date.timeIntervalSince1970, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    private struct DisplayField: Sendable {
        let key: String
        let decode: @Sendable (inout SettingsSnapshot, Any?) -> Void
        let encode: @Sendable (SettingsSnapshot) -> Any?
        let copy: @Sendable (SettingsSnapshot, inout SettingsSnapshot) -> Void
        let differs: @Sendable (SettingsSnapshot, SettingsSnapshot) -> Bool

        init<Value: Equatable & Sendable>(
            _ key: SettingsKey, _ path: WritableKeyPath<SettingsSnapshot, Value> & Sendable,
            decode: @escaping @Sendable (Any?) -> Value?, encode: @escaping @Sendable (Value) -> Any?
        ) {
            self.key = key.rawValue
            let fallback = SettingsSnapshot()[keyPath: path]
            self.decode = { snapshot, raw in snapshot[keyPath: path] = decode(raw) ?? fallback }
            self.encode = { encode($0[keyPath: path]) }
            self.copy = { source, target in target[keyPath: path] = source[keyPath: path] }
            self.differs = { $0[keyPath: path] != $1[keyPath: path] }
        }

        init<Value: RawRepresentable & Equatable & Sendable>(
            _ key: SettingsKey, _ path: WritableKeyPath<SettingsSnapshot, Value> & Sendable
        ) where Value.RawValue == String {
            self.init(key, path, decode: { ($0 as? String).flatMap(Value.init(rawValue:)) }, encode: { $0.rawValue })
        }

        init(_ key: SettingsKey, _ path: WritableKeyPath<SettingsSnapshot, Bool> & Sendable) {
            self.init(key, path, decode: {
                guard let value = $0 as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
                return value.boolValue
            }, encode: { $0 })
        }

        init(_ key: SettingsKey, _ path: WritableKeyPath<SettingsSnapshot, String?> & Sendable) {
            self.init(key, path, decode: { .some(UserDefaultsSettingsStore.nonEmptyString($0)) }, encode: { $0 })
        }

        init(_ key: SettingsKey, _ path: WritableKeyPath<SettingsSnapshot, DisplayRect?> & Sendable) {
            self.init(key, path, decode: { .some(UserDefaultsSettingsStore.readOptionalRect($0)) }, encode: {
                $0.map { [$0.x, $0.y, $0.width, $0.height] }
            })
        }
    }

    private static let displayFields: [DisplayField] = [
        DisplayField(.targetDisplayName, \.targetDisplayName),
        DisplayField(.targetDisplayId, \.targetDisplayId, decode: { .some(displayID($0)) }, encode: {
            guard let id = $0, id > 0 else { return nil }
            return Int(id)
        }),
        DisplayField(.targetDisplayUUID, \.targetDisplayUUID),
        DisplayField(.displayStyle, \.displayMode),
        DisplayField(.boardPlacement, \.boardPlacement),
        DisplayField(.boardWindowAlwaysOnTop, \.boardWindowAlwaysOnTop),
        DisplayField(.boardWindowFrame, \.boardWindowFrame),
        DisplayField(.boardWindowReferenceVisibleFrame, \.boardWindowReferenceVisibleFrame),
        DisplayField(.fontScalePercent, \.fontScalePercent, decode: { number($0).map(FontScale.normalized) }, encode: { $0 }),
        DisplayField(.backdropOpacity, \.backdropOpacity),
        DisplayField(.dimStandbyMode, \.dimStandbyMode),
        DisplayField(.toastPosition, \.bannerPosition),
        DisplayField(.toastDuration, \.toastDuration, decode: {
            guard let duration = number($0), duration.isFinite, duration >= 0 else { return nil }
            return duration
        }, encode: { $0 }),
    ]

    private static func nonEmptyString(_ raw: Any?) -> String? {
        guard let value = raw as? String, !value.isEmpty else { return nil }
        return value
    }

    private static func number(_ raw: Any?) -> Double? {
        guard let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
        return value.doubleValue
    }

    private static func displayID(_ raw: Any?) -> UInt32? {
        guard let value = number(raw), let id = UInt32(exactly: value), id > 0 else { return nil }
        return id
    }

    private static func readOptionalRect(_ raw: Any?) -> DisplayRect? {
        guard let values = raw as? [Any], values.count == 4,
              let x = number(values[0]), x.isFinite, let y = number(values[1]), y.isFinite,
              let w = number(values[2]), w.isFinite, w > 0, let h = number(values[3]), h.isFinite, h > 0 else { return nil }
        return DisplayRect(x: x, y: y, width: w, height: h)
    }

    private static func readDisplaySettings(into snapshot: inout SettingsSnapshot, valueForKey: (String) -> Any?) {
        for field in displayFields { field.decode(&snapshot, valueForKey(field.key)) }
        if snapshot.boardWindowFrame == nil { snapshot.boardWindowReferenceVisibleFrame = nil }
    }

    private static func copyDisplaySettings(from source: SettingsSnapshot, to snapshot: inout SettingsSnapshot) {
        for field in displayFields { field.copy(source, &snapshot) }
    }

    private static func displayMode(_ raw: Any?) -> DisplayMode? {
        (raw as? String).flatMap(DisplayMode.init(rawValue:))
    }

    private static func isUsableDisplayProfile(_ record: [String: Any]) -> Bool {
        guard displayMode(record[SettingsKey.displayStyle.rawValue]) != nil else { return false }
        return nonEmptyString(record[SettingsKey.targetDisplayName.rawValue]) != nil
            || displayID(record[SettingsKey.targetDisplayId.rawValue]) != nil
    }

    private func writeOptionalString(_ value: String?, forKey key: String) {
        if let value {
            defaults.set(value, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }
}
