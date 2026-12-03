---
status: accepted
---

# 4-타깃 포트/어댑터(Hexagonal) 경계 분리 및 전역 상태 제거

현재 9개 Swift 소스 파일은 모든 모듈이 `AppKit`에 의존하고 `Preferences.shared`(234회), `Date()`(160회), `RunLoop`, `UserDefaults.standard`에 전역 결합되어 있으며 `ToastManager`(1,446줄)가 도메인 상태와 패널 수명을 동시에 소유한다. 이를 해체하기 위해 **4-타깃 단방향 포트/어댑터 구조**를 도입하고, `DoorayBoardCore`와 `DoorayBoardAdapters`에서 전역 상태 직접 참조를 완전히 제거한다.

## Target Architecture & Coupling Split

- **타깃 의존 그래프**:
  - `DoorayBoardCore` (`Foundation` 전용; `AppKit`·`Carbon`·`SQLite3` import 금지): 도메인 모델, 파서·분류기, `BoardEngine`, 설정 스키마, 화면 매칭 규칙(`DisplayDescriptor`), 포트 프로토콜(`Clock`, `SettingsStore`, `Scheduler`, 알림·로그·집중모드·WAPI·워크스페이스 포트).
  - `DoorayBoardAdapters` → `DoorayBoardCore`: `UserNotedWatcher`, `DoorayLogWatcher`, `FocusModeWatcher`, `DoorayDeepLinkResolver`, `DoorayAttachmentEnricher`, `GlobalHotKeyManager`, `UserDefaultsSettingsStore`, `SystemClock`, `WorkspaceAdapter`.
  - `DoorayBoardUI` → `DoorayBoardCore` (**`DoorayBoardAdapters` 비의존**): 프레젠터/ViewState, `OverlayCoordinator`, AppKit 패널·뷰 컴포넌트, `NSColor`·`NSAttributedString`·`NSScreen` 브리지.
  - `DoorayBoard` (executable) → `DoorayBoardCore` + `DoorayBoardAdapters` + `DoorayBoardUI`: `AppDelegate`, CLI 파서, 단일 인스턴스 락, 의존성 조립 루트.
- **`ToastManager` 2분할**:
  - `BoardEngine` (`DoorayBoardCore`): 알림 수신·대화방별 병합·우선순위 정렬·필터·고정·보류(`SnoozedCard`)·되돌리기 이력·일일 확인 통계·자동 만료·읽음 지연 차단·카드 활성화 의사결정(`ActivationAction`)을 순수 상태 전이와 명시적 이펙트로 처리한다.
  - `OverlayCoordinator` (`DoorayBoardUI`): `BoardEngine` 스냅샷과 이펙트를 받아 `DedicatedBoardPanel`·`ToastPanel` 수명, 배너 프레임 배치, 사운드/햅틱, `NSWorkspace` 실행, 화면 잠금/절전 오버레이 숨김을 담당한다.
- **`Models.swift` / `Preferences.swift` AppKit 누수 4종 분리**:
  - `MentionHighlighter`: 매칭 범위 계산(`[Range<String.Index>]`)은 `Core`, `NSAttributedString` 스타일링은 `UI`.
  - Dooray 색상 파싱: `RGBColor` 파싱은 `Core`, `NSColor` 변환은 `UI`.
  - `ScreenResolver`: `DisplayDescriptor`(displayId, name, frame, visibleFrame) 매칭 정책은 `Core`, `NSScreen` 변환은 `UI`.
  - `MotionPreferences`: 저전력/손쉬운 사용 정책 계산은 `Core`, `NSWorkspace`·`ProcessInfo` 읽기는 `Adapters`/`UI`.

## Considered Options

- **2계층 분리(`Core+Adapters` 통합 / `UI+App` 분리) + 교체 가능한 싱글턴(`Preferences.current`)**: 전환 작업량은 줄지만 `Core`의 순수성과 병렬 테스트 격리성이 약해진다.
- **기존 9개 파일 유지 + 일부 생성자 주입**: Stage 3 병렬 워커 간 파일 소유권 충돌과 전역 상태 오염 위험이 남는다.

## Consequences

- `DoorayBoardUI`가 `DoorayBoardAdapters`에 의존하지 않으므로 Stage 3에서 도메인·어댑터·UI 워커가 서로의 구현을 기다리지 않고 병렬 TDD를 수행할 수 있다.
- 모든 시간·저장소·타이머·OS I/O가 포트 프로토콜 뒤로 이동하므로 `Core` 단위 테스트가 `RunLoop`나 `UserDefaults.standard` 없이 100% 결정적으로 동작한다.
