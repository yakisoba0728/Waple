import AppKit
import Metal
import XCTest
@testable import WapleCore
@testable import WapleRender

final class AuditCameraPathTests: XCTestCase {
    private func mount(_ dir: URL, orthographic: Bool, fade: Bool) throws -> SceneRenderer {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal") }
        let ortho = orthographic ? #"{"width":64,"height":64}"# : "null"
        let scene = """
        {"camera":{"eye":"0 0 8","center":"0 0 0","up":"0 1 0","paths":["scripts/path.json"]},
         "general":{"orthogonalprojection":\(ortho),"camerafade":\(fade),"clearcolor":"0 0 1"},
         "objects":[{"name":"anchor","origin":"-1000 0 0","text":"W"}]}
        """
        let path = #"""
        {"paths":[{"duration":2,"transforms":[
            {"timestamp":0,"eye":"2 0 8","center":"2 0 0","up":"0 1 0","zoom":1},
            {"timestamp":2,"eye":"6 0 8","center":"6 0 0","up":"0 1 0","zoom":3}
        ]}]}
        """#
        try encodePkg([("renamed.json", Data(scene.utf8)), ("scripts/path.json", Data(path.utf8))])
            .write(to: dir.appendingPathComponent("scene.pkg"))
        let renderer = SceneRenderer()
        try renderer.mountOffscreen(project: project(id: UUID().uuidString, fileName: "renamed.json", dir: dir)
            .with(type: .scene, presetOverrides: ["schemecolor": .string("1 0 0")]))
        renderer.pause()
        return renderer
    }

    func testCameraPlaybackUsesAuthoredPathAndSchemeFadeInBothProjections() throws {
        for ortho in [false, true] {
            let dir = try tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let renderer = try mount(dir, orthographic: ortho, fade: true)
            defer { renderer.teardown() }
            if ortho {
                XCTAssertEqual(renderer.resolvedCameraEye2D(at: 1).x, 4, accuracy: 0.0001)
                XCTAssertEqual(renderer.cameraZoom(at: 1), 2, accuracy: 0.0001)
            } else {
                XCTAssertEqual(try XCTUnwrap(renderer.resolveCamera3DFrame(at: 1)).eye.x, 4, accuracy: 0.0001)
            }
            let files = renderer.captureFrames(width: 64, height: 64, times: [0, 1, 2], toDir: dir)
            XCTAssertEqual(files.count, 3)
            for (i, file) in files.enumerated() {
                let bitmap = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: file)))
                let color = try XCTUnwrap(bitmap.colorAt(x: 32, y: 32))
                XCTAssertEqual(color.redComponent, i == 1 ? 0 : 0.7, accuracy: 0.02)
                XCTAssertEqual(color.blueComponent, i == 1 ? 1 : 0, accuracy: 0.02)
            }
        }
    }

    func testDisablingFadeKeepsCameraMotionAndDoesNotTintFirstFrame() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let renderer = try mount(dir, orthographic: false, fade: false)
        defer { renderer.teardown() }
        let frame = try XCTUnwrap(renderer.captureFrames(width: 32, height: 32, times: [0], toDir: dir).first)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: frame)))
        XCTAssertGreaterThan(try XCTUnwrap(bitmap.colorAt(x: 16, y: 16)).blueComponent, 0.95)
        XCTAssertEqual(try XCTUnwrap(renderer.resolveCamera3DFrame(at: 1)).eye.x, 4, accuracy: 0.0001)
    }
}
