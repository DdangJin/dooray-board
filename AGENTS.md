# DoorayBoard — AGENTS.md

## Overview
- Native macOS menu-bar utility (`LSUIElement = true`, `v1.16.0`): turns a chosen display into an always-on Dooray Messenger (`com.dooray.messenger`) notification board without stealing keyboard focus.
- Zero external dependencies (`Package.swift` forbids `.package(`): modular SwiftPM architecture (`AppKit` + `Foundation` + `Carbon` + `SQLite3`) split across `DoorayBoardCore`, `DoorayBoardAdapters`, `DoorayBoardUI`, `DoorayBoard`, and `DoorayBoardScreenshots`, with Full TDD suites (`Tests/DoorayBoardCoreTests`, `Tests/DoorayBoardAdaptersTests`, `Tests/DoorayBoardUITests`) + `./test.sh`.

## Non-Negotiable Rules
1. Never steal focus: panels are `NSPanel` `.nonactivatingPanel`, `canBecomeKey/Main = false`, shown via `orderFrontRegardless()`; never `makeKeyAndOrderFront` in `Sources/` or `NSApp.activate` in `Sources/DoorayBoardUI/`.
2. Messages come only from the Dooray server; never read macOS notifications or identify a message by its title or text. Dooray logs and Cookies are **read-only** (`SQLITE_OPEN_READONLY`; cookies via in-memory `:memory:` backup, zero temp files). Never log or persist the `SESSION` cookie. Never bypass Full Disk Access (TCC); only Focus sync needs it.
3. Respect module boundaries: `DoorayBoardCore` stays pure Foundation (no `AppKit`, `Carbon`, `SQLite3`, `SwiftUI`, `UserDefaults.standard`, `Date()`, `RunLoop`, or `Preferences.shared`); `DoorayBoardUI` never imports `DoorayBoardAdapters` or `SQLite3`; build via SwiftPM (`swift build -c release -Xswiftc -warnings-as-errors`).
4. No PII or internal domains in the repo; never run the scripts with `sudo`.
5. Korean UI copy: always use natural counters — `"대화방 N개"`, `"BOT N건"`, `"중요 N건"`, `"숨긴 대화방 관리"` (never abbreviate room counts with a bare `"방"` suffix).
6. Honor Reduce Motion / Increase Contrast / Reduce Transparency / VoiceOver on every animation or visual change.
7. Docs readability: keep `README.md` / `docs/` scannable — concise bullets (≤2 lines), tables, GitHub Alerts (`[!IMPORTANT]`/`[!TIP]`/`[!WARNING]`), `<details>` for deep reference, full-width primary UI screenshots (avoid side-by-side squishing for text-heavy captures), and no duplicated feature lists.

## Workflow
- TDD for every behavior change, including bug and performance fixes: before editing `Sources/`, write the smallest observable regression in the owning `Tests/` target and run `swift test --filter '<Suite>/<test>'`. Confirm the intended assertion fails, not a build error or zero matches.
- Implement the minimum fix, rerun the same case, refactor while green, then run `./test.sh`. Follow [Development §3](docs/DEVELOPMENT.md) for CPU, delivery latency, bounded memory and cleanup checks.
- Report the test name, observed failure and passing result. Never label a post-implementation comparison as test-first; distinguish it explicitly when execution order is constrained.
- Docs: plan doc and screen review with `./check-docs.sh --plan <paths>...` and [Documentation impact](docs/DEVELOPMENT.md#documentation-impact); report changes, exclusions and checks.
- Git: selectively commit each verified step with its docs and images; defer push until final delivery or explicit request.
- Deploy: `./build.sh && ./install-launchagent.sh`; verify with `pgrep -fl DoorayBoard`, `$APP --version`, `$APP --status`, `tail ~/Library/Logs/dooray-board.log` (`APP=/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard`).
- Rebuilding with ad-hoc signing invalidates TCC: run `./setup-signing-cert.sh` once.
- Release: run `./bump-version.sh <X.Y.Z>` (syncs `appVersion`, `README.md` Release badge, and versioned docs; enforced by `./test.sh` and `.github/workflows/release.yml`), verify `./test.sh`, commit, then tag `v<X.Y.Z>`.

## Modules (`Sources/`)
- `DoorayBoardCore`: `DomainModels`, `MessageRevision`, `SettingsSchema`, `Ports`, `RoomReadSync`, `MessengerNotificationRule`, `ParsingAndClassification`, `TriageAndSummary`, `LoginItemPolicy`, `AppUpdatePolicy`, `BoardEngineContract`, `BoardEngine` (`+Snooze`, `+Enrichment`, `+Revision`, `+ReadSyncAndFilter`, `+Lifecycle`, `+Helpers`)
- `DoorayBoardAdapters`: `SystemClock`, `StatSnapshot`, `SystemLoad`, `UserDefaultsSettingsStore`, `DoorayLogWatcher`, `RoomReadSynchronizer`, `RecentOriginals`, `MessengerNotificationContext`, `RoomMessageFeed`, `ServerMessageFactory`, `ServerConnectionMonitor`, `DoorayDeepLinkResolver`, `FocusModeWatcher`, `GlobalHotKeyManager`, `DoorayAttachmentEnricher`, `DoorayThreadReplyWatcher`, `AppleIntelligenceSummarizer`, `ServiceManagementLoginItemManager`, `GitHubReleaseUpdater`, `MacWorkspaceAdapter`
- `DoorayBoardUI`: `DesignTokens`, `AppKitBridge`, `BoardPresenterContract`, `Presenters`, `StatusIconPresenter`, `InteractiveControls`, `BannerCardView`, `BannerPanel`, `BoardCardView`, `BoardHeaderView`, `BoardStandbyView`, `BotTickerBarView`, `DedicatedBoardPanel`, `QuickControlPanel`, `SettingsWindowController`, `OverlayCoordinator`, `AppSessionCoordinator` (`+ControlSurfaces`)
- `DoorayBoard` (executable): `CLIOptions`, `SingleInstanceLock`, `AppDelegate` (`+Menu`, `+Actions`), `DoorayBoardMain`
- `DoorayBoardScreenshots` (executable): standalone PNG/iconset generator (`DoorayBoardScreenshotsMain.swift`)

## Read Before Editing
| Task | Read |
|---|---|
| Watchers, WAPI enrichment, data contracts, TCC/cookie rules | [docs/DEVELOPMENT.md §1](docs/DEVELOPMENT.md), [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) |
| Panels, layout, priority, snooze, accessibility, monitors | [docs/DEVELOPMENT.md §2](docs/DEVELOPMENT.md) |
| Tests, test-only hooks, screenshots | [docs/DEVELOPMENT.md §3](docs/DEVELOPMENT.md) |
| E2E CLI checks, lock/signing gotchas | [docs/DEVELOPMENT.md §4](docs/DEVELOPMENT.md) |
| User setup, CLI options, troubleshooting | [docs/USAGE.md](docs/USAGE.md) |
