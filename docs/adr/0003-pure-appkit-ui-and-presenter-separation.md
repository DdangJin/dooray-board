---
status: accepted
---

# 순수 AppKit 컴포넌트 분할 + 순수 Swift 프레젠터 분리 (SwiftUI 미도입)

`BoardUI.swift`(2,818줄)와 `BannerUI.swift`(979줄)를 유지보수 가능한 단위로 분해할 때 SwiftUI(`NSHostingView`) 도입 대신 **순수 AppKit 뷰 컴포넌트 분할과 순수 Swift 프레젠터(ViewState) 분리**를 채택한다. DoorayBoard의 핵심 불변 규칙인 포커스 비탈취(`NSPanel .nonactivatingPanel`, `canBecomeKey/Main = false`), 비활성 패널 위 단일 클릭(`acceptsFirstMouse -> true`), `NSAccessibilityGroup` + 개별 버튼 VoiceOver 탐색, 호버 재동기화, OLED 대기 모드 12pt 픽셀 시프트, 저메모리 특성을 호스팅 브리지 리스크 없이 그대로 보존하기 위함이다.

## Considered Options

- **패널 셸은 AppKit 유지 + 내부 카드/헤더에 SwiftUI(`NSHostingView`) 부분 도입**: 선언형 UI 작성은 간결해지지만, `.nonactivatingPanel` 위 `acceptsFirstMouse` 단일 클릭, 팝업 메뉴 종료 후 호버 재동기화, VoiceOver 그룹 탐색, 메모리 오버헤드를 Stage 2 PoC로 검증해야 하는 위험이 크다.
- **현행 거대 파일 유지 + 내부 메서드 정리만 수행**: 리팩터링 폭은 작지만 거대 파일 구조와 UI 상태 계산의 단위 테스트 난이도가 해소되지 않는다.

## Consequences

- 상태·배치·축약·감쇠 계산은 순수 Swift 프레젠터로 빠져 `DoorayBoardCore`/`DoorayBoardUI` 순수 단위 테스트로 검증된다.
- AppKit 뷰 컴포넌트(헤더, 대화방 카드, BOT 요약 바, 대기 화면, 배너 카드, 공용 인터랙티브 컨트롤)는 얇은 렌더링·접근성·입력 전달 계층으로 남아 `@MainActor` 오프스크린 UI 테스트로 직접 검증된다.
- Stage 2에서 SwiftUI 호스팅 호환성 PoC를 수행할 필요가 없어 PoC 범위가 빌드·서명·TCC·테스트 하네스에 집중된다.
