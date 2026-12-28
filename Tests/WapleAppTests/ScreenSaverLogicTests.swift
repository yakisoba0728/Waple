import XCTest
@testable import Waple
import WapleCore
import WapleRender

/// 화면보호기 선택과 설치를 실제 사용자 설정과 분리해 검증한다.
final class ScreenSaverLogicTests: XCTestCase {

    private func project(type: WallpaperType, fileName: String?, id: String = "p1") -> WallpaperProject {
        WallpaperProject(id: id, type: type, fileName: fileName, previewName: nil,
                         title: "t", tags: [], contentRating: nil, workshopId: nil,
                         dependency: nil, folderURL: URL(fileURLWithPath: "/tmp/wp"))
    }

    private final class Preferences {
        var system: [String: Any]? = ["moduleName": "Flurry", "path": "/Flurry.saver"]
        var backup: [String: Any]?
        var failing: ScreenSaverSelection.Field?
        var selection: ScreenSaverSelection {
            ScreenSaverSelection(read: { field in field == .system ? self.system : self.backup },
                                 write: { field, value in
                guard field != self.failing else { return false }
                if field == .system { self.system = value } else { self.backup = value }
                return true
            })
        }
    }

    func testFailedRestoreKeepsBackupUntilSuccessfulRetry() throws {
        let preferences = Preferences()
        try preferences.selection.enable(installedPath: "/Waple.saver")
        preferences.failing = .system
        XCTAssertThrowsError(try preferences.selection.disable())
        XCTAssertEqual(preferences.backup?["path"] as? String, "/Flurry.saver")
        XCTAssertEqual(preferences.system?["moduleName"] as? String, "Waple")
        preferences.failing = nil
        try preferences.selection.disable()
        XCTAssertEqual(preferences.system?["path"] as? String, "/Flurry.saver")
        XCTAssertNil(preferences.backup)
    }

    func testFailedBackupDoesNotChangeSelection() {
        let preferences = Preferences()
        preferences.failing = .backup
        XCTAssertThrowsError(try preferences.selection.enable(installedPath: "/Waple.saver"))
        XCTAssertEqual(preferences.system?["moduleName"] as? String, "Flurry")
    }

    func testReactivatePreservesOriginalBackupAndManualSelectionWins() throws {
        let preferences = Preferences()
        try preferences.selection.enable(installedPath: "/Waple.saver")
        try preferences.selection.enable(installedPath: "/Updated.saver")
        XCTAssertEqual(preferences.backup?["moduleName"] as? String, "Flurry")
        preferences.system = ["moduleName": "Other"]
        try preferences.selection.disable()
        XCTAssertEqual(preferences.system?["moduleName"] as? String, "Other")
        XCTAssertNil(preferences.backup)
    }

    func testNoSelectionClearsStaleBackupBeforeActivation() throws {
        let preferences = Preferences()
        preferences.backup = preferences.system
        preferences.system = nil
        preferences.failing = .backup
        XCTAssertThrowsError(try preferences.selection.enable(installedPath: "/Waple.saver"))
        XCTAssertNil(preferences.system)
        preferences.failing = nil
        try preferences.selection.enable(installedPath: "/Waple.saver")
        try preferences.selection.disable()
        XCTAssertNil(preferences.system)
        XCTAssertNil(preferences.backup)
    }

    // MARK: - moduleDict 조립(com.apple.screensaver 가 요구하는 형태)

    func testModuleDict_assembly() {
        let d = ScreenSaverLogic.moduleDict(installedPath: "/Users/u/Library/Screen Savers/Waple.saver")
        XCTAssertEqual(d["moduleName"] as? String, "Waple")
        XCTAssertEqual(d["path"] as? String, "/Users/u/Library/Screen Savers/Waple.saver")
        XCTAssertEqual(d["type"] as? Int, 0)
        XCTAssertEqual(d.count, 3, "moduleDict 는 정확히 moduleName/path/type 3개 키")
    }

    // MARK: - 설치 경로

    func testInstallDestination_appendsWapleSaver() {
        let dest = ScreenSaverLogic.installDestination(
            screenSaversDirectory: URL(fileURLWithPath: "/Users/u/Library/Screen Savers"))
        XCTAssertEqual(dest.path, "/Users/u/Library/Screen Savers/Waple.saver")
    }

    func testInstallBundlePreservesInstalledCopyUntilReplacementIsReady() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("Bundled.saver")
        let installed = root.appendingPathComponent("Waple.saver")
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let sourceBinary = source.appendingPathComponent("binary")
        let installedBinary = installed.appendingPathComponent("binary")
        try Data("first".utf8).write(to: sourceBinary)
        try ScreenSaverController.installBundle(from: source, to: installed)
        XCTAssertThrowsError(try ScreenSaverController.installBundle(
            from: root.appendingPathComponent("Missing.saver"), to: installed))
        XCTAssertEqual(try Data(contentsOf: installedBinary), Data("first".utf8))

        try Data("second".utf8).write(to: sourceBinary)
        try ScreenSaverController.installBundle(from: source, to: installed)
        XCTAssertEqual(try Data(contentsOf: installedBinary), Data("second".utf8))
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: root.path)), ["Bundled.saver", "Waple.saver"])
    }

    // MARK: - 대상 동영상 결정

    private func videoPath(for project: WallpaperProject?) -> String? {
        ScreenSaverLogic.videoConfiguration(for: [project].compactMap { $0 }, fitMode: .fit,
            rate: { _ in 1 }, isRegularFile: { _ in true })?["videoPath"] as? String
    }

    func testVideoPath_videoProject_returnsFullPath() {
        XCTAssertEqual(videoPath(for: project(type: .video, fileName: "movie.mp4")),
                       "/tmp/wp/movie.mp4")
    }

    func testVideoPath_extensionCaseInsensitive() {
        XCTAssertEqual(videoPath(for: project(type: .video, fileName: "MOVIE.MOV")),
                       "/tmp/wp/MOVIE.MOV")
    }

    func testVideoPath_nonVideoType_nil() {
        XCTAssertNil(videoPath(for: project(type: .scene, fileName: "movie.mp4")),
                     "scene 배경은 화면보호기 대상이 아니다")
    }

    func testVideoPath_unsupportedContainer_nil() {
        XCTAssertNil(videoPath(for: project(type: .video, fileName: "movie.webm")),
                     "webm 은 AVFoundation(saver)이 재생하지 못한다")
    }

    func testVideoPath_missingFileNameOrProject_nil() {
        XCTAssertNil(videoPath(for: project(type: .video, fileName: nil)))
        XCTAssertNil(videoPath(for: nil))
    }

    func testVideoConfigurationPreservesFitRateAndVideoOnlyBoundary() throws {
        let video = project(type: .video, fileName: "movie.mp4")
        let configuration = try XCTUnwrap(ScreenSaverLogic.videoConfiguration(for: [video], fitMode: .stretch,
            rate: { _ in 1.5 }, isRegularFile: { _ in true }))
        XCTAssertEqual(configuration["videoPath"] as? String, "/tmp/wp/movie.mp4")
        XCTAssertEqual(configuration["videoFitMode"] as? String, "stretch")
        XCTAssertEqual(configuration["videoPlaybackRate"] as? NSNumber, NSNumber(value: Float(1.5)))
        XCTAssertEqual(configuration.count, 3)
        XCTAssertNil(ScreenSaverLogic.videoConfiguration(for: [project(type: .scene, fileName: "scene.pkg")],
            fitMode: .fit, rate: { _ in 1 }, isRegularFile: { _ in true }))
    }

    func testVideoConfigurationBoundsInvalidRates() {
        let video = project(type: .video, fileName: "movie.mp4")
        let cases: [(Float, Float)] = [(.nan, 1), (.infinity, 1), (-1, 0.1), (9, 2)]
        for (input, expected) in cases {
            let value = ScreenSaverLogic.videoConfiguration(for: [video], fitMode: .fill,
                rate: { _ in input }, isRegularFile: { _ in true })?["videoPlaybackRate"] as? NSNumber
            XCTAssertEqual(value?.floatValue, expected)
        }
    }

    func testVideoConfigurationUsesFirstDisplayWithAvailableVideoAndMatchingRate() throws {
        let missing = project(type: .video, fileName: "missing.mov", id: "missing")
        let webM = project(type: .video, fileName: "first.webm", id: "first")
        let native = project(type: .video, fileName: "second.mp4", id: "second")
        let source = webM.folderURL.appendingPathComponent("first.webm").standardizedFileURL
        let prepared = URL(fileURLWithPath: "/tmp/cache/first.mp4")
        let rate: (String) -> Float = { $0 == "first" ? 1.5 : 0.5 }
        let projects = [missing, webM, native]

        let fallback = try XCTUnwrap(ScreenSaverLogic.videoConfiguration(for: projects,
            preparedVideoURLs: [source: prepared], fitMode: .fit, rate: rate,
            isRegularFile: { $0.lastPathComponent == "second.mp4" }))
        XCTAssertEqual(fallback["videoPath"] as? String, "/tmp/wp/second.mp4")
        XCTAssertEqual(fallback["videoPlaybackRate"] as? NSNumber, NSNumber(value: Float(0.5)))

        let primary = try XCTUnwrap(ScreenSaverLogic.videoConfiguration(for: projects,
            preparedVideoURLs: [source: prepared], fitMode: .fit, rate: rate,
            isRegularFile: { $0.lastPathComponent != "missing.mov" }))
        XCTAssertEqual(primary["videoPath"] as? String, prepared.path)
        XCTAssertEqual(primary["videoPlaybackRate"] as? NSNumber, NSNumber(value: Float(1.5)))
    }

    // MARK: - enable 시 사용자 원본 화면보호기 백업 판정
    // (disable 이 무조건 제거해 사용자의 원래 화면보호기를 잃던 회귀의 방지선)

    func testShouldBackup_userSaver_true() {
        // 사용자가 고른 다른 화면보호기 → 백업해야 disable 시 원복 가능.
        XCTAssertTrue(ScreenSaverLogic.shouldBackup(current: ["moduleName": "Flurry", "path": "/x", "type": 0]))
    }

    func testShouldBackup_alreadyWaple_false() {
        // 이미 Waple(재활성) → 첫 enable 때 만든 원본 백업을 덮어쓰면 안 됨.
        XCTAssertFalse(ScreenSaverLogic.shouldBackup(current: ["moduleName": ScreenSaverLogic.saverName]))
    }

    func testShouldBackup_noSelection_false() {
        // 선택 없음 → disable 의 복원(=제거)이 원상("없음")복구이므로 백업 불필요.
        XCTAssertFalse(ScreenSaverLogic.shouldBackup(current: nil))
    }

    func testShouldBackup_malformedDict_true() {
        // moduleName 없는 비정상 dict 도 데이터 보존 차원에서 백업(원복 시 그대로 되돌림).
        XCTAssertTrue(ScreenSaverLogic.shouldBackup(current: ["path": "/x"]))
    }
}
