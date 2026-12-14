# DoorayBoard

Dooray Messenger의 미확인 알림을 포커스 비탈취 상시 보드 또는 배너로 통합 관리해 중요한 메시지를 놓치지 않도록 돕는 도메인이다.

## Language

### 알림과 카드

**Notification (알림)**:
Dooray Messenger에서 도착한 개별 메시지 알림 이벤트.
_Avoid_: Message Event, Alert Item

**Channel Card (대화방 카드)**:
동일한 대화방의 미확인 알림을 하나로 묶어 표시하는 단위.
_Avoid_: Group, Board Group, Room Card, Toast

**Banner (배너)**:
배너 표시 방식에서 화면 모서리에 일시적으로 띄우는 단발성 알림 오버레이.
_Avoid_: Toast, Popup

**Attachment Enrichment (첨부 보강)**:
뉴스·봇성 대화방 알림에 원본 첨부 메타데이터(제목, 본문, 링크, 색상)를 사후 결합하는 과정이며, 본인 멘션 키워드가 발견되면 Mention 우선순위로 승격될 수 있다.

**Thread Reply (글타래 답글)**:
기존 대화방의 하위 글타래(`<부모방> | <글타래 주제>`)에 달린 답글 알림이며, `DoorayThreadReplyWatcher`와 macOS `usernoted` 경로가 수집·중복 병합해 보드·배너·다시보기 이력에 일관되게 표시한다.

### 우선순위와 분류

**Priority Tier (우선순위 등급)**:
대화방 카드와 알림의 긴급도 순위로 `P1(Mention, Direct Message) > P2(Group) > P3(Bot)` 체계를 따른다.

**VIP Channel (VIP 대화방)**:
사용자가 우선 보호 대상으로 등록한 대화방으로, 필터 모드(`humanOnly`/`dmAndMentionOnly`)와 `mutedKeywords` 제외 규칙을 우회해 항상 표시되며 부모 대화방 지정 시 하위 글타래에도 상속된다.

**Pinned Card (고정 카드)**:
사용자가 상단에 고정해 둔 대화방 카드로, 우선순위 등급과 무관하게 최상단에 유지되며 BOT 대화방이라도 Bot Ticker로 내려가지 않고 일반 정리(Clear) 시 보호된다.

**Bot Ticker (BOT 요약 바)**:
메인 보드 영역에 비-BOT 카드 또는 고정 카드가 하나 이상 있을 때 미고정 P3 BOT 카드를 하단에 접어 모아 표시하는 요약 영역이다. BOT 카드만 존재할 때는 요약 바로 접지 않고 메인 영역에 직접 표시한다.

**Hidden Channel (숨긴 대화방)**:
보드와 배너에서 표시를 영구적으로 제외하도록 사용자가 지정한 대화방(하위 글타래에도 자동 상속됨).
_Avoid_: Muted Channel, Mute

**Temporary Mute (일시 알림 끄기)**:
지정한 만료 시각까지만 해당 대화방과 하위 글타래 알림을 임시로 가리는 상태이며, 만료되거나 취소되면 알림 표시가 재개된다.

### 카드 수명과 동작

**Card Activation (카드 활성화)**:
사용자가 카드를 선택해 Dooray Messenger의 해당 대화방으로 이동하는 동작이며, 카드를 선제 삭제하지 않고 실제 읽음 동기화 또는 명시적 닫기 시점까지 유지한다.

**Read Sync (읽음 동기화)**:
사용자가 Dooray Messenger에서 대화방 또는 전체 알림을 실제로 읽어 해당 카드가 보드에서 자동 제거되는 이벤트이며, 되돌리기 이력 대상에 포함되지 않는다.

**Read Suppression Window (읽음 지연 억제 창)**:
읽음 동기화 직후 운영체제 알림 경로에서 뒤늦게 전달되는 유령 알림을 차단하는 짧은 보호 구간(1.5초).

**Dismiss (닫기)**:
사용자가 개별 또는 가시 상태의 카드를 수동으로 보드에서 제거하는 동작이며, 되돌리기 이력에 보관된다.

**Clear (정리)**:
보드의 카드를 일괄 제거하는 동작으로, 일반 정리는 고정 카드를 유지하고 강제 전체 정리만 고정 카드까지 함께 제거한다.

**Snoozed Card (보류 카드)**:
지정 시각까지 보드에서 일시 연기해 둔 대화방 카드로 영구 숨김(Hidden Channel)과 구분된다. 보류 중 해당 대화방에 새 알림이 도착하거나 첨부 보강으로 `P1(Mention)`으로 승격되거나 지정 시각이 도래하면 자동 복귀하며, 읽음 동기화가 발생하면 복귀 없이 제거된다.
_Avoid_: Deferred Card, Muted Card

### 표시 방식과 억제 상태

**Display Mode (표시 방식)**:
미확인 알림을 상시 전용 보드(Dedicated Board)로 띄울지 단발 Banner로 띄울지 결정하는 표현 모드로, 모드를 전환해도 미확인 대화방 카드 큐는 유지되며 전용 보드 재선택 시 보드 숨김 상태는 자동 해제된다.

**Alert Pause (알림 일시정지)**:
수동 일시정지, 방해 금지 시간대(Quiet Hours), 또는 macOS 집중 모드 연동(Focus Sync)에 의해 신규 알림 표시가 억제되는 상태.

**Paused Catch-up (일시정지 캐치업)**:
알림 일시정지 동안 수신한 알림을 별도 버퍼에 모아 두었다가 일시정지 해제 직후 요약 토스트와 빠른 제어 배너로 한 번에 꺼내 보는 기능.

**Privacy Mode (프라이버시 모드)**:
주변 시선 노출을 막기 위해 전용 보드·배너·봇 티커·빠른 제어·헤더 Undo/보류 메뉴·메뉴 막대 툴팁·VoiceOver에서 메시지 본문과 글타래 주제를 가리고 대화방 이름·중요도·시각만 표시하는 상태.

**Board Visibility (보드 숨김)**:
알림 수신과 카드 큐 유지는 계속하면서 전용 보드 창만 화면에서 감춘 상태.
_Avoid_: Pause
