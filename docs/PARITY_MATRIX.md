# DoorayBoard Stage 2 → Stage 3 1:1 Parity & Refactoring Matrix

> [!NOTE]
> Historical migration record, not the current test inventory. The local notification and Messenger log watchers were retired in favor of [server delivery](ARCHITECTURE.md).

> **Purpose**: Strangler-pattern migration ledger mapping every existing runtime assertion in legacy `Tests/DoorayBoardTests.swift` (**172 runtime assertions** across 167 active assertion sites) and every behavioral/operational contract in [`docs/DEVELOPMENT.md`](DEVELOPMENT.md), [`AGENTS.md`](../AGENTS.md), and [`ADR-0005`](adr/0005-zero-breakage-operational-compatibility.md) to its frozen Stage 2 target module, Stage 3 worker owner, and SwiftPM test suite.

## Overview & Coverage Dashboard

| Metric | Count / Scope | Status |
|---|---|---|
| Legacy Runtime Assertions (`Tests/DoorayBoardTests.swift` `L124–993`) | **172/172** assertions (167 active sites; 5 assertions execute ×2 in 2-size loop at `L541–563`, plus 3 `else`-branch guards at `L258/267/273`) | **172/172 `[x] Migrated`** (100% parity verified) |
| SwiftPM Test Suite (`Core` / `Adapters` / `UI`) | Wave 3 완료 시점 **85** tests → 현행 (`v1.16.0`, 전 타깃 Swift 6 엄격 동시성) | `./test.sh`에서 XCTest와 Swift Testing 결과를 타깃별로 확인 |
| `UserDefaults` Key Contract (`ADR-0005`) | **27/27** 레거시 호환 + **17** 확장 설정 (`44/44` `SettingsKey.allCases`) | **44/44 `[x] Migrated`** (`AdaptersHarnessTests.settingsKeysRoundTrip`) |
| Static & Architectural Invariants (`test.sh` stage 4/4) | **16** automated checks (기존 11종 + `QuickControlPanel` `sharingType`, `"✕ "`/`"↩ "` 금지, `SettingsWindowController` `bell.slash.fill`/`AppDelegate` `customStartMinute:`, E2E 계약 스위트 3종 검증, `./bump-version.sh --check` 버전·릴리즈 배지 동기화) | Active & Passing |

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

| # | Legacy Section (`DoorayBoardTests.swift`) | Line Range | Runtime Assertions | Target SwiftPM Suite | Stage 3 Owner | Stage 3 Status |
|---|---|---|---:|---|---|---|
| 1 | Text Normalization & `MessageParser` | `L124–138` | 7 | `DoorayBoardCoreTests` | `domain-tdd` | `[x] Migrated` (7/7) |
| 2 | Priority Classification & `MentionHighlighter` | `L141–173` | 6 | `DoorayBoardCoreTests` | `domain-tdd` | `[x] Migrated` (6/6) |
| 3 | Deep Link, Cookie Hosts, Attachment URL & Tenant Parsing | `L176–229` | 18 | `DoorayBoardCoreTests` / `DoorayBoardAdaptersTests` | `domain-tdd` / `watchers-tdd` | `[x] Migrated` (18/18) |
| 4 | Contextual Snooze & Quiet Hours | `L236–248` | 7 | `DoorayBoardCoreTests` | `domain-tdd` | `[x] Migrated` (7/7) |
| 5 | `FocusModeWatcher` JSON Parser | `L256–273` | 3 | `DoorayBoardAdaptersTests` | `watchers-tdd` | `[x] Migrated` (3/3) |
| 6 | `ToastManager` State Machine, Snooze, Deep-Link & Banner Wake | `L288–458` | 47 | `DoorayBoardCoreTests` / `DoorayBoardUITests` | `domain-tdd` / `ui-shell-tdd` | `[x] Migrated` (47/47) |
| 7 | AppKit UI, Light Mode, VoiceOver, Narrow Header & Bot Ticker Menu | `L477–561` | 26 | `DoorayBoardUITests` | `ui-shell-tdd` | `[x] Migrated` (26/26) |
| 8 | `DoorayLogWatcher` Integration | `L660–769` | 27 | `DoorayBoardAdaptersTests` | `watchers-tdd` | `[x] Migrated` (27/27) |
| 9 | `UserNotedWatcher` Integration | `L798–874` | 12 | `DoorayBoardAdaptersTests` | `watchers-tdd` | `[x] Migrated` (12/12) |
| 10 | `DoorayAttachmentEnricher` Matching & Cookie DB | `L894–993` | 19 | `DoorayBoardAdaptersTests` | `watchers-tdd` | `[x] Migrated` (19/19) |
| **Total** | | `L124–993` | **172** | | | **`[x] Migrated` (172/172)** |

### Detailed Assertion Breakdown

#### 1.1 Text Normalization & `MessageParser` (7/7 assertions)
| Legacy Lines | Assertion(s) & Behavior | SwiftPM Suite & Method | Owner | Status |
|---|---|---|---|---|
| `L124` | `DoorayTextNormalizer.normalizeMentions` strips `[@Name](dooray://...)` markdown | `ParsingAndClassificationTests.normalizeMentions` | `domain-tdd` | `[x] Migrated` |
| `L127–128` | `Dooray! 업무: ...` keeps `!` in bot sender & trims clean body (2 assertions) | `ParsingAndClassificationTests.parseDoorayBotSender` | `domain-tdd` | `[x] Migrated` |
| `L131`, `L134` | Prose `Re:` and timestamp `14:00:` are NOT treated as sender prefix (2 assertions) | `ParsingAndClassificationTests.rejectProseAndTimestampSenders` | `domain-tdd` | `[x] Migrated` |
| `L137–138` | Human sender extracted before markdown code fence; fence markers stripped (2 assertions) | `ParsingAndClassificationTests.parseCodeFenceMessage` | `domain-tdd` | `[x] Migrated` |

#### 1.2 Priority Classification & `MentionHighlighter` (6/6 assertions)
| Legacy Lines | Assertion(s) & Behavior | SwiftPM Suite & Method | Owner | Status |
|---|---|---|---|---|
| `L141–145` | `Dooray! 업무` classifies as `.bot` (not `.dm`) | `ParsingAndClassificationTests.priorityClassification` | `domain-tdd` | `[x] Migrated` |
| `L146–150` | No sender prefix without bot signals classifies as `.dm` | `ParsingAndClassificationTests.priorityClassification` | `domain-tdd` | `[x] Migrated` |
| `L151–155` | Human sender inside alert-titled room classifies as `.group` | `ParsingAndClassificationTests.priorityClassification` | `domain-tdd` | `[x] Migrated` |
| `L156–160` | Configured `mentionKeywords` promotes `Dooray! News` to `.mention` (P1) | `ParsingAndClassificationTests.priorityClassification` | `domain-tdd` | `[x] Migrated` |
| `L163–172` | `MentionHighlighter.matchRanges` Unicode scalar boundary excludes `dev@all.com` & matches standalone `@All` (2 assertions) | `ParsingAndClassificationTests.mentionHighlighterBoundaries` | `domain-tdd` | `[x] Migrated` |

#### 1.3 Deep Link, Cookie Hosts, Attachment URL & Tenant Parsing (18/18 assertions)
| Legacy Lines | Assertion(s) & Behavior | SwiftPM Suite & Method | Owner | Status |
|---|---|---|---|---|
| `L176–179` | `sanitizeDomain` trims scheme/slash, rejects spaces/invalid chars; `isStrictAsciiDigits` accepts digits, rejects query injection (4 assertions) | `ParsingAndClassificationTests.deepLinkValidation`, `DeepLinkAndFocusTests.sanitizeDomainAndAsciiDigits` | `domain-tdd` | `[x] Migrated` |
| `L184–186` | `NotificationAttachment.validLinkURL` accepts `https`, rejects `javascript:` and `file:` (3 assertions) | `ParsingAndClassificationTests.attachmentValidLinkURL` | `domain-tdd` | `[x] Migrated` |
| `L188–208` | `candidateCookieHosts` exact-first + `.dooray.com` / `.gov-dooray.com` SSO parent, multi-level private domain, `.co.kr` public suffix block, nil/invalid host empty (7 assertions) | `DoorayAttachmentEnricherTests.candidateCookieHosts` | `watchers-tdd` | `[x] Migrated` |
| `L217–229` | `parseDomain(fromConfigData:)` prefers `currentTenantId` + `accessDomainName`, falls back to `default == true`, `first`, returns `nil` on bad JSON (4 assertions) | `DeepLinkAndFocusTests.parseDomainPrecedence` | `watchers-tdd` | `[x] Migrated` |

#### 1.4 Contextual Snooze & Quiet Hours (7/7 assertions)
| Legacy Lines | Assertion(s) & Behavior | SwiftPM Suite & Method | Owner | Status |
|---|---|---|---|---|
| `L236–240` | `ContextualSnoozeHelper.options` morning (3), afternoon (2), evening (1 + exact `"내일 오전 9시 (내일 09:00)"` label) (4 assertions) | `ParsingAndClassificationTests.contextualSnoozeAndQuietHours` | `domain-tdd` | `[x] Migrated` |
| `L244–245` | `ContextualSnoozeHelper.formatWakeTime` formats same-day `HH:mm` and next-day `"내일 09:00"` (2 assertions) | `ParsingAndClassificationTests.contextualSnoozeAndQuietHours` | `domain-tdd` | `[x] Migrated` |
| `L248` | `QuietHoursOption.weekdays9to18.isQuiet` treats weekend as quiet | `ParsingAndClassificationTests.contextualSnoozeAndQuietHours` | `domain-tdd` | `[x] Migrated` |

#### 1.5 `FocusModeWatcher` JSON Parser (3/3 active assertions + 3 `else` guards)
| Legacy Lines | Assertion(s) & Behavior | SwiftPM Suite & Method | Owner | Status |
|---|---|---|---|---|
| `L256` (`L258`) | Future `assertionDetailsUserVisibleEndDate` parses `.active(endDate != nil)` | `DeepLinkAndFocusTests.focusAssertionsParser` | `watchers-tdd` | `[x] Migrated` |
| `L265` (`L267`) | Expired `assertionDetailsUserVisibleEndDate` parses `.inactive` | `DeepLinkAndFocusTests.focusAssertionsParser` | `watchers-tdd` | `[x] Migrated` |
| `L271` (`L273`) | Malformed JSON produces `.transientParseError` | `DeepLinkAndFocusTests.focusAssertionsParser` | `watchers-tdd` | `[x] Migrated` |

#### 1.6 `ToastManager` → `BoardEngine` & `OverlayCoordinator` (47/47 assertions)
| Legacy Lines | Assertion(s) & Behavior | SwiftPM Suite & Method | Owner | Status |
|---|---|---|---|---|
| `L288–291` | `showBatch` inserts & sorts priorities `.dm < .group < .bot` in one pass (4 assertions) | `BoardEngineTests.batchingPinClearAndUndoOrder` | `domain-tdd` | `[x] Migrated` |
| `L297–302` | `togglePin` + `clearBoard(includePinned: false)` preserves pinned card, archives `.reversed()` undo history, `restoreLastDismissed` recovers identity (4 assertions) | `BoardEngineTests.batchingPinClearAndUndoOrder` | `domain-tdd` | `[x] Migrated` |
| `L307–312` | `snoozeCard` moves card to `snoozedCards`; `backfillChannelId` updates snoozed group & returns messages for enrichment (4 assertions) | `BoardEngineTests.snoozeBackfillAttachmentPromotion` | `domain-tdd` | `[x] Migrated` |
| `L321–324` | `applyAttachment` enriches snoozed card, updates `cachedAttachment`, auto-wakes & promotes to `.mention` (4 assertions) | `BoardEngineTests.snoozeBackfillAttachmentPromotion` | `domain-tdd` | `[x] Migrated` |
| `L329–332` | `applyFilterChanges` strips non-P1 `snoozedCards` in `.dmAndMentionOnly` (2 assertions) | `BoardEngineTests.applyFilterChangesStripsSnoozedNonP1` | `domain-tdd` | `[x] Migrated` |
| `L348–351` | `snoozeCard` merges duplicate snoozed entries by `channelId` & `markChannelRead` clears matching snoozed card (3 assertions) | `BoardEngineTests.duplicateSnoozeMergeAndReadSync` | `domain-tdd` | `[x] Migrated` |
| `L359–360` | New incoming message wakes snoozed card while preserving prior snoozed messages (2 assertions) | `BoardEngineTests.incomingMessageWakesSnoozedAndPreservesMessages` | `domain-tdd` | `[x] Migrated` |
| `L364–391` | `shouldUseDeepLink` matrix: default deep-link, Option-click inversion, disabled deep-link, active channel no-reload, cold start, non-numeric channel guard (7 assertions) | `BoardEngineTests.shouldUseDeepLinkMatrix` | `domain-tdd` | `[x] Migrated` |
| `L408–441` | `activateCard` / `openTopPriorityCard` / `openAttachmentLink` retain unread cards until `markChannelRead` syncs, plus banner-mode activation parity (16 assertions) | `BoardEngineTests.activationRetainsUnreadCardsUntilRead`, `BoardEngineTests.bannerModeActivationParity` | `domain-tdd` | `[x] Migrated` |
| `L458` | Waking snoozed card in `.banner` display mode displays banner instead of silent drop (1 assertion) | `BoardEngineTests.wakeSnoozedCardInBannerModeEmitsShowBanner`, `BannerAndBoardUITests.testOverlayCoordinatorBannerWakeAndScreenLockAndSharingType`, `IntegrationWiringTests.testBoardEngineAndOverlayCoordinatorEndToEndLifecycle` | `ui-shell-tdd` | `[x] Migrated` |

#### 1.7 AppKit UI, Light Mode, VoiceOver, Narrow Header & Bot Ticker Menu (26/26 runtime assertions)
| Legacy Lines | Assertion(s) & Behavior | SwiftPM Suite & Method | Owner | Status |
|---|---|---|---|---|
| `L477–485` | `BannerPanel` is nonactivating, never key or main, and uses `.darkAqua`. `BannerCardView` is an exposed accessibility group with a label and a close action. | `BannerAndBoardUITests.testBannerPanelNonActivatingAccessibilityAndLightModeLuminance`, `OffscreenAppKitUITests.testNonActivatingOverlayPanelNeverStealsFocus` | `ui-shell-tdd` | `[x] Migrated` |
| `L502` | Banner body & attachment text luminance `>= 0.45` inside `.aqua` Light Mode | `BannerAndBoardUITests.testBannerPanelNonActivatingAccessibilityAndLightModeLuminance`, `OffscreenAppKitUITests.testLightModeColorLuminanceBridge` | `ui-shell-tdd` | `[x] Migrated` |
| `L505–507` | Numeric-only `PillActionButton` is `.button` element preferring descriptive `toolTip` for VoiceOver (3 assertions) | `BannerAndBoardUITests.testNumericOnlyPillActionButtonPrefersToolTipForVoiceOver`, `OffscreenAppKitUITests.testAccessibleCardContainerAndChildControl` | `ui-shell-tdd` | `[x] Migrated` |
| `L526–528` | `BoardCardView` is an exposed `.group` with a room title summary, custom actions, and accessible child buttons | `BannerAndBoardUITests.testBoardCardViewAndBotTickerBarViewAccessibility` | `ui-shell-tdd` | `[x] Migrated` |
| `L531–532` | `BotTickerBarView` is an exposed `.group` with a press action and a separate clear button | `BannerAndBoardUITests.testBoardCardViewAndBotTickerBarViewAccessibility` | `ui-shell-tdd` | `[x] Migrated` |
| `L554–561` | `DedicatedBoardPanel` at `960×540` & `720×1280` (×2 loop = 10 assertions): header non-overlap (`leftRect.maxX <= rightRect.minX + 0.5`), `!canBecomeKey && !canBecomeMain`, `.darkAqua`, Bot Ticker menu direct action + `"개별 관리"` submenu | `BannerAndBoardUITests.testDedicatedBoardPanelNarrowAndPortraitHeaderAndBotMenu`, `OffscreenAppKitUITests.testNarrowAndPortraitHeaderDoesNotOverlap` | `ui-shell-tdd` | `[x] Migrated` |

#### 1.8 `DoorayLogWatcher` Integration (27/27 assertions)
| Legacy Lines | Assertion(s) & Behavior | SwiftPM Suite & Method | Owner | Status |
|---|---|---|---|---|
| `L660–671` | Split multi-byte UTF-8 line buffered until `0x0A`, decoded intact & emits `.channelMappingDiscovered` (3 assertions) | `DoorayLogWatcherTests.splitUtf8LineAndMapping` | `watchers-tdd` | `[x] Migrated` |
| `L685–698` | `TenantDataStore` `.channelRead`, `activeChannelId`, no-op `A -> A` suppression, `1.5s` read suppression window, `"null"` clear (7 assertions) | `DoorayLogWatcherTests.tenantDataStoreReadSyncAndSuppression` | `watchers-tdd` | `[x] Migrated` |
| `L704–727` | `CountStore` unread decrement read, transient `107 -> 0 -> 107` cancellation, `0` debounce confirmation, `DEEP LINK` reload window extension + suppression (8 assertions) | `DoorayLogWatcherTests.countStoreReloadGuardAndHydration` | `watchers-tdd` | `[x] Migrated` |
| `L732–739` | Post-reload `TenantDataStore` hydration waits for actual `CountStore` decrease before emitting `.channelRead`, subsequent switch emits immediately (6 assertions) | `DoorayLogWatcherTests.countStoreReloadGuardAndHydration` | `watchers-tdd` | `[x] Migrated` |
| `L749–769` | APFS `rename()` inode rotation reset, truncation (`size < offset`) reset, startup seeding from `YYYY-MM-DD.log` (3 assertions) | `DoorayLogWatcherTests.rotationTruncationAndDailySeeding` | `watchers-tdd` | `[x] Migrated` |

#### 1.9 `UserNotedWatcher` Integration (12/12 assertions)
| Legacy Lines | Assertion(s) & Behavior | SwiftPM Suite & Method | Owner | Status |
|---|---|---|---|---|
| `L798–799` | Cold start seeds `COALESCE(MAX(rec_id), 0)` without replaying historical rows; enters healthy `.watching` (2 assertions) | `UserNotedWatcherTests.fullUserNotedParityLifecycle` | `watchers-tdd` | `[x] Migrated` |
| `L809–816` | Skips corrupt plist blob, emits valid row, advances cursor past highest `rec_id` without duplicates (4 assertions) | `UserNotedWatcherTests.fullUserNotedParityLifecycle` | `watchers-tdd` | `[x] Migrated` |
| `L824–832` | Compaction reset (`MAX(rec_id) < lastSeenRecId`) sets cursor without replaying old row & resumes emitting (2 assertions) | `UserNotedWatcherTests.fullUserNotedParityLifecycle` | `watchers-tdd` | `[x] Migrated` |
| `L848` | APFS DB inode recreation re-resolves `app_id` and immediately emits new arrival (1 assertion) | `UserNotedWatcherTests.fullUserNotedParityLifecycle` | `watchers-tdd` | `[x] Migrated` |
| `L865–874` | `.appNotFound` state -> recovery sets `shouldEmitOnFirstInit = true` and emits immediately (3 assertions) | `UserNotedWatcherTests.fullUserNotedParityLifecycle` | `watchers-tdd` | `[x] Migrated` |

#### 1.10 `DoorayAttachmentEnricher` Matching & Cookie DB (19/19 assertions)
| Legacy Lines | Assertion(s) & Behavior | SwiftPM Suite & Method | Owner | Status |
|---|---|---|---|---|
| `L894–922` | `extractAttachment`: title, mention normalization, `titleLink`, `colorHex`, `extraCount`, `fields`+`pretext` synthesis, `fallback` trim, whitespace-only nil (9 assertions) | `DoorayAttachmentEnricherTests.extractAttachmentParity` | `watchers-tdd` | `[x] Migrated` |
| `L946–969` | `matchAttachment`: ±120s normalized text match, >120s reject, ≤15s empty-text fallback, mismatch non-empty non-cross-attach (4 assertions) | `DoorayAttachmentEnricherTests.matchAttachmentParity` | `watchers-tdd` | `[x] Migrated` |
| `L983–993` | `:memory:` `sqlite3_backup_init` cookie lookup: `.dooray.com` SSO parent fallback, cross-domain isolation, nil host, exact tenant `host_key` priority, per-host cache isolation (6 assertions) | `DoorayAttachmentEnricherTests.cookieLookupParityAndZeroTempFiles` | `watchers-tdd` | `[x] Migrated` |

---

## 2. `docs/DEVELOPMENT.md`, `AGENTS.md` & `ADR-0005` Invariant Matrix

### 2.1 Watcher & Data Contracts (`DEVELOPMENT.md §1`)
| Contract Area | Invariant to Preserve | Verification Suite / Mechanism | Owner | Status |
|---|---|---|---|---|
| `UserNotedWatcher` | `SQLITE_OPEN_READONLY` only; `kqueue` reopens on `.delete/.revoke/.rename` with 15s / 30s Low Power polling, paused during display sleep; fallback 2s / 4s / 6s asleep; 3s permission retry while awake; locked status, commit signature on success, pages of 20 | `test.sh` stage 4, `UserNotedWatcherTests.permissionDeniedAndPagedBurst`, `UserNotedWatcherTests.pollingIntervalsAndRetryThrottle`, `AdaptersHarnessTests.readOnlyAndInMemoryCookieBackup` | `watchers-tdd` | `[x] Migrated` |
| `DoorayLogWatcher` | Open `FileHandle` first then `fstat` on FD (no TOCTOU); 1 MB byte buffer cap; strict ASCII digit `channelId`; 500-entry title cache prune keeping `"Dooray! News"`; 200-entry/12h `lastReadAtByChannel` prune; reload `1.2s`/`3.0s` debounce | `DoorayLogWatcherTests.bufferCapAndPrunes`, `DoorayLogWatcherTests.countStoreReloadGuardAndHydration`, `DoorayLogWatcherTests.rotationTruncationAndDailySeeding` | `watchers-tdd` | `[x] Migrated` |
| `DoorayDeepLinkResolver` | `config.json` live `StatSnapshot` invalidation; no hardcoded tenant; build `dooray-messenger-pubo://` only when domain non-empty and both IDs strict ASCII digits | `DeepLinkAndFocusTests.sanitizeDomainAndAsciiDigits`, `DeepLinkAndFocusTests.parseDomainPrecedence`, `DeepLinkAndFocusTests.liveStatInvalidationAndURLBuilder` | `watchers-tdd` | `[x] Migrated` |
| `DoorayAttachmentEnricher` | `4.0s` request / `6.0s` resource timeout; `NoRedirectSessionDelegate`; `:memory:` backup (`SQLITE_DONE` + `SQLITE_OK`, 0 temp files); cache by host and `Cookies`/`Cookies-wal` signature (900s hit / 30s miss); 60s rejection cooldown for an unchanged signature on HTTP 301/302/303/307/308/401/403; FIFO 300 `attemptedIds`; 1.0s retry; **never log/persist `SESSION`** | Static grep + `DoorayAttachmentEnricherTests.offlineHTTPFlowsAndRetry`, `DoorayAttachmentEnricherTests.attemptedIdsCapAndMemoryTrim`, `DoorayAttachmentEnricherTests.cookieLookupParityAndZeroTempFiles`, `DoorayAttachmentEnricherTests.cookieLookupCacheLifetimes`, `ThreadAndAdapterResilienceTests.staleRetryRejectionCooldown`, `AdaptersEndToEndTests.endToEndBackfillEnrichAndReadSync` | `watchers-tdd` | `[x] Migrated` |
| `FocusModeWatcher` | Read-only `kqueue` on `~/Library/DoNotDisturb/DB`; `.noAccess` resets focus to `false` without spin loops; `focusSyncOverrideUntil` isolated from `quietHoursOverrideUntil` | `CoreBaselineTests.deterministicPauseAndQuietHours`, `DeepLinkAndFocusTests.focusWatcherNoAccessResetsWithoutSpinLoop`, `DeepLinkAndFocusTests.focusTransientRetryAndExpiry` | `watchers-tdd` / `domain-tdd` | `[x] Migrated` |
| `GlobalHotKeyManager` | Carbon `RegisterEventHotKey` (no Accessibility prompt): `⌃⌥⌘B/P/C/Z/O`; ignored while screen-locked. In banner mode, B switches to the board, C clears banners, and Z recalls a disappeared banner. | `DeepLinkAndFocusTests.globalHotKeyGuards`, `AppSessionCoordinatorTests.testHotKeyGatingAcrossScreenLockAndDisplayModes` | `watchers-tdd` | `[x] Migrated` |
| TCC Handling | Never bypass Full Disk Access; `.permissionDenied(rc)` on `EPERM`/`EACCES`/`SQLITE_CANTOPEN` → `⚠️` badge + 3s retry | `UserNotedWatcherTests.permissionDeniedAndPagedBurst` + `--status` real-machine probe | `watchers-tdd` / `parity-verifier` | `[x] Migrated` |

### 2.2 UI, Layout, State & Accessibility (`DEVELOPMENT.md §2` & `AGENTS.md`)
| Contract Area | Invariant to Preserve | Verification Suite / Mechanism | Owner | Status |
|---|---|---|---|---|
| Non-Focus-Stealing Panels | `NSPanel` `.borderless, .nonactivatingPanel`, `.darkAqua`, `canBecomeKey/Main == false`, shown via `orderFrontRegardless()` only; never `makeKeyAndOrderFront` / `NSApp.activate` for display; modal prompts at `statusWindow + 2` + `installMainMenu()` | Static grep (`test.sh` stage 4) + `BannerAndBoardUITests.testBannerPanelNonActivatingAccessibilityAndLightModeLuminance`, `BannerAndBoardUITests.testDedicatedBoardPanelNarrowAndPortraitHeaderAndBotMenu`, `OffscreenAppKitUITests.testNonActivatingOverlayPanelNeverStealsFocus` | `ui-shell-tdd` | `[x] Migrated` |
| Mouse, Hover & Sharing | `acceptsFirstMouse -> true`; `BoardCardView.mouseUp` checks action button bounds before `onActivate`; hover sync against `visibleRect`, after `menu.popUp`, and in `viewDidHide()`; `sharingType` follows `hideFromScreenSharing`; screen lock hides overlays while keeping cards | `BannerAndBoardUITests.testBoardCardViewActionButtonsBlockOnActivateAndSnoozeProviderWorks`, `BannerAndBoardUITests.testOverlayCoordinatorBannerWakeAndScreenLockAndSharingType`, `OffscreenAppKitUITests.testAccessibleCardContainerAndChildControl` | `ui-shell-tdd` | `[x] Migrated` |
| Coordinates & Timers | Board uses `screen.frame` (`.statusWindow + 1`), suspends `clockTimer` when occluded/asleep, invalidates in `close()`/`deinit`; Banner uses `screen.visibleFrame` (`.statusWindow + 1`), `.bottomRight` upward anchor; `BotTickerBarView` at `y = pad` | `BannerAndBoardUITests.testOverlayCoordinatorBannerWakeAndScreenLockAndSharingType`, `BannerAndBoardUITests.testDedicatedBoardPanelClockTimerSuspendsOnDisplaySleepAndClosesCleanly`, `BannerAndBoardUITests.testBannerBottomRightUpdateAndBoardStandbyAndScrollableGrid`, `BannerAndBoardUITests.testDedicatedBoardPanelNarrowAndPortraitHeaderAndBotMenu` | `ui-shell-tdd` | `[x] Migrated` |
| State Machine Edge Cases | FIFO 2000 `countedHandledMessageOrder`; burst coalescing; symmetric `snoozedCards`; `dmAndMentionOnly` pruning; `replayLatest()` preserves attachment + `.mention`; `BoardEngine` memory-pressure trimming; `SettingsSnapshot.isEffectivelyPaused` side-effect-free | `BoardEngineTests.showBatchFiltersDedupEnrichmentAndSound`, `BoardEngineTests.fifo2000HandledCountAndMemoryPressure`, `BoardEngineTests.fifo2000EvictionAndDayRollover`, `BoardEngineTests.replayLatestPreservesAttachmentAndMention`, `BoardEngineTests.remainingStateTransitions`, `BoardEngineTests.backfillMergesCardsAndWakeAll`, `CoreBaselineTests.deterministicPauseAndQuietHours` | `domain-tdd` | `[x] Migrated` |
| Narrow/Portrait & OLED Standby | Progressive compaction `<1180`/`<1080`/`<840`/`<760`; `headerLeft` leading+20 & `headerRight` trailing-20 (`detachesHiddenViews`, `.required` hugging); `dimStandbyMode` ≤12pt minute pixel shift | `PresenterTests.widthBreakpoints`, `PresenterTests.oledPixelShiftAndMotionPolicy`, `OffscreenAppKitUITests.testNarrowAndPortraitHeaderDoesNotOverlap`, `BannerAndBoardUITests.testDedicatedBoardPanelNarrowAndPortraitHeaderAndBotMenu`, `BannerAndBoardUITests.testBannerBottomRightUpdateAndBoardStandbyAndScrollableGrid` | `ui-shell-tdd` | `[x] Migrated` |
| Accessibility & Power | Honor `Reduce Motion`, `Increase Contrast`, `Reduce Transparency`, `Low Power Mode`, VoiceOver `.group`/`.button` tree; observe sleep/wake/clock/TZ changes | `CoreBaselineTests.motionPolicyMatrix`, `PresenterTests.relativeTimeVisualDecayAndSummary`, `PresenterTests.oledPixelShiftAndMotionPolicy`, `BannerAndBoardUITests.*`, `DeepLinkAndFocusTests.macWorkspaceAdapterConformance` | `domain-tdd` / `ui-shell-tdd` | `[x] Migrated` |
| Korean Copy & Counters | Natural counters `"대화방 N개"`, `"BOT N건"`, `"중요 N건"`, `"숨긴 대화방 관리"`; never bare `"[0-9]+방"` | Static grep (`test.sh` stage 4) + `PresenterTests.koreanCounters`, `PresenterTests.botTickerRule`, `PresenterTests.relativeTimeVisualDecayAndSummary` | `ui-shell-tdd` / `parity-verifier` | `[x] Migrated` |

### 2.3 Operational Compatibility & Runtime Verification (`DEVELOPMENT.md §3–§4` & `ADR-0005`)
| Contract Area | Invariant to Preserve | Verification Suite / Mechanism | Owner | Status |
|---|---|---|---|---|
| 44 `UserDefaults` Keys | Exact legacy 27 key names & value formats (`mutedTitles` ↔ `hiddenChannelTitles`, `"fullScreen"` → `.dedicatedBoard`, etc.) plus 17 extensions in `SettingsKey.allCases`, including `enableOnDeviceSummary`, custom quiet hours, `targetDisplayUUID`, and board placement and window geometry | `CoreBaselineTests.settingsCompatibility`, `AdaptersHarnessTests.settingsKeysRoundTrip` | `watchers-tdd` | `[x] Migrated` |
| CLI Interface & Exit Codes | `--send-test` (`--title/--body/--channel-id/--attachment-*`), `--clear`, `--simulate-read-channel`, `--simulate-read-all`, `--probe-enrich`, `--status`, `--display`, `-v/--version`, `-h/--help`, ignore `-psn_*`, unknown flag exits `2` | `CLIAndLockIntegrationTests.cliFlagsAndExitCodes` + Wave 3 real-machine E2E | `ui-shell-tdd` / `parity-verifier` | `[x] Migrated` |
| Single-Instance Lock & Signals | Acquire `~/.io.github.ddangjin.dooray-board.lock` first, then `/tmp/dooray-board-<uid>.lock` for compatibility with older versions. Removing the temporary path does not let a second current instance start. Both locks use `O_CREAT\|O_RDWR\|O_CLOEXEC\|O_NOFOLLOW\|O_NONBLOCK`, regular-file, UID, and single-link checks, `fchmod 0o600`, and `flock LOCK_EX\|LOCK_NB`; clean `SIGTERM`/`SIGINT` shutdown | `CLIAndLockIntegrationTests.posixSingleInstanceLockInvariants` + Wave 3 LaunchAgent verification | `ui-shell-tdd` / `parity-verifier` | `[x] Migrated` |
| Build, Signing, TCC & LaunchAgent | `build.sh` wraps the release executable from a private SwiftPM scratch directory into `/Applications/DoorayBoard.app` (`io.github.ddangjin.dooray-board`), signs with `DoorayBoard Local Signer`, preserves TCC (`--status`), `install-launchagent.sh` runs cleanly | Wave 3 real-machine deploy, codesign, TCC, and LaunchAgent verification | `parity-verifier` | `[x] Migrated` |
| Screenshot Helper Separation (`ADR-0004`) | The standalone `DoorayBoardScreenshots` executable generates 6 `docs/images/*.png` files from synthetic data: `board-multi.png`, `board-attachments.png`, `board-hero.png`, `board-standby.png`, `banner-mode.png`, and `banner-expanded.png` | `swift run DoorayBoardScreenshots --output ...`, `CLIAndLockIntegrationTests.screenshotPublishesCompleteSet` | `ui-shell-tdd` / `parity-verifier` | `[x] Migrated` |
| Resource Ceiling (`ADR-0006`) | Final wired release binary idle RSS within `+20%` of `v1.9.1` baseline (`97,776–108,688 KB`, ceiling `117,331 KB`) and `0.0%` idle CPU | Wave 3 `ps -o pid,rss,%cpu,comm` benchmark (recorded in §5 below) | `parity-verifier` | `[x] Migrated` |

---

## 3. Legacy → Canonical Frozen Symbol Mapping (`GLOSSARY.md` + `ADR-0002`)

| Legacy Symbol (Removed in Wave 3) | Frozen Canonical Symbol | Target Module |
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

Legacy `Sources/*.swift` (9 root files) and `Tests/DoorayBoardTests.swift` are gated on **Worker 4 (`parity-verifier`)** confirming all of the following:
1. `[x]` All **172** assertions in Section 1 and all invariants in Section 2 are marked `[x] Migrated` in this matrix.
2. `[x]` `swift build -c release -Xswiftc -warnings-as-errors` and `swift test -Xswiftc -warnings-as-errors` pass with 0 warnings and 0 failures.
3. `[x]` `test.sh` passes all static & architectural invariant checks with legacy files removed.
4. `[x]` `build.sh` + `install-launchagent.sh` deploy `/Applications/DoorayBoard.app`, `codesign --verify --deep --strict` passes, `DEVELOPMENT.md §4` CLI E2E checks pass, TCC remains valid without re-grant, and idle RSS/CPU meets the ADR-0006 non-regression ceiling (`<= 117,331 KB` conservative / `+20%` of `v1.9.1`).

---

## 5. Wave 3 Final Verification Metrics

| Verification Gate | Measured Result |
|---|---|
| Legacy Assertion & Invariant Audit | **172 / 172** runtime assertions (`Tests/DoorayBoardTests.swift` `L124–993`) + all **20** §2 contract rows `[x] Migrated`; legacy root `Sources/*.swift` (9 files) and `Tests/DoorayBoardTests.swift` removed via `git rm` |
| SwiftPM Test Suite (`./test.sh`) | **85** tests, **0** failures, **0** warnings (`DoorayBoardCoreTests`: **34** tests / 3 suites; `DoorayBoardAdaptersTests`: **30** tests / 7 suites; `DoorayBoardUITests`: **21** tests = **13** XCTest + **8** Swift Testing; 10/10 static & architectural checks passed) |
| Release Build (`swift build -c release -Xswiftc -warnings-as-errors`) | Passed with **0** warnings and **0** errors |
| Screenshot Helper (`DoorayBoardScreenshots`) | Passed: generated `board-multi.png` (200 KB), `board-attachments.png` (190 KB), `board-hero.png` (155 KB), `board-standby.png` (75 KB) — all verified `1920 x 1080, 8-bit/color RGBA` PNGs |
| Real-Machine Deploy & Codesign | `./build.sh && ./install-launchagent.sh` succeeded; `codesign --verify --deep --strict` passed; `codesign -dr -` matched `identifier "io.github.ddangjin.dooray-board"` + leaf `08fd44c1a10857123bd2cc68fcfe0f627a8b9302` (`DoorayBoard Local Signer`); `otool -L` confirmed zero external/non-system dylibs |
| TCC & Daemon Status (`--version` / `--status`) | Single daemon PID `80850`; `DoorayBoard 1.9.1`; `usernotedReadOnly: ok`; `[watcher] DB access OK: app_id=59, initial lastSeenRecId=114739` (no `permissionDenied`) |
| CLI E2E (`DEVELOPMENT.md §4`) | `--clear`, 4× `--send-test` (`demo-news`, `demo-bot`, `demo-dm`, `demo-mention`), `--simulate-read-channel "demo-dm"` (`auto-dismissed 1 read group(s)`), and final `--clear` all logged cleanly in `~/Library/Logs/dooray-board.log` with zero errors and zero `SESSION` cookie leakage |
| Idle Resource Footprint (`ADR-0006`) | Settled idle RSS = **`102,880 KB`** (`~100.5 MB`, within `+20%` conservative ceiling `117,331 KB` and inside `v1.9.1` `97,776–108,688 KB` range); idle `%CPU` = **`0.0%`** |
