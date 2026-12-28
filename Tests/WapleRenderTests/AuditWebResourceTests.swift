import XCTest
import WebKit
@testable import WapleCore
@testable import WapleRender

@MainActor
final class AuditWebResourceTests: XCTestCase {
    func testIndividualFileGrantAndDirectoryGrantExpireWithoutAMountChange() throws {
        let project = try tempDir(), allowed = try tempDir()
        let id = UUID().uuidString
        defer {
            UserPropertyStore.reset(id: id)
            for dir in [project, allowed] { try? FileManager.default.removeItem(at: dir) }
        }
        let handler = WallpaperSchemeHandler(rootURL: project)
        let file = allowed.appendingPathComponent("단일 #1.png")
        let sibling = allowed.appendingPathComponent("second.png")
        try Data([1]).write(to: file)
        try Data([2]).write(to: sibling)
        UserPropertyStore.setResourceGrant(absolutePath: file.path, key: "photo", id: id)
        let raw = try XCTUnwrap(handler.registerResource(file, property: "photo", directory: false, grantID: id))
        let url = try XCTUnwrap(URL(string: raw))
        XCTAssertEqual(handler.resolve(url)?.path, file.resolvingSymlinksInPath().path)
        XCTAssertNil(handler.resolve(url.deletingLastPathComponent().appendingPathComponent(sibling.lastPathComponent)))
        UserPropertyStore.setResourceGrant(absolutePath: nil, key: "photo", id: id)
        XCTAssertNil(handler.resolve(url))
        UserPropertyStore.setResourceGrant(absolutePath: allowed.path, key: "slides", id: id)
        _ = try XCTUnwrap(handler.registerResource(allowed, property: "slides", directory: true, grantID: id))
        let child = try XCTUnwrap(handler.assetURL(filePath: sibling.resolvingSymlinksInPath().path, property: "slides"))
        let childURL = try XCTUnwrap(URL(string: child))
        XCTAssertEqual(handler.resolve(childURL)?.path, sibling.resolvingSymlinksInPath().path)
        UserPropertyStore.setResourceGrant(absolutePath: nil, key: "slides", id: id)
        XCTAssertNil(handler.resolve(childURL))
        let preset = try XCTUnwrap(handler.registerResource(file, property: "preset", directory: false, grantID: nil))
        let presetURL = try XCTUnwrap(URL(string: preset))
        XCTAssertNotNil(handler.resolve(presetURL))
        handler.revokeResources()
        XCTAssertNil(handler.resolve(presetURL))
    }

    func testPresetInheritanceResolvesEachWinningKeyInItsOwnResourceRoot() throws {
        let projectRoot = try tempDir(), inner = try tempDir(), outer = try tempDir()
        defer { for dir in [projectRoot, inner, outer] { try? FileManager.default.removeItem(at: dir) } }
        let file = "same.png"
        let first = inner.appendingPathComponent(file), second = outer.appendingPathComponent(file)
        try Data([1]).write(to: first)
        try Data([2]).write(to: second)
        let project = ProjectJSONParser.parse(json: ["type": "scene"], folderURL: projectRoot)
            .with(presetOverrides: ["inherited": .string(file), "own": .string(file)],
                  presetFolderURL: outer, presetResourceRoots: ["inherited": inner])
        let props = UserPropertyStore.overrides(id: project.userStateID, presetOverrides: project.presetOverrides,
            presetResourceRoot: project.presetFolderURL, presetResourceRoots: project.presetResourceRoots)
        let raw = UserPropertyStore.rawOverrides(id: project.userStateID, projectDefaults: [],
            presetOverrides: project.presetOverrides, presetResourceRoot: project.presetFolderURL,
            presetResourceRoots: project.presetResourceRoots)
        XCTAssertEqual(props["inherited"], .string(first.path))
        XCTAssertEqual(raw["inherited"] as? String, first.path)
        XCTAssertEqual(raw["own"] as? String, second.path)
        XCTAssertEqual(SceneRenderer.bitmapTextureData(first.path, propertyKey: "inherited", project: project,
                                                       grants: [:]), Data([1]))
        XCTAssertNil(SceneRenderer.bitmapTextureData(second.path, propertyKey: "inherited", project: project, grants: [:]))
        XCTAssertNil(SceneRenderer.bitmapTextureData(first.path, propertyKey: "own", project: project, grants: [:]))
    }

    func testRandomFetchAllAndFilePropertiesLoadRealImagesFromEachAllowedRoot() throws {
        let root = try tempDir(), chosen = try tempDir(), preset = try tempDir()
        defer { for dir in [root, chosen, preset] { try? FileManager.default.removeItem(at: dir) } }
        let image = try XCTUnwrap(OffscreenCapture.png(rgba: [255, 0, 0, 255], width: 1, height: 1))
        let file = "그림 #2 & 90%.png"
        for dir in [root, chosen, preset] { try image.write(to: dir.appendingPathComponent(file)) }
        let id = root.lastPathComponent
        UserPropertyStore.set(.string(chosen.path), key: "chosen", id: id)
        UserPropertyStore.setResourceGrant(absolutePath: chosen.path, key: "chosen", id: id)
        defer { UserPropertyStore.reset(id: id) }
        try Data("""
        {"type":"web","file":"index.html","general":{"properties":{
            "local":{"type":"file","value":"\(file)"},
            "chosen":{"type":"directory","value":"","mode":"fetchall"},
            "preset":{"type":"file","value":""},
            "denied":{"type":"file","value":"\(chosen.appendingPathComponent(file).path)"}
        }}}
        """.utf8).write(to: root.appendingPathComponent("project.json"))
        try Data("""
        <html><body><script>
          window.results = {};
          function load(key, url) {
            var img = new Image();
            img.onload = function () { results[key] = img.naturalWidth === 1 ? url : 'size'; };
            img.onerror = function () { results[key] = 'error'; };
            img.src = url;
          }
          wallpaperPropertyListener = {
            applyUserProperties: p => { load('property', p.local.value); results.redacted=p.denied.value; },
            userDirectoryFilesAddedOrChanged: (_, files) => load('all', files[0])
          };
          for (const name of ['chosen', 'local', 'preset', 'denied']) {
            wallpaperRequestRandomFileForProperty(name, (key, url) => {
              if (key==='denied') { results.denied=url; } else { load(key, url); }
            });
          }
        </script></body></html>
        """.utf8).write(to: root.appendingPathComponent("index.html"))
        let project = try ProjectJSONParser.parse(folderURL: root)
            .with(presetOverrides: ["preset": .string(file)], presetFolderURL: chosen,
                  presetResourceRoots: ["preset": preset], userStateID: id)
        let renderer = WebRenderer(mode: .web)
        defer { renderer.teardown() }
        try renderer.mount(in: NSView(frame: NSRect(x: 0, y: 0, width: 64, height: 32)), project: project)
        let web = try XCTUnwrap(renderer.webViewForTesting)
        let deadline = Date(timeIntervalSinceNow: 5)
        var results: [String: String] = [:]
        repeat {
            results = pumpEvalJS(web, "window.results") as? [String: String] ?? [:]
        } while results.count < 7 && Date() < deadline
        XCTAssertEqual(results["redacted"], "")
        XCTAssertEqual(results["denied"], "")
        for key in ["property", "local", "chosen", "preset", "all"] {
            let value = try XCTUnwrap(results[key], "\(results)")
            XCTAssertTrue(value.hasPrefix("waple-asset://wallpaper/"), "\(key): \(value)")
            XCTAssertFalse(value.contains(chosen.lastPathComponent))
            XCTAssertEqual(URL(string: value)?.lastPathComponent, file)
        }
        XCTAssertEqual(renderer.resolvedBridgePath(results["preset"]), preset.appendingPathComponent(file).resolvingSymlinksInPath().path)
        XCTAssertEqual(results["chosen"], results["all"])
    }
}

extension WebRenderer {
    /// Resolve the URL through the same scoped handler used by the real WebKit request.
    /// Keep the existing exact-file and containment assertions without accepting POSIX callbacks.
    func resolvedBridgePath(_ value: Any?) -> String? {
        guard let string = value as? String, let url = URL(string: string),
              url.scheme == WallpaperSchemeHandler.scheme, url.host == WallpaperSchemeHandler.host else { return nil }
        return assetHandler?.resolve(url)?.resolvingSymlinksInPath().path
    }
}
