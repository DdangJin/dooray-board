# DoorayBoard — AGENTS.md

## Overview
- Native macOS menu-bar utility (`LSUIElement = true`, `v1.6.0`) that turns any chosen display (defaults to the first secondary monitor via `ScreenResolver.defaultDisplayName()`, persisted with `targetDisplayId` (`NSScreenNumber`) on first launch if no display was saved, or primary display if single-monitor; switchable via board header dropdown, menu bar, or custom input) into a dedicated, always-on Dooray Messenger (`com.dooray.messenger`) notification board without stealing keyboard focus.
- Zero external dependencies: single-file Swift (`AppKit` + `Foundation` + `Carbon` + `SQLite3`) compiled directly with `swiftc`.
- Additional docs: `docs/USAGE.md` (user setup, CLI, troubleshooting) and `docs/ARCHITECTURE.md` (data-flow diagram, classification rules, security invariants).

## Repository & Runtime Paths
- Source: `Sources/main.swift`
- Build & sign script: `build.sh` → rejects `sudo`, uses an `EXIT` trap for `DoorayBoard.tmp`, compiles atomically before `mv -f`, outputs `/Applications/DoorayBoard.app` (`CFBundleIdentifier: io.github.ddangjin.dooray-board`), resolves matching SHA-1 signing hash (`DoorayBoard Local Signer`) or falls back to ad-hoc `-`, and refreshes LaunchServices registration (`touch` + `lsregister -f`).
- Local signing cert helper: `setup-signing-cert.sh` → 1-time creation/trust of `DoorayBoard Local Signer` in `login.keychain-db` (validates matching private key + non-expired date before trusting an existing cert, prefers `/usr/bin/openssl` LibreSSL, and rejects `sudo`).
- LaunchAgent installer: `install-launchagent.sh` → writes & bootstraps `~/Library/LaunchAgents/io.github.ddangjin.dooray-board.plist` (rejects `sudo`, scopes `pkill`/`pgrep` with `-u "$UID_NUM"`, falls back to `SIGKILL` if stubborn, calls `launchctl enable`, avoids unnecessary `kickstart -k` after healthy `bootstrap`).
- Uninstaller: `uninstall.sh` → scopes `pkill -u "$UID_NUM"` + waits cleanly, removes LaunchAgent, user-specific `/tmp/dooray-board-${UID_NUM}.lock`, and `/Applications/DoorayBoard.app`.
- Runtime log: `~/Library/Logs/dooray-board.log` (stdout + stderr, unbuffered via `fflush(stdout)`, trimmed to line/UTF-8 boundary <= 256 KB on startup and hourly when > 5 MB via `rotateAppLogIfNeeded()`).
- Single-instance lock: `/tmp/dooray-board-<uid>.lock` (`flock` with `O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK`, `fstat` `S_IFREG` + UID check, `fchmod 0o600`), plus `SIGTERM`/`SIGINT` `DispatchSource` graceful shutdown.
- Preferences domain: `UserDefaults.standard` (`io.github.ddangjin.dooray-board`).

## External Data Contracts

### 1. Notification Source (`UserNotedWatcher`)
- SQLite DB: `~/Library/Group Containers/group.com.apple.usernoted/db2/db` (and `-wal`).
- **Strictly read-only**: always open with `sqlite3_open_v2(..., SQLITE_OPEN_READONLY, nil)` and close immediately after each query. Never open read-write or modify `usernoted` files.
- Change detection & thread safety: `kqueue` on `db2/` (`guard dirSource == nil`, `.delete`/`.revoke` re-open, local `fd` captured by value in `setCancelHandler { close(fd) }`) + `stat()` polling on `(db, db-wal)` (`0.5s` awake / `3.0s` `setDisplaySleeping(true)`). Clears `lastSignature` on errors, commits `lastSignature` only after queries succeed, guards `status` with `statusLock` (`NSLock`), and enforces 3s retry throttling across both `timerTick()` and `kqueue` events.
- Cursor: resolves `app_id` for `com.dooray.messenger`, seeds `lastSeenRecId = COALESCE(MAX(rec_id), 0)` at startup so historical notifications are never replayed, resets `appId`/`initialized`/`lastSeenRecId` if the `db` inode changes (recreated DB), advances `lastSeenRecId` past unparseable rows (`highestRecId`), handles `maxId < lastSeenRecId` when `usernoted` purges dismissed rows, and caps each batch at 20 items.
- Payload: `record.data` binary plist → `req.titl`, `req.subt`, `req.body`.

### 2. Read-Sync Source (`DoorayLogWatcher`)
- Log file: `~/Library/Logs/Dooray Messenger/log.log` (`electron-log`, rotates at ~1 MB to `YYYY-MM-DD.log`).
- Startup seeding: merges persisted `UserDefaults` `cachedTitleToChannelId` + newest rotated `YYYY-MM-DD.log` + current `log.log`, prunes both in-memory and persisted maps at 500 entries by recency (`titleLastSeenAt`, always preserving `"Dooray! News"`), and cleans stale `channelIdToTitles` reverse entries on channel reassignment.
- Rotation & power-saving handling: `stat()` pre-check avoids opening unchanged files (`0.5s` awake / `3.0s` `setDisplaySleeping(true)`), retries/re-opens `dirSource` if missing/deleted, opens `FileHandle` first and calls `fstat(fh.fileDescriptor, &st)` atomically to avoid `stat`/`open` TOCTOU; resets offset to `0` and clears `partialDataBuffer` when inode changes or size shrinks.
- UTF-8 chunk safety: buffer raw bytes in `partialDataBuffer` (`Data`) and split on newline byte `0x0A` before UTF-8 decoding (cap partial buffer at 1 MB).
- Multi-line records: `TenantDataStore.data :: Set` and `CountStore.data :: Set` put their `"old" -> "new"` payload on the **immediately following line**. Only consume `pendingBlock` when matched (fall through otherwise), require strict ASCII digits for `TenantDataStore` `channelId`, and clear `currentActiveChannelId = nil` when `.tenantData` transitions to empty/`"null"`/`"undefined"`.
- Channel mapping & ghost-alert suppression: `노티 :: {...}` JSON lines supply `channelId` and `title` (guarded by `NSLock`). `lastReadAtByChannel` (pruned to remove entries >12h old when `count > 200`) and `lastAllReadAt` suppress delayed `usernoted` flushes whose `deliveredDate <= readAt + 1.5s`.

### 3. Deep Linking (`DoorayDeepLinkResolver`)
- Dynamically resolves and RFC-validates (`sanitizeDomain`, `[A-Za-z0-9.-]`) default tenant domain from `~/Library/Application Support/Dooray Messenger/config.json` (`tenantDomains`, lock-guarded cache once resolved; no hardcoded tenant domain) and resolves `memberId` via `UserDefaults` (`doorayMemberId`) or `"Dooray! News"` channelId.
- Only constructs `dooray-messenger-pubo://<domain>/messenger/channel/<channelId>?memberId=<memberId>` when `domain` is non-empty and both `channelId` and `memberId` are strict ASCII digits; otherwise falls back to activating `/Applications/Dooray Messenger.app`.

### 4. WAPI Attachment Enrichment (`DoorayAttachmentEnricher`)
- For bot-like channels (`NotificationClassifier.isBotLike(title:parsedSender:)` or `.bot` priority — including bot messages promoted to `.mention`) when `channelId` is known and `DoorayDeepLinkResolver.apiHost` is available, asynchronously fetches `https://<apiHost>/messenger/v1/api/channel/<channelId>/logs?limit=10` using non-blocking `URLSession.dataTask` (`DispatchWorkItem` 6.5s timeout + `NoRedirectSessionDelegate` blocking HTTP redirects) and `SESSION` cookie extracted read-only via in-memory SQLite backup (`sqlite3_backup_init` to `:memory:`, verifying `sqlite3_backup_step == SQLITE_DONE && sqlite3_backup_finish == SQLITE_OK`, parameterized `host_key` candidates derived from `apiHost` ordered `last_access_utc DESC, creation_utc DESC LIMIT 1`) of `~/Library/Application Support/Dooray Messenger/Cookies` (`cookieLock`-guarded 60s in-memory cache; cleared on HTTP 301–308/401/403 including retry failures). Deduplicates concurrent requests via `inFlightIds` and prevents repeated WAPI re-fetches via FIFO-bounded `attemptedIds` (cap 300; `bypassAttemptCache` for explicit `replayLatest()`).
- **Security invariant**: NEVER log, print, or persist the `SESSION` cookie value anywhere, and write zero temp files to disk.
- Matches the log by `sentAt` (±120s window, restricting the 15s time-only fallback to empty-text candidates) + normalized text via `DoorayTextNormalizer.normalizeMentions(_:)`, with a 1-time `1.0s` delayed retry if logs fetch succeeded without an immediate match; extracts `attachments[0]` (`title`, `text` or synthesized `fields`/`pretext`/`fallback`, `titleLink`, `color`, `extraCount`), updates card/banner in place, backfills only newly matched non-test bot items returned by `backfillChannelId(title:channelId:)` on `onChannelMappingDiscovered` (and propagates `channelId` across existing group messages), and promotes the message to `.mention` (including any bot channel inside `dmAndMentionOnly` mode when mention rules are configured) if the attachment title/text matches user mention keywords.

### 5. macOS Focus Sync & Global Hotkeys (`FocusModeWatcher`, `GlobalHotKeyManager`)
- **Focus sync (`FocusModeWatcher`)**: Read-only `kqueue` watcher on `~/Library/DoNotDisturb/DB` (auto-retried if missing/recreated, `.delete`/`.revoke` aware) parsing all `Assertions.json` `data` entries + `assertionDetailsUserVisibleEndDate` CF absolute time with a one-shot `expiryTimer` and transient 0.25s JSON retry (preserving state on parse glitch). Uses isolated `focusSyncOverrideUntil` (never sharing `quietHoursOverrideUntil`), clears on Focus OFF, and exposes `readCurrentFocusState()` for live `--status`.
- **Global hotkeys (`GlobalHotKeyManager`)**: Uses `Carbon.HIToolbox` (`RegisterEventHotKey`) for permission-free hotkeys (`⌃⌥⌘B` hide board, `⌃⌥⌘P` pause, `⌃⌥⌘C` clear visible, `⌃⌥⌘Z` undo) without requesting Accessibility permissions; guards against `isScreenLocked` and `.banner` mode where inapplicable, and tears down the event handler if zero keys register.

## Core Invariants
1. **Never steal focus & screen lock/sharing privacy**: All overlay panels (`DedicatedBoardPanel`, `ToastPanel`) MUST subclass `NSPanel` with `.borderless, .nonactivatingPanel`, `canBecomeKey = false`, `canBecomeMain = false`, and show via `orderFrontRegardless()`. Never call `makeKeyAndOrderFront` or `NSApp.activate` for toast/board display; modal input alerts (`promptCustomDisplayName()`, `promptMentionKeywords()`) elevate `alert.window.level` above `DedicatedBoardPanel` (`statusWindow + 2`), and `AppDelegate.installMainMenu()` registers an Edit menu (`⌘Z/X/C/V/A`). All custom interactive `NSView`s inside non-activating panels (`PillActionButton`, `ClickablePillView`, `ClickableAttachmentBox`, `BoardCardView`, `BotTickerBarView`, `ToastCardView`, `HoverTrackingHeaderView`) MUST unconditionally override `acceptsFirstMouse(for:) -> Bool { true }`, `mouseDown(with:)`, sync `isHovered`/`isCursorInside` against `visibleRect` in `updateTrackingAreas()`, resync after modal `menu.popUp` returns (`syncHoverFromCursor()`), reset hover in `viewDidHide()`, and avoid leaking drag-cancelled clicks to parent views. Overlay `sharingType` respects `hideFromScreenSharing` (`.none` vs `.readOnly`), and `ToastManager.setScreenLocked(_:)` hides overlays without counting banners as user-handled while preserving `boardGroups` on `com.apple.screenIsLocked` / `sessionDidResignActiveNotification`.
2. **Coordinate systems & timers**:
   - `DedicatedBoardPanel` uses **`screen.frame`** (level `.statusWindow + 1`), adopts `NSWindowDelegate` (`windowDidChangeOcclusionState`) + `setDisplaySleeping(_:)` to suspend `clockTimer` (`RunLoop.main` `.common`) when occluded/asleep, separates `updateClockLabelsOnly()` from `updateClocks()`, evaluates `dailySummaryProvider?()` live so midnight resets cleanly, and invalidates in `close()` and `deinit`.
   - `ToastPanel` (banner mode) forces `.darkAqua` appearance for Light Mode legibility, uses **`screen.visibleFrame`** (level `.statusBar`), cancels `dismissTimer` in `close()` and `markClosing()`, preserves bottom-edge anchoring when updating height at `.bottomRight`, resyncs `isHovered` in `update(with:)`, uses `ClickableAttachmentBox` + `PillActionButton`, and supports `ToastManager.switchDisplayStyle()` without dropping queued `boardGroups`.
   - AppKit coordinates use bottom-left primary origin, whereas `CGWindowListCopyWindowInfo` uses top-left primary origin.
   - `canvasContainer` uses AppKit bottom-left coordinates (`y = pad` is the bottom edge where `BotTickerBarView` sits when both `mainGroups` and `botGroups` exist).
3. **Priority classification, Accessibility & Calm UX presentation**:
   - Order: `isPinned` cards first, then `mention` (P1) < `dm` (P1) < `group` (P2) < `bot` (P3).
   - Configured `mentionKeywords` (empty by default; editable via menu bar / board `⚙ 설정` → `알림 필터` → `멘션 키워드 설정...`) or Unicode-scalar boundary-checked `@Channel`/`@All` (`MentionHighlighter` excludes email addresses/hostnames) promotes any message (using normalized `cleanBody` or attachment `title`/`text`) to `.mention` and highlights inline in both `BoardCardView` and `ToastPanel` (separated cleanly from `sender` prefix).
   - `MessageParser.extractSenderPrefix` rejects prose/header prefixes (`Re:`, `TODO:`, `참고:`, digits, punctuation) to avoid misclassifying DMs; human messages (`Sender: ...`) inside alert rooms stay `.group`; `Dooray! News` and generic bot/webhook/monitoring senders map to `.bot` via `NotificationClassifier.isBotLike`.
   - When `mainGroups` (non-bot or pinned cards) is non-empty, unpinned `.bot` groups render in the bottom `BotTickerBarView` (`BOT N건`), whose left-click opens an anchored per-bot `NSMenu` positioned cleanly above the bottom bar (clamped to panel height; direct row click opens channel, submenu holds pin/mute/dismiss).
   - `BoardCardView` renders a 3.5pt semantic left `accentStripeView` on P1/pinned cards, dims idle `actionRowView` (`0.42`, `0.78` in `Increase Contrast` → `1.0` on hover), applies Calm visual decay to unpinned P2/P3 cards (`15m`/`60m`), provides one-touch `copyButton` (`NSPasteboard` + `NSHapticFeedbackManager` + 1.3s flash), shows `"어제"`/`"N일 전"`/`"M/d HH:mm"` + full `yyyy-MM-dd HH:mm:ss` tooltip + oldest-P1 overdue check + `HH:mm` cue on multi-message earlier rows, and scales pills/ticker with `fontScale`.
   - Respect `NSWorkspace.shared` `accessibilityDisplayShouldReduceMotion` (skip animations, `relayoutIfNeeded` banner move animation, and pixel shift), `accessibilityDisplayShouldIncreaseContrast`, and `accessibilityDisplayShouldReduceTransparency`, refreshing both board and active banners on `accessibilityDisplayOptionsDidChangeNotification`.
4. **Channel coalescing, header alignment & card UI**:
   - `ToastManager` deduplicates by message UUID (and in-place banner updates + daily `countedHandledMessageIds` dedupe so undo/read-sync never double-count), tracks `visibleCount` / `visibleHighPriorityCount` / `totalHighPriorityRoomCount`, supports `dismissVisible()` vs CLI `dismissAll()`, updates boardPanel even when `markAllRead` trims only mixed messages, and preserves attachment + `.mention` promotion across `replayLatest()`.
   - `DedicatedBoardPanel` adapts layout for portrait/narrow screens (`frame.width < 1180` compact header controls, `.dense` `186pt` height, smart scroll-into-view without blindly resetting to `0`), shows `watcherErrorPill` even with cards on the board, shows `.appNotFound` standby subtitle, supports `dimStandbyMode` (true OLED black `0.0` + dimmed `headerView` brightening on hover + 12pt bounded minute-level pixel shift retained across rebuilds + live midnight-reset `dailySummaryProvider`), and updates `clearAllButton` dynamically.
   - Inside `BoardCardView`, `messages.prefix(maxMessagesToShow).reversed()` renders oldest → newest top-to-bottom (with `"이전 메시지 N건 더 있음"` when truncated), `topRow` and `actionRow` hold `.required` vertical compression resistance while `msgLabel` and attachment body hold `.defaultLow`. `BoardCardView.mouseUp` MUST check `copyButton`/`pinButton`/`muteButton`/`closeButton` bounds before calling `onActivate()`.
   - **Board header alignment invariant**: `headerLeft` (including `watcherErrorPill` and `pausedPill`) and `headerRight` MUST be pinned directly to `headerView.leading + 20` and `headerView.trailing - 20` with `detachesHiddenViews = true` and `.required` horizontal hugging on both stacks and `headerClockLabel` (never wrap them in an `.equalSpacing` outer stack).
   - **Natural Korean UI copy**: Never use unnatural counters like `"N방"` or `"누적 방 수"`; use `"대화방 N개"`, `"BOT N건"`, `"중요 N건"`, and `"숨긴 대화방 관리"`.
   - **Pause, Snooze, Quiet Hours, Focus, Hide, Sound & Sleep/Clock sync**: `Preferences.isEffectivelyPaused` MUST stay side-effect-free (all expired timers/overrides cleared in `handlePauseStateTransition()` / `resumeFromPause()`). Toggling pause, timed snooze, `QuietHoursOption` (`nextTransitionDate`), or `syncWithMacOSFocus` updates the menu bar icon (`moon.zzz`/`bell.slash` preserving `visibleCount`), `snoozeTimer`, and `DedicatedBoardPanel`. Observing `didWakeNotification`, `screensDidSleepNotification`, `screensDidWakeNotification`, `NSSystemClockDidChange`, and `NSSystemTimeZoneDidChange` keeps timers accurate and low-power.
5. **Flexible monitor targeting**:
   - `ScreenResolver.resolveTargetScreen(named:preferredDisplayId:)` defaults `preferredDisplayId` to `Preferences.shared.effectiveTargetDisplayId` (`cliDisplayOverride == nil ? targetDisplayId : nil`), matching `NSScreenNumber` + name first, then exact `screen.localizedName`, then case-insensitive contains.
   - Users can switch monitors from `DedicatedBoardPanel` header (`displayButton`), menu bar `대상 모니터`, or `모니터 이름 직접 입력...` (`promptCustomDisplayName()`).
6. **TCC / Privacy & Cookie Security**:
   - Never attempt to bypass macOS Full Disk Access (`TCC`). When `usernoted` returns `EPERM`/`EACCES`/`SQLITE_CANTOPEN`, transition to `.permissionDenied`, surface `⚠️` in the menu bar and board header (`statusPill` + standby CTA open Full Disk Access settings), and auto-retry every 3s.
   - Read Dooray Messenger's `Cookies` DB strictly read-only via in-memory `sqlite3_backup_init` (`:memory:`, zero temp files) and NEVER log or persist `SESSION`.

## Build, Run & Verification Commands
```bash
# 1. Build and codesign /Applications/DoorayBoard.app
./build.sh

# 2. Stop any existing instance and bootstrap LaunchAgent
./install-launchagent.sh

# 3. Verify single running process, CLI flags, and startup logs
pgrep -fl DoorayBoard
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --version
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --help
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --status
tail -n 20 ~/Library/Logs/dooray-board.log

# 4. End-to-end board / priority / grouping / read-sync verification
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --clear
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --send-test --title "Dooray! News" --body "Comment @김개발" --attachment-title "플랫폼개발팀/412: 릴리즈 체크리스트" --attachment-text "@김개발 본문 미리보기 테스트" --attachment-link "https://example.dooray.com/project/tasks/412" --channel-id "demo-news"
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --send-test --title "GitHub Actions" --body "GitHub Bot: build passed" --channel-id "demo-bot"
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --send-test --title "이디자인" --body "DM 테스트" --channel-id "demo-dm"
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --send-test --title "프로덕션 배포방" --body "박리드: @김개발 확인 요청" --channel-id "demo-mention"
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --simulate-read-channel "demo-dm"
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --clear
```

## Gotchas
- **Ad-hoc signature invalidates TCC on rebuild**: Because `build.sh` falls back to `codesign --force --deep --sign -` when `DoorayBoard Local Signer` is absent, rebuilding with ad-hoc signing changes the binary CDHash. Run `./setup-signing-cert.sh` once to eliminate this, or remove (`-`) and re-add (`+`) `/Applications/DoorayBoard.app` in **System Settings → Privacy & Security → Full Disk Access** when `permissionDenied(rc: 14)` appears.
- **Single-instance lock & LaunchServices args**: Running `/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard` manually while the LaunchAgent is loaded will exit immediately due to `flock`. Always manage the daemon via `./install-launchagent.sh`, `./uninstall.sh`, or `launchctl`. CLI helper flags (`--send-test`, `--clear`, `--simulate-read-*`, `--probe-enrich`, `--status`, `--help`, `--version`) run before acquiring the lock and exit, and `parseCLIArguments()` ignores macOS LaunchServices `-psn_*` process serial arguments.
- **Top-level Swift entrypoint**: `Sources/main.swift` uses top-level execution (`app.run()`), so `build.sh` MUST compile WITHOUT `-parse-as-library` and MUST link `-framework Carbon`.
