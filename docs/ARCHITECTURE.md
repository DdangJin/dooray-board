# DoorayBoard 아키텍처 & 보안 모델

DoorayBoard는 외부 패키지 의존성(`.package(` 금지) 없이 `Foundation` + `AppKit` + `Carbon` + `SQLite3`만으로 구성된 제로 디펜던시 모듈형 SwiftPM 앱([`Package.swift`](../Package.swift) · [`Sources/`](../Sources))입니다.

## 0. SwiftPM 모듈 구성 (`Sources/`)

CI는 `test.sh`에서 지정한 테스트 타깃과 그 의존 타깃만 별도 경로에 빌드합니다. 인자 없이 실행하면 전체 타깃을 검사합니다. 배포용 바이너리는 테스트 캐시를 사용하지 않습니다.

| 타깃 | 파일 | 역할 |
|---|---|---|
| **`DoorayBoardCore`** *(순수 Foundation)* | [`DomainModels.swift`](../Sources/DoorayBoardCore/DomainModels.swift), [`MessageRevision.swift`](../Sources/DoorayBoardCore/MessageRevision.swift), [`SettingsSchema.swift`](../Sources/DoorayBoardCore/SettingsSchema.swift), [`Ports.swift`](../Sources/DoorayBoardCore/Ports.swift), [`RoomReadSync.swift`](../Sources/DoorayBoardCore/RoomReadSync.swift), [`MessengerNotificationRule.swift`](../Sources/DoorayBoardCore/MessengerNotificationRule.swift), [`ParsingAndClassification.swift`](../Sources/DoorayBoardCore/ParsingAndClassification.swift), [`TriageAndSummary.swift`](../Sources/DoorayBoardCore/TriageAndSummary.swift), [`LoginItemPolicy.swift`](../Sources/DoorayBoardCore/LoginItemPolicy.swift), [`AppUpdatePolicy.swift`](../Sources/DoorayBoardCore/AppUpdatePolicy.swift), [`BoardEngineContract.swift`](../Sources/DoorayBoardCore/BoardEngineContract.swift), [`BoardEngine.swift`](../Sources/DoorayBoardCore/BoardEngine.swift) ([`+Snooze`](../Sources/DoorayBoardCore/BoardEngine+Snooze.swift), [`+Enrichment`](../Sources/DoorayBoardCore/BoardEngine+Enrichment.swift), [`+Revision`](../Sources/DoorayBoardCore/BoardEngine+Revision.swift), [`+ReadSyncAndFilter`](../Sources/DoorayBoardCore/BoardEngine+ReadSyncAndFilter.swift), [`+Lifecycle`](../Sources/DoorayBoardCore/BoardEngine+Lifecycle.swift), [`+Helpers`](../Sources/DoorayBoardCore/BoardEngine+Helpers.swift)) | 도메인 모델(`ChannelCard`, `SnoozedCard`, `PriorityTier`), 설정 스키마(`SettingsSnapshot`), 스와이프/요약/로그인/업데이트 정책, 포트 프로토콜, 멘션/발신자/웹훅 파서·분류기, `BoardEngine` 상태 머신(`AppKit`·`RunLoop`·전역 상태 비의존) |
| **`DoorayBoardAdapters`** *(OS/I/O 어댑터)* | [`SystemClock.swift`](../Sources/DoorayBoardAdapters/SystemClock.swift), [`StatSnapshot.swift`](../Sources/DoorayBoardAdapters/StatSnapshot.swift), [`SystemLoad.swift`](../Sources/DoorayBoardAdapters/SystemLoad.swift), [`ReadOnlySQLiteProbe.swift`](../Sources/DoorayBoardAdapters/ReadOnlySQLiteProbe.swift), [`UserDefaultsSettingsStore.swift`](../Sources/DoorayBoardAdapters/UserDefaultsSettingsStore.swift), [`UserNotedWatcher.swift`](../Sources/DoorayBoardAdapters/UserNotedWatcher.swift), [`DoorayLogWatcher.swift`](../Sources/DoorayBoardAdapters/DoorayLogWatcher.swift), [`RoomReadSynchronizer.swift`](../Sources/DoorayBoardAdapters/RoomReadSynchronizer.swift), [`RecentOriginals.swift`](../Sources/DoorayBoardAdapters/RecentOriginals.swift), [`MessengerNotificationContext.swift`](../Sources/DoorayBoardAdapters/MessengerNotificationContext.swift), [`RoomMessageFeed.swift`](../Sources/DoorayBoardAdapters/RoomMessageFeed.swift), [`ServerMessageFactory.swift`](../Sources/DoorayBoardAdapters/ServerMessageFactory.swift), [`DeliveryPairing.swift`](../Sources/DoorayBoardAdapters/DeliveryPairing.swift), [`DoorayDeepLinkResolver.swift`](../Sources/DoorayBoardAdapters/DoorayDeepLinkResolver.swift), [`FocusModeWatcher.swift`](../Sources/DoorayBoardAdapters/FocusModeWatcher.swift), [`GlobalHotKeyManager.swift`](../Sources/DoorayBoardAdapters/GlobalHotKeyManager.swift), [`DoorayAttachmentEnricher.swift`](../Sources/DoorayBoardAdapters/DoorayAttachmentEnricher.swift), [`DoorayThreadReplyWatcher.swift`](../Sources/DoorayBoardAdapters/DoorayThreadReplyWatcher.swift), [`AppleIntelligenceSummarizer.swift`](../Sources/DoorayBoardAdapters/AppleIntelligenceSummarizer.swift), [`ServiceManagementLoginItemManager.swift`](../Sources/DoorayBoardAdapters/ServiceManagementLoginItemManager.swift), [`GitHubReleaseUpdater.swift`](../Sources/DoorayBoardAdapters/GitHubReleaseUpdater.swift), [`MacWorkspaceAdapter.swift`](../Sources/DoorayBoardAdapters/MacWorkspaceAdapter.swift) | `usernoted` 읽기 전용 SQLite 워처, Dooray 로그 읽음/전환 동기화 워처, 글타래 답글 감시(`DoorayThreadReplyWatcher`), `config.json` 딥링크 리졸버, 집중 모드 워처, Carbon 단축키, `:memory:` 쿠키 + WAPI 첨부·로그 조회기(`ChannelLogsFetching`), 온디바이스 AI 요약기(`FoundationModels`), `SMAppService.mainApp` 로그인 항목 관리자, `GitHubReleaseUpdater`, `os.Logger` + `SESSION=` 마스킹 로거, `UserDefaults` 저장소, macOS 작업 공간 어댑터 |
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
    WS["ThreadSocket"] -->|"새 메시지·글타래 답글·본인 읽음 순번"| ENR
    ENR -->|"연결·일반 대화방 메시지와 읽음"| RRS["RoomReadSynchronizer<br/>+ RoomMessageFeed"]
    RRS -->|"일반 대화방 메시지"| COORD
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

모니터 선택 메뉴는 항목을 표시할 때 얻은 이름·화면 ID·UUID를 함께 넘깁니다. 메뉴를 연 뒤 화면 ID가 재사용되어도 새 모니터를 선택하지 않습니다. 보드와 배너, 세부 설정과 빠른 제어는 모두 `ScreenMatcher`의 판정을 따르며, UUID가 다른 화면에는 알림을 표시하지 않습니다.

보드의 위치·크기를 저장할 때 당시 표시 가능 영역도 함께 기록합니다. 전에 보이던 부분이 잘린 경우에만 임시로 보드를 맞추고, 의도적으로 화면 밖에 둔 부분까지 다시 들여오지는 않습니다. 대상 모니터 선택과 배치 복원은 같은 식별 기준을 씁니다. UUID가 같으면 화면 ID가 바뀌어도 이전 표시 가능 영역을 유지합니다. 한쪽이라도 UUID가 없으면 화면 ID와 이름이 모두 같아야 하며, 이름 끝의 중복 표시 번호만 달라진 경우는 같은 이름으로 봅니다. UUID가 다르면 이전 표시 가능 영역을 적용하지 않습니다. 임시 조정으로 저장된 위치·크기가 바뀌지 않습니다.

화면 잠자기로 보드 이동이나 크기 조절이 중단되면, 보드는 조작 전 위치와 크기로 돌아갑니다. 화면에 다시 맞출 때는 중단된 조작이 아닌 기존 위치·크기와 표시 가능 영역을 기준으로 삼습니다.

## 2. 핵심 모듈 역할

### ① `UserNotedWatcher` (신규 알림 감지)
- **엄격 읽기 전용 감시**: `~/Library/Group Containers/group.com.apple.usernoted/db2/db`를 `SQLITE_OPEN_READONLY`로만 열고 쿼리 직후 닫습니다.
- **읽기 진단**: `--status`는 별도의 읽기 전용 연결에서 SQLite 스키마를 조회합니다. 알림 레코드는 조회하지 않으며 DB 파일이 없으면 만들지 않습니다.
- **권한 복구**: 시스템 시각을 되돌려도 권한 재확인 간격은 3초로 유지합니다.
- **이벤트 기반 + 적응형 백업 폴링**: `db2/`·`db-wal`의 `kqueue` 감시가 정상일 때는 `stat`으로 평상시 15초, 저전력 모드에서 30초마다 확인하며 화면이 잠들면 폴링을 멈춥니다. 정상적인 `kqueue` 감시를 사용할 수 없으면 평상시 2초, 저전력 모드에서 4초, 화면이 잠든 동안 6초마다 확인합니다.
  `kqueue` 이벤트는 60ms 동안 모아서 처리하며, `.delete`/`.revoke`/`.rename` 이후 감시가 다시 정상화되면 폴링 간격을 늘립니다. 조회 시작 시점까지의 새 알림을 순번대로 20건씩 모두 수집하고, 최근 이력은 20건만 유지합니다.
- **커서 & 안전성**: 시작 시 `COALESCE(MAX(rec_id), 0)`로 커서를 잡고 제로 카피 바이너리 plist 파서로 `req.titl`/`subt`/`body`를 추출하며, `SQLITE_BUSY`/`LOCKED` 시 시그니처를 커밋하지 않고 재시도합니다. TCC 거부 시 우회하지 않고 3초 주기로 확인합니다.
- **출처를 확인할 수 없는 알림**: 시작 시 불러온 알림, 수신할 때 조직을 알 수 없었던 알림, 조직이나 계정이 바뀐 것으로 확인된 조회에서 가져온 알림은 해당 기기에서만 처리합니다. 조회를 시작한 뒤 수집할 마지막 순번을 읽기까지 바뀐 경우도 포함합니다. 나중에 같은 이름의 대화방을 찾더라도 연결하거나 첨부를 가져오지 않습니다.

### ② `DoorayLogWatcher` (읽음 동기화 & 유령 알림 차단)
- **제목으로 대화방 찾기**: 같은 조직에서 확인해 저장한 대화방 ID만 복원합니다. 최초 실행이나 조직 변경 전의 로그는 새 조직의 근거로 쓰지 않습니다.
  공백·조직 접두사·잘린 제목을 대조하되 여러 채널이 일치하면 제목만으로 링크나 읽음 대상을 고르지 않습니다.
- **읽음과 재로드 구분**: 시작 시 일별 로그와 현재 로그의 최근 재로드 기록을 대조해 5초 이내 처음 복원된 대화방은 읽음으로 보지 않습니다.
  확인된 글타래에 들어가거나 미읽음 수가 줄어도 0이 아니면 개별 답글을 읽은 것으로 보지 않습니다.
  글타래 추적이 끝난 뒤에도 같은 계정의 확인된 답글이 보드나 보류 목록에 남아 있으면 이 원칙을 지킵니다.
  전체 미읽음 수가 줄어도 0이 아니면 현재 대화방의 읽음으로 추정하되, 같은 계정에서 서버가 확인한 읽음 순번보다 새 알림은 남깁니다.
  `CountStore`의 미읽음 수가 0이 된 경우 1.2초, 재로드 중에는 3초 뒤에도 0일 때만 전체 읽음으로 처리합니다.
  확정 시점에 같은 파일에 기록이 더 붙으면, 추가 기록을 확인한 뒤에도 0일 때 전체 읽음을 확정합니다.
  전체 읽음은 확정한 시각이 아니라 미읽음 수가 0이 된 시각을 기준으로 적용합니다. 대화방 읽음도 다시 보기의 시각을 비교할 때는 알림 도착에 허용하는 여유 시간을 더하지 않습니다.
- **로그 교체**: 이전 파일에서 아직 읽지 않은 완전한 기록을 먼저 처리합니다. 두 파일에 걸쳐 끊긴 레코드는 합치지 않습니다.
  확정을 기다리는 동안 현재 로그가 사라지거나 읽을 수 없으면 해당 전체 읽음을 취소합니다. 같은 파일을 다시 읽을 수 있어도 취소한 기록은 확정하지 않습니다.
- **읽음 동기화 상태**: CLI는 기존 파일이나 소켓 응답을 작동 근거로 삼지 않습니다. 메신저 로그는 이번 실행에서 새 대화방 전환 또는 미읽음 수 기록을 처리했고 현재도 같은 파일을 읽을 수 있을 때만 사용 중으로 표시합니다. 파일을 교체하면 감시기가 아직 교체를 처리하지 않았어도 이전 파일의 근거를 쓰지 않습니다.
  서버는 현재 연결의 대화방 목록을 반영한 뒤에만 사용 중으로 표시합니다. 이후 목록 조회에 실패해도 기존 목록으로 읽음을 처리할 수 있으면 서버 상태는 그대로입니다.
  목록에 있는 모든 방의 미처리 읽음을 보관합니다. 목록에서 빠진 방은 이전 읽음 근거를 버리되, 미처리 읽음은 최근 256개 방까지 따로 보관합니다.
  같은 계정에서 해당 방을 다시 조회하며, 조회 결과로 방 이름이나 목록 포함 여부를 확인하지 않습니다.
- **읽음 기준 시각**: 읽음은 파일을 읽은 시점이 아니라 기록에 남은 시각을 기준으로 처리하며, 시각이 없는 기록에는 관측 시각을 씁니다.
  늦게 도착한 macOS 알림을 막는 1.5초 여유는 유지하고, 카드나 첨부 클릭만으로 알림을 미리 지우지는 않습니다.
  일반 대화방을 뒤늦게 확인한 알림에도 같은 계정의 읽음 기록을 적용합니다.
  서버가 확인한 읽음 순번을 우선하며, 그 순번을 받지 못했다면 메신저 로그의 읽음 시각과 알림 수신 시각을 비교합니다.
  수신 시 조직을 확인하지 못한 알림에는 현재 조직의 읽음 기준을 적용하지 않습니다. 일시정지 중 모은 알림을 열 때도 같습니다.
  계정을 확인한 적이 있는 조직에서는 서버 연결을 멈춘 동안에도 로그인 저장 파일의 변경 여부를 확인합니다.
  메신저는 로그인 상태가 그대로여도 이 파일을 몇 분마다 다시 씁니다. 파일이 바뀌었을 때만 세션 값을 비교하고, 같으면 대화방 목록과 읽음 기록을 유지합니다. 아래 내용은 세션 값까지 달라진 경우에 적용합니다.
  파일이 달라지면 이전 세션이 그대로인지 또는 새 세션의 계정이 무엇인지 확인할 때까지 로그에서 본 읽음을 반영하지 않습니다.
  앱을 실행한 상태에서 다른 조직의 계정을 확인한 뒤 이전 조직으로 돌아와도 같은 기준을 적용합니다.
  계정을 확인한 뒤에도 그 사이의 기록은 다시 적용하지 않으며, 로그를 위해 별도로 계정 확인을 요청하지 않습니다.
  로그만 처리하고 계정을 확인한 적이 없는 조직에서는 기존처럼 로그의 읽음을 반영합니다.
  첫 계정 확인 전 글타래를 추적 중이면 방금 관측한 로그인 세션의 알림에만 읽음을 반영합니다.
  로그인 저장 파일이 달라지면 세션을 다시 확인할 때까지 로그의 읽음을 반영하지 않습니다.
  첫 계정 확인은 같은 세션의 답글에만 적용하며, 앞선 세션의 알림에는 새 계정의 읽음이나 대화방 열기를 적용하지 않습니다.
  한 줄에 묶인 알림도 각각을 받은 계정에 맞춰 읽음을 적용합니다.
  대화방 읽음 모의 실행도 읽음을 기록할 때 관측한 조직과 계정 세대만 보드와 글타래 감시기에 전달합니다. 계정 정보가 없으면 해당 방의 테스트 알림만 처리합니다.
  시스템 시계 변경 통지를 받거나, 실제 경과 시간과 비교해 시계가 뒤로 이동한 것을 감지하면 저장해 둔 읽음 시각으로 새 알림을 지우지 않습니다.
  변경 전에 시작한 일반 대화방·글타래 서버 조회에서도 읽음 시각은 적용하지 않고, 서버가 확인한 순번은 계속 사용합니다.
- **메신저 로그가 없을 때**: Dooray Messenger 4.1.1부터 로그 파일을 쓰지 않습니다. `RoomReadSynchronizer`가 서버에서 일반 대화방의 제목·ID·읽음 상태를 가져옵니다.
  - WebSocket이 연결될 때마다 `/messenger/v1/api/channels`를 조회해 연결이 끊긴 동안의 읽음까지 맞춥니다.
    서버 결과를 저장하기 전과 보드에 읽음을 반영하기 전에 각각 계정과 연결이 그대로인지 확인합니다.
  - WebSocket 메시지가 목록에 없는 일반 대화방 ID를 알려 주면 제목만으로 방을 정하지 않고 목록을 새로 받습니다. 방이 여전히 목록에 없거나 조회가 실패하면 60초 뒤 한 번 더 확인합니다. 이 재확인이 실패해도 같은 ID만으로는 다시 조회하지 않습니다. 아직 확인하지 않은 다른 ID가 들어오거나 읽음 복구 등 별도 사유가 있으면 목록을 다시 받을 수 있습니다. 목록이 관측한 방을 모두 확인할 때까지 이미 확인한 방 ID만 사용합니다.
  - 전체 목록에서 대화방이 사라지거나 이름이 바뀌면 서버에서만 확인한 이전 이름으로는 연결하지 않습니다. 개별 대화방 조회만으로는 다른 이름을 지우지 않습니다.
  - `channel update` 이벤트의 제목이 목록과 다르면 전체 목록을 바로 다시 받습니다. 실패하면 60초 뒤 다시 시도합니다. 이름이 바뀐 방에 딸린 글타래도 다시 조회합니다.
  - 상대 ID가 없는 1:1 대화방은 제목을 정하지 않고 확인된 읽음 상태만 반영합니다. 다른 대화방의 읽음 동기화는 계속됩니다.
  - 상대 ID는 있지만 이름을 얻지 못한 방이 있으면 60초 뒤 목록을 다시 받습니다.
    그동안 방을 확인하지 못한 알림은 제목이 같아도 다른 알림과 묶지 않고, 후보 방의 메시지 기록도 조회하지 않습니다.
    방 ID로 확인한 읽음은 계속 반영합니다.
  - 미읽음 수가 명시적으로 0이거나 확인된 읽음 순번이 확인된 최신 순번에 도달해야 모두 읽은 것으로 판단합니다. 음수이거나 응답에 빠진 순번을 0으로 취급하지 않습니다.
  - 모두 읽었다는 근거가 없으면 첫 미읽음 메시지의 전송 시각보다 1초 앞선 시각을 기준으로 순번 없는 알림을 정리합니다.
    메시지 기록에 전송 시각이나 양수 순번을 확인할 수 없는 항목이 하나라도 있으면 이 기준을 정하지 않습니다. `true`나 `false`는 전송 시각이 아닙니다.
    순번 없는 알림은 남기고, 순번이 확인된 알림에는 서버의 읽음 순번을 적용합니다.
  - 첫 목록 조회에서는 따로 메시지 기록을 받지 않습니다.
    재연결이나 조회 실패 후 목록을 다시 받으면 읽음 순번이 늘었거나, 이전 조회에 실패했거나, 이전 읽음 시각을 반영하지 못한 대화방만 확인합니다.
    이전 목록에서 모두 읽은 것으로 확인해 최신 순번까지 반영했다면 다음 읽음 순번을 그 순번과 비교합니다.
    이전 목록에 읽음 순번이 없어도 개별 조회에서 반영한 순번이 있으면 그 순번과 비교합니다.
    메시지 기록은 한 방씩 조회하며, 16개 방을 확인한 뒤 대상이 남아 있으면 1초 쉬었다가 이어서 조회합니다.
  - 첫 목록이나 읽음 조회에 실패하면 60초 뒤 목록을 다시 받습니다. 시스템 시각이 바뀌어도 재조회까지의 대기 시간은 달라지지 않습니다.
    복구 대상 방의 목록에 읽음 순번이 빠졌거나, 이미 반영한 순번이나 확인 중인 소켓 이벤트 순번보다 낮으면 그 방의 상세 정보를 다시 확인합니다.
    요청한 방과 일치하는 글타래만 일반 대화의 읽음 처리에서 제외합니다. 빈 상세 응답이나 다른 방의 응답은 조회 실패로 처리합니다.
    재조회에서도 상세 정보나 메시지 기록을 확인하지 못하면 읽음 시각은 반영하지 않습니다. 확인한 순번은 유지하고 새 읽음 이벤트나 같은 계정으로 다시 연결될 때까지 그 방을 재조회하지 않습니다.
    같은 계정으로 재연결하면 읽음 순번이 그대로여도 조회에 실패했거나 읽음 시각을 반영하지 못한 대화방을 다시 확인합니다.
    조회 대기 중이거나 반영을 마치지 못한 소켓 읽음 이벤트도 방별로 가장 높은 순번을 남겨 다시 확인합니다. 이전 연결의 응답은 적용하지 않습니다.
    시계 변경으로 읽음 순번만 반영했다면 읽음 시각을 다시 확인할 대상에 포함합니다.
    잠자기와 저전력 모드에서는 WebSocket과 함께 멈춥니다.
- **일반 대화방 메시지**: `RoomMessageFeed`가 소켓이 알린 메시지를 방 기록에서 읽고, `MessengerNotificationRule`을 통과한 것만 방 ID와 순번을 붙여 보드에 넘깁니다. macOS 알림은 그 메시지를 확인하거나, 서버 메시지를 쓸 수 없을 때 대신 표시하는 데 씁니다.
  - 알림을 끈 방의 메시지는 설정만 보고 거르며 내용을 조회하지 않습니다.
  - 메신저에서 보고 있는 방은 메시지 직후 읽음이 도착하므로 0.5초를 기다렸다가, 그사이 읽었으면 표시하지 않습니다.
  - 제목은 메신저와 같게 정합니다. 1:1은 상대 이름, 이름 없는 단체방은 나를 뺀 참여자 이름입니다. 제목이나 보낸 사람을 정할 수 없으면 macOS 알림에 맡깁니다.
  - 소켓보다 방 기록이 늦으면 1초 뒤 한 번 더 읽습니다.
  - 다시 연결되면 끊긴 뒤 갱신된 방 가운데 알림이 켜져 있고 안 읽은 메시지가 있는 방을 최근 순으로 30곳까지 확인합니다. 4시간 넘게 끊겼거나 계정이 바뀌었으면 지난 메시지를 다시 띄우지 않습니다.
  - 메신저에서 알림에 내용을 표시하지 않도록 했거나 서버가 방별 알림 설정을 주지 않으면 서버 메시지를 쓰지 않습니다.
  - `ServerMessageFactory`는 글타래 답글과 일반 메시지의 알림을 같은 방식으로 만듭니다.
- **macOS 알림과 짝짓기**: `DeliveryPairing`이 일반 메시지와 글타래 답글을 모두 맡습니다. 본문·보낸 사람이 같고 시각이 5초 안에 있으면 같은 메시지로 봅니다.
  - macOS 알림은 보드에 넣기 전에 방 ID와 순번을 붙입니다. 서버 메시지가 이미 표시됐으면 새 카드를 만들지 않고, 알림이 먼저 왔으면 나중에 온 서버 메시지가 그 카드에 방 ID를 붙입니다.
  - 여러 방에 같은 말이 올라왔으면 제목이 같은 방을 고릅니다. 제목으로도 가릴 수 없으면 짝짓지 않습니다. 한 방에서 같은 말이나 사진이 이어졌으면 시각이 가장 가까운 메시지와 짝짓습니다.
  - 1,024자에서 잘린 알림은 앞부분으로, 여러 언어로 보내는 앱 메시지는 각 번역으로 비교합니다. 첨부만 있는 메시지는 메신저가 보낸 사람 이름만 알리므로 그 이름으로 비교합니다.
  - 1:1 방과 `Dooray! News` 같은 서비스 방의 알림에는 보낸 사람이 없습니다. 1:1 메시지의 콜론 앞부분은 보낸 사람이 아니라 본문으로 봅니다.
- **방 ID 없이 받은 알림**: 제목이 하나의 방에만 해당해도 그 이름으로 알림을 묶거나, 숨기거나, 첨부를 보강하지 않습니다.
  - 짝이 없는 알림은 비슷한 시각에 규칙이 걸러 낸 메시지와 비교합니다. 5건 이하이고 그중 하나만 일치하면 방 ID를 붙입니다. 알림 설정으로 걸러 낸 메시지였다면 규칙이 메신저와 다르다는 뜻이므로 `ruleMiss` 경고를 남깁니다.
  - 제목이 `부모 방 | 주제` 꼴이면 5초를 기다린 뒤 부모 방의 기록에서 글타래를 찾아 글타래 감시기에 넘깁니다.
  - 연결이 끊긴 동안 지운 메시지처럼 끝내 짝을 찾지 못한 알림도 제목이 현재 목록의 방 하나만 가리키면 클릭할 때 그 방을 엽니다. 서버가 그 방을 알림 도착 이후까지 모두 읽었다고 확인하면 카드를 지웁니다.
    이 제목은 갈 곳만 정하며 알림에 방 ID를 붙이지 않습니다. 제목이 같은 방이 둘 이상이거나, 다른 계정의 알림이거나, 소속 조직을 확인하지 못한 알림이면 메신저만 엽니다.
    방 이름이 바뀐 직후 다른 방이 옛 이름을 쓰면 그 방이 열리거나 그 방의 읽음이 적용될 수 있습니다. 짝을 찾지 못한 카드를 열지도 정리하지도 못하는 것보다 낫다고 보고 감수합니다.
  - 딥링크에 넣는 본인 멤버 ID는 서버 연결 때 확인한 계정에서 가져옵니다. 설정값이 우선하며, 둘 다 없을 때만 `Dooray! News` 제목으로 찾습니다.
  - 1:1 방으로 확인한 알림은 서버 기록에서 보낸 사람을 채워도 1:1 대화로 유지합니다. 키워드가 일치하는 동안에는 `@멘션`으로 표시합니다.
  - 방을 늦게 찾으면 알림을 받은 계정의 읽음 순번만 적용합니다. 같은 조직의 같은 방이라도 다른 계정의 순번은 쓰지 않습니다. 그보다 새 순번의 알림은 도착 시각이 빨라도 남깁니다.
  - 사용자가 알림을 직접 다시 표시한 경우, 그 전에 확인한 읽음 순번은 방을 나중에 찾더라도 알림을 지우지 않습니다.
    다시 표시한 뒤 읽음 순번이 전진하면 해당 순번까지 정리합니다.
  - 같은 조직에서 다른 계정으로 바꿔도 이전 계정의 대화방 목록·읽음 상태·짝지은 결과는 새 계정에 적용하지 않습니다. 대화방 기록이나 상대 이름을 조회할 때도 요청을 보내거나 다시 시도하기 전에 처음 조회한 조직과 계정이 맞는지 확인합니다. 세션이 바뀌면 계정을 다시 확인할 때까지 이전 연결에서 대화방을 조회하거나 결과를 반영하지 않습니다.
  - 원본 열기는 현재 로그인 세션에서 확인된 계정과 알림을 받은 계정이 일치할 때만 대화방으로 이동합니다.
    세션이 바뀐 뒤 아직 계정을 확인하지 못했거나 다른 계정으로 확인되면 메신저만 엽니다.
  - 새 계정을 확인한 뒤 첫 대화방 목록을 기다리는 동안 메시지 수신을 확인한 방도 새 계정의 목록에서 확인합니다.
    목록에 그 방이 빠져 있으면 제목만으로 대화방을 연결하지 않습니다.

### ③ `DoorayAttachmentEnricher` & `DoorayThreadReplyWatcher` (첨부 보강 & 글타래 답글)
- **표시 대기와 멘션**: macOS 알림과 글타래 답글이 표시를 기다리는 사이 설정이 바뀌면, 보드와 배너에 넣기 전에 본문과 첨부를 새 기준으로 분류합니다. 서버가 지목한 직접 멘션은 유지합니다.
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
  - 계정을 확인한 적이 있는 조직에서 로그인 세션이 바뀌면, 같은 계정인지 확인하기 전에는 대기 중이던 알림의 대화방 기록이나 미리보기를 요청하지 않습니다.
    인증 거부로 대화방 기록을 다시 조회해야 할 때는 같은 계정인지 최대 7초 동안 기다리며, 첨부 보강을 위해 별도로 계정 확인을 요청하지 않습니다.
  - 응답의 메시지에 대화방 ID가 없으면 조회한 대화방으로 해석합니다.
    ID가 들어 있으면 조회한 대화방과 같은 문자열이어야 하며, 다른 ID나 `null`, 숫자가 들어 있으면 첨부와 미리보기에 쓰지 않습니다.
  - 전송 시각이 숫자로 확인되지 않는 기록은 알림에 첨부나 미리보기를 연결하는 데 쓰지 않습니다.
  - 본문과 발신자가 같은 웹훅 알림이 짧은 시간에 밀려 들어오면 이전 알림에 연결하지 않은 기록부터 서버의 전송 순서대로 서식을 채웁니다. 미리보기에 넣지 않은 첨부 항목도 멘션 분류에는 사용합니다.
  - 첨부 보강으로 최근 기록의 미리보기·우선순위·표시 여부나 보류 건수가 바뀌면 빠른 제어에 반영합니다. 알림 본문이 비어 있을 때만 첨부 제목을 미리보기에 쓰며, 첨부 본문은 쓰지 않습니다. 기록만 보강할 때는 사라진 카드나 배너를 다시 표시하지 않습니다.
  - 전용 보드에 남은 카드의 표시 순서가 낮아지면 빈자리가 없어도 보류가 끝난 카드와 알림 끄기 실행 취소를 다시 확인합니다. 한 묶음으로 도착한 새 알림은 이 확인보다 먼저 반영합니다.
  - 메모리 압박이 심각하면 진행 중이거나 반영을 기다리는 첨부 보강을 취소합니다.
    취소된 결과로 첨부나 우선순위를 바꾸거나 멘션 소리를 재생하지 않습니다.
- **메시지 수정·삭제**: `ThreadSocket`이 `channelLog update`(`flags: 2`)와 `channelLog delete`를 `MessageChange`로 바꿔 `BoardEngine.applyMessageChange`에 전달합니다. 링크 미리보기도 `update`로 오지만 `flags`가 0이라 제외합니다.
  - 받은 본문(`cleanBody`)은 바꾸지 않고 `MessageRevision`만 붙입니다. 중복 판정, 필터, 읽음 처리는 받은 본문과 순번을 계속 사용합니다.
  - 카드, 배너, 보류·일시정지·되돌리기 목록, 최근 기록에 같은 표시를 붙입니다. macOS 알림은 몇 초 늦게 도착하므로 최근 변경 200건을 기억했다가 방과 순번이 확인되는 메시지에 적용합니다.
  - 서버는 고친 기록의 원문을 덮어쓰고 지운 기록은 목록에서 뺍니다. 글타래가 달린 메시지를 지우면 빈 기록(`flags: 3`)만 남습니다. `RecentOriginals`가 최근 10분, 최대 400건의 원문을 메모리에만 보관해 macOS 알림과 짝지을 때 받은 그대로 비교합니다.
  - 소켓은 끊긴 동안의 변경을 다시 보내지 않습니다. 연결할 때마다 한 번, 표시 중이거나 대기 중인 메시지만 서버 기록과 비교합니다. 기록이 그 메시지보다 앞까지 이어질 때만 삭제로 판단합니다.
  - 지워진 답글의 순번은 빈 구간으로 보지 않습니다. 마지막 답글이 지워지면 남은 답글까지 읽었을 때 그 글타래를 모두 읽은 것으로 처리합니다.
- **글타래 감지**: `ThreadSocket`은 글타래 생성·참여와 답글 이벤트에서 채널 ID를 얻습니다. 서버에 연결 유지용 `ping`만 보내고 읽음·접속 상태 변경을 요청하지 않습니다.
- **글타래 판정**: 알림 제목과 방문 기록은 후보를 찾는 데만 씁니다. 개별 채널에서 ID, `type: thread`, 부모 ID를 확인한 뒤 부모방 규칙을 적용합니다.
  - 네트워크 연결이 끊기면 개별 조회를 60초 동안 보류합니다. 시스템 시각이 바뀌어도 대기 시간은 달라지지 않으며, 소켓 인증에 성공하면 바로 조회를 재개할 수 있습니다.
  - 나중에 서버 답글을 연결해 첨부 멘션을 확인하면, 우선순위 필터 때문에 표시하지 않았던 알림도 같은 글타래의 보류 묶음에 합쳐 함께 표시합니다. 읽음 순번을 먼저 적용하므로 이미 읽은 답글은 다시 표시하지 않습니다.
    직접 다시 보기로 표시 중인 답글은 보류 목록의 복사본과 함께 갱신하되 보류를 풀거나 알림 소리를 내지 않습니다.
  - 화면이 잠겨 있으면 두 표시 방식 모두 소리를 내지 않습니다. 잠긴 뒤 받은 알림도 나중에 서버 답글에서 멘션이 확인되면 같은 대화의 보류 묶음에 합치되 원래 보류 시각을 유지합니다.
    보류 묶음이 없는 경우, 잠금 중에 뒤늦게 확인된 배너는 자리가 있으면 잠금 해제 때 표시합니다.
  - 최근 3일 안에 움직인 글타래 ID를 최대 40개까지 계정별로 저장하고, 다시 시작하면 그 글타래를 개별 조회합니다. 제목이나 내용은 저장하지 않습니다.
  - `부모방 | 주제` 알림의 글타래를 모르면 부모방의 최근 100건에서 찾고, 없을 때만 1,000건까지 넓혀 한 번 더 찾습니다.
- **메신저 알림 설정**: `MessengerNotificationRule`이 메신저와 같은 조건으로 알림 여부를 정합니다. 본인 글, 시스템 글, AI 봇의 중간 출력, 알림을 끈 계정과 대화방, 수신 시간 밖의 메시지를 제외합니다.
  - 대화방 설정은 대화방 목록에서, 계정 설정과 수신 시간은 별도 조회로 가져와 `MessengerNotificationContext`에 모읍니다. 글타래 답글은 부모 방의 설정을 따르며, 부모 방 알림을 껐으면 직접 멘션도 표시하지 않습니다.
  - 메신저에서 설정을 바꾸면 소켓 이벤트를 받아 목록을 다시 조회합니다. 아직 읽지 못한 설정은 켜진 것으로 봅니다.
- **팔로우 판정**: 개별 조회 때마다 `members`에 본인 `memberId`가 있는지 확인합니다. 미참여 시 본인 ID가 명시된 직접 멘션만 허용합니다. 전송을 수락할 때 계정과 팔로우 상태를 다시 확인하고, 수락한 답글만 다시 보기 기록에 넣습니다. 대기 중 팔로우를 해제하면 일반 답글 표시와 macOS 알림 보강을 건너뜁니다. 다시 팔로우해도 대기 중이던 일반 답글은 되살리지 않으며, 이미 수락한 답글은 기록에 남습니다.
- **읽음과 복구**: 메뉴의 레드닷을 개별 답글 읽음으로 해석하지 않습니다. 본인 읽음 이벤트와 개별 채널의 `readSeq`를 사용합니다. 같은 조직이라도 계정이 바뀌면 이전 계정의 글타래 확인이나 읽음 순번을 새 답글에 적용하지 않습니다. 누락된 순번은 `/logs`로 최대 5개 대화방씩 보충합니다.
  - 읽음 이벤트는 보드에 반영할 때도 같은 연결이 유지돼야 합니다.
    저전력 모드 등으로 연결을 끊으면 아직 반영하지 않은 이벤트의 순번은 복구에도 쓰지 않습니다.
    개별 채널 조회에서 같은 계정의 읽음 순번을 확인하면 연결과 관계없이 반영하며, 재연결하면 알려진 글타래를 다시 조회합니다.
  - 글타래 감시기가 직접 모은 답글을 보드에 넘기기 전에 반영한 읽음 순번을 다시 확인합니다.
    직접 멘션이라도 이미 읽음으로 확인한 순번이면 새 알림이나 다시 보기 기록으로 넘기지 않습니다.
  - 개별 조회에 마지막 순번이 빠져도 같은 글타래로 확인된 답글은 처리합니다. 답글의 순번만으로 글타래 끝을 단정하거나 순번이 없는 OS 알림을 지우지 않습니다.
  - OS 알림의 서버 순번이 뒤늦게 확인되면 그사이 읽은 답글만 지웁니다. 더 최근 답글의 보류 시각과 사용자가 직접 선택한 다시 보기는 유지합니다.
  - 순번이 없는 확인된 글타래 알림과 뒤늦게 키워드 제외를 해제하는 글타래 알림에는, 일반 대화방 방문 기록이나 서버의 일반 대화방 읽음 시각을 적용하지 않습니다. 계정과 시각이 맞는 전체 읽음과 명시적으로 요청한 읽음 모의 실행은 그대로 적용합니다.
- **반복 조회 제한**: 감시 시작 전의 답글로 확인한 과거 구간은 읽음 순번을 바꾸지 않고 건너뜁니다. 이후 누락은 1분부터 최대 15분 간격으로 재조회하며 새 답글은 바로 처리합니다.
  - 시스템 시각이 바뀌어도 소켓이 끊겼을 때의 조회 간격, 누락 재조회 간격, 추적 유지 시간은 달라지지 않습니다. 답글에 표시하는 시각은 서버 기록을 그대로 사용합니다.
  - 시스템 시각을 뒤로 맞춘 뒤 새로 발견한 글타래에서 서버 순번을 받으면, 감시 시작부터 흐른 시간으로 그 글타래의 과거 답글 기준을 다시 계산합니다.
- **망 단절**: 네트워크 연결 불가(`-1009`)가 발생하면 글타래 상세 조회를 60초간 보류합니다. WebSocket 인증 요청이 성공하면 즉시 재개합니다.
- **연결이 끊긴 동안 생긴 글타래**: macOS 알림의 제목은 `부모 대화방 | 주제`입니다. 맞는 글타래를 모르면 제목에서 부모 방을 찾아 최근 기록 100건을 조회하고, 알림 이후에 답글이 달린 글타래를 후보로 넘깁니다. 답글과 읽음 순번은 글타래 감시기가 개별 채널에서 확인합니다. 글타래를 찾기 전에 클릭하면 부모 방을 엽니다.
- **한계**: 최근 100건 밖의 답글이나, 연결이 끊긴 동안 생성됐는데 원글이 부모 방의 최근 기록 100건 밖에 있는 글타래는 복구되지 않을 수 있습니다.
- **부모방 상속**: `ChannelTitleMatcher.matchesRoomOrParent`로 부모 대화방의 숨김·일시 알림 끄기·VIP 규칙을 하위 글타래에 적용합니다.
- **최근 대화방 규칙**: 설정의 최근 목록은 이름과 수신 당시의 방·계정 정보만 실행 중에 유지합니다. 이름으로 숨기거나 VIP로 지정할 수 있는지 목록을 만들 때와 누를 때 확인합니다. 직접 입력한 이름 규칙은 이 확인을 거치지 않습니다.

#### 글타래 본문과 중복 알림

| 입력 | 표시할 본문을 정하는 시점 |
|---|---|
| 서버 상세·누락 복구 | 로그의 `type`으로 읽는 방법을 정합니다(아래 표). 본문을 꺼낸 뒤, 표시 이름으로 바꾸기 전에 코드 블록 밖에서만 멘션 ID를 찾습니다. |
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

`matchingDeliveryIndex`는 순번·로그 ID가 충돌하는 메시지를 합치지 않습니다. `DeliveryPairing`이 ID를 붙이지 못한 알림만 대화방·발신자·본문과 5초 이내 수신 시각으로 비교합니다.
이때 사진·파일 안내 문구는 양쪽에서 한 건으로 특정할 수 있어야 합니다.

| 병합할 정보 | 유지 기준 |
|---|---|
| 알림 ID와 시각 | 먼저 받은 알림 기준. 보강이나 재수신으로 배너와 소리를 다시 내지 않음 |
| 표시 본문·발신자 | 서버 답글을 우선하며, 확인한 파일명을 일반 안내 문구로 덮지 않음 |
| 첨부 | 제목·링크·미리보기를 항목별로 보완 |
| 읽음 | 최근 기록과 별도로 읽은 알림 ID를 관리합니다. 최근 기록과 일치한 중복 수신만 자동 재표시를 막고 직접 다시 보기는 허용합니다. |

전용 보드의 제목 줄과 전체 다시 보기는 같은 대화방 숨김·제외 단어 규칙을 따릅니다. 뒤늦은 첨부가 대상을 바꾸면 제목 줄을 갱신하고, 이전 대상을 누른 동작으로 다른 알림을 복원하지 않습니다.
감시기의 원본 알림을 다시 가져올 때도 같은 수신 건에 보강한 첨부 제목과 본문을 현재 제외 규칙에 적용합니다. 원본 알림을 다시 불러오는 데 쓰는 첨부 보관에는 이미지 바이트를 넣지 않습니다.

자동 수신 때 이미 읽은 알림의 첨부는 조회하지 않습니다. 읽지 않은 알림은 표시 우선순위에서 제외되더라도 첨부에 멘션이 있는지 확인할 수 있습니다. 일시정지 중 첨부에서 찾은 멘션은 보드나 배너를 열지 않고 대기 요약의 중요 알림 수에 반영합니다.
전용 보드에서 대기 알림을 다시 볼 때는 대화방별로 이번에 선택된 메시지의 표시 자리를 함께 확보합니다. 표시 순서에는 원래 수신 시각을 쓰고, 최종 카드에 표시된 알림만 대기 목록에서 뺍니다.

`messageAnomaly`는 해석을 건너뛴 형식만 진단합니다.
사유 코드만 집계하고 횟수가 두 배가 될 때 기록합니다. [진단 코드 해석](USAGE.md#6-로그-확인--문제-해결)

### ④ `NotificationClassifier`, `FocusModeWatcher`, `GlobalHotKeyManager` & `BoardEngine`
같은 이름의 대화방 중 하나만 숨기거나 일시적으로 알림을 끌 때는 확인된 대화방 ID와 만료 시각으로 구분합니다.
이 개별 규칙에는 대화방 이름·메시지 본문·조직 도메인을 저장하지 않습니다.
메뉴를 연 시점에 확인된 개별 대화방 범위는 수신 기록을 정리해도 유지합니다.
이름으로 적용하는 동작은 실행할 때 알림이 현재 계정에 속하는지와 이름이 다른 방을 가리키는지를 다시 확인합니다.
새 메시지가 없어도 현재 계정의 대화방 목록에서 다른 방이 같은 이름을 쓰면 개별 숨김과 일시 알림 끄기만 허용합니다.
이전 계정의 알림도 확인된 대화방과 조직 범위로만 규칙을 적용할 수 있습니다.
알림의 소속 조직을 확인하지 못했다면 해당 알림에서 이름 규칙을 만들 수 없으며, 설정에서 이름을 직접 지정하는 동작에는 이 제한을 적용하지 않습니다.

| 우선순위 | 조건 | 보드/배너 표현 |
|---|---|---|
| **P1 `@멘션`** | 서버가 확인한 본인 직접 멘션 또는 본문·첨부(`extraSearchableText` 포함)의 `mentionKeywords`·`@Channel`·`@All` 설정 일치 | 주황색 테두리 · 좌측 3.5pt 강조선 · `@멘션` 배지 · 펄스 애니메이션 |
| **P1 `DM`** | 봇 패턴이 아니면서 유효한 발신자 접두어가 없는 1:1 메시지. 본문 한 줄 안의 백틱으로 감싼 코드에 있는 콜론은 발신자 구분자로 보지 않습니다. | 파란색 테두리 · 좌측 3.5pt 강조선 · `DM` 배지 · 펄스 애니메이션 |
| **P2 `그룹`** | 유효 발신자(`"보낸사람: "`, 내부 `/` 포함), 그룹/글타래/기술 토큰 방, 웹훅 발신자 메시지 | 기본 카드 톤 · 발신자 색상 구분 · 시간 경과 시 시각 감쇠 |
| **P3 `BOT`** | `Dooray! News`, `Dooray!` 접두, 알람/크로스룸 브로드캐스트 봇 (`300s` 반복 시 `×N` 병합) | 미고정 시 하단 `BOT N건` 요약 바로 분리 (`isPinned` 시 상단 유지) |

P1 알림음 간격과 서로 다른 대화방의 동일 본문을 봇으로 판별하는 5분 구간은 시스템 시각이 아닌 경과 시간으로 잽니다.
기존 알림을 다시 보는 동작은 봇 판별의 근거를 추가하거나 갱신하지 않습니다.

대기 화면의 당일 확인 건수는 현지 날짜를 기준으로 초기화합니다. 자정 뒤 첫 알림이 제외되거나 일시정지 대기에 들어가도, 보드가 표시 중이면 이전 날짜의 건수를 지웁니다.

두 표시 방식 모두 중요 알림 바로 이동에 보드 카드와 배너를 포함합니다. 같은 계정의 같은 대화방은 한 곳으로 세고, 배너 모드에서는 배너를, 전용 보드에서는 보드 카드를 선택합니다. 배너의 바로 이동 항목은 그 묶음에서 수신 시각이 가장 최근인 알림을 사용합니다. 보드가 가득 차서 대기 중인 배너는 바로 이동에 포함하지만 보드의 표시 건수에는 더하지 않습니다. 배너 모드의 미확인 메시지 수는 배너 메시지만 셉니다.

- **온디바이스 AI 요약 (`AppleIntelligenceSummarizer`)**: `#if canImport(FoundationModels)` + `#available(macOS 26.0, *)`로 격리된 `P1 > P2 > P3` 단일 큐(`4.0s` 디바운스, 15s 비차단 타임아웃 `TimeoutRaceState`, 저전력/스로틀 시 shimmer 루프 억제, 콤팩트 재시도)로 1줄 요약과 행동 태그(`summaryActionTag`)를 생성합니다.
  - 같은 길이의 본문이나 첨부가 바뀌어도 새 요약을 요청합니다. 새 결과가 올 때까지 기존 요약은 유지하되, 이전 요청에서 늦게 도착한 결과는 반영하지 않습니다. 배너는 같은 대화의 같은 메시지를 요약할 때만 이전 결과를 유지하며, 요약에 쓰인 내용이 빠지거나 가려지면 바로 지웁니다.
  - 보드는 일시정지 중 도착한 메시지를 다시 표시할 자리를 따로 확보해도, 요약에는 보관된 메시지 중 수신 시각이 가장 최근이고 요약할 내용이 있는 최대 6건을 사용합니다. 배너는 사진 자체를 제외하되 사진에 붙인 설명은 `[사진]`으로 시작해도 요약에 포함할 수 있습니다.
  - 보드의 멘션 재분류로 요약 입력이 달라져도, 같은 메시지가 남아 있으면 새 결과가 올 때까지 기존 요약과 행동 태그를 유지합니다. 필터 적용으로 메시지가 빠지면 기존 요약과 태그도 지웁니다. 비공개 모드에서는 요약과 태그를 표시하지 않습니다.
  - 시간 초과로 실패한 보드 요약은 `BoardEngine`이 60초 뒤 한 번만 다시 요청합니다. 다른 실패나 두 번째 시간 초과는 내용이 바뀔 때까지 다시 시도하지 않습니다.
- **필터·제외·VIP·프라이버시·캐치업 & CLI 원격 제어**: 3단 필터(`.priorityAll`/`.humanOnly`/`.dmAndMentionOnly`), 전 경로 `mutedKeywords` 필터(VIP 예외), 부모방 상속 VIP/숨김/일시숨김, 전 표면 프라이버시 마스킹, `QuietHoursOption.custom`(주말 `00:00` 경계 전환 포함), 일시정지 `pausedArrivals` 버퍼(최대 50건)와 캐치업 요약, `--pause`/`--resume`/`--hide`/`--show`/`--privacy`/`--subtitle`/`--dry-run` 및 확장 `--status --json` 진단을 지원합니다.
- **집중 모드 · 단축키 · 보류/되돌리기**: `FocusModeWatcher`는 `Assertions.json`을 읽기 전용 `kqueue` 감시(`setSyncEnabled` 동기화)하고, `GlobalHotKeyManager`는 Carbon `RegisterEventHotKey`로 `⌃⌥⌘B/P/C/Z/O`를 등록합니다. 카드 보류(`snoozedCards`)·되돌리기 이력(최대 15건)은 표시 방식(`dedicatedBoard` ↔ `banner`) 전환 시에도 보존됩니다.

  - 앱 조정자는 자동 보류 해제나 첨부 보강을 적용하기 전에 감시기의 최신 집중 모드 상태를 반영합니다. 알림 정리·읽음 처리·필터 변경 등으로 자리가 생겼을 때도 같은 기준을 적용하므로, 상태 변경 통지가 늦어져도 보류가 먼저 풀리거나 뒤늦게 확인한 멘션 소리가 나지 않습니다. 사용자가 직접 보류를 해제하는 동작은 그대로 유지됩니다.
  - 배너 묶음을 보류하면 보드 카드와 같은 보관 한도를 적용합니다. 보류를 해제할 때는 보관한 메시지만 배너 또는 보드로 되돌립니다. 최근 알림 기록은 별도로 유지합니다.
  - 이미 표시한 OS 알림의 대화방과 서버 순번을 나중에 확인하면, 읽음과 제외 조건을 먼저 적용한 뒤 같은 계정·대화방의 보류 묶음과 비교합니다. 보류 중인 메시지보다 새 알림일 때만 기존 표시 한도 안에서 함께 표시합니다.
  - 고정 카드가 빈자리 부족으로 보류 목록에 남아 있어도, 최근 기록에서 다시 표시한 배너는 첨부 보강을 받습니다. 두 표시 위치에 같은 첨부를 반영하되 배너에는 배너의 제외 규칙을 적용하고, 멘션 알림은 중복해서 보내지 않습니다.
  - 보드가 가득 찬 상태에서 읽음 동기화로 고정하지 않은 카드의 우선순위가 낮아지거나 최신 알림 시각이 앞당겨지면, 숨김 취소 후 대기 중인 카드와 기한이 지난 보류 카드의 복귀를 다시 시도합니다. 고정 카드와 같은 시도에서 복귀한 카드는 밀어내지 않습니다.

---

### 배너 전체 가리기와 복원

`BoardSnapshot.isBannerStackHidden`은 배너 모드의 세션 상태입니다. `dismissAllBanners`로 화면의 패널만 닫고 `bannerNotifications`는 유지합니다.
따로 사본을 두지 않으므로 가린 동안에도 읽음·삭제·필터·보류 만료가 반영됩니다. 처리 건수는 가리기 자체로 늘지 않습니다.

전용 보드로 전환할 때 같은 대화방의 알림은 보드가 가득 차도 기존 카드에 합칩니다.
새 대화방은 빈자리에만 우선순위대로 옮기며, 고정하지 않은 카드도 이관 때문에 밀어내지 않습니다.
옮기지 못한 알림은 `bannerNotifications`에 남으므로 읽음·지우기·숨김 규칙이 그대로 적용되고, 자리가 나면 이관을 재시도합니다.
고정 카드만 남아 있어도 지운 대기 알림은 열려 있는 제어판의 중요 알림 바로 이동 목록에서 즉시 사라집니다.
배너 모드로 돌아가면 보류가 끝난 알림이 들어갈 수 있는지 먼저 확인하고 최종 배너 목록만 표시합니다.
화면이 잠겨 있으면 잠금 해제까지 기다립니다.

| 입력 | 가린 상태에서의 처리 |
|---|---|
| 새 수신(`delivery`) | 중복·읽음·제외 검사를 통과한 실제 새 메시지가 최종 목록에 남으면 복원합니다. 같은 대화방의 추가 메시지도 포함합니다. |
| 보강(`enrichment`)·설정 변경·테스트 알림 | 배너를 다시 띄우지 않습니다. 최근 이력에만 남은 읽은 알림의 중복 수신도 복원 사유가 아닙니다. |
| 수동 복원·다시 보기(`replay`) | `가린 배너 다시 보기`는 현재 목록만 표시합니다. 최근 알림이나 일시정지 수신분을 명시적으로 다시 볼 때는 수락한 항목이 있어야 복원합니다. |
| 화면 잠금·전체 지우기·전용 보드 전환 | 가림 상태를 해제합니다. 전용 보드로 전환하면 들어갈 수 있는 알림을 카드로 이관합니다. |

복원은 대화방별 묶기와 우선순위에 따른 최대 4개 선정을 마친 뒤 한 번만 실행합니다. 기존 알림의 소리·첨부 요청·이력 추가는 반복하지 않습니다.

### 앱 내 업데이트

앱 내 업데이트는 설치 위치가 지원되지 않는 경우와 설치 폴더에 필요한 접근 권한이 부족한 경우를 구분해 안내합니다.
업데이트 선택 화면을 표시할 때와 설치 파일을 내려받기 전에 각각 확인합니다.
설치 폴더에 쓰고 접근할 수 있어도, 앱을 교체할 때 잠금을 얻으려면 해당 폴더를 읽기 모드로 열 수 있어야 합니다.

`AppUpdatePolicy`는 릴리스와 버전이 다른 DMG와 현재 아키텍처용이 아닌 DMG를 파일명으로 제외합니다. 파일명에 버전이나 아키텍처가 없는 기존 DMG도 선택할 수 있지만, 설치 전에 새 앱 번들의 버전과 실행 파일을 확인합니다.
앱 내 설치에는 공용 `SHA256SUMS.txt`가 필요합니다.
호환되는 Universal DMG를 우선 선택합니다. 현재 CPU용 DMG를 선택하면 파일명에 버전이 없어도 해당 CPU의 체크섬 파일이 있을 때 그 파일을 사용합니다.
파일명에 적힌 버전 앞의 `v` 또는 `V`는 버전 일치 여부에 영향을 주지 않습니다.
CPU별 체크섬 파일이 없는 기존 릴리스는 공용 파일을 사용합니다.
설치 전에 선택한 DMG의 정확한 파일명이 해당 체크섬 파일에 있는지 확인합니다.
`GitHubReleaseUpdater`는 교체 전에 새 앱의 번들에 선언된 최소 macOS 버전과 현재 아키텍처용 실행 파일의 최소 버전을 확인합니다. 호환 여부를 확인할 수 없거나 현재 macOS에서 실행할 수 없으면 기존 앱을 교체하지 않습니다.
다운로드 전에 설치 경로의 항목을 확인하고, 교체 직전에 같은 항목인지 다시 확인합니다. 처음부터 비어 있던 경로에는 여전히 비어 있을 때만 새 앱을 넣습니다.
앱 복사에 실패하면 이미지와 작업 폴더를 정리합니다. 복사 프로세스가 종료됐는지 확인할 수 없으면 이미지를 분리하거나 복사 작업 폴더를 지우지 않고, 기존 앱을 그대로 두며 정리 절차를 안내합니다.
앱을 맞바꾼 뒤에는 설치 경로와 작업 폴더에 예상한 항목이 있는지 확인합니다.
다른 항목이 밀려났거나 새 앱이 이미 바뀌었으면, 보관한 항목을 유지하고 설치 경로는 더 이상 변경하지 않습니다.
교체를 마친 뒤 이전 앱 파일을 삭제하지 못하면 설치 성공은 유지합니다.
충돌로 밀려난 항목이나 정리하지 못한 이전 앱을 보관한 작업 폴더의 경로는 사용자 안내에만 표시하고 로그에는 남기지 않습니다.
배치 직전에 검증한 실행 파일의 식별값과 SHA-256이 그대로인지 확인합니다. 설치 결과에는 배치한 앱의 식별값과 이 실행 파일의 확인값을 남깁니다.
LaunchAgent 조회가 끝나면 재시작 요청 이후 다른 설치가 시작됐는지 확인합니다. 다른 설치가 이미 실패했어도 이전 요청으로는 앱을 종료하지 않습니다.
현재 앱의 PID와 `KeepAlive`가 일치하는 작업에는, 조회한 `program`(없으면 `arguments`의 첫 항목)이 업데이트한 실행 파일을 직접 가리킬 때만 재시작을 맡깁니다. 일치하지 않으면 도우미를 시작하거나 앱을 종료하지 않습니다.
종료를 요청하기 전과 직접 재시작하는 도우미가 앱을 열기 전에 번들 속성, 앱과 실행 파일의 식별값, 실행 파일의 SHA-256을 확인합니다.
번들 식별자, 두 버전 필드, 실행 파일 이름은 후행 줄바꿈까지 포함해 기대한 문자열과 정확히 일치해야 합니다.

## 3. 포커스 비탈취, Calm UX & UI 불변 규칙

- **절대 포커스 비탈취**: `DedicatedBoardPanel`, `BannerPanel`, `QuickControlPanel` 모두 `NonActivatingOverlayPanel`(`.borderless`, `.nonactivatingPanel`, `canBecomeKey/Main = false`, `orderFrontRegardless()`)과 `.darkAqua` 외관을 사용하며 `makeKeyAndOrderFront` 및 UI 타깃 내 `NSApp.activate`를 금지합니다.
- **중요 알림 바로 이동**: 배너와 보관 중인 보드 카드가 같은 조직·계정의 같은 대화방일 때만 한 항목으로 표시합니다. 수신 조직을 확인하지 못한 별개 알림은 이름이 같아도 한 항목으로 합치지 않습니다.
- **제로 티어다운 렌더링 & 일관된 컨트롤 표면**: `BoardCardView`(동적 제목 조회·우선순위/시간대 포함 `MessageTextCacheKey`), `BannerPanel`(`subtitle != nil` 시에도 `글타래` 배지 유지, GPU 2pt 진행률 바), `QuickControlPanel`(영속 글래스 표면, 20건 최근 서랍, `wasPressed` 타일 가드, 스크롤 높이 재측정), `SettingsWindowController`(`.preference` 4탭, 탭 1 프라이버시·탭 2 `bell.slash.fill`·VIP 멱등 추가)가 [`AppSessionCoordinator+ControlSurfaces.swift`](../Sources/DoorayBoardUI/AppSessionCoordinator+ControlSurfaces.swift) 단일 팩토리로 배선됩니다.
- **손쉬운 사용, 화면 공유 보호 & 프로세스 수명**: `Reduce Motion`, `Increase Contrast`, `Reduce Transparency`, `Differentiate Without Color`, `VoiceOver`(장식 아이콘 제외·8종 카드 액션·`SegmentItemView.accessibilityHelp`)를 실시간 준수합니다. 화면 잠금 시 즉시 숨기고 화면 공유 보호 시 창 공유 제한과 프라이버시 모드의 내용 가림을 함께 적용하며, `-psn_*` 인자를 무시합니다.
  - 단일 실행을 위해 홈 디렉터리의 `~/.io.github.ddangjin.dooray-board.lock`과 이전 버전이 쓰는 `/tmp/dooray-board-<uid>.lock`을 함께 잠급니다. 임시 경로의 파일이 사라져도 홈 디렉터리의 잠금이 새 버전의 중복 시작을 막습니다. 이전 버전과의 중복 실행 방지는 이전 버전이 쓰는 임시 경로가 유지되는 동안에만 적용됩니다.

---

## 4. 개인정보 보호 및 보안 보장

앱의 진단 로그는 `LoggerPort` → `LogEvent` → `ConsoleLogger`를 거칩니다. 시각·모듈·심각도·이벤트명을 고정하고, 글타래는 `threadId`와 `seq`로 연결합니다.
로컬 파일은 소유자만 읽고 쓸 수 있게 엽니다(`0600`). 로컬 파일과 macOS 통합 로그에 같은 진단 문구를 기록하며, 숫자로 검증한 `threadId`와 `channelId`를 포함합니다. 사용자 입력, 대화 제목과 본문, 오류 원문, 인증 정보는 진단 필드로 받지 않습니다.
실행을 구분하는 정보는 로컬 파일에만 붙입니다. 상태 조회는 실행 중인 앱의 기록만 고르고, 결과에는 실행 구분 정보를 출력하지 않습니다.
읽음 동기화는 이번 실행에서 경로별로 마지막에 확인한 상태만 보관합니다. 로그가 쌓이거나 교체될 때 원래 기록 시각을 유지해 다시 남기므로, 상태 조회는 최근 512 KiB만 읽어도 해당 상태를 확인할 수 있습니다.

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
> 2. **안전한 딥링크 & 첨부 URL 검증**: `DoorayDeepLinkResolver` / `DeepLinkValidator`는 `config.json`에서 테넌트 도메인을 동적으로 읽고 `channelId`·`memberId`가 엄격한 ASCII 숫자일 때만 `dooray-messenger-pubo://` 링크를 생성하며, 첨부 링크는 `http`/`https`와 유효 호스트만 허용합니다. 보드는 알림의 호스트와 계정 세대가 현재 계정과 일치할 때만 해당 대화방을 엽니다. 같은 호스트에서 계정을 바꿔도 이전 계정의 알림은 새 대화방 정보로 갱신하거나 묶지 않습니다.
>    설정에서 선택된 조직이 바뀌면 이전 주소를 재사용하지 않습니다. 새 주소가 유효해질 때까지 대화방 링크를 만들지 않습니다.
> 3. **TCC 우회 없음**: macOS 전체 디스크 접근 권한이 없으면 우회하지 않고 `⚠️ 권한 필요` 상태로 대기하며 3초마다 안전하게 재확인합니다.
