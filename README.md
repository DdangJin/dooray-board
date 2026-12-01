# DoorayBoard

[![macOS](https://img.shields.io/badge/macOS-14.0%2B-black?logo=apple)](https://www.apple.com/macos/)
[![Swift](https://img.shields.io/badge/Swift-AppKit%20%2B%20SQLite3-orange?logo=swift)](https://www.swift.org/)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

macOS에 연결된 원하는 모니터(보조 모니터 자동 선택 또는 사용자 지정)를 **Dooray Messenger (`com.dooray.messenger`) 전용 상시 알림 보드**로 활용할 수 있는 네이티브 메뉴 막대 유틸리티입니다.  
작업 중인 주 모니터의 키보드 포커스를 빼앗지 않고(`nonactivatingPanel`), 실시간 알림 우선순위 분류·채널 묶기·첨부 미리보기·읽음 자동 동기화를 제공합니다.

![DoorayBoard 멀티 카드 보드](docs/images/board-multi.png)

## 화면 예시

<table>
  <tr>
    <td width="50%" align="center">
      <img src="docs/images/board-hero.png" alt="DoorayBoard 1방 대형 카드 및 첨부 미리보기" />
      <br /><sub><b>1방 대형 카드 + Dooray! News 첨부 미리보기</b> (인라인 멘션 강조 · <code>↗</code> 바로 열기)</sub>
    </td>
    <td width="50%" align="center">
      <img src="docs/images/board-standby.png" alt="DoorayBoard 대기 화면" />
      <br /><sub><b>대기 화면</b> (시계 · 감시/권한 상태 · 모니터 전환 · 설정)</sub>
    </td>
  </tr>
</table>

## 주요 기능

1. **실시간 신규 알림 감시 (읽기 전용)**
   - macOS 알림 센터 DB(`~/Library/Group Containers/group.com.apple.usernoted/db2/db`)를 `SQLITE_OPEN_READONLY`로만 열어 `com.dooray.messenger`의 신규 알림만 추출합니다 (`kqueue` 감시 + 0.5초 `stat()` 폴백).
   - 시작 시점의 `MAX(rec_id)` 이후 알림만 표시하므로 과거 알림이 재표시되지 않습니다.
2. **우선순위 분류, 인라인 `@멘션` 강조 및 필터**
   - **P1 `@멘션` (주황 테두리 · `@멘션` 배지)**: 설정한 멘션 키워드(메뉴 막대/`⚙ 설정` → `알림 필터` → `멘션 키워드 설정...`) 또는 `@Channel`/`@All`(토글)이 본문이나 첨부에 포함되면 최우선으로 배치되고 본문 내 키워드가 주황색으로 강조됩니다.
   - **P1 `1:1 DM` (파란 테두리 · `DM` 배지)**: 봇 피드가 아니면서 `"보낸사람: "` 접두어가 없는 개인 대화.
   - **P2 `그룹` (기본 톤)**: 일반 그룹 대화방 메시지.
   - **P3 `BOT` (하단 1줄 요약 바 분리)**: `Dooray! News`, CI/모니터링/웹훅 봇 등 자동 알림은 사람 메시지(P1/P2)가 함께 있을 때 메인 분할 칸을 차지하지 않고 화면 하단 요약 바로 분리됩니다.
   - P1 알림 도착 시 보드 상단/좌측 우선 배치 및 **테두리 펄스 애니메이션**이 동작합니다.
3. **채널 묶기 · 대화순 정렬 · 첨부 미리보기 및 링크 열기**
   - 동일 `channelId`(또는 방 제목)의 연속 메시지는 카드 1장으로 병합되며(`N건` 배지, 카드당 최대 8건 보관·화면에 최근 1~3건 표시), 먼저 온 말 → 최신 말 순서(위→아래)로 정렬됩니다.
   - 그룹 메시지 첫 줄의 `보낸사람: ` 접두어를 색상으로 분리하고, 마크다운 멘션 링크(`[(@이름)](dooray://...)`)와 코드펜스(` ``` `), 빈 줄을 깔끔하게 정돈합니다.
   - `Dooray! News` 및 봇 알림은 Dooray Messenger의 로컬 세션 쿠키를 메모리 전용 SQLite 백업으로 읽어(쿠키 값 로그/디스크 저장 없음) 최신 첨부 블록(`title` · 본문 미리보기 · 색상 바)을 함께 표시합니다. 첨부에 `http`/`https` `titleLink`가 있으면 `↗` 표시와 함께 클릭 시 브라우저로 바로 열 수 있습니다.
4. **두레이 메신저 읽음 자동 동기화 + 유령 알림 방지**
   - `~/Library/Logs/Dooray Messenger/log.log`(및 일별 로테이션 로그 `YYYY-MM-DD.log`)를 읽기 전용으로 tail 감시하여 채널 열기(`TenantDataStore`), 미읽음 감소(`CountStore`), 전체 미읽음 `0`건 시 해당 보드 카드를 자동으로 닫습니다.
   - 방별 마지막 읽음 시각(`lastReadAt`)을 기록해 이미 읽은 뒤 macOS `usernoted` DB가 늦게 flush되며 올라오는 지연 알림을 걸러냅니다.
5. **해당 방 딥링크 점프 · 포커스 비탈취 · 다중 모니터 지원**
   - 카드 클릭 시 `dooray-messenger-pubo://<domain>/messenger/channel/<channelId>?memberId=<memberId>` 스킴으로 해당 대화방에 바로 진입합니다(`config.json`에서 테넌트 도메인 자동 감지).
   - `.nonactivatingPanel` + `canBecomeKey = false`로 작업 중인 앱의 키보드 포커스를 빼앗지 않습니다.
   - 첫 실행 시 연결된 보조 모니터를 자동 선택(단일 모니터면 주 모니터)하며, 보드 상단 또는 메뉴 막대에서 언제든 대상 모니터를 바꿀 수 있습니다. 잠자기 해제(`didWakeNotification`) 시 시계와 레이아웃을 즉시 갱신합니다.

## 요구 사항

- macOS 14.0 이상
- Swift 컴파일러 (`swiftc`, Xcode Command Line Tools)
- `/Applications/Dooray Messenger.app` (딥링크·읽음 동기화·앱 아이콘 연동)

## 빠른 시작 (설치 및 실행)

```bash
git clone https://github.com/DdangJin/dooray-board.git
cd dooray-board

# (선택 · 권장) 로컬 코드 서명 인증서 1회 생성 — 재빌드해도 전체 디스크 접근 권한(TCC) 유지
./setup-signing-cert.sh

# 빌드 및 /Applications/DoorayBoard.app 설치
./build.sh

# LaunchAgent 등록 및 백그라운드 시작
./install-launchagent.sh
```

### 초기 설정 2단계

1. **전체 디스크 접근 권한 (Full Disk Access) 허용**
   - LaunchAgent로 실행된 프로세스가 macOS 알림 DB(`group.com.apple.usernoted`)를 읽으려면 **시스템 설정 → 개인정보 보호 및 보안 → 전체 디스크 접근 권한**에서 `DoorayBoard`(`/Applications/DoorayBoard.app`)를 허용해야 합니다.
   - 권한이 없으면 메뉴 막대 아이콘과 보드 상단에 `⚠️ 권한 필요`가 표시되며, 허용 후 3초 이내에 자동으로 감시가 시작됩니다.
2. **내 멘션 키워드 등록**
   - 메뉴 막대 아이콘(또는 보드 우측 상단 `⚙ 설정`) → **알림 필터 → 멘션 키워드 설정...**에서 본인의 두레이 멘션 이름(예: `@홍길동, @닉네임`)을 입력해 저장하면 P1 `@멘션` 분류와 본문 하이라이트가 즉시 적용됩니다.

## 전용 보드 분할 레이아웃

| 누적 방 수 | 레이아웃 | 비고 |
|-----------|----------|------|
| **0방** | 대기 화면 | 현재 시각·날짜·감시/일시정지 상태 표시 |
| **1방** | 전체 1칸 대형 카드 | `30pt` 제목 / `22pt` 본문 (최대 3메시지) |
| **2방** | 좌/우 2분할 | 우선순위·최신순 좌측 배치 |
| **3방** | 좌측 대형 1칸 + 우측 상/하 2분할 | 최우선 카드 좌측 강조 |
| **4방** | 2×2 격자 | 좌상단부터 우선순위·최신순 |
| **5방** | 상단 2칸 + 하단 3칸 | 빈 칸 없이 5분할 |
| **6방** | 3×2 격자 | 균등 6분할 |
| **7방 이상** | 3열 스크롤 격자 | 최대 30방 보관, 상단 자동 스크롤 |

## 상호작용 및 조작

- **카드 본문 좌클릭**: 해당 Dooray Messenger 대화방으로 바로 이동 후 카드 닫기
- **첨부 블록(`↗`) 클릭**: `http`/`https` 연결 링크가 있는 경우 기본 브라우저에서 바로 열기
- **카드 하단 `🔕 숨기기` / `숨김`**: 해당 방을 뮤트 목록에 추가하고 보드에서 숨김 (`⚙ 설정 → 숨긴 방 관리`에서 해제 가능)
- **카드 하단 `✕ 닫기` / `✕` (또는 우클릭)**: 두레이를 열지 않고 카드만 닫기
- **보드 상단 `🖥 <모니터명> ▾`**: 연결된 모니터 전환 또는 `모니터 이름 직접 입력...`
- **보드 상단 `⚙ 설정`**: 일시정지(보드 헤더 `⏸ 일시정지됨` 표시), 알림 필터, 멘션 키워드 설정, 숨긴 방 관리, 표시 방식(전용 보드 / 배너) 변경
- **보드 상단 `모두 지우기`**: 현재 표시 중인 모든 카드를 비우고 대기 화면으로 복귀

## CLI 옵션

```bash
# 버전 및 도움말
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --version
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --help

# 테스트 알림 전송
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard \
  --send-test --title "이디자인" --body "오후 3시 리뷰 확인 부탁드립니다" --channel-id "demo-dm"

# 첨부 미리보기 + 링크 카드 테스트
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard \
  --send-test --title "Dooray! News" --body "Comment @김개발" \
  --attachment-title "플랫폼개발팀/412: 릴리즈 체크리스트" \
  --attachment-text "@김개발 테스트 시나리오 확인했습니다." \
  --attachment-color "#6a7dd0" \
  --attachment-link "https://example.dooray.com/project/tasks/412" \
  --channel-id "demo-news"

# 봇 채널 최신 첨부 블록 조회 테스트 (Dooray Messenger 로그인 필요)
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --probe-enrich <channelId>

# 보드 비우기 / 읽음 동기화 시뮬레이션 / 대상 모니터 임시 지정
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --clear
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --simulate-read-channel "demo-dm"
/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --display "DELL U2723QE"
```

## 팁: 기본 모니터 배너 끄고 전용 보드에만 띄우기

macOS **시스템 설정 → 알림 → Dooray Messenger**에서 아래처럼 설정하면 작업 중인 기본 모니터에는 배너가 뜨지 않고 `DoorayBoard`에서만 알림을 받을 수 있습니다.

- **알림 허용**: 켜기
- **알림 스타일**: **없음**
- **알림 센터에 표시**: **켜기** (`usernoted` DB에 알림이 기록되어야 `DoorayBoard`가 감지합니다)

## 개인정보 보호 및 보안 원칙

- macOS 알림 DB(`usernoted`)는 **읽기 전용(`SQLITE_OPEN_READONLY`)**으로만 접근하며 절대 수정하지 않습니다.
- Dooray `Cookies` SQLite DB는 디스크에 임시 파일을 생성하지 않고 **인메모리 SQLite 백업(`:memory:`)**으로만 읽으며, `SESSION` 쿠키 값은 로그·디스크·외부에 절대 기록하거나 전송하지 않습니다(소속 Dooray 테넌트 API 호출에만 사용).
- 모든 설정과 채널 매핑 캐시는 로컬 `UserDefaults` (`io.github.ddangjin.dooray-board`)에만 저장됩니다.

## 프로젝트 구조 & 제거

| 항목 | 경로 | 역할 |
|------|------|------|
| 소스 코드 | [`Sources/main.swift`](Sources/main.swift) | AppKit + Foundation + SQLite3 단일 파일 구현 (외부 의존성 없음) |
| 빌드 스크립트 | [`build.sh`](build.sh) | `swiftc -O` 컴파일, `/Applications/DoorayBoard.app` 번들 생성 및 서명 |
| 서명 인증서 생성 | [`setup-signing-cert.sh`](setup-signing-cert.sh) | 로컬 서명 인증서(`DoorayBoard Local Signer`) 1회 생성 |
| LaunchAgent 설치 | [`install-launchagent.sh`](install-launchagent.sh) | `~/Library/LaunchAgents/io.github.ddangjin.dooray-board.plist` 등록 및 시작 |
| 제거 스크립트 | [`uninstall.sh`](uninstall.sh) | LaunchAgent 중지/삭제 및 `/Applications/DoorayBoard.app` 제거 |
| 실행 로그 | `~/Library/Logs/dooray-board.log` | 표준 출력·에러 로그 (5MB 초과 시 시작 시 자동 정리) |

```bash
# 실시간 로그 확인
tail -f ~/Library/Logs/dooray-board.log

# 완전 제거
./uninstall.sh
```

## License

[MIT License](LICENSE) © 2026 DdangJin
