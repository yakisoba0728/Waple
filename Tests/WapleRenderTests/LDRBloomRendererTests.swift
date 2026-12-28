import XCTest
import AppKit
import Metal
@testable import WapleCore
@testable import WapleRender

final class LDRBloomRendererTests: XCTestCase {
    private struct Capture {
        let image: NSBitmapImageRep
        let is3D: Bool
        let wantsLDRBloom: Bool
    }

    private func capture(scene: String, tag: String) throws -> Capture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("waple_ldr_bloom_\(tag)_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let files: [(String, Data)] = [
            ("scene.json", Data(scene.utf8)),
            ("models/spot.json", Data(#"{"material":"materials/spot.json"}"#.utf8)),
            ("materials/spot.json", Data(#"{"passes":[{"textures":["spot"]}]}"#.utf8)),
            ("materials/spot.tex", solidTex(255, 255, 255, w: 2, h: 2))
        ]
        try encodePkg(files).write(to: root.appendingPathComponent("scene.pkg"))
        let project = WallpaperProject(
            id: tag,
            type: .scene,
            fileName: "scene.pkg",
            previewName: nil,
            title: tag,
            tags: [],
            contentRating: nil,
            workshopId: nil,
            dependency: nil,
            folderURL: root)
        let renderer = SceneRenderer()
        try renderer.mount(
            in: NSView(frame: NSRect(x: 0, y: 0, width: 64, height: 64)),
            project: project)
        defer { renderer.teardown() }
        let output = root.appendingPathComponent("capture", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let url = try XCTUnwrap(
            renderer.captureFrames(width: 64, height: 64, times: [0], toDir: output).first)
        let image = try XCTUnwrap(NSBitmapImageRep(data: try Data(contentsOf: url)))
        return Capture(
            image: image,
            is3D: renderer.is3D,
            wantsLDRBloom: renderer.sceneWantsLDRBloom)
    }

    private func scene2D(bloom: Bool, hdr: Bool) -> String {
        """
        {"general":{"orthogonalprojection":{"width":64,"height":64},
          "clearcolor":"0 0 0","bloom":\(bloom),"hdr":\(hdr),
          "bloomstrength":8,"bloomthreshold":0,"bloomtint":"1 1 1"},
         "objects":[{"id":1,"image":"models/spot.json","origin":"32 32 0",
                     "size":"4 4","color":"1 1 1","alpha":1,"brightness":1}]}
        """
    }

    private func scene3D(bloom: Bool) -> String {
        """
        {"camera":{"eye":"0 0 5","center":"0 0 0","up":"0 1 0"},
         "general":{"orthogonalprojection":null,"fov":50,"nearz":0.05,"farz":50,
          "clearcolor":"0 0 0","bloom":\(bloom),"hdr":false,
          "bloomstrength":8,"bloomthreshold":0,"bloomtint":"1 1 1"},
         "objects":[
           {"id":1,"model":"models/missing.mdl"},
           {"id":2,"image":"models/spot.json","origin":"0 0 0","size":"1 1",
            "color":"1 1 1","alpha":1,"brightness":1}
         ]}
        """
    }

    private func halo(_ image: NSBitmapImageRep, exclusionRadius: Int) -> CGFloat {
        let centerX = image.pixelsWide / 2
        let centerY = image.pixelsHigh / 2
        var maximum: CGFloat = 0
        for y in 0..<image.pixelsHigh {
            for x in 0..<image.pixelsWide
            where abs(x - centerX) > exclusionRadius || abs(y - centerY) > exclusionRadius {
                guard let color = image.colorAt(x: x, y: y) else { continue }
                maximum = max(
                    maximum,
                    max(color.redComponent, max(color.greenComponent, color.blueComponent)))
            }
        }
        return maximum
    }

    func testSceneScriptChangesBloomPixelsAndRoundTripsCameraAndLightingProperties() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal") }
        let base = scene2D(bloom: false, hdr: false)
        let script = #"""
        "visible":{"value":true,"script":"export function update(v){thisScene.bloom=true;thisScene.bloomstrength=8;thisScene.bloomthreshold=0;return true;}"},
        """#
        let baseline = try capture(scene: base, tag: "script_bloom_off")
        let enabled = try capture(scene: base.replacingOccurrences(of: #""id":1,"#, with: script + #""id":1,"#),
                                  tag: "script_bloom_on")
        XCTAssertTrue(enabled.wantsLDRBloom)
        XCTAssertGreaterThan(halo(enabled.image, exclusionRadius: 6), halo(baseline.image, exclusionRadius: 6) + 0.01)

        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = #"""
        {"camera":{"eye":"0 0 10","center":"0 0 0","up":"0 1 0"},
         "general":{"fov":50,"nearz":1,"farz":100,"ambientcolor":"0.5 0.4 0.3","skylightcolor":"0.8 0.4 0.1",
         "bloom":false,"hdr":true},"objects":[{"id":1,"text":"X"}]}
        """#
        try Data(source.utf8).write(to: dir.appendingPathComponent("scene.json"))
        let renderer = SceneRenderer()
        defer { renderer.teardown() }
        let project = WallpaperProject(id: UUID().uuidString, type: .scene, fileName: "scene.json", previewName: nil,
                                       title: "Script", tags: [], contentRating: nil, workshopId: nil,
                                       dependency: nil, folderURL: dir)
        try renderer.mountOffscreen(project: project)
        let js = try XCTUnwrap(renderer.sceneScript?.context)
        XCTAssertEqual(js.evaluateScript("thisScene.fov")?.toDouble(), 50)
        XCTAssertEqual(js.evaluateScript("thisScene.ambientcolor.x")?.toDouble(), 0.5)
        js.evaluateScript("""
        thisScene.fov=68;thisScene.nearz=0.2;thisScene.farz=800;
        thisScene.bloom=true;thisScene.bloomthreshold=0.2;thisScene.bloomstrength=3;
        thisScene.camerafade=false;thisScene.camerashake=true;thisScene.camerashakespeed=2;
        thisScene.camerashakeamplitude=0.25;thisScene.camerashakeroughness=0.5;
        thisScene.cameraparallax=true;thisScene.cameraparallaxamount=0.6;thisScene.cameraparallaxdelay=0.3;
        thisScene.cameraparallaxmouseinfluence=0.7;
        thisScene.ambientcolor=new Vec3(1,0,0); thisScene.skylightcolor=new Vec3(0,1,0);
        """)
        XCTAssertNil(js.exception)
        renderer.consumeSceneRuntimeCommands()
        XCTAssertEqual(renderer.camera3D?.fov, 68)
        XCTAssertEqual(renderer.camera3D?.nearZ, 0.2)
        XCTAssertEqual(renderer.camera3D?.farZ, 800)
        XCTAssertEqual(renderer.scene3DAmbient, SIMD3(1,0,0))
        XCTAssertEqual(renderer.scene3DSkylight, SIMD3(0,1,0))
        XCTAssertEqual(renderer.runtimeSceneDocument?.cameraFade, false)
        XCTAssertTrue(renderer.cameraShakeEnabled)
        XCTAssertEqual(renderer.cameraShakeSpeed, 2)
        XCTAssertEqual(renderer.cameraShakeAmplitude, 0.25)
        XCTAssertEqual(renderer.cameraShakeRoughness, 0.5)
        XCTAssertTrue(renderer.parallaxEnabled)
        XCTAssertEqual(renderer.parallaxAmount, 0.6)
        XCTAssertEqual(renderer.parallaxDelay, 0.3)
        XCTAssertEqual(renderer.parallaxMouseInfluence, 0.7)
        XCTAssertTrue(renderer.sceneWantsHDRBloom)
        XCTAssertNotNil(renderer.hdrBloomPass)
        XCTAssertEqual(renderer.hdrBloomParameters.threshold, 0.2)
        XCTAssertEqual(renderer.hdrBloomPyramidStrength, 3)
        js.evaluateScript("thisScene.bloom=false;thisScene.farz=-10;thisScene.nearz=900;")
        renderer.consumeSceneRuntimeCommands()
        XCTAssertFalse(renderer.sceneWantsHDRBloom)
        XCTAssertEqual(renderer.camera3D?.nearZ, 0.2)
        XCTAssertEqual(renderer.camera3D?.farZ, 800)
    }

    func testHeadless2DBloomUsesExactGateAndPreservesBloomFalseAndHDRPaths() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal") }
        let enabled = try capture(scene: scene2D(bloom: true, hdr: false), tag: "2d_on")
        let disabled = try capture(scene: scene2D(bloom: false, hdr: false), tag: "2d_off")
        let hdr = try capture(scene: scene2D(bloom: true, hdr: true), tag: "2d_hdr")

        XCTAssertFalse(enabled.is3D)
        XCTAssertTrue(enabled.wantsLDRBloom)
        XCTAssertFalse(disabled.wantsLDRBloom)
        XCTAssertFalse(hdr.wantsLDRBloom)
        XCTAssertGreaterThan(
            halo(enabled.image, exclusionRadius: 6),
            halo(disabled.image, exclusionRadius: 6) + 0.01)
        XCTAssertEqual(
            halo(hdr.image, exclusionRadius: 6),
            halo(disabled.image, exclusionRadius: 6),
            accuracy: 0.01)
    }

    func testHeadlessNonHDR3DCameraPassUsesTheSameBloomFinalizer() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal") }
        let enabled = try capture(scene: scene3D(bloom: true), tag: "3d_on")
        let disabled = try capture(scene: scene3D(bloom: false), tag: "3d_off")

        XCTAssertTrue(enabled.is3D)
        XCTAssertTrue(disabled.is3D)
        XCTAssertTrue(enabled.wantsLDRBloom)
        XCTAssertFalse(disabled.wantsLDRBloom)
        XCTAssertGreaterThan(
            halo(enabled.image, exclusionRadius: 10),
            halo(disabled.image, exclusionRadius: 10) + 0.01)
    }

    func testDirectRemountFromHDRToLDRBloomResetsHDRStateAndSelectsBGRA8Bloom() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal") }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("waple_ldr_bloom_remount_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        func project(scene: String, tag: String) throws -> WallpaperProject {
            let folder = root.appendingPathComponent(tag, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let files: [(String, Data)] = [
                ("scene.json", Data(scene.utf8)),
                ("models/spot.json", Data(#"{"material":"materials/spot.json"}"#.utf8)),
                ("materials/spot.json", Data(#"{"passes":[{"textures":["spot"]}]}"#.utf8)),
                ("materials/spot.tex", solidTex(255, 255, 255, w: 2, h: 2))
            ]
            try encodePkg(files).write(to: folder.appendingPathComponent("scene.pkg"))
            return WallpaperProject(
                id: tag,
                type: .scene,
                fileName: "scene.pkg",
                previewName: nil,
                title: tag,
                tags: [],
                contentRating: nil,
                workshopId: nil,
                dependency: nil,
                folderURL: folder)
        }

        let renderer = SceneRenderer()
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 64, height: 64))
        try renderer.mount(
            in: container,
            project: project(scene: scene2D(bloom: true, hdr: true), tag: "hdr"))
        XCTAssertTrue(renderer.hdrActive)
        XCTAssertEqual(renderer.accPixelFormat, .rgba16Float)
        XCTAssertFalse(renderer.sceneWantsLDRBloom)

        try renderer.mount(
            in: container,
            project: project(scene: scene2D(bloom: true, hdr: false), tag: "ldr"))
        defer { renderer.teardown() }

        XCTAssertFalse(renderer.sceneIsHDR)
        XCTAssertNil(renderer.hdrPost)
        XCTAssertFalse(renderer.hdrActive)
        XCTAssertEqual(renderer.accPixelFormat, .bgra8Unorm)
        XCTAssertTrue(renderer.sceneWantsLDRBloom)
    }
}
