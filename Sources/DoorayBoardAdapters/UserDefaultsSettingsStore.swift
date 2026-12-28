import DoorayBoardCore
import Foundation

/// Preserves 100% round-trip compatibility with the legacy 27 UserDefaults keys (ADR-0005).
public final class UserDefaultsSettingsStore: @unchecked Sendable, SettingsStorePort {
    private static let titleMappingScopeKey = "cachedTitleMappingScope"
    private static let knownThreadsKey = "knownThreads"
    private static let serverOnlyTitlesKey = "cachedServerOnlyTitles"
    private let defaults: UserDefaults
    private let lock = NSRecursiveLock()
    private var cachedSnapshot: SettingsSnapshot?
    private var changeObserver: NSObjectProtocol?
    private var isApplyingInternalWrite = false
    private var cliDisplayOverride: String?
    private var isMacOSFocusActive: Bool = false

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
        normalized.mentionKeywords = snapshot.mentionKeywords
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        normalized.mutedKeywords = snapshot.mutedKeywords
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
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
        snapshot.mentionKeywords = snapshot.mentionKeywords
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        snapshot.mutedKeywords = snapshot.mutedKeywords
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        cliDisplayOverride = snapshot.cliDisplayOverride
        isMacOSFocusActive = snapshot.isMacOSFocusActive
        if hasPersistentChanges(from: previous, to: snapshot) {
            saveLocked(snapshot, previous: previous)
        }
        cachedSnapshot = snapshot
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
        func loadTemporaryMutes(_ key: SettingsKey) -> [String: Date] {
            guard let rawDict = defaults.dictionary(forKey: key.rawValue) else {
                return [:]
            }
            var parsed: [String: Date] = [:]
            for (title, rawVal) in rawDict {
                if let num = rawVal as? NSNumber {
                    let ts = num.doubleValue
                    if ts > 0 {
                        parsed[title] = Date(timeIntervalSince1970: ts)
                    }
                }
            }
            return parsed
        }
        let cachedTitleToChannelId = (defaults.dictionary(forKey: SettingsKey.cachedTitleToChannelId.rawValue) as? [String: String]) ?? [:]
        let cachedAmbiguousTitles = Set(defaults.stringArray(forKey: SettingsKey.cachedAmbiguousTitles.rawValue) ?? [])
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

        let fontScalePercent: Int = {
            if let stored = defaults.object(forKey: SettingsKey.fontScalePercent.rawValue) as? NSNumber {
                return FontScale.normalized(stored.doubleValue)
            }
            return defaults.string(forKey: FontScale.legacyStorageKey)
                .flatMap(FontScale.migratedPercent(fromLegacyRawValue:)) ?? FontScale.defaultPercent
        }()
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
        let enableOnDeviceSummary = readBool(forKey: SettingsKey.enableOnDeviceSummary.rawValue, defaultValue: true)
        let vipChannelTitles = Set(defaults.stringArray(forKey: SettingsKey.vipChannelTitles.rawValue) ?? [])
        let privacyModeEnabled = defaults.bool(forKey: SettingsKey.privacyModeEnabled.rawValue)
        let mutedKeywords = (defaults.stringArray(forKey: SettingsKey.mutedKeywords.rawValue) ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let alertSoundName = defaults.string(forKey: SettingsKey.alertSoundName.rawValue) ?? "Glass"
        let customQuietStartMinute = defaults.object(forKey: SettingsKey.customQuietStartMinute.rawValue) as? Int ?? (19 * 60)
        let customQuietEndMinute = defaults.object(forKey: SettingsKey.customQuietEndMinute.rawValue) as? Int ?? (9 * 60)
        let customQuietWeekdaysOnly = defaults.bool(forKey: SettingsKey.customQuietWeekdaysOnly.rawValue)
        let boardPlacement = defaults.string(forKey: SettingsKey.boardPlacement.rawValue)
            .flatMap(BoardPlacement.init(rawValue:)) ?? .fullScreen
        let boardWindowAlwaysOnTop = defaults.bool(forKey: SettingsKey.boardWindowAlwaysOnTop.rawValue)
        let boardWindowFrame = readOptionalRect(forKey: SettingsKey.boardWindowFrame.rawValue)

        var snapshot = SettingsSnapshot(
            displayMode: displayMode,
            filterMode: filterMode,
            includeChannelMention: includeChannelMention,
            mentionKeywords: mentionKeywords,
            hiddenChannelTitles: hiddenChannelTitles,
            mutedUntilByTitle: loadTemporaryMutes(.mutedUntilByTitle),
            hiddenChannelIds: Set((defaults.stringArray(forKey: SettingsKey.mutedChannelIds.rawValue) ?? [])
                .filter(RoomMuteTarget.isValidConversationKey)),
            mutedUntilByChannelId: loadTemporaryMutes(.mutedUntilByChannelId)
                .filter { RoomMuteTarget.isValidConversationKey($0.key) },
            cachedTitleToChannelId: cachedTitleToChannelId,
            cachedAmbiguousTitles: cachedAmbiguousTitles,
            doorayMemberId: doorayMemberId,
            targetDisplayName: targetDisplayName,
            targetDisplayId: targetDisplayId,
            targetDisplayUUID: defaults.string(forKey: SettingsKey.targetDisplayUUID.rawValue),
            toastDuration: toastDuration,
            bannerPosition: bannerPosition,
            isPaused: isPaused,
            pausedUntil: pausedUntil,
            quietHoursOption: quietHoursOption,
            quietHoursOverrideUntil: quietHoursOverrideUntil,
            focusSyncOverrideUntil: focusSyncOverrideUntil,
            syncWithMacOSFocus: syncWithMacOSFocus,
            fontScalePercent: fontScalePercent,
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
            vipChannelTitles: vipChannelTitles,
            privacyModeEnabled: privacyModeEnabled,
            mutedKeywords: mutedKeywords,
            alertSoundName: alertSoundName,
            customQuietStartMinute: customQuietStartMinute,
            customQuietEndMinute: customQuietEndMinute,
            customQuietWeekdaysOnly: customQuietWeekdaysOnly,
            boardPlacement: boardPlacement,
            boardWindowAlwaysOnTop: boardWindowAlwaysOnTop,
            boardWindowFrame: boardWindowFrame,
            cliDisplayOverride: cliDisplayOverride,
            isMacOSFocusActive: isMacOSFocusActive
        )
        if boardWindowFrame != nil {
            snapshot.boardWindowReferenceVisibleFrame = readOptionalRect(forKey: SettingsKey.boardWindowReferenceVisibleFrame.rawValue)
        }
        snapshot.cachedServerOnlyTitles = Set(defaults.stringArray(forKey: Self.serverOnlyTitlesKey) ?? [])
        if let encoded = defaults.dictionary(forKey: Self.titleMappingScopeKey),
           let discriminator = encoded["discriminator"] as? String {
            snapshot.cachedTitleMappingScope = TitleMappingScope(
                discriminator: discriminator, historyCutoff: encoded["historyCutoff"] as? Date,
                accountDiscriminator: encoded["accountDiscriminator"] as? String
            )
        }
        if let encoded = defaults.dictionary(forKey: Self.knownThreadsKey),
           let account = encoded["accountDiscriminator"] as? String {
            snapshot.knownThreads = KnownThreads(
                accountDiscriminator: account, activityById: encoded["activityById"] as? [String: Date] ?? [:]
            )
        }
        return snapshot
    }

    private func saveLocked(_ snapshot: SettingsSnapshot, previous: SettingsSnapshot?) {
        isApplyingInternalWrite = true
        defer { isApplyingInternalWrite = false }

        if previous == nil || previous?.displayMode != snapshot.displayMode {
            defaults.set(snapshot.displayMode.rawValue, forKey: SettingsKey.displayStyle.rawValue)
        }
        if previous == nil || previous?.filterMode != snapshot.filterMode {
            defaults.set(snapshot.filterMode.rawValue, forKey: SettingsKey.filterMode.rawValue)
        }
        if previous == nil || previous?.includeChannelMention != snapshot.includeChannelMention {
            defaults.set(snapshot.includeChannelMention, forKey: SettingsKey.includeChannelMention.rawValue)
        }
        let cleanedKeywords = snapshot.mentionKeywords
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if previous == nil || previous?.mentionKeywords != cleanedKeywords {
            defaults.set(cleanedKeywords, forKey: SettingsKey.mentionKeywords.rawValue)
        }
        if previous == nil || previous?.hiddenChannelTitles != snapshot.hiddenChannelTitles {
            defaults.set(Array(snapshot.hiddenChannelTitles).sorted(), forKey: SettingsKey.mutedTitles.rawValue)
        }
        if previous == nil || previous?.mutedUntilByTitle != snapshot.mutedUntilByTitle {
            let encoded = snapshot.mutedUntilByTitle.mapValues { $0.timeIntervalSince1970 }
            defaults.set(encoded, forKey: SettingsKey.mutedUntilByTitle.rawValue)
        }
        if previous == nil || previous?.hiddenChannelIds != snapshot.hiddenChannelIds {
            defaults.set(snapshot.hiddenChannelIds.filter(RoomMuteTarget.isValidConversationKey).sorted(),
                         forKey: SettingsKey.mutedChannelIds.rawValue)
        }
        if previous == nil || previous?.mutedUntilByChannelId != snapshot.mutedUntilByChannelId {
            let encoded = snapshot.mutedUntilByChannelId.filter { RoomMuteTarget.isValidConversationKey($0.key) }
                .mapValues { $0.timeIntervalSince1970 }
            defaults.set(encoded, forKey: SettingsKey.mutedUntilByChannelId.rawValue)
        }
        if previous == nil || previous?.cachedTitleToChannelId != snapshot.cachedTitleToChannelId {
            defaults.set(snapshot.cachedTitleToChannelId, forKey: SettingsKey.cachedTitleToChannelId.rawValue)
        }
        if previous == nil || previous?.cachedAmbiguousTitles != snapshot.cachedAmbiguousTitles {
            defaults.set(snapshot.cachedAmbiguousTitles.sorted(), forKey: SettingsKey.cachedAmbiguousTitles.rawValue)
        }
        if previous == nil || previous?.cachedServerOnlyTitles != snapshot.cachedServerOnlyTitles {
            defaults.set(snapshot.cachedServerOnlyTitles.sorted(), forKey: Self.serverOnlyTitlesKey)
        }
        if previous == nil || previous?.cachedTitleMappingScope != snapshot.cachedTitleMappingScope {
            if let scope = snapshot.cachedTitleMappingScope {
                var encoded: [String: Any] = ["discriminator": scope.discriminator]
                if let cutoff = scope.historyCutoff { encoded["historyCutoff"] = cutoff }
                if let account = scope.accountDiscriminator { encoded["accountDiscriminator"] = account }
                defaults.set(encoded, forKey: Self.titleMappingScopeKey)
            } else {
                defaults.removeObject(forKey: Self.titleMappingScopeKey)
            }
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
        if previous == nil || previous?.targetDisplayName != snapshot.targetDisplayName {
            writeOptionalString(snapshot.targetDisplayName, forKey: SettingsKey.targetDisplayName.rawValue)
        }
        if previous == nil || previous?.targetDisplayId != snapshot.targetDisplayId {
            if let targetId = snapshot.targetDisplayId, targetId > 0 {
                defaults.set(Int(targetId), forKey: SettingsKey.targetDisplayId.rawValue)
            } else {
                defaults.removeObject(forKey: SettingsKey.targetDisplayId.rawValue)
            }
        }
        if previous == nil || previous?.targetDisplayUUID != snapshot.targetDisplayUUID {
            writeOptionalString(snapshot.targetDisplayUUID, forKey: SettingsKey.targetDisplayUUID.rawValue)
        }
        if previous == nil || previous?.toastDuration != snapshot.toastDuration {
            defaults.set(snapshot.toastDuration, forKey: SettingsKey.toastDuration.rawValue)
        }
        if previous == nil || previous?.bannerPosition != snapshot.bannerPosition {
            defaults.set(snapshot.bannerPosition.rawValue, forKey: SettingsKey.toastPosition.rawValue)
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
        if previous == nil || previous?.fontScalePercent != snapshot.fontScalePercent {
            defaults.set(snapshot.fontScalePercent, forKey: SettingsKey.fontScalePercent.rawValue)
        }
        if previous == nil || previous?.backdropOpacity != snapshot.backdropOpacity {
            defaults.set(snapshot.backdropOpacity.rawValue, forKey: SettingsKey.backdropOpacity.rawValue)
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
        if previous == nil || previous?.dimStandbyMode != snapshot.dimStandbyMode {
            defaults.set(snapshot.dimStandbyMode, forKey: SettingsKey.dimStandbyMode.rawValue)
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
        if previous == nil || previous?.vipChannelTitles != snapshot.vipChannelTitles {
            defaults.set(Array(snapshot.vipChannelTitles).sorted(), forKey: SettingsKey.vipChannelTitles.rawValue)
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
        if previous == nil || previous?.boardPlacement != snapshot.boardPlacement {
            defaults.set(snapshot.boardPlacement.rawValue, forKey: SettingsKey.boardPlacement.rawValue)
        }
        if previous == nil || previous?.boardWindowAlwaysOnTop != snapshot.boardWindowAlwaysOnTop {
            defaults.set(snapshot.boardWindowAlwaysOnTop, forKey: SettingsKey.boardWindowAlwaysOnTop.rawValue)
        }
        if previous == nil || previous?.boardWindowFrame != snapshot.boardWindowFrame {
            writeOptionalRect(snapshot.boardWindowFrame, forKey: SettingsKey.boardWindowFrame.rawValue)
        }
        let reference = snapshot.boardWindowFrame == nil ? nil : snapshot.boardWindowReferenceVisibleFrame
        if previous == nil || previous?.boardWindowReferenceVisibleFrame != reference {
            writeOptionalRect(reference, forKey: SettingsKey.boardWindowReferenceVisibleFrame.rawValue)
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

    /// Stored as `[x, y, width, height]`; anything else (or a non-positive size) reads as nil.
    private func readOptionalRect(forKey key: String) -> DisplayRect? {
        guard let values = defaults.array(forKey: key) as? [Double], values.count == 4,
              values.allSatisfy(\.isFinite), values[2] > 0, values[3] > 0 else {
            return nil
        }
        return DisplayRect(x: values[0], y: values[1], width: values[2], height: values[3])
    }

    private func writeOptionalRect(_ rect: DisplayRect?, forKey key: String) {
        if let rect {
            defaults.set([rect.x, rect.y, rect.width, rect.height], forKey: key)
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
