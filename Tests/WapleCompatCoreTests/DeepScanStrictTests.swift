import XCTest
import Metal
import WapleCore
import WapleRender
@testable import WapleCompatCore

final class DeepScanStrictTests: XCTestCase {
    private func corpus() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("strict-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func write(_ data: Data, to path: String, in folder: URL) throws {
        let url = folder.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    @discardableResult
    private func scene(_ root: URL, id: String, objects: String = "") throws -> URL {
        let folder = root.appendingPathComponent(id)
        // A workshop ID can be shared by local copies. Count each mounted folder once.
        try write(Data(#"{"type":"scene","workshopid":"1234"}"#.utf8), to: "project.json", in: folder)
        try write(Data("""
        {"general":{"orthogonalprojection":{"width":256,"height":144}},"objects":[\(objects)]}
        """.utf8), to: "scene.json", in: folder)
        return folder
    }

    private func effect(_ root: URL, id: String, fragment: String?, visible: Bool = true,
                        manifest: String = #"{"passes":[{"shader":"audit"}]}"#) throws {
        let folder = try scene(root, id: id, objects: """
          {"id":1,"image":"models/white.json","origin":"128 72 0","size":"256 144",
           "effects":[{"file":"effects/audit/effect.json","visible":\(visible),"passes":[{}]}]}
          """)
        try write(Data(#"{"material":"materials/white.json"}"#.utf8), to: "models/white.json", in: folder)
        try write(Data(#"{"passes":[{"textures":["white"]}]}"#.utf8), to: "materials/white.json", in: folder)
        try write(Data(manifest.utf8), to: "effects/audit/effect.json", in: folder)
        guard let fragment else { return }
        try write(Data("""
        uniform mat4 g_ModelViewProjectionMatrix;
        attribute vec3 a_Position;
        attribute vec2 a_TexCoord;
        varying vec2 v_TexCoord;
        void main() {
            gl_Position = mul(vec4(a_Position, 1.0), g_ModelViewProjectionMatrix);
            v_TexCoord = a_TexCoord;
        }
        """.utf8), to: "shaders/audit.vert", in: folder)
        try write(Data(fragment.utf8), to: "shaders/audit.frag", in: folder)
    }

    private let validFragment = """
        varying vec2 v_TexCoord;
        uniform sampler2D g_Texture0;
        void main() { gl_FragColor = texSample2D(g_Texture0, v_TexCoord); }
        """

    func testMissingAndBrokenSceneAudioHaveDistinctReasonsAndOneFailurePerFolder() throws {
        let root = try corpus()
        try scene(root, id: "good")
        try scene(root, id: "missing", objects: #"{"id":1,"sound":["a.ogg","also-missing.wav"]}"#)
        let bad = try scene(root, id: "broken", objects: #"{"id":1,"sound":["a.ogg","b.wav"]}"#)
        try write(Data("OggSbad".utf8), to: "a.ogg", in: bad)
        try write(Data("broken wave".utf8), to: "b.wav", in: bad)
        let basic = DeepScan.run(rootPath: root.path, only: nil)
        XCTAssertEqual(basic.unsupported, 0)
        XCTAssertTrue(basic.report.contains("strict projects: passed=1 failed=2 unverified=0"))
        XCTAssertTrue(basic.report.contains("audio-missing"))
        XCTAssertTrue(basic.report.contains("ogg-decode"))
        XCTAssertTrue(basic.report.contains("audio-open"))
        XCTAssertEqual(DeepScan.run(rootPath: root.path, only: nil, strict: true).unsupported, 2)
    }

    func testMissingOrUntranslatableShaderCountsWhileInvisibleEffectIsSkipped() throws {
        let root = try corpus()
        try effect(root, id: "unavailable", fragment: nil)
        try effect(root, id: "invisible", fragment: nil, visible: false)
        try effect(root, id: "invalid", fragment: "no main function")
        let result = DeepScan.run(rootPath: root.path, only: nil, strict: true)
        XCTAssertEqual(result.unsupported, 2)
        XCTAssertTrue(result.report.contains("strict projects: passed=1 failed=2 unverified=0"))
        XCTAssertTrue(result.report.contains("shader-missing"))
        XCTAssertTrue(result.report.contains("shader-translation"))
    }

    func testOneBrokenCompiledShaderIsAttributedToEveryReferencingFolder() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal") }
        let root = try corpus()
        let invalid = validFragment.replacingOccurrences(of: "texSample2D(g_Texture0, v_TexCoord)", with: "auditUndefined(v_TexCoord)")
        try effect(root, id: "first", fragment: invalid)
        try effect(root, id: "second", fragment: invalid)
        try effect(root, id: "good", fragment: validFragment)
        let result = DeepScan.run(rootPath: root.path, only: nil, strict: true)
        XCTAssertEqual(result.unsupported, 2)
        XCTAssertTrue(result.report.contains("**Metal compile** (unique MSL): 1/2"))
        XCTAssertTrue(result.report.contains("strict projects: passed=1 failed=2 unverified=0"))
        XCTAssertTrue(result.report.contains("first: shader-compile"))
        XCTAssertTrue(result.report.contains("second: shader-compile"))
    }

    func testUnverifiedProbesAffectOnlyTheirOwnersAndAreNotDecodeFailures() throws {
        let root = try corpus()
        try scene(root, id: "plain")
        try effect(root, id: "shader", fragment: validFragment)
        let folder = try scene(root, id: "sound", objects: #"{"id":1,"sound":["a.ogg"]}"#)
        try write(Data("skip due to budget".utf8), to: "a.ogg", in: folder)
        let result = DeepScan.run(rootPath: root.path, only: nil, strict: true,
                                  ffmpegAvailable: false, device: nil, oggBudget: 0)
        XCTAssertEqual(result.unsupported, 2)
        XCTAssertTrue(result.report.contains("strict projects: passed=1 failed=0 unverified=2"))
        XCTAssertTrue(result.report.contains("shader: metal-unavailable"))
        XCTAssertTrue(result.report.contains("sound: ogg-budget"))
        XCTAssertTrue(result.report.contains("0/0 OK (n/a), fail=0"))
        XCTAssertTrue(result.report.contains("**Metal compile**: SKIPPED"))
    }

    func testLayerDroppedBeforeShaderEnumerationStillSurfacesItsMissingDependency() throws {
        let root = try corpus()
        try scene(root, id: "broken", objects: """
            {"id":1,"image":"models/missing-audit-model.json","effects":[{"file":"effects/audit/effect.json"}]}
            """)
        let result = DeepScan.run(rootPath: root.path, only: nil, strict: true)
        XCTAssertEqual(result.unsupported, 1)
        XCTAssertTrue(result.report.contains("broken: required-asset-missing"))
        XCTAssertEqual(DeepScan.run(rootPath: root.path, only: nil).unsupported, 0)
    }

    func testSharedLookupResolvesRequiredModelsWithoutSweepingAnExternalPack() throws {
        let root = try corpus(), pack = try corpus()
        try scene(root, id: "one", objects: #"{"id":1,"image":"models/audit.json"}"#)
        try write(Data(#"{"material":"materials/audit.json"}"#.utf8), to: "models/audit.json", in: pack)
        try write(Data(#"{"passes":[{"shader":"flat"}]}"#.utf8), to: "materials/audit.json", in: pack)
        try write(Data("unrelated".utf8), to: "materials/unrelated.tex", in: pack)
        let key = "WAPLE_BASE_ASSETS"
        let previous = ProcessInfo.processInfo.environment[key]
        setenv(key, pack.path, 1)
        defer { if let previous { setenv(key, previous, 1) } else { unsetenv(key) } }
        let result = DeepScan.run(rootPath: root.path, only: nil, strict: true)
        XCTAssertEqual(result.unsupported, 0)
        XCTAssertTrue(result.report.contains("- layers: 1 "))
        XCTAssertTrue(result.report.contains("## Stock asset textures (assets/**/*.tex)\n- parsed: 0/0 (n/a)"))
        let csv = root.appendingPathComponent("inventory.csv")
        XCTAssertEqual(ProfilePipeline.runInventory(root: root.path, outCSV: csv), 0)
        XCTAssertTrue(try String(contentsOf: csv, encoding: .utf8).contains("one,0,1,"))
    }

    func testDisabledShaderPassNeedsNoCompilerAndOffscreenOnlyEffectIsRejected() throws {
        let root = try corpus()
        try effect(root, id: "inactive", fragment: nil, manifest: """
            {"passes":[{"shader":"missing","conditions":[{"AUDIT":1}]},{"command":"copy"}]}
            """)
        try effect(root, id: "offscreen", fragment: nil, manifest: """
            {"fbos":[{"name":"buf","format":"rgba8888"}],"passes":[{"command":"copy","target":"buf"}]}
            """)
        try effect(root, id: "output-fallback", fragment: nil, manifest: """
            {"passes":[{"command":"copy","target":"undeclared"}]}
            """)
        let result = DeepScan.run(rootPath: root.path, only: nil, strict: true, ffmpegAvailable: true, device: nil)
        XCTAssertEqual(result.unsupported, 1)
        XCTAssertTrue(result.report.contains("offscreen: effect-output"))
        XCTAssertFalse(result.report.contains("shader-missing"))
        XCTAssertFalse(result.report.contains("metal-unavailable"))
    }

    func testNonNativeVideoUsesInstalledConverterAndReportsWebKitFallbackSeparately() throws {
        let root = try corpus()
        for (id, file) in [("convert", "clip.mkv"), ("browser", "clip.webm"), ("empty", "clip.avi")] {
            let folder = root.appendingPathComponent(id)
            let metadata = try JSONSerialization.data(withJSONObject: ["type": "video", "file": file])
            try write(metadata, to: "project.json", in: folder)
            try write(id == "empty" ? Data() : Data([1]), to: file, in: folder)
        }
        let absent = DeepScan.run(rootPath: root.path, only: nil, strict: true, ffmpegAvailable: false, device: nil)
        XCTAssertEqual(absent.unsupported, 3)
        XCTAssertTrue(absent.report.contains("strict projects: passed=0 failed=2 unverified=1"))
        XCTAssertTrue(absent.report.contains("convert: ffmpeg-unavailable"))
        XCTAssertTrue(absent.report.contains("browser: webm-fallback"))
        XCTAssertTrue(absent.report.contains("empty: video-empty"))
        XCTAssertTrue(absent.report.contains("ffmpeg present on this machine: false"))
        let present = DeepScan.run(rootPath: root.path, only: nil, strict: true, ffmpegAvailable: true, device: nil)
        XCTAssertEqual(present.unsupported, 1)
        XCTAssertTrue(present.report.contains("strict projects: passed=2 failed=1 unverified=0"))
        XCTAssertTrue(present.report.contains("ffmpeg present on this machine: true"))
        XCTAssertEqual(DeepScan.run(rootPath: root.path, only: nil).unsupported, 0)
    }

    func testStillImagesUseRendererDecoderAndPresetsCanResolveTheirType() throws {
        let root = try corpus()
        let png = try XCTUnwrap(OffscreenCapture.png(rgba: [190, 30, 62, 255], width: 1, height: 1))
        for id in ["valid", "broken"] {
            let folder = root.appendingPathComponent(id)
            try write(Data(#"{"type":"image","file":"cover.png"}"#.utf8), to: "project.json", in: folder)
            try write(id == "valid" ? png : Data("invalid".utf8), to: "cover.png", in: folder)
        }
        try write(Data(#"{"type":"preset","dependency":"valid"}"#.utf8),
                  to: "preset/project.json", in: root)
        let result = DeepScan.run(rootPath: root.path, only: nil, strict: true)
        XCTAssertEqual(result.unsupported, 1)
        XCTAssertTrue(result.report.contains("broken: image-decode"))
        XCTAssertTrue(result.report.contains("| image | 2 | 1 |"))
        XCTAssertEqual(DeepScan.run(rootPath: root.path, only: "preset", strict: true).unsupported, 0)
    }
}
