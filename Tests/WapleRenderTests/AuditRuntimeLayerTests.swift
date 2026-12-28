import AppKit
import Metal
import XCTest
@testable import WapleCore
@testable import WapleRender

final class AuditRuntimeLayerTests: XCTestCase {
    func testMoreThan4096CreationsReuseOnlyRetiredSlotsAndStaleHandlesCannotWrite() throws {
        let scene = try XCTUnwrap(SceneScriptContext(layers: [.init(name: "anchor"), .init(name: "kept")]))
        let context = scene.context
        context.evaluateScript("var anchor = thisScene.layers[0], kept = thisScene.layers[1], old = null;")
        for run in 0..<44 {
            let count = context.evaluateScript("""
              for (var i=0; i<100; i++) {
                var item = thisScene.createLayer({name:'temporary', text:'A'});
                if (!old) { old = item; }
                thisScene.destroyLayer(item);
              }
              thisScene.layers.length;
            """)?.toInt32()
            guard count == 2 else { return XCTFail("Cycle \(run) left \(String(describing: count)) entries") }
            XCTAssertNil(context.exception)
            _ = scene.drainRuntimeCommands()
        }
        context.evaluateScript("""
          var replacement = thisScene.createLayer({name:'new', text:'B'});
          old.setParent(anchor); old.rotateObjectSpace(new Vec3(1,0,0));
          old.getVideoTexture().play();
        """)
        XCTAssertNil(context.exception)
        XCTAssertEqual(scene.drainRuntimeCommands().map(\.operation), [.create])
        XCTAssertTrue(context.evaluateScript("""
          thisScene.getLayerCount() === 3 && thisScene.layers[0] === anchor && thisScene.layers[1] === kept
          && thisScene.getLayer('new') === replacement && !thisScene.destroyLayer(old)
          && replacement.parent == null && anchor.getChildren().length === 0
        """)?.toBool() == true)
    }

    @MainActor func testRuntimeTextBindsOwnSlotAndDestroyReleasesHooksAcrossRecreation() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal") }
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let scene = #"{"general":{"orthogonalprojection":{"width":128,"height":64}},"objects":[{"name":"anchor","text":"W"}]}"#
        try Data(scene.utf8).write(to: dir.appendingPathComponent("scene.json"))
        let renderer = SceneRenderer()
        defer { renderer.teardown() }
        try renderer.mountOffscreen(project: project(id: "dynamic", fileName: "scene.json", dir: dir).with(type: .scene))
        let context = try XCTUnwrap(renderer.sceneScript?.context)
        context.evaluateScript("shared.clicks=0")
        for index in 0..<4 {
            context.evaluateScript("""
              var item = thisScene.createLayer({name:'item\(index)', origin:'64 32 0',
                text:{value:'default',script:'export function update(v){return thisLayer.name;} export function cursorClick(e){shared.clicks++;}'}});
            """)
            renderer.consumeSceneRuntimeCommands()
            XCTAssertEqual(renderer.textLayers.count, 2)
            XCTAssertEqual(renderer.textLayers.last?.engine?.layerRuntimeSlot, 1)
            XCTAssertEqual(renderer.textLayers.last?.engine?.evaluate(current: ""), "item\(index)")
            XCTAssertEqual(renderer.eventEngines.count, 1)
            XCTAssertEqual(renderer.pointerTargets.count, 1)
            context.evaluateScript("thisScene.destroyLayer(item)")
            renderer.consumeSceneRuntimeCommands()
            XCTAssertEqual(renderer.textLayers.count, 1)
            XCTAssertTrue(renderer.eventEngines.isEmpty)
            XCTAssertTrue(renderer.pointerTargets.isEmpty)
            XCTAssertTrue(renderer.pointerEngineOwners.isEmpty)
            XCTAssertEqual(renderer.drawPlan.count, 1)
        }
    }

    func testPerspectiveCreationFromInitAndRecreationUseBillboardsAndReleaseControllers() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal") }
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let scene = #"""
        {"camera":{"eye":"0 0 8","center":"0 0 0","up":"0 1 0"},
         "general":{"orthogonalprojection":null,"fov":50,"clearcolor":"0 0 0"},
         "objects":[{"name":"anchor","id":1,"origin":"1000 0 0",
          "text":{"value":"X","script":"export function init(){ shared.spot=thisScene.createLayer({name:'spot',image:'models/spot.json',origin:[0,0,0],size:[2,2]}); } export function update(v){return v;}"}}]}
        """#
        try encodePkg([
            ("scene.json", Data(scene.utf8)),
            ("models/spot.json", Data(#"{"material":"materials/spot.json"}"#.utf8)),
            ("materials/spot.json", Data(#"{"passes":[{"textures":["spot"]}]}"#.utf8)),
            ("materials/spot.tex", solidTex(255, 0, 0, w: 2, h: 2))
        ]).write(to: dir.appendingPathComponent("scene.pkg"))
        let renderer = SceneRenderer()
        defer { renderer.teardown() }
        try renderer.mountOffscreen(project: project(id: UUID().uuidString, fileName: "scene.json", dir: dir).with(type: .scene))
        let context = try XCTUnwrap(renderer.sceneScript?.context)
        XCTAssertTrue(renderer.is3D)
        func center() throws -> CGFloat {
            let url = try XCTUnwrap(renderer.captureFrames(width: 64, height: 64, times: [0], toDir: dir).first)
            let image = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: url)))
            return try XCTUnwrap(image.colorAt(x: 32, y: 32)).redComponent
        }
        XCTAssertGreaterThan(try center(), 0.8)
        XCTAssertEqual(renderer.billboards.count, 2)
        XCTAssertEqual(renderer.billboardDefs.count, 1)
        XCTAssertTrue(renderer.layers.isEmpty)
        context.evaluateScript("shared.spot.visible=false")
        XCTAssertLessThan(try center(), 0.1)
        context.evaluateScript("shared.spot.visible=true; shared.spot.origin=new Vec3(1000,0,0)")
        XCTAssertLessThan(try center(), 0.1)
        context.evaluateScript("shared.spot.origin=new Vec3(0,0,0)")
        XCTAssertGreaterThan(try center(), 0.8)
        context.evaluateScript("thisScene.destroyLayer(shared.spot);")
        renderer.consumeSceneRuntimeCommands()
        XCTAssertEqual(renderer.billboards.count, 1)
        XCTAssertTrue(renderer.billboardDefs.isEmpty)
        XCTAssertLessThan(try center(), 0.1)
        for index in 1...3 {
            context.evaluateScript("""
              var title = thisScene.createLayer({name:'item\(index)', origin:[0,0,0],
                text:{value:'default',script:'export function update(v){return thisLayer.name;} export function cursorClick(e){}'}});
            """)
            renderer.consumeSceneRuntimeCommands()
            renderer.evaluate3DScripts(time: Float(index))
            XCTAssertEqual(renderer.billboards.last?.textState?.content, "item\(index)")
            XCTAssertEqual(renderer.text3DControllers.count, 2)
            XCTAssertEqual(renderer.pointerTargets.count, 1)
            context.evaluateScript("thisScene.destroyLayer(title)")
            renderer.consumeSceneRuntimeCommands()
            XCTAssertEqual(renderer.billboards.count, 1)
            XCTAssertEqual(renderer.text3DControllers.count, 1)
            XCTAssertTrue(renderer.pointerTargets.isEmpty)
            XCTAssertEqual(renderer.draw3DOrder.count, 1)
        }
        XCTAssertTrue(renderer.runtimeCommandWarnings.isEmpty)
    }
}
