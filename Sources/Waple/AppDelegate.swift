import AppKit
import AVFoundation
import Combine
import ImageIO
import SwiftUI
import WapleCore
import WapleLibrary
import WaplePolicy
import WapleRender

@MainActor
protocol DesktopAudioOutput: AnyObject {
    func setAudioOutputEnabled(_ enabled: Bool)
}

extension SceneRenderer: DesktopAudioOutput {}
extension VideoRenderer: DesktopAudioOutput {}
extension WebRenderer: DesktopAudioOutput {}

@MainActor
protocol DesktopWebInteraction: AnyObject {
    var supportsInteraction: Bool { get }
    func openInteractionPanel()
}

extension WebRenderer: DesktopWebInteraction {}

/// OS 경계만 교체한다. 임시 라이브러리에서도 실제 복원·할당·재생목록·정책 코드를 거친다.
struct DesktopPlaybackServices {
    typealias Screen = (screenKey: String, view: NSView)
    struct Picture {
        let key: String
        let current: @MainActor () -> URL?
        let set: @MainActor (URL) -> Bool
    }
    var defaults: UserDefaults = .standard
    var screenViews: (@MainActor () -> [Screen])?
    var conditions: (@MainActor () -> PlaybackConditions)?
    var makeRenderer: @MainActor (WallpaperProject, URL?) -> WallpaperRenderer? = {
        RendererFactory.makeRenderer(for: $0, preparedVideoURL: $1)
    }
    var syncSaver: ([WallpaperProject], [URL: URL]) -> Bool = {
        ScreenSaverController.syncVideoPath(for: $0, preparedVideoURLs: $1)
    }
    var isSaverSelected: () -> Bool = { ScreenSaverController.isSelected }
    var setSaverSnapshot: (URL?) -> Bool = { ScreenSaverController.setSnapshot($0) }
    var outputEnabled: (String) -> Bool = { VideoSettings.audioOutputEnabled(screenID: $0) }
    var stillDisplays: (@MainActor () -> [StillWallpaper.Display])?
    var desktopPictures: @MainActor () -> [Picture] = {
        NSScreen.screens.map { screen in
            Picture(key: DesktopWindow.screenKey(for: screen),
                    current: { NSWorkspace.shared.desktopImageURL(for: screen) },
                    set: { (try? NSWorkspace.shared.setDesktopImageURL($0, for: screen, options: [:])) != nil })
        }
    }
    var legacyLockScreenDirectory: @Sendable () -> URL? = { AppDelegate.legacyLockScreenDirectory() }
    var canConvertVideo: () -> Bool = { FFmpegConverter.isAvailable }
    var convertVideo: (URL, @escaping @Sendable (URL?) -> Void) -> Void = {
        FFmpegConverter.convert($0, completion: $1)
    }
    var publishStills: (@MainActor ([String: URL], Bool) -> Void)?
    var removeScriptStorage: (String) throws -> Void = { try ScriptLocalStorage.remove(sceneId: $0) }
}

/// A candidate batch owns only newly mounted views. Reused displays stay live in AppDelegate.
/// Mount can invoke its callback inline, so the completion is installed after the last mount.
@MainActor
private final class RendererStage {
    private(set) var containers: [String: NSView] = [:]
    private var candidates: [String: WallpaperRenderer] = [:]
    private var waiting = Set<String>()
    private(set) var error: Error?
    private var open = true
    var onSettled: (() -> Void)?
    var suspendIfRequired: (() -> Bool)?
    var isWaiting: Bool { error == nil && !waiting.isEmpty }
    var scenes: [SceneRenderer] { candidates.values.compactMap { $0 as? SceneRenderer } }

    func prepare(_ renderer: WallpaperRenderer, key: String, in host: NSView,
                 playbackFailure: @escaping @MainActor (WallpaperRenderer, Error) -> Void) -> NSView {
        let container = NSView(frame: host.bounds)
        container.autoresizingMask = [.width, .height]
        container.alphaValue = 0
        host.addSubview(container)
        containers[key] = container
        candidates[key] = renderer
        if let media = renderer as? MediaPreparationReporting {
            waiting.insert(key)
            media.onPreparationEvent = { [weak self, weak renderer] event in
                guard let renderer else { return }
                guard let self, self.open else {
                    if case .failed(let error) = event { playbackFailure(renderer, error) }
                    return
                }
                guard self.candidates[key] === renderer else { return }
                switch event {
                case .ready: self.waiting.remove(key)
                case .failed(let error): self.error = error
                }
                if !self.isWaiting { self.onSettled?() }
            }
        }
        return container
    }

    func discard(_ renderer: WallpaperRenderer) {
        guard let key = candidates.first(where: { $0.value === renderer })?.key else { return }
        candidates.removeValue(forKey: key)
        (renderer as? MediaPreparationReporting)?.onPreparationEvent = nil
        renderer.teardown()
        containers.removeValue(forKey: key)?.removeFromSuperview()
    }

    func cancel() {
        open = false
        onSettled = nil
        suspendIfRequired = nil
        for renderer in Array(candidates.values) { discard(renderer) }
    }

    func reveal() {
        open = false
        onSettled = nil
        suspendIfRequired = nil
        containers.values.forEach { $0.alphaValue = 1 }
    }
}

/// Keeps a screen slot while its renderer is released, without graphics/audio
/// references. Restoration always creates a fresh renderer.
private final class PolicyStoppedRenderer: WallpaperRenderer {
    /// A decoder has already exhausted its own recovery attempts. Keep the screen position
    /// for the playlist cursor, but do not re-open the same bad stream on every policy tick.
    let failedMedia: Bool
    var pendingVideoEnd: Bool
    init(failedMedia: Bool = false, pendingVideoEnd: Bool = false) {
        self.failedMedia = failedMedia
        self.pendingVideoEnd = pendingVideoEnd
    }

    func mount(in container: NSView, project: WallpaperProject) throws {}
    func pause() {}
    func resume() {}
    func teardown() {}
    func setPolicyMuted(_ muted: Bool) {}
    var isPlayingAudio: Bool { false }
}

/// 화면 수 기준선(순수, 감사 V06) — '새 디스플레이 감지' 판정용. 기준선은 생성 시점에 캡처하고
/// 정착 후 값과 비교한다. (종전 lazy 프로퍼티는 첫 접근 — 디바운스 정착 후 — 에 기준선을 잡아
/// 첫 감지를 항상 삼켰다.)
struct ScreenCountBaseline {
    private(set) var settledCount: Int
    init(_ settledCount: Int) { self.settledCount = settledCount }
    /// 정착 후 화면 수를 기준선에 반영하고, 기준선 대비 증가(새 디스플레이) 여부를 반환한다.
    mutating func update(settled: Int) -> Bool {
        defer { settledCount = settled }
        return settled > settledCount
    }
}

/// `@MainActor` — 2026-08-19 엄격 동시성 도입에서 붙였다.
///
/// 이 클래스는 상태바 아이템·NSWindow·NSOpenPanel·NSMenu 를 직접 만지고 SwiftUI 뷰모델을
/// 소유한다. `NSApplicationDelegate`/`NSMenuDelegate` 콜백은 SDK 에서 이미 메인 액터이므로
/// 실행 스레드는 처음부터 메인 하나였는데, 표기가 없어 컴파일러가 그 사실을 몰랐다
/// (진단 65건 중 대부분이 "메인 액터 전용 API 를 nonisolated 문맥에서 호출").
///
/// **백그라운드로 나가는 경로는 표기로 지워지지 않는다** — 아래 셋은 의도적으로 오프메인이고
/// `nonisolated` 로 명시했다:
///   - `generateStillImages`/`stillImage`/`extractVideoFrame`/`captureSceneStill` (F047·F486)
///   - `currentUserGeneratedUID` (dscl 서브프로세스 대기)
/// 반대로 `DispatchQueue.main.async`/`Timer`/`DispatchWorkItem` 블록은 **실행되는 곳이 메인**이라
/// `MainActor.assumeIsolated` 로 그 사실을 알린다. 이건 검사를 끄는 게 아니라 런타임 단언이다 —
/// 규약이 깨져 오프메인에서 실행되면 조용한 경합 대신 즉시 트랩된다.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private let desktopController = DesktopWindowController()
    private let services: DesktopPlaybackServices
    private let stillRoot: URL
    private var screenViews: [DesktopPlaybackServices.Screen] {
        services.screenViews?() ?? desktopController.screenViews
    }
    private var renderers: [WallpaperRenderer] = []
    private var rendererViews: [String: NSView] = [:]
    private var rendererContainers: [String: NSView] = [:]
    private var pendingStage: RendererStage?
    private var audibleRenderers = Set<ObjectIdentifier>()
    private var policyPausedScreenKeys = Set<String>()
    private var playlistApplyTargetScreenKey: String?
    private var stillCaptureGeneration = StillCaptureGeneration()
    private let stillCaptureQueue = DispatchQueue(label: "waple.stills", qos: .utility)
    private var stillCaptureProgress: Progress?
    private var pendingFrameDirectory: URL?
    private var legacyLockScreenCache = LegacyLockScreenCache()
    private var currentProjectId: String?
    private var activeVideoProjectIds: [String] = []
    /// ffmpeg 선변환을 기다리는 apply 세대. 새 apply가 시작되면 이전 완료 콜백은
    /// 저장된 렌더러/선택 상태를 늦게 덮지 못한다.
    private var rendererApplyGeneration: UInt64 = 0
    private var pendingVideoPreparation: VideoPreparationBatch?
    private var pendingRendererApplyCompletion: ((WallpaperApplyResolution) -> Void)?
    private var resumeDeferredRendererApply: (() -> Void)?

    private let store: LibraryStore
    private let monitorStore: MonitorAssignmentStore
    private let playlistStore: PlaylistStore
    private let favoritesStore: FavoritesStore
    private let folderStore: FolderStore
    private var playlistTimer: Timer?
    /// 화면별 재생목록 상태(경과시간·셔플백·커서)와 그 영속(`playliststatetime.bin`).
    /// **판단은 전부 `PlaylistDriver` 안이다** — 이 파일은 리눅스 타입체크 제외라(`APP_EXCLUDED`)
    /// 여기 쓴 로직은 macOS CI 가 처음 본다. 여기 남는 것은 호출과 마운트뿐이다.
    private let playlistDriver: PlaylistDriver

    init(baseDirectory: URL = LibraryStore.defaultBaseDirectory(),
         services: DesktopPlaybackServices = DesktopPlaybackServices()) {
        self.services = services
        stillRoot = baseDirectory.appendingPathComponent("still", isDirectory: true)
        store = LibraryStore(baseDirectory: baseDirectory)
        monitorStore = MonitorAssignmentStore(baseDirectory: baseDirectory)
        playlistStore = PlaylistStore(baseDirectory: baseDirectory)
        favoritesStore = FavoritesStore(baseDirectory: baseDirectory)
        folderStore = FolderStore(baseDirectory: baseDirectory)
        playlistDriver = PlaylistDriver(stateTime: PlaylistStateTimeStore(baseDirectory: baseDirectory))
        super.init()
        bindPlayback()
    }

    /// Playlist-selected entries are persisted separately in PlaylistStore.
    /// They never overwrite the user's fixed assignments in monitors.json.
    /// 그래서 `effectiveAssignment(for:)` 에서 사용자 할당이 **먼저**다.
    private var playlistScreenOverrides: [String: String] = [:]
    /// 부 화면 후보를 실제 RendererSwap에 먹이되 성공 전 committed override로 보이지 않게 하는
    /// 트랜잭션 staging 영역. pending 실패/취소면 버리고 성공 때만 위 맵으로 승격한다.
    private var stagedPlaylistScreenOverrides: [String: String] = [:]
    private var loginItemLaunch = false
    private var startedPlaylists = false
    private var pendingLoginPlaylists: [String: PlaylistConfiguration] = [:]
    private var policyFocusObservation: AnyCancellable?
    private(set) lazy var libraryVM = LibraryViewModel(store: store, playlist: playlistStore, monitors: monitorStore,
                                                  favorites: favoritesStore, folders: folderStore)
    private(set) lazy var settingsVM: SettingsViewModel = {
        let vm = SettingsViewModel(playlist: playlistStore, library: libraryVM)
        vm.mountedLUTNames = { [weak self] in
            self?.renderers.compactMap { $0 as? SceneRenderer }.flatMap(\.availableColorGradingLUTNames) ?? []
        }
        vm.onColorGradingChanged = { [weak self] settings in
            guard let self else { return }
            let scenes = self.renderers.compactMap { $0 as? SceneRenderer } + (self.pendingStage?.scenes ?? [])
            for scene in scenes { scene.applyColorGradingSettings(settings) }
            if !scenes.isEmpty { self.scheduleDesktopStillSync() }
        }
        vm.wallpaperPolicyTarget = { [weak self] in
            guard let self, let entry = self.libraryVM.focusedEntry ?? self.libraryVM.globalEntry else { return nil }
            return (entry.id, entry.title)
        }
        vm.onApplySelection = { [weak self] in _ = self?.applyCurrentSelection() }
        vm.onSetOcclusion = { [weak self] raw in self?.setOcclusionMode(raw: raw) }
        vm.onSetStillSync = { [weak self] on in self?.setDesktopStillSync(on) }
        vm.onPlaylistChanged = { [weak self] in
            self?.playlistConfigurationDidChange()
        }
        vm.onChooseBaseAssets = { [weak self] in self?.chooseBaseAssets() }
        vm.onSetStillWallpaper = { [weak self] in self?.setStillWallpaper() }
        vm.onToggleSaver = { [weak self] in self?.toggleScreenSaverCore() ?? false }
        vm.saverSnapshotEnabled = { [weak self] in self?.saverSnapshotsEnabled ?? false }
        vm.onSetSaverSnapshot = { [weak self] enabled in
            guard let self else { return }
            self.saverSnapshotsEnabled = enabled
            if !enabled { self.clearSaverSnapshot() }
            self.scheduleDesktopStillSync()
        }
        // stage 3④: 정책이 바뀌면 **즉시** 재적용한다. 폴링이 ≤1초 뒤에 어차피 고치지만,
        // 설정을 만진 직후의 1초는 사용자가 "안 먹었다" 로 읽는 구간이다. 엣지 추적을
        // 리셋하는 것이 요점 — 리셋하지 않으면 이미 적용한 상태를 기억해 아무것도 안 부른다.
        vm.onPlaybackPolicyChanged = { [weak self] in
            guard let self else { return }
            self.policyPauseState.reset()
            self.policyMuteState.reset()
            self.applyPlaybackPolicy()
        }
        // WE UI 빌더의 `k(e,…)` 첫 인자 — 화면이 하나면 `pauseall` 을 제시하지 않는다.
        // `NSScreen` 을 클로저 안에서 직접 읽지 않고 프로퍼티를 거치는 이유: 이 클로저들은
        // 비격리 `SettingsViewModel` 에 저장되는데, 형제 클로저(`occlusionState`·`stillSyncEnabled`)
        // 는 전부 `self` 의 메인 액터 상태만 만지는 모양이고 그 모양이 macOS CI 에서 초록이다.
        // `AppDelegate.swift` 는 리눅스 타입체크 커버 밖(objc-interop)이라 새 모양을 여기서
        // 시험할 수 없다 — 이미 통과가 확인된 모양을 따른다.
        vm.multiMonitor = { [weak self] in self?.hasMultipleDisplays ?? false }
        vm.onMonitorLayoutChanged = { [weak self] in self?.performScreensChanged() }
        vm.onMediaOutputChanged = { [weak self] in self?.applyLiveVideoSettings() }
        vm.systemNoticesEnabled = { UserDefaults.standard.bool(forKey: "waple.systemNotices") }
        vm.onSetSystemNotices = { [weak self] enabled, finish in
            guard let self else { finish(false); return }
            guard enabled else {
                UserDefaults.standard.set(false, forKey: "waple.systemNotices")
                finish(false)
                return
            }
            self.systemNotices.requestAuthorization { granted in
                UserDefaults.standard.set(granted, forKey: "waple.systemNotices")
                finish(granted)
            }
        }
        vm.occlusionState = { [weak self] in
            guard let self else { return (false, 0) }
            return (self.pauseWhenOccluded, self.occlusionCoverageThreshold)
        }
        vm.stillSyncEnabled = { [weak self] in self?.desktopStillSync ?? false }
        return vm
    }()
    private let bannerModel = StatusBannerModel()
    private let onboardingModel = OnboardingModel()
    private var baseAssetsWarningGate = BaseAssetsWarningGate()
    private var libraryWindow: NSWindow?

    // 최초 실행 온보딩(앱셸 스코프 B): 완료 플래그(UserDefaults 영속). 첫 실행에만 안내 시트 1회.
    private static let onboardingCompletedKey = "waple.onboardingCompleted"
    private var onboardingCompleted: Bool {
        get { services.defaults.bool(forKey: Self.onboardingCompletedKey) }
        set { services.defaults.set(newValue, forKey: Self.onboardingCompletedKey) }
    }

    // 데스크탑 가림 자동 일시정지(옵션, UserDefaults 영속, 기본 꺼짐 — 기존 동작 보존).
    private let visibilityMonitor = DesktopVisibilityMonitor()
    private var occlusionTimer: Timer?
    /// 재생정책(stage 2c) — 조건 폴링 타이머와 렌더러별 마지막 적용 상태.
    /// 합류 규칙은 `PlaybackPolicyComposition.swift` 에 있고 여기서는 적용만 한다.
    private var playbackPolicyTimer: Timer?
    private var policyPauseState = PerRendererPauseState()
    /// 정책 음소거(stage 3①)의 엣지 추적. 음소거는 WE 에서 전역이라 렌더러별이 아니라 1비트다.
    private var policyMuteState = AppliedFlag()
    private let resourcePressureObserver = ResourcePressureObserver()
    private lazy var systemNotices: SystemNoticeDelivery = {
        let delivery = SystemNoticeDelivery.live()
        delivery.onOpen = { [weak self] in self?.openLibrary() }
        return delivery
    }()
    private var policyRestoreAfter: [String: Date] = [:]
    private var mountedPreparedVideoURLs: [URL: URL] = [:]
    private var videoCycleObserver: NSObjectProtocol?
    private struct TransitionPlan {
        let kind: PlaylistTransitionKind
        let duration: Int
    }
    private var transitionOverlays: [String: PlaylistTransitionView] = [:]
    /// 화면이 둘 이상인가 — 설정 화면이 `pauseall` 선택지를 보일지 결정한다(stage 3④).
    private var hasMultipleDisplays: Bool { NSScreen.screens.count > 1 }
    /// `renderers` 와 **같은 순서·같은 길이**인 화면별 프로젝트. 재생정책은 벽지별 선언을 보므로
    /// 화면마다 다른 벽지가 붙으면 판정도 화면마다 달라진다. 둘을 같은 자리에서 대입해 어긋나지
    /// 않게 한다 — 어긋나면 A 화면 벽지의 선언이 B 화면을 멈춘다.
    ///
    /// **[2026-08-30] `screenKey` 를 함께 들고 있는다 — 배열 위치는 모니터 인덱스가 아니다.**
    /// 종전엔 `[WallpaperProject]` 였고, `applyPlaybackPolicy` 가 그 **배열 위치**를 재생정책의
    /// `monitorIndex` 로 먹였다. 그런데 이 배열은 `screenProjects`(= `screenViews` 를 nil 슬롯에서
    /// 떨어뜨린 `compactMap` 결과)에서 오므로, 앞쪽에 빈 슬롯이 하나라도 있으면 위치가 모니터
    /// 인덱스보다 작아진다. 대조되는 `pauseMask` 는 `NSScreen.screens` 위치로 만들어지니
    /// (아래 `screenFrames:`) 첫 빈 슬롯 이후 모든 화면이 **다른 화면의 pause 결정**을 받았다.
    /// 빈 슬롯은 `global == nil`(전역 선택 없이 화면별 할당만 쓰는 F029 의 공식 지원 모드)에서만
    /// 나므로 전역 벽지가 걸린 경우는 무관했다 — 좁은 전제이지만 사용자가 도달하는 경로다.
    ///
    /// 인덱스를 저장하지 않고 **안정 키**를 저장하는 이유는 F840 과 같다: 배열 위치는 안정
    /// 식별자가 아니라 디스플레이 착탈로 갈린다. 적용 시점의 위치를 굳혀 두면 다음 틱에
    /// 스테일해질 수 있으므로, 판정 시점에 마스크를 만든 **그 `NSScreen.screens` 배열**에서
    /// 키로 위치를 되찾는다 — 두 인덱스가 같은 기준임이 구조로 보장된다.
    private var rendererProjects: [(screenKey: String, project: WallpaperProject)] = []
    // 렌더 정지 사유(가림·수동·슬립)를 한 곳에서 합성 — 서로 덮어쓰지 않게. 합성 로직은 PauseGate(순수).
    private var playableProjects: [(screenKey: String, project: WallpaperProject)] {
        zip(renderers, rendererProjects).compactMap { renderer, slot in
            (renderer as? PolicyStoppedRenderer)?.failedMedia == true ? nil : slot
        }
    }
    var activeWallpaperIDs: [String: String] {
        Dictionary(playableProjects.map { ($0.screenKey, $0.project.id) }, uniquingKeysWith: { first, _ in first })
    }
    private var pauseGate = PauseGate()
    /// Display sleep is a per-wallpaper policy input. System sleep stays unconditional.
    private var displayAsleep = false
    private var pendingMountInstallations = Set<String>()
    // 상태바 아이콘 글리프(w5d-tray): 최근 apply 성공/실패. 다음 적용 성공까지 지속(refreshStatusIcon 참조).
    private var lastApplyFailed = false

    // 정적 배경 동기화(작업 1): 적용 성공 후 스틸 생성/설정을 지연·디바운스하는 작업 핸들.
    private var stillSyncWork: DispatchWorkItem?

    // 화면 구성 변경(F034): didChangeScreenParametersNotification 은 한 물리 이벤트당 여러 번 연속
    // 발화하는 게 macOS 표준 동작이라, 코얼레싱 없이 매번 반응하면 배경이 반복 리마운트된다.
    private var screenChangeWork: DispatchWorkItem?
    // F033: 새 모니터 연결 감지용 — screensChanged 가 실제로(디바운스 정착 후) 실행될 때만 갱신해
    // 한 버스트 안의 중간값이 아니라 '정착 전 vs 정착 후'를 비교한다.
    // 감사 V06: lazy 는 첫 접근(performScreensChanged 의 정착 후)에 기준선을 잡아 첫 '새 디스플레이
    // 감지' 배너가 항상 삼켜졌다 — 기준선은 옵저버 등록 직전(didFinishLaunching)에 캡처한다.
    private var screenBaseline = ScreenCountBaseline(0)

    // 최근 배경 서브메뉴(작업 6): 열 때마다 최신 목록으로 다시 채운다(NSMenuDelegate).
    private weak var recentMenu: NSMenu?

    // 설정 창 + 축소된 트레이(SP5′): 설정 창 강한 참조·일시정지 항목·상태바 메뉴 참조.
    private var settingsWindow: NSWindow?
    private weak var pauseMenuItem: NSMenuItem?
    private weak var nextMenuItem: NSMenuItem?   // "다음 배경"(w5d-tray) — 후보 2개 미만이면 비활성
    private weak var statusMenu: NSMenu?

    // MARK: F840 — 창이 닫혀 있을 때의 알림 경로
    //
    // 이 앱은 LSUIElement(메뉴바 상주)라 라이브러리 창은 **평소 닫혀 있다**. 그런데 notify() 는
    // `libraryWindow.isVisible` 이 아니면 NSLog 만 남기고 반환했다 — 마운트 실패·비디오 비동기
    // 실패·화면보호기 설치 실패·임포트 실패 등 실패 경로가 정상 사용 중에는 전부 무음이었다.
    // 새 UI 를 만들지 않고 **이미 있는 두 자리**로 흘려보낸다:
    //   1) 상태바 아이템 툴팁(refreshStatusIcon 이 마지막 메시지를 덧붙인다)
    //   2) 트레이 메뉴 최상단의 비활성 항목(menuNeedsUpdate 가 표시/숨김을 갱신)
    // 그리고 창이 열리는 순간 배너로 승격해 놓치지 않게 한다(openLibrary).
    /// 창이 닫힌 동안 도착한 마지막 알림(표시되면 nil).
    private var pendingNotice: String?
    /// 트레이 메뉴 최상단 알림 항목 — 알림이 없으면 숨김.
    private weak var noticeMenuItem: NSMenuItem?

    private static let pauseWhenOccludedKey = "pauseWhenOccluded"
    private var pauseWhenOccluded: Bool {
        get { services.defaults.bool(forKey: Self.pauseWhenOccludedKey) }   // 기본 false
        set { services.defaults.set(newValue, forKey: Self.pauseWhenOccludedKey) }
    }

    // 가림 커버 임계값(작업 3): 0=기존(창 존재 시 즉시), 0.3/0.5/0.8=합집합 커버 비율. 기본 0.
    private static let occlusionThresholdKey = "occlusionCoverageThreshold"
    private var occlusionCoverageThreshold: Double {
        get { services.defaults.double(forKey: Self.occlusionThresholdKey) }   // 기본 0
        set { services.defaults.set(newValue, forKey: Self.occlusionThresholdKey) }
    }

    private func bindPlayback() {
        playlistDriver.onPersistenceFailure = { [weak self] in
            self?.libraryVM.reportSaveFailure(PlaylistStateTimeStore.fileName)
        }
        playlistScreenOverrides = playlistStore.currentByScreen
        libraryVM.onApply = { [weak self] entry, folder, completion in
            if self?.playlistApplyTargetScreenKey == nil { self?.pendingLoginPlaylists.removeAll() }
            return self?.requestApply(entry: entry, folderURL: folder, completion: completion) ?? .failed
        }
        libraryVM.canApplyGlobal = { [weak self] in self?.playlistScreenKeys().isEmpty == false }
        libraryVM.playbackSlots = { [weak self] in
            self?.playableProjects.map { ($0.screenKey, $0.project.id, $0.project.type) } ?? []
        }
        libraryVM.playbackContainsEntry = { [weak self] id in
            self?.rendererProjects.contains { $0.project.id == id } ?? false
        }
        libraryVM.onPlaybackPermissionChanged = { [weak self] entry in
            self?.applyPlaybackPermissionChange(entry: entry)
        }
        policyFocusObservation = Publishers.CombineLatest(libraryVM.$focusedId, libraryVM.$selectedId)
            .sink { [weak self] _, _ in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.settingsWindow?.isVisible == true else { return }
                    self.settingsVM.refreshWallpaperPolicy()
                }
            }
        libraryVM.onNotify = { [weak self] message in self?.notify(message) }
        // F840: 종전에는 desktopController.screenViews 스냅샷과 라이브 NSScreen.screens 를
        // **배열 인덱스**로 짝지었다. 인덱스는 안정 식별자가 아니다 — 디스플레이를 뽑거나 주
        // 디스플레이를 바꾸면 순서가 갈려, 키는 A 화면인데 이름만 B 화면 것이 붙는다.
        // 사용자가 '디스플레이' 메뉴에서 "Studio Display" 를 골랐는데 내장 화면에 적용되는
        // 조용한 오배정이었다. 안정 키(screenKey = CGDirectDisplayID)로 짝짓는다.
        libraryVM.screensProvider = { [weak self] in
            guard let self else { return [] }
            let namesByKey = Dictionary(
                NSScreen.screens.map { (DesktopWindow.screenKey(for: $0), $0.localizedName) },
                uniquingKeysWith: { first, _ in first })
            let keys = GlobalPlaybackSettings.monitorLayout == .stretch
                ? NSScreen.screens.map { DesktopWindow.screenKey(for: $0) }
                : self.screenViews.map(\.screenKey)
            return keys.map { key in
                (key: key, name: namesByKey[key] ?? key)
            }
        }
        libraryVM.onCancelPendingApply = { [weak self] in self?.cancelPendingRendererApply() }
        libraryVM.onRemoveScriptStorage = { [weak self] entry in
            self?.releaseRemovedEntry(entry)
            GlobalPlaybackSettings.resetOverrides(entryId: entry.id)
            do { try self?.services.removeScriptStorage(entry.userStateID) }
            catch {
                _ = self?.notify(String(format: NSLocalizedString("배경 저장 데이터 정리 실패: %@", comment: "제거된 배경 저장소 정리 실패"),
                                        error.localizedDescription))
            }
        }
        libraryVM.onAssignmentsChanged = { [weak self] in
            guard let self else { return }
            _ = self.applyCurrentSelection()  // 할당 변경 즉시 반영
            self.schedulePlaylistTimer()
        }
        // F070: Remove the active selection before any assignment refresh.
        libraryVM.onGlobalSelectionRemoved = { [weak self] in
            self?.currentProjectId = nil
        }
        libraryVM.onPlaylistChanged = { [weak self] in
            self?.playlistConfigurationDidChange()
        }
        libraryVM.onOpenInteraction = { [weak self] entry in self?.openWebInteraction(for: entry) }
        libraryVM.onOpenSettings = { [weak self] in self?.openSettings() }
        libraryVM.onAdvancePlaylist = { [weak self] in self?.advancePlaylist() }
        libraryVM.onTogglePause = { [weak self] in self?.toggleGlobalPause() ?? false }
        // w5d-settings-ia: 음량/배속 조절이 설정 창에서 하단 바로 이관 —
        // 대상 선택은 mediaSettingsTargetIds() 한 자리로 모은다(그 함수 주석 참조).
        libraryVM.videoTargetIds = { [weak self] in self?.mediaSettingsTargetIds() ?? [] }
        // F820: 음량/배속 변경은 살아있는 플레이어에 라이브 반영 — 종전 applyCurrentSelection()
        // 전체 리마운트는 mkv/webm 에서 ffmpeg 재변환 대기+재생 리셋(t=0)을 유발했다.
        libraryVM.onVideoSettingsChanged = { [weak self] in self?.applyLiveVideoSettings() }
    }

    private var inactiveSession = false
    private var lockedSession = false
    private enum PlaybackRequest { case pause, stop, mute }
    private var playbackRequests = Set<PlaybackRequest>()
    private var playbackCenters: [NotificationCenter] = []

    static let playbackRequest = Notification.Name("kr.yaki.waple.playback.request")
    private static let screenLocked = Notification.Name("com.apple.screenIsLocked")
    private static let screenUnlocked = Notification.Name("com.apple.screenIsUnlocked")

    func observePlaybackEvents(workspace: NotificationCenter, distributed: NotificationCenter) {
        playbackCenters.forEach { $0.removeObserver(self) }
        playbackCenters = [workspace, distributed]
        for name in [NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            workspace.addObserver(self, selector: #selector(receivePlaybackEvent(_:)), name: name, object: nil)
        }
        for name in [Self.playbackRequest, Self.screenLocked, Self.screenUnlocked] {
            distributed.addObserver(self, selector: #selector(receivePlaybackEvent(_:)), name: name, object: nil)
        }
    }

    @objc private func receivePlaybackEvent(_ event: Notification) {
        switch event.name {
        case NSWorkspace.sessionDidResignActiveNotification: inactiveSession = true
        case NSWorkspace.sessionDidBecomeActiveNotification: inactiveSession = false
        case Self.screenLocked: lockedSession = true
        case Self.screenUnlocked: lockedSession = false
        case Self.playbackRequest:
            // User-session broadcasts are not authenticated. Only accept the opt-in transport
            // commands below. They never change settings, select files or override manual pause.
            guard GlobalPlaybackSettings.allowsPlaybackRequests, let command = event.object as? String else { return }
            switch command {
            case "pause": playbackRequests.insert(.pause)
            case "resume": playbackRequests.remove(.pause)
            case "stop": playbackRequests.insert(.stop)
            case "start": playbackRequests.remove(.stop)
            case "mute": playbackRequests.insert(.mute)
            case "unmute": playbackRequests.remove(.mute)
            case "clear": playbackRequests.removeAll()
            default: return
            }
        default: return
        }
        applyPlaybackPolicy()
    }

    static func isLoginLaunch(_ event: NSAppleEventDescriptor?) -> Bool {
        guard let event, event.eventID == AEEventID(kAEOpenApplication) else { return false }
        if event.paramDescriptor(forKeyword: AEKeyword(keyAELaunchedAsLogInItem))?.booleanValue == true {
            return true
        }
        return event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        loginItemLaunch = Self.isLoginLaunch(NSAppleEventManager.shared().currentAppleEvent)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 공유 에셋 해석 결과를 시작 시 1회 남긴다 — 이게 비면 씬이 흰 화면으로 나온다.
        // 배포 산출물에서 동봉 에셋이 통째로 빠진 채 나간 적이 있어(v0.1.0-beta.3), 지원·검증
        // 양쪽에서 "무엇을 잡았는가" 를 바로 볼 수 있어야 한다.
        // 경로만 찍으면 안 된다 — 루트가 **잡혔다**와 그 루트가 **쓸모 있다**는 다르다. 동봉본이
        // 포장에서 빠지거나 사용자가 엉뚱한 폴더를 지정하면 목록에는 뜨는데 shaders/common.h 가
        // 없어 셰이더가 심볼 부재로 조용히 깨진다. 그래서 루트마다 유효 여부를 함께 남긴다.
        let roots = SceneRenderer.resolvedAssetBaseRoots()
        let valid = roots.filter { BaseAssetsSettings.isValidBaseAssetsPack($0) }
        if roots.isEmpty {
            NSLog("%@", "[Waple] base assets: **없음** — 씬이 흰 화면으로 그려진다(설정에서 지정 필요)")
        } else {
            let listed = roots.map { r in
                (BaseAssetsSettings.isValidBaseAssetsPack(r) ? "ok " : "무효 ") + r.path
            }.joined(separator: " | ")
            NSLog("%@", "[Waple] base assets: 유효 \(valid.count)/\(roots.count) — " + listed)
            if valid.isEmpty {
                NSLog("%@", "[Waple] base assets: 유효한 루트가 하나도 없다 — "
                      + "shaders/common.h 부재. 셰이더 #include 가 드롭돼 씬이 불완전하게 그려진다")
            }
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        // 상태바 아이콘(w5d-tray) — 시스템 심볼 템플릿(라이트/다크 메뉴바 자동 적응) + 재생/정지/오류
        // 글리프·툴팁. 초기값도 refreshStatusIcon() 을 거쳐 이후 갱신과 동일 경로를 탄다.
        refreshStatusIcon()

        // 트레이 축소(SP5′): 설정은 전부 설정 창으로 — 창 없이 필요한 동작만 남긴다.
        let menu = NSMenu()
        menu.delegate = self   // 열 때마다 일시정지 항목 제목 최신화(menuNeedsUpdate)
        // F840: 창이 닫힌 동안 도착한 알림 자리. 평소엔 숨김이라 기존 메뉴 모양은 그대로다.
        let notice = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        notice.isEnabled = false
        notice.isHidden = true
        menu.addItem(notice)
        noticeMenuItem = notice
        menu.addItem(NSMenuItem(title: NSLocalizedString("Waple 열기", comment: ""),
                                action: #selector(openLibrary), keyEquivalent: "l"))
        menu.addItem(recentMenuItem())  // 최근 배경 서브메뉴(작업 6 — 구현은 확장)
        let pause = NSMenuItem(title: NSLocalizedString("일시정지", comment: ""),
                               action: #selector(togglePauseFromMenu), keyEquivalent: "p")
        menu.addItem(pause)
        pauseMenuItem = pause
        // w5d-tray: 메뉴바 상주 앱의 핵심 가치(창을 열지 않고 즉시 조작) — 하단 바엔 이미 있던
        // "다음 배경"을 트레이에도. WE 본가 트레이의 'Change wallpaper' 대응.
        let next = NSMenuItem(title: NSLocalizedString("다음 배경", comment: ""),
                              action: #selector(advanceFromMenu), keyEquivalent: "]")
        menu.addItem(next)
        nextMenuItem = next
        menu.addItem(NSMenuItem(title: NSLocalizedString("설정…", comment: ""),
                                action: #selector(openSettings), keyEquivalent: ","))
        menu.addItem(.separator())
        // 이 항목만 영어 원문("Quit Waple")이라 한국어 UI 에 영어가 섞여 있었다. 한글이 없어
        // 커버리지 오라클도 한글 스윕도 못 잡는 역방향 결함이다 — 키를 한국어로 뒤집어야
        // 오라클의 사정권에 들어온다(§9.3).
        menu.addItem(NSMenuItem(title: NSLocalizedString("Waple 종료", comment: ""),
                                action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
        statusMenu = menu

        resourcePressureObserver.onChange = { [weak self] in self?.applyPlaybackPolicy() }
        resourcePressureObserver.start()
        videoCycleObserver = NotificationCenter.default.addObserver(
            forName: VideoRenderer.playbackCycleEndedNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let sender = notification.object as AnyObject?,
                  let projectId = notification.userInfo?["projectId"] as? String else { return }
            let identity = ObjectIdentifier(sender)
            MainActor.assumeIsolated { self?.playlistVideoEnded(rendererIdentity: identity, projectId: projectId) }
        }
        desktopController.rebuild(spanning: GlobalPlaybackSettings.monitorLayout == .stretch)

        // 화면 구성 변경(모니터 연결/해제/해상도) 시 창 재구성 후 재적용.
        // 감사 V06: '새 디스플레이 감지' 기준선은 여기서(실행 시 구성) 캡처 — 첫 변경부터 비교가 유효하다.
        screenBaseline = ScreenCountBaseline(NSScreen.screens.count)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        // 시스템/디스플레이 슬립 중 렌더 정지, 웨이크 시 재개(수동·가림 사유가 남아 있으면 유지).
        // NSWorkspace 알림은 default 센터가 아니라 workspace 전용 센터로 온다.
        // F840: 시스템 슬립과 디스플레이 슬립을 **각각** 추적한다. 종전에는 넷이 전부 하나의
        // .sleep 사유를 켜고 껐기 때문에, 한쪽이 아직 잠들어 있어도 다른 쪽의 첫 웨이크가
        // 사유를 통째로 지웠다(예: 디스플레이만 깨어난 상태에서 렌더가 재개).
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        observePlaybackEvents(workspace: workspaceCenter, distributed: DistributedNotificationCenter.default())
        workspaceCenter.addObserver(self, selector: #selector(systemSleepBegan),
                                    name: NSWorkspace.willSleepNotification, object: nil)
        workspaceCenter.addObserver(self, selector: #selector(systemSleepEnded),
                                    name: NSWorkspace.didWakeNotification, object: nil)
        workspaceCenter.addObserver(self, selector: #selector(displaySleepBegan),
                                    name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspaceCenter.addObserver(self, selector: #selector(displaySleepEnded),
                                    name: NSWorkspace.screensDidWakeNotification, object: nil)

        // 마지막 선택 배경 복원.
        restoreLastWallpaper()
        startPlaylists(loginItemLaunch: loginItemLaunch || Self.isLoginLaunch(NSAppleEventManager.shared().currentAppleEvent))

        // 가림 자동 일시정지 폴링 시작(꺼져 있으면 no-op).
        scheduleOcclusionTimer()
        schedulePlaybackPolicyTimer()

        // 스모크 확인용: 실행 시 메인창 자동 오픈 + 첫 항목 포커스(인스펙터가 채워진 상태로
        // 캡처되도록 — 판정 게이트용). 해석은 전부 SmokeLaunch(순수 + 단위 테스트) 가 한다.
        let smoke = SmokeLaunch.current
        if smoke.opensLibrary {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                MainActor.assumeIsolated {
                    self.openLibrary()
                    guard smoke.focusesFirstEntry else { return }
                    self.libraryVM.focusedId = self.libraryVM.entries.first?.id
                    self.libraryVM.panelVisible = smoke.showsInspector
                }
            }
        }

        // 설정 창 캡처용(판정 게이트): WAPLE_SMOKE_SETTINGS=1 이면 설정 창 자동 오픈.
        if smoke.opensSettings {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                MainActor.assumeIsolated { self.openSettings() }
            }
        }

        // 최초 실행 온보딩(앱셸 스코프 B). 항목 상태는 기존 감지에서, "해결"은 기존 배관을 재사용.
        onboardingModel.readiness = { [weak self] in
            (content: !(self?.store.entries.isEmpty ?? true),
             baseAssets: BaseAssetsSettings.baseAssetsDirectory != nil,
             ffmpeg: FFmpegConverter.isAvailable)
        }
        onboardingModel.onChooseBaseAssets = { [weak self] in self?.chooseBaseAssets() }
        onboardingModel.onOpenSettings = { [weak self] in self?.openSettings() }
        // w5d-onboarding: '배경 추가' 행 "가져오기…" — WallpaperGridView.importFolder 와 동일한
        // NSOpenPanel+routeImport 배선(ImportPanel)을 재사용해 필수 단계를 시트에서 한 번에 끝낸다.
        onboardingModel.onImport = { [weak self] in
            guard let self else { return }
            ImportPanel.run(into: self.libraryVM)
        }
        maybePresentOnboarding()
    }

    /// 첫 실행이면 라이브러리 창 + 안내 시트를 1회 띄운다. 스모크 캡처와 분리:
    /// WAPLE_SMOKE_ONBOARDING 은 (플래그 무관) 강제 표시, 그 외 WAPLE_SMOKE* 는 억제(기존 4종 무회귀).
    private func maybePresentOnboarding() {
        let smoke = SmokeLaunch.current
        if smoke.forcesOnboarding {
            // 창 오픈은 위 smoke.opensLibrary 블록이 이미 예약했다(온보딩 강제도 그 집합에 든다).
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                MainActor.assumeIsolated { self.onboardingModel.present() }
            }
            return
        }
        guard Onboarding.shouldPresent(completed: onboardingCompleted),
              !smoke.suppressesOnboarding else { return }
        onboardingCompleted = true   // 표시 시점에 확정 — 1회 보장(재표시 안 함)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            MainActor.assumeIsolated { self.openLibrary(); self.onboardingModel.present() }
        }
    }

    /// WE 기본(공유) 에셋 팩 폴더 선택. 일부 씬은 패키지에 없는 공유 텍스처(particle/halo 등)를
    /// 참조하므로, 사용자의 WE assets 폴더를 가리키면 누락 텍스처가 정상 표시된다.
    @objc private func chooseBaseAssets() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        // NSOpenPanel 의 prompt·message 도 AppKit 경로라 자동 해석이 없다(청사진 §5.1).
        panel.prompt = NSLocalizedString("선택", comment: "열기 패널 확인 버튼")
        panel.message = NSLocalizedString(
            "Wallpaper Engine 기본 에셋(assets) 폴더를 선택하세요. 패키지에 없는 공유 텍스처를 여기서 불러옵니다.",
            comment: "공유 에셋 폴더 선택 안내")
        panel.directoryURL = BaseAssetsSettings.baseAssetsDirectory
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        BaseAssetsSettings.baseAssetsDirectory = url
        if settingsWindow?.isVisible == true { settingsVM.refreshLUTs() }
        _ = applyCurrentSelection()  // 누락 텍스처 즉시 반영(할당-전용 표시 중에도 — P-B4)
    }

    /// 현재 적용된 웹 월페이퍼의 조작 창(실입력 프록시 + 라이브 미러)을 연다.
    private func openWebInteraction(for entry: LibraryEntry) {
        for (renderer, slot) in zip(renderers, rendererProjects) {
            guard slot.project.userStateID == entry.userStateID, slot.project.type == .web,
                  let web = renderer as? DesktopWebInteraction, web.supportsInteraction else { continue }
            web.openInteractionPanel()
            return
        }
        notify(NSLocalizedString("웹 월페이퍼가 적용되어 있지 않습니다 — 웹 배경을 먼저 적용하세요",
                                 comment: "조작 창 — 웹 배경 없음"))
    }

    @objc private func openLibrary() {
        if libraryWindow == nil {
            let root = MainWindowView(viewModel: libraryVM, banner: bannerModel,
                                      onboarding: onboardingModel,
                                      screenFrames: {
                                          Dictionary(NSScreen.screens.map { (DesktopWindow.screenKey(for: $0), $0.frame) },
                                                     uniquingKeysWith: { first, _ in first })
                                      }, canAdvancePlaylist: { [weak self] in self?.canAdvancePlaylist ?? false })
            let hosting = NSHostingController(rootView: root)
            // SwiftUI .toolbar → NSToolbar 브리징(macOS 14+ 전용 — 그래서 배포 타깃도 14).
            hosting.sceneBridgingOptions = [.toolbars]
            let window = NSWindow(contentViewController: hosting)
            window.title = "Waple"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.toolbarStyle = .unified
            window.setContentSize(Metrics.windowDefault)
            window.minSize = Metrics.windowMin
            // `window.appearance = NSAppearance(named: .darkAqua)` 를 걷어냈다(Unit E, 2026-08-17).
            // 종전 주석은 "WE 관례 — 항상 다크" 였고 근거는 2026-07-12 스펙 §3("다크 하의 시맨틱
            // 값만, 라이트 대응 없음")이었다. **그 근거를 읽고 뒤집었다**(청사진 §8.1, 사용자 승인).
            // WE 가 항상 어둡다는 것은 WE 의 사정이지 macOS 앱이 시스템 외관을 무시할 이유가 아니다 —
            // 이번 개편이 고른 "시스템이 공짜로 주는 것을 받아먹는다" 와 정면으로 모순된다.
            // 실측이 그 강제의 크기를 보여줬다: 시스템을 라이트로 바꾸고 찍은 캡처가 다크 캡처와
            // md5 까지 같았다 — 이 앱엔 라이트 모드가 아예 없었다.
            // 걷어낼 수 있게 된 전제는 리터럴 색 13곳이 전부 `ColorRole` 시맨틱으로 옮겨진 것이다
            // (Phase 2 완료). appearance 를 대입하지 않으면 창이 시스템 값을 상속한다.
            // 스펙 §3 을 근거로 되돌리지 마라 — 몰라서 어긴 것이 아니라 읽고 뒤집은 결정이다.
            // 프로그램 생성 NSWindow 는 닫힐 때 기본적으로 release 되어, 강한 참조 프로퍼티가
            // 댕글링되고 재오픈 시 use-after-free 가 된다. 프로퍼티가 수명을 관리하도록 막는다.
            window.isReleasedWhenClosed = false
            window.center()   // F024: 최초 생성 시에만 중앙 배치 — 재오픈마다 사용자가 옮긴 위치를 되돌리지 않는다.
            libraryWindow = window
        }
        // F023: orderFront 계열은 최소화된 창을 복원하지 않는다 — 액세서리 앱(Dock 아이콘 없음)이라
        // 트레이가 유일한 재진입점인데 deminiaturize 가 없으면 최소화된 라이브러리 창이 영영 안 뜬다.
        if libraryWindow?.isMiniaturized == true { libraryWindow?.deminiaturize(nil) }
        libraryWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        // F840: 창이 닫힌 동안 쌓인 알림을 창이 열리는 순간 배너로 승격한다 — 상태바 툴팁/트레이
        // 항목은 사용자가 찾아봐야 보이는 자리라, 창을 열었을 때 한 번 더 능동적으로 알린다.
        if let notice = pendingNotice {
            pendingNotice = nil
            bannerModel.show(notice)
            refreshStatusIcon()
        }
    }

    /// 설정 창(SP5′) — openLibrary 와 같은 수명 규약: isReleasedWhenClosed=false·강한 참조.
    /// (종전 이 줄은 "darkAqua·isReleasedWhenClosed=false·강한 참조" 였다 — darkAqua 강제를
    /// 걷어냈으므로 규약에서도 뺀다. 근거는 openLibrary 쪽 주석.)
    @objc func openSettings() {
        if settingsWindow == nil {
            let hosting = NSHostingController(rootView: SettingsView(vm: settingsVM))
            let window = NSWindow(contentViewController: hosting)
            window.title = NSLocalizedString("Waple 설정", comment: "")
            // 세로만 리사이즈 가능하게 한다(청사진 §9.2 의 남은 절반).
            //
            // 섹션이 6개로 늘어 콘텐츠가 약 953pt 인데 창 안쪽은 820pt 다. Unit D 가 정정했듯
            // **잘려서 도달 불가한 건 아니다** — grouped Form 은 스스로 스크롤한다(스크롤바를
            // 항상 보이게 켜고 찍으면 종전 빌드에도 트랙이 있고 썸이 약 86%). 문제는 창을 키워
            // 한눈에 볼 방법이 없다는 것이었고, 그래서 고치는 것은 스크롤이 아니라 리사이즈다.
            //
            // 높이를 키우는 방향은 택하지 않았다 — 항목은 앞으로도 늘고, Dynamic Type 큰
            // 글씨에서는 어떤 고정 높이도 결국 넘친다(F090 선례). 첫 크기는 이상 크기 그대로
            // 두고 상한만 풀어, 더 보고 싶은 사용자가 창을 늘리게 한다.
            //
            // setContentSize 는 남기되 더 이상 못 박지 않는다: .resizable 이 없던 종전에는
            // 이 한 줄이 곧 최종 크기였고, 뷰가 이상 높이를 1000 으로 말해도 창은 560×848 로
            // 되돌아갔다(Unit D 실측). 이제는 '첫 크기' 일 뿐이다.
            //
            // 폭은 잠근다. 뷰가 .frame(width: Metrics.settingsSize.width) 로 폭을 고정하고
            // 있어서 가로로 늘리면 늘어난 만큼 빈 판만 생긴다 — 늘릴 수 있는데 늘려도 아무
            // 일이 없는 것이 제일 나쁘다.
            window.styleMask = [.titled, .closable, .resizable]
            window.setContentSize(Metrics.settingsSize)
            window.contentMinSize = NSSize(width: Metrics.settingsSize.width,
                                           height: SettingsView.minHeight)
            window.contentMaxSize = NSSize(width: Metrics.settingsSize.width,
                                           height: .greatestFiniteMagnitude)
            // darkAqua 강제 제거 — 근거는 openLibrary 쪽 주석(청사진 §8.1).
            window.isReleasedWhenClosed = false
            window.center()   // F024: 최초 생성 시에만 — 재오픈마다 위치를 되돌리지 않는다.
            settingsWindow = window
        }
        settingsVM.refresh()
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 화면에 실제로 걸릴 엔트리 id. 사용자가 `monitors.json` 으로 못박은 할당이 **먼저**이고,
    /// 없을 때만 재생목록이 그 화면에 돌린 배경을 쓴다. 재생목록은 애초에 못박히지 않은 화면만
    /// 굴리므로(`playlistScreenKeys()`) 두 규칙은 같은 말이다 — 어긋날 자리가 없게 둔다.
    private func effectiveAssignment(for screenKey: String) -> String? {
        guard GlobalPlaybackSettings.monitorLayout == .perMonitor else { return nil }
        return monitorStore.assignment(for: screenKey)
            ?? stagedPlaylistScreenOverrides[screenKey]
            ?? MonitorMapping.playlistOverride(screenKey: screenKey, primaryScreenKey: playlistScreenKeys().first,
                                                overrides: playlistScreenOverrides)
    }

    /// 라이브러리 엔트리 id → 배경 폴더 URL(없거나 해석 실패 → nil). MonitorMapping 주입용.
    private func projectForMount(entry: LibraryEntry, folderURL: URL) -> WallpaperProject? {
        guard let project = try? ProjectJSONParser.parse(folderURL: folderURL) else { return nil }
        return libraryVM.resolvePreset(project.with(id: entry.id, userStateID: entry.userStateID), folder: folderURL)
    }

    private func projectForEntry(_ entryId: String) -> WallpaperProject? {
        guard let entry = store.entries.first(where: { $0.id == entryId }),
              let folder = store.resolveFolderURL(for: entry) else { return nil }
        return projectForMount(entry: entry, folderURL: folder)
    }

    private func currentSelection() -> (entry: LibraryEntry, folder: URL)? {
        guard let id = currentProjectId,
              let entry = store.entries.first(where: { $0.id == id }),
              let folder = store.resolveFolderURL(for: entry) else { return nil }
        return (entry, folder)
    }

    private func videoSourceURL(for project: WallpaperProject) -> URL? {
        guard project.type == .video,
              let url = WallpaperPathSecurity.containedFileURL(project.fileName, root: project.folderURL)
        else { return nil }
        return url.standardizedFileURL
    }

    private func cancelPendingRendererApply() {
        transitionOverlays.values.forEach { $0.cancel() }
        transitionOverlays.removeAll()
        let completion = pendingRendererApplyCompletion
        pendingRendererApplyCompletion = nil
        rendererApplyGeneration &+= 1
        pendingStage?.cancel()
        pendingStage = nil
        pendingMountInstallations.removeAll()
        pendingVideoPreparation = nil
        resumeDeferredRendererApply = nil
        completion?(.cancelled)
    }

    private func completePendingRendererApply(generation: UInt64,
                                              resolution: WallpaperApplyResolution) {
        guard rendererApplyGeneration == generation else { return }
        let completion = pendingRendererApplyCompletion
        pendingRendererApplyCompletion = nil
        pendingMountInstallations.removeAll()
        pendingVideoPreparation = nil
        resumeDeferredRendererApply = nil
        completion?(resolution)
    }

    private func requestApply(
        entry: LibraryEntry,
        folderURL: URL,
        completion: @escaping (WallpaperApplyResolution) -> Void = { _ in }
    ) -> WallpaperApplyDisposition {
        guard let project = projectForMount(entry: entry, folderURL: folderURL) else {
            cancelPendingRendererApply()
            notify(NSLocalizedString("적용 실패: project.json 또는 preset dependency 를 해석할 수 없습니다",
                                     comment: "적용 실패 — 파스 불가"))
            markApplyResult(success: false)
            return .failed
        }
        guard RendererFactory.makeRenderer(for: project) != nil else {
            cancelPendingRendererApply()
            notify(String(format: NSLocalizedString("지원하지 않는 타입입니다: %@",
                                                    comment: "적용 실패 — 미지원 타입"),
                          project.type.storageString))
            markApplyResult(success: false)
            return .failed
        }
        return applyResolved(global: project, folderURL: folderURL,
                             playlistScreenKey: playlistApplyTargetScreenKey, completion: completion)
    }

    /// 현재 전역 선택을 우선 적용하고, 그것이 실패하면 화면별 할당만으로 폴백한다.
    /// 비동기 전역 실패도 같은 폴백을 타도록 완료 체인을 여기서 한 번만 구성한다.
    private func applyCurrentSelection(
        completion: @escaping (WallpaperApplyResolution) -> Void = { _ in }
    ) -> WallpaperApplyDisposition {
        if currentProjectId != nil {
            guard let selection = currentSelection() else { return requestAssignedSelection(completion: completion) }
            let outcome = requestApply(entry: selection.entry, folderURL: selection.folder) { [weak self] resolution in
                guard let self else { return }
                guard resolution == .failed else { completion(resolution); return }
                let fallback = self.requestAssignedSelection(completion: completion)
                if fallback == .applied { completion(.applied) }
                if fallback == .failed { completion(.failed) }
            }
            if outcome != .failed { return outcome }
            // F482: 전역 마운트 실패(폴더 외부 삭제/이동) 시 화면별 할당
            // 폴백. 종전엔 restoreLastWallpaper(F032)에만 있어 할당 변경·비디오 설정·베이스 에셋·
            // 화면 변경 경로는 정상인 모니터별 할당까지 전부 마운트되지 않았다.
            // (비디오 설정 경로는 F820 에서 라이브 반영으로 바뀌어 더는 재적용을 타지 않는다.)
            // 단, 마운트 가능한 할당이 하나도 없으면 폴백하지 않는다 — 빈 슬롯 성공이 살아있는
            // 렌더러까지 teardown 하는 역효과를 막는다(F035/F036 롤백 보호 유지).
            return requestAssignedSelection(completion: completion)
        }
        // 전역 선택 자체가 없는 정상 경로는 빈 슬롯 성공(기존 렌더러 정리)도 의미가 있다.
        // 위의 "실패 폴백"만 mountable 할당을 요구한다.
        return applyResolved(global: nil, folderURL: nil, completion: completion)
    }

    private func requestAssignedSelection(
        completion: @escaping (WallpaperApplyResolution) -> Void
    ) -> WallpaperApplyDisposition {
        guard resolvedScreenProjectSlots(global: nil).contains(where: { $0.project != nil }) else {
            cancelPendingRendererApply()
            return .failed
        }
        return applyResolved(global: nil, folderURL: nil, completion: completion)
    }

    /// 하단 바 음량/배속 메뉴의 **대상** 배경 id 들.
    ///
    /// **노출 판정과 같은 소스를 쓴다.** 종전에는 두 결정이 갈라져 있었다 —
    /// 노출(`NowPlayingSubtitle.showsVolumeControl`)은 하단 바가 **표시 중인 엔트리**의 유형을
    /// 보고, 대상(`VideoSettingsTarget.projectIds`)은 마운트된 **동영상 전부**를 골랐다.
    /// 멀티모니터에서 그 둘이 어긋난다: A 화면이 씬(전역 선택), B 화면이 할당된 동영상이면
    /// 메뉴는 씬 때문에 열리는데 대상은 B 의 동영상이라 **씬 음량을 올리면 다른 화면 동영상의
    /// 음량이 바뀌었다**(씬 자신은 대상 목록에 아예 없어 조용히 무시됐다).
    ///
    /// 그래서 표시 엔트리를 하단 바와 **같은 함수**(`displayedEntry`)로 구하고, 마운트된 화면
    /// 중 **그 유형인 것만** 고른다. 같은 유형이 여러 화면에 있으면 전부 대상이다(설정 창
    /// 시절부터의 "모니터별 할당 포함" 규약 유지).
    ///
    /// 아직 아무것도 마운트되지 않았으면(`rendererProjects` 비어 있음) 종전 소스로 떨어진다 —
    /// F487 이 화면 재구성 중 이 목록을 선-소거하지 않는 이유와 같은 보호다.
    private func mediaSettingsTargetIds() -> [String] {
        if let displayed = libraryVM.nowPlayingEntry {
            let type = libraryVM.playbackType(for: displayed)
            let ids = rendererProjects.filter { $0.project.type == type }.map { $0.project.id }
            if !ids.isEmpty { return VideoSettingsTarget.projectIds(currentProjectId: nil,
                                                                    activeVideoProjectIds: ids) }
        }
        return VideoSettingsTarget.projectIds(currentProjectId: currentProjectId,
                                              activeVideoProjectIds: activeVideoProjectIds)
    }

    /// F820: 음량/배속 변경 라이브 반영 — 살아있는 재생 객체를 직접 조정해 전체 리마운트
    /// (mkv/webm 은 ffmpeg 재변환 대기+재생 리셋)를 피한다.
    /// 값 저장은 호출자(NowPlayingBar)가 이미 마쳤고, 마운트 중(변환 대기)인 렌더러는
    /// attachPlayer 시 새 값을 읽으므로 별도의 재적용은 필요 없다.
    ///
    /// **[r2-H8 · r3-M14] 대상이 `VideoRenderer` 하나가 아니다.** 종전 필터
    /// `renderers.compactMap { $0 as? VideoRenderer }` 는 두 경로를 통째로 빠뜨렸다:
    ///  · `WebRenderer(mode: .videoFallback)` — ffmpeg 이 없고 컨테이너가 WebM이면
    ///    `RendererFactory` 가 돌려주는 정식 재생 경로인데, 음량이 마운트 시점 HTML 에 구워져
    ///    설정을 바꿔도 **메뉴 체크마크만 옮겨가고 소리는 그대로**였다. 배속은 그 경로에 심긴
    ///    적조차 없었다.
    ///  · 씬 오디오(`SceneRenderer.sceneAudio`) — `SceneAudioPlayer` 는 마운트 시점
    ///    `settingVolume` 을 잡고 끝이라 같은 증상이었다(하단 바는 씬에도 음량을 연다 —
    ///    `NowPlayingSubtitle.showsVolumeControl`).
    /// 셋을 `LiveMediaSettingsApplying` 한 프로토콜로 모으고 값은 **호출부가 푼다** — 씬 경로가
    /// 자기 프로젝트 id 를 들고 있지 않기 때문이다(프로토콜 선언 주석).
    ///
    /// id 는 `rendererProjects` 에서 온다. 그 선언부가 적어 둔 불변식대로 `renderers` 와
    /// **같은 순서·같은 길이**라 `zip` 이 화면별로 정확히 짝지어진다 — 화면마다 다른 배경이
    /// 붙어 있으면 화면별로 다른 값이 나가야 옳다(전역 하나로 밀면 A 화면 설정이 B 를 덮는다).
    private func applyLiveVideoSettings() {
        refreshMediaOutputs()
        for (renderer, slot) in zip(renderers, rendererProjects) {
            guard let live = renderer as? LiveMediaSettingsApplying else { continue }
            live.applyLiveMediaSettings(volume: VideoSettings.volume(id: slot.project.id),
                                        rate: VideoSettings.rate(id: slot.project.id))
        }
        syncScreenSaver()
    }

    /// AVFoundation can reject an otherwise native container after mounting. The renderer
    /// then converts the movie itself, outside the app's pre-conversion step. Record the file
    /// that reached a decoded frame so the saver and future policy restores use it as well.
    @discardableResult
    private func rememberDecodedMovie(_ renderer: WallpaperRenderer, for project: WallpaperProject) -> Bool {
        guard let video = renderer as? VideoRenderer, let actual = video.playbackURL?.standardizedFileURL,
              let source = videoSourceURL(for: project), actual.isFileURL else { return false }
        let converted = actual == source ? nil : actual
        guard mountedPreparedVideoURLs[source] != converted else { return false }
        mountedPreparedVideoURLs[source] = converted
        return true
    }

    private func syncScreenSaver(selectionChanged: Bool = false) {
        if selectionChanged && FileManager.default.fileExists(atPath: saverSnapshotURL.path) { clearSaverSnapshot() }
        if !services.syncSaver(playableProjects.map(\.project), mountedPreparedVideoURLs) {
            notify(ScreenSaverSelection.Failure.playback.localizedDescription)
        }
    }

    /// Output is per installation, not per primary monitor. Keep duplicates silent while their
    /// clocks advance. Release previous owners before enabling replacements, including on reuse.
    private func refreshMediaOutputs() {
        var claimed = Set<String>()
        var next = Set<ObjectIdentifier>()
        for (renderer, slot) in zip(renderers, rendererProjects) {
            guard renderer is DesktopAudioOutput,
                  !policyPausedScreenKeys.contains(slot.screenKey),
                  services.outputEnabled(slot.screenKey),
                  claimed.insert(slot.project.userStateID).inserted else { continue }
            next.insert(ObjectIdentifier(renderer))
        }
        guard next != audibleRenderers else { return }
        for target in [false, true] {
            for renderer in renderers {
                let identity = ObjectIdentifier(renderer)
                guard next.contains(identity) == target, audibleRenderers.contains(identity) != target else { continue }
                (renderer as? DesktopAudioOutput)?.setAudioOutputEnabled(target)
            }
        }
        audibleRenderers = next
    }

    private func configureUserShortcuts(renderer: WallpaperRenderer, project: WallpaperProject, screenKey: String) {
        if let web = renderer as? WebRenderer {
            web.allowsWebMedia = UserPropertyStore.allowsWebMedia(id: project.userStateID)
            web.onVideoEnded = { [weak self, weak web] in
                guard let self, let web else { return }
                self.playlistVideoEnded(rendererIdentity: ObjectIdentifier(web), projectId: project.id)
            }
        }
        guard let scene = renderer as? SceneRenderer else { return }
        scene.screenID = screenKey
        scene.allowsSceneScripts = UserPropertyStore.allowsSceneScripts(id: project.userStateID)
        let names = Set(libraryVM.shortcutBindings(for: project.id).keys)
        scene.setScriptUserShortcutHandler(names: names) { [weak self, weak scene] name in
            guard let self, let scene else { return }
            let current = zip(self.renderers, self.rendererProjects).contains { renderer, slot in
                (renderer as AnyObject) === scene && slot.screenKey == screenKey
                    && slot.project.userStateID == project.userStateID
            }
            let stillInstalled = self.store.entries.contains {
                $0.id == project.id && $0.userStateID == project.userStateID
            }
            UserShortcutDispatch.open(name: name, isCurrent: current && stillInstalled,
                bindings: { self.libraryVM.shortcutBindings(for: project.id) },
                opener: { NSWorkspace.shared.open($0) })
        }
    }

    private func releaseRemovedEntry(_ entry: LibraryEntry) {
        if stagedPlaylistScreenOverrides.values.contains(entry.id)
            || (pendingRendererApplyCompletion != nil && pendingMountInstallations.contains(entry.userStateID)) {
            cancelPendingRendererApply()
        }
        playlistScreenOverrides = playlistScreenOverrides.filter { $0.value != entry.id }
        let removed = rendererProjects.indices.filter { rendererProjects[$0].project.userStateID == entry.userStateID }
        guard !removed.isEmpty else { return }
        invalidateStillCapture()
        for index in removed.reversed() {
            let key = rendererProjects.remove(at: index).screenKey
            retire(renderers.remove(at: index), key: key)
            rendererViews.removeValue(forKey: key)
            transitionOverlays.removeValue(forKey: key)?.cancel()
            policyPausedScreenKeys.remove(key)
            policyRestoreAfter.removeValue(forKey: key)
        }
        policyPauseState.reset()
        policyMuteState.reset()
        activeVideoProjectIds = playableProjects.filter { $0.project.type == .video }.map { $0.project.id }
        refreshMediaOutputs()
        syncScreenSaver(selectionChanged: true)
        if needsSaverSnapshot { scheduleDesktopStillSync() }
    }

    private func applyPlaybackPermissionChange(entry: LibraryEntry) {
        let id = entry.userStateID
        // The hidden candidate already has a snapshot of the old permissions, even when
        // none of the visible renderers belongs to this installation.
        if pendingRendererApplyCompletion != nil && pendingMountInstallations.contains(id) {
            cancelPendingRendererApply()
        }
        let affected = rendererProjects.indices.filter { rendererProjects[$0].project.userStateID == id }
        guard !affected.isEmpty else { return }
        for index in affected {
            let renderer = renderers[index]
            let staleGrants: Bool
            if let web = renderer as? WebRenderer {
                if !UserPropertyStore.allowsWebMedia(id: id) { web.allowsWebMedia = false }
                staleGrants = web.hasStaleResourceGrants(id: id)
            } else if let scene = renderer as? SceneRenderer {
                staleGrants = scene.hasStaleResourceGrants(id: id)
            } else {
                staleGrants = false
            }
            let revokedScripts = (renderer as? SceneRenderer)?.allowsSceneScripts == true
                && !UserPropertyStore.allowsSceneScripts(id: id)
            if staleGrants || revokedScripts {
                // Revocation takes effect even if mounting the replacement fails.
                retire(renderer, key: rendererProjects[index].screenKey)
                renderers[index] = PolicyStoppedRenderer()
                policyRestoreAfter.removeValue(forKey: rendererProjects[index].screenKey)
            }
        }
        _ = applyCurrentSelection()
    }

    private func transitionPlans(screenKeys: [String], playlistScreenKey: String?) -> [String: TransitionPlan] {
        var result: [String: TransitionPlan] = [:]
        for key in screenKeys {
            let configuration = playlistStore.configuration(for: key)
            let raw = playlistScreenKey == nil ? GlobalPlaybackSettings.browseTransition : configuration.transitionConfigValue
            let kind = raw == PlaylistTransitionKind.random.weConfigValue
                ? PlaylistRandomDraw.kind(pool: playlistScreenKey == nil ? [] : configuration.transitionPool,
                                          unit: Double.random(in: 0...1))
                : PlaylistTransitionKind.resolving(weConfigValue: raw)
            guard kind != .noTransition else { continue }
            result[key] = TransitionPlan(kind: kind, duration: playlistScreenKey == nil
                ? GlobalPlaybackSettings.browseTransitionTime : configuration.transitionTimeMillis)
        }
        return result
    }

    private func installTransitionOverlays(images: [String: NSImage], plans: [String: TransitionPlan], generation: UInt64) {
        guard generation == rendererApplyGeneration else { return }
        for (key, image) in images {
            guard let plan = plans[key], let view = rendererViews[key],
                  let index = rendererProjects.firstIndex(where: { $0.screenKey == key }),
                  !(renderers[index] is PolicyStoppedRenderer) else { continue }
            guard let overlay = PlaylistTransitionView(oldImage: image, kind: plan.kind,
                durationMillis: plan.duration, completion: { [weak self] in
                    guard let self, self.rendererApplyGeneration == generation else { return }
                    self.transitionOverlays.removeValue(forKey: key)
                }) else { continue }
            overlay.frame = view.bounds
            overlay.autoresizingMask = [.width, .height]
            view.addSubview(overlay)
            transitionOverlays[key] = overlay
        }
    }

    @discardableResult
    private func applyResolved(global project: WallpaperProject?, folderURL: URL?,
                               preparedVideoURLs: [URL: URL] = [:],
                               continuingGeneration: UInt64? = nil,
                               playlistScreenKey: String? = nil,
                               requiredPlaylistEntryId: String? = nil,
                               capturedTransitionImages: [String: NSImage]? = nil,
                               capturedTransitionPlans: [String: TransitionPlan]? = nil,
                               completion: @escaping (WallpaperApplyResolution) -> Void = { _ in })
        -> WallpaperApplyDisposition {
        let generation: UInt64
        if let continuingGeneration {
            guard continuingGeneration == rendererApplyGeneration else { return .failed }
            generation = continuingGeneration
        } else {
            cancelPendingRendererApply()
            generation = rendererApplyGeneration
        }
        if let project {
            guard let entry = store.entries.first(where: {
                $0.id == project.id && $0.userStateID == project.userStateID
            }), let installedFolder = store.resolveFolderURL(for: entry),
                installedFolder.standardizedFileURL == folderURL?.standardizedFileURL else { return .failed }
        }
        // 화면별로 마운트할 프로젝트 결정(할당 있으면 그 폴더, 없으면 전역; 폴더당 1회 파스) — 추출 로직.
        let screens = screenViews
        let projectSlots = resolvedScreenProjectSlots(global: project,
            screenRequiringAssignment: requiredPlaylistEntryId == nil ? nil : playlistScreenKey)
        let screenProjects = Array(zip(screens, projectSlots)).compactMap { screen, slot -> (screenKey: String, view: NSView, project: WallpaperProject)? in
            let previous = rendererProjects.first { $0.screenKey == screen.screenKey }?.project
            let keepExisting = GlobalPlaybackSettings.monitorLayout == .perMonitor
                && playlistScreenKey != nil && screen.screenKey != playlistScreenKey
                && rendererViews[screen.screenKey] === screen.view
            guard let project = keepExisting ? previous : slot.project else { return nil }
            return (screen.screenKey, screen.view, project)
        }
        if let playlistScreenKey {
            // 주 화면도 실제 대상과 요청이 같아야 커서와 선택을 확정한다.
            // 비동기 준비 도중 고정 배정이 바뀌거나 화면이 빠진 경우도 다시 확인한다.
            guard playlistScreenKeys().contains(playlistScreenKey),
                  let expected = requiredPlaylistEntryId ?? project?.id,
                  screenProjects.contains(where: { $0.screenKey == playlistScreenKey && $0.project.id == expected })
            else { return .failed }
        }
        var reusedRenderers: [String: WallpaperRenderer] = [:]
        if let playlistScreenKey, GlobalPlaybackSettings.monitorLayout == .perMonitor {
            for (renderer, slot) in zip(renderers, rendererProjects) where slot.screenKey != playlistScreenKey {
                if screenProjects.contains(where: {
                    $0.screenKey == slot.screenKey && $0.project == slot.project
                        && rendererViews[slot.screenKey] === $0.view
                }) { reusedRenderers[slot.screenKey] = renderer }
            }
        }

        let mountProjects = screenProjects.map { (screenKey: $0.screenKey, project: $0.project) }
        pendingMountInstallations = Set(mountProjects.map { $0.project.userStateID })
        let mountDecisions = playbackDecisions(for: mountProjects)
        let deferredProjects = mountProjects.filter { reusedRenderers[$0.screenKey] == nil }
        // The stop policy may become active either before or during media preparation. In both
        // cases keep the request (but no hidden decoder) until the candidate can run.
        let deferUntilRunnable: () -> Void = { [weak self] in
            guard let self else { return }
            self.pendingRendererApplyCompletion = completion
            self.resumeDeferredRendererApply = { [weak self] in
                guard let self, self.rendererApplyGeneration == generation,
                      !self.playbackDecisions(for: deferredProjects).contains(where: \.policyWantsStop) else { return }
                self.resumeDeferredRendererApply = nil
                self.pendingRendererApplyCompletion = nil
                let outcome = self.applyResolved(global: project, folderURL: folderURL,
                    preparedVideoURLs: preparedVideoURLs, continuingGeneration: generation,
                    playlistScreenKey: playlistScreenKey, requiredPlaylistEntryId: requiredPlaylistEntryId,
                    capturedTransitionImages: capturedTransitionImages, capturedTransitionPlans: capturedTransitionPlans,
                    completion: completion)
                if outcome == .applied { completion(.applied) }
                if outcome == .failed { completion(.failed) }
            }
        }
        if zip(mountProjects, mountDecisions).contains(where: {
            reusedRenderers[$0.0.screenKey] == nil && $0.1.policyWantsStop
        }) {
            // A stopped playlist candidate can be retried without holding every display's scheduler.
            guard playlistScreenKey == nil else { return .failed }
            deferUntilRunnable()
            return .pending
        }

        // ffmpeg 필요 소스는 RendererSwap 전에 전부 준비한다. VideoRenderer.mount 안에서
        // 비동기 변환을 시작한 뒤 바로 return 하면 Swap이 성공으로 커밋해 기존 렌더러를
        // 먼저 teardown 한다. 고유 URL을 선변환해 하나라도 실패하면 Swap 자체를 열지 않는다.
        let sourcesNeedingPreparation: [URL]
        if services.canConvertVideo() {
            sourcesNeedingPreparation = screenProjects.compactMap { pair in
                guard reusedRenderers[pair.screenKey] == nil, let source = videoSourceURL(for: pair.project),
                      FFmpegConverter.needsConversion(source),
                      preparedVideoURLs[source] == nil else { return nil }
                return source
            }
        } else {
            sourcesNeedingPreparation = []
        }
        if !sourcesNeedingPreparation.isEmpty {
            let batch = VideoPreparationBatch(sources: sourcesNeedingPreparation)
            pendingVideoPreparation = batch
            pendingRendererApplyCompletion = completion
            for source in batch.sources {
                services.convertVideo(source) { [weak self] output in
                    Task { @MainActor [weak self] in
                        guard let self,
                              self.rendererApplyGeneration == generation,
                              var current = self.pendingVideoPreparation else { return }
                        switch current.record(source: source, output: output) {
                        case .ignored:
                            self.pendingVideoPreparation = current
                        case .pending:
                            self.pendingVideoPreparation = current
                        case .failed(let failedSource):
                            NSLog("%@", "[Waple] video preparation failed: \(failedSource.path)")
                            self.notify(String(format: NSLocalizedString("적용 실패: %@",
                                                                          comment: "적용 실패 — 마운트 오류"),
                                                       String(describing: RendererError.unsupportedCodec)))
                            self.markApplyResult(success: false)
                            self.completePendingRendererApply(generation: generation,
                                                              resolution: .failed)
                        case .ready(let outputs):
                            self.pendingVideoPreparation = nil
                            let deferredCompletion = self.pendingRendererApplyCompletion ?? { _ in }
                            self.pendingRendererApplyCompletion = nil
                            let accumulatedOutputs = VideoPreparationBatch.accumulated(
                                existing: preparedVideoURLs, newlyPrepared: outputs)
                            let outcome = self.applyResolved(global: project, folderURL: folderURL,
                                                             preparedVideoURLs: accumulatedOutputs,
                                                             continuingGeneration: generation,
                                                             playlistScreenKey: playlistScreenKey,
                                                             requiredPlaylistEntryId: requiredPlaylistEntryId,
                                                             completion: deferredCompletion)
                            switch outcome {
                            case .applied: deferredCompletion(.applied)
                            case .failed: deferredCompletion(.failed)
                            case .pending:
                                // 재해석된 화면 세트가 새 소스를 요구한 경우 completion은
                                // 새 pending 배치가 다시 소유한다.
                                break
                            }
                        }
                    }
                }
            }
            return .pending
        }
        pendingVideoPreparation = nil

        let plans = capturedTransitionPlans ?? transitionPlans(
            screenKeys: screenProjects.map(\.screenKey).filter { reusedRenderers[$0] == nil },
            playlistScreenKey: playlistScreenKey)
        if capturedTransitionImages == nil, !plans.isEmpty {
            let captures = zip(renderers, rendererProjects).compactMap { renderer, slot -> (String, WallpaperFrameCapturing)? in
                guard plans[slot.screenKey] != nil, let capture = renderer as? WallpaperFrameCapturing else { return nil }
                return (slot.screenKey, capture)
            }
            if !captures.isEmpty {
                pendingRendererApplyCompletion = completion
                var batch = RendererCaptureBatch<NSImage>(screenKeys: captures.map { $0.0 })
                for (key, capture) in captures {
                    capture.captureCurrentImage { [weak self] image in
                        guard let self, self.rendererApplyGeneration == generation else { return }
                        guard let images = batch.record(screenKey: key, image: image) else { return }
                        let finish = self.pendingRendererApplyCompletion ?? { _ in }
                        self.pendingRendererApplyCompletion = nil
                        let disposition = self.applyResolved(global: project, folderURL: folderURL,
                            preparedVideoURLs: preparedVideoURLs, continuingGeneration: generation,
                            playlistScreenKey: playlistScreenKey, requiredPlaylistEntryId: requiredPlaylistEntryId,
                            capturedTransitionImages: images,
                            capturedTransitionPlans: plans, completion: finish)
                        if disposition == .applied { finish(.applied) }
                        else if disposition == .failed { finish(.failed) }
                    }
                }
                return .pending
            }
        }

        // A synchronous mount means only that a WebKit or AVFoundation load has started.
        // Keep every candidate silent and behind the live batch until all first frames arrive.
        let stage = RendererStage()
        let waitsForMedia = screenProjects.contains {
            reusedRenderers[$0.screenKey] == nil && ($0.project.type == .video || $0.project.type == .web)
        }
        let mountMute = waitsForMedia || RenderPauseComposition.wantsGlobalMute(mountDecisions)
        let mountPauseByScreen = Dictionary(zip(screenProjects.map(\.screenKey), mountDecisions.map(\.paused)),
                                            uniquingKeysWith: { _, later in later })
        let result = RendererSwap.apply(
            screens: screenProjects,
            existing: [] as [WallpaperRenderer], // Retire live renderers only in commitStage.
            reuse: { reusedRenderers[$0.screenKey] },
            makeAndMount: { pair -> WallpaperRenderer? in
                let prepared = self.videoSourceURL(for: pair.project).flatMap { preparedVideoURLs[$0] }
                guard let renderer = self.services.makeRenderer(pair.project, prepared) else { return nil }
                self.configureUserShortcuts(renderer: renderer, project: pair.project, screenKey: pair.screenKey)
                (renderer as? DesktopAudioOutput)?.setAudioOutputEnabled(false)
                let container = stage.prepare(renderer, key: pair.screenKey, in: pair.view) { [weak self] renderer, error in
                    self?.mediaPlaybackFailed(renderer, error: error)
                }
                do {
                    try RenderPauseComposition.mount(muted: mountMute,
                        paused: waitsForMedia || (mountPauseByScreen[pair.screenKey] ?? self.pauseGate.isPaused),
                        setMuted: { renderer.setPolicyMuted($0) },
                        mount: { try renderer.mount(in: container, project: pair.project) },
                        pause: { renderer.pause() })
                } catch {
                    stage.discard(renderer)
                    throw error
                }
                return renderer
            },
            teardown: { stage.discard($0) }
        )
        switch result {
        case .success(let newRenderers):
            let commit = { [weak self, weak stage] in
                guard let self, let stage else { return }
                self.commitStage(stage, newRenderers: newRenderers, screens: screenProjects,
                    global: project, preparedVideoURLs: preparedVideoURLs, generation: generation,
                    playlistScreenKey: playlistScreenKey, requiredPlaylistEntryId: requiredPlaylistEntryId,
                    capturedTransitionImages: capturedTransitionImages, plans: plans)
            }
            if let error = stage.error {
                stage.cancel()
                reportMountFailure(error)
                return .failed
            }
            guard stage.isWaiting else {
                commit()
                return .applied
            }
            pendingStage = stage
            pendingRendererApplyCompletion = completion
            stage.suspendIfRequired = { [weak self, weak stage] in
                guard let self, let stage, self.pendingStage === stage,
                      self.rendererApplyGeneration == generation,
                      self.playbackDecisions(for: deferredProjects).contains(where: \.policyWantsStop) else { return false }
                self.pendingStage = nil
                stage.cancel()
                if playlistScreenKey == nil {
                    deferUntilRunnable()
                } else {
                    self.completePendingRendererApply(generation: generation, resolution: .cancelled)
                }
                return true
            }
            stage.onSettled = { [weak self, weak stage] in
                guard let self, let stage, self.pendingStage === stage,
                      self.rendererApplyGeneration == generation else { return }
                if stage.suspendIfRequired?() == true { return }
                self.pendingStage = nil
                if let error = stage.error {
                    stage.cancel()
                    self.reportMountFailure(error)
                    self.completePendingRendererApply(generation: generation, resolution: .failed)
                } else {
                    commit()
                    self.completePendingRendererApply(generation: generation, resolution: .applied)
                }
            }
            return .pending
        case .failure(let error):
            stage.cancel()
            reportMountFailure(error)
            return .failed
        }
    }

    private func reportMountFailure(_ error: Error) {
        notify(String(format: NSLocalizedString("적용 실패: %@", comment: "적용 실패 — 마운트 오류"),
                      error.localizedDescription))
        markApplyResult(success: false)
    }

    private func commitStage(_ stage: RendererStage, newRenderers candidates: [WallpaperRenderer],
                             screens screenProjects: [(screenKey: String, view: NSView, project: WallpaperProject)],
                             global project: WallpaperProject?, preparedVideoURLs: [URL: URL],
                             generation: UInt64, playlistScreenKey: String?, requiredPlaylistEntryId: String?,
                             capturedTransitionImages: [String: NSImage]?, plans: [String: TransitionPlan]) {
        pendingMountInstallations.removeAll()
        var newRenderers = candidates
        // A policy stop or restoration may have replaced a reused renderer while another screen loaded.
        let reusedKeys = Set(screenProjects.map(\.screenKey)).subtracting(stage.containers.keys)
        for (renderer, slot) in zip(renderers, rendererProjects) {
            if reusedKeys.contains(slot.screenKey),
               let index = screenProjects.firstIndex(where: { $0.screenKey == slot.screenKey }) {
                newRenderers[index] = renderer
            } else {
                retire(renderer, key: slot.screenKey)
            }
        }
        rendererContainers.merge(stage.containers) { _, new in new }
        stage.reveal()
        renderers = newRenderers
        policyPauseState.reset()   // 렌더러 세트가 바뀌었다 → 다음 틱이 전부 다시 적용
        // 음소거도 같이 리셋한다. 새 렌더러는 `policyMuted == false` 로 태어나므로, 리셋하지
        // 않으면 엣지 추적이 "이미 음소거 중" 이라고 기억한 채 아무것도 밀지 않아 정책
        // 음소거가 배경 교체 한 번에 조용히 풀린다.
        policyMuteState.reset()
        let activeSources = Set(screenProjects.compactMap { self.videoSourceURL(for: $0.project) })
        mountedPreparedVideoURLs = mountedPreparedVideoURLs.merging(preparedVideoURLs) { _, latest in latest }
            .filter { activeSources.contains($0.key) }
        policyRestoreAfter.removeAll()
        // 위 주석의 불변식 — `RendererSwap.apply` 가 `screenProjects` 순서대로 만들므로 같은 순서다.
        // 화면 키를 함께 나른다(선언부 [2026-08-30]) — 이 배열의 위치는 모니터 인덱스가 아니다.
        rendererProjects = screenProjects.map { (screenKey: $0.screenKey, project: $0.project) }
        for (renderer, slot) in zip(renderers, rendererProjects) {
            rememberDecodedMovie(renderer, for: slot.project)
        }
        if settingsWindow?.isVisible == true { settingsVM.refreshLUTs() }
        libraryVM.objectWillChange.send()
        rendererViews = Dictionary(screenProjects.map { ($0.screenKey, $0.view) }, uniquingKeysWith: { _, later in later })
        installTransitionOverlays(images: capturedTransitionImages ?? [:], plans: plans, generation: generation)
        if let playlistScreenKey, GlobalPlaybackSettings.monitorLayout == .perMonitor {
            let primaryPlaylistScreen = playlistScreenKeys().first
            for slot in rendererProjects where slot.screenKey != playlistScreenKey
                && slot.screenKey != primaryPlaylistScreen
                && monitorStore.assignment(for: slot.screenKey) == nil {
                playlistScreenOverrides[slot.screenKey] = slot.project.id
            }
        }
        if requiredPlaylistEntryId == nil {
            currentProjectId = project?.id
        }
        activeVideoProjectIds = playableProjects
            .filter { $0.project.type == .video }
            .map { $0.project.id }
        // F028: syncVideoPath 는 activeVideoProjectIds 와 같은 소스(모니터별 할당 반영된
        // screenProjects)를 써야 한다 — 종전엔 여기서만 전역 project 파라미터에 게이팅돼, 전역
        // 선택 없이(project==nil) 화면별 할당만으로 동영상을 표시 중이면 화면보호기 videoPath 가
        // 절대 갱신되지 않았다. screenProjects 는 미할당 화면에 전역을 폴백하므로 전역이 동영상인
        // 경우도 그대로 포함된다(무회귀) — 여러 화면이 서로 다른 동영상이면 첫 번째를 채택.
        syncScreenSaver(selectionChanged: true)
        applyPlaybackPolicy()
        scheduleDesktopStillSync()  // 정적 배경 동기화(옵션, 기본 꺼짐 — 내부에서 가드)
        if project != nil {
            // F480: 최근 배경은 파서 id(project.id)가 아니라 라이브러리 엔트리 id 여야 한다 —
            // F194 접미 유일화 엔트리(x-2)는 둘이 달라 menuNeedsUpdate 가 무접미 id 의 다른
            // 엔트리를 집거나(원본 제거 시) 못 찾았다. 마운트 폴더로 엔트리 id 를 역탐색한다.
            pushRecent(requiredPlaylistEntryId ?? project?.id)
        } else {
            // F029: 전역 선택 없이 화면별 할당만으로 적용하는(공식 지원되는) 모드에서는
            // pushRecent(nil) 이 항상 no-op 이라 실제 적용된 배경이 '최근 배경' 메뉴에 전혀
            // 쌓이지 않았다 — 화면별로 실제 마운트된 프로젝트 id 를 대신 반영한다(중복은
            // pushRecent/RecentWallpapers.push 자체가 제거).
            // F480: 이 분기는 global == nil 이라 마운트된 프로젝트는 전부 화면 할당에서 왔다 —
            // 파서 id 대신 할당 스토어의 엔트리 id 를 그대로 push(접미 유일화 정합).
            screenProjects.forEach { pushRecent(effectiveAssignment(for: $0.screenKey)) }
        }
        baseAssetsWarningGate.presentIfNeeded(
            after: .success(newRenderers),
            fingerprint: BaseAssetsSettings.fingerprint,
            missingRequiredSharedAssets: { renderer in
                (renderer as? SceneRenderer)?.hasMissingRequiredSharedAssets
            },
            present: { [weak self] message in
                guard let self else { return false }
                return self.notify(message)
            }
        )
        markApplyResult(success: true)
    }

    private func retire(_ renderer: WallpaperRenderer, key: String) {
        audibleRenderers.remove(ObjectIdentifier(renderer))
        (renderer as? MediaPreparationReporting)?.onPreparationEvent = nil
        renderer.teardown()
        rendererContainers.removeValue(forKey: key)?.removeFromSuperview()
    }

    /// A failure *after* the first frame belongs only to the renderer that actually failed.
    /// A video-sequence playlist must not wait forever for a playback-ended event from it.
    private func mediaPlaybackFailed(_ renderer: WallpaperRenderer, error: Error) {
        guard let index = renderers.firstIndex(where: { $0 === renderer }) else { return }
        let slot = rendererProjects[index]
        let message = slot.project.type == .web
            ? NSLocalizedString("웹 배경을 불러올 수 없습니다: %@", comment: "웹 배경 로드 실패")
            : NSLocalizedString("비디오를 재생할 수 없습니다: %@", comment: "비디오 비동기 실패")
        notify(String(format: message, error.localizedDescription))
        markApplyResult(success: false)
        let stopped = PolicyStoppedRenderer(failedMedia: true, pendingVideoEnd: slot.project.type == .video)
        retire(renderer, key: slot.screenKey)
        renderers[index] = stopped
        policyRestoreAfter.removeValue(forKey: slot.screenKey)
        if libraryVM.selectedId == slot.project.id && !playableProjects.contains(where: { $0.project.id == slot.project.id }) {
            libraryVM.selectedId = nil  // Keep the stored selection for a future launch.
            currentProjectId = nil
        }
        libraryVM.objectWillChange.send()
        activeVideoProjectIds = playableProjects.filter { $0.project.type == .video }.map { $0.project.id }
        invalidateStillCapture()
        syncScreenSaver(selectionChanged: true)
        if needsSaverSnapshot { scheduleDesktopStillSync() }
        applyPlaybackPolicy()
    }

    func restoreLastWallpaper() {
        guard let id = store.selectedId else {
            _ = applyCurrentSelection()
            return
        }
        // 저장된 선택은 다음 실행의 후보일 뿐이다. 해석 및 첫 프레임이 확인돼야 적용 중으로 표시한다.
        libraryVM.selectedId = nil
        guard let entry = store.entries.first(where: { $0.id == id }),
              let folder = store.resolveFolderURL(for: entry) else {
            handleRestoredWallpaperFailure()
            return
        }
        let outcome = requestApply(entry: entry, folderURL: folder) { [weak self] resolution in
            guard let self else { return }
            if resolution == .applied { self.libraryVM.selectedId = id }
            if resolution == .failed { self.handleRestoredWallpaperFailure() }
        }
        if outcome == .applied { libraryVM.selectedId = id }
        if outcome == .failed { handleRestoredWallpaperFailure() }
    }

    private func handleRestoredWallpaperFailure() {
        // F031: 실패한 선택이 Now Playing/그리드에 계속 "적용됨"으로 오표시되지 않도록 UI 쪽 선택을
        // 비운다(영속 store.selectedId 는 유지 — 다음 실행도 같은 배경을 먼저 시도한다).
        libraryVM.selectedId = nil
        // F032: **비동기 ffmpeg 실패도** 화면별 할당 폴백을 탄다. pending을 Bool true로 접던
        // 시기에는 시작 화면이 빈 채로 남고 이 분기가 영원히 실행되지 않았다.
        _ = requestAssignedSelection { _ in }
    }

    /// F034: didChangeScreenParametersNotification 은 단일 모니터 연결/해제·해상도 정착·Dock
    /// 표시-숨김·디스플레이 슬립/웨이크에서 macOS 가 보통 2~4회 연속 발화한다 — 디바운스 없이 매번
    /// 반응하면 배경이 반복 리마운트된다(동영상 t=0 재시작·웹 페이지 리로드·텍스처 재업로드).
    /// scheduleDesktopStillSync 와 동일한 취소+재예약 패턴으로 흡수.
    @objc private func screensChanged() {
        invalidateStillCapture()
        screenChangeWork?.cancel()
        // DispatchWorkItem 블록은 @Sendable 이지만 이 워크아이템은 바로 아래에서 메인 큐에만
        // 예약된다 — 실행 위치가 메인임을 assumeIsolated 로 알린다(scheduleDesktopStillSync 도 동일).
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            MainActor.assumeIsolated { self.performScreensChanged() }
        }
        screenChangeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    private func performScreensChanged() {
        libraryVM.objectWillChange.send()
        // F033: 새 디스플레이가 연결됐으면(정착 전 대비 화면 수 증가) 화면별 지정 기능을 안내 —
        // 재구성/재적용 '전'에 스냅샷해야 rebuild 이후에도 비교가 유효하다.
        let newScreenDetected = screenBaseline.update(settled: NSScreen.screens.count)

        // F036/F035: renderers 를 여기서 선-소거하면 desktopController.rebuild() 직후 재적용이 실패했을 때
        // RendererSwap.apply(existing:) 의 롤백 안전망("mount 실패 시 existing 은 건드리지 않는다")이 이미
        // 빈 배열을 붙잡아 무력화된다. 살아있는 renderers 를 그대로 넘겨 applyResolved → RendererSwap 이
        // 성공했을 때만 이전 렌더러를 정리하고, 실패하면 보존하게 한다(옛 창은 rebuild 로 사라지지만, 다음
        // 재시도가 성공할 때까지 renderers 배열 자체는 유효한 객체를 유지 — 자원 정리를 성공 시점까지 지연).
        // F487: activeVideoProjectIds 도 여기서 선-소거하지 않는다 — 재적용 실패 시 롤백으로 살아있는
        // 비디오 렌더러의 음량/배속 타깃(VideoSettingsTarget.projectIds)이 사라져 하단 바 조절이
        // 묵묵히 무시되는 상태가 됐다. 성공 시 applyResolved 가 screenProjects 기준으로 항상 재계산하므로 불필요.
        desktopController.rebuild(spanning: GlobalPlaybackSettings.monitorLayout == .stretch)
        // F840: rebuild() 는 옛 창을 **먼저 전부 놓아버린다**(DesktopWindowController.rebuild →
        // teardown → orderOut). 그래서 재적용이 실패하면 위 F036 롤백이 보존한 renderers 는
        // "이미 사라진 창에 마운트된" 렌더러가 된다 — 화면에는 아무 배경도 없는데 AVPlayer·
        // MTKView·WKWebView 는 다음 성공까지 계속 디코드/드로우한다(F035/F036 주석이 "자원 정리를
        // 성공 시점까지 지연"이라고 적어 둔 대가가 이것이다). 롤백 자체는 그대로 둔다(applyResolved
        // 안에서 mount 실패 시 기존 렌더러를 지키는 안전망은 여전히 필요하다). 창이 사라진 뒤에는
        // 보존할 대상이 아니므로, 실패가 확정된 이 시점에만 정리하고 다음 적용에 맡긴다.
        let outcome = applyCurrentSelection { [weak self] resolution in
            guard resolution != .applied else { return }
            self?.cleanupAfterFailedScreenRebuild()
        }
        if outcome == .failed { cleanupAfterFailedScreenRebuild() }
        schedulePlaylistTimer()
        if !desktopStillSync { restoreDesktopOriginals() }

        if newScreenDetected {
            notify(NSLocalizedString(
                "새 디스플레이가 연결됐습니다 — 화면마다 다른 배경을 지정하려면 '디스플레이' 버튼을 확인하세요",
                comment: "새 모니터 감지 안내"))
        }
    }

    private func cleanupAfterFailedScreenRebuild() {
        for (renderer, slot) in zip(renderers, rendererProjects) { retire(renderer, key: slot.screenKey) }
        renderers = []
        rendererProjects = []
        invalidateStillCapture()
        if FileManager.default.fileExists(atPath: saverSnapshotURL.path) { clearSaverSnapshot() }
        libraryVM.objectWillChange.send()
        rendererViews.removeAll()
        policyPausedScreenKeys.removeAll()
        policyPauseState.reset()
        policyMuteState.reset()   // 렌더러 세트가 비었다 — 정지와 같은 이유로 함께 리셋한다
        activeVideoProjectIds = []
    }

    /// 로그인 시 연결된 비고정 화면에서만 한 번 요청한다. 재연결·설정 변경은 새 로그인 이벤트가 아니다.
    func startPlaylists(loginItemLaunch: Bool) {
        guard !startedPlaylists else { return }
        startedPlaylists = true
        if loginItemLaunch {
            for key in playlistScreenKeys() {
                let configuration = playlistStore.configuration(for: key)
                if configuration.enabled, configuration.mode == .logon, !configuration.ids.isEmpty {
                    pendingLoginPlaylists[key] = configuration
                }
            }
        }
        schedulePlaylistTimer()
    }

    var hasPlaylistTimer: Bool { playlistTimer != nil }

    /// 재생목록 틱 재구성.
    ///
    /// **간격 타이머에서 1초 틱으로 바뀌었다.** WE 는 매 프레임 경과시간을 누적하고(§6.1) 그
    /// 시계를 자기가 들고 있다 — 그래야 ① 정지 중엔 시계가 멈추고 ② 절전에서 깨어난 한 번의
    /// 큰 델타가 5초로 잘리고 ③ 재부팅 너머로 이어진다. 종전처럼 "간격만큼 뒤에 한 번 깨는"
    /// 타이머는 그 셋 중 어느 것도 표현할 수 없다(운영체제가 타이머를 언제 깨웠는지가 곧
    /// 정책이 된다). 판정은 전부 `PlaylistDriver` → `WapleCore.PlaylistRuntime` 이 한다.
    ///
    /// F483 의 "후보 1개면 타이머를 걸지 않는다" 가드는 그대로다 — 매 간격 같은 배경을
    /// 리마운트하는 것을 막는 규칙이고, 시계가 바뀌어도 이유가 그대로다.
    private func playlistConfigurationDidChange() {
        if playlistDriver.hasPendingAdvance { cancelPendingRendererApply() }
        schedulePlaylistTimer()
        libraryVM.objectWillChange.send()
    }

    private func schedulePlaylistTimer() {
        playlistTimer?.invalidate()
        playlistTimer = nil
        let keys = playlistScreenKeys()
        pendingLoginPlaylists = pendingLoginPlaylists.filter { keys.contains($0.key) && playlistStore.configuration(for: $0.key) == $0.value }
        let configurations = keys.map { playlistStore.configuration(for: $0) }
        guard !pendingLoginPlaylists.isEmpty ||
                configurations.contains(where: { PlaylistSettingsBridge.shouldSchedule(configuration: $0) }) else { return }
        let seconds = configurations.filter { $0.enabled && $0.mode == .timer }
            .map { $0.delayMinutes * 60 }.min() ?? 1
        // F840: .common 모드 — scheduledTimer 는 .default 에만 등록돼 메뉴 트래킹·라이브 리사이즈
        // 동안 멈춘다(트레이 메뉴를 열어 둔 채로 자동 전환 시각이 지나가면 그 회차가 통째로 밀렸다).
        // 아래 scheduleOcclusionTimer 가 같은 이유로 이미 .common 을 쓴다 — 규약을 맞춘다.
        // Timer 블록은 @Sendable 이지만 바로 아래에서 RunLoop.main 에만 등록되므로 실행은 메인이다.
        let timer = Timer(timeInterval: max(0.1, min(1, seconds)), repeats: true) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated { self.tickPlaylist() }   // RunLoop.main 등록 — 실행은 메인
        }
        RunLoop.main.add(timer, forMode: .common)
        playlistTimer = timer
        DispatchQueue.main.async { [weak self, weak timer] in
            guard let self, let timer, self.playlistTimer === timer else { return }
            self.tickPlaylist()
        }
    }

    /// 재생목록이 굴리는 화면 키. 첫 원소가 **주 화면**이고 그 화면만 전역 선택
    /// (`store.selectedId`)을 옮긴다 — 라이브러리 강조·하단 바 "현재:"·최근 목록·스틸 동기화가
    /// 전부 그 값을 본다. 나머지 화면은 `playlistScreenOverrides` 로 각자 돈다.
    ///
    /// 사용자가 `monitors.json` 으로 못박은 화면은 제외한다. 그 화면은 사용자가 배경을 고정한
    /// 것이고, 재생목록이 덮으면 그 설정이 무의미해진다.
    ///
    /// 수동 전진도 동일하다. 고정만 남으면 적용할 화면이 없으므로 명령을 비활성화한다.
    private func playlistScreenKeys() -> [String] {
        let keys = screenViews.map { $0.screenKey }
        if GlobalPlaybackSettings.monitorLayout != .perMonitor { return Array(keys.prefix(1)) }
        return keys.filter { monitorStore.assignment(for: $0) == nil }
    }

    /// 스토어·화면 목록을 드라이버에 다시 먹인다. 싸고 멱등이라 매 틱 부른다.
    private func syncPlaylistDriver(screenKeys: [String]) {
        let configurations = Dictionary(screenKeys.map { ($0, playlistStore.configuration(for: $0)) },
                                        uniquingKeysWith: { _, later in later })
        // A terminal decoder failure is no longer "now playing", but still marks the
        // predecessor when a video-sequence playlist skips to its next candidate.
        let selected = Dictionary(rendererProjects.map { ($0.screenKey, $0.project.id) },
                                  uniquingKeysWith: { first, _ in first })
        playlistDriver.sync(settingsByScreen: configurations.mapValues { PlaylistSettingsBridge.settings(configuration: $0) },
            itemsByScreen: configurations.mapValues { PlaylistSettingsBridge.items(configuration: $0) },
            screenKeys: screenKeys, currentEntryIds: selected,
            configurationIds: configurations.mapValues(\.id))
    }

    private func playlistCandidate(entryId: String, screenKey: String) -> LibraryEntry? {
        guard let entry = store.entries.first(where: { $0.id == entryId }) else { return nil }
        let configuration = playlistStore.configuration(for: screenKey)
        if let source = configuration.presetIDs.first(where: { $0.value == entryId })?.key,
           !libraryVM.validatesPlaylistPreset(entry, for: source) { return nil }
        return entry
    }

    private func requestPrimaryPlaylistCandidate(
        entryId: String,
        screenKey: String,
        completion: @escaping (WallpaperApplyResolution) -> Void
    ) -> WallpaperApplyDisposition {
        guard let entry = playlistCandidate(entryId: entryId, screenKey: screenKey) else { return .failed }
        let previousTarget = playlistApplyTargetScreenKey
        playlistApplyTargetScreenKey = screenKey
        defer { playlistApplyTargetScreenKey = previousTarget }
        stagedPlaylistScreenOverrides[screenKey] = entryId
        let outcome = libraryVM.apply(entry) { [weak self] resolution in
            self?.finishStagedPlaylistOverride(entryId: entryId, screenKey: screenKey,
                                               resolution: resolution, primary: true)
            completion(resolution)
        }
        if outcome == .applied || outcome == .failed {
            finishStagedPlaylistOverride(entryId: entryId, screenKey: screenKey,
                                         resolution: outcome == .applied ? .applied : .failed, primary: true)
        }
        return outcome
    }

    private func requestSecondaryPlaylistCandidate(
        entryId: String,
        screenKey: String,
        completion: @escaping (WallpaperApplyResolution) -> Void
    ) -> WallpaperApplyDisposition {
        guard let entry = playlistCandidate(entryId: entryId, screenKey: screenKey),
              store.resolveFolderURL(for: entry) != nil else { return .failed }

        // committed override는 그대로 두고 해석 경로에만 후보를 보인다. applyResolved가
        // screenProjects를 만들 때 이 staging 값을 읽고, 실제 swap 성공 뒤에만 승격한다.
        stagedPlaylistScreenOverrides[screenKey] = entryId
        let outcome = requestStagedSecondarySelection(screenKey: screenKey, entryId: entryId) { [weak self] resolution in
            guard let self else { completion(.cancelled); return }
            self.finishStagedPlaylistOverride(entryId: entryId, screenKey: screenKey,
                                              resolution: resolution)
            completion(resolution)
        }
        switch outcome {
        case .applied:
            finishStagedPlaylistOverride(entryId: entryId, screenKey: screenKey,
                                         resolution: .applied)
        case .failed:
            finishStagedPlaylistOverride(entryId: entryId, screenKey: screenKey,
                                         resolution: .failed)
        case .pending:
            break
        }
        return outcome
    }

    /// secondary 후보 전용 단일 apply. `applyCurrentSelection`은 스테일한 **전역** 선택 실패에서
    /// 화면별 할당 폴백을 한 번 더 여는 복구 경로인데, staging 후보 실패에 그 폴백을 통째로 쓰면
    /// `effectiveAssignment`가 같은 staging 값을 다시 읽어 동일 ffmpeg 변환을 2회 시도한다.
    /// 여기서는 RendererSwap 자체가 기존 렌더러를 보존하므로 후보를 정확히 한 번만 시도한다.
    ///
    /// **[r2-H3] 전역 선택이 스테일해도 후보는 마운트돼야 한다.** 종전에는 전역 preflight
    /// (`projectForMount` + `RendererFactory.makeRenderer`)가 실패하면 곧장 `.failed` 를 반환했다.
    /// 그 판정은 **후보 entryId 와 무관**해서, 전역 경로가 한 번 썩으면(폴더 외부
    /// 삭제/이동) 부 화면의 모든 후보가 똑같이 실패했다. `PlaylistDriver.continueAdvance` 는
    /// 동기 `.failed` 를 받으면 즉시 다음 후보로 재귀하므로 **한 틱에 셔플백 전체가 타 버리고**,
    /// 커밋이 없어 다음 초에 같은 일이 반복된다(실패 경로에 통지가 없어 사용자에게는 조용하다).
    ///
    /// F482 가 `applyCurrentSelection` 에 넣어 둔 `global: nil` 폴백을 여기서도 되살린다 —
    /// 전역만 떨어뜨리고 화면별 할당(= staging 후보 포함)으로 한 번 연다. 대상 후보는
    /// 전역 폴백 없이 반드시 해석되어야 한다.
    private func requestStagedSecondarySelection(
        screenKey: String, entryId: String,
        completion: @escaping (WallpaperApplyResolution) -> Void
    ) -> WallpaperApplyDisposition {
        // 전역 preflight. 실패하면 **전역만 떨어뜨린다** — 후보는 자기 폴더로 계속 마운트된다.
        let selection = currentSelection()
        let global: WallpaperProject? = selection.flatMap {
            guard let resolved = projectForMount(entry: $0.entry, folderURL: $0.folder),
                  RendererFactory.makeRenderer(for: resolved) != nil else { return nil }
            return resolved
        }
        return applyResolved(global: global, folderURL: global == nil ? nil : selection?.folder,
                             playlistScreenKey: screenKey, requiredPlaylistEntryId: entryId, completion: completion)
    }

    private func finishStagedPlaylistOverride(entryId: String, screenKey: String,
                                              resolution: WallpaperApplyResolution, primary: Bool = false) {
        guard stagedPlaylistScreenOverrides[screenKey] == entryId else { return }
        stagedPlaylistScreenOverrides.removeValue(forKey: screenKey)
        if resolution == .applied {
            if primary { playlistScreenOverrides.removeValue(forKey: screenKey) }
            else { playlistScreenOverrides[screenKey] = entryId }
            var current = playlistStore.currentByScreen
            current[screenKey] = entryId
            playlistStore.currentByScreen = current
        }
    }

    /// 1초 틱. 판정은 드라이버가 하고 여기서는 **마운트만** 한다.
    private func tickPlaylist() {
        // Establish the initial selection only after asynchronous startup restoration finishes.
        guard !rendererProjects.isEmpty || pendingRendererApplyCompletion == nil else { return }
        let keys = playlistScreenKeys()
        syncPlaylistDriver(screenKeys: keys)
        guard let primary = keys.first else { return }
        let now = Date()
        let wants = playlistDriver.tick(now: now, isPaused: { key in
            self.pauseGate.isPaused || self.policyPausedScreenKeys.contains(key)
        }, isVideo: { key in self.playableProjects.contains { $0.screenKey == key && $0.project.type == .video } })
        .filter { key in
            let configuration = self.playlistStore.configuration(for: key)
            return configuration.ids.count > 1 || configuration.mode == .daytime || configuration.mode == .dayOfWeek
        }
        let beginnings = Set(keys.filter { playlistDriver.needsBeginning(screenKey: $0) })
        let login = Set(pendingLoginPlaylists.keys.filter { key in
            pendingLoginPlaylists[key]?.updateOnPause == true || (!pauseGate.isPaused && !policyPausedScreenKeys.contains(key))
        })
        defer {
            if pendingLoginPlaylists.isEmpty && !keys.contains(where: {
                PlaylistSettingsBridge.shouldSchedule(configuration: playlistStore.configuration(for: $0))
            }) {
                playlistTimer?.invalidate()
                playlistTimer = nil
            }
        }
        // RendererSwap은 화면 세트 전체의 전역 트랜잭션이다. 한 번에 한 화면의 advance만 열고,
        // 나머지 due 화면은 다음 1초 틱에서 처리한다. pending 동안 새 후보를 시작하면 새 세대가
        // 앞 세대를 취소해 두 화면 모두 확정되지 않는 교차 취소가 된다.
        guard pendingRendererApplyCompletion == nil, !playlistDriver.hasPendingAdvance,
              let target = playlistDriver.nextScheduledScreen(due: login.isEmpty ? beginnings.union(wants) : login, now: now) else { return }
        pendingLoginPlaylists.removeValue(forKey: target)
        let apply: PlaylistDriver.CandidateApply = { [weak self] id, finish in
            guard let self else { return .failed }
            if target == primary {
                return self.requestPrimaryPlaylistCandidate(entryId: id, screenKey: target, completion: finish)
            }
            return self.requestSecondaryPlaylistCandidate(entryId: id, screenKey: target, completion: finish)
        }
        if beginnings.contains(target) {
            _ = playlistDriver.requestBeginning(screenKey: target, now: now, apply: apply)
        } else {
            _ = playlistDriver.requestAdvance(screenKey: target, now: now, apply: apply)
        }
    }

    private func playlistVideoEnded(rendererIdentity: ObjectIdentifier, projectId: String) {
        guard let index = renderers.firstIndex(where: { ObjectIdentifier($0 as AnyObject) == rendererIdentity }),
              rendererProjects.indices.contains(index),
              projectId == rendererProjects[index].project.id else { return }
        let key = rendererProjects[index].screenKey
        let keys = playlistScreenKeys()
        guard keys.contains(key), pendingRendererApplyCompletion == nil, !playlistDriver.hasPendingAdvance,
              !pauseGate.isPaused, !policyPausedScreenKeys.contains(key) else { return }
        let failed = renderers[index] as? PolicyStoppedRenderer
        failed?.pendingVideoEnd = false
        syncPlaylistDriver(screenKeys: keys)
        guard playlistDriver.shouldAdvanceOnVideoEnd(screenKey: key) else { return }
        _ = playlistDriver.requestAdvance(screenKey: key, now: Date()) { [weak self] id, finish in
            guard let self, failed == nil || id != projectId else { return .failed }
            if key == keys.first {
                return self.requestPrimaryPlaylistCandidate(entryId: id, screenKey: key, completion: finish)
            }
            return self.requestSecondaryPlaylistCandidate(entryId: id, screenKey: key, completion: finish)
        }
    }

    /// 수동 "다음 배경"(하단 바 forward · 트레이). 자동 틱과 **같은 셔플백/커서**를 쓴다 —
    /// 안 그러면 손으로 넘긴 것과 저절로 넘어간 것이 서로 다른 순서를 걷는다.
    /// 후보가 마운트에 실패하면 다음 후보로 넘어간다(한 바퀴 한도) — 삭제된 엔트리 하나가
    /// 재생목록을 영구 정지시키던 결함의 방어이고, 그 루프는 드라이버 안에 있다.
    private func advancePlaylist() {
        let keys = playlistScreenKeys()
        guard canAdvancePlaylist else { return }
        syncPlaylistDriver(screenKeys: keys)
        guard let primary = keys.first else { return }
        _ = playlistDriver.requestAdvance(screenKey: primary, now: Date()) { [weak self] id, finish in
            guard let self else { return .failed }
            return self.requestPrimaryPlaylistCandidate(entryId: id, screenKey: primary, completion: finish)
        }
    }

    var canAdvancePlaylist: Bool {
        guard let primary = playlistScreenKeys().first else { return false }
        return PlaylistScheduling.canAdvance(count: playlistStore.configuration(for: primary).ids.count)
    }

    // MARK: - 데스크탑 가림 자동 일시정지 (작업 2)

    /// 가림 정지 설정(설정 창 경유). raw: -1=끔, 0=즉시, 0.3/0.5/0.8=커버 비율.
    func setOcclusionMode(raw: Double) {
        let (enabled, threshold) = OcclusionMode.decode(raw)
        pauseWhenOccluded = enabled
        occlusionCoverageThreshold = threshold
        scheduleOcclusionTimer()
    }

    /// 트레이 일시정지 항목 — 하단 바와 같은 toggleGlobalPause 를 태우고, 하단 바 미러(isPaused)도 동기화
    /// (안 하면 트레이로 토글한 상태가 하단 바 라벨/프리뷰 애니에 반영되지 않는다).
    @objc private func togglePauseFromMenu() {
        libraryVM.isPaused = toggleGlobalPause()
    }

    /// 트레이 "다음 배경"(w5d-tray) — 하단 바 forward 버튼과 동일하게 기존 advancePlaylist() 재사용.
    @objc private func advanceFromMenu() {
        advancePlaylist()
    }

    /// 폴링 타이머 재구성. 켜짐 → 1초 폴링(.common 모드). 꺼짐 → 정지하고, 가림 정지 중이었으면 해제.
    private func scheduleOcclusionTimer() {
        occlusionTimer?.invalidate()
        occlusionTimer = nil
        guard pauseWhenOccluded else {
            applyPause(pauseGate.set(.occlusion, active: false))  // 끄면 가림 사유 해제(다른 사유 없으면 재개)
            return
        }
        // .common 모드 — 메뉴 트래킹 중에도 폴링(scheduledTimer 는 .default 만 등록).
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated { self.checkOcclusion() }   // RunLoop.main 등록 — 실행은 메인
        }
        RunLoop.main.add(timer, forMode: .common)
        occlusionTimer = timer
    }

    private func checkOcclusion() {
        let occluded = !visibilityMonitor.isDesktopVisible(threshold: occlusionCoverageThreshold)
        applyPause(pauseGate.set(.occlusion, active: occluded))
    }

    // MARK: - WE 재생정책 적용 (stage 2c)
    //
    // 판정은 전부 순수층이 한다(`PlaybackConditionsBuilder` → `PlaybackPolicyResolver` →
    // `RenderPauseComposition`). 여기 있는 것은 **관측 I/O 와 렌더러 호출**뿐이다.
    //
    // 가림 타이머와 따로 도는 이유: 가림은 `pauseWhenOccluded` 가 꺼지면 아예 멈추는데
    // 재생정책은 그 설정과 무관하게 살아야 한다. 대가는 `CGWindowListCopyWindowInfo` 를
    // 초당 두 번 부르는 것이고(둘 다 1초 주기), 합칠 가치가 생기면 스냅샷 한 벌을 두
    // 소비자에게 나눠 주는 쪽으로 묶어라 — 지금 묶지 않은 것은 가림 타이머의 수명 규칙을
    // 건드리지 않기 위해서다.

    private func schedulePlaybackPolicyTimer() {
        playbackPolicyTimer?.invalidate()
        // .common — 메뉴 트래킹 중에도 돈다(가림 타이머와 같은 이유).
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated { self.applyPlaybackPolicy() }
        }
        RunLoop.main.add(timer, forMode: .common)
        playbackPolicyTimer = timer
    }

    /// 조건을 긁어 판정하고, **바뀐 렌더러만** pause/resume 한다.
    private func applyPlaybackPolicy() {
        if !GlobalPlaybackSettings.allowsPlaybackRequests { playbackRequests.removeAll() }
        _ = pendingStage?.suspendIfRequired?()
        defer { resumeDeferredRendererApply?() }
        // 렌더러가 없거나 프로젝트 배열과 어긋나면 아무것도 하지 않는다. 어긋난 상태에서
        // 인덱스로 짝지으면 엉뚱한 화면에 남의 정책이 간다 — 그럴 바엔 무동작이 옳다.
        guard !renderers.isEmpty, renderers.count == rendererProjects.count else {
            policyPauseState.reset()
            policyMuteState.reset()
            policyPausedScreenKeys.removeAll()
            return
        }
        let decisions = playbackDecisions(for: rendererProjects)
        let mute = RenderPauseComposition.wantsGlobalMute(decisions)
        var resourcesChanged = false
        for index in renderers.indices {
            let slot = rendererProjects[index]
            if (renderers[index] as? PolicyStoppedRenderer)?.failedMedia == true { continue }
            let loaded = !(renderers[index] is PolicyStoppedRenderer)
            guard decisions[index].policyWantsStop || loaded
                    || Date() >= (policyRestoreAfter[slot.screenKey] ?? .distantPast) else { continue }
            do {
                let changed = try RenderPauseComposition.reconcileResources(
                    wantsStop: decisions[index].policyWantsStop, isLoaded: loaded,
                    release: {
                        self.transitionOverlays.removeValue(forKey: slot.screenKey)?.cancel()
                        self.retire(self.renderers[index], key: slot.screenKey)
                        self.renderers[index] = PolicyStoppedRenderer()
                        self.policyRestoreAfter.removeValue(forKey: slot.screenKey)
                    }, restore: {
                        guard let view = self.rendererViews[slot.screenKey],
                              let project = self.projectForEntry(slot.project.id),
                              project.userStateID == slot.project.userStateID else { throw RendererError.assetMissing }
                        let prepared = self.videoSourceURL(for: project).flatMap { self.mountedPreparedVideoURLs[$0] }
                        guard let renderer = self.services.makeRenderer(project, prepared)
                        else { throw RendererError.unsupportedType }
                        self.configureUserShortcuts(renderer: renderer, project: project, screenKey: slot.screenKey)
                        (renderer as? DesktopAudioOutput)?.setAudioOutputEnabled(false)
                        (renderer as? MediaPreparationReporting)?.onPreparationEvent = { [weak self, weak renderer] event in
                            // Events can arrive inline during the mount. Resolve the committed
                            // slot after installation, and ignore any already retired instance.
                            DispatchQueue.main.async { [weak self, weak renderer] in
                                guard let self, let renderer,
                                      let current = self.renderers.firstIndex(where: { $0 === renderer }) else { return }
                                switch event {
                                case .failed(let error): self.mediaPlaybackFailed(renderer, error: error)
                                case .ready:
                                    if self.rememberDecodedMovie(renderer, for: self.rendererProjects[current].project) {
                                        self.syncScreenSaver()
                                    }
                                }
                            }
                        }
                        do {
                            try RenderPauseComposition.mount(muted: mute, paused: decisions[index].paused,
                                setMuted: { renderer.setPolicyMuted($0) },
                                mount: { try renderer.mount(in: view, project: project) },
                                pause: { renderer.pause() })
                        } catch { renderer.teardown(); throw error }
                        self.renderers[index] = renderer
                        self.rendererProjects[index].project = project
                        self.policyRestoreAfter.removeValue(forKey: slot.screenKey)
                    })
                resourcesChanged = resourcesChanged || changed
            } catch {
                policyRestoreAfter[slot.screenKey] = Date().addingTimeInterval(10)
                notify(String(format: NSLocalizedString("배경 복구 실패: %@", comment: "정책 중지 후 복구 실패"),
                              error.localizedDescription))
            }
        }
        if resourcesChanged {
            policyPauseState.reset()
            policyMuteState.reset()
            activeVideoProjectIds = playableProjects.filter { $0.project.type == .video }.map { $0.project.id }
        }
        policyPausedScreenKeys = Set(zip(rendererProjects, decisions).compactMap {
            $0.1.paused ? $0.0.screenKey : nil
        })
        for (renderer, slot) in zip(renderers, rendererProjects)
            where (renderer as? PolicyStoppedRenderer)?.failedMedia == false {
            policyPausedScreenKeys.insert(slot.screenKey)
        }

        refreshMediaOutputs()
        for (index, paused) in policyPauseState.changes(decisions.map(\.paused)) {
            guard index < renderers.count else { continue }
            if paused { renderers[index].pause() } else { renderers[index].resume() }
        }

        // [2026-08-27 stage 3①] 음소거는 **전 렌더러에 같은 값**이다 — WE 에서 모니터별이
        // 아니라 전역이기 때문이고(`PlaybackVerdict.muted` 주석), 화면마다 갈린 판정을 하나로
        // 접는 규칙은 순수층(`wantsGlobalMute`)에 있다. 여기는 적용만 한다.
        if let mute = policyMuteState.change(to: RenderPauseComposition.wantsGlobalMute(decisions)) {
            renderers.forEach { $0.setPolicyMuted(mute) }
        }
        synchronizeClones()
        // A failure can arrive during manual pause, display sleep or a different pending
        // request. Drain one eligible event only after the policy and the clock have resumed.
        for (renderer, slot) in zip(renderers, rendererProjects) {
            guard (renderer as? PolicyStoppedRenderer)?.pendingVideoEnd == true,
                  !policyPausedScreenKeys.contains(slot.screenKey),
                  playlistScreenKeys().contains(slot.screenKey) else { continue }
            playlistVideoEnded(rendererIdentity: ObjectIdentifier(renderer), projectId: slot.project.id)
            break
        }
    }

    private func synchronizeClones() {
        guard GlobalPlaybackSettings.monitorLayout == .clone else { return }
        var leaders: [String: WallpaperRenderer] = [:]
        for (renderer, slot) in zip(renderers, rendererProjects) {
            guard !policyPausedScreenKeys.contains(slot.screenKey),
                  slot.project.type == .scene || slot.project.type == .video,
                  let follower = renderer as? ClonePlaybackSynchronizing else { continue }
            let id = slot.project.userStateID
            if let leader = leaders[id] {
                if type(of: leader) == type(of: renderer) { follower.synchronizePlayback(with: leader) }
            } else {
                leaders[id] = renderer
            }
        }
    }

    private func playbackDecisions(for projects: [(screenKey: String, project: WallpaperProject)])
        -> [RenderPauseComposition.Decision] {
        let screens = NSScreen.screens
        // **마스크와 판정이 같은 인덱스 기준을 쓰게 한다.** 아래 `screenFrames:`/`visibleFrames:`
        // 가 `pauseMask` 의 비트 자리를 이 `screens` 배열 위치로 정하므로, 판정에 넘기는
        // `monitorIndex` 도 **같은 배열에서** 나와야 한다. `renderers` 배열 위치는 그 기준이
        // 아니다 — `applyResolved` 의 `compactMap` 이 빈 슬롯을 떨어뜨려 재인덱싱한 값이다
        // (`rendererProjects` 선언부의 [2026-08-30]). 그래서 안정 키로 되찾는다.
        let indexedScreens = services.screenViews?().enumerated().map { ($1.screenKey, $0) }
            ?? screens.enumerated().map { (DesktopWindow.screenKey(for: $1), $0) }
        let monitorIndexByKey = Dictionary(indexedScreens, uniquingKeysWith: { first, _ in first })
        var conditions = services.conditions?() ?? PlaybackConditionsBuilder.make(
            windows: visibilityMonitor.currentSnapshots(),
            // `Int(clamping:)` — pid_t(Int32) → Int 는 64비트에서 **확대**라 트랩이 불가능하다.
            // 라벨을 다는 것은 `check_int_narrowing.py` 의 관례다(그 파일 머리말의 `Int(UInt8)` 처리와 같다).
            frontmostProcessId: NSWorkspace.shared.frontmostApplication.map { Int(clamping: $0.processIdentifier) },
            currentProcessId: Int(clamping: ProcessInfo.processInfo.processIdentifier),
            screenFrames: screens.map(\.frame),
            visibleFrames: screens.map(\.visibleFrame),
            // 디스플레이 슬립은 사용자 정책을 따르는 별도 관측값이다.
            displayAsleep: displayAsleep,
            onBattery: PowerSourceObserver.isOnBattery(),
            // [2026-08-27 stage 3③] **오디오 축을 배선했다.** stage 2 는 여기를 `false` 로 두었다 —
            // `kAudioDevicePropertyDeviceIsRunningSomewhere` 가 우리 소리도 1 로 치는데
            // "우리가 재생 중인가" 를 알 표면이 없어서, 빼지 못한 채 켜면 오디오 반응 벽지가
            // 스스로를 멈추는 되먹임이 됐다. stage 3① 이 만든 `isPlayingAudio` 가 그 뺄셈의
            // 두 번째 인자를 채운다.
            //
            // **뺄셈이 WE 보다 거칠다.** WE 는 WASAPI 세션을 열거해 자기 세션만 빼므로 우리가
            // 소리를 내는 동안에도 다른 앱을 볼 수 있다. CoreAudio 의 이 속성에는 그런 분해가
            // 없어서, 우리가 소리를 내면 그 틱은 **다른 앱을 못 본다**(축이 안 켜진다).
            // 틀리는 방향은 안전한 쪽이다 — 되먹임(스스로 멈춤)이 아니라 무동작이다.
            audioPlaying: SystemAudioObserver.isOtherAppPlaying(
                deviceRunningSomewhere: SystemAudioObserver.defaultOutputDeviceIsRunning(),
                weArePlayingAudio: renderers.contains { $0.isPlayingAudio },
                otherProcessOutput: {
                    SystemAudioObserver.otherProcessOutput(
                        hasLocalWebAudio: renderers.contains { $0 is WebRenderer && $0.isPlayingAudio })
                }),
            resourcePressure: GlobalPlaybackSettings.current.pauseVRAM && resourcePressureObserver.isPressured,
            layout: GlobalPlaybackSettings.monitorLayout)
        conditions.displayAsleep = conditions.displayAsleep || displayAsleep
        conditions.externalPauseRequest = conditions.externalPauseRequest || playbackRequests.contains(.pause)
            || (GlobalPlaybackSettings.pauseWhenLocked && (lockedSession || inactiveSession))
        conditions.externalMuteRequest = conditions.externalMuteRequest || playbackRequests.contains(.mute)
        conditions.externalStopRequest = conditions.externalStopRequest || playbackRequests.contains(.stop)

        // 키를 못 찾으면(마운트 뒤 그 화면이 빠졌고 재구성 전인 틱) 음수를 넘긴다 —
        // `PlaybackVerdict.isPaused` 가 음수를 거짓으로 떨어뜨리므로 "정책이 이 화면을 멈추라고
        // 하지 않았다" 가 된다. 사라진 화면에 남의 결정을 먹이는 것보다 무동작이 옳다
        // (`performScreensChanged` 의 F036/F035 롤백 보존 가드와
        // 같은 판단이고, 화면 변경은 `performScreensChanged` 가 0.5초 뒤 전체 재적용으로 정리한다).
        return RenderPauseComposition.decideAll(
            globallyPaused: pauseGate.isPaused,
            projects: projects.map {
                (monitorIndex: monitorIndexByKey[$0.screenKey] ?? -1, project: $0.project)
            },
            conditions: conditions,
            global: GlobalPlaybackSettings.current)

    }

    // MARK: - 전역 일시정지 (메인창 하단 바)

    /// 하단 바 일시정지 토글 — 새 상태 반환. 가림·슬립 정지와 독립(하나라도 있으면 정지 유지).
    /// 반환값은 수동 사유 하나만이 아니라 실제 정지 여부(pauseGate.isPaused, F040) — 예: 가림으로
    /// 이미 정지 중일 때 수동을 껐다 해도 여전히 정지 중이면 true 를 반환해야 UI 가 거짓 재생을 안 보인다.
    func toggleGlobalPause() -> Bool {
        let (_, action) = pauseGate.toggle(.manual)
        applyPause(action)
        return pauseGate.isPaused
    }

    /// PauseGate 결정을 실제 렌더러에 적용(사유 합성은 gate 가, 실제 pause/resume I/O 는 여기서).
    /// F040: 가림·슬립처럼 토글 메뉴를 거치지 않는 사유도 하단 바/트레이 미러(libraryVM.isPaused)를
    /// 여기서 함께 갱신한다 — 경계를 안 넘는 .none 은 상태 변화가 없으므로 미러도 스킵(가림 폴링이
    /// 매초 재호출해도 불필요한 SwiftUI 재발행을 만들지 않는다).
    private func applyPause(_ action: PauseGate.Action) {
        guard action != .none else { return }
        libraryVM.isPaused = pauseGate.isPaused
        refreshStatusIcon()
        // Apply the composed decision once. A blind resume would briefly play a policy-paused screen.
        applyPlaybackPolicy()
    }

    // MARK: - 상태바 아이콘 글리프·툴팁 (w5d-tray)

    /// apply 성공/실패 초크포인트 — requestApply 의 조기 실패 2곳과 applyResolved 의 성공/실패
    /// 분기가 전부 여기를 거친다. 오류 플래그는 다음 적용 성공까지 지속(무음 실패를 능동적으로 드러냄).
    private func markApplyResult(success: Bool) {
        lastApplyFailed = !success
        refreshStatusIcon()
        if settingsWindow != nil { settingsVM.refreshWallpaperPolicy() }
    }

    /// 글리프(재생/정지/오류) + 툴팁(적용된 배경 제목 + 상태) 갱신 — 결정은 StatusIconState(순수).
    private func refreshStatusIcon() {
        guard let statusItem else { return }
        let symbolName = StatusIconState.symbolName(isPaused: pauseGate.isPaused, hasError: lastApplyFailed)
        if let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Waple") {
            symbol.isTemplate = true
            statusItem.button?.image = symbol
            statusItem.button?.title = ""
        } else {
            statusItem.button?.image = nil
            statusItem.button?.title = "🖼"   // 심볼 부재 시 이모지 폴백(기존 동작 유지)
        }
        var tooltip = StatusIconState.tooltip(
            appliedTitle: libraryVM.appliedTitle, isPaused: pauseGate.isPaused, hasError: lastApplyFailed)
        // F840: 창이 닫힌 동안 도착한 마지막 알림을 툴팁에 덧붙인다(호버만으로 확인 가능).
        if let notice = pendingNotice { tooltip += "\n" + notice }
        statusItem.button?.toolTip = tooltip
    }

    // MARK: - 시스템/디스플레이 슬립 자동 정지 (앱셸 스코프 A)

    /// 시스템 슬립 진입(willSleep) — 시스템 슬립 사유만 켠다.
    @objc func systemSleepBegan() { applyPause(pauseGate.set(.sleep, active: true)) }

    @objc func systemSleepEnded() { applyPause(pauseGate.set(.sleep, active: false)) }

    @objc func displaySleepBegan() {
        displayAsleep = true
        applyPlaybackPolicy()
    }

    @objc func displaySleepEnded() {
        displayAsleep = false
        applyPlaybackPolicy()
    }

    // MARK: - 정지 배경으로 설정 (작업 3)

    /// 현재 배경에서 화면별 정지 이미지를 만들어 데스크탑 배경으로 지정(수동 1회, F046: 모니터별 할당
    /// 인지 — 화면마다 실제로 표시 중인 프로젝트에서 스틸을 뽑아 그 화면에만 적용한다).
    /// 배경 창은 아이콘 레벨 아래라, 라이브 창이 떠 있는 동안 정지 배경은 그 뒤의 폴백 레이어다.
    /// 원본 백업은 F042 부터 수동 경로도 남기지만(이후 동기화가 켜질 때의 자기오염 방지용), 동기화
    /// OFF 상태에서는 종료 시 복원하지 않는다(F481) — 수동 설정은 사용자의 명시적 1회 액션이라 유지.
    @objc func setStillWallpaper() {
        // F043: 전역 선택만 보면 화면별 할당-전용 모드(전역 nil)에서 배경이 실제로
        // 표시 중인데도 "없음" 오탐이 난다 — 실제 마운트된 렌더러 존재 여부로 판정.
        guard !renderers.isEmpty else {
            notify(NSLocalizedString("적용된 배경이 없습니다", comment: "정지 배경 — 대상 없음"))
            return
        }
        // F047: Resolve mounted installations on the main actor before starting capture.
        invalidateStillCapture()
        let inputs = stillCaptureInputs()
        guard let directory = try? StillCaptureWorkspace.create(in: stillDirectory()) else {
            finishSetStillWallpaper(images: [:])
            return
        }
        let generation = stillCaptureGeneration.advance()
        captureMountedFramesThenGenerate(inputs: inputs, directory: directory, generation: generation, automatic: false)
    }

    /// setStillWallpaper 의 메인 스레드 마무리 — 실제 OS 호출 결과에 따라 통지 문구를 정확히 고른다.
    private func finishSetStillWallpaper(images: [String: URL]) {
        guard !images.isEmpty else {
            notify(NSLocalizedString("정지 배경을 만들 수 없습니다", comment: "정지 배경 — 생성 실패"))
            return
        }
        let screens = services.desktopPictures()
        let successCount = applyDesktopStills(images, screens: screens).count
        notify(StillWallpaperNotice.message(successCount: successCount, totalScreens: screens.count))
    }

    /// still 산출 디렉터리(라이브러리 베이스/still). `nonisolated` — 순수 경로 조립이고
    /// `generateStillImages`(백그라운드)가 부른다.
    nonisolated private func stillDirectory() -> URL {
        stillRoot
    }

    /// 백그라운드 스틸 캡처의 입력 — **메인에서 준비해 큐로 한 번만 건넨다.**
    ///
    /// `@unchecked Sendable` 근거: 전부 값 타입의 복사본이고, 만들어진 뒤에는 메인도 백그라운드도
    /// 변형하지 않는다(단방향 인계, 읽기 전용). `WallpaperProject` 는 project.json 파스 결과라
    /// 실제로 불변이지만 WapleCore 가 아직 `Sendable` 을 선언하지 않아 컴파일러가 그걸 볼 수 없다.
    /// 이 상자가 곧 F047/F485/F486 이 말로 지키던 규율("메인 전용 값은 큐에 들어가기 전에
    /// 스냅샷한다")을 타입으로 굳힌 것이다.
    private struct StillCaptureInputs: @unchecked Sendable {
        let displays: [StillWallpaper.Display]
        let spanning: Bool
        let fit: FitMode
        let slots: [(key: String, project: WallpaperProject, playbackURL: URL?)]
    }

    private func stillCaptureInputs() -> StillCaptureInputs {
        let displays = services.stillDisplays?() ?? NSScreen.screens.map {
            StillWallpaper.Display(key: DesktopWindow.screenKey(for: $0), frame: $0.frame, scale: $0.backingScaleFactor)
        }
        // Use only committed slots. A staged assignment, replacement file or later selection must
        // not change what a pending capture publishes.
        let slots = zip(renderers, rendererProjects)
            .filter { ($0.0 as? PolicyStoppedRenderer)?.failedMedia != true }
            .map { renderer, slot in
                let converted = videoSourceURL(for: slot.project).flatMap { mountedPreparedVideoURLs[$0] }
                return (key: slot.screenKey, project: slot.project, playbackURL: (renderer as? VideoRenderer)?.playbackURL ?? converted)
            }
        return StillCaptureInputs(displays: displays, spanning: GlobalPlaybackSettings.monitorLayout == .stretch,
                                  fit: SceneRenderSettings.fitMode, slots: slots)
    }

    nonisolated private func generateStillImages(_ inputs: StillCaptureInputs, in stillDir: URL,
                                                mountedFrames: [String: CGImage], progress: Progress) -> [String: URL] {
        var result: [String: URL] = [:]
        var cached: [String: URL] = [:]
        for slot in inputs.slots {
            guard !progress.isCancelled else { break }
            guard let surface = StillWallpaper.Surface(key: slot.key, displays: inputs.displays, spanning: inputs.spanning)
            else { continue }
            let project = slot.project
            let cacheKey = StillWallpaper.cacheKey(projectId: project.id, size: surface.drawableSize, sizeDependent: true)
            let share = !inputs.spanning && project.type != .web && mountedFrames[slot.key] == nil
            if share, let previous = cached[cacheKey] {
                result[slot.key] = previous
                continue
            }
            autoreleasepool {
                let image: CGImage
                let fit: FitMode
                if let captured = mountedFrames[slot.key] {
                    // WebKit already applied object-fit. StillImageRenderer retains the unfitted source.
                    image = captured
                    fit = project.type.isImage ? inputs.fit : .stretch
                } else {
                    guard let source = StillWallpaper.source(for: project, playbackURL: slot.playbackURL),
                          let decoded = stillImage(for: project, source: source, size: surface.drawableSize, in: stillDir)
                    else { return }
                    image = decoded
                    fit = StillWallpaper.isSizeDependent(source) ? .stretch : inputs.fit
                }
                let destination = surface.destination(imageSize: CGSize(width: image.width, height: image.height), fit: fit)
                for display in surface.displays {
                    guard !progress.isCancelled else { return }
                    let output = StillWallpaper.outputURL(projectId: project.id, size: display.pixelSize,
                                                          screenKey: display.key, stillDir: stillDir)
                    if writeStill(image, destination: destination, on: display, to: output) {
                        result[display.key] = output
                        if share { cached[cacheKey] = output }
                    }
                }
            }
        }
        return result
    }

    /// Draw the shared canvas into the physical display's own pixel grid. Keeping the crop in point
    /// space avoids off-by-one seams when neighboring screens have different backing scales.
    nonisolated private func writeStill(_ image: CGImage, destination: CGRect, on display: StillWallpaper.Display,
                                        to output: URL) -> Bool {
        let size = display.pixelSize
        guard let pixels = StillWallpaper.dimensions(size),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: pixels.width, height: pixels.height,
                bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return false }
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(origin: .zero, size: size))
        context.scaleBy(x: size.width / display.frame.width, y: size.height / display.frame.height)
        context.translateBy(x: -display.frame.minX, y: -display.frame.minY)
        context.interpolationQuality = .high
        context.draw(image, in: destination)
        guard let tile = context.makeImage(),
              let writer = CGImageDestinationCreateWithURL(output as CFURL, "public.png" as CFString, 1, nil)
        else { return false }
        CGImageDestinationAddImage(writer, tile, nil)
        return CGImageDestinationFinalize(writer)
    }

    private func resolvedScreenProjectSlots(global: WallpaperProject?,
                                            screenRequiringAssignment: String? = nil)
        -> [(key: String, project: WallpaperProject?)] {
        let screens = screenViews
        let slots = MonitorMapping.resolveProjectSlots(
            screenKeys: screens.map { $0.screenKey },
            global: global,
            assignment: { self.effectiveAssignment(for: $0) },
            projectFor: { self.projectForEntry($0) },
            screenRequiringAssignment: screenRequiringAssignment
        )
        return Array(zip(screens.map { $0.screenKey }, slots))
    }

    /// 프로젝트 하나의 정지 이미지(공통 스위치 — 동영상/씬/프리뷰). 소스 해석 실패/추출 실패 → nil.
    /// `nonisolated` — generateStillImages(백그라운드) 전용 하위 경로다.
    nonisolated private func stillImage(for project: WallpaperProject, source: StillWallpaper.Source,
                                        size: CGSize, in directory: URL) -> CGImage? {
        switch source {
        case .videoFrame(let url):
            if let image = extractVideoFrame(from: url) { return image }
            guard case .previewImage(let preview) = StillWallpaper.previewSource(for: project) else { return nil }
            return readStill(at: preview)
        case .sceneCapture:
            return captureSceneStill(project: project, size: size, to: directory)
        case .previewImage(let url):
            if project.type.isImage { return try? StillImageRenderer.decode(project: project) }
            return readStill(at: url)
        }
    }

    nonisolated private func readStill(at url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              let side = StillWallpaper.thumbnailSide(width: width, height: height) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: side
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// t=1s, or the first frame for clips shorter than a second. Only used on the capture queue.
    nonisolated private func extractVideoFrame(from videoURL: URL) -> CGImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: videoURL))
        generator.appliesPreferredTrackTransform = true
        return (try? generator.copyCGImage(at: CMTime(seconds: 1, preferredTimescale: 600), actualTime: nil))
            ?? (try? generator.copyCGImage(at: .zero, actualTime: nil))
    }

    /// F486 keeps shader compilation and GPU completion off the main thread. A view-free mount
    /// neither touches AppKit nor starts the live pointer, audio, click or now-playing observers.
    nonisolated private func captureSceneStill(project: WallpaperProject, size: CGSize, to dir: URL) -> CGImage? {
        guard let pixels = StillWallpaper.dimensions(size) else { return nil }
        let renderer = SceneRenderer()
        defer { renderer.teardown() }
        renderer.allowsSceneScripts = UserPropertyStore.allowsSceneScripts(id: project.userStateID)
        renderer.capturePointerUV = SIMD2<Float>(0.5, 0.5)
        do { try renderer.mountOffscreen(project: project, drawableSize: size) }
        catch { return nil }
        renderer.pause()
        renderer.setSpectrum(.silent)
        guard let captured = renderer.captureFrames(width: pixels.width, height: pixels.height,
                                                    times: [1.0], toDir: dir).first else { return nil }
        return readStill(at: captured)
    }

    /// 상태 배너 + 로그. **`message` 는 이미 현지화된 문자열이어야 한다.**
    ///
    /// 싱크인 `StatusBanner` 는 `Label(msg, systemImage:)` 로 받는데 그 오버로드는
    /// `StringProtocol` 이라 번역하지 않는다 — 한국어 리터럴을 그대로 넘기면 영어 시스템에서
    /// 배너만 한국어로 남고 아무 것도 실패하지 않는다(청사진 §5.0). 싱크 타입을
    /// `LocalizedStringKey` 로 바꾸는 대안은 리터럴을 대입문으로 만들어 스캔 사각지대를
    /// 새로 판다 — 그래서 호출부 전부가 `NSLocalizedString` 으로 완성해서 넘긴다.
    /// F840: 창이 닫혀 있으면 배너 대신 상태바(툴팁 + 트레이 항목)로 흘려보내고, 창이 열릴 때
    /// 배너로 승격한다. **반환값 의미는 종전 그대로** "지금 배너로 보여줬는가" 다 —
    /// BaseAssetsWarningGate 가 이 값으로 '경고 완료' 지문을 찍으므로, 창 밖 경로에서 true 를
    /// 돌려주면 사용자가 못 본 경고가 영구히 소비된다(그래서 여기서는 false 를 유지한다).
    @discardableResult
    private func notify(_ message: String) -> Bool {
        NSLog("%@", "[Waple] \(message)")
        // [2026-08-25] **설정 창에도 흘린다.** 종전 배너는 라이브러리 창 전용이라, 트레이에서
        // 설정 창만 열어 놓고 "바탕화면 굽기"·"화면보호기 켜기" 를 누르면 성공도 실패도 화면
        // 어디에도 안 떴다 — 로그(`NSLog`)에만 남았다. 그래서 설정 창의 기존 상태 줄에 그대로 싣는다.
        //
        // **[정정 r3-M37] 실패 전용 채널이 아니다.** 종전 이 문단은 "이 함수는 사실상 실패
        // 채널이다" 라고 단언하며 호출부를 실패 계열로만 열거했고, 그 전제 위에서 설정 창
        // 상태 줄이 `ColorRole.destructive`(빨강)로 그려지는 것을 근거로 삼았다. 그런데
        // `setStillWallpaper` 는 `StillWallpaperNotice.message(successCount:totalScreens:)` 를
        // 이 함수에 넘기고, 그 함수는 전 화면 성공 시 "정지 배경으로 설정했습니다" 를 돌려준다 —
        // **성공 문구가 빨강으로 표시되고 있었다.** 순환 논증이기도 했다(빨강인 이유가 실패
        // 전용이고, 실패 전용의 근거가 빨강). 색 쪽은 `SettingsView` 의 상태 줄에서 중립으로
        // 고쳤다. 이 채널은 실패가 **다수**일 뿐 실패 전용이 아니다(성공/부분 성공도 온다) —
        // 새 호출부를 추가할 때 "여긴 실패만 온다" 를 전제하지 마라.
        //
        // **`settingsWindow` 를 먼저 본다.** `settingsVM` 은 `lazy` 라 여기서 먼저 건드리면
        // 설정 창을 한 번도 안 연 세션에서도 조기 생성된다. 창이 있다는 것은 VM 이 이미 있다는 뜻이다.
        // 굽기 스피너(`isBakingStill`)는 **건드리지 않는다** — 이 미러는 모든 notify 를 받으므로,
        // 굽는 도중 도착한 무관한 알림이 스피너를 먼저 끄면 안 된다.
        if settingsWindow?.isVisible == true {
            settingsVM.statusMessage = message
        }
        guard let window = libraryWindow, window.isVisible else {
            if services.defaults.bool(forKey: "waple.systemNotices") {
                systemNotices.deliver(message, enabled: true, windowVisible: settingsWindow?.isVisible == true)
            }
            pendingNotice = message
            refreshStatusIcon()
            return false
        }
        pendingNotice = nil
        bannerModel.show(message)
        return true
    }
}

// ═════════════════════════════════════════════════════════════════════════════
// MARK: - 화면보호기 (feat/screensaver)
// 다른 브랜치와의 충돌을 최소화하기 위해 본문을 건드리지 않고 확장으로 분리했다.
// 배선: 메뉴 1항목(applicationDidFinishLaunching) + apply 성공 경로 1줄(syncVideoPath).
// ═════════════════════════════════════════════════════════════════════════════
extension AppDelegate {
    private static var saverSnapshotKey: String { "waple.saver.snapshot.enabled" }
    private var saverSnapshotsEnabled: Bool {
        get { services.defaults.bool(forKey: Self.saverSnapshotKey) }
        set { services.defaults.set(newValue, forKey: Self.saverSnapshotKey) }
    }

    private var saverSnapshotURL: URL { stillRoot.appendingPathComponent("saver.png") }

    private func clearSaverSnapshot() {
        if !services.setSaverSnapshot(nil) { notify(ScreenSaverSelection.Failure.playback.localizedDescription) }
        if (try? saverSnapshotURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            try? FileManager.default.removeItem(at: saverSnapshotURL)
        }
    }

    private var needsSaverSnapshot: Bool {
        guard saverSnapshotsEnabled, !playableProjects.isEmpty, services.isSaverSelected() else { return false }
        // A playable native movie always takes precedence. Other renderers can supply a static
        // frame without granting the system host access to scripts or web documents.
        return ScreenSaverLogic.videoConfiguration(for: playableProjects.map(\.project),
            preparedVideoURLs: mountedPreparedVideoURLs, fitMode: SceneRenderSettings.fitMode, rate: { _ in 1 }) == nil
    }

    private var needsAutomaticCapture: Bool { desktopStillSync || needsSaverSnapshot }

    /// The saver owns just one hard link, independent of desktop images. Revoking access or
    /// deleting the wallpaper drops it, including when the app never set a real desktop.
    private func publishSaverSnapshot(_ images: [String: URL], directory: URL) {
        guard needsSaverSnapshot else { return }
        let source = playableProjects.lazy.compactMap { images[$0.screenKey] }.first
            ?? images.keys.sorted().compactMap { images[$0] }.first
        guard let source else {
            clearSaverSnapshot()
            notify(NSLocalizedString("화면보호기용 정지 이미지를 만들 수 없습니다.", comment: "스냅샷 저장 실패"))
            return
        }
        let staged = directory.appendingPathComponent("saver.png")
        let files = FileManager.default
        do {
            try files.linkItem(at: source, to: staged)
            if files.fileExists(atPath: saverSnapshotURL.path) {
                guard try saverSnapshotURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
                else { throw ScreenSaverSelection.Failure.playback }
                _ = try files.replaceItemAt(saverSnapshotURL, withItemAt: staged, options: .usingNewMetadataOnly)
            } else {
                try files.moveItem(at: staged, to: saverSnapshotURL)
            }
            guard services.setSaverSnapshot(saverSnapshotURL) else { throw ScreenSaverSelection.Failure.playback }
        } catch {
            clearSaverSnapshot()
            notify(ScreenSaverSelection.Failure.playback.localizedDescription)
        }
    }

    /// 켜기 = saver 설치 + 시스템 선택 + 설정 패널 열기 / 끄기 = 선택 해제. 반환 = 토글 후 선택 상태.
    func toggleScreenSaverCore() -> Bool {
        do {
            if ScreenSaverController.isSelected {
                try ScreenSaverController.disable()
                clearSaverSnapshot()
                scheduleDesktopStillSync()
                return ScreenSaverController.isSelected
            }
            // A pending selection has not produced a frame yet. Share only committed slots,
            // including a monitor-specific movie when there is no global wallpaper.
            try ScreenSaverController.enable(currentProjects: playableProjects.map(\.project),
                                             preparedVideoURLs: mountedPreparedVideoURLs)
            if needsSaverSnapshot { scheduleDesktopStillSync() }
            ScreenSaverController.openSettings()  // 사용자가 바로 확인할 수 있게 잠금 화면 패널 열기
            return ScreenSaverController.isSelected
        } catch {
            // 안쪽 localizedDescription 은 ScreenSaverController 가 만든다. F840 에서 그쪽도
            // NSLocalizedString 으로 감쌌으므로 영어 UI 에서 사유까지 영어로 나온다
            // (종전 주석의 "그 파일은 동결이라 손대지 않았다 — 사유만 한국어로 남는다(보고)"는 해소됨).
            notify(String(format: NSLocalizedString("화면보호기 변경 실패: %@", comment: "설치 또는 복원 실패"),
                          error.localizedDescription))
            return ScreenSaverController.isSelected
        }
    }
}

// ═════════════════════════════════════════════════════════════════════════════
// MARK: - 정적 배경 동기화 + 잠금화면 스틸 (작업 1·2)
// 배경 적용 성공 시 현재 배경의 정지 이미지를 실제 macOS 바탕화면에 자동 설정한다.
// 목적: 메뉴바/Dock 틴트 매칭, Mission Control 축소뷰, 스크린샷/화면공유, 앱 미실행 폴백.
// 기본 꺼짐 — 사용자 바탕화면을 말없이 바꾸는 건 침습적이라 옵트인.
// 배선: 메뉴 1항목 + apply 성공 경로 1줄(scheduleDesktopStillSync) + applicationWillTerminate.
// ═════════════════════════════════════════════════════════════════════════════
extension AppDelegate {
    private static var desktopStillSyncKey: String { "desktopStillSync" }
    private static var desktopOwnershipKey: String { "waple.desktopSync.ownership" }

    /// 동기화 사용 여부(UserDefaults 영속, 기본 false).
    var desktopStillSync: Bool {
        get { services.defaults.bool(forKey: Self.desktopStillSyncKey) }
        set { services.defaults.set(newValue, forKey: Self.desktopStillSyncKey) }
    }

    private var desktopStillOwnership: [String: StillDesktopSync.Ownership] {
        get {
            guard let data = services.defaults.data(forKey: Self.desktopOwnershipKey) else { return [:] }
            return (try? JSONDecoder().decode([String: StillDesktopSync.Ownership].self, from: data)) ?? [:]
        }
        set { services.defaults.set(try? JSONEncoder().encode(newValue), forKey: Self.desktopOwnershipKey) }
    }

    /// 정적 배경 동기화 설정(설정 창 경유). 켜면 즉시(지연 후) 동기화, 끄면 원본 복원.
    func setDesktopStillSync(_ enabled: Bool) {
        invalidateStillCapture()
        desktopStillSync = enabled
        if !enabled { restoreDesktopOriginals() }
        scheduleDesktopStillSync()
    }

    /// 적용 성공 후 스틸 생성/설정 예약. 첫 프레임 안정화를 위해 수 초 지연 + 디바운스
    /// (연속 재적용 — fit/속성/화면변경 — 은 취소·재예약으로 흡수). 꺼져 있으면 no-op.
    private func invalidateStillCapture() {
        stillCaptureGeneration.advance()
        stillCaptureProgress?.cancel()
        stillCaptureProgress = nil
        if let pendingFrameDirectory {
            try? FileManager.default.removeItem(at: pendingFrameDirectory)
            self.pendingFrameDirectory = nil
        }
        stillSyncWork?.cancel()
        stillSyncWork = nil
    }

    func scheduleDesktopStillSync() {
        invalidateStillCapture()
        guard needsAutomaticCapture else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            MainActor.assumeIsolated { self.syncDesktopStill() }
        }
        stillSyncWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    /// 현재 배경 스틸을 화면별로 실제 표시 중인 프로젝트에서 만들어 데스크탑에 설정(F046: 모니터별
    /// 할당 인지). 실패는 조용히 — 이 기능은 폴백일 뿐이다.
    func syncDesktopStill() {
        guard needsAutomaticCapture else { return }
        invalidateStillCapture()
        let inputs = stillCaptureInputs()
        guard let directory = try? StillCaptureWorkspace.create(in: stillDirectory()) else { return }
        let generation = stillCaptureGeneration.advance()
        captureMountedFramesThenGenerate(inputs: inputs, directory: directory, generation: generation, automatic: true)
    }

    private func captureMountedFramesThenGenerate(inputs: StillCaptureInputs, directory: URL,
                                              generation: UInt64, automatic: Bool) {
        let captures = zip(renderers, rendererProjects).compactMap { renderer, slot -> (String, WallpaperFrameCapturing)? in
            guard slot.project.type == .web || renderer is WebRenderer || renderer is StillImageRenderer,
                  let capture = renderer as? WallpaperFrameCapturing else { return nil }
            return (slot.screenKey, capture)
        }
        guard !captures.isEmpty else {
            generatePreparedStills(inputs: inputs, directory: directory, generation: generation,
                                   automatic: automatic, mountedFrames: [:])
            return
        }
        pendingFrameDirectory = directory
        var batch = RendererCaptureBatch<CGImage>(screenKeys: captures.map { $0.0 })
        for (key, capture) in captures {
            let finish: @MainActor @Sendable (NSImage?) -> Void = { [weak self] image in
                guard let self else { try? FileManager.default.removeItem(at: directory); return }
                guard self.pendingFrameDirectory == directory,
                      self.stillCaptureGeneration.isCurrent(generation) else { return }
                if automatic && !self.needsAutomaticCapture {
                    self.invalidateStillCapture()
                    return
                }
                let cg = image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
                guard let images = batch.record(screenKey: key, image: cg) else { return }
                self.pendingFrameDirectory = nil
                self.generatePreparedStills(inputs: inputs, directory: directory, generation: generation,
                                            automatic: automatic, mountedFrames: images)
            }
            capture.captureCurrentImage(completion: finish)
            // A web process can exit between requesting a snapshot and delivering it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { finish(nil) }
        }
    }

    private func generatePreparedStills(inputs: StillCaptureInputs, directory: URL, generation: UInt64,
                                         automatic: Bool, mountedFrames: [String: CGImage]) {
        let progress = Progress(totalUnitCount: Int64(inputs.slots.count))
        stillCaptureProgress = progress
        stillCaptureQueue.async { [weak self] in
            guard let self, !progress.isCancelled else {
                try? FileManager.default.removeItem(at: directory)
                return
            }
            let images = self.generateStillImages(inputs, in: directory, mountedFrames: mountedFrames, progress: progress)
            DispatchQueue.main.async {
                self.finishStillCapture(images: images, directory: directory,
                                        generation: generation, automatic: automatic)
            }
        }
    }

    private func finishStillCapture(images: [String: URL], directory: URL,
                                    generation: UInt64, automatic: Bool) {
        guard stillCaptureGeneration.isCurrent(generation), !automatic || needsAutomaticCapture else {
            try? FileManager.default.removeItem(at: directory)
            return
        }
        // 최신 결과만 메인 큐에서 기존 캐시로 승격한다. 늦은 캡처는 이 파일을 쓸 수 없다.
        stillCaptureProgress = nil
        publishSaverSnapshot(images, directory: directory)
        if automatic && !desktopStillSync {
            try? FileManager.default.removeItem(at: directory)
            return
        }
        let published = StillCaptureWorkspace.publish(images: images, from: directory, to: stillDirectory())
        if let publish = services.publishStills { publish(published, automatic); return }
        if automatic { finishSyncDesktopStill(images: published) }
        else { finishSetStillWallpaper(images: published) }
    }

    /// syncDesktopStill 의 메인 스레드 마무리 — 백업·실 적용·잠금화면 갱신.
    private func finishSyncDesktopStill(images: [String: URL]) {
        guard desktopStillSync, !images.isEmpty else { return }
        let applied = applyDesktopStills(images, screens: services.desktopPictures())
        if applied.count < images.count {
            notify(NSLocalizedString("원본을 확인하거나 변경할 수 없는 화면은 바탕화면 동기화에서 건너뛰었습니다.",
                                     comment: "자동 동기화에서 건너뛴 화면"))
        }
        // 잠금화면은 시스템 전역 1장뿐이라 화면별로 나눌 수 없다 — 주 화면(NSScreen.main) 이미지를
        // 우선하고, 못 찾으면(드문 경우) 생성된 것 중 아무거나.
        // `NSScreen.main.map(DesktopWindow.screenKey(for:))` 는 **함수 참조**를 넘기는 형태라
        // `@MainActor (NSScreen) -> String` → `(NSScreen) -> String` 변환이 되고, 그 변환은 전역
        // 액터 표기를 잃어 엄격 동시성이 경고한다(클로저 리터럴과 달리 함수 참조는 격리를 물려받지
        // 못한다). if-let 으로 풀면 호출이 이 메인 액터 문맥 안에 그대로 남는다 — 동작은 동일.
        if let mainScreen = NSScreen.main, let mainImage = applied[DesktopWindow.screenKey(for: mainScreen)] {
            writeLockscreenStill(mainImage)
        } else if let anyImage = applied.values.first {
            writeLockscreenStill(anyImage)
        }
    }

    /// Record both paths only after a successful change, separately for each screen.
    func applyDesktopStills(_ images: [String: URL], screens: [DesktopPlaybackServices.Picture]) -> [String: URL] {
        var ownership = desktopStillOwnership
        var applied: [String: URL] = [:]
        let stillPath = stillDirectory().path
        for screen in screens {
            let key = screen.key
            guard let image = images[key] else { continue }
            let current = screen.current()?.path
            let original = StillDesktopSync.originalPath(currentPath: current, stillDirPath: stillPath,
                                                         ownership: ownership[key])
            // An automatic update promises to restore the previous picture. A Space with an
            // unavailable original (e.g. an unmounted volume) must be left alone.
            if desktopStillSync {
                guard let original, FileManager.default.isReadableFile(atPath: original) else { continue }
            }
            guard screen.set(image) else { continue }
            applied[key] = image
            ownership[key] = (desktopStillSync ? original : nil).map {
                StillDesktopSync.Ownership(originalPath: $0, appliedPath: image.path)
            }
        }
        desktopStillOwnership = ownership
        return applied
    }

    // MARK: - 잠금화면 스틸 (작업 2)

    /// dscl 로 현재 사용자 GeneratedUID 조회(잠금화면 스틸 경로 키). 실행 실패 → nil.
    /// `nonisolated` — writeLockscreenStill 의 백그라운드 블록에서 불린다(dscl 서브프로세스 대기).
    nonisolated private static func currentUserGeneratedUID() -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/dscl")
        process.arguments = [".", "-read", "/Users/\(NSUserName())", "GeneratedUID"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return GeneratedUID.parse(dsclOutput: String(decoding: data, as: UTF8.self))
    }

    /// F840: dscl stdout 은 외부 텍스트다. GeneratedUID.parse 는 라벨 뒤 첫 공백구분 토큰을
    /// 관대하게 집어오므로 `../../..` 같은 값도 그대로 통과해 경로 컴포넌트가 된다 —
    /// 이 앱에서 외부 텍스트가 WallpaperPathSecurity 를 거치지 않고 경로에 닿는 유일한 지점이었다.
    /// GeneratedUID 는 UUID(16진수+하이픈)이므로 문자 집합을 그 형태로 제한하고, 단일 경로
    /// 컴포넌트인지도 WallpaperPathSecurity 로 재확인한다(LibraryStore F580 과 같은 규율).
    /// (숫자만으로 좁히지 않는 이유: GeneratedUID 는 십진수가 아니라 UUID 다 —
    /// AppLogicTests 의 실측 예시 "ABCD1234-5678-90AB-CDEF-1234567890AB".)
    nonisolated static func isValidGeneratedUID(_ uid: String) -> Bool {
        guard !uid.isEmpty, uid.count <= 64,
              uid.allSatisfy({ $0.isASCII && ($0.isHexDigit || $0 == "-") }) else { return false }
        return WallpaperPathSecurity.normalizedPathComponent(uid) == uid
    }

    nonisolated static func legacyLockScreenDirectory() -> URL? {
        // Newer systems manage the lock screen themselves. Do not write into an obsolete cache.
        if #available(macOS 26, *) { return nil }
        guard let uid = currentUserGeneratedUID(), isValidGeneratedUID(uid) else { return nil }
        let url = URL(fileURLWithPath: "/Library/Caches/Desktop Pictures/\(uid)", isDirectory: true)
        guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return nil }
        return url
    }

    /// All generated stills are already PNG. Stage the copy on the destination volume off the
    /// main queue. Invalidation, publication and restoration are serialized on the main actor.
    func writeLockscreenStill(_ image: URL, completion: (@MainActor @Sendable () -> Void)? = nil) {
        let generation = stillCaptureGeneration
        let resolve = services.legacyLockScreenDirectory
        stillCaptureQueue.async { [weak self] in
            let owner = self
            guard let dir = resolve() else {
                DispatchQueue.main.async { completion?() }
                return
            }
            let staged = dir.appendingPathComponent(".waple-\(UUID().uuidString).png")
            let copied = Result { try FileManager.default.copyItem(at: image, to: staged) }
            DispatchQueue.main.async {
                defer {
                    try? FileManager.default.removeItem(at: staged)
                    completion?()
                }
                guard let self = owner, self.desktopStillSync, self.stillCaptureGeneration == generation else { return }
                do {
                    try copied.get()
                    try self.legacyLockScreenCache.publish(staged, in: dir)
                } catch {
                    self.notify(String(format: NSLocalizedString("잠금화면 스틸 기록 실패(무시): %@",
                                                                 comment: "잠금화면 스틸 기록 실패"),
                                       error.localizedDescription))
                }
            }
        }
    }

    /// 백업된 원본 바탕화면 복원. 복원 성공/파일 부재(복원 불가 확정) 키만 백업에서 제거하고
    /// 연결 안 된 화면 키는 보존한다 — 종전 전체 소거(= [:])가 분리 모니터 백업을 유실했다(P-D1).
    func restoreDesktopOriginals() {
        legacyLockScreenCache.restore()
        let ownership = desktopStillOwnership
        guard !ownership.isEmpty else { return }
        let screens = Dictionary(services.desktopPictures().map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        desktopStillOwnership = StillDesktopSync.restorePass(
            ownership: ownership, connectedKeys: Array(screens.keys),
            currentPath: { screens[$0]?.current()?.path },
            fileExists: { FileManager.default.fileExists(atPath: $0) },
            restore: { key, path in screens[key]?.set(URL(fileURLWithPath: path)) ?? false }
        )
    }

    /// 종료 시 원본 복원(force-quit 엔 호출 안 됨 — 토글 오프도 복원 경로라 최선 노력으로 충분).
    /// F481: 자동 동기화가 켜진 채 종료될 때만 복원한다 — 동기화 OFF 에서의 수동 "정지 배경으로 설정"
    /// 은 사용자의 명시적 1회 액션이라(`setStillWallpaper` 독스트링) 종료와 함께 되돌리면
    /// 그 의도와 모순된다.
    /// (백업 자체는 F042 오염 방지용으로 수동 경로도 남긴다 — 복원 여부만 여기서 가드.)
    public func applicationWillTerminate(_ notification: Notification) {
        invalidateStillCapture()
        screenChangeWork?.cancel()
        playbackCenters.forEach { $0.removeObserver(self) }
        playbackCenters.removeAll()
        if let videoCycleObserver { NotificationCenter.default.removeObserver(videoCycleObserver) }
        videoCycleObserver = nil
        NotificationCenter.default.removeObserver(self)
        playlistTimer?.invalidate()
        playbackPolicyTimer?.invalidate()
        occlusionTimer?.invalidate()
        cancelPendingRendererApply()
        // 재생목록 경과시간을 마지막으로 한 번 쓴다. 틱 안의 주기 저장(60초)만 있으면 종료
        // 직전 1분치를 잃는다. **아래 guard 보다 앞이어야 한다** — 그 guard 는 정적 배경 복원
        // 조건이지 이 저장과 무관하다.
        playlistDriver.persist()

        // [2026-08-28] 렌더러 teardown 을 종료 경로에 넣는다 — **여기만 비대칭이었다.**
        //
        // **[정정 r3-M18] 이 문단의 줄 번호 인용은 PR #8(b883386e)에서 전부 썩었다.** 인용값은
        // 그 부모 커밋(70a8a708) 트리에서는 정확했고, PR #8 이 같은 파일들을 크게 움직이면서
        // 어긋났다(그런데 `docs/audit-r2-lanes/lane08-app.md` 는 "드리프트 0" 이라고 적었다 —
        // 그 판정의 반례가 바로 이 문단이다). 줄 번호는 다음 커밋에 바로 썩으므로 **심볼명으로
        // 바꿔 적는다.** 아래 인용에 줄 번호를 다시 넣지 마라.
        //
        // `ScriptLocalStorage.flush()` 의 호출부는 리포 전체에 둘뿐이다:
        // `SceneRenderer.teardown()` 안의 `sceneScript?.localStorageStore?.flush()` 와
        // `ScriptLocalStorage.deinit`(`TextScriptEngine.swift`). 그런데 종료 경로가 teardown 을
        // 안 불렀고, **프로세스 종료 시에는 ARC 해제가 일어나지 않으므로 deinit 도 안 돈다** —
        // 즉 종료로 끝난 세션의 스크립트 저장소는 통째로 유실됐다. 대체 경로도 없다(실측:
        // `applicationShouldTerminate` 0건 · `willTerminateNotification` 옵저버 0건 ·
        // `applicationWillResignActive` 0건 · `SceneRenderer.deinit` 은 모니터/폴러/오디오만
        // 정리하고 teardown 도 flush 도 부르지 않음 · autosave 타이머 없음).
        //
        // 유실 폭을 키우는 게 하나 더 있다: 저장 디바운스(`ScriptLocalStorage.scheduleSave`)가
        // **max-wait 없는 트레일링**이라 기본 0.75초(`ScriptLocalStorage.init` 의 `debounce`
        // 기본값)보다 잦게 쓰는 스크립트는 매번 재예약되어 애초에 한 번도 발화하지 않는다.
        // 그 경우 유실은 "마지막 0.75초"가 아니라 전부다.
        //
        // 다른 teardown 호출부(`applyResolved` 의 `RendererSwap.apply(teardown:)` ·
        // `cleanupAfterFailedScreenRebuild` · `captureSceneStill` 의 `defer`)와 같은 형태다.
        // **아래 guard 보다 앞이어야 한다** — 그 guard 는 정적 배경 복원 조건이지
        // 자원 정리와 무관하고, 복원 전에 우리 렌더를 내리는 것이 순서상으로도 맞다.
        for (renderer, slot) in zip(renderers, rendererProjects) { retire(renderer, key: slot.screenKey) }

        guard StillDesktopSync.shouldRestoreOnTerminate(syncEnabled: desktopStillSync) else { return }
        restoreDesktopOriginals()
    }
}

// ═════════════════════════════════════════════════════════════════════════════
// MARK: - 최근 배경 (작업 6)
// 적용 성공 시 id 를 최근 목록(최대 10)에 push. 상태바 서브메뉴에서 제목을 보여주고
// 클릭 시 기존 적용 경로를 재사용한다. 라이브러리에서 삭제된 id 는 열 때 자동 제외.
// ═════════════════════════════════════════════════════════════════════════════
extension AppDelegate: NSMenuDelegate {
    private static var recentIdsKey: String { "waple.recentWallpaperIds" }
    private var recentWallpaperIds: [String] {
        get { services.defaults.stringArray(forKey: Self.recentIdsKey) ?? [] }
        set { services.defaults.set(newValue, forKey: Self.recentIdsKey) }
    }

    /// 적용 성공 id 를 최근 목록에 반영(중복 제거·선두·최대 10). nil → no-op.
    func pushRecent(_ id: String?) {
        guard let id else { return }
        recentWallpaperIds = RecentWallpapers.push(id, into: recentWallpaperIds)
    }

    func recentMenuItem() -> NSMenuItem {
        let item = NSMenuItem(title: NSLocalizedString("최근 배경", comment: ""), action: nil, keyEquivalent: "")
        let m = NSMenu()
        m.delegate = self          // 열 때마다 menuNeedsUpdate 로 최신화
        item.submenu = m
        recentMenu = m
        return item
    }

    /// 서브메뉴를 열 때 최신 목록으로 다시 채운다(그 사이 삭제된 id 는 제외).
    public func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === statusMenu {
            // F040: 수동 사유만 보면 가림·슬립으로 실제 정지 중일 때도 "일시정지"로 오표시된다 —
            // 실제 렌더 상태(pauseGate.isPaused, 사유 무관)를 기준으로 라벨을 정한다.
            // 생 한국어를 대입하면 :143 에서 NSLocalizedString 으로 만든 제목을 메뉴를 열
            // 때마다 무효화한다 — 영어 UI 에서 "Pause" 로 떴다가 첫 클릭에 한국어로 바뀌었다.
            // 삼항으로 **문자열**을 고르면 두 리터럴 다 오라클 패턴에 안 걸리므로(§5.3)
            // 삼항 밖에서 각각 감싼다.
            pauseMenuItem?.title = pauseGate.isPaused
                ? NSLocalizedString("재개", comment: "트레이 일시정지 항목 — 정지 중")
                : NSLocalizedString("일시정지", comment: "트레이 일시정지 항목 — 재생 중")
            // w5d-tray: 하단 바 NowPlayingBar 의 .disabled(ids.count < 2) 와 대칭.
            // **이 대입만으로는 부족하다(r3-M19)** — `NSMenu.autoenablesItems` 기본값이 true 라
            // AppKit 이 그리기 직전 대상 응답 여부로 활성 상태를 다시 계산해 이 값을 덮는다.
            // 실효 게이트는 아래 `validateMenuItem(_:)` 이고, 이 대입은 그 값이 아직 안 물어진
            // 순간(메뉴 열기 직후 첫 그리기 전)의 초기값으로 남긴다. 두 자리가 같은 판정을
            // 쓰도록 산식은 `PlaylistScheduling.canAdvance` 한 곳에서만 온다.
            nextMenuItem?.isEnabled = canAdvancePlaylist
            // F840: 창 밖에서 발생한 마지막 실패를 트레이에서도 볼 수 있게 한다(없으면 숨김).
            noticeMenuItem?.title = pendingNotice ?? ""
            noticeMenuItem?.isHidden = pendingNotice == nil
            return
        }
        guard menu === recentMenu else { return }
        menu.removeAllItems()
        let entries = recentWallpaperIds.compactMap { id in store.entries.first(where: { $0.id == id }) }
        guard !entries.isEmpty else {
            let empty = NSMenuItem(title: NSLocalizedString("(없음)", comment: ""), action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
            return
        }
        for entry in entries {
            let it = NSMenuItem(title: entry.title, action: #selector(applyRecent(_:)), keyEquivalent: "")
            it.representedObject = entry.id
            menu.addItem(it)
        }
    }

    @objc func applyRecent(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let entry = store.entries.first(where: { $0.id == id }) else { return }
        _ = libraryVM.apply(entry)   // 기존 적용 경로 재사용(선택 영속·강조 포함)
    }
}

// ═════════════════════════════════════════════════════════════════════════════
// MARK: - 메뉴 항목 활성화 (r3-M19)
// ═════════════════════════════════════════════════════════════════════════════
extension AppDelegate: NSMenuItemValidation {
    /// 트레이 "다음 배경" 의 실효 활성화 게이트.
    ///
    /// `menuNeedsUpdate` 에서 `isEnabled` 를 세우는 것만으로는 안 된다. `NSMenu.autoenablesItems`
    /// 는 기본이 true 이고, 그 모드에서 AppKit 은 메뉴를 그리기 직전 **각 항목의 대상이 액션에
    /// 응답하는지**로 활성 상태를 다시 계산한다 — `advanceFromMenu` 는 이 클래스가 응답하므로
    /// 항상 참이 되어, 재생목록이 비어 있어도 항목이 눌린다(그 클릭은 조용한 no-op 이다).
    /// 자동 활성화를 통째로 끄는(`autoenablesItems = false`) 대신 이 훅을 구현하는 이유는,
    /// 끄는 순간 **나머지 항목 전부**의 활성 상태를 우리가 손으로 관리해야 하기 때문이다.
    ///
    /// 우리가 판정하는 항목은 하나뿐이고 나머지는 종전 동작(자동 활성화)을 그대로 돌려준다 —
    /// 이 훅은 대상이 액션에 응답하는 항목에만 물어지므로, `true` 는 그 항목들에 대해
    /// AppKit 의 기본 판정과 같은 값이다(무회귀).
    ///
    /// ⚠️ 실기 GUI 로는 확인하지 못했다(원 발견도 같은 유보를 달았다). 다만 어느 쪽이든
    /// 이 구현은 안전하다: 자동 활성화가 문제가 아니었다면 이 훅은 같은 값을 한 번 더 말할 뿐이다.
    public func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard menuItem === nextMenuItem else { return true }
        return canAdvancePlaylist
    }
}
