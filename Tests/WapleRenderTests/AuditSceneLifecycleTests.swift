import AppKit
import MetalKit
import XCTest
@testable import WapleCore
@testable import WapleRender

@MainActor
final class AuditSceneLifecycleTests: XCTestCase {
    private struct QuietProvider: NowPlayingProvider {
        func fetch() -> NowPlayingInfo? { nil }
    }

    private func project(at directory: URL, script: String = "") throws -> WallpaperProject {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal") }
        let object: [String: Any] = ["id": 1, "image": "models/a.json", "name": "control",
            "origin": "32 18 0", "size": "64 36", "visible": ["value": true, "script": script]]
        let root: [String: Any] = ["general": ["orthogonalprojection": ["width": 64, "height": 36]],
                                   "objects": [object]]
        let pkg = encodePkg([
            ("scene.json", try JSONSerialization.data(withJSONObject: root)),
            ("models/a.json", Data(#"{"material":"materials/a.json"}"#.utf8)),
            ("materials/a.json", Data(#"{"passes":[{"textures":["a"]}]}"#.utf8)),
            ("materials/a.tex", solidTex(128, 128, 128))
        ])
        try pkg.write(to: directory.appendingPathComponent("scene.pkg"))
        return WallpaperProject(id: UUID().uuidString, type: .scene, fileName: "scene.pkg", previewName: nil,
            title: "Audit", tags: [], contentRating: nil, workshopId: nil, dependency: nil, folderURL: directory)
    }

    func testSecondaryOutputSwitchKeepsSceneTransportAndRespectsPolicyMute() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal") }
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let scene = #"""
        {"camera":{"eye":"0 0 8","center":"0 0 0","up":"0 1 0"},"general":{"fov":50},
         "objects":[{"id":10,"image":"models/a.json","origin":"3 0 0","size":"2 2"},
           {"id":11,"name":"near","parent":10,"origin":"1 0 8","sound":["silent.wav"],"playbackmode":"loop",
            "volume":0.8,"spatialization":true,"mindistance":2,"attenuation":1},
           {"id":12,"name":"plain","origin":"100 0 0","sound":["silent.wav"],"playbackmode":"loop","volume":0.5}]}
        """#
        try encodePkg([
            ("scene.json", Data(scene.utf8)),
            ("models/a.json", Data(#"{"material":"materials/a.json"}"#.utf8)),
            ("materials/a.json", Data(#"{"passes":[{"textures":["a"]}]}"#.utf8)),
            ("materials/a.tex", solidTex(128, 128, 128)),
            ("silent.wav", SceneAudioPlayerTests.silentWAV(seconds: 1))
        ]).write(to: dir.appendingPathComponent("scene.pkg"))
        let project = WallpaperProject(id: UUID().uuidString, type: .scene, fileName: "scene.pkg", previewName: nil,
            title: "Silent", tags: [], contentRating: nil, workshopId: nil, dependency: nil, folderURL: dir)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 64, height: 64),
                              styleMask: .borderless, backing: .buffered, defer: false)
        let renderer = SceneRenderer()
        defer { renderer.teardown() }
        renderer.screenID = "isolated-secondary"
        renderer.setAudioOutputEnabled(false)
        try renderer.mount(in: XCTUnwrap(window.contentView), project: project)
        XCTAssertTrue(renderer.is3D)
        let player = try XCTUnwrap(renderer.sceneAudio)
        renderer.applyLiveMediaSettings(volume: 0.5, rate: 1)
        XCTAssertEqual(player.playerCount, 2)
        XCTAssertFalse(renderer.isPlayingAudio)
        XCTAssertEqual(try XCTUnwrap(player.playbackMix(name: "near")).volume, 0)
        renderer.setAudioOutputEnabled(true)
        XCTAssertTrue(renderer.isPlayingAudio)
        let right = try XCTUnwrap(player.playbackMix(name: "near"))
        XCTAssertEqual(right.pan, 1, accuracy: 0.001)
        XCTAssertEqual(right.volume, 0.2, accuracy: 0.001)
        let plain = try XCTUnwrap(player.playbackMix(name: "plain"))
        XCTAssertEqual(plain.pan, 0)
        XCTAssertEqual(plain.volume, 0.25, accuracy: 0.001)
        renderer.updateSceneListener(player, camera: .init(eye: SIMD3(5, 0, 8), center: SIMD3(5, 0, 0),
                                                         up: SIMD3(0, 1, 0), fov: 50), eye2D: .zero)
        let left = try XCTUnwrap(player.playbackMix(name: "near"))
        XCTAssertEqual(left.pan, -1, accuracy: 0.001)
        XCTAssertEqual(left.volume, 0.4, accuracy: 0.001)
        renderer.setPolicyMuted(true)
        renderer.setAudioOutputEnabled(false)
        renderer.setPolicyMuted(false)
        XCTAssertFalse(renderer.isPlayingAudio)
        XCTAssertEqual(try XCTUnwrap(player.playbackMix(name: "near")).volume, 0)
        renderer.setAudioOutputEnabled(true)
        renderer.pause()
        XCTAssertFalse(renderer.isPlayingAudio)
        renderer.resume()
        XCTAssertTrue(renderer.isPlayingAudio)
        XCTAssertTrue(renderer.sceneAudio === player)
        XCTAssertEqual(try XCTUnwrap(player.playbackMix(name: "near")).volume, 0.4, accuracy: 0.001)
    }

    func testTwoMountedDisplaysMigrateThenPersistSeparateValuesAndOneGlobal() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let project = try project(at: dir)
        let base = dir.appendingPathComponent("storage")
        do {
            let legacy = ScriptLocalStorage(sceneId: project.userStateID, baseDirectory: base)
            legacy.set(key: "value", json: "4")
            legacy.flush()
        }
        let frame = NSRect(x: 0, y: 0, width: 64, height: 36)
        let windows = (0..<2).map { _ in NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false) }
        for initial in [true, false] {
            let renderers = [SceneRenderer(), SceneRenderer()]
            defer { renderers.forEach { $0.teardown() } }
            for index in renderers.indices {
                renderers[index].scriptStorageDirectory = base
                renderers[index].screenID = ["screen/a", "screen-a"][index]
                try renderers[index].mount(in: XCTUnwrap(windows[index].contentView), project: project)
            }
            let a = try XCTUnwrap(renderers[0].sceneScript?.context)
            let b = try XCTUnwrap(renderers[1].sceneScript?.context)
            if initial {
                XCTAssertEqual(a.evaluateScript("localStorage.get('value')")?.toInt32(), 4)
                XCTAssertEqual(b.evaluateScript("localStorage.get('value')")?.toInt32(), 4)
                a.evaluateScript("localStorage.set('value', 12); localStorage.set('shared', 7, 'global')")
                b.evaluateScript("localStorage.clear('screen')")
            }
            XCTAssertEqual(a.evaluateScript("localStorage.get('value')")?.toInt32(), 12)
            XCTAssertEqual(b.evaluateScript("localStorage.get('value') === undefined")?.toBool(), true)
            XCTAssertEqual(b.evaluateScript("localStorage.get('shared', 'global')")?.toInt32(), 7)
        }
    }

    func testPauseSuppressesMediaAndClickAndQueuedLayerWakeUntilExplicitResume() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let project = try project(at: dir, script: """
        shared.hits=0;
        export function cursorClick(e){ shared.hits++; }
        export function mediaPropertiesChanged(e){ shared.hits++; }
        """)
        let renderer = SceneRenderer()
        renderer.nowPlayingProvider = QuietProvider()
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 64, height: 36))
        try renderer.mount(in: container, project: project)
        defer { renderer.teardown() }
        let context = try XCTUnwrap(renderer.sceneScript?.context)
        let view = try XCTUnwrap(container.subviews.first as? MTKView)
        let poller = try XCTUnwrap(renderer.mediaPoller)
        XCTAssertTrue(poller.isRunningForTesting)
        context.evaluateScript("thisScene.createLayer({name:'new', text:'Hello', origin:'32 18 0'})")
        renderer.consumeSceneRuntimeCommands()
        XCTAssertEqual(renderer.textLayers.count, 1)
        renderer.pause()
        let hits = context.evaluateScript("shared.hits")?.toInt32() ?? -1
        renderer.simulateCursorClick(x: 32, y: 18)
        poller.onProperties?(NowPlayingInfo(state: .playing))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))
        XCTAssertEqual(context.evaluateScript("shared.hits")?.toInt32(), hits)
        XCTAssertNil(renderer.clickMonitor)
        XCTAssertFalse(poller.isRunningForTesting)
        XCTAssertTrue(view.isPaused)
        renderer.resume()
        XCTAssertTrue(poller.isRunningForTesting)
        XCTAssertFalse(view.isPaused)
        renderer.simulateCursorClick(x: 32, y: 18)
        XCTAssertEqual(context.evaluateScript("shared.hits")?.toInt32(), hits + 1)
    }
}

extension AuditSceneLifecycleTests {
    func testCloneSyncAlignsOnlyRunningSceneClocksWithoutCopyingScriptState() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let project = try project(at: dir, script: "export function update(v){return String(engine.runtime);}")
        let frame = NSRect(x: 0, y: 0, width: 64, height: 36)
        let a = SceneRenderer(), b = SceneRenderer()
        defer { a.teardown(); b.teardown() }
        try a.mount(in: NSView(frame: frame), project: project)
        try b.mount(in: NSView(frame: frame), project: project)
        a.sceneScript?.context.evaluateScript("shared.unique=1")
        b.sceneScript?.context.evaluateScript("shared.unique=2")
        a.startTime -= 3
        b.pause()
        let synchronizer = try XCTUnwrap((b as WallpaperRenderer) as? ClonePlaybackSynchronizing)
        synchronizer.synchronizePlayback(with: a)
        XCTAssertNotEqual(a.startTime, b.startTime)
        b.resume()
        synchronizer.synchronizePlayback(with: a)
        XCTAssertEqual(a.startTime, b.startTime)
        XCTAssertEqual(b.sceneScript?.context.evaluateScript("shared.unique")?.toInt32(), 2)
    }
}
