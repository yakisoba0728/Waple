import AppKit
import Metal
import XCTest
@testable import WapleCore
@testable import WapleRender

final class AuditTextDistanceTests: XCTestCase {
    private func definition(_ fields: String) throws -> SceneTextLayer {
        let source = """
        {"objects":[{"text":"A","pointsize":28,"font":"systemfont_arial",\(fields)}]}
        """
        let pkg = ScenePackage.assemble([("scene.json", Data(source.utf8))])
        return try XCTUnwrap(SceneDocument.parse(package: pkg).texts.first)
    }

    func testAuthoredMSDFChangesRasterButPreservesLayoutAndGlyphHoles() throws {
        func raster(msdf: Bool) throws -> TextRasterizer.Raster {
            let layer = try definition("\"msdf\":\(msdf)")
            return try XCTUnwrap(TextRasterizer.render(text: "O", fontData: nil, systemFontName: layer.font,
                              pointSize: layer.pointSize, style: .init(layer: layer)))
        }
        let plain = try raster(msdf: false), field = try raster(msdf: true)
        XCTAssertEqual(plain.hitSize, field.hitSize)
        XCTAssertNotEqual(plain.rgba, field.rgba)
        let center = (field.height / 2 * field.width + field.width / 2) * 4
        XCTAssertEqual(field.rgba[center + 3], 0)
        var intersection = 0, union = 0
        for i in stride(from: 3, to: field.rgba.count, by: 4) {
            if plain.rgba[i] > 127, field.rgba[i] > 127 { intersection += 1 }
            if plain.rgba[i] > 127 || field.rgba[i] > 127 { union += 1 }
        }
        XCTAssertGreaterThan(Double(intersection) / Double(max(1, union)), 0.8)
    }

    func testPerspectiveDistanceFieldSurvivesDynamicRerasterAndRetainsLayerTint() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal") }
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let scene = #"""
        {"camera":{"eye":"0 0 8","center":"0 0 0","up":"0 1 0"},"general":{"fov":50,"clearcolor":"0 0 0"},
         "objects":[{"id":1,"name":"caption","origin":"0 0 0","pointsize":20,"scale":"0.08 0.08 1","msdf":true,
         "color":"0 1 0","text":{"value":"I","script":"export function update(){return engine.runtime<0.5?'I':'WWW';}"}}]}
        """#
        try Data(scene.utf8).write(to: dir.appendingPathComponent("scene.json"))
        let renderer = SceneRenderer()
        defer { renderer.teardown() }
        try renderer.mountOffscreen(project: project(id: UUID().uuidString, fileName: "scene.json", dir: dir).with(type: .scene))
        let frames = renderer.captureFrames(width: 128, height: 128, times: [0,1], toDir: dir)
        XCTAssertEqual(frames.count, 2)
        let counts = try frames.map { frame -> Int in
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: frame)))
            var green = 0
            for y in 0..<128 {
                for x in 0..<128 {
                    if let c = bitmap.colorAt(x: x, y: y), c.greenComponent > 0.7, c.redComponent < 0.1 { green += 1 }
                }
            }
            return green
        }
        XCTAssertGreaterThan(counts.first ?? 0, 4)
        XCTAssertGreaterThan(counts.last ?? 0, (counts.first ?? 0) * 2)
        let texture = try XCTUnwrap(renderer.billboards.first?.texture)
        var rgba = [UInt8](repeating: 0, count: texture.width * texture.height * 4)
        texture.getBytes(&rgba, bytesPerRow: texture.width * 4,
                         from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
        let independent = stride(from: 0, to: rgba.count, by: 4).contains {
            rgba[$0] != rgba[$0+1] && rgba[$0] > 0 && rgba[$0] < 255
        }
        XCTAssertTrue(independent, "the billboard should keep the multi-channel field for fragment sampling")
    }
}
