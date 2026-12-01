# DoorayBoard 아키텍처 & 보안 모델

DoorayBoard는 외부 패키지 의존성 없이 `AppKit` + `Foundation` + `SQLite3`만으로 구성된 단일 파일 Swift 앱([`Sources/main.swift`](../Sources/main.swift))입니다.

---

## 1. 전체 데이터 흐름

```mermaid
flowchart LR
    UN["macOS usernoted DB<br/>(db2/db · 읽기 전용)"] -->|"kqueue + 0.5s stat 폴링"| UNW["UserNotedWatcher"]
    DL["Dooray Messenger<br/>log.log + YYYY-MM-DD.log"] -->|"inode/offset tail 감시"| DLW["DoorayLogWatcher"]
    DC["Dooray Cookies + config.json<br/>(인메모리 SQLite :memory:)"] -->|"WAPI /channel/{id}/logs"| ENR["DoorayAttachmentEnricher"]

    UNW -->|"신규 알림 (최대 20건/배치)"| APP["AppDelegate"]
    DLW -->|"channelId 매핑 · 읽음 동기화 · 지연 필터"| APP
    ENR -->|"첨부 title/text/color/link + 멘션 승격"| TM["ToastManager"]
    APP --> TM

    TM -->|"대화방별 병합 · 우선순위 정렬"| BP["DedicatedBoardPanel<br/>(NSPanel · nonactivatingPanel)"]
    TM -->|"배너 모드"| TP["ToastPanel<br/>(NSPanel · nonactivatingPanel)"]
```

---

## 2. 핵심 모듈 역할

### ① `UserNotedWatcher` (신규 알림 감지)
- `~/Library/Group Containers/group.com.apple.usernoted/db2/db`를 반드시 `SQLITE_OPEN_READONLY`로만 열고 쿼리 직후 닫습니다.
- 디렉터리 `kqueue` 감시 + 0.5초 `stat(db, db-wal)` `(mtime, size, inode)` 비교를 병행합니다.
- SQLite `BUSY`/`LOCKED` 발생 시 시그니처를 커밋하지 않고 다음 주기에 안전하게 재시도하며, 시작 시점 `COALESCE(MAX(rec_id), 0)` 이후 행만 읽어 과거 알림이 쏟아지지 않습니다.
- `record.data` 바이너리 plist에서 `req.titl`, `req.subt`, `req.body`를 파싱합니다.

### ② `DoorayLogWatcher` (읽음 동기화 & 유령 알림 차단)
- `~/Library/Logs/Dooray Messenger/log.log`와 최신 일별 로테이션 로그(`YYYY-MM-DD.log`)를 읽어 `제목 ↔ channelId` 매핑을 구축하고 `UserDefaults`에 캐시합니다(메모리·디스크 증가 방지를 위해 `titleToChannelId`는 최대 500개, `lastReadAtByChannel`은 200개 초과 시 12시간 경과 항목을 정리).
- raw `Data` 버퍼(`partialDataBuffer`)에서 줄바꿈 바이트(`0x0A`) 단위로 자른 뒤 UTF-8 디코딩해 멀티바이트 한글 경계 깨짐을 방지합니다.
- `TenantDataStore.data :: Set`과 `CountStore.data :: Set`의 2줄 레코드를 추적해 방 진입, 미읽음 감소, 전체 미읽음 `0`건 도달 시 보드 카드를 자동 닫습니다.
- 방별 `lastReadAt`과 `lastAllReadAt`을 기록해 이미 읽은 뒤 늦게 flush된 macOS 알림은 `1.5s` 창 안에서 걸러냅니다.

### ③ `DoorayAttachmentEnricher` (첨부 블록 보강)
- `Dooray! News` 및 봇/웹훅성 대화방(`NotificationClassifier.isBotLike`)에 대해 `channelId`가 확보되면 Dooray Messenger의 로컬 `Cookies` SQLite DB에서 `SESSION` 쿠키를 읽어 `/messenger/v1/api/channel/<channelId>/logs?limit=10`를 호출합니다 (`dmAndMentionOnly` 필터 모드에서도 모든 봇 채널의 첨부 내 `@멘션`을 검사해 승격하며, `inFlightIds`로 동일 메시지 ID 중복 조회를 차단합니다).
- `sentAt`(±120초)과 정규화된 텍스트(`DoorayTextNormalizer.normalizeMentions`)로 매칭하며, 첫 조회에서 아직 반영 전이면 1.0초 후 1회 재시도합니다.
- 추출한 `attachments[0]`의 `title`, `text`(또는 `fields` 배열 합성), `titleLink`, `color`를 카드/배너에 반영하고, 첨부 텍스트에 본인 멘션 키워드가 포함되어 있으면 P1 `@멘션`으로 승격합니다.

### ④ `NotificationClassifier` & 카드 상태 관리
우선순위는 **`📌 고정 카드` 우선 → `@멘션` (P1) < `1:1 DM` (P1) < `그룹` (P2) < `BOT` (P3)** 순으로 정렬됩니다.

| 우선순위 | 조건 | 보드/배너 표현 |
|---|---|---|
| **P1 `@멘션`** | 본문 또는 첨부에 사용자 지정 `mentionKeywords` 또는 `@Channel`/`@All`(옵션) 포함 | 주황색 테두리 · `@멘션` 배지 · 펄스 애니메이션 · 키워드 주황 강조 |
| **P1 `DM`** | 봇 패턴이 아니면서 `"보낸사람: "` 접두어가 없는 1:1 메시지 | 파란색 테두리 · `DM` 배지 · 펄스 애니메이션 |
| **P2 `그룹`** | 봇이 아니면서 `"보낸사람: "` 접두어가 있는 그룹 대화방 메시지 | 기본 카드 톤 · 발신자 색상 분리 |
| **P3 `BOT`** | `Dooray! News`, 봇/알람/웹훅 발신자 또는 모니터링 제목 패턴 | 미고정 시 하단 `BOT N건` 요약 바로 분리 (`isPinned` 시 메인 영역 상단 유지) |

- **카드 되돌리기 이력(`dismissedHistory`)**: 닫히거나 정리된 카드는 최대 15건까지 보관해 `↩ 방금 닫은 카드 되돌리기` 및 `최근 닫은 알림`에서 복원할 수 있습니다.
- **표시 방식 전환(`switchDisplayStyle`)**: 전용 보드와 배너 모드를 오갈 때도 `boardGroups` 큐를 유지합니다.

---

## 3. 포커스 비탈취 & UI 불변 규칙

- `DedicatedBoardPanel`과 `ToastPanel` 모두 `NSPanel` (`.borderless`, `.nonactivatingPanel`, `canBecomeKey = false`, `canBecomeMain = false`)로 구현되어 `orderFrontRegardless()`로만 표시됩니다.
- 비활성 패널 위에서도 단일 클릭이 즉시 동작하도록 모든 커스텀 인터랙티브 뷰(`PillActionButton`, `ClickablePillView`, `ClickableAttachmentBox`, `BoardCardView`, `BotTickerBarView`, `ToastCardView`)가 `acceptsFirstMouse(for:) -> true`와 `mouseDown(with:)`를 구현합니다.
- `DedicatedBoardPanel`은 메뉴 막대 영역까지 포함해 디스플레이 전체를 덮기 위해 `screen.frame`을 사용하고, `ToastPanel`은 시스템 메뉴 막대를 피하기 위해 `screen.visibleFrame`을 사용합니다(`ToastPanel.update(with:)`는 `.bottomRight` 위치 시 하단 고정·상단 방향 확장 보정).
- 전용 보드는 `isBoardHidden`으로 1클릭 일시 숨김(메뉴 막대 미확인 카운트 유지), `dimStandbyMode`로 0건 대기 화면 야간 어둡기 조절, `activeScrollView`/`savedScrollY`로 알림 갱신 시 스크롤 위치 유지를 지원합니다.

---

## 4. 개인정보 보호 및 보안 보장

1. **임시 파일 미생성 & 쿠키 비노출**: Dooray `Cookies` DB는 `sqlite3_backup_init`으로 `:memory:`에 복제해 읽기 전용으로만 조회하며, `SESSION` 쿠키 값은 디스크·로그·`UserDefaults` 어디에도 남기지 않습니다.
2. **안전한 딥링크 검증**: `DoorayDeepLinkResolver`는 `config.json`에서 테넌트 도메인을 동적으로 읽고, `channelId`와 `memberId`가 엄격한 ASCII 숫자일 때만 `dooray-messenger-pubo://` URL을 생성합니다.
3. **첨부 URL 스킴 검증**: 첨부 링크(`titleLink`)는 `http` 또는 `https` 스킴과 유효한 호스트가 있을 때만 클릭 열기를 허용합니다.
4. **TCC 우회 없음**: macOS 전체 디스크 접근 권한이 없으면 우회하지 않고 `⚠️ 권한 필요` 상태로 대기하며 3초마다 안전하게 재확인합니다.
