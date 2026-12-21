# DoorayBoard 사용 가이드

설치, macOS 권한 설정, 멘션 키워드 등록, **전용 보드·배너 모드** 조작, CLI 제어 및 문제 해결 안내입니다.

[1. 설치 및 자동 실행](#1-설치-및-자동-실행-등록) · [2. 초기 필수 설정](#2-초기-필수-설정-2가지) · [3. 중복 배너 끄기](#3-추천-설정-기본-시스템-알림-배너-끄고-doorayboard전용-보드배너만-쓰기) · [4. 화면 조작 및 배너 활용](#4-화면-조작-및-기능-상세) · [5. CLI 레퍼런스](#5-cli-옵션-레퍼런스) · [6. 문제 해결 & 제거](#6-로그-확인--문제-해결)

> 프로젝트 개요는 [README.md](../README.md), 내부 동작 구조와 보안 모델은 [아키텍처 & 보안 문서](ARCHITECTURE.md)를 참고하세요.

---

## 1. 설치 및 자동 실행 등록

### 방법 A: `.dmg` 파일로 설치 (비개발자 권장 — Xcode 불필요)
- **요구 사항**: **macOS 14.0** 이상 (Apple Silicon & Intel 공용 Universal 바이너리), **Dooray Messenger** (`/Applications/Dooray Messenger.app`)

1. [GitHub Releases](https://github.com/DdangJin/dooray-board/releases)에서 최신 `DoorayBoard-*-universal.dmg`를 다운로드해 엽니다.
2. **`DoorayBoard.app`을 `Applications`(응용 프로그램) 폴더로 드래그**합니다. *(DMG 안에서 직접 열면 `로그인 시 자동 시작`이 등록되지 않습니다.)*
3. 무료 배포판(Apple 미공증)이므로 최초 1회 macOS 보안 경고를 해제합니다:
   - **클릭 방식**: 차단 팝업 **완료** → **시스템 설정 → 개인정보 보호 및 보안** 하단 **`그래도 열기`**
   - **터미널 방식**: `xattr -d com.apple.quarantine /Applications/DoorayBoard.app`
4. 실행 후 메뉴 막대(🔔) → **우클릭 → `세부 설정…` (`⌘,`) → `동작 · 시스템`** 탭에서 **`로그인 시 자동 시작`**을 켜 Mac 재부팅 후에도 자동 실행되게 합니다.

> [!TIP]
> ad-hoc 서명 DMG를 새 버전으로 덮어쓰면 서명 해시가 바뀌어 **전체 디스크 접근 권한** 재등록이 필요할 수 있습니다. 업데이트 후 `⚠️ 권한 필요`가 보이면 목록에서 기존 `DoorayBoard`를 **`-`로 제거 후 `+`로 다시 추가**하세요.

### 방법 B: 소스에서 직접 빌드 및 LaunchAgent 등록 (개발자 권장)

- **요구 사항**: macOS 14.0+, Xcode Command Line Tools(`swift`), Dooray Messenger

```bash
git clone https://github.com/DdangJin/dooray-board.git
cd dooray-board

# 1) 로컬 서명 인증서 생성 (최초 1회) — 다시 빌드해도 전체 디스크 접근 권한 유지
./setup-signing-cert.sh

# 2) 컴파일, 번들 생성 및 코드 서명 (/Applications/DoorayBoard.app)
./build.sh

# 3) LaunchAgent 등록 및 백그라운드 시작
./install-launchagent.sh
```

> [!WARNING]
> `setup-signing-cert.sh`, `install-launchagent.sh`, `uninstall.sh`는 현재 로그인 사용자의 키체인과 `LaunchAgents`를 사용하므로 **`sudo`로 실행하지 마세요.**

> [!NOTE]
> `LaunchAgent`와 앱 설정의 **`로그인 시 자동 시작`(`SMAppService.mainApp`)**을 동시에 켜 두면 중복 관리되므로 둘 중 하나만 사용하세요.

앱 내 업데이트 후 재시작 안내나 **자동 재시작 실패**가 표시되면 새 버전은 이미 설치된 상태입니다.
자동으로 다시 열리지 않으면 기존 앱을 종료한 뒤 설치한 위치에서 DoorayBoard를 다시 여세요.

---

## 2. 초기 필수 설정 2가지

### ① 전체 디스크 접근 권한 (Full Disk Access) 허용
DoorayBoard는 macOS 알림 센터 SQLite DB(`~/Library/Group Containers/group.com.apple.usernoted/db2/db`)를 **읽기 전용**으로 감시합니다.

1. 권한이 없으면 메뉴 막대 아이콘과 보드 상단에 **`⚠️ 권한 필요`** 배지가 표시되며, 대기 화면 중앙에 **`전체 디스크 접근 권한 설정 열기`** 버튼이 나타납니다.
2. 클릭해 **시스템 설정 → 개인정보 보호 및 보안 → 전체 디스크 접근 권한**을 열고 **`DoorayBoard`**(`/Applications/DoorayBoard.app`)를 허용합니다.
3. 허용 후 최대 3초 이내에 자동으로 **`● 대기 중`** 상태로 전환됩니다.

### ② 본인 멘션 키워드 등록
기본 멘션 키워드는 비어 있습니다. 본인을 부르는 키워드를 등록하면 해당 메시지가 **P1 `@멘션`** 카드로 승격되고 본문·첨부 안에서 주황색으로 강조됩니다.

1. 메뉴 막대(🔔) 또는 보드 **`⚙ 설정` 좌클릭 → `세부 설정…`**(`⌘,`)을 엽니다. *(우클릭 메뉴에서도 열 수 있습니다.)*
2. **`알림 · 필터 → 멘션 키워드`**에 쉼표(`,`)로 구분해 입력 후 **저장**합니다. (예: `@김개발, @닉네임, 긴급`)
3. 저장 즉시 보드와 배너의 기존 카드들도 새 키워드 기준으로 재분류·강조됩니다.

---

## 3. 추천 설정: 기본 시스템 알림 배너 끄고 DoorayBoard(전용 보드·배너)만 쓰기

작업 화면에 macOS 기본 두레이 배너가 중복으로 뜨지 않게 하려면 **시스템 설정 → 알림 → Dooray Messenger**를 아래처럼 설정하세요.

| 설정 항목 | 권장 값 | 이유 |
|---|---|---|
| **알림 허용** | 켜기 | 꺼버리면 알림 기록 자체가 남지 않음 |
| **알림 스타일** | **없음** | macOS 기본 우상단 배너가 뜨지 않음 |
| **알림 센터에 표시** | **켜기** | `usernoted` DB에 기록되어 DoorayBoard가 감지함 |

---

## 4. 화면 조작 및 기능 상세

### 배너 모드 활용 사례 및 표시 방식 선택

- **1건**은 클릭하면 대화방이 열립니다. **2건 이상**은 클릭하면 배너가 받은 원문을 시간순으로 펼칩니다. 읽음 상태와 작업 앱의 포커스는 그대로입니다.
- 펼친 동안 자동 닫기가 멈춥니다. 제목 줄·`접기` 또는 배너 밖을 클릭하면 접힙니다.
- 펼친 배너는 제목 줄 아래 어디든 클릭하면 대화방으로 이동합니다. AI 요약, 사진, 아이콘 아래 여백도 포함합니다.
- 버튼·링크·스크롤바는 각 기능대로 동작합니다. 스크롤바 옆을 누른 뒤 스크롤바 위에서 놓아도 대화방이 열리지 않습니다.
- `⌥+클릭`하면 묶음을 펼치지 않습니다. 메신저가 실행 중이면 대화방 바로 열기 설정과 반대로 동작합니다. 이미 열린 대화방이면 메신저만 앞으로 가져옵니다.
- 메신저가 꺼져 있으면 `⌥`와 관계없이 대화방으로 바로 이동합니다. 대화방 주소를 만들 수 없으면 메신저만 엽니다.
- 비공개 모드에서는 묶음을 펼칠 수 없습니다. VoiceOver에서는 배너 동작 메뉴에서 펼치기와 접기를 선택할 수 있습니다.

**AI 요약**을 켜면 기기에서 같은 배너의 최근 메시지 최대 6건을 요약합니다. 사진·스티커 자체와 단순 수신 확인은 제외하고, 사진에 붙인 설명은 요약에 포함할 수 있습니다.
접힌 배너에는 `AI 요약`을 최대 두 줄로, 최신 원문이나 사진은 그 아래에 따로 표시합니다. 요약 전에는 이전 원문을 보여 줍니다.
펼치면 요약 전문 아래에 원문이 메시지별로 구분되고, 왼쪽에 수신 시각이 표시됩니다.
요약에 `답장 필요`·`확인 요청`·`승인 요청`·`장애 대응`·`일정 변경`·`완료` 중 하나가 표시될 수 있습니다. 자동 분류이므로 원문을 함께 확인하세요.

![펼친 묶음 배너에서 일정 변경 태그와 AI 요약 아래에 수신 시각별로 구분된 원문 6건](images/banner-expanded.png)

배너 본문을 트랙패드로 좌우로 쓸거나 마우스로 64pt 이상 끌고 놓으면 해당 배너만 닫힙니다.
짧게 끌거나 원위치로 돌아와 놓으면 대화방을 열지 않고 취소합니다.

**새 알림까지 모두 가리기**: 제목 줄에서 위로 쓸거나 끌어 `놓으면 모두 가리기`가 보일 때 놓으세요. 배너·메뉴 막대 우클릭과 VoiceOver 동작 메뉴에서도 선택할 수 있습니다.
새 알림이 표시되면 그사이 읽은 메시지를 제외하고 남은 배너도 함께 돌아옵니다. 먼저 보려면 메뉴 막대에서 `가린 배너 다시 보기`를 선택하세요.
가리기는 읽음이나 닫기로 처리하지 않습니다. 복원한 배너는 접힌 상태로 표시 시간이 다시 시작됩니다.

> [!TIP]
> 가린 동안에도 알림은 계속 받습니다. 사진이나 요약이 늦게 도착해도 배너는 가려진 채로 유지됩니다.
> 특정 대화방의 새 알림까지 막으려면 `새 알림까지 모두 가리기` 대신 그 대화방의 알림을 끄세요.

**VoiceOver**: 다른 앱에서 작업 중이면 메뉴 막대 아이콘을 우클릭해 `VoiceOver로 배너 탐색`을 선택합니다.
이때만 DoorayBoard가 앞으로 옵니다. 원하는 배너의 닫기 버튼을 가리키고 `VO-Shift-F5`로 커서를 옮깁니다.
`배너 닫기`가 들리면 `VO-Space`로 닫습니다. 대화방을 열려면 배너 그룹의 동작 메뉴(`VO-Command-Space`)에서 `대화방 열기`를 선택합니다.
새 배너가 다른 앱의 VoiceOver 커서를 가져오지 않도록 합니다. VoiceOver가 배너 본문에 대신 보내는 클릭으로는 대화방이 열리지 않습니다. 직접 클릭과 `⌥+클릭`은 그대로 동작합니다.
탐색을 시작할 때 보이던 배너는 자동으로 닫히지 않습니다. 배너를 닫거나 탐색을 끝내거나 다른 앱으로 전환하면 대기 중인 새 배너가 표시됩니다.
탐색 중 알림이 읽음 처리되면 본문 대신 `알림이 사라졌습니다 · 탐색 끝내기`가 표시됩니다. `VO-Space`를 누르면 다른 대화방을 열거나 닫지 않고 탐색만 끝납니다.

| 활용 상황 | 추천 표시 방식 | 핵심 장점 |
|---|---|---|
| 보조 모니터가 있는 데스크 환경 | **전용 보드 모드** | 모든 미확인 대화방·`BOT N건` 티커·실시간 시계를 별도 모니터에 상시 표시 |
| 노트북 단독 사용 · 이동/회의 중 | **배너 모드** | 작업 화면 포커스 비탈취 + 다른 창 클릭·Space 전환에도 항상 위에 떠 필요한 알림만 확인 |
| 코딩·문서 집중 시간 (중요 알림만) | **배너 모드 + `DM·멘션 집중`** | `@멘션`·`1:1 DM`과 VIP 대화방 알림을 표시합니다. 일반 글타래 답글은 제외합니다. |

- **전용 보드 ↔ 배너 자유 전환**: `QuickControlPanel` 타일(`보드 표시 중 → 보드 숨김 → 배너 모드` 3단 순환), `표시 방식` 세그먼트, 우클릭 메뉴 또는 `세부 설정…`에서 모드를 전환할 때 떠 있던 배너·대기 카드·중요 알림 바로 이동·보류 목록(`snoozedCards`)·읽음 동기화가 그대로 이어집니다. (`세부 설정…`에서 다른 모드의 옵션도 미리 설정 가능)
- **위치·시간·크기 즉시 조절**: **우상단 / 좌상단 / 중앙 상단 / 우하단** 4가지 위치, **4초 / 6초 / 10초 / 직접 닫을 때까지 유지**, **70%~160%** 글자 크기를 바꾸면 떠 있는 배너에도 즉시 반영됩니다.
- **같은 대화방 배너 묶기**: 같은 대화방(글타래는 상위 대화방과 별개)의 새 메시지는 배너를 새로 쌓지 않고 기존 배너를 최신 메시지로 바꾸며 `N건` 배지를 붙입니다. 닫기·열기·보류·숨김·일시 알림 끄기·읽음 처리는 묶인 메시지 전체에 적용됩니다.
- **보드 배치 (전체 화면 vs 창 모드)**: `보드 배치`가 `창 모드`면 보드가 일반 창처럼 열려 헤더·빈 곳을 끌어 옮기고 가장자리로 크기를 바꿉니다(최소 `720×480`, 위치·크기 기억, 포커스 비탈취). 다른 모니터로 끌어다 놓으면 그 모니터가 대상 모니터가 되며, `창 모드에서 항상 위에 표시`로 다른 창 위에 띄울 수 있습니다.
  - 모니터의 표시 가능 영역이 `720×480`보다 작으면 보드가 그 영역에 맞춰 표시됩니다.
  - **보드 창 제어 (`전체 화면` / `창 모드` · `항상 위` · `보드 창 위치·크기 초기화`)**: 헤더 `🖥 <모니터명> ▾` 메뉴, 빠른 제어, `세부 설정… → 화면 · 보드` 어느 곳에서나 배치 전환·초기화가 가능하며 숨긴 보드는 자동 복귀합니다(VoiceOver: `창 크게`·`창 작게` 지원).
- **글타래 답글**: 보드는 글타래 목록을 열거나 읽음 처리를 요청하지 않습니다. WebSocket으로 새 답글을 감지하고 해당 대화만 조회합니다.
- **답글 본문**: 일반 답글의 `{"type":0,"text":"감사합니다."}`는 `감사합니다.`로 한 번만 풉니다. 직접 입력한 같은 형식과 구분할 수 없으므로 JSON 자체를 공유하려면 코드 블록으로 감싸세요.
- **표시 본문이 비어 있을 때**: 펼친 배너와 VoiceOver도 전송 원문을 대신 보여 주거나 읽지 않습니다. 첨부 제목과 설명은 유지합니다.
- **같은 답글을 두 경로로 받았을 때**: 먼저 받은 알림의 시각을 유지하고 서버에서 확인한 발신자와 파일명 또는 사진 설명을 표시합니다. 멘션 설정을 바꾸거나 보류를 해제해도 파일명과 그 안의 공백을 유지합니다.
- **읽은 답글**: 최근 기록에 남은 답글은 같은 알림이 다시 도착해도 자동으로 열리지 않습니다. 최근 기록에서 직접 다시 볼 수 있습니다.
- **팔로우 범위**: 보드가 직접 수집한 답글은 팔로우 중인 글타래만 알립니다. 팔로우하지 않아도 본인을 직접 멘션한 답글은 포함하며, 본인이 쓴 답글은 제외합니다.
- **글타래 확인 전**: `개발팀 | 운영`처럼 구분자가 있는 이름도 일반 대화방으로 표시합니다. 글타래로 확인되면 부모방 숨김·VIP 설정을 적용합니다.
- **글타래 VIP 별도 지정**: 부모방이 VIP여도 글타래를 따로 지정할 수 있습니다. 글타래 지정만 해제하면 부모방의 VIP 설정은 계속 적용됩니다.
- **연결이 끊겼을 때**: 재연결하면 추적 중인 글타래를 다시 확인합니다. 연결이 끊긴 사이 생겨 메신저 알림이나 방문 기록에도 남지 않은 글타래는 놓칠 수 있습니다.
- **여러 줄 글타래 주제는 한 줄로 표시**: 원문 여러 줄이 주제로 붙은 글타래도 카드·배너·빠른 제어·메뉴·VoiceOver에서는 한 줄로 보여 줍니다(숨김·VIP 설정은 원래 제목 그대로 유지).

### 보드 상단 헤더 & 빠른 제어 표면

| 컨트롤 | 위치 | 동작 및 세부 기능 |
|---|---|---|
| **상태 배지** (`● 대기 중` / `대화방 N개 · M건`) | 보드 좌측 | 현재 감시·대화방 건수 표시 (`⚠️ 권한 필요` 클릭 시 FDA 설정, `⏸ 정지` 클릭 시 즉시 재개) |
| **`⏰ 보류 N건` / `중요 N건` 배지** | 보드 좌측 | 보류 대화방 복귀 메뉴(프라이버시 모드 시 주제 마스킹) / 첫 번째 P1 카드로 즉시 점프 |
| **`사람 대화만` / `DM·멘션 집중` / `내용 가림` 배지** | 보드 좌측 | 필터 초기화 또는 프라이버시 모드 해제 토글 |
| **빠른 정지(`pause.fill`/`play.fill`) · 프라이버시(`lock.*`) · 필터(`line.3...`)** | 보드 우측 | `30분/1시간/오늘/수동` 정지 메뉴(정지 중엔 같은 자리에서 즉시 재개), 전 표면 내용 마스킹 토글, 3단 필터 순환 |
| **모니터 선택(`🖥 <모니터명>`) · 보드 숨김(`eye.slash`)** | 보드 우측 | 대상 모니터(`displayId` 기억) 변경, 보드 일시 숨김(숨김 중에도 큐·아이콘 카운트 유지) |
| **되돌리기 · 다시 보기(`arrow.uturn.backward`) · 지우기** | 보드 우측 | 최근 닫힌 카드 복원 / 사라진 알림 회수, `📌` 고정 상태에 따라 `고정 제외 지우기` ↔ `고정 포함 지우기` |
| **빠른 제어** | 메뉴 막대 / `⚙ 설정` 좌클릭 | 상단에서 감시 상태·표시 방식·알림 수를 확인하고 내용을 가립니다. 일시정지·필터·AI 요약과 화면 크기·위치 등을 조절합니다. `Esc`로 닫습니다. |
| **최근 알림 기록 20건** | 빠른 제어 | 표시 중인 알림을 누르면 대화방을 열고, 사라진 알림을 누르면 다시 표시합니다. |
| **사라진 알림 모두 다시 보기** | 배너 모드 | 한 번에 다시 표시할 수 있는 배너 묶음은 최대 4개입니다. 표시 건수는 해당 묶음에 포함된 알림 수입니다. |
| **작업 메뉴** | 메뉴 막대 우클릭 | 현재 모드 아래에 일시정지·모드 전환·프라이버시를, `알림 관리`에 다시 보기·지우기를 모았습니다. 보드 숨기기는 전용 보드에서만 표시합니다. |

### 카드와 배너 조작 비교

배너 모드에서 `미확인 N건`은 메시지 수입니다. `중요 알림 바로 이동`에는 해당 메시지가 있는 대화방 수를 표시합니다.

보드 카드에는 최근 메시지 8건까지 표시합니다. 헤더와 `BOT N건`에는 화면에서 밀려난 미확인 메시지도 포함합니다.
같은 내용이 반복되어 한 줄로 묶이면 1건으로 셉니다.

| 동작 | 전용 보드 카드 | 배너 (`BannerPanel`) |
|---|---|---|
| **원본 열기** | 대화방·글타래로 이동하거나 메신저만 열기. 실행 중 `⌥+클릭`은 바로 열기 설정 반전 *(읽음 동기화까지 카드 유지)* | 1건은 클릭, 묶음은 펼친 뒤 본문·여백 또는 열기 버튼 클릭. `⌥+클릭`은 펼치지 않고 카드와 같은 방식으로 열기 |
| **첨부 링크(`↗`)** | 브라우저에서 열기 (보드 카드 유지) | 브라우저에서 열기 후 배너 닫기 |
| **복사(`doc.on.doc`)** | 첨부 링크가 있으면 링크, 없으면 메시지 복사 (`1.3초` 체크 표시). 우클릭으로 메시지나 전체 대화를 복사하면 본문과 첨부 제목·설명을 함께 복사 | 동일 |
| **보류 · 닫기** | 메뉴에서 보류 시간 선택 · 왼쪽으로 쓸어 30분 보류, 오른쪽으로 쓸어 확인 처리 | `30분 보류` 버튼 · 좌우 어느 쪽으로 쓸어도 해당 배너만 닫기 |
| **전체 가리기 · 복원** | `보드 숨기기` / `보드 다시 보기` | 제목 줄을 위로 쓸거나 우클릭 → `새 알림까지 모두 가리기` · 새 알림 도착 또는 메뉴 막대 → `가린 배너 다시 보기` |
| **마우스 올리기 · 펼치기** | 마우스를 올리면 시각 감쇠 복원, `이전 메시지 N건 펼치기`(하단 자동 스크롤), `📌` 상단 고정 | 마우스를 올리거나 묶음을 펼치면 자동 닫기 일시정지 · 제목 줄 클릭으로 펼치기/접기 |
| **숨김 · VIP · 우클릭** | 우클릭 메뉴(`VIP 지정/해제`, `전체 대화/첨부 링크/AI 요약 복사`, `1시간/8시간 일시 알림 끄기`, `숨기기`), **부모방 숨김/일시숨김/VIP는 하위 글타래에 자동 상속** | 우클릭으로 열기·복사·VIP·보류·알림 끄기·대화방 숨기기·전체 가리기·닫기 지원. VoiceOver 동작 메뉴에서도 전체 가리기 가능 |
| **하단 `BOT N건` 티커** | 사람 대화/고정 카드가 있을 때 미고정 P3 봇 분리 (`클릭` 이동 · `개별 관리` 서브메뉴 · `✕` 일괄 비우기) | 일반/봇 배너 FIFO + 우선순위 기반 자동 교체 |

화면에 배너가 모두 들어가지 않으면 오래된 배너부터 가리고 자동 닫기 시간을 멈춥니다. 공간이 생기면 남은 시간 동안 다시 표시합니다.
배너 4개가 모두 더 높은 우선순위이면 새 대화방의 알림이 기존 배너를 밀어내지 않습니다.
우선순위가 같으면 가장 오래된 배너부터 교체합니다. 직접 다시 보기를 선택하면 가린 배너도 다시 표시합니다.
배너를 모두 가린 상태에서 보류를 해제하면 해당 알림도 배너를 다시 표시할 때 함께 나타납니다.

### 스티커와 사진 미리보기

두레이 메신저에 로그인한 상태에서 스티커나 사진을 받으면 보드와 배너에 원래 비율로 표시됩니다.
큰 정지 이미지는 미리보기 크기에 맞춰 축소합니다.
이미지를 불러오는 동안에는 “스티커를 전송했습니다.” 같은 알림 문구가 먼저 보입니다.
사진이 한꺼번에 도착해 처리 한도를 넘으면 해당 미리보기만 생략하고 알림 문구는 유지합니다.

글타래에 설명 없이 올린 첨부는 `[사진] 파일명` 또는 `[파일] 파일명`으로 표시합니다.
같은 사람이 연달아 보낸 사진을 구분할 수 없으면 다른 사진을 보여 주지 않도록 미리보기를 생략합니다.

- **GIF 재생**: 움직이는 스티커와 GIF 사진은 자동 재생됩니다.
  정지 상태로 보려면 macOS의 `시스템 설정 → 손쉬운 사용 → 디스플레이 → 동작 줄이기`를 켜세요.
- **프라이버시 모드**: 이미지와 메시지 내용을 함께 가립니다.
- **배너 표시 시간**: 이미지가 늦게 도착해도 표시 시간이 늘어나거나 닫힌 배너가 다시 뜨지 않습니다.

### 글로벌 단축키 (`⌃⌥⌘` · Accessibility 권한 불필요)

> `세부 설정… → 동작 · 시스템`에서 켜고 끌 수 있으며, macOS 화면 잠금 중에는 자동 비활성화됩니다.

| 단축키 | 동작 |
|---|---|
| **`⌃⌥⌘B`** | 보드 일시 숨기기 / 다시 보이기 (배너 모드에서는 전용 보드로 전환) |
| **`⌃⌥⌘P`** | 알림 감시 일시정지 / 재개 |
| **`⌃⌥⌘C`** | 배너 모드에서는 가린 배너까지 모두 지우기. 보드에서는 고정하지 않은 카드만 지우기. 고정 카드까지 지우려면 보드나 메뉴에서 **고정 포함**을 직접 선택 |
| **`⌃⌥⌘Z`** | 보드: 방금 닫은 카드 되돌리기 · 배너: 사라진 최근 알림 배너로 다시 보기 |
| **`⌃⌥⌘O`** | 최우선 P1(`@멘션`·`1:1 DM`) 또는 상단 미확인 대화방 바로 열기 |

<details>
<summary><b>⚙️ 세부 설정 4개 탭 (`⌘,` 열기 · `⌘W` 닫기) & 손쉬운 사용 · 절전 요약</b></summary>

`⌘1`~`⌘4`로 탭을 전환해도 설정 화면 크기는 유지됩니다. 상단 바로가기를 누르면 해당 항목으로 이동합니다.

1. **`알림 · 필터` (`bell.badge`)**: 표시 필터(`우선순위 정렬` / `사람 대화만` / `DM·멘션 집중`), `@channel/@all` 포함, 멘션 키워드 & 제외 키워드(`mutedKeywords`, 자동 저장 `저장됨 ✓`), 온디바이스 Apple Intelligence 요약(macOS 26+), P1 사운드(`Glass`~`무음`), 오래된 알림 자동 정리(P1 유지), 자동 방해 금지 & 사용자 지정 시간(시·분/평일만 적용), macOS 집중 모드 연동
2. **`화면 · 보드` (`macwindow`)**: 표시 방식(`전용 보드` / `배너`), 대상 모니터, 보드 배치(`전체 화면` / `창 모드` · 항상 위 · 위치·크기 초기화), 글자 크기(`70%`~`160%`, 5% 단위 슬라이더·스테퍼·`100%` 초기화), 배경 투명도(`72%`~`94%`), 대기 화면 어둡게(OLED 순수 블랙 + 1분 미세 픽셀 시프트), 배너 표시 시간/위치, **화면 공유·녹화에서 보드 숨기기**, **프라이버시 모드**
3. **`숨긴 대화방` (`bell.slash.fill`)**: 숨긴 대화방·VIP 직접 추가, 일시 알림 끄기 해제(설정은 카드·배너 우클릭), 실시간 검색(`NSSearchField`), 일괄 해제(`모두 해제` 확인 창), 최근 대화방 1클릭 **VIP 지정**
4. **`동작 · 시스템` (`gearshape`)**: 글로벌 단축키, 카드 클릭 딥링크 토글, 로그인 시 자동 시작(`SMAppService.mainApp`), 전체 디스크 접근 권한 상태 & 열기, 로그 파일 열기, 업데이트 확인(GitHub 릴리즈 페이지 또는 SHA-256 + 서명 검증 인앱 교체), 테스트 알림 전송

- **실시간 macOS 손쉬운 사용 반영**: `.darkAqua` 고정 가독성 + `동작 줄이기`, `대비 증가`, `투명도 줄이기`, `색상 없이 구분`(`지연 · ` 접두어·심볼 분기), 완전한 `VoiceOver`(`NSAccessibility`)를 실시간 반영합니다.

</details>

---

## 5. CLI 옵션 레퍼런스

실행 중인 데몬 인스턴스를 원격 제어하거나, 상태 진단·테스트 알림·첨부 연동을 점검할 수 있습니다.

`--status [--json]`, `--probe-enrich`, `--display`, 원격 제어 중 한 가지 방식만 선택하세요.
원격 제어 옵션끼리는 함께 쓸 수 있지만 `--simulate-read-all`과 `--simulate-read-channel`은 함께 쓸 수 없습니다.
`--dry-run`은 원격 제어 전용입니다. 방식이 충돌하면 아무 작업도 하지 않고 종료 코드 2를 반환합니다.

`--channel-id`, `--simulate-read-channel`, `--probe-enrich`에는 공백만으로 된 대화방 ID를 지정할 수 없습니다.
`--attachment-color` 또는 `--attachment-link`를 쓰려면 `--attachment-title`이나 `--attachment-text`에 표시할 내용을 지정하세요.
`--attachment-link`에는 호스트가 있는 `http://` 또는 `https://` 주소만 사용할 수 있습니다.
테스트 알림 본문이 옵션처럼 시작하면 `--body="-- 다음 항목"`처럼 등호로 값을 붙이세요.

> [!NOTE]
> `--status` 및 `--status --json` 출력은 `vipRoomsCount`, `privacyMode`, `temporaryMutedRooms`, `hotKeysEnabled`, `summarizerDetail`, `wapiHost`, `sessionCookie` 등의 상태만 보고하며 **쿠키 값·메시지 본문·내부 도메인은 절대 출력하지 않습니다.**

```bash
# 버전 · 상태 진단(텍스트 / JSON) · 도움말
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --version
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --status
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --status --json
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --help

# 실행 중인 인스턴스 원격 제어 (복합 플래그 순차 실행 및 --dry-run 지원)
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --pause
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --resume
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --hide
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --show
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --privacy        # toggle (on | off | toggle)
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --pause --hide --dry-run

# 테스트 알림 전송 (--subtitle 선택 지원)
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard \
  --send-test \
  --title "이디자인" \
  --subtitle "UI 리뷰" \
  --body "오후 3시 리뷰 확인 부탁드립니다!" \
  --channel-id "demo-dm"

# 첨부 미리보기 + 링크 카드 테스트
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard \
  --send-test \
  --title "Dooray! News" \
  --body "Comment @김개발" \
  --attachment-title "플랫폼개발팀/412: macOS 알림 보드 v1.15.0 릴리즈 체크리스트" \
  --attachment-text "@김개발 테스트 시나리오 확인했습니다." \
  --attachment-color "#6a7dd0" \
  --attachment-link "https://example.dooray.com/project/tasks/412" \
  --channel-id "demo-news"

# Dooray Messenger 로그인 쿠키로 실제 봇 채널 최신 첨부 조회 · 읽음 동기화 테스트
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --probe-enrich <channelId>
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --simulate-read-channel "demo-dm"
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --simulate-read-all
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --clear

# 대상 모니터 임시 지정 실행 (단독 실행 시, 저장한 보드 위치·크기는 그대로 유지)
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --display "DELL U2723QE"
```

---

## 6. 로그 확인 & 문제 해결

`--status`와 `--status --json`은 최근 로그 64 KiB에서 이번 실행의 마지막 기록을 찾습니다. 실시간 상태가 아니므로 시각도 확인하세요.

| 항목 | 확인할 내용 |
|---|---|
| `lastThreadSocketStatus` | 연결(`connected`), 첫 응답과 이후 약 1분 간격의 `pong`, 연결 시도 실패(`connectFailed`), 연결 후 단절(`disconnected`), 중지(`stopped`) |
| `lastThreadSocketReceive` | WebSocket 수신. `channelCreate`는 글타래 생성, `channelLogCreate`는 답글, `channelMemberReadSeqUpdate`는 본인의 채널 읽음 순번 변경 |
| `lastThreadWatcherStatus` | 글타래 조회·읽음·중복·알림 판정. `filtered reason=notFollowing`은 팔로우하지 않고 직접 멘션도 받지 않은 경우 |
| `lastWatcherStatus` / `lastDoorayLogStatus` | macOS 알림 감시 상태 / 메신저 로그에서 관찰한 최근 동작 |

**한 답글 추적:** `threadId`와 `seq`가 같은 줄을 비교합니다. `detected`는 보드에 전달, `matchedOS`는 macOS 알림과 일치, `accepted`는 보드 또는 배너에서 수락했다는 뜻입니다.
일반 대화도 포함하는 읽음 이벤트에는 `channelId`와 `readSeq`를 씁니다.

**`event=messageAnomaly` 확인:** 이 경고에는 본문, 발신자, 대화방 이름이나 ID를 기록하지 않습니다.

| `source` | `reason` | 해석 |
|---|---|---|
| `server` 또는 `os` | `malformedEnvelope`, `unsupportedEnvelope`, `unsupportedLogType` | 답글 형식이 깨졌거나 지원 범위를 벗어나 전송 형식을 풀지 않음. 서버 로그 종류가 숫자이면 `logType`도 참고 |
| `correlation` | `bodyMismatch`, `senderMismatch`, `timeMismatch`, `identityMismatch`, `ambiguous` | 비슷한 macOS 알림과 서버 답글을 합치지 않은 이유. 각각 본문·발신자·시각·식별 정보 차이 또는 후보가 여러 개인 경우 |

`count`는 수신 경로와 사유별로 관찰한 횟수입니다. 1, 2, 4, 8회처럼 두 배가 될 때만 기록합니다.
같은 답글을 다시 조회해도 늘 수 있으므로 중복 알림 수나 누락 수를 뜻하지 않습니다.

`gap`의 `firstMissing`은 보충하지 못한 첫 순번입니다. 같은 순번을 다시 조회할 때마다 경고를 남기지는 않습니다.
`detailFailed`는 글타래별로 연속 실패의 첫 건만 기록합니다. `connectFailed` 횟수는 연결이 끊긴 횟수가 아닙니다.

파일 열기나 쓰기가 실패하면 macOS 통합 로그는 계속 기록하고, 30초가 지난 뒤 첫 로그에서 파일을 다시 엽니다.
복구하면 `event=recovered`를 기록합니다. 장애 중 파일에 쓰지 못한 로그는 다시 저장하지 않습니다.

> [!IMPORTANT]
> 로컬 파일에는 숫자 ID가 기록됩니다. 다른 사람에게 공유할 때는 ID를 가리세요. 이전 버전의 기록은 자동으로 지우지 않으므로 대화방 제목 등이 남아 있을 수 있습니다.

```bash
tail -f ~/Library/Logs/dooray-board.log   # 실시간 로그 확인
grep -F '[thread-socket]' ~/Library/Logs/dooray-board.log | tail -10
grep -E '\[thread-(socket-rx|watcher)\]' ~/Library/Logs/dooray-board.log | tail -20
# 12345를 실제 글타래 ID로 교체
grep -E ' (threadId|channelId)=12345( |$)' ~/Library/Logs/dooray-board.log
grep -E ' level=(warning|error) ' ~/Library/Logs/dooray-board.log | tail -20
pgrep -fl DoorayBoard                      # 실행 PID 확인
codesign -dvvv /Applications/DoorayBoard.app
./test.sh                                  # 전체 테스트 & 불변식 점검
```

### 작업별 메모리 로그

```bash
grep -F '[memory]' ~/Library/Logs/dooray-board.log | tail -20
```

`event=interval` 한 줄은 작업이 끝날 때 기록한 **앱 프로세스 전체**의 메모리 변화입니다.
같은 `pid`에서 `interval`로 구간을 구분하고, `durationUs`로 실행 시간(마이크로초)을 확인합니다.

| `operation` | 측정 구간 |
| --- | --- |
| `aiPrewarm`, `aiInference` | 요약 세션 준비 호출, 실제 추론 작업 |
| `imageDownload`, `imageDecode` | 사진·스티커 요청부터 응답까지, 전용 큐에서 검증·축소 처리 |
| `boardOpen`, `boardRender`, `boardClose` | 보드 생성, 갱신, 닫기 |
| `boardFullScreenSettle`, `boardWindowSettle` | 전용 보드의 전체 화면 진입 또는 창 모드 복귀 직후 약 10초 |
| `bannerShow`, `bannerUpdate`, `bannerClose` | 배너 표시·묶기, 내용 갱신, 닫기 |

- `beforeKiB`, `afterKiB`, `deltaKiB`: 시작과 종료 시 Physical Footprint 및 증감량입니다. `rssBeforeKiB`, `rssAfterKiB`는 RSS입니다.
- `sampleMaxKiB`: 시작·종료와 작업 중 약 100ms 간격으로 읽은 `samples`개 표본의 최대값입니다. 짧은 순간의 증가는 놓칠 수 있습니다.
- `processPeakBeforeKiB`, `processPeakAfterKiB`: 프로세스 시작 이후 최고 기록입니다. 차이가 나면 이 구간에 최고 기록이 바뀐 것입니다.
- `overlap=true`: 다른 계측 작업과 겹쳤습니다. `event=unavailable`은 시작 또는 종료 측정에 실패해 증감량을 계산하지 않은 경우입니다.
- `event=expired`: 60초가 지나 계측을 종료한 부분 기록입니다. `event=skipped`는 동시 계측 32건을 넘어 새 계측을 생략한 경우입니다. 작업 자체는 중단하지 않습니다.

**화면 전환 비교**: 같은 보드에서 전체 화면과 창 모드를 각각 35초 이상 유지하세요.
`boardRender`는 동기 갱신, `placementGeometry`는 전환 후 크기(`widthPx`, `heightPx`), `*Settle`은 갱신 직후의 별도 구간입니다.

```bash
grep -E 'event=placementGeometry|operation=board(FullScreen|Window)Settle' ~/Library/Logs/dooray-board.log | tail -20
```

- `graphicsBeforeKiB`, `graphicsAfterKiB`, `graphicsMaxKiB`: macOS가 앱의 그래픽으로 분류한 메모리의 시작·종료·표본 최대값입니다. 조회에 실패한 값은 생략합니다.
- `sampleMaxAtUs`: 구간 시작부터 Physical Footprint 최대 표본까지 걸린 시간입니다. 그 표본의 그래픽 값은 `graphicsAtMaxKiB`입니다.
- `event=interrupted`: 10초 안에 다시 전환하거나 보드를 닫는 등 측정 조건이 바뀐 구간입니다. 완료된 구간과 구분하세요.
- `event=recovery`: 전환 후 약 30초의 `footprintKiB`, `rssKiB`, `graphicsKiB`입니다. 같은 `interval`과 대조하세요. 그 전에 다시 전환하거나 닫으면 취소됩니다. 기록 자체가 메모리 회복을 뜻하지는 않습니다.
- 그래픽 수치는 화면 버퍼 개수나 시스템 전체 GPU 사용량이 아닙니다. 0이더라도 다른 프로세스의 그래픽 사용량까지 0이라는 뜻은 아닙니다.

> [!IMPORTANT]
> `overlap=false`여도 계측 밖의 작업은 함께 실행될 수 있습니다.
> 최고값과 현재값의 차이를 개별 작업 할당량으로 해석하거나, 여러 구간의 증감량을 더해 누수로 판정하지 마세요.

<details>
<summary><b>🛠️ 자주 겪는 문제 해결</b></summary>

- **권한 허용 후에도 `⚠️ 권한 필요`가 사라지지 않는 경우**: 전체 디스크 접근 권한 목록에서 기존 `DoorayBoard` 항목을 **`-`로 완전히 삭제**한 뒤 **`+`**로 `/Applications/DoorayBoard.app`을 다시 추가하세요.
- **모니터가 연결되어 있는데 보드가 안 보이는 경우**: **`⚙ 설정`**(빠른 제어 팝오버 또는 **`세부 설정… → 화면 · 보드 → 대상 모니터`**)에서 현재 연결된 모니터를 다시 선택하세요.
- **첨부 미리보기(WAPI)가 안 붙는 경우**: Dooray Messenger 앱에 로그인되어 있는지, `~/Library/Logs/Dooray Messenger/log.log`에 해당 대화방의 `channelId`가 기록되었는지 확인한 뒤 `--probe-enrich <channelId>`로 점검하세요.
- **스티커나 사진 대신 문구만 보이는 경우**: 프라이버시 모드와 메신저 로그인 상태를 먼저 확인하세요.
  해당 메시지를 찾지 못하거나 원본을 읽을 수 없는 경우, 파일이 16 MiB 또는 5,000만 화소를 초과하는 경우에는 알림 문구를 유지합니다.
- **이미 읽은 알림이 늦게 다시 뜨는 경우**: 메신저 기록의 읽음 시각부터 1.5초 이내에 늦게 도착한 macOS 알림은 `event=filtered reason=alreadyRead`로 구분합니다.
  기록 확인이 늦어져도 읽은 뒤 새로 도착한 알림까지 지우지는 않습니다.
- **이름이 같은 대화방이나 글타래**: 제목만으로 대상을 구분할 수 없으면 임의로 연결하거나 읽음으로 처리하지 않습니다.

</details>

---

## 7. 완전 제거

설치와 제거 스크립트는 `launchagent-common.sh`와 같은 디렉터리에서 사용합니다.
앱이 종료되지 않거나 같은 경로의 plist가 다른 작업에 속하면 등록·삭제를 중단합니다. 다른 설치본과 단일 실행 잠금 파일은 지우지 않습니다.
설치와 제거는 한 번에 하나씩 실행하세요. `Installed and registered`는 등록 성공을 뜻합니다. 실제 실행 여부는 `--status`의 `runningPids`로 확인하세요.

```bash
./uninstall.sh
# 선택: 저장된 설정과 로그 파일까지 모두 삭제
defaults delete io.github.ddangjin.dooray-board 2>/dev/null || true
rm -f ~/Library/Logs/dooray-board.log
```
