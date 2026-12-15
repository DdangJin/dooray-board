# DoorayBoard

[![macOS](https://img.shields.io/badge/macOS-14.0%2B-black?logo=apple)](https://www.apple.com/macos/)
[![Swift](https://img.shields.io/badge/Swift-AppKit%20%2B%20SQLite3-orange?logo=swift)](https://www.swift.org/)
[![Dependencies](https://img.shields.io/badge/Dependencies-Zero-brightgreen)](#요구-사항)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

> **보조 모니터를 Dooray Messenger 전용 상시 알림 보드로 바꾸는 네이티브 macOS 유틸리티**  
> 작업 중인 주 모니터의 키보드 포커스를 뺏지 않고(`nonactivatingPanel`), 실시간 알림 분류 · 대화방 묶기 · 두레이 첨부(Attachment) 미리보기 · 읽음 자동 동기화를 제공합니다.

[빠른 시작](#빠른-시작) · [첨부(Attachment) 미리보기](#두레이-메신저-첨부attachment-미리보기) · [화면 구성](#화면-구성-및-분할-레이아웃) · [상세 사용 가이드](docs/USAGE.md) · [아키텍처 & 보안](docs/ARCHITECTURE.md)

---

<table>
  <tr>
    <td width="50%" align="center">
      <img src="docs/images/board-multi.png" alt="DoorayBoard 전용 보드 모드 (보조 모니터)" />
      <br /><sub><b>전용 보드 모드</b> (보조 모니터 상시 관제 · @멘션/DM/글타래/BOT 분리)</sub>
    </td>
    <td width="50%" align="center">
      <img src="docs/images/banner-mode.png" alt="DoorayBoard 배너 모드 (단일 모니터)" />
      <br /><sub><b>배너 모드</b> (단일 모니터 · 작업 포커스 비탈취 · 우상단 컴팩트 배너)</sub>
    </td>
  </tr>
</table>

## 왜 DoorayBoard인가요?

- **포커스 비탈취**: 코드를 치거나 문서를 작성하는 중에도 주 모니터 포커스를 절대 빼앗지 않습니다.
- **Calm UX & 시각 감쇠(Visual Decay)**: 설정한 `@멘션`(주황)과 `1:1 DM`(파란색)은 좌측 3.5pt 강조선·테두리와 함께 상단/좌측에 크게 띄우며(고정·P1 카드는 항상 선명 유지), 일반 대화방 카드는 시간이 지날수록(`15분 / 60분`) 대비를 부드럽게 낮춰 오래된 알림의 시각적 피로를 줄입니다. CI/모니터링 봇 알림은 하단 `BOT N건` 요약 바로 분리합니다.
- **원클릭 복사 · 카드별 문맥 보류 · P1 바로 이동 & 글로벌 단축키**: 카드 하단과 배너의 복사 버튼(`doc.on.doc`) 한 번으로 첨부 링크나 메시지 본문을 햅틱 피드백과 함께 즉시 복사할 수 있으며, 지금 바로 처리할 수 없는 카드는 **`⏰ 보류`**(고정 프리셋 `15분 / 30분 / 1시간 / 3시간` 및 요일·시간대별 **`오늘 오후 2시 / 오늘 퇴근 전 / 내일 오전 9시 / 월요일 오전 9시`**)로 잠시 치워둘 수 있습니다(새 메시지 도착 또는 메신저에서 읽음 시 자동 복귀). 상단 헤더 **`중요 N건`** 배지 및 글로벌 단축키(`⌃⌥⌘O` 최우선 P1/미확인 방 바로 이동 · `⌃⌥⌘B` 숨김 · `⌃⌥⌘P` 일시정지 · `⌃⌥⌘C` 비우기 · `⌃⌥⌘Z` 되돌리기)는 Accessibility 권한 없이 동작하며, `📌` 카드 고정, 우클릭 컨텍스트 메뉴, 4초 **되돌리기 토스트**, 되돌리기(`arrow.uturn.backward`, 최대 15건) 및 빠른 제어 **최근 알림 기록 20건 서랍**을 지원합니다.
- **macOS 집중 모드 연동 · 화면 잠금/공유 보호 · 전 표면 프라이버시 모드**: macOS 집중 모드(방해 금지) 상태를 자동 추적해 알림을 잠시 멈추고, 화면 잠금(`⌃⌘Q`) 시 보드·배너를 자동 숨김 처리합니다. 전용 보드와 배너 모두 `.darkAqua` 외관과 명시적 밝은 텍스트 색상을 적용해 macOS 라이트 모드에서도 HUD 글래스 가독성이 유지되며, **화면 공유·녹화에서 보드 숨기기**(`DedicatedBoardPanel` · `BannerPanel` · `QuickControlPanel` 모두 `sharingType = .none`)와 **프라이버시 모드**(카드·배너·VoiceOver·메뉴 막대·봇 티커·빠른 제어·헤더/Undo 마스킹)를 제공합니다.
- **전력 효율 · 저전력 모드 · 방해 금지 스케줄 · OLED 눈부심/번인 방지**: 디스플레이 잠자기(`screensDidSleep`), 창 가림(`occlusionState`), **macOS 저전력 모드(`Low Power Mode`)** 및 메모리 압박 이벤트를 감지해 폴링 주기와 애니메이션·픽셀 시프트·메모리 캐시를 자동 절전하며, 평일 근무 시간 외/야간 방해 금지 스케줄, `15분 / 30분 / 1시간` 스누즈, 자동 만료(P1·고정 카드 유지), **대기 화면 어둡게**(순수 블랙 배경 + 어두운 헤더 + 1분 주기 미세 픽셀 시프트), 일일 요약(`오늘 확인한 알림 N건`), 글자 크기·배경 투명도, macOS **동작 줄이기/대비 증가/투명도 줄이기**와 **VoiceOver(`NSAccessibilityGroup`)**를 지원합니다.
- **읽으면 자동으로 사라짐 & 빠른 트리아지 (Quick Peek · 스와이프 · 온디바이스 AI 요약)**: Dooray Messenger에서 해당 대화방을 열어 읽으면 보드 카드도 즉시 정리되며, 이미 읽은 뒤 늦게 도착하는 macOS 지연 알림도 자동 필터링합니다. 카드 내 **`이전 메시지 N건 펼치기`** Quick Peek, 카드 diff 기반 제자리 갱신(`reconcileCardViews`), 트랙패드 두 손가락 좌/우 스와이프 액션 미리보기(`✓ 확인 처리` · `⏰ 30분 뒤 알림`), macOS 26+ **Liquid Glass** 및 우선순위 큐 기반 **Apple Intelligence 온디바이스 한 줄 요약**(옵트인), 메뉴 막대 3단계 알림 아이콘(`bell` / `bell.badge` / `bell.badge.fill`)과 **`로그인 시 자동 시작` (`SMAppService.mainApp`)** 토글을 지원합니다.
- **보조 모니터 분리 중에도 누락 없음**: 대상 모니터가 잠깐 분리되어도 새 알림을 안전하게 보관했다가 다시 연결하면 `displayId` 기준으로 정확한 모니터에 즉시 복원합니다.
- **가벼운 제로 디펜던시 SwiftPM 앱**: 외부 라이브러리나 Electron 없이 [`Package.swift`](Package.swift) 기준 5개 SwiftPM 타깃(`DoorayBoardCore`, `DoorayBoardAdapters`, `DoorayBoardUI`, `DoorayBoard`, `DoorayBoardScreenshots`)으로 분리된 순수 `Foundation` + `AppKit` + `Carbon` + `SQLite3` 앱입니다.

---

## 두레이 메신저 첨부(Attachment) 미리보기

`Dooray! News`나 모니터링·웹훅 봇 메시지는 macOS 기본 알림에는 `"Comment @김개발"`처럼 요약 한 줄만 남는 경우가 많습니다.  
DoorayBoard는 Dooray Messenger의 로컬 세션을 안전하게(메모리 전용 SQLite, 로그/디스크 저장 없음) 참조해 **원본 첨부 블록**을 카드 안에 함께 복원합니다.

![DoorayBoard 첨부(Attachment) 미리보기 비교](docs/images/board-attachments.png)

- **업무 / 알림 제목 & 색상 강조선**: Dooray 프로젝트 업무 제목이나 `[WARNING]` 장애 알림 제목과 왼쪽 색상 바를 그대로 표시하며, 여러 첨부 블록이 붙은 웹훅 알림은 `+N개 첨부`로 함께 안내하고 `pretext`/`fallback` 본문도 자동 추출합니다.
- **첨부 본문/제목 & 배너 인라인 멘션 강조**: 본문과 첨부 제목/본문 안에 내 멘션 키워드가 포함되어 있으면 **P1 `@멘션` 카드로 승격**하고 전용 보드와 배너 양쪽에서 주황색으로 강조합니다.
- **원클릭 바로 열기 (`↗`)**: 첨부에 링크(`titleLink`)가 연결되어 있으면 첨부 영역을 클릭해 브라우저에서 바로 열 수 있습니다.

---

## 화면 구성 예시

<table>
  <tr>
    <td width="50%" align="center">
      <img src="docs/images/board-hero.png" alt="DoorayBoard 1개 대화방 대형 카드" />
      <br /><sub><b>대화방 1개 · 대형 카드 모드</b> (시인성 극대화 · 원클릭 대화방 이동)</sub>
    </td>
    <td width="50%" align="center">
      <img src="docs/images/board-standby.png" alt="DoorayBoard 대기 화면" />
      <br /><sub><b>대기 화면</b> (시계 · 날짜 · 실시간 감시 상태 · 모니터 전환)</sub>
    </td>
  </tr>
</table>

### 배너 모드 (단일 모니터 · 집중 작업용)

보조 모니터가 없는 노트북·외출 환경에서도 작업 중인 창의 키보드 포커스를 뺏지 않고 화면 모서리에 컴팩트 배너만 띄울 수 있습니다.

- **단일 모니터 집중 작업 & `DM·멘션 집중` 조합**: `QuickControlPanel` 또는 `세부 설정…`에서 **배너** 방식과 `DM·멘션 집중` 필터를 함께 켜면 중요한 `@멘션`·`1:1 DM`·`글타래` 답글만 화면 우상단(좌상단·중앙 상단·우하단 선택 가능)으로 받아보고 본업 흐름을 유지할 수 있습니다.
- **즉시 트리아지 & 놓친 배너 복구**: 배너 위 **마우스 호버 시 자동 닫힘 카운트다운 일시정지**, **트랙패드 가로 스와이프 닫기**, **`30분 뒤 다시 알림`(⏰)**, **원클릭 복사(`doc.on.doc`)**, **첨부 링크 바로 열기(`↗`)**를 지원하며, 이미 닫힌 배너도 **`⌃⌥⌘Z`** 또는 빠른 제어 **최근 알림 기록 서랍(20건)**에서 바로 다시 띄울 수 있습니다.

---

## 주요 기능 요약

1. **실시간 알림 감시 & 버스트 병합**: macOS `usernoted` SQLite DB를 **읽기 전용**(`kqueue` 이벤트 감시 + 2.0초 완화 폴링, 저전력 모드 4.0초, 디스플레이 잠자기 6.0초)으로 감시해 실행 시점 이후 새 알림만 즉시 표시하며, 한꺼번에 도착한 다수의 알림은 `showBatch`로 단일 보드 레이아웃 재계산으로 병합합니다.
2. **우선순위 분류 & 인라인 강조**:
   - **P1 `@멘션` (주황 테두리)**: 직접 등록한 멘션 키워드 또는 `@Channel`/`@All`(옵션) 매칭 시 본문과 첨부 내 키워드를 강조하고 테두리 펄스를 재생합니다.
   - **P1 `DM` (파란 테두리)**: 1:1 개인 메시지 우선 배치.
   - **P2 `그룹`**: 일반 대화방·스레드·웹훅 안내 메시지는 발신자 이름을 색상으로 분리하고 코드펜스·멘션 링크를 깔끔하게 정돈하며, 그룹방 커스텀 웹훅 봇이 `DM`으로 오분류되지 않도록 제목·접두·첨부·브로드캐스트 패턴을 학습합니다.
   - **P3 `BOT` (하단 `BOT N건` 요약 바)**: 사람 대화가 있을 때 메인 격자를 차지하지 않고 하단 요약 바로 분리됩니다(`Dooray!` 봇 · 그룹방 웹훅 봇 포함).
3. **같은 대화방 묶기 & 카드 문맥 보류**: 동일 대화방에서 연속으로 온 메시지는 카드 1장으로 병합(`N건` 배지, 최신순 배치·대화순 출력, 최신 포함 전 항목 `HH:mm` 시각 표기)되며, 당장 처리하기 어려운 카드는 **`⏰ 보류`**(`15분~3시간` 또는 `오늘 오후 2시 / 퇴근 전 / 내일 오전 9시`)로 숨겼다가 설정 시각 또는 새 메시지 도착 시 자동 복귀합니다.
4. **읽음 자동 동기화 · 글타래 답글 감시 & 유령 알림 방지**: `~/Library/Logs/Dooray Messenger/log.log`를 읽기 전용으로 추적해 메신저에서 방을 열거나 모두 읽으면 보드·보류 카드에서도 자동 제거하며, `DoorayThreadReplyWatcher`로 알림을 꺼 둔 대화방의 글타래 답글과 다시보기 기록까지 실시간 감시·복원합니다. 부모 대화방의 숨김·일시 알림 끄기·VIP 지정은 하위 글타래(`<방> | <주제>`)에 자동 상속되며, macOS 알림 길이 제한으로 잘린 글타래 제목도 원문 로그와 매칭해 글타래 딥링크 이동(미수집 시 부모 대화방 폴백)을 지원합니다.
5. **다중 모니터·세로 모니터 대응 & 잠자기/화면 잠금 동기화**: 첫 실행 시 보조 모니터를 자동 선택해 `displayId`와 함께 기억하며, 세로 모니터(`height > width`)·좁은 창에서는 헤더 자동 축약 및 세로형 분할·2열 스크롤 격자로 전환됩니다. 모니터 하나를 다 쓰기 부담스러우면 **창 모드**로 바꿔 크기를 조절하고 다른 모니터로 끌어다 둘 수 있습니다. 화면 잠금 해제 및 시스템 기상 시 집중 모드·보류 타이머와 함께 복원되며, 표시 방식 전환(`전용 보드 ↔ 배너`) 시에도 보드 카드는 유지됩니다.
6. **집중 모드 · 글로벌 단축키 · 프라이버시 & 손쉬운 사용 · 로그인 자동 시작 · 하이브리드 업데이트**: `macOS 집중 모드` 자동 연동, 권한 불필요 글로벌 단축키(`⌃⌥⌘B/P/C/Z/O`), `화면 공유·녹화에서 보드 숨기기`, 전 표면 **프라이버시 모드**, 카드 고정(`📌`), 되돌리기(최대 15건), 사용자 방해 금지 스케줄, OLED 어두운 대기 화면(미세 픽셀 시프트 · 보류 카운트다운 `약 N분 뒤`), Ambient P1 상단 바, 글자 크기(85%~130%)·배경 투명도, macOS 저전력 모드, 손쉬운 사용(`동작 줄이기`/`대비 증가`/`투명도 줄이기` · `VoiceOver`), macOS 26+ Liquid Glass·SF Symbols 모션, `SMAppService.mainApp` **로그인 시 자동 시작**, GitHub Releases **하이브리드 업데이트**(기본: 새 버전 알림 후 릴리즈 페이지 열기 / 선택: `SHA256SUMS.txt` + 서명 검증 후 인앱 교체·재시작)를 지원합니다.

---

## 화면 구성 및 분할 레이아웃

표시 중인 대화방 수에 따라 보드 분할이 자동으로 바뀝니다.

| 표시 중인 대화방 수 | 레이아웃 | 비고 |
|---|---|---|
| **0개 (대기)** | 대기 화면 | 현재 시각 · 날짜 · 감시/권한/일시정지 상태 표시 |
| **1개** | 전체 1칸 대형 카드 | `30pt` 제목 / `22pt` 본문 (최대 3개 메시지 표시) |
| **2개** | 좌/우 2분할 | 우선순위 · 최신순 좌측 배치 |
| **3개** | 좌측 대형 1칸 + 우측 상/하 2분할 | 최우선 카드 좌측 강조 |
| **4개** | 2×2 격자 | 좌상단부터 우선순위 · 최신순 |
| **5개** | 상단 2칸 + 하단 3칸 | 빈 칸 없이 5분할 |
| **6개** | 3×2 격자 | 균등 6분할 |
| **7개 이상** | 3열 스크롤 격자 (울트라와이드 `≥ 2200pt`에서는 4열) | 최대 30개 대화방 보관, 상단 자동 스크롤 |

---

## 요구 사항

- macOS 14.0 이상 (Apple Silicon & Intel Universal 바이너리 지원)
- `/Applications/Dooray Messenger.app`
- *(소스 직접 빌드 시만 필요)* Swift 6 툴체인 (`swift` / SwiftPM, Xcode Command Line Tools)

---

## 빠른 시작

### 방법 1: `.dmg` 다운로드 설치 (일반 사용자 권장 — Xcode 불필요)

1. [GitHub Releases](https://github.com/DdangJin/dooray-board/releases)에서 최신 `DoorayBoard-*-universal.dmg`를 내려받아 엽니다.
2. **`DoorayBoard.app`을 `Applications`(응용 프로그램) 폴더로 드래그**합니다.
3. Apple 공증 없는 무료 배포판이므로 **최초 1회 보안 경고**를 해제합니다:
   - **클릭으로 해제**: 실행 시 경고 창에서 **완료** 클릭 → **시스템 설정 → 개인정보 보호 및 보안** 하단의 **`그래도 열기`** 클릭
   - **또는 터미널 1줄**: `xattr -d com.apple.quarantine /Applications/DoorayBoard.app`
4. 실행 후 메뉴 막대(🔔)에서 **`로그인 시 자동 시작`**을 켜면 Mac 로그인 시 자동으로 실행됩니다.

### 방법 2: 소스에서 직접 빌드 (개발자 권장 — 업데이트해도 권한 유지)

```bash
git clone https://github.com/DdangJin/dooray-board.git
cd dooray-board

# 1. (권장 · 1회만 실행) 로컬 서명 인증서 등록 — 재빌드해도 권한 유지
./setup-signing-cert.sh

# 2. 빌드 및 /Applications/DoorayBoard.app 설치
./build.sh

# 3. LaunchAgent 등록 및 시작
./install-launchagent.sh
```

설치 직후 **2가지만 설정**하면 바로 사용할 수 있습니다 (자세한 설명은 [사용 가이드](docs/USAGE.md) 참고):
1. **전체 디스크 접근 권한 허용**: 보드 상단 **`⚠️ 권한 필요`** 배지(또는 중앙 버튼)를 눌러 `DoorayBoard`를 허용합니다.
2. **멘션 키워드 등록**: 보드 상단 **`⚙ 설정 → 세부 설정… → 알림 · 필터 → 멘션 키워드`**에서 본인 멘션 이름(예: `@홍길동, @닉네임`)을 입력합니다.

---

## 문서 & 프로젝트 구조

- **상세 가이드**: [사용 가이드 (docs/USAGE.md)](docs/USAGE.md) — 권한 설정 팁, 기본 모니터 배너 끄기, CLI 옵션, 문제 해결, 제거 방법
- **기술 문서**: [아키텍처 & 보안 (docs/ARCHITECTURE.md)](docs/ARCHITECTURE.md) — SwiftPM 5-타깃 구조, 데이터 흐름, 분류 규칙, 포커스 비탈취·쿠키 보안 원칙
- **도메인 용어 & 의사결정**: [도메인 용어집 (GLOSSARY.md)](GLOSSARY.md) · [아키텍처 결정 기록 (docs/adr/)](docs/adr)

| 파일 / 경로 | 역할 |
|---|---|
| [`Package.swift`](Package.swift) | 외부 의존성 0개(`dependencies: []`) SwiftPM 매니페스트 (전 타깃 Swift 6 엄격 동시성 적용) |
| [`Sources/`](Sources) | 포트/어댑터 5개 타깃 (`DoorayBoardCore`, `DoorayBoardAdapters`, `DoorayBoardUI`, `DoorayBoard`, `DoorayBoardScreenshots`) |
| [`Tests/`](Tests) | 3개 SwiftPM Full TDD 스위트 (`DoorayBoardCoreTests` 98 · `DoorayBoardAdaptersTests` 79 · `DoorayBoardUITests` 111 — 총 288개 테스트, Swift Testing + 오프스크린 AppKit E2E/XCTest) |
| [`.github/workflows/ci.yml`](.github/workflows/ci.yml) | macOS SwiftPM 빌드·테스트·정적 불변 검증 GitHub Actions CI 워크플로 |
| [`.github/workflows/release.yml`](.github/workflows/release.yml) | 태그(`v*`) 푸시 시 Universal `.dmg` 자동 패키징 및 GitHub Release 업로드 워크플로 |
| [`test.sh`](test.sh) | 셸 문법 검사, `-warnings-as-errors` SwiftPM 빌드, Full TDD 스위트 실행 & 15개 정적·아키텍처 불변 검증 |
| [`build.sh`](build.sh) | `swift build -c release -Xswiftc -warnings-as-errors` 컴파일, 번들 생성, 코드 서명, LaunchServices 갱신 |
| [`package-dmg.sh`](package-dmg.sh) | Universal(`arm64`+`x86_64`) 앱 번들 + 오리지널 앱 아이콘 + 설치 안내가 포함된 `.dmg` 및 `SHA256SUMS.txt` 생성 |
| [`setup-signing-cert.sh`](setup-signing-cert.sh) | 로컬 서명 인증서(`DoorayBoard Local Signer`) 1회 생성 |
| [`install-launchagent.sh`](install-launchagent.sh) | `LaunchAgents` 등록 및 시작/재시작 |
| [`uninstall.sh`](uninstall.sh) | LaunchAgent 및 앱 번들 제거 |
| [`AGENTS.md`](AGENTS.md) | 개발·검증용 아키텍처 불변 규칙 및 CLI 테스트 명령 |

## License

[MIT License](LICENSE) © 2026 DdangJin
