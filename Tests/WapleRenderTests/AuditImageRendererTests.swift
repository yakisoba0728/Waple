import AppKit
import XCTest
@testable import WapleCore
@testable import WapleRender

@MainActor
final class AuditImageRendererTests: XCTestCase {
    private func project(_ dir: URL, _ file: String) -> WallpaperProject {
        WallpaperProject(id: UUID().uuidString, type: .unknown("image"), fileName: file,
                         previewName: nil, title: "Still", tags: [], contentRating: nil,
                         workshopId: nil, dependency: nil, folderURL: dir)
    }

    func testFactoryMountFitModesCaptureAndRetirement() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "image-render-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let previous = SceneRenderSettings.defaults
        SceneRenderSettings.defaults = defaults
        defer { SceneRenderSettings.defaults = previous; defaults.removePersistentDomain(forName: suite) }

        let png = try XCTUnwrap(OffscreenCapture.png(rgba: [255, 0, 0, 255, 0, 0, 255, 255], width: 2, height: 1))
        try png.write(to: dir.appendingPathComponent("sample.png"))
        let item = project(dir, "sample.png")
        let renderer = try XCTUnwrap(RendererFactory.makeRenderer(for: item))
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        for (mode, gravity) in [(FitMode.fit, CALayerContentsGravity.resizeAspect),
                                (.fill, .resizeAspectFill), (.stretch, .resize)] {
            SceneRenderSettings.fitMode = mode
            try renderer.mount(in: container, project: item)
            XCTAssertEqual(container.subviews.count, 1)
            let layer = try XCTUnwrap(container.subviews.first?.layer)
            XCTAssertEqual(layer.contentsGravity, gravity)
            XCTAssertNotNil(layer.contents)
            renderer.pause()
            XCTAssertFalse(renderer.isPlayingAudio)
            renderer.resume()
        }
        let capture = try XCTUnwrap(renderer as? WallpaperFrameCapturing)
        let result = expectation(description: "decoded still")
        capture.captureCurrentImage { image in
            XCTAssertEqual(image?.size, NSSize(width: 2, height: 1))
            result.fulfill()
        }
        wait(for: [result], timeout: 1)
        renderer.teardown()
        XCTAssertTrue(container.subviews.isEmpty)
        let retired = expectation(description: "retired")
        capture.captureCurrentImage { image in XCTAssertNil(image); retired.fulfill() }
        wait(for: [retired], timeout: 1)
    }

    func testCorruptImageAndInvalidPathCannotMount() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("invalid".utf8).write(to: dir.appendingPathComponent("bad.png"))
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 64, height: 64))
        for name in ["bad.png", "../bad.png", "index.html"] {
            let item = project(dir, name)
            if let renderer = RendererFactory.makeRenderer(for: item) {
                XCTAssertThrowsError(try renderer.mount(in: view, project: item))
            }
            XCTAssertTrue(view.subviews.isEmpty)
        }
    }
}
