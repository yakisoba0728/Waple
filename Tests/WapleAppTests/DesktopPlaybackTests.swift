import AppKit
import XCTest
@testable import Waple
import WapleCore
import WapleLibrary
import WaplePolicy
@testable import WapleRender
import Metal

/// Real AppDelegate playback wiring, without installing a menu, changing a desktop or writing saver preferences.
final class DesktopPlaybackTests: XCTestCase {
    class Output: WallpaperRenderer, DesktopAudioOutput, ClonePlaybackSynchronizing {
        weak var leader: WallpaperRenderer?
        private(set) var syncCount = 0
        @MainActor func synchronizePlayback(with leader: WallpaperRenderer) {
            self.leader = leader
            syncCount += 1
        }
        private(set) var audioEnabled = true
        func setAudioOutputEnabled(_ enabled: Bool) { audioEnabled = enabled }
        private(set) var project: WallpaperProject?
        private(set) var tornDown = false
        private(set) var paused = false
        private(set) var muted = false
        private(set) var resumes = 0
        weak var view: NSView?
        func mount(in container: NSView, project: WallpaperProject) throws {
            self.project = project
            view = container
        }
        func pause() { paused = true }
        func resume() { paused = false; resumes += 1 }
        func teardown() { tornDown = true }
        func setPolicyMuted(_ muted: Bool) { self.muted = muted }
        var isPlayingAudio: Bool { false }
    }

    final class Frame: Output, WallpaperFrameCapturing {
        @MainActor var release: (@MainActor @Sendable (NSImage?) -> Void)?
        @MainActor func captureCurrentImage(completion: @escaping @MainActor @Sendable (NSImage?) -> Void) {
            release = completion
        }
    }

    final class Media: Output, MediaPreparationReporting, DesktopWebInteraction {
        var supportsInteraction = true
        private(set) var interactions = 0
        func openInteractionPanel() { interactions += 1 }
        @MainActor var onPreparationEvent: (@MainActor (MediaPreparationEvent) -> Void)?
        @MainActor func fail() { onPreparationEvent?(.failed(RendererError.unsupportedCodec)) }
        @MainActor func ready() { onPreparationEvent?(.ready) }
    }

    @MainActor
    final class Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let defaultsName = UUID().uuidString
        let oldDefaults = GlobalPlaybackSettings.defaults
        let oldRenderDefaults = SceneRenderSettings.defaults
        let store: LibraryStore
        let screens: [DesktopPlaybackServices.Screen]
        var outputs: [Output] = []
        var makeOutput: (WallpaperProject) -> Output = { _ in Output() }
        var environment = PlaybackConditions()
        var mutedScreens = Set<String>()
        var services: DesktopPlaybackServices {
            DesktopPlaybackServices(defaults: GlobalPlaybackSettings.defaults,
                screenViews: { self.screens }, conditions: { self.environment }, makeRenderer: { project, _ in
                    let renderer = self.makeOutput(project)
                    self.outputs.append(renderer)
                    return renderer
                }, syncSaver: { _, _ in true }, isSaverSelected: { false }, setSaverSnapshot: { _ in true },
                outputEnabled: { !self.mutedScreens.contains($0) },
                desktopPictures: { [] }, legacyLockScreenDirectory: { nil }, removeScriptStorage: { _ in })
        }

        init(_ keys: [String] = ["left"]) {
            screens = keys.map { ($0, NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))) }
            store = LibraryStore(baseDirectory: root)
            GlobalPlaybackSettings.defaults = UserDefaults(suiteName: defaultsName)!
            SceneRenderSettings.defaults = GlobalPlaybackSettings.defaults
            GlobalPlaybackSettings.browseTransition = PlaylistTransitionKind.noTransition.weConfigValue
        }

        func close() {
            GlobalPlaybackSettings.defaults.removePersistentDomain(forName: defaultsName)
            GlobalPlaybackSettings.defaults = oldDefaults
            SceneRenderSettings.defaults = oldRenderDefaults
            try? FileManager.default.removeItem(at: root)
        }

        @discardableResult
        func add(_ name: String, type: String = "scene", file: String = "scene.json") throws -> LibraryEntry {
            let folder = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let project = ["type": type, "title": name, "file": file]
            try JSONEncoder().encode(project).write(to: folder.appendingPathComponent("project.json"))
            try Data("{}".utf8).write(to: folder.appendingPathComponent(file))
            return try store.importFolder(folder)
        }

        func addPreset(_ name: String, dependency: String, values: [String: Any] = [:]) throws -> LibraryEntry {
            let folder = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let project: [String: Any] = ["type": "preset", "title": name, "dependency": dependency, "preset": values]
            try JSONSerialization.data(withJSONObject: project).write(to: folder.appendingPathComponent("project.json"))
            return try store.importFolder(folder)
        }

        func launch() -> AppDelegate {
            let app = AppDelegate(baseDirectory: root, services: services)
            app.restoreLastWallpaper()
            return app
        }
    }

    @MainActor func testBrokenBookmarkClearsCurrentSelectionButRetainsRetryForNextLaunch() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let entry = try fixture.add("unplugged")
        fixture.store.select(entry.id)
        try FileManager.default.removeItem(at: fixture.root.appendingPathComponent("unplugged"))
        let app = fixture.launch()
        XCTAssertNil(app.libraryVM.selectedId)
        XCTAssertTrue(app.activeWallpaperIDs.isEmpty)
        XCTAssertEqual(LibraryStore(baseDirectory: fixture.root).selectedId, entry.id)
    }

    @MainActor func testNextNeverAdvancesOrClaimsASelectionWhenEveryDisplayIsPinned() throws {
        for keys in [["left"], ["left", "right"]] {
            let fixture = Fixture(keys)
            defer { fixture.close() }
            let a = try fixture.add("a")
            let b = try fixture.add("b")
            fixture.store.select(a.id)
            let assignments = MonitorAssignmentStore(baseDirectory: fixture.root)
            for key in keys { assignments.setAssignment(a.id, for: key) }
            let playlist = PlaylistStore(baseDirectory: fixture.root)
            playlist.ids = [a.id, b.id]
            let app = fixture.launch()
            XCTAssertFalse(app.canAdvancePlaylist)
            app.libraryVM.onAdvancePlaylist?()
            for key in keys { XCTAssertEqual(app.activeWallpaperIDs[key], a.id) }
            XCTAssertEqual(LibraryStore(baseDirectory: fixture.root).selectedId, a.id)
            XCTAssertTrue(PlaylistStore(baseDirectory: fixture.root).currentByScreen.isEmpty)
            XCTAssertEqual(fixture.outputs.count, keys.count)
        }
    }

    @MainActor func testPrimaryPlaylistAdvancesOnlyTheUnpinnedDisplay() throws {
        let fixture = Fixture(["fixed", "free"])
        defer { fixture.close() }
        let a = try fixture.add("a")
        let b = try fixture.add("b")
        fixture.store.select(a.id)
        MonitorAssignmentStore(baseDirectory: fixture.root).setAssignment(a.id, for: "fixed")
        PlaylistStore(baseDirectory: fixture.root).ids = [a.id, b.id]
        let app = fixture.launch()
        XCTAssertTrue(app.canAdvancePlaylist)
        app.libraryVM.onAdvancePlaylist?()
        XCTAssertEqual(app.activeWallpaperIDs, ["fixed": a.id, "free": b.id])
        XCTAssertEqual(LibraryStore(baseDirectory: fixture.root).selectedId, b.id)
        XCTAssertEqual(PlaylistStore(baseDirectory: fixture.root).currentByScreen, ["free": b.id])
    }
    @MainActor func testMediaDoesNotReplaceOrPersistBeforeEveryScreenIsReady() throws {
        let fixture = Fixture(["one", "two"])
        defer { fixture.close() }
        let original = try fixture.add("original")
        let video = try fixture.add("candidate", type: "video", file: "file.mp4")
        fixture.store.select(original.id)
        let app = fixture.launch()
        let originals = fixture.outputs
        fixture.makeOutput = { _ in Media() }
        var resolved: [WallpaperApplyResolution] = []
        XCTAssertEqual(app.libraryVM.apply(video) { resolved.append($0) }, .pending)
        let left = try XCTUnwrap(fixture.outputs.dropFirst(2).first as? Media)
        let right = try XCTUnwrap(fixture.outputs.last as? Media)
        XCTAssertNotNil(left.onPreparationEvent)
        XCTAssertEqual(left.view?.alphaValue, 0)
        XCTAssertTrue(left.muted && left.paused)
        left.ready()
        left.ready()
        XCTAssertTrue(originals.allSatisfy { !$0.tornDown })
        XCTAssertTrue(resolved.isEmpty)
        XCTAssertEqual(app.libraryVM.selectedId, original.id)
        XCTAssertEqual(LibraryStore(baseDirectory: fixture.root).selectedId, original.id)
        XCTAssertEqual(app.activeWallpaperIDs, ["one": original.id, "two": original.id])
        right.ready()
        XCTAssertEqual(resolved, [.applied])
        XCTAssertTrue(originals.allSatisfy(\.tornDown))
        XCTAssertTrue(fixture.screens.allSatisfy { $0.view.subviews.count == 1 })
        XCTAssertEqual(left.view?.alphaValue, 1)
        XCTAssertFalse(left.muted || left.paused)
        XCTAssertEqual(app.activeWallpaperIDs, ["one": video.id, "two": video.id])
        XCTAssertEqual(LibraryStore(baseDirectory: fixture.root).selectedId, video.id)
    }

    @MainActor func testWebFailureRollsBackEntireBatchAndLateVideoEventCannotReplaceNewSelection() throws {
        let fixture = Fixture(["one", "two"])
        defer { fixture.close() }
        let original = try fixture.add("original")
        let web = try fixture.add("web", type: "web", file: "index.html")
        let newer = try fixture.add("newer")
        fixture.store.select(original.id)
        let app = fixture.launch()
        let originals = fixture.outputs
        fixture.makeOutput = { _ in Media() }
        var resolved: [WallpaperApplyResolution] = []
        XCTAssertEqual(app.libraryVM.apply(web) { resolved.append($0) }, .pending)
        let left = try XCTUnwrap(fixture.outputs.dropFirst(2).first as? Media)
        let right = try XCTUnwrap(fixture.outputs.last as? Media)
        left.ready()
        right.fail()
        XCTAssertEqual(resolved, [.failed])
        XCTAssertTrue(left.tornDown && right.tornDown)
        XCTAssertTrue(fixture.screens.allSatisfy { $0.view.subviews.count == 1 })
        XCTAssertTrue(originals.allSatisfy { !$0.tornDown })
        XCTAssertEqual(app.libraryVM.selectedId, original.id)
        XCTAssertEqual(LibraryStore(baseDirectory: fixture.root).selectedId, original.id)
        XCTAssertEqual(app.libraryVM.apply(web) { resolved.append($0) }, .pending)
        let pending = try XCTUnwrap(fixture.outputs.last as? Media)
        let delayed = try XCTUnwrap(pending.onPreparationEvent)
        fixture.makeOutput = { _ in Output() }
        XCTAssertEqual(app.libraryVM.apply(newer), .applied)
        delayed(.ready)
        delayed(.failed(RendererError.assetMissing))
        XCTAssertTrue(pending.tornDown)
        XCTAssertEqual(resolved, [.failed, .cancelled])
        XCTAssertEqual(app.activeWallpaperIDs, ["one": newer.id, "two": newer.id])
        XCTAssertEqual(LibraryStore(baseDirectory: fixture.root).selectedId, newer.id)
    }

    @MainActor func testPlaylistPendingVideoFailureSkipsToNextCandidateWithoutPersistingBrokenID() throws {
        let fixture = Fixture(["left", "fixed"])
        defer { fixture.close() }
        let original = try fixture.add("original")
        let broken = try fixture.add("broken", type: "video", file: "file.mp4")
        let next = try fixture.add("next")
        fixture.store.select(original.id)
        MonitorAssignmentStore(baseDirectory: fixture.root).setAssignment(original.id, for: "fixed")
        PlaylistStore(baseDirectory: fixture.root).ids = [original.id, broken.id, next.id]
        let app = fixture.launch()
        let fixed = try XCTUnwrap(fixture.outputs.last)
        fixture.makeOutput = { $0.type == .video ? Media() : Output() }
        app.libraryVM.onAdvancePlaylist?()
        let candidate = try XCTUnwrap(fixture.outputs.last as? Media)
        XCTAssertEqual(app.activeWallpaperIDs["left"], original.id)
        XCTAssertTrue(PlaylistStore(baseDirectory: fixture.root).currentByScreen.isEmpty)
        candidate.fail()
        XCTAssertTrue(candidate.tornDown)
        XCTAssertFalse(fixed.tornDown)
        XCTAssertEqual(app.activeWallpaperIDs, ["left": next.id, "fixed": original.id])
        XCTAssertEqual(PlaylistStore(baseDirectory: fixture.root).currentByScreen, ["left": next.id])
        XCTAssertEqual(LibraryStore(baseDirectory: fixture.root).selectedId, next.id)
    }


    @MainActor func testActualDecoderRejectsCorruptMovieAndHiddenWebMountCommitsWhenReady() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let original = try fixture.add("original")
        let broken = try fixture.add("broken", type: "video", file: "bad.mp4")
        let page = try fixture.add("page", type: "web", file: "index.html")
        try Data("<html><body>Waple</body></html>".utf8)
            .write(to: fixture.root.appendingPathComponent("page/index.html"))
        fixture.store.select(original.id)
        let window = NSWindow(contentRect: fixture.screens[0].view.frame, styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.contentView = fixture.screens[0].view
        var services = fixture.services
        let fallback = services.makeRenderer
        services.makeRenderer = { project, url in
            project.type == .scene ? fallback(project, url) : RendererFactory.makeRenderer(for: project)
        }
        let app = AppDelegate(baseDirectory: fixture.root, services: services)
        defer { app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }
        app.restoreLastWallpaper()
        let previous = try XCTUnwrap(fixture.outputs.first)
        let failed = expectation(description: "AVFoundation rejects the invalid stream")
        XCTAssertEqual(app.libraryVM.apply(broken) { result in
            XCTAssertEqual(result, .failed)
            failed.fulfill()
        }, .pending)
        wait(for: [failed], timeout: 10)
        XCTAssertFalse(previous.tornDown)
        XCTAssertEqual(app.activeWallpaperIDs, ["left": original.id])
        XCTAssertEqual(LibraryStore(baseDirectory: fixture.root).selectedId, original.id)
        let ready = expectation(description: "WebKit finished loading the local document")
        XCTAssertEqual(app.libraryVM.apply(page) { result in
            XCTAssertEqual(result, .applied)
            ready.fulfill()
        }, .pending)
        XCTAssertEqual(app.libraryVM.selectedId, original.id)
        wait(for: [ready], timeout: 10)
        XCTAssertTrue(previous.tornDown)
        XCTAssertEqual(app.activeWallpaperIDs, ["left": page.id])
        XCTAssertEqual(LibraryStore(baseDirectory: fixture.root).selectedId, page.id)
        XCTAssertEqual(window.contentView?.subviews.count, 1)
    }

    @MainActor func testFailureAfterFirstFrameDoesNotHangAPlaylistWaitingForVideoEnd() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let video = try fixture.add("video", type: "video", file: "file.mp4")
        let fallback = try fixture.add("fallback")
        fixture.store.select(video.id)
        PlaylistStore(baseDirectory: fixture.root).configuration =
            PlaylistConfiguration(enabled: true, ids: [video.id, fallback.id], videoSequence: true)
        fixture.makeOutput = { $0.type == .video ? Media() : Output() }
        let app = fixture.launch()
        XCTAssertNil(app.libraryVM.selectedId)
        let playing = try XCTUnwrap(fixture.outputs.first as? Media)
        playing.ready()
        let late = try XCTUnwrap(playing.onPreparationEvent)
        XCTAssertEqual(app.libraryVM.selectedId, video.id)
        playing.fail()
        XCTAssertTrue(playing.tornDown)
        XCTAssertEqual(app.activeWallpaperIDs["left"], fallback.id)
        XCTAssertEqual(PlaylistStore(baseDirectory: fixture.root).currentByScreen["left"], fallback.id)
        late(.failed(RendererError.assetMissing))
        XCTAssertEqual(fixture.outputs.count, 2)
    }

    @MainActor func testRemovingInactivePlaylistSecondaryRestoresGlobalOnThatDisplay() throws {
        let fixture = Fixture(["left", "right"])
        defer { fixture.close() }
        let global = try fixture.add("global")
        let secondary = try fixture.add("secondary")
        fixture.store.select(global.id)
        let playlist = PlaylistStore(baseDirectory: fixture.root)
        playlist.configuration = PlaylistConfiguration(enabled: false, ids: [global.id, secondary.id])
        playlist.currentByScreen = ["right": secondary.id]
        let app = fixture.launch()
        XCTAssertEqual(app.activeWallpaperIDs, ["left": global.id, "right": secondary.id])
        app.libraryVM.remove(secondary)
        XCTAssertEqual(app.activeWallpaperIDs, ["left": global.id, "right": global.id])
        XCTAssertEqual(app.libraryVM.selectedId, global.id)
        XCTAssertNil(PlaylistStore(baseDirectory: fixture.root).currentByScreen["right"])
    }


    @MainActor func testDeletingGlobalDuringCaptureOrTerminatingDiscardsLateWebFrame() throws {
        for deleting in [true, false] {
            let fixture = Fixture()
            defer { fixture.close() }
            let global = try fixture.add("global", type: "web", file: "index.html")
            fixture.store.select(global.id)
            let output = Frame()
            fixture.makeOutput = { _ in output }
            var services = fixture.services
            services.publishStills = { _, _ in XCTFail("stale frame reached desktop publishing") }
            let app = AppDelegate(baseDirectory: fixture.root, services: services)
            app.restoreLastWallpaper()
            app.setStillWallpaper()
            let delayed = try XCTUnwrap(output.release)
            let directory = fixture.root.appendingPathComponent("still")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 1)
            if deleting { app.libraryVM.remove(global) }
            else { app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }
            delayed(NSImage(size: NSSize(width: 4, height: 4)))
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        }
    }

    @MainActor func testDisplayRunRespectsManualAndSystemSleepIndependently() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        GlobalPlaybackSettings.set(.run, for: .displaySleep)
        let global = try fixture.add("global")
        fixture.store.select(global.id)
        let app = fixture.launch()
        let output = try XCTUnwrap(fixture.outputs.last)
        app.displaySleepBegan()
        XCTAssertFalse(output.paused)
        XCTAssertFalse(app.libraryVM.isPaused)
        app.systemSleepBegan()
        XCTAssertTrue(output.paused)
        app.displaySleepEnded()
        XCTAssertTrue(output.paused)
        app.systemSleepEnded()
        XCTAssertFalse(output.paused)
        XCTAssertTrue(app.toggleGlobalPause())
        app.displaySleepBegan()
        app.displaySleepEnded()
        XCTAssertTrue(output.paused)
        XCTAssertFalse(output.tornDown)
    }

    @MainActor func testDisplayPauseDoesNotBrieflyResumeWhenManualPauseIsCleared() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        GlobalPlaybackSettings.set(.pause, for: .displaySleep)
        let global = try fixture.add("global")
        fixture.store.select(global.id)
        let app = fixture.launch()
        let output = try XCTUnwrap(fixture.outputs.last)
        app.displaySleepBegan()
        XCTAssertTrue(output.paused)
        let before = output.resumes
        XCTAssertTrue(app.toggleGlobalPause())
        XCTAssertFalse(app.toggleGlobalPause())
        XCTAssertEqual(output.resumes, before)
        XCTAssertTrue(output.paused)
        app.displaySleepEnded()
        XCTAssertFalse(output.paused)
        XCTAssertFalse(output.tornDown)
    }

    @MainActor func testDisplayStopReleasesAndRestoresExactlyOneSlot() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        GlobalPlaybackSettings.set(.stop, for: .displaySleep)
        let global = try fixture.add("global")
        fixture.store.select(global.id)
        let app = fixture.launch()
        let previous = try XCTUnwrap(fixture.outputs.last)
        app.displaySleepBegan()
        app.displaySleepBegan()
        XCTAssertTrue(previous.tornDown)
        XCTAssertEqual(app.activeWallpaperIDs["left"], global.id)
        app.displaySleepEnded()
        app.displaySleepEnded()
        XCTAssertEqual(fixture.outputs.count, 2)
        XCTAssertFalse(try XCTUnwrap(fixture.outputs.last).paused)
    }


    @MainActor func testIndependentScenesUseOneAudibleOwnerEachAndReuseCanChangeOwnership() throws {
        let fixture = Fixture(["primary", "secondary", "third"])
        defer { fixture.close() }
        let shared = try fixture.add("shared")
        let other = try fixture.add("other")
        fixture.store.select(shared.id)
        let fixed = MonitorAssignmentStore(baseDirectory: fixture.root)
        fixed.setAssignment(shared.id, for: "secondary")
        fixed.setAssignment(other.id, for: "third")
        PlaylistStore(baseDirectory: fixture.root).ids = [shared.id, other.id]
        let app = fixture.launch()
        XCTAssertEqual(fixture.outputs.map(\.audioEnabled), [true, false, true])
        fixture.mutedScreens = ["primary"]
        app.libraryVM.onVideoSettingsChanged?()
        XCTAssertEqual(fixture.outputs.map(\.audioEnabled), [false, true, true])
        fixture.mutedScreens = []
        app.libraryVM.onVideoSettingsChanged?()
        XCTAssertEqual(fixture.outputs.map(\.audioEnabled), [true, false, true])
        app.libraryVM.onAdvancePlaylist?()
        XCTAssertEqual(fixture.outputs.count, 4)
        XCTAssertTrue(fixture.outputs[1].audioEnabled)
        XCTAssertFalse(fixture.outputs[2].audioEnabled)
        XCTAssertTrue(fixture.outputs[3].audioEnabled)
        GlobalPlaybackSettings.setOverride(.stop, for: .displaySleep, entryId: other.id)
        GlobalPlaybackSettings.set(.run, for: .displaySleep)
        app.displaySleepBegan()
        XCTAssertTrue(fixture.outputs[1].audioEnabled)
        app.displaySleepEnded()
        XCTAssertEqual(fixture.outputs.count, 6)
        XCTAssertEqual(fixture.outputs.suffix(2).map(\.audioEnabled), [true, false])
    }

    @MainActor func testSceneMountPolicyRestorationAndRestartUseStableScreenStorageKeys() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal") }
        let keys = ["display/one", "display-one"]
        let fixture = Fixture(keys)
        defer { fixture.close() }
        let entry = try fixture.add(UUID().uuidString)
        try Data(#"{"general":{"orthogonalprojection":{"width":64,"height":36}},"objects":[]}"#.utf8)
            .write(to: fixture.root.appendingPathComponent(entry.title).appendingPathComponent("scene.json"))
        fixture.store.select(entry.id)
        UserPropertyStore.setAllowsSceneScripts(true, id: entry.userStateID)
        defer { UserPropertyStore.resetPermissions(id: entry.userStateID) }
        let windows = fixture.screens.map { screen -> NSWindow in
            let window = NSWindow(contentRect: screen.view.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = screen.view
            return window
        }
        defer { windows.forEach { $0.contentView = nil } }
        let base = fixture.root.appendingPathComponent("storage")
        var scenes: [SceneRenderer] = []
        var services = fixture.services
        services.makeRenderer = { _, _ in
            let scene = SceneRenderer()
            scene.scriptStorageDirectory = base
            scenes.append(scene)
            return scene
        }
        for firstLaunch in [true, false] {
            let app = AppDelegate(baseDirectory: fixture.root, services: services)
            defer { app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }
            app.restoreLastWallpaper()
            XCTAssertEqual(scenes.suffix(2).compactMap(\.screenID), keys)
            XCTAssertEqual(app.activeWallpaperIDs.count, 2)
            if firstLaunch {
                guard scenes.count == 2 else { return XCTFail("Both mounted renderers are required") }
                let one = try XCTUnwrap(scenes[0].sceneScript?.context)
                let two = try XCTUnwrap(scenes[1].sceneScript?.context)
                one.evaluateScript("localStorage.set('n', 2); localStorage.set('g', 5, 'global')")
                two.evaluateScript("localStorage.set('n', 7)")
                app.displaySleepBegan()
                app.displaySleepEnded()
                XCTAssertEqual(scenes.count, 4)
                XCTAssertEqual(scenes.suffix(2).compactMap(\.screenID), keys)
            }
            let values = scenes.suffix(2).compactMap { $0.sceneScript?.context.evaluateScript("localStorage.get('n')")?.toInt32() }
            XCTAssertEqual(values, [2, 7])
            XCTAssertEqual(scenes.last?.sceneScript?.context.evaluateScript("localStorage.get('g', 'global')")?.toInt32(), 5)
        }
    }


    @MainActor func testLockAndSessionSwitchOverlapWithoutResumingManuallyPausedScreen() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let entry = try fixture.add("session")
        fixture.store.select(entry.id)
        let app = fixture.launch()
        let output = try XCTUnwrap(fixture.outputs.first)
        let workspace = NotificationCenter(), distributed = NotificationCenter()
        app.observePlaybackEvents(workspace: workspace, distributed: distributed)
        GlobalPlaybackSettings.set(.run, for: .displaySleep)
        GlobalPlaybackSettings.pauseWhenLocked = true
        distributed.post(name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        XCTAssertTrue(output.paused)
        workspace.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        distributed.post(name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
        XCTAssertTrue(output.paused)
        app.displaySleepBegan()
        app.displaySleepEnded()
        XCTAssertTrue(output.paused)
        XCTAssertTrue(app.toggleGlobalPause())
        workspace.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        XCTAssertTrue(output.paused)
        XCTAssertFalse(app.toggleGlobalPause())
        XCTAssertFalse(output.paused)
        GlobalPlaybackSettings.pauseWhenLocked = false
        distributed.post(name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        XCTAssertFalse(output.paused)
    }

    @MainActor func testExternalPlaybackRequestsAreOptInIndependentAndReversible() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let entry = try fixture.add("controlled")
        fixture.store.select(entry.id)
        let app = fixture.launch()
        let output = try XCTUnwrap(fixture.outputs.first)
        let distributed = NotificationCenter()
        app.observePlaybackEvents(workspace: NotificationCenter(), distributed: distributed)
        let send = { (value: String) in distributed.post(name: AppDelegate.playbackRequest, object: value) }
        send("stop")
        XCTAssertFalse(output.tornDown)
        GlobalPlaybackSettings.allowsPlaybackRequests = true
        send("unknown")
        XCTAssertFalse(output.paused || output.muted)
        send("mute")
        XCTAssertTrue(output.muted)
        send("pause")
        XCTAssertTrue(output.paused)
        send("unmute")
        XCTAssertFalse(output.muted)
        XCTAssertTrue(output.paused)
        send("stop")
        XCTAssertTrue(output.tornDown)
        send("start")
        XCTAssertEqual(fixture.outputs.count, 2)
        let restored = try XCTUnwrap(fixture.outputs.last)
        XCTAssertTrue(restored.paused)
        send("resume")
        XCTAssertFalse(restored.paused)
        send("mute")
        GlobalPlaybackSettings.allowsPlaybackRequests = false
        app.displaySleepEnded()
        XCTAssertFalse(restored.muted)
    }


    @MainActor func testClonedMediaSynchronizesOnlyActiveClonesOfTheSameInstallation() throws {
        for kind in ["scene", "web"] {
            let fixture = Fixture(["first", "second", "third"])
            defer { fixture.close() }
            let entry = try fixture.add(kind, type: kind, file: kind == "scene" ? "scene.json" : "index.html")
            fixture.store.select(entry.id)
            GlobalPlaybackSettings.monitorLayout = .clone
            let app = fixture.launch()
            let first = try XCTUnwrap(fixture.outputs.first)
            let last = try XCTUnwrap(fixture.outputs.last)
            XCTAssertNil(first.leader)
            XCTAssertEqual(last.leader === first, kind == "scene")
            let synced = last.syncCount
            _ = app.toggleGlobalPause()
            XCTAssertEqual(last.syncCount, synced)
            _ = app.toggleGlobalPause()
            XCTAssertEqual(last.syncCount, synced + (kind == "scene" ? 1 : 0))
            GlobalPlaybackSettings.monitorLayout = .perMonitor
            app.displaySleepEnded()
            XCTAssertEqual(last.syncCount, synced + (kind == "scene" ? 1 : 0))
        }
    }


    @MainActor func testNestedPresetMountsDependencyButRetainsOuterIdentityAndPlaybackControls() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let source = try fixture.add("movie", type: "video", file: "movie.mp4")
        let first = try fixture.addPreset("dark", dependency: source.id, values: ["factor": 2, "offset": 14])
        let last = try fixture.addPreset("bright", dependency: first.id, values: ["factor": 3, "new": true])
        let app = fixture.launch()
        XCTAssertEqual(app.libraryVM.playbackType(for: last), .video)
        XCTAssertEqual(app.libraryVM.apply(last), .applied)
        let project = try XCTUnwrap(fixture.outputs.last?.project)
        XCTAssertEqual(project.id, last.id)
        XCTAssertEqual(project.userStateID, last.userStateID)
        XCTAssertEqual(project.folderURL.lastPathComponent, source.id)
        XCTAssertEqual(project.fileName, "movie.mp4")
        XCTAssertEqual(project.presetOverrides["factor"], .number(3))
        XCTAssertEqual(project.presetOverrides["offset"], .number(14))
        XCTAssertEqual(project.presetOverrides["new"], .bool(true))
        XCTAssertEqual(app.libraryVM.videoTargetIds(), [last.id])
        let applied = try XCTUnwrap(app.libraryVM.nowPlayingEntry)
        XCTAssertEqual(applied.typeRaw, "preset")
        let type = app.libraryVM.playbackType(for: applied).storageString
        XCTAssertTrue(NowPlayingSubtitle.showsVolumeControl(typeRaw: type))
        XCTAssertTrue(NowPlayingSubtitle.showsVideoControls(typeRaw: type))
    }

    @MainActor func testScenePresetUsesVolumeOnlyAndUnrelatedVideoIsNotEdited() throws {
        let fixture = Fixture(["left", "right"])
        defer { fixture.close() }
        let source = try fixture.add("scene")
        let other = try fixture.add("movie", type: "video", file: "movie.mp4")
        let preset = try fixture.addPreset("scene-preset", dependency: source.id)
        fixture.store.select(preset.id)
        MonitorAssignmentStore(baseDirectory: fixture.root).setAssignment(other.id, for: "right")
        let app = fixture.launch()
        let applied = try XCTUnwrap(app.libraryVM.nowPlayingEntry)
        let type = app.libraryVM.playbackType(for: applied).storageString
        XCTAssertTrue(NowPlayingSubtitle.showsVolumeControl(typeRaw: type))
        XCTAssertFalse(NowPlayingSubtitle.showsVideoControls(typeRaw: type))
        XCTAssertEqual(app.libraryVM.videoTargetIds(), [preset.id])
    }

    @MainActor func testWebInteractionWaitsForSpecificPresetAndNeverOpensAnotherScreenOrVideoFallback() throws {
        let fixture = Fixture(["web", "second", "fallback"])
        defer { fixture.close() }
        let page = try fixture.add("page", type: "web", file: "index.html")
        let second = try fixture.add("second", type: "web", file: "other.html")
        let preset = try fixture.addPreset("page-preset", dependency: page.id)
        let movie = try fixture.add("movie", type: "video", file: "movie.webm")
        let monitor = MonitorAssignmentStore(baseDirectory: fixture.root)
        monitor.setAssignment(second.id, for: "second")
        monitor.setAssignment(movie.id, for: "fallback")
        var services = fixture.services
        services.canConvertVideo = { false }
        fixture.makeOutput = { _ in Media() }
        let app = AppDelegate(baseDirectory: fixture.root, services: services)
        let vm = app.libraryVM
        XCTAssertEqual(vm.playbackType(for: preset), .web)
        vm.openInteraction(for: preset, applying: true)
        let outputs = fixture.outputs.compactMap { $0 as? Media }
        guard outputs.count == 3 else { return XCTFail("Expected all three candidates") }
        XCTAssertTrue(outputs.allSatisfy { $0.interactions == 0 })
        outputs.forEach { $0.ready() }
        XCTAssertEqual(outputs.map(\.interactions), [1, 0, 0])
        vm.openInteraction(for: movie, applying: false)
        vm.openInteraction(for: page, applying: false)
        XCTAssertEqual(outputs.map(\.interactions), [1, 0, 0])
        vm.openInteraction(for: second, applying: false)
        XCTAssertEqual(outputs.map(\.interactions), [1, 1, 0])
        outputs[1].supportsInteraction = false
        vm.openInteraction(for: second, applying: false)
        XCTAssertEqual(outputs.map(\.interactions), [1, 1, 0])
        vm.openInteraction(for: page, applying: true)
        let next = try XCTUnwrap(fixture.outputs.suffix(3).first as? Media)
        next.fail()
        XCTAssertEqual(next.interactions, 0)
        XCTAssertEqual(outputs.map(\.interactions), [1, 1, 0])
    }

    @MainActor func testMissingAndCyclicPresetsLeaveExistingRendererAndSelectionUntouched() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let baseline = try fixture.add("baseline")
        let a = try fixture.addPreset("a", dependency: "b")
        _ = try fixture.addPreset("b", dependency: "a")
        let missing = try fixture.addPreset("missing", dependency: "unavailable")
        fixture.store.select(baseline.id)
        let app = fixture.launch()
        XCTAssertEqual(app.libraryVM.apply(a), .failed)
        XCTAssertEqual(app.libraryVM.apply(missing), .failed)
        XCTAssertEqual(app.activeWallpaperIDs["left"], baseline.id)
        XCTAssertEqual(app.libraryVM.selectedId, baseline.id)
        XCTAssertEqual(fixture.outputs.count, 1)
    }

    @MainActor func testFullyPinnedScreensNeverShowAnUnrenderedGlobalAsNowPlaying() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let last = try fixture.add("saved")
        let fixed = try fixture.add("pinned", type: "web", file: "index.html")
        let next = try fixture.add("pick")
        fixture.store.select(last.id)
        MonitorAssignmentStore(baseDirectory: fixture.root).setAssignment(fixed.id, for: "left")
        let app = fixture.launch()
        XCTAssertEqual(app.libraryVM.nowPlayingEntry?.id, fixed.id)
        XCTAssertEqual(app.libraryVM.appliedTitle, fixed.title)
        XCTAssertEqual(app.libraryVM.apply(next), .failed)
        XCTAssertEqual(LibraryStore(baseDirectory: fixture.root).selectedId, last.id)
        XCTAssertEqual(app.activeWallpaperIDs["left"], fixed.id)
    }


    @MainActor func testNestedPresetResolvesEachFileRelativeToItsAuthorAndPreservesPickedOverride() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let source = try fixture.add("scene")
        let metadata = #"{"type":"scene","file":"scene.json","general":{"properties":{"one":{"type":"file","value":""},"two":{"type":"file","value":""}}}}"#
        try Data(metadata.utf8).write(to: fixture.root.appendingPathComponent("scene/project.json"))
        let inner = try fixture.addPreset("inner", dependency: source.id, values: ["one": "asset.png", "two": "before.png"])
        let outer = try fixture.addPreset("outer", dependency: inner.id, values: ["two": "asset.png"])
        defer { UserPropertyStore.reset(id: outer.userStateID) }
        let first = fixture.root.appendingPathComponent("inner/asset.png")
        let second = fixture.root.appendingPathComponent("outer/asset.png")
        let picked = fixture.root.appendingPathComponent("picked.png")
        for path in [first, second, picked] { try Data([1]).write(to: path) }
        let app = fixture.launch()
        let vm = app.libraryVM
        XCTAssertEqual(vm.apply(outer), .applied)
        let mounted = try XCTUnwrap(fixture.outputs.last?.project)
        let raw = UserPropertyStore.rawOverrides(id: mounted.userStateID, presetOverrides: mounted.presetOverrides,
                                                  presetResourceRoot: mounted.presetFolderURL,
                                                  presetResourceRoots: mounted.presetResourceRoots)
        XCTAssertEqual(raw["one"] as? String, first.resolvingSymlinksInPath().path)
        XCTAssertEqual(raw["two"] as? String, second.resolvingSymlinksInPath().path)
        func values() -> [String: PropertyValue] {
            Dictionary(uniqueKeysWithValues: vm.editableProperties(for: outer).map { ($0.key, $0.value) })
        }
        XCTAssertEqual(values()["one"], .string(first.resolvingSymlinksInPath().path))
        XCTAssertEqual(values()["two"], .string(second.resolvingSymlinksInPath().path))
        vm.setProperty(key: "one", value: .string(picked.path), for: outer, fromResourcePicker: true)
        XCTAssertEqual(values()["one"], .string(picked.path))
        XCTAssertEqual(UserPropertyStore.resourceGrants(id: outer.userStateID)["one"], picked.resolvingSymlinksInPath().path)
        XCTAssertEqual(values()["two"], .string(second.resolvingSymlinksInPath().path))
    }

    @MainActor func testRemovingInstallationRevokesMediaAndScriptsWhileEditingResetPreservesConsent() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let entry = try fixture.add(UUID().uuidString)
        defer { UserPropertyStore.resetPermissions(id: entry.userStateID) }
        UserPropertyStore.setAllowsSceneScripts(true, id: entry.userStateID)
        UserPropertyStore.setAllowsWebMedia(true, id: entry.userStateID)
        let app = fixture.launch()
        app.libraryVM.resetProperties(for: entry)
        XCTAssertTrue(UserPropertyStore.allowsWebMedia(id: entry.userStateID))
        XCTAssertTrue(UserPropertyStore.allowsSceneScripts(id: entry.userStateID))
        app.libraryVM.remove(entry)
        XCTAssertFalse(UserPropertyStore.allowsWebMedia(id: entry.userStateID))
        XCTAssertFalse(UserPropertyStore.allowsSceneScripts(id: entry.userStateID))
    }


    @MainActor func testOnlyLoginItemOpenEventsRequestLoginPlaylistChanges() {
        func open(_ id: AEEventID = AEEventID(kAEOpenApplication)) -> NSAppleEventDescriptor {
            NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass), eventID: id, targetDescriptor: nil,
                                   returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        }
        XCTAssertFalse(AppDelegate.isLoginLaunch(nil))
        XCTAssertFalse(AppDelegate.isLoginLaunch(open()))
        let login = open()
        login.setParam(NSAppleEventDescriptor(enumCode: OSType(keyAELaunchedAsLogInItem)), forKeyword: AEKeyword(keyAEPropData))
        XCTAssertTrue(AppDelegate.isLoginLaunch(login))
        let direct = open()
        direct.setParam(NSAppleEventDescriptor(boolean: true), forKeyword: AEKeyword(keyAELaunchedAsLogInItem))
        XCTAssertTrue(AppDelegate.isLoginLaunch(direct))
        let service = open()
        service.setParam(NSAppleEventDescriptor(enumCode: OSType(keyAELaunchedAsServiceItem)), forKeyword: AEKeyword(keyAEPropData))
        XCTAssertFalse(AppDelegate.isLoginLaunch(service))
        let reopen = open(AEEventID(kAEReopenApplication))
        reopen.setParam(NSAppleEventDescriptor(boolean: true), forKeyword: AEKeyword(keyAELaunchedAsLogInItem))
        XCTAssertFalse(AppDelegate.isLoginLaunch(reopen))
    }

    @MainActor func testLoginPlaylistRespectsFixedDisplaysAndRunsOncePerUnpinnedScreenOnlyAtLogin() throws {
        for login in [false, true] {
            let fixture = Fixture(["fixed", "left", "right"])
            defer { fixture.close() }
            let old = try fixture.add("old")
            let primary = try fixture.add("primary")
            let secondary = try fixture.add("secondary")
            fixture.store.select(old.id)
            MonitorAssignmentStore(baseDirectory: fixture.root).setAssignment(old.id, for: "fixed")
            let list = PlaylistStore(baseDirectory: fixture.root)
            list.configuration = PlaylistConfiguration(enabled: true, mode: .logon, ids: [old.id, primary.id])
            let other = list.createPlaylist(name: "new")
            list.configuration = PlaylistConfiguration(id: other, enabled: true, mode: .logon, ids: [secondary.id])
            list.assignPlaylist(other, toScreen: "right")
            list.selectPlaylist(id: "default")
            let app = fixture.launch()
            defer { app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }
            app.startPlaylists(loginItemLaunch: login)
            let deadline = Date().addingTimeInterval(5)
            while app.hasPlaylistTimer && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
            XCTAssertFalse(app.hasPlaylistTimer)
            let expected = ["fixed": old.id, "left": login ? primary.id : old.id,
                            "right": login ? secondary.id : old.id]
            XCTAssertEqual(app.activeWallpaperIDs, expected)
            XCTAssertEqual(PlaylistStore(baseDirectory: fixture.root).currentByScreen,
                           login ? ["left": primary.id, "right": secondary.id] : [:])
            let count = fixture.outputs.count
            app.startPlaylists(loginItemLaunch: true)
            app.libraryVM.onPlaylistChanged?()
            XCTAssertFalse(app.hasPlaylistTimer)
            XCTAssertEqual(fixture.outputs.count, count)
            XCTAssertEqual(app.activeWallpaperIDs, expected)
        }
    }

    @MainActor func testSettingsChooseOnlyMatchingPresetsAndActualPlaylistMountRestoresNextCursor() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let source = try fixture.add("source")
        let other = try fixture.add("other")
        let first = try fixture.addPreset("first", dependency: source.id, values: ["value": 1])
        let nested = try fixture.addPreset("nested", dependency: first.id, values: ["value": 2])
        let mismatch = try fixture.addPreset("mismatch", dependency: other.id)
        let playlist = PlaylistStore(baseDirectory: fixture.root)
        playlist.configuration = PlaylistConfiguration(enabled: false, ids: [source.id, other.id])
        let app = fixture.launch()
        let vm = app.libraryVM
        let settings = SettingsViewModel(playlist: vm.playlist, library: vm)
        let id = settings.selectedPlaylistId
        XCTAssertEqual(settings.playlistPresetOptions(for: source.id).map(\.id), [first.id, nested.id])
        settings.setPlaylistPreset(mismatch.id, for: source.id, playlistId: id)
        XCTAssertTrue(vm.playlist.configuration.presetIDs.isEmpty)
        settings.setPlaylistPreset(nested.id, for: source.id, playlistId: id)
        XCTAssertEqual(settings.playlistConfiguration.presetIDs[source.id], nested.id)
        settings.movePlaylistEntry(source.id, offset: 1, playlistId: id)
        XCTAssertEqual(settings.playlistConfiguration.playbackIDs, [other.id, nested.id])
        settings.movePlaylistEntry(source.id, offset: -1, playlistId: id)
        vm.onAdvancePlaylist?()
        XCTAssertEqual(app.activeWallpaperIDs, ["left": nested.id])
        XCTAssertEqual(fixture.outputs.last?.project?.presetOverrides["value"], .number(2))
        XCTAssertEqual(LibraryStore(baseDirectory: fixture.root).selectedId, nested.id)
        XCTAssertEqual(PlaylistStore(baseDirectory: fixture.root).currentByScreen, ["left": nested.id])
        let restarted = fixture.launch()
        restarted.libraryVM.onAdvancePlaylist?()
        XCTAssertEqual(restarted.activeWallpaperIDs, ["left": other.id])
        vm.playlist.createPlaylist(name: "second")
        settings.setPlaylistPreset("", for: source.id, playlistId: id)
        XCTAssertEqual(vm.playlist.savedPlaylists.first?.presetIDs[source.id], nested.id)
        vm.remove(nested)
        XCTAssertEqual(vm.playlist.savedPlaylists.first?.playbackIDs, [source.id, other.id])
    }

    @MainActor func testChangedPresetSourceCannotApplyUnrelatedWallpaperFromPlaylist() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let source = try fixture.add("source")
        let other = try fixture.add("other")
        let preset = try fixture.addPreset("preferred", dependency: source.id)
        let fallback = try fixture.add("fallback")
        let playlist = PlaylistStore(baseDirectory: fixture.root)
        playlist.configuration = PlaylistConfiguration(ids: [source.id, fallback.id], presetIDs: [source.id: preset.id])
        let app = fixture.launch()
        XCTAssertEqual(app.libraryVM.playlistPresets(for: source.id).map(\.id), [preset.id])
        let metadata = ["type": "preset", "dependency": other.id]
        try JSONEncoder().encode(metadata).write(to: fixture.root.appendingPathComponent("preferred/project.json"))
        app.libraryVM.onAdvancePlaylist?()
        XCTAssertEqual(app.activeWallpaperIDs["left"], fallback.id)
        XCTAssertEqual(fixture.outputs.count, 1)
    }


    @MainActor func testPolicyStopDisposesLoadingCandidateAndRestartsOnlyAfterWake() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        GlobalPlaybackSettings.set(.stop, for: .displaySleep)
        let original = try fixture.add("first")
        let next = try fixture.add("movie", type: "video", file: "movie.mp4")
        fixture.store.select(original.id)
        let app = fixture.launch()
        fixture.makeOutput = { $0.type == .video ? Media() : Output() }
        var results: [WallpaperApplyResolution] = []
        XCTAssertEqual(app.libraryVM.apply(next) { results.append($0) }, .pending)
        let loading = try XCTUnwrap(fixture.outputs.last as? Media)
        let stale = try XCTUnwrap(loading.onPreparationEvent)
        app.displaySleepBegan()
        XCTAssertTrue(loading.tornDown)
        stale(.ready)
        XCTAssertEqual(app.libraryVM.selectedId, original.id)
        XCTAssertEqual(LibraryStore(baseDirectory: fixture.root).selectedId, original.id)
        XCTAssertTrue(results.isEmpty)
        app.displaySleepEnded()
        let renewed = try XCTUnwrap(fixture.outputs.last as? Media)
        XCTAssertFalse(renewed === loading)
        renewed.ready()
        XCTAssertEqual(results, [.applied])
        XCTAssertEqual(app.activeWallpaperIDs, ["left": next.id])
        XCTAssertEqual(LibraryStore(baseDirectory: fixture.root).selectedId, next.id)
        XCTAssertEqual(fixture.screens[0].view.subviews.count, 1)
    }

    @MainActor func testOnlyTheLoadingProjectRequestsStopAndNewerSelectionCancelsDeferredApply() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let current = try fixture.add("first")
        let pending = try fixture.add("web", type: "web", file: "index.html")
        let manual = try fixture.add("favorite")
        GlobalPlaybackSettings.set(.run, for: .displaySleep)
        GlobalPlaybackSettings.setOverride(.stop, for: .displaySleep, entryId: pending.id)
        fixture.store.select(current.id)
        let app = fixture.launch()
        let live = try XCTUnwrap(fixture.outputs.last)
        fixture.makeOutput = { $0.type == .web ? Media() : Output() }
        XCTAssertEqual(app.libraryVM.apply(pending), .pending)
        let loading = try XCTUnwrap(fixture.outputs.last as? Media)
        app.displaySleepBegan()
        XCTAssertTrue(loading.tornDown)
        XCTAssertFalse(live.tornDown)
        XCTAssertFalse(live.paused)
        XCTAssertEqual(app.libraryVM.apply(manual), .applied)
        app.displaySleepEnded()
        XCTAssertEqual(app.activeWallpaperIDs, ["left": manual.id])
        XCTAssertEqual(fixture.outputs.filter { $0 is Media }.count, 1)
    }

    @MainActor func testRevokingPermissionsDuringPreparationDiscardsTheCandidateAndItsLateEvents() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let base = try fixture.add("base")
        let web = try fixture.add(UUID().uuidString, type: "web", file: "index.html")
        defer { UserPropertyStore.resetPermissions(id: web.userStateID) }
        UserPropertyStore.setAllowsWebMedia(true, id: web.userStateID)
        fixture.store.select(base.id)
        let app = fixture.launch()
        fixture.makeOutput = { _ in Media() }
        var resolutions: [WallpaperApplyResolution] = []
        XCTAssertEqual(app.libraryVM.apply(web) { resolutions.append($0) }, .pending)
        let pending = try XCTUnwrap(fixture.outputs.last as? Media)
        let late = try XCTUnwrap(pending.onPreparationEvent)
        UserPropertyStore.setAllowsWebMedia(false, id: web.userStateID)
        app.libraryVM.refreshPlaybackPermissions(for: web)
        XCTAssertTrue(pending.tornDown)
        late(.ready)
        XCTAssertEqual(resolutions, [.cancelled])
        XCTAssertEqual(app.activeWallpaperIDs, ["left": base.id])
        XCTAssertEqual(LibraryStore(baseDirectory: fixture.root).selectedId, base.id)
    }

    @MainActor func testTerminalMediaFailureLeavesNoFalsePlayingBadgeAndCanBeRetriedExplicitly() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let page = try fixture.add("page", type: "web", file: "index.html")
        fixture.store.select(page.id)
        fixture.makeOutput = { _ in Media() }
        let app = fixture.launch()
        let media = try XCTUnwrap(fixture.outputs.last as? Media)
        media.ready()
        XCTAssertEqual(app.libraryVM.nowPlayingEntry?.id, page.id)
        media.fail()
        XCTAssertTrue(media.tornDown)
        XCTAssertTrue(app.activeWallpaperIDs.isEmpty)
        XCTAssertNil(app.libraryVM.nowPlayingEntry)
        XCTAssertNil(app.libraryVM.selectedId)
        XCTAssertEqual(LibraryStore(baseDirectory: fixture.root).selectedId, page.id)
        app.displaySleepBegan()
        app.displaySleepEnded()
        XCTAssertEqual(fixture.outputs.count, 1)
        XCTAssertEqual(app.libraryVM.apply(page), .pending)
        let retry = try XCTUnwrap(fixture.outputs.last as? Media)
        XCTAssertFalse(retry === media)
        retry.ready()
        XCTAssertEqual(app.libraryVM.nowPlayingEntry?.id, page.id)
        XCTAssertEqual(app.libraryVM.selectedId, page.id)
    }

    @MainActor func testMovieFailureDuringManualPauseAdvancesTheWaitingPlaylistOnceOnResume() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let video = try fixture.add("movie", type: "video", file: "movie.mp4")
        let next = try fixture.add("next")
        fixture.store.select(video.id)
        PlaylistStore(baseDirectory: fixture.root).configuration =
            PlaylistConfiguration(enabled: true, ids: [video.id, next.id], videoSequence: true)
        fixture.makeOutput = { $0.type == .video ? Media() : Output() }
        let app = fixture.launch()
        let media = try XCTUnwrap(fixture.outputs.last as? Media)
        media.ready()
        XCTAssertEqual(app.libraryVM.onTogglePause?(), true)
        media.fail()
        XCTAssertEqual(fixture.outputs.count, 1)
        XCTAssertEqual(app.libraryVM.onTogglePause?(), false)
        XCTAssertEqual(app.activeWallpaperIDs, ["left": next.id])
        XCTAssertEqual(PlaylistStore(baseDirectory: fixture.root).currentByScreen["left"], next.id)
        XCTAssertEqual(fixture.outputs.count, 2)
        _ = app.libraryVM.onTogglePause?()
        _ = app.libraryVM.onTogglePause?()
        XCTAssertEqual(fixture.outputs.count, 2)
    }

    @MainActor func testFailureOnOneCloneKeepsOtherCloneSelectedAndTransfersSound() throws {
        let fixture = Fixture(["left", "right"])
        defer { fixture.close() }
        GlobalPlaybackSettings.monitorLayout = .clone
        let page = try fixture.add("page", type: "web", file: "index.html")
        fixture.store.select(page.id)
        fixture.makeOutput = { _ in Media() }
        let app = fixture.launch()
        let first = try XCTUnwrap(fixture.outputs.first as? Media)
        let second = try XCTUnwrap(fixture.outputs.last as? Media)
        first.ready()
        second.ready()
        XCTAssertTrue(first.audioEnabled)
        XCTAssertFalse(second.audioEnabled)
        first.fail()
        XCTAssertEqual(app.activeWallpaperIDs, ["right": page.id])
        XCTAssertEqual(app.libraryVM.nowPlayingEntry?.id, page.id)
        XCTAssertEqual(app.libraryVM.selectedId, page.id)
        XCTAssertTrue(second.audioEnabled)
        XCTAssertFalse(second.tornDown)
    }

    @MainActor func testPresetInheritingAnApplicationCannotBeAssignedAsPlayable() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let program = try fixture.add("windows", type: "application", file: "wall.exe")
        let inner = try fixture.addPreset("inner", dependency: program.id)
        let outer = try fixture.addPreset("outer", dependency: inner.id)
        let app = fixture.launch()
        XCTAssertEqual(app.libraryVM.playbackType(for: outer), .application)
        XCTAssertFalse(app.libraryVM.isSupported(outer))
        XCTAssertNil(app.libraryVM.supportedEntry(forId: outer.id))
        XCTAssertFalse(app.libraryVM.isUsableWorkshopEntry(outer))
        XCTAssertEqual(app.libraryVM.apply(outer), .failed)
        XCTAssertTrue(fixture.outputs.isEmpty)
    }

}
