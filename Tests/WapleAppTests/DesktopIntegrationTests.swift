import XCTest
import AppKit
@testable import Waple
import WapleCore
import WapleRender

/// 데스크탑 통합 4건의 순수 로직 검증(창 레벨 / 가림 판정 / 정지 배경 소스·경로).
/// AppDelegate·DesktopWindow 가 이 함수들을 실제로 호출한다(병렬 사본 아님).
final class DesktopIntegrationTests: XCTestCase {

    // MARK: - 작업 1: 창 레벨

    func testDesktopWallpaperLevel_isJustBelowDesktopIcons() {
        let level = WallpaperWindowLevel.desktopWallpaper.rawValue
        let iconLevel = Int(CGWindowLevelForKey(.desktopIconWindow))
        XCTAssertEqual(level, iconLevel - 1, "배경 창은 아이콘 레벨 바로 아래 — 아이콘이 배경 위에 렌더")
    }

    // MARK: - 작업 2: 데스크탑 가림 판정

    private func snap(owner: String = "Google Chrome", pid: Int = 999, layer: Int = 0,
                      alpha: Double = 1, w: Double = 800, h: Double = 600)
        -> DesktopVisibilityMonitor.WindowSnapshot {
        .init(ownerName: owner, processId: pid, layer: layer, alpha: alpha,
              bounds: CGRect(x: 0, y: 0, width: w, height: h))
    }

    private func visible(_ windows: [DesktopVisibilityMonitor.WindowSnapshot],
                         screens: [CGRect] = []) -> Bool {
        DesktopVisibilityMonitor.isDesktopVisible(windows: windows, currentProcessId: 1, screenFrames: screens)
    }

    func testOcclusion_bigOpaqueWindowHidesDesktop() {
        XCTAssertFalse(visible([snap()]), "큰 불투명 레이어0 창 → 데스크탑 가림")
    }

    func testOcclusion_ownProcessDoesNotCount() {
        XCTAssertTrue(visible([snap(pid: 1)]), "자기 자신(월페이퍼 창)은 가림 아님")
    }

    func testOcclusion_nonZeroLayerIgnored() {
        XCTAssertTrue(visible([snap(layer: 25)]), "레이어0 아님 → 가림 아님")
    }

    func testOcclusion_nearlyTransparentIgnored() {
        XCTAssertTrue(visible([snap(alpha: 0.02)]), "거의 투명 → 가림 아님")
    }

    func testOcclusion_tinyAreaIgnored() {
        XCTAssertTrue(visible([snap(w: 100, h: 100)]), "면적<=12000 → 가림 아님")
    }

    func testOcclusion_systemUIIgnored() {
        XCTAssertTrue(visible([snap(owner: "Dock")]), "시스템 UI(Dock) → 가림 아님")
    }

    func testOcclusion_smallOverlayIgnored() {
        XCTAssertTrue(visible([snap(w: 240, h: 200)]), "소형 오버레이(최대변<=240) → 가림 아님")
    }

    func testOcclusion_finderDesktopHostIgnored_butBrowserBlocks() {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        // 디스플레이 전체를 덮는 Finder 창 = 데스크탑 호스트 → 가림 아님.
        XCTAssertTrue(visible([snap(owner: "Finder", w: 1920, h: 1080)], screens: [screen]))
        // 대형이지만 전체보다 작은 Finder 브라우저 창 → 실제로 가린다.
        XCTAssertFalse(visible([snap(owner: "Finder", w: 1000, h: 700)], screens: [screen]))
    }

    // MARK: - 작업 3(신규): 커버 비율 임계값 (기존 판정 무회귀 + 합집합 면적)

    func testUnionArea_disjointRectsSum() {
        let a = CGRect(x: 0, y: 0, width: 10, height: 10)
        let b = CGRect(x: 20, y: 0, width: 10, height: 10)
        XCTAssertEqual(DesktopVisibilityMonitor.unionArea([a, b]), 200, accuracy: 0.001)
    }

    func testUnionArea_overlapNotDoubleCounted() {
        let a = CGRect(x: 0, y: 0, width: 10, height: 10)   // 100
        let b = CGRect(x: 5, y: 5, width: 10, height: 10)   // 100, 겹침 25
        XCTAssertEqual(DesktopVisibilityMonitor.unionArea([a, b]), 175, accuracy: 0.001)
    }

    func testUnionArea_containedRectAbsorbed() {
        let big = CGRect(x: 0, y: 0, width: 10, height: 10)
        let small = CGRect(x: 2, y: 2, width: 3, height: 3)
        XCTAssertEqual(DesktopVisibilityMonitor.unionArea([big, small]), 100, accuracy: 0.001)
    }

    func testCoverageRatio_halfScreen() {
        let screen = CGRect(x: 0, y: 0, width: 100, height: 100)
        let win = CGRect(x: 0, y: 0, width: 50, height: 100)   // 50%
        XCTAssertEqual(DesktopVisibilityMonitor.coverageRatio(blocking: [win], screenFrames: [screen]),
                       0.5, accuracy: 0.001)
    }

    func testCoverageRatio_clipsWindowToScreen() {
        let screen = CGRect(x: 0, y: 0, width: 100, height: 100)
        let win = CGRect(x: 50, y: 0, width: 200, height: 100)  // 화면 밖 초과분은 클립 → 50%
        XCTAssertEqual(DesktopVisibilityMonitor.coverageRatio(blocking: [win], screenFrames: [screen]),
                       0.5, accuracy: 0.001)
    }

    func testThreshold_belowStaysVisible() {
        // 800x600(=480k) on 1920x1080(=2.07M) ≈ 23% < 30% → 데스크탑 보임(정지 안 함).
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        XCTAssertTrue(DesktopVisibilityMonitor.isDesktopVisible(
            windows: [snap(w: 800, h: 600)], currentProcessId: 1, screenFrames: [screen], threshold: 0.30))
    }

    func testThreshold_aboveHides() {
        let screen = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        XCTAssertFalse(DesktopVisibilityMonitor.isDesktopVisible(
            windows: [snap(w: 600, h: 1000)], currentProcessId: 1, screenFrames: [screen], threshold: 0.30),
            "60% > 30% → 가림")
    }

    func testThreshold_zeroMatchesLegacyBehavior() {
        // threshold 0 → 기존 판정(차단 창 1개라도 있으면 가림). 무회귀.
        XCTAssertFalse(DesktopVisibilityMonitor.isDesktopVisible(
            windows: [snap()], currentProcessId: 1, screenFrames: [], threshold: 0))
        XCTAssertTrue(DesktopVisibilityMonitor.isDesktopVisible(
            windows: [snap(pid: 1)], currentProcessId: 1, screenFrames: [], threshold: 0),
            "자기 창은 threshold 0 에서도 가림 아님")
    }

    // MARK: - 좌표계 플립 (P-B1: CG 창 bounds ↔ Cocoa screenFrames)

    func testCocoaFlipped_mapsCGWindowIntoCocoa() {
        // 주화면(높이 1080) 상단에 붙은 CG 창 (0,0,800,600) → Cocoa 에선 y=480 (위쪽).
        XCTAssertEqual(
            DesktopVisibilityMonitor.cocoaFlipped(CGRect(x: 0, y: 0, width: 800, height: 600),
                                                  mainScreenHeight: 1080),
            CGRect(x: 0, y: 480, width: 800, height: 600))
    }

    func testCoverage_verticalMonitors_flipMakesSecondaryCount() {
        // 주화면 Cocoa (0,0,1920,1080) + '위' 보조화면 Cocoa (0,1080,1920,1080).
        let screens = [CGRect(x: 0, y: 0, width: 1920, height: 1080),
                       CGRect(x: 0, y: 1080, width: 1920, height: 1080)]
        // 보조화면 전체를 덮는 창의 CG bounds 는 (0,-1080,1920,1080).
        let cg = CGRect(x: 0, y: -1080, width: 1920, height: 1080)
        XCTAssertEqual(DesktopVisibilityMonitor.coverageRatio(blocking: [cg], screenFrames: screens),
                       0, accuracy: 0.001, "무플립 = 어느 화면과도 교차 못 함(종전 버그 재현)")
        let flipped = DesktopVisibilityMonitor.cocoaFlipped(cg, mainScreenHeight: 1080)
        XCTAssertEqual(flipped, CGRect(x: 0, y: 1080, width: 1920, height: 1080), "= 보조화면 전체")
        XCTAssertEqual(DesktopVisibilityMonitor.coverageRatio(blocking: [flipped], screenFrames: screens),
                       0.5, accuracy: 0.001, "보조화면 전체 = 전역 커버리지 50%")
    }

    func testThreshold_verticalMonitors_flippedWindowPausesAtHalf() {
        let screens = [CGRect(x: 0, y: 0, width: 1920, height: 1080),
                       CGRect(x: 0, y: 1080, width: 1920, height: 1080)]
        let flipped = DesktopVisibilityMonitor.cocoaFlipped(
            CGRect(x: 0, y: -1080, width: 1920, height: 1080), mainScreenHeight: 1080)
        let win = DesktopVisibilityMonitor.WindowSnapshot(
            ownerName: "Google Chrome", processId: 999, layer: 0, alpha: 1, bounds: flipped)
        XCTAssertFalse(DesktopVisibilityMonitor.isDesktopVisible(
            windows: [win], currentProcessId: 1, screenFrames: screens, threshold: 0.5),
            "플립 후 커버리지 0.5 ≥ 임계 0.5 → 가림(일시정지) 판정")
    }

    // MARK: - 작업 3: 정지 배경 소스·경로

    private func proj(_ type: WallpaperType, file: String? = nil, preview: String? = nil,
                      folder: String = "/lib/x") -> WallpaperProject {
        WallpaperProject(id: "wp1", type: type, fileName: file, previewName: preview,
                         title: "t", tags: [], contentRating: nil, workshopId: nil,
                         dependency: nil, folderURL: URL(fileURLWithPath: folder))
    }

    func testStillSource_video_extractsFrame() {
        XCTAssertEqual(StillWallpaper.source(for: proj(.video, file: "a.mp4")),
                       .videoFrame(URL(fileURLWithPath: "/lib/x/a.mp4")))
    }

    func testStillSource_unsupportedVideo_fallsBackToPreview() {
        XCTAssertEqual(StillWallpaper.source(for: proj(.video, file: "a.webm", preview: "preview.gif")),
                       .previewImage(URL(fileURLWithPath: "/lib/x/preview.gif")))
    }

    func testStillSource_scene_capture() {
        XCTAssertEqual(StillWallpaper.source(for: proj(.scene)), .sceneCapture)
    }

    func testStillSource_web_usesPreview() {
        XCTAssertEqual(StillWallpaper.source(for: proj(.web, preview: "preview.jpg")),
                       .previewImage(URL(fileURLWithPath: "/lib/x/preview.jpg")))
    }

    func testStillSource_webNoPreview_nil() {
        XCTAssertNil(StillWallpaper.source(for: proj(.web)), "preview 없는 웹 → 소스 없음")
    }

    func testStillOutputURL_sanitizesId() {
        let out = StillWallpaper.outputURL(projectId: "abc 123!", stillDir: URL(fileURLWithPath: "/s"))
        XCTAssertEqual(out.deletingLastPathComponent().path, "/s")
        XCTAssertTrue(out.lastPathComponent.hasPrefix("abc-123-"))
        XCTAssertEqual(out.pathExtension, "png")
        XCTAssertNotEqual(out, StillWallpaper.outputURL(projectId: "abc-123", stillDir: URL(fileURLWithPath: "/s")))
    }
}
