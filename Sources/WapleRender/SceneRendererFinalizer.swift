import Metal
import WapleCore

extension SceneRenderer {
    /// Scene-global output selection for live and headless 2D/3D.
    /// The optional allocator is an internal test seam; production uses the existing frame pool.
    @discardableResult
    func finalizeScene(
        source: MTLTexture,
        destination: MTLTexture,
        commandBuffer: MTLCommandBuffer,
        device: MTLDevice,
        time: Float? = nil,
        allocateBloomTexture: ((Int, Int) -> MTLTexture?)? = nil
    ) -> Bool {
        var fade = runtimeSceneDocument?.cameraFade == true ? cameraFadeAlpha : 0
        var tint = cameraFadeTint
        if let time, let timeline = cameraPathTimeline, let doc = runtimeSceneDocument,
           let state = timeline.state(at: time) {
            fade = CameraMotion.fadeOverlayAlpha(cameraFade: doc.cameraFade, paths: timeline.paths, state: state) ?? 0
            tint = SIMD3(doc.schemeColor.x, doc.schemeColor.y, doc.schemeColor.z)
        }
        if colorGradingSettings.usesColor || colorGradingLUT != nil || fade > 0 {
            if postProcessIntermediate?.width != destination.width || postProcessIntermediate?.height != destination.height
                || postProcessIntermediate?.pixelFormat != destination.pixelFormat {
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: destination.pixelFormat,
                    width: destination.width, height: destination.height, mipmapped: false)
                descriptor.usage = [.renderTarget, .shaderRead]
                descriptor.storageMode = .private
                postProcessIntermediate = device.makeTexture(descriptor: descriptor)
                colorGradingPass = nil
            }
            if colorGradingPass == nil { colorGradingPass = try? SceneColorGradingPass(device: device, pixelFormat: destination.pixelFormat) }
            guard let intermediate = postProcessIntermediate, let colorGradingPass,
                  finalizeSceneBase(source: source, destination: intermediate, commandBuffer: commandBuffer,
                    device: device, allocateBloomTexture: allocateBloomTexture) else { return false }
            return colorGradingPass.encode(source: intermediate, destination: destination, commandBuffer: commandBuffer,
                settings: colorGradingSettings, lut: colorGradingLUT, hdr: sceneIsHDR,
                fadeAlpha: fade, fadeTint: tint)
        }
        return finalizeSceneBase(source: source, destination: destination, commandBuffer: commandBuffer,
            device: device, allocateBloomTexture: allocateBloomTexture)
    }

    /// Explicit test/injected parameters remain effective values; mounted scenes use authored extraction math.
    var effectiveHDRFallbackParameters: HDRBloomParameters {
        guard runtimeSceneDocument != nil else { return hdrBloomParameters }
        return HDRBloomParameters(
            strength: HDRBloomMath.normalizedStrength(strength: hdrBloomPyramidStrength,
                scatter: hdrBloomPyramidScatter, levels: 1),
            threshold: hdrBloomParameters.threshold, feather: hdrBloomParameters.feather,
            tint: hdrBloomParameters.tint)
    }

    private func finalizeSceneBase(source: MTLTexture, destination: MTLTexture,
        commandBuffer: MTLCommandBuffer, device: MTLDevice,
        allocateBloomTexture: ((Int, Int) -> MTLTexture?)?) -> Bool {
        // Existing HDR behavior is only relocated behind the common entry point.
        if hdrActive {
            // #22 HDR bloom(hdr && bloom, 2D 7씬): soft-knee 추출→blur13→saturate(base+bloom) —
            // Preserve the measured clamp output; WE's swapchain is non-sRGB.
            // EOTF non-adoption follows golden measurements, not a nonexistent hardware re-encode.
            // 이 분기(블룸)와 아래 hdrPost 폴백은 이제 동일 saturate 규약 — hdr&&!bloom 은
            // hdrPost(클램프)로 확정, 블룸 실패 폴백도 같은 클램프라 폴백 시각 점프 없음.
            // 3D HDR 씬도 이 경로 도달(hdrActive 는 이제 sceneIsHDR && accPixelFormat==.rgba16Float, P① —
            // quality 가 float 를 실제로 내주는 경우만): acc·메시·파티클 파이프라인이 accPixelFormat(float)
            // 로 승격돼 소스가 float — 골든 3470948192(3D)의 bloom 지상검증이 여기서 성립.
            // 자원/인코드 실패는 hdrPost(saturate 클램프)로 폴백(무크래시·동일 규약). pooledOffscreen(bgra:true)는 hdrActive
            // 에서 float(rgba16Float)로 자동 승격된다(중간 버퍼가 소스와 동일 float 계약) — accPixelFormat 과 단일소스.
            // 비-HDR 씬(또는 hdr 여도 quality low/medium)은 hdrActive=false 로 이 블록 자체에 도달 불가
            // (격리 — 후자는 rawCopy/LDR 경로로 안전 폴백, P① 참조).
            // 8-레벨 피라미드 우선 — WE 평문 구조(half 추출→절반씩 4탭 다운샘플→4탭 additive
            // 업샘플→±텍셀 4탭 합성). 소스가 작으면 허용 mip 수로 클램프하고, 자원/인코드 실패 시
            // 기존 단일 레벨 HDRBloomPass 폴터(무회귀).
            if sceneWantsHDRBloom, let hdrBloomPyramidPass {
                // P③: strength 는 raw(hdrBloomParameters.strength 의 ×iterations 보정은 단일레벨
                // 폴백 전용 — 피라미드는 N레벨 가산 누적 자체가 그 보상이라 재적용하면 이중 보정된다),
                // scatter/levels 는 저작 bloomhdrscatter/bloomhdriterations 그대로.
                let pyramidParameters = HDRBloomPyramidParameters(
                    strength: hdrBloomPyramidStrength,
                    threshold: hdrBloomParameters.threshold,
                    feather: hdrBloomParameters.feather,
                    tint: hdrBloomParameters.tint,
                    scatter: hdrBloomPyramidScatter,
                    levels: hdrBloomPyramidLevels)
                let levelCount = HDRBloomPyramidPass.levelCount(
                    requested: pyramidParameters.levels,
                    sourceWidth: source.width,
                    sourceHeight: source.height)
                var levels: [MTLTexture] = []
                var scratches: [MTLTexture] = []
                var allocated = levelCount >= 2
                for i in 0..<levelCount where allocated {
                    // WE 는 매 단계 절반이라 레벨 0 이 1/2 다(종전 1/4 시작 → 2026-08-02 교체).
                    let w = max(1, source.width >> (1 + i))
                    let h = max(1, source.height >> (1 + i))
                    if let level = pooledOffscreen(w, h, device, bgra: true),
                       let scratch = pooledOffscreen(w, h, device, bgra: true) {
                        levels.append(level)
                        scratches.append(scratch)
                    } else {
                        allocated = false
                    }
                }
                if allocated,
                   hdrBloomPyramidPass.encode(
                       commandBuffer: commandBuffer,
                       source: source,
                       levels: levels,
                       scratches: scratches,
                       destination: destination,
                       parameters: pyramidParameters) {
                    return true
                }
            }
            if sceneWantsHDRBloom, let hdrBloomPass,
               let quarter = pooledOffscreen(
                   max(1, source.width / 4), max(1, source.height / 4), device, bgra: true),
               let eighth = pooledOffscreen(
                   max(1, source.width / 8), max(1, source.height / 8), device, bgra: true),
               let bloom = pooledOffscreen(
                   max(1, source.width / 8), max(1, source.height / 8), device, bgra: true),
               hdrBloomPass.encode(
                   commandBuffer: commandBuffer,
                   source: source,
                   quarter: quarter,
                   eighth: eighth,
                   bloom: bloom,
                   destination: destination,
                   parameters: effectiveHDRFallbackParameters) {
                return true
            }
            if let hdrPost {
                // F539(F-71): hdrPost 자체의 인코더 실패도 호출부에 전파(미기록 dst present/캡처 방지) —
                // "인코드 실패는 hdrPost 폴백(무크래시)" 보장은 hdrPost 생성 실패(위 guardlet)까지만 유효.
                return hdrPost.encode(cb: commandBuffer, src: source, dst: destination)
            }
        }

        // Direct render into the readback target is the allocation-failure/raw path.
        // A script can enable bloom after the capture target has been chosen. Preserve the
        // already drawn pixels only for that transition, leaving ordinary LDR captures pool-free.
        if source === destination {
            guard sceneWantsLDRBloom, ldrBloomPass != nil,
                  let snapshot = pooledOffscreen(source.width, source.height, device, bgra: true),
                  snapshot !== source, snapshot.pixelFormat == source.pixelFormat,
                  let blit = commandBuffer.makeBlitCommandEncoder() else { return true }
            blit.copy(from: source, to: snapshot)
            blit.endEncoding()
            return finalizeSceneBase(source: snapshot, destination: destination, commandBuffer: commandBuffer,
                device: device, allocateBloomTexture: allocateBloomTexture)
        }

        func rawCopy() -> Bool {
            guard source.width == destination.width,
                  source.height == destination.height,
                  source.pixelFormat == destination.pixelFormat,
                  let blit = commandBuffer.makeBlitCommandEncoder() else {
                return false
            }
            blit.copy(from: source, to: destination)
            blit.endEncoding()
            return true
        }

        guard sceneWantsLDRBloom, let ldrBloomPass else {
            return rawCopy()
        }

        func allocate(_ width: Int, _ height: Int) -> MTLTexture? {
            if let allocateBloomTexture {
                return allocateBloomTexture(width, height)
            }
            return pooledOffscreen(width, height, device, bgra: true)
        }

        let quarterWidth = max(1, source.width / 4)
        let quarterHeight = max(1, source.height / 4)
        let eighthWidth = max(1, source.width / 8)
        let eighthHeight = max(1, source.height / 8)

        // Complete resource acquisition precedes the first bloom encoder.
        guard let quarter = allocate(quarterWidth, quarterHeight),
              let eighth = allocate(eighthWidth, eighthHeight),
              let bloom = allocate(eighthWidth, eighthHeight) else {
            return rawCopy()
        }

        guard ldrBloomPass.encode(
            commandBuffer: commandBuffer,
            source: source,
            quarter: quarter,
            eighth: eighth,
            bloom: bloom,
            destination: destination,
            parameters: ldrBloomParameters) else {
            return rawCopy()
        }
        return true
    }
}
