import AppKit
import WapleCore

/// RGBA8 픽셀 버퍼 → PNG 인코드. 헤드리스 렌더 검증(오프스크린 텍스처 readback → PNG → Read)용.
/// 라이브 데스크탑을 건드리지 않으므로 가림 여부와 무관하게 시각 검증이 가능하다.
public enum OffscreenCapture {
    // Shared by the CLI and real-project GT. Changing these requires an intentional baseline review.
    public static let sceneWidth = 256
    public static let sceneHeight = 144
    public static let sceneTime: Float = 6
    public static let maximumSceneTime: Float = 600
    public static let maximumSceneFrameCount = 64
    public static let sceneEpochMillis: Double = 1_704_110_400_000
    public static let sceneRandomSeed: UInt64 = 0xC0FFEE_1038
    public static let scenePointerUV = SIMD2<Float>(0.5, 0.5)

    public enum InputError: Error, Equatable {
        case invalidDimensions
        case invalidTimes
    }

    public static func validSize(width: Int, height: Int) -> Bool {
        (1...16_384).contains(width) && (1...16_384).contains(height) && width * height <= 33_554_432
    }

    public static func validTimes(_ times: [Float]) -> Bool {
        (1...maximumSceneFrameCount).contains(times.count) &&
            times.allSatisfy { $0.isFinite && (0...maximumSceneTime).contains($0) }
    }

    // Keep the historical Float integration for existing captures. Bound work even if a caller
    // supplies a step below the clock's ULP or a non-finite value. 600 s at 30 Hz takes ~18k steps.
    static func advance(clock: inout Float, to target: Float, step: Float,
                        perform: (_ delta: Float, _ nextTime: Float) -> Void) {
        guard clock.isFinite, clock >= 0, target.isFinite, target <= maximumSceneTime,
              step.isFinite, step > 0 else { return }
        for _ in 0..<20_000 {
            guard clock < target - 1e-4 else { break }
            let dt = min(step, target - clock)
            let next = clock + dt
            guard next > clock else { break }
            perform(dt, next)
            clock = next
        }
    }

    public static func frameFileName(for time: Float, among times: [Float]) -> String {
        let rounded = String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), time)
        let collides = times.contains {
            $0 != time && String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), $0) == rounded
        }
        return "frame_t\(rounded)\(collides ? "_\(time)" : "").png"
    }

    /// Keep the first occurrence compatible with manifest lookup. A repeated timestamp
    /// can produce a distinct frame when scripts are stateful, so give it a separate path.
    static func framePlan(_ times: [Float]) -> [(time: Float, fileName: String)] {
        var counts: [String: Int] = [:]
        return times.sorted().map { time in
            let base = frameFileName(for: time, among: times)
            counts[base, default: 0] += 1
            let count = counts[base] ?? 1
            let name = count == 1 ? base : String(base.dropLast(4)) + "_\(count).png"
            return (time, name)
        }
    }

    private struct StoppedNowPlaying: NowPlayingProvider {
        func fetch() -> NowPlayingInfo? { nil }
    }

    /// One canonical headless mount/capture, with caller settings restored even when mounting fails.
    @MainActor
    public static func scene(project: WallpaperProject, width: Int = sceneWidth,
                             height: Int = sceneHeight, times: [Float] = [sceneTime],
                             toDir: URL, scriptsEnabled: Bool = true) throws -> [URL] {
        guard validSize(width: width, height: height) else { throw InputError.invalidDimensions }
        guard validTimes(times) else { throw InputError.invalidTimes }
        let oldEpoch = TextScriptEngine.captureDateEpochMillis
        let oldSeed = TextScriptEngine.captureRandomSeed
        TextScriptEngine.captureDateEpochMillis = sceneEpochMillis
        TextScriptEngine.captureRandomSeed = sceneRandomSeed
        defer {
            TextScriptEngine.captureDateEpochMillis = oldEpoch
            TextScriptEngine.captureRandomSeed = oldSeed
        }
        let renderer = SceneRenderer()
        defer { renderer.teardown() }
        renderer.nowPlayingProvider = StoppedNowPlaying()
        renderer.capturePointerUV = scenePointerUV
        renderer.captureFitMode = .fill
        renderer.allowsSceneScripts = scriptsEnabled
        try renderer.mountOffscreen(project: project, drawableSize: CGSize(width: width, height: height))
        renderer.pause()
        renderer.setSpectrum(.silent)
        return renderer.captureFrames(width: width, height: height, times: times, toDir: toDir)
    }

    /// width×height RGBA8(행당 width*4 바이트, 상단 행 우선) → PNG Data. 실패 시 nil.
    public static func png(rgba: [UInt8], width: Int, height: Int) -> Data? {
        guard validSize(width: width, height: height), rgba.count >= width * height * 4 else { return nil }
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: width * 4, bitsPerPixel: 32
        ), let dst = rep.bitmapData else { return nil }
        rgba.withUnsafeBytes { src in
            dst.update(from: src.bindMemory(to: UInt8.self).baseAddress!, count: width * height * 4)
        }
        return rep.representation(using: .png, properties: [:])
    }
}
