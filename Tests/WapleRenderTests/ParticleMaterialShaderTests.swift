import AppKit
import Metal
import XCTest
@testable import WapleCore
@testable import WapleRender

final class ParticleMaterialShaderTests: XCTestCase {
    // The authored shader expands a center into four corners. Sampling the red channel in
    // both RGB and alpha makes an opaque black texel contribute exactly zero, even additively.
    private let vertex = """
    #include "common_particles.h"
    attribute vec3 a_Position;
    attribute vec4 a_TexCoordVec4;
    attribute vec4 a_Color;
    attribute vec2 a_TexCoordC2;
    uniform mat4 g_ModelMatrix;
    uniform vec3 g_First; // {"material":"startColor","default":"0 1 0"}
    uniform vec3 g_Last; // {"material":"endColor","default":"0 1 0"}
    varying vec4 v_Tint;
    varying vec2 v_UV;
    void main() {
        vec3 right, up;
        ComputeParticleTangents(vec3(a_TexCoordC2, a_TexCoordVec4.z), right, up);
        vec3 center = ComputeParticlePosition(a_TexCoordVec4.xy, 1.0,
                                              vec4(a_Position, a_TexCoordVec4.w), right, up);
        gl_Position = mul(vec4(center, 1.0), g_ModelViewProjectionMatrix);
        v_UV = a_TexCoordVec4.xy;
    #if USERCOLORBLEND
        v_Tint = vec4(mix(g_First, g_Last, a_Color.r), a_Color.a * 0.5);
    #else
        v_Tint = vec4(0.0, 1.0, 0.0, 0.25);
    #endif
    #if WORLDBLUR
        v_Tint.a *= clamp(mul(vec4(a_Position, 1.0), g_ModelMatrix).z / 8.0, 0.0, 1.0);
    #endif
    }
    """
    private let fragment = """
    uniform sampler2D g_Texture0;
    varying vec4 v_Tint;
    varying vec2 v_UV;
    void main() {
        float mask = texSample2D(g_Texture0, v_UV).r;
        gl_FragColor = v_Tint * mask;
    }
    """

    private func render(mask: UInt8 = 255, blend: String = "additive", enabled: Bool = true,
                        world: Bool = false, perspective: Bool = false, unsupported: Bool = false,
                        scale: Float = 1, times: [Float] = [0]) throws -> [NSBitmapImageRep] {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal") }
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let projection = perspective ? "null" : #"{"width":64,"height":64}"#
        let origin = perspective ? "0 0 0" : "22 32 4"
        // Engine spawn size is 0.5 and sizerandom multiplies it. A value of 32
        // therefore supplies a full width of 16 to ComputeParticlePosition.
        let size = perspective ? 4 : 32
        let velocity = perspective ? "0 0 0" : "6 0 0"
        let scene = """
        {"camera":{"eye":"0 0 8","center":"0 0 0","up":"0 1 0"},"general":{"fov":50,
          "clearcolor":"0 0 0","orthogonalprojection":\(projection)},
         "objects":[{"particle":"particles/fx.json","id":10,"origin":"\(origin)","scale":"\(scale) 1 1"}]}
        """
        let particle = """
        {"emitter":[{"name":"boxrandom","instantaneous":2,"rate":0,"distancemax":"0 0 0"}],
         "initializer":[{"name":"lifetimerandom","min":20,"max":20},
                        {"name":"sizerandom","min":\(size),"max":\(size)},
                        {"name":"velocityrandom","min":"\(velocity)","max":"\(velocity)"},
                        {"name":"colorrandom","min":"51 255 0","max":"51 255 0"}],
         "operator":[{"name":"movement","gravity":"0 0 0","drag":0}],
         "renderer":[{"name":"sprite"}],"maxcount":2,"starttime":1,"material":"materials/fx.json"}
        """
        let material = """
        {"passes":[{"shader":"paint","blending":"\(blend)","textures":["mask"],
           "combos":{"usercolorblend":\(enabled ? 1 : 0),"WORLDBLUR":\(world ? 1 : 0)},
           "constantshadervalues":{"startColor":"0 1 0","endColor":"0 0 1"},
           "usershadervalues":{"accent":"startColor"}}]}
        """
        // A mesh attribute has no particle source. Keep the stock sprite instead of
        // submitting a descriptor with an unbound Metal attribute.
        let vert = unsupported ? vertex.replacingOccurrences(of: "attribute vec3 a_Position;",
            with: "attribute vec3 a_Normal;\nattribute vec3 a_Position;")
            .replacingOccurrences(of: "vec4(a_Position, a_TexCoordVec4.w)",
                                  with: "vec4(a_Position + a_Normal, a_TexCoordVec4.w)") : vertex
        try encodePkg([
            ("scene.json", Data(scene.utf8)), ("particles/fx.json", Data(particle.utf8)),
            ("materials/fx.json", Data(material.utf8)), ("materials/mask.tex", solidTex(mask, 255, 255)),
            ("shaders/paint.vert", Data(vert.utf8)), ("shaders/paint.frag", Data(fragment.utf8))
        ]).write(to: dir.appendingPathComponent("scene.pkg"))
        let value = project(id: UUID().uuidString, fileName: "scene.json", dir: dir)
            .with(type: .scene).with(presetOverrides: ["accent": .string("1 0 0")])
        let renderer = SceneRenderer()
        defer { renderer.teardown() }
        try renderer.mountOffscreen(project: value)
        renderer.pause()
        var system = try XCTUnwrap(renderer.particleSystems.first)
        XCTAssertEqual(system.customShader == nil, unsupported)
        XCTAssertEqual(try XCTUnwrap(system.sim.step(0).first).initialSize, Float(size) * 0.5)
        let urls = renderer.captureFrames(width: 64, height: 64, times: times, toDir: dir)
        XCTAssertEqual(urls.count, times.count)
        return try urls.map { try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: $0))) }
    }

    func testParticleShaderUsesColorBindingRedMaskAndAuthoredBlendFactors() throws {
        for perspective in [false, true] {
            for (blend, red, blue) in [("additive", 0.8, 0.2), ("translucent", 0.6, 0.15)] {
                let frame = try XCTUnwrap(render(blend: blend, perspective: perspective).first)
                let color = try XCTUnwrap(frame.colorAt(x: 32, y: 32))
                XCTAssertEqual(color.redComponent, CGFloat(red), accuracy: 0.02)
                XCTAssertLessThan(color.greenComponent, 0.02)
                XCTAssertEqual(color.blueComponent, CGFloat(blue), accuracy: 0.02)
            }
        }
        let black = try XCTUnwrap(render(mask: 0).first?.colorAt(x: 28, y: 32))
        XCTAssertLessThan(black.redComponent + black.greenComponent + black.blueComponent, 0.02)
        let half = try XCTUnwrap(render(mask: 128).first?.colorAt(x: 28, y: 32))
        XCTAssertEqual(half.redComponent, 0.2, accuracy: 0.02)
    }

    func testCustomParticlePreservesGeometryDepthAndComboSelection() throws {
        let frames = try render(world: true, times: [0, 1])
        let a = try XCTUnwrap(frames.first), b = try XCTUnwrap(frames.last)
        XCTAssertEqual(try XCTUnwrap(a.colorAt(x: 28, y: 32)).redComponent, 0.4, accuracy: 0.02)
        // Center at (22 + 6, 32) after pre-simulation, then (34, 32). Full width 16.
        XCTAssertLessThan(try XCTUnwrap(a.colorAt(x: 19, y: 32)).redComponent, 0.02)
        XCTAssertGreaterThan(try XCTUnwrap(a.colorAt(x: 21, y: 32)).redComponent, 0.35)
        XCTAssertLessThan(try XCTUnwrap(b.colorAt(x: 21, y: 32)).redComponent, 0.02)
        XCTAssertGreaterThan(try XCTUnwrap(b.colorAt(x: 41, y: 32)).redComponent, 0.35)
        XCTAssertLessThan(try XCTUnwrap(b.colorAt(x: 43, y: 32)).redComponent, 0.02)
        let disabled = try XCTUnwrap(render(enabled: false).first?.colorAt(x: 28, y: 32))
        XCTAssertEqual(disabled.greenComponent, 0.5, accuracy: 0.02)
        XCTAssertLessThan(disabled.redComponent, 0.02)
    }

    func testUnsupportedParticleVertexAttributesFallBackToStockSprites() throws {
        let frame = try XCTUnwrap(render(unsupported: true).first)
        let center = try XCTUnwrap(frame.colorAt(x: 28, y: 32))
        XCTAssertEqual(center.redComponent, 0.4, accuracy: 0.02)
        XCTAssertEqual(center.greenComponent, 1, accuracy: 0.02)
        XCTAssertEqual(center.blueComponent, 0, accuracy: 0.02)
    }

    func testObjectScaleTransformsBothParticleCenterAndCornersOnce() throws {
        // A local center at x=6 after pre-simulation, full width 16, origin x=22.
        // The shader and its stock fallback must agree on both edges, including
        // a nonuniform scale that leaves the vertical extent unchanged.
        for fallback in [false, true] {
            for (scale, first, end) in [(Float(0.5), 21, 29), (1.5, 19, 43)] {
                let image = try XCTUnwrap(render(unsupported: fallback, scale: scale).first)
                func red(_ x: Int, _ y: Int = 32) throws -> CGFloat {
                    try XCTUnwrap(image.colorAt(x: x, y: y)).redComponent
                }
                XCTAssertLessThan(try red(first - 1), 0.02)
                XCTAssertGreaterThan(try red(first), 0.35)
                XCTAssertGreaterThan(try red(end - 1), 0.35)
                XCTAssertLessThan(try red(end), 0.02)
                XCTAssertGreaterThan(try red((first + end) / 2, 24), 0.35)
                XCTAssertLessThan(try red((first + end) / 2, 23), 0.02)
            }
        }
    }

    func testInstalledParticleSceneStaysColoredAndChangesAcrossItsOriginalTimeBoundary() throws {
        let env = ProcessInfo.processInfo.environment
        let source = env["WAPLE_DEFAULT_PROJECTS"] ?? env["WE_ROOT"].map { $0 + "/projects/defaultprojects" }
        guard let source else { throw XCTSkip("set WAPLE_DEFAULT_PROJECTS or WE_ROOT") }
        let folder = URL(fileURLWithPath: source, isDirectory: true).appendingPathComponent("shimmering_particles")
        guard FileManager.default.fileExists(atPath: folder.appendingPathComponent("project.json").path)
        else { throw XCTSkip("installation lacks the particle example") }
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal") }
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let renderer = SceneRenderer()
        defer { renderer.teardown() }
        let project = try ProjectJSONParser.parse(folderURL: folder)
        let data = try Data(contentsOf: folder.appendingPathComponent("materials/particle/dustmote.tex"))
        let tex = try XCTUnwrap(TexImage.parse(data))
        let rgba = try XCTUnwrap(TexDecoder.rgba(from: tex, data: data))
        let starts = stride(from: 0, to: rgba.pixels.count, by: 4)
        XCTAssertTrue(starts.allSatisfy { rgba.pixels[$0 + 3] == 255 })
        XCTAssertTrue(starts.contains { rgba.pixels[$0] == 0 })
        XCTAssertTrue(starts.contains { rgba.pixels[$0] > 200 })
        try renderer.mountOffscreen(project: project)
        renderer.pause()
        let times: [Float] = [0, 1, 6, 49, 51, 55, 60]
        let urls = renderer.captureFrames(width: 256, height: 144, times: times, toDir: dir)
        XCTAssertEqual(urls.count, times.count)
        var previous: [UInt8]?
        for (t, url) in zip(times, urls) {
            let image = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: url)))
            var reds: [UInt8] = []
            var colored = 0
            for y in stride(from: 0, to: image.pixelsHigh, by: 3) {
                for x in stride(from: 0, to: image.pixelsWide, by: 3) {
                    let c = try XCTUnwrap(image.colorAt(x: x, y: y))
                    if c.redComponent > c.blueComponent + 0.04 { colored += 1 }
                    reds.append(UInt8(clamping: Int(c.redComponent * 255)))
                }
            }
            XCTAssertGreaterThan(colored, reds.count / 20, "t=\(t) needs colored particles")
            XCTAssertGreaterThan(Int(reds.max() ?? 0) - Int(reds.min() ?? 0), 15, "t=\(t) needs spatial contrast")
            if let previous { XCTAssertFalse(reds.elementsEqual(previous), "t=\(t) should move") }
            previous = reds
        }
    }
}
