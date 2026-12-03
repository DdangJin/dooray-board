---
status: accepted
---

# 4단 Full TDD 테스트 피라미드, Strangler 이관 및 스크린샷 도구 분리

리팩터링 전 과정과 완료 이후에도 신뢰할 수 있는 빠른 피드백 루프를 보장하기 위해 테스트 체계를 **4단 Full TDD 피라미드**로 재구성한다. 기존 `Tests/DoorayBoardTests.swift`의 135+ 어서션은 **Strangler 방식**(Stage 2에서 `docs/PARITY_MATRIX.md`에 1:1 매핑 → Stage 3에서 타깃별 테스트로 Red → Green → Refactor 이관 → Wave 3 패리티 100% 감사 후 구 단일 러너 제거)으로 이관하며, 현재 테스트 파일 내부에 포함된 `--render-screenshots <dir>` 기능은 테스트 스위트에서 분리된 전용 헬퍼 실행기로 뺀다.

## 4-Tier Pyramid

1. **`DoorayBoardCoreTests` (Swift Testing)**: `FakeClock`·`InMemorySettingsStore`·`FakeScheduler` 기반 100% 결정적 순수 단위 테스트. `RunLoop.main` 스핀과 `UserDefaults.standard` 접근을 전면 금지한다.
2. **`DoorayBoardAdaptersTests` (Swift Testing)**: 임시 디렉터리 실물 SQLite(`UserNotedWatcher`, `Cookies` `:memory:` 백업), APFS `rename` inode 교체(`DoorayLogWatcher`), 임시 `Assertions.json`(`FocusModeWatcher`), `URLProtocol`/주입 목 기반 HTTP(`DoorayAttachmentEnricher` 리다이렉트 차단·재시도·캐시 무효화) 통합 테스트.
3. **`DoorayBoardUITests` (Swift Testing 프레젠터 단위 + `@MainActor` `XCTest` AppKit 오프스크린 UI 검증)**: 프레젠터 상태·레이아웃 계산은 순수 단위 테스트로 검증하고, AppKit 패널·뷰는 오프스크린에서 포커스 비탈취(`canBecomeKey/Main == false`, `.nonactivatingPanel`), `acceptsFirstMouse == true`, 좁은/세로 화면 헤더 비겹침, `NSAccessibilityGroup`/VoiceOver 트리, Reduce Motion/Increase Contrast 반영을 검증한다.
4. **`test.sh` 정적 불변 게이트**: 기존 4종(쓰기 SQLite 금지, `makeKeyAndOrderFront` 금지, PII/사내 도메인 금지, 부자연스러운 한국어 카피 금지)에 더해 **아키텍처 불변 검사**(`DoorayBoardCore` 내 `import AppKit`/`UserDefaults.standard`/`Date()`/`RunLoop` 금지, `Core`/`Adapters` 내 `Preferences.shared` 금지)와 `-warnings-as-errors`, 셸 린트를 강제한다.

## Considered Options

- **기존 `Tests/DoorayBoardTests.swift` 영구 병존**: 이중 하네스를 계속 유지해야 하며 전역 상태(`Preferences.shared`, `RunLoop.main`) 제거 효과를 보지 못한다.
- **`--render-screenshots`를 테스트 타깃 내부에 유지**: 테스트 스위트가 문서 이미지 생성 책임을 겸하게 되어 실행기 순수성이 흐려진다.

## Consequences

- 이관 기간 동안 기존 135+ 어서션이 회귀 안전망을 유지하고, Wave 3 감사에서 100% 매핑이 확인된 뒤에만 구 단일 러너를 삭제하므로 테스트 공백이 발생하지 않는다.
- 문서 스크린샷 재생성(`docs/images/*.png`)은 전용 실행기 진입점으로 계속 지원된다.
