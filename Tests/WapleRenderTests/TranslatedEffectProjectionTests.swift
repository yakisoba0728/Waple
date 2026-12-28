import AppKit
import Metal
import XCTest
@testable import WapleCore
@testable import WapleRender

final class TranslatedEffectProjectionTests: XCTestCase {
    private func capture(projected: Bool, width: Int = 64, height: Int = 32,
                         roundTrip: Bool = false, effectMatrix: Bool = false,
                         viaHelper: Bool = false) throws -> NSBitmapImageRep {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal") }
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let scene = """
        {"general":{"orthogonalprojection":{"width":\(width),"height":\(height)},"clearcolor":"0 0 0"},
         "objects":[{"id":1,"image":"models/source.json","origin":"\(width/2) \(height/2) 0","size":"\(width) \(height)",
                      "effects":[{"file":"effects/offset/effect.json"}]}]}
        """
        // An unused matrix declaration is common in clip-space programs. Only the
        // active branch consumes it. These two expressions must yield the same raster.
        let matrix = effectMatrix ? "g_EffectModelViewProjectionMatrix" : "g_ModelViewProjectionMatrix"
        let projectPosition = viaHelper ? "projectPoint(p)" : "mul(vec4(p, 1.0), \(matrix))"
        let vertex = """
        uniform mat4 \(matrix);
        uniform mat4 \(matrix)Inverse;
        uniform vec4 g_Texture0Resolution;
        attribute vec3 a_Position;
        attribute vec2 a_TexCoord;
        varying vec2 v_UV;
        vec4 projectPoint(vec3 point) {
            return mul(vec4(point, 1.0), \(matrix));
        }
        void main() {
            vec3 p = a_Position;
        #if \(projected ? 1 : 0)
        #if \(roundTrip ? 1 : 0)
            vec4 clip = mul(vec4(p, 1.0), \(matrix));
            p = mul(clip, \(matrix)Inverse).xyz;
        #endif
            p.xy += 0.25 * g_Texture0Resolution.zw;
            gl_Position = \(projectPosition);
        #else
            p.xy += vec2(0.5, 0.5);
            gl_Position = vec4(p, 1.0);
        #endif
            v_UV = a_TexCoord;
        }
        """
        let fragment = """
        uniform sampler2D g_Texture0;
        varying vec2 v_UV;
        void main() {
            gl_FragColor = vec4(v_UV, 0.25, 1.0) * texSample2D(g_Texture0, v_UV);
        }
        """
        try encodePkg([
            ("scene.json", Data(scene.utf8)),
            ("models/source.json", Data(#"{"material":"materials/source.json"}"#.utf8)),
            ("materials/source.json", Data(#"{"passes":[{"textures":["source"]}]}"#.utf8)),
            ("materials/source.tex", solidTex(255, 255, 255, w: width, h: height)),
            ("shaders/effects/offset.vert", Data(vertex.utf8)),
            ("shaders/effects/offset.frag", Data(fragment.utf8))
        ]).write(to: dir.appendingPathComponent("scene.pkg"))
        let renderer = SceneRenderer()
        defer { renderer.teardown() }
        try renderer.mountOffscreen(project: project(id: UUID().uuidString, fileName: "scene.json", dir: dir).with(type: .scene))
        renderer.pause()
        let binding = try XCTUnwrap(renderer.layers.first?.effects.first?.bind)
        switch binding {
        case .translated: break
        default: XCTFail("expected the GLSL effect pipeline")
        }
        let url = try XCTUnwrap(renderer.captureFrames(width: width, height: height, times: [0], toDir: dir).first)
        return try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: url)))
    }

    private func checkOffset(_ image: NSBitmapImageRep, file: StaticString = #filePath, line: UInt = #line) throws {
        let w = image.pixelsWide, h = image.pixelsHigh
        func color(_ x: Int, _ y: Int) throws -> NSColor {
            try XCTUnwrap(image.colorAt(x: x, y: y))
        }
        let center = try color(w / 2, h / 2)
        XCTAssertEqual(center.redComponent, 0.25 + 0.5 / CGFloat(w), accuracy: 0.012, file: file, line: line)
        XCTAssertEqual(center.greenComponent, 0.75 + 0.5 / CGFloat(h), accuracy: 0.012, file: file, line: line)
        XCTAssertEqual(try color(w / 4 - 1, h / 2).blueComponent, 0, accuracy: 0.01, file: file, line: line)
        XCTAssertEqual(try color(w / 4, h / 2).blueComponent, 0.25, accuracy: 0.01, file: file, line: line)
        XCTAssertEqual(try color(w / 2, 3 * h / 4 - 1).blueComponent, 0.25, accuracy: 0.01, file: file, line: line)
        XCTAssertEqual(try color(w / 2, 3 * h / 4).blueComponent, 0, accuracy: 0.01, file: file, line: line)
    }

    func testProjectedEffectAppliesTexturePixelOffsetsBeforeProjection() throws {
        try checkOffset(capture(projected: true))
        try checkOffset(capture(projected: true, width: 32, height: 64))
        try checkOffset(capture(projected: true, effectMatrix: true, viaHelper: true))
    }

    func testUnprojectedEffectKeepsClipCoordinatesDespiteInactiveMatrixBranch() throws {
        try checkOffset(capture(projected: false))
    }

    func testProjectedEffectAndItsInverseRoundTripPixelCoordinates() throws {
        try checkOffset(capture(projected: true, roundTrip: true))
        try checkOffset(capture(projected: true, roundTrip: true, effectMatrix: true))
    }

    private func bundled(_ path: String, times: [Float] = [6]) throws -> [NSBitmapImageRep] {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal") }
        let root = try XCTUnwrap(bundledWEAssetsRoot())
        let example = root.appendingPathComponent(path)
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let renderer = SceneRenderer()
        defer { renderer.teardown() }
        try renderer.mountOffscreen(project: ProjectJSONParser.parse(folderURL: example))
        renderer.pause()
        let urls = renderer.captureFrames(width: 256, height: 256, times: times, toDir: dir)
        XCTAssertEqual(urls.count, times.count)
        return try urls.map { try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: $0))) }
    }

    func testBundledSkewShiftsTheBlueFrameInOppositeDirectionsAtTheTopAndBottom() throws {
        let image = try XCTUnwrap(bundled("effects/skew/preview").first)
        // Opposite shears of ±0.19 should move the top half rightwards and the
        // bottom half leftwards. A plain unwarped source would also have blue pixels.
        func meanBlueX(_ rows: Range<Int>) throws -> Int {
            var count = 0, sum = 0
            for y in rows {
                for x in 0..<256 {
                    let pixel = try XCTUnwrap(image.colorAt(x: x, y: y))
                    if pixel.blueComponent > pixel.redComponent + 0.45 {
                        count += 1
                        sum += x
                    }
                }
            }
            XCTAssertGreaterThan(count, 2_000)
            return sum / max(count, 1)
        }
        XCTAssertGreaterThan(try meanBlueX(0..<128), 145)
        XCTAssertLessThan(try meanBlueX(128..<256), 110)
    }

    func testBundledPerspectiveShowsTheNarrowTopAndWideBottomOfTheTestCard() throws {
        let image = try XCTUnwrap(bundled("effects/perspective/preview").first)
        // At y=56 the left edge is indented by Top=0.29. At y=190 the
        // Bottom=-0.01 side spans nearly the entire available width.
        func coverage(_ y: Int) throws -> Int {
            try (0..<256).reduce(0) { n, x in
                let c = try XCTUnwrap(image.colorAt(x: x, y: y))
                return n + (abs(c.redComponent - 0.7) > 0.03 || abs(c.blueComponent - 0.7) > 0.03 ? 1 : 0)
            }
        }
        XCTAssertGreaterThan(try coverage(190), try coverage(56) + 25)
        XCTAssertGreaterThan(try coverage(56), 25)
        XCTAssertLessThan(try coverage(190), 230)
    }

    func testBundledFoliageKeepsVisibleMovingLeavesWithAbsolutePixelDisplacements() throws {
        for path in ["effects/foliagesway/preview", "presets/fern/preview"] {
            let images = try bundled(path, times: [0, 6])
            let areas = try images.map { image -> Set<Int> in
                var indices = Set<Int>()
                for y in stride(from: 0, to: 256, by: 2) {
                    for x in stride(from: 0, to: 256, by: 2) {
                        let c = try XCTUnwrap(image.colorAt(x: x, y: y))
                        if c.greenComponent > c.blueComponent + 0.1, c.greenComponent > c.redComponent + 0.02 {
                            indices.insert(256 * y + x)
                        }
                    }
                }
                XCTAssertGreaterThan(indices.count, 750, path)
                XCTAssertLessThan(indices.count, 7_000, path)
                return indices
            }
            let first = try XCTUnwrap(areas.first), last = try XCTUnwrap(areas.last)
            XCTAssertGreaterThan(first.symmetricDifference(last).count, 100, path)
        }
    }
}
