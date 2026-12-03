# Stage 2 Go/No-Go PoC Verification Results

- **Verification Date**: 2026-12-03
- **Worktree / Branch**: `refactor/swift-full-tdd`
- **Toolchain & OS**: macOS 27.2.1 (`26B131`, `arm64`), Apple Swift `6.4.2` (`swiftlang-6.4.2.1.9`)
- **Signing Identity**: `DoorayBoard Local Signer` (`08FD44C1A10857123BD2CC68FCFE0F627A8B9302`)
- **Overall Verdict**: **GO** (ADR-0006 4개 정량 게이트 전 항목 통과)

---

## Executive Summary (ADR-0006 Go/No-Go Gates)

| Gate | Criterion | Measured Result | Status |
|---|---|---|---|
| **1. Build, Sign & TCC** | `swift build -c release` 번들 조립 + `DoorayBoard Local Signer` 엄격 검증 + Full Disk Access(TCC) 무회귀 유지 | Release build `6.57s` (`685K` arm64), `codesign --verify --deep --strict` 통과, Designated Requirement 100% 일치, `open -n -W` TCC `--status` 정상 (`usernotedReadOnly: ok`, `focusAssertionsReadable: true`) | **PASS** |
| **2. Test Speed & Determinism** | `DoorayBoardCoreTests` `< 1.0s` (`RunLoop`/`UserDefaults.standard` 미사용) + `swift test -Xswiftc -warnings-as-errors` 경고/실패 0건 | `DoorayBoardCoreTests` 스위트 내부 실행 `0.002s` (연속 3회 동일), 전체 `swift test` 3회 연속 `real 1.10s~1.13s`, 경고 0건 · 플레이크 0건 | **PASS** |
| **3. AppKit Offscreen UI** | `swift test` 프로세스 내 `@MainActor` `NSPanel`/`NSView` 포커스 비탈취 · `acceptsFirstMouse` · 좁은/세로 헤더 비겹침 · 접근성 검증 | `OffscreenAppKitUITests` (4 `@MainActor` XCTest, `0.078s`) + `PresenterTests` (4 Swift Testing, `0.001s`) 3회 연속 통과 (`real 1.26s~1.27s`), 크래시/행/포커스 탈취 0건 *(SwiftUI `NSHostingView` PoC는 ADR-0003에 따라 N/A)* | **PASS** |
| **4. Zero Deps & RSS/CPU** | `Package.swift` 외부 의존성 0개 + `v1.9.1` 대비 RSS +20% 이내 · 유휴 CPU 비회귀 | `dependencies: []` + 시스템 프레임워크만 링크(`otool -L` 확인), PoC 스켈레톤 유휴 `RSS = 60,320 KB` (`-38.3%` vs `v1.9.1` `97,776 KB`), `%CPU = 0.0` *(Wave 3에서 전체 모듈 조립 후 최종 RSS 재검증 예정)* | **PASS** |

---

## Gate 1: Build, Bundle Assembly, Signing & TCC Verification

### 1.1 Release Build & Binary Inspection
- Command: `swift build -c release -Xswiftc -warnings-as-errors`
  - SwiftPM build time: `6.57초` (`real 7.466s`)
  - Warnings: `0`
- Binary artifact: `.build/release/DoorayBoard` (`685K`, `Mach-O 64-bit executable arm64`)
- Dynamic library dependencies (`otool -L .build/release/DoorayBoard`):
  - Only macOS system frameworks and system Swift runtime libraries:
    `AppKit`, `Carbon`, `Foundation`, `CoreFoundation`, `/usr/lib/libsqlite3.dylib`, `/usr/lib/libobjc.A.dylib`, `/usr/lib/libSystem.B.dylib`, `/usr/lib/swift/libswift*.dylib`
  - Third-party / bundled external dylibs: **0**

### 1.2 Temporary Bundle Signing & Designated Requirement Parity
Assembled `/tmp/DoorayBoard-SwiftPM-PoC.app` using the exact `Info.plist` contract from `build.sh` (`CFBundleIdentifier = io.github.ddangjin.dooray-board`, `LSUIElement = true`, `LSMinimumSystemVersion = 14.0`), signed with `08FD44C1A10857123BD2CC68FCFE0F627A8B9302` (`DoorayBoard Local Signer`), and verified:

- `codesign --verify --deep --strict /tmp/DoorayBoard-SwiftPM-PoC.app` → **exit 0**
- Designated requirement comparison (`codesign -dr -`):
  - Live `/Applications/DoorayBoard.app`:
    `designated => identifier "io.github.ddangjin.dooray-board" and certificate leaf = H"08fd44c1a10857123bd2cc68fcfe0f627a8b9302"`
  - PoC `/private/tmp/DoorayBoard-SwiftPM-PoC.app`:
    `designated => identifier "io.github.ddangjin.dooray-board" and certificate leaf = H"08fd44c1a10857123bd2cc68fcfe0f627a8b9302"`

### 1.3 LaunchServices TCC Attribution Probe
Launched the signed temporary bundle through LaunchServices (`open -n -W /tmp/DoorayBoard-SwiftPM-PoC.app --stdout /tmp/poc-status.out --stderr /tmp/poc-status.err --args --status`) while the production `v1.9.1` daemon (PID `33879`) remained running:

```text
DoorayBoard 1.9.1 (SwiftPM skeleton)
displayStyle: dedicatedBoard
targetDisplay: TYPE-C -> TYPE-C
usernotedReadOnly: ok
focusAssertionsReadable: true
```

- Existing Full Disk Access (TCC) permission was honored immediately with **zero re-grant prompt**.
- Temporary bundle and probe output files were cleaned up afterwards; live daemon PID `33879` remained running undisturbed.

---

## Gate 2: Test Speed & Determinism

- `swift test --filter DoorayBoardCoreTests -Xswiftc -warnings-as-errors`:
  - Suite `DoorayBoardCore Baseline`: **7 tests** (including 4 parameterized cases), passed in **`0.002s`** (`<= 1.0s` gate; incremental build + run `real 1.56s`).
  - Uses `FakeClock`, `FakeCalendar`, `FakeScheduler`, `InMemorySettingsStore`, and `StubLogger`. Zero `RunLoop`, `UserDefaults.standard`, `Date()`, or `AppKit` imports (enforced statically by `test.sh` stage 6).
- `swift test -Xswiftc -warnings-as-errors` across 3 consecutive runs (Core 7 + Adapters 4 + UI Presenter 4 + UI Offscreen XCTest 4 = 19 test items):
  - Run 1: `real 1.12s` (Core `0.002s`, Adapters `0.005s`), 0 failures, 0 warnings
  - Run 2: `real 1.13s` (Core `0.002s`, Adapters `0.005s`), 0 failures, 0 warnings
  - Run 3: `real 1.10s` (Core `0.002s`, Adapters `0.005s`), 0 failures, 0 warnings

---

## Gate 3: AppKit Offscreen UI Testability

- `swift test --filter DoorayBoardUITests -Xswiftc -warnings-as-errors` across 3 consecutive runs:
  - Run 1: `real 1.27s` (`PresenterTests` `0.001s`), 0 failures
  - Run 2: `real 1.27s` (`PresenterTests` `0.001s`), 0 failures
  - Run 3: `real 1.26s` (`PresenterTests` `0.001s`), 0 failures
- `swift test --filter OffscreenAppKitUITests -Xswiftc -warnings-as-errors`:
  - `OffscreenAppKitUITests` (`@MainActor`, `NSApplication.shared.setActivationPolicy(.prohibited)`): **4 tests passed in `0.078s`**:
    1. `testNonActivatingOverlayPanelNeverStealsFocus` (`0.011s`) — verifies `.nonactivatingPanel`, `.borderless`, `!canBecomeKey`, `!canBecomeMain`, `.darkAqua`, and non-activating `orderFrontRegardless()`
    2. `testAccessibleCardContainerAndChildControl` (`0.047s`) — verifies `acceptsFirstMouse == true`, `NSAccessibilityGroup` container + `.button` child tree
    3. `testNarrowAndPortraitHeaderDoesNotOverlap` (`0.019s`) — verifies Auto Layout non-overlap at `960×540` and `720×1280`
    4. `testLightModeColorLuminanceBridge` (`0.001s`) — verifies RGB luminance bridge inside `.aqua` drawing appearance
- **ADR-0003 Note**: Pure AppKit components + pure Swift presenters were selected in Stage 1 (`ADR-0003`), so SwiftUI `NSHostingView` PoC is **N/A**.
- **Toolchain Note Observed & Resolved**: `AppKit`/`ApplicationServices` exposes C struct `QD.RGBColor`; qualifying `DoorayBoardCore.RGBColor` in `AppKitBridge.swift` eliminates any lookup ambiguity cleanly while keeping the canonical `RGBColor` domain type name.

---

## Gate 4: Zero External Dependencies & Resource Non-Regression

- **External Dependencies**: `Package.swift` sets `dependencies: []` (enforced statically by `test.sh` forbidding `.package(`).
- **Idle Memory (RSS) & CPU Comparison**:

| Process | PID | RSS (KB) | RSS (MB) | %CPU | Notes |
|---|---|---|---|---|---|
| Live `v1.9.1` (`/Applications/DoorayBoard.app`) | `33879` | `97,776` | `~95.5 MB` | `0.0%` | Pre-PoC snapshot earlier in session: `108,688 KB`, `0.0%` |
| PoC SwiftPM Skeleton (3s idle) | `73116` | `60,320` | `~58.9 MB` | `0.0%` | Exited cleanly on `SIGTERM` |

- **Follow-up for Stage 3**:
  - **Wave 2**: Switch `build.sh` to package `.build/release/DoorayBoard` into `/Applications/DoorayBoard.app` and verify `install-launchagent.sh`.
  - **Wave 3 (`parity-verifier`)**: Re-measure full-featured wired SwiftPM app RSS/CPU against the `97,776–108,688 KB` `v1.9.1` baseline to verify final RSS remains within `+20%` (`<= 117,331 KB` conservative ceiling).
