# 2026-12-28 통합 감사 후속 작업

기준 커밋은 `09575cc4`다. A와 B는 통합 감사 원문의 두 부록, 숫자는 원문 줄 번호다.
같은 원인과 증상을 한 행에 묶었다. 11월 원장의 224개와 과거 감사의 185건·51건은 이 표의 잔여 건수가 아니다.
완료는 해당 경로를 검사한 결과다. 실기는 계정, 호스트, 장치 또는 원본 데이터가 필요한 별도 판정이다.
정책·제품 결정과 지원 범위, 감사 당시 이미 동작한 항목도 남긴다.

세부 호출 경로와 검증 수치는 [렌더러와 Core](audit-render-followup.md),
[호환성 검사와 스냅샷](audit-compat-followup.md)에 기록했다.

## 사용자 상태와 재생

| ID | 원문 | 확인할 동작 | 상태 | 근거와 남은 범위 |
|---|---|---|---|---|
| D01 | A96 B172–178 | 창 간 재생목록 전환 후 이름·삭제·항목·옵션 대상 일치 | 완료 | `PlaylistStore.playlistsDidChange` 구독과 표시 ID 검증. `SettingsViewModelTests`에서 A의 이름이 B로 저장되는 실패를 먼저 재현하고 교차 선택·지연 명령·초안 보존을 확인했다. |
| D02 | A76–80 B238 | 화면보호기 백업 저장·복원 실패와 재시도 | 완료 | `ScreenSaverSelection`이 백업 성공 전 선택 변경을 거부하고 시스템 복원 성공 후 백업을 지운다. `ScreenSaverLogicTests`에서 실패·재시도, 재활성화, 직접 변경과 선택 없음 확인. 실제 ByHost는 변경하지 않았다. |
| D03 | A103 B240 | 선택·배정·목록·즐겨찾기·폴더 저장 실패 전달 및 재시작 | 완료 | 선택은 실제 표시를 유지하고 다음 실행에 복원될 값이 다름을 알린다. 나머지 편집은 원자적 저장 뒤 게시한다. `LibraryViewModelTests.testFailed…`로 쓰기 실패·재시도·재시작을 검증했다. 재생목록의 경과 시간 저장은 마지막 성공값으로 재시도하고 반복 실패는 한 번만 알린다. |
| D04 | A94 | 시작 시 선택 북마크 해석 실패 후 적용 표시 | 완료 | `DesktopPlaybackTests`에서 원본을 제거한 실제 북마크로 복원 실패를 확인했다. 현재 표시만 비우고 다음 시작의 재시도 값은 보존한다. |
| D05 | A95 | 프로젝트 ID 재사용 시 음량·배속 초기화 | 완료 | 라이브러리 쓰기 실패 시 음량·배속을 유지하고 삭제 성공 후 초기화한다. `LibraryRemovalTests`와 `DesktopPlaybackTests`에서 편집값 초기화 시 미디어·스크립트 권한 유지, 설치 삭제 시 두 권한 폐기를 검증했다. |
| P01 | B180–186 | 전체 고정 화면에서 다음 항목·실제 적용·커서 | 완료 | `DesktopPlaybackTests`에서 단일·복수 고정 화면의 수동 전환 오기록을 재현했다. 실제 재생목록 대상이 있을 때만 자동·수동 모두 적용한다. 혼합 배정도 검증했다. |
| P02 | A51 B196–202,280 | 미디어 준비 전 기존 화면 유지·실패 복원·오래된 응답·영상 종료 대기 | 완료 | `DesktopPlaybackTests`에서 준비 전 선택 저장을 재현했다. 실제 AVFoundation의 손상 MP4 거부, 숨긴 WKWebView의 로드, 화면별 실패·취소·늦은 응답을 검증했다. 권한 변경과 자원 해제는 숨은 후보에도 반영한다. 준비 후 최종 실패는 해당 화면의 표시만 해제하며 복제본이 남으면 소리를 넘긴다. 일시정지 중 실패한 영상의 재생목록은 재개 시 한 번 전환한다. |
| P03 | B204–210 | 인트로 해제·재활성화와 모드 전환 | 완료 | `PlaylistFeatureRuntimeTests`에서 인트로 중 옵션을 끄면 다음 틱이 멈추는 실패를 재현했다. `PlaylistRuntimeTests`에서 기존 경과 시간·다음 위치와 전환 시 재진입을 확인했다. |
| P04 | B232 | 보조 화면 목록 항목 삭제 후 전역 배경 복원 | 완료 | 재생목록이 꺼져 있으면 보조 슬롯만 사라지던 실패를 실제 앱 경로에서 재현하고 제거 직후 전역 배경 재배정을 검증했다. |
| P05 | A56,136 | 시간대·요일·셔플·영상 종료·전환·여러 목록 | 기존 기능 확인·추가 수정 | 시간대·요일·셔플·영상 종료·인트로·전환·여러 목록을 유지하며 모든 모드의 순서 편집을 허용했다. `PlaylistFeatureRuntimeTests`에서 순차·셔플 실패 후 중복 탐색과 늦은 콜백의 목록 변경을 재현했다. 12,000개 후보와 동기 완료 콜백도 재귀 없이 순회한다. |
| P06 | A56 | 로그인 전용 재생과 목록 항목별 프리셋 UI | 완료·실기 별도 | AppKit의 로그인 항목 열기 이벤트에서 활성 목록을 고정되지 않은 화면마다 한 차례 전환한다. 원본 WE의 logon 지연 파싱은 그대로 둔다. 같은 원본의 프리셋만 제시하고 저장·이동·삭제·선택 복원을 검증했다. 합성 AppleEvent와 가상 화면 3개로 확인했고 실제 계정 로그아웃은 미실시다. |
| P07 | A57 | 복제 위상 동기화와 물리 화면 자르기 | 부분 완료 | 복제 중인 동일 설치의 활성 렌더러만 동기화한다. `DesktopPlaybackTests.testCloned…`와 렌더러 영상·씬 검증을 구분한다. 정적 타일은 S02. 일반 웹 문서의 독립 JS 시계는 조정하지 않는다. 실물 다중 화면의 지속적인 위상 차는 미측정. |
| P08 | B188–194 | 씬 저장소 화면별 격리, global 공유, 기존 값 이전과 재시작 | 완료 | `DesktopPlaybackTests.testSceneMountPolicyRestorationAndRestart…`에서 두 실제 Metal 씬의 [7,7] 혼선을 재현했다. 키 전달 후 절전 복원·재실행에서 [2,7]과 공유값 5를 확인했다. `AuditSceneLifecycleTests`는 기존 값의 이전과 개별 지우기를 검증한다. |
| P09 | A69–74 B212–218 | 디스플레이 절전 정책과 수동·시스템 잠자기 | 완료 | 실제 `AppDelegate`와 대역 렌더러로 계속·정지·해제 후 복원과 사용자/시스템 정지 교차를 검증했다. 화면 절전은 강제 사유에서 분리했다. 실제 잠자기는 미실시. |
| P10 | A101 B220–226 | 정지 중 미디어 폴링·클릭·예약된 레이어 작업 | 완료 | `AuditSceneLifecycleTests.testPauseSuppresses…`가 미디어 정보 폴링·클릭과 준비된 동적 레이어의 정지 유지 및 재개를 검증한다. |
| P11 | A58,135 | 정책 stop 자원 해제, 외부 요청 및 잠금 세션 감지 | 완료 | 중지 후 재마운트와 메모리 압박의 기존 처리를 유지한다. 설정에서 잠금·사용자 전환 일시정지와 같은 로그인 세션의 재생 요청을 별도 허용한다. `DesktopPlaybackTests`는 격리된 알림 센터로 중첩·해제·권한 철회를 검증했다. 실제 잠금 전환은 미실시. |
| P12 | A108 | 가림 임계값과 렌더러의 창 가림 절전 로직 | 완료 | 설정에 면적 임계 기반 일시정지와 운영체제 창 가시성 처리의 차이를 한영으로 명시했다. 내부 절전 동작은 유지했다. |

## 정적 배경과 사용자 기능

| ID | 원문 | 확인할 동작 | 상태 | 근거와 남은 범위 |
|---|---|---|---|---|
| S01 | A82–87 B301–302 | 삭제 후 늦은 정적 캡처 무효화 | 완료 | 전역 배경 삭제 및 앱 종료 전에 웹 스냅샷 완료를 보류했다. 늦은 콜백이 게시되지 않고 임시 폴더만 정리되는지 확인했다. |
| S02 | A97 B234 | 늘이기와 화면별 좌표·혼합 배율 | 완료 | `DesktopStillTests`에서 하나의 웹·이미지 캔버스를 음수 원점, 상하·좌우 배치, 1×/1.5×/2× 화면으로 나눴다. 출력 PNG의 개수·크기·색상과 씬별 배율을 확인했다. 물리 모니터 실기는 별도다. |
| S03 | A98 B307–308 | 변환 영상 이미지 및 미리보기 없는 캡처 | 완료 | `DesktopStillTests`에서 미리보기 없는 WebM 등록 후 변환기 대역이 만든 실제 H.264 MP4를 재생하고 캡처 픽셀을 확인했다. 손상된 MP4를 실제 디코더가 거부한 뒤 복구본을 재생한 경우 화면보호기와 정책 복원도 복구본을 받도록 수정했다. ffmpeg 자체는 실행하지 않았다. |
| S04 | B235 | 정규화된 파일명 충돌 | 완료 | 정규화 시 9개 ID가 3개 파일로 합쳐지는 실패를 재현했다. 원본 ID와 개별 화면 키의 SHA-256 및 길이 제한으로 구분한다. |
| S05 | B298–299 | 정적 캡처 스레드·연속 전환·종료 | 완료 | 뷰를 만들지 않는 `mountOffscreen(project:drawableSize:)`와 단일 작업 큐를 사용한다. 실제 Metal 씬의 연속 캡처, 늦은 웹 콜백, 종료 무효화를 검증했다. |
| S06 | A59,139 | 실제 웹 캡처와 원본 복구, 최신 잠금 화면 적용 | 구현·OS 제한 | `DesktopStillTests`에서 실제 WKWebView의 미리보기 없는 초록 페이지와 원본 삭제 후 마운트한 사진의 여백을 PNG 픽셀로 확인했다. 가상 데스크톱에서 재실행·사용자 변경·쓰기 실패·분리 화면 복원을 검증했다. 자동 변경은 원본이 없는 화면을 건너뛴다. macOS 26 이상은 로컬 AppKit SDK에서 독립 잠금화면 지정 API를 확인할 수 없어 시스템 처리를 따른다. 이전 OS의 선택적 캐시는 이 세션이 생성한 파일만 변경·제거하며 임시 디렉터리로 검증했다. |
| U01 | A53,93 B288 | 프리셋 실제 타입별 음량·배속·웹 조작 및 중첩 의존성 | 완료 | 실제 의존 유형과 설치 ID로 조작 대상을 구한다. `DesktopPlaybackTests`에서 중첩 덮어쓰기, 키별 파일 기준 폴더, 사용자 선택 우선순위와 순환·누락 거부를 검증했다. |
| U02 | A109 | 선택된 웹만 조작, WebM 제외 | 완료 | `DesktopPlaybackTests`에서 준비 전 조작을 보류하고 선택한 설치의 웹만 여는지 검증했다. WebM 대체 영상·다른 화면·마운트 실패 시 조작 창을 열지 않는다. |
| U03 | A99 B237 | 무음 웹과 다른 앱의 오디오 정책 | 완료 | 렌더러의 실제 무음 페이지와 `PlaybackObserversTests`의 동시 출력 판정을 검사했다. macOS 14.2 이상에서 Core Audio의 프로세스별 출력 상태를 사용하고 확인 불가 시 기기 단위 판정을 유지한다. 소리가 나는 WebKit 보조 프로세스의 소유권 구분은 제한된다. |
| U04 | A100 | 화면별 고유 씬 음향과 중복 음향 방지 | 완료 | 마운트 전 모든 재생기의 출력 경로를 구성한다. `DesktopPlaybackTests`에서 같은 설치의 중복 소리 방지, 보조 화면 전용 음향, 화면별 출력 전환·렌더러 재사용·정책 복원을 검증했다. 물리 장치에서의 청음은 미실시. |
| U05 | A102 | WebM 폴백 유한 재시도와 최종 오류 | 완료 | `VideoFallbackHTMLTests`에서 두 번의 재시도 후 최종 실패를 한 번 전송했고 `AuditMediaPreparationTests`에서 실제 WebKit 실패를 확인했다. 앱은 준비 중 이전 화면을 보존하며 최종 실패한 렌더러를 정책 주기로 다시 열지 않는다. |
| U06 | B236 | 웹 임의 파일을 실제로 불러올 수 있는 URL로 전달 | 완료 | `AuditWebResourceTests`가 개별 파일·폴더·프리셋·디렉터리 알림·무작위 반환 URL을 WKWebView에서 불러온 뒤 이미지 크기와 권한 철회를 검증했다. |
| U07 | A52 B281,291 | 웹 저장소 재마운트와 서비스 워커 대역 | 구현·범위 구분 | 마운트별 비영구 저장소는 유지한다. 로컬 Worker로 설치·메시지·명시적 같은 출처 GET·메모리 캐시를 지원한다. WebKit의 자체 태그 요청 가로채기, 영구 등록, 푸시·백그라운드 동기화는 포함하지 않는다. |
| U08 | A110 | 디스커버 키 변경·재시도 시 오래된 응답 | 완료 | `DiscoverViewModelTests`와 `WorkshopPagingTests`에서 키 교체·삭제, 늦은 성공과 실패, 취소를 재현했다. 키 변경 시 검색·페이지와 4개 행을 비우고 행별 최신 요청만 게시한다. 외부 Steam 접속은 하지 않았다. |
| U09 | A55 B239 | Workshop 부분 설치 및 프리셋 의존성 | 완료 | `AuditWorkshopFeatureGapTests`에서 원본 없는 장면, 손상된 PKG, 누락된 의존성, 빈 미디어·순환·미지원 유형을 재현했다. 설치 여부와 등록이 같은 판정을 쓴다. `DesktopStillTests`는 손상된 PNG 거부와 파일 교체 후 재검사를 확인했다. 실제 Steam 계정·steamcmd는 사용하지 않았다. |
| U10 | A49,107 B304–305 | 폴더·ZIP 대량 임포트 메인 큐 비용 | 완료 | 순회·ZIP 해제·이동·파싱·북마크·병합·인덱스 파일 준비는 임포트 큐에서 처리한다. `LibraryViewModelTests`가 합성 폴더 400개 저장 중 메인 큐의 응답, 한 번의 저장, 재시작 일치와 번들 프로젝트 170개의 역순 재등록을 검증했다. `LibraryImportFixRegressionTests`에서 지연된 쓰기 중 선택·삭제·평점·다른 등록 보존과 임시 파일 정리를 확인했다. |
| U11 | A54 B288 | 독립 이미지, Windows application | 구현·범위 구분 | 독립 이미지 첫 장과 미리보기를 디코딩한다. 실제 PNG의 복사·원본 삭제 후 재생, 손상 파일 정리, 동명 미디어 보존과 이미지 필터를 확인했다. Windows application은 macOS 재생기가 없는 실행형이다. 메타데이터 분류는 유지하며 중첩 프리셋을 통해서도 화면에 배정하거나 실행하지 않는다. |
| U12 | A60 B283,292 | 화면보호기 설정 실시간 반영, 씬·웹 유형 | 구현·범위 구분 | Objective-C 화면보호기는 활성 상태에서 1초마다 설정을 확인한다. 동일 재생기는 유지하고 변경된 파일·배속·맞춤만 갱신한다. 동영상 우선, 사용자 허용 시에만 이미지·장면·웹을 PNG 한 장으로 표시한다. `DesktopStillTests`는 시스템 배경 미변경·허용 철회와 파일 제거를 검증했다. `WapleSaverLifecycleDriver`는 한·영 상태와 실제 디코드 실패, 파일 교체, 정지 후 늦은 응답을 검증한다. 독립 호스트에 사용자 스크립트·웹 권한을 이전하거나 앱 전체 GPU 런타임을 로드하지 않아 씬과 웹의 실시간 애니메이션은 별도 제품 결정이다. |

## WE 호환성과 도구

| ID | 원문 | 확인할 동작 | 상태 | 근거와 남은 범위 |
|---|---|---|---|---|
| R01 | A120,126 B289 | emitParticles 시뮬레이션 | 완료 | `AuditSceneParticleRuntimeTests`에서 동적 생성·삭제, 이름 기반 명령과 방출 한도, 2D·3D 픽셀 및 기존 시뮬레이터 상태를 확인했다. |
| R02 | A127 | createModelData 및 절차적 geometry 생성·수정·삭제 | 구현·범위 구분 | `AuditRuntimeGeometryTests`에서 공유 모델의 도형과 정점 버퍼를 생성·갱신·숨김·삭제한 결과를 2D와 3D의 중앙 픽셀로 확인했다. 도형·버퍼 등 예산과 명령 제약은 렌더러 기록을 참조한다. |
| R03 | A128 | 동적 레이어 슬롯 수명과 4,096회 누적 한도 | 완료 | `AuditRuntimeLayerTests`가 4,400회 생성·삭제와 오래된 핸들 거부, 텍스트 훅 해제, 원근 빌보드 재생성을 검증한다. 기존 동시 슬롯 예산은 유지한다. |
| R04 | B233 | 3D 안개·환경의 프로젝트 파일 일치 | 완료 | 별도 파일명과 scene.json이 공존하는 원근 장면에서 선택 문서의 안개 색·스크립트가 실제 픽셀까지 전달되는지 렌더러에서 검증했다. |
| R05 | A118 B290 | 3D 파티클 트레일 및 알파 커버리지 | 구현·범위 구분 | 2D·3D 리본과 입자별 이력·시선 기준 폭, 재질별 알파를 검사했다. 지원 시 3D는 4배 멀티샘플을 쓰고 장치·메모리 제약 등이 있으면 단일 샘플로 처리한다. |
| R06 | A119,138 | 3D 동적 텍스트, 타일, MSDF와 blur | 구현·범위 구분 | `AuditTextDistanceTests`의 3D 동적 문자열 변경·색·글리프 윤곽·GPU 거리 채널 및 `TextStyleRegressionTests`의 흐림 타일 재합성을 확인했다. 복잡한 효과와 컬러 글꼴에는 비트맵 경로를 사용한다. |
| R07 | A116–117,140 | 셰이더·텍스처·효과 누락, 폴백과 진단 | 부분 완료·실물 차이 확인 | 동봉 깃발 셰이더, PNG·JPEG 대체 입력, 수평 반사 화면과 `mask` 설정을 실제 Metal 렌더링으로 확인했다. 동봉 장면 170개의 고유 Metal 소스 83개가 심층 검사를 통과했다. [기본 입자 장면의 단색 출력](#기본-입자-장면의-단색-출력)은 입자 수정 후 7개 시점에서 해소를 확인했다. 임의 셰이더·재귀 반사와 Windows 원본의 픽셀 일치는 보장하지 않는다. |
| R08 | A121 | 공간 음향 및 미디어 공급자 범위 | 구현·근사 | 카메라 기준 팬과 최소 거리·감쇠를 적용하고 실제 플레이어에서 검증했다. 원본 전달 함수·HRTF 일치와 실시간 외부 플레이어의 메타데이터 접근은 입증하지 않았다. |
| R09 | A122,137 | 3D LUT 로딩·GPU 샘플링, 앱 색 보정·카메라 페이드 | 완료·기존 기능 확인 | 설정에서 밝기·대비·채도·색조와 3D LUT를 변경해 활성·준비 장면 및 정적 출력에 반영한다. 기존 3D 샘플링은 유지했다. `DesktopStillTests`에서 번들 LUT 28개 모두 실제 GPU 텍스처로 만들고 밝기 초기화 후 캡처를 확인했다. 렌더러는 저작 `camera.paths`의 시각·자세·페이드까지 연결하고 `AuditCameraPathTests`에서 픽셀을 대조했다. |
| C01 | B244–250 | file 생략 폴더의 실제 마운트와 기본·심층 분석 | 완료 | 앱과 기본·심층·인벤토리·캡처가 5종 합성 프로젝트에서 동일 문서를 골랐다. 명시 파일이 손상되면 후순위 파일로 잘못 성공하지 않는다. |
| C02 | B252–258 | 손상된 스냅샷 후보 누락 및 제외 사유 | 완료 | 합성 코퍼스에서 성공 2개, 손상 후보 1개와 사유, 제외 1개를 각각 기록했다. 대상이 없으면 종료 2다. |
| C03 | B260–266 | 시각 입력 상한, 시점 수와 시뮬레이션 진행 | 완료 | 0~600초·1~64시점, 축 16,384·총 33,554,432픽셀 이내로 제한한다. CLI와 렌더러 상한을 대조했고 비정상 입력과 초과 요청을 거부했다. |
| C04 | A149 B271–272 | deep strict의 셰이더·사운드·ffmpeg 판정 | 구현·범위 구분 | `--deep --strict`는 필수 리소스, GLSL 번역과 Metal 라이브러리·진입점, 사운드 파일 및 변환 환경의 실패·미검증을 별도로 처리한다. 실제 오디오 출력, 영상 재생, 모든 GPU 파이프라인 완성을 보증하지 않는다. |
| C05 | A150 B270 | 비교 누락 비율·비결정 경고·완전 일치 여부 | 완료 | 공통 9/10은 일반 모드에서 누락 경고, `--require-complete`에서 종료 2였다. 셀프체크 소실·결정성 소실·비결정 기준선과 중복 ID를 구분했다. |
| C06 | A151 | 앱의 기본 스크립트 거부와 CLI 허용 | 완료 | 새 캡처·프로파일의 스크립트 기본값은 비활성이다. 명시적 `--scripts` 실행과 구 기준선의 조건 불일치를 검사한다. 합성 레이어 휘도 1과 0으로 실제 동작을 확인했다. |

## 문서와 검증 경계

| ID | 원문 | 확인할 동작 | 상태 | 근거와 남은 범위 |
|---|---|---|---|---|
| V01 | A50,134,137–138 | 원시 영상 온보딩·README, 3D LUT 및 텍스트 설명 | 완료 | 온보딩·설정·README에 원시 비디오 등록 6종과 ffmpeg·WebM 재생 조건을 구분했다. README에서 이미지와 중첩 프리셋, 3D LUT, 동적 텍스트, 웹·오디오·세션 제어, 화면보호기 및 CLI 스크립트 기본값과 제약을 구현에 맞췄다. |
| V02 | A55,61 | Steam 계정·로그인 실행·알림·트레이·한영 UI | 격리 검증·실기 별도 | 한영 앱·화면보호기 실물 번들, 임시 라이브러리, 로그인 이벤트와 알림 대역을 검사했다. 실제 Steam 계정·로그인 항목 등록·시스템 알림 권한 및 사용자 트레이 조작은 하지 않았다. |
| V03 | A63,141,152 B312,314 | saver 빌드·로드와 DMG, 서명·공증 | 로컬 완료·실기 별도 | 임시 디렉터리에 release 앱과 DMG를 생성하고 `hdiutil verify` 및 읽기 전용 마운트 후 앱·중첩 saver의 ad hoc 서명을 별도 검사했다. 별도 AppKit 호스트가 실제 번들의 주 클래스를 로드해 한영 안내와 격리 PNG를 표시했다. 시스템 화면보호기 직접 설치·선택, Developer ID 및 공증·발행은 실시하지 않았다. |
| V04 | B313 | 패키징 스모크의 사용자 상태 격리·응답·정상 종료 | 완료 | `scripts/dev/package_smoke.py`가 각 언어마다 일회용 HOME·CFFIXED_USER_HOME과 토큰을 만든다. `--waple-package-smoke` 전용 앱 델리게이트가 빈 라이브러리와 리소스를 검사하고 이벤트 루프 응답 후 정상 종료를 알린다. 신호 누락·순서 오류·오래된 토큰·비정상 종료·정지된 프로세스는 음성 대조에서 실패했다. 실제 DMG에서도 한영 응답과 정상 종료를 확인했다. |
| V05 | A153 | 에셋·폰트 고지와 배포 승인 | 기술 검증·권리 확인 필요 | 앱에 LICENSE, NOTICE와 두 상대 링크의 `manifest.json`, `inventory.json`을 동봉했다. 패키징 시 WEAssets 2,940개 파일명, SHA-256 앞 16자리와 총 79,515,997바이트를 확인하며 읽기 전용 DMG에서 네 파일과 WEAssets 전체를 원본과 대조했다. `NOTICE` §0.1은 동봉 폰트 15개 중 4개만 별도 고지 근거를 확인했다. 공개 배포는 관리자 권리 확인과 기존 `WAPLE_WE_ASSETS_DISTRIBUTION_APPROVED` 승인이 필요하다. 승인 설정과 외부 배포는 하지 않았다. |
| V06 | A147–148 B315,326 | 전체 테스트, 실제 GPU, 실물 자산·기준선 | 로컬 통합 통과·Workshop 미검증 | 아래 검증 기록에서 실물 기본 프로젝트, 개별 회귀 테스트, 외부 코퍼스 없는 전체 테스트를 구분한다. |

<details>
<summary>앱·라이브러리·재생목록·화면보호기와 패키징 변경 파일</summary>

이 문서와 함께 변경한 파일이다. 렌더러·호환성 모듈은 위의 담당 기록을 참조한다. CI와 Linux 검사 파일에는 통합 변경도 들어 있다.

**앱 재생과 저장소 연결**

- [`Sources/Waple/AppDelegate.swift`](../Sources/Waple/AppDelegate.swift)
- [`Sources/Waple/AppLogic.swift`](../Sources/Waple/AppLogic.swift)
- [`Sources/Waple/LibraryFiltering.swift`](../Sources/Waple/LibraryFiltering.swift)
- [`Sources/Waple/LibraryViewModel.swift`](../Sources/Waple/LibraryViewModel.swift)
- [`Sources/Waple/PlaybackObservers.swift`](../Sources/Waple/PlaybackObservers.swift)
- [`Sources/Waple/PlaybackPolicyRuntime.swift`](../Sources/Waple/PlaybackPolicyRuntime.swift)
- [`Sources/Waple/PlaylistDriver.swift`](../Sources/Waple/PlaylistDriver.swift)
- [`Sources/Waple/ScreenSaverController.swift`](../Sources/Waple/ScreenSaverController.swift)
- [`Sources/Waple/SelectionPanelView.swift`](../Sources/Waple/SelectionPanelView.swift)
- [`Sources/Waple/StillWallpaper.swift`](../Sources/Waple/StillWallpaper.swift)
- [`Sources/Waple/VideoImport.swift`](../Sources/Waple/VideoImport.swift)
- [`Sources/Waple/WallpaperGridView.swift`](../Sources/Waple/WallpaperGridView.swift)
- [`Sources/Waple/main.swift`](../Sources/Waple/main.swift)

**창·패널·설정과 한영 리소스**

- [`Resources/en.lproj/Localizable.strings`](../Resources/en.lproj/Localizable.strings)
- [`Sources/Waple/DesignSystem/Components/Badges.swift`](../Sources/Waple/DesignSystem/Components/Badges.swift)
- [`Sources/Waple/Shell/LibrarySection.swift`](../Sources/Waple/Shell/LibrarySection.swift)
- [`Sources/Waple/Shell/NowPlayingBar.swift`](../Sources/Waple/Shell/NowPlayingBar.swift)
- [`Sources/Waple/Shell/OnboardingView.swift`](../Sources/Waple/Shell/OnboardingView.swift)
- [`Sources/Waple/Shell/SidebarView.swift`](../Sources/Waple/Shell/SidebarView.swift)
- [`Sources/Waple/Surfaces/Displays/DisplaysView.swift`](../Sources/Waple/Surfaces/Displays/DisplaysView.swift)
- [`Sources/Waple/Surfaces/Settings/SettingsView.swift`](../Sources/Waple/Surfaces/Settings/SettingsView.swift)
- [`Sources/Waple/Surfaces/Settings/SettingsViewModel.swift`](../Sources/Waple/Surfaces/Settings/SettingsViewModel.swift)
- [`Sources/Waple/Surfaces/Workshop/DiscoverView.swift`](../Sources/Waple/Surfaces/Workshop/DiscoverView.swift)
- [`Sources/Waple/Surfaces/Workshop/DiscoverViewModel.swift`](../Sources/Waple/Surfaces/Workshop/DiscoverViewModel.swift)
- [`Sources/Waple/Surfaces/Workshop/WorkshopTabView.swift`](../Sources/Waple/Surfaces/Workshop/WorkshopTabView.swift)
- [`Sources/Waple/Surfaces/Workshop/WorkshopViewModel.swift`](../Sources/Waple/Surfaces/Workshop/WorkshopViewModel.swift)

**라이브러리·재생목록·화면보호기**

- [`Sources/WapleCore/PlaylistRuntime.swift`](../Sources/WapleCore/PlaylistRuntime.swift)
- [`Sources/WapleLibrary/FavoritesStore.swift`](../Sources/WapleLibrary/FavoritesStore.swift)
- [`Sources/WapleLibrary/FolderStore.swift`](../Sources/WapleLibrary/FolderStore.swift)
- [`Sources/WapleLibrary/LibraryEntry.swift`](../Sources/WapleLibrary/LibraryEntry.swift)
- [`Sources/WapleLibrary/LibraryStore.swift`](../Sources/WapleLibrary/LibraryStore.swift)
- [`Sources/WapleLibrary/MonitorAssignmentStore.swift`](../Sources/WapleLibrary/MonitorAssignmentStore.swift)
- [`Sources/WapleLibrary/PlaylistStateTimeStore.swift`](../Sources/WapleLibrary/PlaylistStateTimeStore.swift)
- [`Sources/WapleLibrary/PlaylistStore.swift`](../Sources/WapleLibrary/PlaylistStore.swift)
- [`Sources/WapleSaver/WapleSaverView.m`](../Sources/WapleSaver/WapleSaverView.m)

**앱·라이브러리·재생목록 회귀**

- [`Tests/WapleAppTests/AccessibilityDisplayPreferencesTests.swift`](../Tests/WapleAppTests/AccessibilityDisplayPreferencesTests.swift)
- [`Tests/WapleAppTests/AppCoreFixRegressionTests.swift`](../Tests/WapleAppTests/AppCoreFixRegressionTests.swift)
- [`Tests/WapleAppTests/AppLogicTests.swift`](../Tests/WapleAppTests/AppLogicTests.swift)
- [`Tests/WapleAppTests/AppUIV07RegressionTests.swift`](../Tests/WapleAppTests/AppUIV07RegressionTests.swift)
- [`Tests/WapleAppTests/AuditWorkshopFeatureGapTests.swift`](../Tests/WapleAppTests/AuditWorkshopFeatureGapTests.swift)
- [`Tests/WapleAppTests/DesktopIntegrationTests.swift`](../Tests/WapleAppTests/DesktopIntegrationTests.swift)
- [`Tests/WapleAppTests/DesktopPlaybackTests.swift`](../Tests/WapleAppTests/DesktopPlaybackTests.swift)
- [`Tests/WapleAppTests/DesktopStillTests.swift`](../Tests/WapleAppTests/DesktopStillTests.swift)
- [`Tests/WapleAppTests/DiscoverViewModelTests.swift`](../Tests/WapleAppTests/DiscoverViewModelTests.swift)
- [`Tests/WapleAppTests/LibraryRemovalTests.swift`](../Tests/WapleAppTests/LibraryRemovalTests.swift)
- [`Tests/WapleAppTests/LibraryViewModelTests.swift`](../Tests/WapleAppTests/LibraryViewModelTests.swift)
- [`Tests/WapleAppTests/PlaybackObserversTests.swift`](../Tests/WapleAppTests/PlaybackObserversTests.swift)
- [`Tests/WapleAppTests/PlaylistFeatureRuntimeTests.swift`](../Tests/WapleAppTests/PlaylistFeatureRuntimeTests.swift)
- [`Tests/WapleAppTests/PlaylistWiringTests.swift`](../Tests/WapleAppTests/PlaylistWiringTests.swift)
- [`Tests/WapleAppTests/ScreenSaverLogicTests.swift`](../Tests/WapleAppTests/ScreenSaverLogicTests.swift)
- [`Tests/WapleAppTests/SettingsViewModelTests.swift`](../Tests/WapleAppTests/SettingsViewModelTests.swift)
- [`Tests/WapleAppTests/ShellNavigationTests.swift`](../Tests/WapleAppTests/ShellNavigationTests.swift)
- [`Tests/WapleAppTests/WorkshopPagingTests.swift`](../Tests/WapleAppTests/WorkshopPagingTests.swift)
- [`Tests/WapleCoreTests/PlaylistRuntimeTests.swift`](../Tests/WapleCoreTests/PlaylistRuntimeTests.swift)
- [`Tests/WapleLibraryTests/LibraryImportFixRegressionTests.swift`](../Tests/WapleLibraryTests/LibraryImportFixRegressionTests.swift)
- [`Tests/WapleLibraryTests/PlaylistConfigurationStoreTests.swift`](../Tests/WapleLibraryTests/PlaylistConfigurationStoreTests.swift)

**패키지·호스트 검사·CI**

- [`.github/workflows/ci.yml`](../.github/workflows/ci.yml)
- [`scripts/dev/linux-render-typecheck.sh`](../scripts/dev/linux-render-typecheck.sh)
- [`scripts/dev/package_smoke.py`](../scripts/dev/package_smoke.py)
- [`scripts/dev/tests/WapleSaverBundleDriver.m`](../scripts/dev/tests/WapleSaverBundleDriver.m)
- [`scripts/dev/tests/WapleSaverLifecycleDriver.m`](../scripts/dev/tests/WapleSaverLifecycleDriver.m)
- [`scripts/dev/tests/test_package_smoke.py`](../scripts/dev/tests/test_package_smoke.py)
- [`scripts/dev/tests/test_waple_saver_native.py`](../scripts/dev/tests/test_waple_saver_native.py)
- [`scripts/package-app.sh`](../scripts/package-app.sh)

**안내 문서**

- [`README.md`](../README.md)
- [`docs/README.md`](../docs/README.md)
- [`docs/dev/linux-typecheck.md`](../docs/dev/linux-typecheck.md)

</details>

## 검증 기록

### 통합 판정

최종 릴리스는 설치본과 기본 프로젝트를 지정해 7개 타깃에서 4,534건을 실행했다.
4,488건 통과, 46건 스킵(Render 31건, Core 15건), 실패 0건이다. 시작점보다 200건 늘었다.
Workshop 원본은 포함하지 않았다.

효과 정점 투영과 역행렬을 수정해 skew의 640×360 순백 픽셀 수가 230,400개에서
58,346개로 줄었다. 입자 수정 직후와 비교해 기본 장면 16개가 통과했고 번들 미리보기
170개 중 166개는 PNG 바이트까지 같았다. skew, perspective, foliagesway, fern에서
차이가 났다. 새 캡처의 반복 비교와 엄격 심층 검사는 모두 170/170 통과했다.
완전히 검거나 흰 화면은 없었고 기존의 균일한 회색 화면 7개는 그대로였다.
[효과 검증 기록](audit-render-followup.md)과 [시점별 비교](audit-compat-followup.md#실물-검증)를 참고한다.

### 중간 검증 이력

입자 단색 출력 수정 후 설치본과 기본 프로젝트를 지정한 릴리스 전수 실행은 4,528건 중
4,482건 통과, 46건 스킵, 실패 0건이다. Core 9건과 Render 5건을 추가해 시작점 대비
194건 늘었다. Workshop 원본은 포함하지 않았다.

입자 단색 출력 수정 전 기본 프로젝트 19개를 지정하고 Workshop 원본 없이 7개 XCTest 타깃을 실행했다.
디버그와 릴리스 모두 4,514건 중 4,451건 통과, 63건 스킵, 실패 0건이다.
스킵은 Render 31건과 Core 32건이다. 시작점보다 테스트가 180건 증가했다.
정적 선언 수와 두 실행의 번들 합계를 대조해 CI 실행 하한을 갱신했다.

같은 릴리스에서 `WE_ROOT`도 지정한 전수 재실행은 4,514건 중 4,468건 통과,
46건 스킵(Render 31건과 Core 15건), 실패 0건이다. 설치본 관련 18건 중 앞서 스킵됐던
17건이 추가로 실행됐다. 설치본 프로젝트 191개 중 장면 188개를 프로젝트 지정 파일명으로
파싱했다. 대소문자 구분 APFS에서의 11건은 테스트 임시 경로만 바꾼 격리 복사본으로
검증했다. 별도 검사와 반복 실행은 전체 실행 수에 합산하지 않았다.

### 표본과 검사 조건

- 시작점은 macOS arm64, Xcode Swift 6.4.4다. 원 감사의 코퍼스 없는 debug 실행은 4,334건, 스킵 63건, 실패 0건이다.
- 홈 디렉터리에서 Workshop 원본 `scene.pkg` 및 `431960` 폴더를 찾지 못했다. 커밋된 `baseline-6f0bcf0`의 170개를 재캡처한 것으로 간주하지 않는다.
- 인접 저장소의 WE 기본 프로젝트를 임시 복제한 뒤 시작 커밋의 CLI로 19개 전수 분석했다. 씬 16개, 웹 2개, application 1개다. 변경 전 씬 16개 모두 두 번 캡처해 결정적 결과를 확인했다. 기존 골든은 변경하지 않는다.
- 이전 기준선 대비 카메라 경로 적용 후 12/16, 깃발 셰이더 적용 후 11/16, 반사와 PNG 로딩 후 10/16, 입자 처리 수정 후 8/16이 통과했다. 입자 수정 전에 세 효과를 분리한 복제본은 16/16, 현재 빌드의 새 캡처와 별도 프로세스 재비교도 16/16이었다. [장면별 차이와 대조군](audit-compat-followup.md#실물-검증)에 기록했다. Windows 원본과의 픽셀 일치 여부는 미검증이다.
- 인접 저장소를 읽기 전용 `WE_ROOT`로 지정한 JSON 검사에서는 파일 3,655개 중 관용 처리가 필요한 32개를 모두 복구했다. TEX 헤더·메타데이터의 sRGB 플래그 양성 10개와 음성 348개가 일치했다.
- 개발 도구 단위 테스트 73개와 한영 문자열·정책 모델·정수 변환·Swift 이스케이프·열거형 패턴 검사, CI 스크립트 블록 크기 검사가 통과했다.
- 앱·라이브러리·재생목록의 XCTest 증가분은 각각 92건, 5건, 1건이다. Xcode Main Thread Checker를 별도 프로세스마다 로드하고 위반 시 종료를 켰다. `DesktopStillTests` 20건, `DesktopPlaybackTests` 36건, `LibraryViewModelTests` 35건이 메인 스레드 경고와 스킵·실패 없이 통과했다.
- `WAPLE_DEFAULT_PROJECTS`로 격리한 기본 프로젝트 19개를 지정해 앱의 등록 → 라이브러리 재로드 → 유형·Workshop 설치 판정 검사를 실행했다. 장면 16개와 웹 2개를 유효한 원본으로 판정했으며, `sheep.exe`는 라이브러리 메타데이터만 유지하고 Workshop 등록을 거부했다. 실행 파일은 열지 않았다. 타입 키 생략은 별도 합성 테스트로도 확인했다.
- 저장소의 `WEAssets`에 동봉된 장면 170개를 원래 경로 그대로 앱의 라이브러리 스토어에 일괄 등록했다. 경로가 서로 다른 46개 폴더가 `preview`라는 이름을 쓴다. 역순 재등록과 재시작 후 170개 모두 기존 ID와 설치별 설정 키, 원본 경로가 유지됐으며 장면 유형·Workshop 원본 검사를 통과했다. 별도 Workshop 골든의 170개와는 다른 표본이다.

### 기본 입자 장면의 단색 출력

수정 후에는 장면에 설정된 시작 시간을 사전 시뮬레이션에 사용하고 방출 위치 분포,
초기 크기, 오브젝트 배율과 재질의 색·마스크·알파 계산을 반영했다.
640×360에서 0·1·6·49·51·55·60초 모두 입자가 보이고 순백 픽셀은 없었다.
6초의 평균 RGB는 18/11/1, 55초는 35/23/4였다. CLI는 캡처 및 비교 시 대표 프레임이
전부 검정이나 흰색이면 경고한다. 의도된 페이드일 수 있으므로 종료 코드는 유지한다.

**수정 전 재현 기록** — 기본 장면 16개를 각각 새 프로세스에서 `SingleSceneProbeTests`로 실행했다. 16개 모두
6초에 640×360 PNG를 생성하고 디코드했다. 그중 `shimmering_particles`의 전체 230,400픽셀은
검정이었다. 시작 커밋의 6초 기준선에서도 256×144 전체가 검정이라 비교만으로는 드러나지 않는다.

- `WAPLE_PROBE_ID=shimmering_particles`로 `WAPLE_PROBE_TIME`을 바꿔 다시 측정했다.
  1·6·49초는 모두 검정, 51초는 평균 휘도 0.0477, 55·60초는 모두 흰색이었다.
- 임시 복제본에서 `particles/dustmotes.json`의 `starttime`만 50에서 0으로 변경하면 6초에
  모든 픽셀이 흰색이었다. 원본의 55초 조건에서 블룸만 끄면 흰 픽셀은 133,391개,
  재질의 블렌딩만 `additive`에서 `translucent`로 바꾸면 0개였다.
- 원본 재질은 `USERCOLORBLEND`를 사용하며 해당 장면의 `particle.vert`는 두 지정 색을 섞고
  알파를 절반으로 낮춘다. `particle.frag`는 첫 텍스처의 빨강 채널을 가공한다. 현재 출력에서
  이 계산이 그대로 이뤄지는지, 시스템의 `starttime`을 어떻게 해석해야 하는지에 관해
  Windows 기준 프레임이 없다. 원본과 기준선, 기본 블렌딩 설정은 변경하지 않았다.
