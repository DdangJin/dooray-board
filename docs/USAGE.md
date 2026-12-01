# DoorayBoard 사용 가이드

이 문서는 **DoorayBoard**의 설치, macOS 권한 설정, 멘션 키워드 등록, 모니터/필터 활용, CLI 옵션 및 문제 해결 방법을 안내합니다.

> 프로젝트 개요는 [README.md](../README.md), 내부 동작 구조와 보안 모델은 [아키텍처 & 보안 문서](ARCHITECTURE.md)를 참고하세요.

---

## 1. 설치 및 자동 실행 등록

### 요구 사항
- **macOS 14.0** 이상
- **Xcode Command Line Tools** (`swiftc` 포함 — 미설치 시 `xcode-select --install`)
- **Dooray Messenger** (`/Applications/Dooray Messenger.app`)

### 설치 명령 (일반 사용자 권한으로 실행)
```bash
git clone https://github.com/DdangJin/dooray-board.git
cd dooray-board

# 1) (권장 · 1회만 실행) 로컬 코드 서명 인증서 생성
#    재빌드해도 macOS 전체 디스크 접근 권한(TCC)이 유지됩니다.
./setup-signing-cert.sh

# 2) 컴파일, 번들 생성 및 코드 서명 (/Applications/DoorayBoard.app)
./build.sh

# 3) LaunchAgent 등록 및 백그라운드 시작
./install-launchagent.sh
```

> **주의**: `setup-signing-cert.sh`, `install-launchagent.sh`, `uninstall.sh`는 현재 로그인한 사용자의 키체인과 `LaunchAgents` 경로를 사용하므로 `sudo`로 실행하지 마세요.

---

## 2. 초기 필수 설정 2가지

### ① 전체 디스크 접근 권한 (Full Disk Access) 허용
DoorayBoard는 macOS 알림 센터 SQLite DB(`~/Library/Group Containers/group.com.apple.usernoted/db2/db`)를 **읽기 전용**으로 감시합니다. LaunchAgent 프로세스가 이 DB에 접근하려면 권한 허용이 필요합니다.

1. 권한이 없으면 메뉴 막대 아이콘과 보드 상단에 **`⚠️ 권한 필요`** 배지가 표시되며, 보드 중앙에 **`전체 디스크 접근 권한 설정 열기`** 버튼이 나타납니다.
2. 배지나 버튼을 클릭해 **시스템 설정 → 개인정보 보호 및 보안 → 전체 디스크 접근 권한**을 엽니다.
3. **`DoorayBoard`**(`/Applications/DoorayBoard.app`)를 허용합니다.
4. 허용 후 최대 3초 이내에 보드가 자동으로 **`● 대기 중`** 상태로 전환됩니다.

> **업그레이드/재서명 후에도 권한 오류가 계속되는 경우**:  
> 전체 디스크 접근 권한 목록에서 기존 `DoorayBoard` 항목을 선택하고 하단 **`-` 버튼으로 완전히 삭제**한 뒤, **`+` 버튼**으로 `/Applications/DoorayBoard.app`을 다시 추가하세요. (`build.sh`가 LaunchServices 캐시를 갱신하지만, 이전 번들 ID나 ad-hoc 서명이 목록에 남아 있을 때 이 방법이 확실합니다.)

### ② 본인 멘션 키워드 등록
보안과 개인화를 위해 기본 멘션 키워드는 비어 있습니다. 본인을 부르는 키워드를 등록하면 해당 메시지가 **P1 `@멘션`** 카드로 승격되고 본문·첨부 안에서 주황색으로 강조됩니다.

1. 보드 우측 상단 **`⚙ 설정`**(또는 macOS 상단 메뉴 막대 벨 아이콘)을 클릭합니다.
2. **알림 필터 → 멘션 키워드 설정...**을 선택합니다.
3. 쉼표(`,`)로 구분해 입력 후 **저장**합니다. (예: `@홍길동, @닉네임, 긴급`)
4. 저장 즉시 보드에 떠 있는 기존 카드들도 새 키워드 기준으로 자동 재분류·강조됩니다.

---

## 3. 추천 설정: 기본 모니터 배너 끄고 전용 보드만 쓰기

작업 중인 주 모니터에 두레이 기본 알림 배너가 중복으로 뜨지 않게 하려면 **시스템 설정 → 알림 → Dooray Messenger**를 아래처럼 맞추는 것이 좋습니다.

| 설정 항목 | 권장 값 | 이유 |
|---|---|---|
| **알림 허용** | 켜기 | 꺼버리면 알림 기록 자체가 남지 않음 |
| **알림 스타일** | **없음** | 주 모니터 화면 우측 상단 배너가 뜨지 않음 |
| **알림 센터에 표시** | **켜기** | `usernoted` DB에 알림이 기록되어 DoorayBoard가 감지함 |

---

## 4. 화면 조작 및 기능 상세

### 보드 상단 헤더
- **상태 배지 (`● 대기 중` / `대화방 N개 · M건` / `⏸ 일시정지됨` / `⏸ HH:mm까지 일시정지` / `⚠️ 권한 필요`)**
  - `⚠️ 권한 필요` 배지 클릭 시 전체 디스크 접근 권한 설정이 바로 열립니다.
  - `⏸ 일시정지됨` 또는 `⏸ HH:mm까지 일시정지` 배지 클릭 시 알림 감시가 즉시 재개됩니다.
- **`중요 N건` 배지**: 현재 보드에 있는 P1(`@멘션` + `1:1 DM`) 메시지 총 건수를 표시합니다.
- **`DM·멘션 집중` 배지**: 필터가 켜져 있을 때 표시되며, 클릭하면 `우선순위 정렬 (전체)` 모드로 즉시 복귀합니다.
- **`🖥 <모니터명> ▾`**: 연결된 다른 모니터로 보드를 즉시 옮기거나 `모니터 이름 직접 입력...`으로 이름 일부/전체 문자열을 지정할 수 있습니다. (보조 모니터가 분리된 상태에서도 새 알림은 백그라운드 큐에 보관되며, 다시 연결하면 즉시 복원됩니다.)
- **보드 일시 숨기기 (`eye.slash` 아이콘)**: 보드 자체를 1클릭으로 잠시 숨깁니다. 숨긴 상태에서도 메뉴 막대 아이콘(`eye.slash`)과 대기 중 알림 건수는 유지되며, 메뉴 막대의 **`👁 보드 다시 보이기`**로 언제든 복원할 수 있습니다.
- **방금 닫은 카드 되돌리기 (`↩` 아이콘)**: 최근 닫은 카드가 있으면 헤더에 `↩` 버튼이 나타나 1클릭으로 바로 복원할 수 있습니다.
- **`⚙ 설정`**: 메뉴 막대와 동일한 설정을 보드 위에서 바로 엽니다.
- **`모두 지우기` / `고정 제외 지우기` / `고정 포함 지우기`**: 카드 고정 상태에 따라 버튼 문구가 바뀝니다. **`📌` 고정된 카드가 있을 때는 첫 클릭에 미고정 카드만 비우고**, 고정 카드만 남았을 때 `고정 포함 지우기`를 한 번 더 누르면 전체가 정리됩니다.

### 카드 및 하단 요약 바 조작
- **카드 본문 좌클릭**: Dooray Messenger의 해당 대화방으로 딥링크 이동한 뒤 카드를 닫습니다.
- **첨부 블록(`↗`) 좌클릭**: `http`/`https` 연결 링크가 포함된 첨부 카드는 클릭 시 기본 브라우저에서 해당 업무/알림 페이지를 바로 연 뒤 카드를 닫습니다(전용 보드 및 배너 모드 모두 지원). 여러 첨부가 있는 경우 `+N개 첨부`가 표시됩니다.
- **카드 우클릭 또는 `✕ 닫기` 버튼**: 두레이를 열지 않고 카드만 닫습니다.
- **카드 하단 `📌` 고정 버튼**: 카드를 최상단에 고정(`📌 고정` 배지 · 주황 테두리)해 자동 만료, 봇 요약 바 분리/닫기, `모두 지우기` 첫 클릭으로부터 보호합니다. 다시 누르면 고정이 해제됩니다.
- **방금 닫은 카드 되돌리기 (`⚙ 설정` / 메뉴 막대 / 보드 헤더 `↩`)**: 실수로 닫거나 `모두 지우기`로 정리된 카드는 **`↩ 방금 닫은 카드 되돌리기`** 또는 **`최근 닫은 알림 (N)`** 서브메뉴(최대 15건)에서 즉시 복원할 수 있습니다.
- **카드 하단 `🔕 숨기기` 버튼**: 해당 대화방을 숨김 목록에 추가합니다. (`⚙ 설정 → 숨긴 대화방 관리`에서 언제든 해제 가능)
- **하단 `BOT N건` 요약 바**: 사람 대화(P1/P2) 또는 고정 카드가 있을 때 미고정 `Dooray! News`·CI·모니터링 등 봇 알림은 하단 1줄 요약 바로 분리됩니다. 요약 바 좌클릭 시 각 봇 알림 목록이 펼쳐져 **원하는 봇 대화방만 열어보거나 `📌` 고정 · 숨기기 · 개별 닫기**를 할 수 있으며, 우측 `✕`(또는 우클릭)로 미고정 봇 알림만 일괄 정리합니다.

### 편의 기능 및 화면 맞춤 설정 (`⚙ 설정` / 메뉴 막대)
- **메뉴 막대 P1 바로 이동 (`⚡ 중요 알림 바로 이동`)**: 미확인 `@멘션`·`DM` 알림이 있으면 메뉴 막대 최상단에 목록이 표시되어, 보조 모니터로 커서를 옮기지 않고도 바로 해당 대화방을 열 수 있습니다.
- **보드 일시 숨기기 / 대기 화면 어둡게 (눈부심 방지)**: 보드를 숨기거나, `0건` 대기 화면 시 배경을 더 깊게 어둡히고 시계·날짜 밝기를 낮출 수 있습니다.
- **시간 지정 일시정지(스누즈) & 방해 금지 스케줄**: **일시정지** 메뉴에서 `15분 / 30분 / 1시간` 스누즈, `직접 해제할 때까지`, 그리고 **방해 금지 스케줄**(평일 근무 시간 외 자동 일시정지 또는 야간 `22:00~08:00` 방해 금지)을 선택할 수 있습니다. 방해 금지 시간에도 `▶ 1시간 동안 알림 재개`로 일시 해제할 수 있습니다.
- **멘션 키워드 / 모니터 직접 입력**: 모달 입력창에서 `⌘C`, `⌘V`, `⌘A`, `⌘Z` 편집 단축키를 지원합니다.
- **메뉴 막대 미확인 카운트 & 중요 알림 사운드**: 미확인 대화방이 있으면 메뉴 막대 아이콘 옆에 숫자가 표시됩니다. **알림 필터 → 중요 알림(@멘션 · DM) 사운드 재생**을 켜면 P1 알림 도착 시 짧은 시스템 사운드를 재생합니다(2초 쿨다운).
- **오래된 알림 자동 정리**: `사용 안 함` / `30분 후 정리` / `1시간 후 정리` / `3시간 후 정리` 중 선택할 수 있으며, `P1 (@멘션 · DM)은 자동 정리 제외` 옵션(기본 켜짐) 및 고정 카드 보호를 지원합니다.
- **보드 글자 크기 & 배경 투명도**: 전용 보드 모드에서 글자 크기(`85%` / `100%` / `115%` / `130%`)와 배경 투명도(`진하게 94%` / `보통 86%` / `반투명 72%`)를 조절할 수 있습니다.
- **표시 방식 전환 (전용 보드 vs 배너)**: `⚙ 설정 → 표시 방식`에서 **전용 보드 (항상 표시)**와 **배너 (자동 닫힘)**를 전환할 수 있습니다(전환해도 기존 보드 카드는 유지됨). 배너 모드에서는 **표시 시간**(4초/6초/10초/직접 닫을 때까지)과 **배너 표시 위치**(우상단/좌상단/우하단/중앙 상단)를 고를 수 있습니다.

---

## 5. CLI 옵션 레퍼런스

실행 중인 데몬 인스턴스를 제어하거나, 테스트 알림·첨부 연동을 점검할 수 있습니다.

```bash
# 버전 · 상태 진단 · 도움말 (알림 본문/쿠키 등 민감 정보 비노출)
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --version
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --status
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --help

# 테스트 알림 전송
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard \
  --send-test \
  --title "이디자인" \
  --body "오후 3시 리뷰 확인 부탁드립니다!" \
  --channel-id "demo-dm"

# 첨부 미리보기 + 링크 카드 테스트
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard \
  --send-test \
  --title "Dooray! News" \
  --body "Comment @김개발" \
  --attachment-title "플랫폼개발팀/412: macOS 알림 보드 v1.1 릴리즈 체크리스트" \
  --attachment-text "@김개발 테스트 시나리오 확인했습니다." \
  --attachment-color "#6a7dd0" \
  --attachment-link "https://example.dooray.com/project/tasks/412" \
  --channel-id "demo-news"

# Dooray Messenger 로그인 쿠키로 실제 봇 채널의 최신 첨부 블록 조회 테스트
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --probe-enrich <channelId>

# 읽음 동기화 시뮬레이션 및 보드 비우기
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --simulate-read-channel "demo-dm"
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --simulate-read-all
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --clear

# 대상 모니터 임시 지정 실행 (단독 실행 시)
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --display "DELL U2723QE"
```

---

## 6. 로그 확인 & 문제 해결

```bash
# 실시간 로그 확인
tail -f ~/Library/Logs/dooray-board.log

# 실행 중인 프로세스 및 코드 서명 확인
pgrep -fl DoorayBoard
codesign -dvvv /Applications/DoorayBoard.app
```

- **모니터가 연결되어 있는데 보드가 안 보이는 경우**: `⚙ 설정 → 대상 모니터`에서 현재 연결된 모니터 이름을 다시 선택하세요. (첫 실행 후 보조 모니터가 분리되면 연결 복구 시 자동으로 다시 표시됩니다.)
- **첨부 미리보기(WAPI)가 안 붙는 경우**: Dooray Messenger 앱에 로그인되어 있는지, `~/Library/Logs/Dooray Messenger/log.log`에 해당 대화방의 `channelId`가 기록되었는지 확인한 뒤 `--probe-enrich <channelId>`로 테스트해 보세요.
- **이미 읽은 알림이 늦게 다시 뜨는 경우**: Dooray Messenger를 연 상태에서 읽었다면 `DoorayLogWatcher`가 `lastReadAt` 기준 1.5초 유예로 지연 알림을 차단합니다. 로그에서 `skipped already-read delayed alert` 기록을 확인할 수 있습니다.

---

## 7. 완전 제거

```bash
./uninstall.sh
```

원하는 경우 아래 명령으로 저장된 사용자 설정(`UserDefaults`)과 로그 파일까지 모두 지울 수 있습니다.

```bash
defaults delete io.github.ddangjin.dooray-board 2>/dev/null || true
rm -f ~/Library/Logs/dooray-board.log
```
