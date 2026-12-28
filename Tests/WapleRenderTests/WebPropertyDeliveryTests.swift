import XCTest
import WebKit
@testable import WapleCore
@testable import WapleRender

/// WE 의미론: wallpaperPropertyListener 를 **문서 로드 후(async)에 등록해도** 속성을 받아야 한다.
/// (WE 는 등록 즉시 전달; 현 구현은 didFinish 1회 직접 호출이라 늦은 등록이 유실 — RED 재현.)
final class WebPropertyDeliveryTests: XCTestCase {
    override func tearDown() {
        UserPropertyStore.reset(id: "waple_web_reload")
        super.tearDown()
    }

    func testLateRegisteredListenerReceivesProperties() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("waple_web_late", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let html = """
        <html><body><script>
        window.__got = null;
        setTimeout(function() {
          window.wallpaperPropertyListener = {
            applyUserProperties: function(p) { window.__got = p; }
          };
        }, 300);
        </script></body></html>
        """
        try html.write(to: dir.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        let projectJSON = """
        {"type":"web","file":"index.html","title":"late","general":{"properties":{"speed":{"type":"slider","value":7}}}}
        """
        try projectJSON.write(to: dir.appendingPathComponent("project.json"), atomically: true, encoding: .utf8)

        let project = try ProjectJSONParser.parse(folderURL: dir)
        let r = WebRenderer(mode: .web)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 64, height: 36))
        try r.mount(in: container, project: project)
        defer { r.teardown() }
        guard let web = container.subviews.compactMap({ $0 as? WKWebView }).first else {
            XCTFail("no webview"); return
        }
        // 리스너는 300ms 후 등록 — 그 뒤에도 속성이 도착해야 한다(최대 5초 폴링).
        let deadline = Date(timeIntervalSinceNow: 5)
        var got: Any? = nil
        while Date() < deadline {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
            let sem = DispatchSemaphore(value: 0)
            web.evaluateJavaScript("JSON.stringify(window.__got)") { v, _ in got = v; sem.signal() }
            _ = sem.wait(timeout: .now() + 1)
            if let s = got as? String, s != "null" { break }
        }
        let s = try XCTUnwrap(got as? String)
        XCTAssertTrue(s.contains("speed"), "늦게 등록한 리스너가 속성을 받아야: \(s)")
        XCTAssertTrue(s.contains("7"), s)
    }

    func testReloadReceivesSavedUserPropertiesAgain() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("waple_web_reload", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        UserPropertyStore.set(.number(11), key: "speed", id: dir.lastPathComponent)
        let html = """
        <html><body><script>
        window.__propsSeen = Number(sessionStorage.getItem('propsSeen') || '0');
        window.__lastSpeed = Number(sessionStorage.getItem('lastSpeed') || '0');
        window.wallpaperPropertyListener = {
          applyUserProperties: function(p) {
            if (p.speed) {
              var seen = Number(sessionStorage.getItem('propsSeen') || '0') + 1;
              sessionStorage.setItem('propsSeen', String(seen));
              sessionStorage.setItem('lastSpeed', String(p.speed.value));
              window.__propsSeen = seen;
              window.__lastSpeed = p.speed.value;
              if (sessionStorage.getItem('didReload') !== '1') {
                sessionStorage.setItem('didReload', '1');
                setTimeout(function() { window.location.reload(); }, 0);
              }
            }
          }
        };
        </script></body></html>
        """
        try html.write(to: dir.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        let projectJSON = """
        {"type":"web","file":"index.html","title":"reload","general":{"properties":{"speed":{"type":"slider","value":7}}}}
        """
        try projectJSON.write(to: dir.appendingPathComponent("project.json"), atomically: true, encoding: .utf8)

        let project = try ProjectJSONParser.parse(folderURL: dir)
        let renderer = WebRenderer(mode: .web)
        try renderer.mount(in: NSView(frame: NSRect(x: 0, y: 0, width: 64, height: 36)), project: project)
        defer { renderer.teardown() }

        let got = try waitForJSON(renderer.webViewForTesting, script: """
        JSON.stringify({
          seen: Number(sessionStorage.getItem('propsSeen') || '0'),
          lastSpeed: Number(sessionStorage.getItem('lastSpeed') || '0'),
          didReload: sessionStorage.getItem('didReload') === '1'
        })
        """) { obj in
            (obj["seen"] as? Int ?? 0) >= 2
        }
        XCTAssertEqual(got["seen"] as? Int, 2)
        XCTAssertEqual(got["lastSpeed"] as? Int, 11)
        XCTAssertEqual(got["didReload"] as? Bool, true)
    }

    func testSameOriginFrameReceivesBridgeAndProperties() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("waple_web_frame_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try """
        <html><body><iframe id="child" src="child.html"></iframe></body></html>
        """.write(to: dir.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        try """
        <html><body><script>
        window.__hasBridge = typeof window.wallpaperRequestRandomFileForProperty === 'function';
        window.__childGot = null;
        window.wallpaperPropertyListener = {
          applyUserProperties: function(p) { window.__childGot = p.speed && p.speed.value; }
        };
        </script></body></html>
        """.write(to: dir.appendingPathComponent("child.html"), atomically: true, encoding: .utf8)
        try """
        {"type":"web","file":"index.html","title":"frame","general":{"properties":{"speed":{"type":"slider","value":7}}}}
        """.write(to: dir.appendingPathComponent("project.json"), atomically: true, encoding: .utf8)

        let project = try ProjectJSONParser.parse(folderURL: dir)
        let renderer = WebRenderer(mode: .web)
        try renderer.mount(in: NSView(frame: NSRect(x: 0, y: 0, width: 64, height: 36)), project: project)
        defer { renderer.teardown() }

        let got = try waitForJSON(renderer.webViewForTesting, script: """
        JSON.stringify((function() {
          var frame = document.getElementById('child');
          var w = frame && frame.contentWindow;
          return { hasBridge: !!(w && w.__hasBridge), childGot: w && w.__childGot };
        })())
        """) { obj in
            (obj["hasBridge"] as? Bool) == true && (obj["childGot"] as? Int) == 7
        }
        XCTAssertEqual(got["hasBridge"] as? Bool, true)
        XCTAssertEqual(got["childGot"] as? Int, 7)
    }

    func testRandomFileRequestCallsBackWithContainedDirectoryFile() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("waple_web_random_\(UUID().uuidString)", isDirectory: true)
        let assets = dir.appendingPathComponent("assets", isDirectory: true)
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let expected = assets.appendingPathComponent("only.txt")
        let expectedPath = expected.resolvingSymlinksInPath().path
        try "ok".write(to: expected, atomically: true, encoding: .utf8)
        try? FileManager.default.createSymbolicLink(at: assets.appendingPathComponent("escape.txt"),
                                                    withDestinationURL: URL(fileURLWithPath: "/etc/passwd"))
        let html = """
        <html><body><script>
        window.__random = null;
        window.wallpaperRequestRandomFileForProperty('images', function(name, filePath) {
          window.__random = { name: name, filePath: filePath };
        });
        </script></body></html>
        """
        try html.write(to: dir.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        let projectJSON = """
        {"type":"web","file":"index.html","title":"random","general":{"properties":{"images":{"type":"directory","value":"assets"}}}}
        """
        try projectJSON.write(to: dir.appendingPathComponent("project.json"), atomically: true, encoding: .utf8)

        let project = try ProjectJSONParser.parse(folderURL: dir)
        let renderer = WebRenderer(mode: .web)
        try renderer.mount(in: NSView(frame: NSRect(x: 0, y: 0, width: 64, height: 36)), project: project)
        defer { renderer.teardown() }

        let got = try waitForJSON(renderer.webViewForTesting, script: "JSON.stringify(window.__random)") { obj in
            renderer.resolvedBridgePath(obj["filePath"]) == expectedPath
        }
        XCTAssertEqual(got["name"] as? String, "images")
        XCTAssertEqual(renderer.resolvedBridgePath(got["filePath"]), expectedPath)
        XCTAssertTrue(WallpaperPathSecurity.contains(URL(fileURLWithPath: try XCTUnwrap(renderer.resolvedBridgePath(got["filePath"]))),
                                                     in: dir.resolvingSymlinksInPath()))
    }

    func testRandomFileRequestCallsBackForContainedFileProperty() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("waple_web_file_\(UUID().uuidString)", isDirectory: true)
        let assets = dir.appendingPathComponent("assets", isDirectory: true)
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let expected = assets.appendingPathComponent("picked.txt")
        let expectedPath = expected.resolvingSymlinksInPath().path
        try "ok".write(to: expected, atomically: true, encoding: .utf8)
        let html = """
        <html><body><script>
        window.__random = null;
        window.wallpaperRequestRandomFileForProperty('single', function(name, filePath) {
          window.__random = { name: name, filePath: filePath };
        });
        </script></body></html>
        """
        try html.write(to: dir.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        let projectJSON = """
        {"type":"web","file":"index.html","title":"file","general":{"properties":{"single":{"type":"file","value":"assets/picked.txt"}}}}
        """
        try projectJSON.write(to: dir.appendingPathComponent("project.json"), atomically: true, encoding: .utf8)

        let project = try ProjectJSONParser.parse(folderURL: dir)
        let renderer = WebRenderer(mode: .web)
        try renderer.mount(in: NSView(frame: NSRect(x: 0, y: 0, width: 64, height: 36)), project: project)
        defer { renderer.teardown() }

        let got = try waitForJSON(renderer.webViewForTesting, script: "JSON.stringify(window.__random)") { obj in
            renderer.resolvedBridgePath(obj["filePath"]) == expectedPath
        }
        XCTAssertEqual(got["name"] as? String, "single")
        XCTAssertEqual(renderer.resolvedBridgePath(got["filePath"]), expectedPath)
    }

    func testRandomFileRequestAllowsUserSelectedExternalDirectoryOverride() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("waple_web_external_\(UUID().uuidString)", isDirectory: true)
        let external = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("waple_external_pick_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
        defer {
            UserPropertyStore.reset(id: dir.lastPathComponent)
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: external)
        }
        let expected = external.appendingPathComponent("chosen.txt")
        let expectedPath = expected.resolvingSymlinksInPath().path
        try "ok".write(to: expected, atomically: true, encoding: .utf8)
        UserPropertyStore.set(.string(external.path), key: "images", id: dir.lastPathComponent)
        UserPropertyStore.setResourceGrant(absolutePath: external.path, key: "images", id: dir.lastPathComponent)
        try """
        <html><body><script>
        window.__random = null;
        window.wallpaperRequestRandomFileForProperty('images', function(name, filePath) {
          window.__random = { name: name, filePath: filePath };
        });
        </script></body></html>
        """.write(to: dir.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        try """
        {"type":"web","file":"index.html","title":"random","general":{"properties":{"images":{"type":"directory","value":""}}}}
        """.write(to: dir.appendingPathComponent("project.json"), atomically: true, encoding: .utf8)

        let project = try ProjectJSONParser.parse(folderURL: dir).with(userStateID: dir.lastPathComponent)
        let renderer = WebRenderer(mode: .web)
        try renderer.mount(in: NSView(frame: NSRect(x: 0, y: 0, width: 64, height: 36)), project: project)
        defer { renderer.teardown() }

        let got = try waitForJSON(renderer.webViewForTesting, script: "JSON.stringify(window.__random)") { obj in
            renderer.resolvedBridgePath(obj["filePath"]) == expectedPath
        }
        XCTAssertEqual(renderer.resolvedBridgePath(got["filePath"]), expectedPath)
        XCTAssertFalse(WallpaperPathSecurity.contains(URL(fileURLWithPath: expectedPath),
                                                      in: dir.resolvingSymlinksInPath()))
    }

    func testFetchAllDirectoryDeliversInitialFiles() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("waple_web_fetchall_\(UUID().uuidString)", isDirectory: true)
        let assets = dir.appendingPathComponent("assets", isDirectory: true)
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let expected = assets.appendingPathComponent("first.txt")
        let expectedPath = expected.resolvingSymlinksInPath().path
        try "ok".write(to: expected, atomically: true, encoding: .utf8)
        try """
        <html><body><script>
        window.__directory = null;
        window.wallpaperPropertyListener = {
          userDirectoryFilesAddedOrChanged: function(name, files) {
            window.__directory = { name: name, files: files };
          }
        };
        </script></body></html>
        """.write(to: dir.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        try """
        {"type":"web","file":"index.html","title":"fetchall","general":{"properties":{"images":{"type":"directory","value":"assets","mode":"fetchall"}}}}
        """.write(to: dir.appendingPathComponent("project.json"), atomically: true, encoding: .utf8)

        let project = try ProjectJSONParser.parse(folderURL: dir)
        let renderer = WebRenderer(mode: .web)
        try renderer.mount(in: NSView(frame: NSRect(x: 0, y: 0, width: 64, height: 36)), project: project)
        defer { renderer.teardown() }

        let got = try waitForJSON(renderer.webViewForTesting, script: "JSON.stringify(window.__directory)") { obj in
            (obj["files"] as? [String])?.compactMap { renderer.resolvedBridgePath($0) }.contains(expectedPath) == true
        }
        XCTAssertEqual(got["name"] as? String, "images")
        XCTAssertTrue((got["files"] as? [String])?.compactMap { renderer.resolvedBridgePath($0) }.contains(expectedPath) == true)
    }

    @MainActor func testAudioCaptureStartsOnlyAfterAudioListenerRegistration() throws {
        final class FakeAudioProvider: AudioSpectrumProviding {
            var onFrame: (([Float]) -> Void)?
            var startCount = 0
            var stopCount = 0
            func start() { startCount += 1 }
            func stop() { stopCount += 1 }
        }

        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("waple_web_audio_lazy_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try "<html><body>audio</body></html>".write(to: dir.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        try #"{"type":"web","file":"index.html","title":"audio"}"#
            .write(to: dir.appendingPathComponent("project.json"), atomically: true, encoding: .utf8)

        let project = try ProjectJSONParser.parse(folderURL: dir)
        let renderer = WebRenderer(mode: .web)
        let provider = FakeAudioProvider()
        renderer.allowsWebMedia = true
        renderer.audioProviderFactory = { provider }
        try renderer.mount(in: NSView(frame: NSRect(x: 0, y: 0, width: 64, height: 36)), project: project)
        defer { renderer.teardown() }

        _ = try waitForJSON(renderer.webViewForTesting, script: "JSON.stringify({ ready: !!window.wallpaperRegisterAudioListener })") { obj in
            obj["ready"] as? Bool == true
        }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.2))
        XCTAssertEqual(provider.startCount, 0)

        renderer.webViewForTesting?.evaluateJavaScript("window.wallpaperRegisterAudioListener(function(){});", completionHandler: nil)
        let deadline = Date(timeIntervalSinceNow: 2)
        while Date() < deadline, provider.startCount == 0 {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        XCTAssertEqual(provider.startCount, 1)

        renderer.webViewForTesting?.evaluateJavaScript("window.wallpaperRegisterAudioListener(null);", completionHandler: nil)
        let stopDeadline = Date(timeIntervalSinceNow: 2)
        while Date() < stopDeadline, provider.stopCount == 0 {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        XCTAssertEqual(provider.stopCount, 1)
    }

    func testDocumentWorkerInstallsClaimsRepliesInterceptsLocalFetchAndUnregisters() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try """
        <!doctype html><script>
        window.workerResult = {};
        (async function(){
          const sw = navigator.serviceWorker;
          let reply;
          const message = new Promise(function(resolve){ reply=resolve; });
          sw.addEventListener('message', function(ev){reply(ev.data);});
          const reg=await sw.register('worker.js');
          workerResult.active=reg.active.state;
          workerResult.same=(reg === (await sw.ready) && reg === (await sw.getRegistration()));
          workerResult.count=(await sw.getRegistrations()).length;
          sw.controller.postMessage('sample');
          workerResult.reply=await message;
          workerResult.patched=await (await fetch('data.txt')).text();
          workerResult.cached=await (await fetch('remembered.txt')).text();
          workerResult.removed=await reg.unregister();
          workerResult.normal=await (await fetch('data.txt')).text();
          workerResult.left=(await sw.getRegistrations()).length;
          try { await sw.register('missing-worker.js'); } catch (e) { workerResult.missing=true; }
          workerResult.done=true;
        })().catch(function(e) {workerResult.error=e.name+': '+e.message;});
        </script>
        """.write(to: dir.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        try """
        let installed=false;
        self.addEventListener('install', function(event){
          event.waitUntil(caches.open('static').then(function(cache){return cache.addAll(['data.txt']);})
            .then(function(){installed=true;return self.skipWaiting();}));
        });
        self.addEventListener('activate', function(event){event.waitUntil(self.clients.claim());});
        self.addEventListener('message', function(event){
          event.source.postMessage((installed?'active:':'not-installed:') + event.data);
        });
        self.addEventListener('fetch', function(event){
          if(event.request.url.endsWith('/data.txt')){
            event.respondWith(new Response('local worker'));
          } else if(event.request.url.endsWith('/remembered.txt')){
            event.respondWith(caches.match('data.txt'));
          }
        });
        """.write(to: dir.appendingPathComponent("worker.js"), atomically: true, encoding: .utf8)
        try Data("original".utf8).write(to: dir.appendingPathComponent("data.txt"))
        try Data(#"{"type":"web","file":"index.html","title":"worker"}"#.utf8)
            .write(to: dir.appendingPathComponent("project.json"))
        let renderer = WebRenderer(mode: .web)
        defer { renderer.teardown() }
        try renderer.mount(in: NSView(frame: NSRect(x: 0, y: 0, width: 64, height: 36)),
                           project: ProjectJSONParser.parse(folderURL: dir))
        let got = try waitForJSON(renderer.webViewForTesting, script: "JSON.stringify(window.workerResult)") {
            $0["done"] as? Bool == true || $0["error"] != nil
        }
        XCTAssertNil(got["error"], "\(got)")
        XCTAssertEqual(got["active"] as? String, "activated")
        XCTAssertEqual(got["same"] as? Bool, true)
        XCTAssertEqual(got["count"] as? Int, 1)
        XCTAssertEqual(got["reply"] as? String, "active:sample")
        XCTAssertEqual(got["patched"] as? String, "local worker")
        XCTAssertEqual(got["cached"] as? String, "original")
        XCTAssertEqual(got["removed"] as? Bool, true)
        XCTAssertEqual(got["normal"] as? String, "original")
        XCTAssertEqual(got["left"] as? Int, 0)
        XCTAssertEqual(got["missing"] as? Bool, true)
    }

    func testServiceWorkerRegistersAnEmptyFetchHandlerOnAssetScheme() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("waple_web_sw_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try """
        <html><body><script>
        window.__sw = "pending";
        navigator.serviceWorker.register("sw.js").then(function() {
          window.__sw = "ok";
        }).catch(function(e) {
          window.__sw = "fail:" + e.name;
        });
        </script></body></html>
        """.write(to: dir.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        try "self.addEventListener('fetch', function(){});".write(to: dir.appendingPathComponent("sw.js"), atomically: true, encoding: .utf8)
        try #"{"type":"web","file":"index.html","title":"sw"}"#
            .write(to: dir.appendingPathComponent("project.json"), atomically: true, encoding: .utf8)

        let project = try ProjectJSONParser.parse(folderURL: dir)
        let renderer = WebRenderer(mode: .web)
        try renderer.mount(in: NSView(frame: NSRect(x: 0, y: 0, width: 64, height: 36)), project: project)
        defer { renderer.teardown() }

        let got = try waitForJSON(renderer.webViewForTesting, script: "JSON.stringify({ sw: window.__sw })") { obj in
            obj["sw"] as? String == "ok"
        }
        XCTAssertEqual(got["sw"] as? String, "ok")
    }

    func testWallpaperReadyNoopIsAvailableAtDocumentStart() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("waple_web_ready_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try """
        <html><body><script>
        window.__readyType = typeof window.wallpaperReady;
        window.__readyOk = false;
        try {
          window.wallpaperReady();
          window.__readyOk = true;
        } catch (e) {
          window.__readyError = e.name;
        }
        </script></body></html>
        """.write(to: dir.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        try #"{"type":"web","file":"index.html","title":"ready"}"#
            .write(to: dir.appendingPathComponent("project.json"), atomically: true, encoding: .utf8)

        let project = try ProjectJSONParser.parse(folderURL: dir)
        let renderer = WebRenderer(mode: .web)
        try renderer.mount(in: NSView(frame: NSRect(x: 0, y: 0, width: 64, height: 36)), project: project)
        defer { renderer.teardown() }

        let got = try waitForJSON(renderer.webViewForTesting, script: """
        JSON.stringify({ type: window.__readyType, ok: window.__readyOk, error: window.__readyError || "" })
        """) { obj in
            obj["ok"] as? Bool == true
        }
        XCTAssertEqual(got["type"] as? String, "function")
        XCTAssertEqual(got["ok"] as? Bool, true)
    }

    func testPauseResumeCallsWallpaperEngineLifecycleCallbacks() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("waple_web_lifecycle_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try """
        <html><body><script>
        window.__background = 0;
        window.__foreground = 0;
        window.__paused = [];
        window.wallpaperWillGoBackground = function() { window.__background += 1; };
        window.wallpaperWillGoForeground = function() { window.__foreground += 1; };
        window.wallpaperPropertyListener = {
          setPaused: function(value) { window.__paused.push(value); }
        };
        </script></body></html>
        """.write(to: dir.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        try #"{"type":"web","file":"index.html","title":"lifecycle"}"#
            .write(to: dir.appendingPathComponent("project.json"), atomically: true, encoding: .utf8)

        let project = try ProjectJSONParser.parse(folderURL: dir)
        let renderer = WebRenderer(mode: .web)
        try renderer.mount(in: NSView(frame: NSRect(x: 0, y: 0, width: 64, height: 36)), project: project)
        defer { renderer.teardown() }

        _ = try waitForJSON(renderer.webViewForTesting, script: "JSON.stringify({ ready: Array.isArray(window.__paused) })") { obj in
            obj["ready"] as? Bool == true
        }

        renderer.pause()
        renderer.resume()

        let got = try waitForJSON(renderer.webViewForTesting, script: """
        JSON.stringify({ background: window.__background, foreground: window.__foreground, paused: window.__paused })
        """) { obj in
            (obj["background"] as? Int ?? 0) == 1 && (obj["foreground"] as? Int ?? 0) == 1
        }
        XCTAssertEqual(got["background"] as? Int, 1)
        XCTAssertEqual(got["foreground"] as? Int, 1)
        XCTAssertEqual(got["paused"] as? [Bool], [true, false])
    }

    func testRepeatedPauseResumeOnlyDispatchesLifecycleOnStateChanges() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("waple_web_lifecycle_dedupe_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try """
        <html><body><script>
        window.__background = 0;
        window.__foreground = 0;
        window.__paused = [];
        window.wallpaperWillGoBackground = function() { window.__background += 1; };
        window.wallpaperWillGoForeground = function() { window.__foreground += 1; };
        window.wallpaperPropertyListener = {
          setPaused: function(value) { window.__paused.push(value); }
        };
        </script></body></html>
        """.write(to: dir.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        try #"{"type":"web","file":"index.html","title":"lifecycle"}"#
            .write(to: dir.appendingPathComponent("project.json"), atomically: true, encoding: .utf8)

        let renderer = WebRenderer(mode: .web)
        try renderer.mount(in: NSView(frame: NSRect(x: 0, y: 0, width: 64, height: 36)),
                           project: ProjectJSONParser.parse(folderURL: dir))
        defer { renderer.teardown() }

        _ = try waitForJSON(renderer.webViewForTesting, script: "JSON.stringify({ ready: Array.isArray(window.__paused) })") {
            $0["ready"] as? Bool == true
        }
        renderer.pause()
        renderer.pause()
        renderer.resume()
        renderer.resume()

        let got = try waitForJSON(renderer.webViewForTesting, script: """
        JSON.stringify({ background: window.__background, foreground: window.__foreground, paused: window.__paused })
        """) { obj in
            (obj["background"] as? Int ?? 0) >= 1 && (obj["foreground"] as? Int ?? 0) >= 1
        }
        XCTAssertEqual(got["background"] as? Int, 1)
        XCTAssertEqual(got["foreground"] as? Int, 1)
        XCTAssertEqual(got["paused"] as? [Bool], [true, false])
    }

    func testPauseBeforeLoadIsReplayedAfterDocumentReady() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("waple_web_lifecycle_preload_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try """
        <html><body><script>
        window.__background = 0;
        window.__paused = [];
        window.wallpaperWillGoBackground = function() { window.__background += 1; };
        window.wallpaperPropertyListener = {
          setPaused: function(value) { window.__paused.push(value); }
        };
        </script></body></html>
        """.write(to: dir.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        try #"{"type":"web","file":"index.html","title":"lifecycle"}"#
            .write(to: dir.appendingPathComponent("project.json"), atomically: true, encoding: .utf8)

        let renderer = WebRenderer(mode: .web)
        try renderer.mount(in: NSView(frame: NSRect(x: 0, y: 0, width: 64, height: 36)),
                           project: ProjectJSONParser.parse(folderURL: dir))
        defer { renderer.teardown() }
        renderer.pause()

        let got = try waitForJSON(renderer.webViewForTesting, script: """
        JSON.stringify({ background: window.__background, paused: window.__paused })
        """) { obj in
            (obj["background"] as? Int ?? 0) == 1 && (obj["paused"] as? [Bool]) == [true]
        }
        XCTAssertEqual(got["background"] as? Int, 1)
        XCTAssertEqual(got["paused"] as? [Bool], [true])
    }

    func testPauseResumeLifecyclePropagatesToSameOriginFrames() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("waple_web_lifecycle_frame_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try #"<html><body><iframe id="child" src="child.html"></iframe></body></html>"#
            .write(to: dir.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        try """
        <html><body><script>
        window.__background = 0;
        window.__foreground = 0;
        window.__paused = [];
        window.wallpaperWillGoBackground = function() { window.__background += 1; };
        window.wallpaperWillGoForeground = function() { window.__foreground += 1; };
        window.wallpaperPropertyListener = {
          setPaused: function(value) { window.__paused.push(value); }
        };
        </script></body></html>
        """.write(to: dir.appendingPathComponent("child.html"), atomically: true, encoding: .utf8)
        try #"{"type":"web","file":"index.html","title":"lifecycle"}"#
            .write(to: dir.appendingPathComponent("project.json"), atomically: true, encoding: .utf8)

        let renderer = WebRenderer(mode: .web)
        try renderer.mount(in: NSView(frame: NSRect(x: 0, y: 0, width: 64, height: 36)),
                           project: ProjectJSONParser.parse(folderURL: dir))
        defer { renderer.teardown() }
        _ = try waitForJSON(renderer.webViewForTesting, script: """
        JSON.stringify((function() {
          var w = document.getElementById('child').contentWindow;
          return { ready: Array.isArray(w.__paused) };
        })())
        """) { $0["ready"] as? Bool == true }

        renderer.pause()
        renderer.resume()

        let got = try waitForJSON(renderer.webViewForTesting, script: """
        JSON.stringify((function() {
          var w = document.getElementById('child').contentWindow;
          return { background: w.__background, foreground: w.__foreground, paused: w.__paused };
        })())
        """) { obj in
            (obj["background"] as? Int ?? 0) == 1 && (obj["foreground"] as? Int ?? 0) == 1
        }
        XCTAssertEqual(got["background"] as? Int, 1)
        XCTAssertEqual(got["foreground"] as? Int, 1)
        XCTAssertEqual(got["paused"] as? [Bool], [true, false])
    }

    private func waitForJSON(_ web: WKWebView?, script: String,
                             timeout: TimeInterval = 5,
                             until predicate: ([String: Any]) -> Bool) throws -> [String: Any] {
        let web = try XCTUnwrap(web)
        let deadline = Date(timeIntervalSinceNow: timeout)
        var last: [String: Any] = [:]
        while Date() < deadline {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
            if let string = pumpEvalJS(web, script, timeout: 1) as? String,
               let data = string.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                last = obj
            }
            if predicate(last) { return last }
        }
        return last
    }
}
