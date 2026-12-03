# DoorayBoard — AGENTS.md

## Overview
- Native macOS menu-bar utility (`LSUIElement = true`, `v1.9.1`): turns a chosen display into an always-on Dooray Messenger (`com.dooray.messenger`) notification board without stealing keyboard focus.
- Zero external dependencies: 9-file Swift (`Sources/*.swift`: `AppKit` + `Foundation` + `Carbon` + `SQLite3`) compiled directly with `swiftc` (no SPM/Xcode project); TDD harness `Tests/DoorayBoardTests.swift` + `./test.sh`.

## Non-Negotiable Rules
1. Never steal focus: panels are `NSPanel` `.nonactivatingPanel`, `canBecomeKey/Main = false`, shown via `orderFrontRegardless()`; never `makeKeyAndOrderFront` / `NSApp.activate` for display.
2. `usernoted`, Dooray logs, and Cookies are **read-only** (`SQLITE_OPEN_READONLY`; cookies via in-memory `:memory:` backup, zero temp files). Never log or persist the `SESSION` cookie. Never bypass Full Disk Access (TCC).
3. Only `Sources/main.swift` may contain top-level executable statements; build with `swiftc Sources/*.swift` (no `-parse-as-library`, link `Carbon` + `sqlite3`).
4. No PII or internal domains in the repo; never run the scripts with `sudo`.
5. Korean UI copy: always use natural counters — `"대화방 N개"`, `"BOT N건"`, `"중요 N건"`, `"숨긴 대화방 관리"` (never abbreviate room counts with a bare `"방"` suffix).
6. Honor Reduce Motion / Increase Contrast / Reduce Transparency / VoiceOver on every animation or visual change.

## Workflow
- TDD: add a test in `Tests/DoorayBoardTests.swift` first, change `Sources/`, then `./test.sh` (lint → `-warnings-as-errors` typecheck → 135+ assertions → static invariant greps) must pass.
- Git commits: after completing each verified step (tests passing + relevant docs updated), always stage only the files from that step and make a clear `git commit` so work is recorded step-by-step; defer `git push` until final delivery or explicit user request.
- Deploy: `./build.sh && ./install-launchagent.sh`; verify with `pgrep -fl DoorayBoard`, `$APP --version`, `$APP --status`, `tail ~/Library/Logs/dooray-board.log` (`APP=/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard`).
- Rebuilding with ad-hoc signing invalidates TCC: run `./setup-signing-cert.sh` once.

## Modules (`Sources/`)
`Preferences` (logging, `Constants`, prefs) · `Models` (parsing, classifier, `ScreenResolver`) · `Watchers` (`UserNotedWatcher`, `DoorayLogWatcher`, `DoorayDeepLinkResolver`, `FocusModeWatcher`, `GlobalHotKeyManager`) · `AttachmentEnricher` · `BannerUI` · `BoardUI` · `ToastManager` · `AppDelegate` · `main` (CLI, lock, entrypoint)

## Read Before Editing
| Task | Read |
|---|---|
| Watchers, WAPI enrichment, data contracts, TCC/cookie rules | [docs/DEVELOPMENT.md §1](docs/DEVELOPMENT.md), [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) |
| Panels, layout, priority, snooze, accessibility, monitors | [docs/DEVELOPMENT.md §2](docs/DEVELOPMENT.md) |
| Tests, test-only hooks, screenshots | [docs/DEVELOPMENT.md §3](docs/DEVELOPMENT.md) |
| E2E CLI checks, lock/signing gotchas | [docs/DEVELOPMENT.md §4](docs/DEVELOPMENT.md) |
| User setup, CLI options, troubleshooting | [docs/USAGE.md](docs/USAGE.md) |
