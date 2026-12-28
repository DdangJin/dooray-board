# DoorayBoard 아키텍처 & 보안 모델

DoorayBoard는 외부 패키지 의존성(`.package(` 금지) 없이 `Foundation` + `AppKit` + `Carbon` + `SQLite3`만으로 구성된 제로 디펜던시 모듈형 SwiftPM 앱([`Package.swift`](../Package.swift) · [`Sources/`](../Sources))입니다.

## 0. SwiftPM 모듈 구성 (`Sources/`)

| 타깃 | 파일 | 역할 |
|---|---|---|
| **`DoorayBoardCore`** *(순수 Foundation)* | [`DomainModels.swift`](../Sources/DoorayBoardCore/DomainModels.swift), [`SettingsSchema.swift`](../Sources/DoorayBoardCore/SettingsSchema.swift), [`Ports.swift`](../Sources/DoorayBoardCore/Ports.swift), [`RoomReadSync.swift`](../Sources/DoorayBoardCore/RoomReadSync.swift), [`ParsingAndClassification.swift`](../Sources/DoorayBoardCore/ParsingAndClassification.swift), [`TriageAndSummary.swift`](../Sources/DoorayBoardCore/TriageAndSummary.swift), [`LoginItemPolicy.swift`](../Sources/DoorayBoardCore/LoginItemPolicy.swift), [`AppUpdatePolicy.swift`](../Sources/DoorayBoardCore/AppUpdatePolicy.swift), [`BoardEngineContract.swift`](../Sources/DoorayBoardCore/BoardEngineContract.swift), [`BoardEngine.swift`](../Sources/DoorayBoardCore/BoardEngine.swift) ([`+Snooze`](../Sources/DoorayBoardCore/BoardEngine+Snooze.swift), [`+Enrichment`](../Sources/DoorayBoardCore/BoardEngine+Enrichment.swift), [`+ReadSyncAndFilter`](../Sources/DoorayBoardCore/BoardEngine+ReadSyncAndFilter.swift), [`+Lifecycle`](../Sources/DoorayBoardCore/BoardEngine+Lifecycle.swift), [`+Helpers`](../Sources/DoorayBoardCore/BoardEngine+Helpers.swift)) | 도메인 모델(`ChannelCard`, `SnoozedCard`, `PriorityTier`), 설정 스키마(`SettingsSnapshot`), 스와이프/요약/로그인/업데이트 정책, 포트 프로토콜, 멘션/발신자/웹훅 파서·분류기, `BoardEngine` 상태 머신(`AppKit`·`RunLoop`·전역 상태 비의존) |
| **`DoorayBoardAdapters`** *(OS/I/O 어댑터)* | [`SystemClock.swift`](../Sources/DoorayBoardAdapters/SystemClock.swift), [`StatSnapshot.swift`](../Sources/DoorayBoardAdapters/StatSnapshot.swift), [`SystemLoad.swift`](../Sources/DoorayBoardAdapters/SystemLoad.swift), [`ReadOnlySQLiteProbe.swift`](../Sources/DoorayBoardAdapters/ReadOnlySQLiteProbe.swift), [`UserDefaultsSettingsStore.swift`](../Sources/DoorayBoardAdapters/UserDefaultsSettingsStore.swift), [`UserNotedWatcher.swift`](../Sources/DoorayBoardAdapters/UserNotedWatcher.swift), [`DoorayLogWatcher.swift`](../Sources/DoorayBoardAdapters/DoorayLogWatcher.swift), [`RoomReadSynchronizer.swift`](../Sources/DoorayBoardAdapters/RoomReadSynchronizer.swift), [`DoorayDeepLinkResolver.swift`](../Sources/DoorayBoardAdapters/DoorayDeepLinkResolver.swift), [`FocusModeWatcher.swift`](../Sources/DoorayBoardAdapters/FocusModeWatcher.swift), [`GlobalHotKeyManager.swift`](../Sources/DoorayBoardAdapters/GlobalHotKeyManager.swift), [`DoorayAttachmentEnricher.swift`](../Sources/DoorayBoardAdapters/DoorayAttachmentEnricher.swift), [`DoorayThreadReplyWatcher.swift`](../Sources/DoorayBoardAdapters/DoorayThreadReplyWatcher.swift), [`AppleIntelligenceSummarizer.swift`](../Sources/DoorayBoardAdapters/AppleIntelligenceSummarizer.swift), [`ServiceManagementLoginItemManager.swift`](../Sources/DoorayBoardAdapters/ServiceManagementLoginItemManager.swift), [`GitHubReleaseUpdater.swift`](../Sources/DoorayBoardAdapters/GitHubReleaseUpdater.swift), [`MacWorkspaceAdapter.swift`](../Sources/DoorayBoardAdapters/MacWorkspaceAdapter.swift) | `usernoted` 읽기 전용 SQLite 워처, Dooray 로그 읽음/전환 동기화 워처, 알림 끈 방 글타래 감시(`DoorayThreadReplyWatcher`), `config.json` 딥링크 리졸버, 집중 모드 워처, Carbon 단축키, `:memory:` 쿠키 + WAPI 첨부·로그 조회기(`ChannelLogsFetching`), 온디바이스 AI 요약기(`FoundationModels`), `SMAppService.mainApp` 로그인 항목 관리자, `GitHubReleaseUpdater`, `os.Logger` + `SESSION=` 마스킹 로거, `UserDefaults` 저장소, macOS 작업 공간 어댑터 |
| **`DoorayBoardUI`** *(AppKit HUD & 프레젠터)* | [`DesignTokens.swift`](../Sources/DoorayBoardUI/DesignTokens.swift), [`AppKitBridge.swift`](../Sources/DoorayBoardUI/AppKitBridge.swift), [`BoardPresenterContract.swift`](../Sources/DoorayBoardUI/BoardPresenterContract.swift), [`Presenters.swift`](../Sources/DoorayBoardUI/Presenters.swift), [`StatusIconPresenter.swift`](../Sources/DoorayBoardUI/StatusIconPresenter.swift), [`InteractiveControls.swift`](../Sources/DoorayBoardUI/InteractiveControls.swift), [`BannerCardView.swift`](../Sources/DoorayBoardUI/BannerCardView.swift), [`BannerPanel.swift`](../Sources/DoorayBoardUI/BannerPanel.swift), [`BoardCardView.swift`](../Sources/DoorayBoardUI/BoardCardView.swift), [`BoardHeaderView.swift`](../Sources/DoorayBoardUI/BoardHeaderView.swift), [`BoardStandbyView.swift`](../Sources/DoorayBoardUI/BoardStandbyView.swift), [`BotTickerBarView.swift`](../Sources/DoorayBoardUI/BotTickerBarView.swift), [`DedicatedBoardPanel.swift`](../Sources/DoorayBoardUI/DedicatedBoardPanel.swift), [`QuickControlPanel.swift`](../Sources/DoorayBoardUI/QuickControlPanel.swift), [`SettingsWindowController.swift`](../Sources/DoorayBoardUI/SettingsWindowController.swift), [`OverlayCoordinator.swift`](../Sources/DoorayBoardUI/OverlayCoordinator.swift), [`AppSessionCoordinator.swift`](../Sources/DoorayBoardUI/AppSessionCoordinator.swift), [`+ControlSurfaces`](../Sources/DoorayBoardUI/AppSessionCoordinator+ControlSurfaces.swift) | 프레젠터 상태 매핑, 포커스 비탈취 `NonActivatingOverlayPanel`, 배너·전용 보드·빠른 제어·설정 창 뷰/패널, `OverlayCoordinator` 이펙트 실행기, `AppSessionCoordinator` 세션 배선 및 단일 컨트롤 팩토리 (`DoorayBoardAdapters`·`SQLite3` 비의존) |
| **`DoorayBoard`** *(실행 타깃)* | [`CLIOptions.swift`](../Sources/DoorayBoard/CLIOptions.swift), [`SingleInstanceLock.swift`](../Sources/DoorayBoard/SingleInstanceLock.swift), [`AppDelegate.swift`](../Sources/DoorayBoard/AppDelegate.swift) ([`+Menu`](../Sources/DoorayBoard/AppDelegate+Menu.swift), [`+Actions`](../Sources/DoorayBoard/AppDelegate+Actions.swift)), [`DoorayBoardMain.swift`](../Sources/DoorayBoard/DoorayBoardMain.swift) | CLI 인자 파서(`CLIParser`), POSIX 단일 인스턴스 락(`SingleInstanceLock`), `SIGTERM`/`SIGINT` 처리, 메뉴 막대/시스템 옵저버/앱 조립 루트(`AppDelegate`) |
| **`DoorayBoardScreenshots`** *(보조 실행 타깃)* | [`DoorayBoardScreenshotsMain.swift`](../Sources/DoorayBoardScreenshots/DoorayBoardScreenshotsMain.swift) | 합성 데이터로 보드 4종과 배너 2종(작업 화면·펼친 묶음)을 렌더링하고 `AppIcon.iconset`을 생성하는 도구 |

---

## 1. 전체 데이터 흐름

```mermaid
flowchart LR
    UN["macOS usernoted DB<br/>(db2/db · 읽기 전용)"] -->|"kqueue + 완화 폴링"| UNW["UserNotedWatcher<br/>(DoorayBoardAdapters)"]
    DL["Dooray Messenger<br/>log.log + YYYY-MM-DD.log"] -->|"inode/offset tail 감시"| DLW["DoorayLogWatcher<br/>(DoorayBoardAdapters)"]
    DND["macOS DoNotDisturb<br/>Assertions.json (읽기 전용)"] -->|"kqueue 감시"| FMW["FocusModeWatcher<br/>(DoorayBoardAdapters)"]
    DC["Dooray Cookies + config.json<br/>(인메모리 SQLite :memory:)"] -->|"WAPI /channel · WebSocket 인증"| ENR["DoorayAttachmentEnricher<br/>+ ThreadReplyWatcher"]
    WS["ThreadSocket"] -->|"글타래 생성·답글·본인 읽음 순번"| ENR
    ENR -->|"연결·일반 대화방 읽음"| RRS["RoomReadSynchronizer<br/>(DoorayBoardAdapters)"]
    RRS -->|"서버가 확인한 제목·ID·읽음"| DLW

    UNW -->|"NotificationFeedEvent"| COORD["AppSessionCoordinator<br/>(DoorayBoardUI)"]
    DLW -->|"ReadSyncEvent"| COORD
    FMW -->|"집중 모드 상태"| COORD
    HK["GlobalHotKeyManager<br/>(Carbon ⌃⌥⌘B/P/C/Z/O)"] -->|"HotKeyAction"| COORD
    ENR -->|"첨부 보강 & 글타래 답글"| COORD
    COORD --> ENG["BoardEngine<br/>(DoorayBoardCore)"]

    ENG -->|"[BoardEffect]"| OC["OverlayCoordinator<br/>(DoorayBoardUI)"]
    OC -->|"전용 보드 모드"| BP["DedicatedBoardPanel<br/>(NSPanel · nonactivatingPanel)"]
    OC -->|"배너 모드"| TP["BannerPanel<br/>(NSPanel · nonactivatingPanel)"]
```

---

## 2. 핵심 모듈 역할

### ① `UserNotedWatcher` (신규 알림 감지)
- **엄격 읽기 전용 감시**: `~/Library/Group Containers/group.com.apple.usernoted/db2/db`를 `SQLITE_OPEN_READONLY`로만 열고 쿼리 직후 닫습니다.
- **이벤트 기반 + 적응형 백업 폴링**: `db2/`·`db-wal` `kqueue` 감시(60ms 버스트 디바운스, `.delete`/`.revoke`/`.rename` 재오픈 시 타이머 완화 재조정)와 `stat` 백업 폴링(`15.0s`/`30.0s` 저전력/잠자기 중단)을 병행하며, 조회 시작 시점까지의 새 알림을 순번대로 20건씩 모두 수집합니다. 최근 이력은 20건만 유지합니다.
- **커서 & 안전성**: 시작 시 `COALESCE(MAX(rec_id), 0)`로 커서를 잡고 제로 카피 바이너리 plist 파서로 `req.titl`/`subt`/`body`를 추출하며, `SQLITE_BUSY`/`LOCKED` 시 시그니처를 커밋하지 않고 재시도합니다. TCC 거부 시 우회하지 않고 3초 주기로 확인합니다.

### ② `DoorayLogWatcher` (읽음 동기화 & 유령 알림 차단)
- **제목으로 대화방 찾기**: 같은 조직에서 확인해 저장한 대화방 ID만 복원합니다. 최초 실행이나 조직 변경 전의 로그는 새 조직의 근거로 쓰지 않습니다.
  공백·조직 접두사·잘린 제목을 대조하되 여러 채널이 일치하면 제목만으로 링크나 읽음 대상을 고르지 않습니다.
- **읽음과 재로드 구분**: 시작 시 일별 로그와 현재 로그의 최근 재로드 기록을 대조해 5초 이내 처음 복원된 대화방은 읽음으로 보지 않습니다.
  `CountStore`의 미읽음 수가 0이 된 경우 1.2초, 재로드 중에는 3초 뒤에도 0일 때만 전체 읽음으로 처리합니다.
- **로그 교체**: 이전 파일에서 아직 읽지 않은 완전한 기록을 먼저 처리합니다. 두 파일에 걸쳐 끊긴 레코드는 합치지 않습니다.
  파일이 사라진 동안에는 이전 미읽음 수만으로 전체 읽음을 확정하지 않습니다.
- **읽음 기준 시각**: 읽음은 파일을 읽은 시점이 아니라 기록에 남은 시각을 기준으로 처리하며, 시각이 없는 기록에는 관측 시각을 씁니다.
  늦게 도착한 macOS 알림을 막는 1.5초 여유는 유지하고, 카드나 첨부 클릭만으로 알림을 미리 지우지는 않습니다.
- **메신저 로그가 없을 때**: Dooray Messenger 4.1.1부터 로그 파일을 쓰지 않습니다. `RoomReadSynchronizer`가 서버에서 일반 대화방의 제목·ID·읽음 상태를 가져옵니다.
  - WebSocket이 연결될 때마다 `/messenger/v1/api/channels`를 한 번 조회해 연결이 끊긴 동안의 읽음까지 맞춥니다. 이후에는 읽음 이벤트가 온 대화방만 조회합니다.
  - 덜 읽은 대화방은 첫 미읽음 메시지의 전송 시각보다 먼저 도착한 알림만 지웁니다. 그 시각을 알 수 없으면 순번 없는 알림은 남깁니다.
  - 조회에 실패하면 60초 뒤 목록을 다시 받습니다. 잠자기와 저전력 모드에서는 WebSocket과 함께 멈추고, 다시 연결되면 목록을 새로 받습니다.
- **제목으로 방을 정할 수 없는 알림**: 후보 방들의 최근 메시지를 조회해 본문·보낸 사람·시각이 알림과 일치하는 방을 찾습니다.
  - 제목이 같은 대화방이 여럿이면 그 방들이 후보입니다. 목록에 없는 제목이면 알림 전후 5초 안에 WebSocket으로 새 메시지가 온 방 중 제목이 없는 방들이 후보입니다.
  - 일치하는 방이 하나일 때만 알림에 방 ID와 메시지 순번을 붙입니다. 두 방에 같은 내용이 함께 왔거나 한 방이라도 조회하지 못하면 붙이지 않습니다.
  - 목록에 없는 제목은 알림 후 5초가 지나 후보가 모두 모인 뒤에 대조합니다. 그 사이 서버 연결이 끊겼다면 놓친 방이 있을 수 있어 대조하지 않습니다.
  - 찾지 못한 알림은 후보 방을 읽거나 서버에 다시 연결될 때 다시 대조합니다. 알림당 3번까지, 최근 40건만 기다립니다.

### ③ `DoorayAttachmentEnricher` & `DoorayThreadReplyWatcher` (첨부 보강 & 알림 끈 방 글타래)
- **조직 전환**: 대화방이나 멤버 ID가 같아도 이전 조직의 캐시·처리 중인 응답·재시도 대기 시간을 새 조직에 적용하지 않습니다.
- **첨부 중복 판정**: 본문이 비어 있거나 파일명과 같으면 `[사진] 파일명` 또는 `[파일] 파일명`으로 표시합니다. 별도 설명은 유지합니다.
  메시지 ID·순번과 파일명을 우선하며, 구별할 수 있는 단서가 부족한 첨부 후보가 여러 건이면 시각만으로 병합하지 않습니다.
- **스티커와 사진**: 같은 대화방의 최근 메시지 10건 중 5초 이내의 후보를 비교합니다. 양쪽에 발신자 이름이 있으면 이름이 다른 후보는 제외합니다.
  두 형식 모두 알림에 메시지 ID나 순번이 있으면 해당 메시지만 사용합니다. 이 단서가 없으면 스티커는 가장 가까운 후보 하나를, 사진은 파일명 등으로 구별할 수 있는 후보 하나를 사용합니다.
- **원본 요청**: 메시지에 적힌 URL을 따라가지 않고 숫자로 검증한 스티커 팩과 스티커 ID 또는 대화방과 파일 ID로 메신저 API 경로를 구성합니다.
  응답을 받은 뒤 크기와 이미지 형식을 검사하고 GIF 프레임을 변환하지 않은 채 보드와 배너에 전달합니다.
- **미리보기**: 수신·화면 표시와 분리한 직렬 큐에서 큰 정지 이미지를 방향과 비율을 유지해 최대 1,024 × 280픽셀로 축소합니다. 애니메이션은 원본 프레임을 사용합니다.
- **연속 수신**: 다운로드가 끝난 원본은 건당 16 MiB, 변환 중인 항목과 대기 항목을 합쳐 최대 8건·32 MiB까지 받습니다. 한도를 넘으면 대기하지 않고 미리보기만 생략해 알림 문구를 유지합니다.
- **채널 로그 캐시**: JSON 응답을 최대 40개 대화방, 합계 2 MiB까지 메모리에 보관하고 2.5초 뒤 만료합니다. 한도를 넘는 단일 응답은 조회 결과만 전달합니다.
- **`:memory:` 쿠키 + WAPI 첨부 보강**: `config.json` 기반 `apiHost`로 `Cookies`(+`-wal`) 변경을 감지할 때만 `sqlite3_backup_init`으로 `:memory:` 복제(900s 적중/30s 미적중/60s 거부 쿨다운 및 401/403 동일 시그니처 재클론 단락)해 `/messenger/v1/api/channel/<id>/logs`를 비동기 조회합니다. 인플라이트 병합, `purgeGeneration` 스테일 차단, `±120s` + 정규화 본문/발신자 매칭, `1.0s` 1회 재시도로 첨부 제목·본문·링크·색상·멘션 승격을 반영합니다.
  - 본문과 발신자가 같은 웹훅 알림이 짧은 시간에 밀려 들어오면 이전 알림에 연결하지 않은 기록부터 서버의 전송 순서대로 서식을 채웁니다. 미리보기에 넣지 않은 첨부 항목도 멘션 분류에는 사용합니다.
- **글타래 감지**: `ThreadSocket`은 글타래 생성·참여와 답글 이벤트에서 채널 ID를 얻습니다. 서버에 연결 유지용 `ping`만 보내고 읽음·접속 상태 변경을 요청하지 않습니다.
- **글타래 판정**: 알림 제목과 방문 기록은 후보를 찾는 데만 씁니다. 개별 채널에서 ID, `type: thread`, 부모 ID를 확인한 뒤 부모방 규칙을 적용합니다.
- **팔로우 판정**: 개별 조회 때마다 `members`에 본인 `memberId`가 있는지 확인합니다. 미참여 시 본인 ID가 명시된 직접 멘션만 허용하며, 이름 조회·누락 복구 중에 팔로우를 해제해도 표시 직전에 다시 판정합니다.
- **읽음과 복구**: 메뉴의 레드닷을 개별 답글 읽음으로 해석하지 않습니다. 본인 읽음 이벤트와 개별 채널의 `readSeq`를 사용합니다. 누락된 순번은 `/logs`로 최대 5개 대화방씩 보충합니다.
  - OS 알림의 서버 순번이 뒤늦게 확인되면 그사이 읽은 답글만 지웁니다. 더 최근 답글의 보류 시각과 사용자가 직접 선택한 다시 보기는 유지합니다.
- **반복 조회 제한**: 감시 시작 전의 답글로 확인한 과거 구간은 읽음 순번을 바꾸지 않고 건너뜁니다. 이후 누락은 1분부터 최대 15분 간격으로 재조회하며 새 답글은 바로 처리합니다.
- **망 단절**: 네트워크 연결 불가(`-1009`)가 발생하면 글타래 상세 조회를 60초간 보류합니다. WebSocket 인증 요청이 성공하면 즉시 재개합니다.
- **한계**: 최근 100건 밖의 답글이나 연결 단절 중에 생성돼 로컬 기록에 남지 않은 글타래는 복구되지 않을 수 있습니다.
- **부모방 상속**: `ChannelTitleMatcher.matchesRoomOrParent`로 부모 대화방의 숨김·일시 알림 끄기·VIP 규칙을 하위 글타래에 적용합니다.

#### 글타래 본문과 중복 알림

| 입력 | 표시할 본문을 정하는 시점 |
|---|---|
| 서버 상세·누락 복구 | 로그의 `type`으로 읽는 방법을 정합니다(아래 표). 본문을 꺼낸 뒤, 표시 이름으로 바꾸기 전에 멘션 ID를 찾습니다. |
| macOS 알림 | 메신저가 이미 읽을 수 있는 문구로 만들어 보내므로 첫 줄에서 발신자만 분리합니다. JSON이 있으면 사용자가 직접 쓴 글이므로 그대로 표시합니다. |

서버 로그는 Core의 `ServerLogContent`가 해석합니다. 사람과 봇도 JSON을 본문으로 보내므로 `text`의 모양으로 판단하지 않습니다.

| 로그 `type` | `text` | 처리 |
|---|---|---|
| `0` 글, `2` 봇, `4` 파일, `6` 명령 | 본문 | JSON이어도 그대로 표시 |
| `1` 시스템 기록 | 이벤트 JSON | 표시하지 않음 |
| `5` 스티커 | 스티커 정보 | `[스티커]` |
| `9` 전달 | `{"channelTitle","log"}` | 안의 `log`를 같은 규칙으로 해석. 다른 대화방에서 온 멘션은 직접 멘션으로 보지 않음 |
| `10` 답장 | `{"type","text"}` | 안쪽 `type`으로 해석. 파일은 바깥 로그의 `file`을 사용 |
| 그 밖의 값, 풀 수 없는 `9`·`10` | JSON | `지원하지 않는 형식의 메시지`로 표시하고 `messageAnomaly` 기록 |

표시와 요약에는 `cleanBody`를 사용합니다. 서버 답글만 있으면 `body`에 서버 전송 문자열을 유지합니다.
macOS 알림과 합치면 수신 순서와 관계없이 macOS 원문을 보존해 재분류할 때 발신자가 본문에 다시 붙지 않도록 합니다.
표시 본문이 비어도 원문으로 대체하지 않습니다.

`deliverySelection`은 순번·로그 ID가 충돌하는 메시지를 합치지 않습니다. 식별 정보가 부족할 때만 대화방·발신자·본문과 5초 이내 수신 시각을 대조합니다.
사진·파일 안내 문구는 양쪽에서 한 건으로 특정할 수 있어야 합니다. 병합 후보와 진단 사유는 같은 순회에서 구합니다.

| 병합할 정보 | 유지 기준 |
|---|---|
| 알림 ID와 시각 | 먼저 받은 알림 기준. 보강이나 재수신으로 배너와 소리를 다시 내지 않음 |
| 표시 본문·발신자 | 서버 답글을 우선하며, 확인한 파일명을 일반 안내 문구로 덮지 않음 |
| 첨부 | 제목·링크·미리보기를 항목별로 보완 |
| 읽음 | 최근 기록과 별도로 읽은 알림 ID를 관리합니다. 최근 기록과 일치한 중복 수신만 자동 재표시를 막고 직접 다시 보기는 허용합니다. |

`messageAnomaly`는 해석을 건너뛴 형식과 병합하지 않은 유사 후보만 진단합니다. 진단은 병합 여부를 바꾸지 않습니다.
수신 경로별로 사유 코드만 집계하고 횟수가 두 배가 될 때 기록합니다. [진단 코드 해석](USAGE.md#6-로그-확인--문제-해결)

### ④ `NotificationClassifier`, `FocusModeWatcher`, `GlobalHotKeyManager` & `BoardEngine`
같은 이름의 대화방 중 하나만 숨기거나 일시적으로 알림을 끌 때는 확인된 대화방 ID와 만료 시각으로 구분합니다.
이 개별 규칙에는 대화방 이름·메시지 본문·조직 도메인을 저장하지 않습니다.

| 우선순위 | 조건 | 보드/배너 표현 |
|---|---|---|
| **P1 `@멘션`** | 서버가 확인한 본인 직접 멘션 또는 본문·첨부(`extraSearchableText` 포함)의 `mentionKeywords`·`@Channel`·`@All` 설정 일치 | 주황색 테두리 · 좌측 3.5pt 강조선 · `@멘션` 배지 · 펄스 애니메이션 |
| **P1 `DM`** | 봇 패턴이 아니면서 유효한 발신자 접두어가 없는 1:1 메시지 | 파란색 테두리 · 좌측 3.5pt 강조선 · `DM` 배지 · 펄스 애니메이션 |
| **P2 `그룹`** | 유효 발신자(`"보낸사람: "`, 내부 `/` 포함), 그룹/글타래/기술 토큰 방, 웹훅 발신자 메시지 | 기본 카드 톤 · 발신자 색상 구분 · 시간 경과 시 시각 감쇠 |
| **P3 `BOT`** | `Dooray! News`, `Dooray!` 접두, 알람/크로스룸 브로드캐스트 봇 (`300s` 반복 시 `×N` 병합) | 미고정 시 하단 `BOT N건` 요약 바로 분리 (`isPinned` 시 상단 유지) |

- **온디바이스 AI 요약 (`AppleIntelligenceSummarizer`)**: `#if canImport(FoundationModels)` + `#available(macOS 26.0, *)`로 격리된 `P1 > P2 > P3` 단일 큐(`4.0s` 디바운스, 15s 비차단 타임아웃 `TimeoutRaceState`, 저전력/스로틀 시 shimmer 루프 억제, 콤팩트 재시도)로 1줄 요약과 행동 태그(`summaryActionTag`)를 생성합니다.
  - 같은 길이의 본문이나 첨부가 바뀌어도 새 요약을 요청합니다. 새 결과가 올 때까지 기존 요약은 유지하되, 이전 요청에서 늦게 도착한 결과는 반영하지 않습니다.
  - 시간 초과로 실패한 보드 요약은 `BoardEngine`이 60초 뒤 한 번만 다시 요청합니다. 다른 실패나 두 번째 시간 초과는 내용이 바뀔 때까지 다시 시도하지 않습니다.
- **필터·제외·VIP·프라이버시·캐치업 & CLI 원격 제어**: 3단 필터(`.priorityAll`/`.humanOnly`/`.dmAndMentionOnly`), 전 경로 `mutedKeywords` 필터(VIP 예외), 부모방 상속 VIP/숨김/일시숨김, 전 표면 프라이버시 마스킹, `QuietHoursOption.custom`(주말 `00:00` 경계 전환 포함), 일시정지 `pausedArrivals` 버퍼(최대 50건)와 캐치업 요약, `--pause`/`--resume`/`--hide`/`--show`/`--privacy`/`--subtitle`/`--dry-run` 및 확장 `--status --json` 진단을 지원합니다.
- **집중 모드 · 단축키 · 보류/되돌리기**: `FocusModeWatcher`는 `Assertions.json`을 읽기 전용 `kqueue` 감시(`setSyncEnabled` 동기화)하고, `GlobalHotKeyManager`는 Carbon `RegisterEventHotKey`로 `⌃⌥⌘B/P/C/Z/O`를 등록합니다. 카드 보류(`snoozedCards`)·되돌리기 이력(최대 15건)은 표시 방식(`dedicatedBoard` ↔ `banner`) 전환 시에도 보존됩니다.

---

### 배너 전체 가리기와 복원

`BoardSnapshot.isBannerStackHidden`은 배너 모드의 세션 상태입니다. `dismissAllBanners`로 화면의 패널만 닫고 `bannerNotifications`는 유지합니다.
따로 사본을 두지 않으므로 가린 동안에도 읽음·삭제·필터·보류 만료가 반영됩니다. 처리 건수는 가리기 자체로 늘지 않습니다.

| 입력 | 가린 상태에서의 처리 |
|---|---|
| 새 수신(`delivery`) | 중복·읽음·제외 검사를 통과한 실제 새 메시지가 최종 목록에 남으면 복원합니다. 같은 대화방의 추가 메시지도 포함합니다. |
| 보강(`enrichment`)·설정 변경·테스트 알림 | 배너를 다시 띄우지 않습니다. 최근 이력에만 남은 읽은 알림의 중복 수신도 복원 사유가 아닙니다. |
| 수동 복원·다시 보기(`replay`) | `가린 배너 다시 보기`는 현재 목록만 표시합니다. 최근 알림이나 일시정지 수신분을 명시적으로 다시 볼 때는 수락한 항목이 있어야 복원합니다. |
| 화면 잠금·전체 지우기·전용 보드 전환 | 가림 상태를 해제합니다. 전용 보드로 전환하면 남은 알림을 카드로 이관합니다. |

복원은 대화방별 묶기와 우선순위에 따른 최대 4개 선정을 마친 뒤 한 번만 실행합니다. 기존 알림의 소리·첨부 요청·이력 추가는 반복하지 않습니다.

## 3. 포커스 비탈취, Calm UX & UI 불변 규칙

- **절대 포커스 비탈취**: `DedicatedBoardPanel`, `BannerPanel`, `QuickControlPanel` 모두 `NonActivatingOverlayPanel`(`.borderless`, `.nonactivatingPanel`, `canBecomeKey/Main = false`, `orderFrontRegardless()`)과 `.darkAqua` 외관을 사용하며 `makeKeyAndOrderFront` 및 UI 타깃 내 `NSApp.activate`를 금지합니다.
- **제로 티어다운 렌더링 & 일관된 컨트롤 표면**: `BoardCardView`(동적 제목 조회·우선순위/시간대 포함 `MessageTextCacheKey`), `BannerPanel`(`subtitle != nil` 시에도 `글타래` 배지 유지, GPU 2pt 진행률 바), `QuickControlPanel`(영속 글래스 표면, 20건 최근 서랍, `wasPressed` 타일 가드, 스크롤 높이 재측정), `SettingsWindowController`(`.preference` 4탭, 탭 1 프라이버시·탭 2 `bell.slash.fill`·VIP 멱등 추가)가 [`AppSessionCoordinator+ControlSurfaces.swift`](../Sources/DoorayBoardUI/AppSessionCoordinator+ControlSurfaces.swift) 단일 팩토리로 배선됩니다.
- **손쉬운 사용, 화면 공유 보호 & 프로세스 수명**: `Reduce Motion`, `Increase Contrast`, `Reduce Transparency`, `Differentiate Without Color`, `VoiceOver`(장식 아이콘 제외·8종 카드 액션·`SegmentItemView.accessibilityHelp`)를 실시간 준수합니다. 화면 잠금 시 즉시 숨기고 화면 공유 보호 시 창 공유 제한과 프라이버시 모드의 내용 가림을 함께 적용하며, `/tmp/dooray-board-<uid>.lock`(`O_NOFOLLOW | 0o600`) 및 `-psn_*` 무시를 유지합니다.

---

## 4. 개인정보 보호 및 보안 보장

앱의 진단 로그는 `LoggerPort` → `LogEvent` → `ConsoleLogger`를 거칩니다. 시각·모듈·심각도·이벤트명을 고정하고, 글타래는 `threadId`와 `seq`로 연결합니다.
로컬 파일은 소유자만 읽고 쓸 수 있게 열며(`0600`), macOS 통합 로그에는 글타래·채널 ID를 보내지 않습니다. 사용자 입력, 대화 제목과 본문, 오류 원문은 진단 필드로 받지 않습니다.

[작업별 메모리 로그](USAGE.md#작업별-메모리-로그)는 작업 종류, PID, 구간 번호와 수치만 기록합니다.
최대 32개 작업이 하나의 표본 수집 타이머를 공유합니다. 60초가 지난 구간은 계측만 종료하고 마지막 구간이 끝나면 타이머를 해제합니다.
화면이 켜진 동안 작업 사이에는 별도로 5초마다 프로세스 메모리를 확인합니다. 화면 절전 시 이 측정을 중단하고 복귀 시 기준값을 다시 설정합니다.
Instruments에는 같은 구간을 고유한 signpost ID로 구분해 작업 종류와 구간 번호만 전달합니다.
요약 대기열에는 표시 범위와 관계없이 보관한 메시지에서 선택한 최대 6건만 넣습니다. 미리보기 이미지 바이트는 제외하고 원본 카드의 우선순위와 축약 요청의 첨부 포함 조건은 유지합니다.
요약 대상과 캐시 키는 같은 텍스트 기준으로 정하므로 이미지가 나중에 도착해도 대상 메시지는 바뀌지 않습니다.
입력 준비와 Apple Intelligence의 세션 생성·사전 준비·응답 요청을 구분합니다.
보드를 열거나 닫을 때와 전체 화면·창 모드 전환 직후 약 10초간 같은 타이머로 앱의 그래픽 메모리도 읽습니다.
보드 위치·크기·화면 배율이 바뀌면 이전 측정을 중단하고 재배치 직후부터 다시 측정합니다. 같은 배치의 반복 알림은 측정 시간을 연장하지 않습니다.
전환 후 30초 시점의 비교값은 별도로 한 번만 측정합니다.
전환 방향과 픽셀 크기를 기록하며 화면 내용은 캡처하지 않습니다.
닫을 때 카드와 화면 데이터 참조를 제거하고, 패널과 카드 뷰는 약한 참조로만 추적해 남은 개수를 기록합니다.
이미지나 프롬프트, 대화방 식별자는 메모리 로그에 넣지 않습니다.

> [!IMPORTANT]
> 1. **임시 파일 미생성 & 쿠키 비노출**: Dooray `Cookies` DB는 `sqlite3_backup_init`으로 `:memory:`에 복제해 읽기 전용으로만 조회하며, `SESSION` 값은 디스크·로그·`UserDefaults` 어디에도 남기지 않습니다.
> 2. **안전한 딥링크 & 첨부 URL 검증**: `DoorayDeepLinkResolver` / `DeepLinkValidator`는 `config.json`에서 테넌트 도메인을 동적으로 읽고 `channelId`·`memberId`가 엄격한 ASCII 숫자일 때만 `dooray-messenger-pubo://` 링크를 생성하며, 첨부 링크는 `http`/`https`와 유효 호스트만 허용합니다.
> 3. **TCC 우회 없음**: macOS 전체 디스크 접근 권한이 없으면 우회하지 않고 `⚠️ 권한 필요` 상태로 대기하며 3초마다 안전하게 재확인합니다.
