import AppKit
import ImageIO
import WapleCore

/// A mounted still owns the decoded, orientation-corrected first frame. Display and snapshots
/// use the same pixels, even if the source disappears after the mount.
@MainActor
public final class StillImageRenderer: @MainActor WallpaperRenderer, WallpaperFrameCapturing {
    private var view: NSView?
    private var image: CGImage?

    public init() {}

    public nonisolated static func decode(project: WallpaperProject) throws -> CGImage {
        guard project.type.isImage,
              let url = WallpaperPathSecurity.containedFileURL(project.fileName, root: project.folderURL),
              ImageFormats.supportedExtensions.contains(url.pathExtension.lowercased()),
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { throw RendererError.assetMissing }
        return try decode(source: source)
    }

    nonisolated static func decode(data: Data) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { throw RendererError.assetMissing }
        return try decode(source: source)
    }

    private nonisolated static func decode(source: CGImageSource) throws -> CGImage {
        guard CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let h = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              w.isFinite, h.isFinite, w >= 1, h >= 1, w * h <= 268_435_456
        else { throw RendererError.assetMissing }

        // Bound the decoded raster before allocation and let ImageIO honor EXIF orientation.
        let scale = min(1, sqrt(33_554_432 / (w * h)))
        let maxSide = max(1, Int(min(16_384, max(w, h) * scale)))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSide
        ]
        guard let decoded = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { throw RendererError.unsupportedCodec }

        return decoded
    }

    public func mount(in container: NSView, project: WallpaperProject) throws {
        teardown()
        let decoded = try Self.decode(project: project)
        let view = NSView(frame: container.bounds)
        view.autoresizingMask = [.width, .height]
        let layer = CALayer()
        layer.backgroundColor = NSColor.black.cgColor
        layer.contents = decoded
        layer.masksToBounds = true
        view.layer = layer
        view.wantsLayer = true
        container.addSubview(view)
        self.view = view
        image = decoded
        applyFitMode()
    }

    private func applyFitMode() {
        switch SceneRenderSettings.fitMode {
        case .fill: view?.layer?.contentsGravity = .resizeAspectFill
        case .fit: view?.layer?.contentsGravity = .resizeAspect
        case .stretch: view?.layer?.contentsGravity = .resize
        }
    }

    public func captureCurrentImage(completion: @escaping @MainActor @Sendable (NSImage?) -> Void) {
        completion(image.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) })
    }

    public func pause() {}
    public func resume() { applyFitMode() }
    public func setPolicyMuted(_ muted: Bool) {}
    public var isPlayingAudio: Bool { false }

    public func teardown() {
        view?.removeFromSuperview()
        view = nil
        image = nil
    }
}
