# DoorayBoard 아키텍처 & 보안 모델

DoorayBoard는 외부 패키지 의존성(`.package(` 금지) 없이 `Foundation` + `AppKit` + `Carbon` + `SQLite3`만으로 구성된 제로 디펜던시 모듈형 SwiftPM 앱([`Package.swift`](../Package.swift) · [`Sources/`](../Sources))입니다.

## 0. SwiftPM 모듈 구성 (`Sources/`)

| 타깃 | 파일 | 역할 |
|---|---|---|
| **`DoorayBoardCore`** *(순수 Foundation)* | [`DomainModels.swift`](../Sources/DoorayBoardCore/DomainModels.swift), [`SettingsSchema.swift`](../Sources/DoorayBoardCore/SettingsSchema.swift), [`Ports.swift`](../Sources/DoorayBoardCore/Ports.swift), [`ParsingAndClassification.swift`](../Sources/DoorayBoardCore/ParsingAndClassification.swift), [`TriageAndSummary.swift`](../Sources/DoorayBoardCore/TriageAndSummary.swift), [`LoginItemPolicy.swift`](../Sources/DoorayBoardCore/LoginItemPolicy.swift), [`AppUpdatePolicy.swift`](../Sources/DoorayBoardCore/AppUpdatePolicy.swift), [`BoardEngineContract.swift`](../Sources/DoorayBoardCore/BoardEngineContract.swift), [`BoardEngine.swift`](../Sources/DoorayBoardCore/BoardEngine.swift) ([`+Snooze`](../Sources/DoorayBoardCore/BoardEngine+Snooze.swift), [`+Enrichment`](../Sources/DoorayBoardCore/BoardEngine+Enrichment.swift), [`+ReadSyncAndFilter`](../Sources/DoorayBoardCore/BoardEngine+ReadSyncAndFilter.swift), [`+Lifecycle`](../Sources/DoorayBoardCore/BoardEngine+Lifecycle.swift), [`+Helpers`](../Sources/DoorayBoardCore/BoardEngine+Helpers.swift)) | 도메인 모델(`ChannelCard`, `SnoozedCard`, `PriorityTier`), 설정 스키마(`SettingsSnapshot`), 스와이프/요약/로그인/업데이트 정책, 포트 프로토콜, 멘션/발신자/웹훅 파서·분류기, `BoardEngine` 상태 머신(전역 상태·`RunLoop`·`AppKit` 의존 없음) |
| **`DoorayBoardAdapters`** *(OS/I/O 어댑터)* | [`SystemClock.swift`](../Sources/DoorayBoardAdapters/SystemClock.swift), [`StatSnapshot.swift`](../Sources/DoorayBoardAdapters/StatSnapshot.swift), [`ReadOnlySQLiteProbe.swift`](../Sources/DoorayBoardAdapters/ReadOnlySQLiteProbe.swift), [`UserDefaultsSettingsStore.swift`](../Sources/DoorayBoardAdapters/UserDefaultsSettingsStore.swift), [`UserNotedWatcher.swift`](../Sources/DoorayBoardAdapters/UserNotedWatcher.swift), [`DoorayLogWatcher.swift`](../Sources/DoorayBoardAdapters/DoorayLogWatcher.swift), [`DoorayDeepLinkResolver.swift`](../Sources/DoorayBoardAdapters/DoorayDeepLinkResolver.swift), [`FocusModeWatcher.swift`](../Sources/DoorayBoardAdapters/FocusModeWatcher.swift), [`GlobalHotKeyManager.swift`](../Sources/DoorayBoardAdapters/GlobalHotKeyManager.swift), [`DoorayAttachmentEnricher.swift`](../Sources/DoorayBoardAdapters/DoorayAttachmentEnricher.swift), [`DoorayThreadReplyWatcher.swift`](../Sources/DoorayBoardAdapters/DoorayThreadReplyWatcher.swift), [`AppleIntelligenceSummarizer.swift`](../Sources/DoorayBoardAdapters/AppleIntelligenceSummarizer.swift), [`ServiceManagementLoginItemManager.swift`](../Sources/DoorayBoardAdapters/ServiceManagementLoginItemManager.swift), [`GitHubReleaseUpdater.swift`](../Sources/DoorayBoardAdapters/GitHubReleaseUpdater.swift), [`MacWorkspaceAdapter.swift`](../Sources/DoorayBoardAdapters/MacWorkspaceAdapter.swift) | `usernoted` 읽기 전용 SQLite 워처, Dooray 로그 읽음/전환 동기화 워처, 알림 끈 방의 글타래 답글 보조 감시(`DoorayThreadReplyWatcher`), `config.json` 딥링크 리졸버, 집중 모드 워처, Carbon 글로벌 단축키, `:memory:` 쿠키 + WAPI 첨부·로그 조회기(`ChannelLogsFetching`), 온디바이스 Apple Intelligence 요약기(`FoundationModels`), `SMAppService.mainApp` 로그인 항목 관리자, `GitHubReleaseUpdater`(`SHA256SUMS.txt` 검증 + 원자적 번들 교체), `os.Logger` + `SESSION=` 마스킹 로거, `UserDefaults` 설정 저장소, macOS 작업 공간 어댑터 |
| **`DoorayBoardUI`** *(AppKit HUD & 프레젠터)* | [`DesignTokens.swift`](../Sources/DoorayBoardUI/DesignTokens.swift), [`AppKitBridge.swift`](../Sources/DoorayBoardUI/AppKitBridge.swift), [`BoardPresenterContract.swift`](../Sources/DoorayBoardUI/BoardPresenterContract.swift), [`Presenters.swift`](../Sources/DoorayBoardUI/Presenters.swift), [`StatusIconPresenter.swift`](../Sources/DoorayBoardUI/StatusIconPresenter.swift), [`InteractiveControls.swift`](../Sources/DoorayBoardUI/InteractiveControls.swift), [`BannerCardView.swift`](../Sources/DoorayBoardUI/BannerCardView.swift), [`BannerPanel.swift`](../Sources/DoorayBoardUI/BannerPanel.swift), [`BoardCardView.swift`](../Sources/DoorayBoardUI/BoardCardView.swift), [`BoardHeaderView.swift`](../Sources/DoorayBoardUI/BoardHeaderView.swift), [`BoardStandbyView.swift`](../Sources/DoorayBoardUI/BoardStandbyView.swift), [`BotTickerBarView.swift`](../Sources/DoorayBoardUI/BotTickerBarView.swift), [`DedicatedBoardPanel.swift`](../Sources/DoorayBoardUI/DedicatedBoardPanel.swift), [`OverlayCoordinator.swift`](../Sources/DoorayBoardUI/OverlayCoordinator.swift), [`AppSessionCoordinator.swift`](../Sources/DoorayBoardUI/AppSessionCoordinator.swift) | `DefaultBoardPresenter` / `DefaultBannerPresenter` / `StatusIconPresenter` 뷰 상태 매핑, 포커스 비탈취 `NonActivatingOverlayPanel`, 배너·전용 보드 뷰/패널, `OverlayCoordinator` 이펙트 실행기, `AppSessionCoordinator` 세션 배선 (`DoorayBoardAdapters`·`SQLite3` 비의존) |
| **`DoorayBoard`** *(실행 타깃)* | [`CLIOptions.swift`](../Sources/DoorayBoard/CLIOptions.swift), [`SingleInstanceLock.swift`](../Sources/DoorayBoard/SingleInstanceLock.swift), [`AppDelegate.swift`](../Sources/DoorayBoard/AppDelegate.swift) ([`+Menu`](../Sources/DoorayBoard/AppDelegate+Menu.swift), [`+Actions`](../Sources/DoorayBoard/AppDelegate+Actions.swift)), [`DoorayBoardMain.swift`](../Sources/DoorayBoard/DoorayBoardMain.swift) | CLI 인자 파서(`CLIParser`), POSIX 단일 인스턴스 락(`SingleInstanceLock`), `SIGTERM`/`SIGINT` 처리, 메뉴 막대/시스템 옵저버/앱 조립 루트(`AppDelegate`) |
| **`DoorayBoardScreenshots`** *(보조 실행 타깃)* | [`DoorayBoardScreenshotsMain.swift`](../Sources/DoorayBoardScreenshots/DoorayBoardScreenshotsMain.swift) | `docs/images/*.png` 4종 및 오리지널 `AppIcon.iconset`을 오프스크린 렌더링하는 독립 생성 도구 |

---

## 1. 전체 데이터 흐름

```mermaid
flowchart LR
    UN["macOS usernoted DB<br/>(db2/db · 읽기 전용)"] -->|"kqueue + 2.0s 완화 폴링"| UNW["UserNotedWatcher<br/>(DoorayBoardAdapters)"]
    DL["Dooray Messenger<br/>log.log + YYYY-MM-DD.log"] -->|"inode/offset tail 감시"| DLW["DoorayLogWatcher<br/>(DoorayBoardAdapters)"]
    DND["macOS DoNotDisturb<br/>Assertions.json (읽기 전용)"] -->|"kqueue 감시"| FMW["FocusModeWatcher<br/>(DoorayBoardAdapters)"]
    DC["Dooray Cookies + config.json<br/>(인메모리 SQLite :memory:)"] -->|"WAPI /channel/{id}/logs"| ENR["DoorayAttachmentEnricher<br/>(DoorayBoardAdapters)"]

    UNW -->|"NotificationWatcherEvent"| APP["AppDelegate<br/>(DoorayBoard)"]
    DLW -->|"ReadSyncEvent"| APP
    FMW -->|"집중 모드 상태"| APP
    HK["GlobalHotKeyManager<br/>(Carbon ⌃⌥⌘B/P/C/Z/O)"] -->|"HotKeyAction"| APP
    ENR -->|"첨부 보강 결과"| ENG["BoardEngine<br/>(DoorayBoardCore)"]
    APP --> ENG

    ENG -->|"[BoardEffect]"| OC["OverlayCoordinator<br/>(DoorayBoardUI)"]
    OC -->|"전용 보드 모드"| BP["DedicatedBoardPanel<br/>(NSPanel · nonactivatingPanel)"]
    OC -->|"배너 모드"| TP["BannerPanel<br/>(NSPanel · nonactivatingPanel)"]
```

---

## 2. 핵심 모듈 역할

### ① `UserNotedWatcher` (신규 알림 감지)
- `~/Library/Group Containers/group.com.apple.usernoted/db2/db`를 반드시 `SQLITE_OPEN_READONLY`로만 열고 쿼리 직후 닫습니다.
- 디렉터리 및 WAL `kqueue` 감시(`DirectoryEventMonitor` + `FileEventMonitor`, `dirSource == nil` 중복 생성 방지, `.delete`/`.revoke`/`.rename` 재오픈 시 즉시 타이머 완화 재조정, `isRunning` 수명 가드, `60ms` 버스트 디바운스) + 적응형 `stat(db, db-wal)` 백업 폴링(`kqueue` 활성 시 `15.0s`/`30.0s`, 파일이 일시 부재할 때도 `kqueue` 주기 유지, 저전력·잠자기 시 완화·중단)을 병행하며, 한 배치 알림(`LIMIT 20`)은 `BoardEngine.showBatch`로 단일 보드 재렌더링으로 처리합니다. `db` inode가 교체되면 `appId`와 `lastSeenRecId`를 자동 재초기화하며, TCC 권한 거부·오류 상태에서는 `kqueue` 이벤트를 포함해 3초 재시도 간격을 엄격히 지킵니다.
- `currentStatus`는 `NSLock`(`statusLock`)으로 보호해 워처/메인 스레드 간 데이터 레이스를 차단하고(`watching` 상태의 동일 `appId` 내 `lastRecId` 진행은 불필요한 `.statusChanged` 및 보드 재렌더링 생략), `deinit`에서는 `queue.sync` 데드락을 피하기 위해 `stopLocked()`를 직접 호출하며, SQLite `BUSY`/`LOCKED` 시 시그니처를 커밋하지 않고 재시도합니다.
- 시작 시 `COALESCE(MAX(rec_id), 0)`로 커서를 잡고, 이후 배지 전용/파싱 불가 행이 있어도 조회한 최대 `rec_id`까지 커서를 전진시켜 무한 재조회를 방지합니다.
- `record.data` 바이너리 plist에서 제로 카피 파서로 `req.titl`, `req.subt`, `req.body`를 추출합니다.

### ② `DoorayLogWatcher` (읽음 동기화 & 유령 알림 차단)
- `~/Library/Logs/Dooray Messenger/log.log`와 최신 일별 로테이션 로그(`YYYY-MM-DD.log` · 후미 8MB/256KB 청크 스트리밍 시드 시 `"노티 :: {"` 라인만 디코딩, 전이 시드는 현재 `log.log`에서만 수집)를 읽어 `제목 ↔ channelId` 매핑을 구축하고 O(1) 정규화/접두어 제거 인덱스(`normalizedTitleKeys`/`strippedTitleKeys`/`longTitleKeys` — `<80` UTF-16 제목은 긴 제목 스캔 생략) 및 60ms `kqueue` 디바운스(`isUsingKqueueMode` 자동 복구)로 조회하며 `SettingsStorePort`(`UserDefaults`, 총 36개 키)에 1초 디바운스로 캐시합니다(최근 사용 시각 `titleLastSeenAt` 기준으로 `"Dooray! News"`를 보존하며 청크 끝 배치 정리로 메모리·`UserDefaults` 모두 최대 500개 상한 유지, `lastReadAtByChannel`은 200개 초과 시 12시간 경과 항목 정리). `ChannelTitleMatcher`로 줄바꿈·멀티테넌트 태그·macOS `usernoted` 128자 잘림 글타래 제목(`<방> | ...`)을 원문 로그 제목과 매칭하고, 글타래 ID가 아직 미수집된 경우 카드 클릭 시 부모 대화방 `channelId`로 안전 폴백합니다.
- `stat` 사전 확인 및 바이트 프리필터로 불필요한 파일 열기/문자열 디코딩을 줄이고, 열 때는 `FileHandle`을 연 뒤 해당 FD에 `fstat`을 수행해 실제 읽은 오프셋·inode 기준 스냅샷을 갱신함으로써 로테이션 시점의 `stat`/`open` TOCTOU 레이스를 차단합니다. raw `Data` 버퍼(`partialDataBuffer`)에서 `0x0A` 기준으로 잘라 한글 멀티바이트 UTF-8 깨짐을 방지하며, `.rename`/`.delete`/`.revoke` 이벤트를 처리합니다.
- `TenantDataStore.data :: Set`과 `CountStore.data :: Set`의 2줄 레코드를 추적하며, `->`를 포함한 무관한 메타데이터 라인이나 `[` 타임스탬프 라인이 끼어든 경우에도 `pendingBlock`을 조기 종료하지 않고 다음 유효 라인과 일반 파서를 통과시킵니다(`.tenantData`는 strict ASCII 숫자일 때만 `activeChannelId`로 인정하고 `"A" -> "A"` 중복 전이를 무시하며 `"null"`/`""` 전환 시 활성 채널을 비움).
- Electron 뷰 재로드 직후(`DEEP LINK ::`·`ViewUrlStore.data` 등 후 `5.0s` 이내)에 발생하는 첫 `TenantDataStore` 수화(`isAwaitingPostReloadChannelSync`)는 `activeChannelId`만 갱신하고 즉시 `.channelRead` 이벤트를 발생시키지 않으며, 실제 `CountStore` 안 읽음 수 감소(`newCount < oldCount`, 글타래 모아보기 `1000000000000000001` 제외)가 뒤따를 때만 해당 방을 읽음 처리합니다. 또한 재로드 중 `CountStore`가 일시적으로 `N -> 0 -> N`으로 깜빡여 미확인 카드를 모두 지우는 현상을 막기 위해, `CountStore` `0` 전이는 타임스탬프가 고정 기록된 디바운스(`1.2s`, 재로드 직후 `5.0s` 구간에서는 `3.0s`) 후에도 `0`일 때만 `allReadBefore(timestamp)` 및 `lastAllReadAt`을 확정하고, 그 이후 도착한 새 알림은 보호하며, 그사이 `newCount > 0` 복구나 로그 로테이션/`stop()` 시 대기 작업을 즉시 취소합니다.
- 방별 `lastReadAt`과 확정된 `lastAllReadAt`을 기록해 이미 읽은 뒤 늦게 flush된 macOS 알림은 `1.5s` 창 안에서 걸러냅니다. 보드 카드 및 첨부 링크 클릭 시에는 카드를 선제 삭제하지 않고 실제 읽음 동기화 또는 명시적 닫기 시점까지 유지합니다.

### ③ `DoorayAttachmentEnricher` & `DoorayThreadReplyWatcher` (첨부 보강 & 알림 끈 방 글타래 감시)
- `Dooray! News` 및 봇/웹훅성 대화방(`NotificationClassifier.isBotLike` / `shouldEnrich`)에 대해 `channelId`가 확보되면 `config.json`의 `StatSnapshot` 변경 감지로 최신화된 `DoorayDeepLinkResolver.apiHost`에서 도출한 호스트 후보 목록으로 Dooray Messenger 로컬 `Cookies`(및 `Cookies-wal` 변경 감지, `sqlite3_backup_init` `:memory:` 복제, 동일 시그니처 900초 TTL 캐시, 거부 캐시가 비어 있을 때 디스크 `stat` 생략)를 읽어 `/messenger/v1/api/channel/<channelId>/logs?limit=10`를 비동기 조회합니다. 채널별 인플라이트 병합(coalescing), 신선한 캐시 히트 우선 + 미스 시 실시간 WAPI 폴백, 재시도 작업까지 확장된 `purgeGeneration` 스테일 캐시 차단, `bot.name`/`sender.bot.name`/`senderName` + 첨부 제목/본문 보조 매칭, 30초 네거티브 미스 캐시 및 401/403 60초 백오프·301–308 시 즉시 쿠키 캐시 무효화를 수행합니다.
- **`DoorayThreadReplyWatcher`**: 알림이 꺼져 `usernoted` / `노티 ::`를 발생시키지 않는 대화방에서 사용자가 최근 열거나 작성한 글타래를 `DoorayLogWatcher`의 `TenantDataStore` 채널 전환(`.channelTransition`, 글타래 모아보기 `1000000000000000001` 제외)으로 최대 6개(4시간 TTL)까지 추적하며 추적 대상이 없을 때는 안전 타이머를 즉시 해제합니다. 이후 `CountStore` 안 읽음 수 증가(`.unreadCountIncreased`, 디스플레이 잠자기/저전력 시 중단, `pendingUnreadDelta` 누적 대비 OS 알림 커버량 비교로 부분 커버 시 누락 없는 WAPI 조회) 또는 60초 안전 폴링 시 TTL 정리 후 `ChannelLogsFetching`으로 새 seq 답글을 조회해 본인 메시지·이미 읽은 채널·동일 채널 및 12자 이상 OS 중복 알림(빈 본문 제외)을 제외한 동료 답글(첨부 텍스트 내 멘션 포함)을 보드에 즉시 표시합니다.
- `sentAt`(±120초)과 정규화된 텍스트(`DoorayTextNormalizer.normalizeMentions`)로 매칭하며(15초 시간 폴백은 한쪽 텍스트가 비어 있을 때만 허용), 첫 조회에서 아직 반영 전이면 1.0초 후 1회 재시도합니다.
- 추출한 `attachments[0]`의 `title`, `text`(`fields`가 있을 때도 본문/필드 병합 + `extraSearchableText` 검색 보존, 없으면 `pretext` → `fallback` 폴백), `titleLink`, `color` 및 추가 첨부 개수(`extraCount`)를 카드/배너·보류 카드(`snoozedCards`)에 반영하고, 보류 중인 카드가 첨부 텍스트의 본인 멘션 키워드로 P1 `@멘션`으로 승격되면 보드로 즉시 자동 복귀시킵니다.

### ④ `NotificationClassifier`, `FocusModeWatcher`, `GlobalHotKeyManager` & `BoardEngine`
우선순위는 **`고정 카드` · `VIP 대화방` 우선 → `@멘션` (P1) < `1:1 DM` (P1) < `그룹` (P2) < `BOT` (P3)** 순으로 정렬됩니다.

| 우선순위 | 조건 | 보드/배너 표현 |
|---|---|---|
| **P1 `@멘션`** | 정규화된 본문 또는 첨부(`extraSearchableText` 포함)에 사용자 지정 `mentionKeywords` 또는 유니코드 스칼라 경계 검증된 `@Channel`/`@All`(옵션) 포함 | 주황색 테두리 · 좌측 3.5pt 강조선 · `@멘션` 배지 · 펄스 애니메이션 · 본문/첨부/배너 주황 강조 |
| **P1 `DM`** | 봇 패턴이 아니면서 유효한 발신자 접두어(`MessageParser.extractSenderPrefix`)가 없는 1:1 메시지 | 파란색 테두리 · 좌측 3.5pt 강조선 · `DM` 배지 · 펄스 애니메이션 |
| **P2 `그룹`** | 봇이 아니면서 유효한 `"보낸사람: "` 접두어(`DEV/OPS`, `이름/팀` 등 내부 `/` 포함), 그룹/스레드/조직·기술 토큰 제목, 봇 접두/접미 웹훅 발신자 또는 한국어 그룹방 시스템 이벤트인 메시지 | 기본 카드 톤 · 발신자 색상 분리 · 시간 경과 시 시각 감쇠 |
| **P3 `BOT`** | `Dooray! News`, `Dooray!` 접두 제목·발신자, 알람/웹훅 발신자, 크로스룸 브로드캐스트 학습 봇 또는 모니터링 제목 패턴(300초 창 반복 봇 메시지는 미보강·상이 텍스트 웹훅 병합을 피한 뒤 `repeatCount` `×N` 합치기) | 미고정 시 하단 `BOT N건` 요약 바로 분리 (`isPinned` 시 메인 영역 상단 유지, 클릭 시 바로 이동 + 개별 관리 서브메뉴) |

- **온디바이스 AI 요약 (`AppleIntelligenceSummarizer`)**: `FoundationModels`와 `@Generable` 구조화 출력(`GeneratedCardSummary`: 요약 본문 + 행동 태그 `summaryActionTag`)을 `#if canImport(FoundationModels)` + `#available(macOS 26.0, *)`로 격리해 `P1 > P2 > P3` 우선순위 단일 워커 큐·`4.0s` 버스트 디바운스·카드별 취소(`cancelSummary` → `.transientSkip`)·`TimeoutRaceState`(`pendingResult` 기반 lost-wakeup 해소) 비차단 15초 타임아웃(`SummaryTimeoutError` → `.failed` 및 중복 호출 팬아웃)·저전력/발열 스로틀링(`isThrottled`, 저전력 해제 시 자동 재개/사전 워밍)·stale-while-revalidate 기존 요약 보존·컨텍스트 초과 시 콤팩트 프롬프트 재시도·다중 메시지 잡음 필터(`isTrivialAckBody`) 및 봇 기본 발신자(`"봇"`)·URL 마스킹(`sanitizeForPrompt`)·플레이스홀더 행동 태그(`"해당 없음"` 등) 제거·대기 `LanguageModelSession` 사전 워밍(`prewarm()`)을 수행합니다.
- **필터·제외 키워드·VIP·프라이버시·사용자 방해 금지·일시정지 캐치업 & 사운드**: `FilterMode`는 `우선순위 정렬 (전체)` · `사람 대화만 (BOT 제외)`(`.humanOnly`) · `1:1 DM · @멘션만`을 지원하며, `mutedKeywords`로 특정 문구/봇 노이즈를 자동 제외할 수 있습니다(VIP 대화방 예외). **VIP 대화방**(`vipChannelTitles`, `ChannelTitleMatcher` 및 `memberId` 백필 일관 동기화)은 필터와 무관하게 보드에 우선 유지·표시됩니다. **프라이버시 모드**(`privacyModeEnabled`)를 켜면 카드와 배너 본문을 `"새 메시지 N건"` / `"새 알림"`으로 마스킹하고 배너 높이도 단일 줄로 축소 계산합니다. 대화방별 영구 숨김(`hiddenChannelTitles`)·만료 시각 기반 일시 알림 끄기(`mutedUntilByTitle`)·사용자 지정 방해 금지 시간(`QuietHoursOption.custom` · 시작/종료 분 · 평일만 적용)·알림 사운드 선택(`alertSoundName`)을 제공하며, 일시정지/집중 모드/방해 금지 중 도착한 알림은 전용 `pausedArrivals` 버퍼(최대 50건, 메모리 압박 시 5건 유지)와 `pausedCatchUpSummary` 요약을 생성해 해제 시 즉시 복원 안내를 제공합니다(유예 시간 인식 `nextAutoExpireDate`와 `onMaintenanceScheduleNeedsUpdate`로 수요 기반 타이머를 즉시 재예약).
- **CLI 원격 제어 및 JSON 진단**: `--pause`, `--resume`, `--hide`, `--show`, `--privacy [on|off|toggle]` 명령을 `DistributedNotificationCenter`(`io.github.ddangjin.dooray-board.remote-control`)로 실행 중인 인스턴스에 안전하게 전달하며, `--status --json`으로 민감 정보(쿠키·본문·도메인) 없이 구조화된 JSON 상태를 출력합니다. `GitHubReleaseUpdater` / `AppUpdatePolicy`는 `/`, `\`, `..` 경로 탈출 릴리즈 에셋명을 차단하고 `expectedContentLength` 조기 초과 검사 및 `NSLock` 기반 프로세스 출력을 보호합니다.

- **`FocusModeWatcher`**: `~/Library/DoNotDisturb/DB` 디렉터리와 `Assertions.json` 파일을 함께 `kqueue` 감시(`DirectoryEventMonitor` + `FileEventMonitor`, 미연결 시 30초 폴백 타이머 자동 활성)하고 `Assertions.json`의 모든 `data` 항목 및 `assertionDetailsUserVisibleEndDate` 만료 타이머를 읽기 전용 파싱(`parseAssertionsData`)해 macOS 집중 모드 상태를 실시간 동기화하며(`syncWithMacOSFocus`), Full Disk Access 미허용 시(`.noAccess`) 상태를 비활성(`false`)으로 초기화하고 스핀 루프 없이 대기합니다. 방해 금지 스케줄과 집중 모드 1시간 일시 해제는 서로 다른 키(`quietHoursOverrideUntil` / `focusSyncOverrideUntil`)로 격리됩니다.
- **`GlobalHotKeyManager`**: Accessibility 권한 요청이 필요한 Event Tap 대신 `Carbon.HIToolbox` (`RegisterEventHotKey`)로 `⌃⌥⌘B/P/C/Z/O` 글로벌 단축키를 등록합니다(화면 잠금 중 자동 무시, `⌃⌥⌘Z` 되돌리기/최근 회수는 보드·배너 모드 모두 지원).
- **카드 임시 보류(`snoozedCards`) & 되돌리기 이력(`dismissedHistory`)**: 카드별 `⏰ 보류`(15분/30분/1시간/3시간 + `ContextualSnoozeHelper` 문맥 시간대)는 동일 채널 병합·중복 방지 및 일회성 타이머·기상/시각 변경 동기화로 자동 복귀하며(`.banner` 모드에서는 `.showBanner` 이펙트로 전달), 첨부 보강·재분류·`dmAndMentionOnly` 필터·읽음 동기화와 대칭 동작합니다. 닫히거나 정리된 카드는 `.reversed()` 순서 보존으로 최대 15건까지 보관(`dismissedHistory`)하며, 일일 확인 건수 중복 방지 집합(`countedHandledMessageOrder`, FIFO 2000)과 함께 메모리 압박 시 FIFO 상한을 자동 축소합니다.
- **표시 방식 전환(`switchDisplayMode`)**: 전용 보드와 배너 모드를 오갈 때도 `cards` 큐를 유지하며, 전용 보드 재선택 시 숨김 상태를 자동 해제합니다.

---

## 3. 포커스 비탈취, Calm UX & UI 불변 규칙

- `DedicatedBoardPanel`과 `BannerPanel` 모두 `NonActivatingOverlayPanel`(`NSPanel` `.borderless`, `.nonactivatingPanel`, `canBecomeKey = false`, `canBecomeMain = false`)에 `.darkAqua` 외관과 명시적 흰색/알파 텍스트 색상을 적용해 macOS 라이트/다크 모드에 상관없이 동일한 HUD 가독성을 유지하며 `orderFrontRegardless()`로만 표시됩니다.
- 비활성 패널 위에서도 단일 클릭이 즉시 동작하고 VoiceOver가 모든 내부 버튼과 본문을 탐색할 수 있도록 컨테이너 뷰(`BoardCardView`, `BannerCardView`, `BotTickerBarView`)는 `NSAccessibilityGroup` 컨테이너(`isAccessibilityElement = false`, `.group`, 요약 `accessibilityLabel`)로 동작하고 개별 제어 뷰(`PillActionButton`, `ClickablePillView`, `ClickableAttachmentBox`, `HoverTrackingHeaderView`)가 `acceptsFirstMouse(for:) -> true`, `mouseDown(with:)`, `NSAccessibility` 액션을 구현하며 `visibleRect` 기준 `.assumeInside` 호버 동기화, 모달 메뉴 종료 후 호버 재동기화, `viewDidHide()` 호버 정리를 수행합니다.
- **Calm UX, 제로-티어다운 렌더링 & 실시간 손쉬운 사용**: `BoardCardView`, `BoardStandbyView`, `BannerPanel`, `QuickControlPanel` 모두 상태 변화 시 전체 서브뷰 트리를 해체·재생성하지 않고 제자리 패칭(`patchDynamicCardState`, `timeLabel` 문자열 디핑, `lastFontMultiplier` 캐싱, `RenderKey` diff 스킵, 영속 레이블·Liquid Glass 표면 유지)으로 CPU·메모리 오버헤드를 최소화합니다. `DedicatedBoardPanel`은 단일 렌더링 병합(`OverlayCoordinator.apply`, 비보드 모드 `relayout` 스킵)·세로 좁은 화면(`<700pt`) 1열 / `<1080pt` 2열 / `>=1080pt` 3열 스크롤 격자·울트라와이드 소수 카드 중앙정렬(`1–2개 <=1760pt`, `3개 <=2240pt`) 및 12+ 카드 5–6열 동적 격자·세로 트랙패드 스크롤 패스스루(`scrollWheel`)·카드 확장 시 최신(하단) 메시지 스크롤·`이전 메시지 N건 생략됨` 헤더·`×N` 반복 배지·좁은 카드 숨기기 아이콘 축소·첨부 `+N` 고정 필 및 호스트 캡션·호버 시 토스트 타이머 일시정지·분 정각 정렬 `clockTimer`를 제공합니다. `BoardCardView`·`BoardHeaderView`·`QuickControlPanel`·`StatusIconPresenter`는 SF Symbol 배지(이모지 제거), `VIP 지정/해제`·`전체 대화 복사`·`첨부 링크 복사`·`AI 요약 복사` 컨텍스트 메뉴, 헤더 우측 `NSGlassEffectContainerView` 그룹핑(`840pt` 미만 모니터 제목 축약) 및 일시정지 기간 메뉴, 대기 화면 동시 `"필터 초기화"` + `"보류 알림 모두 지금 보기"` 듀얼 CTA 및 동적 너비 래핑, 그리고 Apple `Reduce Motion` / 실시간 `Increase Contrast`(네이티브 글래스 테두리 보강 포함 >=0.85 대비) / `Reduce Transparency`(1.0 불투명 `.continuous` 폴백) / `Differentiate Without Color`(`"지연 · "` 접두어, 메뉴 막대 `@멘션`/`DM` 심볼 구분, 헤더 `@멘션 N · DM M` 표기) / 완전한 VoiceOver(`accessibilityTitleUIElement`, 8종 카드 커스텀 액션, 이모지 제거 라벨)를 엄격히 준수합니다.
- **화면 잠금 및 공유 보호**: `com.apple.screenIsLocked` / `sessionDidResignActiveNotification` 수신 시 큐를 유지한 채 오버레이를 즉시 숨기고 잠금 해제 시 단일 패스로 복원하며, 디스플레이 잠자기 시 `autoExpireTimer`까지 중단해 에너지를 절감하고 `hideFromScreenSharing` 설정에 따라 `NSWindow.SharingType.none`/`.readOnly`를 전환합니다.
- `DedicatedBoardPanel`은 `screen.frame` 전체를 덮고 `QuickControlPanel`은 영속 `NSGlassEffectView` / `NSGlassEffectContainerView` 표면 재사용 + 상단 업데이트 공지 배너(`footer` 잘림 방지) + 일시정지 캐치업 요약 + 단일 패스 인라인 최근 서랍 + 프라이버시 모드 토글을 제공합니다. `SettingsWindowController`는 macOS 네이티브 `.preference` 툴바 스타일(SF Symbol 4탭) · 화면 `minY`/`maxY` 클램핑 창 크기 조절 · `display`/`system` 스크롤뷰 · `모두 해제` 확인 경고창 · 제외 키워드/사운드/사용자 방해 금지 시간/최근 대화방 VIP 1클릭 지정을 제공합니다. `BannerPanel`은 `screen.visibleFrame` 위에서 영속 레이블 패칭·프라이버시 높이 측정·좌우 인셋 GPU `transform.scale.x` 2.5pt 둥근 진행률 바(`reduceMotion` 시 애니메이션 생략)·가로 스와이프 및 클릭 눌림 피드백을 수행하며, 메뉴 막대 아이콘(`StatusIconPresenter`)은 고정폭 숫자 카운트·`.warning` 권한 경고 색조·`Differentiate Without Color` 심볼 분기를 지원합니다.
- **다중 모니터 식별, 런치 인자 안전성 & 프로세스 수명**: 동일 모델명 모니터 구분을 위해 `targetDisplayName`과 `NSScreenNumber`(`targetDisplayId`)를 함께 저장하며, LaunchServices의 `-psn_*` 실행 인자를 무시하고, `SIGTERM`/`SIGINT` 수신 시 `NSApp.terminate`로 정상 종료하며, 단일 인스턴스 잠금(`/tmp/dooray-board-<uid>.lock`)은 `O_NOFOLLOW | O_NONBLOCK`, `S_IFREG`/UID 검증 및 `fchmod(0o600)`로 생성·유지합니다.

---

## 4. 개인정보 보호 및 보안 보장

1. **임시 파일 미생성 & 쿠키 비노출**: Dooray `Cookies` DB는 `sqlite3_backup_init`으로 `:memory:`에 복제해 읽기 전용으로만 조회하며, `SESSION` 쿠키 값은 디스크·로그·`UserDefaults` 어디에도 남기지 않습니다.
2. **안전한 딥링크 검증**: `DoorayDeepLinkResolver` / `DeepLinkValidator`는 `config.json`에서 테넌트 도메인을 동적으로 읽고, `channelId`와 `memberId`가 엄격한 ASCII 숫자일 때만 `dooray-messenger-pubo://` URL을 생성합니다.
3. **첨부 URL 스킴 검증**: 첨부 링크(`titleLink`)는 `http` 또는 `https` 스킴과 유효한 호스트가 있을 때만 클릭 열기를 허용합니다.
4. **TCC 우회 없음**: macOS 전체 디스크 접근 권한이 없으면 우회하지 않고 `⚠️ 권한 필요` 상태로 대기하며 3초마다 안전하게 재확인합니다.
