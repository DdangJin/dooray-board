---
status: accepted
---

# 점진적 그린 빌드 리팩터링 원칙 및 Stage 2 Go/No-Go 정량 기준

대규모 모듈 재구성 중 구조가 장기간 깨진 상태에 머무르는 것을 막기 위해 **매 단계·매 커밋마다 `./test.sh` 그린 빌드를 유지하고 Red → Green → Refactor 순서를 준수**한다. 또한 Stage 2(`/boost`, `refactor/swift-full-tdd` 전용 워크트리) 종료 시 아래 **4가지 정량 Go/No-Go 기준**을 모두 충족한 경우에만 Stage 3(`/teamwork`) 병렬 리팩터링에 진입한다.

## Incremental Sequence & Stage 2 Go/No-Go Criteria

- **진행 순서**: Stage 2(핵심 리스크 PoC → 프로토콜 경계 및 타깃 스켈레톤 동결 → TDD 하네스·정적 검사 구축 → `docs/PARITY_MATRIX.md` 작성) → Stage 3 Wave 1(`Core`·`Adapters`·`UI` 병렬 TDD) → Wave 2(`DoorayBoard` 실행 타깃 배선 + `build.sh` SwiftPM 전환 + 통합/UI 테스트) → Wave 3(패리티 100% 감사 + 레거시 러너 제거 + 실기 검증 후 `main` 머지).
- **Stage 2 Go/No-Go 정량 기준**:
  1. **빌드·서명·TCC 무회귀**: `swift build -c release` 산출물로 `build.sh` 앱 번들을 조립하고 `DoorayBoard Local Signer` 서명 검증(`codesign --verify --deep --strict`)을 통과하며, 기존 Full Disk Access(TCC) 권한이 재부여 없이 유지된다(`--status` 정상).
  2. **테스트 속도 & 결정성**: `DoorayBoardCoreTests`가 `RunLoop` 및 `UserDefaults.standard` 접근 없이 **1초 이내**에 결정적으로 실행되고, `swift test` 전체가 `-warnings-as-errors` 경고 0건으로 통과한다.
  3. **AppKit 오프스크린 UI 테스트 가능성**: `swift test` 프로세스 안에서 `NSPanel`/`NSView`를 생성해 포커스 비탈취·`acceptsFirstMouse`·레이아웃 비겹침·접근성 트리를 크래시나 행(hang) 없이 검증할 수 있다.
  4. **의존성 0개 & 리소스 비회귀**: `Package.swift` 외부 의존성 0개, 릴리즈 바이너리 유휴 메모리(RSS)가 현행 `v1.9.1` 대비 **+20% 이내**이며 CPU 회귀가 없다.

## Considered Options

- **정량 기준 없이 Stage 2 스켈레톤 완성 즉시 Stage 3 착수**: SwiftPM 릴리즈 빌드 서명/TCC 문제나 `swift test` 내 AppKit 초기화 제약이 Wave 2 이후에 뒤늦게 드러나 재작업 비용이 커진다.

## Consequences

- 기준 1~3 중 툴체인 제약으로 해결 불가능한 항목이 발견되면 Stage 3 진입을 즉시 중단(**No-Go**)하고, `docs/POC_RESULTS.md`에 근거를 기록한 뒤 해당 ADR(예: ADR-0001)을 수정해 대안으로 재검증한다.
- 리스크가 큰 빌드·UI·성능 검증이 Stage 2에서 선제 해소되므로 Stage 3 병렬 워커들은 동결된 경계 위에서 안전하게 속도를 낼 수 있다.
