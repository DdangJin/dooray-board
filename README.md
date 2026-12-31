<div align="center">

# DoorayBoard

**보조 모니터 상시 보드와 단일 모니터 배너를 모두 지원하는 포커스 비탈취 macOS Dooray Messenger 알림 HUD**

[![macOS](https://img.shields.io/badge/macOS-14.0%2B-black?logo=apple)](https://www.apple.com/macos/)
[![Swift](https://img.shields.io/badge/Swift_6-Zero_Dependencies-orange?logo=swift)](https://www.swift.org/)
[![Release](https://img.shields.io/badge/Release-v2.1.4-blue)](https://github.com/DdangJin/dooray-board/releases)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)

[빠른 시작](#빠른-시작) · [모드 비교](#전용-보드-vs-배너-모드) · [첨부 미리보기](#두레이-첨부attachment-미리보기) · [상세 사용 가이드](docs/USAGE.md) · [아키텍처 & 보안](docs/ARCHITECTURE.md)

</div>

---

![DoorayBoard 전용 보드 모드 (보조 모니터)](docs/images/board-multi.png)
<p align="center"><sub><b>전용 보드 모드</b> — 보조 모니터 상시 관제 · @멘션 / 1:1 DM / 글타래 / 그룹 / BOT 자동 분류</sub></p>

<br />

![작업 화면 오른쪽 위에 AI 요약과 최신 메시지를 함께 표시한 묶음 배너](docs/images/banner-mode.png)
<p align="center"><sub><b>배너 모드</b> — 작업 앱의 키보드 포커스를 유지합니다. <a href="docs/USAGE.md#배너-모드-활용-사례-및-표시-방식-선택">펼친 원문과 AI 요약 보기</a></sub></p>

---

## 핵심 특징

- **절대 포커스를 빼앗지 않는 HUD (`nonactivatingPanel`)**: 코딩·문서 작업·회의 중 알림이 도착하거나 카드를 클릭·스와이프해도 주 모니터 키보드 포커스가 끊기지 않습니다.
- **Calm UX & 자동 우선순위 분류**: `@멘션`(주황)·`1:1 DM`(파란색)을 최상단에 강조하고, 일반 대화방은 시간 경과(`15분`/`60분`)에 따라 대비를 낮춰 시각 피로를 줄이며, 봇/웹훅 알림은 하단 `BOT N건` 요약 바로 분리합니다.
- **서버 메시지 기준 알림**: 대화방 메시지를 서버에서 바로 받아 메신저와 같은 알림 규칙으로 표시합니다. 카드가 어느 방의 메시지인지 처음부터 알기 때문에 바로 열리고, 읽으면 사라집니다. macOS 알림을 읽지 않으므로 전체 디스크 접근 권한이 없어도 됩니다.
- **메시지 종류**: 서버 정보로 1:1·그룹·BOT을 구분합니다. 방 이름을 바꾸거나 여러 방에 같은 글을 올려도 분류가 달라지지 않습니다.
- **글타래 답글**: 메신저의 글타래 목록을 열지 않고 WebSocket으로 새 답글을 감지합니다. 본인이 읽은 순번까지 보드와 보류 목록에서 정리합니다.
- **수정·삭제 표시**: 내용이 보이는 메시지는 수정 전후의 본문이나 삭제된 원문을 보여 줍니다. 메신저에서 가린 내용은 수정 뒤에도 가립니다.
- **답글 표시**: 보드·배너·VoiceOver·복사·요약에 같은 표시 본문을 사용합니다. [본문 해석과 중복 판정 진단](docs/USAGE.md#6-로그-확인--문제-해결)에는 메시지 내용을 남기지 않습니다.
- **원본 첨부 블록**: 메신저의 로그인 정보로 서버 기록을 읽어 `Dooray! News`와 웹훅의 첨부 링크·색상 바·본문 멘션을 복원합니다.
- **전 표면 프라이버시 모드 & 화면 공유 보호**: 보드·배너·봇 티커·빠른 제어·헤더 Undo/보류 메뉴·메뉴 막대 툴팁·VoiceOver 전체에서 메시지 내용과 글타래 주제를 가립니다. 내용이 가려진 동안에는 보드와 배너에서 알림 내용을 복사할 수 없습니다. 화면 공유 보호를 켜면 내 화면에서도 내용을 가립니다. 창 자체는 녹화에 포함될 수 있습니다.
- **가벼운 제로 디펜던시 SwiftPM 앱**: 외부 패키지(`.package(`)나 Electron 없이 순수 `Foundation` + `AppKit` + `Carbon` + `SQLite3` 5개 모듈로 구성됩니다.

---

## 전용 보드 vs 배너 모드

| 활용 상황 | 추천 방식 | 핵심 동작 |
|---|---|---|
| 보조 모니터가 있는 데스크 환경 | **전용 보드 모드** | 별도 모니터에 모든 미확인 대화방·`BOT N건` 티커·실시간 시계 상시 표시 |
| 노트북 단독 사용 · 외출/회의 중 | **배너 모드** | 좌상단·중앙 상단·우상단·우하단 중 한 곳에 띄우고 설정 시간 후 자동 닫힘 |
| 코딩·집중 작업 (중요 알림만) | **배너 모드 + `DM·멘션 집중`** | `@멘션`·`1:1 DM`과 VIP 대화방 알림만 수신 후 스와이프/자동 닫힘으로 복귀 |

- 표시 방식을 **`전용 보드 ↔ 배너`**로 전환해도 대기 중인 카드 큐, 보류 목록(`snoozedCards`), 읽음 동기화는 그대로 유지됩니다.
- **모니터 구성별 설정**: 모니터를 연결하거나 분리하면 그 구성에서 마지막으로 쓴 표시 방식과 배치를 복원합니다.
  새 구성은 화면 1개에서 배너, 화면 2개 이상에서 두 번째 화면의 전용 보드로 시작합니다.
  [구성별 설정 방법](docs/USAGE.md#배너-모드-활용-사례-및-표시-방식-선택) · [macOS 중복 배너 끄기](docs/USAGE.md#3-macos-기본-배너가-중복으로-뜰-때)
- **전체 화면 보드**: 대기 화면에서도 선택한 모니터 전체가 클릭을 받습니다.
  보드를 숨기거나 다른 모니터로 옮기면 원래 자리에서 아래 앱을 바로 클릭하거나 우클릭할 수 있습니다.
- **보드 창 모드**: 모니터 하나를 다 쓰기 부담스러우면 `보드 배치 → 창 모드`로 바꿔 크기를 조절하고 다른 모니터로 끌어다 둘 수 있습니다(`항상 위` 선택). 글자 크기는 `70%~160%`에서 5% 단위로 고릅니다.
- **묶음 배너**: 1건은 클릭하면 확인된 대화방이 열리고, 2건부터는 읽음 상태와 작업 앱의 포커스를 유지하며 원문을 펼칩니다. 펼친 동안 자동 닫기가 멈춥니다.
- **계정 전환**: 다시 로그인한 계정이 알림을 받은 계정과 같은지 확인되지 않으면 대화방 대신 메신저만 엽니다. 이미 계정을 확인한 조직에서는 로그인 세션 변경을 감지하면 새 계정을 확인할 때까지 읽음을 반영하지 않습니다.
- **배너 조작**: 펼친 배너의 제목 줄을 클릭하면 접히고, 본문이나 여백을 클릭하면 대화방이 열립니다. 버튼·링크·스크롤바는 별도로 동작합니다. `⌥+클릭`하면 바로 열립니다.
- **쓸어 넘기기**: 트랙패드나 마우스 드래그로 배너 어디서나 됩니다. 좌우로 쓸면 하나만 닫고, 위로 쓸면 모두 가립니다. 가린 배너는 새 알림이 오면 그사이 읽은 메시지를 빼고 돌아옵니다.

---

## 두레이 첨부(Attachment) 미리보기

![DoorayBoard 첨부(Attachment) 미리보기 비교](docs/images/board-attachments.png)

- **스티커·사진**: 보드와 배너에 원본을 비율에 맞춰 표시합니다. GIF는 자동 재생하며, ‘동작 줄이기’를 켜면 정지합니다. 프라이버시 모드에서는 이미지를 숨기고, 불러오지 못하면 원래 알림 문구를 유지합니다.
- **원본 업무·장애 블록 복원**: macOS 기본 알림에 `"Comment @김개발"` 한 줄만 남는 `Dooray! News`·웹훅 알림에 프로젝트 업무 제목, 색상 바, `+N개 첨부`, `pretext`/`fallback` 본문을 자동 복원합니다.
- **첨부 내 멘션 자동 승격**: 본문이나 첨부 안에 등록한 멘션 키워드가 포함되면 **P1 `@멘션`** 카드로 승격해 보드와 배너에서 주황색으로 강조합니다.
- **원클릭 브라우저 열기 (`↗`)**: 유효한 `http`/`https` 첨부 링크를 클릭하면 기본 브라우저에서 해당 업무·알림 페이지가 바로 열립니다.

<table>
  <tr>
    <td width="50%" align="center">
      <img src="docs/images/board-hero.png" alt="DoorayBoard 1개 대화방 대형 카드" />
      <br /><sub><b>1개 대화방 · 대형 카드 모드</b> (AI 요약 · 원클릭 이동)</sub>
    </td>
    <td width="50%" align="center">
      <img src="docs/images/board-standby.png" alt="DoorayBoard 대기 화면" />
      <br /><sub><b>대기 화면</b> (시계 · 감시 상태 · 일일 확인 요약 · 모니터 전환)</sub>
    </td>
  </tr>
</table>

---

## 빠른 시작

### 방법 1. `.dmg` 다운로드 설치 (일반 사용자 권장 — Xcode 불필요)

1. [GitHub Releases](https://github.com/DdangJin/dooray-board/releases)에서 최신 `DoorayBoard-*-universal.dmg`를 내려받아 엽니다.
2. **`DoorayBoard.app`을 `Applications`(응용 프로그램) 폴더로 드래그**합니다.
3. Apple 미공증 무료 배포판이므로 최초 1회 보안 경고를 해제합니다:
   - **시스템 설정**: 차단 창에서 **완료** → **시스템 설정 → 개인정보 보호 및 보안 → `그래도 열기`**
4. 상단 메뉴 막대(🔔) → **`세부 설정…` (`⌘,`) → 동작 · 시스템**에서 **`로그인 시 자동 시작`**을 켜고 업데이트를 확인할 수 있습니다.
   앱에서 바로 업데이트하려면 `/Applications` 또는 `~/Applications`의 설치 폴더에 쓸 수 있어야 합니다.

> [!TIP]
> **터미널 1줄로 Gatekeeper 격리 속성 해제:**
> ```bash
> xattr -d com.apple.quarantine /Applications/DoorayBoard.app
> ```

### 방법 2. 소스에서 직접 빌드 (개발자 권장 — 업데이트해도 권한 유지)

- **빌드 요구 사항**: Swift 6.0 이상을 제공하는 Xcode 또는 Xcode Command Line Tools (`swift --version`으로 확인)

```bash
git clone https://github.com/DdangJin/dooray-board.git
cd dooray-board

./setup-signing-cert.sh   # 최초 1회: 로컬 서명 인증서 등록 (다시 빌드해도 같은 앱으로 인식)
./build.sh                # Release 빌드 및 /Applications/DoorayBoard.app 설치
./install-launchagent.sh  # LaunchAgent 등록 및 백그라운드 실행
```

**종료**를 누르면 다음 로그인이나 직접 실행 전까지 꺼진 상태를 유지합니다.
v2.1.4부터 [기존 기본 LaunchAgent 설정](docs/USAGE.md#기존-버전에서-업데이트)은 앱 업데이트 후 자동으로 전환됩니다.

LaunchAgent를 쓰면 앱의 로그인 항목은 따로 켜지 않습니다. 등록 뒤 [LaunchAgent 실행 확인](docs/USAGE.md#launchagent-실행-확인) 절차로 설치본을 확인하세요.

`1.x`에서 `2.0`으로 올린다면 [업데이트 후 확인할 설정](docs/USAGE.md#기존-버전에서-업데이트)을 먼저 확인하세요.

> [!IMPORTANT]
> **설치 직후 확인할 2가지**
> 1. **두레이 메신저 로그인**: 보드 상단에 **`로그인 필요`** 배지가 보이면 메신저에 로그인합니다. 메신저의 로그인 정보로 서버에 연결합니다.
> 2. **본인 멘션 키워드 등록**: **`⚙ 설정 → 세부 설정… → 알림 · 필터 → 멘션 키워드`**에 호출 이름(예: `@김개발, @닉네임`)을 쉼표로 입력합니다.

[작업별 메모리 로그](docs/USAGE.md#작업별-메모리-로그)에서 글타래·메시지 요청, 응답 파싱, AI 요약과 화면 갱신을 비교할 수 있습니다.
계측 작업 사이의 메모리 변화는 다음 작업에 포함하지 않고 따로 기록합니다.
전용 보드를 열거나 닫을 때와 전체 화면·창 모드를 전환할 때 10초간 메모리를 측정하고 30초 뒤 다시 확인합니다.
보드를 닫은 뒤에는 패널과 카드 뷰가 남아 있는지도 기록합니다.

<details>
<summary><b>⌨️ 글로벌 단축키 · 우선순위 규칙 · 보드 자동 분할 레이아웃</b></summary>

#### 글로벌 단축키 (Accessibility 권한 불필요 · Carbon API)
| 단축키 | 동작 |
|---|---|
| `⌃⌥⌘B` | 전용 보드 일시 숨기기 / 다시 보이기 (배너 모드에서는 전용 보드로 전환) |
| `⌃⌥⌘P` | 알림 감시 일시정지 / 재개 |
| `⌃⌥⌘C` | 배너 모드: 가린 배너까지 모두 지우기 · 전용 보드: 고정하지 않은 카드만 지우기 |
| `⌃⌥⌘Z` | 방금 닫은 카드 되돌리기 (이력이 없으면 사라진 최근 알림 다시 보기) |
| `⌃⌥⌘O` | 최우선 P1(`@멘션`·`1:1 DM`) 또는 상단 미확인 대화방 바로 열기 |

`⌃⌥⌘C`는 보류한 알림과 일시정지 중 대기 목록을 지우지 않습니다.

#### 우선순위 등급 & 카드 분할 규칙
- **우선순위**: 고정 카드 → **P1 `@멘션`**(주황 테두리) → **P1 `1:1 DM`**(파란 테두리) → **P2 `그룹/글타래`** → **P3 `BOT`**. 같은 우선순위에서는 VIP 대화방이 먼저 표시됩니다.
- **자동 분할**: `0개` 대기 화면 · `1개` 대형 1칸 · `2개` 좌/우 2분할 · `3개` 좌 대형 + 우 2분할 · `4개` 2×2 · `5개` 상2/하3 · `6개` 3×2 · `7개 이상` 스크롤 격자. 여백과 스크롤바를 뺀 너비가 `700pt` 미만이면 1열, `1080pt` 미만이면 2열, `2200pt` 미만이면 3열, 그 이상이면 4~6열

</details>

<details>
<summary><b>🛡️ 프라이버시 · 전력 효율 · 손쉬운 사용 · Apple Intelligence 요약</b></summary>

- **일시정지·보류·제외·VIP**: 카드별 문맥 보류(`15분~3시간` / `퇴근 전` / `내일 오전 9시`), 방해 금지 스케줄(사용자 지정 시간·주말 경계 지원), `macOS 집중 모드` 자동 연동, 일시정지 캐치업 배너, 제외 키워드(`mutedKeywords`), 부모방 규칙을 글타래에 상속하는 **VIP/숨긴 대화방/일시 알림 끄기**를 제공합니다.
  설정은 계정과 대화방 ID로 구분합니다. 방 이름이 바뀌어도 유지되며, 같은 이름의 다른 방에는 적용되지 않습니다.
  이름이나 방 번호만으로 등록한 규칙과 조직 전체에 적용하던 규칙은 [현재 계정에서 다시 선택하세요](docs/USAGE.md#기존-버전에서-업데이트).
- **절전 & 손쉬운 사용**: 화면 잠금 시 자동 숨김, 디스플레이 잠자기 중 서버 연결 중지, 저전력 모드 완화 폴링, OLED 어두운 대기 화면(미세 픽셀 시프트), macOS `동작 줄이기`·`대비 증가`·`투명도 줄이기`·`색상 없이 구분`·`VoiceOver`를 실시간 반영합니다.
- **macOS 26+ 기기 내 AI 요약**: 보드와 묶음 배너의 요약에 원문 속 주소도 사용합니다. 메시지를 외부로 보내지 않습니다.
- **진단 정보**: `--status`에 화면 이름과 WAPI 호스트가 표시되고, 로컬 파일과 macOS 통합 로그에는 대화방·글타래 ID가 기록됩니다. [공유 전 확인할 항목](docs/USAGE.md#6-로그-확인--문제-해결)

</details>

<details>
<summary><b>📂 프로젝트 구조 및 문서 맵</b></summary>

- **상세 사용 가이드**: [docs/USAGE.md](docs/USAGE.md) — 초기 설정, 기본 모니터 배너 끄기, 헤더/카드/배너 조작, 명령줄 옵션(현재 계정의 대화방 읽음과 전체 읽음), 문제 해결
- **아키텍처 & 보안**: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — SwiftPM 5-타깃, 데이터 흐름, 포커스 비탈취·`:memory:` 쿠키 보안 원칙
- **개발 노트 & 도메인 용어**: [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md) · [GLOSSARY.md](GLOSSARY.md) · [docs/adr/](docs/adr) · [docs/PARITY_MATRIX.md](docs/PARITY_MATRIX.md)

| 파일 / 경로 | 역할 |
|---|---|
| [`Package.swift`](Package.swift) | 외부 의존성 0개(`dependencies: []`) SwiftPM 매니페스트 (Swift 6 엄격 동시성) |
| [`Sources/`](Sources) | 5개 타깃 (`DoorayBoardCore`, `DoorayBoardAdapters`, `DoorayBoardUI`, `DoorayBoard`, `DoorayBoardScreenshots`) |
| [`Tests/`](Tests) | Core·Adapters·UI 시험과 E2E 계약 시험 |
| [`test.sh`](test.sh) | 셸 문법 검사, `-warnings-as-errors` 빌드, 전체 시험과 정적·아키텍처 검사 |
| [`bump-version.sh`](bump-version.sh) | 버전·README 릴리즈 배지·문서 일괄 갱신 및 동기화 검증 (`--check`, `--check-tag`) |
| [`build.sh`](build.sh) | Release 컴파일, 앱 번들 생성, 로컬 코드 서명, LaunchServices 갱신 |
| [`package-dmg.sh`](package-dmg.sh) | Universal(`arm64`+`x86_64`) `.dmg` 및 `SHA256SUMS.txt` 패키징 |
| [`setup-signing-cert.sh`](setup-signing-cert.sh) | `DoorayBoard Local Signer` 인증서 1회 생성 |
| [`install-launchagent.sh`](install-launchagent.sh) / [`uninstall.sh`](uninstall.sh) | 사용자 `LaunchAgents` 등록·재시작, 해당 `LaunchAgent`와 `/Applications/DoorayBoard.app` 제거 |
| [`.github/workflows/`](.github/workflows) | `main` CI는 변경 영향을 기준으로 검사합니다. 릴리스는 같은 커밋에서 전체 검사를 통과한 Universal DMG만 재사용합니다. |
| [`AGENTS.md`](AGENTS.md) | 아키텍처 불변 규칙 및 개발/배포 워크플로 |

**CI 결과 확인**: [Actions → CI](https://github.com/DdangJin/dooray-board/actions/workflows/ci.yml)에서 실행을 열고 **Summary**를 확인하세요.
문서 변경을 간소화해 검사한 경우 **Build, Test & Static Invariants**, 그 외에는 **Collect validation**에 검사별 실행·재사용 사유와 원래 통과한 작업 링크가 표시됩니다.

`main`에 README만 올리면 Linux의 문서 검사와 macOS의 버전 변경·복구 및 릴리스 태그 검사가 동시에 시작됩니다.
**Check version**에서 버전 검사 결과를 확인할 수 있습니다. 나머지 검사 결과를 재사용할 수 있으면 Linux에서 두 작업의 결과를 집계하고 DMG는 만들지 않습니다.

직전 `main` CI가 이미 끝났다면 **Cancel superseded main push**는 `skipped`로 표시됩니다. 취소할 작업이 없다는 뜻이며, [필수 검사](docs/DEVELOPMENT.md#ci-coverage)를 생략한 것은 아닙니다.

```bash
# 이전 검사 결과를 재사용하지 않고 전체 검사
GH_HOST=github.com gh workflow run ci.yml -R DdangJin/dooray-board --ref main -f full_validation=true

# 태그를 만들거나 게시하지 않고 Universal DMG와 체크섬 검증
GH_HOST=github.com gh workflow run release.yml -R DdangJin/dooray-board --ref main -f dry_run=true
```

</details>

## License

[MIT License](LICENSE) © 2026 DdangJin
