import AppKit
import AVFoundation
import Metal
import XCTest
@testable import Waple
import WapleCore
import WapleLibrary
import WaplePolicy
@testable import WapleRender

@MainActor
final class DesktopStillTests: XCTestCase {
    typealias Fixture = DesktopPlaybackTests.Fixture
    typealias Display = StillWallpaper.Display

    func testLossyFileNameSanitizationNeverAliasesProjects() {
        let dir = URL(fileURLWithPath: "/tmp/still")
        let ids = ["a-b", "a_b", "a/B", "a.b", "A-B", "a b", "🙂", "❌", String(repeating: "가", count: 150)]
        let names = ids.map { StillWallpaper.outputURL(projectId: $0, size: CGSize(width: 48, height: 48),
                                                       stillDir: dir).lastPathComponent.lowercased() }
        XCTAssertEqual(Set(names).count, ids.count)
        XCTAssertTrue(names.allSatisfy { $0.utf8.count <= 255 && !$0.contains("/") })
    }

    private func pattern() throws -> CGImage {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let c = try XCTUnwrap(CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8,
            bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        c.setFillColor(try XCTUnwrap(CGColor(colorSpace: space, components: [1, 0, 0, 1])))
        c.fill(CGRect(x: 0, y: 0, width: 8, height: 16))
        c.setFillColor(try XCTUnwrap(CGColor(colorSpace: space, components: [0, 1, 0, 1])))
        c.fill(CGRect(x: 8, y: 8, width: 8, height: 8))
        c.setFillColor(try XCTUnwrap(CGColor(colorSpace: space, components: [0, 0, 1, 1])))
        c.fill(CGRect(x: 8, y: 0, width: 8, height: 8))
        return try XCTUnwrap(c.makeImage())
    }

    private let displays = [
        Display(key: "left", frame: CGRect(x: -8, y: -8, width: 8, height: 16), scale: 2),
        Display(key: "top", frame: CGRect(x: 0, y: 0, width: 8, height: 8), scale: 1.5),
        Display(key: "bottom", frame: CGRect(x: 0, y: -8, width: 8, height: 8), scale: 1)
    ]

    private func centerColor(of image: CGImage) throws -> [Int] {
        let source = try XCTUnwrap(image.cropping(to: CGRect(x: image.width / 2, y: image.height / 2, width: 1, height: 1)))
        let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
            bytesPerRow: 4, space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        context.draw(source, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        return [Int(bytes[0]), Int(bytes[1]), Int(bytes[2])]
    }

    private func assertPublishedPattern(_ published: [String: URL]) throws {
        XCTAssertEqual(Set(published.keys), Set(displays.map(\.key)))
        XCTAssertEqual(Set(published.values).count, displays.count)
        for display in displays {
            let file = try XCTUnwrap(published[display.key])
            let rep = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: file)))
            XCTAssertEqual(rep.pixelsWide, Int(display.frame.width * display.scale))
            XCTAssertEqual(rep.pixelsHigh, Int(display.frame.height * display.scale))
            let color = try centerColor(of: XCTUnwrap(rep.cgImage))
            XCTAssertEqual(color[0], display.key == "left" ? 255 : 0, accuracy: 2)
            XCTAssertEqual(color[1], display.key == "top" ? 255 : 0, accuracy: 2)
            XCTAssertEqual(color[2], display.key == "bottom" ? 255 : 0, accuracy: 2)
        }
    }

    func testStretchProjectsOneWebFrameOntoThreePhysicalDisplaysWithDifferentScales() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        GlobalPlaybackSettings.monitorLayout = .stretch
        let entry = try fixture.add("site", type: "web", file: "index.html")
        fixture.store.select(entry.id)
        let capture = DesktopPlaybackTests.Frame()
        fixture.makeOutput = { _ in capture }
        var services = fixture.services
        services.stillDisplays = { self.displays }
        var files = [String: URL]()
        let done = expectation(description: "one web snapshot published to the displays")
        services.publishStills = { images, automatic in
            XCTAssertFalse(automatic)
            files = images
            done.fulfill()
        }
        let app = AppDelegate(baseDirectory: fixture.root, services: services)
        app.restoreLastWallpaper()
        app.setStillWallpaper()
        let image = try pattern()
        try XCTUnwrap(capture.release)(NSImage(cgImage: image, size: NSSize(width: 16, height: 16)))
        wait(for: [done], timeout: 8)
        try assertPublishedPattern(files)
    }

    func testImageWithoutPreviewUsesOriginalAndPreservesStretchCoordinates() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        GlobalPlaybackSettings.monitorLayout = .stretch
        let entry = try fixture.add("photo", type: "image", file: "image.png")
        let original = fixture.root.appendingPathComponent("photo/image.png")
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: pattern()).representation(using: .png, properties: [:]))
        try png.write(to: original)
        fixture.store.select(entry.id)
        var services = fixture.services
        services.stillDisplays = { self.displays }
        var files = [String: URL]()
        let done = expectation(description: "image rendered")
        services.publishStills = { images, _ in files = images; done.fulfill() }
        let app = AppDelegate(baseDirectory: fixture.root, services: services)
        app.restoreLastWallpaper()
        app.setStillWallpaper()
        wait(for: [done], timeout: 8)
        try assertPublishedPattern(files)
        XCTAssertEqual(try Data(contentsOf: original), png)
    }

    func testSceneStillUsesEachPhysicalScaleAndPublishesOnlyTheLatestRequest() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal") }
        let fixture = Fixture(["left", "right"])
        defer { fixture.close() }
        let entry = try fixture.add("scene")
        let data = Data(#"{"general":{"orthogonalprojection":{"width":64,"height":36}},"objects":[]}"#.utf8)
        try data.write(to: fixture.root.appendingPathComponent("scene/scene.json"))
        fixture.store.select(entry.id)
        var services = fixture.services
        let frame = CGRect(x: 0, y: 0, width: 64, height: 36)
        services.stillDisplays = {
            [Display(key: "left", frame: frame, scale: 1), Display(key: "right", frame: frame, scale: 2)]
        }
        var files = [String: URL]()
        let done = expectation(description: "newest request published")
        done.assertForOverFulfill = true
        services.publishStills = { images, _ in files = images; done.fulfill() }
        let app = AppDelegate(baseDirectory: fixture.root, services: services)
        app.restoreLastWallpaper()
        app.setStillWallpaper()
        app.setStillWallpaper()
        wait(for: [done], timeout: 20)
        XCTAssertNotEqual(files["left"], files["right"])
        for (key, scale) in [("left", 1), ("right", 2)] {
            let png = try Data(contentsOf: XCTUnwrap(files[key]))
            let image = try XCTUnwrap(NSBitmapImageRep(data: png))
            XCTAssertEqual(image.pixelsWide, scale * 64)
            XCTAssertEqual(image.pixelsHigh, scale * 36)
        }
    }

    private func makeMovie(at url: URL) throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64])
        let adapter = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input,
            sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 64])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? RendererError.unsupportedCodec }
        writer.startSession(atSourceTime: .zero)
        for n in 0..<4 {
            let deadline = Date(timeIntervalSinceNow: 5)
            while !input.isReadyForMoreMediaData && writer.status == .writing && Date() < deadline {
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
            }
            var output: CVPixelBuffer?
            let pool = try XCTUnwrap(adapter.pixelBufferPool)
            guard input.isReadyForMoreMediaData, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &output) == 0,
                  let output else { throw RendererError.unsupportedCodec }
            CVPixelBufferLockBaseAddress(output, [])
            memset(CVPixelBufferGetBaseAddress(output), 255, CVPixelBufferGetBytesPerRow(output) * 64)
            CVPixelBufferUnlockBaseAddress(output, [])
            guard adapter.append(output, withPresentationTime: CMTime(value: Int64(n), timescale: 10)) else {
                throw writer.error ?? RendererError.unsupportedCodec
            }
        }
        input.markAsFinished()
        let written = expectation(description: "source movie produced")
        writer.finishWriting { written.fulfill() }
        wait(for: [written], timeout: 8)
        XCTAssertEqual(writer.status, .completed)
    }

    func testConvertedPlaybackFileFeedsStillWithoutProjectPreview() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let entry = try fixture.add("movie", type: "video", file: "input.webm")
        let converted = fixture.root.appendingPathComponent("output.mp4")
        try makeMovie(at: converted)
        let window = NSWindow(contentRect: fixture.screens[0].view.frame, styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.contentView = fixture.screens[0].view
        defer { window.contentView = nil }
        var services = fixture.services
        services.canConvertVideo = { true }
        services.convertVideo = { _, finish in finish(converted) }
        services.makeRenderer = { RendererFactory.makeRenderer(for: $0, preparedVideoURL: $1) }
        services.stillDisplays = { [Display(key: "left", frame: CGRect(x: 0, y: 0, width: 64, height: 64), scale: 1)] }
        let mounted = expectation(description: "first frame decoded")
        let captured = expectation(description: "converted playback frame captured")
        var files = [String: URL]()
        services.publishStills = { images, _ in files = images; captured.fulfill() }
        let app = AppDelegate(baseDirectory: fixture.root, services: services)
        defer { app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }
        XCTAssertEqual(app.libraryVM.apply(entry) { result in
            XCTAssertEqual(result, .applied)
            mounted.fulfill()
        }, .pending)
        wait(for: [mounted], timeout: 12)
        app.setStillWallpaper()
        wait(for: [captured], timeout: 8)
        let png = try Data(contentsOf: XCTUnwrap(files["left"]))
        let image = try XCTUnwrap(NSBitmapImageRep(data: png))
        XCTAssertEqual(image.pixelsWide, 64)
        XCTAssertGreaterThan(try XCTUnwrap(image.colorAt(x: 30, y: 30)?.usingColorSpace(.sRGB)).redComponent, 0.95)
    }

    func testRawImageImportCopiesAndDisplaysIndependentImageWithLocalizedTypeAndPreview() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        var services = fixture.services
        var mounted: StillImageRenderer?
        services.makeRenderer = { project, prepared in
            let renderer = RendererFactory.makeRenderer(for: project, preparedVideoURL: prepared)
            mounted = renderer as? StillImageRenderer
            return renderer
        }
        let app = AppDelegate(baseDirectory: fixture.root, services: services)
        let vm = app.libraryVM
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: pattern()).representation(using: .png, properties: [:]))
        let source = fixture.root.appendingPathComponent("숲 ☀︎.PNG")
        try png.write(to: source)
        let imported = expectation(description: "Image copied, decoded and indexed")
        vm.onNotify = { _ in imported.fulfill() }
        vm.routeImport(source)
        wait(for: [imported], timeout: 10)
        vm.onNotify = nil
        let entry = try XCTUnwrap(vm.entries.first)
        XCTAssertEqual(entry.typeRaw, "image")
        XCTAssertEqual(entry.title, "숲 ☀︎")
        XCTAssertEqual(NowPlayingSubtitle.typeLabel(entry.typeRaw), "이미지")
        XCTAssertEqual(LibraryFiltering.entryType(entry).rawValue, "image")
        XCTAssertFalse(NowPlayingSubtitle.showsVolumeControl(typeRaw: entry.typeRaw))
        XCTAssertFalse(NowPlayingSubtitle.showsVideoControls(typeRaw: entry.typeRaw))
        let folder = try XCTUnwrap(vm.folderURL(for: entry))
        XCTAssertTrue(WallpaperPathSecurity.contains(folder.resolvingSymlinksInPath(),
                                                     in: fixture.root.resolvingSymlinksInPath()))
        try FileManager.default.removeItem(at: source)
        let copy = try XCTUnwrap(WallpaperPathSecurity.containedFileURL(entry.fileName, root: folder))
        XCTAssertEqual(try Data(contentsOf: copy), png)
        guard case .image(let preview) = vm.previewState(for: entry) else { return XCTFail("Missing image preview") }
        XCTAssertNotNil(NSImage(contentsOf: preview))
        XCTAssertEqual(vm.apply(entry), .applied)
        XCTAssertNotNil(mounted)
        XCTAssertEqual(app.activeWallpaperIDs["left"], entry.id)
        XCTAssertEqual(LibraryStore(baseDirectory: fixture.root).selectedId, entry.id)
    }

    func testInvalidImageRollsBackAndSameNameImageNeverOverwritesManagedVideoOrImage() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let app = fixture.launch()
        let vm = app.libraryVM
        func submit(_ url: URL) {
            let done = expectation(description: "Import completed")
            vm.onNotify = { _ in done.fulfill() }
            vm.routeImport(url)
            wait(for: [done], timeout: 10)
            vm.onNotify = nil
        }
        let source = fixture.root.appendingPathComponent("photo.png")
        try Data("broken".utf8).write(to: source)
        submit(source)
        XCTAssertTrue(vm.entries.isEmpty)
        let imports = fixture.root.appendingPathComponent("imports")
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: imports.path)) ?? [], [])
        XCTAssertEqual(try Data(contentsOf: source), Data("broken".utf8))
        let video = fixture.root.appendingPathComponent("photo.mp4")
        try Data("video".utf8).write(to: video)
        submit(video)
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: pattern()).representation(using: .png, properties: [:]))
        try png.write(to: source)
        submit(source)
        submit(source)
        XCTAssertEqual(vm.entries.map(\.typeRaw), ["video", "image", "image"])
        XCTAssertEqual(Set(vm.entries.map(\.id)).count, 3)
        XCTAssertEqual(try Data(contentsOf: imports.appendingPathComponent("photo/photo.mp4")), Data("video".utf8))
        XCTAssertEqual(try Data(contentsOf: imports.appendingPathComponent("photo-2/photo.png")), png)
        XCTAssertEqual(try Data(contentsOf: imports.appendingPathComponent("photo-3/photo.png")), png)
    }


    func testSettingsGradeLiveSceneWithoutRemountThenProduceMatchingStillAndReset() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal") }
        let fixture = Fixture()
        defer { fixture.close() }
        let entry = try fixture.add("blue")
        let sceneJSON = #"{"general":{"orthogonalprojection":{"width":64,"height":36},"clearcolor":"0 0 1","clearenabled":true},"objects":[]}"#
        try Data(sceneJSON.utf8).write(to: fixture.root.appendingPathComponent("blue/scene.json"))
        let root = fixture.root.appendingPathComponent("blue/materials/lut")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data([1]).write(to: root.appendingPathComponent("local.tex"))
        let window = NSWindow(contentRect: fixture.screens[0].view.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = fixture.screens[0].view
        defer { window.contentView = nil }
        var scenes: [SceneRenderer] = []
        var services = fixture.services
        services.makeRenderer = { _, _ in
            let renderer = SceneRenderer()
            scenes.append(renderer)
            return renderer
        }
        services.stillDisplays = { [Display(key: "left", frame: CGRect(x: 0, y: 0, width: 64, height: 36), scale: 1)] }
        var pending: XCTestExpectation?
        var files: [String: URL] = [:]
        services.publishStills = { result, _ in files = result; pending?.fulfill() }
        fixture.store.select(entry.id)
        let app = AppDelegate(baseDirectory: fixture.root, services: services)
        defer { app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }
        app.restoreLastWallpaper()
        let mounted = try XCTUnwrap(scenes.first)
        app.settingsVM.refreshLUTs(roots: [])
        XCTAssertTrue(app.settingsVM.availableLUTs.contains("local"))
        func blueChannel() throws -> Int {
            let done = expectation(description: "Captured graded frame")
            pending = done
            app.setStillWallpaper()
            wait(for: [done], timeout: 15)
            let data = try Data(contentsOf: XCTUnwrap(files["left"]))
            return try centerColor(of: XCTUnwrap(NSBitmapImageRep(data: data)?.cgImage))[2]
        }
        XCTAssertGreaterThan(try blueChannel(), 245)
        app.settingsVM.updateColorGrading { $0.enabled = true; $0.brightness = 0 }
        XCTAssertEqual(mounted.colorGradingSettings.brightness, 0)
        XCTAssertEqual(try blueChannel(), 0)
        app.settingsVM.updateColorGrading { $0 = SceneColorGradingSettings() }
        XCTAssertEqual(scenes.count, 1)
        XCTAssertEqual(mounted.colorGradingSettings, SceneColorGradingSettings())
        XCTAssertGreaterThan(try blueChannel(), 245)
    }


    func testSnapshotReadsMountedImageAfterOriginalDisappearsAndPreservesFit() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let entry = try fixture.add("photo", type: "image", file: "photo.png")
        let file = fixture.root.appendingPathComponent("photo/photo.png")
        try XCTUnwrap(NSBitmapImageRep(cgImage: pattern()).representation(using: .png, properties: [:])).write(to: file)
        fixture.store.select(entry.id)
        SceneRenderSettings.fitMode = .fit
        var services = fixture.services
        services.makeRenderer = { _, _ in StillImageRenderer() }
        services.stillDisplays = { [Display(key: "left", frame: CGRect(x: 0, y: 0, width: 40, height: 16), scale: 1)] }
        var files: [String: URL] = [:]
        let done = expectation(description: "first frame retained by the image renderer")
        services.publishStills = { images, _ in files = images; done.fulfill() }
        let app = AppDelegate(baseDirectory: fixture.root, services: services)
        defer { app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }
        app.restoreLastWallpaper()
        try FileManager.default.removeItem(at: file)
        app.setStillWallpaper()
        wait(for: [done], timeout: 5)
        let pixels = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: XCTUnwrap(files["left"]))))
        XCTAssertEqual(try XCTUnwrap(pixels.colorAt(x: 2, y: 8)?.usingColorSpace(.sRGB)).redComponent, 0, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(pixels.colorAt(x: 15, y: 8)?.usingColorSpace(.sRGB)).redComponent, 1, accuracy: 0.01)
    }

    func testWebKitSnapshotUsesDocumentPixelsWithoutPreview() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let entry = try fixture.add("page", type: "web", file: "index.html")
        try Data("<html style='background:#00ff00'><body></body></html>".utf8)
            .write(to: fixture.root.appendingPathComponent("page/index.html"))
        let window = NSWindow(contentRect: fixture.screens[0].view.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = fixture.screens[0].view
        defer { window.contentView = nil }
        var services = fixture.services
        services.makeRenderer = { project, _ in RendererFactory.makeRenderer(for: project) }
        services.stillDisplays = { [Display(key: "left", frame: CGRect(x: 0, y: 0, width: 90, height: 60), scale: 2)] }
        var files: [String: URL] = [:]
        let done = expectation(description: "WebKit snapshot written to isolated directory")
        services.publishStills = { images, _ in files = images; done.fulfill() }
        let app = AppDelegate(baseDirectory: fixture.root, services: services)
        defer { app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }
        let ready = expectation(description: "local web page ready")
        XCTAssertEqual(app.libraryVM.apply(entry) { result in
            XCTAssertEqual(result, .applied)
            ready.fulfill()
        }, .pending)
        wait(for: [ready], timeout: 10)
        app.setStillWallpaper()
        wait(for: [done], timeout: 10)
        let pixels = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: XCTUnwrap(files["left"]))))
        XCTAssertEqual(pixels.pixelsWide, 180)
        XCTAssertEqual(pixels.pixelsHigh, 120)
        let color = try centerColor(of: XCTUnwrap(pixels.cgImage))
        XCTAssertLessThan(color[0], 10)
        XCTAssertGreaterThan(color[1], 245)
        XCTAssertLessThan(color[2], 10)
    }

    func testCaptureBatchDoesNotRetainCompletedSnapshotsWhileWaitingForTimeout() {
        var batch = RendererCaptureBatch<NSObject>(screenKeys: ["a", "b"])
        weak var retained: NSObject?
        do {
            let pixels = NSObject()
            retained = pixels
            XCTAssertNil(batch.record(screenKey: "a", image: pixels))
            XCTAssertTrue(batch.record(screenKey: "b", image: nil)?["a"] === pixels)
        }
        XCTAssertNil(retained)
        XCTAssertNil(batch.record(screenKey: "a", image: nil))
    }


    func testThumbnailDimensionsAreBoundedBeforeDecoding() {
        XCTAssertEqual(StillWallpaper.thumbnailSide(width: 300, height: 200), 300)
        XCTAssertEqual(StillWallpaper.thumbnailSide(width: 8192, height: 8192), 5792)
        XCTAssertEqual(StillWallpaper.thumbnailSide(width: 1, height: 90_000), 16_384)
        XCTAssertNil(StillWallpaper.thumbnailSide(width: 1, height: 0))
        XCTAssertNil(StillWallpaper.thumbnailSide(width: .nan, height: 40))
        XCTAssertNil(StillWallpaper.thumbnailSide(width: 32_768, height: 32_768))
    }

    func testEveryBundledLookupTableIsSelectableAndReachesTheActiveRenderer() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal") }
        let fixture = Fixture()
        defer { fixture.close() }
        let oldAssets = BaseAssetsSettings.defaults
        BaseAssetsSettings.defaults = GlobalPlaybackSettings.defaults
        defer { BaseAssetsSettings.defaults = oldAssets }
        let assets = try XCTUnwrap(BaseAssetsSettings.bundledAssetsDirectory)
        BaseAssetsSettings.baseAssetsDirectory = assets
        let entry = try fixture.add("scene")
        let data = Data(#"{"general":{"orthogonalprojection":{"width":64,"height":36}},"objects":[]}"#.utf8)
        try data.write(to: fixture.root.appendingPathComponent("scene/scene.json"))
        fixture.store.select(entry.id)
        let scene = SceneRenderer()
        var services = fixture.services
        services.makeRenderer = { _, _ in scene }
        let app = AppDelegate(baseDirectory: fixture.root, services: services)
        defer { app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }
        app.restoreLastWallpaper()
        app.settingsVM.refreshLUTs()
        let expected = try FileManager.default.contentsOfDirectory(at: assets.appendingPathComponent("materials/lut"),
            includingPropertiesForKeys: nil).filter { $0.pathExtension.lowercased() == "tex" }
        XCTAssertFalse(expected.isEmpty)
        XCTAssertEqual(app.settingsVM.availableLUTs, expected.map { $0.deletingPathExtension().lastPathComponent }.sorted())
        for name in app.settingsVM.availableLUTs {
            app.settingsVM.updateColorGrading { $0.lutName = name }
            XCTAssertEqual(scene.colorGradingLUT?.textureType, .type3D, name)
            XCTAssertEqual(scene.colorGradingSettings.lutName, name)
        }
        app.settingsVM.updateColorGrading { $0.lutName = nil }
        XCTAssertNil(scene.colorGradingLUT)
    }


    func testDesktopOwnershipRestoresAcrossRestartRetriesFailedWritesAndHonorsManualChange() throws {
        let fixture = Fixture(["left", "right", "third"])
        defer { fixture.close() }
        let keys = fixture.screens.map(\.screenKey)
        func file(_ name: String) throws -> URL {
            let url = fixture.root.appendingPathComponent(name)
            try Data([1]).write(to: url)
            return url
        }
        let originals = try Dictionary(uniqueKeysWithValues: keys.map { ($0, try file("original-\($0)")) })
        var current = originals
        var connected = keys
        var failing: Set<String> = []
        var services = fixture.services
        services.desktopPictures = {
            connected.map { key in
                DesktopPlaybackServices.Picture(key: key, current: { current[key] }, set: {
                    guard !failing.contains(key) else { return false }
                    current[key] = $0
                    return true
                })
            }
        }
        let first = AppDelegate(baseDirectory: fixture.root, services: services)
        first.desktopStillSync = true
        let old = try file("first.png")
        let new = try file("second.png")
        let firstBatch = Dictionary(uniqueKeysWithValues: keys.map { ($0, old) })
        XCTAssertEqual(first.applyDesktopStills(firstBatch, screens: services.desktopPictures()), firstBatch)
        failing = ["right"]
        XCTAssertEqual(first.applyDesktopStills(["left": new, "right": new], screens: services.desktopPictures()), ["left": new])
        XCTAssertEqual(current["right"], old)
        let userChoice = try file("user-change.png")
        current["third"] = userChoice
        let resumed = AppDelegate(baseDirectory: fixture.root, services: services)
        connected = ["right", "third"]
        resumed.setDesktopStillSync(false)
        XCTAssertEqual(current, ["left": new, "right": old, "third": userChoice])
        connected = keys
        failing = []
        resumed.restoreDesktopOriginals()
        XCTAssertEqual(current["left"], originals["left"])
        XCTAssertEqual(current["right"], originals["right"])
        XCTAssertEqual(current["third"], userChoice)
        current["third"] = old
        resumed.restoreDesktopOriginals()
        XCTAssertEqual(current["third"], old, "An abandoned record must not reclaim a former choice")
    }

    func testAutomaticSyncNeverOverwritesAnUnrestorableDesktopButExplicitOneShotIsAllowed() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        var services = fixture.services
        var current: URL?
        let still = fixture.root.appendingPathComponent("still.png")
        try Data([1]).write(to: still)
        services.desktopPictures = { [.init(key: "left", current: { current }, set: { current = $0; return true })] }
        let app = AppDelegate(baseDirectory: fixture.root, services: services)
        app.desktopStillSync = true
        XCTAssertTrue(app.applyDesktopStills(["left": still], screens: services.desktopPictures()).isEmpty)
        XCTAssertNil(current)
        current = fixture.root.appendingPathComponent("offline-volume.png")
        XCTAssertTrue(app.applyDesktopStills(["left": still], screens: services.desktopPictures()).isEmpty)
        app.setDesktopStillSync(false)
        XCTAssertEqual(app.applyDesktopStills(["left": still], screens: services.desktopPictures()), ["left": still])
        app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        XCTAssertEqual(current, still)
    }


    func testLegacyLockScreenNeverOverwritesExternalFilesAndCancelsLateWrites() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let directory = fixture.root.appendingPathComponent("legacy")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var services = fixture.services
        services.legacyLockScreenDirectory = { directory }
        let app = AppDelegate(baseDirectory: fixture.root, services: services)
        let target = directory.appendingPathComponent("lockscreen.png")
        let source = fixture.root.appendingPathComponent("source.png")
        let original = Data("system".utf8)
        let updated = Data("user".utf8)
        func publish(_ bytes: Data, then: () -> Void = {}) throws {
            try bytes.write(to: source, options: .atomic)
            let done = expectation(description: "legacy cache prepared")
            app.writeLockscreenStill(source) { done.fulfill() }
            then()
            wait(for: [done], timeout: 8)
        }
        app.desktopStillSync = true
        try original.write(to: target)
        try publish(Data([0]))
        XCTAssertEqual(try Data(contentsOf: target), original)
        try FileManager.default.removeItem(at: target)
        try publish(Data([1]))
        XCTAssertEqual(try Data(contentsOf: target), Data([1]))
        try publish(Data([2]))
        XCTAssertEqual(try Data(contentsOf: target), Data([2]))
        try updated.write(to: target, options: .atomic)
        app.setDesktopStillSync(false)
        XCTAssertEqual(try Data(contentsOf: target), updated)
        try FileManager.default.removeItem(at: target)
        app.desktopStillSync = true
        try publish(Data([3])) { app.setDesktopStillSync(false) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
        app.desktopStillSync = true
        try publish(Data([4]))
        app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }


    func testSaverRequiresOptInAndUsesStandalonePNGWithoutChangingDesktop() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let entry = try fixture.add("still-photo", type: "image", file: "photo.png")
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: pattern()).representation(using: .png, properties: [:]))
        try png.write(to: fixture.root.appendingPathComponent("still-photo/photo.png"))
        fixture.store.select(entry.id)
        var services = fixture.services
        var selected = false
        services.isSaverSelected = { selected }
        services.makeRenderer = { _, _ in StillImageRenderer() }
        services.stillDisplays = { [Display(key: "left", frame: CGRect(x: 0, y: 0, width: 10, height: 10), scale: 2)] }
        services.desktopPictures = { XCTFail("saver-only capture must not change the desktop"); return [] }
        var snapshot: URL?
        let ready = expectation(description: "one standalone saver image")
        services.setSaverSnapshot = { url in
            snapshot = url
            if url != nil { ready.fulfill() }
            return true
        }
        let app = AppDelegate(baseDirectory: fixture.root, services: services)
        defer { app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }
        app.restoreLastWallpaper()
        XCTAssertFalse(app.settingsVM.saverSnapshots)
        app.syncDesktopStill()
        XCTAssertNil(snapshot)
        app.settingsVM.setSaverSnapshots(true)
        app.syncDesktopStill()
        XCTAssertNil(snapshot)
        selected = true
        app.syncDesktopStill()
        wait(for: [ready], timeout: 2)
        let file = try XCTUnwrap(snapshot)
        XCTAssertEqual(file.lastPathComponent, "saver.png")
        XCTAssertEqual(try NSBitmapImageRep(data: Data(contentsOf: file))?.pixelsWide, 20)
        XCTAssertFalse(app.desktopStillSync)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path), ["saver.png"])
        app.settingsVM.setSaverSnapshots(false)
        XCTAssertNil(snapshot)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testDisablingSaverSnapshotsCancelsCurrentWebFrame() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let entry = try fixture.add("web", type: "web", file: "index.html")
        let renderer = DesktopPlaybackTests.Frame()
        fixture.makeOutput = { _ in renderer }
        fixture.store.select(entry.id)
        var services = fixture.services
        services.isSaverSelected = { true }
        services.setSaverSnapshot = { url in XCTAssertNil(url); return true }
        let app = AppDelegate(baseDirectory: fixture.root, services: services)
        app.restoreLastWallpaper()
        app.settingsVM.setSaverSnapshots(true)
        app.syncDesktopStill()
        let release = try XCTUnwrap(renderer.release)
        app.settingsVM.setSaverSnapshots(false)
        release(NSImage(cgImage: try pattern(), size: CGSize(width: 16, height: 16)))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.root.appendingPathComponent("still").path), [])
        app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
    }

    func testScreenSaverUsesTheRecoveredDecoderFileInsteadOfTheRejectedNativeFile() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let entry = try fixture.add("recover", type: "video", file: "broken.mp4")
        let recovered = fixture.root.appendingPathComponent("playable.mp4")
        try makeMovie(at: recovered)
        let window = NSWindow(contentRect: fixture.screens[0].view.frame, styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.contentView = fixture.screens[0].view
        defer { window.contentView = nil }
        var services = fixture.services
        GlobalPlaybackSettings.set(.stop, for: .displaySleep)
        let fallback = expectation(description: "Native decoder requested recovery")
        var preparedAfterWake: [URL] = []
        services.makeRenderer = { _, prepared in
            if let prepared {
                preparedAfterWake.append(prepared)
                return VideoRenderer(preparedConversionURL: prepared)
            }
            return VideoRenderer(converterAvailable: { true }, convert: { original, completed in
                XCTAssertEqual(original.lastPathComponent, "broken.mp4")
                fallback.fulfill()
                completed(recovered)
            })
        }
        var synced: [String] = []
        services.syncSaver = { projects, prepared in
            if let configuration = ScreenSaverLogic.videoConfiguration(
                for: projects, preparedVideoURLs: prepared, fitMode: .fit, rate: { _ in 1 }),
                let path = configuration["videoPath"] as? String { synced.append(path) }
            return true
        }
        let app = AppDelegate(baseDirectory: fixture.root, services: services)
        defer { app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }
        let mounted = expectation(description: "Recovery reached ready")
        XCTAssertEqual(app.libraryVM.apply(entry) { result in
            XCTAssertEqual(result, .applied)
            mounted.fulfill()
        }, .pending)
        wait(for: [fallback, mounted], timeout: 12)
        XCTAssertEqual(synced, [recovered.path])
        app.displaySleepBegan()
        app.displaySleepEnded()
        XCTAssertEqual(preparedAfterWake, [recovered.standardizedFileURL])
    }

    func testWorkshopImageMustDecodeAndAReplacedFileIsCheckedAgain() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let app = fixture.launch()
        let vm = app.libraryVM
        let folder = fixture.root.appendingPathComponent("remote")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"type":"image","file":"wall.png"}"#.utf8).write(to: folder.appendingPathComponent("project.json"))
        let url = folder.appendingPathComponent("wall.png")
        try Data("interrupted".utf8).write(to: url)
        XCTAssertThrowsError(try vm.registerDownload(folder, workshopItemID: "56"))
        XCTAssertTrue(vm.entries.isEmpty)
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: pattern()).representation(using: .png, properties: [:]))
        try png.write(to: url, options: .atomic)
        let entry = try vm.registerDownload(folder, workshopItemID: "56")
        XCTAssertTrue(vm.isUsableWorkshopEntry(entry))
        try Data("interrupted".utf8).write(to: url, options: .atomic)
        XCTAssertFalse(vm.isUsableWorkshopEntry(entry))
        try png.write(to: url, options: .atomic)
        XCTAssertTrue(vm.isUsableWorkshopEntry(entry))
    }

}
