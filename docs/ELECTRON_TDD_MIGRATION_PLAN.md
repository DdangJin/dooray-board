# DoorayBoard Electron + Full TDD 전환 3단계 실행 계획

## 1. 개요 & 3단계 로드맵

- **목적**: 기존 Swift 기반 DoorayBoard(`v1.9.1`)를 Electron + TypeScript + Full TDD 아키텍처로 전환하기 위해, 작업을 3개의 독립 단계(`/grill-with-docs` → `/boost` → `/teamwork`)로 나누어 순차 실행합니다.
- **원칙**: 이 문서는 각 단계의 **실행 순서·범위·산출물·진입/완료 기준(Exit Gate)** 만 정의합니다. 세부 기술 분석, 라이브러리 선정, 구현 방식 결정은 각 단계를 실행할 때 수행합니다.

```mermaid
flowchart LR
    S1["Stage 1: /grill-with-docs (전환 방향 · ADR · 용어집)"] -->|"Exit Gate 1: ADR 확정 및 Go/No-Go 합의"| S2["Stage 2: /boost (PoC · 계약 동결 · TDD 하네스)"]
    S2 -->|"Exit Gate 2: PoC 통과 및 계약/CI 동결"| S3["Stage 3: /teamwork (병렬 Full TDD 이식 · 컷오버)"]
    S3 -->|"Exit Gate 3: 100% 패리티 및 실기 검증 완료"| DONE["전환 완료"]
```

| 단계 | 사용 커맨드 | 핵심 목표 | 주요 산출물 | Exit Gate |
|---|---|---|---|---|
| **Stage 1** | `/grill-with-docs` | 전환 타당성·아키텍처·TDD 정책 의사결정 및 도메인 용어 확정 | `docs/adr/*.md`, `GLOSSARY.md` | 체크리스트 전 항목 확정 & Go/No-Go 기준 합의 |
| **Stage 2** | `/boost` | 고위험 macOS PoC 선검증, 경계/IPC 동결, TDD 하네스 구축 | `docs/POC_RESULTS.md`, `src/ports/`·IPC 계약, TDD 하네스, `docs/PARITY_MATRIX.md` | PoC 전부 통과(불가 시 ADR 재검토), 계약 동결, 스켈레톤 CI 통과 |
| **Stage 3** | `/teamwork` | 동결된 계약 위에서 영역별 병렬 Full TDD 이식 및 컷오버 | Electron 앱 구현체, 패리티 테스트, 빌드/배포 스크립트 | 전체 테스트(단위·통합·UI·E2E·정적 검사) 및 실기 검증 통과 |

### Git 브랜치 · 워크트리 운영 전략
- **계획서 & Stage 1 (`/grill-with-docs`)**: 문서(`docs/ELECTRON_TDD_MIGRATION_PLAN.md`, `docs/adr/*.md`, `GLOSSARY.md`)만 다루므로 **`main` 브랜치에서 진행 후 커밋**합니다. (이후 별도 워크트리 분기 시 계획·ADR·용어집이 그대로 포함되도록 합니다.)
- **Stage 2 (`/boost`) ~ Stage 3 (`/teamwork`)**: 코드·PoC 작업이 시작되는 Stage 2 진입 시 **전용 브랜치 + `git worktree`** (예: `git worktree add ../dooray-board-electron -b feat/electron-tdd`)로 분기해 진행합니다.
  - 기존 Swift `main` 작업 공간과 실사용 빌드를 오염시키지 않고 격리 유지
  - Stage 2 PoC에서 No-Go 판정 시 워크트리·브랜치 삭제로 깔끔하게 롤백 가능
  - Stage 3 병렬 워커들의 대규모 변경을 안전하게 통합 후 최종 컷오버 시 머지

---

## 2. 각 단계가 참고할 기존 기준 문서

모든 단계는 아래 기존 기준 문서의 불변 규칙과 동작 계약을 기준으로 삼습니다.

- [AGENTS.md](../AGENTS.md) — 포커스 비탈취, 읽기 전용 OS 접근, 쿠키 보안, 한국어 카피(`"대화방 N개"`, `"BOT N건"`, `"중요 N건"`, `"숨긴 대화방 관리"`), 접근성 불변 규칙
- [ARCHITECTURE.md](ARCHITECTURE.md) — 현재 9개 Swift 모듈 구성 및 데이터 흐름
- [DEVELOPMENT.md](DEVELOPMENT.md) — 워처/WAPI 데이터 계약, UI/레이아웃/상태 규칙, 테스트 및 런타임 검증 절차
- [Tests/DoorayBoardTests.swift](../Tests/DoorayBoardTests.swift) 및 [test.sh](../test.sh) — 기존 테스트 기준선(135+ 어서션) 및 정적 불변 검사 게이트

---

## 3. Stage 1: `/grill-with-docs` — 전환 방향, ADR 및 도메인 용어 확정

### 역할
코드 작성이나 PoC 착수 전에 전환 범위, 기술적 트레이드오프, 테스트 전략, 중단 기준을 인터뷰 형식으로 모두 명확히 하여 `docs/adr/*.md`와 `GLOSSARY.md`로 고정합니다.

### 하지 않는 것
- 프로덕션/PoC 코드 작성
- npm 패키지 설치 및 빌드 설정 변경

### 다룰 의사결정 체크리스트
1. **전환 방식**: 순수 Electron(Node 네이티브 애드온 포함)으로 갈지, 경량 네이티브/Swift 헬퍼를 유지하는 하이브리드로 갈지
2. **포커스 비탈취 & macOS 저수준 OS 연동 방침**: `NSPanel(.nonactivatingPanel)` + 비활성 단일 클릭(`acceptsFirstMouse`), `usernoted` 읽기 전용 조회, `Cookies` `:memory:` 백업, `FocusModeWatcher`, 글로벌 단축키를 어떤 경계로 다룰지
3. **렌더러 UI 스택 & 상시 구동 리소스 예산**: UI 프레임워크 선택 기준 및 상주 메모리/CPU 상한 목표
4. **Full TDD 테스트 피라미드 구성**: 단위·통합·UI 컴포넌트·Electron E2E·정적 불변 검사 도구와 Red → Green → Refactor 강제 규칙
5. **패키징·로컬 코드 서명·TCC 유지 전략**: 기존 로컬 인증서(`setup-signing-cert.sh`)와 `LaunchAgent` 배포 흐름 유지 방안
6. **마이그레이션 및 컷오버 전략**: 기존 Swift 앱을 유지하면서 병행 디렉터리/브랜치에서 구축할지, 기존 사용자 설정(`UserDefaults`의 키워드·숨긴 대화방·모니터 ID·캐시 등)을 자동 이관할지 초기화할지, 컷오버 조건과 Swift 레거시 처리 시점을 어떻게 둘지

### 산출물 & Exit Gate
- **산출물**: `docs/adr/*.md` (독립 의사결정별 ADR) 및 `GLOSSARY.md` (도메인 용어 확정 시 생성)
- **Exit Gate**: 위 6가지 의사결정 항목이 모두 확정되고, Stage 2에서 실패 시 되돌리거나 선회할 Go/No-Go 기준이 문서에 명시됨

### 실행용 `/grill-with-docs` 프롬프트 템플릿
```text
/grill-with-docs
docs/ELECTRON_TDD_MIGRATION_PLAN.md 의 Stage 1을 진행하자.
AGENTS.md, docs/ARCHITECTURE.md, docs/DEVELOPMENT.md, test.sh 를 기준으로
Electron + Full TDD 전환에 필요한 6가지 핵심 의사결정(전환 방식, macOS 저수준 연동, UI 스택/리소스 예산, Full TDD 피라미드, 서명/TCC 유지, 마이그레이션/컷오버 전략)과 Go/No-Go 기준을 인터뷰로 확정해줘.
도메인 용어가 정리되면 GLOSSARY.md 도 함께 정리하고, 코드는 작성하지 말고 최종 합의를 docs/adr/*.md 로 남겨줘.
```

---

## 4. Stage 2: `/boost` — 고위험 PoC 검증, 계약 동결, Full TDD 하네스 구축

### 역할
Stage 1의 ADR을 바탕으로 실패 위험이 가장 큰 macOS 저수준 제약을 PoC로 먼저 검증하고, Stage 3의 병렬 워커들이 충돌 없이 따라갈 인터페이스·IPC 계약·TDD 테스트 하네스를 동결합니다.

### 하지 않는 것
- 전체 기능 이식 및 세부 UI 화면 구현

### 진행 항목 체크리스트
1. **고위험 macOS PoC 검증 (Go/No-Go)**
   - 포커스 비탈취 패널(보조 모니터 전체 프레임 표시, 다른 앱 입력 중 포커스 비탈취, 비활성 상태 단일 클릭, 화면 공유 차단)
   - `usernoted` 읽기 전용 조회 및 바이너리 plist 파싱
   - 임시 파일 없는 `:memory:` 쿠키 DB 백업 및 `SESSION` 1건 추출
   - Accessibility 권한 없는 글로벌 단축키, `Assertions.json` 감시, 로컬 서명 재빌드 시 TCC 권한 유지
2. **포트/어댑터 경계 & IPC 계약 동결**
   - 순수 도메인(`src/domain/`), OS/외부 포트(`src/ports/`), macOS 어댑터(`src/adapters/macos/`), Main/Preload/Renderer 및 단일 IPC 스키마(`src/shared/ipc.ts`) 스켈레톤 확정 *(위 경로는 예시이며, 병행 디렉터리 `electron/src/...` 등 최종 루트 구조와 글로벌 단축키 모듈 소속은 Stage 1 ADR 및 계약 동결 시 확정)*
3. **Full TDD 하네스 & 정적 불변 검사 구축**
   - 단위 테스트(Fake Clock/In-Memory Port), 통합 테스트(임시 SQLite·임시 로그 파일·로컬 목 서버), 컴포넌트/Electron E2E 테스트 실행 파이프라인 구축
   - 기존 [test.sh](../test.sh) 정적 불변 규칙(쓰기 DB 열기 금지, 포커스 탈취 API 금지, 도메인 순수성, PII/사내 도메인 금지, 한국어 카피 규칙)을 자동 검사 스크립트로 이식
4. **1:1 패리티 매트릭스 작성**
   - [Tests/DoorayBoardTests.swift](../Tests/DoorayBoardTests.swift) 및 [DEVELOPMENT.md](DEVELOPMENT.md)의 모든 요구사항을 `docs/PARITY_MATRIX.md`에 매핑

### 산출물 & Exit Gate
- **산출물**: `docs/POC_RESULTS.md`, 동결된 `src/ports/` 및 IPC 스키마, 동작하는 TDD 하네스 및 정적 불변 검사, `docs/PARITY_MATRIX.md`
- **Exit Gate**:
  - Go/No-Go PoC 전 항목 통과 (불가 시 Stage 1 ADR 재검토)
  - 포트 인터페이스·IPC 스키마 동결 완료
  - 빈 스켈레톤 상태에서 테스트·린트·정적 불변 검사 CI 그린

### 실행용 `/boost` 프롬프트 템플릿
```text
/boost
docs/ELECTRON_TDD_MIGRATION_PLAN.md 의 Stage 2와 docs/adr/*.md, GLOSSARY.md 를 기준으로 진행하자.
1) 고위험 macOS PoC(포커스 비탈취 + 비활성 단일 클릭, usernoted readonly, :memory: 쿠키 백업, 글로벌 단축키/TCC 서명 유지)를 먼저 검증해 docs/POC_RESULTS.md 로 남기고,
2) 순수 도메인/포트/어댑터 디렉터리 스켈레톤과 Main-Preload-Renderer IPC 계약을 동결하고,
3) 단위/통합/E2E Full TDD 하네스와 test.sh 기반 정적 불변 검사 스크립트를 구축하고,
4) Tests/DoorayBoardTests.swift 및 docs/DEVELOPMENT.md 기반 docs/PARITY_MATRIX.md 를 작성해줘.
전체 기능 이식은 하지 말고 Stage 3 병렬 작업이 가능한 기준선까지 검증해줘.
```

---

## 5. Stage 3: `/teamwork` — 병렬 Full TDD 이식 및 패리티 검증·컷오버

### 역할
Stage 2에서 동결된 계약과 TDD 하네스 위에서 영역별 워커가 파일 소유권을 분리해 병렬로 **Red → Green → Refactor** 이식을 수행하고, 최종 패리티 감사 후 컷오버합니다.

### 권장 워커 분업 단위
> 아래 경로는 Stage 2에서 동결된 디렉터리 구조를 따르는 예시입니다. 글로벌 단축키 구현체는 Stage 2 계약 동결 결과에 따라 네이티브 어댑터(Worker 2) 또는 Electron `globalShortcut`(Worker 3) 중 한쪽으로 귀속합니다.

| 워커 | 담당 영역 (파일 소유권 분리) | 주요 이식 대상 |
|---|---|---|
| **Worker 1 (`domain-tdd`)** | `src/domain/**`, `tests/unit/domain/**` | 설정·모델·파서·분류기(`@멘션`/`DM`/`그룹`/`BOT`)·화면 해석·큐/병합/보류/되돌리기 상태 머신 |
| **Worker 2 (`watchers-tdd`)** | `src/adapters/macos/**`, `tests/integration/watchers/**` | `UserNotedWatcher`, `DoorayLogWatcher`, `FocusModeWatcher`, `DoorayDeepLinkResolver`, `DoorayAttachmentEnricher` |
| **Worker 3 (`electron-ui-tdd`)** | `src/main/**`, `src/preload/**`, `src/renderer/**`, `tests/ui/**`, `tests/e2e/**` | 전용 보드·배너·봇 티커 바 UI, 트레이 메뉴, 글로벌 단축키, CLI 인자·단일 인스턴스 락, 좁은 화면 반응형, OLED 대기 화면, 손쉬운 사용 |
| **Worker 4 (`parity-verifier`)** | `tests/parity/**`, `docs/PARITY_MATRIX.md`, 정적 불변 검사 스크립트 | 기존 135+ 테스트 1:1 패리티 감사, 불변 규칙·한국어 카피 검증, 실기 포커스·메모리·CPU·TCC·스크린샷 회귀 비교 |

### 진행 웨이브
1. **Wave 1 (병렬 TDD 이식)**: Worker 1(도메인) + Worker 2(워처/보강기) + Worker 3(목 IPC 기반 Electron UI) 동시 진행
2. **Wave 2 (통합 배선 & E2E)**: Main 프로세스에 도메인·어댑터·UI 연결 및 Playwright Electron E2E 전체 시나리오 통과
3. **Wave 3 (최종 감사 & 컷오버)**: Worker 4의 패리티 100% 검증 + [DEVELOPMENT.md §4](DEVELOPMENT.md) 실기 런타임 검증(`--send-test`, `--simulate-read-channel`, `--clear`, `--status`, `LaunchAgent`, TCC) 통과 후 컷오버

### 산출물 & Exit Gate
- **산출물**: Electron 앱 전체 구현체, 100% 완료 표기된 `docs/PARITY_MATRIX.md`, 패키징·서명·LaunchAgent 배포 스크립트
- **Exit Gate**:
  - 단위·통합·UI·E2E·정적 불변 검사 모두 경고/실패 0건 통과
  - 실기 환경에서 포커스 비탈취, TCC 동작, ADR 리소스 예산 충족
  - 기존 Swift 코드 대비 컷오버 승인

### 실행용 `/teamwork` 프롬프트 템플릿
```text
/teamwork
docs/ELECTRON_TDD_MIGRATION_PLAN.md 의 Stage 3을 실행하자.
기준 문서: docs/adr/*.md, GLOSSARY.md, docs/PARITY_MATRIX.md, AGENTS.md, docs/DEVELOPMENT.md.
동결된 src/ports/ 와 IPC 계약을 변경하지 말고(필요 시 보고), 4개 워커(domain-tdd, watchers-tdd, electron-ui-tdd, parity-verifier)가 파일 소유권을 분리해 모든 기능을 Red → Green → Refactor 순서의 Full TDD로 이식해줘.
Wave 1(병렬 이식) → Wave 2(통합 배선 & E2E) → Wave 3(패리티 100% 감사 & 실기 검증) 순서로 완료 기준을 모두 검증해줘.
```

---

## 6. 진행 체크박스 트래커

- **Stage 1 (`/grill-with-docs` · `main` 브랜치)**
  - [ ] 6가지 핵심 의사결정 인터뷰 완료
  - [ ] `docs/adr/*.md` 및 `GLOSSARY.md` 확정, Go/No-Go 기준 합의 및 `main` 커밋
- **Stage 2 (`/boost` · 전용 브랜치 + 워크트리)**
  - [ ] 전용 브랜치/워크트리 분기 (`feat/electron-tdd`)
  - [ ] 고위험 macOS PoC 전 항목 검증 통과 (`docs/POC_RESULTS.md`)
  - [ ] 포트/어댑터 스켈레톤 및 IPC 스키마 동결
  - [ ] Full TDD 하네스 및 정적 불변 검사 CI 통과
  - [ ] `docs/PARITY_MATRIX.md` 작성 완료
- **Stage 3 (`/teamwork` · 전용 브랜치 + 워크트리)**
  - [ ] Wave 1: 도메인·워처·UI 병렬 TDD 이식 완료
  - [ ] Wave 2: Main 통합 배선 및 Electron E2E 통과
  - [ ] Wave 3: 패리티 100% 감사, 실기 검증 및 컷오버 완료
