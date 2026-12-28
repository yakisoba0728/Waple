import AppKit
import MetalKit
import simd
import WapleCore

// SceneRenderer 3D 서브시스템(갓클래스 3분할 ③, 2026-07-04 — 코드 이동 + private→internal 만, 로직 무변경):
// camera3D + .mdl 메시 씬 — Node3D/Billboard3D/MeshRenderable 타입, build3D 리소스화,
// encode3D/encodeBillboard 패스(뎁스·스키닝·카메라 스크립트), 메시 파이프라인/뎁스 상태 캐시.
extension SceneRenderer {
    struct ResolvedCamera3DFrame: Equatable {
        let eye: SIMD3<Float>
        let center: SIMD3<Float>
        let up: SIMD3<Float>
        let fov: Float
    }

    /// 서브메시 1개 = 드로우콜 1개. vbuf 는 pos3+normal3+uv2 인터리브(8 float/정점),
    /// **ibuf 는 u32** — `Model3D.indices` 가 `[UInt32]` 이고 이 파일의 드로 인코딩 4곳이 전부
    /// `indexType: .uint32` 다(`drawIndexedPrimitives`/간접 드로 인자). 종전 독트링의 "u16" 은
    /// 인덱스 폭이 `gateWord & 1` 로 u16/u32 를 가르게 되기 전의 서술이 남은 것이다.
    struct GPU3DMesh {
        let vbuf: MTLBuffer
        let ibuf: MTLBuffer
        let indexCount: Int
        let texture: MTLTexture
        let tint: SIMD4<Float>       // 머티리얼 Color × Alpha
        let roughness: Float
        let metallic: Float
        let specularTint: SIMD3<Float>
        let alphaCutoff: Float       // alphatocoverage의 중심값은 0.5, 그 외 0
        let shadowEligible: Bool     // opaque/alphatocoverage만 P4 caster 대상
        let unlit: Bool              // combos.LIGHTING==0 → 풀브라이트 albedo(라이팅 스킵, mode.w=0)
        let cullBack: Bool           // cullmode "normal" → 백페이스 컬, "nocull" → 양면
        let additive: Bool
        let depthTest: Bool
        let depthWrite: Bool
        let skinned: Bool            // true → 16f 스트라이드 + mv_skin(본행렬 버퍼)
        let rimLighting: Bool        // combos.RIMLIGHTING==1(F274) — g_RimAmount/g_RimExponent 림 부스트
        let shadingGradient: Bool    // combos.SHADINGGRADIENT==1(F274) — g_Texture4 툰 그래디언트 룩업
        let rimAmount: Float
        let rimExponent: Float
        let gradientTexture: MTLTexture?   // shadingGradient 일 때만 non-nil(항상 "gradient/gradient_toon_smooth")
        let foggy: Bool              // F662: combos.FOG!=0(기본 1) — scene fog 참여(FOG:0 명시 머티리얼만 제외)
        /// F661: 로컬 AABB(정점 min/max, 바인드 포즈) — directional 오소 섀도우 피팅 입력.
        let boundsMin: SIMD3<Float>
        let boundsMax: SIMD3<Float>
        /// H1 Phase 2 + P⑥: 커스텀 머티리얼 셰이더 파이프라인 + 바인드 플랜 — nil = Mesh3DShaders 고정 경로.
        var customShader: CustomMeshShader? = nil
        /// H1 스키닝: 커스텀 셰이더 메시용 CPU 프리스킨 8f 정점 링(스톡 GPU 본 스키닝 대신 rigid 계약).
        var customSkinRing: DynamicVertexBuffer? = nil
        var customVertexBuffer: MTLBuffer? = nil
        /// CPU 프리스킨 입력 소스 — Model3D.meshes 인덱스(커스텀+스키닝 메시만 ≥0).
        var modelMeshIndex: Int = -1
        /// M3: PBR 노멀맵/마스크 텍스처 — nil = 미사용.
        var normalTexture: MTLTexture? = nil
        var maskTexture: MTLTexture? = nil
        /// M3: mf_normal DecompressNormal 포맷 코드(0=블록압축/1=RG88/2=그 외) — resolveNormalMapFormat.
        var normalTextureFormat: Float = 0
        /// H4: REFRACT 콤보(스크린 굴절) — true 면 acc 스냅샷을 노멀 오프셋 재샘플·곱(mf_refract).
        /// 노멀맵 로드 실패/스키닝/커스텀 셰이더 시 미적용(기존 파이프라인 폴터, 무크래시).
        var refract: Bool = false
        var refractAmount: Float = 0.05
        var refractNormal: MTLTexture? = nil   // textures[1] 노멀맵(resolveRefractNormal — rg88 플래그 동반)
        var refractRG88: Bool = false
        /// M6(⑥): REFLECTION 콤보(스크린공간 반사) — true 면 acc 스냅샷을 프레넬 가중으로 가산(mf_reflect).
        /// 노멀맵과 미결합(기하 노멀만 — generic4.frag `#else normalize(v_WorldNormal)` 분기와 동치).
        var reflection: Bool = false
        var reflectivity: Float = 1.0
        /// WE g_Brightness 저작값(HDR 씬에서만 발화 — encode3D 가 sceneIsHDR 로 게이트한다).
        var brightness: Float = 1
        var vertexFloats: Int = 8
    }
    /// P⑥: 3D 커스텀 메시 셰이더 파이프라인 + 바인드 플랜(2D CustomLayerShader 와 동형 — 번역 셰이더는
    /// buffer(1)에 EngineU(336B, engineUniform() 이 단일 정본)를 기대하지, MeshUniform(256B)이 아니다).
    struct CustomMeshShader {
        let pipeline: MTLRenderPipelineState
        let material: [SIMD4<Float>]                 // materialParams slot values(constantshadervalues)
        let aux: [(slot: Int, tex: MTLTexture)]       // material texture slots > 0
        let texRes: [SIMD4<Float>]                    // 8 slots; slot 0 = albedo
        let texWrap: [Float]                          // 8 × 1=clamp / 0=repeat
        let texFilter: [Float]                        // 8 × 1=nearest / 0=linear
        var materialParams: [MaterialParam] = []
        var engineParams: [ShaderEngineParam] = []
        var vertexTextureSlots: [Int] = []
        var reflectionSlots: [Int] = []
        var usesSourceVertices = false
    }
    /// MSL `MeshU`와 레이아웃 일치(3×float4x4 + 5×float4 = 272B).
    struct MeshUniform {
        var mvp: simd_float4x4
        var model: simd_float4x4
        var normalMatrix: simd_float4x4
        var tint: SIMD4<Float>
        /// x=roughness, y=metallic, z=alphaCutoff, w=0 unlit / 1 mesh hemisphere / 2 image flat.
        var material: SIMD4<Float>
        var specularTint: SIMD4<Float>
        /// x=g_RimAmount, y=g_RimExponent, z=RIMLIGHTING on/off, w=SHADINGGRADIENT on/off(F274).
        var rim: SIMD4<Float>
        /// x=g_Brightness(HDR 최종 곱). 기존 네 슬롯은 성분이 전부 차 있어 새 float4 를 붙였다 —
        /// 기본 (1,0,0,0) 이라 빌보드/합성처럼 이 값을 안 쓰는 호출부는 멤버와이즈 초기화가 그대로
        /// 중립(×1)으로 남는다. y/z/w 는 예약.
        var extra: SIMD4<Float> = SIMD4(1, 0, 0, 0)
    }
    /// M(④): MSL `FogU3D`(ParticleShaders.pf3d_fog)와 레이아웃 일치 — Scene3DFrameUniform 의 eye+포그
    /// 4필드를 발췌(파티클은 라이팅/섀도우 유니폼이 불필요해 FrameU 전체 대신 축소 구조체를 쓴다).
    /// C4-(ii): `eye.w` 는 mesh 쪽 FrameU.cameraEye.w 처럼 원래 미사용 패딩(항상 1)이었으나, 이 구조체
    /// (파티클 전용)에 한해 encode3DParticles 가 매 파티클시스템 드로우 직전 overbright(기본 1)로
    /// 덮어써 pf3d_fog 에 전달한다 — mesh FrameU.cameraEye 와는 별개 값(그쪽은 여전히 상시 1, 무관).
    struct Particle3DFogUniform {
        var eye: SIMD4<Float>
        var fogDistanceColor: SIMD4<Float>
        var fogDistanceParams: SIMD4<Float>
        var fogHeightColor: SIMD4<Float>
        var fogHeightParams: SIMD4<Float>
    }
    struct Script3D { let key: String; let engine: TextScriptEngine }

    /// 3D 변환 계층의 한 노드(그룹 or 모델 오브젝트) — per-frame 스크립트 평가로 로컬 변환/가시성 갱신.
    /// id 로 부모 체인 합성(Scene3DMath.worldMatrix). 모델 오브젝트는 MeshRenderable 이 동일 id 로 지오메트리 참조.
    final class Node3D {
        let id: Int
        var parent: Int?
        var baseOrigin, baseAngles, baseScale: SIMD3<Float>
        var baseVisible: Bool
        let order: Int
        var scripts: [Script3D] = []
        var scriptLayerIndex: Int?
        var scriptLayerName = ""
        var propertyAnimations: [String: PropertyAnimation] = [:]
        var scriptProperties: [String: String] = [:]
        var attachment: String?
        var baseTint = SIMD4<Float>(repeating: 1)
        var tint = SIMD4<Float>(repeating: 1)
        // per-frame 현재값(스크립트 없으면 base 고정)
        var origin, angles, scale: SIMD3<Float>
        var visible: Bool
        init(id: Int, parent: Int?, origin: SIMD3<Float>, angles: SIMD3<Float>, scale: SIMD3<Float>, visible: Bool, order: Int) {
            self.id = id; self.parent = parent; self.order = order
            baseOrigin = origin; baseAngles = angles; baseScale = scale; baseVisible = visible
            self.origin = origin; self.angles = angles; self.scale = scale; self.visible = visible
        }
        /// 변환은 매 프레임 base 에서 재계산(스크립트가 일부 성분만 덮어써도 결정적), visible 은 이전값을 이어 평가.
        func evaluateScripts(time: Float) {
            func animated(_ key: String, _ base: SIMD3<Float>) -> SIMD3<Float> {
                guard let animation = propertyAnimations[key] else { return base }
                var value = base
                for component in 0..<3 { value[component] = animation.value(component: component, atTime: time, base: base[component]) }
                return value
            }
            var o = animated("origin", baseOrigin), a = animated("angles", baseAngles), s = animated("scale", baseScale)
            let color = animated("color", SIMD3(baseTint.x, baseTint.y, baseTint.z))
            tint = SIMD4(color, propertyAnimations["alpha"]?.value(component: 0, atTime: time, base: baseTint.w) ?? baseTint.w)
            if let animation = propertyAnimations["visible"] {
                visible = animation.value(component: 0, atTime: time, base: baseVisible ? 1 : 0) >= 0.5
            }
            for sc in scripts {
                sc.engine.setRuntime(Double(time))
                switch sc.key {
                case "origin": if let v = sc.engine.evaluateVec(current: [o.x, o.y, o.z]), v.count >= 3 { o = SIMD3(v[0], v[1], v[2]) }
                // 단위 경계(1/3): angles 만 evaluateAnglesVec(도↔라디안) — origin/scale 은 무단위.
                case "angles": if let v = sc.engine.evaluateAnglesVec(currentRadians: [a.x, a.y, a.z]), v.count >= 3 { a = SIMD3(v[0], v[1], v[2]) }
                case "scale":  if let v = sc.engine.evaluateVec(current: [s.x, s.y, s.z]), v.count >= 3 { s = SIMD3(v[0], v[1], v[2]) }
                case "visible": visible = sc.engine.evaluateBool(current: visible) ?? visible
                case "color": if let value = sc.engine.evaluateVec(current: [tint.x, tint.y, tint.z]), value.count >= 3 { tint = SIMD4(value[0], value[1], value[2], tint.w) }
                case "alpha": if let value = sc.engine.evaluateVec(current: [tint.w])?.first { tint.w = value }
                default: break
                }
            }
            origin = o; angles = a; scale = s
        }
    }

    /// 렌더 가능한 3D 메시(모델) — 변환은 동일 id 의 Node3D 에서.
    /// 스키닝 모델은 model(본+애니) + animIndex(활성 애니, -1=바인드포즈) + boneBuffer(프레임당 갱신) 보유.
    struct MeshRenderable {
        let id: Int
        let meshes: [GPU3DMesh]
        let order: Int
        let name: String
        let model: Model3D?          // 스키닝: 본/애니 소스(정적 모델은 nil)
        let animIndex: Int           // -1 = 정지(바인드 포즈)
        let animRate: Float
        let boneRing: DynamicVertexBuffer?   // 3슬롯 링: skin=world×bindWorld⁻¹, 프레임마다 다음 슬롯에 적재(경합 회피)
        let castShadow: Bool
        var reflected = false
        var animationState: ModelAnimationState? = nil
    }

    /// 3D 씬의 2D 이미지 레이어를 카메라-페이싱 쿼드로(빌보드). 로컬 변환 + 부모 계층 + per-frame 스크립트.
    final class Billboard3D {
        final class TextState {
            let definition: SceneTextLayer
            let fontData: Data?
            var controllerIndex: Int?
            var content: String
            var color: SIMD3<Float>
            var hasContent: Bool
            var distanceRange: Float = 0
            init(definition: SceneTextLayer, fontData: Data?, controllerIndex: Int?,
                 content: String, color: SIMD3<Float>, hasContent: Bool) {
                self.definition = definition; self.fontData = fontData; self.controllerIndex = controllerIndex
                self.content = content; self.color = color; self.hasContent = hasContent
            }
        }
        /// F811: JS `thisScene.layers` descriptor 인덱스(image는 doc.layers, text는 그 뒤 uid).
        /// 빌보드 배열은 로드 실패 레이어를 걸러 인덱스가 어긋나므로 디스크립터 정합 키를 별도 보관한다.
        let layerIndex: Int
        /// E1(⑦): scene.json objects[] id(SceneLayer.id) — encode3D 의 nmap 룩업 키. 0 = 미지정(다른
        /// 오브젝트가 이 빌보드를 parent 로 참조할 수 없음, 무회귀).
        let id: Int
        var texture: MTLTexture
        var size: SIMD2<Float>           // 씬 픽셀 크기(월드 반경 = size×scale×부모스케일)
        /// 포인터 광선 상자 크기. 텍스트는 draw raster와 달리 활성 padding이 양쪽에 붙고,
        /// 이미지는 nil/default로 draw size와 같다.
        var interactionSize: SIMD2<Float>
        var parent: Int?
        let order: Int
        var alphaCutoff: Float = 0
        let additive: Bool                       // 머티리얼 blending=additive → 가산 파이프라인(플레어/글로우)
        let isSolid: Bool                 // 포인터 광선 순회 bit13 — false면 표시돼도 히트 대상 아님
        let depthTest: Bool
        let depthWrite: Bool
        var effects: [EffectGPU]
        var texWidth: Int
        var texHeight: Int
        let isFrameBuffer: Bool
        var baseOrigin: SIMD3<Float>
        var baseScale: SIMD2<Float>
        var baseAngleZ: Float
        var baseTint: SIMD4<Float>
        var baseVisible: Bool
        let lighting: Bool
        let roughness: Float
        let metallic: Float
        let specularTint: SIMD3<Float>
        var scripts: [Script3D] = []
        var textState: TextState?
        var propertyAnimations: [String: PropertyAnimation] = [:]
        var foggy = true
        /// per-frame 정점 재사용(3슬롯 링 — 레이어/파티클/본과 동일 패턴, 매프레임 makeBuffer 방지).
        let scratchQuad = DynamicVertexBuffer()
        // per-frame
        var origin: SIMD3<Float>
        var scale: SIMD2<Float>
        var angleZ: Float
        var tint: SIMD4<Float>
        var visible: Bool
        init(texture: MTLTexture, size: SIMD2<Float>, interactionSize: SIMD2<Float>? = nil,
             parent: Int?, order: Int, additive: Bool,
             isSolid: Bool = true,
             depthTest: Bool, depthWrite: Bool, effects: [EffectGPU], texWidth: Int, texHeight: Int,
             isFrameBuffer: Bool, origin: SIMD3<Float>, scale: SIMD2<Float>, angleZ: Float,
             tint: SIMD4<Float>, visible: Bool, lighting: Bool,
             roughness: Float, metallic: Float, specularTint: SIMD3<Float>, layerIndex: Int = 0, id: Int = 0) {
            self.id = id
            self.texture = texture; self.size = size; self.interactionSize = interactionSize ?? size
            self.parent = parent; self.order = order
            self.additive = additive
            self.isSolid = isSolid
            self.depthTest = depthTest; self.depthWrite = depthWrite; self.effects = effects
            self.texWidth = texWidth; self.texHeight = texHeight; self.isFrameBuffer = isFrameBuffer
            baseOrigin = origin; baseScale = scale; baseAngleZ = angleZ; baseTint = tint; baseVisible = visible
            self.lighting = lighting; self.roughness = roughness; self.metallic = metallic
            self.specularTint = specularTint
            self.origin = origin; self.scale = scale; self.angleZ = angleZ; self.tint = tint; self.visible = visible
            self.layerIndex = layerIndex
        }
        func evaluateScripts(time: Float) {
            var o = baseOrigin, s = baseScale, a = baseAngleZ, t = baseTint
            for (key, animation) in propertyAnimations {
                switch key {
                case "origin": for c in 0..<3 { o[c] = animation.value(component: c, atTime: time, base: o[c]) }
                case "scale": for c in 0..<2 { s[c] = animation.value(component: c, atTime: time, base: s[c]) }
                case "angles": a = animation.value(component: 2, atTime: time, base: a)
                case "color": for c in 0..<3 { t[c] = animation.value(component: c, atTime: time, base: t[c]) }
                case "alpha": t.w = animation.value(component: 0, atTime: time, base: t.w)
                case "visible": visible = animation.value(component: 0, atTime: time, base: baseVisible ? 1 : 0) >= 0.5
                default: break
                }
            }
            for sc in scripts {
                sc.engine.setRuntime(Double(time))
                switch sc.key {
                case "origin": if let v = sc.engine.evaluateVec(current: [o.x, o.y, o.z]), v.count >= 3 { o = SIMD3(v[0], v[1], v[2]) }
                // 단위 경계(1/3): 도↔라디안. 0 은 두 단위에서 같으므로 x/y 더미 성분은 그대로 0.
                case "angles": if let v = sc.engine.evaluateAnglesVec(currentRadians: [0, 0, a]), v.count >= 3 { a = v[2] }
                case "scale":  if let v = sc.engine.evaluateVec(current: [s.x, s.y, 1]), v.count >= 2 { s = SIMD2(v[0], v[1]) }
                case "color":  if let v = sc.engine.evaluateVec(current: [t.x, t.y, t.z]), v.count >= 3 { t = SIMD4(v[0], v[1], v[2], t.w) }
                case "alpha":  if let v = sc.engine.evaluateVec(current: [t.w]), let a = v.first { t.w = a }
                case "visible": visible = sc.engine.evaluateBool(current: visible) ?? visible
                default: break
                }
            }
            origin = o; scale = s; angleZ = a; tint = t
        }
    }

    // ── 3D 씬(메시) 경로 ─────────────────────────────────────────────────────────

    /// One vertex ABI for model parsing, rigid/custom shading and GPU skinning.
    static func packed3DVertices(_ vertices: [Model3D.Vertex], boneCount: Int) -> [Float] {
        let skinned = boneCount > 0
        let maximumBone = UInt32(exactly: max(0, boneCount - 1)) ?? 0
        var packed: [Float] = []
        packed.reserveCapacity(vertices.count * (skinned ? 22 : 14))
        for vertex in vertices {
            packed += [vertex.position.x, vertex.position.y, vertex.position.z,
                       vertex.normal.x, vertex.normal.y, vertex.normal.z,
                       vertex.tangent.x, vertex.tangent.y, vertex.tangent.z, vertex.tangent.w,
                       vertex.uv.x, vertex.uv.y, vertex.uv1.x, vertex.uv1.y]
            if skinned {
                packed += (0..<4).map { Float(bitPattern: min(vertex.boneIndices[$0], maximumBone)) }
                packed += [vertex.weights.x, vertex.weights.y, vertex.weights.z, vertex.weights.w]
            }
        }
        return packed
    }

    func make3DMesh(_ mesh: Model3D.Mesh, package: ScenePackage, device: MTLDevice,
                    boneCount: Int = 0, modelMeshIndex: Int = 0,
                    compositeImageTextures: [Int: String] = [:]) -> GPU3DMesh? {
        guard !mesh.vertices.isEmpty, !mesh.indices.isEmpty else { return nil }
        // 스키닝 메시(v3): pos3+normal3+uv2+boneIdx4+weight4(16f) — GPU 정점 스키닝(mv_skin).
        // 정적 메시: pos3+normal3+uv2(8f). 본 인덱스는 boneCount-1 로 clamp(셰이더 OOB 방지).
        let skinned = mesh.skinned && boneCount > 0
        let packed = Self.packed3DVertices(mesh.vertices, boneCount: skinned ? boneCount : 0)
        guard let vbuf = device.makeBuffer(bytes: packed, length: MemoryLayout<Float>.stride * packed.count),
              let ibuf = mesh.indices.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: $0.count) }),
              let mat = loadMesh3DMaterial(mesh.material, package: package, device: device,
                                           compositeImageTextures: compositeImageTextures)
        else { return nil }
        // F661: 로컬 AABB(정점 min/max) — directional 오소 섀도우의 씬 바운드 피팅 입력.
        // MDL 헤더 AABB(V0017+)와 동치이나 V0016 은 헤더에 없어 정점에서 일괄 산출한다.
        var bMin = SIMD3<Float>(repeating: Float.greatestFiniteMagnitude)
        var bMax = SIMD3<Float>(repeating: -Float.greatestFiniteMagnitude)
        for v in mesh.vertices {
            bMin = simd_min(bMin, v.position)
            bMax = simd_max(bMax, v.position)
        }
        var gpuMesh = GPU3DMesh(vbuf: vbuf, ibuf: ibuf, indexCount: mesh.indices.count,
                                texture: mat.texture, tint: mat.tint,
                                roughness: mat.roughness, metallic: mat.metallic,
                                specularTint: mat.specularTint, alphaCutoff: mat.alphaCutoff,
                                shadowEligible: mat.shadowEligible, unlit: mat.unlit,
                                cullBack: mat.cullBack, additive: mat.additive,
                                depthTest: mat.depthTest, depthWrite: mat.depthWrite, skinned: skinned,
                                rimLighting: mat.rimLighting, shadingGradient: mat.shadingGradient,
                                rimAmount: mat.rimAmount, rimExponent: mat.rimExponent,
                                gradientTexture: mat.gradientTexture, foggy: mat.foggy,
                                boundsMin: bMin, boundsMax: bMax)
        gpuMesh.brightness = mat.brightness
        gpuMesh.vertexFloats = skinned ? 22 : 14
        // H1 Phase 2: 커스텀 머티리얼 셰이더 파이프라인 빌드(실패 시 nil → Mesh3DShaders 폴터).
        // 스키닝 메시는 CPU 프리스킨(8f, prepare3DCustomSkinBuffers)으로 rigid 입력 계약을 맞춘다.
        if mat.customShader != nil {
            gpuMesh.customShader = buildCustomMeshShader(mat, package: package, device: device,
                sourceFormat: mesh.sourceFormat, sourceIsSkinned: skinned, boneCount: boneCount)
            if gpuMesh.customShader?.usesSourceVertices == true, let raw = mesh.sourceVertexData {
                gpuMesh.customVertexBuffer = raw.withUnsafeBytes {
                    guard let base = $0.baseAddress else { return nil }
                    return device.makeBuffer(bytes: base, length: $0.count)
                }
                if gpuMesh.customVertexBuffer == nil { gpuMesh.customShader = nil }
            }
            if skinned && gpuMesh.customShader != nil && gpuMesh.customShader?.usesSourceVertices != true {
                gpuMesh.customSkinRing = DynamicVertexBuffer()
                gpuMesh.modelMeshIndex = modelMeshIndex
            }
        }
        // M3: PBR 노멀맵/마스크 텍스처 로드. normalTextureFormat 은 mf_normal 의 DecompressNormal
        // 포맷 분기(resolveNormalMapFormat). 디코드 실패 시 종전과 동일하게 resolveTexture 의 흰
        // 1×1 폴백으로 되돌아가(파이프라인 선택 :1383 무회귀), 그 경우 포맷 코드는 무의미(기본 0).
        if let normalName = mat.normalTextureName {
            if let n = resolveNormalMapFormat(normalName, package: package, device: device) {
                gpuMesh.normalTexture = n.texture
                gpuMesh.normalTextureFormat = n.formatCode
            } else {
                gpuMesh.normalTexture = resolveTexture(normalName, package: package, device: device)
            }
        }
        if let maskName = mat.maskTextureName {
            gpuMesh.maskTexture = resolveTexture(maskName, package: package, device: device)
        }
        // H4: REFRACT — 노멀맵(textures[1])을 resolveRefractNormal 로 로드(rg88 언팩 플래그 동반).
        // 콤보 꺼짐/노멀맵 부재/로드 실패 시 refract 미적용 → 기존 파이프라인 폴터(무크래시).
        if mat.refract, let normalName = mat.normalTextureName,
           let n = resolveRefractNormal(normalName, package: package, device: device) {
            gpuMesh.refract = true
            gpuMesh.refractAmount = mat.refractAmount
            gpuMesh.refractNormal = n.texture
            gpuMesh.refractRG88 = n.rg88
        }
        // M6(⑥): REFLECTION — 노멀맵/텍스처 로드 불요(기하 노멀만 사용), 콤보 플래그만으로 게이트.
        if mat.reflection {
            gpuMesh.reflection = true
            gpuMesh.reflectivity = mat.reflectivity
        }
        return gpuMesh
    }

    func makeImageBillboard(_ layer: SceneLayer, slot bbLayerIndex: Int, package: ScenePackage,
                            device: MTLDevice, compositeImageTextures: [Int: String]) -> Billboard3D? {
        // 빌보드 텍스처도 2D 와 동일 공유 경로(makeImageTexture): BC 는 네이티브 업로드, 그 외 CPU 폴백.
        let mtl: MTLTexture, texW: Int, texH: Int
        if layer.textureEntryName.isEmpty {
            guard let t = makeTexture(Data([255, 255, 255, 255]), 1, 1, device) else { return nil }
            mtl = t; texW = 1; texH = 1
        } else {
            guard let up: (texture: MTLTexture, width: Int, height: Int) = resolveRequiredAsset(
                [layer.textureEntryName],
                package: package,
                decode: { data in
                    guard let tex = TexImage.parse(data) else { return nil }
                    return makeImageTexture(tex: tex, data: data, device: device)
                }
            ) else {
                return nil
            }
            mtl = up.texture; texW = up.width; texH = up.height
        }
        let effW = layer.isFrameBuffer ? Int(max(1, projW)) : texW
        let effH = layer.isFrameBuffer ? Int(max(1, projH)) : texH
        // Shared builder owns effect visibility, IEffect material writes and diagnostic skip gates.
        let effects = buildEffectChain(layer.effects, package: package, device: device,
                                       texW: effW, texH: effH,
                                       compositeImageTextures: compositeImageTextures,
                                       baseNoInterp: resolveTextureNoInterpolation(layer.textureEntryName, package: package))
        if !effects.isEmpty { hasEffects = true }
        let tint = SIMD4<Float>(layer.color.x * layer.brightness, layer.color.y * layer.brightness,
                                layer.color.z * layer.brightness, layer.alpha)
        // [2026-08-25] 이미지 빌보드만 정본 규약 밖에 있었다.
        //
        // 같은 파일의 메시 경로(:801)는 `if blend == "translucent" || additive { depthWrite = false }`
        // 를 이미 구현하고, 텍스트 빌보드(:576)는 아예 `depthWrite: false` 하드코딩이다. 이미지
        // 빌보드 하나만 저작 `depthwrite` 를 그대로 실어 왔다.
        //
        // 근거는 메시 경로와 **같은 정본 두 항목**이다 —
        // `renderState.authoring.blendingVsDepthwrite`(확정) + `renderState.depthStencil.table`
        // (확정, wallpaper64.exe FUN_140099050 mov-imm 재추출). D3D11 depth-stencil select 는
        // "(머티리얼 depthtest 비트) | (blending 이 translucent/additive 면 1)" 뿐이고,
        // translucent/additive 슬롯(1)은 **항상 DepthWriteMask=ZERO** 다. 즉 저작 depthwrite 는
        // 슬롯 선택에 등장하지 않는다.
        //
        // 증상: `alphaCutoff` 슬롯이 0 이라 완전 투명 텍셀도 뎁스를 채운다 — 반투명 쿼드의
        // 전면이 뒤 콘텐츠를 **사각형으로 도려낸다**(텍스트 빌보드에서 3509243656 id=2054 로
        // 실측된 것과 같은 기전이고, 이미지 레이어라고 다를 이유가 없다).
        //
        // 코퍼스 전수에 `translucent|enabled` 254건 · `additive|enabled` 4건이 실존하는
        // 저작 형태다(전부가 3D 카메라 씬은 아니므로 실제 발현 수는 그보다 적다).
        let bbDepthWrite = (layer.blendMode == "translucent" || layer.blendMode == "additive")
            ? false : layer.depthWrite
        let bb = Billboard3D(texture: mtl, size: SIMD2(layer.size.x, layer.size.y),
                             parent: layer.parent, order: layer.order,
                             additive: layer.blendMode == "additive",
                             isSolid: layer.isSolid,
                             depthTest: layer.depthTest, depthWrite: bbDepthWrite,
                             effects: effects, texWidth: effW, texHeight: effH,
                             isFrameBuffer: layer.isFrameBuffer,
                             origin: SIMD3(layer.origin.x, layer.origin.y, layer.originZ),
                             scale: SIMD2(layer.scale.x, layer.scale.y), angleZ: layer.angleZ,
                             tint: tint,
                             visible: layer.initialVisible,
                             lighting: layer.lighting,
                             roughness: layer.roughness,
                             metallic: layer.metallic,
                             specularTint: SIMD3(layer.specularTint.x, layer.specularTint.y, layer.specularTint.z),
                             layerIndex: bbLayerIndex, id: layer.id)
        bb.alphaCutoff = layer.blendMode == "alphatocoverage" ? 0.5 : 0
        bb.propertyAnimations = layer.animations
        bb.foggy = layer.foggy
        attachScripts(bb, sources: layer.propertyScripts,
                      layerName: layer.name.isEmpty ? nil : layer.name,
                      currentLayerIndex: bbLayerIndex,
                      scriptProps: layer.propertyScriptProps)
        return bb
    }

    func makeTextBillboard(_ t: SceneTextLayer, slot: Int, controllerIndex: Int?,
                           package: ScenePackage, device: MTLDevice,
                           compositeImageTextures: [Int: String]) -> Billboard3D? {
        let content = controllerIndex.map { text3DControllers[$0].last } ?? t.text
        let fontData = quietAssetData(t.font, package: package)
        let color = SIMD3(t.color.x, t.color.y, t.color.z)
        let raster = Self.rasterize3DText(t, content: content, color: color, fontData: fontData)
        let width = raster?.width ?? 1, height = raster?.height ?? 1
        guard let mtl = makeTexture(raster?.distanceField?.rgba ?? raster?.rgba ?? Data([0, 0, 0, 0]), width, height, device) else {
            return nil
        }
        // W-①: depthWrite 는 항상 false — 텍스트 쿼드는 알파 배경이 대부분(글리프만 불투명)인데 depthWrite
        // true 면 사각형 전체가 뎁스를 채워 그 뒤에 그려질 콘텐츠(장면 순서상 더 늦은 order)를 사각형
        // 형태로 가려버린다(실측: 3509243656 id=2054 — 투명 배경 영역이 불투명 검은 사각형으로 보임).
        // depthTest 는 유지(다른 메시/빌보드에 정상적으로 가려지는 건 맞는 동작).
        let rasterSize = raster.map { Self.text3DInkSize(hitSize: $0.hitSize, definition: t) } ?? .zero
        let textEffects = buildEffectChain(t.effects, package: package, device: device,
                                           texW: width, texH: height,
                                           compositeImageTextures: compositeImageTextures)
        let bb = Billboard3D(texture: mtl, size: rasterSize, interactionSize: raster?.hitSize ?? .zero,
                             parent: t.parent, order: t.order, additive: false, isSolid: t.isSolid,
                             depthTest: t.depthTest, depthWrite: false,
                             effects: textEffects, texWidth: width, texHeight: height, isFrameBuffer: false,
                             origin: SIMD3(t.origin.x, t.origin.y, t.originZ), scale: SIMD2(t.scale.x, t.scale.y),
                             angleZ: t.angleZ, tint: SIMD4(t.color.x, t.color.y, t.color.z, t.alpha),
                             visible: t.initialVisible, lighting: false, roughness: 1, metallic: 0,
                             specularTint: SIMD3(1, 1, 1), layerIndex: slot, id: t.id)
        bb.foggy = t.foggy
        bb.textState = Billboard3D.TextState(definition: t, fontData: fontData,
                                            controllerIndex: controllerIndex, content: content,
                                            color: color, hasContent: raster != nil)
        bb.textState?.distanceRange = raster?.distanceField?.range ?? 0
        attachScripts(bb, sources: t.propertyScripts,
                      layerName: t.name.isEmpty ? nil : t.name,
                      currentLayerIndex: slot,
                      scriptProps: t.propertyScriptProps)
        if !textEffects.isEmpty { hasEffects = true }
        return bb
    }

    /// .mdl 로드 → 서브메시별 버퍼/텍스처 → MeshRenderable, 2D 이미지 레이어 → Billboard3D,
    /// 그룹/모델 → Node3D(변환 계층). 프로퍼티 스크립트 엔진은 **씬 order** 로 로드(컨트롤러 top-level
    /// 사이드이펙트가 이를 읽는 스크립트보다 먼저) 후 per-frame 평가. 실패 오브젝트는 스킵+로그.
    func build3D(doc: SceneDocument, package: ScenePackage, device: MTLDevice) {
        guard let lib = try? WapleProfiler.compile(Mesh3DShaders.source, { try device.makeLibrary(source: Mesh3DShaders.source, options: nil) }) else {
            NSLog("%@", "[Waple] 3D: mesh shader compile failed")
            return
        }
        scene3DLights = doc.lights3D
        // `general.lightconfig` — 종류별 슬롯 예산(WE 는 이 값으로 셰이더 배열 길이를 정해 씬마다
        // 새 셰이더를 생성한다: 생성기 0x140169140–0x14016b0d4, 콤보 세터 0x1401a5c40). 우리 배열은
        // 8 고정이라 **줄이는 방향만** 반영한다. 미저작(nil) 씬은 종전 폴백 그대로라 비트동일.
        scene3DLightConfig = doc.lightConfig
        scene3DAmbient = SIMD3(doc.ambientColor.x, doc.ambientColor.y, doc.ambientColor.z)
        scene3DSkylight = SIMD3(doc.skylightColor.x, doc.skylightColor.y, doc.skylightColor.z)
        // F662. The parser already selected the entry and applied project/user/preset bindings.
        let resolvedGeneral = doc.fogBindings
        scene3DFog = Scene3DFog.parse(general: resolvedGeneral)
        scene3DEnvironment = Scene3DEnvironmentRuntime(general: resolvedGeneral) { source, properties in
            self.makeScriptEngine(source, scriptPropsJSON: properties, owner: .scene)
        }
        meshPipelineOver = mesh3DPipeline(lib: lib, vertex: "mv_main", additive: false, device: device)
        meshPipelineAdditive = mesh3DPipeline(lib: lib, vertex: "mv_main", additive: true, device: device)
        meshPipelineSkin = mesh3DPipeline(lib: lib, vertex: "mv_skin", additive: false, device: device)
        meshPipelineSkinAdditive = mesh3DPipeline(lib: lib, vertex: "mv_skin", additive: true, device: device)
        // M3: PBR 노멀맵/마스크 파이프라인(정적 메시 한정 — 스키닝은 탄젠트 부재로 미지원).
        meshPipelineNormal = mesh3DNormalPipeline(lib: lib, vertex: "mv_main", additive: false, device: device)
        meshPipelineNormalAdditive = mesh3DNormalPipeline(lib: lib, vertex: "mv_main", additive: true, device: device)
        // H4: REFRACT 메시 파이프라인(정적 메시 한정 — M3 와 동일 제약).
        meshPipelineRefract = mesh3DRefractPipeline(lib: lib, vertex: "mv_main", additive: false, device: device)
        meshPipelineRefractAdditive = mesh3DRefractPipeline(lib: lib, vertex: "mv_main", additive: true, device: device)
        // M6(⑥): REFLECTION 메시 파이프라인(정적 메시 한정 — M3/H4 와 동일 제약).
        meshPipelineReflect = mesh3DReflectPipeline(lib: lib, vertex: "mv_main", additive: false, device: device)
        meshPipelineReflectAdditive = mesh3DReflectPipeline(lib: lib, vertex: "mv_main", additive: true, device: device)
        shadowPipelineStaticOpaque = shadow3DPipeline(lib: lib, vertex: "sv_main", cutout: false, device: device)
        shadowPipelineStaticCutout = shadow3DPipeline(lib: lib, vertex: "sv_main", cutout: true, device: device)
        shadowPipelineSkinOpaque = shadow3DPipeline(lib: lib, vertex: "sv_skin", cutout: false, device: device)
        shadowPipelineSkinCutout = shadow3DPipeline(lib: lib, vertex: "sv_skin", cutout: true, device: device)
        let shadowDepth = MTLDepthStencilDescriptor()
        shadowDepth.depthCompareFunction = .less
        shadowDepth.isDepthWriteEnabled = true
        pointShadowDepthState = device.makeDepthStencilState(descriptor: shadowDepth)
        guard meshPipelineOver != nil else { return }

        // 카메라 프로퍼티 스크립트(eye/center/up/fov) 로드 — per-frame 재평가로 카메라 애니(젤다 fov 등).
        for key in ["eye", "center", "up", "fov"] {
            guard let src = doc.cameraScripts[key], let e = makeScriptEngine(src, owner: .scene) else { continue }
            cameraScripts.append(Script3D(key: key, engine: e))
        }

        build3DTransformNodes(doc: doc)
        scene3DLightRuntimes = doc.lights3D.enumerated().compactMap { index, light in
            var scripts: [String: TextScriptEngine] = [:]
            for key in Scene3DLightRuntime.keys {
                guard let source = light.propertyScripts[key] else { continue }
                scripts[key] = makeScriptEngine(source, layerName: light.name.isEmpty ? nil : light.name,
                    scriptPropsJSON: light.propertyScriptProps[key], detachedLayer: true)
            }
            guard !light.propertyAnimations.isEmpty || !scripts.isEmpty else { return nil }
            return Scene3DLightRuntime(index: index, authored: light, scripts: scripts)
        }
        // Specialize for authored slots, including lights that can become visible
        // after the pipeline is compiled.
        let potentialLights = doc.lights3D.map { authored in
            var light = authored
            if light.propertyScripts["visible"] != nil || light.propertyAnimations["visible"] != nil {
                light.initialVisible = true
            }
            if light.propertyScripts["radius"] != nil || light.propertyAnimations["radius"] != nil {
                light.radius = max(1, light.radius)
            }
            return light
        }
        let potentialNodes = make3DNodeMap().mapValues {
            Scene3DMath.Node(origin: $0.origin, angles: $0.angles, scale: $0.scale,
                parent: $0.parent, visible: true, localMatrix: $0.localMatrix)
        }
        let eligibleSlots = Scene3DLightKind.allCases.flatMap { kind in
            Scene3DLighting.resolveLights(potentialLights.filter { Scene3DLightKind(type: $0.type) == kind },
                nodes: potentialNodes, config: scene3DLightConfig)
        }
        scene3DShaderLightSlots = Scene3DLighting.shaderLightValues(eligibleSlots).combos

        // ── 메시 지오메트리(모델). 정적 비가시(조상 그룹) 판정은 base 트랜스폼 기준으로 프리컬 — 스크립트로
        //    다시 켜지는 서브트리는 드묾(젤다 link_adult 는 그룹 visible=false 고정). ──
        let compositeImageTextures = doc.layers.reduce(into: [Int: String]()) { acc, layer in
            guard layer.id != 0, !layer.textureEntryName.isEmpty else { return }
            acc[layer.id] = layer.textureEntryName
        }
        var loaded = 0, skipped = 0
        for obj in doc.objects3D {
            guard let model: Model3D = resolveRequiredAsset(
                [obj.model], package: package, decode: { Model3D.parse($0) }
            ) else {
                NSLog("%@", "[Waple] 3D: mdl load failed: \(obj.model)")
                skipped += 1
                continue
            }
            let boneCount = model.bones.count
            var meshes: [GPU3DMesh] = []
            var anySkinned = false
            for (modelMeshIdx, mesh) in model.meshes.enumerated() {
                guard let gpuMesh = make3DMesh(mesh, package: package, device: device,
                                                boneCount: boneCount, modelMeshIndex: modelMeshIdx,
                                                compositeImageTextures: compositeImageTextures) else { continue }
                if gpuMesh.skinned { anySkinned = true }
                meshes.append(gpuMesh)
            }
            guard !meshes.isEmpty else { skipped += 1; continue }
            // 활성 애니(animationlayers) → 인덱스. 스키닝 모델만 bone 버퍼/모델 참조 보유.
            var animIndex = -1
            var boneRing: DynamicVertexBuffer? = nil
            var keepModel: Model3D? = nil
            if anySkinned {
                keepModel = model
                // 단일 공유 버퍼를 매 프레임 memcpy 하면 in-flight GPU 프레임(최대 3장)이 읽는 도중 CPU 가
                // 덮어써 본행렬이 찢긴다. 3슬롯 링(DynamicVertexBuffer)으로 슬롯을 로테이션해 경합을 회피.
                boneRing = DynamicVertexBuffer()
                // WAPLE_3D_BINDPOSE=1 → 애니 무시(skin=항등, 바인드 포즈)
                // — 스키닝 배선 정합 게이트(v2 정적과 비교).
                let bindPoseOnly = Self.debugFlag("WAPLE_3D_BINDPOSE")
                animIndex = (!bindPoseOnly && obj.animation != nil)
                    ? Model3DPose.resolveAnimation(model: model, layerName: obj.animation?.name,
                                                   clipId: obj.animation?.clipId)
                    : -1
            }
            var renderable = MeshRenderable(id: obj.id, meshes: meshes, order: obj.order, name: obj.name,
                                                  model: keepModel, animIndex: animIndex,
                                                  animRate: obj.animation?.rate ?? 1, boneRing: boneRing,
                                                  castShadow: obj.castShadow)
            renderable.reflected = obj.reflected
            if !model.bones.isEmpty { renderable.animationState = make3DAnimationState(model: model, object: obj) }
            meshRenderables.append(renderable)
            loaded += 1
        }

        // ── 빌보드(2D 이미지 레이어). 텍스처 로딩은 2D 경로와 동일(assetData→TexImage→TexDecoder). ──
        var bbLoaded = 0, bbSkipped = 0
        // 감사 V06(F721): ortho 하이브리드는 mount 가 빌보드/3D 텍스트를 전량 폐기하고 2D buildLayers/buildTexts
        // 가 같은 자산·스크립트를 재로드한다 — 이중 빌드(텍스처 디코드/효과 컴파일/스크립트 top-level 2회 실행)라
        // 빌보드/텍스트 빌드를 건 뛴다. 판정은 mount 의 하이브리드 진입 조건(:1098)과 동일하게 둔다
        // (objects3D 부재 씬의 build3D 직접 호출 — 테스트 하네스 — 은 종전대로 빌보드 빌드).
        // 노드/메시 스크립트는 2D 대응물이 없어 종전대로.
        let orthoHybrid = doc.camera3D == nil && !doc.objects3D.isEmpty
        for (bbLayerIndex, layer) in doc.layers.enumerated() where !orthoHybrid {   // bbLayerIndex = JS layers 인덱스(F811)
            guard let bb = makeImageBillboard(layer, slot: bbLayerIndex, package: package, device: device,
                                              compositeImageTextures: compositeImageTextures) else {
                bbSkipped += 1
                continue
            }
            billboards.append(bb)
            billboardDefs.append(layer)   // 록스텝(이벤트 마커 결속 — buildAnimationEventTargets)
            bbLoaded += 1
        }

        // ── per-frame 평가/그리기 순서(씬 order). 평가는 스크립트 보유 노드/빌보드만(이미지 빌보드까지만 —
        // 텍스트 빌보드는 아래 W-① 블록에서 append 되므로 이 시점엔 존재하지 않는다). 원본과 동일 위치
        // (text3DControllers 로드보다 먼저 — 순서를 바꾸면 makeScriptEngine top-level 사이드이펙트가 다른
        // 씬 상태를 보게 될 위험이 있어 원본 상대순서를 그대로 보존한다). ──
        rebuild3DDrawOrders()
        // 3D 씬 text 컨트롤러 로드: 2D buildTexts(shared 통신용 엔진 로드)의 3D 대응. text 스크립트의
        // top-level + update 사이드이펙트(shared.vvv 등)가 3D 지오메트리 스크립트를 구동한다(미실행 시 NaN).
        // controllerOf[uid] = text3DControllers 인덱스(콘텐츠 확정은 프라이밍 이후 — 아래 W-① 참조).
        var controllerOf: [Int: Int] = [:]   // doc.texts 인덱스 → text3DControllers 인덱스
        for (uid, t) in doc.texts.enumerated() where !orthoHybrid {   // 감사 V06: ortho 하이브리드는 미빌드(2D buildTexts 가 담당)
            guard let src = t.script, let e = makeScriptEngine(src, layerName: t.name.isEmpty ? nil : t.name,
                                                               currentLayerIndex: doc.layers.count + uid,
                                                               scriptPropsJSON: t.scriptProps) else { continue }
            // makeScriptEngine 생성 시 top-level 실행(shared 초기화) — update 보유분만 per-frame 재평가 대상.
            if e.hasUpdate {
                controllerOf[uid] = text3DControllers.count
                text3DControllers.append((engine: e, last: t.text))
            }
        }
        // 카메라 스크립트 또는 활성 애니(스키닝) 가 있으면 연속 렌더 필요.
        let hasSkinAnim = meshRenderables.contains { $0.animIndex >= 0 || $0.animationState?.layers.isEmpty == false }
        has3DScripts = !eval3DOrder.isEmpty || !cameraScripts.isEmpty || hasSkinAnim
            || !text3DControllers.isEmpty || scene3DEnvironment?.isDynamic == true || !scene3DLightRuntimes.isEmpty

        // F309: mount 직후 1회 프라이밍 패스. encode3D 는 매 프레임 text3DControllers(:717-722 상당)를
        // eval3DOrder 보다 항상 먼저 평가한다 — 순서를 뒤집으면(eval3DOrder→text) 이번엔 text(배열
        // 후반)→mesh(배열 선두) 역전이 재도입돼(이 선행 평가 자체의 도입 사유) mesh 가 NaN을 물려받는다.
        // 매 프레임 2패스도 기각(누적 스크립트 value.x+=... 가 프레임당 2회 적분되어 속도가 2배로 깨짐).
        // 채택안(w3-architecture 판정): 현행 순서 그대로 build3D 직후 1회 예비 평가. 노드→text 의 유일한
        // 역전이 이 1회로 흡수되어 shared(예: 3470948192 id=56→181→115 체인의 shared.xx/vvv)가 실호출
        // 이전에 정착값을 갖는다 — 첫 캡처/라이브 프레임부터 유한값(라이브의 1프레임 지연은 정상 거동으로
        // 보존, 캡처는 항상 프레시 마운트라 두 프로덕션 호출부 무수정으로 함께 해결).
        // W-①: 이 1회 프라이밍이 text3DControllers[*].last 를 콘텐츠 스크립트의 유일한 evaluate() 호출로
        // 확정한다 — 아래 텍스트 빌보드 블록은 이 결과를 "읽기만" 하고 evaluate() 를 다시 부르지 않는다
        // (재호출 시 누적형 스크립트(value.x+=...)가 이중 적분되어 씬 다른 오브젝트의 shared 분기가
        // 어긋난다 — 실측: 3509243656 에서 이중평가 시 무관 레이어가 조기 가시화되는 회귀 확인·기각).
        // Structural commands need the complete authored draw plan, including text and particles.
        // They are drained at the first draw, before encoding, just as for an orthographic scene.
        evaluate3DScripts(time: 0, consumeCommands: false)

        // ── 3D 씬 텍스트. W-①: 규약 확정 — 코퍼스 실측(3509243656 등)에서 3D 텍스트 오브젝트의
        // origin/scale 은 Vec3(소수 단위, 카메라 eye/center·동일 씬 image 빌보드 origin 과 동일 스케일)로,
        // "screen overlay"(씬 픽셀 0..1920) 가 아니라 image 레이어와 동형의 world placement 가 정본이다
        // (composeTextParentTransforms 도 camera3D!=nil 이면 미실행 — SceneDocument.swift 참조 — 이라
        // origin/scale/angleZ 는 로컬 그대로 부모 체인에 태운다). 그래서 이미지 빌보드와 동일하게
        // 래스터(TextRasterizer, 2D buildTexts 와 동일 경로) → Billboard3D 로 배선한다. 콘텐츠는 위 프라이밍이
        // 이미 확정한 text3DControllers[*].last(스크립트 없으면 t.text 그대로)로 1회만 래스터(동적 재래스터는
        // 후속 과제 — 위치/스케일/가시성은 attachScripts 로 매프레임 애니, 텍스트 '내용' 갱신만 유보).
        // Content controllers are evaluated once in the frame prepass. Rasterization consumes their
        // cached result, so text/layout/color changes never execute a stateful script a second time.
        var textBBLoaded = 0, textBBSkipped = 0
        for (uid, t) in doc.texts.enumerated() where !orthoHybrid {
            guard let bb = makeTextBillboard(t, slot: doc.layers.count + uid, controllerIndex: controllerOf[uid],
                                             package: package, device: device,
                                             compositeImageTextures: compositeImageTextures) else {
                textBBSkipped += 1
                continue
            }
            billboards.append(bb)
            // billboardDefs 는 의도적으로 미추가(SceneLayer internal init — 타 모듈 WapleRender 에서 생성 불가,
            // text 오브젝트엔 대응 SceneLayer 도 없음). SceneRenderer.swift:443 의 이벤트 마커 결속 루프가
            // `where i < billboardDefs.count` 로 가드돼 있어, 이미지 빌보드(선행) 뒤에 붙는 이 텍스트
            // 빌보드들은 그 루프에서 조용히 제외된다(무크래시 — text 는 애초에 puppet 이벤트 대상이 아니라
            // 무영향). billboards.count > billboardDefs.count 는 이 루프에서만 유효한 의도된 불변식 이완.
            textBBLoaded += 1
        }
        if textBBLoaded > 0 || textBBSkipped > 0 {
            // 텍스트 빌보드는 프라이밍 이후 추가되므로 eval3DOrder/draw3DOrder 재계산(스크립트 보유분은
            // encode3D 의 매프레임 evaluate3DScripts 가 그때부터 정상 평가 — 프라이밍 1회만 미적용, 무해
            // — F309 프라이밍 목적은 mesh/node 가 text 콘텐츠발 shared 를 초회부터 보는 것뿐).
            rebuild3DDrawOrders()
            has3DScripts = has3DScripts || !eval3DOrder.isEmpty
            NSLog("%@", "[Waple] 3D scene text: \(textBBLoaded) billboards (\(textBBSkipped) skipped)")
        }

        NSLog("%@", "[Waple] 3D scene: \(loaded) meshes (\(skipped) skipped), \(bbLoaded) billboards (\(bbSkipped) skipped), " +
              "\(nodes3D.count) nodes, \(eval3DOrder.count) scripted, lights=\(doc.lights3D.count)")
    }

    func build3DTransformNodes(doc: SceneDocument) {
        var entries: [(node: Node3D, sources: [String: String])] = []
        for g in doc.nodes3D {
            let node = Node3D(id: g.id, parent: g.parent,
                              origin: SIMD3(g.origin.x, g.origin.y, g.origin.z),
                              angles: SIMD3(g.angles.x, g.angles.y, g.angles.z),
                              scale: SIMD3(g.scale.x, g.scale.y, g.scale.z),
                              visible: g.visible, order: g.order)
            node.propertyAnimations = g.propertyAnimations
            node.scriptProperties = g.propertyScriptProps
            entries.append((node, g.propertyScripts))
        }
        for model in doc.objects3D {
            let node = Node3D(id: model.id, parent: model.parent,
                              origin: SIMD3(model.origin.x, model.origin.y, model.origin.z),
                              angles: SIMD3(model.angles.x, model.angles.y, model.angles.z),
                              scale: SIMD3(model.scale.x, model.scale.y, model.scale.z),
                              visible: model.initialVisible, order: model.order)
            node.scriptLayerName = model.name
            node.baseTint = SIMD4(model.color.x, model.color.y, model.color.z, model.alpha)
            node.tint = node.baseTint
            node.propertyAnimations = model.propertyAnimations
            node.scriptProperties = model.propertyScriptProps
            node.attachment = model.attachment
            entries.append((node, model.propertyScripts))
        }
        // top-level 스크립트가 부모·형제를 읽기 전에 모든 소유자 identity를 등록한다.
        let firstIndex = sceneScript?.appendSceneLayers(entries.map { scriptLayerDescriptor($0.node) })
        for (index, entry) in entries.enumerated() {
            if let firstIndex { entry.node.scriptLayerIndex = firstIndex + index }
            attachScripts(entry.node, sources: entry.sources)
            nodes3D.append(entry.node)
        }
    }

    private func scriptLayerDescriptor(_ node: Node3D) -> SceneScriptLayerDescriptor {
        var descriptor = SceneScriptLayerDescriptor(name: node.scriptLayerName, visible: node.visible, alpha: node.tint.w,
                                   origin: node.origin, scale: node.scale, angles: node.angles,
                                   id: node.id, parentId: node.parent)
        descriptor.color = SIMD3(node.tint.x, node.tint.y, node.tint.z)
        return descriptor
    }

    private static func rasterize3DText(_ text: SceneTextLayer, content: String,
                                        color: SIMD3<Float>, fontData: Data?) -> TextRasterizer.Raster? {
        TextRasterizer.render(text: content, fontData: fontData,
                              systemFontName: (text.font.hasPrefix("systemfont_") || text.font.isEmpty) ? text.font : nil,
                              pointSize: text.pointSize, maxWidth: text.maxWidth, maxRows: text.maxRows,
                              ellipsis: text.overflowEllipsis, justify: text.justify, align: text.horizontalAlign,
                              style: .init(layer: text), tint: color)
    }

    /// Keep the glyph extent separate from the styled bitmap and the native padded hit box.
    private static func text3DInkSize(hitSize: SIMD2<Float>, definition: SceneTextLayer) -> SIMD2<Float> {
        let padding = PointerHit.textHitSize(inkBox: .zero,
            padding: SIMD2(definition.padding.x, definition.padding.y),
            paddingActive: PointerHit.textPaddingActive(hasEffects: !definition.effects.isEmpty,
                opaqueBackground: definition.opaqueBackground, colorBlendMode: definition.colorBlendMode))
        return simd_max(.zero, hitSize - padding)
    }

    /// Reuses the already evaluated controller value; it must never call update/init itself.
    func refresh3DTextTextures(device: MTLDevice) {
        for bb in billboards {
            guard let state = bb.textState else { continue }
            let content = state.controllerIndex.flatMap { index in
                text3DControllers.indices.contains(index) ? text3DControllers[index].last : nil
            } ?? state.content
            let color = SIMD3(bb.tint.x, bb.tint.y, bb.tint.z)
            guard content != state.content || color != state.color else { continue }
            guard let raster = Self.rasterize3DText(state.definition, content: content,
                                                    color: color, fontData: state.fontData) else {
                state.content = content; state.color = color; state.hasContent = false
                bb.size = .zero; bb.interactionSize = .zero
                publish3DTextDescriptor(bb, content: content, color: color)
                continue
            }
            guard let texture = makeTexture(raster.distanceField?.rgba ?? raster.rgba, raster.width, raster.height, device) else { continue }
            state.distanceRange = raster.distanceField?.range ?? 0
            bb.texture = texture; bb.size = Self.text3DInkSize(hitSize: raster.hitSize, definition: state.definition)
            bb.interactionSize = raster.hitSize
            bb.texWidth = raster.width; bb.texHeight = raster.height
            // Effect FBOs are sized from the current destination at encode time. Keep their
            // existing engines/unique stores when content changes instead of rerunning top-level JS.
            state.content = content; state.color = color; state.hasContent = true
            publish3DTextDescriptor(bb, content: content, color: color)
        }
    }

    private func publish3DTextDescriptor(_ bb: Billboard3D, content: String, color: SIMD3<Float>) {
        guard sceneScriptBaseDescriptors.indices.contains(bb.layerIndex) else { return }
        sceneScriptBaseDescriptors[bb.layerIndex].text = content
        sceneScriptBaseDescriptors[bb.layerIndex].size = bb.interactionSize
        sceneScriptBaseDescriptors[bb.layerIndex].color = color
        var descriptor = sceneScriptBaseDescriptors[bb.layerIndex]
        descriptor.visible = bb.visible; descriptor.alpha = bb.tint.w
        descriptor.origin = bb.origin; descriptor.scale = SIMD3(bb.scale.x, bb.scale.y, 1)
        descriptor.angles = SIMD3(0, 0, bb.angleZ)
        sceneScript?.updateSceneLayers([descriptor], startingAt: bb.layerIndex)
    }

    func rebuild3DDrawOrders() {
        var evalItems: [(order: Int, bb: Bool, idx: Int)] = []
        for (i, n) in nodes3D.enumerated() where !n.scripts.isEmpty || !n.propertyAnimations.isEmpty { evalItems.append((n.order, false, i)) }
        for (i, b) in billboards.enumerated() where !b.scripts.isEmpty || !b.propertyAnimations.isEmpty { evalItems.append((b.order, true, i)) }
        // 안정 정렬(order, 삽입순) — authored 순서와 동률의 상대순서를 보존한다.
        eval3DOrder = evalItems.enumerated().sorted { ($0.1.order, $0.0) < ($1.1.order, $1.0) }.map { $0.1 }
        var drawItems: [(order: Int, bb: Bool, idx: Int)] = []
        for (i, m) in meshRenderables.enumerated() { drawItems.append((m.order, false, i)) }
        for (i, b) in billboards.enumerated() { drawItems.append((b.order, true, i)) }
        draw3DOrder = drawItems.enumerated().sorted { ($0.1.order, $0.0) < ($1.1.order, $1.0) }.map { $0.1 }
    }

    /// text 컨트롤러(shared 생산/소비) → eval3DOrder(노드/빌보드 트랜스폼) 순서로 1회 평가. build3D 말미의
    /// 프라이밍 호출과 encode3D 의 매 프레임 호출이 이 구현을 공유한다(F309 — 두 호출부가 갈라지면 프라이밍이
    /// 실호출과 다른 걸 평가해 무의미해진다).
    func evaluate3DScripts(time: Float, consumeCommands: Bool = true) {
        publish3DRuntimeSnapshots()
        if is3D, !particleSystems.isEmpty {
            publishSceneRuntimeSnapshots(time: time)
            evaluateParticleScripts(time: time)
        }
        for i in text3DControllers.indices {
            text3DControllers[i].engine.setRuntime(Double(time))
            if let s = text3DControllers[i].engine.evaluate(current: text3DControllers[i].last) {
                text3DControllers[i].last = s
            }
        }
        for e in eval3DOrder {
            if e.bb {
                let bb = billboards[e.idx]
                bb.evaluateScripts(time: time)
                // F811(S-35 잔여): 3D 빌보드도 라이브 채널에 기록 — 2D encodeLayer/encodeText(F743)와
                // 동일하게 프레임 말 pushLiveSceneLayers 가 JS thisScene.layers 를 제자리 갱신해, 다음
                // 프레임 getLayer()/thisLayer 독해가 스크립트로 움직인 현재값을 본다(궤도 미러 등).
                // 스크립트 보유 빌보드만(eval3DOrder) — 정적 빌보드는 base 디스크립터와 항상 동일.
                liveLayerStates[bb.layerIndex] = ScriptLayerReadBack(
                    visible: bb.visible, alpha: bb.tint.w,
                    origin: bb.origin,
                    scale: SIMD3(bb.scale.x, bb.scale.y, 1),
                    angles: SIMD3(0, 0, bb.angleZ))
            }
            else { nodes3D[e.idx].evaluateScripts(time: time) }
        }
        if let firstIndex = nodes3D.first?.scriptLayerIndex {
            sceneScript?.updateSceneLayers(nodes3D.map(scriptLayerDescriptor), startingAt: firstIndex)
        }
        for renderable in meshRenderables { renderable.animationState?.evaluate(time: time) }
        for light in scene3DLightRuntimes { scene3DLights[light.index] = light.evaluate(time: time) }
        if let environment = scene3DEnvironment { scene3DFog = environment.evaluate(time: time) }
        if consumeCommands {
            consumeSceneRuntimeCommands()
            for bb in billboards where runtimeLayerSlots.contains(bb.layerIndex) {
                applyRuntimeTransform(to: bb)
            }
        }
        if let device { refresh3DTextTextures(device: device) }
        publish3DRuntimeSnapshots()
    }

    /// 카메라 프로퍼티 스크립트를 정확히 한 번 평가하고 exact world-space shake까지 얹는다.
    /// node/text shared script는 `prepareCamera3DFrame`이 먼저 평가하며, encode3D는 이 결과만 소비한다.
    private func applyRuntimeTransform(to bb: Billboard3D) {
        guard let state = readBackScriptLayerState(index: bb.layerIndex) else { return }
        func driven(_ key: String) -> Bool {
            bb.propertyAnimations[key] != nil || bb.scripts.contains { $0.key == key && $0.engine.hasUpdate }
        }
        if !driven("origin"), let position = state.origin { bb.origin = position }
        if !driven("scale"), let scale = state.scale { bb.scale = SIMD2(scale.x, scale.y) }
        if !driven("angles"), let angles = state.angles { bb.angleZ = angles.z }
        if !driven("visible"), let visible = state.visible { bb.visible = visible }
        if !driven("alpha"), let alpha = state.alpha { bb.tint.w = alpha }
    }

    func resolveCamera3DFrame(at time: Float) -> ResolvedCamera3DFrame? {
        guard let cam = camera3D else { return nil }
        var eye = SIMD3<Float>(cam.eye.x, cam.eye.y, cam.eye.z)
        var center = SIMD3<Float>(cam.center.x, cam.center.y, cam.center.z)
        var up = SIMD3<Float>(cam.up.x, cam.up.y, cam.up.z)
        var fov = cam.fov
        if let pose = cameraPathTimeline?.pose(at: time) {
            eye = SIMD3(pose.eye.x, pose.eye.y, pose.eye.z)
            center = SIMD3(pose.center.x, pose.center.y, pose.center.z)
            up = SIMD3(pose.up.x, pose.up.y, pose.up.z)
        }

        for script in cameraScripts {
            script.engine.setRuntime(Double(time))
            switch script.key {
            case "eye":
                if let v = script.engine.evaluateVec(current: [eye.x, eye.y, eye.z]), v.count >= 3 {
                    eye = SIMD3(v[0], v[1], v[2])
                }
            case "center":
                if let v = script.engine.evaluateVec(current: [center.x, center.y, center.z]), v.count >= 3 {
                    center = SIMD3(v[0], v[1], v[2])
                }
            case "up":
                if let v = script.engine.evaluateVec(current: [up.x, up.y, up.z]), v.count >= 3 {
                    up = SIMD3(v[0], v[1], v[2])
                }
            case "fov":
                if let v = script.engine.evaluateVec(current: [fov]), let value = v.first { fov = value }
            default:
                break
            }
        }

        // 퇴화/비유한 스크립트 결과는 종전 encode3D와 같은 base pose 폴백을 쓴다.
        let lookLength = simd_length(center - eye)
        if !lookLength.isFinite || lookLength < 1e-4 {
            eye = SIMD3(cam.eye.x, cam.eye.y, cam.eye.z)
            center = SIMD3(cam.center.x, cam.center.y, cam.center.z)
        }

        if cameraShakeEnabled {
            let delta = SceneCameraMath.shakeDelta(
                time: time, speed: cameraShakeSpeed, amplitude: cameraShakeAmplitude,
                roughness: cameraShakeRoughness, orthographic: false, orthoHeight: 0)
            let worldDelta = SIMD3<Float>(delta.x, delta.y, delta.z)
            eye += worldDelta
            center += worldDelta
        }
        return ResolvedCamera3DFrame(eye: eye, center: center, up: up, fov: fov)
    }

    /// 한 프레임의 shared/object scripts → camera scripts → shake 순서를 한 곳에 고정한다.
    func prepareCamera3DFrame(at time: Float) -> ResolvedCamera3DFrame? {
        evaluate3DScripts(time: time)
        return resolveCamera3DFrame(at: time)
    }

    /// 씬의 camera 의사-오브젝트를 3D 카메라로 승격한다(해당 없으면 nil → 호출부가 scene.camera 유지).
    ///
    /// **왜 필요한가.** `scene.camera`(parseCamera 의 eye/center/up)는 WE 에디터의 **수동/자유 카메라**
    /// 상태이고, 씬이 실제로 그리는 카메라는 objects[] 의 camera 의사-오브젝트다. 종전에는 이 오브젝트의
    /// `angles` 를 아예 파스하지 않아 방향이 소실됐고, 렌더러도 zoom·origin.xy 만 2D 팬/줌으로 소비했다
    /// (그 2D 경로는 ortho 씬 30종이 쓰므로 여기서 건드리지 않는다 — applyCameraObjects 는 그대로다).
    /// 실측(3477054430): 두 카메라가 **21.32 유닛** 떨어져 있고, scene.camera 로 투영하면 달(id=44)이
    /// 광축에서 **55.64°** — fov 42.43 밖, 즉 화면 밖이다. 카메라 오브젝트로 투영하면 25.53° 이고
    /// 화면 좌표 **(82%, 28%)** 로 WE 스크린샷의 (87.5%, 28%) 와 같은 자리다(세로가 정확히 맞아
    /// up/right 규약까지 검산된다). WE 실기 스크린샷 대비 상관은 **−0.001 → 0.753**.
    ///
    /// **게이트 — 왜 "첫 카메라"가 아닌가.** 다중 카메라 씬에서 `cams[0]` 은 추측이고 실제로 틀린다.
    /// 코퍼스 전수(3D 원근 7씬)에서 다중 카메라는 둘뿐이고 둘 다 구조가 같다:
    ///   - `parent != nil` — 3706286085(8개)·3737268876(11개)의 카메라는 **전부** 부모를 가지며 그 부모가
    ///     스크립트로 구동되는 노드다(소닉 추종 `CameraBoneMoveMesh`, 젤다 `Cam Link Root`/
    ///     `Cam Look At Events`). 포즈가 오브젝트가 아니라 부모 체인에 있으므로 오브젝트 값만 쓰면
    ///     카메라가 월드 원점에 놓인다 — 실제로 그렇게 해서 3706286085 가 0.520 → 0.396 으로 나빠졌었다.
    ///   - `visible` 이 유저 프로퍼티 바인딩 — 사용자가 고르는 **대안 카메라**다. 3737268876 은
    ///     `cameratype` 콤보 기본값이 `"0"`(Manual)이라 부모 체인의 조건(`==1`, `==2`)이 전부 거짓 →
    ///     **11개 중 기본 활성이 하나도 없다**. 즉 그 씬에선 scene.camera 가 맞다.
    /// 반대로 단일 카메라 7씬의 카메라는 parent 도 visible 키도 없다. 그래서 게이트는
    /// "부모 없음 + visible 바인딩 없음" 이고, 두 조건 모두 결과에 맞춘 사후 규칙이 아니라 파스 구조와
    /// "부모 체인을 못 푼다" 는 우리 렌더러의 한계에서 나온다. 부모 체인 합성 + 유저 조건 평가 +
    /// 부모 스크립트 per-frame 구동을 갖추기 전에는 그 두 씬을 움직이지 않는 것이 맞다.
    ///
    /// **A/B 실측(WE 워크샵 preview 대비 상관, 8씬 전수)**: 3470948192 −0.210→0.111 · 3477054430
    /// 0.000→0.198 · 3509243656 −0.077→0.062 · 3662790108 −0.043→0.164 (개선 4) ·
    /// 3589454154 0.122→0.119 (중립) · 3706286085·3737268876 게이트 미통과로 무변화 ·
    /// 3354366708 은 ortho 하이브리드(camera3D==nil)라 이 경로를 안 탄다. **악화 0.**
    ///
    /// 방향 규약은 Scene3DMath 와 동일하게 R = Rz·Ry·Rx(라디안 — scene.json 저장 규약이고
    /// 스크립트 경계의 도(度)와 무관하다), 전방 = R·(0,0,−1), 상방 = R·(0,1,0).
    /// nearZ/farZ 는 base(scene.camera)를 그대로 물려받는다 — 카메라 오브젝트에 그 필드가 없다.
    static func camera3DFromObject(_ cams: [SceneCameraObject],
                                   base: SceneCamera3D) -> SceneCamera3D? {
        guard let cam = cams.first(where: { $0.parent == nil && !$0.hasVisibleBinding }) else { return nil }
        let a = SIMD3<Float>(cam.angles.x, cam.angles.y, cam.angles.z)
        let r = Scene3DMath.modelMatrix(origin: .zero, angles: a, scale: SIMD3(repeating: 1))
        let fwd = -SIMD3(r.columns.2.x, r.columns.2.y, r.columns.2.z)
        let up = SIMD3(r.columns.1.x, r.columns.1.y, r.columns.1.z)
        let eye = SIMD3<Float>(cam.origin.x, cam.origin.y, cam.origin.z)
        let ctr = eye + fwd
        return SceneCamera3D(eye: Vec3(x: eye.x, y: eye.y, z: eye.z),
                             center: Vec3(x: ctr.x, y: ctr.y, z: ctr.z),
                             up: Vec3(x: up.x, y: up.y, z: up.z),
                             fov: cam.fov, nearZ: base.nearZ, farZ: base.farZ)
    }

    /// 노드/빌보드에 프로퍼티 스크립트 엔진 부착(씬 공유 컨텍스트 — top-level 사이드이펙트가 로드 시점에 실행).
    func attachScripts(_ n: Node3D, sources: [String: String]) {
        for key in ["visible", "origin", "angles", "scale", "color", "alpha"] {
            guard let src = sources[key],
                  let e = makeScriptEngine(src, currentLayerIndex: n.scriptLayerIndex,
                                           scriptPropsJSON: n.scriptProperties[key]) else { continue }
            n.scripts.append(Script3D(key: key, engine: e))
        }
    }
    func attachScripts(_ b: Billboard3D, sources: [String: String], layerName: String?,
                       currentLayerIndex: Int, scriptProps: [String: String]) {
        for key in ["visible", "origin", "angles", "scale", "color", "alpha"] {
            guard let src = sources[key],
                  let e = makeScriptEngine(src, layerName: layerName,
                                           currentLayerIndex: currentLayerIndex,
                                           scriptPropsJSON: scriptProps[key]) else { continue }
            b.scripts.append(Script3D(key: key, engine: e))
        }
    }

    struct Mesh3DMaterialInfo {
        let texture: MTLTexture
        let tint: SIMD4<Float>
        let roughness: Float
        let metallic: Float
        let specularTint: SIMD3<Float>
        let alphaCutoff: Float
        let shadowEligible: Bool
        let unlit: Bool
        let cullBack: Bool
        let additive: Bool
        let depthTest: Bool
        let depthWrite: Bool
        let rimLighting: Bool
        let shadingGradient: Bool
        let rimAmount: Float
        let rimExponent: Float
        let gradientTexture: MTLTexture?
        let foggy: Bool
        /// H1 Phase 2: 커스텀 머티리얼 셰이더(material passes[0].shader). nil = Mesh3DShaders 고정 경로.
        let customShader: String?
        let customCombos: [String: Int]
        let customConstants: [String: [Float]]
        let customTextures: [String?]
        /// M3: PBR 노멀맵/마스크 텍스처 이름(textures[1]/textures[2]). nil = 미사용.
        let normalTextureName: String?
        let maskTextureName: String?
        /// H4: REFRACT 콤보 + refractAmount(기본 0.05 — 2D SceneDocument:999 와 동일 기본값).
        /// 노멀맵(textures[1])은 normalTextureName 재사용; refract && 노멀맵 로드 성공 시에만 굴절 적용.
        let refract: Bool
        let refractAmount: Float
        /// M6(⑥): REFLECTION 콤보 + g_Reflectivity(기본 1 — generic4.frag:66).
        let reflection: Bool
        let reflectivity: Float
        /// WE g_Brightness — 저작값 그대로(HDR 게이트는 encode3D 소관, Scene3DMaterialValues 주석 참조).
        /// 기본 1(=중립)을 달아 둔 것은 커스텀 셰이더 경로 테스트처럼 이 값과 무관한 호출부가
        /// 멤버와이즈 초기화를 그대로 쓰게 하기 위함이다.
        var brightness: Float = 1
    }

    /// 머티리얼 JSON(passes[0]) → 텍스처/블렌드/컬/뎁스 플래그. 로드 실패 → 흰 텍스처 + 기본 플래그.
    /// 규약: textures[0] = albedo 슬롯(WE generic4.frag g_Texture0) → "materials/<이름>.tex"
    /// (resolveTexture 폴백 포함). null/공백/부재는 흰 1×1 폴백(resolveTexture 내장) — textures[1]
    /// (노멀맵)로 흘러들어가지 않는다(③: 종전 "첫 non-null 문자열" 규약은 슬롯을 무시해 textures[0]=null
    /// 인 재질에서 노멀맵이 알베도로 승격되는 결함이 있었다).
    /// nil = 디바이스 텍스처 생성 실패(흰색 1x1 폴백조차 불가)뿐 — 호출자는 서브메시 스킵.
    func loadMesh3DMaterial(_ path: String, package: ScenePackage, device: MTLDevice,
                            compositeImageTextures: [Int: String] = [:]) -> Mesh3DMaterialInfo? {
        var texName: String? = nil
        var color = SIMD3<Float>(1, 1, 1)
        var alpha: Float = 1
        var cullBack = true
        var additive = false
        var alphaCutoff: Float = 0
        var depthTest = true, depthWrite = true
        var pbr = Scene3DMaterialValues()
        var shadowEligible = true
        var unlit = false
        var rimLighting = false
        var shadingGradient = false
        var foggy = true   // F662: FOG 콤보 기본 1(WE 선언) — 명시 0 만 scene fog 제외(3706286085 sky/boost)
        // H1 Phase 2: 커스텀 머티리얼 셰이더/콤보/상수/텍스처 파스 보존.
        var customShader: String? = nil
        var customCombos: [String: Int] = [:]
        var customConstants: [String: [Float]] = [:]
        var customTextures: [String?] = []
        // M3: PBR 노멀맵/마스크 텍스처 이름(textures[1]/textures[2]).
        var normalTextureName: String? = nil
        var maskTextureName: String? = nil
        // H4: REFRACT 콤보 + refractAmount(노멀맵 없으면 미적용 — build3D 게이트).
        var refract = false
        var refractAmount: Float = 0.05
        // M6(⑥): REFLECTION 콤보(스크린공간 반사) — reflectivity 상수는 pbr(Scene3DMaterialValues) 소관.
        var reflection = false
        func fvec(_ any: Any?) -> [Float]? {
            if let s = any as? String { return s.split(separator: " ").compactMap { Float($0) } }
            if let n = any as? Double { return [Float(n)] }
            if let i = any as? Int { return [Float(i)] }
            if let d = any as? [String: Any] { return fvec(d["value"]) }
            return nil
        }
        if let d = quietAssetData(path, package: package),
           let j = AssetJSON.dictionary(d),
           let p0 = (j["passes"] as? [Any])?.first as? [String: Any] {
            // ③: textures[0] 슬롯만 albedo 후보 — "첫 non-null 문자열"(구규약)이면 textures[0]=null 인
            // 재질(예: {"textures":[null,"foil_silver_normal"]})에서 slot1 노멀맵이 알베도로 승격된다.
            if let firstSlot = (p0["textures"] as? [Any])?.first as? String, !firstSlot.isEmpty {
                texName = firstSlot
            }
            cullBack = (p0["cullmode"] as? String) != "nocull"
            let blend = (p0["blending"] as? String) ?? "normal"
            additive = blend == "additive"
            if blend == "alphatocoverage" { alphaCutoff = 0.5 }  // generic4.frag의 커버리지 중심값
            shadowEligible = blend == "normal" || blend == "alphatocoverage"
            depthTest = (p0["depthtest"] as? String) != "disabled"
            depthWrite = (p0["depthwrite"] as? String) != "disabled"
            // renderState.authoring.blendingVsDepthwrite(확정, spec/engine/render-state.json) +
            // renderState.depthStencil.table(확정, wallpaper64.exe FUN_140099050 mov-imm 재추출):
            // D3D11 depth-stencil select 는 "(머티리얼 depthtest 비트) | (blending 이 translucent/
            // additive 면 1)" 뿐이라 저작 depthwrite 는 슬롯 선택에 아예 등장하지 않는다 — translucent/
            // additive 슬롯(1)은 항상 DepthWriteMask=ZERO 다. 저작값을 그대로 따르면 반투명 대형
            // 평면이 알파와 무관하게 뎁스를 써 뒤 콘텐츠를 가린다.
            //
            // ⚠️ 3470948192 의 성단 소실은 **이것이 아니었다**(2026-08-18 실측). 그 씬의 'uc' 가
            // translucent + depthwrite:enabled 라 유력 기전으로 지목됐지만, 고친 뒤 WE 레퍼런스와
            // 3원 대조해도 성단은 여전히 없다(텍스트 가독성만 개선). 이 수정의 근거는 정본
            // 두 항목이지 그 씬이 아니다 — 성단 소실은 별개 원인으로 계속 열려 있다.
            if blend == "translucent" || additive { depthWrite = false }
            // combos.LIGHTING==0 → unlit(풀브라이트 albedo, generic4.frag:124-125). WE 기본 LIGHTING=1(lit). 키 대소문자 무시(2D SceneDocument:646 규약).
            if let combos = p0["combos"] as? [String: Any] {
                if let v = combos.first(where: { $0.key.lowercased() == "lighting" })?.value {
                    unlit = ((v as? Int) ?? (v as? Double).flatMap { safeInt($0) } ?? 1) == 0
                }
                // F274(폐기 취소 — 실코퍼스 3470948192/3706286085 발화 확정): RIMLIGHTING/SHADINGGRADIENT
                // 콤보 게이트. 둘 다 기본 0(WE 콤보 선언 default:0), require LIGHTING:1 이나 그 요건은
                // generic4.frag 콤보 자체가 강제하므로 여기선 단순 플래그만 뽑는다(unlit 이면 셰이더가
                // 라이팅 루프 전체를 스킵해 자연히 무효과).
                if let v = combos.first(where: { $0.key.lowercased() == "rimlighting" })?.value {
                    rimLighting = ((v as? Int) ?? (v as? Double).flatMap { safeInt($0) } ?? 0) != 0
                }
                if let v = combos.first(where: { $0.key.lowercased() == "shadinggradient" })?.value {
                    shadingGradient = ((v as? Int) ?? (v as? Double).flatMap { safeInt($0) } ?? 0) != 0
                }
                if let v = combos.first(where: { $0.key.lowercased() == "fog" })?.value {
                    foggy = ((v as? Int) ?? (v as? Double).flatMap { safeInt($0) } ?? 1) != 0
                }
                // H4: REFRACT 콤보(2D SceneDocument:1083 과 동일 게이트 — 콤보 1 + textures[1] 노멀맵).
                if let v = combos.first(where: { $0.key.lowercased() == "refract" })?.value {
                    refract = ((v as? Int) ?? (v as? Double).flatMap { safeInt($0) } ?? 0) != 0
                }
                // r2-4.3-shader2 의 짝 인용(`genericparticle.frag:84` → 실제 `:86`,
                // `ParticleShaders.swift` 의 노멀맵 주석)은 **이 레인 소유가 아니라 남겨 뒀다.**
                //
                // M6(⑥): REFLECTION 콤보(WE 기본 0 — generic4.frag 의
                // `[COMBO] {"combo":"REFLECTION","default":0}` 선언. 종전 인용 `:3` 은 한 줄 밀려
                // **FOG(default:1)** 를 가리켰다 — 값이 정반대라 오독을 유발했다. 지금 트리에서
                // REFLECTION 은 `:4`, FOG 가 `:3` 이다).
                if let v = combos.first(where: { $0.key.lowercased() == "reflection" })?.value {
                    reflection = ((v as? Int) ?? (v as? Double).flatMap { safeInt($0) } ?? 0) != 0
                }
            }
            // 셰이더 이름을 같이 넘긴다 — `generic`/`generic2` 는 상수 키(`Rough`/`Metal`)도 기본값(둘 다 0)도
            // PBR 레인(`roughness`/`metallic`, 0.7/0)과 다르고, 스톡 GGX 스페큘러 자체가 그 레인에 없다
            // (Scene3DMaterialValues 주석 참조). 상수 딕셔너리가 아예 없어도 규약은 적용돼야 하므로
            // `if let csv` 밖에서 호출한다.
            pbr = Scene3DMaterialValues.parse(p0["constantshadervalues"] as? [String: Any],
                                              shader: p0["shader"] as? String)
            if let csv = p0["constantshadervalues"] as? [String: Any] {
                // **color 는 소문자가 정본 키다.** generic4.frag 의 `material:` 선언이 전부
                // 소문자이고, 코퍼스 실측으로 두 키를 다 가진 재질 289건(전건 generic4)이
                // 값이 다르며 대문자는 전부 `1 1 1`(기본값)이다 — 저작자가 칠한 값은 소문자에
                // 있다. 실증: 3470948192 의 'sd'(성단) 재질이 `Color:"1 1 1"` / `color:"0 0 0"`
                // 인데 WE 는 검게 그린다(반사만 보이는 블랙홀).
                //
                // ⚠️ **alpha 는 대문자 우선을 유지한다 — 뒤집으면 회귀한다(실측).** 둘을 같이
                // 뒤집었더니 3470948192 배경이 통째로 보라색이 됐다. 원인을 찾았다: 그 씬
                // `材质`(generic2) 재질이 `Alpha={user:"dopplereffect", value:0.02}` / `alpha=1`
                // 이다 — **대문자가 유저 프로퍼티 바인딩(0.02 반투명 베일)이고 소문자는 상수
                // 1(불투명)**이라, 소문자를 읽으면 베일이 불투명해져 배경을 덮는다.
                //
                // 그런데 코퍼스는 반대쪽이 더 많다: 두 키 값이 다른 19건 중 **소문자가 dict 인 것이
                // 7건, 대문자가 dict 인 것은 이 1건뿐**이고 나머지 11건은 둘 다 평문이다.
                // 즉 "대문자가 바인딩" 은 규칙이 아니라 예외다 — 근거 없이 일반화하지 마라.
                // 올바른 해법은 키 대소문자가 아니라 **바인딩(dict) 쪽을 우선하는 것**으로 보이지만
                // 그 규약을 WE 에서 확인하지 못했으므로 지금은 무회귀 쪽을 유지한다.
                if let c = fvec(csv["color"] ?? csv["Color"]), c.count >= 3 { color = SIMD3(c[0], c[1], c[2]) }
                if let a = fvec(csv["Alpha"] ?? csv["alpha"])?.first { alpha = a }
                // H4: g_RefractAmount 상수(2D SceneDocument:1085 와 동일 키 — ui_editor_properties_refract_amount).
                if let r = fvec(csv["ui_editor_properties_refract_amount"])?.first { refractAmount = r }
            }
            // H1 Phase 2: 커스텀 머티리얼 셰이더/콤보/상수/텍스처 파스 보존.
            if let shader = p0["shader"] as? String { customShader = shader }
            if let combos = p0["combos"] as? [String: Any] {
                for (k, v) in combos {
                    if let i = v as? Int { customCombos[k] = i }
                    else if let d = v as? Double, let n = safeInt(d) { customCombos[k] = n }
                }
            }
            if let csv = p0["constantshadervalues"] as? [String: Any] {
                for (k, v) in csv {
                    if let f = fvec(v) { customConstants[k] = f }
                }
            }
            if let texs = p0["textures"] as? [Any] {
                customTextures = texs.map { $0 as? String }
                // M3: textures[1] = 노멀맵, textures[2] = 마스크(roughness/metallic).
                if customTextures.count > 1, customTextures[1] != "_rt_Reflection" { normalTextureName = customTextures[1] }
                if customTextures.count > 2, customTextures[2] != "_rt_Reflection" { maskTextureName = customTextures[2] }
            }
        } else {
            NSLog("%@", "[Waple] 3D: material json missing: \(path)")
        }
        // SHADINGGRADIENT 의 g_Texture4 는 코퍼스 전건이 재질 textures[] 로 오버라이드하지 않고 셰이더
        // 유니폼 기본값("gradient/gradient_toon_smooth")에 상시 의존한다(F274 실측) — 그 고정 자산만 로드.
        let gradientTexture = shadingGradient
            ? resolveTexture("gradient/gradient_toon_smooth", package: package, device: device)
            : nil
        if let name = texName, let id = imageLayerCompositeID(name) {
            texName = compositeImageTextures[id]
            if texName == nil {
                return makeTexture(Data([255, 255, 255, 255]), 1, 1, device).map {
                    Mesh3DMaterialInfo(texture: $0, tint: SIMD4(color.x, color.y, color.z, alpha),
                                       roughness: pbr.roughness, metallic: pbr.metallic,
                                       specularTint: pbr.specularTint,
                                       alphaCutoff: alphaCutoff, shadowEligible: shadowEligible,
                                       unlit: unlit, cullBack: cullBack, additive: additive,
                                       depthTest: depthTest, depthWrite: depthWrite,
                                       rimLighting: rimLighting, shadingGradient: shadingGradient,
                                       rimAmount: pbr.rimAmount, rimExponent: pbr.rimExponent,
                                       gradientTexture: gradientTexture, foggy: foggy,
                                       customShader: customShader, customCombos: customCombos,
                                       customConstants: customConstants, customTextures: customTextures,
                                       normalTextureName: normalTextureName, maskTextureName: maskTextureName,
                                       refract: refract, refractAmount: refractAmount,
                                       reflection: reflection, reflectivity: pbr.reflectivity,
                                       brightness: pbr.brightness)
                }
            }
        }
        guard let tex = resolveTexture(texName, package: package, device: device) else { return nil }
        return Mesh3DMaterialInfo(texture: tex, tint: SIMD4(color.x, color.y, color.z, alpha),
                                  roughness: pbr.roughness, metallic: pbr.metallic,
                                  specularTint: pbr.specularTint,
                                  alphaCutoff: alphaCutoff, shadowEligible: shadowEligible,
                                  unlit: unlit, cullBack: cullBack, additive: additive,
                                  depthTest: depthTest, depthWrite: depthWrite,
                                  rimLighting: rimLighting, shadingGradient: shadingGradient,
                                  rimAmount: pbr.rimAmount, rimExponent: pbr.rimExponent,
                                  gradientTexture: gradientTexture, foggy: foggy,
                                  customShader: customShader, customCombos: customCombos,
                                  customConstants: customConstants, customTextures: customTextures,
                                  normalTextureName: normalTextureName, maskTextureName: maskTextureName,
                                  refract: refract, refractAmount: refractAmount,
                                  reflection: reflection, reflectivity: pbr.reflectivity,
                                  brightness: pbr.brightness)
    }

    private func imageLayerCompositeID(_ name: String) -> Int? {
        guard name.hasPrefix("_rt_imageLayerComposite_") else { return nil }
        let rest = name.dropFirst("_rt_imageLayerComposite_".count)
        let digits = rest.prefix { $0.isNumber }
        return digits.isEmpty ? nil : Int(digits)
    }

    /// 메시 파이프라인(accPixelFormat + depth32Float). 프래그먼트가 premultiplied 출력 → src=one,
    /// over: dst=1-srcAlpha, additive: dst=one(가산). vertex = "mv_main"(정적) | "mv_skin"(GPU 스키닝).
    /// HDR 씬은 acc 가 float(rgba16Float)라 컬러 어태치먼트도 float 로 일치시켜야 한다(불일치=Metal 미정의).
    func mesh3DPipeline(lib: MTLLibrary, vertex: String, additive: Bool, device: MTLDevice,
                        screenSpace: Bool = false) -> MTLRenderPipelineState? {
        let pd = MTLRenderPipelineDescriptor()
        pd.vertexFunction = lib.makeFunction(name: vertex)
        pd.fragmentFunction = lib.makeFunction(name: screenSpace ? "mf_canvas" : "mf_main")
        if !screenSpace { pd.depthAttachmentPixelFormat = .depth32Float }
        let a = pd.colorAttachments[0]!
        a.pixelFormat = accPixelFormat
        a.isBlendingEnabled = true
        a.rgbBlendOperation = .add; a.alphaBlendOperation = .add
        a.sourceRGBBlendFactor = .one; a.sourceAlphaBlendFactor = .one
        a.destinationRGBBlendFactor = additive ? .one : .oneMinusSourceAlpha
        a.destinationAlphaBlendFactor = additive ? .one : .oneMinusSourceAlpha
        return coverage3D.makePipeline(pd, device: device)
    }

    /// M3: PBR 노멀맵/마스크 지원 파이프라인. frag=mf_normal(노멀맵+마스크 샘플).
    /// 노멀맵 texture(3), 마스크 texture(4) — 파이프라인 빌드 시점에 바인딩 인덱스 고정.
    func mesh3DNormalPipeline(lib: MTLLibrary, vertex: String, additive: Bool, device: MTLDevice) -> MTLRenderPipelineState? {
        let pd = MTLRenderPipelineDescriptor()
        pd.vertexFunction = lib.makeFunction(name: vertex)
        pd.fragmentFunction = lib.makeFunction(name: "mf_normal")
        pd.depthAttachmentPixelFormat = .depth32Float
        let a = pd.colorAttachments[0]!
        a.pixelFormat = accPixelFormat
        a.isBlendingEnabled = true
        a.rgbBlendOperation = .add; a.alphaBlendOperation = .add
        a.sourceRGBBlendFactor = .one; a.sourceAlphaBlendFactor = .one
        a.destinationRGBBlendFactor = additive ? .one : .oneMinusSourceAlpha
        a.destinationAlphaBlendFactor = additive ? .one : .oneMinusSourceAlpha
        return coverage3D.makePipeline(pd, device: device)
    }

    /// H4: REFRACT 메시 파이프라인. frag=mf_refract(노멀 오프셋 씬 재샘플·곱) — 정적 메시 한정(M3 와 동일).
    /// 노멀맵 texture(3), 씬 스냅샷 texture(4), refractParams buffer(5). 블렌드는 mesh3DPipeline 과 동치.
    func mesh3DRefractPipeline(lib: MTLLibrary, vertex: String, additive: Bool, device: MTLDevice) -> MTLRenderPipelineState? {
        let pd = MTLRenderPipelineDescriptor()
        pd.vertexFunction = lib.makeFunction(name: vertex)
        pd.fragmentFunction = lib.makeFunction(name: "mf_refract")
        pd.depthAttachmentPixelFormat = .depth32Float
        let a = pd.colorAttachments[0]!
        a.pixelFormat = accPixelFormat
        a.isBlendingEnabled = true
        a.rgbBlendOperation = .add; a.alphaBlendOperation = .add
        a.sourceRGBBlendFactor = .one; a.sourceAlphaBlendFactor = .one
        a.destinationRGBBlendFactor = additive ? .one : .oneMinusSourceAlpha
        a.destinationAlphaBlendFactor = additive ? .one : .oneMinusSourceAlpha
        return coverage3D.makePipeline(pd, device: device)
    }

    /// M6(⑥): REFLECTION 메시 파이프라인. frag=mf_reflect(acc 스냅샷 프레넬 가산) — 정적 메시 한정(M3/H4 와 동일).
    /// 씬 스냅샷 texture(4), reflectParams buffer(5), viewProj buffer(6). 블렌드는 mesh3DPipeline 과 동치.
    func mesh3DReflectPipeline(lib: MTLLibrary, vertex: String, additive: Bool, device: MTLDevice) -> MTLRenderPipelineState? {
        let pd = MTLRenderPipelineDescriptor()
        pd.vertexFunction = lib.makeFunction(name: vertex)
        pd.fragmentFunction = lib.makeFunction(name: "mf_reflect")
        pd.depthAttachmentPixelFormat = .depth32Float
        let a = pd.colorAttachments[0]!
        a.pixelFormat = accPixelFormat
        a.isBlendingEnabled = true
        a.rgbBlendOperation = .add; a.alphaBlendOperation = .add
        a.sourceRGBBlendFactor = .one; a.sourceAlphaBlendFactor = .one
        a.destinationRGBBlendFactor = additive ? .one : .oneMinusSourceAlpha
        a.destinationAlphaBlendFactor = additive ? .one : .oneMinusSourceAlpha
        return coverage3D.makePipeline(pd, device: device)
    }

    /// 3D 파티클 원근 빌보드 파이프라인. 메시 패스와 동일 타깃(accPixelFormat+depth32). frag=pf_main(premult α),
    /// 블렌드는 2D 파티클(particlePipeline)과 동치: additive dst=one / translucent dst=1-srcα.
    func particle3DPipeline(additive: Bool, device: MTLDevice) -> MTLRenderPipelineState? {
        guard let lib = try? WapleProfiler.compile(ParticleShaders.source, { try device.makeLibrary(source: ParticleShaders.source, options: nil) }) else { return nil }
        let pd = MTLRenderPipelineDescriptor()
        pd.vertexFunction = lib.makeFunction(name: "pv3d_main")
        pd.fragmentFunction = lib.makeFunction(name: "pf_main")
        pd.depthAttachmentPixelFormat = .depth32Float
        let a = pd.colorAttachments[0]!
        a.pixelFormat = accPixelFormat
        a.isBlendingEnabled = true
        a.rgbBlendOperation = .add; a.alphaBlendOperation = .add
        a.sourceRGBBlendFactor = .one; a.sourceAlphaBlendFactor = .one
        a.destinationRGBBlendFactor = additive ? .one : .oneMinusSourceAlpha
        a.destinationAlphaBlendFactor = additive ? .one : .oneMinusSourceAlpha
        return coverage3D.makePipeline(pd, device: device)
    }

    /// M(④): 3D 파티클 씬 포그 변형 — particle3DPipeline 과 동형(블렌드/타깃 동일)이나 vert/frag 가
    /// pv3d_fog_main/pf3d_fog(worldPos 전달 + FogU3D 소비). foggy 플래그(GPUParticleSystem.foggy)
    /// 시스템만 이 파이프라인을 타고, 그 외엔 종전 particle3DPipeline 로 폴터(무회귀).
    func particle3DFogPipeline(additive: Bool, device: MTLDevice) -> MTLRenderPipelineState? {
        guard let lib = try? WapleProfiler.compile(ParticleShaders.source, { try device.makeLibrary(source: ParticleShaders.source, options: nil) }) else { return nil }
        let pd = MTLRenderPipelineDescriptor()
        pd.vertexFunction = lib.makeFunction(name: "pv3d_fog_main")
        pd.fragmentFunction = lib.makeFunction(name: "pf3d_fog")
        pd.depthAttachmentPixelFormat = .depth32Float
        let a = pd.colorAttachments[0]!
        a.pixelFormat = accPixelFormat
        a.isBlendingEnabled = true
        a.rgbBlendOperation = .add; a.alphaBlendOperation = .add
        a.sourceRGBBlendFactor = .one; a.sourceAlphaBlendFactor = .one
        a.destinationRGBBlendFactor = additive ? .one : .oneMinusSourceAlpha
        a.destinationAlphaBlendFactor = additive ? .one : .oneMinusSourceAlpha
        return coverage3D.makePipeline(pd, device: device)
    }

    /// G①: WE 빌트인 generic 계열(스톡 팩 shaders/generic{,2,3,4}.vert|frag) 메시 셰이더 화이트리스트.
    /// env WAPLE_BUILTIN_MESH_SHADERS=1 뒤에서만, 이 이름들 한정으로 베이스 에셋 팩 폴백을 허용한다
    /// (b85f8c1 의 "pkg 전용" 정책은 기본값으로 유지 — 과거 2D 회귀(3394601417 주야 토글)와 동일 클래스
    /// 사고 재발 방지). genericimage* 는 2D 레이어 전용 빌트인이라 여기 포함하지 않는다(buildCustomLayerShader
    /// 소관, 무수정). genericparticle*도 파티클 전용이라 제외.
    /// 주의(정책 결정 시 참고): generic/generic2/generic3/generic4.vert 는 전부 a_Normal 을 무조건 참조하는데
    /// GLSLTranslator.swift:1592 의 VIn 은 a_Position/a_TexCoord 만 지원 — 현재로선 이 4개 모두 MSL 컴파일
    /// 단계에서 실패해(안전) 스톡 폴백으로 떨어진다(실측: 3470948192/3589454154 A/B 무변화). 온전한 시각
    /// 개선은 GLSLTranslator 의 attribute 화이트리스트 확장(a_Normal 추가)이 별도로 필요 — 이 웨이브 스코프 밖.
    ///
    /// **[2026-08-21 해소 — 위 "별도로 필요" 는 이번에 들어갔다.]** `GLSLTranslator` 가
    /// `a_Normal`(슬롯 2)을 **참조될 때만** `VIn` 에 싣고 그 사실을 `TranslatedShader.vertexAttributes`
    /// 로 알린다. 아래 `buildCustomMeshShader` 의 정점 디스크립터가 같은 조건에서 `attribute(2)` 를
    /// 꽂는다(법선은 메시 8f 정점의 오프셋 12 에 이미 있다). 즉 위 문단의 "MSL 컴파일 단계에서
    /// 실패" 는 `a_Normal` 한 이름에 대해서는 더 이상 사실이 아니다 —
    /// 다만 이 화이트리스트(env 게이트 `WAPLE_BUILTIN_MESH_SHADERS`)와 **독립**이라, 게이트가 꺼져
    /// 있으면 여기 4개는 여전히 pkg 밖 소스라 이 경로에 들어오지 않는다.
    ///
    /// **저작레인 8건은 `.vert` 파일 8개다**(프로젝트 **6** · `docs/re/shader-uniforms.md` §7.6 표):
    /// `audiophile/{audiophile,grid}.vert` · `demon_core/core.vert` · `dna_fragment/dna.vert` ·
    /// `fantasticcar/{car,grid}.vert` · `ricepod/ricepod.vert` · `techno/technohex.vert`.
    /// 전부 pkg 안 셰이더라 게이트와 무관하게 수혜를 받는다.
    /// **[2026-09-01 정정]** 종전 열거는 프로젝트 이름 **7개**만 적어 놓고 "8건" 이라 했고,
    /// 거기에 `shimmering_particles` 가 섞여 있었다 — 그 프로젝트의 `shaders/particle.vert` 는
    /// attribute 가 `a_Position`/`a_TexCoordVec4`/`a_Color`/`a_TexCoordVec4C1`/`a_TexCoordC2` 뿐이라
    /// **`a_Normal` 을 아예 갖지 않는다**(수혜 대상이 아니다). §7.6 의 정본 목록에도 없다 —
    /// 코드 주석과 정본이 작성 시점(`bdf7a4e4`)부터 어긋나 있었다.
    private static let builtinMeshShaderWhitelist: Set<String> = ["generic", "generic2", "generic3", "generic4"]

    /// G①: 순수 판정 함수(테스트 편의 — env 뮤테이션 없이 화이트리스트/게이트 조합을 직접 검증).
    static func builtinMeshShaderAllowed(_ shaderName: String, gateOn: Bool) -> Bool {
        gateOn && builtinMeshShaderWhitelist.contains(shaderName)
    }

    /// H1 Phase 2: 커스텀 머티리얼 셰이더 파이프라인 빌드. 성공 시 파이프라인, 실패 시 nil(→ Mesh3DShaders 폴터).
    /// 메시 정점(pos3+normal3+uv2, 8f)을 GLSLTranslator VIn(a_Position/a_TexCoord)에 어댑트하는 버텍스 디스크립터.
    /// 스키닝 메시는 CPU 프리스킨(prepare3DCustomSkinBuffers)으로 같은 8f 레이아웃을 맞춘 뒤 이 파이프라인을 탄다
    /// (GLSLTranslator VIn 에 본 attribute/본 유니폼 배열을 꿰는 대수술 대신 최소 충실안 — 셰이더가 스스로
    ///  a_BlendIndices 같은 미지원 attribute 를 선언하면 MSL 컴파일 실패 → 스톡 mv_skin 폴터).
    /// 셰이더 소스(.vert/.frag)는 기본적으로 씬 패키지 안 것만 인정(2D 경로와 동일 규칙 — 베이스 팩의 WE
    /// 빌트인 셰이더까지 이 경로로 빨려 들어오는 것을 차단). include(common.h 등)만 베이스 팩 폴터 허용.
    /// G①: env 게이트 + 화이트리스트(위 builtinMeshShaderWhitelist) 통과 시에만 베이스 팩 자체도 소스로
    /// 허용(quietAssetData — pkg 우선은 그대로, 없을 때만 베이스 폴백). 게이트 OFF/화이트리스트 밖은
    /// 종전과 100% 동일(packageData, pkg 전용) — 기본 경로 비트동일 보장.
    func buildCustomMeshShader(_ mat: Mesh3DMaterialInfo, package: ScenePackage, device: MTLDevice,
                               sourceFormat: UInt32? = nil, sourceIsSkinned: Bool = false,
                               boneCount: Int = 0) -> CustomMeshShader? {
        guard let shaderName = mat.customShader else { return nil }
        let include: (String) -> String? = { header in
            for cand in ["shaders/\(header)", header] {
                if let d = self.quietAssetData(cand, package: package), let s = String(data: d, encoding: .utf8) { return s }
            }
            return BuiltinShaderIncludes.lookup(header)
        }
        let allowBuiltin = Self.builtinMeshShaderAllowed(shaderName, gateOn: Self.debugFlag("WAPLE_BUILTIN_MESH_SHADERS"))
        let sourceLoad: (String) -> Data? = allowBuiltin
            ? { self.quietAssetData($0, package: package) }
            : { self.packageData($0, package: package) }
        guard let vData = sourceLoad("shaders/\(shaderName).vert"),
              let fData = sourceLoad("shaders/\(shaderName).frag"),
              let vert = String(data: vData, encoding: .utf8),
              let frag = String(data: fData, encoding: .utf8) else {
            NSLog("%@", "[Waple] custom mesh shader source missing: \(shaderName)")
            return nil
        }
        // An explicit lowercase override must win over sampler auto-detection as in 2D.
        var combos = GLSLTranslator.uppercasedComboKeys(mat.customCombos)
        let sourceLayout = sourceFormat.flatMap(Model3D.vertexAttributeLayout)
        combos["SKINNING"] = sourceLayout != nil && sourceIsSkinned ? 1 : 0
        combos["BONECOUNT"] = max(1, boneCount)
        combos["HDR"] = sceneIsHDR ? 1 : 0
        for (key, value) in scene3DShaderLightSlots { combos[key] = value }
        for (slot, comboName) in GLSLTranslator.samplerCombos(frag) where combos[comboName] == nil {
            let bound = slot < mat.customTextures.count && mat.customTextures[slot] != nil
            if bound { combos[comboName] = 1 }
        }
        guard let t = GLSLTranslator.translate(vertex: vert, fragment: frag, combos: combos,
                                               include: include, premultiplyOutput: false) else {
            NSLog("%@", "[Waple] custom mesh GLSL translate failed: \(shaderName)")
            return nil
        }
        let lib: MTLLibrary
        do {
            lib = try WapleProfiler.compile(t.msl, { try device.makeLibrary(source: t.msl, options: nil) })
        } catch {
            let first = "\(error)".split(separator: "\n").first(where: { $0.contains("error:") }) ?? ""
            NSLog("%@", "[Waple] custom mesh MSL compile error: \(first)")
            return nil
        }
        let pd = MTLRenderPipelineDescriptor()
        pd.vertexFunction = lib.makeFunction(name: "ev_main")
        pd.fragmentFunction = lib.makeFunction(name: "ef_main")
        let vd = MTLVertexDescriptor()
        // A shader without bone inputs needs the animated CPU buffer, not raw bind-pose vertices.
        let nativeSkinning = t.vertexAttributes.contains("a_BlendIndices")
            || t.vertexAttributes.contains("a_BlendWeights") || t.engineParams.contains { $0.name == "g_Bones" }
        let usesSourceVertices = sourceLayout != nil && (!sourceIsSkinned || nativeSkinning)
        if usesSourceVertices, let layout = sourceLayout {
            for name in t.vertexAttributes {
                guard let shaderAttribute = GLSLTranslator.vertexAttributeWhitelist.first(where: { $0.name == name }) else { return nil }
                let attribute = layout.attributes.first(where: { $0.name == name })
                    ?? (name == "a_Position" ? layout.attributes.first(where: { $0.name == "a_PositionVec4" }) : nil)
                    ?? (name == "a_TexCoord" ? layout.attributes.first(where: { $0.name == "a_TexCoordVec4" }) : nil)
                    ?? (name == "a_TexCoordVec4" ? layout.attributes.first(where: { $0.name == "a_TexCoord" }) : nil)
                guard let attribute else {
                    WapleLog.warn("[Waple] mesh source has no required vertex channel: \(name)")
                    return nil
                }
                let count = name == "a_Position" ? min(3, attribute.components)
                    : name == "a_TexCoord" ? min(2, attribute.components) : attribute.components
                let formats: [MTLVertexFormat] = attribute.isInteger
                    ? [.uint, .uint2, .uint3, .uint4] : [.float, .float2, .float3, .float4]
                guard (1...4).contains(count) else { return nil }
                vd.attributes[shaderAttribute.slot].format = formats[count - 1]
                vd.attributes[shaderAttribute.slot].offset = attribute.offset
                vd.attributes[shaderAttribute.slot].bufferIndex = 4
            }
            vd.layouts[4].stride = layout.stride
        } else {
            let supported = Set(["a_Position", "a_TexCoord", "a_TexCoordVec4", "a_Normal", "a_Tangent4"])
            guard t.vertexAttributes.allSatisfy(supported.contains) else { return nil }
            vd.attributes[0].format = .float3; vd.attributes[0].offset = 0; vd.attributes[0].bufferIndex = 4
            vd.attributes[1].format = t.vertexAttributes.contains("a_TexCoordVec4") ? .float4 : .float2
            vd.attributes[1].offset = 40; vd.attributes[1].bufferIndex = 4
            if t.vertexAttributes.contains("a_Normal") {
                vd.attributes[2].format = .float3; vd.attributes[2].offset = 12; vd.attributes[2].bufferIndex = 4
            }
            if t.vertexAttributes.contains("a_Tangent4") {
                vd.attributes[3].format = .float4; vd.attributes[3].offset = 24; vd.attributes[3].bufferIndex = 4
            }
            vd.layouts[4].stride = 56
        }
        pd.vertexDescriptor = vd
        pd.depthAttachmentPixelFormat = .depth32Float
        let a = pd.colorAttachments[0]!
        a.pixelFormat = accPixelFormat
        a.isBlendingEnabled = true
        a.rgbBlendOperation = .add; a.alphaBlendOperation = .add
        a.sourceRGBBlendFactor = .one; a.sourceAlphaBlendFactor = .one
        a.destinationRGBBlendFactor = mat.additive ? .one : .oneMinusSourceAlpha
        a.destinationAlphaBlendFactor = mat.additive ? .one : .oneMinusSourceAlpha
        guard let pipe = coverage3D.makePipeline(pd, device: device) else {
            return nil
        }
        // P⑥: 머티리얼 상수(constantshadervalues) → buffer(0) 슬롯 값. 2D buildCustomLayerShader 와 동형
        // (t.materialParams 는 GLSL 유니폼 선언 순서 — sceneKey 로 mat.customConstants 조회, 없으면 셰이더
        // 기본값). 스크립트(.scripted) 는 3D 머티리얼 파서가 애초에 뽑지 않아(loadMesh3DMaterial 스코프
        // 밖) 대상 없음 — 2D 와 달리 per-frame 재평가는 미지원(정적 상수만).
        let material = packedMaterial(t.materialParams) { parameter in
            mat.customConstants[parameter.sceneKey] ?? parameter.defaultValue
        }
        let lw = Float(max(1, mat.texture.width)), lh = Float(max(1, mat.texture.height))
        var texRes = [SIMD4<Float>](repeating: SIMD4(lw, lh, lw, lh), count: 10)
        var texWrap = [Float](repeating: 0, count: 10)
        var texFilter = [Float](repeating: 0, count: 10)
        texRes[0] = SIMD4(lw, lh, lw, lh)
        // **[2026-09-01 r4-43]** 알베도는 **슬롯 0 전용**이다. 종전 `first { $0 != nil }`(첫 non-null)
        // 은 슬롯을 무시해 `{"textures":[null,"foil_silver_normal"]}` 같은 재질에서 슬롯 1 노멀맵의
        // 이름이 슬롯 0 의 `clampuvs`/`nointerpolation` 판정에 쓰였다 — `loadMesh3DMaterial` 이
        // 이미 같은 결함으로 지목·수정한(③) 구규약이 이 자리에만 남아 있었다.
        // 아래 aux 루프가 `mat.customTextures[slot]` 로 슬롯 인덱싱하는 것과도 이제 동형이다.
        let albedoName: String? = mat.customTextures.first ?? nil
        texWrap[0] = resolveTextureClampUVs(albedoName, package: package) ? 1 : 0
        texFilter[0] = resolveTextureNoInterpolation(albedoName, package: package) ? 1 : 0
        var aux: [(slot: Int, tex: MTLTexture)] = []
        var reflectionSlots = [Int]()
        for slot in t.textureSlots where slot > 0 && slot < 128 {
            let name = (slot < mat.customTextures.count ? mat.customTextures[slot] : nil) ?? t.textureDefaults[slot]
            if name == "_rt_Reflection" {
                reflectionSlots.append(slot)
                continue
            }
            if let tex = resolveTexture(name, package: package, device: device) {
                aux.append((slot, tex))
                if slot < 10 {
                    let w = Float(max(1, tex.width)), h = Float(max(1, tex.height))
                    texRes[slot] = SIMD4(w, h, w, h)
                    texWrap[slot] = resolveTextureClampUVs(name, package: package) ? 1 : 0
                    texFilter[slot] = resolveTextureNoInterpolation(name, package: package) ? 1 : 0
                }
            }
        }
        if t.usesAudio { hasAudio = true }
        if t.usesTime || t.usesAudio { hasAnimations = true }
        return CustomMeshShader(pipeline: pipe, material: material, aux: aux,
                                texRes: texRes, texWrap: texWrap, texFilter: texFilter,
                                materialParams: t.materialParams, engineParams: t.engineParams,
                                vertexTextureSlots: t.vertexTextureSlots, reflectionSlots: reflectionSlots,
                                usesSourceVertices: usesSourceVertices)
    }

    func shadow3DPipeline(lib: MTLLibrary, vertex: String, cutout: Bool,
                         device: MTLDevice) -> MTLRenderPipelineState? {
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = lib.makeFunction(name: vertex)
        descriptor.fragmentFunction = cutout ? lib.makeFunction(name: "sf_cutout") : nil
        descriptor.depthAttachmentPixelFormat = .depth32Float
        return try? WapleProfiler.pipe { try device.makeRenderPipelineState(descriptor: descriptor) }
    }

    func meshDepthState(test: Bool, write: Bool, device: MTLDevice) -> MTLDepthStencilState? {
        let key = "\(test)-\(write)"
        if let s = meshDepthStates[key] { return s }
        let d = MTLDepthStencilDescriptor()
        d.depthCompareFunction = test ? .less : .always
        d.isDepthWriteEnabled = write
        guard let s = device.makeDepthStencilState(descriptor: d) else { return nil }
        meshDepthStates[key] = s
        return s
    }

    /// 뎁스 텍스처(크기별 캐시). 메시 패스 전용 — 컬러 풀(pooledOffscreen)과 분리.
    ///
    /// **W-17 단계 1: `.shaderRead` 를 함께 준다.** 볼류메트릭(갓레이) 패스가 이 텍스처를
    /// `depth2d<float>` 로 읽어 레이마치 출구를 지오메트리에서 자른다(WE `volumetricsfront.frag:64,71`
    /// `backDepth = min(backDepth, limitDepth)`). 종전엔 `usage = [.renderTarget]` 뿐이라
    /// 샘플 자체가 불가능했고 샤프트가 오브젝트를 통과했다.
    ///
    /// 사용 플래그는 **무조건** 준다(볼류메트릭 씬 여부와 무관). 프레임마다 바뀌면 텍스처를
    /// 다시 만들어야 하는데, 이 캐시의 키는 크기뿐이라 플래그 변화를 표현할 수 없다 —
    /// 조건부로 만들면 "먼저 만들어진 쪽" 이 이기는 조용한 버그가 된다. 실제 비용은
    /// `.store` 쪽이고 그건 아래 `needsDepthStore` 가 볼류메트릭 씬에서만 켠다.
    func pooledDepth(_ w: Int, _ h: Int, _ device: MTLDevice) -> MTLTexture? {
        let key = "\(max(w, 1))x\(max(h, 1))"
        if let t = depthTextures[key] { return t }
        // 크기 변경(리사이즈/캡처) 시 이전 크기 evict — 뎁스 내용은 프레임 간 지속되지 않고
        // (매 패스 loadAction .clear), 한 시점엔 한 타깃 크기만 쓴다.
        depthTextures.removeAll()
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float,
                                                         width: max(w, 1), height: max(h, 1), mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .private
        guard let t = device.makeTexture(descriptor: d) else { return nil }
        depthTextures[key] = t
        return t
    }

    /// point 하나당 native 2×3 face atlas 한 slice. drawable 크기와 무관하게 씬 동안 유지한다.
    func pointShadowTexture(sliceCount: Int, device: MTLDevice) -> MTLTexture? {
        guard sliceCount > 0 else { return nil }
        if pointShadowAtlasSlices == sliceCount, let pointShadowAtlas { return pointShadowAtlas }
        let descriptor = MTLTextureDescriptor()
        descriptor.textureType = .type2DArray
        descriptor.pixelFormat = .depth32Float
        descriptor.width = PointShadowMath.faceResolution * PointShadowMath.atlasColumns
        descriptor.height = PointShadowMath.faceResolution * PointShadowMath.atlasRows
        descriptor.arrayLength = sliceCount
        descriptor.mipmapLevelCount = 1
        descriptor.sampleCount = 1
        descriptor.storageMode = .private
        descriptor.usage = [.renderTarget, .shaderRead]
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            pointShadowAtlas = nil; pointShadowAtlasSlices = 0
            return nil
        }
        pointShadowAtlas = texture
        pointShadowAtlasSlices = sliceCount
        return texture
    }

    /// 스키닝 본 버퍼를 그림자 6면/메인 패스가 공유하도록 프레임당 정확히 한 번 적재한다.
    func prepare3DSkinBuffers(time: Float, device: MTLDevice) -> [Int: MTLBuffer] {
        // 감사 V06: 같은 time 의 재호출은 직전 결과 재사용(ortho 하이브리드는 drawPlan 인터리브로
        // runOrtho3DMeshes 가 프레임당 2+회 호출 — 호출마다 3슬롯 링을 전진시키면 GPU in-flight 슬롯 덮어씀).
        if let memo = skinBuffersFrameMemo, memo.time == time { return memo.buffers }
        var result: [Int: MTLBuffer] = [:]
        for (index, renderable) in meshRenderables.enumerated() {
            guard let model = renderable.model, let ring = renderable.boneRing, !model.bones.isEmpty else { continue }
            let matrices = renderable.animationState?.skinMatrices ?? Model3DPose.skinMatrices(
                model: model, animation: renderable.animIndex, time: time, rate: renderable.animRate)
            guard !matrices.isEmpty, let buffer = ring.load(matrices, device: device) else { continue }
            result[index] = buffer
        }
        skinBuffersFrameMemo = (time, result)
        return result
    }

    /// 커스텀 셰이더 스키닝 메시용 CPU 프리스킨 8f 정점 버퍼 — prepare3DSkinBuffers 와 같은 프레임 메모 규약
    /// (skin 행렬은 (model, anim, time, rate) 순수 함수라 같은 time 재호출은 재사용; ortho 하이브리드 다중 호출 대비).
    /// 반환: meshRenderables 인덱스 → meshes 인덱스 → 프리스킨 정점 버퍼. 실패 메시는 누락 → 스톡 GPU 스키닝 폴터.
    func prepare3DCustomSkinBuffers(time: Float, device: MTLDevice) -> [Int: [Int: MTLBuffer]] {
        if let memo = customSkinFrameMemo, memo.time == time { return memo.buffers }
        var result: [Int: [Int: MTLBuffer]] = [:]
        for (index, renderable) in meshRenderables.enumerated() {
            guard let model = renderable.model else { continue }
            var matrices: [simd_float4x4]? = nil
            for (mi, mesh) in renderable.meshes.enumerated() {
                guard let ring = mesh.customSkinRing,
                      mesh.modelMeshIndex >= 0, mesh.modelMeshIndex < model.meshes.count else { continue }
                if matrices == nil {
                    let m = renderable.animationState?.skinMatrices ?? Model3DPose.skinMatrices(
                        model: model, animation: renderable.animIndex, time: time, rate: renderable.animRate)
                    guard !m.isEmpty else { break }
                    matrices = m
                }
                guard let m = matrices else { break }
                let packed = Model3DPose.cpuSkinnedPacked(mesh: model.meshes[mesh.modelMeshIndex], matrices: m,
                                                            includeTangents: true, includeUV1: true)
                guard let buffer = ring.load(packed, device: device) else { continue }
                result[index, default: [:]][mi] = buffer
            }
        }
        customSkinFrameMemo = (time, result)
        return result
    }

    /// Both 3D projection modes use the translated shader's vertex and uniform ABI.
    private func surfaceUniform(_ mesh: GPU3DMesh, modelID: Int, world: simd_float4x4,
                                viewProjection: simd_float4x4, multisample: Bool) -> MeshUniform {
        let fog: Float = scene3DFog.enabled && mesh.foggy ? (mesh.additive ? 2 : 1) : 0
        var uniform = MeshUniform(
            mvp: viewProjection * world, model: world, normalMatrix: Scene3DMath.normalMatrix4x4(world),
            tint: mesh.tint * model3DTint(for: modelID),
            material: SIMD4(mesh.roughness, mesh.metallic, mesh.alphaCutoff, mesh.unlit ? 0 : 1),
            specularTint: SIMD4(mesh.specularTint.x, mesh.specularTint.y, mesh.specularTint.z, fog),
            rim: SIMD4(mesh.rimAmount, mesh.rimExponent, mesh.rimLighting ? 1 : 0, mesh.shadingGradient ? 1 : 0))
        uniform.extra = SIMD4(sceneIsHDR ? mesh.brightness : 1, Float(mesh.vertexFloats), 0, multisample ? 1 : 0)
        return uniform
    }

    private func drawStockMesh(_ mesh: GPU3DMesh, uniform u: MeshUniform, bones boneBuf: MTLBuffer?,
                               over: MTLRenderPipelineState, multisample: Bool, into enc: MTLRenderCommandEncoder) {
        let device = enc.device
        let useSkin = mesh.skinned && boneBuf != nil
        let pipe: MTLRenderPipelineState
        if (mesh.normalTexture != nil || mesh.maskTexture != nil), !useSkin,
                  let normalPipe = mesh.additive ? meshPipelineNormalAdditive : meshPipelineNormal {
            // M3: PBR 노멀맵/마스크 파이프라인(정적 메시 한정).
            pipe = normalPipe
        } else if useSkin {
            // F541(F-73): 스킨 파이프라인 nil 시 8f 셰이더(over/mv_main)로 16f 패킹 메시를
            // 오렌더해 지오메트리 붕괴 — :937 주석과 같은 스킵으로 통일(skinAdditive→skin 폴백은
            // 동일 16f 셰이더라 유지, over 폴백만 제거).
            let skinPipe = mesh.additive ? (meshPipelineSkinAdditive ?? meshPipelineSkin) : meshPipelineSkin
            guard let p = skinPipe else { return }
            pipe = p
        }
        else { pipe = mesh.additive ? (meshPipelineAdditive ?? over) : over }
        enc.setRenderPipelineState(multisample ? coverage3D.pipeline(pipe, covered: mesh.alphaCutoff > 0) : pipe)
        if let ds = meshDepthState(test: mesh.depthTest, write: mesh.depthWrite, device: device) {
            enc.setDepthStencilState(ds)
        }
        enc.setCullMode(mesh.cullBack ? .back : .none)
        enc.setVertexBuffer(mesh.vbuf, offset: 0, index: 0)
        var bu = u
        enc.setVertexBytes(&bu, length: MemoryLayout<MeshUniform>.stride, index: 1)
        if useSkin, let boneBuf { enc.setVertexBuffer(boneBuf, offset: 0, index: 2) }
        enc.setFragmentBytes(&bu, length: MemoryLayout<MeshUniform>.stride, index: 1)
        enc.setFragmentTexture(mesh.texture, index: 0)
        // gradientTex 는 mf_main 이 항상 선언하는 인자 — shadingGradient 가 꺼져 있으면 절대
        // 샘플되지 않으므로(u.rim.w==0) 자기 텍스처를 채워 넣어 바인딩 부재를 피한다.
        enc.setFragmentTexture(mesh.gradientTexture ?? mesh.texture, index: 2)
        // M3/M①: PBR 노멀맵/마스크 텍스처 바인딩(mf_normal 전용 슬롯). 미보유 시 자기
        // 알베도로 슬롯을 채우고(미바인딩 회피, gradientTex 선례와 동일), 소비 여부는 셰이더가
        // normalParams.z(hasNormal)/y(hasMask) 플래그로만 게이트 — mask.r>0 값 기반 오폴백 제거.
        if pipe === meshPipelineNormal || pipe === meshPipelineNormalAdditive {
            enc.setFragmentTexture(mesh.normalTexture ?? mesh.texture, index: 3)
            enc.setFragmentTexture(mesh.maskTexture ?? mesh.texture, index: 4)
            var normalParams = SIMD4<Float>(mesh.normalTextureFormat,
                                            mesh.maskTexture != nil ? 1 : 0,
                                            mesh.normalTexture != nil ? 1 : 0, 0)
            enc.setFragmentBytes(&normalParams, length: MemoryLayout<SIMD4<Float>>.stride, index: 5)
        }
        enc.drawIndexedPrimitives(type: .triangle, indexCount: mesh.indexCount,
                                  indexType: .uint32, indexBuffer: mesh.ibuf, indexBufferOffset: 0)
    }

    func drawCustomMesh(_ mesh: GPU3DMesh, uniform: MeshUniform, customSkin: MTLBuffer?,
                        boneBuffer: MTLBuffer?, boneCount: Int, time: Float, view: simd_float4x4,
                        projection: simd_float4x4, eye: SIMD3<Float>, lights: [Scene3DResolvedLight],
                        shadowTexture: MTLTexture?, reflection: MTLTexture? = nil, reflectionPass: Bool = false,
                        into encoder: MTLRenderCommandEncoder) -> Bool {
        guard let custom = mesh.customShader, custom.reflectionSlots.isEmpty || reflection != nil else { return false }
        let vertices: MTLBuffer
        if custom.usesSourceVertices {
            guard let source = mesh.customVertexBuffer else { return false }
            vertices = source
        } else if mesh.skinned {
            guard let customSkin else { return false }
            vertices = customSkin
        } else {
            vertices = mesh.vbuf
        }
        guard bindUniformSlots(custom.material, to: encoder, index: 0) else { return false }
        if !custom.engineParams.isEmpty {
            let bones: [simd_float4x4]
            if custom.engineParams.contains(where: { $0.name == "g_Bones" }),
               let boneBuffer, boneCount > 0 {
                let data = boneBuffer.contents().assumingMemoryBound(to: simd_float4x4.self)
                bones = Array(UnsafeBufferPointer(start: data, count: boneCount))
            } else { bones = [] }
            let values = shader3DEngineValues(model: uniform.model, view: view,
                projection: projection, eye: eye, lights: lights, bones: bones)
            guard bindEngineParameters(custom.engineParams, to: encoder, overrides: values) else { return false }
        }
        encoder.setRenderPipelineState(reflectionPass ? custom.pipeline
            : coverage3D.pipeline(custom.pipeline, covered: mesh.alphaCutoff > 0))
        if let state = meshDepthState(test: mesh.depthTest, write: mesh.depthWrite, device: encoder.device) {
            encoder.setDepthStencilState(state)
        }
        encoder.setCullMode(mesh.cullBack ? .back : .none)
        encoder.setVertexBuffer(vertices, offset: 0, index: 4)
        var resolutions = custom.texRes
        if let reflection {
            for slot in custom.reflectionSlots {
                encoder.setFragmentTexture(reflection, index: slot)
                if custom.vertexTextureSlots.contains(slot) { encoder.setVertexTexture(reflection, index: slot) }
                if resolutions.indices.contains(slot) {
                    let w = Float(reflection.width), h = Float(reflection.height)
                    resolutions[slot] = SIMD4(w, h, w, h)
                }
            }
        }
        let engine = engineUniform(time: time, texRes: resolutions, texWrap: custom.texWrap,
            texFilter: custom.texFilter, layerTint: uniform.tint,
            targetRes: custom.texRes.first ?? SIMD4(1, 1, 1, 1), mvp: uniform.mvp)
        engine.withUnsafeBytes {
            encoder.setVertexBytes($0.baseAddress!, length: $0.count, index: 1)
            encoder.setFragmentBytes($0.baseAddress!, length: $0.count, index: 1)
        }
        encoder.setFragmentTexture(mesh.texture, index: 0)
        if custom.vertexTextureSlots.contains(0) { encoder.setVertexTexture(mesh.texture, index: 0) }
        for (slot, texture) in custom.aux {
            encoder.setFragmentTexture(texture, index: slot)
            if custom.vertexTextureSlots.contains(slot) { encoder.setVertexTexture(texture, index: slot) }
        }
        encoder.drawIndexedPrimitives(type: .triangle, indexCount: mesh.indexCount,
            indexType: .uint32, indexBuffer: mesh.ibuf, indexBufferOffset: 0)
        // Slot 1 can be a translated texture or the stock shadow atlas.
        encoder.setFragmentTexture(shadowTexture, index: 1)
        return true
    }

    /// `castShadow` point 의 6면을 2×3 viewport에, directional(F661)은 단일 오소를 슬라이스 전체에,
    /// F780 CSM directional 은 캐스케이드 3장을 셀 0..2 에 렌더한다.
    /// 실패 시 해당 프레임 shadow metadata를 끈다.
    func encodePointShadows(resolvedLights: [Scene3DResolvedLight],
                            lights: inout [Scene3DLightUniform],
                            nodes: [Int: Scene3DMath.Node],
                            skinBuffers: [Int: MTLBuffer],
                            commandBuffer: MTLCommandBuffer,
                            device: MTLDevice,
                            camera: DirectionalShadowMath.ShadowCamera) -> (texture: MTLTexture?, matrices: [simd_float4x4]) {
        var matrices = [simd_float4x4](repeating: matrix_identity_float4x4,
                                       count: Scene3DLighting.maximumLights * 6)
        let sliceCount = Scene3DLighting.shadowSliceCount(lights)
        guard sliceCount > 0 else { return (nil, matrices) }

        func disableShadows() {
            // slice/VP(x/y)만 끈다 — kind/cone(z/w)·axis 는 directional/spot 셰이딩에 필요.
            for index in lights.indices { lights[index].shadow.x = -1; lights[index].shadow.y = -1 }
        }
        guard let atlas = pointShadowTexture(sliceCount: sliceCount, device: device),
              let depthState = pointShadowDepthState,
              shadowPipelineStaticOpaque != nil,
              shadowPipelineStaticCutout != nil,
              shadowPipelineSkinOpaque != nil,
              shadowPipelineSkinCutout != nil else {
            disableShadows()
            return (nil, matrices)
        }

        // F661: directional 오소 피팅용 씬 월드 AABB — 첫 directional 캐스터에서 1회 계산(lazy).
        // 캐스터만 재면 리시버가 상자 밖으로 빠져 섀도우가 걸리지 않는다(광자는 캐스터를 먼저 때리고
        // 리시버에 도달 — 상자는 수신 영역 전체를 덮어야 함). 모든 가시 메시(캐스터+리시버)를 포함.
        var worldBoundsCache: (min: SIMD3<Float>, max: SIMD3<Float>)?? = nil
        func sceneShadowWorldBounds() -> (min: SIMD3<Float>, max: SIMD3<Float>)? {
            if let cached = worldBoundsCache { return cached }
            var lo = SIMD3<Float>(repeating: Float.greatestFiniteMagnitude)
            var hi = SIMD3<Float>(repeating: -Float.greatestFiniteMagnitude)
            var any = false
            for renderable in meshRenderables {
                guard let world = Scene3DMath.worldMatrix(id: renderable.id, nodes: nodes), world.visible else { continue }
                for mesh in renderable.meshes {
                    // 로컬 AABB 8코너 → 월드(정점 산출 AABB 라 유효성은 build3D 가 보장).
                    for cx in [mesh.boundsMin.x, mesh.boundsMax.x] {
                        for cy in [mesh.boundsMin.y, mesh.boundsMax.y] {
                            for cz in [mesh.boundsMin.z, mesh.boundsMax.z] {
                                let p = world.matrix * SIMD4<Float>(cx, cy, cz, 1)
                                lo = simd_min(lo, SIMD3(p.x, p.y, p.z))
                                hi = simd_max(hi, SIMD3(p.x, p.y, p.z))
                            }
                        }
                    }
                    any = true
                }
            }
            let result = any ? (lo, hi) : nil
            worldBoundsCache = .some(result)
            return result
        }

        for (lightIndex, light) in resolvedLights.enumerated() where lightIndex < lights.count {
            let sliceValue = lights[lightIndex].shadow.x
            guard sliceValue >= 0 else { continue }
            let slice = Int(sliceValue)
            let isDirectional = light.kind == .directional
            let faceMatrices: [simd_float4x4]
            if isDirectional {
                // F780: 유효 cascadeDistances 면 CSM 3-스플릿(셀 0..2), 아니면 F661 단일 오소 폴터.
                // CSM 산출 실패(퇴화 카메라/바운드)로 단일 오소에 낮출 땐 유니폼의 cascades 도 지워
                // 셰이더 경로(w>2.5=CSM)와 뎁스 맵 레이아웃이 어긋나지 않게 한다.
                guard let bounds = sceneShadowWorldBounds() else {
                    Scene3DLighting.disableShadow(at: lightIndex, in: &lights)
                    continue
                }
                if let distances = light.cascadeDistances,
                   let cascades = DirectionalShadowMath.cascadeViewProjections(
                        forward: light.forward, camera: camera, distances: distances,
                        minBound: bounds.min, maxBound: bounds.max) {
                    faceMatrices = cascades
                } else if let vp = DirectionalShadowMath.viewProjection(
                        forward: light.forward, minBound: bounds.min, maxBound: bounds.max) {
                    lights[lightIndex].cascades = .zero
                    faceMatrices = [vp]
                } else {
                    // 캐스터 AABB/VP 퇴화 — 이 라이트 섀도우만 끈다.
                    Scene3DLighting.disableShadow(at: lightIndex, in: &lights)
                    continue
                }
            } else {
                let cube = PointShadowMath.faceViewProjections(
                    position: light.position, radius: light.colorRadius.w)
                guard cube.count == 6 else {
                    Scene3DLighting.disableShadow(at: lightIndex, in: &lights)
                    continue
                }
                faceMatrices = cube
            }
            for (face, m) in faceMatrices.enumerated() { matrices[slice * 6 + face] = m }

            let pass = MTLRenderPassDescriptor()
            pass.depthAttachment.texture = atlas
            pass.depthAttachment.slice = slice
            pass.depthAttachment.level = 0
            pass.depthAttachment.loadAction = .clear
            pass.depthAttachment.storeAction = .store
            pass.depthAttachment.clearDepth = 1
            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
                Scene3DLighting.disableShadow(at: lightIndex, in: &lights)
                continue
            }
            encoder.setFrontFacing(.counterClockwise)
            encoder.setDepthStencilState(depthState)
            // [Waple stability policy] native Metal raster bias 상수는 미확정. acne만 억제하는 최소 정책값.
            encoder.setDepthBias(1, slopeScale: 1.5, clamp: 0)

            for face in 0..<faceMatrices.count {
                if isDirectional && faceMatrices.count == 1 {
                    // F661 단일 오소: 슬라이스 전체(셀 분할 없음) — scissor 없이 풀 뷰포트.
                    encoder.setViewport(MTLViewport(
                        originX: 0, originY: 0,
                        width: Double(atlas.width), height: Double(atlas.height), znear: 0, zfar: 1))
                } else {
                    // point 6면 / F780 CSM 3캐스케이드: 2×3 셀 배치의 셀 face 에 기록.
                    let cell = PointShadowMath.atlasCell(face)
                    let originX = cell.x * PointShadowMath.faceResolution
                    let originY = cell.y * PointShadowMath.faceResolution
                    encoder.setViewport(MTLViewport(
                        originX: Double(originX), originY: Double(originY),
                        width: Double(PointShadowMath.faceResolution),
                        height: Double(PointShadowMath.faceResolution), znear: 0, zfar: 1))
                    encoder.setScissorRect(MTLScissorRect(
                        x: originX, y: originY,
                        width: PointShadowMath.faceResolution, height: PointShadowMath.faceResolution))
                }

                for (renderableIndex, renderable) in meshRenderables.enumerated() where renderable.castShadow {
                    guard let world = Scene3DMath.worldMatrix(id: renderable.id, nodes: nodes), world.visible else { continue }
                    var uniform = MeshUniform(
                        mvp: faceMatrices[face] * world.matrix,
                        model: world.matrix,
                        normalMatrix: Scene3DMath.normalMatrix4x4(world.matrix),
                        tint: SIMD4(1, 1, 1, 1),
                        material: SIMD4(0.7, 0, 0, 1),
                        specularTint: SIMD4(1, 1, 1, 0),
                        rim: .zero)  // 섀도우 패스(sf_cutout/sv_*)는 rim 유니폼 미소비 — 자리만 채움
                    for mesh in renderable.meshes where mesh.shadowEligible {
                        let skinBuffer = skinBuffers[renderableIndex]
                        if mesh.skinned && skinBuffer == nil { continue }
                        let cutout = mesh.alphaCutoff > 0
                        let pipeline: MTLRenderPipelineState?
                        if mesh.skinned {
                            pipeline = cutout ? shadowPipelineSkinCutout : shadowPipelineSkinOpaque
                        } else {
                            pipeline = cutout ? shadowPipelineStaticCutout : shadowPipelineStaticOpaque
                        }
                        guard let pipeline else { continue }
                        uniform.tint = mesh.tint * model3DTint(for: renderable.id)
                        uniform.extra.y = Float(mesh.vertexFloats)
                        uniform.material.z = mesh.alphaCutoff
                        encoder.setRenderPipelineState(pipeline)
                        encoder.setCullMode(mesh.cullBack ? .back : .none)
                        encoder.setVertexBuffer(mesh.vbuf, offset: 0, index: 0)
                        encoder.setVertexBytes(&uniform, length: MemoryLayout<MeshUniform>.stride, index: 1)
                        if let skinBuffer { encoder.setVertexBuffer(skinBuffer, offset: 0, index: 2) }
                        if cutout {
                            encoder.setFragmentBytes(&uniform, length: MemoryLayout<MeshUniform>.stride, index: 1)
                            encoder.setFragmentTexture(mesh.texture, index: 0)
                        }
                        encoder.drawIndexedPrimitives(
                            type: .triangle, indexCount: mesh.indexCount, indexType: .uint32,
                            indexBuffer: mesh.ibuf, indexBufferOffset: 0)
                    }
                }
            }
            encoder.endEncoding()
        }
        return (atlas, matrices)
    }

    /// Metal encoder는 framebuffer billboard에서 재생성되므로 scene-wide PBR 상수를 한 곳에서 재바인드한다.
    @discardableResult func bindScene3DLighting(frame: inout Scene3DFrameUniform,
                            lights: [Scene3DLightUniform],
                            shadowMatrices: [simd_float4x4],
                            shadowTexture: MTLTexture?,
                            into encoder: MTLRenderCommandEncoder) -> Bool {
        encoder.setFragmentBytes(&frame, length: MemoryLayout<Scene3DFrameUniform>.stride, index: 2)
        func bind<T>(_ values: [T], index: Int) -> Bool {
            values.withUnsafeBytes { bytes in
                guard let base = bytes.baseAddress else { return false }
                if bytes.count <= 4096 { encoder.setFragmentBytes(base, length: bytes.count, index: index); return true }
                guard let buffer = encoder.device.makeBuffer(bytes: base, length: bytes.count) else { return false }
                encoder.setFragmentBuffer(buffer, offset: 0, index: index)
                return true
            }
        }
        guard bind(lights, index: 3), bind(shadowMatrices, index: 4) else { return false }
        encoder.setFragmentTexture(shadowTexture, index: 1)
        return true
    }

    /// 3D 메시 패스: target 에 clearColor 로 클리어 + 뎁스(.less) 붙여 씬 순서대로 드로우.
    /// 실측 확정 규약(3737268876/3662790108/3706286085 A/B 캡처 vs preview, 2026-07-03):
    ///   • 와인딩: front = CCW — 우수(RH) lookAt/proj 아래 CW 는 젤다 회랑이 인사이드아웃
    ///     (근접 벽 컬링 → 뒤 외벽 노출), CCW 는 벽/바닥/아치가 preview 와 일치
    ///   • UV 원점: 상단(v 플립 없음) — 플립 시 담쟁이/이끼가 벽 상단으로 감(Mesh3DShaders 주석)
    ///   • fov: 세로축 — 젤다 회랑 상하 구도가 정합(가로 해석은 세로 화각 29° 로 좁아져 아치 잘림).
    ///     코퍼스 3씬 전부 fov 50 이라 축 구분 실물 반례는 없음(표준 규약 채택)
    ///   • 오일러: Rz·Ry·Rx (Scene3DMath.modelMatrix 주석 — 짐벌 동치 실측)
    func encode3D(into target: MTLTexture, cb: MTLCommandBuffer, device: MTLDevice, time: Float,
                  particleDelta: Float?, cameraFrame: ResolvedCamera3DFrame) -> Bool {
        guard let cam = camera3D, let over = meshPipelineOver else { return false }
        // 이번 프레임에 실제로 다시 투영되지 않은 대상은 직전 쿼드를 유지하면 안 된다(visible=false,
        // 부모 비가시, NaN/near-plane 이탈). 우선 전부 닫고 성공적으로 인코드한 빌보드만 아래에서 승격한다.
        pendingInteractionGeometry.removeAll(keepingCapacity: true)
        for bb in billboards where bb.layerIndex >= 0 {
            pendingInteractionGeometry[bb.layerIndex] = PresentedInteractionGeometry(
                scope: .unhittable, parallaxOrigin: Vec2(x: 0, y: 0), parallaxDepth: Vec2(x: 0, y: 0))
        }
        // text/node/camera 스크립트와 shake는 호출부의 frame prepass에서 정확히 한 번 평가됐다.
        // 여기서 재평가하면 stateful JS의 side effect가 한 프레임에 두 번 진행된다.
        let nmap = make3DNodeMap()
        var billboardTextures: [Int: MTLTexture] = [:]
        for (i, bb) in billboards.enumerated() where !bb.effects.isEmpty && !bb.isFrameBuffer {
            var current = bb.texture
            for eff in bb.effects {
                guard effectVisible(eff, time: time) else { continue }  // X-⑥: 꺼진 이펙트만 건너뜀
                guard let next = pooledOffscreen(bb.texWidth, bb.texHeight, device) else { break }
                // F532: 인코드 실패 시 미기록 next 대신 마지막 유효 텍스처 유지.
                guard applyEffect(eff, src: current, dst: next, time: time, cb: cb) else { break }
                current = next
            }
            billboardTextures[i] = current
        }
        // 원근 3D는 drawable aspect로 직접 투영해 target 전체를 채운다(2D fit/fill 후단 없음).
        // 따라서 pointerSceneCoords도 stretch로 역매핑하고, 저장 hit quad에도 별도 scale을
        // 나누지 않는다. 종전에는 draw에 없는 2D fit/zoom만 interaction에 적용해 가장자리 클릭을 잃었다.
        let aspect = Float(target.width) / Float(max(1, target.height))
        let interactionScale = SIMD2<Float>(1, 1)
        let eye = cameraFrame.eye
        let ctr = cameraFrame.center
        let upv = cameraFrame.up
        // **[2026-09-01 r3-M39]** 여기서 한 번 클램프한다. 이 지역변수는 소비처가 둘인데
        // (`Scene3DMath.perspective(fovYDegrees:)` · 아래 `volumetricLightPass.encode(fovY:)`)
        // 클램프는 `perspective` **안**(`CameraMotion.clampedFovDegrees`, `[0.1, 179.9]`)에만
        // 있어서 볼류메트릭 경로는 스크립트가 낸 0/음수/NaN fov 를 그대로 받았다 —
        // 레이 마치 방향이 발산하거나 NaN 이 된다.
        // `perspective` 가 안에서 한 번 더 클램프하지만 클램프는 멱등이라 투영 경로는 비트동일이다.
        let fov = CameraMotion.clampedFovDegrees(cameraFrame.fov)
        let view = Scene3DMath.lookAt(eye: eye, center: ctr, up: upv)
        let proj = Scene3DMath.perspective(fovYDegrees: fov, aspect: aspect,
                                           nearZ: cam.nearZ, farZ: cam.farZ)
        let viewProj = proj * view
        // 빌보드 카메라-페이싱 축(월드): right/up(lookAt 과 동일 규약).
        let fwd = simd_normalize(ctr - eye)
        // F533: 퇴화 up(영/평행)은 lookAt 과 같은 기준축 폴백 — 뷰행렬과 빌보드 축 정합 유지 + NaN 방어.
        let bbUp = Scene3DMath.upReference(forward: fwd, up: upv)
        let right = simd_normalize(simd_cross(fwd, bbUp))
        let camUp = simd_cross(right, fwd)
        let resolvedLights = Scene3DLighting.resolveLights(scene3DLights, nodes: nmap,
                                                          config: scene3DLightConfig)
        var frameUniform = Scene3DFrameUniform(
            cameraEye: SIMD4(eye.x, eye.y, eye.z, 1),
            ambient: SIMD4(scene3DAmbient.x, scene3DAmbient.y, scene3DAmbient.z, 0),
            skylight: SIMD4(scene3DSkylight.x, scene3DSkylight.y, scene3DSkylight.z, 0),
            meta: SIMD4(Float(resolvedLights.count), 0, 0, 0))
        // F662: scene fog 유니폼 팩(build3D 에서 파스·저장). 비활성 씬은 w=0 이라 셰이더 무연산(무회귀).
        let sceneFog = scene3DFog
        if sceneFog.distanceEnabled {
            frameUniform.fogDistanceColor = SIMD4(sceneFog.distanceColor.x, sceneFog.distanceColor.y,
                                                  sceneFog.distanceColor.z, 1)
            frameUniform.fogDistanceParams = sceneFog.distanceParams
        }
        if sceneFog.heightEnabled {
            frameUniform.fogHeightColor = SIMD4(sceneFog.heightColor.x, sceneFog.heightColor.y,
                                                sceneFog.heightColor.z, 1)
            frameUniform.fogHeightParams = sceneFog.heightParams
        }
        var lightUniforms = Scene3DLighting.packLights(resolvedLights)
        let skinBuffers = prepare3DSkinBuffers(time: time, device: device)
        let customSkinBuffers = prepare3DCustomSkinBuffers(time: time, device: device)
        // F780: CSM 프러스텀 슬라이스 입력 — 위에서 per-frame 스크립트까지 해석된 카메라 값과 동일 출처.
        let shadowCamera = DirectionalShadowMath.ShadowCamera(
            eye: eye, forward: fwd, right: right, up: camUp,
            tanHalfFovY: tan(fov * .pi / 360), aspect: aspect, nearZ: cam.nearZ)
        let shadowResult = encodePointShadows(
            resolvedLights: resolvedLights, lights: &lightUniforms, nodes: nmap,
            skinBuffers: skinBuffers, commandBuffer: cb, device: device, camera: shadowCamera)
        if let shadowTexture = shadowResult.texture {
            frameUniform.meta.y = 1 / Float(shadowTexture.width)
            frameUniform.meta.z = 1 / Float(shadowTexture.height)
            // [Waple stability policy] receiver depth-space bias; native CPU/Metal 상수는 미확정.
            frameUniform.meta.w = 0.001
        }
        // H4: refract 메시도 인코더 분할(아래 드로 루프의 H4 분기)이 생기므로 프레임버퍼 빌보드와 같은 이유로
        // 뎁스 .store 게이트에 포함(분할 전 패스가 dontCare 면 재개 패스의 뎁스가 미정의 — F311 주석 참조).
        // M6(⑥): reflect 메시도 동일 이유로 인코더 분할 — 게이트에 포함.
        // W-17 단계 1: 볼류메트릭(갓레이) 패스는 메시 패스가 **끝난 뒤** 그 뎁스를 샘플해
        // 레이마치 출구를 자른다 — `.dontCare` 로 두면 그 텍스처 내용이 미정의라 샤프트가
        // 임의로 잘리거나 통째로 사라진다. 아래 볼류메트릭 루프의 진입 조건과 **같은 식**이어야
        // 하므로 한 상수로 뽑아 두 자리가 같이 움직이게 한다.
        // engine.renderPass.order runs _rt_Reflection before the scene with a single sample.
        // The bundled grid materials are ground planes. Mirror their camera across world Y=0
        // and reuse this frame's pose/skeleton and lights without advancing any script twice.
        func renderReflection() -> MTLTexture? {
            guard meshRenderables.contains(where: { model in
                model.meshes.contains { $0.customShader?.reflectionSlots.isEmpty == false }
            }) else { return nil }
            let scale = min(1.0, 4096.0 / Double(max(target.width, target.height)))
            let width = max(1, Int(Double(target.width) * scale))
            let height = max(1, Int(Double(target.height) * scale))
            guard let color = pooledOffscreen(width, height, device, bgra: true),
                  let depth = pooledDepth(width, height, device) else { return nil }
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = color
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[0].clearColor = clearColor
            pass.depthAttachment.texture = depth
            pass.depthAttachment.loadAction = .clear
            pass.depthAttachment.clearDepth = 1
            pass.depthAttachment.storeAction = .dontCare
            guard let encoder = cb.makeRenderCommandEncoder(descriptor: pass) else { return nil }
            defer { encoder.endEncoding() }
            encoder.setFrontFacing(.clockwise)
            var mirror = matrix_identity_float4x4
            mirror.columns.1.y = -1
            let mirroredView = view * mirror
            let mirroredEye = SIMD3(eye.x, -eye.y, eye.z)
            var frame = frameUniform
            frame.cameraEye = SIMD4(mirroredEye, 1)
            guard bindScene3DLighting(frame: &frame, lights: lightUniforms, shadowMatrices: shadowResult.matrices,
                                      shadowTexture: shadowResult.texture, into: encoder) else { return nil }
            for item in draw3DOrder where !item.bb {
                let model = meshRenderables[item.idx]
                guard model.reflected, let world = Scene3DMath.worldMatrix(id: model.id, nodes: nmap),
                      world.visible else { continue }
                let bones = skinBuffers[item.idx]
                for (index, mesh) in model.meshes.enumerated() {
                    guard !mesh.skinned || bones != nil, mesh.customShader?.reflectionSlots.isEmpty != false else { continue }
                    let uniform = surfaceUniform(mesh, modelID: model.id, world: world.matrix,
                                                 viewProjection: proj * mirroredView, multisample: false)
                    if drawCustomMesh(mesh, uniform: uniform, customSkin: customSkinBuffers[item.idx]?[index],
                                      boneBuffer: bones, boneCount: model.model?.bones.count ?? 0,
                                      time: time, view: mirroredView, projection: proj, eye: mirroredEye,
                                      lights: resolvedLights, shadowTexture: shadowResult.texture,
                                      reflectionPass: true, into: encoder) { continue }
                    drawStockMesh(mesh, uniform: uniform, bones: bones, over: over,
                                  multisample: false, into: encoder)
                }
            }
            return color
        }
        let reflection = renderReflection()
        let hasVolumetrics = volumetricLightPass != nil
            && scene3DLights.contains(where: { $0.castVolumetrics })
        let needsDepthStore = billboards.contains { $0.isFrameBuffer }
            || meshRenderables.contains { $0.meshes.contains { $0.refract && $0.refractNormal != nil } }
            || meshRenderables.contains { $0.meshes.contains { $0.reflection } }
            || hasVolumetrics
        let hasCoverage = billboards.contains { $0.alphaCutoff > 0 }
            || particleSystems.contains { $0.def.material?.blend == .alphaToCoverage }
            || meshRenderables.contains { $0.meshes.contains { $0.alphaCutoff > 0 } }
            || runtimeGeometry.models.values.contains { $0.shapes.contains { ($0.material.info?.alphaCutoff ?? 0) > 0 } }
        // Volumetric lighting samples single-sample depth. Keep it valid on devices that
        // cannot resolve depth alongside the color attachment after every encoder split.
        coverage3D.prepare(target: target, device: device, requested: hasCoverage && !hasVolumetrics)
        guard let depthTex = coverage3D.depth ?? pooledDepth(target.width, target.height, device) else { return false }
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = target
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].clearColor = clearColor
        rpd.depthAttachment.texture = depthTex
        rpd.depthAttachment.loadAction = .clear
        rpd.depthAttachment.clearDepth = 1.0
        rpd.depthAttachment.storeAction = needsDepthStore ? .store : .dontCare
        coverage3D.attach(to: rpd, resolvingInto: target, preserve: needsDepthStore)
        guard var enc = cb.makeRenderCommandEncoder(descriptor: rpd) else { return false }
        // 와인딩: front = CCW(A/B 실측 — CW 는 젤다 회랑이 인사이드아웃: 근접 벽이 컬링되어
        // 뒤쪽 외벽이 보임). cullmode "normal" 메시가 CCW-front 백페이스 컬에서 preview 와 일치.
        enc.setFrontFacing(.counterClockwise)
        guard bindScene3DLighting(frame: &frameUniform, lights: lightUniforms,
                            shadowMatrices: shadowResult.matrices, shadowTexture: shadowResult.texture,
                            into: enc) else { enc.endEncoding(); return false }
        let debug3D = Self.debugFlag("WAPLE_3D_DEBUG")
        for item in draw3DOrder {
            if item.bb {
                let bb = billboards[item.idx]
                if bb.isFrameBuffer {
                    // F311: encodeBillboard(:929 이하)와 대칭인 visible/부모 가시성 가드. 가드를 분기
                    // 진입 전에 둬서 draw 뿐 아니라 endEncoding+풀타깃 blit+이펙트 체인 비용까지 함께
                    // 회피한다(비가시 fullscreenlayer 는 씬 전체를 재합성할 이유가 없다).
                    let parentVisible = bb.parent.map { Scene3DMath.worldMatrix(id: $0, nodes: nmap)?.visible ?? false } ?? true
                    // native hit 순회는 `solid`만 참가 게이트로 쓰고 visible/조상 visible은
                    // disablePropagation에만 쓴다. GPU draw 가드보다 먼저 논리 화면 범위를 게시한다.
                    if bb.isSolid, bb.layerIndex >= 0 {
                        pendingInteractionGeometry[bb.layerIndex] = PresentedInteractionGeometry(
                            scope: .object(PointerHit.Quad(
                                center: SIMD2(projW * 0.5, projH * 0.5),
                                axisX: SIMD2(projW, 0), axisY: SIMD2(0, projH))),
                            parallaxOrigin: Vec2(x: 0, y: 0), parallaxDepth: Vec2(x: 0, y: 0))
                    }
                    if bb.visible && parentVisible {
                        enc.endEncoding()
                        var srcTex: MTLTexture? = nil
                        if let snap = pooledOffscreen(target.width, target.height, device, bgra: true),
                           let blit = cb.makeBlitCommandEncoder() {
                            blit.copy(from: target, to: snap)
                            blit.endEncoding()
                            var current: MTLTexture = snap
                            for eff in bb.effects {
                                guard effectVisible(eff, time: time) else { continue }  // X-⑥: 꺼진 이펙트만 건너뜀
                                guard let next = pooledOffscreen(target.width, target.height, device) else { break }
                                // F532: 인코드 실패 시 미기록 next 대신 마지막 유효 텍스처 유지.
                                // F-X4: 2D runFrameBufferLayer 와 동형 — snap 을 COPYBG aux 슬롯에도 재사용.
                                guard applyEffect(eff, src: current, dst: next, time: time, cb: cb, fullFrameSnapshot: snap) else { break }
                                current = next
                            }
                            srcTex = current
                        }
                        let nextRPD = MTLRenderPassDescriptor()
                        nextRPD.colorAttachments[0].texture = target
                        nextRPD.colorAttachments[0].loadAction = .load
                        nextRPD.depthAttachment.texture = depthTex
                        nextRPD.depthAttachment.loadAction = .load
                        nextRPD.depthAttachment.storeAction = needsDepthStore ? .store : .dontCare
                        coverage3D.attach(to: nextRPD, resolvingInto: target, preserve: needsDepthStore)
                        guard let nextEnc = cb.makeRenderCommandEncoder(descriptor: nextRPD) else { return false }
                        enc = nextEnc
                        enc.setFrontFacing(.counterClockwise)
                        guard bindScene3DLighting(frame: &frameUniform, lights: lightUniforms,
                                            shadowMatrices: shadowResult.matrices,
                                            shadowTexture: shadowResult.texture, into: enc) else { enc.endEncoding(); return false }
                        if let srcTex {
                            // 프레임버퍼 후처리(fullscreenlayer)는 스크린공간 풀스크린 합성 — 카메라 프로젝션 우회.
                            encodeFullscreenComposite(bb, texture: srcTex, into: enc, device: device, over: over)
                        }
                    }
                } else {
                    encodeBillboard(bb, overrideTexture: billboardTextures[item.idx], viewProj: viewProj, eye: eye,
                                    right: right, up: camUp,
                                    interactionScale: interactionScale,
                                    nmap: nmap, into: enc, device: device, over: over)
                }
            } else {
                let mr = meshRenderables[item.idx]
                guard let w = Scene3DMath.worldMatrix(id: mr.id, nodes: nmap), w.visible else { continue }
                if debug3D {
                    let c = viewProj * w.matrix * SIMD4<Float>(0, 0, 0, 1)
                    NSLog("%@", "[Waple3D] draw '\(mr.name)' ndc=\(c.w != 0 ? SIMD3(c.x, c.y, c.z) / c.w : .zero) w=\(c.w)")
                }
                let boneBuf = skinBuffers[item.idx]
                let customSkins = customSkinBuffers[item.idx]
                for (meshIdx, mesh) in mr.meshes.enumerated() {
                    // 스키닝 메시(16f 패킹)는 반드시 스키닝 파이프라인 필요 — 본버퍼 미준비면 스킵(8f 셰이더로 오독 방지).
                    if mesh.skinned && boneBuf == nil { continue }
                    var u = surfaceUniform(mesh, modelID: mr.id, world: w.matrix,
                                           viewProjection: viewProj, multisample: coverage3D.active)
                    let useSkin = mesh.skinned && boneBuf != nil
                    let customSkinBuf = customSkins?[meshIdx]
                    // H4: REFRACT 메시(정적·비커스텀 한정 — 커스텀 셰이더/스키닝은 기존 경로 폴터): 여기까지의
                    // target(acc)을 스냅샷(blit — 진행 중 타깃은 샘플 불가) 떠 노멀 오프셋 재샘플·곱. 인코더
                    // 분할은 runRefractLayer(2D)/F311 프레임버퍼 빌보드와 동일 패턴 — 분할 전 뎁스 .store 는
                    // needsDepthStore 게이트가 보장. 스냅샷 실패 시 아래 일반 경로로 폴터(무크래시).
                    if mesh.refract, let refractNormal = mesh.refractNormal, !useSkin, mesh.customShader == nil,
                       let refractPipe = mesh.additive ? (meshPipelineRefractAdditive ?? meshPipelineRefract)
                                                       : meshPipelineRefract {
                        enc.endEncoding()
                        var snap: MTLTexture? = nil
                        // [정정 2026-08-19] 이 자리(refract)가 **밉체인 스냅샷 + generateMipmaps** 를 쓰고
                        // 아래 reflect 분기가 밉 없는 pooledOffscreen 을 썼다 — **두 할당기가 서로 바뀌어
                        // 있었다.** 여기 있던 주석은 심지어 '반사 러프니스 LOD' 를 설명하고 있었는데, 정작
                        // LOD 를 쓰는 셰이더는 mf_reflect 다(Mesh3DShaders:815
                        // `reflectLod = u.material.x * float(fbTex.get_num_mip_levels() - 1)`).
                        // mf_refract 는 level() 을 전혀 쓰지 않으므로(Mesh3DShaders:683 `fbTex.sample(fbSampler, ruv)`)
                        // 여기서 밉은 전혀 소비되지 않고, 드로어블 크기 텍스처에 매 프레임 전 체인
                        // generateMipmaps 비용만 태웠다. 반대로 반사는 항상 reflectLod==0 이라 블러 대신
                        // 알갱이가 나왔다 — Mesh3DShaders:737 이 "밉을 넣었는데 왜 안 나오지" 로 남겨둔
                        // 미규명 관문의 정체가 이것이다(동일 원인 둘째: fbSampler 의 mip_filter 누락).
                        if let s = pooledOffscreen(target.width, target.height, device, bgra: true),
                           let blit = cb.makeBlitCommandEncoder() {
                            blit.copy(from: target, to: s)
                            blit.endEncoding(); snap = s
                        }
                        let nextRPD = MTLRenderPassDescriptor()
                        nextRPD.colorAttachments[0].texture = target
                        nextRPD.colorAttachments[0].loadAction = .load
                        nextRPD.depthAttachment.texture = depthTex
                        nextRPD.depthAttachment.loadAction = .load
                        nextRPD.depthAttachment.storeAction = needsDepthStore ? .store : .dontCare
                        coverage3D.attach(to: nextRPD, resolvingInto: target, preserve: needsDepthStore)
                        guard let nextEnc = cb.makeRenderCommandEncoder(descriptor: nextRPD) else { return false }
                        enc = nextEnc
                        enc.setFrontFacing(.counterClockwise)
                        guard bindScene3DLighting(frame: &frameUniform, lights: lightUniforms,
                                            shadowMatrices: shadowResult.matrices,
                                            shadowTexture: shadowResult.texture, into: enc) else { enc.endEncoding(); return false }
                        if let snap {
                            enc.setRenderPipelineState(coverage3D.pipeline(refractPipe, covered: mesh.alphaCutoff > 0))
                            if let ds = meshDepthState(test: mesh.depthTest, write: mesh.depthWrite, device: device) {
                                enc.setDepthStencilState(ds)
                            }
                            enc.setCullMode(mesh.cullBack ? .back : .none)
                            enc.setVertexBuffer(mesh.vbuf, offset: 0, index: 0)
                            enc.setVertexBytes(&u, length: MemoryLayout<MeshUniform>.stride, index: 1)
                            enc.setFragmentBytes(&u, length: MemoryLayout<MeshUniform>.stride, index: 1)
                            enc.setFragmentTexture(mesh.texture, index: 0)
                            // gradientTex 인자 자리 채움(아래 mesh 루프와 동일 관례 — rim.w==0 이면 미샘플).
                            enc.setFragmentTexture(mesh.gradientTexture ?? mesh.texture, index: 2)
                            enc.setFragmentTexture(refractNormal, index: 3)   // 노멀맵(g_Texture1)
                            enc.setFragmentTexture(snap, index: 4)            // 씬 컬러 스냅샷(_rt_FullFrameBuffer)
                            var rp = SIMD4<Float>(mesh.refractAmount, mesh.refractRG88 ? 1 : 0, 0, 0)
                            enc.setFragmentBytes(&rp, length: MemoryLayout<SIMD4<Float>>.stride, index: 5)
                            enc.drawIndexedPrimitives(type: .triangle, indexCount: mesh.indexCount,
                                                      indexType: .uint32, indexBuffer: mesh.ibuf, indexBufferOffset: 0)
                            continue
                        }
                        // 스냅샷 확보 실패 — 재개한 enc 에서 일반 파이프라인으로 identity 폴터.
                    } else if mesh.reflection, !useSkin, mesh.customShader == nil,
                              let reflectPipe = mesh.additive ? (meshPipelineReflectAdditive ?? meshPipelineReflect)
                                                              : meshPipelineReflect {
                        // M6(⑥): REFLECTION 메시 — REFRACT 와 동일 인코더 분할 패턴(refract 와 동시 보유 시
                        // 위 refract 분기가 우선 — 무회귀 선택, 코퍼스 실측상 상호배타적).
                        enc.endEncoding()
                        var snap: MTLTexture? = nil
                        // 반사 스냅샷은 **밉체인을 갖는다** — WE 가 roughness 로 밉 LOD 를 고르기
                        // 때문이다(generic4.frag:159 `texSample2DLod(…, roughness * g_Texture3MipMapInfo)`,
                        // MSL 대응은 Mesh3DShaders.mf_reflect 의 reflectLod). 레벨 0 고정이면 반사 소스가
                        // 성긴 씬에서 밝은 텍셀만 튀어 알갱이가 된다(3470948192 성단: 검은 알베도라 반사가
                        // 유일한 광원인데 매끈한 흰 테 대신 점만 나왔다).
                        if let s = reflectionSnapshot(target.width, target.height, device, hdr: hdrActive),
                           let blit = cb.makeBlitCommandEncoder() {
                            // **레벨 명시 copy.** target 은 밉 1개, s 는 mipmapped(밉 N개)라 전체 리소스
                            // copy 오버로드(`copy(from:to:)`)의 mipmapLevelCount 일치 요구를 위반한다 —
                            // Metal 검증에서 터지는 코드였다. level 0 만 복사하고 나머지는 generateMipmaps 가 채운다.
                            blit.copy(from: target, sourceSlice: 0, sourceLevel: 0,
                                      sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                                      sourceSize: MTLSize(width: target.width, height: target.height, depth: 1),
                                      to: s, destinationSlice: 0, destinationLevel: 0,
                                      destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
                            blit.generateMipmaps(for: s)   // 러프니스 블러의 실체
                            blit.endEncoding(); snap = s
                        }
                        let nextRPD = MTLRenderPassDescriptor()
                        nextRPD.colorAttachments[0].texture = target
                        nextRPD.colorAttachments[0].loadAction = .load
                        nextRPD.depthAttachment.texture = depthTex
                        nextRPD.depthAttachment.loadAction = .load
                        nextRPD.depthAttachment.storeAction = needsDepthStore ? .store : .dontCare
                        coverage3D.attach(to: nextRPD, resolvingInto: target, preserve: needsDepthStore)
                        guard let nextEnc = cb.makeRenderCommandEncoder(descriptor: nextRPD) else { return false }
                        enc = nextEnc
                        enc.setFrontFacing(.counterClockwise)
                        guard bindScene3DLighting(frame: &frameUniform, lights: lightUniforms,
                                            shadowMatrices: shadowResult.matrices,
                                            shadowTexture: shadowResult.texture, into: enc) else { enc.endEncoding(); return false }
                        if let snap {
                            enc.setRenderPipelineState(coverage3D.pipeline(reflectPipe, covered: mesh.alphaCutoff > 0))
                            if let ds = meshDepthState(test: mesh.depthTest, write: mesh.depthWrite, device: device) {
                                enc.setDepthStencilState(ds)
                            }
                            enc.setCullMode(mesh.cullBack ? .back : .none)
                            enc.setVertexBuffer(mesh.vbuf, offset: 0, index: 0)
                            enc.setVertexBytes(&u, length: MemoryLayout<MeshUniform>.stride, index: 1)
                            enc.setFragmentBytes(&u, length: MemoryLayout<MeshUniform>.stride, index: 1)
                            enc.setFragmentTexture(mesh.texture, index: 0)
                            enc.setFragmentTexture(mesh.gradientTexture ?? mesh.texture, index: 2)
                            enc.setFragmentTexture(snap, index: 4)   // 씬 컬러 스냅샷(_rt_MipMappedFrameBuffer 근사)
                            // x=reflectivity, y=aspect(width/height, g_Screen.z 규약 — E1/WE-2.8-deep-KR 확인).
                            var rp = SIMD4<Float>(mesh.reflectivity, aspect, 0, 0)
                            enc.setFragmentBytes(&rp, length: MemoryLayout<SIMD4<Float>>.stride, index: 5)
                            var vp = viewProj
                            enc.setFragmentBytes(&vp, length: MemoryLayout<simd_float4x4>.stride, index: 6)
                            enc.drawIndexedPrimitives(type: .triangle, indexCount: mesh.indexCount,
                                                      indexType: .uint32, indexBuffer: mesh.ibuf, indexBufferOffset: 0)
                            continue
                        }
                        // 스냅샷 확보 실패 — 재개한 enc 에서 일반 파이프라인으로 identity 폴터.
                    }
                    if drawCustomMesh(mesh, uniform: u, customSkin: customSkinBuf, boneBuffer: boneBuf,
                        boneCount: mr.model?.bones.count ?? 0, time: time, view: view, projection: proj,
                        eye: eye, lights: resolvedLights, shadowTexture: shadowResult.texture,
                        reflection: reflection, into: enc) { continue }
                    drawStockMesh(mesh, uniform: u, bones: boneBuf, over: over,
                                  multisample: coverage3D.active, into: enc)
                }
            }
        }
        if !runtimeGeometry.layerModels.isEmpty {
            guard bindScene3DLighting(frame: &frameUniform, lights: lightUniforms,
                                      shadowMatrices: shadowResult.matrices, shadowTexture: shadowResult.texture,
                                      into: enc) else { enc.endEncoding(); return false }
            for item in drawPlan where item.kind == .geometry {
                encodeRuntimeGeometry(slot: item.idx, projection: viewProj, aspect: interactionScale,
                                      into: enc, device: device)
            }
        }
        // 파티클: 불투명 메시/빌보드 뒤에 원근 빌보드로(뎁스 read-only). enc 는 프레임버퍼 빌보드 경로에서
        // 재할당됐을 수 있으므로 현재 enc 를 사용(같은 depthTex 바인딩 유지).
        if hasParticles {
            // M(④): frameUniform 의 포그 유니폼을 그대로 발췌 — 메시(mf_main 등)와 동일 소스(scene3DFog).
            let particleFog = Particle3DFogUniform(
                eye: frameUniform.cameraEye, fogDistanceColor: frameUniform.fogDistanceColor,
                fogDistanceParams: frameUniform.fogDistanceParams, fogHeightColor: frameUniform.fogHeightColor,
                fogHeightParams: frameUniform.fogHeightParams)
            let fogActive = frameUniform.fogDistanceColor.w > 0.5 || frameUniform.fogHeightColor.w > 0.5
            encode3DParticles(time: time, liveDelta: particleDelta, viewProj: viewProj, right: right, up: camUp,
                              nmap: nmap, fog: particleFog, fogActive: fogActive,
                              targetSize: SIMD2(Float(target.width), Float(target.height)), into: enc, device: device)
        }
        enc.endEncoding()
        // H5: 볼륨 라이트 샤프트 — castVolumetrics 라이트를 additive로 합성(3D 씬 렌더 후).
        // P④: 방향은 SceneLight3D.forwardLightAxis(오일러→월드 forward, 2D 포워드 라이팅과 동일 변환기),
        // 콘은 forwardSpotConeCosines(저작 반각·도 → 코사인)로 **리포 단일 정본** 경유 — 셰이더가
        // 코사인 슬롯을 기대하는데 종전엔 오일러 각·도 원값을 그대로 넘겨 방향/콘 감쇠가 무의미했다.
        // 그 뒤로도 이 호출부와 3D PBR 레인(Scene3DLighting.resolveLights)이 **서로 다른 콘 변환기**를
        // 써서 같은 라이트가 포워드와 갓레이에서 폭이 2배 갈렸는데, 지금은 두 이름이 한 구현이다.
        //
        // 부모 변환·가시성도 PBR과 같은 해석 경로를 쓴다.
        //
        // W-17 단계 1: `depthTex` 를 넘긴다 — 위 needsDepthStore(hasVolumetrics 포함)가 이 텍스처를
        // .store 로 남겨 두므로 내용이 유효하다. 진입 조건은 hasVolumetrics 와 같은 식이어야 한다.
        if let volumetricLightPass {
            for light in scene3DLights where light.castVolumetrics {
                guard let parameters = Scene3DLighting.volumetricParameters(for: light, nodes: nmap) else { continue }
                let ok = volumetricLightPass.encode(
                    commandBuffer: cb,
                    destination: target,
                    sceneDepth: depthTex,
                    cameraEye: eye,
                    cameraFwd: fwd,
                    cameraRight: right,
                    cameraUp: camUp,
                    fovY: fov,
                    aspect: aspect,
                    nearZ: cam.nearZ,
                    farZ: cam.farZ,
                    light: parameters)
                if !ok {
                    WapleLog.warn("[Waple] VolumetricLightPass.encode 실패(light id=\(light.id), target format=\(target.pixelFormat)) — 갓레이 스킵")
                }
            }
        }
        return true
    }

    /// 카메라-페이싱 쿼드의 월드 코너를 렌더와 같은 viewProj로 투영해 포인터 씬 픽셀 쿼드로 만든다.
    /// 빌보드 평면은 항상 카메라 right/up 축에 놓여 네 코너의 view-space depth가 같으므로, 원근
    /// 나눗셈 뒤에도 평행사변형이다. 따라서 실물 광선×평면 판정은 기존 `PointerHit.Quad`와 동치다.
    static func projectedBillboardHitQuad(
        tl: SIMD3<Float>, tr: SIMD3<Float>, br: SIMD3<Float>, bl: SIMD3<Float>,
        viewProj: simd_float4x4, projW: Float, projH: Float,
        interactionScale: SIMD2<Float>
    ) -> PointerHit.Quad? {
        let eps = PointerHit.determinantEpsilon
        guard projW > 0, projH > 0,
              interactionScale.x.isFinite, interactionScale.y.isFinite,
              abs(interactionScale.x) > eps, abs(interactionScale.y) > eps else { return nil }

        func project(_ p: SIMD3<Float>) -> SIMD2<Float>? {
            let clip = viewProj * SIMD4<Float>(p.x, p.y, p.z, 1)
            guard clip.x.isFinite, clip.y.isFinite, clip.z.isFinite, clip.w.isFinite,
                  clip.w > eps, clip.z >= -eps, clip.z <= clip.w + eps else { return nil }
            let ndc = SIMD2<Float>(clip.x / clip.w, clip.y / clip.w) / interactionScale
            guard ndc.x.isFinite, ndc.y.isFinite else { return nil }
            return SIMD2((ndc.x + 1) * 0.5 * projW,
                         (ndc.y + 1) * 0.5 * projH)
        }

        guard let pTL = project(tl), let pTR = project(tr),
              let pBR = project(br), let pBL = project(bl) else { return nil }
        let quad = PointerHit.Quad(
            center: (pTL + pTR + pBR + pBL) * 0.25,
            axisX: pTR - pTL,
            axisY: pTL - pBL)
        let det = quad.axisX.x * quad.axisY.y - quad.axisX.y * quad.axisY.x
        guard det.isFinite, abs(det) > eps else { return nil }
        return quad
    }

    /// 카메라-페이싱 빌보드 1장: 월드 위치 = (부모월드 · 로컬변환) 원점, 반경 = size/2 × 합성 스케일.
    /// 쿼드 4코너를 카메라 right/up 축으로 전개(월드 좌표) → mvp=viewProj. 뎁스 테스트 유지·미기록(투명),
    /// 양면, over(premult) 블렌드. 부모 서브트리 비가시/자기 비가시면 스킵.
    func encodeBillboard(_ bb: Billboard3D, overrideTexture: MTLTexture? = nil, viewProj: simd_float4x4,
                                 eye: SIMD3<Float>, right: SIMD3<Float>, up: SIMD3<Float>,
                                 interactionScale: SIMD2<Float>,
                                 nmap: [Int: Scene3DMath.Node],
                                 into enc: MTLRenderCommandEncoder, device: MTLDevice, over: MTLRenderPipelineState) {
        var pWorld = matrix_identity_float4x4
        var parentVisible = true
        if let pid = bb.parent {
            guard let pw = Scene3DMath.worldMatrix(id: pid, nodes: nmap) else { return }
            pWorld = pw.matrix
            parentVisible = pw.visible
        }
        // 로컬: 이동(origin) + 스케일(빌보드는 카메라-페이싱이라 로컬 회전은 무시). 부모월드가 나머지 계층 폴드.
        let local = Scene3DMath.modelMatrix(origin: bb.origin, angles: SIMD3<Float>(0, 0, 0),
                                            scale: SIMD3(bb.scale.x, bb.scale.y, 1))
        let m = pWorld * local
        let center = SIMD3(m.columns.3.x, m.columns.3.y, m.columns.3.z)
        // 합성 스케일 크기(부모 스케일 포함) — 열 벡터 길이는 항상 ≥0 이라 회전 무관 배율은 주지만
        // 음수 스케일(미러링) 부호는 소실된다. 로컬 회전은 항상 0(카메라-페이싱이라 무시 — 위 주석)이라
        // local 의 열은 순수 diag(bb.scale.x, bb.scale.y, 1)이고 m = pWorld·local 이므로 m.columns.0 =
        // bb.scale.x · pWorld.columns.0, m.columns.1 = bb.scale.y · pWorld.columns.1 — 즉 열의 부호는
        // bb.scale 부호와 pWorld 자체가 반사를 섞지 않는 한 그대로 일치한다(2D 레이어 경로와 동등 근사 —
        // 부모 스킨 행렬까지 반사를 섞는 극단 케이스는 미고려). F5: 부호를 bb.scale 에서 복원해 미러링을
        // 보존하고, 축퇴(0/비정상) 판정 가드는 부호가 아닌 절대값 크기로 수행한다.
        let sxMag = simd_length(SIMD3(m.columns.0.x, m.columns.0.y, m.columns.0.z))
        let syMag = simd_length(SIMD3(m.columns.1.x, m.columns.1.y, m.columns.1.z))
        let sx = bb.scale.x < 0 ? -sxMag : sxMag
        let sy = bb.scale.y < 0 ? -syMag : syMag
        let drawSize = bb.textState == nil ? bb.size : SIMD2(Float(bb.texWidth), Float(bb.texHeight))
        let hw = drawSize.x * 0.5 * sx
        let hh = drawSize.y * 0.5 * sy
        // W-①: center(위치, columns.3)는 위 hw/hh 가드(columns 0/1 유래 스케일)로는 안 걸러진다 — origin
        // 프로퍼티 스크립트가 미정 shared 값(예 shared.xx1)을 읽어 NaN 을 내면(1프레임 지연으로 자가 치유되는
        // 라이브와 달리 단일 프레임 캡처는 못 고침 — F309 문서화 패턴과 동류) center 가 NaN 인 채로 아래
        // 사변형이 그려져 화면에 임의 위치의 불투명 사각형(검은 상자)이 찍힌다(실측: 3509243656 텍스트
        // 빌보드). 그려도 무의미하므로 여기서 스킵(무크래시 — 기존 빌보드도 동일 정책 확장, 회귀 없음).
        guard abs(hw) > 0, abs(hh) > 0, hw.isFinite, hh.isFinite,
              center.x.isFinite, center.y.isFinite, center.z.isFinite else { return }
        let ca = cos(bb.angleZ), sa = sin(bb.angleZ)
        let rollRight = right * ca + up * sa
        let rollUp = -right * sa + up * ca
        let r = rollRight * hw, u = rollUp * hh
        let hitR = rollRight * (bb.interactionSize.x * 0.5 * sx)
        let hitU = rollUp * (bb.interactionSize.y * 0.5 * sy)
        let receiverNormal: SIMD3<Float>
        let toEye = eye - center
        if simd_length_squared(toEye) > 1e-12 { receiverNormal = simd_normalize(toEye) }
        else { receiverNormal = -simd_normalize(simd_cross(rollRight, rollUp)) }
        // UV 상단 원점: 상단 = +up. TL(0,0) TR(1,0) BR(1,1) BL(0,1).
        let tl = center - r + u, tr = center + r + u, br = center + r - u, bl = center - r - u
        if bb.isSolid, bb.layerIndex >= 0,
           let hitQuad = Self.projectedBillboardHitQuad(
               tl: center - hitR + hitU, tr: center + hitR + hitU,
               br: center + hitR - hitU, bl: center - hitR - hitU,
               viewProj: viewProj,
               projW: projW, projH: projH, interactionScale: interactionScale) {
            pendingInteractionGeometry[bb.layerIndex] = PresentedInteractionGeometry(
                scope: .object(hitQuad), parallaxOrigin: Vec2(x: 0, y: 0),
                parallaxDepth: Vec2(x: 0, y: 0))
        }
        // visibility는 GPU draw만 막는다. native 포인터 순회는 invisible solid도 위 기하에서
        // 이벤트를 발화하고, visible은 disablePropagation 여부를 판단할 때만 본다.
        guard bb.visible, parentVisible, bb.textState?.hasContent != false else { return }
        func vtx(_ p: SIMD3<Float>, _ uu: Float, _ vv: Float) -> [Float] {
            [p.x, p.y, p.z, receiverNormal.x, receiverNormal.y, receiverNormal.z, uu, vv]
        }
        var verts: [Float] = []
        verts.reserveCapacity(48)
        verts += vtx(tl, 0, 0); verts += vtx(tr, 1, 0); verts += vtx(br, 1, 1)
        verts += vtx(tl, 0, 0); verts += vtx(br, 1, 1); verts += vtx(bl, 0, 1)
        guard let vbuf = bb.scratchQuad.load(verts, device: device) else { return }
        var u2 = MeshUniform(
            mvp: viewProj,
            model: matrix_identity_float4x4,
            normalMatrix: matrix_identity_float4x4,
            tint: bb.textState == nil || (bb.textState?.distanceRange ?? 0) > 0 ? bb.tint : SIMD4(1, 1, 1, bb.tint.w),
            material: SIMD4(bb.roughness, bb.metallic, bb.alphaCutoff, bb.lighting ? 2 : 0),
            // F662: 빌보드(genericimage4)도 scene fog 대상(WE FOG 콤보 기본 1 — 이미지 레이어의 FOG:0
            // 명시 오브아웃은 SceneLayer 미파스라 미지원, 코퍼스 해당 0건). w = fog 모드.
            specularTint: SIMD4(bb.specularTint.x, bb.specularTint.y, bb.specularTint.z,
                                scene3DFog.enabled && bb.foggy
                                    ? (bb.additive ? 2 : 1) : 0),
            rim: .zero)  // 빌보드(2D 이미지 레이어)는 RIMLIGHTING/SHADINGGRADIENT 콤보 대상 아님(F274 — 콤보는
                         // .mdl 메시 재질에만 실존, 코퍼스 460 전건 billboard 레이어에 0건)
        // 머티리얼 blending=additive → 가산 파이프라인(플레어/글로우 광량 복원). 그 외 premult-over.
        u2.extra.z = bb.textState?.distanceRange ?? 0
        u2.extra.w = coverage3D.active ? 1 : 0
        let base = bb.additive ? (meshPipelineAdditive ?? over) : over
        enc.setRenderPipelineState(coverage3D.pipeline(base, covered: bb.alphaCutoff > 0))
        if let ds = meshDepthState(test: bb.depthTest, write: bb.depthWrite, device: device) { enc.setDepthStencilState(ds) }
        enc.setCullMode(.none)
        enc.setVertexBuffer(vbuf, offset: 0, index: 0)
        enc.setVertexBytes(&u2, length: MemoryLayout<MeshUniform>.stride, index: 1)
        enc.setFragmentBytes(&u2, length: MemoryLayout<MeshUniform>.stride, index: 1)
        let billboardTexture = overrideTexture ?? bb.texture
        enc.setFragmentTexture(billboardTexture, index: 0)
        // rim.w(shadingGradient)==0 이라 mf_main 이 gradientTex 를 절대 샘플하지 않는다 — 그래도 mf_main 이
        // 선언하는 인자라 무언가는 바인딩해야 하므로 자기 텍스처를 채운다(F274, mesh draw 루프와 동일 관례).
        enc.setFragmentTexture(billboardTexture, index: 2)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
    }

    /// F315(자매 커밋 bloom·camerashake 는 각각 XCTAssert 기하 테스트를 남겼는데 fullscreenlayer 신설
    /// 커밋(3b10c73)만 없었던 커버리지 격차 — encodeFullscreenComposite 에서 뽑아 전용 테스트가 직접
    /// 호출/단언 가능하게 함, 인코딩 로직 자체는 무변경). GPU3DMesh 정점 레이아웃과 동일 8-float
    /// 스트라이드(pos3+normal3+uv2) 6정점(삼각형 2개) — 화면정렬 -1..1 NDC 풀스크린 쿼드.
    /// UV 상단 원점(v=0=상단) — encodeBillboard 규약과 동일(프레임버퍼 비플립).
    static func fullscreenCompositeVertices() -> [Float] {
        func vtx(_ x: Float, _ y: Float, _ uu: Float, _ vv: Float) -> [Float] {
            [x, y, 0, 0, 0, 1, uu, vv]
        }
        var verts: [Float] = []
        verts += vtx(-1, 1, 0, 0); verts += vtx(1, 1, 1, 0); verts += vtx(1, -1, 1, 1)
        verts += vtx(-1, 1, 0, 0); verts += vtx(1, -1, 1, 1); verts += vtx(-1, -1, 0, 1)
        return verts
    }

    /// isFrameBuffer(fullscreenlayer/composelayer) 빌보드 합성: 후처리 결과(srcTex)를 **화면정렬 풀스크린
    /// NDC 쿼드**로 그린다. 종전엔 encodeBillboard 가 프로젝션 픽셀 origin/size(예: 960,540 / 1920,1080)를
    /// 월드 좌표로 배치해 오프스크린에 떨어졌다(godrays 워프필드 전량 소실). 프레임버퍼 후처리는 본디
    /// 스크린공간이라 카메라 프로젝션을 우회한다. 블렌드/틴트/파이프라인은 encodeBillboard 와 동일(over/additive).
    func encodeFullscreenComposite(_ bb: Billboard3D, texture: MTLTexture,
                                   into enc: MTLRenderCommandEncoder, device: MTLDevice,
                                   over: MTLRenderPipelineState) {
        guard let vbuf = bb.scratchQuad.load(Self.fullscreenCompositeVertices(), device: device) else { return }
        var u2 = MeshUniform(
            mvp: matrix_identity_float4x4, model: matrix_identity_float4x4,
            normalMatrix: matrix_identity_float4x4, tint: bb.tint,
            material: SIMD4(bb.roughness, bb.metallic, bb.alphaCutoff, 0),   // w=0 = unlit(프레임버퍼는 라이팅 미대상)
            specularTint: SIMD4(bb.specularTint.x, bb.specularTint.y, bb.specularTint.z, 0),
            rim: .zero)  // unlit 이라 mf_main 이 라이팅 루프 전체를 스킵 — rim/gradient 무관(F274)
        u2.extra.w = coverage3D.active ? 1 : 0
        let base = bb.additive ? (meshPipelineAdditive ?? over) : over
        enc.setRenderPipelineState(coverage3D.pipeline(base, covered: bb.alphaCutoff > 0))
        // 프레임버퍼 합성은 깊이 무관(스크린공간) — 항상 그리되 깊이 미기록.
        if let ds = meshDepthState(test: false, write: false, device: device) { enc.setDepthStencilState(ds) }
        enc.setCullMode(.none)
        enc.setVertexBuffer(vbuf, offset: 0, index: 0)
        enc.setVertexBytes(&u2, length: MemoryLayout<MeshUniform>.stride, index: 1)
        enc.setFragmentBytes(&u2, length: MemoryLayout<MeshUniform>.stride, index: 1)
        enc.setFragmentTexture(texture, index: 0)
        // gradientTex 인자 자리만 채움(unlit 이라 mf_main 이 절대 샘플하지 않음) — mesh 루프와 동일 관례.
        enc.setFragmentTexture(texture, index: 2)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
    }

    /// 파티클 시스템이 얹힌 노드의 월드행렬(부모 체인 · 스케일 포함, 열우선).
    /// `encode3DParticles` 의 드로우 행렬(`pWorld * modelMatrix(origin3D,angles3D,scale3D)`)과 **같은 식**이다 —
    /// 시뮬 기저와 드로우 배치가 갈리면 조용히 어긋나므로 한 곳에 둔다. 가시성 판정은 여기서 하지 않는다
    /// (비가시는 드로우를 막을 뿐 시뮬은 계속 돈다 — 기존 `stepParticleSnapshots` 규약).
    static func particleWorldMatrix(_ sys: GPUParticleSystem, parentWorld: simd_float4x4) -> simd_float4x4 {
        parentWorld * Scene3DMath.modelMatrix(origin: sys.origin3D, angles: sys.angles3D, scale: sys.scale3D)
    }

    /// 이 def(자손 링크 포함) 중 하나라도 `ParticleSimulator.worldBasis` 를 **실제로 소비**하는가.
    ///
    /// 소비 조건은 `bakeMovementGravity` 의 게이트 그대로다: `movement` 오퍼레이터 `flags & 1`(월드 중력)
    /// **이면서** 그 시스템의 최상위 `flags & 1`(worldspace)이 꺼져 있을 것. 실물도 두 비트를 연달아 본다
    /// (`test byte [r14+0x1c], 1` @0x14023fde2 → `test byte [rsi+0x20], 1` @0x14023fde9 — 둘 중 하나만
    /// 어긋나도 원본 중력이 그대로 실린다).
    ///
    /// 게이트를 통과하지 못하면 **대입 자체를 건너뛴다** — `worldBasis` 는 항등으로 남고 `didSet` 도 안
    /// 불려 `movementGravity` 재구움조차 없다(비-대상 시스템 산술 비트동일).
    ///
    /// 자손까지 보는 이유: `ParticleSimulator.makeInstance` 가 자식 sim 을 만들 때 부모의 `worldBasis` 를
    /// 복사한다(같은 오브젝트에 얹히므로). 루트가 조건에 안 맞아도 자식이 맞으면 루트에 심어야 전달된다.
    /// `depth` 는 순환 링크가 없다는 전제의 안전판이다(파스는 트리를 만들지만 방어).
    static func particleNeedsWorldBasis(_ def: ParticleSystemDef, depth: Int = 0) -> Bool {
        if def.flags & 1 == 0 {
            for op in def.operators {
                if case let .movement(_, _, flags) = op, flags & 1 != 0 { return true }
            }
        }
        guard depth < 8 else { return false }
        return def.children.contains { particleNeedsWorldBasis($0.def, depth: depth + 1) }
    }

    /// 루트 sim 에 오브젝트 월드 기저를 먹인다(`docs/re/particle-world-basis.md`).
    ///
    /// 실물은 시뮬 VM 의 `movement` 핸들러에서 파티클 시스템이 얹힌 노드의 **월드 4×4**(변환 스택 top,
    /// `[[psys+0] + 0x30]` — 0x14023fdef–0x14023fdf9)를 통째로 읽어 16바이트 블록 0..2 의 앞 3성분만
    /// 촘촘한 3×3 으로 복사하고(0x1400dd7d0 — `mov` 9회뿐인 순수 복사, 정규화·역행렬 없음)
    /// `out.c = dot(row_c, v)`(0x1401f87e0)로 곱한다. 그래서:
    ///   • **행우선**, 행 c = 로컬 축 c 의 월드 이미지 → Waple 열우선 월드행렬의 **열** c 와 같다.
    ///   • **스케일 포함**(정규화 코드가 없다 — 회전만 뽑는 경로가 아니다).
    ///   • **부모 체인 포함**(그 4×4 는 씬그래프 변환 스택의 top: push 가 부모 top 을 복제하고
    ///     `out = local · parent`(0x14005ecb0)로 눌러 쓴다 — 0x14022efcc–0x14022f02d·0x1402375f5–0x140237667).
    /// 그래서 여기서도 `m` 을 정규화하지 않고 열을 그대로 넘긴다.
    ///
    /// 단 그 합성은 **무조건이 아니다**: 0x14023761b 이 시스템 worldspace 비트를 먼저 보고, 켜져 있으면
    /// 부모 top 을 합성하지 않고 그 시스템 인스턴스의 4×4(`psys+0x3a0`)를 top 에 통째로 덮어쓴다
    /// (0x140237628–0x140237646). 우리 게이트는 worldspace 를 배제하므로 이 분기에는 닿지 않는다 — 즉
    /// `worldBasis` 를 먹는 시스템의 top 은 항상 `parent · local` 전체 체인이다.
    /// (worldspace 쪽 **드로우** 규약은 2026-08-21 에 확정했다 — 렌더는 top 을 렌더 패스의 stack0 루트
    /// `ctx+0xAF0` 으로 덮어써 오브젝트 변환을 통째로 버린다. 근거는 `particle3DVertices` 주석과
    /// `docs/re/particle-world-basis.md` §6.)
    ///
    /// **`[rsi]`/`[rbx]` 는 씬 오브젝트가 아니라 그래픽스 컨텍스트다** — 변환 스택은 컨텍스트에 산다
    /// (베이스 ctx+0x2F0/0x4F0/0x6F0, top 포인터 ctx+0x30/0x38/0x40 — 0x14017c6e0–0x14017c739). 스택이
    /// "월드"를 담는다는 것은 **업데이트 단계**의 성질이다: 그때 stack0 루트는 항등(0x14017d56c–0x14017d60f)
    /// 이라 top = 순수 월드행렬이다. 렌더 패스는 stack0 루트를 뷰 행렬로 갈아끼우지만(0x1401ecc30) 진입 시
    /// top 을 저장하고 종료 시 복원하므로(0x1401ecb6c–0x1401ecbdc ↔ 0x1401eceaf–0x1401ecebf) 시뮬이 보는
    /// 값은 오염되지 않는다. 오퍼레이터 VM(0x14023fbc0)은 시뮬 스텝(0x140236cd0)에서만 불리고 렌더
    /// 경로(0x1402366f0)는 그것을 부르지 않는다 — 그래서 `worldBasis` 는 뷰가 섞이지 않은 월드 기저다.
    ///
    /// **행/열 규약을 확정한 근거**(추론이 아니라 관측): 실물이 *같은* 4×4 를 두 조각으로 쪼개는 자리가
    /// 있다 — 0x140238dd6 이 블록 0..2 를 0x1400dd7d0 으로 기저 3×3 으로 뽑고, 곧바로 0x140238de4 가
    /// `Matrix::block(3)`(0x14005f600, `m + 16*i`)로 블록 3 을 집어 그 앞 3성분을 **위치**로 읽는다
    /// (0x140238de9–0x140238df4). 즉 실물 4×4 의 바이트 배치는 `블록0..2 = 기저 | 블록3 = 병진` 이고,
    /// 이는 Waple `simd_float4x4`(열우선: columns.0..2 = 기저, columns.3 = 병진)와 **바이트 동일**이다.
    /// 그래서 바이트 {0,4,8}/{0x10,0x14,0x18}/{0x20,0x24,0x28} = `m.columns.0/1/2 .xyz` 로 그대로 대응한다
    /// (셰이더 `mul` 규약 `spec/engine/mul-convention.json` 은 업로드 측 전치 때문에 근거가 못 된다 —
    /// 실제로 0x1401928e0 이 백엔드 플래그로 4×4 를 전치해 올린다. CPU 배치만이 증거다).
    ///
    /// 소비처가 하나뿐이라는 것도 확인했다 — 0x1401f87e0 의 호출자는 전 바이너리에서 0x14023fe13 **1건**이다.
    /// 그래서 `worldBasis` 가 `bakeMovementGravity` 말고 다른 데로 새지 않는다.
    ///
    /// 비유한 성분(스크립트가 NaN 을 낸 origin/angles/scale)이면 대입을 건너뛴다 — 굽힌 중력이 NaN 이면
    /// 파티클이 통째로 사라져 "회전 미적용" 보다 훨씬 나쁘게 틀린다. 스케일 0 은 여기 안 걸리고 중력을
    /// 0 으로 접는데, 실물도 가드가 없어 같은 0 을 내므로 그대로 둔다(의도된 일치).
    ///
    /// **동봉 도달 0** — 이 배선으로 화면이 바뀌는 동봉 씬은 없다(측정은 위 md 문서 §4).
    func applyParticleWorldBasis(rootIdxs: [Int], nodes: [Int: Scene3DMath.Node]) {
        for i in rootIdxs where Self.particleNeedsWorldBasis(particleSystems[i].def) {
            var parentWorld = matrix_identity_float4x4
            if let pid = particleSystems[i].parent3D,
               let pw = Scene3DMath.worldMatrix(id: pid, nodes: nodes) {
                parentWorld = pw.matrix
            }
            let m = Self.particleWorldMatrix(particleSystems[i], parentWorld: parentWorld)
            let c0 = SIMD3<Float>(m.columns.0.x, m.columns.0.y, m.columns.0.z)
            let c1 = SIMD3<Float>(m.columns.1.x, m.columns.1.y, m.columns.1.z)
            let c2 = SIMD3<Float>(m.columns.2.x, m.columns.2.y, m.columns.2.z)
            guard [c0, c1, c2].allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }) else { continue }
            particleSystems[i].sim.worldBasis = ParticleWorldBasis(worldColumns: c0, c1, c2)
        }
    }

    /// 3D 파티클 시뮬을 진행해 시스템별 스냅샷을 낸다(드로우/Metal 과 분리 — 유닛 테스트·캡처 재현 공용).
    /// - liveDelta 지정(라이브): 클램프된 프레임 dt 로 **이어가기**. draw() 가 dt 를 ≤0.05 로 클램프하므로
    ///   가림/절전 갭 후에도 프레임당 유한 스텝(서브스텝 상한 dtCap)만 밟는다 — time-clock 무제한 캐치업 금지(감사 C1).
    /// - liveDelta=nil(캡처): particle3DClock(프레시 마운트/캡처 시작=0) → time 까지 전량 서브스텝 = 0→t 결정적
    ///   리플레이(2D 캡처 입도와 동일 — 방출/이동 반영). captureFrames 가 라이브 sim 을 프레시로 리셋해 재현 보장(I1).
    /// 루트만 스텝, 자식/손자(F178: 임의 깊이)는 루트 sim.descendantDisplay(경로 기반). 밟은 서브스텝
    /// 수를 particle3DLastStepCount 에 기록(테스트 관측).
    /// - nodes: 3D 노드 맵(`encode3DParticles` 가 넘기는 `nmap`). `sim.worldBasis` 배선에만 쓴다 —
    ///   기본 `[:]` 는 3D 노드 계층을 모르는 호출부(유닛 테스트)를 위한 값이고, 그 경우 부모 체인이
    ///   빠진 로컬 행렬만으로 기저를 만든다(게이트를 통과한 시스템에서만 발생).
    func stepParticleSnapshots(time: Float, liveDelta: Float?,
                               nodes: [Int: Scene3DMath.Node] = [:]) -> [[Particle]] {
        let dtCap: Float = 1.0 / 30.0
        var snaps = [[Particle]](repeating: [], count: particleSystems.count)
        let rootIdxs = particleSystems.indices.filter { particleSystems[$0].childOf == nil }
        particle3DLastStepCount = 0
        guard !rootIdxs.isEmpty else { return snaps }
        applyParticleWorldBasis(rootIdxs: rootIdxs, nodes: nodes)
        // 라이브(liveDelta 지정)=클램프 dt 이어가기(유한), 캡처(nil)=clock→time 리플레이. clock 은 캡처만 전진.
        let delta = liveDelta ?? (time - particle3DClock)
        guard delta.isFinite, delta <= OffscreenCapture.maximumSceneTime else { return snaps }
        var acc = max(0, delta)
        // 라이브(liveDelta≠nil)만 오디오반응 주입 — 캡처(nil)는 프레시 sim 무음 재현 → A/B 비트동일.
        if liveDelta != nil, hasAudio { for i in rootIdxs { particleSystems[i].sim.currentAudio = currentSpectrum } }
        var steps = 0
        if acc > 1e-5 {
            while acc > 1e-5 && steps < 20_000 {
                let s = min(dtCap, acc)
                let remaining = acc - s
                guard remaining < acc else { break }
                for i in rootIdxs { snaps[i] = particleSystems[i].sim.step(s) }
                acc = remaining
                steps += 1
            }
            if liveDelta == nil { particle3DClock = time }
        } else {
            for i in rootIdxs { snaps[i] = particleSystems[i].sim.step(0) }   // 정지/재드로 — 현재 스냅샷 재방출.
        }
        // F178(E1-③): 임의 깊이 — 루트까지 경로를 모아 descendantDisplay 로 조회(순서 무관, 루트
        // childStates 를 직접 재귀 탐색하므로 이 루프의 i 순서가 부모/자식 순일 필요가 없다).
        for i in particleSystems.indices {
            if let (root, path) = particleDescendantPath(from: i) {
                snaps[i] = particleSystems[root].sim.descendantDisplay(path: path)
            }
        }
        particle3DLastStepCount = steps
        return snaps
    }

    /// 3D 씬 파티클을 원근 카메라-페이싱 빌보드로 드로우한다(encode3D 의 메시/빌보드 패스 뒤, 같은 인코더).
    /// - 시뮬: stepParticleSnapshots(time:liveDelta:) 로 진행(라이브 = 클램프 dt 이어가기, 캡처 = clock→time 리플레이).
    /// - 배치: 월드행렬 M = 부모월드(nmap, 서브트리 가시성 존중) · modelMatrix(origin3D,angles3D,scale3D).
    ///   부모 서브트리 비가시 또는 정적 visible=false 면 시스템 전체 스킵(WE 가시성 시맨틱 — 예: 3737268876
    ///   횃불은 부모 "Torches" 정적 비가시라 드롭이 정답).
    /// - 렌더: 파티클 로컬 pos 를 M 으로 월드 변환 → 카메라 right/up 으로 쿼드 전개 → viewProj. 뎁스는
    ///   read-only(메시에 가려짐, 미기록 — WE 투명 관례). 블렌드는 머티리얼(additive/translucent) 재사용.
    /// M(④): fog — 씬 포그가 실제로 활성(frame 레벨)일 때만 fog 파이프라인을 태운다. 비활성 씬은 종전
    /// particle3DAdditive/Translucent(pf_main) 그대로라 완전 무회귀(코드 경로 자체가 안 바뀜).
    func encode3DParticles(time: Float, liveDelta: Float?, viewProj: simd_float4x4,
                           right: SIMD3<Float>, up: SIMD3<Float>,
                           nmap: [Int: Scene3DMath.Node],
                           fog: Particle3DFogUniform, fogActive: Bool,
                           targetSize: SIMD2<Float> = SIMD2(repeating: 1),
                           into enc: MTLRenderCommandEncoder, device: MTLDevice) {
        guard !particleSystems.isEmpty else { return }
        // nmap 을 넘기는 이유: 스텝 직전에 루트 sim 의 worldBasis(오브젝트 월드 기저)를 먹여야
        // `movement` 의 월드 중력이 로컬로 변환된다. 대상이 아닌 시스템은 대입 자체를 건너뛴다.
        let snaps = stepParticleSnapshots(time: time, liveDelta: liveDelta, nodes: nmap)
        // ── 드로우(씬 order 오름차순 — 뎁스가 메시 가림 처리, 파티클 간 정렬은 미적용: WE depth-sort 근거 없음). ──
        guard let dstate = meshDepthState(test: true, write: false, device: device) else { return }
        var vp = viewProj
        var fogUniform = fog
        let dbg = Self.debugFlag("WAPLE_PARTICLE3D_DEBUG")
        var drawn = 0, skipInvis = 0, skipParent = 0, skipEmpty = 0
        for idx in particleSystems.indices.sorted(by: { particleSystems[$0].order < particleSystems[$1].order }) {
            let sys = particleSystems[idx]
            // 정적 visible=false(스크립트 미평가 — ponytail). 3D 경로는 파티클 visible 스크립트를 아예
            // 평가하지 않으므로 WE thisLayer.play/pause 방출 게이트도 여기선 미배선이다(2D 전용 —
            // particleScriptVisible 참조). 실물 3737268876(rainfall/rain_impact)이 이 갭에 해당한다.
            guard sys.visible3D else { skipInvis += 1; continue }
            var pWorld = matrix_identity_float4x4
            if let pid = sys.parent3D {
                guard let pw = Scene3DMath.worldMatrix(id: pid, nodes: nmap), pw.visible else { skipParent += 1; continue }
                pWorld = pw.matrix
            }
            let m = Self.particleWorldMatrix(sys, parentWorld: pWorld)
            let snapshot = snaps[idx]
            guard !snapshot.isEmpty else { skipEmpty += 1; continue }
            drawn += 1
            enc.setDepthStencilState(dstate)
            enc.setCullMode(.none)
            if let shader = sys.customShader,
               drawParticleShader(shader, system: sys, particles: snapshot, time: time,
                                  model: m, projection: viewProj, right: right, up: up,
                                  eye: SIMD3(fog.eye.x, fog.eye.y, fog.eye.z),
                                  target: SIMD4(targetSize.x, targetSize.y, targetSize.x, targetSize.y),
                                  into: enc) { continue }
            let useFog = fogActive && sys.foggy
            let pipe: MTLRenderPipelineState?
            if useFog {
                pipe = sys.blendAdditive ? particle3DFogAdditive : particle3DFogTranslucent
            } else {
                pipe = sys.blendAdditive ? particle3DAdditive : particle3DTranslucent
            }
            guard let pipe else { continue }
            let covered = sys.def.material?.blend == .alphaToCoverage
            enc.setRenderPipelineState(coverage3D.pipeline(pipe, covered: covered))
            enc.setVertexBytes(&vp, length: MemoryLayout<simd_float4x4>.stride, index: 1)
            if useFog {
                // C4-(ii): overbright — FogU3D.eye.w 는 거리 계산에 쓰이지 않는 패딩이라 재사용(기본 1).
                fogUniform.eye.w = sys.overbright
                enc.setFragmentBytes(&fogUniform, length: MemoryLayout<Particle3DFogUniform>.stride, index: 0)
            } else {
                // C4-(ii): pf_main(2D 경로와 공유) buffer 0 = overbright(기본 1 — 비트동일).
                var overbright = sys.overbright
                enc.setFragmentBytes(&overbright, length: MemoryLayout<Float>.stride, index: 0)
            }
            func draw(_ particles: [Particle], system: GPUParticleSystem, paged: Bool) {
                var verts = particle3DVertices(particles, system, m: m, right: right, up: up,
                                                eye: SIMD3(fog.eye.x, fog.eye.y, fog.eye.z))
                if covered {
                    ParticleShaders.setCoverage(&verts, stride: ParticleShaders.vertexFloats3D, multisampled: coverage3D.active)
                }
                let vertexCount = verts.count / ParticleShaders.vertexFloats3D
                guard vertexCount > 0 else { return }
                // Separate buffers keep later batches from overwriting an earlier draw in this encoder.
                let buffer = paged ? verts.withUnsafeBytes {
                    device.makeBuffer(bytes: $0.baseAddress!, length: $0.count)
                } : system.scratch.load(verts, device: device)
                guard let buffer else { return }
                enc.setVertexBuffer(buffer, offset: 0, index: 0)
                enc.setFragmentTexture(system.texture, index: 0)
                enc.setFragmentTexture(system.nextTexture ?? system.texture, index: 3)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertexCount)
            }
            if let batches = pagedParticleBatches(snapshot, system: sys, device: device) {
                for batch in batches { draw(batch.particles, system: batch.system, paged: true) }
            } else {
                draw(snapshot, system: sys, paged: false)
            }
        }
        if dbg { NSLog("%@", "[Particle3D] t=\(time) drawn=\(drawn) skipInvis=\(skipInvis) skipParent=\(skipParent) skipEmpty=\(skipEmpty) of \(particleSystems.count)") }
    }

    /// 파티클 스냅샷 → 월드공간 카메라-페이싱 쿼드 정점
    /// (정점당 `ParticleShaders.vertexFloats3D` = 13 float: `world.xyz, u0,v0, rgba, u1,v1, blend, pad`).
    /// 꼬리 4 슬롯은 2D 와 **뜻이 같은** `SPRITESHEETBLEND` 크로스페이드다 — 두 경로가 갈리면
    /// 같은 파티클 def 가 2D/3D 마운트에 따라 다르게 보인다(`docs/re/sprite-occlusion.md` §11.3).
    /// 월드 중심 = m · 파티클 로컬 pos(F731: def.flags worldspace 시 m 우회 직결 — 실물도 오브젝트 변환을
    /// 통째로 버린다, 아래 F731 블록의 0x14023670c/ctx+0xAF0 근거). 반경 = 0.5·size·(m 열0 길이)
    /// — in-plane 스케일만 크기에 반영, z 스케일(예: speedline 0.6)은 위치에 이미 m 으로 반영됨.
    /// 세로 = 반경·texRatio(WE ComputeParticlePosition). 쿼드 배향 = def.orientation(F732).
    /// Ribbon vertices use the same projection, depth, sprite page and fog bindings as 3D sprites.
    func particle3DVertices(_ snapshot: [Particle], _ sys: GPUParticleSystem,
                            m: simd_float4x4, right: SIMD3<Float>, up: SIMD3<Float>,
                            eye: SIMD3<Float>? = nil) -> [Float] {
        var verts: [Float] = []
        verts.reserveCapacity(snapshot.count * 6 * ParticleShaders.vertexFloats3D)
        // F731(S-23): def.flags **값 1**(= bit0, worldspace) — 파티클 pos 가 이미 월드 좌표라 오브젝트
        // 변환 m 을 우회해 직결한다(크기도 월드 단위 → colScale=1). 값 4(= bit2, perspective)는 3D 경로가
        // viewProj 원근 투영을 내재해(멀수록 작아짐이 자동) 추가 z-스케일이면 이중 원근 — 여기선 의도적으로
        // 미적용(실소비처는 직교 2D 경로, 오역보다 폴터).
        //
        // **실물 확정(2026-08-21, `docs/re/particle-world-basis.md` §6).** WE 의 파티클 드로우는 CPU 에서
        // 위치를 만지지 않는다 — 정점 셰이더 `genericparticle.vert` 가 `gl_Position =
        // mul(vec4(ComputeParticlePosition(...),1), g_ModelViewProjectionMatrix)` 로 `a_Position`(= 시뮬이
        // 적재한 파티클 위치 SoA)을 그대로 모델뷰에 태운다. 그래서 "worldspace 드로우 규약"은 곧 그
        // 모델뷰가 무엇이냐다.
        //
        // 파티클 시스템 render vfunc(vtable `0x140491600` → 0x140236600)는 stack0 을 push 하고
        // `top = 부모top · 자기로컬`(0x140236697, 0x14005ecb0)로 눌러 쓴 뒤 0x1402366f0 을 부른다.
        // 그 첫 분기가 이것이다:
        //   0x14023670c  test byte [rcx+0x20], 1      ; 시스템 worldspace 비트
        //   0x140236718  je   0x14023674c             ; 꺼짐 → 손대지 않음(부모·자기 합성 유지)
        //   0x14023671d  movups xmm0, [rax+0xAF0]     ; 켜짐 → ctx+0xAF0 의 4×4 를
        //   0x140236728  movups [rdx], xmm0 …         ;        stack0 top 에 통째로 덮어씀
        // `ctx+0xAF0` 은 **렌더 패스의 stack0 루트 스냅샷**이다 — 컨텍스트 생성 시 항등(0x14017cbbf–
        // 0x14017cc0a, 세 스택 베이스 ctx+0x2F0/0x4F0/0x6F0 도 같은 자리에서 항등 0x14017d56c–0x14017d60f),
        // 씬 패스 진입 직후 `ctx+0xAF0..0xB2F := *[ctx+0x30]` 로 루트를 떠 두고(0x1401ecd03–0x1401ecd2b,
        // 패스 변종 0x1402083dd–0x140208405), 패스 종료 시 다시 항등(0x1401ececb–0x1401ecf20 —
        // `mov qword ptr [rax + 0xaf0], 0x3f800000` 부터 `mov dword ptr [rax + 0xb2c], 0x3f800000`
        // 까지, 다음 명령이 0x1401ecf20 `mov rax, [rsi + 0xc8]`. 함수는 0x1401ecb20–0x1401ecfd7).
        // [VA-정정] 2026-08-21 — 종전 표기 0x1401ecece–0x1401ecf1c 는 양 끝이 다 명령 내부였다(시작 +3 · 끝 +6).
        // 2D 정사영 패스에서 그 루트는 `inverse(씬 루트 4×4)` = **뷰 행렬**임이 보인다(0x1401ecbf8 의
        // vfunc `+0x80` → 0x14005f730 역행렬 → 0x1401ecc30 이 stack0 베이스에 기록; stack1 베이스는 항등,
        // stack2 베이스는 ortho `[vtbl+0x18]` @0x1401eccf9). 3D 패스는 `[scene+0x304] & 2` 로 이 셋업을
        // 건너뛰고(0x1401ecb54/0x1401ecbef) 호출자가 세운 루트를 그대로 뜬다.
        //
        // 어느 경우든 `ctx+0xAF0` 에는 **오브젝트 변환이 한 조각도 안 들어간다**(부모 체인도, 자기 로컬도).
        // 즉 worldspace 파티클의 modelview = 패스 루트(뷰)뿐이고 model 부분은 항등 — pos 는 **순수 월드
        // 좌표**로 소비된다. 여기 `center = p.pos` + `colScale = 1`(뷰는 강체라 크기도 월드 단위)이 그
        // 규약과 일치한다. 비-worldspace 갈래는 실물이 손대지 않는 쪽이라 종전 `m` 경로 그대로다.
        //
        // 교차검증: 같은 "합성 대신 치환" 규칙이 시뮬 쪽에도 있다 — 자식 인스턴스 순회가 worldspace 면
        // `top := psys+0x3a0`(0x140237626–0x140237646 · 0x14023b0f4–0x14023b11f), 아니면 `top ·= psys+0x3a0`
        // (0x14023764c · 0x14023b121). 그 `psys+0x3a0` 를 굽는 0x14022a360 은 worldspace 갈래에서
        // `inverse(top)` 을 곱해(0x14022a46f–0x14022a482) **절대좌표**로 저장한다. 업데이트 단계의 stack0
        // 루트는 항등이므로 그 "절대"가 곧 월드다. 렌더가 top 을 패스 루트로 되돌리는 것이 이 규약의
        // 반대쪽 짝이다.
        //
        // **[미해결]** 실물의 worldspace *방출* 위치가 오브젝트 월드행렬을 이미 머금는지는 확정 못 했다.
        // 방출 셋업(0x140238c8f)은 worldspace 면 위치 변환을 항등으로 두고(0x140238c7a/0x140238c83 →
        // 0x14005f680, xmm1=xmm12=1.0), 아니면 `inverse(stack0 top)` 으로 둔다(0x140238cc8 → 0x14005f730)
        // — 에미터 4×4(`emitter+0xb8`, 컨트롤포인트 노드 `+0x18` 에서 복사 0x14023adf3)가 절대좌표라야
        // "worldspace=월드 방출 / 아니면 로컬 방출"이 성립하는데, 그 컨트롤포인트 행렬까지는 안 따라갔다.
        // Waple `ParticleSimulator` 는 worldspace 여부와 무관하게 **에미터 로컬**로 방출하므로, 만약
        // 실물이 월드 방출이라면 두 구현은 오브젝트 월드행렬이 항등일 때만 일치한다. 동봉 camera3D 12씬의
        // 파티클 마운트 4건은 **전부 비-worldspace**(도달 0)라 이 갭으로 바뀌는 동봉 그림은 없고, 고칠
        // 자리도 드로우가 아니라 **방출**(WapleCore)이라 여기서는 손대지 않았다.
        let worldspace = (sys.def.flags & 1) != 0
        let colScale = worldspace ? Float(1) : simd_length(SIMD3(m.columns.0.x, m.columns.0.y, m.columns.0.z))
        // F732(S-26): def.orientation — screen(기본)은 전달된 right/up 그대로(기존 폴터 비트동일).
        // upright/fixed(axis) 는 축 고정 빌보드: 쿼드 up 을 축에 고정하고 시선에 수직인 right 로 전개
        // (upright = 축 (0,1,0) 특례). viewDir = cross(up, right) — right=cross(fwd,refUp)·up=cross(right,fwd)
        // 의 삼중곱 정리로 fwd 복원. 시선∥축 퇴화 시 screen 폴터(NaN 방지 — 오역보다 폴터).
        var axisRight = right, axisUp = up
        let lockAxis: SIMD3<Float>?
        switch sys.def.orientation {
        case .screen: lockAxis = nil
        case .upright: lockAxis = SIMD3(0, 1, 0)
        case .fixed(let a): lockAxis = SIMD3(a.x, a.y, a.z)
        }
        if let ax = lockAxis, simd_length_squared(ax) > 1e-12 {
            let an = simd_normalize(ax)
            let r = simd_cross(simd_cross(up, right), an)
            if simd_length_squared(r) > 1e-8 { axisRight = simd_normalize(r); axisUp = an }
        }
        let forward = simd_cross(axisUp, axisRight)
        let ribbonEye = lockAxis == nil ? eye : nil
        if case .rope = sys.def.renderer {
            appendParticleRibbon(snapshot, system: sys, world: m, eye: ribbonEye, forward: forward, into: &verts)
            return verts
        }
        for p in snapshot {
            if case .ropeTrail = sys.def.renderer,
               appendParticleRibbon([p], system: sys, world: m, eye: ribbonEye, forward: forward, into: &verts) {
                continue
            }
            let center: SIMD3<Float>
            if worldspace { center = p.pos }
            else {
                let wp = m * SIMD4<Float>(p.pos.x, p.pos.y, p.pos.z, 1)
                center = SIMD3(wp.x, wp.y, wp.z)
            }
            // UV + 종횡비: 스프라이트시트면 현재 프레임 서브렉트(2D appendQuad 미러), 아니면 전체 텍스처.
            var uv: [(Float, Float)] = [(0, 0), (1, 0), (1, 1), (0, 1)]
            // 크로스페이드 짝(기본 = 현재 프레임 · blend 0 → `mix` 항등 → 종전과 비트동일).
            var uvNext = uv
            var blend: Float = 0
            var ratio = sys.texRatio
            if !sys.frames.isEmpty {
                let fc = sys.frames.count
                let pair = Self.framePair(for: p, system: sys)
                let cur = sys.frames[max(0, min(fc - 1, pair.current))]
                let nxt = sys.frames[max(0, min(fc - 1, pair.next))]
                let q0 = TexImage.sheetFrameQuadUV(cur, textureWidth: sys.texture.width, textureHeight: sys.texture.height)
                let nextTexture = sys.nextTexture ?? sys.texture
                let q1 = TexImage.sheetFrameQuadUV(nxt, textureWidth: nextTexture.width, textureHeight: nextTexture.height)
                uv = (0..<4).map { q0.corner($0) }
                uvNext = (0..<4).map { q1.corner($0) }
                blend = pair.blend
                ratio = q0.ratio      // 쿼드 기하는 하나 — 현재 프레임 것만(2D 형제와 같은 근거).
            }
            let hw = p.size * colScale * 0.5
            let hh = hw * ratio
            guard hw > 0, hw.isFinite, hh.isFinite else { continue }
            // 3축 회전(WE ComputeParticleTangents) — 상세는 particleTangents 주석 참조.
            let (rRight, rUp) = Self.particleTangents(rotation: p.rotation,
                                                      right: axisRight, up: axisUp)
            var r = rRight * hw, u = rUp * hh
            if case .spriteTrail = sys.def.renderer {
                // common_particles.h ComputeParticleTrailTangents uses the local speed, then
                // orients the long v-axis along motion and its cross section towards the eye.
                let speed = simd_length(p.vel)
                let transformed = m * SIMD4(p.vel.x, p.vel.y, p.vel.z, 0)
                let velocity = worldspace ? p.vel : SIMD3(transformed.x, transformed.y, transformed.z)
                let side = simd_cross(eye.map { center - $0 } ?? forward, velocity)
                let sideLength = simd_length(side), velocityLength = simd_length(velocity)
                let stretch = sys.def.renderer.spriteTrailStretch(speed: speed)
                if speed.isFinite, velocityLength > 1e-6, velocityLength.isFinite,
                   sideLength > 1e-6, sideLength.isFinite, stretch.isFinite {
                    r = side * (hw / sideLength)
                    u = velocity * (hh * stretch / velocityLength)
                }
            }
            let tl = center - r + u, tr = center + r + u, br = center + r - u, bl = center - r - u
            let cr = p.color.x, cg = p.color.y, cb = p.color.z, al = p.alpha
            // 13 float: world.xyz, u0,v0, rgba, u1,v1, blend, pad(0 — pv3d_* 미참조).
            func v(_ pt: SIMD3<Float>, _ uu: (Float, Float), _ u2: (Float, Float)) {
                verts.append(contentsOf: [pt.x, pt.y, pt.z, uu.0, uu.1, cr, cg, cb, al, u2.0, u2.1, blend, 0])
            }
            v(tl, uv[0], uvNext[0]); v(tr, uv[1], uvNext[1]); v(br, uv[2], uvNext[2])
            v(tl, uv[0], uvNext[0]); v(br, uv[2], uvNext[2]); v(bl, uv[3], uvNext[3])
        }
        return verts
    }
}

extension SceneRenderer {
    /// 파티클 3축 회전 → 빌보드 접선 기저(WE `common_particles.h:21-40` `ComputeParticleTangents`).
    ///
    /// WE 는 `Rz·Rx·Ry` 를 만들어 화면 배향 기저에 곱하고 거기서 right/up 을 뽑는다.
    /// x·y 는 빌보드를 화면 밖으로 기울이는(foreshortening) 성분이라, z(롤)만 쓰면
    /// 저작값이 폐기된다 — 코퍼스에서 x|y ≠ 0 을 저작한 씬이 33개다
    /// (rotationrandom·angularvelocityrandom).
    ///
    /// ⚠️ **다만 이 함수를 부르는 곳은 3D 파티클 경로뿐이고, 3D 모델과 파티클을 동시에 가진
    /// 씬은 코퍼스에 5개다.** 그래서 골든 픽셀은 이 수정으로 움직이지 않았다(FAIL 14 불변).
    /// 33씬 대부분은 2D 평면 쿼드 경로(`SceneRendererFrameEncoder.appendQuad`)로 그려지는데,
    /// 거기서는 out-of-plane 회전을 표현할 좌표계가 없다 — 2D 경로에 적용하려면 코너 계산을
    /// 평면에서 3D 로 올리는 구조 변경이 선행돼야 한다(별도 작업).
    ///
    /// **행렬 곱을 손으로 전개하지 않는다.** 한 번 전개했다가 부호를 틀렸고 수치 대조로 잡았다.
    /// 전개식은 검산 없이 맞는지 알 수 없고 다음 사람도 같은 함정에 빠진다 — WE 소스와 1:1로
    /// 읽히는 형태를 남긴다. `simd_float3x3(columns:)` 는 GLSL `mat3(...)` 와 인자 순서가 같다.
    static func particleTangents(rotation: SIMD3<Float>,
                                 right: SIMD3<Float>,
                                 up: SIMD3<Float>) -> (right: SIMD3<Float>, up: SIMD3<Float>) {
        let rc = SIMD3<Float>(cos(rotation.x), cos(rotation.y), cos(rotation.z))
        let rs = SIMD3<Float>(sin(rotation.x), sin(rotation.y), sin(rotation.z))
        let mZ = simd_float3x3(columns: (SIMD3(rc.z, -rs.z, 0), SIMD3(rs.z, rc.z, 0), SIMD3(0, 0, 1)))
        let mX = simd_float3x3(columns: (SIMD3(1, 0, 0), SIMD3(0, rc.x, -rs.x), SIMD3(0, rs.x, rc.x)))
        let mY = simd_float3x3(columns: (SIMD3(rc.y, 0, rs.y), SIMD3(0, 1, 0), SIMD3(-rs.y, 0, rc.y)))
        // WE 의 `mul(a,b)` 는 HLSL 행벡터 규약이라 `b*a` 다(spec/engine/mul-convention.json).
        let m = mY * (mX * mZ)
        let r0 = SIMD3<Float>(m[0][0], m[1][0], m[2][0])   // mul(vec3(1,0,0), M)
        let r1 = SIMD3<Float>(m[0][1], m[1][1], m[2][1])   // mul(vec3(0,1,0), M)
        let fwd = simd_cross(right, up)
        return (right * r0.x + up * r0.y + fwd * r0.z,
                right * r1.x + up * r1.y + fwd * r1.z)
    }
}
