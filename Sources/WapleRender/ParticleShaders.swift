import Metal
import simd
import WapleCore

enum ParticleShaders {
    /// 버텍스 버퍼(2D `pv_main`): 정점당 인터리브드 **12 float**
    /// = `[ndc.x, ndc.y, u0, v0, r, g, b, a, u1, v1, blend, pad]`.
    /// frag 는 premultiplied-alpha 를 출력하므로 additive/translucent 둘 다 src=one 으로 합성 가능
    /// (translucent: dst=oneMinusSrcAlpha, additive: dst=one).
    ///
    /// **[2026-08-21] 8 → 12: `SPRITESHEETBLEND` 크로스페이드 배선**
    /// (`docs/re/sprite-occlusion.md` §11.3 의 패치 전문). 뒤 4 슬롯이 **다음 시트 프레임의 UV**와
    /// **섞임 비율**이다. 시트가 없거나 크로스페이드가 꺼진 파티클은 CPU 가 `u1,v1 = u0,v0` ·
    /// `blend = 0` 을 실으므로 `mix(x, y, 0) == x` 로 **비트동일**이다(무회귀).
    ///
    /// **스트라이드를 여기 한 곳에만 둔다.** 종전엔 같은 숫자가 MSL 문자열(`vid * 8`)과
    /// `SceneRendererFrameEncoder`(`verts.count / 8`, `func v` 의 append 8개)에 **동시에 박혀
    /// 있었다** — 반쪽만 고치면 화면이 통째로 깨지는데 컴파일러는 아무 말도 안 한다.
    /// 이제 MSL 은 이 상수를 보간해 쓰고 인코더도 이 상수를 나눈다(리터럴 사본 0개).
    static let vertexFloats2D = 12
    /// 3D 파티클(`pv3d_main`/`pv3d_fog_main`): 정점당 **13 float**
    /// = `[world.x, world.y, world.z, u0, v0, r, g, b, a, u1, v1, blend, pad]`.
    /// 2D 와 **뒤 4 슬롯의 뜻이 같다** — 두 경로가 갈리지 않게 일부러 같은 꼬리를 쓴다.
    static let vertexFloats3D = 13
    /// The last scalar was reserved in both vertex layouts. 1 selects a derivative-corrected
    /// cutout, 2 sends straight color to the hardware coverage mask.
    static func setCoverage(_ vertices: inout [Float], stride count: Int, multisampled: Bool) {
        for i in stride(from: count - 1, to: vertices.count, by: count) {
            vertices[i] = multisampled ? 2 : 1
        }
    }

    static let source = """
    #include <metal_stdlib>
    using namespace metal;
    // uv2/blend = SPRITESHEETBLEND 크로스페이드(WE genericparticle: v_TexCoord.zw · v_TexCoordBlend).
    struct PVOut { float4 pos [[position]]; float2 uv; float4 color; float2 uv2; float blend; float coverage [[flat]]; };

    vertex PVOut pv_main(uint vid [[vertex_id]],
                         const device float* v [[buffer(0)]],
                         constant float2& cameraOffset [[buffer(1)]],
                         constant float2& parallaxDepth [[buffer(2)]],
                         constant float2& aspectScale [[buffer(3)]],
                         constant float2& shakeOffset [[buffer(4)]]) {
        uint b = vid * \(vertexFloats2D);
        float2 pos = float2(v[b + 0], v[b + 1]);
        float2 uv  = float2(v[b + 2], v[b + 3]);
        float4 col = float4(v[b + 4], v[b + 5], v[b + 6], v[b + 7]);
        // shakeOffset = camerashake 전역 지터 — parallaxDepth 무관(전역 카메라 병진). 미보유 씬 = 0 → 비트동일.
        // parallaxDepth(F200) = 파티클 오브젝트 마우스 시차 가중치(QuadShaders.v_main 과 동형).
        // CPU 는 최상위 루트에서 계산한 오프셋을 cameraOffset에, 단위 depth를 이 슬롯에 싣는다.
        float2 p = (pos + cameraOffset * parallaxDepth + shakeOffset) * aspectScale;
        PVOut o; o.pos = float4(p.x, p.y, 0.0, 1.0); o.uv = uv; o.color = col;
        // 시트 크로스페이드: 다음 프레임 UV(슬롯 8·9) + 섞임 비율(슬롯 10). 시트 없음/게이트 꺼짐이면
        // CPU 가 uv1 = uv0 · blend = 0 을 실어 아래 mix 가 항등이 된다(무회귀). 슬롯 11 은 패딩.
        o.uv2 = float2(v[b + 8], v[b + 9]); o.blend = v[b + 10]; o.coverage = v[b + 11]; return o;
    }

    // 3D 씬 파티클: 월드 위치(카메라-페이싱 빌보드로 CPU 전개) → viewProj 원근 투영. 정점당 13 float =
    // [world.xyz, u0, v0, r, g, b, a, u1, v1, blend, pad]. frag(pf_main)·블렌드는 2D 와 공유(premult α).
    // 꼬리 4 슬롯의 뜻은 2D 와 같다 — 크로스페이드가 2D/3D 로 갈리지 않게 일부러 같은 레이아웃이다.
    vertex PVOut pv3d_main(uint vid [[vertex_id]],
                           const device float* v [[buffer(0)]],
                           constant float4x4& viewProj [[buffer(1)]]) {
        uint b = vid * \(vertexFloats3D);
        float3 wp  = float3(v[b + 0], v[b + 1], v[b + 2]);
        float2 uv  = float2(v[b + 3], v[b + 4]);
        float4 col = float4(v[b + 5], v[b + 6], v[b + 7], v[b + 8]);
        PVOut o; o.pos = viewProj * float4(wp, 1.0); o.uv = uv; o.color = col;
        o.uv2 = float2(v[b + 9], v[b + 10]); o.blend = v[b + 11]; o.coverage = v[b + 12]; return o;
    }

    // C4-(ii): overbright(genericparticle.frag "color.rgb *= g_Overbright" — material 유니폼, 기본
    // 1.0, range[0,5]). 곱셈은 순서 무관(스칼라)이라 premultiply 전/후 어디에 곱해도 동치 — 기본 1 이면
    // 렌더 비트동일. 3D 비-포그 파티클(particle3DAdditive/Translucent)도 이 함수를 공유해 함께 적용됨.
    inline float4 particleOutput(float3 rgb, float alpha, float coverage) {
        if (coverage > 0.0) {
            alpha = saturate((alpha - 0.5) / max(fwidth(alpha), 0.0001) + 0.5);
            if (coverage > 1.0) return float4(rgb, alpha);
            if (alpha < 0.5) discard_fragment();
        }
        return float4(rgb * alpha, alpha);
    }

    fragment float4 pf_main(PVOut in [[stage_in]], texture2d<float> tex [[texture(0)]],
                            texture2d<float> nextTex [[texture(3)]],
                            constant float& overbright [[buffer(0)]]) {
        constexpr sampler s(filter::linear, mip_filter::linear, address::clamp_to_edge);
        // WE genericparticle.frag:73-77(SPRITESHEETBLEND) — **straight-alpha 상태**에서 두 프레임을
        // mix 하고 **그 뒤에** premultiply 한다. premultiply 뒤에 섞는 것(= 같은 쿼드를 두 번 그리기)은
        // 다른 식이라 실물과 갈린다(sprite-occlusion.md §11.2 의 반례: c0=1,a0=0 · c1=0,a1=1 · b=0.5
        // 에서 두 번 그리기는 0, WE 는 0.25). blend == 0 이면 mix(x, y, 0) == x 라 비트동일이다.
        // 원저자 주석("This is wrong because it can sample colors that are invisible on one frame")이
        // 가리키는 알파 오염은 **실물의 성질**이라 여기서 고치지 않는다 — 고치면 WE 와 달라진다.
        float4 t = mix(tex.sample(s, in.uv), nextTex.sample(s, in.uv2), in.blend);
        float A = t.a * in.color.a;
        return particleOutput(t.rgb * in.color.rgb * overbright, A, in.coverage);
    }

    // M(④): 3D 파티클 씬 포그(genericparticle.frag FOG 콤보 기본 1 — 3706286085 실증). 별도 MSL
    // 컴파일 단위(파일)라 Mesh3DShaders.applySceneFog 를 직접 호출할 수 없어 동일 수식을 포트한다.
    // WE genericparticle.frag 는 ApplyFog(rgb)+ApplyFogAlpha(alpha) 를 ADDITIVE 게이트 없이 무조건
    // 적용(mesh generic4.frag 는 ApplyFogAlpha 가 #if ADDITIVE 안에만 있어 다름 — common_fog.h 참조).
    struct PVOut3DFog { float4 pos [[position]]; float2 uv; float4 color; float3 worldPos; float2 uv2; float blend; float coverage [[flat]]; };
    // FrameU(Mesh3DShaders) 의 마지막 5개 필드와 동일 레이아웃(eye+포그 4종) — Scene3DFrameUniform 에서
    // 발췌한 Particle3DFogUniform 을 그대로 바인딩.
    struct FogU3D { float4 eye; float4 fogDistanceColor; float4 fogDistanceParams; float4 fogHeightColor; float4 fogHeightParams; };

    vertex PVOut3DFog pv3d_fog_main(uint vid [[vertex_id]],
                                    const device float* v [[buffer(0)]],
                                    constant float4x4& viewProj [[buffer(1)]]) {
        uint b = vid * \(vertexFloats3D);
        float3 wp  = float3(v[b + 0], v[b + 1], v[b + 2]);
        float2 uv  = float2(v[b + 3], v[b + 4]);
        float4 col = float4(v[b + 5], v[b + 6], v[b + 7], v[b + 8]);
        PVOut3DFog o; o.pos = viewProj * float4(wp, 1.0); o.uv = uv; o.color = col; o.worldPos = wp;
        o.uv2 = float2(v[b + 9], v[b + 10]); o.blend = v[b + 11]; o.coverage = v[b + 12]; return o;
    }

    fragment float4 pf3d_fog(PVOut3DFog in [[stage_in]], texture2d<float> tex [[texture(0)]],
                            texture2d<float> nextTex [[texture(3)]],
                             constant FogU3D& fog [[buffer(0)]]) {
        constexpr sampler s(filter::linear, mip_filter::linear, address::clamp_to_edge);
        // pf_main 과 같은 크로스페이드(WE 는 FOG 콤보와 SPRITESHEETBLEND 를 같은 프래그먼트에서 쓴다).
        float4 t = mix(tex.sample(s, in.uv), nextTex.sample(s, in.uv2), in.blend);
        float3 rgb = t.rgb * in.color.rgb;
        // C4-(ii): overbright — eye.xyz 만 거리 계산에 쓰이고 .w 는 미사용 패딩이라 재사용(기본 1, 무회귀).
        rgb *= fog.eye.w;
        float alpha = t.a * in.color.a;
        float viewDist = distance(fog.eye.xyz, in.worldPos);
        float heightFactor = 0.0;
        float distFactor = 0.0;
        if (fog.fogHeightColor.w > 0.5) {
            float ht = saturate((in.worldPos.y - fog.fogHeightParams.x) / fog.fogHeightParams.y);
            heightFactor = fog.fogHeightParams.z + fog.fogHeightParams.w * ht * ht;
            rgb = mix(rgb, fog.fogHeightColor.xyz, heightFactor);
        }
        if (fog.fogDistanceColor.w > 0.5) {
            float dt = saturate((viewDist - fog.fogDistanceParams.x) / fog.fogDistanceParams.y);
            distFactor = fog.fogDistanceParams.z + fog.fogDistanceParams.w * dt * dt;
            rgb = mix(rgb, fog.fogDistanceColor.xyz, distFactor);
        }
        // ApplyFogAlpha: WE 는 REFRACT/LIGHTING 무관 무조건 적용(ADDITIVE 게이트 없음, mesh 와 차이).
        float fogFactor = saturate(max(distFactor, heightFactor));
        alpha *= 1.0 - fogFactor * fogFactor;
        return particleOutput(rgb, alpha, in.coverage);
    }

    // REFRACT(스크린 굴절 — WE genericparticle.frag:103-116). 파티클 컬러에 씬 컬러 타깃(fb=뒤 배경
    // 누적 스냅샷)을 노멀맵 오프셋으로 재샘플해 **곱한다**(유리/물방울/열왜곡). vert 는 pv_main 공유
    // (12-float 정점) — 화면 UV 는 in.pos(렌더타깃 픽셀)에서 얻어 f_compose 규약과 동일(y-flip 없음).
    // refractParams = (g_RefractAmount, rg88Flag, g_Overbright(C4-(ii), 기본 1), 0).
    fragment float4 pf_refract(PVOut in [[stage_in]],
                               texture2d<float> albedoTex [[texture(0)]],
                               texture2d<float> nextTex [[texture(3)]],
                               texture2d<float> normalTex [[texture(1)]],
                               texture2d<float> fbTex [[texture(2)]],
                               constant float4& refractParams [[buffer(0)]]) {
        constexpr sampler s(filter::linear, mip_filter::linear, address::clamp_to_edge);
        // 알베도만 크로스페이드한다 — WE 는 노멀맵(g_Texture1)을 `v_TexCoord.xy` 한 곳에서만 뜬다
        // (genericparticle.frag:84 `DecompressNormalWithMask(texSample2D(g_Texture1, v_TexCoord.xy))`).
        // pv_main 을 공유하므로 이 mix 를 빼면 굴절 파티클만 크로스페이드가 빠진다.
        float4 t = mix(albedoTex.sample(s, in.uv), nextTex.sample(s, in.uv2), in.blend);
        float4 nraw = normalTex.sample(s, in.uv);
        bool rg88 = refractParams.y > 0.5;
        // WE common_fragment.h DecompressNormalWithMask 포트. Waple RG88 디코드가 (b0,b0,b0,b1) 라
        //   normal.x=.a (DXT5nm=alpha / RG88=byte1), normal.y=.g (DXT=green / RG88=byte0 복제) 로 양 포맷 공통.
        //   차이만 분기: x-bias(DXT 0.965 / RG88 1.0), mask(DXT=red / RG88=없음→1.0).
        float nx = nraw.a * 2.0 - (rg88 ? 1.0 : 0.965);
        float ny = nraw.g * 2.0 - 1.0;
        float mask = rg88 ? 1.0 : nraw.r;
        // 스크린-정렬 2D 빌보드 → v_ScreenTangents = refractAmount·I (ViewRight/Up=축, 회전 생략).
        // C4-(iii): spriteTrail(F790 신장 쿼드)도 이 경로에 진입 — 속도 방향 회전 쿼드(atan2 각도)라
        // 엄밀한 축-정렬은 아니지만, 코퍼스 유일 실물(rain_on_the_glass1)의 시각 결과는 정접(수용된 근사 —
        // 계획 문서상 "trail은 회전 쿼드라 탄젠트 근사 미세 차이 수용"). ponytail: 회전 refract 오차가
        // 눈에 띄면 per-vertex 탄젠트로 축 정렬.
        // y 부호: WE GLSL 의 -offset.y 는 Metal y-down UV(in.pos) 규약과 상쇄 → 무플립(A/B 육안이 최종 게이트).
        float2 off = refractParams.x * float2(nx, ny) * (mask * in.color.a);
        float2 uv = in.pos.xy / float2(fbTex.get_width(), fbTex.get_height()) + off;
        float3 bg = fbTex.sample(s, uv).rgb;
        float3 rgb = t.rgb * in.color.rgb * bg;   // WE: color.rgb = v_Color*albedo; color.rgb *= framebuffer.rgb
        rgb *= refractParams.z;                   // C4-(ii): overbright(기본 1, 무회귀)
        float A = t.a * in.color.a;
        return particleOutput(rgb, A, in.coverage);                // premultiplied(블렌드 src=one)
    }
    """
    /// 감사 V07: 파티클 알베도 NoInterpolation(TexImage flags bit0) 전용 nearest 변형 — pf_main/pf_refract
    /// 의 유일한 선형 샘플러 선언만 filter::nearest 로 치환. 어드레스 모드(clamp_to_edge)·mip 필터(linear)는
    /// 보존(WE NoInterpolation 은 min/mag 필터만 point). 원본 source 는 불변 — 기존 선형 파이프라인 비트동일(무회귀).
    static let nearestSource = source.replacingOccurrences(
        of: "constexpr sampler s(filter::linear, mip_filter::linear, address::clamp_to_edge);",
        with: "constexpr sampler s(filter::nearest, mip_filter::linear, address::clamp_to_edge);")
}

/// Package-provided sprite shaders expand one center into a quad in the vertex stage.
/// Supplying the six pre-projected vertices of the stock path would lose local z, rotation
/// and size and expand each corner again. This layout feeds the original vertex program.
private enum ParticleSpriteInput {
    static let width = 17
    static let corners: [(Float, Float)] = [(0, 0), (1, 0), (1, 1), (0, 0), (1, 1), (0, 1)]

    static func descriptor(_ attributes: [String]) -> MTLVertexDescriptor? {
        let layout = MTLVertexDescriptor()
        for name in attributes {
            guard let slot = GLSLTranslator.vertexAttributeWhitelist.first(where: { $0.name == name })?.slot else { return nil }
            let field: (MTLVertexFormat, Int)
            switch name {
            case "a_Position": field = (.float3, 0)
            case "a_TexCoord": field = (.float2, 3)
            case "a_TexCoordVec4": field = (.float4, 3)
            case "a_Color": field = (.float4, 7)
            case "a_TexCoordC2": field = (.float2, 11)
            case "a_TexCoordVec4C1": field = (.float4, 13)
            default: return nil
            }
            layout.attributes[slot].format = field.0
            layout.attributes[slot].offset = field.1 * MemoryLayout<Float>.stride
            layout.attributes[slot].bufferIndex = 4
        }
        layout.layouts[4].stride = width * MemoryLayout<Float>.stride
        return layout
    }

    static func vertices(_ snapshot: [Particle], emitter: simd_float4x4?) -> [Float] {
        var result: [Float] = []
        result.reserveCapacity(snapshot.count * corners.count * width)
        for p in snapshot {
            let pos = emitter.map { $0 * SIMD4(p.pos, 1) } ?? SIMD4(p.pos, 1)
            let life = p.lifetime > 0 ? min(1, p.age / p.lifetime) : 1
            for (u, v) in corners {
                result.append(contentsOf: [pos.x, pos.y, pos.z, u, v, p.rotation.z, p.size,
                    p.color.x, p.color.y, p.color.z, p.alpha, p.rotation.x, p.rotation.y,
                    p.vel.x, p.vel.y, p.vel.z, life])
            }
        }
        return result
    }
}

extension SceneRenderer {
    func buildParticleShader(_ system: GPUParticleSystem, package: ScenePackage,
                             device: MTLDevice) -> CustomLayerShader? {
        // Sprite sheets, refraction, ribbons and cutout have specialized stock paths.
        guard system.def.renderer == .sprite, system.frames.isEmpty, !system.refract,
              let material = system.def.material, material.blend != .alphaToCoverage,
              let shader = material.shader,
              let vertexData = packageData("shaders/\(shader.name).vert", package: package),
              let fragmentData = packageData("shaders/\(shader.name).frag", package: package),
              let vertex = String(data: vertexData, encoding: .utf8),
              let fragment = String(data: fragmentData, encoding: .utf8) else { return nil }
        let include: (String) -> String? = { name in
            for path in ["shaders/\(name)", name] {
                if let data = self.quietAssetData(path, package: package),
                   let text = String(data: data, encoding: .utf8) { return text }
            }
            return BuiltinShaderIncludes.lookup(name)
        }
        var combos = GLSLTranslator.uppercasedComboKeys(shader.combos)
        combos["HDR"] = hdrActive ? 1 : 0
        for (slot, name) in GLSLTranslator.samplerCombos(fragment) where combos[name] == nil {
            if shader.textures.indices.contains(slot), shader.textures[slot] != nil { combos[name] = 1 }
        }
        guard let t = GLSLTranslator.translate(vertex: vertex, fragment: fragment, combos: combos,
                                               include: include, premultiplyOutput: true),
              t.textureSlots.allSatisfy({ (0..<128).contains($0) && t.textureKinds[$0] == .sampler2D }),
              let layout = ParticleSpriteInput.descriptor(t.vertexAttributes),
              let pipeline = translatedLayerPipeline(msl: t.msl, device: device, pixelFormat: accPixelFormat,
                                                     additive: system.blendAdditive, particleLayout: layout) else {
            WapleLog.warn("[Waple] falling back to stock sprite shader: \(shader.name)")
            return nil
        }
        let values = packedMaterial(t.materialParams) { shader.constants[$0.sceneKey] ?? $0.defaultValue }
        return spriteBindings(translation: t, pipeline: pipeline, material: values,
                              texture: system.texture, textureName: material.textureName,
                              names: shader.textures, package: package, device: device)
    }

    /// Orient the billboard in model space before common_particles.h expands its corners.
    /// Normalize the axes so that transforming the complete quad retains the object scale.
    static func particleLocalAxis(_ axis: SIMD3<Float>, inverse: simd_float4x4) -> SIMD3<Float> {
        let local = inverse * SIMD4<Float>(axis, 0)
        let xyz = SIMD3<Float>(local.x, local.y, local.z)
        let length = simd_length_squared(xyz)
        return length.isFinite && length > 1e-12 ? simd_normalize(xyz) : axis
    }

    /// In 2D the simulator supplies local emitter coordinates even for world-space sprites.
    /// In that case transform only the center, matching the stock path.
    func drawParticleShader(_ shader: CustomLayerShader, system: GPUParticleSystem, particles: [Particle],
                            time: Float, model: simd_float4x4, projection: simd_float4x4,
                            right: SIMD3<Float>, up: SIMD3<Float>, eye: SIMD3<Float>,
                            target: SIMD4<Float>, into encoder: MTLRenderCommandEncoder) -> Bool {
        let worldspace = system.def.flags & 1 != 0
        let vertices = ParticleSpriteInput.vertices(particles, emitter: worldspace && !is3D ? model : nil)
        guard !vertices.isEmpty, let buffer = system.scratch.load(vertices, device: encoder.device) else { return false }
        let matrix = worldspace ? matrix_identity_float4x4 : model
        let inverse = PuppetPose.safeInverse(matrix)
        let forward = simd_cross(up, right)
        func vector(_ v: SIMD3<Float>) -> [Float] { [v.x, v.y, v.z] }
        var material = shader.material
        for param in shader.materialParams {
            let axis: SIMD3<Float>
            switch param.glslName {
            case "g_OrientationRight": axis = right
            case "g_OrientationUp": axis = up
            case "g_OrientationForward": axis = -forward
            default: continue
            }
            replaceUniform(&material, parameter: param, values: vector(Self.particleLocalAxis(axis, inverse: inverse)))
        }
        guard bindUniformSlots(material, to: encoder, index: 0),
              bindEngineParameters(shader.engineParams, to: encoder, overrides: [
                "g_ModelMatrix": Scene3DMath.matrixElements(matrix),
                "g_ModelMatrixInverse": Scene3DMath.matrixElements(inverse),
                "g_ViewProjectionMatrix": Scene3DMath.matrixElements(projection),
                "g_EyePosition": vector(eye), "g_ViewRight": vector(right), "g_ViewUp": vector(up),
                "g_ViewForward": vector(forward)
              ]) else { return false }
        var filter = shader.texFilter
        if system.noInterp { filter[0] = 1 }
        let engine = engineUniform(time: time, texRes: shader.texRes, texWrap: shader.texWrap,
                                   texFilter: filter, targetRes: target, mvp: projection * matrix)
        engine.withUnsafeBytes {
            encoder.setVertexBytes($0.baseAddress!, length: $0.count, index: 1)
            encoder.setFragmentBytes($0.baseAddress!, length: $0.count, index: 1)
        }
        if shader.usesAudio { bindShaderAudio(to: encoder) }
        encoder.setRenderPipelineState(is3D ? coverage3D.pipeline(shader.pipeline) : shader.pipeline)
        encoder.setVertexBuffer(buffer, offset: 0, index: 4)
        encoder.setVertexTexture(system.texture, index: 0)
        encoder.setFragmentTexture(system.texture, index: 0)
        for (slot, texture) in shader.aux {
            encoder.setVertexTexture(texture, index: slot)
            encoder.setFragmentTexture(texture, index: slot)
        }
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertices.count / ParticleSpriteInput.width)
        return true
    }
}
