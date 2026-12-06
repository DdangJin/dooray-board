# DoorayBoard Swift 네이티브 유지 + Full TDD 리팩터링 3단계 실행 계획

> **상태: 완료** — Stage 1(ADR·용어집 확정) → Stage 2(PoC·경계 동결·TDD 하네스·매트릭스) → Stage 3(Wave 1 병렬 TDD · Wave 2 앱 조립 · Wave 3 패리티 172/172 감사, SwiftPM 85개 테스트 통과, 실기 배포·서명·TCC·RSS 검증 및 `main` 머지) 전 단계가 완료되었습니다. ([`docs/PARITY_MATRIX.md`](PARITY_MATRIX.md) 참고)

## 1. 개요 & 3단계 로드맵

- **목적**: DoorayBoard(`v1.9.1`)의 macOS 네이티브 강점(저메모리, 포커스 비탈취 `NSPanel`, macOS 1급 API, TCC·로컬 코드 서명 안정성)을 그대로 유지하면서, 기존 구조를 **Full TDD 친화적인 모듈형 Swift 아키텍처**로 개선하기 위해 작업을 3개의 독립 단계(`/grill-with-docs` → `/boost` → `/teamwork`)로 나누어 순차 실행합니다.
- **원칙**: 이 문서는 각 단계의 **실행 순서·범위·산출물·진입/완료 기준(Exit Gate)** 만 정의합니다. 세부 기술 분석, 빌드/테스트 도구 선정, 모듈 분할 결정은 각 단계를 실행할 때 수행합니다.

```mermaid
flowchart LR
    S1["Stage 1: /grill-with-docs (리팩터링 방향 · ADR · 용어집)"] -->|"Exit Gate 1: ADR 확정 및 Go/No-Go 합의"| S2["Stage 2: /boost (핵심 PoC · 경계 동결 · TDD 하네스)"]
    S2 -->|"Exit Gate 2: PoC 통과 및 경계/CI 동결"| S3["Stage 3: /teamwork (병렬 Full TDD 리팩터링 · 패리티 검증)"]
    S3 -->|"Exit Gate 3: 100% 패리티 및 실기 검증 완료"| DONE["리팩터링 완료"]
```

| 단계 | 사용 커맨드 | 핵심 목표 | 주요 산출물 | Exit Gate |
|---|---|---|---|---|
| **Stage 1** | `/grill-with-docs` | 빌드·모듈 경계·UI 분해·TDD 정책 의사결정 및 도메인 용어 확정 | `docs/adr/*.md`, `GLOSSARY.md` | 체크리스트 전 항목 확정 & Go/No-Go 기준 합의 |
| **Stage 2** | `/boost` | 핵심 리스크 PoC 선검증, 프로토콜 경계 동결, Full TDD 하네스 구축 | `docs/POC_RESULTS.md`, 동결된 프로토콜 경계, TDD 하네스, `docs/PARITY_MATRIX.md` | PoC 전부 통과(불가 시 ADR 재검토), 경계 동결, 스켈레톤 CI 통과 |
| **Stage 3** | `/teamwork` | 동결된 경계 위에서 영역별 병렬 Full TDD 리팩터링 및 패리티 검증 | 모듈화된 Swift 구현체, 전체 테스트 스위트, 갱신된 빌드/배포 스크립트 | 전체 테스트(단위·통합·UI·정적 검사) 및 실기 검증 통과 |

### Git 브랜치 · 워크트리 운영 전략
- **계획서 & Stage 1 (`/grill-with-docs`)**: 문서(`docs/SWIFT_TDD_REFACTORING_PLAN.md`, `docs/adr/*.md`, `GLOSSARY.md`)만 다루므로 **`main` 브랜치에서 진행 후 커밋**합니다. (이후 별도 워크트리 분기 시 계획·ADR·용어집이 그대로 포함되도록 합니다.)
- **Stage 2 (`/boost`) ~ Stage 3 (`/teamwork`)**: 빌드·코드 변경이 시작되는 Stage 2 진입 시 **전용 브랜치 + `git worktree`** (예: `git worktree add ../dooray-board-tdd -b refactor/swift-full-tdd`)로 분기해 진행합니다.
  - 기존 Swift `main` 작업 공간과 실사용 빌드를 오염시키지 않고 격리 유지
  - Stage 2 PoC에서 No-Go 판정 시 워크트리·브랜치 삭제로 깔끔하게 롤백 가능
  - Stage 3 병렬 워커들의 대규모 리팩터링을 안전하게 통합 후 검증 완료 시 `main`에 머지

---

## 2. 각 단계가 참고할 기존 기준 문서

모든 단계는 아래 기존 기준 문서의 불변 규칙과 동작 계약을 기준으로 삼습니다.

- [AGENTS.md](../AGENTS.md) — 포커스 비탈취, 읽기 전용 OS 접근, 쿠키 보안, 한국어 카피(`"대화방 N개"`, `"BOT N건"`, `"중요 N건"`, `"숨긴 대화방 관리"`), 접근성 불변 규칙
- [ARCHITECTURE.md](ARCHITECTURE.md) — 현재 9개 Swift 모듈 구성 및 데이터 흐름
- [DEVELOPMENT.md](DEVELOPMENT.md) — 워처/WAPI 데이터 계약, UI/레이아웃/상태 규칙, 테스트 및 런타임 검증 절차
- [Tests/DoorayBoardTests.swift](../Tests/DoorayBoardTests.swift) 및 [test.sh](../test.sh) — 기존 테스트 기준선(135+ 어서션) 및 정적 불변 검사 게이트
- [build.sh](../build.sh) 및 [setup-signing-cert.sh](../setup-signing-cert.sh) — 앱 번들링, 로컬 인증서 서명, TCC 유지 절차

---

## 3. Stage 1: `/grill-with-docs` — 리팩터링 방향, ADR 및 도메인 용어 확정

### 역할
코드 리팩터링이나 PoC 착수 전에 빌드/테스트 체계, 모듈 경계, UI 분해 방식, 점진적 전환 기준을 인터뷰 형식으로 모두 명확히 하여 `docs/adr/*.md`와 `GLOSSARY.md`로 고정합니다.

### 하지 않는 것
- 프로덕션/테스트 코드 수정
- `Package.swift` 생성 및 `build.sh`/`test.sh` 변경

### 다룰 의사결정 체크리스트
1. **빌드 & 테스트 체계**: 현행 `swiftc` 직접 컴파일을 유지할지, SwiftPM(`Package.swift`) + `XCTest`/`Swift Testing`으로 전환할지 (외부 의존성 0개 원칙 및 `build.sh` 앱 번들링·로컬 서명 호환성 포함)
2. **모듈·프로토콜(포트/어댑터) 경계**: 순수 도메인(`Core`), macOS OS 어댑터(`Watchers`/`Enricher`), UI/셸(`AppKit`) 분리 단위와 전역 상태(`Preferences.shared`, `RunLoop`) 제거 범위
3. **UI 분해 & 유지보수 전략**: `BoardUI.swift`·`BannerUI.swift` 분해 시 순수 AppKit 컴포넌트 분할을 유지할지, 부분적으로 SwiftUI(`NSHostingView`) 도입을 검토할지 (포커스 비탈취·`acceptsFirstMouse`·VoiceOver·메모리 트레이드오프 포함)
4. **Full TDD 테스트 피라미드 구성**: 순수 도메인 단위 테스트(Fake Clock/인메모리 포트), 임시 SQLite·APFS inode·로컬 목 서버 통합 테스트, UI 상태/스냅샷/접근성 테스트, `test.sh` 정적 불변 검사 계층 및 Red → Green → Refactor 강제 규칙
5. **호환성 및 운영 무중단 기준**: 기존 135+ 테스트 이관 방식, `UserDefaults` 키·CLI 플래그·`LaunchAgent`·`DoorayBoard Local Signer` TCC 권한 유지 조건
6. **점진적 리팩터링 전략 & Go/No-Go 기준**: 매 단계 그린 빌드를 유지하는 분할 순서와 PoC 실패/복잡도 초과 시 중단·선회 기준

### 산출물 & Exit Gate
- **산출물**: `docs/adr/*.md` (독립 의사결정별 ADR) 및 `GLOSSARY.md` (도메인 용어 확정 시 생성)
- **Exit Gate**: 위 6가지 의사결정 항목이 모두 확정되고, Stage 2에서 검증할 Go/No-Go 기준이 문서에 명시됨

### 실행용 `/grill-with-docs` 프롬프트 템플릿
```text
/grill-with-docs
docs/SWIFT_TDD_REFACTORING_PLAN.md 의 Stage 1을 진행하자.
AGENTS.md, docs/ARCHITECTURE.md, docs/DEVELOPMENT.md, test.sh, build.sh 를 기준으로
Swift 네이티브 유지 + Full TDD 리팩터링에 필요한 6가지 핵심 의사결정(빌드/테스트 체계, 모듈·프로토콜 경계, UI 분해 전략, Full TDD 피라미드, 운영 호환성, 점진적 리팩터링 및 Go/No-Go 기준)을 인터뷰로 확정해줘.
도메인 용어가 정리되면 GLOSSARY.md 도 함께 정리하고, 코드는 수정하지 말고 최종 합의를 docs/adr/*.md 로 남겨줘.
```

---

## 4. Stage 2: `/boost` — 핵심 PoC 검증, 프로토콜 경계 동결, Full TDD 하네스 구축

### 역할
Stage 1의 ADR을 바탕으로 빌드·테스트·UI 리스크를 PoC로 먼저 검증하고, Stage 3의 병렬 워커들이 충돌 없이 따라갈 프로토콜 경계와 Full TDD 테스트 하네스를 동결합니다.

### 하지 않는 것
- 전체 모듈 이식 및 UI 화면 전면 분해

### 진행 항목 체크리스트
1. **핵심 리스크 PoC 검증 (`docs/POC_RESULTS.md`)**
   - ADR에서 선택한 빌드/테스트 체계와 [build.sh](../build.sh) 앱 번들·로컬 인증서 서명·TCC 유지 호환성 검증
   - (UI에 SwiftUI 부분 도입을 검토하기로 한 경우) `NSPanel(.nonactivatingPanel)` 위 포커스 비탈취, `acceptsFirstMouse` 단일 클릭, VoiceOver, 메모리 영향 검증
   - `UserDefaults` 스위트 격리 및 Fake Clock 기반 결정적(deterministic) 단위 테스트 실행 속도·안정성 검증
2. **모듈·프로토콜(포트/어댑터) 경계 동결**
   - 순수 도메인, OS/외부 I/O 프로토콜, UI 프레젠터 경계 및 디렉터리/타깃 스켈레톤 확정 *(구체 경로와 모듈 구조는 Stage 1 ADR 기준)*
3. **Full TDD 하네스 & 정적 불변 검사 구축**
   - 단위·통합·UI 테스트 실행 파이프라인 및 `-warnings-as-errors` 검증 구성
   - 기존 [test.sh](../test.sh) 정적 불변 규칙(쓰기 SQLite 금지, `makeKeyAndOrderFront` 금지, 도메인 순수성, PII/사내 도메인 금지, 한국어 카피 규칙) 자동화 유지/강화
4. **1:1 패리티 & 리팩터링 매트릭스 작성**
   - [Tests/DoorayBoardTests.swift](../Tests/DoorayBoardTests.swift)의 135+ 어서션과 [DEVELOPMENT.md](DEVELOPMENT.md) 불변 규칙을 `docs/PARITY_MATRIX.md`에 매핑

### 산출물 & Exit Gate
- **산출물**: `docs/POC_RESULTS.md`, 동결된 프로토콜 경계·스켈레톤, 동작하는 Full TDD 하네스 및 정적 불변 검사, `docs/PARITY_MATRIX.md`
- **Exit Gate**:
  - Go/No-Go PoC 전 항목 통과 (불가 시 Stage 1 ADR 재검토)
  - 프로토콜 경계 및 디렉터리/타깃 구조 동결 완료
  - 스켈레톤 상태에서 빌드·테스트·정적 불변 검사 CI 그린

### 실행용 `/boost` 프롬프트 템플릿
```text
/boost
docs/SWIFT_TDD_REFACTORING_PLAN.md 의 Stage 2와 docs/adr/*.md, GLOSSARY.md 를 기준으로 진행하자.
1) 빌드/테스트·서명/TCC·(필요 시)UI 호환성 PoC를 검증해 docs/POC_RESULTS.md 로 남기고,
2) 순수 도메인·OS 프로토콜·UI 프레젠터 경계와 타깃 스켈레톤을 동결하고,
3) 단위/통합/UI Full TDD 하네스와 test.sh 정적 불변 검사 파이프라인을 구축하고,
4) Tests/DoorayBoardTests.swift 및 docs/DEVELOPMENT.md 기반 docs/PARITY_MATRIX.md 를 작성해줘.
전체 모듈 이식은 하지 말고 Stage 3 병렬 리팩터링이 가능한 기준선까지 검증해줘.
```

---

## 5. Stage 3: `/teamwork` — 병렬 Full TDD 리팩터링 및 패리티 검증

### 역할
Stage 2에서 동결된 프로토콜 경계와 TDD 하네스 위에서 영역별 워커가 파일 소유권을 분리해 병렬로 **Red → Green → Refactor** 리팩터링을 수행하고, 최종 패리티 감사 후 `main`에 통합합니다.

### 권장 워커 분업 단위
> 아래 역할과 대상은 Stage 2에서 동결된 모듈/타깃 구조를 따르는 예시입니다.

| 워커 | 담당 영역 (소유권 분리) | 주요 리팩터링 & TDD 대상 |
|---|---|---|
| **Worker 1 (`domain-tdd`)** | 순수 도메인 모듈 & 단위 테스트 | `Preferences` 스키마·`Models`·파서·분류기(`@멘션`/`DM`/`그룹`/`BOT`)·`ScreenResolver`·`ToastManager` 상태 머신(전역 상태·`RunLoop` 의존 제거 + Fake Clock 단위 TDD) |
| **Worker 2 (`watchers-tdd`)** | macOS OS 어댑터 & 통합 테스트 | `UserNotedWatcher`, `DoorayLogWatcher`, `FocusModeWatcher`, `DoorayDeepLinkResolver`, `DoorayAttachmentEnricher`, `GlobalHotKeyManager` (프로토콜 어댑터 분리 + 임시 SQLite·APFS inode·로컬 목 HTTP 통합 TDD) |
| **Worker 3 (`ui-shell-tdd`)** | UI 컴포넌트·패널·셸 & UI/접근성 테스트 | `BoardUI`·`BannerUI` 컴포넌트 분할, `AppDelegate` 조립·트레이·전력/화면잠금, `main` CLI/단일 인스턴스 락 (프레젠터/뷰모델 분리 + 스냅샷·접근성·레이아웃 TDD) |
| **Worker 4 (`parity-verifier`)** | `docs/PARITY_MATRIX.md`, 정적 불변 검사, 실기 회귀 검증 | 기존 135+ 테스트 1:1 패리티 감사, `build.sh`·`install-launchagent.sh`·CLI 시나리오·포커스 비탈취·TCC·메모리/CPU 회귀 검증 |

### 진행 웨이브
1. **Wave 1 (병렬 TDD 분리)**: Worker 1(순수 도메인) + Worker 2(macOS 어댑터) + Worker 3(프로토콜 목 기반 UI 컴포넌트/프레젠터) 동시 진행
2. **Wave 2 (앱 조립 배선 & 통합 테스트)**: 엔트리포인트/`AppDelegate`에 도메인·어댑터·UI 연결 및 전체 통합/UI 테스트 통과
3. **Wave 3 (최종 감사 & 머지)**: Worker 4의 패리티 100% 검증 + [DEVELOPMENT.md §4](DEVELOPMENT.md) 실기 런타임 검증(`--send-test`, `--simulate-read-channel`, `--clear`, `--status`, `build.sh`, `install-launchagent.sh`, TCC) 통과 후 `main` 머지

### 산출물 & Exit Gate
- **산출물**: 모듈화된 Swift 구현체, 전체 Full TDD 테스트 스위트, 100% 완료 표기된 `docs/PARITY_MATRIX.md`, 갱신된 빌드/배포 스크립트
- **Exit Gate**:
  - 단위·통합·UI·정적 불변 검사 모두 경고/실패 0건 통과
  - 실기 환경에서 포커스 비탈취, TCC 유지, 기존 대비 동등 이상의 메모리/CPU 프로파일 충족
  - `main` 머지 및 배포 검증 완료

### 실행용 `/teamwork` 프롬프트 템플릿
```text
/teamwork
docs/SWIFT_TDD_REFACTORING_PLAN.md 의 Stage 3을 실행하자.
기준 문서: docs/adr/*.md, GLOSSARY.md, docs/PARITY_MATRIX.md, AGENTS.md, docs/DEVELOPMENT.md.
동결된 프로토콜 경계와 테스트 계약을 변경하지 말고(필요 시 보고), 4개 워커(domain-tdd, watchers-tdd, ui-shell-tdd, parity-verifier)가 파일 소유권을 분리해 모든 모듈을 Red → Green → Refactor 순서의 Full TDD로 리팩터링해줘.
Wave 1(병렬 TDD 분리) → Wave 2(앱 조립 & 통합 테스트) → Wave 3(패리티 100% 감사 & 실기 검증) 순서로 완료 기준을 모두 검증해줘.
```

---

## 6. 진행 체크박스 트래커

- **Stage 1 (`/grill-with-docs` · `main` 브랜치)**
  - [x] 6가지 핵심 의사결정 인터뷰 완료
  - [x] `docs/adr/*.md` 및 `GLOSSARY.md` 확정, Go/No-Go 기준 합의 및 `main` 커밋
- **Stage 2 (`/boost` · 전용 브랜치 + 워크트리)**
  - [x] 전용 브랜치/워크트리 분기 (`refactor/swift-full-tdd`)
  - [x] 핵심 리스크 PoC 전 항목 검증 통과 (`docs/POC_RESULTS.md`)
  - [x] 프로토콜 경계 및 타깃 스켈레톤 동결
  - [x] Full TDD 하네스 및 정적 불변 검사 CI 통과
  - [x] `docs/PARITY_MATRIX.md` 작성 완료
- **Stage 3 (`/teamwork` · 전용 브랜치 + 워크트리)**
  - [x] Wave 1: 도메인·어댑터·UI 병렬 Full TDD 리팩터링 완료
  - [x] Wave 2: 앱 조립 배선 및 통합/UI 테스트 통과
  - [x] Wave 3: 패리티 100% 감사, 실기 검증 및 `main` 머지 완료
