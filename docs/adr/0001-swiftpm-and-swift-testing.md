---
status: accepted
---

# SwiftPM(외부 의존성 0개) + Swift Testing 중심 빌드·테스트 체계 전환

현행 `swiftc Sources/*.swift` 직접 컴파일과 `-DDOORAYBOARD_TESTING` 커스텀 테스트 러너를 유지한 상태에서는 모듈 경계를 컴파일 타임에 강제하거나 타깃별 단위·통합·UI 테스트를 분리 실행하기 어렵다. 따라서 외부 패키지 의존성 0개 원칙을 유지하면서 `Package.swift`(SwiftPM, `swift-tools-version: 6.0`, macOS 14.0+)와 **Swift Testing(`import Testing`) 중심(`@MainActor` AppKit UI 테스트만 `XCTest` 병행)** 체계로 전환하고, `build.sh`는 `swift build -c release` 산출 바이너리를 기존 `/Applications/DoorayBoard.app` 번들·`Info.plist`·`DoorayBoard Local Signer` 코드 서명 파이프라인에 조립한다. 동시성 언어 모드는 `DoorayBoardCore`에만 Swift 6 엄격 동시성을 적용해 `Sendable` 경계를 강제하고, `DoorayBoardAdapters`·`DoorayBoardUI`·`DoorayBoard`는 Swift 5 언어 모드 + `-warnings-as-errors`를 유지한다.

## Considered Options

- **SwiftPM + `XCTest` 단일 사용**: 기존 macOS 생태계에 보수적으로 맞출 수 있으나, Swift Testing의 매크로 기반 단언·파라미터화 테스트·구조화된 병렬 실행 이점을 포기하게 된다.
- **현행 `swiftc` 직접 컴파일 유지**: 빌드 스크립트 변경은 최소지만, 도메인 타깃의 `AppKit` import 금지를 컴파일러가 차단할 수 없고 커스텀 테스트 러너를 계속 수동 유지해야 한다.
- **전 타깃 Swift 6 엄격 동시성 일괄 강제 / 전 타깃 Swift 5 통일**: 전 타깃 Swift 6는 AppKit 및 C API(`kqueue`, `Carbon`, `SQLite3`) 콜백 전반에 과도한 마이그레이션 비용을 유발하고, 전 타깃 Swift 5는 `Core` 경계의 `Sendable` 보장을 잃는다.

## Consequences

- `Package.swift` 외부 의존성 0개(`dependencies: []`) 원칙과 `build.sh`·`test.sh` 단일 진입점이 그대로 유지된다.
- 타깃 분리로 `Core` 순수성이 컴파일 타임에 강제되며, `swift test --filter` 기반 부분 실행이 가능해진다.
- Stage 2 PoC에서 `swift build -c release` 산출물의 `build.sh` 번들링·로컬 인증서 서명·TCC(Full Disk Access) 유지 여부를 Go/No-Go 필수 조건으로 검증해야 한다.
