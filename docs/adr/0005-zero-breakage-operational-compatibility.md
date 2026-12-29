---
status: superseded
---

# 100% 무중단 운영 하위 호환성 유지

> [!IMPORTANT]
> 아래 내용은 이전 리팩터링 당시의 결정입니다. 계정별 대화방 규칙 도입 이후에는 구형 설정·CLI 별칭·임시 잠금 파일을 지원하지 않습니다.
> 현재 설정과 설치 시 복구 조건은 [사용 안내](../USAGE.md), 서버 메시지 식별 기준은 [구조 설명](../ARCHITECTURE.md)을 따릅니다.

실사용 중인 DoorayBoard 환경의 외부 계약(macOS 앱 번들, TCC 권한, `LaunchAgent`, `UserDefaults` 설정, CLI, 프로세스 락)을 리팩터링 전후로 단 하나도 깨뜨리지 않는 **100% 무중단 하위 호환**을 강제한다. 내부 도메인 용어가 `Hidden Channel` 등으로 정규화되더라도 외부 저장소와 인터페이스의 물리적 키·플래그는 호환 어댑터가 그대로 보존한다.

## Compatibility Contract

- **앱 번들 및 서명/TCC**: Bundle ID(`io.github.ddangjin.dooray-board`), 설치 경로(`/Applications/DoorayBoard.app`), `DoorayBoard Local Signer` 코드 서명 및 기존 Full Disk Access(TCC) 권한 유지.
- **데몬 및 프로세스 수명**: `LaunchAgent` plist(`~/Library/LaunchAgents/io.github.ddangjin.dooray-board.plist`), 런타임 로그 경로(`~/Library/Logs/dooray-board.log`), 단일 인스턴스 락(`/tmp/dooray-board-<uid>.lock`, `O_NOFOLLOW | O_NONBLOCK`, `S_IFREG`/UID 검증, `0o600`).
- **설정 키 스키마**: 기존 `UserDefaults.standard` 27개 키 문자열 및 값 포맷 100% 유지(예: `Hidden Channel` 도메인 개념은 `UserDefaultsSettingsStore`에서 `"mutedTitles"` 키로 매핑, `"fullScreen"` 레거시 표시 방식 호환 유지).
- **CLI 인터페이스**: `--send-test`, `--clear`, `--simulate-read-channel`, `--simulate-read-all`, `--probe-enrich`, `--status`, `--version`, `--help`, `-psn_*` 무시 동작 및 종료 코드 유지.

## Considered Options

- **레거시 `UserDefaults` 키·CLI 일괄 정리 + 1회성 마이그레이션**: 내부 명명과 저장소 키를 일치시킬 수는 있으나, 구버전 롤백이나 교차 실행 시 기존 사용자 설정이 유실되거나 충돌한다.

## Consequences

- 리팩터링된 바이너리를 배포해도 기존 사용자의 설정 재입력, TCC 재승인, 자동화 스크립트 수정이 필요 없다.
- `UserDefaultsSettingsStore` 통합 테스트에서 27개 기존 키의 읽기/쓰기 라운드트립 호환성을 명시적으로 검증해야 한다.
