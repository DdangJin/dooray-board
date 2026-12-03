# DoorayBoard Stage 2 → Stage 3 1:1 Parity & Refactoring Matrix

> **Purpose**: Strangler-pattern migration ledger mapping every existing runtime assertion in [`Tests/DoorayBoardTests.swift`](../Tests/DoorayBoardTests.swift) (**172 runtime assertions** across 167 active assertion sites) and every behavioral/operational contract in [`docs/DEVELOPMENT.md`](DEVELOPMENT.md), [`AGENTS.md`](../AGENTS.md), and [`ADR-0005`](adr/0005-zero-breakage-operational-compatibility.md) to its frozen Stage 2 target module, Stage 3 worker owner, and target SwiftPM test suite.

## Overview & Coverage Dashboard

| Metric | Count / Scope | Status |
|---|---|---|
| Legacy Runtime Assertions (`Tests/DoorayBoardTests.swift`) | **172** assertions (167 active sites; 5 assertions execute ×2 in 2-size loop at `L541–563`, plus 3 `else`-branch guards at `L258/267/273`) | Legacy runner active in Stage 2 (`./test.sh` stage 3) |
| Stage 2 Baseline SwiftPM Tests (`Core` / `Adapters` / `UI`) | **19** items (7 `DoorayBoardCoreTests` incl. 4 parameterized cases, 4 `DoorayBoardAdaptersTests`, 4 `PresenterTests`, 4 `OffscreenAppKitUITests`) | Passing (`swift test -Xswiftc -warnings-as-errors`) |
| `UserDefaults` Key Contract (`ADR-0005`) | **27** keys (`SettingsKey.allCases`) | **27/27 Baseline-Covered** (`AdaptersHarnessTests`) |
| Static & Architectural Invariants (`test.sh` stage 6) | **9** automated checks (4 legacy + 5 Stage 2 architectural/purity checks) | Active & Passing |

### Stage 3 Worker Ownership & Strangler Legend
- **Worker 1 (`domain-tdd`)**: `Sources/DoorayBoardCore/*`, `Tests/DoorayBoardCoreTests/*`
- **Worker 2 (`watchers-tdd`)**: `Sources/DoorayBoardAdapters/*`, `Tests/DoorayBoardAdaptersTests/*`
- **Worker 3 (`ui-shell-tdd`)**: `Sources/DoorayBoardUI/*`, `Sources/DoorayBoard/*`, `Sources/DoorayBoardScreenshots/*`, `Tests/DoorayBoardUITests/*`
- **Worker 4 (`parity-verifier`)**: `docs/PARITY_MATRIX.md` audit, `build.sh` / `install-launchagent.sh` / `test.sh`, CLI & runtime E2E, RSS/CPU regression, legacy removal gate
- **Status Legend**:
  - `[ ] Legacy-Only` — Still verified solely by `Tests/DoorayBoardTests.swift`; must be migrated via Red → Green → Refactor in Stage 3.
  - `[~] Baseline-Covered` — Core/UI/Adapter contract skeleton already tested in SwiftPM; full legacy edge cases migrate in Stage 3.
  - `[x] Migrated` — 100% covered in SwiftPM suite with parity verified.

---

## 1. 1:1 Assertion Parity Matrix (`Tests/DoorayBoardTests.swift`)

### Section Summary (Total = 172 Runtime Assertions)

| # | Legacy Section (`DoorayBoardTests.swift`) | Line Range | Runtime Assertions | Target SwiftPM Suite | Stage 3 Owner | Stage 2 Status |
|---|---|---|---:|---|---|---|
| 1 | Text Normalization & `MessageParser` | `L124–138` | 7 | `DoorayBoardCoreTests` | `domain-tdd` | `[ ] Legacy-Only` |
| 2 | Priority Classification & `MentionHighlighter` | `L141–173` | 6 | `DoorayBoardCoreTests` | `domain-tdd` | `[ ] Legacy-Only` |
| 3 | Deep Link, Cookie Hosts, Attachment URL & Tenant Parsing | `L176–229` | 18 | `DoorayBoardCoreTests` / `DoorayBoardAdaptersTests` | `domain-tdd` / `watchers-tdd` | `[~] Baseline-Covered` |
| 4 | Contextual Snooze & Quiet Hours | `L236–248` | 7 | `DoorayBoardCoreTests` | `domain-tdd` | `[~] Baseline-Covered` |
| 5 | `FocusModeWatcher` JSON Parser | `L256–273` | 3 | `DoorayBoardAdaptersTests` | `watchers-tdd` | `[ ] Legacy-Only` |
| 6 | `ToastManager` State Machine, Snooze, Deep-Link & Banner Wake | `L288–458` | 47 | `DoorayBoardCoreTests` / `DoorayBoardUITests` | `domain-tdd` / `ui-shell-tdd` | `[~] Baseline-Covered` |
| 7 | AppKit UI, Light Mode, VoiceOver, Narrow Header & Bot Menu | `L477–561` | 26 | `DoorayBoardUITests` | `ui-shell-tdd` | `[~] Baseline-Covered` |
| 8 | `DoorayLogWatcher` Integration | `L660–769` | 27 | `DoorayBoardAdaptersTests` | `watchers-tdd` | `[ ] Legacy-Only` |
| 9 | `UserNotedWatcher` Integration | `L798–874` | 12 | `DoorayBoardAdaptersTests` | `watchers-tdd` | `[ ] Legacy-Only` |
| 10 | `DoorayAttachmentEnricher` Matching & Cookie DB | `L894–993` | 19 | `DoorayBoardAdaptersTests` | `watchers-tdd` | `[~] Baseline-Covered` |
| **Total** | | `L124–993` | **172** | | | |

### Detailed Assertion Breakdown

#### 1.1 Text Normalization & `MessageParser` (7 assertions)
| Legacy Lines | Assertion(s) & Behavior | Target Test Suite | Owner | Status |
|---|---|---|---|---|
| `L124` | `DoorayTextNormalizer.normalizeMentions` strips `[@Name](dooray://...)` markdown | `DoorayBoardCoreTests` | `domain-tdd` | `[ ] Legacy-Only` |
| `L127–128` | `Dooray! 업무: ...` keeps `!` in bot sender & trims clean body (2 assertions) | `DoorayBoardCoreTests` | `domain-tdd` | `[ ] Legacy-Only` |
| `L131`, `L134` | Prose `Re:` and timestamp `14:00:` are NOT treated as sender prefix (2 assertions) | `DoorayBoardCoreTests` | `domain-tdd` | `[ ] Legacy-Only` |
| `L137–138` | Human sender extracted before markdown code fence; fence markers stripped (2 assertions) | `DoorayBoardCoreTests` | `domain-tdd` | `[ ] Legacy-Only` |

#### 1.2 Priority Classification & `MentionHighlighter` (6 assertions)
| Legacy Lines | Assertion(s) & Behavior | Target Test Suite | Owner | Status |
|---|---|---|---|---|
| `L141–145` | `Dooray! 업무` classifies as `.bot` (not `.dm`) | `DoorayBoardCoreTests` | `domain-tdd` | `[ ] Legacy-Only` |
| `L146–150` | No sender prefix without bot signals classifies as `.dm` | `DoorayBoardCoreTests` | `domain-tdd` | `[ ] Legacy-Only` |
| `L151–155` | Human sender inside alert-titled room classifies as `.group` | `DoorayBoardCoreTests` | `domain-tdd` | `[ ] Legacy-Only` |
| `L156–160` | Configured `mentionKeywords` promotes `Dooray! News` to `.mention` (P1) | `DoorayBoardCoreTests` | `domain-tdd` | `[ ] Legacy-Only` |
| `L163–172` | `MentionHighlighter.matchRanges` Unicode scalar boundary excludes `dev@all.com` & matches standalone `@All` (2 assertions) | `DoorayBoardCoreTests` | `domain-tdd` | `[ ] Legacy-Only` |

#### 1.3 Deep Link, Cookie Hosts, Attachment URL & Tenant Parsing (18 assertions)
| Legacy Lines | Assertion(s) & Behavior | Target Test Suite | Owner | Status |
|---|---|---|---|---|
| `L176–179` | `sanitizeDomain` trims scheme/slash, rejects spaces/invalid chars; `isStrictAsciiDigits` accepts digits, rejects query injection (4 assertions) | `DoorayBoardCoreTests` | `domain-tdd` | `[ ] Legacy-Only` |
| `L184–186` | `NotificationAttachment.validLinkURL` accepts `https`, rejects `javascript:` and `file:` (3 assertions) | `DoorayBoardCoreTests` | `domain-tdd` | `[ ] Legacy-Only` |
| `L188–208` | `candidateCookieHosts` exact-first + `.dooray.com` / `.gov-dooray.com` SSO parent, multi-level private domain, `.co.kr` public suffix block, nil/invalid host empty (7 assertions) | `DoorayBoardAdaptersTests` | `watchers-tdd` | `[ ] Legacy-Only` |
| `L217–229` | `parseDomain(fromConfigData:)` prefers `currentTenantId` + `accessDomainName`, falls back to `default == true`, `first`, returns `nil` on bad JSON (4 assertions) | `DoorayBoardAdaptersTests` | `watchers-tdd` | `[ ] Legacy-Only` |

#### 1.4 Contextual Snooze & Quiet Hours (7 assertions)
| Legacy Lines | Assertion(s) & Behavior | Target Test Suite | Owner | Status |
|---|---|---|---|---|
| `L236–240` | `ContextualSnoozeHelper.options` morning (3), afternoon (2), evening (1 + exact `"내일 오전 9시 (내일 09:00)"` label) (4 assertions) | `DoorayBoardCoreTests` | `domain-tdd` | `[ ] Legacy-Only` |
| `L244–245` | `ContextualSnoozeHelper.formatWakeTime` formats same-day `HH:mm` and next-day `"내일 09:00"` (2 assertions) | `DoorayBoardCoreTests` | `domain-tdd` | `[ ] Legacy-Only` |
| `L248` | `QuietHoursOption.weekdays9to18.isQuiet` treats weekend as quiet | `DoorayBoardCoreTests` | `domain-tdd` | `[~] Baseline-Covered` |

#### 1.5 `FocusModeWatcher` JSON Parser (3 active assertions + 3 `else` guards)
| Legacy Lines | Assertion(s) & Behavior | Target Test Suite | Owner | Status |
|---|---|---|---|---|
| `L256` (`L258`) | Future `assertionDetailsUserVisibleEndDate` parses `.active(endDate != nil)` | `DoorayBoardAdaptersTests` | `watchers-tdd` | `[ ] Legacy-Only` |
| `L265` (`L267`) | Expired `assertionDetailsUserVisibleEndDate` parses `.inactive` | `DoorayBoardAdaptersTests` | `watchers-tdd` | `[ ] Legacy-Only` |
| `L271` (`L273`) | Malformed JSON produces `.transientParseError` | `DoorayBoardAdaptersTests` | `watchers-tdd` | `[ ] Legacy-Only` |

#### 1.6 `ToastManager` → `BoardEngine` & `OverlayCoordinator` (47 assertions)
| Legacy Lines | Assertion(s) & Behavior | Target Test Suite | Owner | Status |
|---|---|---|---|---|
| `L288–291` | `showBatch` inserts & sorts priorities `.dm < .group < .bot` in one pass (4 assertions) | `DoorayBoardCoreTests` | `domain-tdd` | `[~] Baseline-Covered` |
| `L297–302` | `togglePin` + `clearBoard(includePinned: false)` preserves pinned card, archives `.reversed()` undo history, `restoreLastDismissed` recovers identity (4 assertions) | `DoorayBoardCoreTests` | `domain-tdd` | `[ ] Legacy-Only` |
| `L307–312` | `snoozeGroup` moves card to `snoozedCards`; `backfillChannelId` updates snoozed group & returns messages for enrichment (4 assertions) | `DoorayBoardCoreTests` | `domain-tdd` | `[ ] Legacy-Only` |
| `L321–324` | `applyAttachment` enriches snoozed card, updates `cachedAttachment`, auto-wakes & promotes to `.mention` (4 assertions) | `DoorayBoardCoreTests` | `domain-tdd` | `[ ] Legacy-Only` |
| `L329–332` | `applyFilterChanges` strips non-P1 `snoozedCards` in `.dmAndMentionOnly` (2 assertions) | `DoorayBoardCoreTests` | `domain-tdd` | `[ ] Legacy-Only` |
| `L348–351` | `snoozeGroup` merges duplicate snoozed entries by `channelId` & `markChannelRead` clears matching snoozed card (3 assertions) | `DoorayBoardCoreTests` | `domain-tdd` | `[ ] Legacy-Only` |
| `L359–360` | New incoming message wakes snoozed card while preserving prior snoozed messages (2 assertions) | `DoorayBoardCoreTests` | `domain-tdd` | `[ ] Legacy-Only` |
| `L364–391` | `shouldUseDeepLink` matrix: default deep-link, Option-click inversion, disabled deep-link, active channel no-reload, cold start, non-numeric channel guard (7 assertions) | `DoorayBoardCoreTests` | `domain-tdd` | `[ ] Legacy-Only` |
| `L408–441` | `activateBoardGroup` / `activateGroupOrBanner` / `openTopPriorityRoom` / `openGroupAttachmentLink` retain unread cards until `markChannelRead` syncs (16 assertions) | `DoorayBoardCoreTests` | `domain-tdd` | `[ ] Legacy-Only` |
| `L458` | Waking snoozed card in `.banner` display mode displays banner instead of silent drop (1 assertion) | `DoorayBoardUITests` | `ui-shell-tdd` | `[ ] Legacy-Only` |

#### 1.7 AppKit UI, Light Mode, VoiceOver, Narrow Header & Bot Ticker Menu (26 runtime assertions)
| Legacy Lines | Assertion(s) & Behavior | Target Test Suite | Owner | Status |
|---|---|---|---|---|
| `L477–485` | `ToastPanel` `.nonactivatingPanel`, `!canBecomeKey && !canBecomeMain`, `.darkAqua`, `ToastCardView` container (`isAccessibilityElement == false`, `.group`, label) (7 assertions) | `DoorayBoardUITests` | `ui-shell-tdd` | `[~] Baseline-Covered` |
| `L502` | Banner body & attachment text luminance `>= 0.45` inside `.aqua` Light Mode | `DoorayBoardUITests` | `ui-shell-tdd` | `[~] Baseline-Covered` |
| `L505–507` | Numeric-only `PillActionButton` is `.button` element preferring descriptive `toolTip` for VoiceOver (3 assertions) | `DoorayBoardUITests` | `ui-shell-tdd` | `[~] Baseline-Covered` |
| `L526–528` | `BoardCardView` acts as `.group` VoiceOver container with room title summary (3 assertions) | `DoorayBoardUITests` | `ui-shell-tdd` | `[~] Baseline-Covered` |
| `L531–532` | `BotTickerBarView` acts as `.group` VoiceOver container (2 assertions) | `DoorayBoardUITests` | `ui-shell-tdd` | `[~] Baseline-Covered` |
| `L554–561` | `DedicatedBoardPanel` at `960×540` & `720×1280` (×2 loop = 10 assertions): header non-overlap (`leftRect.maxX <= rightRect.minX + 0.5`), `!canBecomeKey && !canBecomeMain`, `.darkAqua`, Bot Ticker menu direct action + `"개별 관리"` submenu | `DoorayBoardUITests` | `ui-shell-tdd` | `[~] Baseline-Covered` |

#### 1.8 `DoorayLogWatcher` Integration (27 assertions)
| Legacy Lines | Assertion(s) & Behavior | Target Test Suite | Owner | Status |
|---|---|---|---|---|
| `L660–671` | Split multi-byte UTF-8 line buffered until `0x0A`, decoded intact & emits `onChannelMappingDiscovered` (3 assertions) | `DoorayBoardAdaptersTests` | `watchers-tdd` | `[ ] Legacy-Only` |
| `L685–698` | `TenantDataStore` `onChannelRead`, `activeChannelId`, no-op `A -> A` suppression, `1.5s` read suppression window, `"null"` clear (7 assertions) | `DoorayBoardAdaptersTests` | `watchers-tdd` | `[ ] Legacy-Only` |
| `L704–727` | `CountStore` unread decrement read, transient `107 -> 0 -> 107` cancellation, `0` debounce confirmation, `DEEP LINK` reload window extension + suppression (8 assertions) | `DoorayBoardAdaptersTests` | `watchers-tdd` | `[ ] Legacy-Only` |
| `L732–739` | Post-reload `TenantDataStore` hydration waits for actual `CountStore` decrease before emitting `onChannelRead`, subsequent switch emits immediately (6 assertions) | `DoorayBoardAdaptersTests` | `watchers-tdd` | `[ ] Legacy-Only` |
| `L749–769` | APFS `rename()` inode rotation reset, truncation (`size < offset`) reset, startup seeding from `YYYY-MM-DD.log` (3 assertions) | `DoorayBoardAdaptersTests` | `watchers-tdd` | `[~] Baseline-Covered` |

#### 1.9 `UserNotedWatcher` Integration (12 assertions)
| Legacy Lines | Assertion(s) & Behavior | Target Test Suite | Owner | Status |
|---|---|---|---|---|
| `L798–799` | Cold start seeds `COALESCE(MAX(rec_id), 0)` without replaying historical rows; enters healthy `.watching` (2 assertions) | `DoorayBoardAdaptersTests` | `watchers-tdd` | `[ ] Legacy-Only` |
| `L809–816` | Skips corrupt plist blob, emits valid row, advances cursor past highest `rec_id` without duplicates (4 assertions) | `DoorayBoardAdaptersTests` | `watchers-tdd` | `[ ] Legacy-Only` |
| `L824–832` | Compaction reset (`MAX(rec_id) < lastSeenRecId`) sets cursor without replaying old row & resumes emitting (2 assertions) | `DoorayBoardAdaptersTests` | `watchers-tdd` | `[ ] Legacy-Only` |
| `L848` | APFS DB inode recreation re-resolves `app_id` and immediately emits new arrival (1 assertion) | `DoorayBoardAdaptersTests` | `watchers-tdd` | `[ ] Legacy-Only` |
| `L865–874` | `.appNotFound` state -> recovery sets `shouldEmitOnFirstInit = true` and emits immediately (3 assertions) | `DoorayBoardAdaptersTests` | `watchers-tdd` | `[ ] Legacy-Only` |

#### 1.10 `DoorayAttachmentEnricher` Matching & Cookie DB (19 assertions)
| Legacy Lines | Assertion(s) & Behavior | Target Test Suite | Owner | Status |
|---|---|---|---|---|
| `L894–922` | `extractAttachment`: title, mention normalization, `titleLink`, `colorHex`, `extraCount`, `fields`+`pretext` synthesis, `fallback` trim, whitespace-only nil (9 assertions) | `DoorayBoardAdaptersTests` | `watchers-tdd` | `[ ] Legacy-Only` |
| `L946–969` | `matchAttachment`: ±120s normalized text match, >120s reject, ≤15s empty-text fallback, mismatch non-empty non-cross-attach (4 assertions) | `DoorayBoardAdaptersTests` | `watchers-tdd` | `[ ] Legacy-Only` |
| `L983–993` | `:memory:` `sqlite3_backup_init` cookie lookup: `.dooray.com` SSO parent fallback, cross-domain isolation, nil host, exact tenant `host_key` priority, per-host cache isolation (6 assertions) | `DoorayBoardAdaptersTests` | `watchers-tdd` | `[~] Baseline-Covered` |

---

## 2. `docs/DEVELOPMENT.md`, `AGENTS.md` & `ADR-0005` Invariant Matrix

### 2.1 Watcher & Data Contracts (`DEVELOPMENT.md §1`)
| Contract Area | Invariant to Preserve | Verification Tier | Owner | Stage 2 Status |
|---|---|---|---|---|
| `UserNotedWatcher` | `SQLITE_OPEN_READONLY` only, close after each query; `kqueue` (`isRunning`, `dirSource == nil` guard, re-open on `.delete/.revoke/.rename`) + `stat()` polling (`0.5s` / `2.0s` Low Power / `3.0s` display sleep); 3s retry throttle; `NSLock` on `status`; commit `lastSignature` only on success; burst cap `<= 20` | Static grep + `DoorayBoardAdaptersTests` | `watchers-tdd` | `[~] Baseline-Covered` |
| `DoorayLogWatcher` | Open `FileHandle` first then `fstat` on FD (no TOCTOU); 1 MB byte buffer cap; strict ASCII digit `channelId`; 500-entry title cache prune keeping `"Dooray! News"`; 200-entry/12h `lastReadAtByChannel` prune; reload `1.2s`/`3.0s` debounce | `DoorayBoardAdaptersTests` | `watchers-tdd` | `[ ] Legacy-Only` |
| `DoorayDeepLinkResolver` | `config.json` live `StatSnapshot` invalidation; no hardcoded tenant; build `dooray-messenger-pubo://` only when domain non-empty and both IDs strict ASCII digits | `DoorayBoardAdaptersTests` | `watchers-tdd` | `[ ] Legacy-Only` |
| `DoorayAttachmentEnricher` | 6.5s timeout; `NoRedirectSessionDelegate`; `:memory:` backup (`SQLITE_DONE` + `SQLITE_OK`, 0 temp files); 60s host-scoped cache cleared on 301–308/401/403; FIFO 300 `attemptedIds`; 1.0s retry; **never log/persist `SESSION`** | Static grep + `DoorayBoardAdaptersTests` (`StubURLProtocol`) | `watchers-tdd` | `[~] Baseline-Covered` |
| `FocusModeWatcher` | Read-only `kqueue` on `~/Library/DoNotDisturb/DB`; `.noAccess` resets focus to `false` without spin loops; `focusSyncOverrideUntil` isolated from `quietHoursOverrideUntil` | `DoorayBoardCoreTests` + `DoorayBoardAdaptersTests` | `watchers-tdd` / `domain-tdd` | `[~] Baseline-Covered` |
| `GlobalHotKeyManager` | Carbon `RegisterEventHotKey` (no Accessibility prompt): `⌃⌥⌘B/P/C/Z/O`; ignored while screen-locked; board hotkeys only in `.dedicatedBoard` | `DoorayBoardAdaptersTests` / Runtime check | `watchers-tdd` | `[ ] Legacy-Only` |
| TCC Handling | Never bypass Full Disk Access; `.permissionDenied(rc)` on `EPERM`/`EACCES`/`SQLITE_CANTOPEN` → `⚠️` badge + 3s retry | `DoorayBoardAdaptersTests` + `--status` | `watchers-tdd` / `parity-verifier` | `[~] Baseline-Covered` |

### 2.2 UI, Layout, State & Accessibility (`DEVELOPMENT.md §2` & `AGENTS.md`)
| Contract Area | Invariant to Preserve | Verification Tier | Owner | Stage 2 Status |
|---|---|---|---|---|
| Non-Focus-Stealing Panels | `NSPanel` `.borderless, .nonactivatingPanel`, `.darkAqua`, `canBecomeKey/Main == false`, shown via `orderFrontRegardless()` only; never `makeKeyAndOrderFront` / `NSApp.activate` for display; modal prompts at `statusWindow + 2` + `installMainMenu()` | Static grep + `OffscreenAppKitUITests` | `ui-shell-tdd` | `[~] Baseline-Covered` |
| Mouse, Hover & Sharing | `acceptsFirstMouse -> true`; `BoardCardView.mouseUp` checks action button bounds before `onActivate`; hover sync against `visibleRect`, after `menu.popUp`, and in `viewDidHide()`; `sharingType` follows `hideFromScreenSharing`; screen lock hides overlays while keeping cards | `OffscreenAppKitUITests` | `ui-shell-tdd` | `[~] Baseline-Covered` |
| Coordinates & Timers | Board uses `screen.frame` (`.statusWindow + 1`), suspends `clockTimer` when occluded/asleep, invalidates in `close()`/`deinit`; Banner uses `screen.visibleFrame` (`.statusBar`), `.bottomRight` upward anchor; `BotTickerBarView` at `y = pad` | `DoorayBoardUITests` | `ui-shell-tdd` | `[ ] Legacy-Only` |
| State Machine Edge Cases | FIFO 2000 `countedHandledMessageOrder`; burst coalescing; symmetric `snoozedCards`; `dmAndMentionOnly` pruning; `replayLatest()` preserves attachment + `.mention`; `BoardEngine` memory-pressure trimming; `Preferences.isEffectivelyPaused` side-effect-free | `DoorayBoardCoreTests` (`FakeClock`/`FakeScheduler`) | `domain-tdd` | `[~] Baseline-Covered` |
| Narrow/Portrait & OLED Standby | Progressive compaction `<1180`/`<1080`/`<840`/`<760`; `headerLeft` leading+20 & `headerRight` trailing-20 (`detachesHiddenViews`, `.required` hugging); `dimStandbyMode` ≤12pt minute pixel shift | `PresenterTests` + `OffscreenAppKitUITests` | `ui-shell-tdd` | `[~] Baseline-Covered` |
| Accessibility & Power | Honor `Reduce Motion`, `Increase Contrast`, `Reduce Transparency`, `Low Power Mode`, VoiceOver `.group`/`.button` tree; observe sleep/wake/clock/TZ changes | `DoorayBoardCoreTests` + `OffscreenAppKitUITests` | `domain-tdd` / `ui-shell-tdd` | `[~] Baseline-Covered` |
| Korean Copy & Counters | Natural counters `"대화방 N개"`, `"BOT N건"`, `"중요 N건"`, `"숨긴 대화방 관리"`; never bare `"[0-9]+방"` | Static grep + `PresenterTests` | `ui-shell-tdd` / `parity-verifier` | `[~] Baseline-Covered` |

### 2.3 Operational Compatibility & Runtime Verification (`DEVELOPMENT.md §3–§4` & `ADR-0005`)
| Contract Area | Invariant to Preserve | Verification Tier | Owner | Stage 2 Status |
|---|---|---|---|---|
| 27 `UserDefaults` Keys | Exact key names & value formats (`mutedTitles` ↔ `hiddenChannelTitles`, `"fullScreen"` → `.dedicatedBoard`, etc.) | `AdaptersHarnessTests.legacy27KeysRoundTrip` | `watchers-tdd` | `[~] Baseline-Covered` |
| CLI Interface & Exit Codes | `--send-test` (`--title/--body/--channel-id/--attachment-*`), `--clear`, `--simulate-read-channel`, `--simulate-read-all`, `--probe-enrich`, `--status`, `--display`, `-v/--version`, `-h/--help`, ignore `-psn_*`, unknown flag exits `2` | `DoorayBoard` CLI tests + Runtime E2E | `ui-shell-tdd` / `parity-verifier` | `[ ] Legacy-Only` |
| Single-Instance Lock & Signals | `/tmp/dooray-board-<uid>.lock` (`O_CREAT|O_RDWR|O_CLOEXEC|O_NOFOLLOW|O_NONBLOCK`, `S_IFREG` + UID check, `fchmod 0o600`, `flock LOCK_EX|LOCK_NB`); clean `SIGTERM`/`SIGINT` shutdown | `DoorayBoard` integration test + Runtime E2E | `ui-shell-tdd` / `parity-verifier` | `[ ] Legacy-Only` |
| Build, Signing, TCC & LaunchAgent | `build.sh` wraps `.build/release/DoorayBoard` into `/Applications/DoorayBoard.app` (`io.github.ddangjin.dooray-board`), signs with `DoorayBoard Local Signer`, preserves TCC (`--status`), `install-launchagent.sh` runs cleanly | Wave 2/3 E2E (`POC_RESULTS.md` Gate 1 baseline) | `parity-verifier` | `[~] Baseline-Covered` |
| Screenshot Helper Separation (`ADR-0004`) | `DoorayBoardScreenshots` generates the 4 `docs/images/*.png` files cleanly outside test targets | `DoorayBoardScreenshots` run in Wave 3 | `ui-shell-tdd` / `parity-verifier` | `[ ] Legacy-Only` |
| Resource Ceiling (`ADR-0006`) | Final wired release binary idle RSS within `+20%` of `v1.9.1` baseline (`97,776–108,688 KB`) and `0.0%` idle CPU | Wave 3 RSS/CPU benchmark | `parity-verifier` | `[~] Baseline-Covered` |

---

## 3. Legacy → Canonical Frozen Symbol Mapping (`GLOSSARY.md` + `ADR-0002`)

| Legacy Symbol (`Sources/*.swift`) | Frozen Canonical Symbol | Target Module |
|---|---|---|
| `Preferences.shared` | `SettingsSnapshot` + `SettingsStorePort` / `UserDefaultsSettingsStore` | `DoorayBoardCore` / `DoorayBoardAdapters` |
| `DisplayStyle` | `DisplayMode` (`.dedicatedBoard`, `.banner`; reads `"fullScreen"`) | `DoorayBoardCore` |
| `ToastPosition` | `BannerPosition` (persisted under `"toastPosition"`) | `DoorayBoardCore` |
| `mutedTitles` (in-memory) | `hiddenChannelTitles` (persisted under `"mutedTitles"`) | `DoorayBoardCore` / `DoorayBoardAdapters` |
| `NotificationPriority` | `PriorityTier` | `DoorayBoardCore` |
| `ChannelCardGroup` | `ChannelCard` | `DoorayBoardCore` |
| `(id, title, wakeAt)` tuple | `SnoozedCard` | `DoorayBoardCore` |
| `ScreenResolver` | `ScreenMatcher` (`Core`) + `ScreenBridge` (`UI`) | `DoorayBoardCore` / `DoorayBoardUI` |
| `NSColor.fromDoorayColor` | `DoorayColorParser` (`Core`) + `NSColor.fromDoorayRGB` (`UI`) | `DoorayBoardCore` / `DoorayBoardUI` |
| `MotionPreferences` | `MotionPolicy` (`Core`) + `WorkspacePort.accessibilityMotionInput()` | `DoorayBoardCore` / `DoorayBoardAdapters` |
| `ToastManager` (state + UI) | `BoardEngineProtocol` (`Core`) + `OverlayCoordinatorProtocol` (`UI`) | `DoorayBoardCore` / `DoorayBoardUI` |
| `ToastPanel` / `ToastCardView` | `BannerPanel` / `BannerCardView` (thin `NonActivatingOverlayPanel` + `BannerPresenter`) | `DoorayBoardUI` |
| `DedicatedBoardPanel` | `DedicatedBoardPanel` + `BoardPresenterProtocol` (`BoardViewState`) | `DoorayBoardUI` |

---

## 4. Stage 3 Wave 3 Legacy Removal Exit Criteria

Legacy `Sources/*.swift` (9 root files) and `Tests/DoorayBoardTests.swift` MUST NOT be removed until **Worker 4 (`parity-verifier`)** confirms all of the following:
1. All **172** assertions in Section 1 and all invariants in Section 2 are marked `[x] Migrated` in this matrix.
2. `swift build -c release -Xswiftc -warnings-as-errors` and `swift test -Xswiftc -warnings-as-errors` pass with 0 warnings and 0 failures.
3. `test.sh` passes all static & architectural invariant checks with legacy files removed.
4. `build.sh` + `install-launchagent.sh` deploy `/Applications/DoorayBoard.app`, `codesign --verify --deep --strict` passes, `DEVELOPMENT.md §4` CLI E2E checks pass, TCC remains valid without re-grant, and idle RSS/CPU meets the ADR-0006 non-regression ceiling (`<= 117,331 KB` conservative / `+20%` of `v1.9.1`).
