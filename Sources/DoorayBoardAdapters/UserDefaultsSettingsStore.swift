import DoorayBoardCore
import Foundation

/// Preserves 100% round-trip compatibility with the legacy 27 UserDefaults keys (ADR-0005).
public final class UserDefaultsSettingsStore: @unchecked Sendable, SettingsStorePort {
    private let defaults: UserDefaults
    private let lock = NSLock()
    private var cliDisplayOverride: String?
    private var isMacOSFocusActive: Bool = false

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func load() -> SettingsSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked()
    }

    public func save(_ snapshot: SettingsSnapshot) {
        lock.lock()
        defer { lock.unlock() }
        saveLocked(snapshot)
    }

    @discardableResult
    public func update(_ mutate: (inout SettingsSnapshot) -> Void) -> SettingsSnapshot {
        lock.lock()
        defer { lock.unlock() }
        let previous = loadLocked()
        var snapshot = previous
        mutate(&snapshot)
        cliDisplayOverride = snapshot.cliDisplayOverride
        isMacOSFocusActive = snapshot.isMacOSFocusActive
        if hasPersistentChanges(from: previous, to: snapshot) {
            saveLocked(snapshot)
        }
        return snapshot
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
        let displayMode = DisplayMode.fromStoredRawValue(defaults.string(forKey: SettingsKey.displayStyle.rawValue))
        let filterMode = defaults.string(forKey: SettingsKey.filterMode.rawValue)
            .flatMap(FilterMode.init(rawValue:)) ?? .priorityAll
        let includeChannelMention = defaults.bool(forKey: SettingsKey.includeChannelMention.rawValue)
        let mentionKeywords = (defaults.stringArray(forKey: SettingsKey.mentionKeywords.rawValue) ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let hiddenChannelTitles = Set(defaults.stringArray(forKey: SettingsKey.mutedTitles.rawValue) ?? [])
        let cachedTitleToChannelId = (defaults.dictionary(forKey: SettingsKey.cachedTitleToChannelId.rawValue) as? [String: String]) ?? [:]
        let doorayMemberId = defaults.string(forKey: SettingsKey.doorayMemberId.rawValue)

        let rawTargetName = defaults.string(forKey: SettingsKey.targetDisplayName.rawValue)
        let targetDisplayName = (rawTargetName?.isEmpty == false) ? rawTargetName : nil

        let targetDisplayId: UInt32? = {
            guard defaults.object(forKey: SettingsKey.targetDisplayId.rawValue) != nil else { return nil }
            let val = defaults.integer(forKey: SettingsKey.targetDisplayId.rawValue)
            return (val > 0 && val <= Int(UInt32.max)) ? UInt32(val) : nil
        }()

        let toastDuration: Double = {
            guard defaults.object(forKey: SettingsKey.toastDuration.rawValue) != nil else { return 6.0 }
            return defaults.double(forKey: SettingsKey.toastDuration.rawValue)
        }()

        let bannerPosition = defaults.string(forKey: SettingsKey.toastPosition.rawValue)
            .flatMap(BannerPosition.init(rawValue:)) ?? .topRight

        let isPaused = defaults.bool(forKey: SettingsKey.isPaused.rawValue)
        let pausedUntil = readOptionalDate(forKey: SettingsKey.pausedUntil.rawValue)
        let quietHoursOption = defaults.string(forKey: SettingsKey.quietHoursOption.rawValue)
            .flatMap(QuietHoursOption.init(rawValue:)) ?? .off
        let quietHoursOverrideUntil = readOptionalDate(forKey: SettingsKey.quietHoursOverrideUntil.rawValue)
        let focusSyncOverrideUntil = readOptionalDate(forKey: SettingsKey.focusSyncOverrideUntil.rawValue)
        let syncWithMacOSFocus = defaults.bool(forKey: SettingsKey.syncWithMacOSFocus.rawValue)

        let fontScale = defaults.string(forKey: SettingsKey.fontScale.rawValue)
            .flatMap(FontScaleOption.init(rawValue:)) ?? .normal
        let backdropOpacity = defaults.string(forKey: SettingsKey.backdropOpacity.rawValue)
            .flatMap(BackdropOpacityOption.init(rawValue:)) ?? .normal
        let autoExpireOption: AutoExpireOption = {
            guard defaults.object(forKey: SettingsKey.autoExpireMinutes.rawValue) != nil else { return .off }
            return AutoExpireOption(rawValue: defaults.integer(forKey: SettingsKey.autoExpireMinutes.rawValue)) ?? .off
        }()
        let keepHighPriorityOnAutoExpire = readBool(forKey: SettingsKey.keepHighPriorityOnAutoExpire.rawValue, defaultValue: true)
        let playSoundOnHighPriority = defaults.bool(forKey: SettingsKey.playSoundOnHighPriority.rawValue)
        let isBoardHidden = defaults.bool(forKey: SettingsKey.isBoardHidden.rawValue)
        let dimStandbyMode = defaults.bool(forKey: SettingsKey.dimStandbyMode.rawValue)
        let hideFromScreenSharing = defaults.bool(forKey: SettingsKey.hideFromScreenSharing.rawValue)
        let enableGlobalHotKeys = readBool(forKey: SettingsKey.enableGlobalHotKeys.rawValue, defaultValue: true)
        let useDeepLinkOnCardClick = readBool(forKey: SettingsKey.useDeepLinkOnCardClick.rawValue, defaultValue: true)
        let enableOnDeviceSummary = readBool(forKey: SettingsKey.enableOnDeviceSummary.rawValue, defaultValue: false)

        return SettingsSnapshot(
            displayMode: displayMode,
            filterMode: filterMode,
            includeChannelMention: includeChannelMention,
            mentionKeywords: mentionKeywords,
            hiddenChannelTitles: hiddenChannelTitles,
            cachedTitleToChannelId: cachedTitleToChannelId,
            doorayMemberId: doorayMemberId,
            targetDisplayName: targetDisplayName,
            targetDisplayId: targetDisplayId,
            toastDuration: toastDuration,
            bannerPosition: bannerPosition,
            isPaused: isPaused,
            pausedUntil: pausedUntil,
            quietHoursOption: quietHoursOption,
            quietHoursOverrideUntil: quietHoursOverrideUntil,
            focusSyncOverrideUntil: focusSyncOverrideUntil,
            syncWithMacOSFocus: syncWithMacOSFocus,
            fontScale: fontScale,
            backdropOpacity: backdropOpacity,
            autoExpireOption: autoExpireOption,
            keepHighPriorityOnAutoExpire: keepHighPriorityOnAutoExpire,
            playSoundOnHighPriority: playSoundOnHighPriority,
            isBoardHidden: isBoardHidden,
            dimStandbyMode: dimStandbyMode,
            hideFromScreenSharing: hideFromScreenSharing,
            enableGlobalHotKeys: enableGlobalHotKeys,
            useDeepLinkOnCardClick: useDeepLinkOnCardClick,
            enableOnDeviceSummary: enableOnDeviceSummary,
            cliDisplayOverride: cliDisplayOverride,
            isMacOSFocusActive: isMacOSFocusActive
        )
    }

    private func saveLocked(_ snapshot: SettingsSnapshot) {
        defaults.set(snapshot.displayMode.rawValue, forKey: SettingsKey.displayStyle.rawValue)
        defaults.set(snapshot.filterMode.rawValue, forKey: SettingsKey.filterMode.rawValue)
        defaults.set(snapshot.includeChannelMention, forKey: SettingsKey.includeChannelMention.rawValue)
        let cleanedKeywords = snapshot.mentionKeywords
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        defaults.set(cleanedKeywords, forKey: SettingsKey.mentionKeywords.rawValue)
        defaults.set(Array(snapshot.hiddenChannelTitles).sorted(), forKey: SettingsKey.mutedTitles.rawValue)
        defaults.set(snapshot.cachedTitleToChannelId, forKey: SettingsKey.cachedTitleToChannelId.rawValue)
        writeOptionalString(snapshot.doorayMemberId, forKey: SettingsKey.doorayMemberId.rawValue)
        writeOptionalString(snapshot.targetDisplayName, forKey: SettingsKey.targetDisplayName.rawValue)

        if let targetId = snapshot.targetDisplayId, targetId > 0 {
            defaults.set(Int(targetId), forKey: SettingsKey.targetDisplayId.rawValue)
        } else {
            defaults.removeObject(forKey: SettingsKey.targetDisplayId.rawValue)
        }

        defaults.set(snapshot.toastDuration, forKey: SettingsKey.toastDuration.rawValue)
        defaults.set(snapshot.bannerPosition.rawValue, forKey: SettingsKey.toastPosition.rawValue)
        defaults.set(snapshot.isPaused, forKey: SettingsKey.isPaused.rawValue)
        writeOptionalDate(snapshot.pausedUntil, forKey: SettingsKey.pausedUntil.rawValue)
        defaults.set(snapshot.quietHoursOption.rawValue, forKey: SettingsKey.quietHoursOption.rawValue)
        writeOptionalDate(snapshot.quietHoursOverrideUntil, forKey: SettingsKey.quietHoursOverrideUntil.rawValue)
        writeOptionalDate(snapshot.focusSyncOverrideUntil, forKey: SettingsKey.focusSyncOverrideUntil.rawValue)
        defaults.set(snapshot.syncWithMacOSFocus, forKey: SettingsKey.syncWithMacOSFocus.rawValue)
        defaults.set(snapshot.fontScale.rawValue, forKey: SettingsKey.fontScale.rawValue)
        defaults.set(snapshot.backdropOpacity.rawValue, forKey: SettingsKey.backdropOpacity.rawValue)
        defaults.set(snapshot.autoExpireOption.rawValue, forKey: SettingsKey.autoExpireMinutes.rawValue)
        defaults.set(snapshot.keepHighPriorityOnAutoExpire, forKey: SettingsKey.keepHighPriorityOnAutoExpire.rawValue)
        defaults.set(snapshot.playSoundOnHighPriority, forKey: SettingsKey.playSoundOnHighPriority.rawValue)
        defaults.set(snapshot.isBoardHidden, forKey: SettingsKey.isBoardHidden.rawValue)
        defaults.set(snapshot.dimStandbyMode, forKey: SettingsKey.dimStandbyMode.rawValue)
        defaults.set(snapshot.hideFromScreenSharing, forKey: SettingsKey.hideFromScreenSharing.rawValue)
        defaults.set(snapshot.enableGlobalHotKeys, forKey: SettingsKey.enableGlobalHotKeys.rawValue)
        defaults.set(snapshot.useDeepLinkOnCardClick, forKey: SettingsKey.useDeepLinkOnCardClick.rawValue)
        defaults.set(snapshot.enableOnDeviceSummary, forKey: SettingsKey.enableOnDeviceSummary.rawValue)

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

    private func writeOptionalString(_ value: String?, forKey key: String) {
        if let value {
            defaults.set(value, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }
}
