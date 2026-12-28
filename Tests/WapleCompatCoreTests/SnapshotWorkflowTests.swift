import XCTest
import AppKit
import Metal
import WapleCore
import WapleSnapshot
import WapleRender
@testable import WapleCompatCore

final class SnapshotWorkflowTests: XCTestCase {
    private var settingsSuite: String!
    override func setUpWithError() throws {
        settingsSuite = "waple.snapshot.workflow.\(UUID().uuidString)"
        SceneRenderSettings.defaults = try XCTUnwrap(UserDefaults(suiteName: settingsSuite))
        BaseAssetsSettings.defaults = SceneRenderSettings.defaults
    }
    override func tearDownWithError() throws {
        SceneRenderSettings.defaults.removePersistentDomain(forName: settingsSuite)
        SceneRenderSettings.defaults = .standard
        BaseAssetsSettings.defaults = .standard
    }

    private func root() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("snapshot-workflow-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func scene(_ root: URL, id: String, packed: Bool = false) throws -> WallpaperProject {
        let folder = root.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let json = Data(#"{"general":{"orthogonalprojection":{"width":256,"height":144},"clearcolor":"0.5 0.5 0.5"},"objects":[]}"#.utf8)
        let file = packed ? "scene.pkg" : "custom.json"
        try JSONSerialization.data(withJSONObject: ["type": "scene", "file": file]).write(to: folder.appendingPathComponent("project.json"))
        if packed {
            func integer(_ value: Int) -> Data {
                var value = UInt32(value).littleEndian
                return withUnsafeBytes(of: &value) { Data($0) }
            }
            let name = Data("scene.json".utf8)
            var data = integer(8)
            data.append(Data("PKGV0001".utf8)); data.append(integer(1))
            data.append(integer(name.count)); data.append(name); data.append(integer(0)); data.append(integer(json.count)); data.append(json)
            try data.write(to: folder.appendingPathComponent(file))
        } else { try json.write(to: folder.appendingPathComponent(file)) }
        return try ProjectJSONParser.parse(folderURL: folder)
    }

    private func writePNG(_ pixels: [UInt8], to url: URL) throws {
        let w = SnapshotPipeline.thumbW, h = SnapshotPipeline.thumbH
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: w * 4, bitsPerPixel: 32))
        let destination = try XCTUnwrap(rep.bitmapData)
        pixels.withUnsafeBufferPointer { source in destination.update(from: source.baseAddress!, count: pixels.count) }
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: url)
    }

    private func helper(in root: URL, images: [String: URL]) throws -> URL {
        let fixtures = root.appendingPathComponent("fixtures")
        try FileManager.default.createDirectory(at: fixtures, withIntermediateDirectories: true)
        for (id, image) in images { try FileManager.default.copyItem(at: image, to: fixtures.appendingPathComponent("\(id).png")) }
        let helper = root.appendingPathComponent("helper.sh")
        try Data("""
        #!/bin/sh
        if [ "$1" = "--scripts" ]; then shift; fi
        for image in "$(dirname "$0")"/fixtures/*.png; do
          [ -f "$image" ] || continue
          cp "$image" "$3/" || exit 1
        done
        """.utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        return helper
    }

    private func withHelper(_ helper: URL, body: () throws -> Void) rethrows {
        let old = ProcessInfo.processInfo.environment["WAPLE_SNAPSHOT_HELPER"]
        setenv("WAPLE_SNAPSHOT_HELPER", helper.path, 1)
        defer {
            if let old { setenv("WAPLE_SNAPSHOT_HELPER", old, 1) }
            else { unsetenv("WAPLE_SNAPSHOT_HELPER") }
        }
        try body()
    }

    private func baseline(in root: URL, pixels: [UInt8], deterministic: Bool) throws -> URL {
        let baseline = root.appendingPathComponent("baseline")
        let thumbs = baseline.appendingPathComponent("thumbs")
        try FileManager.default.createDirectory(at: thumbs, withIntermediateDirectories: true)
        try writePNG(pixels, to: thumbs.appendingPathComponent("subject.png"))
        let entry = SnapshotEntry(id: "subject", width: SnapshotPipeline.thumbW, height: SnapshotPipeline.thumbH,
                                  hash: fnv1a(pixels), meanLuma: meanLuma(rgba: pixels), deterministic: deterministic, selfMaxDiff: 0)
        try SnapshotManifest(gitSHA: "fixture", label: "fixture", thumbWidth: SnapshotPipeline.thumbW,
            thumbHeight: SnapshotPipeline.thumbH, captureTime: SnapshotPipeline.primaryCaptureTime,
            createdAt: "fixture", entries: [entry], empties: [], failures: [], activeDebugGates: [], scriptsEnabled: false)
            .encoded().write(to: baseline.appendingPathComponent("manifest.json"))
        return baseline
    }

    @MainActor func testPublicCaptureIncludesMixedProjectsAndProducesReadableManifestAndPNGs() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal") }
        let root = try root(), corpus = root.appendingPathComponent("corpus")
        let packed = try scene(corpus, id: "packed", packed: true)
        let loose = try scene(corpus, id: "loose")
        let frames = root.appendingPathComponent("frames")
        try FileManager.default.createDirectory(at: frames, withIntermediateDirectories: true)
        var images: [String: URL] = [:]
        for project in [packed, loose] {
            guard case let .pixels(_, png) = try SnapshotPipeline.captureFrame(project: project, into: frames) else {
                return XCTFail("synthetic scene must render")
            }
            let saved = root.appendingPathComponent("\(project.id).png")
            try FileManager.default.copyItem(at: png, to: saved); images[project.id] = saved
        }
        let helper = try helper(in: root, images: images)
        try withHelper(helper) {
            let output = root.appendingPathComponent("captures")
            XCTAssertEqual(SnapshotPipeline.runCapture(root: corpus.path, outDir: output, label: "new"), 0)
            let captured = output.appendingPathComponent("new")
            let manifest = try SnapshotManifest.decode(Data(contentsOf: captured.appendingPathComponent("manifest.json")))
            XCTAssertEqual(manifest.entries.map(\.id), ["loose", "packed"])
            XCTAssertTrue(manifest.failures.isEmpty)
            XCTAssertEqual(manifest.scriptsEnabled, false)
            for entry in manifest.entries {
                let rgba = try XCTUnwrap(SnapshotPipeline.pngToRGBA(captured.appendingPathComponent("thumbs/\(entry.id).png"),
                    width: manifest.thumbWidth, height: manifest.thumbHeight))
                XCTAssertEqual(entry.hash, fnv1a(rgba))
            }
            XCTAssertEqual(SnapshotPipeline.runCompare(root: corpus.path, baselineDir: captured), 0)
        }
    }

    @MainActor func testCaptureRecordsBrokenSceneMetadataAndExplainsNonSceneExclusions() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal") }
        let root = try root(), corpus = root.appendingPathComponent("corpus")
        let good = try scene(corpus, id: "good")
        let broken = try scene(corpus, id: "broken", packed: true)
        try Data("{broken".utf8).write(to: broken.folderURL.appendingPathComponent("project.json"))
        let video = try scene(corpus, id: "video", packed: true)
        try Data(#"{"type":"video","file":"clip.mp4"}"#.utf8)
            .write(to: video.folderURL.appendingPathComponent("project.json"))
        XCTAssertEqual(SnapshotPipeline.sceneFolders(root: broken.folderURL.path).map(\.path), [broken.folderURL.path])
        guard case let .pixels(_, png) = try SnapshotPipeline.captureFrame(project: good, into: root) else {
            return XCTFail("synthetic scene must render")
        }
        let helper = try helper(in: root, images: ["good": png])
        let output = root.appendingPathComponent("captures")
        withHelper(helper) {
            XCTAssertEqual(SnapshotPipeline.runCapture(root: corpus.path, outDir: output, label: "mixed"), 1)
        }
        let data = try Data(contentsOf: output.appendingPathComponent("mixed/manifest.json"))
        let manifest = try SnapshotManifest.decode(data)
        XCTAssertEqual(manifest.entries.map(\.id), ["good"])
        XCTAssertEqual(manifest.failures, ["broken"])
        let reasons = try XCTUnwrap(manifest.failureReasons)
        XCTAssertTrue(reasons["broken"]?.contains("project.json") == true)
        let exclusions = try XCTUnwrap(manifest.excludedProjects)
        XCTAssertTrue(exclusions["video"]?.contains("video") == true)
    }

    @MainActor func testAnalyzerDeepScanInventoryAndRendererChooseTheSameSceneSource() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal") }
        let root = try root(), corpus = root.appendingPathComponent("backgrounds")
        let fm = FileManager.default
        for file in ["scene.json", "gifscene.json"] {
            let project = try scene(corpus, id: file)
            try Data(#"{"type":"scene"}"#.utf8).write(to: project.folderURL.appendingPathComponent("project.json"))
            try fm.moveItem(at: project.folderURL.appendingPathComponent("custom.json"),
                            to: project.folderURL.appendingPathComponent(file))
        }
        let custom = try scene(corpus, id: "declared").folderURL
        try Data("bad".utf8).write(to: custom.appendingPathComponent("scene.json"))
        try Data("bad".utf8).write(to: custom.appendingPathComponent("scene.pkg"))
        let stem = try scene(corpus, id: "sibling", packed: true).folderURL
        try fm.moveItem(at: stem.appendingPathComponent("scene.pkg"), to: stem.appendingPathComponent("custom.pkg"))
        try Data(#"{"type":"scene","file":"custom.json"}"#.utf8).write(to: stem.appendingPathComponent("project.json"))
        let broken = try scene(corpus, id: "invalid").folderURL
        try fm.moveItem(at: broken.appendingPathComponent("custom.json"), to: broken.appendingPathComponent("scene.json"))
        try Data("bad".utf8).write(to: broken.appendingPathComponent("custom.json"))

        let folders = SnapshotPipeline.sceneFolders(root: root.path)
        XCTAssertEqual(folders.map(\.lastPathComponent), ["declared", "gifscene.json", "invalid", "scene.json", "sibling"])
        for folder in folders {
            let id = folder.lastPathComponent
            let expectedBlocked = id == "invalid" ? 1 : 0
            let report = try WallpaperCompatibilityAnalyzer.scan(rootURL: folder)
            XCTAssertEqual(report.summary.totalProjects, 1, id)
            XCTAssertEqual(report.summary.blockedProjects, expectedBlocked, id)
            let deep = DeepScan.run(rootPath: folder.path, only: nil, strict: true)
            XCTAssertTrue(deep.projectsFound, id)
            XCTAssertEqual(deep.unsupported, expectedBlocked, id)
            let inventory = ProfilePipeline.runInventory(root: folder.path, outCSV: root.appendingPathComponent("inventory.csv"))
            XCTAssertEqual(inventory, expectedBlocked == 0 ? 0 : 2, id)
            let project = try ProjectJSONParser.parse(folderURL: folder)
            if expectedBlocked != 0 {
                XCTAssertThrowsError(try SnapshotPipeline.captureFrame(project: project, into: root), id)
            } else {
                guard case .pixels = try SnapshotPipeline.captureFrame(project: project, into: root) else {
                    XCTFail("no rendered frame for \(id)")
                    continue
                }
            }
        }
    }

    func testAllExcludedCaptureRecordsWhyNoSceneWasSelected() throws {
        let root = try root(), corpus = root.appendingPathComponent("corpus")
        let output = root.appendingPathComponent("captures")
        let video = try scene(corpus, id: "movie", packed: true)
        try Data(#"{"type":"video","file":"movie.mp4"}"#.utf8).write(to: video.folderURL.appendingPathComponent("project.json"))
        let invalid = try scene(corpus, id: "other")
        try Data("malformed".utf8).write(to: invalid.folderURL.appendingPathComponent("project.json"))
        XCTAssertEqual(SnapshotPipeline.runCapture(root: corpus.path, outDir: output, label: "none"), 2)
        let manifest = try SnapshotManifest.decode(Data(contentsOf: output.appendingPathComponent("none/manifest.json")))
        XCTAssertTrue(manifest.entries.isEmpty)
        XCTAssertTrue(manifest.failures.isEmpty)
        XCTAssertEqual(manifest.excludedProjects?["movie"], "type=video")
        XCTAssertTrue(manifest.excludedProjects?["other"]?.contains("project.json") == true)
    }

    @MainActor func testNewCaptureLeavesScriptControlledLayerVisibleUntilOptIn() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal") }
        let root = try root(), project = try scene(root, id: "script")
        let folder = project.folderURL
        for subdir in ["models", "materials"] {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent(subdir), withIntermediateDirectories: true)
        }
        try Data("""
        {"general":{"orthogonalprojection":{"width":256,"height":144},"clearcolor":"0 0 0"},
         "objects":[{"id":1,"image":"models/white.json","origin":"128 72 0","size":"256 144",
                     "visible":{"value":true,"script":"export function update(v){ return false; }"}}]}
        """.utf8).write(to: folder.appendingPathComponent("custom.json"))
        try Data(#"{"material":"materials/white.json"}"#.utf8).write(to: folder.appendingPathComponent("models/white.json"))
        try Data(#"{"passes":[{"textures":["white"]}]}"#.utf8).write(to: folder.appendingPathComponent("materials/white.json"))
        var texture = Data("TEXV0005".utf8)
        texture.append(Data(repeating: 0, count: 34))
        texture.append(try XCTUnwrap(OffscreenCapture.png(rgba: [UInt8](repeating: 255, count: 8 * 8 * 4),
                                                         width: 8, height: 8)))
        try texture.write(to: folder.appendingPathComponent("materials/white.tex"))

        guard case let .pixels(visible, _) = try SnapshotPipeline.captureFrame(project: project, into: root) else {
            return XCTFail("synthetic scene must render")
        }
        XCTAssertGreaterThan(meanLuma(rgba: visible), 0.9)
        XCTAssertEqual(SnapshotPipeline.solidEndpoint(visible), "white")
        guard case let .pixels(hidden, _) = try SnapshotPipeline.captureFrame(project: project, into: root,
                                                                             scriptsEnabled: true) else {
            return XCTFail("opted-in scene must render")
        }
        XCTAssertLessThan(meanLuma(rgba: hidden), 0.1)
        XCTAssertEqual(SnapshotPipeline.solidEndpoint(hidden), "black")
        var detail = hidden
        detail[detail.count - 2] = 1
        XCTAssertNil(SnapshotPipeline.solidEndpoint(detail))
    }

    @MainActor func testCompareRequiresExplicitScriptsForOldBaselinesAndMatchingSettingsForNewOnes() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal") }
        let root = try root(), project = try scene(root, id: "subject")
        guard case let .pixels(pixels, png) = try SnapshotPipeline.captureFrame(project: project, into: root) else {
            return XCTFail("synthetic scene must render")
        }
        let baseline = try baseline(in: root, pixels: pixels, deterministic: true)
        let manifestURL = baseline.appendingPathComponent("manifest.json")
        var manifest = try SnapshotManifest.decode(Data(contentsOf: manifestURL))
        let helper = try helper(in: root, images: ["subject": png])
        try withHelper(helper) {
            func compare(scripts: Bool) -> Int32 {
                SnapshotPipeline.runCompare(root: project.folderURL.path, baselineDir: baseline, scriptsEnabled: scripts)
            }
            XCTAssertEqual(compare(scripts: true), 2)
            for setting in [nil, true] as [Bool?] {
                manifest.scriptsEnabled = setting
                try manifest.encoded().write(to: manifestURL)
                XCTAssertEqual(compare(scripts: false), 2)
                XCTAssertEqual(compare(scripts: true), 0)
            }
        }
    }

    @MainActor func testCompareRefusesDuplicateIDsThatWouldCountTheSameSceneTwice() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal") }
        let root = try root(), project = try scene(root, id: "subject")
        guard case let .pixels(pixels, png) = try SnapshotPipeline.captureFrame(project: project, into: root) else {
            return XCTFail("synthetic scene must render")
        }
        let baseline = try baseline(in: root, pixels: pixels, deterministic: true)
        let manifestURL = baseline.appendingPathComponent("manifest.json")
        var manifest = try SnapshotManifest.decode(Data(contentsOf: manifestURL))
        manifest.entries.append(manifest.entries[0])
        try manifest.encoded().write(to: manifestURL)
        let helper = try helper(in: root, images: ["subject": png])
        withHelper(helper) {
            XCTAssertEqual(SnapshotPipeline.runCompare(root: project.folderURL.path, baselineDir: baseline), 2)
        }
    }

    @MainActor func testCompareKeepsNinetyPercentDefaultAndCanRequireCompleteCoverage() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal") }
        let root = try root(), corpus = root.appendingPathComponent("corpus")
        let project = try scene(corpus, id: "subject")
        guard case let .pixels(pixels, png) = try SnapshotPipeline.captureFrame(project: project, into: root) else {
            return XCTFail("synthetic scene must render")
        }
        let baseline = try baseline(in: root, pixels: pixels, deterministic: true)
        let manifestURL = baseline.appendingPathComponent("manifest.json")
        var manifest = try SnapshotManifest.decode(Data(contentsOf: manifestURL))
        var images = ["subject": png]
        for i in 1...9 {
            var entry = manifest.entries[0]
            entry.id = "subject\(i)"
            manifest.entries.append(entry)
            try writePNG(pixels, to: baseline.appendingPathComponent("thumbs/\(entry.id).png"))
            if i < 9 {
                _ = try scene(corpus, id: entry.id)
                images[entry.id] = png
            }
        }
        try manifest.encoded().write(to: manifestURL)
        let helper = try helper(in: root, images: images)
        try withHelper(helper) {
            XCTAssertEqual(SnapshotPipeline.runCompare(root: corpus.path, baselineDir: baseline), 0)
            XCTAssertEqual(SnapshotPipeline.runCompare(root: corpus.path, baselineDir: baseline, requireComplete: true), 2)
            try Data("bad PNG".utf8).write(to: baseline.appendingPathComponent("thumbs/subject8.png"))
            XCTAssertEqual(SnapshotPipeline.runCompare(root: corpus.path, baselineDir: baseline), 2)
        }
    }

    func testSettingsPinsDoNotWriteResolvedDefaultsIntoTheCallerStore() throws {
        let root = try root()
        let original = SceneRenderSettings.defaults
        let before = original.persistentDomain(forName: settingsSuite) as NSDictionary?
        let restore = SnapshotPipeline.pinRenderSettings(root: root.path)
        XCTAssertEqual(SceneRenderSettings.fitMode, SnapshotPipeline.fitMode)
        XCTAssertEqual(original.persistentDomain(forName: settingsSuite) as NSDictionary?, before)
        restore()
        XCTAssertTrue(SceneRenderSettings.defaults === original)
        XCTAssertTrue(BaseAssetsSettings.defaults === original)
        XCTAssertEqual(original.persistentDomain(forName: settingsSuite) as NSDictionary?, before)
    }

    @MainActor func testPublicCompareFailsWhenCurrentBuildLosesDeterminism() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal") }
        let root = try root(), corpus = root.appendingPathComponent("corpus")
        let project = try scene(corpus, id: "subject")
        guard case let .pixels(pixels, _) = try SnapshotPipeline.captureFrame(project: project, into: root) else {
            return XCTFail("synthetic scene must render")
        }
        let baseline = try baseline(in: root, pixels: pixels, deterministic: true)
        var changed = pixels
        for index in changed.indices where index % 4 != 3 { changed[index] = pixels[index] > 223 ? 0 : pixels[index] + 32 }
        let second = root.appendingPathComponent("second.png")
        try writePNG(changed, to: second)
        let helper = try helper(in: root, images: ["subject": second])
        withHelper(helper) { XCTAssertEqual(SnapshotPipeline.runCompare(root: corpus.path, baselineDir: baseline), 1) }
    }

    @MainActor func testOnlyMeasuredNondeterminismOnBothSidesIsAdvisory() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal") }
        let root = try root(), project = try scene(root, id: "subject")
        guard case let .pixels(pixels, _) = try SnapshotPipeline.captureFrame(project: project, into: root) else {
            return XCTFail("synthetic scene must render")
        }
        var black = pixels
        for i in black.indices where i % 4 != 3 { black[i] = 0 }
        let baseline = try baseline(in: root, pixels: black, deterministic: false)
        let manifestURL = baseline.appendingPathComponent("manifest.json")
        var manifest = try SnapshotManifest.decode(Data(contentsOf: manifestURL))
        let helper = try helper(in: root, images: ["subject": baseline.appendingPathComponent("thumbs/subject.png")])
        try withHelper(helper) {
            func compare(complete: Bool) -> Int32 {
                SnapshotPipeline.runCompare(root: project.folderURL.path, baselineDir: baseline, requireComplete: complete)
            }
            manifest.entries[0].selfMaxDiff = 32
            try manifest.encoded().write(to: manifestURL)
            XCTAssertEqual(compare(complete: true), 0, "two nondeterministic captures preserve the advisory contract")
            manifest.entries[0].selfMaxDiff = -1
            try manifest.encoded().write(to: manifestURL)
            XCTAssertEqual(compare(complete: false), 1, "a missing self-check cannot downgrade a regression")
            XCTAssertEqual(compare(complete: true), 2)
        }
    }

    @MainActor func testCompareUsesDirectProjectRootAndSelfCheckCanSelectBaselineScenes() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal") }
        let root = try root(), corpus = root.appendingPathComponent("corpus")
        let project = try scene(corpus, id: "subject")
        let unrelated = try scene(corpus, id: "unrelated")
        try Data("invalid scene".utf8).write(to: unrelated.folderURL.appendingPathComponent("custom.json"))

        guard case let .pixels(pixels, png) = try SnapshotPipeline.captureFrame(project: project, into: root) else {
            return XCTFail("synthetic scene must render")
        }
        let baseline = try baseline(in: root, pixels: pixels, deterministic: true)
        let helper = try helper(in: root, images: ["subject": png])
        withHelper(helper) {
            XCTAssertEqual(SnapshotPipeline.runCompare(root: project.folderURL.path, baselineDir: baseline), 0)
        }
        let secondPass = root.appendingPathComponent("second-pass")
        XCTAssertEqual(SnapshotPipeline.runSelfCheckPass(root: corpus.path, outDir: secondPass, sceneIDs: ["subject"]), 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: secondPass.path), ["subject.png"])
    }

    @MainActor func testPublicCompareTightensHistoricNondeterministicEntryAndRejectsMissingSelfCheck() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal") }
        let root = try root(), corpus = root.appendingPathComponent("corpus")
        let project = try scene(corpus, id: "subject")
        guard case let .pixels(pixels, png) = try SnapshotPipeline.captureFrame(project: project, into: root) else {
            return XCTFail("synthetic scene must render")
        }
        let second = root.appendingPathComponent("second.png")
        try FileManager.default.copyItem(at: png, to: second)
        var changed = pixels
        for index in changed.indices where index % 4 != 3 { changed[index] = pixels[index] > 251 ? pixels[index] - 4 : pixels[index] + 4 }
        let baseline = try baseline(in: root, pixels: changed, deterministic: false)
        XCTAssertTrue(goldenVerdict(diffRGBA(pixels, changed), baselineMeanLuma: meanLuma(rgba: changed), deterministic: false).pass,
                      "fixture must expose the old lax-only false success")
        let helper = try helper(in: root, images: ["subject": second])
        withHelper(helper) { XCTAssertEqual(SnapshotPipeline.runCompare(root: corpus.path, baselineDir: baseline), 1) }
        try FileManager.default.removeItem(at: root.appendingPathComponent("fixtures/subject.png"))
        withHelper(helper) { XCTAssertEqual(SnapshotPipeline.runCompare(root: corpus.path, baselineDir: baseline), 2) }
    }
}
