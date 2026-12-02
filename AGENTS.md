# DoorayBoard — AGENTS.md

## Overview
- Native macOS menu-bar utility (`LSUIElement = true`, `v1.9.0`) that turns a chosen display (default: first secondary monitor, persisted as `targetDisplayId` (`NSScreenNumber`); switchable via board header, menu bar, or custom input) into an always-on Dooray Messenger (`com.dooray.messenger`) notification board without stealing keyboard focus.
- Zero external dependencies: 9-file Swift (`Sources/*.swift`: `AppKit` + `Foundation` + `Carbon` + `SQLite3`) compiled directly with `swiftc` (no SPM/Xcode project). Verified by the zero-dependency TDD harness `Tests/DoorayBoardTests.swift` + `./test.sh`.
- Docs: `docs/USAGE.md` (setup, CLI), `docs/ARCHITECTURE.md` (module map, data flow, security). Put long implementation detail there, not here.

## Repository & Runtime Paths
- Modules: `Preferences.swift` (logging, `Constants`, prefs), `Models.swift` (parsing, classifier, models, `ScreenResolver`), `Watchers.swift` (`UserNotedWatcher`, `DoorayLogWatcher`, `DoorayDeepLinkResolver`, `FocusModeWatcher`, `GlobalHotKeyManager`), `AttachmentEnricher.swift`, `BannerUI.swift`, `BoardUI.swift`, `ToastManager.swift`, `AppDelegate.swift`, `main.swift` (CLI, lock, entrypoint).
- Tests: `./test.sh` = shell lint → `-warnings-as-errors` typecheck → 122+ assertions (`-DDOORAYBOARD_TESTING`; real temp-SQLite `UserNotedWatcher`, temp-file `DoorayLogWatcher`, `DoorayAttachmentEnricher` matching; restores every `Preferences.shared` key and removes temp dirs in `defer`) → static invariant greps (no `SQLITE_OPEN_READWRITE`/`makeKeyAndOrderFront` in `Sources/`, no PII, no awkward Korean counters). Also `--render-screenshots <dir>`.
- TDD flow: test first in `Tests/DoorayBoardTests.swift`, then `Sources/`, then `./test.sh`.
- Scripts (all reject `sudo`): `build.sh` (atomic compile → `/Applications/DoorayBoard.app`, signs with `DoorayBoard Local Signer` or ad-hoc), `setup-signing-cert.sh` (one-time cert), `install-launchagent.sh`, `uninstall.sh`.
- Runtime log `~/Library/Logs/dooray-board.log` (auto-trimmed). Lock `/tmp/dooray-board-<uid>.lock` (`flock`, `O_NOFOLLOW|O_NONBLOCK`, `S_IFREG`+UID check, `0o600`); `SIGTERM`/`SIGINT` shut down gracefully. Prefs: `UserDefaults.standard`.

## External Data Contracts
1. **`UserNotedWatcher`** — `~/Library/Group Containers/group.com.apple.usernoted/db2/db` (+`-wal`), **strictly read-only** (`SQLITE_OPEN_READONLY`, close after each query; never modify `usernoted`). `kqueue` on `db2/` (`isRunning` guard, `dirSource == nil` guard, re-open on `.delete/.revoke/.rename`) + `stat()` polling (0.5s / 2.0s Low Power / 3.0s display sleep); 3s retry throttle; `status` guarded by `statusLock`; `lastSignature` committed only after success. Cursor seeds `COALESCE(MAX(rec_id),0)` at cold start (never replay history); `shouldEmitOnFirstInit = true` after `.appNotFound` recovery or DB inode change; advances past unparseable rows; resets when `maxId < lastSeenRecId`; bursts ≤20 via `ToastManager.showBatch`. Payload: binary plist `req.titl/subt/body`.
2. **`DoorayLogWatcher`** — `~/Library/Logs/Dooray Messenger/log.log` (+ newest `YYYY-MM-DD.log` seed). Open `FileHandle` first, take `fstat` from the opened FD (no stat/open TOCTOU); reset offset and `partialDataBuffer` on inode change or shrink. Buffer raw bytes and split on `0x0A` before UTF-8 decoding (1 MB cap). `TenantDataStore.data :: Set` / `CountStore.data :: Set` carry `"old" -> "new"` on the **next line** (consume `pendingBlock` only when matched; strict ASCII digit `channelId`; `null/""/undefined` clears active channel). `노티 :: {...}` maps title↔`channelId` (500-entry recency prune, keep `"Dooray! News"`, persisted in `cachedTitleToChannelId`). `lastReadAtByChannel`/`lastAllReadAt` suppress delayed alerts with `deliveredDate <= readAt + 1.5s`.
3. **`DoorayDeepLinkResolver`** — tenant domain from `~/Library/Application Support/Dooray Messenger/config.json` (`sanitizeDomain`, no hardcoded tenant). Build `dooray-messenger-pubo://<domain>/messenger/channel/<channelId>?memberId=<memberId>` only when domain non-empty and both IDs are strict ASCII digits; else activate `/Applications/Dooray Messenger.app`.
4. **`DoorayAttachmentEnricher`** — for bot-like channels (`NotificationClassifier.isBotLike` or `.bot`) with known `channelId` and `apiHost`, async `GET https://<apiHost>/messenger/v1/api/channel/<id>/logs?limit=10` (`URLSession.dataTask`, 6.5s timeout, `NoRedirectSessionDelegate`). `SESSION` cookie is read via in-memory `sqlite3_backup_init` to `:memory:` (verify `step == SQLITE_DONE`, `finish == SQLITE_OK`; parameterized exact `host_key` candidates from `candidateCookieHosts(for:)`, blocking shared roots `dooray.com`/`gov-dooray.com`; `last_access_utc DESC` LIMIT 1; 60s cache cleared on 301–308/401/403). Dedup via `inFlightIds`/FIFO `attemptedIds`. Match by `sentAt` ±120s + normalized text (15s time-only fallback only for empty-text candidates), 1 retry after 1.0s; extract `title/text(fields→pretext→fallback)/titleLink/color/extraCount`; may promote to `.mention`. **NEVER log, print, or persist `SESSION`; write zero temp files.**
5. **`FocusModeWatcher`** — read-only `kqueue` on `~/Library/DoNotDisturb/DB`; parse all `Assertions.json` entries (`parseAssertionsData`), `.noAccess` resets focus to false without spin loops; `focusSyncOverrideUntil` is separate from `quietHoursOverrideUntil`. **`GlobalHotKeyManager`** — Carbon `RegisterEventHotKey` (no Accessibility permission): `⌃⌥⌘B` hide, `P` pause, `C` clear, `Z` undo, `O` open top P1/unread room; ignored while screen-locked.

## Core Invariants
1. **Never steal focus**: `DedicatedBoardPanel`/`ToastPanel` are `NSPanel` with `.borderless, .nonactivatingPanel`, `.darkAqua`, `canBecomeKey/Main = false`, shown via `orderFrontRegardless()`. Never call `makeKeyAndOrderFront` or `NSApp.activate` for display. Modal prompts sit at `statusWindow + 2` with `[.moveToActiveSpace, .fullScreenAuxiliary]`; `installMainMenu()` provides the Edit menu. Interactive `NSView`s in these panels override `acceptsFirstMouse -> true` and `mouseDown`; card containers (`BoardCardView`, `ToastCardView`, `BotTickerBarView`) are `NSAccessibilityGroup` (not an element, `.group`, descriptive label). Sync hover against `visibleRect`, resync after `menu.popUp` and in `viewDidHide()`. `sharingType` follows `hideFromScreenSharing`; screen lock hides overlays but keeps `boardGroups`.
2. **Coordinates & timers**: board uses `screen.frame` (`.statusWindow + 1`), suspends `clockTimer` when occluded/asleep, evaluates `dailySummaryProvider` live, invalidates timers in `close()`/`deinit`. Banner uses `screen.visibleFrame` (`.statusBar`), explicit white/alpha text colors (never `.labelColor` in Light Mode), cancels `dismissTimer`/`copyFeedbackWorkItem` on close/update, keeps bottom anchoring at `.bottomRight`. AppKit origin is bottom-left; `CGWindowListCopyWindowInfo` is top-left. `canvasContainer` bottom edge (`y = pad`) hosts `BotTickerBarView`.
3. **Priority**: pinned first, then `mention`(P1) < `dm`(P1) < `group`(P2) < `bot`(P3). `mentionKeywords` (empty by default) or boundary-checked `@Channel`/`@All` promote to `.mention` (normalized body or attachment text). `MessageParser.extractSenderPrefix` rejects prose prefixes (`Re:`, `TODO:`, digits) but allows `!` in `dooray!` bot prefixes. With non-bot/pinned cards present, unpinned bots render in `BotTickerBarView` (`BOT N건`); its menu rows open Dooray directly and a `"개별 관리"` submenu holds pin/link/mute/dismiss.
4. **Cards & snooze**: `ToastManager` dedups by UUID and `countedHandledMessageOrder` (FIFO 2000), coalesces bursts into one sort/rebuild, keeps `snoozedCards` symmetric across every path (merge, wake on new message/read/clock change, backfill, attachment, filters), archives bulk removals `.reversed()` for undo, distinguishes `dismissVisible()`/`clearBoard(includePinned: false)` from CLI `dismissAll()`, trims caches on memory pressure, and preserves attachment + `.mention` across `replayLatest()`. `BoardCardView.mouseUp` MUST check `copyButton`/`snoozeButton`/`pinButton`/`muteButton`/`closeButton` bounds before `onActivate()`; messages render oldest→newest.
5. **Board layout**: narrow/portrait adaptation (`<1180`/`<1080`/`<840`/`<760` progressively compact the header; no overlap down to `720×1280`/`960×540`); `dimStandbyMode` = OLED black + ≤12pt minute pixel shift. **Header alignment**: `headerLeft` and `headerRight` pin to `headerView.leading + 20` / `trailing - 20` with `detachesHiddenViews = true` and `.required` hugging; never wrap them in an `.equalSpacing` stack.
6. **Accessibility & power**: honor `MotionPreferences.shouldReduceMotion` on all animation/pixel-shift paths, plus Increase Contrast, Reduce Transparency, VoiceOver; refresh on accessibility/power-state notifications. `Preferences.isEffectivelyPaused` stays side-effect-free (clear expired state in `handlePauseStateTransition()`/`resumeFromPause()`). Observe wake, display sleep/wake, system clock/time-zone changes.
7. **Korean copy**: never "N방" or "누적 방 수"; use `"대화방 N개"`, `"BOT N건"`, `"중요 N건"`, `"숨긴 대화방 관리"`.
8. **Monitors**: `ScreenResolver.resolveTargetScreen(named:preferredDisplayId:)` matches `NSScreenNumber`+name, then exact name, then case-insensitive contains.
9. **TCC & cookies**: never bypass Full Disk Access. On `EPERM`/`EACCES`/`SQLITE_CANTOPEN` go to `.permissionDenied`, show `⚠️` (menu bar, `statusPill`, standby CTA), retry every 3s.

## Build, Test, Run & Verification
```bash
# 1. Lint, strict typecheck, 122+ tests, static invariant audit
./test.sh
# 2. Build and codesign /Applications/DoorayBoard.app
./build.sh
# 3. Restart the LaunchAgent
./install-launchagent.sh
# 4. Verify process, CLI, logs
pgrep -fl DoorayBoard
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --version
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --status
tail -n 20 ~/Library/Logs/dooray-board.log
# 5. End-to-end board / priority / grouping / read-sync
APP=/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard
$APP --clear
$APP --send-test --title "Dooray! News" --body "Comment @김개발" --attachment-title "플랫폼개발팀/412: 릴리즈 체크리스트" --attachment-text "@김개발 본문 미리보기 테스트" --attachment-link "https://example.dooray.com/project/tasks/412" --channel-id "demo-news"
$APP --send-test --title "GitHub Actions" --body "GitHub Bot: build passed" --channel-id "demo-bot"
$APP --send-test --title "이디자인" --body "DM 테스트" --channel-id "demo-dm"
$APP --simulate-read-channel "demo-dm"
$APP --clear
```

## Gotchas
- **Ad-hoc signing invalidates TCC on rebuild**: without `DoorayBoard Local Signer`, `build.sh` signs ad-hoc and the CDHash changes. Run `./setup-signing-cert.sh` once, or remove (`-`) and re-add (`+`) the app in **System Settings → Privacy & Security → Full Disk Access** when `permissionDenied(rc: 14)` appears.
- **Single-instance lock**: running the binary manually while the LaunchAgent is loaded exits immediately (`flock`); manage the daemon via `./install-launchagent.sh`, `./uninstall.sh`, or `launchctl`. CLI flags (`--send-test`, `--clear`, `--simulate-read-*`, `--probe-enrich`, `--status`, `--help`, `--version`) run before the lock; `parseCLIArguments()` ignores `-psn_*`.
- **Top-level entrypoint**: across `Sources/*.swift`, ONLY `Sources/main.swift` may contain top-level executable statements (`app.run()` etc.); all other files hold declarations only. `build.sh`/`test.sh` compile `Sources/*.swift` WITHOUT `-parse-as-library` and link `-framework Carbon -lsqlite3`.
- **Test-only hooks**: `UserNotedWatcher(dbDirPath:)`, `pollOnceForTesting`, `DoorayLogWatcher(logDirPath:logFilePath:)`, `seedForTesting`, `readIncrementalForTesting` (no kqueue/timers). Tests must spin the main run loop before asserting callbacks and use `rename` for replacement files so APFS gives a new inode.
