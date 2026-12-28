import AppKit
// @preconcurrency 는 델리게이트 witness 문제의 해법이 **아니었다**(실측 run 32218275170:
// 경고가 그대로 남았다). 게이트의 해법은 async 델리게이트 구현이고 근거는 그 메서드 주석에 있다.
// 여기 @preconcurrency 를 남기는 이유는 별개다 — WebKit SDK 격리 애너테이션이 만드는
// 부수 진단(초기화자·프로퍼티 접근)을 줄인다. 게이트와는 무관하니 게이트를 고치려고
// 이 줄을 만지지 마라.
@preconcurrency import WebKit
import WapleCore

/// WKUserContentController 는 등록된 메시지 핸들러를 강참조한다(Apple 문서 명시). WebRenderer 가
/// 자신을 직접 등록하면 self→webView→configuration→userContentController→self 순환이 생겨, 이 순환이
/// 유지되는 한 self 의 참조 카운트가 0 에 도달하지 못한다 — teardown() 을 명시적으로 부르지 않는
/// 경로에서는 `deinit { teardown() }` 안전망 자체가 실행되지 않는다(F386). ucc 에는 self 대신 이
/// 프록시를 등록해 실제 리스너를 약하게만 참조하게 하여 순환을 원천 차단한다(표준 WKWebView 패턴).
private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var target: WKScriptMessageHandler?

    init(target: WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}

public final class WebRenderer: NSObject, @MainActor WallpaperRenderer, LiveMediaSettingsApplying, MediaPreparationReporting, WallpaperFrameCapturing,
                                WKNavigationDelegate, WKScriptMessageHandler,
                                NSWindowDelegate {
    public enum Mode { case web; case videoFallback }

    private let preparation = MediaPreparation()
    public var onPreparationEvent: (@MainActor (MediaPreparationEvent) -> Void)? {
        get { preparation.handler }
        set { preparation.handler = newValue }
    }
    public var supportsInteraction: Bool { mode == .web }

    public var onVideoEnded: (() -> Void)?
    /// Desktop mounts set this from the installed wallpaper's consent setting.
    public var allowsWebMedia = false {
        didSet {
            guard !allowsWebMedia else { return }
            hasAudioListener = false
            audioProvider?.stop()
            mediaPoller?.stop()
            mediaPoller = nil
        }
    }
    private let mode: Mode
    private var cloneSource: URL?
    private var webView: WKWebView?
    /// 테스트 전용 접근자(JS 상태 검증).
    public var webViewForTesting: WKWebView? { webView }
    var mediaPollingForTesting: Bool {
        mediaPoller?.isRunningForTesting ?? false
    }
    private var userPropertiesJSON: String?
    private var userPropertiesByKey: [String: WallpaperProperty] = [:]
    private var fetchAllPropertyKeys: [String] = []
    private var projectRootURL: URL?
    var audioProviderFactory: () -> AudioSpectrumProviding = { SystemAudioSpectrumProvider() }
    private var audioProvider: AudioSpectrumProviding?
    private var hasAudioListener = false
    private var occlusionObserver: NSObjectProtocol?
    private var mouseMonitor: Any?
    private var interactionWindow: NSWindow?
    private var lastMouseForward = CFAbsoluteTimeGetCurrent()
    private var pausedManually = false
    /// 가림으로 자동 정지했는지 — visible 복귀 시 자동 재개 판단(수동 pause 와 구분, VideoRenderer 패턴).
    private(set) var pausedByOcclusion = false
    private var effectivePauseApplied = false
    private var isEffectivelyPaused: Bool { pausedManually || pausedByOcclusion }
    /// 재생정책 음소거(stage 3①). `<video>`/`<audio>` 의 `muted` 만 건드린다 —
    /// 사용자 음량(`volume`)은 그대로 두므로 음소거를 풀면 원래 값이 돌아온다.
    private var policyMuted = false
    private var audioOutputEnabled = true
    private var effectiveMediaMuted: Bool { policyMuted || !audioOutputEnabled }
    private var audibleFrames: Set<String> = []
    /// `.videoFallback` 페이지에 현재 반영돼 있는 음량. 마운트 때 HTML 에 심고, 그 뒤
    /// `applyLiveMediaSettings(volume:rate:)` 가 라이브로 갱신할 때 함께 갱신한다
    /// (r2-H8 이전에는 마운트 시점 1회로 끝이라 이 값도 페이지도 설정 변경을 못 따라갔다).
    /// 대체 재생은 감지한 출력과 이 음량을 함께 확인한다. 일반 웹은 페이지에서 출력 상태를 알린다.
    private var mountedVolume: Float = 0
    /// `.videoFallback` 페이지에 현재 반영돼 있는 배속(r3-M14). 음량과 같은 규약으로
    /// 마운트 시점에 심고 라이브 갱신을 따라간다. `.web` 에서는 쓰이지 않는다.
    private var mountedRate: Float = 1
    /// WebKit 내비게이션 실패 기록(r3-M38). 형제 `VideoRenderer.lastError` 와 같은 역할 —
    /// 진단·테스트가 마지막 실패를 되읽는 자리다.
    private(set) var lastError: Error?
    private var userSelectedResourceOverrides: [String: String] = [:]
    private var presetResources: [String: URL] = [:]
    private(set) var assetHandler: WallpaperSchemeHandler?

    public func hasStaleResourceGrants(id: String) -> Bool {
        let current = UserPropertyStore.resourceGrants(id: id)
        return userSelectedResourceOverrides.contains { current[$0.key] != $0.value }
    }

    // MARK: F840 — 페이지 유발 파일시스템 열거 상한
    //
    // randomFile 브리지 메시지는 인자 타입만 검증하고 곧장 재귀 디렉터리 열거(+엔트리별 stat)를
    // 백그라운드에 띄웠다. JS 한 줄(`for(;;) wallpaperRequestRandomFileForProperty(k, cb)`)이면
    // 워크가 수천 개 동시에 뜨고, deliverFetchAllDirectories 는 didFinish 마다 같은 워크를 자동 실행한다.
    // 세 방향으로 막는다: 인-플라이트 개수, 열거 엔트리 수, 브리지 문자열 길이.

    /// 동시에 진행 가능한 재귀 디렉터리 열거 수(randomFile + fetchall 공용). 초과 요청은 빈 응답.
    private static let maxInFlightDirectoryWalks = 2
    /// 열거 1회가 방문할 엔트리 수 상한 — 사용자가 홈 디렉터리를 고른 경우의 폭주도 여기서 끊긴다.
    /// nonisolated: 이 클래스는 @MainActor 프로토콜 적합으로 멤버 전체가 메인 액터로 추론되고, 그러면
    /// **static let 도 격리된다**(AppDelegate:430 의 `SettingsView.minHeight` 진단이 같은 사례). 아래
    /// regularFiles 는 백그라운드 큐 전용(F573)이라 이 상수를 격리 밖에서 읽어야 한다.
    nonisolated private static let maxEnumeratedEntries = 20_000
    private static let maxFetchAllTargets = 64
    private static let maxCachedRandomDirectories = 4
    nonisolated private static let maxFetchAllResultBytes = 4 * 1024 * 1024
    /// 브리지 문자열 인자(name/requestId) 길이 상한(바이트). 초과 메시지는 폐기.
    private static let maxBridgeStringBytes = 1024
    /// 진행 중인 재귀 열거 수. 메인 큐에서만 읽고 쓴다(브리지 메시지·didFinish·완료 콜백 전부 메인).
    private var inFlightDirectoryWalks = 0
    var directoryWalksInFlightForTesting: Int { inFlightDirectoryWalks }
    private var documentGeneration: UInt64 = 0
    private var pendingFetchAll = false
    private var fetchAllWalkGeneration: UInt64?
    private var directoryWatchTimer: Timer?
    private var directorySnapshots: [String: [String: DirectoryFileStamp]] = [:]
    private var directoryShuffleBags: [String: [String]] = [:]
    private var directoryLastRandomFile: [String: String] = [:]
    private struct DirectoryFileStamp: Equatable, Sendable {
        let size: Int
        let modified: TimeInterval
    }

    var directoryWalker: @Sendable (URL, Int) -> (files: [URL], visited: Int) = {
        WebRenderer.regularFiles(in: $0, visitLimit: $1)
    }

    public init(mode: Mode) {
        self.mode = mode
        super.init()
    }

    /// teardown 미호출 경로 안전망(SceneRenderer.deinit 과 동일 패턴 — 감사 L1). teardown() 은 각 필드를
    /// 옵셔널 해제로 정리해 멱등이라 마운트 전/teardown 후 재호출도 안전.
    /// [2026-08-25] `deinit` 은 액터 격리를 가질 수 없다 — `AppDelegate:32-34` 규약대로
    /// `MainActor.assumeIsolated` 로 "실행되는 곳이 메인" 을 런타임 단언한다.
    /// `WebRenderer` 는 `RendererFactory` 를 거쳐 `AppDelegate`(@MainActor)가 소유하므로
    /// 마지막 참조는 메인에서 놓인다. 아니면 조용한 경합 대신 트랩된다(그게 낫다).
    deinit {
        MainActor.assumeIsolated { teardown() }
    }

    public func captureCurrentImage(completion: @escaping @MainActor @Sendable (NSImage?) -> Void) {
        guard let web = webView, web.bounds.width > 0, web.bounds.height > 0 else { completion(nil); return }
        let generation = documentGeneration
        let configuration = WKSnapshotConfiguration()
        configuration.rect = web.bounds
        web.takeSnapshot(with: configuration) { [weak self, weak web] image, _ in
            MainActor.assumeIsolated {
                guard let self, let web, self.webView === web, self.documentGeneration == generation else { completion(nil); return }
                completion(image)
            }
        }
    }

    public func mount(in container: NSView, project: WallpaperProject) throws {
        // 감사 V06: 재마운트 시 선행 정리 — 방치하면 이전 WKWebView 가 container 에 잔존하고
        // occlusionObserver/mouseMonitor 핸들이 덮여 teardown 로도 해제 불가능하게 누수된다
        // (SceneRenderer.mount/VideoRenderer.mount 와 대칭). teardown 은 멱등이라 첫 마운트도 안전.
        teardown()
        lastError = nil   // r3-M38: 새 마운트는 새 시도다(VideoRenderer.mount 의 같은 자리와 대칭)
        guard let fileName = WallpaperPathSecurity.normalizedRelativePath(project.fileName),
              let fileURL = WallpaperPathSecurity.containedFileURL(fileName, root: project.folderURL) else {
            throw RendererError.assetMissing
        }
        guard FileManager.default.fileExists(atPath: fileURL.path) else { throw RendererError.assetMissing }

        cloneSource = fileURL.standardizedFileURL
        preparation.begin()
        let config = WKWebViewConfiguration()
        // A wallpaper cannot receive the initial user gesture. Policy mute and pause are injected
        // at document start, independently of consent to receive the system spectrum.
        config.mediaTypesRequiringUserActionForPlayback = []
        config.websiteDataStore = .nonPersistent()
        let handler = WallpaperSchemeHandler(rootURL: project.folderURL)
        assetHandler = handler
        config.setURLSchemeHandler(handler, forURLScheme: WallpaperSchemeHandler.scheme)
        let ucc = WKUserContentController()
        ucc.addUserScript(WKUserScript(source: "window.__wapleMuted = \(effectiveMediaMuted);", injectionTime: .atDocumentStart, forMainFrameOnly: false))
        if mode == .videoFallback {
            // Preparing an invisible, paused candidate still needs a bounded decode watchdog.
            // The private wrapper is the only page that receives the unpaused timer.
            ucc.addUserScript(WKUserScript(source: "window.__wapleDecodeTimer=window.setTimeout.bind(window);",
                                           injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        ucc.addUserScript(WKUserScript(source: WebHardPauseJS.source,
                                       injectionTime: .atDocumentStart,
                                       forMainFrameOnly: false))
        ucc.addUserScript(WKUserScript(source: WallpaperBridgeJS.source,
                                       injectionTime: .atDocumentStart, forMainFrameOnly: false))
        ucc.add(WeakScriptMessageHandler(target: self), name: "waple")  // F386: self 강참조 순환 차단
        config.userContentController = ucc

        let web = WKWebView(frame: container.bounds, configuration: config)
        web.navigationDelegate = self
        web.autoresizingMask = [.width, .height]
        container.wantsLayer = true
        container.addSubview(web)
        self.webView = web
        preparation.armTimeout { [weak self, weak web] in
            guard let self, let web, self.webView === web else { return }
            self.recordNavigationFailure(URLError(.timedOut), phase: "preparation")
        }

        let encoded = fileName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fileName
        let base = "\(WallpaperSchemeHandler.scheme)://\(WallpaperSchemeHandler.host)/"

        switch mode {
        case .web:
            guard let url = URL(string: base + encoded) else { throw RendererError.assetMissing }
            // 속성 부재(파일 없음)는 정상이지만, 파싱 오류는 사용자 커스터마이즈가 통째로
            // 사라지므로 무음 폴백([])하되 로깅해 진단 가능하게 한다.
            var props: [WallpaperProperty] = []
            do {
                props = try WallpaperProperties.parse(folderURL: project.folderURL)
            } catch ProjectParseError.fileNotFound {
                // project.json 없음/속성 없음 — 정상.
            } catch {
                NSLog("%@", "[Waple] failed to parse properties for \(project.folderURL.path): \(error)")
            }
            // 유저 오버라이드 병합(속성 편집 UI) — WE 의 "저장된 사용자 값" 의미론.
            let mergedOverrides = UserPropertyStore.overrides(
                id: project.userStateID,
                presetOverrides: project.presetOverrides,
                presetResourceRoot: project.presetFolderURL,
                presetResourceRoots: project.presetResourceRoots
            )
            projectRootURL = project.folderURL.standardizedFileURL
            userSelectedResourceOverrides = project.libraryUserStateID.map {
                UserPropertyStore.resourceGrants(id: $0)
            } ?? [:]
            let effective = WallpaperProperties.applying(overrides: mergedOverrides, to: props).map { property in
                guard ["directory", "file"].contains(property.type.lowercased()),
                      case .string(let value) = property.value else { return property }
                if let root = project.presetResourceRoot(for: property.key),
                   case .string(let path) = project.presetOverrides[property.key],
                   let allowed = WallpaperPathSecurity.containedFileURL(path, root: root),
                   allowed.path == value {
                    presetResources[property.key] = allowed
                }
                let path = value.trimmingCharacters(in: .whitespacesAndNewlines)
                guard path.hasPrefix("/"),
                      resourceURL(for: property, rawPath: path, projectRoot: project.folderURL) == nil else {
                    return property
                }
                var redacted = property
                redacted.value = .string("")
                return redacted
            }
            // Keep native paths only on this side of the bridge for directory watches. The page
            // receives origin-relative assets or isolated routes for user/preset selections.
            let delivered = effective.map { property -> WallpaperProperty in
                let type = property.type.lowercased()
                guard type == "directory" || type == "file",
                      case .string(let raw) = property.value, !raw.isEmpty else { return property }
                let path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                var result = property
                result.value = .string("")
                guard let file = resourceURL(for: property, rawPath: path, projectRoot: project.folderURL) else {
                    return result
                }
                let grant = path.hasPrefix("/") && presetResources[property.key]?.path != path
                    ? project.libraryUserStateID : nil
                if let url = handler.registerResource(file, property: property.key, directory: type == "directory",
                                                      grantID: grant) {
                    result.value = .string(url)
                }
                return result
            }
            userPropertiesJSON = WallpaperProperties.weUserPropertiesJSON(delivered)
            // `uniqueKeysWithValues` 가 여기서는 안전하다 — 키가 구조적으로 유일하다:
            // `WallpaperProperties.parse`(:56-61)가 project.json 의 **JSON 객체**를 순회해 만들고
            // (`for (key, raw) in generalProperties`), `applying(overrides:to:)`(:146-153)는 `.map` 이라
            // 키를 1:1 보존한다. 형제 `PropertyConditionEvaluator.swift:12` 가 `uniquingKeysWith` 를
            // 쓰는 것은 그쪽이 **공개 API 로 임의 배열을 받기** 때문이고, 이 자리와는 입력이 다르다.
            // 2026-08-19 스윕에서 확인 — 같아 보이지만 같은 결함이 아니다.
            userPropertiesByKey = Dictionary(uniqueKeysWithValues: effective.map { ($0.key, $0) })
            fetchAllPropertyKeys = Array(effective.lazy
                .filter { $0.type.lowercased() == "directory" && $0.mode?.lowercased() == "fetchall"
                    && $0.key.utf8.count <= Self.maxBridgeStringBytes }
                .map(\.key).prefix(Self.maxFetchAllTargets))
            web.load(URLRequest(url: url))
            if allowsWebMedia {
                let provider = audioProviderFactory()
                provider.onFrame = { [weak self, weak web] frame in
                    guard let self, let web, self.webView === web, self.allowsWebMedia else { return }
                    let csv = frame.map { TextScriptEngine.jsNumber($0) }.joined(separator: ",")
                    web.evaluateJavaScript("if(window.__wapleAudio)window.__wapleAudio([\(csv)]);")
                }
                audioProvider = provider
            }
        case .videoFallback:
            guard let baseURL = URL(string: base) else { throw RendererError.assetMissing }
            // F576: 정상 경로(VideoRenderer)와 같은 배경별 음량을 폴터 <video> 에도 적용.
            // 감사 V06: 화면 맞춤(fitMode)도 정상 경로와 같은 설정을 object-fit 으로 전달.
            // r3-M14: 배속도 같은 소스에서 심는다 — 종전엔 이 경로만 배속 축이 통째로 빠져
            // 항상 1× 였다.
            mountedVolume = VideoSettings.volume(id: project.id)
            mountedRate = VideoSettings.rate(id: project.id)
            web.loadHTMLString(
                VideoFallbackHTML.html(forVideoFile: fileName,
                                       volume: effectiveMediaMuted ? 0 : mountedVolume,
                                       rate: mountedRate,
                                       fitMode: SceneRenderSettings.fitMode),
                baseURL: baseURL
            )
        }

        // 가림 시 정지(절전 — 씬/동영상과 동일). 창 없음(headless) → no-op.
        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main
        ) { [weak self, weak web] note in
            // `Notification` 은 Sendable 이 아니라 블록 안으로 그대로 들고 들어가면 `sending 'note'`
            // 진단이 난다. 필요한 것은 **발신 창 하나**뿐이므로 경계 밖에서 꺼내 넘긴다.
            let sender = note.object as? NSWindow
            // queue: .main 으로 등록했으므로 이 블록은 메인에서 돈다 — 그 사실을 단언으로 적는다.
            MainActor.assumeIsolated {
                guard let self, let win = web?.window, sender === win else { return }
                self.occlusionChanged(visible: win.occlusionState.contains(.visible))
            }
        }
        // 마우스 전달(WE 동작): 전역 mouseMoved(권한 불요) → 뷰 좌표 → DOM mousemove. ~30Hz 스로틀.
        if mode == .web {
            mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self, weak web] _ in
                guard let self, let web, let win = web.window else { return }
                let now = CFAbsoluteTimeGetCurrent()
                guard now - self.lastMouseForward > 1.0 / 30.0 else { return }
                self.lastMouseForward = now
                let inWindow = win.convertPoint(fromScreen: NSEvent.mouseLocation)
                let inView = web.convert(inWindow, from: nil)
                guard web.bounds.contains(inView) else { return }
                // WKWebView 는 flipped(상단 원점) — convert 결과가 이미 웹 좌표계라 재반전 금지
                // (비교: WebInputProxyView 는 non-flipped NSView 라 (1-ny) 반전이 필요).
                let x = Int(inView.x), y = Int(inView.y)
                web.evaluateJavaScript("window.__wapleMouse(\(x), \(y));")
            }
            // 바탕화면 직접 클릭 전달은 아이콘 클릭과 충돌해 혼란(실사용 피드백 2026-07-05) — 제거.
            // 입력은 조작 창(openInteractionPanel)이 담당한다.
        }
    }

    /// 조작 창: 데스크탑 WKWebView 의 라이브 미리보기(스냅샷 미러) + 실입력 프록시.
    /// 창에서의 마우스/휠/키 입력을 합성 DOM 이벤트로 데스크탑 인스턴스에 재게시 → 실시간 연동.
    public func openInteractionPanel() {
        guard supportsInteraction, let web = webView else { return }
        if let existing = interactionWindow {
            // 닫힘(windowWillClose)으로 멈춘 미러 타이머 재시작(start 는 멱등).
            (existing.contentView as? WebInputProxyView)?.start()
            existing.makeKeyAndOrderFront(nil)
            return
        }
        let proxy = WebInputProxyView(target: web)
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 540),
                           styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        // [2026-08-25] AppKit 의 `window.title` 은 자동 현지화가 없다 — AGENTS.md 의 현지화 절이
        // `NSMenuItem(title:)` 과 함께 이 자리를 콕 집어 규약으로 지정해 뒀는데 여기가 생 한국어였다.
        //
        // 이게 오래 남은 이유는 **오라클의 사각지대**였기 때문이다: `LocalizationCoverageTests` 는
        // `Sources/Waple` 만 훑었고 이 파일은 `Sources/WapleRender` 다. 같은 커밋에서 스캔 루트를
        // `Sources/` 전체로 넓히고 `.title = "…"` 대입 패턴을 추가했다.
        //
        // **[정정 r2-H17] "밖의 한국어 UI 리터럴은 이 한 건뿐" 은 자기확인이었다.** 그 도수는
        // 방금 사각지대가 드러난 **바로 그 스캐너**로 잰 것이라 순환이다 — 스캐너가 못 보는
        // 형태는 도수에도 안 잡힌다. 실제로 형제 파일 `WebInputProxyView.draw(_:)` 에
        // `NSString.draw` 로 그리는 한국어 안내 문구가 하나 더 있었고(네 패턴 전부 통과),
        // 지금은 그것도 `NSLocalizedString` 으로 감쌌다. **패턴으로 잰 도수를 "전부다" 의
        // 근거로 쓰지 마라** — 패턴이 못 보는 형태가 남는다는 사실이 이 자리의 교훈이다.
        win.title = NSLocalizedString("웹 월페이퍼 조작 (실시간 연동)",
                                      comment: "웹 월페이퍼 입력 미러 창 제목")
        win.contentView = proxy
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        interactionWindow = win
        proxy.start()
    }

    /// 조작 창 닫힘 — 12Hz 미러 타이머 정지(teardown 까지 상주하던 낭비 제거). 창은 보존(재오픈 재사용).
    /// NSWindowDelegate 도 optional @objc 요구사항이라 셀렉터를 고정한다(아래 WKNavigationDelegate 주석 참조).
    public func windowWillClose(_ notification: Notification) {
        guard let win = notification.object as? NSWindow, win === interactionWindow else { return }
        (win.contentView as? WebInputProxyView)?.stop()
    }

    private func setPausedJS(_ paused: Bool) {
        webView?.evaluateJavaScript("""
            if (window.__wapleSetPaused) {
              window.__wapleSetPaused(\(paused));
            } else {
              if (window.__wapleHardPauseController) {
                window.__wapleHardPauseController.setPaused(\(paused));
              }
              if (window.wallpaperPropertyListener &&
                  window.wallpaperPropertyListener.setPaused) {
                window.wallpaperPropertyListener.setPaused(\(paused));
              }
            }
            """) { _, error in
                if let error {
                    NSLog("%@", "[Waple] pause injection failed: \(error)")
                }
            }
    }

    // MARK: - 재생정책 음량면 (stage 3①·③)

    /// 페이지의 `<video>`/`<audio>` 를 전부 음소거하고, **나중에 생기는 것까지** 따라가게 한다.
    ///
    /// `volume` 이 아니라 `muted` 를 쓴다 — 사용자 음량은 페이지가 들고 있고(폴백 HTML 의
    /// `volumeScript`, 웹 벽지의 자체 설정), 정책이 그 값을 덮으면 음소거를 풀 때 되돌릴 원본이
    /// 없다. `muted` 는 그 위에 겹치는 별개 비트라 정확히 우리가 원하는 층이다.
    ///
    /// **음소거를 풀 때 `muted = false` 를 그냥 쓰면 안 된다.** 폴백 HTML 은 사용자 음량이 0 이면
    /// `<video muted>` 로 심는데(그 파일의 `mutedAttr`), 정책 해제가 그 비트를 지우면 사용자가
    /// **음소거해 둔 배경이 최대 음량으로 소리를 낸다**(`<video>` 의 `volume` 기본값은 1 이다).
    /// 그래서 요소마다 정책 이전 값을 `__wapleWasMuted` 에 적어 두고 해제할 때 **그 값으로
    /// 되돌린다** — 우리가 켠 음소거만 우리가 끈다. 정책이 켜져 있는 동안 생긴 요소도 같은
    /// 규칙을 타므로(생성 시점의 저작 값이 기록된다) 해제가 손실 없이 되돌아간다.
    ///
    static func muteJS(_ muted: Bool) -> String {
        "window.__wapleSetAudioMuted?.(\(muted));"
    }

    private func setMutedJS(_ muted: Bool) {
        webView?.evaluateJavaScript(Self.muteJS(muted)) { _, error in
            if let error {
                NSLog("%@", "[Waple] mute injection failed: \(error)")
            }
        }
    }

    /// 정책 음소거. 렌더 루프는 건드리지 않는다 — 음소거는 정지가 아니다(프로토콜 주석).
    public func setPolicyMuted(_ muted: Bool) {
        policyMuted = muted
        setMutedJS(effectiveMediaMuted)
    }

    public func setAudioOutputEnabled(_ enabled: Bool) {
        audioOutputEnabled = enabled
        setMutedJS(effectiveMediaMuted)
        if mode == .videoFallback { applyLiveMediaSettings(volume: mountedVolume, rate: mountedRate) }
    }

    // MARK: - F820 라이브 반영 (r2-H8 · r3-M14)

    /// 사용자 음량/배속 변경을 **마운트된 페이지에 그대로** 먹인다.
    ///
    /// 종전 `AppDelegate.applyLiveVideoSettings` 는 `renderers.compactMap { $0 as? VideoRenderer }`
    /// 로 걸러서 이 클래스에 **한 번도 닿지 않았다**. ffmpeg 이 없고 배경이 webm/mkv 면
    /// `RendererFactory` 가 `WebRenderer(mode: .videoFallback)` 를 돌려주는데, 그 페이지의 음량은
    /// 마운트 시점 HTML 에 구워지므로 하단 바에서 음량을 바꿔도 **체크마크만 옮겨가고 소리는
    /// 그대로**였다. 배속은 그 위에 아예 심긴 적조차 없었다(r3-M14).
    ///
    /// 일반 웹은 페이지가 자체적으로 음량과 속도를 관리한다.
    public func applyLiveMediaSettings(volume: Float, rate: Float) {
        guard mode == .videoFallback, let webView else { return }
        mountedVolume = max(0, min(1, volume))
        mountedRate = max(VideoSettings.minRate, min(VideoSettings.maxRate, rate))
        webView.evaluateJavaScript(
            Self.liveMediaJS(volume: mountedVolume, rate: mountedRate, policyMuted: effectiveMediaMuted)
        ) { _, error in
            if let error {
                NSLog("%@", "[Waple] live media settings injection failed: \(error)")
            }
        }
    }

    /// 라이브 반영 주입문 — **순수**라 WKWebView 없이 오라클을 쓸 수 있다(`muteJS` 와 같은 형태).
    ///
    /// **정책 음소거 중에는 `muted` 를 건드리지 않는다.** `muteJS` 가 요소마다 정책 이전 값을
    /// `__wapleWasMuted` 에 적어 두고 해제할 때 그 값으로 되돌리기 때문이다. 여기서 `muted` 를
    /// 직접 쓰면 두 층이 같은 비트를 다투게 되고, 정책 해제가 **옛** 사용자 의도를 복원해
    /// 방금 올린 음량이 조용히 사라진다. 그래서 정책이 켜져 있으면 새 사용자 의도를
    /// `__wapleWasMuted` 쪽에 적는다 — 해제 시 그 값이 살아난다.
    ///
    /// `defaultPlaybackRate` 를 함께 세우는 이유는 `VideoFallbackHTML` 의 watchdog 과 같다:
    /// `onerror` 의 `src` 재설정이 `playbackRate` 를 기본값으로 되돌린다.
    static func liveMediaJS(volume: Float, rate: Float, policyMuted: Bool) -> String {
        let v = String(format: "%.3f", max(0, min(1, volume)))
        let r = String(format: "%.3f", max(VideoSettings.minRate, min(VideoSettings.maxRate, rate)))
        let wantsMute = volume <= 0 ? "true" : "false"
        let muteBranch = policyMuted
            ? "el.__wapleWasMuted = \(wantsMute); el.muted = true;"
            : "el.__wapleWasMuted = undefined; el.muted = \(wantsMute);"
        return """
        (function () {
          var els = document.querySelectorAll('video, audio');
          for (var i = 0; i < els.length; i += 1) {
            var el = els[i];
            try {
              el.volume = \(v);
              el.defaultPlaybackRate = \(r);
              el.playbackRate = \(r);
              \(muteBranch)
            } catch (e) {}
          }
        })();
        """
    }

    /// Output is independent of permission to *receive* system audio. The document reports changes
    /// in active media tracks and measured Web Audio output. Empty pages and muted videos stay quiet.
    public var isPlayingAudio: Bool {
        guard webView != nil, !isEffectivelyPaused, !effectiveMediaMuted else { return false }
        return !audibleFrames.isEmpty && (mode != .videoFallback || mountedVolume > 0)
    }

    private func synchronizeEffectivePause(forceJavaScript: Bool = false) {
        let effective = isEffectivelyPaused
        let changed = effectivePauseApplied != effective
        effectivePauseApplied = effective
        if changed || forceJavaScript {
            setPausedJS(effective)
        }

        if effective || !allowsWebMedia || !hasAudioListener {
            audioProvider?.stop()
        } else {
            audioProvider?.start()
        }
        if effective || !allowsWebMedia {
            mediaPoller?.stop()
        } else {
            mediaPoller?.start()
        }
    }

    // MARK: - WKNavigationDelegate — witness 자격이 계약이다(아래 사고 이력을 읽고 지울 것)
    //
    // ⚠️ **[정정 2026-08-25] 이 머리말이 아래 결론과 정반대였다.**
    // 종전 제목과 첫 문장은 "이 파일의 델리게이트 메서드는 셀렉터를 명시로 고정한다" 였는데,
    // **이 파일에 `@objc` 속성 선언은 한 건도 없다**(`grep -c '@objc'` 의 6건은 전부 주석 안이다).
    // 셀렉터 고정은 시도했다가 **컴파일 실패로 폐기**한 우회이고(:341-343 에 run 번호와 함께 기록),
    // 실제 방어는 그 아래 :351 의 **async 요구사항 `webView(_:decidePolicyFor:)` 구현**이다.
    //
    // 이 어긋남이 위험한 이유는 방향이 나쁜 쪽이기 때문이다 — 머리말만 읽은 사람이
    //   ① 없는 `@objc` 를 "복원" 하려 들면 폐기된 우회를 다시 밟고(컴파일 실패),
    //   ② 더 나쁘게는 async 구현을 완료핸들러 형태로 되돌리면 **witness 자격을 잃어 보안 게이트가
    //      무음으로 죽는다**(아래 실측 그대로).
    // 그래서 제목을 실제 계약(witness 자격)으로 바꾼다. 아래 이력은 그대로 둔다.
    //
    // [2026-08-19] 근거(추정 아님, CI 실측):
    // `-strict-concurrency=complete` 만 추가한 커밋 ead3d1d(CI run 32214982769)에서 소스 변경이 하나도
    // 없는 WebRendererSecurityTests 두 건이 debug·release 양쪽에서 실패했다 —
    //   · testWebRendererBlocksExternalTopFrameNavigation: web.url.host 가 "evil"(차단 실패, 커밋됨)
    //   · testWebRendererBlocksSubframeNavigationToDisallowedHost: iframe href 읽기 nil(교차출처 = 커밋됨)
    // 둘 다 "decisionHandler(.cancel) 이 아예 호출되지 않았다"는 뜻이다. 정책 코드 자체는 무변경이다.
    //
    // WKNavigationDelegate 의 요구사항은 전부 **optional @objc** 라 런타임에 respondsToSelector: 로
    // 조회된다. 구현이 요구사항의 witness 자격을 잃으면 암묵 @objc 노출과 함께 **셀렉터가 사라지고**,
    // WebKit 은 그냥 "구현 안 함"으로 보고 기본값(.allow)으로 진행한다 — 컴파일 에러도, 런타임 로그도
    // 없이 **보안 게이트가 조용히 꺼진다**. 최신 SDK 의 decisionHandler 블록에는 동시성 어노테이션이
    // 붙어 있어 엄격 동시성이 켜지면 우리 쪽 `(WKNavigationActionPolicy) -> Void` 와의 불일치가 더 이상
    // 관용되지 않는 것으로 보인다(툴체인이 없어 진단 로그로 최종 확인은 못 했다).
    //
    // 같은 런에서 **블록 인자가 없는** didFinish/didCommit 은 정상 동작했다(WebPropertyDeliveryTests 통과
    // = didFinish 가 __wapleApplyProps 를 실제로 호출했다). 즉 관측된 위험은 완료 핸들러(블록) 인자를
    // 가진 optional 델리게이트 메서드에 국한된다. 그래도 나머지도 같이 고정한다 — 언어 모드를 .v6 로
    // 올릴 때 관용 폭이 또 줄어들 수 있고, 이 실패 양식은 **테스트가 있어야만** 보이기 때문이다.
    //
    // 셀렉터를 명시하면 witness 매칭 성공 여부와 무관하게 ObjC 진입점이 보장된다. 반대로 witness 가
    // 여전히 성립하는 메서드는 셀렉터가 틀리면 컴파일 에러가 나므로(요구사항 셀렉터와 불일치) 오타는
    // 조용히 지나가지 않는다. **이 어노테이션을 지우려면 위 두 테스트를 반드시 돌려라.**
    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView, Self.isAllowedTopFrameURL(webView.url) else { return }
        // An HTML wrapper can finish while its movie is undecodable. It reports loadeddata separately.
        if mode == .web { preparation.ready() }
        guard webView === self.webView else { return }
        synchronizeEffectivePause(forceJavaScript: isEffectivelyPaused)
        // The frame scripts are installed at document start. Synchronize policy changes made during load.
        setMutedJS(effectiveMediaMuted)
        if mode == .videoFallback { applyLiveMediaSettings(volume: mountedVolume, rate: mountedRate) }
        // didFinish 는 모든 허용 main-frame 내비게이션마다 발생한다. WE 는 문서가 다시 로드될 때도
        // 저장된 사용자 속성을 다시 전달하므로 JSON 을 소비하지 않는다.
        guard let json = userPropertiesJSON else { return }
        // 브리지 pending/flush 경유 — 리스너가 나중에 등록돼도 세터 훅이 전달(WE 의미론).
        let js = "window.__wapleApplyProps(\(json), { fps: 30 });"
        webView.evaluateJavaScript(js) { _, error in
            if let error { NSLog("%@", "[Waple] property injection failed: \(error)") }
        }
        deliverFetchAllDirectories()
        startDirectoryWatcher()
    }

    /// F572: 문서가 실제로 교철되면(커밋) 이전 문서의 audioListen/mediaListen 등록은 JS 월드와
    /// 함께 소멸한다 — 리셋하지 않으면 새 문서인데도 캡처+FFT+미디어 폴섹이 pause/teardown 까지
    /// 계속 소모. didFinish 가 아니라 didCommit 에서 리셋하는 이유: (1) 초기 로드는 커밋 후에야
    /// 스크립트가 실행돼 리스너 등록 메시지가 리셋 뒤에 도착하고(didFinish 리셋은 등록을 지움),
    /// (2) 프래그먼트/pushState 같은 동일 문서 납비게이션은 JS 월드가 유지되며 didCommit 이
    /// 발생하지 않는다(리셋하면 살아 있는 문서의 등록이 고립된다).
    public func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard webView === self.webView, Self.isAllowedTopFrameURL(webView.url) else { return }
        documentGeneration &+= 1
        audibleFrames.removeAll()
        pendingFetchAll = false
        directoryWatchTimer?.invalidate(); directoryWatchTimer = nil
        directorySnapshots.removeAll()
        directoryShuffleBags.removeAll(); directoryLastRandomFile.removeAll()
        // 소비자가 있을 때만 동기화 — 미등록 문서(초기 로드 등)에서의 무조건 동기화는
        // 프로바이더에 불필요한 stop 을 추가할 뿐 아무 효과도 없다.
        let hadConsumers = hasAudioListener || mediaPoller != nil
        hasAudioListener = false
        mediaPoller?.stop()
        mediaPoller = nil
        if hadConsumers {
            synchronizeEffectivePause()
        }
    }

    // MARK: - 내비게이션 실패 (r3-M38)

    /// 커밋 **전** 실패(스킴 핸들러가 자산을 못 내줌·로드 거부 등).
    /// 형제 `VideoRenderer` 는 재생/변환 실패마다 `NSLog` + `lastError` + 알림을 남기는데
    /// 이 클래스만 `didFail*` 구현이 0건이라, WebKit 이 실패하면 **검은 화면 + 무표시** 였다.
    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                        withError error: Error) {
        guard webView === self.webView else { return }
        recordNavigationFailure(error, phase: "provisional")
    }

    /// 커밋 **후** 실패(문서 로드 중단).
    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard webView === self.webView else { return }
        recordNavigationFailure(error, phase: "navigation")
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === self.webView else { return }
        recordNavigationFailure(URLError(.cannotLoadFromNetwork), phase: "web content process")
    }

    // A custom scheme may return a main-document 404 followed by didFinish. Reject the response
    // before accepting the empty error page. Missing subresources do not fail an otherwise valid page.
    public func webView(_ webView: WKWebView,
                        decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard webView === self.webView else { return .cancel }
        if navigationResponse.isForMainFrame, let response = navigationResponse.response as? HTTPURLResponse,
           !(200..<400).contains(response.statusCode) {
            recordNavigationFailure(URLError(.badServerResponse), phase: "HTTP \(response.statusCode)")
            return .cancel
        }
        return .allow
    }

    /// 실패 기록 + 표면화 한 자리.
    ///
    /// **취소는 실패가 아니다.** `teardown()`·재마운트·`loadHTMLString` 재호출은 진행 중이던
    /// 내비게이션을 `NSURLErrorCancelled(-999)` 로 끝낸다 — 정상 교체마다 배너가 뜨면 알림
    /// 채널이 못 쓰게 된다. 그 코드만 걸러 로그로도 남기지 않는다.
    ///
    /// **자동 재시도는 하지 않는다.** 이 경로의 흔한 원인(자산 없음·경로 봉쇄 위반)은 결정적이라
    /// 재로드가 같은 실패를 무한 반복한다. 페이지 내부의 미디어 오류는 `VideoFallbackHTML` 의
    /// watchdog(`onerror` → `src` 재설정)이 이미 따로 덮는다.
    private func recordNavigationFailure(_ error: Error, phase: String) {
        let ns = error as NSError
        guard !(ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled) else { return }
        lastError = error
        audibleFrames.removeAll()
        guard preparation.fail(error) else { return }
        NSLog("%@", "[Waple] web wallpaper \(phase) failed: \(error)")
        NotificationCenter.default.post(name: .wapleWebWallpaperFailed, object: nil,
                                        userInfo: ["error": error])
    }

    /// 톱/서브프레임 내비게이션 게이트.
    ///
    /// **async 형태로 구현한다 — 완료핸들러 형태로 되돌리지 마라.**
    ///
    /// 완료핸들러형 `webView(_:decidePolicyFor:decisionHandler:)` 는 엄격 동시성 아래서
    /// 요구사항과 시그니처가 어긋난다(SDK 가 클로저에 붙인 동시성 애너테이션 때문).
    /// 어긋나면 optional @objc 요구사항의 **witness 자격**을 잃고 → 암묵적 @objc 상실 →
    /// 셀렉터 상실 → respondsToSelector: 가 NO → WebKit 이 기본값 .allow 로 진행한다.
    /// 컴파일 오류 없이 경고 한 줄만 남고 게이트는 무음으로 죽는다.
    ///   warning: ... nearly matches optional requirement ... of protocol 'WKNavigationDelegate'
    /// 실측 CI run 32214982769 에서 게이트가 통째로 무력화됐다.
    ///
    /// 앞서 두 가지 우회를 시도했고 둘 다 실패했다. 기록해 둔다:
    ///  · `@objc(webView:decidePolicyForNavigationAction:decisionHandler:)` 로 셀렉터 고정 →
    ///    SDK 가 같은 셀렉터를 async 요구사항으로도 노출하므로 충돌해 **컴파일 실패**
    ///    (run 32217958771: "conflicts with optional requirement method 'webView(_:decidePolicyFor:)'").
    ///  · `@preconcurrency import WebKit` → 경고가 그대로 남아 witness 미복원(run 32218275170).
    ///
    /// 그 실패한 시도가 정답을 알려줬다: SDK 에 async 요구사항 `webView(_:decidePolicyFor:)` 가
    /// 실재한다. 클로저 애너테이션을 추측해 맞추는 대신 그쪽을 구현한다 — 이름이 달라
    /// 모호성이 없고, WebKit 이 결과를 기다리므로 차단 의미도 그대로다.
    ///
    /// WebRendererSecurityTests 의 두 건이 이 계약의 감시자다.
    public func webView(_ webView: WKWebView,
                        decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        if navigationAction.targetFrame?.isMainFrame != false {
            guard Self.isAllowedTopFrameURL(navigationAction.request.url) else { return .cancel }
        } else {
            // 서브프레임(iframe 등) — 메인프레임만 게이팅하면 <iframe src="https://…"> 로 원격 콘텐츠가
            // 무검증 로드된다(egress/IP 유출, 감사 S1). 로컬(에셋/about:blank/data:)만 허용.
            // F571: 이 게이트는 내비게이션(메인+서브프레임)만 다룬다. <img>/<script>/fetch 등
            // 서브리소스의 원격 로드는 WE 호환(WE 자체가 네트워크 허용)을 위해 열어 두는 의도된
            // 범위 — 전면 차단은 원격 리소스를 쓰는 WE 웹 월페이퍼를 깨므로 수용 한계로 문서화.
            guard Self.isAllowedSubframeURL(navigationAction.request.url) else { return .cancel }
        }
        return .allow
    }

    public func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard controller === webView?.configuration.userContentController,
              Self.isAllowedBridgeMessage(message, topURL: webView?.url) else { return }
        guard let dict = message.body as? [String: Any], let type = dict["type"] as? String else { return }
        if type == "audioOutput", let id = dict["frame"] as? String, id.utf8.count <= 96,
           let active = dict["active"] as? Bool {
            if active && audibleFrames.count < 128 { audibleFrames.insert(id) }
            else if !active { audibleFrames.remove(id) }
        } else if type == "videoReady", mode == .videoFallback, message.frameInfo.isMainFrame {
            preparation.ready()
        } else if type == "videoFailed", mode == .videoFallback, message.frameInfo.isMainFrame {
            recordNavigationFailure(RendererError.unsupportedCodec, phase: "video decode")
        } else if type == "videoEnded", mode == .videoFallback, message.frameInfo.isMainFrame {
            onVideoEnded?()
        } else if type == "audioListen", allowsWebMedia {
            hasAudioListener = true
            synchronizeEffectivePause()
        } else if type == "audioUnlisten" {
            hasAudioListener = false
            synchronizeEffectivePause()
        } else if type == "mediaListen", allowsWebMedia {
            startMediaPolling()
            synchronizeEffectivePause()
        } else if type == "randomFile",
                  let name = dict["name"] as? String,
                  let requestID = dict["requestId"] as? String,
                  // F840: 길이 검증(종전엔 String 인지만 봤다). 메가바이트급 문자열이 그대로
                  // 프로퍼티 조회 키·JS 리터럴 인코딩을 타는 것을 막는다.
                  name.utf8.count <= Self.maxBridgeStringBytes,
                  requestID.utf8.count <= Self.maxBridgeStringBytes {
            switch randomFileTarget(forProperty: name) {
            case .file(let path):
                deliverRandomFileResponse(requestID: requestID, propertyName: name, filePath: path)
            case .directory(let directoryURL):
                if let path = takeDirectoryShuffleFile(propertyName: name) {
                    deliverRandomFileResponse(requestID: requestID, propertyName: name, filePath: path)
                    return
                }
                // F840: 인-플라이트 상한 — 초과분은 워크를 띄우지 않고 빈 응답(콜백 계약은 지킨다).
                guard inFlightDirectoryWalks < Self.maxInFlightDirectoryWalks else {
                    deliverRandomFileResponse(requestID: requestID, propertyName: name, filePath: "")
                    return
                }
                inFlightDirectoryWalks += 1
                // F573: 디렉터리 재귀 열거+stat 은 파일 수만큼 I/O — 메인 프리즈 방지를 위해
                // 백그라운드에서 해석. 응답은 requestId 매칭이라 비동기 전달이 안전하다.
                // 안쪽 클로저도 **자기 캡처 목록으로** self 를 다시 약참조한다. 바깥
                // `[weak self]` 가 만드는 것은 `weak var self` 라, 안쪽 @Sendable 클로저가 그것을
                // 그대로 참조하면 "reference to captured var 'self' in concurrently-executing
                // code"(Swift 6 언어 모드에서 **에러**)가 된다. 재캡처는 동치다 — 바깥 약참조를
                // 읽어 새 약참조를 만드는 시점이 안쪽 클로저 **생성 시점**(백그라운드 워크 완료
                // 직후)일 뿐, 어느 쪽이든 메인 홉에서 읽는 값은 "그때 살아 있으면 객체, 죽었으면
                // nil" 로 같다. self 는 재대입되지 않으므로 상자를 공유할 이유가 없다.
                // 강참조 승격(`guard let strong = self` 후 캡처)은 쓰지 않는다 — 그건 수명을
                // 메인 홉 하나만큼 늘려 deinit/teardown 시점을 바꾸는 **동작 변경**이다.
                // inFlightDirectoryWalks 정합: 두 형태 모두 self 가 살아 있을 때만 감소하고,
                // 죽었으면 카운터를 가진 객체 자체가 사라지므로 관측 차이가 없다.
                let generation = documentGeneration
                let walk = directoryWalker
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    let files = walk(directoryURL, Self.maxEnumeratedEntries).files.map {
                        $0.resolvingSymlinksInPath().path
                    }
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.finishDirectoryWalk(generation: generation) else { return }
                        self.refillDirectoryShuffle(propertyName: name, files: files)
                        let path = self.takeDirectoryShuffleFile(propertyName: name) ?? ""
                        self.deliverRandomFileResponse(requestID: requestID, propertyName: name,
                                                       filePath: path)
                    }
                }
            case nil:
                deliverRandomFileResponse(requestID: requestID, propertyName: name, filePath: "")
            }
        }
    }

    static func isAllowedTopFrameURL(_ url: URL?) -> Bool {
        guard let url else { return false }
        if url.scheme == "about", url.absoluteString == "about:blank" { return true }
        return url.scheme == WallpaperSchemeHandler.scheme && url.host == WallpaperSchemeHandler.host
    }

    /// 서브프레임 게이트: 톱프레임 허용목록 + data: (인라인, 원격 fetch 없이 자체완결).
    /// http(s)/ws(s) 등 그 외 스킴은 전부 차단(허용목록 방식 — 미지 스킴을 기본 거부).
    static func isAllowedSubframeURL(_ url: URL?) -> Bool {
        guard let url else { return false }
        if url.scheme == "data" { return true }
        return isAllowedTopFrameURL(url)
    }

    private static func isAllowedBridgeMessage(_ message: WKScriptMessage, topURL: URL?) -> Bool {
        if isAllowedAssetURL(message.frameInfo.request.url) { return true }
        return message.frameInfo.isMainFrame && isAllowedTopFrameURL(topURL)
    }

    private static func isAllowedAssetURL(_ url: URL?) -> Bool {
        guard let url else { return false }
        return url.scheme == WallpaperSchemeHandler.scheme && url.host == WallpaperSchemeHandler.host
    }

    /// randomFile 대상 해석 결과. directory 는 재귀 열거가 필요해 호출부에서 백그라운드로 본낸다(F573).
    private enum RandomFileTarget {
        case file(String)       // 단일 파일 — 즉시 응답 가능
        case directory(URL)     // 재귀 열거 필요
    }

    private func randomFileTarget(forProperty name: String) -> RandomFileTarget? {
        guard let root = projectRootURL,
              let property = userPropertiesByKey[name],
              case .string(let rawPath) = property.value else { return nil }
        let type = property.type.lowercased()
        guard type == "directory" || type == "file" else { return nil }
        let path = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return nil }

        if type == "file" {
            guard let fileURL = resourceURL(for: property, rawPath: path, projectRoot: root),
                  Self.isRegularFile(fileURL, containedIn: path.hasPrefix("/") ? nil : root) else { return nil }
            return .file(fileURL.resolvingSymlinksInPath().path)
        }

        guard let directoryURL = resourceURL(for: property, rawPath: path, projectRoot: root),
              isDirectory(directoryURL, containedIn: path.hasPrefix("/") ? nil : root) else { return nil }
        return .directory(directoryURL)
    }

    private func startDirectoryWatcher() {
        guard directoryWatchTimer == nil, !fetchAllPropertyKeys.isEmpty else { return }
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.webView != nil, !self.isEffectivelyPaused else { return }
                self.deliverFetchAllDirectories()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        directoryWatchTimer = timer
    }

    private func refillDirectoryShuffle(propertyName: String, files: [String]) {
        if directoryShuffleBags[propertyName] == nil, directoryShuffleBags.count >= Self.maxCachedRandomDirectories {
            directoryShuffleBags.removeAll()
            directoryLastRandomFile.removeAll()
        }
        var bag = Array(Set(files)).shuffled()
        if bag.count > 1, bag.last == directoryLastRandomFile[propertyName] { bag.swapAt(0, bag.count - 1) }
        directoryShuffleBags[propertyName] = bag
    }

    private func takeDirectoryShuffleFile(propertyName: String) -> String? {
        guard var bag = directoryShuffleBags[propertyName], !bag.isEmpty else { return nil }
        let value = bag.removeLast()
        directoryShuffleBags[propertyName] = bag
        directoryLastRandomFile[propertyName] = value
        return value
    }

    private func deliverFetchAllDirectories() {
        // 프로퍼티 필터+경로 검증(단일 stat)은 메인 상태(userPropertiesByKey/projectRootURL)를
        // 읽으므로 여기서 스냅섯하고, 재귀 열거만 백그라운드로 본낸다.
        var targets: [(key: String, directoryURL: URL)] = []
        for key in fetchAllPropertyKeys {
            guard let property = userPropertiesByKey[key],
                  let directoryURL = fetchAllDirectoryURL(for: property) else { continue }
            targets.append((key, directoryURL))
        }
        guard !targets.isEmpty else { return }
        guard fetchAllWalkGeneration != documentGeneration else { pendingFetchAll = true; return }
        // F840: didFinish 마다 자동 실행되므로 페이지가 location.reload 로 반복 유발할 수 있다 —
        // randomFile 과 같은 인-플라이트 상한을 공유한다(초과 시 이번 didFinish 분은 건너뛴다).
        guard inFlightDirectoryWalks < Self.maxInFlightDirectoryWalks else {
            pendingFetchAll = true
            return
        }
        pendingFetchAll = false
        inFlightDirectoryWalks += 1
        // F573: 재귀 열거+stat 은 파일 수만큼 I/O — 메인 프리즈 방지를 위해 백그라운드에서 해석 후
        // 메인으로 복귀해 전달하되, 작업이 시작된 문서 세대가 바뀌었으면 결과를 버린다.
        // 캡처는 불변 스냅샷으로 넘긴다 — @Sendable 클로저가 가변 var 를 참조하면 Swift 6 에선 에러다.
        // 값 타입 배열이라 복사는 참조 하나(의미 변화 없음).
        let snapshot = targets
        let generation = documentGeneration
        fetchAllWalkGeneration = generation
        let walk = directoryWalker
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var entriesLeft = Self.maxEnumeratedEntries
            var bytesLeft = Self.maxFetchAllResultBytes
            var byDirectory: [URL: [String: DirectoryFileStamp]] = [:]
            var results: [(String, [String: DirectoryFileStamp])] = []
            for target in snapshot {
                guard bytesLeft > 0 else { break }
                let directory = target.directoryURL.resolvingSymlinksInPath().standardizedFileURL
                if byDirectory[directory] == nil, entriesLeft > 0 {
                    let walkResult = walk(target.directoryURL, entriesLeft)
                    entriesLeft -= walkResult.visited
                    var files: [String: DirectoryFileStamp] = [:]
                    for url in walkResult.files {
                        let file = url.resolvingSymlinksInPath()
                        let attributes = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                        files[file.path] = DirectoryFileStamp(size: attributes?.fileSize ?? 0,
                            modified: attributes?.contentModificationDate?.timeIntervalSince1970 ?? 0)
                    }
                    byDirectory[directory] = files
                }
                guard let files = byDirectory[directory] else { continue }
                var deliverable: [String: DirectoryFileStamp] = [:]
                for path in files.keys.sorted() {
                    // Include the worst-case JSON string escaping and array punctuation.
                    let cost = path.utf8.count * 6 + 3
                    guard cost <= bytesLeft else { break }
                    bytesLeft -= cost
                    deliverable[path] = files[path]
                }
                results.append((target.key, deliverable))
            }
            let resolved = results
            // 위 randomFile 경로와 같은 이유로 안쪽에서 재캡처한다(근거는 그 주석 참조).
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.fetchAllWalkGeneration == generation { self.fetchAllWalkGeneration = nil }
                guard self.finishDirectoryWalk(generation: generation) else { return }
                for (key, files) in resolved {
                    let firstDelivery = self.directorySnapshots[key] == nil
                    let previous = self.directorySnapshots[key] ?? [:]
                    let changed = files.keys.filter { previous[$0] != files[$0] }.sorted()
                    let removed = previous.keys.filter { files[$0] == nil }.sorted()
                    self.directorySnapshots[key] = files
                    if firstDelivery || !changed.isEmpty { self.deliverDirectoryFilesAddedOrChanged(propertyName: key, files: changed) }
                    if !removed.isEmpty { self.deliverDirectoryFilesRemoved(propertyName: key, files: removed) }
                }
            }
        }
    }

    private func finishDirectoryWalk(generation: UInt64) -> Bool {
        inFlightDirectoryWalks -= 1
        // 이전 문서의 실제 작업도 상한에 포함하고, 자리가 나면 대기 중인 새 문서 fetchall을 실행한다.
        if pendingFetchAll { deliverFetchAllDirectories() }
        return generation == documentGeneration
    }

    private func fetchAllDirectoryURL(for property: WallpaperProperty) -> URL? {
        guard let root = projectRootURL,
              case .string(let rawPath) = property.value else { return nil }
        let path = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty,
              let directoryURL = resourceURL(for: property, rawPath: path, projectRoot: root),
              isDirectory(directoryURL, containedIn: path.hasPrefix("/") ? nil : root) else { return nil }
        return directoryURL
    }

    /// F573: 인스턴스 상태 없는 재귀 열거+stat — 백그라운드 큐에서 실행한다.
    nonisolated private static func regularFiles(in directoryURL: URL, visitLimit: Int) -> (files: [URL], visited: Int) {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]
        guard let enumerator = FileManager.default.enumerator(
            at: directoryURL,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else { return ([], 0) }

        var candidates: [URL] = []
        var visited = 0
        while visited < visitLimit, let url = enumerator.nextObject() as? URL {
            visited += 1
            if isRegularFile(url, containedIn: directoryURL) {
                candidates.append(url)
            }
        }
        return (candidates.sorted { $0.path < $1.path }, visited)
    }

    private func resourceURL(for property: WallpaperProperty, rawPath: String, projectRoot: URL) -> URL? {
        if rawPath.hasPrefix("/") {
            guard !rawPath.contains("\0") else { return nil }
            if let grant = userSelectedResourceOverrides[property.key] {
                let selected = URL(fileURLWithPath: rawPath).resolvingSymlinksInPath().standardizedFileURL
                if grant == selected.path { return selected }
            }
            if presetResources[property.key]?.path == rawPath { return presetResources[property.key] }
            return nil
        }
        return WallpaperPathSecurity.containedFileURL(rawPath, root: projectRoot)
    }

    private func isDirectory(_ url: URL, containedIn root: URL?) -> Bool {
        var isDirectory = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return false }
        guard let root else { return true }
        let realRoot = root.resolvingSymlinksInPath().standardizedFileURL
        let realURL = url.resolvingSymlinksInPath().standardizedFileURL
        return WallpaperPathSecurity.contains(realURL, in: realRoot)
    }

    /// nonisolated: regularFiles(백그라운드)가 엔트리마다 호출한다 — 인스턴스 상태 무접근(위 주석 참조).
    nonisolated private static func isRegularFile(_ url: URL, containedIn root: URL?) -> Bool {
        let realURL = url.resolvingSymlinksInPath().standardizedFileURL
        guard (try? realURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return false }
        guard let root else { return true }
        let realRoot = root.resolvingSymlinksInPath().standardizedFileURL
        return WallpaperPathSecurity.contains(realURL, in: realRoot)
    }

    private func deliverRandomFileResponse(requestID: String, propertyName: String, filePath: String) {
        let url = assetHandler?.assetURL(filePath: filePath, property: propertyName) ?? ""
        let js = "window.__wapleRandomFileResponse && window.__wapleRandomFileResponse(\(Self.jsStringLiteral(requestID)), \(Self.jsStringLiteral(propertyName)), \(Self.jsStringLiteral(url)));"
        webView?.evaluateJavaScript(js) { _, error in
            if let error { NSLog("%@", "[Waple] random file callback failed: \(error)") }
        }
    }

    private func deliverDirectoryFilesAddedOrChanged(propertyName: String, files: [String]) {
        let files = files.compactMap { assetHandler?.assetURL(filePath: $0, property: propertyName) }
        let js = "window.__wapleDirectoryFilesAddedOrChanged && window.__wapleDirectoryFilesAddedOrChanged(\(Self.jsStringLiteral(propertyName)), \(Self.jsArrayLiteral(files)));"
        webView?.evaluateJavaScript(js) { _, error in
            if let error { NSLog("%@", "[Waple] directory fetchall callback failed: \(error)") }
        }
    }

    private func deliverDirectoryFilesRemoved(propertyName: String, files: [String]) {
        let files = files.compactMap { assetHandler?.assetURL(filePath: $0, property: propertyName) }
        let js = "window.__wapleDirectoryFilesRemoved && window.__wapleDirectoryFilesRemoved(\(Self.jsStringLiteral(propertyName)), \(Self.jsArrayLiteral(files)));"
        webView?.evaluateJavaScript(js) { _, error in
            if let error { NSLog("%@", "[Waple] directory removal callback failed: \(error)") }
        }
    }

    private static func jsStringLiteral(_ value: String) -> String {
        guard let data = try? JSONEncoder().encode(value),
              let string = String(data: data, encoding: .utf8) else { return "\"\"" }
        return string
    }

    private static func jsArrayLiteral(_ value: [String]) -> String {
        guard let data = try? JSONEncoder().encode(value),
              let string = String(data: data, encoding: .utf8) else { return "[]" }
        return string
    }

    // MARK: - 미디어 연동(페이지가 wallpaperRegisterMedia* 를 등록한 경우에만 폴링)

    /// 테스트 주입용. nil 이면 AppleScript(Music/Spotify) 프로바이더.
    public var nowPlayingProvider: NowPlayingProvider?
    private var mediaPoller: MediaPoller?

    private func startMediaPolling() {
        guard allowsWebMedia, mediaPoller == nil else { return }
        // 5초 간격(MediaPoller): AppleScript 비용(수십 ms)과 체감 실시간성의 균형. 타임라인은 틱마다 배달.
        let poller = MediaPoller(provider: nowPlayingProvider ?? AppleScriptNowPlayingProvider())
        // weak self — poller 콜백이 self 를 소유하면 self→poller→콜백 순환(teardown 전 누수).
        let js: (String, String) -> Void = { [weak self, weak web = webView] kind, obj in
            guard let self, let web, self.webView === web, self.allowsWebMedia else { return }
            web.evaluateJavaScript("window.__wapleMedia && window.__wapleMedia('\(kind)', \(obj));",
                                   completionHandler: nil)
        }
        func q(_ s: String) -> String {
            (try? String(data: JSONEncoder().encode(s), encoding: .utf8) ?? "\"\"") ?? "\"\""
        }
        poller.onPlayback = { info in
            js("status", "{ state: \(info.state.rawValue) }")
            js("playback", "{ state: \(info.state.rawValue) }")
        }
        poller.onProperties = { info in
            js("properties", info.propertiesJSON)
        }
        poller.onTimeline = { info in
            js("timeline", info.timelineJSON)
        }
        // 썸네일(웹 규약 — 실물 3639973107 소비): thumbnail = dataURL 문자열, 색은 "#RRGGBB".
        // 아트워크 실패 시 poller 가 이벤트 자체를 생략(graceful).
        poller.onThumbnail = { _, artwork in
            guard let p = ArtworkColors.palette(imageData: artwork) else { return }
            let mime = artwork.starts(with: [0x89, 0x50]) ? "image/png" : "image/jpeg"
            let dataURL = "data:\(mime);base64,\(artwork.base64EncodedString())"
            let hx = ArtworkColors.hexString
            js("thumbnail", """
                { thumbnail: \(q(dataURL)), primaryColor: \(q(hx(p.primary))), \
                secondaryColor: \(q(hx(p.secondary))), tertiaryColor: \(q(hx(p.tertiary))), \
                textColor: \(q(hx(p.textColor))), highContrastColor: \(q(hx(p.highContrast))), hasThumbnail: true }
                """)
        }
        mediaPoller = poller
    }

    public func pause() {
        guard !pausedManually else { return }
        pausedManually = true
        synchronizeEffectivePause()
    }

    public func resume() {
        guard pausedManually else { return }
        pausedManually = false
        synchronizeEffectivePause()
    }

    /// 가림 상태 전이(옵저버 클로저에서 분리 — webView 창 없이도 테스트 가능). 가림 정지는 수동 pause 와
    /// 별개 플래그로 추적: 종전에는 복귀 분기가 resume() 을 불렀지만 resume() 은 `guard pausedManually`
    /// 전제라 즉시 반환 → JS/오디오가 영구 정지되는 데드패스였다(감사 W-B1). 수동 pause 중이면 복귀해도
    /// 재개하지 않는다(수동 정지가 우선 — resume() 으로만 해제).
    func occlusionChanged(visible: Bool) {
        let occluded = !visible
        guard pausedByOcclusion != occluded else { return }
        pausedByOcclusion = occluded
        synchronizeEffectivePause()
    }

    public func teardown() {
        preparation.cancel()
        cloneSource = nil
        audibleFrames.removeAll()
        documentGeneration &+= 1
        pendingFetchAll = false
        directoryWatchTimer?.invalidate(); directoryWatchTimer = nil
        directorySnapshots.removeAll()
        directoryShuffleBags.removeAll(); directoryLastRandomFile.removeAll()
        if let o = occlusionObserver { NotificationCenter.default.removeObserver(o) }
        occlusionObserver = nil
        if let m = mouseMonitor { NSEvent.removeMonitor(m) }
        mouseMonitor = nil
        (interactionWindow?.contentView as? WebInputProxyView)?.stop()
        interactionWindow?.orderOut(nil)
        interactionWindow = nil
        audioProvider?.stop()
        audioProvider = nil
        mediaPoller?.stop()
        mediaPoller = nil
        effectivePauseApplied = false
        pausedManually = false
        pausedByOcclusion = false
        mountedVolume = 0
        mountedRate = 1
        // `policyMuted` 는 **남긴다** — 정책은 렌더러가 아니라 앱 전역의 상태다
        // (`VideoRenderer.teardown` 의 같은 판단과 짝).
        hasAudioListener = false
        userPropertiesJSON = nil
        userPropertiesByKey = [:]
        fetchAllPropertyKeys = []
        userSelectedResourceOverrides = [:]
        presetResources = [:]
        assetHandler?.revokeResources()
        assetHandler = nil
        projectRootURL = nil
        webView?.navigationDelegate = nil
        webView?.stopLoading()
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "waple")
        webView?.removeFromSuperview()
        webView = nil
    }
}

extension Notification.Name {
    /// r3-M38: 웹 배경의 WebKit 내비게이션 실패(자산 없음·로드 거부·문서 로드 중단) 직후 post.
    /// userInfo["error"]: Error. 형제 `.wapleVideoPlaybackFailed`(비디오 축)와 같은 역할이고,
    /// 앱 계층(`AppDelegate`)이 구독해 배너로 표면화한다 — 종전엔 이 축의 발행자가 아예 없었다.
    /// 취소(`NSURLErrorCancelled`)는 발행하지 않는다(`recordNavigationFailure` 주석).
    public static let wapleWebWallpaperFailed = Notification.Name("wapleWebWallpaperFailed")
}

extension WebRenderer: ClonePlaybackSynchronizing {
    @MainActor public func synchronizePlayback(with leader: WallpaperRenderer) {
        guard mode == .videoFallback, let leader = leader as? WebRenderer, leader !== self,
              leader.mode == .videoFallback, let cloneSource, cloneSource == leader.cloneSource,
              let web = webView, let source = leader.webView,
              !isEffectivelyPaused, !leader.isEffectivelyPaused else { return }
        let generation = documentGeneration, sourceGeneration = leader.documentGeneration
        source.evaluateJavaScript("document.querySelector('video')?.currentTime") {
            [weak self, weak leader, weak web, weak source] value, _ in
            guard let self, let leader, let web, let source,
                  self.webView === web, leader.webView === source,
                  self.documentGeneration == generation, leader.documentGeneration == sourceGeneration,
                  !self.isEffectivelyPaused, !leader.isEffectivelyPaused,
                  let target = value as? Double, target.isFinite, target >= 0 else { return }
            web.evaluateJavaScript("""
            (function(t) {
                var v = document.querySelector('video');
                if (v && !v.seeking && v.readyState >= 1 && Math.abs(v.currentTime - t) > 1/30) {
                    v.currentTime = t;
                }
            })(\(target));
            """)
        }
    }
}
