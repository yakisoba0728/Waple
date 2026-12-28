import AppKit
import Metal
import XCTest
@testable import WapleCore
@testable import WapleRender

final class AuditRuntimeGeometryTests: XCTestCase {
    private let script = """
        function vertices(r,g,b) {
          return new Float32Array([-1,-1,0, r,g,b,1, 1,-1,0, r,g,b,1, 0,1,0, r,g,b,1]);
        }
        function shape() {
          return {vertexFormat:[IModelData.POSITION,IModelData.COLOR], vertexBuffer:vertices(1,0,0),
                  indexBuffer:new Uint16Array([0,1,2]), isVertexBufferDynamic:true,
                  isIndexBufferDynamic:true, material:engine.registerAsset('materials/color.json', true)};
        }
        var data=thisScene.createModelData({shapes:[shape()]});
        """

    private func mount(_ dir: URL, perspective: Bool) throws -> SceneRenderer {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal") }
        let projection = perspective ? "null" : #"{"width":64,"height":64}"#
        let scene = """
        {"camera":{"eye":"0 0 8","center":"0 0 0","up":"0 1 0"},
         "general":{"orthogonalprojection":\(projection),"fov":50,"clearcolor":"0 0 0"},
         "objects":[{"name":"anchor","origin":"-1000 0 0","text":"W"}]}
        """
        let material = #"{"passes":[{"shader":"genericmodel","textures":["color"],"combos":{"LIGHTING":0}}]}"#
        try encodePkg([("scene.json", Data(scene.utf8)), ("materials/color.json", Data(material.utf8)),
                       ("materials/color.tex", solidTex(255, 255, 255, w: 2, h: 2))])
            .write(to: dir.appendingPathComponent("scene.pkg"))
        let renderer = SceneRenderer()
        try renderer.mountOffscreen(project: project(id: UUID().uuidString, fileName: "scene.json", dir: dir).with(type: .scene))
        renderer.pause()
        return renderer
    }

    func testNativeModelUsesVertexColorsAndSharedBuffersUntilLastLayerIsRemoved() throws {
        for perspective in [false, true] {
            let dir = try tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let renderer = try mount(dir, perspective: perspective)
            defer { renderer.teardown() }
            XCTAssertEqual(renderer.is3D, perspective)
            let context = try XCTUnwrap(renderer.sceneScript?.context)
            func sample(_ code: String) throws -> SIMD3<Float> {
                XCTAssertTrue(context.evaluateScript(code + "; true")?.toBool() == true, code)
                renderer.consumeSceneRuntimeCommands()
                let frame = try XCTUnwrap(renderer.captureFrames(width: 64, height: 64, times: [0], toDir: dir).first)
                let bitmap = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: frame)))
                let color = try XCTUnwrap(bitmap.colorAt(x: 32, y: 32))
                return SIMD3(Float(color.redComponent), Float(color.greenComponent), Float(color.blueComponent))
            }
            let origin = perspective ? "0,0,0" : "32,32,0"
            let scale = perspective ? 2 : 16
            let red = try sample(script + """
                var layer = thisScene.createLayer(data);
                layer.origin = new Vec3(\(origin)); layer.scale = new Vec3(\(scale));
                """)
            XCTAssertGreaterThan(red.x, 0.8, "perspective=\(perspective)")
            XCTAssertLessThan(red.y + red.z, 0.1)
            let green = try sample("data.applyData({vertexBuffer:vertices(0,1,0)});")
            XCTAssertGreaterThan(green.y, 0.8)
            XCTAssertLessThan(green.x + green.z, 0.1)
            let hidden = try sample("layer.visible=false")
            XCTAssertLessThan(hidden.max(), 0.1)
            let blue = try sample("""
                data.replaceData({vertexBuffer:vertices(0,0,1), indexBuffer:null});
                var other = thisScene.createLayer({model:data,origin:[\(origin)],scale:[\(scale),\(scale),1]});
                thisScene.destroyModelData(data); thisScene.destroyLayer(layer);
                """)
            XCTAssertGreaterThan(blue.z, 0.8)
            XCTAssertLessThan(blue.x + blue.y, 0.1)
            let empty = try sample("thisScene.destroyLayer(other)")
            XCTAssertLessThan(empty.max(), 0.1)
            XCTAssertTrue(renderer.runtimeCommandWarnings.isEmpty, "\(renderer.runtimeCommandWarnings)")
        }
    }

    func testFormatRangeDynamicAndLifetimeViolationsThrowBeforeSubmittingCommands() throws {
        let scene = try XCTUnwrap(SceneScriptContext(layers: [.init(name: "anchor")]))
        let context = scene.context
        context.evaluateScript(script)
        _ = scene.drainRuntimeCommands()
        let invalid = [
            "thisScene.createModelData({shapes:[{vertexFormat:['color','position'],vertexBuffer:vertices(1,1,1)}]})",
            "thisScene.createModelData({shapes:[{vertexFormat:['position'],vertexBuffer:new Float32Array([0,0,0])}]})",
            "data.applyData({vertexBuffer:new Float32Array(42)})",
            "data.applyData({vertexBuffer:vertices(NaN,0,0)})",
            "data.applyData({vertexFormat:['position']})",
            "data.applyData({indexBuffer:new Uint16Array([3,1,2])})",
            "data.applyData({indexBuffer:new Uint32Array([0,1,2])})",
            "data.applyData({material:engine.registerAsset('other')})",
            "data.applyData([null])", "data.applyData([{},shape()])"
        ]
        for code in invalid {
            XCTAssertTrue(context.evaluateScript("(function(){try{\(code);return false;}catch(e){return true;}})()")?.toBool() == true, code)
            XCTAssertTrue(scene.drainRuntimeCommands().isEmpty, code)
        }
        let engine = try XCTUnwrap(TextScriptEngine(script: """
            export function update(){try{data.replaceData(shape());return 'accepted';}catch(e){return 'rejected';}}
            """, scene: scene, currentLayerIndex: 0))
        XCTAssertEqual(engine.evaluate(current: ""), "rejected")
        XCTAssertTrue(context.evaluateScript("""
            var fixed=shape(); fixed.isVertexBufferDynamic=false;
            var immutable=thisScene.createModelData({shapes:[fixed]});
            var refused=false; try{immutable.applyData({vertexBuffer:vertices(1,1,0)});}catch(e){refused=true;}
            thisScene.destroyModelData(immutable);
            try{thisScene.createLayer(immutable);refused=false;}catch(e){}
            refused && typeof data.toConfigString()==='string'
        """)?.toBool() == true)
    }
}
