import CryptoKit
import Foundation
import WapleCore
import WapleRender

/// 현재 배경에서 '정지 배경(still)'을 만들 때의 소스/경로 결정(순수 로직 — 테스트 대상).
///
/// 실제 프레임 추출(AVAssetImageGenerator / captureFrames)·파일 쓰기·setDesktopImageURL 은
/// AppDelegate 의 통합 지점에서 이 결정을 스위치해 수행한다.
enum StillWallpaper {
    struct Display: Sendable {
        let key: String
        let frame: CGRect
        let scale: CGFloat

        var isValid: Bool {
            !frame.isEmpty && !frame.isNull && !frame.isInfinite
                && [frame.minX, frame.maxX, frame.minY, frame.maxY, scale].allSatisfy(\.isFinite)
                && scale > 0
        }

        var pixelSize: CGSize { StillWallpaper.pixelSize(frame: frame, scale: scale) }
    }

    /// A spanning wallpaper has one point-space canvas. Individual monitors can have different
    /// backing scales. Keep Cocoa's bottom-left origin through composition and rasterize per screen.
    struct Surface {
        let displays: [Display]
        let canvas: CGRect
        let drawableSize: CGSize

        init?(key: String, displays: [Display], spanning: Bool) {
            let targets = displays.filter { $0.isValid && (spanning || $0.key == key) }
            guard let first = targets.first else { return nil }
            let frame = targets.dropFirst().reduce(first.frame) { $0.union($1.frame) }
            let size = StillWallpaper.pixelSize(frame: frame, scale: targets.map(\.scale).max() ?? first.scale)
            guard size.width > 0 && size.height > 0 else { return nil }
            self.displays = targets
            canvas = frame
            drawableSize = size
        }

        func destination(imageSize: CGSize, fit: FitMode) -> CGRect {
            guard imageSize.width > 0 && imageSize.height > 0, fit != .stretch else { return canvas }
            let x = canvas.width / imageSize.width
            let y = canvas.height / imageSize.height
            let scale = fit == .fill ? max(x, y) : min(x, y)
            let w = imageSize.width * scale, h = imageSize.height * scale
            return CGRect(x: canvas.midX - w / 2, y: canvas.midY - h / 2, width: w, height: h)
        }
    }

    /// Mirror the renderer's texture and pixel budget. Oversized spanning canvases are sampled at
    /// a lower density while output tiles keep the physical display's own dimensions.
    private static func pixelSize(frame: CGRect, scale: CGFloat) -> CGSize {
        let width = (frame.width * scale).rounded(), height = (frame.height * scale).rounded()
        guard width.isFinite, height.isFinite, width > 0, height > 0,
              (width * height).isFinite else { return .zero }
        let ratio = min(1, 16_384 / max(width, height), sqrt(33_554_432 / (width * height)))
        return CGSize(width: max(1, floor(width * ratio)), height: max(1, floor(height * ratio)))
    }

    static func dimensions(_ size: CGSize) -> (width: Int, height: Int)? {
        guard size.width.isFinite, size.height.isFinite,
              let width = Int(exactly: size.width), let height = Int(exactly: size.height),
              (1...16_384).contains(width), (1...16_384).contains(height),
              width * height <= 33_554_432 else { return nil }
        return (width, height)
    }

    /// Preview images use the same input and decoded-pixel budget as StillImageRenderer.
    static func thumbnailSide(width: Double, height: Double) -> Int? {
        guard width.isFinite, height.isFinite, width >= 1, height >= 1,
              width * height <= 268_435_456 else { return nil }
        let scale = min(1, sqrt(33_554_432 / (width * height)))
        return Int(exactly: max(1, floor(min(16_384, max(width, height) * scale))))
    }

    /// 정지 배경 소스 전략.
    enum Source: Equatable {
        case videoFrame(URL)    // 동영상: t=1s 프레임 추출
        case sceneCapture       // 씬: SceneRenderer.captureFrames 1프레임
        case previewImage(URL)  // 웹/이미지/프리셋/미지원 컨테이너: preview 이미지 파일 그대로
    }

    /// 프로젝트에서 정지 배경 소스를 결정. 만들 수 없으면 nil(예: preview 없는 웹).
    static func source(for project: WallpaperProject, playbackURL: URL? = nil) -> Source? {
        switch project.type {
        case .video:
            if let url = playbackURL, url.isFileURL, VideoRenderer.isSupportedContainer(url) {
                return .videoFrame(url)
            }
            if let url = WallpaperPathSecurity.containedFileURL(project.fileName, root: project.folderURL) {
                // AVFoundation 이 못 읽는 컨테이너(webm/mkv)는 preview 로 폴백.
                if VideoRenderer.isSupportedContainer(url) { return .videoFrame(url) }
            }
            return previewSource(for: project)
        case .scene:
            return .sceneCapture
        case .unknown where project.type.isImage:
            return WallpaperPathSecurity.containedFileURL(project.fileName, root: project.folderURL)
                .map(Source.previewImage) ?? previewSource(for: project)
        default:  // web / preset / application / unknown
            return previewSource(for: project)
        }
    }

    /// preview 파일이 있으면 그 URL, 없으면 nil.
    static func previewSource(for project: WallpaperProject) -> Source? {
        guard let url = WallpaperPathSecurity.containedFileURL(project.previewName, root: project.folderURL) else { return nil }
        return .previewImage(url)
    }

    /// Cleaned labels alone are neither unique nor bounded on a case-insensitive filesystem.
    /// Include the unmodified identity and screen key in the digest, and bound the human label.
    static func outputURL(projectId: String, size: CGSize? = nil, screenKey: String? = nil, stillDir: URL) -> URL {
        let label = String(safeName(projectId).unicodeScalars.prefix(24))
        let identity = "\(projectId.utf8.count):\(projectId)" + (screenKey.map { "#\($0)" } ?? "")
        let digest = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        let suffix = size.map { "-\(Int(exactly: $0.width.rounded()) ?? 0)x\(Int(exactly: $0.height.rounded()) ?? 0)" } ?? ""
        return stillDir.appendingPathComponent("\(label)-\(digest)\(suffix).png")
    }

    /// F484: 이 소스의 스틸이 요청 크기에 의존하는가 — 씬 캡처만 true(비디오 프레임/preview 는 원본
    /// 크기 고정이라 화면 크기와 무관). 캐시/출력 키에 크기를 포함할지의 기준.
    static func isSizeDependent(_ source: Source) -> Bool {
        if case .sceneCapture = source { return true }
        return false
    }

    /// F484: 스틸 생성 캐시 키 — 크기 의존 소스는 "<id>#<w>x<h>"(모니터별 크기 구분), 아니면 id 그대로.
    static func cacheKey(projectId: String, size: CGSize, sizeDependent: Bool) -> String {
        guard sizeDependent else { return projectId }
        guard let pixels = dimensions(size) else { return "\(projectId)#invalid" }
        return "\(projectId)#\(pixels.width)x\(pixels.height)"
    }

    /// 영숫자만 남기고 나머지는 '-' 로. 전부 비면 "still".
    static func safeName(_ s: String) -> String {
        let cleaned = s
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: "-")
        return cleaned.isEmpty ? "still" : cleaned
    }
}

/// The legacy cache is outside Waple's library. Only a file created by this session may
/// subsequently be replaced or removed. Never treat a file we merely found there as ours.
struct LegacyLockScreenCache {
    private struct Owned: Equatable {
        let url: URL
        let device: UInt64
        let inode: UInt64
        let modified: Date
        let size: UInt64

        init?(_ url: URL) {
            guard let info = try? FileManager.default.attributesOfItem(atPath: url.path),
                  info[.type] as? FileAttributeType == .typeRegular,
                  let device = info[.systemNumber] as? NSNumber,
                  let inode = info[.systemFileNumber] as? NSNumber,
                  let modified = info[.modificationDate] as? Date,
                  let size = info[.size] as? NSNumber else { return nil }
            self.url = url
            self.device = device.uint64Value
            self.inode = inode.uint64Value
            self.modified = modified
            self.size = size.uint64Value
        }
    }
    private var owned: Owned?

    @discardableResult
    mutating func publish(_ staged: URL, in directory: URL) throws -> Bool {
        let target = directory.appendingPathComponent("lockscreen.png")
        let files = FileManager.default
        if files.fileExists(atPath: target.path) {
            guard let owned, owned == Owned(target) else { return false }
            _ = try files.replaceItemAt(target, withItemAt: staged, options: .usingNewMetadataOnly)
        } else {
            try files.moveItem(at: staged, to: target)
        }
        owned = Owned(target)
        return true
    }

    mutating func restore() {
        guard let owned else { return }
        if owned == Owned(owned.url) {
            do { try FileManager.default.removeItem(at: owned.url) } catch { return }
        }
        self.owned = nil
    }
}
