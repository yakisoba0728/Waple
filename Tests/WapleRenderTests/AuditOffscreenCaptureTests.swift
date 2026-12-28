import XCTest
import AppKit
import Metal
import WapleCore
@testable import WapleRender

final class AuditOffscreenCaptureTests: XCTestCase {
    private func makeScene(in root: URL) throws -> WallpaperProject {
        try Data(#"{"type":"scene","file":"scene.json"}"#.utf8).write(to: root.appendingPathComponent("project.json"))
        try Data(#"{"general":{"orthogonalprojection":{"width":64,"height":32},"clearcolor":"0.25 0.5 0.75","cameraparallax":true},"objects":[]}"#.utf8)
            .write(to: root.appendingPathComponent("scene.json"))
        return try ProjectJSONParser.parse(folderURL: root)
    }

    @MainActor func testRepeatedAndCloseCaptureTimesKeepSeparateFiles() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal") }
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = try makeScene(in: root)
        let times: [Float] = [0.03, 0.01, 0.01, 2, 2]
        let urls = try OffscreenCapture.scene(project: project, width: 64, height: 32, times: times, toDir: root)
        XCTAssertEqual(urls.count, times.count)
        XCTAssertEqual(Set(urls).count, times.count)
        XCTAssertEqual(urls.first?.lastPathComponent, OffscreenCapture.frameFileName(for: 0.01, among: times))
        XCTAssertTrue(urls.contains { $0.lastPathComponent == "frame_t2.0.png" })
        for url in urls { XCTAssertNotNil(NSBitmapImageRep(data: try Data(contentsOf: url))) }
    }

    func testLimitsAndFloatStepCanNeverStallAtAnUnrepresentableIncrement() {
        XCTAssertTrue(OffscreenCapture.validSize(width: 16_384, height: 2_048))
        XCTAssertFalse(OffscreenCapture.validSize(width: 16_384, height: 2_049))
        XCTAssertFalse(OffscreenCapture.validSize(width: Int.max, height: Int.max))
        XCTAssertTrue(OffscreenCapture.validTimes(Array(repeating: 600, count: 64)))
        XCTAssertFalse(OffscreenCapture.validTimes([Float(600).nextUp]))
        var time: Float = 0, steps = 0
        OffscreenCapture.advance(clock: &time, to: 600, step: 1 / 30) { delta, next in
            XCTAssertGreaterThan(delta, 0)
            XCTAssertTrue(next.isFinite)
            steps += 1
        }
        XCTAssertEqual(time, 600, accuracy: 0.0001)
        XCTAssertTrue((17_999...18_003).contains(steps))
        for step: Float in [0, -.infinity, .nan, -1, .leastNonzeroMagnitude] {
            var clock: Float = 400
            OffscreenCapture.advance(clock: &clock, to: 600, step: step) { _, _ in XCTFail("invalid step") }
            XCTAssertEqual(clock, 400)
        }
        var enormous: Float = 0
        OffscreenCapture.advance(clock: &enormous, to: .greatestFiniteMagnitude, step: 1 / 30) { _, _ in
            XCTFail("out-of-range target must not start the simulation")
        }
        XCTAssertEqual(enormous, 0)
    }

    @MainActor func testScriptGateIsAppliedBeforeTheFirstCapturedPixelAndDefaultsToEnabled() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal") }
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let scene = #"""
        {"general":{"orthogonalprojection":{"width":64,"height":32},"clearcolor":"0 0 0"},"objects":[
         {"id":1,"image":"models/solid.json","origin":"32 16 0","size":"64 32","visible":{"value":true,
          "script":"export function update(v){return false;}"}}]}
        """#
        try encodePkg([
            ("scene.json", Data(scene.utf8)),
            ("models/solid.json", Data(#"{"material":"materials/solid.json"}"#.utf8)),
            ("materials/solid.json", Data(#"{"passes":[{"textures":["solid"]}]}"#.utf8)),
            ("materials/solid.tex", solidTex(255, 0, 0))
        ]).write(to: root.appendingPathComponent("scene.pkg"))
        let project = project(id: UUID().uuidString, fileName: "scene.json", dir: root).with(type: .scene)
        func red(_ urls: [URL]) throws -> CGFloat {
            let url = try XCTUnwrap(urls.first)
            let image = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: url)))
            return try XCTUnwrap(image.colorAt(x: 32, y: 16)).redComponent
        }
        XCTAssertLessThan(try red(OffscreenCapture.scene(project: project, width: 64, height: 32,
                                                        times: [0], toDir: root)), 0.05)
        XCTAssertGreaterThan(try red(OffscreenCapture.scene(project: project, width: 64, height: 32,
                                                           times: [0], toDir: root, scriptsEnabled: false)), 0.95)
    }

    @MainActor func testCapturePinsAreScopedToTheSynchronousMountThread() {
        let epoch = TextScriptEngine.captureDateEpochMillis
        let seed = TextScriptEngine.captureRandomSeed
        defer {
            TextScriptEngine.captureDateEpochMillis = epoch
            TextScriptEngine.captureRandomSeed = seed
        }
        TextScriptEngine.captureDateEpochMillis = 123
        TextScriptEngine.captureRandomSeed = 456
        let complete = expectation(description: "background script generation")
        DispatchQueue.global(qos: .userInitiated).async {
            XCTAssertNil(TextScriptEngine.captureDateEpochMillis)
            XCTAssertNil(TextScriptEngine.captureRandomSeed)
            complete.fulfill()
        }
        wait(for: [complete], timeout: 5)
        XCTAssertEqual(TextScriptEngine.captureDateEpochMillis, 123)
        XCTAssertEqual(TextScriptEngine.captureRandomSeed, 456)
    }

    @MainActor func testCaptureRejectsInvalidBatchBeforeMountOrWritingAPartialFrame() throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = try makeScene(in: root)
        let invalid: [[Float]] = [[], [0, -1], [0, .nan], [0, .infinity], [601],
                                 .init(repeating: 0, count: 65)]
        for times in invalid {
            XCTAssertThrowsError(try OffscreenCapture.scene(project: project, times: times, toDir: root))
        }
        XCTAssertThrowsError(try OffscreenCapture.scene(project: project, width: 0, toDir: root))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("frame_t0.0.png").path))
    }

    func testBackgroundMountCaptureAndTeardownUseNoViewOrInputSource() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal") }
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = try makeScene(in: root)
        let complete = expectation(description: "viewless Metal capture")
        DispatchQueue.global(qos: .userInitiated).async {
            defer { complete.fulfill() }
            let renderer = SceneRenderer()
            defer { renderer.teardown() }
            do {
                XCTAssertFalse(Thread.isMainThread)
                try renderer.mountOffscreen(project: project, drawableSize: CGSize(width: 64, height: 32))
                XCTAssertNil(renderer.mtkView)
                XCTAssertNil(renderer.clickMonitor)
                XCTAssertNil(renderer.mediaPoller)
                renderer.pause()
                let urls = renderer.captureFrames(width: 64, height: 32, times: [0, 600], toDir: root)
                XCTAssertEqual(urls.count, 2)
                XCTAssertTrue(renderer.captureFrames(width: 64, height: 32, times: [0, 601], toDir: root).isEmpty)
            } catch { XCTFail("Offscreen mount failed \(error)") }
        }
        wait(for: [complete], timeout: 20)
    }
}
