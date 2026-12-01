# DoorayBoard — AGENTS.md

## Overview
- Native macOS menu-bar utility (`LSUIElement = true`, `v1.3.0`) that turns any chosen display (defaults to the first secondary monitor via `ScreenResolver.defaultDisplayName()`, or primary display if single-monitor; switchable via board header dropdown, menu bar, or custom input) into a dedicated, always-on Dooray Messenger (`com.dooray.messenger`) notification board without stealing keyboard focus.
- Zero external dependencies: single-file Swift (`AppKit` + `Foundation` + `SQLite3`) compiled directly with `swiftc`.
- Additional docs: `docs/USAGE.md` (user setup, CLI, troubleshooting) and `docs/ARCHITECTURE.md` (data-flow diagram, classification rules, security invariants).

## Repository & Runtime Paths
- Source: `Sources/main.swift`
- Build & sign script: `build.sh` → outputs `/Applications/DoorayBoard.app` (`CFBundleIdentifier: io.github.ddangjin.dooray-board`), auto-detects `DoorayBoard Local Signer` cert or falls back to ad-hoc `-`, and refreshes LaunchServices registration (`touch` + `lsregister -f`).
- Local signing cert helper: `setup-signing-cert.sh` → 1-time creation/trust of `DoorayBoard Local Signer` in `login.keychain-db` (prefers `/usr/bin/openssl` LibreSSL and rejects `sudo`).
- LaunchAgent installer: `install-launchagent.sh` → writes & bootstraps `~/Library/LaunchAgents/io.github.ddangjin.dooray-board.plist` (rejects `sudo`, retries `launchctl bootstrap`).
- Uninstaller: `uninstall.sh` → stops and removes LaunchAgent, lock file, and `/Applications/DoorayBoard.app`.
- Runtime log: `~/Library/Logs/dooray-board.log` (stdout + stderr, unbuffered via `fflush(stdout)`, trimmed to 256 KB on startup if > 5 MB via `rotateAppLogIfNeeded()`).
- Single-instance lock: `/tmp/dooray-board.lock` (`flock`).
- Preferences domain: `UserDefaults.standard` (`io.github.ddangjin.dooray-board`).

## External Data Contracts

### 1. Notification Source (`UserNotedWatcher`)
- SQLite DB: `~/Library/Group Containers/group.com.apple.usernoted/db2/db` (and `-wal`).
- **Strictly read-only**: always open with `sqlite3_open_v2(..., SQLITE_OPEN_READONLY, nil)` and close immediately after each query. Never open read-write or modify `usernoted` files.
- Change detection: `kqueue` on `db2/` (`DispatchSource.makeFileSystemObjectSource`) + 0.5s `stat()` polling on `(db, db-wal)` `(mtime, size, inode)`. Only commits `lastSignature` after SQLite queries succeed (resets to `nil` on `SQLITE_BUSY`/`SQLITE_LOCKED` so transient locks are always retried).
- Cursor: resolves `app_id` for `com.dooray.messenger`, seeds `lastSeenRecId = COALESCE(MAX(rec_id), 0)` at startup so historical notifications are never replayed, handles `maxId < lastSeenRecId` when `usernoted` purges dismissed rows, and caps each batch at 20 items.
- Payload: `record.data` binary plist → `req.titl`, `req.subt`, `req.body`.

### 2. Read-Sync Source (`DoorayLogWatcher`)
- Log file: `~/Library/Logs/Dooray Messenger/log.log` (`electron-log`, rotates at ~1 MB to `YYYY-MM-DD.log`).
- Startup seeding: merges persisted `UserDefaults` `cachedTitleToChannelId` (capped at 500 entries via `cappedMappingSnapshot`) + newest rotated `YYYY-MM-DD.log` + current `log.log`, then persists updates back to `UserDefaults`.
- Rotation handling: track `(st_ino, st_size)`; reset offset to `0` and clear `partialDataBuffer` when inode changes or size shrinks.
- UTF-8 chunk safety: buffer raw bytes in `partialDataBuffer` (`Data`) and split on newline byte `0x0A` before UTF-8 decoding (cap partial buffer at 1 MB).
- Multi-line records: `TenantDataStore.data :: Set` and `CountStore.data :: Set` put their `"old" -> "new"` payload on the **immediately following line**. Handle with `pendingBlock`.
- Channel mapping & ghost-alert suppression: `노티 :: {...}` JSON lines supply `channelId` and `title` (guarded by `NSLock`). `lastReadAtByChannel` (pruned to remove entries >12h old when `count > 200`) and `lastAllReadAt` suppress delayed `usernoted` flushes whose `deliveredDate <= readAt + 1.5s`.

### 3. Deep Linking (`DoorayDeepLinkResolver`)
- Dynamically resolves default tenant domain from `~/Library/Application Support/Dooray Messenger/config.json` (`tenantDomains`, lock-guarded cache once resolved; no hardcoded tenant domain) and resolves `memberId` via `UserDefaults` (`doorayMemberId`) or `"Dooray! News"` channelId.
- Only constructs `dooray-messenger-pubo://<domain>/messenger/channel/<channelId>?memberId=<memberId>` when `domain` is non-empty and both `channelId` and `memberId` are strict ASCII digits; otherwise falls back to activating `/Applications/Dooray Messenger.app`.

### 4. WAPI Attachment Enrichment (`DoorayAttachmentEnricher`)
- For bot-like channels (`NotificationClassifier.isBotLike(title:parsedSender:)` or `.bot` priority — including bot messages promoted to `.mention`) when `channelId` is known and `DoorayDeepLinkResolver.apiHost` is available, fetches `https://<apiHost>/messenger/v1/api/channel/<channelId>/logs?limit=10` using the `SESSION` cookie extracted read-only via in-memory SQLite backup (`sqlite3_backup_init` to `:memory:`) of `~/Library/Application Support/Dooray Messenger/Cookies` (60s in-memory cache; cleared on HTTP 401/403 with 1 fresh-cookie retry). Deduplicates concurrent requests per message UUID via `inFlightIds` on `enrichQueue`.
- **Timeout & thread safety**: `performLogsRequest` guards response state with `NSLock` and calls `task.cancel()` on semaphore timeout.
- **Security invariant**: NEVER log, print, or persist the `SESSION` cookie value anywhere, and write zero temp files to disk.
- Matches the log by `sentAt` (±120s window) + normalized `text` via `DoorayTextNormalizer.normalizeMentions(_:)` (`[(@name)](dooray://...)` → `@name`), with a 1-time `1.0s` delayed retry if logs fetch succeeded without an immediate match; extracts `attachments[0]` (`title`, `text` or synthesized `fields`, `titleLink`, `color`), updates the card/banner in place, backfills pending unenriched bot cards on `onChannelMappingDiscovered`, and promotes the message to `.mention` (including any bot channel inside `dmAndMentionOnly` mode) if the attachment title/text matches user mention keywords.

## Core Invariants
1. **Never steal focus**: All overlay panels (`DedicatedBoardPanel`, `ToastPanel`) MUST subclass `NSPanel` with `.borderless, .nonactivatingPanel`, `canBecomeKey = false`, `canBecomeMain = false`, and show via `orderFrontRegardless()`. Never call `makeKeyAndOrderFront` or `NSApp.activate` for toast/board display (only `promptCustomDisplayName()` and `promptMentionKeywords()` activate to show modal input alerts). All custom interactive `NSView`s inside non-activating panels (`PillActionButton`, `ClickablePillView`, `ClickableAttachmentBox`, `BoardCardView`, `BotTickerBarView`, `ToastCardView`) MUST override `acceptsFirstMouse(for:) -> Bool { true }` and `mouseDown(with:)` so single clicks work immediately without window activation.
2. **Coordinate systems & timers**:
   - `DedicatedBoardPanel` uses **`screen.frame`** (covers the entire display including the menu-bar strip, level `.statusWindow + 1`), runs `clockTimer` on `RunLoop.main` `.common` mode, and invalidates it in `close()` and `deinit`.
   - `ToastPanel` (banner mode) uses **`screen.visibleFrame`** (level `.statusBar`), cancels `dismissTimer` in `close()` and `markClosing()`, preserves bottom-edge anchoring when updating height at `.bottomRight`, uses `ClickableAttachmentBox` + `PillActionButton`, and supports `ToastManager.switchDisplayStyle()` without dropping queued `boardGroups`.
   - AppKit coordinates use bottom-left primary origin, whereas `CGWindowListCopyWindowInfo` uses top-left primary origin.
   - `canvasContainer` uses AppKit bottom-left coordinates (`y = pad` is the bottom edge where `BotTickerBarView` sits when both `mainGroups` and `botGroups` exist).
3. **Priority classification & presentation**:
   - Order: `isPinned` cards first, then `mention` (P1) < `dm` (P1) < `group` (P2) < `bot` (P3).
   - Configured `mentionKeywords` (empty by default; editable via menu bar / board `⚙ 설정` → `알림 필터` → `멘션 키워드 설정...`) or `@Channel`/`@All` (when `includeChannelMention` is true) promotes any message (including `Dooray! News`) to `.mention` and triggers `reclassifyAllAndRefresh()` on live cards.
   - Human messages (`Sender: ...`) inside alert rooms stay `.group`; `Dooray! News` and generic bot/webhook/monitoring senders (`dooray!`, `watchdog`, `webhook`, `github`, `gitlab`, `jenkins`, `grafana`, `sentry`, `datadog`, `pagerduty`, `prometheus`, `alertmanager`, or `*bot*`/`*alarm*`/`*alert*`/`*notify*`/`*hook*`) map to `.bot` via `NotificationClassifier.isBotLike`.
   - When `mainGroups` (non-bot or pinned cards) is non-empty, unpinned `.bot` groups render in the bottom `BotTickerBarView` (`BOT N건`) rather than taking main grid slots.
   - `ToastPanel` highlights P1 banners with orange (`.mention`) or blue (`.dm`) borders, shows P1 badge pills, and renders `cleanBody`.
4. **Channel coalescing, header alignment & card UI**:
   - `ToastManager` groups board alerts into `ChannelCardGroup` by `channelId` (falling back to `title` before `channelId` is backfilled), queues board updates even while the target display is disconnected or `isBoardHidden` is true, updates group `title` on room rename, supports `autoExpireOption` pruning (preserving P1 when `keepHighPriorityOnAutoExpire` is true, and always preserving `isPinned` cards), protects `isPinned` cards on the first `clearBoard()` click and in `dismissBotGroups()`, keeps up to 15 closed cards in `dismissedHistory` for undo/restore (`restoreLastDismissed`, `restoreDismissed`), and sorts by `(isPinned, highestPriority, -latestDate)`.
   - `DedicatedBoardPanel` adapts layout for portrait monitors (`height > width * 1.15`) and narrow widths (`cols = 2` when `canvasW < 840`), preserves grid scroll offset (`activeScrollView`/`savedScrollY`) unless `highlightedGroupId != nil`, applies `fontScale.multiplier`, `backdropOpacity.alpha`, and `dimStandbyMode`, checks snooze expiration in `updateClocks()` (`onSnoozeExpired`), and runs `clockTimer` every `5.0s` on `RunLoop.main` `.common`.
   - Inside `BoardCardView`, `messages.prefix(maxMessagesToShow).reversed()` renders oldest → newest top-to-bottom, with matched mention keywords highlighted inline in bold orange inside both message bodies and `attachment.text` (`applyMentionHighlights`). `BoardCardView.makeAttachmentView` renders `NotificationAttachment` inside `ClickableAttachmentBox` with a left accent bar (`NSColor.fromDoorayColor`), blue title (with ` ↗` when `titleLink` is a valid `http`/`https` URL), and wrapping body (`.defaultLow` vertical compression resistance).
   - Card bottom actions (`📌` `pinButton`, `숨기기`/`숨김` `muteButton`, `✕ 닫기`/`✕` `closeButton`), `BotTickerBarView` close button, and board header controls (`displayButton`, `hideBoardButton`, `settingsButton`, `clearAllButton`) use custom `PillActionButton` (`NSView` subclass). Clickable header status pills (`statusPill` when permission denied, `pausedPill` when paused/snoozed, `filterPill` when filtered) use `ClickablePillView`. `BoardCardView.mouseUp` MUST check `pinButton`/`muteButton`/`closeButton` bounds before calling `onActivate()`.
   - **Board header alignment invariant**: `headerLeft` (including `pausedPill`) and `headerRight` MUST be pinned directly to `headerView.leading + 20` and `headerView.trailing - 20` with `detachesHiddenViews = true` and `.required` horizontal hugging on both stacks and `headerClockLabel` (never wrap them in an `.equalSpacing` outer stack).
   - **Natural Korean UI copy**: Never use unnatural counters like `"N방"` or `"누적 방 수"`; use `"대화방 N개"` (cards), `"BOT N건"` (bot ticker), `"중요 N건"` (sum of high-priority messages), and `"숨긴 대화방 관리"`.
   - **Pause, Snooze, Hide, Sound & Wake sync**: Toggling pause or timed snooze (`pausedUntil`) updates the menu bar icon (`unreadGroupCount`), `snoozeTimer`, and `DedicatedBoardPanel` (`pausedPill` + standby message + resume button). Toggling `isBoardHidden` updates menu bar (`eye.slash` + unread badge) and hides/restores `DedicatedBoardPanel` without dropping queued alerts. Optional P1 sound (`playSoundOnHighPriority`) is rate-limited (2s cooldown) and suppressed for test alerts (`bypassFilter: true` for `--send-test` / menu `sendTestToast`). `NSWorkspace.didWakeNotification` re-evaluates snooze timers, prunes expired alerts, and refreshes board layout and clocks immediately on wake.
5. **Flexible monitor targeting**:
   - `ScreenResolver.resolveTargetScreen(named:)` matches `screen.localizedName` exact first, then case-insensitive contains.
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
- **Single-instance lock**: Running `/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard` manually while the LaunchAgent is loaded will exit immediately due to `flock`. Always manage the daemon via `./install-launchagent.sh`, `./uninstall.sh`, or `launchctl`. CLI helper flags (`--send-test`, `--clear`, `--simulate-read-*`, `--probe-enrich`, `--status`, `--help`, `--version`) run before acquiring the lock and exit.
- **Top-level Swift entrypoint**: `Sources/main.swift` uses top-level execution (`app.run()`), so `build.sh` MUST compile WITHOUT `-parse-as-library`.
