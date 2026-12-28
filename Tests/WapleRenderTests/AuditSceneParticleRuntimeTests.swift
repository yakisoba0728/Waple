import AppKit
import Metal
import XCTest
@testable import WapleCore
@testable import WapleRender

final class AuditSceneParticleRuntimeTests: XCTestCase {
    private func scene(in directory: URL, perspective: Bool = false, scripted: Bool = false,
                       coverageAlpha: UInt8? = nil) throws -> SceneRenderer {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal") }
        let projection = perspective ? "null" : #"{"width":64,"height":64}"#
        let origin = perspective ? "0 0 0" : "32 32 0"
        let visible = scripted ? #"{"value":true,"script":"export function update(v){ thisLayer.stop(); thisLayer.emitParticles(); return true; }"}"# : "true"
        let scene = """
        {"camera":{"eye":"0 0 8","center":"0 0 0","up":"0 1 0"},"general":{"orthogonalprojection":\(projection),
         "fov":50,"clearcolor":"0 0 0"},"objects":[
         {"id":42,"name":"snow","particle":"particles/snow.json","origin":"\(origin)","visible":\(visible)}]}
        """
        let particle = #"""
        {"emitter":[{"name":"boxrandom","origin":"0 0 0","distancemax":"0 0 0","rate":0}],
        "initializer":[{"name":"lifetimerandom","min":5,"max":5},{"name":"sizerandom","min":4,"max":4},
         {"name":"colorrandom","min":"255 255 255","max":"255 255 255"}],
        "renderer":[{"name":"sprite"}],"maxcount":4,"material":"materials/snow.json"}
        """#
        let blending = coverageAlpha == nil ? "translucent" : "alphatocoverage"
        try encodePkg([
            ("scene.json", Data(scene.utf8)),
            ("particles/snow.json", Data(particle.utf8)),
            ("materials/snow.json", Data(#"{"passes":[{"shader":"genericparticle","blending":"\#(blending)","textures":["particle/dot"]}]}"#.utf8)),
            ("materials/particle/dot.tex", solidTex(255, 255, 255, alpha: coverageAlpha ?? 255, w: 4, h: 4))
        ]).write(to: directory.appendingPathComponent("scene.pkg"))
        let renderer = SceneRenderer()
        try renderer.mountOffscreen(project: project(id: UUID().uuidString, fileName: "scene.json", dir: directory).with(type: .scene))
        renderer.pause()
        return renderer
    }

    func testDynamicParticleCreationAndDestructionRemapTheSurvivingRootAndItsLiveState() throws {
        for perspective in [false, true] {
            let dir = try tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let renderer = try scene(in: dir, perspective: perspective)
            defer { renderer.teardown() }
            let context = try XCTUnwrap(renderer.sceneScript?.context)
            let origin = perspective ? "0,0,0" : "32,32,0"
            let code = """
                var original=thisScene.getLayer('snow');
                original.stop();
                function makeSnow(name){
                  return thisScene.createLayer({name:name,particle:'particles/snow.json',origin:[\(origin)],
                    visible:{value:true,script:'export function update(v){ thisLayer.stop();thisLayer.emitParticles(2);return true; }'}});
                }
                var first=makeSnow('first'), second=makeSnow('second');
                first.emitParticles(1); second.stop(); second.emitParticles(3);
                true
                """
            XCTAssertTrue(context.evaluateScript(code)?.toBool() == true)
            renderer.consumeSceneRuntimeCommands()
            XCTAssertEqual(renderer.particleSystems.map { $0.sim.liveCount }, [0,1,3])
            context.evaluateScript("thisScene.destroyLayer(first); thisScene.destroyLayer(original);")
            renderer.consumeSceneRuntimeCommands()
            XCTAssertEqual(renderer.particleSystems.map { $0.runtimeSlot }, [2])
            XCTAssertEqual(renderer.scriptParticleEmissionPaused, [0: true])
            let frames = renderer.captureFrames(width: 64, height: 64, times: [0, 0.1], toDir: dir)
            XCTAssertEqual(frames.count, 2)
            for url in frames {
                let image = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: url)))
                let color = try XCTUnwrap(image.colorAt(x: 32, y: 32))
                XCTAssertGreaterThan(color.redComponent, 0.8)
            }
            XCTAssertEqual(renderer.particleSystems.map { $0.sim.liveCount }, [3])
            context.evaluateScript("thisScene.destroyLayer(second); var next=makeSnow('next'); second.emitParticles(4);next.emitParticles(1)")
            renderer.consumeSceneRuntimeCommands()
            XCTAssertEqual(renderer.particleSystems.map { $0.sim.liveCount }, [1])
            context.evaluateScript("thisScene.destroyLayer(next)")
            renderer.consumeSceneRuntimeCommands()
            XCTAssertTrue(renderer.particleSystems.isEmpty)
            XCTAssertTrue(renderer.drawPlan.isEmpty)
            XCTAssertTrue(renderer.scriptParticleEmissionPaused.isEmpty)
            XCTAssertTrue(renderer.scriptParticleVisible.isEmpty)
            XCTAssertFalse(renderer.hasParticles)
            XCTAssertTrue(renderer.runtimeCommandWarnings.isEmpty)
        }
    }

    func testParticleAlphaCoverageUsesTheMaterialIn2DAnd3D() throws {
        for perspective in [false, true] {
            for alpha: UInt8 in [64, 192] {
                let dir = try tempDir()
                defer { try? FileManager.default.removeItem(at: dir) }
                let renderer = try scene(in: dir, perspective: perspective, scripted: true, coverageAlpha: alpha)
                defer { renderer.teardown() }
                let frame = try XCTUnwrap(renderer.captureFrames(width: 64, height: 64, times: [0], toDir: dir).first)
                let image = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: frame)))
                let color = try XCTUnwrap(image.colorAt(x: 32, y: 32))
                XCTAssertEqual(color.redComponent, alpha > 127 ? 1 : 0, accuracy: 0.03)
                if perspective, renderer.device?.supportsTextureSampleCount(4) == true {
                    XCTAssertTrue(renderer.coverage3D.active)
                    XCTAssertEqual(renderer.coverage3D.color?.sampleCount, 4)
                    XCTAssertEqual(renderer.coverage3D.depth?.sampleCount, 4)
                } else {
                    XCTAssertFalse(renderer.coverage3D.active)
                }
            }
        }
    }

    func testNamedParticleCommandsWithoutVisibilityScriptAreAppliedAndBounded() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let renderer = try scene(in: dir)
        defer { renderer.teardown() }
        let context = try XCTUnwrap(renderer.sceneScript?.context)
        XCTAssertTrue(context.evaluateScript("""
            var snow=thisScene.getLayer('snow').getParticleSystem();
            snow.stop(); snow.emitParticles(2); true
        """)?.toBool() == true)
        renderer.consumeSceneRuntimeCommands()
        XCTAssertEqual(renderer.particleSystems.first?.sim.liveCount, 2)
        XCTAssertEqual(renderer.particleSystems.first?.sim.emissionPaused, true)
        renderer.publishSceneRuntimeSnapshots(time: 0)
        XCTAssertTrue(context.evaluateScript("snow.isPlaying()")?.toBool() == true)
        context.evaluateScript("snow.pause(); snow.emitParticles(1e100)")
        renderer.consumeSceneRuntimeCommands()
        XCTAssertEqual(renderer.particleSystems.first?.sim.liveCount, 4)
        context.evaluateScript("snow.stop(); snow.emitParticles(-3); snow.emitParticles(NaN); snow.emitParticles(0)")
        renderer.consumeSceneRuntimeCommands()
        XCTAssertEqual(renderer.particleSystems.first?.sim.liveCount, 0)
        context.evaluateScript("snow.play(); snow.emitParticles()")
        renderer.consumeSceneRuntimeCommands()
        XCTAssertEqual(renderer.particleSystems.first?.sim.liveCount, 1)
        XCTAssertEqual(renderer.particleSystems.first?.sim.emissionPaused, false)
    }

    func testScriptBurstRendersIntoFresh2DAnd3DCapturesAndPreservesLiveSimulator() throws {
        for perspective in [false, true] {
            let dir = try tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let renderer = try scene(in: dir, perspective: perspective, scripted: true)
            defer { renderer.teardown() }
            XCTAssertEqual(renderer.is3D, perspective)
            let frames = renderer.captureFrames(width: 64, height: 64, times: [0, 1], toDir: dir)
            XCTAssertEqual(frames.count, 2)
            for frame in frames {
                let image = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: frame)))
                let color = try XCTUnwrap(image.colorAt(x: 32, y: 32))
                XCTAssertGreaterThan(color.redComponent, 0.8, "perspective=\(perspective), \(frame.lastPathComponent)")
            }
            XCTAssertEqual(renderer.particleSystems.first?.sim.liveCount, 0)
            XCTAssertGreaterThanOrEqual(renderer.runtimeScriptCommandsApplied, 4)
        }
    }
}
