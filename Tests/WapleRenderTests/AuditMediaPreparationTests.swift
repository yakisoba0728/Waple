import AppKit
import AVFoundation
import Metal
import WebKit
import XCTest
@testable import WapleCore
@testable import WapleRender

@MainActor
final class AuditMediaPreparationTests: XCTestCase {
    func testSilentPageDoesNotClaimAudioWithOrWithoutSharingConsent() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("<html><body>silent</body></html>".utf8).write(to: dir.appendingPathComponent("index.html"))
        let project = WallpaperProject(id: UUID().uuidString, type: .web, fileName: "index.html",
            previewName: nil, title: "Silent", tags: [], contentRating: nil, workshopId: nil,
            dependency: nil, folderURL: dir)
        let renderer = WebRenderer(mode: .web)
        defer { renderer.teardown() }
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 64, height: 64))
        try renderer.mount(in: view, project: project)
        XCTAssertFalse(renderer.isPlayingAudio)
        renderer.allowsWebMedia = true
        XCTAssertFalse(renderer.isPlayingAudio)
    }
    private func hiddenCandidate() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 96, height: 54),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView?.alphaValue = 0
        return window
    }

    private func waitFor(_ predicate: () -> Bool, timeout: TimeInterval = 5) -> Bool {
        let end = Date(timeIntervalSinceNow: timeout)
        while !predicate() && Date() < end { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
        return predicate()
    }

    func testPausedTransparentVideoCandidateWaitsForDecodedConvertedFrame() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let mp4 = dir.appendingPathComponent("converted.mp4")
        try Data([0]).write(to: dir.appendingPathComponent("source.webm"))
        try makeTinyMP4(at: mp4)
        let window = hiddenCandidate()
        let renderer = VideoRenderer(preparedConversionURL: mp4)
        defer { renderer.teardown() }
        let media: MediaPreparationReporting = renderer
        var ready = 0
        media.onPreparationEvent = { event in
            switch event {
            case .ready: ready += 1
            case .failed(let error): XCTFail("Unexpected video failure \(error)")
            }
        }
        try renderer.mount(in: XCTUnwrap(window.contentView),
                           project: project(id: UUID().uuidString, fileName: "source.webm", dir: dir))
        renderer.pause()
        XCTAssertEqual(ready, 0)
        XCTAssertTrue(waitFor { ready == 1 })
        XCTAssertEqual(renderer.playbackURL, mp4)
        XCTAssertEqual(renderer.player?.rate, 0)
        renderer.teardown()
        XCTAssertNil(renderer.playbackURL)
    }

    func testFailedNativeDecodeReportsOneFailureAfterRecoveryExhausted() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data([0, 1, 2]).write(to: dir.appendingPathComponent("bad.mp4"))
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 96, height: 54))
        var completion: ((URL?) -> Void)?
        let renderer = VideoRenderer(converterAvailable: { true }, convert: { _, done in completion = done })
        defer { renderer.teardown() }
        var failures = 0
        renderer.onPreparationEvent = { event in
            if case .failed = event { failures += 1 } else { XCTFail("Broken stream was accepted") }
        }
        try renderer.mount(in: view, project: project(id: UUID().uuidString, fileName: "bad.mp4", dir: dir))
        XCTAssertTrue(waitFor { completion != nil })
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        XCTAssertEqual(failures, 0)
        completion?(nil)
        XCTAssertTrue(waitFor { failures > 0 })
        XCTAssertEqual(failures, 1)
    }

    func testWebCandidateReportsReadyForHiddenPageAndIgnoresRetiredNavigation() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("<html><body>Ready</body></html>".utf8).write(to: dir.appendingPathComponent("index.html"))
        let page = WallpaperProject(id: UUID().uuidString, type: .web, fileName: "index.html",
            previewName: nil, title: "Ready", tags: [], contentRating: nil, workshopId: nil,
            dependency: nil, folderURL: dir)
        let renderer = WebRenderer(mode: .web)
        defer { renderer.teardown() }
        let window = hiddenCandidate()
        let view = try XCTUnwrap(window.contentView)
        var ready = 0
        renderer.onPreparationEvent = { event in
            if case .ready = event { ready += 1 } else { XCTFail("Unrelated failure reached the new mount") }
        }
        try renderer.mount(in: view, project: page)
        let retired = try XCTUnwrap(renderer.webViewForTesting)
        try renderer.mount(in: view, project: page)
        renderer.pause()
        renderer.webView(retired, didFailProvisionalNavigation: nil, withError: URLError(.badURL))
        XCTAssertNil(renderer.lastError)
        XCTAssertTrue(waitFor { ready == 1 })
        XCTAssertTrue(renderer.supportsInteraction)
        XCTAssertFalse(WebRenderer(mode: .videoFallback).supportsInteraction)
    }
}

extension AuditMediaPreparationTests {
    func testInvalidFallbackMediaFailsOnceWithoutReportingHTMLReady() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let stalled = ProcessInfo.processInfo.environment["WAPLE_AUDIT_STALLED_WEBM"]
        if let stalled {
            try FileManager.default.copyItem(at: URL(fileURLWithPath: stalled), to: dir.appendingPathComponent("broken.webm"))
        } else {
            try Data([0, 1, 2]).write(to: dir.appendingPathComponent("broken.webm"))
        }
        let renderer = WebRenderer(mode: .videoFallback)
        defer { renderer.teardown() }
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 64, height: 36))
        var failures = 0
        renderer.onPreparationEvent = { event in
            if case .failed = event { failures += 1 } else { XCTFail("HTML wrapper is not a video frame") }
        }
        try renderer.mount(in: container, project: project(id: UUID().uuidString, fileName: "broken.webm", dir: dir))
        renderer.pause()
        let failed = waitFor({ failures > 0 }, timeout: stalled == nil ? 6 : 26)
        let web = try XCTUnwrap(renderer.webViewForTesting)
        XCTAssertTrue(failed, String(describing: pumpEvalJS(web, "var v=document.querySelector('video'); [location.href,v.readyState,v.networkState,v.error?.code||0,typeof v.onerror,typeof window.webkit.messageHandlers.waple].join(',')")))
        XCTAssertEqual(failures, 1)
        XCTAssertNotNil(renderer.lastError)
    }

    func testDetachedAudioParticipatesInPauseMuteAndRestoration() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try SceneAudioPlayerTests.silentWAV(seconds: 2).write(to: dir.appendingPathComponent("silent.wav"))
        try Data("<html><body>Audio</body></html>".utf8).write(to: dir.appendingPathComponent("index.html"))
        let page = WallpaperProject(id: UUID().uuidString, type: .web, fileName: "index.html",
            previewName: nil, title: "Audio", tags: [], contentRating: nil, workshopId: nil,
            dependency: nil, folderURL: dir)
        let renderer = WebRenderer(mode: .web)
        let window = hiddenCandidate()
        window.alphaValue = 0
        window.orderFront(nil)
        defer { renderer.teardown(); window.orderOut(nil) }
        var ready = false
        renderer.onPreparationEvent = { if case .ready = $0 { ready = true } }
        try renderer.mount(in: XCTUnwrap(window.contentView), project: page)
        XCTAssertTrue(waitFor { ready })
        renderer.occlusionChanged(visible: true)
        let web = try XCTUnwrap(renderer.webViewForTesting)
        _ = pumpEvalJS(web, "window.a=new Audio('silent.wav'); a.loop=true; a.play(); true")
        func expect(_ expression: String) -> Bool {
            waitFor({ pumpEvalJS(web, expression) as? Bool == true }, timeout: 2)
        }
        XCTAssertTrue(expect("!a.isConnected && !a.paused && a.readyState>=2"))
        renderer.setAudioOutputEnabled(false)
        XCTAssertTrue(expect("a.muted"))
        XCTAssertFalse(renderer.isPlayingAudio)
        renderer.pause()
        XCTAssertTrue(expect("a.paused"))
        renderer.setAudioOutputEnabled(true)
        XCTAssertTrue(expect("!a.muted && a.paused"))
        renderer.resume()
        XCTAssertTrue(expect("!a.muted && !a.paused"))
        _ = pumpEvalJS(web, "a.pause();true")
        XCTAssertTrue(waitFor { !renderer.isPlayingAudio })
    }

    func testWebAudioCountsOnlyActualOutputAndResetsAtPauseAndTeardown() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("<html><body>Audio</body></html>".utf8).write(to: dir.appendingPathComponent("index.html"))
        let page = WallpaperProject(id: UUID().uuidString, type: .web, fileName: "index.html",
            previewName: nil, title: "Audio", tags: [], contentRating: nil, workshopId: nil,
            dependency: nil, folderURL: dir)
        let renderer = WebRenderer(mode: .web)
        defer { renderer.teardown() }
        let window = hiddenCandidate()
        window.alphaValue = 0
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        let view = try XCTUnwrap(window.contentView)
        var ready = false
        renderer.onPreparationEvent = { if case .ready = $0 { ready = true } }
        try renderer.mount(in: view, project: page)
        XCTAssertTrue(waitFor { ready })
        let web = try XCTUnwrap(renderer.webViewForTesting)
        renderer.occlusionChanged(visible: true)
        let start = pumpEvalJS(web, """
          try {
          window.ac = new AudioContext(); window.amp = ac.createGain(); amp.gain.value=0;
          window.wave = ac.createOscillator(); wave.connect(amp); amp.connect(ac.destination);
          wave.start(); ac.resume(); 'started'
          } catch(e) { String(e) }
        """)
        XCTAssertEqual(start as? String, "started")
        guard waitFor({ pumpEvalJS(web, "ac.state") as? String == "running" }) else {
            return XCTFail(String(describing: pumpEvalJS(web, "[ac.state,document.visibilityState,window.__wapleMuted].join(',')")))
        }
        XCTAssertFalse(renderer.isPlayingAudio)
        _ = pumpEvalJS(web, "amp.gain.value=0.0001")
        XCTAssertTrue(waitFor { renderer.isPlayingAudio })
        renderer.pause()
        XCTAssertFalse(renderer.isPlayingAudio)
        renderer.resume()
        XCTAssertTrue(waitFor { renderer.isPlayingAudio })
        _ = pumpEvalJS(web, "wave.stop(); true")
        XCTAssertTrue(waitFor { !renderer.isPlayingAudio })
        renderer.teardown()
        XCTAssertFalse(renderer.isPlayingAudio)
    }
}

extension AuditMediaPreparationTests {
    func testPausedHiddenFallbackCandidateSignalsADecodedVideoFrame() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file: String
        if let path = ProcessInfo.processInfo.environment["WAPLE_AUDIT_WEBM"] {
            file = "sample.webm"
            try FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: dir.appendingPathComponent(file))
        } else {
            file = "sample.mp4"
            try makeTinyMP4(at: dir.appendingPathComponent(file))
        }
        let window = hiddenCandidate()
        window.isOpaque = false
        window.backgroundColor = .clear
        window.ignoresMouseEvents = true
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        let renderer = WebRenderer(mode: .videoFallback)
        renderer.setAudioOutputEnabled(false)
        defer { renderer.teardown() }
        var ready = 0
        var failure: Error?
        renderer.onPreparationEvent = {
            if case .failed(let error) = $0 { failure = error } else { ready += 1 }
        }
        try renderer.mount(in: XCTUnwrap(window.contentView),
                           project: project(id: UUID().uuidString, fileName: file, dir: dir))
        renderer.pause()
        let web = try XCTUnwrap(renderer.webViewForTesting)
        let completed = waitFor { ready != 0 || failure != nil }
        let state = pumpEvalJS(web, """
          var video=document.querySelector('video');
          [video.readyState, video.networkState, video.error?.code || 0, video.videoWidth,
          video.videoHeight, video.currentSrc, video.paused, video.muted, video.duration, video.currentTime,
          video.seeking, video.seekable.length,video.buffered.length,video.webkitDecodedFrameCount,
          typeof window.__wapleDecodeTimer, document.visibilityState].join(',')
        """)
        XCTAssertTrue(completed, String(describing: state))
        XCTAssertNil(failure, String(describing: state))
        XCTAssertEqual(ready, 1, String(describing: state))
        XCTAssertEqual(pumpEvalJS(web, "video.videoHeight>0 && video.videoWidth>0") as? Bool, true)
        XCTAssertFalse(renderer.isPlayingAudio)
    }
}
