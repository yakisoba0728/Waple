import Metal
import WapleCore

extension SceneRenderer {
    /// Package-local choices only. Shared assets are enumerated separately by the host.
    public var availableColorGradingLUTNames: [String] {
        guard let package = runtimePackage else { return [] }
        var stems = Set<String>()
        for entry in package.entries {
            guard let path = WallpaperPathSecurity.normalizedRelativePath(entry.name) else { continue }
            let parts = path.split(separator: "/")
            guard parts.count == 3, parts[0].lowercased() == "materials", parts[1].lowercased() == "lut",
                  parts[2].lowercased().hasSuffix(".tex"), parts[2].count > 4 else { continue }
            let stem = String(parts[2].dropLast(4))
            if WallpaperPathSecurity.normalizedPathComponent(stem) == stem { stems.insert(stem) }
        }
        return stems.sorted()
    }

    public func applyColorGradingSettings(_ settings: SceneColorGradingSettings) {
        let reuse = colorGradingLUT != nil && settings.lutAmount > 0 && colorGradingSettings.lutName == settings.lutName
        colorGradingSettings = settings
        if reuse { return }
        colorGradingLUT = nil
        guard let name = settings.lutName, !name.isEmpty, settings.lutAmount > 0,
              let device, let package = runtimePackage,
              let safe = WallpaperPathSecurity.normalizedRelativePath(name),
              !safe.contains("/") else { return }
        let resource = "materials/lut/" + (safe.lowercased().hasSuffix(".tex") ? safe : safe + ".tex")
        if let data = quietAssetData(resource, package: package),
           let image = TexImage.parse(data),
           let texture = makeImageTexture(tex: image, data: data, device: device)?.texture,
           texture.textureType == .type3D {
            colorGradingLUT = texture
        } else {
            WapleLog.warn("[Waple] color grading LUT is unavailable or is not a volume: " + name)
        }
    }

    /// Fade alpha is supplied by a verified camera/transition controller; no speculative startup timing.
    public func setCameraFade(alpha: Float, tint: SIMD3<Float>) {
        cameraFadeAlpha = alpha.isFinite ? max(0, min(1, alpha)) : 0
        cameraFadeTint = tint.x.isFinite && tint.y.isFinite && tint.z.isFinite ? tint : .zero
    }
}
