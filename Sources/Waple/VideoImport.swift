import AVFoundation
import AppKit
import Foundation
import ImageIO
import WapleCore
import WapleLibrary
import WapleRender

/// 등록에 실패하면 이 호출이 만든 새 폴더만 정리한다. 원본과 기존 관리 폴더는 수정하지 않는다.
private enum ManagedMediaImport {
    static func prepare(source url: URL, baseDirectory: URL, fallback: String,
                        finalize: (URL, URL, String) throws -> Void) -> URL? {
        let fm = FileManager.default
        let source = url.resolvingSymlinksInPath()
        guard url.isFileURL,
              (try? source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
        let title = url.deletingPathExtension().lastPathComponent
        let base = WallpaperPathSecurity.normalizedPathComponent(title) ?? fallback
        let imports = baseDirectory.appendingPathComponent("imports", isDirectory: true)
        guard (try? fm.createDirectory(at: imports, withIntermediateDirectories: true)) != nil,
              WallpaperPathSecurity.containedFileURL("imports", root: baseDirectory) != nil else { return nil }
        let unique = VideoImport.uniqueFolderName(base: base) {
            fm.fileExists(atPath: imports.appendingPathComponent($0, isDirectory: true).path)
        }
        let folder = imports.appendingPathComponent(unique, isDirectory: true)
        guard (try? fm.createDirectory(at: folder, withIntermediateDirectories: false)) != nil else { return nil }
        do {
            let file = url.lastPathComponent
            let safe = WallpaperPathSecurity.normalizedPathComponent(file) == file
                ? file : "\(fallback).\(url.pathExtension)"
            let dest = folder.appendingPathComponent(safe)
            try fm.copyItem(at: source, to: dest)
            try finalize(folder, dest, title)
            return folder
        } catch {
            try? fm.removeItem(at: folder)
            return nil
        }
    }
}

enum ImageImport {
    static func isImageFile(_ url: URL) -> Bool {
        ImageFormats.supportedExtensions.contains(url.pathExtension.lowercased())
    }

    static func prepare(from url: URL, baseDirectory: URL) -> URL? {
        guard isImageFile(url) else { return nil }
        return ManagedMediaImport.prepare(source: url, baseDirectory: baseDirectory, fallback: "image") { folder, dest, title in
            let preview = dest.lastPathComponent.lowercased() == "preview.png" ? "waple-preview.png" : "preview.png"
            let metadata = ["type": "image", "file": dest.lastPathComponent, "title": title, "preview": preview]
            try JSONEncoder().encode(metadata).write(to: folder.appendingPathComponent("project.json"), options: .atomic)
            let project = try ProjectJSONParser.parse(folderURL: folder)
            let image = try StillImageRenderer.decode(project: project)
            // 격자 미리보기는 작은 정지 이미지로 고정한다. GIF·다중 페이지 이미지도 재생과 같은 첫 장이다.
            let scale = min(1, 512 / CGFloat(max(image.width, image.height)))
            guard let width = Int(exactly: max(1, (CGFloat(image.width) * scale).rounded())),
                  let height = Int(exactly: max(1, (CGFloat(image.height) * scale).rounded())),
                  let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let writer = CGImageDestinationCreateWithURL(folder.appendingPathComponent(preview) as CFURL,
                                                               "public.png" as CFString, 1, nil)
            else { throw CocoaError(.fileWriteUnknown) }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let thumb = context.makeImage() else { throw CocoaError(.fileWriteUnknown) }
            CGImageDestinationAddImage(writer, thumb, nil)
            guard CGImageDestinationFinalize(writer) else { throw CocoaError(.fileWriteUnknown) }
        }
    }
}

enum VideoImport {
    static let extensions: Set<String> = ["mp4", "mov", "m4v", "webm", "mkv", "avi"]

    static func isVideoFile(_ url: URL) -> Bool {
        extensions.contains(url.pathExtension.lowercased())
    }

    /// 관리 폴더(base/imports/<파일명>)를 만들어 동영상 복사 + preview.jpg + project.json 기록.
    /// 성공 시 importFolder 대상 폴더 URL, 실패 시 nil.
    static func prepare(from videoURL: URL,
                        baseDirectory: URL = LibraryStore.defaultBaseDirectory()) -> URL? {
        guard isVideoFile(videoURL) else { return nil }
        return ManagedMediaImport.prepare(source: videoURL, baseDirectory: baseDirectory, fallback: "video") { folder, dest, title in
            writePreview(from: dest, to: folder.appendingPathComponent("preview.jpg"))
            let json = ProjectJSONBuilder.videoProject(file: dest.lastPathComponent, preview: "preview.jpg", title: title)
            try Data(json.utf8).write(to: folder.appendingPathComponent("project.json"), options: .atomic)
        }
    }

    static func uniqueFolderName(base: String, existing: (String) -> Bool) -> String {
        guard existing(base) else { return base }
        var n = 2
        while existing("\(base)-\(n)") { n += 1 }
        return "\(base)-\(n)"
    }

    /// t=1s 프레임(실패 시 t=0)을 JPEG preview 로. 실패는 조용히 — 미리보기는 폴백일 뿐.
    /// ponytail: AppDelegate.extractVideoFrame 와 유사(그쪽은 PNG). 커밋 경계 유지 위해 소량 중복 허용.
    private static func writePreview(from videoURL: URL, to output: URL) {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: videoURL))
        generator.appliesPreferredTrackTransform = true
        let cg: CGImage
        do {
            cg = try generator.copyCGImage(at: CMTime(seconds: 1, preferredTimescale: 600), actualTime: nil)
        } catch {
            guard let zero = try? generator.copyCGImage(at: .zero, actualTime: nil) else { return }
            cg = zero
        }
        guard let jpeg = NSBitmapImageRep(cgImage: cg).representation(using: .jpeg, properties: [:]) else { return }
        try? jpeg.write(to: output, options: .atomic)
    }
}
