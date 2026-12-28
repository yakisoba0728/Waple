import AppKit
import MetalKit
import simd
import WapleCore

/// F4: isGeometryFlipped 재적용 훅 — AppKit 이 백킹 레이어 지오메트리를 재동기화하는 시점(창 재부모화·
/// 스페이스 전이 등)에 mount 1회 대입이 유실될 수 있어, 이 뷰가 창에 (재)부착될 때마다 멱등 재확인한다
/// (draw(in:) 진입부의 매 프레임 재확인과 이중 방어 — 여기는 정지(paused) 상태에서도 즉시 반응).
final class WapleMTKView: MTKView {
    /// `captureFrames`는 headless 큐에서도 호출되므로 거기서 AppKit의 actor-isolated `window`를
    /// 직접 읽지 않는다. view lifecycle이 메인에서 갱신하고, renderer의 인스턴스-단일-스레드
    /// 계약 아래 현재 attachment 스냅샷만 읽는다.
    nonisolated(unsafe) private(set) var wapleIsAttachedToWindow = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        wapleIsAttachedToWindow = window != nil
        let want = SceneLivePresentationFix.needsDesktopFlipY
        if layer?.isGeometryFlipped != want {
            layer?.isGeometryFlipped = want
        }
    }
}

/// [2026-08-25] `@unchecked Sendable` — 이 타입은 **인스턴스마다 한 스레드에서만** 쓰인다.
/// 라이브 인스턴스는 `RendererFactory`(@MainActor)가 만들어 메인에서만 돌고, 캡처 인스턴스는
/// 만든 큐에서만 돈다(`AppDelegate.captureSceneStill` 의 백그라운드 큐 · `SnapshotPipeline`·
/// `ProfilePipeline` 의 CLI). 두 모드가 한 인스턴스를 나눠 쓰는 경로는 없다.
///
/// 표기를 붙이는 이유는 그 규율이 **타입으로는 안 보이기** 때문이다 — `MainActor.assumeIsolated`
/// 로 감싼 콜백(시차·미디어)이 `self` 를 격리 경계 너머로 넘기고, 컴파일러는 위 문단을 읽을 수 없다.
/// 같은 근거로 `VideoRenderer`·`WebRenderer`·`MediaPoller` 가 이미 `@unchecked` 를 쓰고 있다.
///
/// [2026-08-25 툼스톤] ~~⚠️ 이 불변식이 완전하지 않은 자리가 하나 있다~~ → ~~**해소.**~~
/// **→ [2026-08-26] 그 "해소" 는 사실이 아니었다. 아래 정정 문단을 읽어라.**
/// 종전 기록: `AppDelegate.captureSceneStill` 은 `SnapshotPipeline` 의 캡처 경로와 달리
/// 포인터 핀을 걸지 않았고, 그 캡처 인스턴스는 `mount` 안에서
/// 시차 전역 모니터와(씬이 미디어 훅/아트워크를 쓰면) 미디어 폴러를 **실제로 시작했다** —
/// 둘 다 메인에서 콜백을 배달하므로 백그라운드 큐가 그 인스턴스를 쓰는 동안 메인 콜백이
/// 겹칠 수 있었다. "미디어 폴러가 5초 주기라 짧은 캡처 동안 안 불린다" 는 방어는 **첫 폴부터
/// 틀렸다** — `MediaPoller.start()` 는 타이머 등록 직후 `t.fire()` 로 즉시 폴한다(MediaPoller.swift:40).
/// 그 라운드가 고친 것은 둘이다: ① captureSceneStill 도 골든 경로와 같은 포인터 핀을 둔다
/// ② 핀이 걸려 있으면 `startMediaPollingIfNeeded` 도 시작하지 않는다.
///
/// [2026-08-26 정정] **위 툼스톤이 "해소" 라고 쓴 문단은 틀렸다 — 네 가지를 빠뜨렸다.**
/// 종전 핀은 `nonisolated(unsafe) public static var capturePointerUV` 라는 **프로세스 전역**이었고,
/// 그 doc 주석은 "마운트 전에 한 번 쓰고 그 뒤 캡처는 읽기만 하므로 동시에 바꾸는 경로가 없다" 고
/// 계약을 적어 뒀다. **그 계약이 성립하지 않았다.**
/// ① **데이터레이스** — `AppDelegate.captureSceneStill` 은 `nonisolated` 이고 백그라운드 큐에서
///    돌면서(이 파일 :2002 문단이 요구하는 F486 계약) 그 전역을 쓰는데, 같은 값을 `@MainActor` 인
///    `updateParallax`(:2232)가 읽는다. 비원자 `SIMD2<Float>?` 의 무동기 교차 접근이다.
/// ② **라이브 오염** — 핀은 프로세스 전역인데 그것이 게이트하는 대상은 **인스턴스별**이다.
///    캡처가 핀을 쥐고 있는 동안(무거운 씬은 수 초) 마운트되는 **라이브** 씬은 `!= nil` 을 보고
///    자기 포인터 모니터를 조용히 건너뛴다 — 그 배경의 커서 반응이 다음 재마운트까지 죽는다.
///    `desktopStillSync` 가 적용마다 3초 뒤 캡처를 돌리므로 드문 경로가 아니다.
/// ③ **무게이트 클릭 모니터** — 게이트는 포인터·미디어폴러 둘뿐이었고
///    `startClickMonitorIfNeeded`(:878)에는 없었다. 캡처 중에도 전역 클릭 모니터가 설치돼
///    물리 클릭이 `g_PointerState.z` 임펄스로 캡처 프레임에 구워질 수 있었다
///    (BACKLOG "캡처 경로 잔여 갭 2건" ①).
/// ④ **핀 영구 잔존** — 전역의 save/set/defer-restore 는 재진입 불가다. 동시 캡처 2건의 복원이
///    교차하면 핀이 안 풀린 채 남고, 그러면 ②가 프로세스 수명 내내 이어진다. 이건 이론상이 아니라
///    **도달 가능**했다: `captureSceneStill` 로 들어가는 백그라운드 경로가 둘이고 서로 다른 큐다 —
///    `setStillWallpaper`(메뉴, `.userInitiated` — AppDelegate:856)와 `syncDesktopStill`
///    (적용 3초 뒤 자동, `.utility` — AppDelegate:1220). 둘 다 `generateStillImages` 를 거친다.
///
/// **고친 방법: 핀을 인스턴스 소유로 내렸다**(아래 `capturePointerUV` 저장 프로퍼티 선언과 그 주석).
/// 하네스가 렌더러를 **직접 만들므로** 전역 대신 그 인스턴스에 쓰면 된다. 넷이 한꺼번에 사라진다 —
/// 교차 스레드 전역이 없어지고(①), 다른 인스턴스에 영향이 없고(②), 복원할 전역이 없어 재진입
/// 문제가 성립하지 않는다(④). ③은 같은 게이트를 클릭 모니터 머리에도 달아 막았다.
/// 인스턴스 프로퍼티가 안전한 근거는 바로 위 `@unchecked Sendable` 문단이다 — 인스턴스는
/// **한 스레드에서만** 쓰이고, 핀은 그 스레드가 `mount` 전에 한 번 쓴 뒤 읽기만 한다.
///
/// **골든 픽셀 불변**: 캡처 인스턴스는 종전과 똑같이 포인터 모니터·미디어 폴러를 건너뛰고,
/// 핀 값도 `SIMD2(0.5, 0.5)`(마우스 미구동 중앙 규약) 그대로다. 유일한 동작 변화는 ③ —
/// 캡처 중 클릭 모니터를 안 켜는 것이고, 이는 캡처에 도달하는 라이브 입력의 **순감**이다.
/// 반대로 라이브 인스턴스가 남의 캡처에 오염되지 않게 된 것이 ②의 수정이다.
public final class SceneRenderer: NSObject, @MainActor WallpaperRenderer, MTKViewDelegate, @unchecked Sendable {
    /// Metal `PBRMaterialUniforms`: exactly two float4 values (32 bytes).
    struct PBRMaterialUniforms {
        var scalars: SIMD4<Float>       // x=roughness, y=metallic
        var specularTint: SIMD4<Float>  // xyz=specular tint
    }
    /// attachment(이름 본-슬롯 부착) 스펙: 부모 퍼펫 모델 + 부착점 이름 + 부모 월드 정적 변환(베이크값 —
    /// 씬 델타 켤레 D = P∘(Y·A·Y)∘P⁻¹ 용) + 부모 animationlayers(부모 렌더와 포즈 클록 일치).
    struct PuppetAttach {
        let model: PuppetModel
        let name: String
        let parentOrigin: SIMD2<Float>
        let parentScale: SIMD2<Float>
        let parentAngle: Float
        let parentLayers: [AnimationLayer]
        let parentUID: Int
    }
    /// F722: 머티리얼 usertextures 의 시스템 미디어 키 요청 종류 — $mediaThumbnail(현재 트랙 아트워크) /
    /// $mediaPreviousThumbnail(직전 트랙 아트워크). buildDisplayTextures 가 레이어 base 를 라이브 텍스처로 교체.
    enum MediaArtworkKind { case none, current, previous }
    /// H1: 2D 레이어 커스텀 머티리얼 셰이더 파이프라인 + 바인드 플랜.
    struct CustomLayerShader {
        let pipeline: MTLRenderPipelineState
        let material: [SIMD4<Float>]                 // materialParams slot values
        let aux: [(slot: Int, tex: MTLTexture)]     // material texture slots > 0
        let texRes: [SIMD4<Float>]                   // 8 slots; slot 0 = layer texture
        let texWrap: [Float]                         // 8 × 1=clamp / 0=repeat
        let texFilter: [Float]                       // 8 × 1=nearest / 0=linear
        var scripts: [(slot: Int, engine: TextScriptEngine)]  // constant scripts
        var engineParams: [ShaderEngineParam] = []
        var materialParams: [MaterialParam] = []
        var usesAudio = false
    }
    struct GPULayer { let texture: MTLTexture; let vertexBuffer: MTLBuffer; var vertexCount: Int = 6; var projectiveDepth = SIMD4<Float>(0, 0, 1, 0); let tint: SIMD4<Float>; let parallaxDepth: SIMD2<Float>; let effects: [EffectGPU]; let texWidth: Int; let texHeight: Int; let order: Int; var uid: Int /* doc.layers 인덱스 기반 고유 키(scriptVisible 용 — order 는 중복 가능) */; let blendAdditive: Bool /* material passes[0].blending == "additive" */; var isFrameBuffer: Bool = false; var copyBackground: Bool = true /* B2-effects④: WE 컴포지션 레이어의 "배경 복사"(shim 기본 true, L1-project-scene-model.md:230) — false 면 runFrameBufferLayer 가 이펙트 체인 *입력*(chain src)만 acc(기존 누적 화면) 블릿 대신 투명에서 시작(Waple 은 compose 레이어별 자식 RT 가 없어 "자식 RT 대신 무(無)" 로 근사 — 필터형 체인엔 타당, 생성형 체인의 콘텐츠 손실까지 보장하진 않음, BACKLOG.md 참고). `_rt_FullFrameBuffer` aux 슬롯(godrays/shine COPYBG)은 이와 별개로 항상 실제 acc 스냅샷을 받는다(runFrameBufferLayer 의 fullFrame 분리) */; var def: SceneLayer? = nil /* 프로퍼티 애니메이션 있는 레이어만(per-frame 재평가용) */; var puppet: PuppetModel? = nil; var propScripts: [(key: String, engine: TextScriptEngine)] = []; var animLayerScripts: [(layerIndex: Int, key: String, engine: TextScriptEngine)] = [] /* animationlayers blend/visible/rate 바인딩 스크립트 — encodeLayer 가 per-frame 재평가해 캐스케이드에 반영. 훅 등록(buildAnimationEventTargets)도 이 인스턴스 재사용(중복 IIFE 방지) */; var materialScripts: [(key: String, engine: TextScriptEngine)] = [] /* material.constantshadervalue.scripted (roughness/metallic/speculartint) per-frame evaluation */; var initialVisible: Bool = true; var hiddenByAncestor: Bool = false /* SceneLayer.hiddenByAncestor — 영구 비가시 조상 상속. 스크립트 평가 **뒤** 드로우만 스킵(사이드이펙트 보존) */; var colorBlendMode: Int = 0 /* common_blending enum(0=normal) — !=0 이면 acc 스냅샷 블렌드 합성 */; var frames: [TexImage.TexFrame] = [] /* SPRITESHEET 콤보 레이어의 TEXS 프레임 — 비면 정지(무회귀). encodeLayer 가 씬 시간으로 프레임 UV 서브렉트 전진 */; var isLit: Bool = false /* 포워드 라이팅 대상(LIGHTING:1 + 씬 라이트). true 면 encodeLayer 가 litPipeline 사용 */; let pbrMaterial: PBRMaterialUniforms; var litRect: (SIMD4<Float>, SIMD4<Float>) = (.zero, .zero) /* [0]=(ox,oy,hw,hh) [1]=(cosA,sinA,z,0) — uv→월드 재구성용. 애니 레이어는 encodeLayer 가 per-frame 재계산 */; var video: SceneVideoLayer? = nil /* 비디오-텍스처 레이어면 프레임 공급자(그 외 nil) — buildDisplayTextures 가 프레임별 비디오 텍스처를 이 레이어에 공급 */; var attach: PuppetAttach? = nil /* attachment(이름 본-슬롯 부착) — 부모 퍼펫 부착점 프레임을 per-frame 씬 델타로 합성 */; var mediaArtwork: MediaArtworkKind = .none /* F722: 시스템 미디어 아트워크 요청 레이어 — buildDisplayTextures 가 base 교체(미수신 시 정적 placeholder 유지, 무회귀) */; var noInterp: Bool = false /* 감사 V07: 베이스 텍스처 NoInterpolation(TexImage flags bit0) — 무효과 레이어는 encodeLayer 가 nearest 변형 파이프라인으로 드로우 */; let scratchQuad = DynamicVertexBuffer() /* 애니 쿼드 per-frame 정점 재사용(스프라이트 UV 도 공용) */; let scratchSkin = DynamicVertexBuffer() /* 퍼펫 스킨 per-frame 정점 재사용 */; var customShader: CustomLayerShader? = nil /* H1: 커스텀 머티리얼 셰이더 — nil = QuadShaders 경로 */; var refract: LayerRefract = LayerRefract() /* H4: REFRACT 굴절 */ }
    var hasAnimations = false
    /// H4: REFRACT(스크린 굴절) 레이어 데이터 — 파티클 GPUParticleSystem.refract 와 동형.
    struct LayerRefract {
        var enabled: Bool = false
        var normalTexture: MTLTexture? = nil
        var amount: Float = 0.05
        var normalRG88: Bool = false
    }
    struct GPUParticleSystem {
        var sim: ParticleSimulator
        let def: ParticleSystemDef
        let seed: UInt64
        /// 루트 씬 오브젝트의 instanceoverride 애니메이션. 자식 GPU 항목은 더미 sim이므로 비운다.
        /// 최초 생성뿐 아니라 2D/3D 캡처·seek 재생성도 `freshSimulator()` 한 경로로 전달한다.
        var instanceOverrideAnimations: [String: PropertyAnimation] = [:]
        func freshSimulator() -> ParticleSimulator {
            ParticleSimulator(scene: def, seed: seed,
                              instanceOverrideAnimations: instanceOverrideAnimations)
        }
        var texture: MTLTexture
        var nextTexture: MTLTexture? = nil
        var customShader: CustomLayerShader?
        let blendAdditive: Bool
        let origin: SIMD2<Float>
        let scale: SIMD2<Float>
        /// 마우스 시차(parallax) 가중치(F200) — 파스/디스크립터 보존값. 실제 2D draw 이동은
        /// objects[] 공통 root 표의 origin/depth를 해소한 뒤 pv_main에 전달한다.
        var parallaxDepth: SIMD2<Float> = SIMD2<Float>(1, 1)
        let texRatio: Float   // texH/texW (스프라이트 세로 비율)
        let order: Int        // scene objects[] 인덱스 — 레이어와 인터리브 z-순서
        let isTrail: Bool     // spritetrail/rope/ropetrail — 히스토리 리본으로 드로우
        /// C4-(iii): REFRACT 게이트 전용 판별(WapleCore RendererKind.isRopeTrail 위임) — rope/ropeTrail
        /// 만 배제, spriteTrail 은 REFRACT 정접 대상으로 포함.
        var isRopeTrail: Bool { def.renderer.isRopeTrail }
        /// 자식 링크(부모 particleSystems 인덱스, 링크 인덱스). 자식은 자체 sim 을 스텝하지 않고
        /// 부모 sim.childDisplay(link) 를 그린다(sim 필드는 미사용 더미 — 드로우 파이프라인 공용 위해 유지).
        var childOf: (parent: Int, link: Int)? = nil
        /// 스프라이트시트 프레임(TEXS). 비면 전체 텍스처 1프레임.
        var frames: [TexImage.TexFrame] = []
        /// mapsequence limitbehavior=mirror(시퀀스 → 시트 폴드 방식).
        var mapSeqMirror: Bool = false
        /// 3D는 부모 노드가 런타임에 해소된다. 2D는 파서가 해소한 xy에 저작 z와 각도를 합친다.
        var model2D: simd_float4x4 {
            Scene3DMath.modelMatrix(origin: SIMD3(origin, origin3D.z), angles: angles3D,
                                    scale: SIMD3(scale, scale3D.z))
        }
        var parent3D: Int? = nil
        var origin3D: SIMD3<Float> = .zero
        var scale3D: SIMD3<Float> = SIMD3(1, 1, 1)
        var angles3D: SIMD3<Float> = .zero
        var visible3D: Bool = true
        /// REFRACT(스크린 굴절): 노멀맵 + refractAmount. refract && normalTexture != nil 일 때만 굴절 경로
        /// (encodeDrawPlan 이 acc 스냅샷을 떠 pf_refract 로 드로우). 그 외/실패는 identity 파티클 폴백.
        var refract: Bool = false
        var normalTexture: MTLTexture? = nil
        var refractAmount: Float = 0.05
        var normalRG88: Bool = false   // 노멀 텍스처가 WE RG88(2채널) 포맷 → 셰이더 언팩 분기
        /// 감사 V07: 알베도 NoInterpolation(TexImage flags bit0) — encodeParticle 이 nearest 변형 선택.
        var noInterp: Bool = false
        /// M(④): combos.FOG(기본 1) — 3D 파티클 렌더(pf3d_fog)가 씬 포그에 참여할지(encode3DParticles).
        /// 2D 파티클 경로는 씬 포그 개념이 없어 무영향(genericparticle.frag FOG 는 v_ViewDir 기반 3D 전용).
        var foggy: Bool = true
        /// C4-(ii): g_Overbright(genericparticle.frag, material 유니폼) — pf_main/pf_refract/pf3d_fog
        /// 출력 rgb 에 곱(알파 제외). 기본 1(무회귀). 2D/3D 파티클 공용(머티리얼 파스는 경로 무관).
        var overbright: Float = 1
        let scratch = DynamicVertexBuffer()  // per-frame 파티클 정점 재사용
        /// Authored visibility before any script evaluation. Both projections store the
        /// per-frame result in visible3D to preserve it when a sibling is removed.
        var initialVisible: Bool = true
        /// SceneParticle.hiddenByAncestor — 영구 비가시 조상 상속(GPULayer 와 동일 규약).
        var hiddenByAncestor: Bool = false
        /// E1(④): visible 프로퍼티 스크립트 엔진(SceneParticle.visibleScript, F199) — encodeParticle 호출
        /// 전 per-frame 재평가로 draw 게이트. nil = 정적 visible(스크립트 없음, 무회귀).
        var visibleEngine: TextScriptEngine? = nil
        var runtimeSlot: Int?
    }
    /// 텍스트 레이어(시계/날짜/곡정보): 흰 글리프 텍스처 + tint. 콘텐츠 스크립트(engine)는 매 프레임 재평가
    /// (F724 — 변경 시에만 재래스터). 프로퍼티 스크립트(propScripts, F218/F219)는 재래스터 없이 encodeText 가
    /// per-frame 트랜스폼/알파/가시성만 갱신(GPULayer.propScripts 와 동형 — 별개 채널).
    struct GPUText {
        var texture: MTLTexture?
        var vertexBuffer: MTLBuffer?
        let tint: SIMD4<Float>
        let order: Int
        let engine: TextScriptEngine?
        var lastText: String
        let fontData: Data?
        let systemFontName: String?
        let def: SceneTextLayer
        /// doc.texts 인덱스 기반 고유 키(scriptTextVisible 용 — order 는 중복 가능. GPULayer.uid 와 동일 규약).
        var uid: Int
        /// 초기 가시성(visible 스크립트 있으면 정적 false 도 보존).
        var initialVisible: Bool = true
        /// SceneTextLayer.hiddenByAncestor — 영구 비가시 조상 상속(GPULayer 와 동일 규약).
        var hiddenByAncestor: Bool = false
        /// 프로퍼티 스크립트(origin/scale/alpha/color/angles/visible) — GPULayer.propScripts 와 동형.
        var propScripts: [(key: String, engine: TextScriptEngine)] = []
        /// rasterize() 가 채우는 원본(비-스케일) 글리프 픽셀 크기 — 스크립트 재래스터 없이 per-frame
        /// 지오메트리 재계산(Self.quadVertices 재사용)에 쓰인다.
        var rasterWidth: Float = 0
        var rasterHeight: Float = 0
        var rasterTiles: [GPUTextTile] = []
        var rasterBlackTexture: MTLTexture?
        var rasterHitSize = SIMD2<Float>.zero
        /// F741(S-13): 텍스트 effects[](F693 파스)의 GPU 체인 — buildTextDisplayTextures 가 래스터
        /// 텍스처에 applyEffect 체인을 적용(레이어 buildDisplayTextures 와 동일 경로). 비면 무회귀.
        var effects: [EffectGPU] = []
        /// near/far 클립 후 실제로 그릴 삼각형 정점 수(0 또는 3의 배수).
        var vertexCount: Int = 0
        /// stock v_main이 clip-space w를 복원하는 `(du,dv,c,enabled)` 카메라-depth 평면.
        var projectiveDepth = SIMD4<Float>(0, 0, 1, 0)
        /// 애니 쿼드 per-frame 정점 재사용(GPULayer.scratchQuad 와 동일 패턴).
        let scratchQuad = DynamicVertexBuffer()
    }
    var textLayers: [GPUText] = []
    var textShaderPipelines: TextShaderPipelines?
    var hasScriptedText = false

    /// 씬 공유 JSContext(mount 당 1개) — 모든 프로퍼티 스크립트가 `shared` 로 통신(주야 컨트롤러 등).
    /// The desktop app sets this from the user's decision before mounting.
    public var allowsSceneScripts = true
    /// Stable display identity supplied before mount. A nil ID retains legacy single-screen storage.
    public var screenID: String?
    var scriptStorageDirectory: URL?
    private var audioOutputEnabled: Bool?

    /// The app elects one audible owner per installation. Muting duplicate transports keeps their
    /// script hooks and playheads live, so reassigning ownership never needs a second scene mount.
    public func setAudioOutputEnabled(_ enabled: Bool) {
        audioOutputEnabled = enabled
        sceneAudio?.setMuted(policyMuted || !enabled)
    }
    var sceneScript: SceneScriptContext?
    private(set) var mountedResourceGrants: [String: String] = [:]

    public func hasStaleResourceGrants(id: String) -> Bool {
        let current = UserPropertyStore.resourceGrants(id: id)
        return mountedResourceGrants.contains { current[$0.key] != $0.value }
    }
    /// Retained source model for runtime layer creation; renderer arrays remain stable slot owners.
    private var cloneProjectID: String?
    var runtimeSceneDocument: SceneDocument?
    var runtimePackage: ScenePackage?
    var runtimeGeometry = RuntimeGeometry()
    var runtimeLayerSlots = Set<Int>()
    var runtimeScriptCommandsApplied = 0
    var runtimeTextureAnimations: [Int: SceneRuntimeTextureAnimationState] = [:]
    var runtimeCommandWarnings: Set<String> = []
    var runtimeBoundUserShortcutNames: Set<String> = []
    var runtimeUserShortcutHandler: ((String) -> Void)?
    /// F723: JS thisScene.layers 의 이미지 레이어 수(=doc.layers.count) — 텍스트 read-back 인덱스 오프셋
    /// (sceneScriptLayers 가 이미지 레이어 먼저, 텍스트를 뒤에 붙이는 순서와 동일).
    var sceneScriptImageLayerCount = 0
    /// F743(S-35): 마운트 시점 디스크립터 스냅샷(sceneScriptLayers) — 프레임 말 pushLiveSceneLayers 가
    /// 라이브 상태를 덮어써 updateSceneLayers 로 JS thisScene.layers 를 제자리 갱신하는 기준 배열.
    var sceneScriptBaseDescriptors: [SceneScriptLayerDescriptor] = []
    /// F743(S-35): 이번 프레임 encodeLayer/encodeText 가 기록한 레이어별 라이브 상태(JS layers 인덱스 →
    /// visible/alpha/origin/scale/angles). 프레임 말 pushLiveSceneLayers 가 소비하고 비운다.
    var liveLayerStates: [Int: ScriptLayerReadBack] = [:]
    /// visible 스크립트의 최근 평가값(레이어 고유 uid → 표시 여부). update(current) 에 이전 값을 전달.
    /// 키는 GPULayer.uid(doc.layers 인덱스) — order 는 씬에서 중복될 수 있어 키로 부적합(충돌).
    var scriptVisible: [Int: Bool] = [:]
    /// 이번 프레임 이펙트 체인의 **출력이 premultiplied** 인 레이어(GPULayer.uid) — 곧 DIRECTDRAW 패스가
    /// 체인의 마지막 실행 패스인 레이어다. buildDisplayTextures 가 매 프레임 재계산하고(X-⑥ 비가시
    /// continue·F532 break 를 그대로 반영) encodeLayer 가 f_main 대신 f_main_premul 을 고르는 데 쓴다.
    /// 키를 uid 로 두는 것은 scriptVisible 과 같은 근거(order 는 중복 가능).
    var premultipliedDisplayLayers: Set<Int> = []
    /// 텍스트 visible 스크립트의 최근 평가값(GPUText.uid → 표시 여부, F219). scriptVisible 과 별개
    /// 인덱스 공간(레이어/텍스트는 서로 다른 배열이라 uid 가 겹칠 수 있음).
    var scriptTextVisible: [Int: Bool] = [:]
    /// E1(④): 2D 파티클 visible 스크립트의 최근 평가값(particleSystems 인덱스 → 표시 여부).
    /// scriptVisible/scriptTextVisible 과 별개 인덱스 공간(파티클은 별도 배열).
    var scriptParticleVisible: [Int: Bool] = [:]
    /// WE `thisLayer.pause()`(IParticleSystem.pause) 방출 게이트 — visible 스크립트가 매 평가마다
    /// 남기는 재생 상태(particleSystems 인덱스 → 방출 정지 여부). 스텝 직전에 ParticleSimulator.
    /// emissionPaused 로 옮긴다(라이브 draw 는 particleSnapshot 클로저, 캡처는 웜업 루프 앞).
    /// 항목 부재 = 스크립트 미보유 또는 미호출 → 방출 유지(무회귀).
    var scriptParticleEmissionPaused: [Int: Bool] = [:]
    /// C④: 퍼펫 animationlayers 캐스케이드 중 rate 가 스크립트로 매프레임 재평가되는 레이어의 dt 적분
    /// 누적 위상(GPULayer.uid → 캐스케이드 순서 배열, 인덱스는 eff/resolved 와 동일). 레이어 수 변경
    /// (visible 토글로 캐스케이드 구성이 바뀜) 시 길이 불일치로 자동 무효화(재시딩).
    var puppetCascadePhase: [Int: [Int: Float]] = [:]
    var puppetFramePoses: [Int: PuppetFramePose] = [:]
    /// C④: 위 위상 적분의 dt 계산용 — 레이어가 마지막으로 encodeLayer 를 통과한 씬 시각.
    var puppetCascadeLastTime: [Int: Float] = [:]

    /// 프로퍼티 스크립트 엔진 생성: 씬 공유 컨텍스트 우선(IIFE 격리), 컨텍스트 부재 시 단독 폴백.
    /// 이벤트 훅(cursorClick/media*Changed)을 export 한 엔진은 배달 대상으로 등록.
    /// F743(S-34): currentLayerIndex = thisScene.layers 디스크립터 인덱스(doc.layers+doc.texts 순서) —
    /// thisLayer 를 스크립트 소유 오브젝트 자체로 직결(중복명/묘명 오바인딩 해소). nil = 종전 이름 조회.
    /// detachedLayer: 파티클처럼 thisScene.layers 에 실물이 없는 오브젝트 — 엔진 전용 thisLayer 심을
    /// 준다(TextScriptEngine.__wapleDetachedLayer 주석). 종전엔 그런 스크립트의 thisLayer 가 전역
    /// 기본값(layers[0])이어서 play/pause 상태가 남의 레이어와 뒤섞였다.
    /// G-C4-01: owner = 이 스크립트가 바인딩된 프로퍼티의 **소유 객체**(WE `thisObject`).
    /// 기본 .layer 는 종전과 동일하게 thisObject === thisLayer — 레이어/텍스트 프로퍼티 스크립트는
    /// 그게 WE 계약이므로 전 호출부가 무수정으로 남는다. 이펙트/패스 상수 빌더만 실소유자를 준다.
    func makeScriptEngine(_ src: String, layerName: String? = nil, currentLayerIndex: Int? = nil,
                          scriptPropsJSON: String? = nil, detachedLayer: Bool = false,
                          owner: TextScriptEngine.ScriptOwner = .layer) -> TextScriptEngine? {
        guard allowsSceneScripts else { return nil }
        // 오디오 소비 스크립트 게이팅: 참조가 보이면 hasAudio 승격 → mount 말미의 provider 기동
        // (기존엔 셰이더 오디오 효과만 켰다). 모든 스크립트 로드는 mount 의 기동 검사보다 앞선다.
        if !hasAudio, Self.scriptWantsAudio(src) { hasAudio = true }
        let engine = sceneScript.map { TextScriptEngine(script: src, scene: $0, currentLayerName: layerName,
                                                        currentLayerIndex: currentLayerIndex,
                                                        scriptPropsJSON: scriptPropsJSON,
                                                        detachedLayer: detachedLayer, owner: owner) }
            ?? TextScriptEngine(script: src, scriptPropsJSON: scriptPropsJSON, owner: owner)
        guard let engine else { return nil }

        // Constructor evaluation is complete here. Every engine gets apply exactly once; only init-only
        // engines initialize now. Update-bearing engines retain init(currentValue) in evaluate*.
        engine.applyUserProperties(sceneUserPropertiesJSON)
        if !engine.hasUpdate { engine.callInitIfNeeded() }

        if !engine.hookNames.isEmpty {
            eventEngines.append(engine)
            // cursorEnter/Leave도 나머지 커서 훅처럼 이름이 아니라 thisLayer descriptor index로
            // 소유 객체를 보존한다. 텍스트·무명·중복명도 같은 identity를 써야 한다.
            if !engine.hookNames.isDisjoint(with: ["cursorEnter", "cursorLeave"]) {
                hoverEngineOwners.append((engine, currentLayerIndex))
            }
            // U-W5b: 나머지 커서 훅 4종도 브로드캐스트가 아니다(§ pointerTargets 주석).
            // **이름이 아니라 디스크립터 인덱스로 잡는다** — 코퍼스에 무명 오브젝트가 흔하고
            // (합성 e2e 의 컨트롤 오브젝트도 무명이다) 중복명도 있어서 이름 키는 조용히 빗나간다.
            // `currentLayerIndex` 는 이미 thisLayer 직결(F743/S-34)에 쓰는 정본 키다.
            if !engine.hookNames.isDisjoint(with: Self.pointerDispatchHooks) {
                pointerEngineOwners.append((engine, currentLayerIndex))
            }
        }
        return engine
    }

    /// 스크립트 소스의 오디오 API 참조 스캔(문자열 contains — mount 시 스크립트당 1회).
    static func scriptWantsAudio(_ src: String) -> Bool {
        src.contains("engine.audio") || src.contains("audioBuffer")
            || src.contains("registerAudioBuffers") || src.contains("g_AudioSpectrum")
    }

    /// T-G15 배선(2026-08-21, 클러스터 U): `docs/re/scene-script-api.md` §9.1 이 전수로 세어 둔
    /// "문서에는 파스돼 있는데 디스크립터를 못 건너 JS 심 하드코딩 기본값이 저작값 대신 보이던"
    /// 필드 18개를 여기서 실값으로 채운다(그리고 §9.6 이 "파스에서 소실" 로 넘겼던 `scale.z` ·
    /// `angles.x/.y` · 텍스트 `parallaxDepth` 도 — 그 사이에 파스가 닫혀 §9.6 이 낡았다).
    /// 디스크립터 쪽 자리는 `fdc21e8` 이 이미 만들었고
    /// (기본값 있는 `var` — 그래서 그 커밋은 무회귀였고, 그래서 미완이었다) 남은 것이 이 대입이다.
    /// 화면은 안 바뀌므로 렌더 골든으로는 안 잡히고, `SceneScriptAPISurfaceTests` 도 디스크립터를
    /// **직접** 만들어 검증하므로 못 잡는다 — 잡히는 유일한 지점이 이 함수다.
    static func sceneScriptLayers(from doc: SceneDocument) -> [SceneScriptLayerDescriptor] {
        let imageLayers = doc.layers.map { layer -> SceneScriptLayerDescriptor in
            var d = SceneScriptLayerDescriptor(
                name: layer.name,
                visible: layer.initialVisible,
                alpha: layer.alpha,
                origin: SIMD3<Float>(layer.origin.x, layer.origin.y, layer.originZ),
                // T-G15 정정: `scene-script-api.md` §9.6 은 "`SceneLayer.scale` 이 `Vec2` 라 z 가
                // 소실된다 / `angleZ` 뿐이라 x·y 가 소실된다"고 적었는데 **그 문장은 이제 낡았다** —
                // 파스가 `scaleZ`/`angleX`/`angleY` 를 따로 보존한다(W-V①). 하드코딩 1 / 0,0 을
                // 그대로 두면 JS 가 여전히 틀린 값을 본다(코퍼스 scale.z≠1 이 동봉 71 · 설치본 92).
                // 세 성분 모두 라디안이다(파스가 이미 변환한다 — 선언부 주석).
                scale: SIMD3<Float>(layer.scale.x, layer.scale.y, layer.scaleZ),
                angles: SIMD3<Float>(layer.angleX, layer.angleY, layer.angleZ),
                size: SIMD2<Float>(layer.size.x, layer.size.y),
                // O-W5: `ILayer.solid` 는 오브젝트 플래그워드 `+0x120` **bit13**(등록 `0x1401e1283`,
                // ctor 기본 true — `0x1401ddc72` `mov word [r14+0x120], 0x2001`)이고 커서 히트테스트
                // 참가 게이트다(`0x14018a02d`). 종전 `textureEntryName.isEmpty` 는 근거 없는 추측이라
                // 스크립트가 읽는 `thisLayer.solid` 가 텍스처 유무를 되비추고 있었다.
                solid: layer.isSolid,
                // F743(S-36/S-33): JS getParent()/getAnimationLayerCount() 실값 배선(파스 필드 소비).
                id: layer.id, parentId: layer.parent,
                animationLayerCount: layer.animationLayers.count
            )
            // T-G15(이미지 4): 종전엔 자리가 없어 JS 가 심 기본값 — color 흰색 / parallaxDepth·
            // alignment 는 프로퍼티 자체가 없어 `undefined`(그 값을 쓴 산술이 통째로 NaN) /
            // perspective 항상 false — 을 봤다. 워크샵 코퍼스 도달 1,372 · 1,573 · 556 · 88건.
            d.color = SIMD3<Float>(layer.color.x, layer.color.y, layer.color.z)
            d.parallaxDepth = SIMD2<Float>(layer.parallaxDepth.x, layer.parallaxDepth.y)
            d.alignment = layer.alignment
            d.perspective = layer.perspective
            return d
        }
        let textLayers = doc.texts.map { text -> SceneScriptLayerDescriptor in
            var d = SceneScriptLayerDescriptor(
                name: text.name,
                // F537(F-68): 이미지 레이어(:138)와 동일하게 초기 가시성 존중 — visible 스크립트 바인딩된
                // 정적 비가시 텍스트의 최초 스크립트 판독(getLayer(name).visible)이 부정확하던 것을 수정.
                visible: text.initialVisible,
                alpha: text.alpha,
                // T-G15: `originZ`/`angleZ` 는 텍스트에도 파스돼 있는데 종전엔 리터럴 0 을 넣어
                // JS 가 늘 0 을 봤다(angles 도달 1,315). `angles` 는 라디안 — layersJSONArray 가
                // JS 경계에서 도로 바꾼다(단위 경계 주석 참조).
                origin: SIMD3<Float>(text.origin.x, text.origin.y, text.originZ),
                scale: SIMD3<Float>(text.scale.x, text.scale.y, text.scaleZ),
                angles: SIMD3<Float>(text.angleX, text.angleY, text.angleZ),
                size: SIMD2<Float>(0, 0),
                solid: text.isSolid,   // O-W5: 텍스트도 같은 bit13 — 종전엔 인자 누락으로 항상 false 였다
                text: text.text,
                // T-G15: `id`/`parent` 누락은 **두 곳을 동시에** 막았다 — `thisScene.getLayerByID`
                // 가 텍스트를 영영 못 찾고(공식 스니펫 `getLayerByID('{{ID}}')` 경로), 부모 체인
                // 배선(F711)에서도 텍스트가 통째로 빠져 `getParent()` 가 언제나 루트였다.
                // 워크샵 1,597 **전건**이 id 를 저작한다(parent 는 1,236).
                id: text.id, parentId: text.parent,
                // G15: `ITextLayer.pointsize`/`font`(d.ts:1606·1611)는 디스크립터 실값이어야 한다.
                // 종전엔 두 인자를 아예 안 넘겨 API 기본값(16 / "systemfont_arial")이 들어갔고,
                // 그래서 저작값이 무엇이든 `thisLayer.pointsize` 가 16 이었다. 파스 기본값이
                // WE 생성자대로 32 가 된 지금은 그 16 이 어느 쪽 규약도 아니다.
                // `SceneScriptAPISurfaceTests` 는 디스크립터를 **직접** 만들어 검증하므로
                // 이 배선 누락을 못 잡는다 — 그래서 여기 주석으로 못박아 둔다.
                pointSize: text.pointSize, font: text.font
            )
            // T-G15(텍스트 14): 도달은 §9.1 (b) — color 1,200 · horizontalalign/verticalalign/
            // padding 각 1,597(전건) · anchor 1,429 · opaquebackground/backgroundcolor 각 1,426 ·
            // limitrows/limitwidth 쌍 1,594.
            d.color = SIMD3<Float>(text.color.x, text.color.y, text.color.z)
            // T-G15 정정: §9.1 (b) 는 텍스트 `parallaxDepth` 를 "파스 없음" 으로 적었는데 **낡았다** —
            // W-V② 가 공통 오브젝트 디스크립터(`+0x170`, 태그 1 = vec2, 등록 `0x1401e082f`) 근거로
            // `SceneTextLayer.parallaxDepth` 를 파스한다. 워크샵 텍스트 1,597 중 956 이 저작한다.
            d.parallaxDepth = SIMD2<Float>(text.parallaxDepth.x, text.parallaxDepth.y)
            d.perspective = text.perspective
            d.horizontalAlign = text.horizontalAlign
            d.verticalAlign = text.verticalAlign
            d.anchor = text.anchor
            d.padding = SIMD2<Float>(text.padding.x, text.padding.y)
            d.opaqueBackground = text.opaqueBackground
            d.backgroundColor = SIMD3<Float>(text.backgroundColor.x, text.backgroundColor.y,
                                             text.backgroundColor.z)
            // `limitrows`/`maxrows` 는 실물에서 **서로 다른 멤버**다 — 게이트는 플래그워드
            // `+0x594` bit3(등록 `0x140258ff7`, 타입 6), 값은 int `+0x510`(등록 `0x14025966d`,
            // 타입 0 = int 주입기 `0x1401a4930` 의 `mov [r14+rbp], eax`). `limitwidth` 는 같은
            // 워드 bit2(`0x140258f1e`), `maxwidth` 는 float `+0x508`(`0x14025959e`, 타입 4).
            // `SceneTextLayer` 는 둘을 `Int?`/`Float?` 하나로 접어 놓았으므로 여기서 되풀어야 한다.
            // nil 일 때 싣는 1 / 500 은 임의값이 아니라 **WE 텍스트 오브젝트 생성자의 멤버 기본값**
            // 이다 — `0x140256c2e` `mov dword [rdi+0x510], 1` · `0x140256c1a`
            // `mov dword [rdi+0x508], 0x43fa0000`(= 500.0f).
            // [미해결] 실물은 `limitrows: false` 라도 저작된 `maxrows` 를 멤버에 그대로 싣는다
            // (주입기가 게이트와 무관하게 키마다 따로 돈다). Waple 의 파스가 그 값을 접어 버려서
            // 미체크 시의 저작값은 복원할 수 없다 — `SceneDocument` 쪽 패치가 선행돼야 한다.
            //
            // **해소(2026-08-21, BD).** 그 선행 패치는 `6a83b9a` 가 이미 넣었다 — `SceneTextLayer` 에
            // 저장 프로퍼티 `limitWidth`/`maxWidthValue`/`limitRows`/`maxRowsValue` 넷이 생겼고
            // `maxWidth`/`maxRows` 는 **게이트를 접은 계산 프로퍼티**가 됐다(소비부 무회귀용).
            // 그런데 이 조립부가 그 계산 프로퍼티를 되읽고 있었다 — `limitrows:false, maxrows:9` 면
            // `text.maxRows` 가 nil 이라 `?? 1` 이 걸려 **저작값 9 가 여기서 소실**됐다.
            // 실물 멤버는 9 다(주입기 `0x1401a4930` `mov [r14+rbp], eax` 가 게이트 `+0x594` 를 아예
            // 읽지 않고 `+0x510` 에 쓴다 — 적용 루프 `0x1401731d0` 이 키마다 디스크립터를 따로
            // 찾아 `0x140173398` `call qword [rax+8]` 하나만 부르기 때문이다). 그래서 값은 값 멤버
            // 에서, 게이트는 게이트 멤버에서 각각 가져온다.
            d.limitRows = text.limitRows
            d.maxRows = text.maxRowsValue
            d.limitWidth = text.limitWidth
            d.maxWidth = text.maxWidthValue
            return d
        }
        let particleLayers = doc.particles.map { particle -> SceneScriptLayerDescriptor in
            var descriptor = SceneScriptLayerDescriptor(
                name: particle.name, visible: particle.visible,
                origin: SIMD3(particle.origin3D.x, particle.origin3D.y, particle.origin3D.z),
                scale: SIMD3(particle.scale3D.x, particle.scale3D.y, particle.scale3D.z),
                angles: SIMD3(particle.angles3D.x, particle.angles3D.y, particle.angles3D.z),
                solid: particle.isSolid, id: particle.id, parentId: particle.parent)
            descriptor.isParticle = true
            return descriptor
        }
        return imageLayers + textLayers + particleLayers
    }

    /// F535(F-50): 이 창이 프라이머리(NSScreen.screens.first = 메뉴 바) 화면에 있는지. 헤드리스
    /// (window == nil)는 false — 기존 캡처/테스트의 사운드 스킵(결정성) 계약과 동일. 멀티모니터 동일 씬
    /// 사운드의 N중 재생(시차 에코)을 프라이머리 화면 1개로 디듑하는 데 쓴다.
    /// F833: sceneAudio(재생, mount:1534) 게이트로만 남는다 — audioProvider(스펙트럼 읽기, mount:1569)는
    /// 겹쳐도 에코가 없어(SharedAudioCaptureCore 가 멀티-구독자) window != nil 만 검사한다. 여기서 다시
    /// 합치고 싶어지면 그 전에 F535/F536 주석부터 다시 읽을 것 — 재생과 읽기는 겹침 부작용이 다르다.
    static func isPrimaryScreenWindow(_ window: NSWindow?) -> Bool {
        guard let window, Thread.isMainThread else { return false }
        return MainActor.assumeIsolated {
            guard let screen = window.screen, let primary = NSScreen.screens.first else { return false }
            return screen == primary
        }
    }

    // ── 씬 이벤트(클릭/미디어) ───────────────────────────────────────────────
    /// 이벤트 훅을 export 한 스크립트 엔진들(mount 중 수집). **오브젝트 스코프가 아닌** 훅
    /// (`media*Changed` 5종 · `animationEvent`)만 여기로 브로드캐스트한다 — 그건 실물도 같다.
    ///
    /// 커서 훅 5종(`cursorEnter`/`Move`/`Click`/`Down`/`Up`)은 **브로드캐스트가 아니다**:
    /// 엔진이 먼저 히트테스트를 하고 **히트한 오브젝트에 바인딩된 스크립트에만** 배달한다 —
    /// `cmp [inst+0x48], r15`(히트 오브젝트) `je` / `cmp [inst+8], 0` `jne skip`
    /// (`0x14018a709`–`0x14018a714`, 5개 훅 전건 동형). 무바인딩(`inst[8] == 0`) 인스턴스만 예외다.
    /// **U(2026-08-21)에 배선했다** — Enter/Leave 는 `hoverTargets`, 나머지 4종은 `pointerTargets`.
    var eventEngines: [TextScriptEngine] = []
    /// cursorEnter/Leave 훅을 export 한 (엔진, 소유 오브젝트 디스크립터 인덱스).
    /// 이미지/텍스트와 무명·중복명을 모두 thisLayer와 같은 identity로 해석한다.
    var hoverEngineOwners: [(engine: TextScriptEngine, descriptorIndex: Int?)] = []

    // ── U-W5b: 커서 훅 타겟팅 ────────────────────────────────────────────────
    /// `dispatchPointerEvent` 를 지나는 커서 훅. cursorEnter/Leave 는 여기 없다 — 그 둘은
    /// 경계 교차 전용이라 `hoverTargets`(:buildHoverTargets)가 따로 맡는다.
    static let pointerDispatchHooks: Set<String> = ["cursorMove", "cursorClick", "cursorDown", "cursorUp"]
    /// 커서 훅을 export 한 (엔진, 소유 오브젝트 디스크립터 인덱스) — mount 중 수집.
    /// 인덱스 nil = 오브젝트에 안 붙은 스크립트(이펙트 상수/카메라/사운드 볼륨 등) = 실물 `inst[8] == 0`.
    var pointerEngineOwners: [(engine: TextScriptEngine, descriptorIndex: Int?)] = []
    /// mount 말미에 해석한 배달 대상. `scope` 판정은 `WapleCore/PointerHit.DeliveryScope`.
    struct PointerTarget {
        let engine: TextScriptEngine
        /// `thisScene.layers` 디스크립터 인덱스. nil은 진짜 unbound 스크립트다.
        let descriptorIndex: Int?
        var scope: PointerHit.DeliveryScope
        /// `.object` 일 때만 의미 있음 — interaction 경로는 draw root가 아니라 현재 leaf의
        /// 현재 origin/depth로 시차를 계산한다. 매 표시 프레임의 resolved geometry로 갱신된다.
        var parallaxOrigin: Vec2
        var parallaxDepth: Vec2
    }
    var pointerTargets: [PointerTarget] = []
    /// cursorClick 은 **뗄 때** + 누를 때 잡았던 대상에서만(W-9). 홀드 맵은 실물 `scene+0x2c0`.
    var clickLatch = PointerClickLatch()
    /// 호버 히트테스트 타깃: 엔진 + 레이어 히트 쿼드(씬 픽셀, 회전 포함) + 그 레이어의 시차 깊이
    /// + 현재 내부 여부(경계 넘을 때만 발송).
    struct HoverTarget {
        let engine: TextScriptEngine
        let descriptorIndex: Int
        var scope: PointerHit.DeliveryScope
        /// 기존 테스트/진단 seam. mount에서 object scope로만 생성되며 이후에도 resolved image/text
        /// geometry가 이 값을 갱신한다.
        var quad: PointerHit.Quad {
            get {
                if case .object(let q) = scope { return q }
                return PointerHit.Quad(center: .zero, axisX: .zero, axisY: .zero)
            }
            set { scope = .object(newValue) }
        }
        var parallaxOrigin: Vec2
        var parallaxDepth: Vec2
        var inside: Bool
    }
    var hoverTargets: [HoverTarget] = []
    /// encodeLayer/encodeText가 스크립트·애니메이션·텍스트 재래스터를 한 번 평가한 뒤 남기는
    /// 현재 프레임 interaction 상태. 프레임 끝에 targets로 승격해 다음 입력 판정이 실제 표시된
    /// geometry를 보게 한다. 별도 prepass가 없어 stateful JS를 두 번 실행하지 않는다.
    struct PresentedInteractionGeometry {
        var scope: PointerHit.DeliveryScope
        var parallaxOrigin: Vec2
        var parallaxDepth: Vec2
    }
    var pendingInteractionGeometry: [Int: PresentedInteractionGeometry] = [:]
    var clickMonitor: Any?
    var mediaPoller: MediaPoller?
    /// F722: 라이브 미디어 아트워크 텍스처(MediaPoller onThumbnail 이 트랙 변경 시 갱신). current=현재 트랙,
    /// previous=직전 트랙(새 아트워크 도착 시 이월). nil=미수신 — 해당 레이어는 정적 placeholder 유지(무회귀).
    var mediaArtworkTexture: MTLTexture? = nil
    var mediaPreviousArtworkTexture: MTLTexture? = nil
    /// 테스트 주입용(mount 전에 설정). nil 이면 AppleScript(Music/Spotify) 프로바이더.
    public var nowPlayingProvider: NowPlayingProvider?
    /// 미디어 배달 횟수(테스트 동기화용).
    public var mediaDeliveryCountForTesting: Int { mediaPoller?.deliveryCount ?? 0 }

    /// 훅 이벤트 배달: eventJS 를 각 엔진 컨텍스트에서 평가해 호출 후 1회 재렌더 요청.
    @MainActor func dispatchSceneEvent(_ hook: String, eventJS: String) {
        guard scenePausedAt == nil else { return }
        for e in eventEngines where e.hookNames.contains(hook) { e.callHook(hook, eventJS: eventJS) }
        mtkView?.needsDisplay = true
    }

    /// 포인터 이벤트 배달(씬 픽셀 좌표, 하단원점/y-up — pointerSceneCoords()→sceneCoords() 경유,
    /// W1-yaxis 정합. 스테일 정정: 종전 "상단 원점" 문구는 구 y-down pxToNDC 체제 잔재였음).
    /// event 필드는 실물 역추출: worldPosition(Vec3 — .x/.subtract 체이닝), button(0=좌).
    ///
    /// U-W5b: **브로드캐스트가 아니라 타겟팅이다.** `pointerTargets` 중 포인터가 실제로 덮는
    /// 대상에만 배달한다(무바인딩 스크립트와 히트 기하 미확정 대상은 예외 — `DeliveryScope`).
    /// `only` = cursorClick 전용 제한(홀드 맵을 통과한 대상만) — nil 이면 제한 없음.
    @MainActor func dispatchPointerEvent(hook: String, x: Float, y: Float, only: Set<Int>? = nil) {
        guard scenePausedAt == nil else { return }
        // F743(S-31): input.cursorWorldPosition/cursorScreenPosition/cursorLeftDown 폴ling 실데이터화
        // (screen 좌표는 포인터 UV×프로젝션 픽셀 근사 — ponytail: WE screen 기준 실측 부재).
        // 커서 상태 폴링은 **타겟팅과 무관**하다 — `input.*` 는 오브젝트 스코프가 아니다.
        sceneScript?.setCursorState(worldX: x, worldY: y,
                                    screenX: pointerUV.x * projW, screenY: pointerUV.y * projH,
                                    leftDown: pointerDown)
        let p = SIMD2<Float>(x, y)
        let eventJS = "({ worldPosition: new Vec3(\(x), \(y), 0), button: 0 })"
        for i in pointerTargets.indices where pointerTargets[i].engine.hookNames.contains(hook) {
            if let only, !only.contains(i) { continue }
            guard pointerTargetCovers(i, p) else { continue }
            pointerTargets[i].engine.callHook(hook, eventJS: eventJS)
        }
        mtkView?.needsDisplay = true
    }

    /// 대상 `i` 를 포인터가 덮는가 — 히트 판정 직전에 leaf 시차 오프셋을 **쿼드 중심**에 더한다
    /// (O-W7, `0x14019dd79`). 광선이 아니라 쿼드가 움직이지만, parent가 있으면 draw는 root,
    /// interaction은 leaf를 쓰므로 두 최종 위치가 같다고 가정하면 안 된다.
    func pointerTargetCovers(_ i: Int, _ p: SIMD2<Float>) -> Bool {
        let t = pointerTargets[i]
        return PointerHit.delivers(
            Self.shiftedScope(t.scope, by: hitCameraParallaxShift(origin: t.parallaxOrigin,
                                                                  depth: t.parallaxDepth)),
            to: p
        )
    }

    static func shiftedScope(_ scope: PointerHit.DeliveryScope,
                             by d: SIMD2<Float>) -> PointerHit.DeliveryScope {
        if case .object(let quad) = scope { return .object(quad.translated(by: d)) }
        if case .projected(let polygon) = scope { return .projected(polygon.translated(by: d)) }
        return scope
    }

    /// 지금 포인터가 덮는 대상 인덱스 전부(훅 보유 여부 **무관**). 실물 홀드 맵은 스크립트가 아니라
    /// **오브젝트**를 키로 하므로(`0x14018a79b` 이 히트 오브젝트 `r15` 를 넘긴다) 여기서도 훅으로
    /// 거르지 않는다 — `cursorDown` 을 export 하지 않은 스크립트도 `cursorClick` 은 받는다.
    func pointerTargetsCovering(_ p: SIMD2<Float>) -> [Int] {
        pointerTargets.indices.filter { pointerTargetCovers($0, p) }
    }

    /// cursorClick 시뮬레이션(테스트/헤드리스 e2e 용). **좌표가 대상 오브젝트를 덮어야 발화한다** —
    /// 실물이 그렇다(U-W5b). 눌림/뗌 왕복은 건너뛰고 클릭 훅만 직접 주입하는 seam 이라
    /// 홀드 맵(W-9)은 지나지 않는다 — 그 경로는 `deliverGlobalMouse` 가 쓴다.
    @MainActor public func simulateCursorClick(x: Float, y: Float) {
        dispatchPointerEvent(hook: "cursorClick", x: x, y: y)
    }

    /// 테스트/진단용: `hook` 을 export 한 스크립트의 **소유 오브젝트 중심**(씬 픽셀, 시차 보정 포함).
    /// 배달이 타겟팅으로 바뀐 뒤로 e2e 가 클릭 좌표를 하드코딩하면 씬이 바뀔 때 조용히 빗나간다 —
    /// 좌표를 씬에서 되읽으라고 두는 seam 이다. 소유 오브젝트가 없거나(무바인딩) 기하 미확정이면 nil.
    public func pointerHookTargetCenter(hook: String) -> SIMD2<Float>? {
        for t in pointerTargets where t.engine.hookNames.contains(hook) {
            let shifted = Self.shiftedScope(
                t.scope,
                by: hitCameraParallaxShift(origin: t.parallaxOrigin, depth: t.parallaxDepth))
            if case .object(let quad) = shifted { return quad.center }
            if case .projected(let polygon) = shifted { return polygon.center }
        }
        return nil
    }

    /// 포인터 버튼 상태 주입점(g_PointerState 로 전달 — 시뮬/헤드리스 e2e 용, pointerUV 위치 주입과 대칭).
    /// 임펄스(`.z`)는 다음 draw 의 프레임 꼬리(`pointerButton.endFrame()`)까지만 산다.
    public func setPointerButtonDown(_ down: Bool) { pointerButton.setDown(down) }

    // ── cursorEnter/cursorLeave (레이어 호버 — 코퍼스 47패키지) ────────────────────
    /// 레이어 히트 쿼드(씬 픽셀 y-up/하단원점, pointerSceneCoords 와 동일 공간).
    ///
    /// O-W6(실측 2026-08-21): 실물은 **축정렬 AABB 가 아니다.** `sub_14019dbb0` 이 오브젝트 4×4 로
    /// 코너 3점(`c0=−X−Y` · `c1=+X−Y` · `c2=−X+Y`, ±0.5 상수 `0x140493000`/`0x140492dd0`)을 만들고
    /// `sub_14019d5a0` 이 **평행사변형** 교차를 푼다(`u`·`v` 각각 `[0,det]` — 삼각형 `u+v` 검사 없음).
    /// 그래서 회전(`angleZ`)과 음수 `scale` 을 전부 존중한다. 판정 본체는 `WapleCore/PointerHit.swift`.
    ///
    /// `alignment` 도 여기서 반영한다(종전 AABB 는 origin=중심으로 가정해 9점 앵커 레이어에서 어긋났다).
    /// `scale` 은 mount 정적 스냅샷(퍼펫 합성 후 값) — 종전과 동일.
    static func layerHitQuad(origin: Vec2, size: Vec2, scale: Vec2, angleZ: Float,
                             alignment: String) -> PointerHit.Quad {
        let hw = size.x * scale.x * 0.5, hh = size.y * scale.y * 0.5
        let ca = cos(angleZ), sa = sin(angleZ)
        let c = Self.alignedCenter(origin: origin, alignment: alignment, hw: hw, hh: hh, ca: ca, sa: sa)
        return PointerHit.Quad.layer(center: SIMD2(c.x, c.y),
                                     size: SIMD2(size.x, size.y),
                                     scale: SIMD2(scale.x, scale.y), angleZ: angleZ)
    }

    /// image/text 공용 interaction geometry. cursorEnter/Leave와 move/click/down/up이 이 조립부를
    /// 공유하므로 텍스트 래스터·solid·정렬·leaf 시차가 두 경로에서 갈리지 않는다.
    func interactionGeometry(descriptorIndex: Int?, doc: SceneDocument,
                             texts: [GPUText],
                             leafByOrder: [Int: SceneObjectParallaxDescriptor])
        -> (scope: PointerHit.DeliveryScope, origin: Vec2, depth: Vec2) {
        let none = Vec2(x: 0, y: 0)
        guard let i = descriptorIndex else { return (.unbound, none, none) }
        guard i >= 0 else { return (.geometryUnknown, none, none) }
        guard i < doc.layers.count + doc.texts.count else { return (.geometryUnknown, none, none) }

        // 원근 3D의 저작 origin/size는 월드 단위라 2D 씬 픽셀 상자로 해석할 수 없다. 첫 표시
        // 프레임 전에는 닫아 두고 encodeBillboard가 실제 viewProj로 투영한 쿼드만 승격한다.
        // `.geometryUnknown`은 의도적으로 쓰지 않는다 — 그 케이스는 전건 배달 폴백이라, 바인드된
        // 3D 스크립트를 다시 브로드캐스트로 만드는 바로 그 결함을 재도입한다.
        //
        // H6: 이 판정의 기준은 **실제 렌더 경로**(`is3D`)여야 한다. 종전 `!orthographicScene` 은
        // 프레임 승격 경로와 갈렸다 — 승격은 `SceneRendererFrameEncoder.encodeLayer` 가 하는데
        // 그 경로는 `is3D == false` 일 때만 도는 2D 인코더라 사실상 `is3D` 게이트를 쓰고 있었다.
        // 그래서 `orthographic == false && is3D == false`(3D 자원이 하나도 안 올라온 projection-0
        // 씬 = 2D 폴백 렌더)는 마운트에서 전건 `.unhittable` 인데 첫 프레임에 애니 레이어만
        // 되살아났다. 두 경로가 같은 술어를 쓰도록 `is3D` 로 통일한다. `is3D` 는 mount 의
        // build3D 직후(`is3D = !meshRenderables.isEmpty || !billboards.isEmpty`)에 확정되고
        // buildHoverTargets/buildPointerTargets 는 그보다 뒤에 불리므로 순서도 안전하다.
        // 시차 채널(`hitCameraParallaxShift`·`renderCameraParallaxOffsetPixels`)은 종전대로
        // **저작** 플래그 `orthographicScene` 을 계속 쓴다 — 히트와 드로우가 같이 0 이라 정합.
        if is3D { return (.unhittable, none, none) }

        if i >= doc.layers.count {
            // 텍스트 디스크립터 인덱스 = doc.layers.count + uid(F743/S-34, buildTexts와 동일 규약).
            let u = i - doc.layers.count
            guard u < doc.texts.count else { return (.geometryUnknown, none, none) }
            let t = doc.texts[u]
            guard t.isSolid else { return (.unhittable, none, none) }
            // x/y 회전·z 깊이·near/far clip이 있는 화면 영역은 raw XY quad가 아니다.
            // 첫 encode가 raster hit-size를 같은 projection으로 투영할 때까지 닫아 둔다.
            if t.perspective { return (.unhittable, none, none) }
            // 래스터가 없으면(빈 텍스트/3D controller) 상자를 만들 근거가 없다.
            guard u < texts.count,
                  texts[u].rasterWidth > 0, texts[u].rasterHeight > 0 else {
                return (.geometryUnknown, none, none)
            }
            let g = texts[u]
            // 실물 히트 순회의 첫 관문은 image/text 공통 solid(bit13)다(`0x14018a02d`).
            let size = g.rasterHitSize.x > 0 && g.rasterHitSize.y > 0
                ? g.rasterHitSize : PointerHit.textHitSize(
                inkBox: SIMD2<Float>(g.rasterWidth, g.rasterHeight),
                padding: SIMD2(t.padding.x, t.padding.y),
                paddingActive: PointerHit.textPaddingActive(hasEffects: !t.effects.isEmpty,
                    opaqueBackground: t.opaqueBackground, colorBlendMode: t.colorBlendMode))
            let align = Self.textAlignmentString(h: t.horizontalAlign, v: t.verticalAlign)
            let quad = Self.layerHitQuad(origin: t.origin, size: Vec2(x: size.x, y: size.y),
                                         scale: t.scale, angleZ: t.angleZ, alignment: align)
            let leaf = leafByOrder[t.order]
            return (.object(quad), leaf?.origin ?? t.origin, leaf?.depth ?? t.parallaxDepth)
        }

        let l = doc.layers[i]
        guard l.isSolid else { return (.unhittable, none, none) }
        if l.perspective { return (.unhittable, none, none) }
        let quad = Self.layerHitQuad(origin: l.origin, size: l.size, scale: l.scale,
                                     angleZ: l.angleZ, alignment: l.alignment)
        let leaf = leafByOrder[l.order]
        return (.object(quad), leaf?.origin ?? l.origin, leaf?.depth ?? l.parallaxDepth)
    }

    /// mount 말미: descriptor identity → image/text 호버 쿼드. 이름 사전을 쓰지 않으므로 무명·중복명과
    /// 텍스트도 정확한 소유 객체를 찾는다. 3D 대상은 첫 표시 프레임 전까지 `.unhittable`로 보존했다가
    /// `encodeBillboard`가 실제 투영 쿼드를 승격한다 — 여기서 드롭하면 cursorEnter/Leave가 영영 복구되지 않는다.
    func buildHoverTargets(doc: SceneDocument) {
        guard !hoverEngineOwners.isEmpty else { return }
        let texts = textLayers
        let leafByOrder = Dictionary(uniqueKeysWithValues: doc.parallaxObjects.map { ($0.order, $0) })
        hoverTargets = hoverEngineOwners.compactMap { pair in
            guard let descriptorIndex = pair.descriptorIndex else { return nil }
            let g = interactionGeometry(descriptorIndex: pair.descriptorIndex, doc: doc,
                                        texts: texts, leafByOrder: leafByOrder)
            return HoverTarget(engine: pair.engine, descriptorIndex: descriptorIndex,
                               scope: g.scope, parallaxOrigin: g.origin,
                               parallaxDepth: g.depth, inside: false)
        }
    }

    /// mount 말미: 수집한 descriptor identity를 포인터 배달 범위로 해석한다. nil은 실물
    /// `inst[8] == 0`의 unbound 예외이며, image/text 기하는 `interactionGeometry` 한 곳에서 만든다.
    func buildPointerTargets(doc: SceneDocument) {
        let texts = textLayers
        let leafByOrder = Dictionary(uniqueKeysWithValues: doc.parallaxObjects.map { ($0.order, $0) })
        pointerTargets = pointerEngineOwners.map { pair in
            let g = interactionGeometry(descriptorIndex: pair.descriptorIndex, doc: doc,
                                        texts: texts, leafByOrder: leafByOrder)
            return PointerTarget(engine: pair.engine, descriptorIndex: pair.descriptorIndex, scope: g.scope,
                                 parallaxOrigin: g.origin, parallaxDepth: g.depth)
        }
    }

    /// 이번 encode가 확정한 image/text geometry를 입력 타깃에 승격한다. hover의 `inside` 상태는
    /// 보존해 새 쿼드가 커서를 가로지를 때 다음 updateHover가 정확히 enter/leave를 만든다.
    func presentInteractionGeometry() {
        guard !pendingInteractionGeometry.isEmpty else { return }
        for i in pointerTargets.indices {
            guard let key = pointerTargets[i].descriptorIndex,
                  let g = pendingInteractionGeometry[key] else { continue }
            pointerTargets[i].scope = g.scope
            pointerTargets[i].parallaxOrigin = g.parallaxOrigin
            pointerTargets[i].parallaxDepth = g.parallaxDepth
        }
        for i in hoverTargets.indices {
            guard let g = pendingInteractionGeometry[hoverTargets[i].descriptorIndex] else { continue }
            hoverTargets[i].scope = g.scope
            hoverTargets[i].parallaxOrigin = g.parallaxOrigin
            hoverTargets[i].parallaxDepth = g.parallaxDepth
        }
        pendingInteractionGeometry.removeAll(keepingCapacity: true)
    }

    /// 포인터가 바인드 레이어 경계를 넘을 때만 cursorEnter/Leave 발송(WE 규약 — 엔진이 히트테스트).
    /// p=nil(창 밖)이면 내부였던 타깃 전부 이탈. 상태 변화 없으면 no-op(프레임마다 폴링해도 저비용).
    ///
    /// O-W7(실측 2026-08-21): 실물은 히트 판정 전에 레이어 시차 오프셋을 **쿼드 중심에 더한다**
    /// (`0x14018a0b3`–`0x14018a115` 가 `(origin−focus)·amount·depth` 를 만들고 `0x14019dd79` 가
    /// 오브젝트 평행이동에 `addss` — 광선이 아니라 쿼드가 움직인다). 그래서 시차로 밀린 레이어도
    /// **눈에 보이는 자리**에서 클릭된다. 단, 실물은 렌더 경로처럼 최상위 루트를 찾지 않고
    /// 현재 leaf의 `(origin−focus)·amount·depth`를 사용한다. 이 비대칭을 그대로 유지한다.
    @MainActor func updateHover(at p: SIMD2<Float>?) {
        guard scenePausedAt == nil else { return }
        guard !hoverTargets.isEmpty else { return }
        var changed = false
        for i in hoverTargets.indices {
            let inside: Bool
            let shifted = Self.shiftedScope(
                hoverTargets[i].scope,
                by: hitCameraParallaxShift(origin: hoverTargets[i].parallaxOrigin,
                                            depth: hoverTargets[i].parallaxDepth))
            switch shifted {
            case .object(let quad): inside = p.map { PointerHit.contains(quad, $0) } ?? false
            case .projected(let polygon): inside = p.map { PointerHit.contains(polygon, $0) } ?? false
            default: inside = false
            }
            guard inside != hoverTargets[i].inside else { continue }
            hoverTargets[i].inside = inside
            let pos = p ?? SIMD2<Float>(0, 0)
            hoverTargets[i].engine.callHook(inside ? "cursorEnter" : "cursorLeave",
                eventJS: "({ worldPosition: new Vec3(\(pos.x), \(pos.y), 0), button: 0 })")
            changed = true
        }
        if changed { mtkView?.needsDisplay = true }
    }

    /// image/text interaction 전용 시차. draw와 수식 모양은 같지만 root walk 없이 현재 leaf의
    /// raw local origin/depth를 사용한다(`FUN_140189e10` → `FUN_14019dbb0`).
    func hitCameraParallaxShift(origin: Vec2, depth: Vec2) -> SIMD2<Float> {
        guard parallaxEnabled, orthographicScene else { return .zero }
        let offset = SceneCameraMath.parallaxLayerOffset(
            origin: origin,
            focus: Vec2(x: parallaxFocus.x, y: parallaxFocus.y),
            amount: parallaxAmount,
            depth: depth
        )
        return SIMD2(offset.x, offset.y)
    }

    /// cursorMove + cursorEnter/Leave 시뮬(테스트/헤드리스 — 씬 픽셀 좌표 직접 주입).
    @MainActor public func simulateCursorMove(x: Float, y: Float) {
        updateHover(at: SIMD2<Float>(x, y))
        dispatchPointerEvent(hook: "cursorMove", x: x, y: y)
    }

    // ── animationEvent (발화원: 타임라인/퍼펫 마커 검출 — 코퍼스 5패키지) ────────────────
    /// 발화원 = tickAnimationEvents(라이브 draw 전용 — 캡처/헤드리스 경로는 미호출, 결정성 유지).
    /// 마커 저장 위치(실측 2026-07-10): ① scene.json 프로퍼티 애니 options.events{frame,name}
    /// (젤다 40지점 — origin/scale/angles + animationlayers blend), ② 퍼펫 .mdl MDLA0006 트레일러
    /// JSON cstring(젤다 talon/link, 3351179520/3396722575). 배달은 **오브젝트(레이어) 스코프** —
    /// 브로드캐스트면 젤다의 "open"(궤짝↔눈꺼풀)·"surprise"(게스트 다수) 이름 충돌이 오발화한다.
    /// 한계(코퍼스 근거): ① 프로퍼티-반환 의미(값 갱신) 미반영 — 발화 가능한 3패키지(젤다·3351179520·
    /// 3396722575)의 전 핸들러가 side-effect 전용(반환문 없음)이고, 반환값을 쓰는 2패키지(3596044309/
    /// 3641860575 mInfo/mTitleUpdate)는 패키지 내 발화원(마커 정의) 자체가 0 이라 사문 — callHook 반환
    /// 미사용 유지. ② startpaused/play()/pause() 런타임 제어 미구현: 값 평가와 동일 클록(마운트부터
    /// 전 타임라인 재생)으로 발화(일관 근사 — getAnimation(name).play() 는 심 상태만). ③ effect
    /// constantshadervalues·재질 JSON 애니 마커(젤다 4지점)는 해당 스크립트/애니 평가 자체가 미구현.
    @MainActor func dispatchAnimationEvent(name: String) {
        dispatchSceneEvent("animationEvent", eventJS: Self.animationEventJS(name: name))
    }

    static func animationEventJS(name: String) -> String {
        let q = (try? String(data: JSONEncoder().encode(name), encoding: .utf8) ?? "\"\"") ?? "\"\""
        return "new AnimationEvent({ name: \(q) })"
    }

    /// animationEvent 시뮬(테스트/헤드리스 — 브로드캐스트 배달, 실 발화원은 오브젝트 스코프).
    @MainActor public func simulateAnimationEvent(name: String) { dispatchAnimationEvent(name: name) }

    /// 마커 타임라인 1개: 클록 파라미터 + 마커들. lastF = 단조 누적 프레임(초×fps×rate)의 직전 틱 값 —
    /// 초기 -1 로 frame 0 마커가 최초 틱에 발화(PropertyAnimation.firedMarkers 규약).
    struct AnimEventTimeline {
        let events: [AnimationMarker]
        let fps: Float
        let length: Float
        let mode: String
        let rate: Float
        var lastF: Float = -1
    }
    /// 오브젝트(레이어) 단위 발화 타깃: 마커 타임라인들 + 같은 오브젝트의 animationEvent 훅 엔진들.
    enum AnimationClipSource {
        case puppet(uid: Int, model: PuppetModel)
        case model(ModelAnimationState)
    }

    struct AnimEventTarget {
        var timelines: [AnimEventTimeline]
        let engines: [TextScriptEngine]
        var clipSource: AnimationClipSource? = nil
        var clipCursors: [Int: AnimationClipClock] = [:]
        var sampledClipClocks = false
    }
    var animEventTargets: [AnimEventTarget] = []

    /// mount 말미: 오브젝트별로 ① 이벤트 마커 타임라인(프로퍼티 애니 + animationlayers 바인딩 +
    /// 퍼펫/모델 .mdl 재생 클립 — 렌더 경로의 재생 클립 선택과 동일 규칙)과 ② animationEvent 훅 엔진
    /// (기존 스크립트 엔진 + animationlayers blend/visible 스크립트, 후자는 여기서 생성)을 수집.
    /// 2D(GPULayer)·3D(objects3D/Node3D/MeshRenderable) 양 경로 공용. 어느 한쪽이라도 없으면 타깃 제외.
    /// def(SceneLayer)의 이벤트 타임라인: 프로퍼티 애니(options.events) + animationlayers 바인딩.
    private func defEventTimelines(_ def: SceneLayer) -> [AnimEventTimeline] {
        var timelines: [AnimEventTimeline] = []
        for a in def.animations.values where !a.events.isEmpty {
            timelines.append(AnimEventTimeline(events: a.events, fps: a.fps, length: a.length,
                                               mode: a.mode, rate: 1))
        }
        for al in def.animationLayers {
            for a in al.eventTimelines {   // events 보유분만 파스됨(SceneDocument)
                timelines.append(AnimEventTimeline(events: a.events, fps: a.fps, length: a.length,
                                                   mode: a.mode, rate: 1))
            }
        }
        return timelines
    }

    /// def 의 animationlayers blend/visible 스크립트 → 엔진(여기서 생성 — Resources 는 layer 키만 취급).
    private func animLayerEngines(_ def: SceneLayer, currentLayerIndex: Int? = nil) -> [TextScriptEngine] {
        var engines: [TextScriptEngine] = []
        for al in def.animationLayers {
            for src in al.scripts.values {
                if let e = makeScriptEngine(src, layerName: def.name.isEmpty ? nil : def.name,
                                            currentLayerIndex: currentLayerIndex) {  // F743(S-34)
                    engines.append(e)
                }
            }
        }
        return engines
    }

    func addAnimationEventTarget(_ layer: GPULayer) {
        guard let def = layer.def else { return }
        let timelines = defEventTimelines(def)
        let source: AnimationClipSource? = layer.puppet.flatMap { model in
            model.animations.contains { !$0.events.isEmpty } ? .puppet(uid: layer.uid, model: model) : nil
        }
        let hooks = (layer.propScripts.map(\.engine) + layer.animLayerScripts.map(\.engine))
            .filter { $0.hookNames.contains("animationEvent") }
        guard !hooks.isEmpty, !timelines.isEmpty || source != nil else { return }
        animEventTargets.append(AnimEventTarget(timelines: timelines, engines: hooks, clipSource: source))
    }

    func addAnimationEventTarget(_ bb: Billboard3D, definition: SceneLayer) {
        let timelines = defEventTimelines(definition)
        let engines = bb.scripts.map(\.engine)
            + animLayerEngines(definition, currentLayerIndex: bb.layerIndex)
        let hooks = engines.filter { $0.hookNames.contains("animationEvent") }
        guard !timelines.isEmpty, !hooks.isEmpty else { return }
        animEventTargets.append(AnimEventTarget(timelines: timelines, engines: hooks))
    }

    func buildAnimationEventTargets(doc: SceneDocument) {
        animEventTargets = []
        for layer in layers { addAnimationEventTarget(layer) }
        // 3D 씬 빌보드(2D 이미지 레이어 — 실물 젤다 눈꺼풀 blink 가 이 경로): 록스텝 def 로 결속.
        for (i, def) in billboardDefs.enumerated() where billboards.indices.contains(i) {
            addAnimationEventTarget(billboards[i], definition: def)
        }
        guard !doc.objects3D.isEmpty else { return }
        let nodeScripts = Dictionary(nodes3D.map { ($0.id, $0.scripts) }, uniquingKeysWith: { a, _ in a })
        let renderableByID = Dictionary(meshRenderables.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for obj in doc.objects3D {
            var timelines: [AnimEventTimeline] = obj.eventTimelines.map {
                AnimEventTimeline(events: $0.events, fps: $0.fps, length: $0.length, mode: $0.mode, rate: 1)
            }
            for al in obj.animationLayers {
                for a in al.eventTimelines {
                    timelines.append(AnimEventTimeline(events: a.events, fps: a.fps, length: a.length,
                                                       mode: a.mode, rate: 1))
                }
            }
            let state = renderableByID[obj.id]?.animationState
            let source: AnimationClipSource? = state.flatMap {
                $0.model.animations.contains { !$0.events.isEmpty } ? .model($0) : nil
            }
            let engines = (nodeScripts[obj.id]?.map(\.engine) ?? []) + (state?.scripts.map(\.engine) ?? [])
            let hookEngines = engines.filter { $0.hookNames.contains("animationEvent") }
            guard !hookEngines.isEmpty, !timelines.isEmpty || source != nil else { continue }
            animEventTargets.append(AnimEventTarget(timelines: timelines, engines: hookEngines, clipSource: source))
        }
    }

    /// 라이브 draw 틱: 각 타임라인의 누적 프레임이 (직전, 현재] 로 전진하며 지나친 마커를
    /// **같은 오브젝트의** 훅 엔진에만 발송. 일시정지 중엔 호출부가 차단(needsDisplay 재드로 방어).
    @MainActor func tickAnimationEvents(time: Float) {
        guard scenePausedAt == nil else { return }
        guard !animEventTargets.isEmpty else { return }
        var fired = false
        for ti in animEventTargets.indices {
            for li in animEventTargets[ti].timelines.indices {
                let tl = animEventTargets[ti].timelines[li]
                let prev = tl.lastF
                let f = time * tl.fps * tl.rate
                guard f > prev else { continue }
                animEventTargets[ti].timelines[li].lastF = f
                let names = PropertyAnimation.firedMarkers(events: tl.events, length: tl.length,
                                                           mode: tl.mode, prevF: prev, curF: f)
                for name in names {
                    fired = true
                    if ProcessInfo.processInfo.environment["WAPLE_ANIMEVT_LOG"] != nil {
                        NSLog("%@", "[WapleAnimEvt] t=\(time) target=\(ti) fired=\(name) (prev=\(prev) cur=\(f) fps=\(tl.fps) len=\(tl.length) mode=\(tl.mode))")
                    }
                    let js = Self.animationEventJS(name: name)
                    for e in animEventTargets[ti].engines { e.callHook("animationEvent", eventJS: js) }
                }
            }
        }
        if fired { mtkView?.needsDisplay = true }
    }

    /// Sample the unwrapped phases used by the corresponding mesh, including scripted rates.
    @MainActor func tickClipAnimationEvents() {
        guard scenePausedAt == nil else { return }
        for index in animEventTargets.indices {
            guard let source = animEventTargets[index].clipSource else { continue }
            typealias Clip = (events: [AnimationMarker], length: Float, mode: String)
            let clocks: [AnimationClipClock]
            let clip: (Int) -> Clip
            switch source {
            case .puppet(let uid, let model):
                clocks = puppetFramePoses[uid]?.clocks ?? []
                clip = { index in
                    let animation = model.animations[index]
                    return (animation.events, Float(animation.lengthFrames), animation.mode)
                }
            case .model(let state):
                clocks = state.clipClocks()
                clip = { index in
                    let animation = state.model.animations[index]
                    return (animation.events, Float(animation.lengthFrames), animation.mode)
                }
            }
            let previous = animEventTargets[index].clipCursors
            let firstSample = !animEventTargets[index].sampledClipClocks
            animEventTargets[index].sampledClipClocks = true
            animEventTargets[index].clipCursors = Dictionary(clocks.map { ($0.layer, $0) },
                uniquingKeysWith: { first, _ in first })
            for clock in clocks where clock.phase.isFinite {
                let prev: Float
                if let last = previous[clock.layer], last.clip == clock.clip {
                    guard last.revision == clock.revision else { continue }
                    prev = last.phase
                } else {
                    prev = firstSample || clock.phase == 0 ? -1 : clock.phase
                }
                let animation = clip(clock.clip)
                for name in PropertyAnimation.firedMarkers(events: animation.events, length: animation.length,
                    mode: animation.mode, prevF: prev, curF: clock.phase) {
                    let event = Self.animationEventJS(name: name)
                    for engine in animEventTargets[index].engines { engine.callHook("animationEvent", eventJS: event) }
                    mtkView?.needsDisplay = true
                }
            }
        }
    }

    /// 전역 leftMouseDown/Up 모니터(데스크탑 창은 ignoresMouseEvents=true — 클릭은 다른 앱으로 가고
    /// 전역 모니터가 관찰한다, ParallaxController 의 mouseMoved 와 동일 규약. 권한 불요).
    /// WE 규약: down 시 cursorDown+cursorClick(기존 e2e 검증 타이밍 유지), up 시 cursorUp.
    func startClickMonitorIfNeeded() {
        // [2026-08-26] 캡처 핀 게이트 — `startMediaPollingIfNeeded`(:953)·`startPointerMonitor`(:2217)와
        // 같은 모양이다. **여기에만 이 게이트가 없었다.** 2026-08-25 라운드가 포인터·미디어폴러
        // 둘만 막고 이 셋째를 빠뜨렸고, 그래서 캡처 중에도 전역 클릭 모니터가 설치됐다 —
        // 콜백은 창 가드(`pointerSceneCoords()`)보다 **먼저** `pointerButton.setDown` 을 실행하므로
        // (`deliverGlobalMouse` 첫 줄) 캡처 도중의 물리 클릭이 `g_PointerState.z` 임펄스로
        // 프레임에 구워질 수 있었다(BACKLOG "캡처 경로 잔여 갭 2건" ①).
        // 캡처에서는 그게 한 프레임짜리가 아니다 — `.z` 를 임펄스로 되돌리는 프레임 꼬리
        // `pointerButton.endFrame()` 은 리포 전체에서 `draw(in:)` 한 곳(:2375)에만 있고
        // `captureFrames` 는 그 경로를 타지 않으므로, 한 번 눌린 상태가 그 캡처의 **모든** 프레임에
        // `clickImpulse = 1` 로 남는다(`PointerButtonState.clickImpulse` — WapleCore/PointerHit.swift:280).
        // 골든 픽셀 방향: 캡처에 도달하는 라이브 입력의 **순감**이다 — 안 켜면 임펄스가 0으로
        // 고정되고(`PointerButtonState` 미주입 = 무클릭), 클릭이 없던 캡처는 종전과 동일하다.
        guard scenePausedAt == nil, effectiveCapturePointerUV == nil else { return }
        guard clickMonitor == nil else { return }
        // F725: g_PointerState(cursorripple/fluidsim) 를 쓰는 셰이더가 있는 씬도 JS 훅 없이 클릭 상태를
        // 받아야 한다. 이벤트 배달 자체는 dispatchPointerEvent 가 hook 보유 엔진으로만 하므로, 전역
        // 모니터를 항상 설치핻도 무해하고 비용이 낮다(ParallaxController 의 mouseMoved 와 동일 규약).
        // [2026-08-26 단서] 위 "항상" 은 이제 **라이브 인스턴스에 한정**된다 — 캡처 인스턴스는 머리
        // 게이트에서 돌아선다. F725 의 근거(훅 없는 셰이더도 클릭 상태가 필요하다)는 라이브에서만
        // 참이고, 캡처는 애초에 결정적이어야 하므로 그 요구가 없다.
        // [2026-08-25] `MainActor.assumeIsolated` — AppKit 전역 모니터 콜백은 **메인 스레드**에서
        // 배달된다(`ParallaxController.onOffset` 과 동일 규약). `startClickMonitorIfNeeded` 자체는
        // `mount` 가 오프메인에서 부를 수 있어 비격리로 남지만, **이 클로저가 실행되는 곳은 메인**이라
        // `deliverGlobalMouse`(라이브 전용, `@MainActor`)를 여기서 부르는 것은 정당하다.
        // 표기 회피가 아니라 런타임 단언이다 — 규약이 깨지면 여기서 즉시 죽는다(AppDelegate:32-34).
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] ev in
            let isDown = ev.type == .leftMouseDown
            MainActor.assumeIsolated { self?.deliverGlobalMouse(isDown: isDown) }
        }
    }

    /// 화면 포인터 위치 → 뷰 좌표 → 씬(프로젝션) 좌표(FitMode 보정 포함). 창 밖/레터박스는 nil.
    /// 헤드리스(창 없음)는 배달 불가 — 테스트는 simulateCursorClick 사용.
    @MainActor func pointerSceneCoords() -> SIMD2<Float>? {
        guard let view = mtkView, let win = view.window else { return nil }
        let inWindow = win.convertPoint(fromScreen: NSEvent.mouseLocation)
        let inView = view.convert(inWindow, from: nil)
        guard view.bounds.contains(inView) else { return nil }
        return sceneCoordsForPresentedFrame(viewPoint: inView, viewSize: view.bounds.size)
    }

    /// 현재 표시 경로와 같은 view→scene 역매핑. 별도 seam으로 두어 2D aspect/zoom과
    /// target aspect로 직접 투영하는 3D 경로가 입력에서도 같은 규약을 쓰는지 픽셀 없이 검증한다.
    func sceneCoordsForPresentedFrame(viewPoint: CGPoint, viewSize: CGSize) -> SIMD2<Float>? {
        SceneRenderer.sceneCoords(viewPoint: viewPoint, viewSize: viewSize,
                                  projW: projW, projH: projH,
                                  // 원근 3D는 drawable aspect로 직접 투영해 target 전체를 채운다.
                                  // 2D fit/fill을 입력에만 역적용하면 보이는 대역을 nil로 잘라낸다.
                                  fitMode: is3D ? .stretch : SceneRenderSettings.fitMode,
                                  // 3D는 camera pose/FOV로 줌을 표현하며 2D camera/general zoom
                                  // 채널을 draw에 적용하지 않는다. 입력만 stale 2D 줌을 역적용하면 안 된다.
                                  zoom: is3D ? 1 : currentCameraZoom)
    }

    @MainActor func deliverGlobalMouse(isDown: Bool) {
        guard scenePausedAt == nil else { return }
        pointerButton.setDown(isDown)  // g_PointerState 라이브 배관(위치 무관 물리 버튼 상태) — 헤드리스는 모니터 미설치라 미도달.
        guard let p = pointerSceneCoords() else {
            // 창 밖(레터박스 포함)에서는 히트 오브젝트가 없다 — 뗌은 클릭이 아니고, 누름도
            // 직전 눌림을 무효화한다(스테일 홀드 맵이 다음 뗌을 클릭으로 만들면 안 된다).
            clickLatch.cancel()
            return
        }
        let covering = pointerTargetsCovering(p)
        if isDown {
            clickLatch.press(covering)
            dispatchPointerEvent(hook: "cursorDown", x: p.x, y: p.y)
        } else {
            dispatchPointerEvent(hook: "cursorUp", x: p.x, y: p.y)
            // U-W9: `cursorClick` 은 **뗄 때**, 그것도 **누를 때 잡아 둔 오브젝트에서 떼었을 때만**이다
            // (`0x14018a787` `test dl,dl` → `je 0x14018a7aa` → 홀드 맵 `scene+0x2c0` find,
            //  end 면 스킵. 통과하면 `0x14018a833` `mov r9d, 0xb` = 훅 인덱스 11).
            // 종전 Waple 은 누를 때 cursorDown 과 함께 쐈다 — 눌렀다가 밖으로 끌고 나가서 떼도 클릭이었다.
            let clicked = clickLatch.release(covering)
            if !clicked.isEmpty {
                dispatchPointerEvent(hook: "cursorClick", x: p.x, y: p.y, only: Set(clicked))
            }
        }
    }

    /// 미디어 소비 스크립트(media*Changed export)가 있을 때만 폴링 시작(웹과 같은 5초 규약).
    /// F722: $mediaThumbnail/$mediaPreviousThumbnail 요청 레이어가 있어도 시작(아트워크 텍스처 공급 필요).
    /// X-③: 레이어 자신의 베이스 텍스처가 아니라 **이펙트 패스** usertextures 로만 $mediaThumbnail 을
    /// 요청하는 경우(레이어/텍스트 effects[] 의 mediaArtworkSlots)도 동일하게 폴링을 트리거해야 한다 —
    /// 그렇지 않으면 buildPassBindings 가 슬롯을 기록해도 mediaArtworkTexture 가 영원히 nil.
    func startMediaPollingIfNeeded() {
        // [2026-08-25] 캡처 핀 게이트 — `startPointerMonitor`(아래)의 기존 내부 게이트와 같은 모양이다.
        // 포인터 핀(`capturePointerUV`)이 걸려 있다는 것은 이 인스턴스가 캡처 하네스의
        // 것이라는 뜻이고(SnapshotPipeline.captureFrame · AppDelegate.captureSceneStill 이 생성 직후 대입),
        // 캡처는 라이브 입력을 켜지 않는다. "폴러는 5초 주기라 짧은 캡처 동안 안 불린다" 는 종전
        // 방어는 첫 폴에서 성립하지 않는다 — `start()` 가 타이머 등록 직후 `t.fire()` 로 즉시 폴하고
        // (MediaPoller.swift:40) 배달 4종은 메인에서 온다. 폴러가 켜진 인스턴스를 백그라운드 큐가
        // 쓰면 메인 콜백이 겹칠 수 있으므로(BACKLOG 잠재 결함 "캡처 인스턴스가 라이브 모니터를
        // 시작한다") 시작 자체를 막는다. 골든 픽셀 불변 — CLI 경로는 이미 핀 상태였고 파이프라인이
        // 메인 동기 실행이라 배달이 캡처 창에 들어온 적이 없다(위 클래스 선언 툼스톤 문단).
        // [2026-08-26] 전역 `SceneRenderer.capturePointerUV` → **인스턴스** 프로퍼티. 판정 자체는
        // 종전과 같고(핀 유무), 달라진 것은 "누구의 핀인가" 다 — 이제 남의 캡처가 이 인스턴스의
        // 폴러를 끄지 못한다(클래스 선언 [2026-08-26 정정] ②).
        guard scenePausedAt == nil, effectiveCapturePointerUV == nil else { return }
        let mediaHooks: Set<String> = ["mediaPlaybackChanged", "mediaPropertiesChanged",
                                       "mediaThumbnailChanged", "mediaTimelineChanged", "mediaStatusChanged"]
        func effectsWantArtwork(_ effects: [EffectGPU]) -> Bool {
            effects.contains { eff in
                guard case .translated(let passes, _, _) = eff.bind else { return false }
                return passes.contains { !$0.mediaArtworkSlots.isEmpty }
            }
        }
        let wantsArtwork = layers.contains(where: { $0.mediaArtwork != .none || effectsWantArtwork($0.effects) })
            || textLayers.contains(where: { effectsWantArtwork($0.effects) })
        guard mediaPoller == nil,
              wantsArtwork || eventEngines.contains(where: { !$0.hookNames.isDisjoint(with: mediaHooks) }) else { return }
        func q(_ s: String) -> String {
            (try? String(data: JSONEncoder().encode(s), encoding: .utf8) ?? "\"\"") ?? "\"\""
        }
        let poller = MediaPoller(provider: nowPlayingProvider ?? AppleScriptNowPlayingProvider())
        // [2026-08-25] `MediaPoller` 의 콜백 4종은 **메인에서만 불린다** — 그 파일 머리말이
        // 계약으로 적어 뒀고(Timer 는 `RunLoop.main`, 백그라운드 fetch 는 `DispatchQueue.main.async`
        // 복귀), 코드도 그렇다. `startMediaPollingIfNeeded` 자체는 `mount` 가 오프메인에서 부를 수
        // 있어 비격리로 남지만, **아래 네 클로저가 실행되는 곳은 메인**이다. 그 사실을 단언으로 적는다.
        poller.onPlayback = { [weak self] info in
            MainActor.assumeIsolated {
                self?.dispatchSceneEvent("mediaPlaybackChanged",
                                         eventJS: "new MediaPlaybackEvent({ state: \(info.state.rawValue) })")

            }
        }
        poller.onStatus = { [weak self] enabled in
            MainActor.assumeIsolated {
                self?.dispatchSceneEvent("mediaStatusChanged", eventJS: "new MediaStatusEvent({ enabled: \(enabled) })")
            }
        }
        poller.onProperties = { [weak self] info in
            MainActor.assumeIsolated {
                self?.dispatchSceneEvent("mediaPropertiesChanged", eventJS: "new MediaPropertiesEvent(\(info.propertiesJSON))")
            }
        }
        poller.onTimeline = { [weak self] info in
            MainActor.assumeIsolated {
                self?.dispatchSceneEvent("mediaTimelineChanged",
                                         eventJS: "new MediaTimelineEvent(\(info.timelineJSON))")
            }
        }
        poller.onThumbnail = { [weak self] _, artwork in
          MainActor.assumeIsolated {
            // F722: $mediaThumbnail/$mediaPreviousThumbnail 레이어용 라이브 아트워크 텍스처 갱신 —
            // 직전 트랙은 previous 로 이월. 온디맨드(정지) 씬도 새 아트워크가 보이도록 재드로 요청.
            guard let self, self.scenePausedAt == nil else { return }
            if wantsArtwork, let device = self.device,
               let tex = self.decodeArtworkTexture(artwork, device: device) {
                self.mediaPreviousArtworkTexture = self.mediaArtworkTexture
                self.mediaArtworkTexture = tex
                self.mtkView?.needsDisplay = true
            }
            // 주색 추출 실패(디코드 불가)도 이벤트 생략 — 색 없는 썸네일 이벤트는 실물 소비자에 무의미.
            guard let p = ArtworkColors.palette(imageData: artwork) else { return }
            func v(_ c: SIMD3<Float>) -> String { "new Vec3(\(c.x), \(c.y), \(c.z))" }
            self.dispatchSceneEvent("mediaThumbnailChanged", eventJS: """
                new MediaThumbnailEvent({ primaryColor: \(v(p.primary)), secondaryColor: \(v(p.secondary)), \
                tertiaryColor: \(v(p.tertiary)), textColor: \(v(p.textColor)), \
                highContrastColor: \(v(p.highContrast)), hasThumbnail: true })
                """)
          }
        }
        mediaPoller = poller
        poller.start()
    }

    /// 씬 오브젝트 순서의 병합 드로우 플랜(레이어/파티클/텍스트 인터리브). mount 에서 1회 구성.
    /// mesh3D: F721 ortho 하이브리드 — 2D(정사영) 씬의 .mdl 오브젝트를 씬 order 에 맞춰 인터리브 드로우.
    struct DrawItem { enum Kind { case layer, particle, text, mesh3D, geometry }; let kind: Kind; let idx: Int }
    var drawPlan: [DrawItem] = []
    /// F721(S-12): ortho(2D) 씬 + .mdl 오브젝트 하이브리드 모드 — build3D 로 메시/노드만 적재(빌보드는
    /// 2D 레이어와 중복이라 폐기)하고 encodeDrawPlan 의 .mesh3D 아이템이 ortho 투영 메시 패스로 그린다.
    var ortho3DHybrid = false

    /// 씬 내부 video-텍스처 레이어 존재 여부 — shouldAnimate 게이트(비디오는 연속 렌더 필요).
    /// 실제 프레임 공급자는 각 GPULayer.video 에 있고, pause/resume/teardown 은 layers 를 순회한다.
    var hasVideoLayer = false
    /// 비디오 레이어 라이브 재생이 기동됐는지(첫 draw 에서 1회) — 매 프레임 순회 회피 플래그.
    var videoLayersLive = false
    /// 씬 sound 레이어 재생기(라이브 mount 한정 — 헤드리스에선 미생성). pause/resume/teardown 에 연동.
    var sceneAudio: SceneAudioPlayer?
    /// 재생정책 음소거(stage 3①). `sceneAudio` 는 mount 마다 새로 만들어지므로 여기 남겨 두고
    /// 생성 직후 다시 먹인다 — 안 그러면 배경을 바꾸는 순간 음소거가 조용히 풀린다.
    var policyMuted = false
    var mtkView: MTKView?
    private var isOffscreenMount = false
    private var effectiveCapturePointerUV: SIMD2<Float>? {
        capturePointerUV ?? (isOffscreenMount ? OffscreenCapture.scenePointerUV : nil)
    }
    var device: MTLDevice?
    var queue: MTLCommandQueue?
    var lastPresentedTexture: MTLTexture?
    var sceneMountGeneration: UInt64 = 0
    var scriptScreenSize = CGSize.zero
    var automaticProjection = false
    var initialPresentNotBefore: CFAbsoluteTime = 0
    var colorGradingSettings = SceneColorGradingSettings()
    var colorGradingLUT: MTLTexture?
    var colorGradingPass: SceneColorGradingPass?
    var postProcessIntermediate: MTLTexture?
    var cameraPathTimeline: CameraMotion.Timeline?
    var cameraFadeAlpha: Float = 0
    var cameraFadeTint = SIMD3<Float>.zero
    var pipeline: MTLRenderPipelineState?
    /// 일반 2D material additive용 v_main/f_main 파이프라인. nil이면 기본 over로 폴백.
    var layerAdditivePipeline: MTLRenderPipelineState?
    /// DIRECTDRAW 이펙트 체인 출력 전용(f_main_premul) — 블렌드 상태는 `pipeline` 과 동일한
    /// premultiplied-over(one, 1-srcA)이고 프래그먼트만 premultiply 를 생략한다.
    /// nil(컴파일 실패)이면 encodeLayer 가 f_main 폴백(종전 이중곱 동작 — 무크래시).
    var layerPremultipliedPipeline: MTLRenderPipelineState?
    var blendPipeline: MTLRenderPipelineState?
    /// 컴포지션(_rt_FullFrameBuffer) 레이어 파이프라인(f_compose) — 프레임버퍼를 화면좌표로 샘플.
    /// nil(컴파일 실패)이면 encodeLayer 가 f_main 폴백(종전 stretch 동작 — 무크래시).
    var composePipeline: MTLRenderPipelineState?
    /// 2D 포워드 라이팅 파이프라인(f_lit) — 라이트 씬의 LIGHTING:1 레이어 전용. nil 이면 미사용.
    var litPipeline: MTLRenderPipelineState?
    /// 감사 V07: NoInterpolation(GPULayer.noInterp) 무효과 레이어 전용 nearest 변형(f_main over/additive,
    /// f_blend, f_compose, f_lit — QuadShaders.nearestSource 동명 함수). noInterp 레이어가 있을 때만 빌드,
    /// nil(미빌드/컴파일 실패)이면 encodeLayer 가 대응 선형 파이프라인으로 폴터(무회귀·무크래시).
    var pipelineNearest: MTLRenderPipelineState?
    var layerAdditiveNearestPipeline: MTLRenderPipelineState?
    var blendNearestPipeline: MTLRenderPipelineState?
    var composeNearestPipeline: MTLRenderPipelineState?
    var litNearestPipeline: MTLRenderPipelineState?
    /// 스프라이트 프레임 추출 파이프라인(v_spriteframe/f_spriteframe) — 아틀라스 서브렉트를 프레임크기
    /// dst 로 nearest 1:1 복사(종전 blit.copy 대체 → BC 아틀라스 네이티브 상주 가능). nil 이면
    /// spriteFrameTexture 가 원본 아틀라스 그대로 폴백(무크래시).
    var spriteFramePipeline: MTLRenderPipelineState?
    /// A2 HDR: 씬 general.hdr && 톤맵 파이프라인 빌드 성공 시에만 true(빌드 실패 시 종전 LDR 폴백).
    /// 참이면 acc/합성 스냅샷을 float(rgba16Float)로, acc→타깃 blit 을 톤맵 패스로 대체한다.
    var sceneIsHDR = false
    /// HDR 최종 포스트 패스(float 합성 버퍼 → bgra8 saturate 클램프). sceneIsHDR 일 때만 존재.
    var hdrPost: HDRPostPass?
    /// Authored gate, kept separate from pass availability so construction failure can raw-fallback.
    var sceneWantsLDRBloom = false
    var ldrBloomParameters = LDRBloomParameters.defaults
    var ldrBloomPass: LDRBloomEncoding?
    /// #22 HDR bloom authored 게이트(`hdr && bloom`).
    ///
    /// 도달: **설치본 `wallpaper_engine` 3씬** · 동봉 `WEAssets` 1씬 — 짝 선언
    /// `HDRBloomParameters`(HDRBloomPass.swift)의 "186 중 3" 과 같은 사실이다(그쪽이 정본 표기).
    /// r2-H6 정정 — 종전 이 줄은 라벨 없는 "코퍼스 8씬" 이라 짝 선언과 8 대 3 으로 갈려 있었다.
    /// 재현: 각 코퍼스의 `scene.json` 을 순회해 `general.hdr` 과 `general.bloom` 이 **둘 다** 참인
    /// 씬을 센다(`{"value":…}` 바인딩은 언랩).
    ///
    /// 패스 생성 실패 시 hdrPost(클램프) 폴백.
    var sceneWantsHDRBloom = false
    var hdrBloomParameters = HDRBloomParameters.defaults
    var hdrBloomPass: HDRBloomEncoding?
    /// H6: HDR bloom 8-레벨 피라미드(기존 단일 레벨 대비 글로우 반경 확장 — WE 실측 8단).
    var hdrBloomPyramidPass: HDRBloomPyramidEncoding?
    /// P③: 피라미드 전용 원본 저작값 — hdrBloomParameters.strength 는 단일레벨 HDRBloomPass 폴백을
    /// 위해 ×max(1,iterations) 로 보정돼 있어(HDRBloomPass.strengthScale 주석) 피라미드에 그대로
    /// 쓰면 N레벨 가산 누적과 겹쳐 이중 보정된다. 피라미드는 raw strength 와 저작
    /// bloomhdrscatter/bloomhdriterations 를 그대로 받는다(SceneRendererFinalizer 가 소비).
    var hdrBloomPyramidStrength: Float = 0
    var hdrBloomPyramidScatter: Float = HDRBloomPyramidParameters.defaults.scatter
    var hdrBloomPyramidLevels: Int = 8
    /// H5: 볼륨 라이트 샤프트 패스(castVolumetrics 라이트).
    var volumetricLightPass: VolumetricLightPass?
    /// HDR 경로 실효 게이트(2D·3D 공통). 3D 씬도 acc/메시/파티클 파이프라인이 accPixelFormat(float)로
    /// 승격되므로(mesh3DPipeline/particle3DPipeline) HDRBloomPass 에 도달 — 유일 HDR 골든(3470948192=3D) 대조 가능.
    /// P①: accPixelFormat(레이어/메시/파티클 파이프라인 어태치먼트 포맷)과 동일 조건으로 좁힘 —
    /// 종전엔 sceneIsHDR 단독이라 quality low/medium + hdr 씬에서 accPixelFormat 은 bgra8Unorm 인데
    /// pooledOffscreen(bgra:true)(:242)의 float 승격은 hdrActive 만 보고 rgba16Float 를 만들어
    /// 렌더 타깃-파이프라인 포맷이 불일치했다(감사 P① id 3/5/17/36/45, quality 키 보유 씬 0/460 —
    /// 잠복이었으나 구성 가능한 입력). 이제 hdrActive 는 accPixelFormat 이 실제로 float 일 때만 true —
    /// pooledOffscreen/finalizeScene(HDR 블룸·hdrPost 분기)이 전부 이 값 하나로 정합.
    var hdrActive: Bool { sceneIsHDR && accPixelFormat == .rgba16Float }
    /// acc 를 타깃으로 하는 파이프라인(f_main/f_blend/f_lit/particle/text)의 컬러 어태치먼트 포맷.
    /// HDR 이면 float(>1 보존) — mount 에서 sceneIsHDR 확정 후 파이프라인 생성에 사용.
    /// H7: 품질 설정 반영 — low/medium 은 hdr 여도 bgra8Unorm(성능 우선), high/ultra 는 hdr 시 rgba16Float.
    /// P①: 단일 소스 — hdrActive/pooledOffscreen 의 float 승격 판정이 이 계산을 그대로 미러링한다(위 참조).
    var accPixelFormat: MTLPixelFormat {
        switch sceneQuality {
        case .low, .medium: return .bgra8Unorm
        case .high, .ultra: return sceneIsHDR ? .rgba16Float : .bgra8Unorm
        }
    }
    /// H7: 품질 설정 스냅샷. **WE 키가 아니라 Waple 확장이다**(바이너리 전수에서 `quality` 는
    /// `uiquality` 하나뿐이고 씬 general 어휘 39종에 없다) — SceneDocument.Quality 주석 참조.
    var sceneQuality: SceneDocument.Quality = .ultra
    /// 씬당 라이트 유니폼(상수) — forwardLit=false(라이트 씬 아님)면 전 레이어 f_main(무회귀).
    var forwardLit = false
    // 길이 8 = SceneDocument.ForwardUniforms.slotCount = QuadShaders.f_lit 루프 상한(셋이 같은 계약).
    // 종전 4 는 F660 의 3D 8-라이트 상향이 2D 레인에 도달하지 않아 남아 있던 값이다.
    var lightPositions = [SIMD4<Float>](repeating: .zero, count: SceneLight3D.ForwardUniforms.slotCount)    // [8] xyz=world, w=exponent
    var lightColorRadius = [SIMD4<Float>](repeating: .zero, count: SceneLight3D.ForwardUniforms.slotCount)  // [8] rgb=color×intensity, w=radius
    // F800(S-9): kind/axis/cone — f_lit 버퍼 6/7. ForwardUniforms(WapleCore) 팩 그대로.
    var lightAxisCone = [SIMD4<Float>](repeating: .zero, count: SceneLight3D.ForwardUniforms.slotCount)     // [8] xyz=forward(blue축), w=cone outer cos
    var lightKindCone = [SIMD4<Float>](repeating: .zero, count: SceneLight3D.ForwardUniforms.slotCount)     // [8] x=kind(0/1/2), y=cone inner cos
    var lightAmbient = SIMD4<Float>(0, 0, 0, 0)                        // xyz=flat ambient (genericimage4)
    var layers: [GPULayer] = []
    var clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
    /// `general.clearenabled`(SceneDocument.clearEnabled) — false 면 2D acc 를 매 프레임 지우지 않고
    /// 누적한다(잔상 = 엔진 동작). 기본 true(무회귀 — 코퍼스 161/161 전건 true).
    var clearEnabled = true
    /// clearenabled=false 씬 전용 누적 버퍼 — 풀 텍스처(pooledOffscreen)는 체크아웃 순서 변동(이펙트
    /// 가시성 토글 등)으로 프레임 간 동일성이 깨질 수 있고 신규 할당분은 내용이 미정의라, 전용 유지 +
    /// 첫 프레임 1회 클리어(trailAccPrimed)로 정의된 시작을 보장한다. 마운트/리사이즈 시 재확보.
    var trailAcc: MTLTexture? = nil
    var trailAccPrimed = false
    /// Wallpaper Engine `scene+0x340/+0x344`: 정사영 씬 픽셀 단위의 카메라 시차 초점.
    /// 오브젝트 이동과 `g_ParallaxPosition`이 이 한 상태에서 갈라진다.
    ///
    /// **중립은 0 이 아니라 캔버스 중앙이다.** 레이어 오프셋 식이 `(origin − focus)`(SceneGeometry
    /// 의 `parallaxLayerOffset`)라 focus=(0,0) 은 "무이동" 이 아니라 좌상단 기준 **최대 편향**이다.
    /// `parallaxFocus`(SceneGeometry) 자신도 `mouseInfluence=0` 이면 정확히 캔버스 중앙을 돌려준다.
    /// 선언 기본은 `projW`/`projH` 선언 기본(1920×1080)의 중앙이고, 실제 씬 크기 기준 중립은
    /// mount·teardown·captureFrames 가 `resetCameraParallaxNeutral()` 로 한 곳에서 심는다.
    var parallaxFocus = SIMD2<Float>(960, 540)
    /// Wallpaper Engine renderState `+0x9c/+0xa0`: `clamp01(focus / projectionSize)`.
    /// 포인터 UV(`pointerUV`)와 별도 슬롯이며, EngineU 마지막 float4의 xy로 패킹한다.
    ///
    /// **의도적 이탈(비활성 경로 한정).** 실물 renderState 생성자 `0x14017c6d0`(`FUN_14017c6d0`)은
    /// 이 슬롯도 0 으로 심고, `cameraparallax` 가 꺼져 있으면 매 프레임 갱신 블록 자체를 건너뛴다
    /// (`0x140189b54 je` — 리포 내 대응 서술은 `CameraMotion.FrameOutput.parallaxUniform` 의
    /// "시차가 꺼져 있으면 nil, 생성자 값이 남는다"). 그런데 이 슬롯의 유일한 소비자인
    /// `depthparallax.vert` 는 `vec2 prlxInput = g_ParallaxPosition * 2 - 1;` 로 읽으므로
    /// 0 은 중립이 아니라 `(-1,-1)` = 최대 음의 편향이다. Waple 은 정본 중립
    /// `clamp01(focus/projectionSize)` 의 무저작 값(= `(0.5,0.5)`, SceneGeometry `parallaxUniform`
    /// 주석)을 **비활성 경로에도** 심어 `cameraparallax:false` 씬이 영구 최대 편향으로 그려지는 것을
    /// 막는다. 활성 경로는 종전대로 `advanceCameraParallax` 가 매 갱신에서 덮어쓴다(거동 불변).
    var parallaxPosition = SIMD2<Float>(0.5, 0.5)
    /// objects[] order별 최상위 렌더 root. WE draw 경로는 leaf 자신의 origin/depth가 아니라
    /// parent 포인터를 끝까지 따라간 root의 공통 슬롯을 사용한다. interaction은 이 표를 쓰지 않는다.
    var cameraParallaxRootByOrder: [Int: SceneObjectParallaxDescriptor] = [:]
    /// objects[] order별 현재 leaf 원본 슬롯. interaction의 leaf-depth와 동적 origin delta 기준이다.
    var cameraParallaxLeafByOrder: [Int: SceneObjectParallaxDescriptor] = [:]
    /// 이번 encode에서 평가된 object order별 현재 월드 origin. 보통 draw 순서대로 채우며,
    /// child보다 뒤에 있는 image root의 순수 origin keyframe만 dependency prepass가 먼저 채운다.
    var cameraParallaxFrameOriginByOrder: [Int: Vec2] = [:]
    /// 저작 투영 플래그. `is3D`는 GPU 자원 로드 성공 여부라 시차 이동 규약의 근거가 아니다.
    var orthographicScene = true
    var parallaxEnabled = false
    var parallaxAmount: Float = 1
    var parallaxMouseInfluence: Float = 1
    /// WE cameraparallaxdelay. 0 이하는 즉시, 양수는 `10·(1−delay/3)·dt` 선형 보간 계수.
    var parallaxDelay: Float = 0
    let parallax = ParallaxController()
    /// WE 포인터 UV(0..1, 상단 원점). 마우스 미구동/헤드리스 = **`(0,0)`**.
    /// O-W1(실측 2026-08-21): renderState 생성자 `0x14017c6d0` 이 `xor eax,eax` 후
    /// `mov qword [rcx+0x8c], rax`(`0x14017c77d`) 로 두 float 을 0 으로 심는다 —
    /// 실물의 "커서가 아직 씬에 들어오지 않은" 상태는 화면 중앙이 아니라 **좌상단(=화면 밖 취급)** 이다.
    /// 종전 `(0.5,0.5)` 는 미구동 씬에서 `cursorripple` 파문을 화면 한복판에 앉혔다.
    /// (캡처 골든은 `SnapshotPipeline.capturePointerUV` 가 따로 핀하므로 이 값과 무관 — §보고서 넘길 것)
    var pointerUV = SIMD2<Float>(0, 0)
    /// 캡처 하네스용 포인터 핀 — 설정하면 mount 가 **라이브 입력 모니터를 아예 켜지 않고** pointerUV 를
    /// 이 값으로 고정한다(nil = 라이브 커서, 기존 동작). 하네스가 이 렌더러를 **직접 만들므로**
    /// 생성 직후 · `mount` 전에 대입한다(SnapshotPipeline.captureFrame · AppDelegate.captureSceneStill).
    /// `teardown()` 은 이 값을 지우지 않는다 — 씬 상태가 아니라 **하네스 설정**이고, `mount` 머리의
    /// teardown 이 지워 버리면 마운트 직전에 건 핀이 곧바로 사라진다.
    ///
    /// 걸려 있으면 라이브 모니터 **셋 전부**를 시작하지 않는다 — 포인터(startPointerMonitor 내부
    /// 게이트) · 미디어 폴러(startMediaPollingIfNeeded 머리 게이트, 2026-08-25) ·
    /// 클릭(startClickMonitorIfNeeded 머리 게이트, 2026-08-26). 핀 = "이 인스턴스는 캡처 하네스 것"
    /// 이라는 단일 표식이고, 캡처는 어떤 라이브 모니터도 켜지 않는다.
    ///
    /// 왜 필요한가(2026-08-02 실측, spec/golden/nondeterminism.json → oracle.nondet.rootCause):
    /// mount 가 `parallaxEnabled || hasEffects` 면 마우스 모니터를 켜고 그 콜백이 pointerUV 를
    /// 라이브 커서로 채우는데, 이 값이 이펙트 유니폼 g_PointerPosition 으로 들어간다. 캡처는 시각·
    /// 오디오·난수·fitMode 를 전부 핀하면서 포인터만 안 핀했고, 그래서 **캡처할 때 사람 커서가 어디
    /// 있었는지가 골든 픽셀에 구워졌다** — 전 코퍼스 170종 중 29종이 세션마다 다른 값을 냈고
    /// (커서가 제자리로 돌아오면 이전 값이 그대로 재현됐다) 셀프체크는 같은 프로세스라 못 봤다.
    /// pause() 는 monitor 를 멈추지만 이미 들어온 pointerUV 는 되돌리지 않는다 — 그래서 시작 자체를 막는다.
    ///
    /// [2026-08-26] ~~`nonisolated(unsafe) public static var` — TextScriptEngine 의 캡처 결정성 핀
    /// 3종과 같은 계약이다. SnapshotPipeline.pinRenderSettings 가 마운트 전에 한 번 쓰고(defer 로
    /// 복원) 그 뒤 캡처는 읽기만 하므로, 캡처 중 이 값을 바꾸는 경로는 설계상 존재하지 않는다.~~
    /// → **그 계약은 성립하지 않았다. 전역을 버리고 인스턴스 저장 프로퍼티로 내렸다.**
    /// 종전 문장이 틀렸던 지점은 셋이다. ① "한 번 쓰고 읽기만" 이 **한 스레드 안에서** 참일 뿐이다 —
    /// 쓰는 쪽 `AppDelegate.captureSceneStill` 은 백그라운드 큐이고 읽는 쪽 `updateParallax` 는
    /// `@MainActor` 라, 비원자 옵셔널의 교차 스레드 접근이 그대로 남아 있었다. ② 이 핀이 게이트하는
    /// 대상은 **인스턴스별**인데 전역이라, 캡처가 핀을 쥔 수 초 동안 마운트되는 **라이브** 씬이
    /// 자기 모니터를 건너뛰었다(그 배경의 커서 반응이 다음 재마운트까지 사망). ③ 전역의
    /// save/set/defer-restore 는 재진입 불가라 동시 캡처 2건의 복원이 교차하면 핀이 영구 잔존한다.
    /// TextScriptEngine 의 3종과 "같은 계약" 이라는 유비도 틀렸다 — 그쪽이 핀하는 것은 JSContext 를
    /// 만들 때 주입하는 **전역 치환**(`Date`·`Math.random`)이고 쓰는 곳도 CLI/GT 하네스뿐이라
    /// (`SnapshotPipeline.pinRenderSettings` · `RealPackagesGroundTruthTests` — 앱 내부 캡처 경로는
    /// 그 둘을 아예 안 건다) 프로세스 전역이 맞는 자리다. 이 핀은 처음부터 렌더러 하나의 성질이었고,
    /// 앱 안에서 라이브 렌더러와 캡처 렌더러가 **같은 프로세스에 공존**한다는 점이 결정적으로 다르다.
    /// 인스턴스 소유가 안전한 근거는 클래스 선언의 `@unchecked Sendable` 문단이다 — 인스턴스는
    /// 한 스레드에서만 쓰이고, 그 스레드가 mount 전에 한 번 쓴 뒤 읽기만 한다.
    /// (참고: `SnapshotPipeline.capturePointerUV` 는 이름이 같지만 **핀 값 상수** 0.5,0.5 다.)
    public var capturePointerUV: SIMD2<Float>?
    var captureFitMode: FitMode?
    /// 직전 draw 프레임의 포인터 UV(g_PointerPositionLast — cursorripple 이전 위치). draw 종료 시 이월.
    /// 기본값은 pointerUV 와 한 쌍이다 — 실물 ctor `0x14017c784` 도 같은 자리에서 qword 0 을 심는다.
    var pointerUVLast = SIMD2<Float>(0, 0)
    /// 포인터 좌버튼 상태 2비트(renderState `+0xa4`) — `g_PointerState` 합성원.
    /// O-W3: `.z`(클릭 힘)는 **누른 첫 프레임에만 1.0** 인 임펄스지 홀드가 아니다. 자세한 근거 VA 는
    /// `PointerButtonState`(WapleCore/PointerHit.swift) 주석. 미주입/헤드리스 = 무클릭.
    var pointerButton = PointerButtonState()
    /// 물리 버튼 눌림(레벨) — 스크립트 `input.cursorLeftDown` 용. `g_PointerState.z` 와 다르다.
    var pointerDown: Bool { pointerButton.isDown }
    /// 현재 프레임 dt 초(g_Frametime — fluidsim 시간적분). draw 가 갱신, 캡처는 1/30 고정(결정적).
    var frameDT: Float = 0
    /// cursorMove 훅 보유 씬만 이동 이벤트 배달(마운트 시 캐시 — 매 마우스무브 스캔 회피).
    var hasCursorMoveHook = false
    var lastCursorMoveAt: CFAbsoluteTime = 0

    /// 정규화 오프셋(중심 0, 가장자리 ±1, AppKit y-up) → WE 포인터 UV(0..1, y-down). (순수)
    static func pointerUV(fromNormalized off: CGPoint) -> SIMD2<Float> {
        SIMD2(Float(off.x + 1) / 2, 1 - Float(off.y + 1) / 2)
    }

    /// 시차 상태를 **중립(무이동)** 으로 되돌린다 — mount·teardown·captureFrames 공용 단일 소스.
    /// 초점은 캔버스 중앙(`mouseInfluence=0` 일 때 `SceneCameraMath.parallaxFocus` 가 내는 값과 동일),
    /// `g_ParallaxPosition` 슬롯은 그 초점의 정규화값 `(0.5,0.5)`(= `parallaxUniform` 의 무저작 중립).
    /// 이탈 근거(실물 생성자는 0 을 심는다)는 `parallaxPosition` 선언부 주석을 볼 것.
    /// `parallaxEnabled` 여부와 무관하게 부른다 — 비활성 씬이 중립을 받는 유일한 경로다.
    func resetCameraParallaxNeutral() {
        parallaxFocus = SIMD2<Float>(projW * 0.5, projH * 0.5)
        parallaxPosition = SIMD2<Float>(0.5, 0.5)
    }

    /// 현재 포인터에서 WE 시차 초점을 한 프레임 전진한다. 산술 정본은 WapleCore의
    /// `SceneCameraMath`이고, 이 함수는 렌더러 상태와 EngineU 슬롯을 연결하는 production bridge다.
    /// `eye`는 shake가 이미 더해진 runtime 카메라 좌표여야 한다. 기본값을 두지 않아
    /// live/capture 호출부가 정적 camera와 shake를 조용히 누락하지 못하게 한다.
    @discardableResult
    func advanceCameraParallax(dt: Float, eye: SIMD2<Float>) -> Bool {
        guard parallaxEnabled else { return false }
        let target = SceneCameraMath.parallaxFocus(
            pointer: Vec2(x: pointerUV.x, y: pointerUV.y),
            mouseInfluence: parallaxMouseInfluence,
            projW: projW, projH: projH,
            eye: Vec2(x: eye.x, y: eye.y)
        )
        let next = SceneCameraMath.parallaxSmoothed(
            current: Vec2(x: parallaxFocus.x, y: parallaxFocus.y),
            target: target, dt: dt, delay: parallaxDelay
        )
        parallaxFocus = SIMD2(next.x, next.y)
        let uniform = SceneCameraMath.parallaxUniform(focus: next, projW: projW, projH: projH)
        parallaxPosition = SIMD2(uniform.x, uniform.y)
        let dx = target.x - next.x, dy = target.y - next.y
        return parallaxDelay > 0 && dx * dx + dy * dy > 1e-6
    }

    /// 헤드리스 캡처의 0→t 결정적 전진. delay>0이면 파티클과 같은 30Hz 소스 스텝으로 밟고,
    /// delay<=0도 t=0에서 한 번 호출해 포인터 기반 즉시 초점을 만든다.
    func advanceCaptureCameraParallax(to targetTime: Float, clock: inout Float,
                                      step: Float = 1.0 / 30.0,
                                      eyeAt: (Float) -> SIMD2<Float>) {
        guard parallaxEnabled, targetTime.isFinite,
              (0...OffscreenCapture.maximumSceneTime).contains(targetTime) else { return }
        if parallaxDelay <= 0 {
            advanceCameraParallax(dt: 0, eye: eyeAt(targetTime))
            clock = max(clock, targetTime)
            return
        }
        OffscreenCapture.advance(clock: &clock, to: targetTime, step: step) { dt, sampleTime in
            advanceCameraParallax(dt: dt, eye: eyeAt(sampleTime))
        }
        // targetTime==0도 renderState 슬롯을 현재(중립 = 캔버스 중앙) focus에서 명시적으로 산출한다.
        if targetTime <= 0 { advanceCameraParallax(dt: 0, eye: eyeAt(0)) }
    }

    /// 프레임 dt(초) 계산(순수, F291). 정지 중(isPaused) 재드로는 완전 동결(0) — 종전엔 직전 라이브
    /// 프레임→pause 시점 간의 잔여 간격이 그대로 dt 가 돼, 정지 후 첫 재드로(호버/리사이즈)에서
    /// dt 구동 시뮬(파티클 sim.step 등)이 최대 50ms 전진했다("시간 동결" 재렌더 의도 위반). 아니면
    /// 직전 프레임과의 간격을 0…50ms 로 클램프(탭 전환 등 큰 델타 방지).
    static func frameDelta(nowT: CFAbsoluteTime, lastFrameTime: CFAbsoluteTime, isPaused: Bool) -> Float {
        guard !isPaused else { return 0 }
        return max(0, min(Float(nowT - lastFrameTime), 0.05))
    }

    /// FitMode 별 콘텐츠 NDC 배율(정점에 곱하는 값) — draw 와 클릭 역매핑의 단일 소스. (순수)
    static func aspectScale(projAspect: Float, viewAspect: Float, fitMode: FitMode) -> SIMD2<Float> {
        switch fitMode {
        case .stretch:
            return SIMD2(1, 1)
        case .fill:
            return projAspect > viewAspect
                ? SIMD2(projAspect / viewAspect, 1) : SIMD2(1, viewAspect / projAspect)
        case .fit:
            return projAspect > viewAspect
                ? SIMD2(1, viewAspect / projAspect) : SIMD2(projAspect / viewAspect, 1)
        }
    }

    /// 정사영 드로우에 더할 root 기준 시차 이동(NDC, aspect 보정 전).
    /// `parallaxDepth`는 여기서 이미 곱하므로 stock/custom vertex 경로에는 단위 depth를 넘긴다.
    func renderCameraParallaxOffsetPixels(order: Int, currentOrigin: Vec2? = nil) -> SIMD2<Float> {
        guard parallaxEnabled, orthographicScene,
              let root = cameraParallaxRootByOrder[order] else { return .zero }
        if let currentOrigin { cameraParallaxFrameOriginByOrder[order] = currentOrigin }
        // root 자체가 이번 프레임 평가를 마쳤으면 그 값을 즉시 쓴다. child는 drawPlan에서 앞서
        // 평가된 root 값을 재사용하며, 동적 상태가 없는/non-rendering root는 raw 슬롯으로 폴백한다.
        let rootOrigin = cameraParallaxFrameOriginByOrder[root.order] ?? root.origin
        let offset = SceneCameraMath.parallaxLayerOffset(
            origin: rootOrigin,
            focus: Vec2(x: parallaxFocus.x, y: parallaxFocus.y),
            amount: parallaxAmount,
            depth: root.depth
        )
        return SIMD2<Float>(offset.x, offset.y)
    }

    func renderCameraParallaxOffset(order: Int, currentOrigin: Vec2? = nil) -> SIMD2<Float> {
        guard projW != 0, projH != 0 else { return .zero }
        let offset = renderCameraParallaxOffsetPixels(order: order, currentOrigin: currentOrigin)
        return SIMD2<Float>(2 * offset.x / projW, 2 * offset.y / projH)
    }

    /// 뷰 좌표(AppKit 하단원점) → 씬 픽셀(W1-yaxis: WE 도 하단원점/y-up — pxToNDC 의 역).
    /// aspectScale 역적용으로 fit 레터박스/fill 크롭 보정 — fit 레터박스 밖 클릭은 nil(대응하는
    /// 씬 좌표가 없음). **주의**: 이 좌표는 pointerSceneCoords()(스크립트 cursorMove/hover 히트
    /// 테스트, layerHitRect — 둘 다 layer.origin 그대로 비교)로만 흐른다. pointerUV(fromNormalized:,
    /// SceneRenderer.swift:723)는 g_PointerPosition(이펙트 셰이더 유니폼) 전용 별개 경로라
    /// 절대 건드리지 않는다(이펙트/합성 패스 UV 불변 제약). (순수)
    static func sceneCoords(viewPoint: CGPoint, viewSize: CGSize, projW: Float, projH: Float,
                            fitMode: FitMode, zoom: Float = 1) -> SIMD2<Float>? {
        guard viewSize.width > 0, viewSize.height > 0, projW > 0, projH > 0, zoom > 0 else { return nil }
        let s = aspectScale(projAspect: projW / projH,
                            viewAspect: Float(viewSize.width / viewSize.height), fitMode: fitMode)
        // zoom = camera 의사-오브젝트 뷰 스케일(draw 의 aspectScale×zoom 과 동일 공식 역적용).
        let nx = Float(viewPoint.x / viewSize.width * 2 - 1) / (s.x * zoom)
        let ny = Float(viewPoint.y / viewSize.height * 2 - 1) / (s.y * zoom)
        guard abs(nx) <= 1, abs(ny) <= 1 else { return nil }
        return SIMD2((nx + 1) / 2 * projW, (ny + 1) / 2 * projH)
    }
    var projAspect: Float = 16.0 / 9.0
    var projW: Float = 1920
    var projH: Float = 1080
    /// W-7/W-8: 정사영 씬의 `perspective:true` 레이어가 쓰는 실효 FOV(도).
    /// `buildLayers`가 문서의 `general.perspectiveoverridefov`를 매 마운트마다 싣고, 실제 정점
    /// 소비부가 `CameraMotion.clampedFovDegrees`로 바이너리의 `[0.1, 179.9]` 규약을 적용한다.
    var layerPerspectiveFov: Float = 95

    // ── camera 의사-오브젝트(P0-2 파스)의 2D 뷰 줌 ─────────────────────────────
    // WE 시맨틱(클린룸 L19 봉인 + 코퍼스 37씬 실측): 2D 씬 투영은 orthogonalprojection dict 가
    // 지배 — fov 는 160/168 씬에서 50 상수(투영 선택자 아님)라 무효, zoom 만 뷰 스케일로 실효
    // (정적 0.75/2.87 + single 인트로 애니 9씬 — 전수 최종 키프레임 1.0 정착). origin.xy 팬은
    // 애니(실측 5씬 — zoom single 인트로와 연동)만 실효 — 정적 base(전수 중립≈0)·스크립트 바인딩
    // (19씬, 미평가 stale base)은 데드존/게이트로 중립 처리(A/B t=6 정착 중립 → 비트동일).
    // path 는 스크립트 파일 참조("scripts/camera_paths_*.json")라 인라인 웨이포인트 부재 → 미소비(YAGNI).
    // 3D 씬의 camera 오브젝트는 경로 웨이포인트(씬당 다수·큐 재생)라 미소비 — draw 3D 분기가
    // 이 상태를 아예 안 읽는다. 정적 비가시 카메라는 파스가 이미 드롭 → first = 첫 가시 카메라.
    var cameraZoomBase: Float = 1
    /// F744(S-18): general.zoom(F695 파스) — 씬 전역 줌 프레이밍. 1 = 무회귀(비기본 실측 7씬 1.006..1.08).
    var sceneZoom: Float = 1
    var cameraZoomAnim: PropertyAnimation?
    /// 마지막으로 그린 프레임의 zoom — 클릭/호버 역매핑(sceneCoords) 정합용.
    var currentCameraZoom: Float = 1
    /// camera origin.xy 팬(중심원점 씬픽셀, neutral=(0,0)). 정적 base 는 전수 중립/스크립트라 미소비 —
    /// 애니(originAnim, 5씬 zoom 인트로 연동)만 실효. single 끝 클램프로 t=6 중립 정착 → A/B 비트동일.
    var cameraOriginBase = SIMD2<Float>(0, 0)
    var cameraOriginAnim: PropertyAnimation?
    /// origin 이 스크립트 바인딩({"script":…} — 실측 19씬, value.x=slider×canvasSize=화면중심)이면 팬 미발화:
    /// 렌더러는 카메라 origin 스크립트를 평가하지 않아 base(직렬화 stale)가 무의미 → 중립 처리(회귀 방지).
    var cameraOriginIsScript = false
    /// camera 의사-오브젝트가 없을 때 쓰는 `scene.camera.eye.xy`. 정사영 파서가 보존한 값이며
    /// view 이동과 parallax focus가 같은 runtime eye를 공유한다.
    var sceneCameraEye2D = SIMD2<Float>(0, 0)
    var hasCameraObject2D = false

    /// mount: 씬 camera 의사-오브젝트 → 뷰 줌/origin 팬 상태. 카메라 없으면 중립 리셋(마운트 재사용 무회귀).
    func applyCameraObjects(_ cams: [SceneCameraObject], sceneCameraEye: SIMD2<Float> = .zero) {
        let cam = cams.first
        self.sceneCameraEye2D = sceneCameraEye
        hasCameraObject2D = cam != nil
        cameraZoomBase = cam?.zoom ?? 1
        cameraZoomAnim = cam?.zoomAnimation
        currentCameraZoom = cameraZoomBase
        cameraOriginBase = SIMD2<Float>(cam?.origin.x ?? 0, cam?.origin.y ?? 0)
        cameraOriginAnim = cam?.originAnimation
        cameraOriginIsScript = cam?.scripts["origin"] != nil
    }

    /// time(초) 시점의 카메라 줌(정적 값 + 키프레임 평가 — single 은 끝 클램프). 카메라 부재 = 1.
    func cameraZoom(at time: Float) -> Float {
        cameraPathTimeline?.pose(at: time)?.zoom ?? cameraZoomAnim?.value(component: 0, atTime: time, base: cameraZoomBase) ?? cameraZoomBase
    }

    /// time(초) 시점의 카메라 origin.xy(중심원점 씬픽셀). 스크립트 바인딩은 중립(미평가 → stale base 무시).
    /// 애니 없으면 정적 base(전수 중립 ≈0) — 팬 오프셋 단계의 데드존이 흡수. single 은 끝 클램프(t=6 정착).
    func cameraOrigin(at time: Float) -> SIMD2<Float> {
        guard !cameraOriginIsScript else { return .zero }
        guard let a = cameraOriginAnim else { return cameraOriginBase }
        return SIMD2<Float>(a.value(component: 0, atTime: time, base: cameraOriginBase.x),
                            a.value(component: 1, atTime: time, base: cameraOriginBase.y))
    }

    /// runtime eye.xy(씬 픽셀) → 전역 투영-NDC 병진. lookAt translation과 같은
    /// `(-2*x/W, -2*y/H)`이며 바이너리에는 서브픽셀 데드존이 없다.
    static func cameraEyeNDCOffset(eye: SIMD2<Float>, projW: Float, projH: Float) -> SIMD2<Float> {
        SIMD2<Float>(-2 * eye.x / max(1, projW), -2 * eye.y / max(1, projH))
    }

    /// camera object가 있으면 그 runtime origin, 없으면 `scene.camera.eye.xy`를 쓴다.
    func baseCameraEye2D(at time: Float) -> SIMD2<Float> {
        if let eye = cameraPathTimeline?.pose(at: time)?.eye { return SIMD2(eye.x, eye.y) }
        return hasCameraObject2D ? cameraOrigin(at: time) : sceneCameraEye2D
    }

    // ── runtime camera + exact shake ───────────────────────────────────────────────
    var cameraShakeEnabled = false
    var cameraShakeAmplitude: Float = 0.5
    var cameraShakeRoughness: Float = 1
    var cameraShakeSpeed: Float = 3
    /// 이번 2D 프레임의 최종 eye를 NDC로 바꾼 전역 view 오프셋. 3D는 eye/center 월드 자세에
    /// 직접 shake를 더하므로 이 슬롯을 항상 0으로 둔다.
    var frameShakeOffset = SIMD2<Float>(0, 0)

    /// 정사영 shake의 exact eye 델타. 단위는 NDC가 아니라 씬 픽셀이다.
    func cameraShakeEyeDelta2D(at t: Float) -> SIMD2<Float> {
        guard cameraShakeEnabled else { return .zero }
        let d = SceneCameraMath.shakeDelta(time: t, speed: cameraShakeSpeed,
                                           amplitude: cameraShakeAmplitude,
                                           roughness: cameraShakeRoughness,
                                           orthographic: true, orthoHeight: projH)
        return SIMD2<Float>(d.x, d.y)
    }

    /// view와 parallax가 함께 소비하는 최종 2D eye.
    func resolvedCameraEye2D(at t: Float) -> SIMD2<Float> {
        baseCameraEye2D(at: t) + cameraShakeEyeDelta2D(at: t)
    }

    var startTime = CFAbsoluteTimeGetCurrent()
    var lastFrameTime = CFAbsoluteTimeGetCurrent()
    var shouldAnimate = false
    var scenePausedAt: CFAbsoluteTime?
    /// 가림 draw-게이트가 애니메이션을 스킵하기 시작한 시각(F289/F290) — scenePausedAt 과 별개 트랙:
    /// 명시 pause()/resume() 없이도(기본 설정 경로) 창이 가려지는 것만으로 클록 동결·오디오 캡처
    /// 중지가 필요해서다. pause() 가 이미 진행 중인 가림 구간을 이어받으면 nil 로 정리한다.
    var drawGateOccludedSince: CFAbsoluteTime?
    var hasEffects = false
    var hasAudio = false
    var currentSpectrum = AudioSpectrum16.silent
    /// X-⑩: WE 소비단 스테이지(그룹 정규화 + 스무딩 + MAX 축약). 프레임 간 상태를 든다.
    var audioProcessor = AudioSpectrumProcessor()
    /// 오디오 콜백 간격 측정용(소비단 dt). 첫 프레임은 1/30 로 가정한다.
    var lastAudioFrameUptime: TimeInterval?
    // 고해상 스펙트럼(오디오 바 시각화). provider 프레임(64L+64R)에서 유지, 32빈은 쌍평균 파생.
    var left64 = [Float](repeating: 0, count: 64)
    var right64 = [Float](repeating: 0, count: 64)
    var left32 = [Float](repeating: 0, count: 32)
    var right32 = [Float](repeating: 0, count: 32)
    var audioProvider: SystemAudioSpectrumProvider?
    var effectVertexBuffer: MTLBuffer?
    var effectQuadInterleaved: MTLBuffer?   // 변환 효과용 인터리브드 풀스크린 쿼드(pos.xyz + uv.xy)
    // F1(flip①): 커스텀 2D 레이어 전용 인터리브드 쿼드 — effectQuadInterleaved 와 포지션은 동일하지만
    // uv 규약이 반대(local(-1,-1)→uv(0,0)=TL)다. 커스텀 레이어는 layerTransformMatrix(y-flip ortho)를
    // 타므로 ev_main 용 effectQuadInterleaved(local(-1,-1)→uv(0,1))를 재사용하면 상하 반전된다 — 절대
    // effectQuadInterleaved/이펙트 경로는 건드리지 않고 이 전용 버퍼만 커스텀 레이어 드로에 바인딩한다.
    var customLayerQuadInterleaved: MTLBuffer?
    var particleSystems: [GPUParticleSystem] = []
    var hasParticles = false
    /// WE 공유 에셋 폴백 루트 — **우선순위 순**(사용자 지정/자동 탐지 → 앱 동봉본).
    /// 패키지에 없는 `.tex`·셰이더 `#include`·이펙트 GLSL·머티리얼 JSON·폰트가 여기로 떨어진다.
    ///
    /// 종전엔 `baseAssetsDirectory` 단일 URL 이라 **동봉본이 이 경로에 닿지 않았다**. 동봉본은
    /// `searchRoots` 에만 있었고 그건 `SceneDocument.parse(sharedAssetProbe:)` 한 곳에서만 쓰인다
    /// — 즉 문서 파싱은 동봉본을 봤지만 셰이더 해석은 못 봤다. WE 미설치 머신에서 pkg 가 담지 않는
    /// `common_*.h`(코퍼스 전수 0건 동봉)가 조용히 드롭돼 심볼 부재로 컴파일이 깨졌다.
    ///
    /// F4: 이 값이 바뀌면 `assetProbeCache` 를 **반드시 함께** 버려야 한다 — 캐시 키가 (루트, 이름)
    /// 이라 루트 목록이 바뀌면 판정이 통째로 달라진다. 무효화를 `mount` 의 대입 한 곳에만 두면
    /// 테스트나 향후 호출부가 직접 대입할 때 조용히 스테일이 되므로, 호출부가 아니라 **상태에** 붙인다.
    var assetBaseRoots: [URL] = [] {
        didSet { assetProbeCache.removeAll(keepingCapacity: false) }
    }

    /// F4: `baseAssetURLProbe` 의 (루트, 이름) → 판정 메모. 수명은 **씬 빌드 1회**다
    /// (`mount` 가 `assetBaseRoots` 를 심는 순간 위 `didSet` 이 비운다 — 씬 간 누수 없음).
    ///
    /// 왜 필요한가: 프로브가 `fileExists` 1회로 끝나는 것은 **히트**일 때뿐이고, 빗나가면 경로
    /// 성분마다 `contentsOfDirectory` + `resolvingSymlinksInPath` 로 대소문자 무시 탐색을 한다.
    /// 즉 **미스가 히트보다 비싸다.** 그리고 조회의 절대다수가 미스다 — 4단 순서(pkg scoped →
    /// pkg plain → base scoped → base plain)의 앞 세 단은 설계상 대부분 빗나가고, `#include` 는
    /// pkg 가 헤더를 0건 동봉하므로(spec/corpus/workshop-shaders.json `pkgBundlesNoHeaders`)
    /// 전건 베이스 루트로 떨어지며, 같은 이름이 이펙트 인스턴스마다·번역 패스마다 다시 조회된다.
    /// 그래서 **미스도 캐시한다** — 그게 비싼 쪽이다.
    ///
    /// 격리 요건은 `assetBaseRoots` 와 **동일하다**(새 요건을 만들지 않는다): 둘 다 평범한 인스턴스
    /// 저장 프로퍼티이고, 읽고 쓰는 코드는 전부 `mount` 한 번의 동기 호출 체인(buildLayers/
    /// buildParticles/buildTexts/build3D) 안에 있다 — per-frame 경로에는 자산 조회가 없다.
    var assetProbeCache: [String: BaseAssetURLProbe] = [:]

    /// 악의 pkg 가 수만 개의 서로 다른 이름을 부르는 경우의 상한. 넘으면 **삽입만** 멈춘다 —
    /// 판정 경로는 그대로라 결과는 캐시 유무와 무관하게 같다.
    static let assetProbeCacheLimit = 8192

    /// mount 가 심는 값과 같은 소스 — 배선이 어긋나지 않게 한 곳에서만 만든다.
    public static func resolvedAssetBaseRoots() -> [URL] { BaseAssetsSettings.searchRoots }

    /// S5-2: `unique:true` FBO 가 붙들고 있는 지속 텍스처의 **렌더러 전역** 합계(바이트).
    ///
    /// 장부와 보유분은 항상 같은 줄에서 함께 움직인다 — 갱신 지점은
    /// `SceneRendererFrameEncoder.applyEffect` 의 fbo 획득 루프 세 곳(개수 불일치 리셋 · 규격
    /// 불일치 파기 · 신규 할당)과 `teardown`(모든 EffectGPU 보유자 = layers/textLayers/
    /// meshRenderables/billboards 를 비운 직후 0) 뿐이다. 세다 놓치는 방향은 **과대계상**이라
    /// 조기 폴백(안전)이 되고, 과소계상이 되는 경로는 없다.
    var uniqueFBOBytesInUse = 0

    public private(set) var hasMissingRequiredSharedAssets = false

    func markMissingRequiredSharedAsset() {
        hasMissingRequiredSharedAssets = true
    }

    static func sharedAssetProbe(_ name: String, root: URL?) -> SharedAssetProbeResult {
        guard let path = WallpaperPathSecurity.normalizedRelativePath(name) else {
            return .rejected
        }
        guard let root else { return .missing }
        let rootURL = root.standardizedFileURL
        let candidate = rootURL.appendingPathComponent(path).standardizedFileURL
        guard WallpaperPathSecurity.contains(candidate, in: rootURL),
              let contained = WallpaperPathSecurity.containedFileURL(path, root: root) else {
            return .rejected
        }
        guard FileManager.default.fileExists(atPath: candidate.path),
              let data = try? Data(contentsOf: contained) else {
            return .missing
        }
        return .data(data)
    }

    /// 여러 루트를 우선순위대로 훑는다. 첫 `.data` 를 반환.
    ///
    /// `.rejected`(경로 이탈)는 **즉시 반환한다** — 이건 보안 판정이지 "이 루트에 없음"이
    /// 아니다. 다음 루트로 흘려보내면 이탈 경로가 다른 루트에서 성공할 수 있다.
    static func sharedAssetProbe(_ name: String, roots: [URL]) -> SharedAssetProbeResult {
        for root in roots {
            switch sharedAssetProbe(name, root: root) {
            case .data(let d): return .data(d)
            case .rejected: return .rejected
            case .missing: continue
            }
        }
        return .missing
    }

    /// 조건 변형 텍스처(TEXB0004, 예 tuniccolor) 선택용 유효 프로퍼티 값(기본값+유저/프리셋 오버라이드).
    /// mount 시 스냅샷 — 프로퍼티 변경은 reapply(=remount)로 반영(LibraryViewModel.setProperty→onApply).
    var variantProperties: [String: PropertyValue] = [:]
    /// SceneScript applyUserProperties payload. Computed once per mount and reused by every engine.
    var sceneUserPropertiesJSON = "{}"
    var additivePipeline: MTLRenderPipelineState?
    var translucentPipeline: MTLRenderPipelineState?
    var refractParticlePipeline: MTLRenderPipelineState?   // REFRACT 스프라이트(pf_refract, translucent)
    /// C4-(iii): REFRACT 스프라이트 additive 블렌드 변형(pf_refract, additive — 코퍼스 additive+REFRACT
    /// 10씬 실측). translucent 변형(위)과 별개 파이프라인(블렌드 상태만 다름, 동일 프래그먼트 함수).
    var refractParticlePipelineAdditive: MTLRenderPipelineState?
    var refractLayerPipeline: MTLRenderPipelineState?     // H4: REFRACT 이미지 레이어(f_refract)
    /// 감사 V07: 알베도 NoInterpolation(GPUParticleSystem.noInterp) 전용 nearest 변형 — noInterp 시스템이
    /// 있을 때만 빌드, nil(미빌드/컴파일 실패)이면 encodeParticle 이 선형 폴터(무회귀·무크래시).
    var additiveNearestPipeline: MTLRenderPipelineState?
    var translucentNearestPipeline: MTLRenderPipelineState?
    var fullscreenQuad: [SIMD2<Float>] = [SIMD2(-1,-1), SIMD2(1,-1), SIMD2(-1,1), SIMD2(1,1)]

    // ── 3D 씬(camera3D + .mdl 메시) 상태 ─────────────────────────────────────────

    var camera3D: SceneCamera3D?
    /// F745: scene fog(F662) — fix-s7 은 extension 저장 프로퍼티 불가(SceneRenderer.swift 타 그룹 소유)라
    /// ObjectIdentifier 키 정적 저장소(Scene3DFogStore)로 우회했었다. 통합으로 정식 프로퍼티에 복귀.
    var scene3DFog = Scene3DFog()
    var scene3DEnvironment: Scene3DEnvironmentRuntime?
    var is3D = false
    var has3DScripts = false
    var scene3DLights: [SceneLight3D] = []
    var scene3DLightRuntimes: [Scene3DLightRuntime] = []
    var scene3DShaderLightSlots: [String: Int] = [:]
    /// 씬 `general.lightconfig`(`SceneDocument.lightConfig`). **nil = 미저작** — 그때는 종전
    /// first-`Scene3DLighting.maximumLights` 폴백 그대로라 비트동일이다(동봉 172 씬 중 저작은
    /// `modeleditor`/`particleelementpreviews/collisionmodel` **2건**뿐이고, 그 둘은 저작 카운트가
    /// 실제 라이트 수와 같아 예산을 켜도 결과가 안 바뀐다 — `docs/re/scene-lighting.md` §6.3).
    /// 소비는 `Scene3DLighting.resolveLights(_:nodes:config:)` → `SceneLightSlotBudget`(WapleCore).
    var scene3DLightConfig: SceneLightConfig? = nil
    var scene3DAmbient = SIMD3<Float>(repeating: 0)
    var scene3DSkylight = SIMD3<Float>(repeating: 0)
    var nodes3D: [Node3D] = []                 // scene order(계층 합성 입력)
    var meshRenderables: [MeshRenderable] = []
    var billboards: [Billboard3D] = []
    /// billboards[i] 의 원본 SceneLayer(록스텝 — build3D 가 같은 지점에서 append). 이벤트 마커 타임라인
    /// (def.animations 의 options.events — 젤다 눈꺼풀 blink 등) 결속용. W-①: 이미지 빌보드(선행) 뒤에
    /// build3D 가 텍스트 빌보드도 billboards 에 append 하지만(3D 씬 text 배선) billboardDefs 엔 대응
    /// 항목이 없다(SceneLayer 가 없음, internal init) — billboards.count > billboardDefs.count 가 그 구간만
    /// 유효한 의도된 불변식 이완이며, 소비부(:443 근방)는 `i < billboardDefs.count` 가드로 안전.
    var billboardDefs: [SceneLayer] = []
    /// 3D 씬 text 오브젝트의 스크립트 컨트롤러(shared 사이드이펙트 재평가 + 텍스트 갱신용 last 보관).
    /// 실물 3470948192: text id=181 이 shared.vvv 를 세팅하고 Hollow Cylinder 스케일 스크립트가 소비
    /// (미실행 시 vvv 미정의 → 스케일 NaN → 워프 튜너 소실). 2D buildTexts 와 동일하게 엔진 로드(top-level
    /// + shared 통신). W-①: 픽셀 렌더도 이제 배선됨(billboards 에 append, world placement 정본 확정) —
    /// 여기 last 는 build3D 의 F309 프라이밍이 확정한 콘텐츠 문자열(텍스트 빌보드 최초 래스터 입력)이자,
    /// 이후 evaluate(current:) 재평가 입력(시계 등 값 구동 스크립트의 이전 표시값 — 동적 재래스터는 후속 과제).
    var text3DControllers: [(engine: TextScriptEngine, last: String)] = []
    /// per-frame 스크립트 평가 순서(씬 order — 컨트롤러(Main)가 이를 읽는 스크립트보다 먼저 실행).
    /// (order, isBillboard, idx). 스크립트 없는 노드/빌보드는 제외.
    var eval3DOrder: [(order: Int, bb: Bool, idx: Int)] = []
    /// 그리기 순서(메시+빌보드 인터리브, order 오름차순). (order, isBillboard, idx).
    var draw3DOrder: [(order: Int, bb: Bool, idx: Int)] = []
    /// 감사 V06: 스킨 버퍼 프레임 메모 — prepare3DSkinBuffers 주석상 '프레임당 정확히 한 번' 적재가 전제인데,
    /// ortho 하이브리드는 drawPlan 의 mesh3D 런이 2D 레이어와 인터리브되어 runOrtho3DMeshes 가 프레임당 2+회
    /// 호출(호출마다 boneRing 3슬롯 전진)된다. 링이 프레임 내에서 감기면 GPU in-flight 슬롯을 CPU 가 덮어쓴다.
    /// skin 행렬은 (model, anim, time, rate) 의 순수 함수라 같은 time 의 재호출은 직전 결과를 그대로 쓴다
    /// (정지 재드로의 동일 time 도 동일 행렬 — 무회귀). teardown 이 해제.
    var skinBuffersFrameMemo: (time: Float, buffers: [Int: MTLBuffer])? = nil
    /// H1 스키닝: 커스텀 셰이더 CPU 프리스킨 버퍼 프레임 메모(prepare3DCustomSkinBuffers — V06 과 동일 근거).
    var customSkinFrameMemo: (time: Float, buffers: [Int: [Int: MTLBuffer]])? = nil
    var coverage3D = Scene3DCoverage()
    var meshPipelineOver: MTLRenderPipelineState?      // premultiplied over(normal/translucent)
    var meshPipelineAdditive: MTLRenderPipelineState?
    var meshPipelineSkin: MTLRenderPipelineState?      // GPU 스키닝(mv_skin) over
    var meshPipelineSkinAdditive: MTLRenderPipelineState?
    var meshPipelineNormal: MTLRenderPipelineState?    // M3: PBR 노멀맵/마스크(mf_normal)
    var meshPipelineNormalAdditive: MTLRenderPipelineState?
    var meshPipelineRefract: MTLRenderPipelineState?   // H4: REFRACT 메시(mf_refract, 정적 한정)
    var meshPipelineRefractAdditive: MTLRenderPipelineState?
    var meshPipelineReflect: MTLRenderPipelineState?   // M6(⑥): REFLECTION 메시(mf_reflect, 정적 한정)
    var meshPipelineReflectAdditive: MTLRenderPipelineState?
    // 3D 파티클(원근 빌보드) — bgra8+depth32 타깃용(2D additivePipeline 은 acc 포맷이라 별도).
    var particle3DAdditive: MTLRenderPipelineState?
    var particle3DTranslucent: MTLRenderPipelineState?
    /// M(④): 씬 포그 참여(GPUParticleSystem.foggy) 3D 파티클 전용 변형(pv3d_fog_main/pf3d_fog).
    var particle3DFogAdditive: MTLRenderPipelineState?
    var particle3DFogTranslucent: MTLRenderPipelineState?
    /// 3D 파티클 시뮬의 마지막 진행 시각(캡처 전용 — 라이브는 클램프 dt 로 구동하며 clock 미사용). mount/캡처 시작에서 0.
    var particle3DClock: Float = 0
    /// 직전 stepParticleSnapshots 가 밟은 서브스텝 수(테스트 관측 — 라이브 프레임당 유한 스텝 보장 검증, 감사 C1).
    var particle3DLastStepCount = 0
    var shadowPipelineStaticOpaque: MTLRenderPipelineState?
    var shadowPipelineStaticCutout: MTLRenderPipelineState?
    var shadowPipelineSkinOpaque: MTLRenderPipelineState?
    var shadowPipelineSkinCutout: MTLRenderPipelineState?
    var pointShadowDepthState: MTLDepthStencilState?
    var pointShadowAtlas: MTLTexture?
    var pointShadowAtlasSlices = 0
    /// 카메라 프로퍼티 스크립트(eye/center/up/fov). per-frame 재평가로 카메라 애니.
    var cameraScripts: [Script3D] = []
    var meshDepthStates: [String: MTLDepthStencilState] = [:]  // "test-write" 키
    var depthTextures: [String: MTLTexture] = [:]     // 크기별 재사용(.depth32Float)

    /// 프로세스 환경 **스냅샷 1회**. `ProcessInfo.processInfo.environment` 는 접근할 때마다 사전을
    /// 새로 구성하는데, 아래 debugFlag/environmentValue 는 draw 루프에서 매 프레임 호출된다
    /// (encode3D:1594 · encode3DParticles:2121 · runTranslatedEffect 의 WAPLE_MP_TRUNC).
    /// 비싼 것은 조회가 아니라 **딕셔너리 구성**이다. `ProcessInfo.processInfo.environment` 는
    /// 접근할 때마다 environ 전체를 훑어 [String: String] 을 새로 만든다 — 프레임마다 여러 번
    /// 부르면 그게 그대로 할당이 된다. getenv 는 그 구성을 건너뛴다.
    ///
    /// [정정 2026-08-19] 종전 수정은 이 자리를 `static let` 스냅샷으로 바꿨는데, 근거가
    /// "환경변수는 프로세스 수명 중 불변" 이었다. **이 코드베이스에서는 거짓이다** —
    /// 테스트가 런타임에 setenv 로 게이트를 켠다(AGENTS.md 의 env 게이트 규약, 21개 파일).
    /// 스냅샷이 먼저 뜨면 그 뒤 setenv 가 영영 안 보여서
    /// SceneRendererMeshCustomShaderTests.testBuiltinMeshShaderGateOnLoadsWhitelistedBaseAssetsSource
    /// 가 CI 에서 깨졌다. getenv 는 할당을 없애면서 런타임 변경도 그대로 반영한다.
    ///
    /// 디버그 env 플래그(`WAPLE_3D_*`).
    static func debugFlag(_ name: String) -> Bool {
        environmentValue(name) == "1"
    }

    /// 위와 같은 근거의 env 값 조회("1" 이 아닌 값을 파싱하는 디버그 스위치용).
    static func environmentValue(_ name: String) -> String? {
        guard let raw = getenv(name) else { return nil }
        return String(cString: raw)
    }

    public override init() { super.init() }

    /// teardown 미호출 경로 안전망(비대칭 해소 — ParallaxController/MediaPoller 는 자체 deinit 보유).
    /// 전역 클릭 모니터는 renderer 소멸 후에도 시스템에 남고(블록이 weak self 라 리테인 사이클은
    /// 없지만 모니터 등록 자체가 누수), 오디오 캡처 스트림도 stop 없이는 계속 돈다.
    deinit {
        if let m = clickMonitor { NSEvent.removeMonitor(m) }
        mediaPoller?.stop()
        audioProvider?.stop()
        sceneAudio?.teardown()
    }

    @MainActor private func installSceneView(in container: NSView, device: MTLDevice) {
        let view = WapleMTKView(frame: container.bounds, device: device)
        view.autoresizingMask = [.width, .height]
        view.colorPixelFormat = .bgra8Unorm
        view.framebufferOnly = false  // 누적(acc) → drawable blit 대상이 되려면 필요(컴포지션 합성)
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.delegate = self
        // 라이브 데스크탑 프레젠트 상하 뒤집힘 보정(macOS 26+, 실기기 27 확인) — 캡처(readback)는
        // drawable 을 안 타 무영향, 클릭 역매핑도 물리 좌표 기반이라 무영향(근거: SceneLivePresentationFix 상단 주석).
        // F4: 조건부(true 일 때만) 대입 대신 항상 명시 대입 — 이후 재부모화/재동기화로 값이 되돌아가도
        // WapleMTKView.viewDidMoveToWindow + draw(in:) 진입부가 이 기대값을 멱등 재확인한다.
        view.layer?.isGeometryFlipped = SceneLivePresentationFix.needsDesktopFlipY
        container.wantsLayer = true
        container.addSubview(view)
        self.mtkView = view
        view.needsDisplay = true
        // 시차/포인터 정규화는 렌더 뷰가 실제 속한 화면 기준(보조 모니터 지원). 마운트 시점엔
        // window 가 아직 nil 일 수 있어 매 emit 시 지연 평가.
        parallax.screenProvider = { [weak view] in view?.window?.screen }
    }

    public func mount(in container: NSView, project: WallpaperProject) throws {
        // Older capture clients passed an unattached container on their worker queue.
        // Do not touch that view or construct an MTKView there.
        guard Thread.isMainThread else { return try mountOffscreen(project: project) }
        let size = MainActor.assumeIsolated { container.bounds.size }
        try mountScene(project: project, container: container, drawableSize: size)
    }

    /// No AppKit view or event producer is created on the background capture queue.
    public func mountOffscreen(project: WallpaperProject,
                               drawableSize: CGSize = CGSize(width: 256, height: 144)) throws {
        guard drawableSize.width.isFinite, drawableSize.height.isFinite,
              (1...16_384).contains(drawableSize.width), (1...16_384).contains(drawableSize.height),
              drawableSize.width * drawableSize.height <= 33_554_432 else {
            throw OffscreenCapture.InputError.invalidDimensions
        }
        try mountScene(project: project, container: nil, drawableSize: drawableSize)
    }

    private func mountScene(project: WallpaperProject, container: NSView?, drawableSize: CGSize) throws {
        teardown()
        if let id = project.libraryUserStateID {
            mountedResourceGrants = UserPropertyStore.resourceGrants(id: id)
        }
        let mountWindow = container.flatMap { view in MainActor.assumeIsolated { view.window } }
        isOffscreenMount = container == nil
        hasMissingRequiredSharedAssets = false
        scenePausedAt = nil
        drawGateOccludedSince = nil   // 마운트 재사용 대비 가림 게이트 추적 리셋(stale 시각으로 오보정 방지)
        shouldAnimate = false
        hasVideoLayer = false   // 마운트 재사용: 이전 비디오 상태가 비-비디오 씬으로 새지 않게.
        videoLayersLive = false
        sceneWantsLDRBloom = false
        ldrBloomParameters = .defaults
        ldrBloomPass = nil
        sceneWantsHDRBloom = false
        hdrBloomParameters = .defaults
        hdrBloomPass = nil
        // G-E3-01: 씬은 `.pkg` 로도, **언팩 폴더**로도 온다. WE 2.8.42 설치본 실측: `projects/` 의
        // 기본 배경 19종 + 템플릿 2종이 전부 언팩이고 `.pkg` 는 0개다. 에디터가 만드는 로컬
        // 프로젝트도 언팩이다. 폴더 백엔드는 지연 파일 읽기라 38 MB 짜리 기본 프로젝트를 통째로
        // 메모리에 올리지 않는다(ScenePackage.fromDirectory 주석 참조).
        //
        // [2026-08-21 정정 — docs/re/package-format.md §6·§7.1] 종전 이 줄은 `pkgURL(in:)` 으로
        // **파일 존재**를 보고 골랐다("pkg 를 우선하되"). WE 는 그렇게 하지 않는다 —
        // `project.json` 의 `file` 이 단독 결정자고 `.pkg` 는 그 파일이 디스크에 **없을 때만** 도는
        // 폴백이다. 갈리는 지점과 결과는 `ScenePackage.resolveMountSource(...)` 주석에 표로 적었다.
        // 가장 나쁜 쪽은 `file:"techno.json"` 이 없고 `techno.pkg` 만 있을 때로, 종전에는
        // `pkgURL` 이 nil → 폴더 마운트 → `techno.json` 없음 → `.noScene` 이라 **적용 자체가 실패**했다.
        //
        // 무회귀 근거: 설치본+동봉 `project.json` **361건 전수**로 바꾸기 전/후 결정을 대조했고
        // **차이 0건**이다(전건 `.directory`). 361건 모두 `file` 이 디스크에 실재하고, 두 루트
        // 9,078 파일에 `.pkg` 는 0개라 종전 선택자도 전건 nil 을 냈기 때문이다.
        let mountSource = ScenePackage.resolveMountSource(
            folderURL: project.folderURL,
            fileName: project.fileName,
            hasDependency: project.dependency != nil
        )
        let pkgURL: URL?
        switch mountSource {
        case .package(let url): pkgURL = url
        case .directory: pkgURL = nil
        }
        var data = Data()
        if let pkgURL {
            do {
                data = try WapleProfiler.time("pkgRead") {
                    try ScenePackage.readData(at: pkgURL, in: project.folderURL)
                }
            } catch {
                NSLog("%@", "[Waple] scene mount: cannot read \(pkgURL.path): \(error)")
                throw RendererError.assetMissing
            }
        }
        let sourceDescription = pkgURL?.path ?? project.folderURL.path
        // C①: project.json 기본값을 doc 파스보다 먼저 확보 — {user,value} 바인딩 해석(resolveUserBindings)
        // 이 project.json 기본값도 유효값으로 보게 하려면 파스 시점 userProps 에 이미 실려 있어야 한다
        // (종전엔 유저가 변경한 키만 실려, 미변경 키는 저작 스냅샷 baked value 로 남아 아래
        // effectiveProperties/variantProperties 채널과 유효값 정의가 어긋났다).
        let baseProps = (try? WallpaperProperties.parse(folderURL: project.folderURL)) ?? []
        let package: ScenePackage
        let doc: SceneDocument
        do {
            if pkgURL != nil {
                package = try WapleProfiler.time("pkgParse") { try ScenePackage.parse(data) }
            } else {
                guard let folderPackage = WapleProfiler.time("dirScan", { ScenePackage.fromDirectory(project.folderURL) }) else {
                    // 결정은 이미 `resolveMountSource` 가 내렸다 — 여기까지 왔다는 건 "폴더 마운트"
                    // 였는데 폴더에 읽을 파일이 하나도 없다는 뜻이다(종전 메시지는 `.pkg` 두 이름을
                    // 들먹여 원인을 잘못 가리켰다).
                    NSLog("%@", "[Waple] scene mount: nothing to mount for file=\(project.fileName ?? "<none>") in \(project.folderURL.path)")
                    throw RendererError.assetMissing
                }
                package = folderPackage
            }
            // 공유(base-assets) 리졸버: pkg 에 없는 util 모델/머티리얼 JSON(솔리드 레이어 등) 폴백.
            doc = try WapleProfiler.time("docParse") {
                let assetRoots = BaseAssetsSettings.searchRoots
                return try SceneDocument.parse(package: package, sharedAssetProbe: { name in
                    Self.sharedAssetProbe(name, roots: assetRoots)
                }, onMissingRequiredAsset: { [weak self] in
                    self?.markMissingRequiredSharedAsset()
                }, userProps: UserPropertyStore.rawOverrides(
                    id: project.userStateID,
                    projectDefaults: baseProps,
                    presetOverrides: project.presetOverrides,
                    presetResourceRoot: project.presetFolderURL,
                    presetResourceRoots: project.presetResourceRoots
                ), sceneFileName: project.fileName)
            }
        } catch {
            NSLog("%@", "[Waple] scene mount: failed to parse \(sourceDescription): \(error)")
            throw error
        }
        // 조건 변형 텍스처(TEXB0004, 예 tuniccolor) 선택용 유효 프로퍼티 스냅샷:
        cloneProjectID = project.userStateID
        runtimeSceneDocument = doc
        runtimePackage = package
        // project.json 기본값 + 유저/프리셋 오버라이드(LibraryViewModel 유효값 계산과 동형).
        // 값 부재/미매치는 기본 image 로 폴백 → 무회귀. 변경은 reapply(remount)로 새 스냅샷.
        let overrides = UserPropertyStore.overrides(
            id: project.userStateID,
            presetOverrides: project.presetOverrides,
            presetResourceRoot: project.presetFolderURL,
            presetResourceRoots: project.presetResourceRoots
        )
        let effectiveProperties = WallpaperProperties.applying(overrides: overrides, to: baseProps)
        variantProperties = Dictionary(
            effectiveProperties.map { ($0.key, $0.value) },
            uniquingKeysWith: { first, _ in first }
        )
        sceneUserPropertiesJSON = WallpaperProperties.weUserPropertiesJSON(effectiveProperties)
        // 비디오-텍스처 레이어는 씬을 통째로 VideoRenderer 로 스왑하지 않는다(형제 레이어 소실). buildLayers 가
        // 각 video 레이어를 SceneVideoLayer 공급자를 붙인 일반 GPULayer 로 만들고, draw/captureFrames 가
        // buildDisplayTextures 로 프레임을 합성한다(라이브 재생은 아래 container.window 게이트에서 기동).
        let (deviceOpt, queueOpt): (MTLDevice?, MTLCommandQueue?) = WapleProfiler.time("deviceInit") {
            let d = MTLCreateSystemDefaultDevice()
            return (d, d?.makeCommandQueue())
        }
        guard let device = deviceOpt, let queue = queueOpt else { throw RendererError.unsupportedType }
        self.device = device
        self.queue = queue
        self.assetBaseRoots = Self.resolvedAssetBaseRoots()
        applyColorGradingSettings(SceneRenderSettings.colorGrading)

        // A2 HDR: 최종 클램프 파이프라인이 빌드돼야 sceneIsHDR 활성(실패 시 종전 LDR 폴백 = 무회귀).
        // 아래 파이프라인 생성보다 먼저 확정해야 accPixelFormat 이 float 로 잡힌다.
        if doc.hdr, let post = HDRPostPass(device: device, outputFormat: .bgra8Unorm) {
            self.sceneIsHDR = true
            self.hdrPost = post
        }
        // H7: 품질 설정 스냅샷(general.quality).
        self.sceneQuality = doc.quality
        // LDR bloom is authored-policy gated, not HDR-pipeline-availability gated.
        // 디버그: WAPLE_NO_BLOOM=1 → bloom 강제 OFF(백화 파리티 이분용).
        sceneWantsLDRBloom = doc.bloom && !doc.hdr
            && ProcessInfo.processInfo.environment["WAPLE_NO_BLOOM"] == nil
        ldrBloomParameters = LDRBloomParameters(
            strength: doc.bloomStrength,
            threshold: doc.bloomThreshold,
            tint: SIMD3(doc.bloomTint.x, doc.bloomTint.y, doc.bloomTint.z))
        if sceneWantsLDRBloom {
            ldrBloomPass = LDRBloomPass(device: device)
        }
        // #22 HDR bloom: hdr&&bloom 씬 — LDR 과 병행하는 별개 레시피(둘은 상호배타 게이트).
        // Preserve the legacy parameter snapshot for callers; finalizer normalizes authored fallback
        // strength at the encoding boundary, where the actual one-level path is selected.
        sceneWantsHDRBloom = doc.hdr && doc.bloom
            && ProcessInfo.processInfo.environment["WAPLE_NO_BLOOM"] == nil
        hdrBloomParameters = HDRBloomParameters(
            strength: doc.bloomHDRStrength * Float(max(1, doc.bloomHDRIterations))
                * HDRBloomPass.strengthScale,
            threshold: doc.bloomHDRThreshold,
            feather: doc.bloomHDRFeather,
            tint: SIMD3(doc.bloomTint.x, doc.bloomTint.y, doc.bloomTint.z))
        // P③: 피라미드는 raw strength(×iterations 보정 없음 — 피라미드 자체가 N레벨을 가산 누적)와
        // 저작 scatter/iterations 를 그대로 받는다(단일레벨 hdrBloomParameters 와 별개 소스).
        hdrBloomPyramidStrength = doc.bloomHDRStrength
        hdrBloomPyramidScatter = doc.bloomHDRScatter
        hdrBloomPyramidLevels = max(1, doc.bloomHDRIterations)
        if sceneWantsHDRBloom {
            hdrBloomPass = HDRBloomPass(device: device)
            hdrBloomPyramidPass = HDRBloomPyramidPass(device: device)
        }
        // H5: 볼륨 라이트 샤프트 패스(castVolumetrics 라이트가 있는 3D 씬).
        if doc.camera3D != nil, doc.lights3D.contains(where: {
            $0.castVolumetrics || $0.propertyAnimations["castvolumetrics"] != nil
                || $0.propertyScripts["castvolumetrics"] != nil
        }) {
            volumetricLightPass = VolumetricLightPass(device: device)
        }

        let library = try WapleProfiler.compile(QuadShaders.source) { try device.makeLibrary(source: QuadShaders.source, options: nil) }
        // 감사 V07: nearest 변형 라이브러리(베이스 레이어 NoInterpolation). 실패는 마운트 중단 사유가 아님
        // (try?) — nearest 파이프라인 전부 nil 로 두고 encodeLayer 가 선형 폴터(무회귀·무크래시).
        let libraryNearest = try? WapleProfiler.compile(QuadShaders.nearestSource) { try device.makeLibrary(source: QuadShaders.nearestSource, options: nil) }
        let pdesc = MTLRenderPipelineDescriptor()
        pdesc.vertexFunction = library.makeFunction(name: "v_main")
        pdesc.fragmentFunction = library.makeFunction(name: "f_main")
        let att = pdesc.colorAttachments[0]!
        att.pixelFormat = accPixelFormat   // A2: HDR 씬은 float(>1 보존), 그 외 bgra8(무회귀)
        att.isBlendingEnabled = true
        att.rgbBlendOperation = .add; att.alphaBlendOperation = .add
        att.sourceRGBBlendFactor = .one; att.sourceAlphaBlendFactor = .one
        att.destinationRGBBlendFactor = .oneMinusSourceAlpha; att.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        self.pipeline = try WapleProfiler.pipe { try device.makeRenderPipelineState(descriptor: pdesc) }
        self.textShaderPipelines = try TextShaderPipelines(device: device, pixelFormat: accPixelFormat)
        // DIRECTDRAW 이펙트 출력 전용: 블렌드 상태는 위와 동일(premultiplied-over)이고 프래그먼트만
        // premultiply 를 생략한 f_main_premul 로 바꾼다 — 이펙트 결과가 이미 색×커버리지이기 때문
        // (근거는 f_main_premul 주석). 아래 additive 는 다시 f_main 으로 되돌린 뒤 만든다.
        //
        // 왜 premultiplied-over 인가(WE 규약 추적 결과):
        //  - 확정: WE 머티리얼 blending 4종은 normal=블렌딩 OFF(RGB 덮어쓰기) / translucent=
        //    SRC_ALPHA·INV_SRC_ALPHA / additive=SRC_ALPHA·ONE / alphatocoverage 다
        //    (spec/engine/render-state.json `renderState.blend.byBlendingMode`, 바이너리 실측).
        //    **넷 중 어느 것도 premultiplied 소스를 옳게 합성하지 못한다** — translucent·additive 는
        //    src.rgb 에 src.a 를 다시 곱하므로 정확히 이 버그(fx²)를 재현하고, normal 은 배경을 지운다.
        //  - 확정: WE 는 그 밖에 상태 플래그 bit7(0x80) = SrcBlend ONE / DestBlend INV_SRC_ALPHA
        //    (프리멀티플라이드 오버 + 알파 누적)를 갖는다(같은 파일 `renderState.blend.flagBits`).
        //  - 정황: 그 비트의 **호출부**는 미추적이다(해당 항목 status=보고). 즉 "DIRECTDRAW 패스가
        //    bit7 을 켠다"는 것은 확정이 아니라, premultiplied 출력과 아귀가 맞는 유일한 WE 상태라는
        //    소거법 결론이다.
        //  - 실측 A/B(3690417937, WE 실기 스크린샷 대조): 기준선 정렬후 0.918·휘도비 0.885 →
        //    premult-over 0.917·1.005, additive(dst=ONE) 0.912·1.043. 두 지표 모두 premult-over 우세.
        pdesc.fragmentFunction = library.makeFunction(name: "f_main_premul")
        self.layerPremultipliedPipeline = try? WapleProfiler.pipe { try device.makeRenderPipelineState(descriptor: pdesc) }
        pdesc.fragmentFunction = library.makeFunction(name: "f_main")
        // 같은 v_main/f_main + accPixelFormat. premultiplied source를 destination에 그대로 더한다.
        att.destinationRGBBlendFactor = .one
        att.destinationAlphaBlendFactor = .one
        self.layerAdditivePipeline = try? WapleProfiler.pipe { try device.makeRenderPipelineState(descriptor: pdesc) }
        // colorBlendMode 레이어: dst 스냅샷 대비 블렌드를 셰이더에서 계산 → HW 블렌딩 OFF.
        let bdesc = MTLRenderPipelineDescriptor()
        bdesc.vertexFunction = library.makeFunction(name: "v_main")
        bdesc.fragmentFunction = library.makeFunction(name: "f_blend")
        bdesc.colorAttachments[0]!.pixelFormat = accPixelFormat
        self.blendPipeline = try? WapleProfiler.pipe { try device.makeRenderPipelineState(descriptor: bdesc) }
        // 컴포지션(f_compose): 프레임버퍼를 화면좌표로 샘플 — f_main 과 동일 프리멀티 오버 블렌드.
        let cdesc = MTLRenderPipelineDescriptor()
        cdesc.vertexFunction = library.makeFunction(name: "v_main")
        cdesc.fragmentFunction = library.makeFunction(name: "f_compose")
        let catt = cdesc.colorAttachments[0]!
        catt.pixelFormat = accPixelFormat   // HDR 씬은 float acc — f_main/f_blend/f_lit 와 동일 포맷(불일치=Metal 크래시/미정의). f_compose 는 float4 출력이라 LDR/HDR 양쪽 정상
        catt.isBlendingEnabled = true
        catt.rgbBlendOperation = .add; catt.alphaBlendOperation = .add
        catt.sourceRGBBlendFactor = .one; catt.sourceAlphaBlendFactor = .one
        catt.destinationRGBBlendFactor = .oneMinusSourceAlpha; catt.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        self.composePipeline = try? WapleProfiler.pipe { try device.makeRenderPipelineState(descriptor: cdesc) }
        // 포워드 라이팅(f_lit): f_main 과 동일 프리멀티 오버 블렌드 — 라이트 반응만 다르다.
        let ldesc = MTLRenderPipelineDescriptor()
        ldesc.vertexFunction = library.makeFunction(name: "v_main")
        ldesc.fragmentFunction = library.makeFunction(name: "f_lit")
        let latt = ldesc.colorAttachments[0]!
        latt.pixelFormat = accPixelFormat
        latt.isBlendingEnabled = true
        latt.rgbBlendOperation = .add; latt.alphaBlendOperation = .add
        latt.sourceRGBBlendFactor = .one; latt.sourceAlphaBlendFactor = .one
        latt.destinationRGBBlendFactor = .oneMinusSourceAlpha; latt.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        self.litPipeline = try? WapleProfiler.pipe { try device.makeRenderPipelineState(descriptor: ldesc) }
        // 스프라이트 프레임 추출(f_spriteframe): dst=makeOffscreen(rgba8Unorm), 블렌딩 없음(straight 덮어쓰기).
        let sfdesc = MTLRenderPipelineDescriptor()
        sfdesc.vertexFunction = library.makeFunction(name: "v_spriteframe")
        sfdesc.fragmentFunction = library.makeFunction(name: "f_spriteframe")
        sfdesc.colorAttachments[0]!.pixelFormat = .rgba8Unorm
        self.spriteFramePipeline = try? WapleProfiler.pipe { try device.makeRenderPipelineState(descriptor: sfdesc) }

        clearColor = MTLClearColor(red: Double(doc.clearColor.x), green: Double(doc.clearColor.y),
                                   blue: Double(doc.clearColor.z), alpha: 1)
        // clearenabled=false: acc 미클리어(잔상 누적) — 마운트마다 누적 버퍼 재확보(이전 씬 잔상 차단).
        clearEnabled = doc.clearEnabled
        // 마운트 재사용 시 풀·캐시 일괄 해제(teardown 과 같은 함수). 종전엔 여기서 trailAcc 만 비웠고
        // reflectionSnapshotPool 은 teardown·mount **양쪽 모두**에서 빠져 마운트마다 누적됐다.
        releasePooledGPUTextures()
        automaticProjection = doc.orthoAuto
        let projection = Self.projectionSize(document: doc, drawable: drawableSize)
        projW = projection.x; projH = projection.y
        projAspect = projW / projH
        // camera 의사-오브젝트가 있으면 그것이 우선이고, 없으면 투영 종류와 무관하게 보존한
        // scene.camera.eye를 쓴다. 2D/3D 경로 자체의 게이트는 doc.camera3D가 계속 맡는다.
        let sceneEye2D = SIMD2<Float>(doc.sceneCamera?.eye.x ?? 0, doc.sceneCamera?.eye.y ?? 0)
        applyCameraObjects(doc.cameraObjects, sceneCameraEye: sceneEye2D)
        cameraPathTimeline = doc.cameraObjects.isEmpty ? CameraMotion.Timeline(paths: doc.cameraPaths) : nil
        sceneZoom = doc.zoom   // F744(S-18): 씬 전역 줌(사용 지점에서 >0 새니타이즈)
        // 씬 공유 JSContext — 3D 오브젝트/빌보드 스크립트와 2D buildLayers/buildTexts/효과 스크립트가 공유.
        // **build3D 보다 먼저** 생성해야 3D 스크립트가 shared 통신 컨텍스트에 로드된다(태양계 Main 컨트롤러가
        // shared 궤도 파라미터를 세팅, 행성 origin 스크립트가 이를 읽음 — 공유 컨텍스트 없으면 shared 소실).
        let scriptLayerDescriptors = Self.sceneScriptLayers(from: doc)
        // F810(S-7 잔여): localStorage 디스크 영속은 라이브 마운트 한정(container.window != nil —
        // sceneAudio :1221 과 동일 판정). 헤드리스 캡처(스냅샷)는 환경 잔존 상태가 렌더를 오염시키지
        // 않게 인메모리 유지(결정성 계약). 기존 공용 값은 화면마다 한 번 복사하고 global 만 계속 공유한다.
        if allowsSceneScripts {
            sceneScript = SceneScriptContext(layers: scriptLayerDescriptors,
                                             soundNames: doc.sounds.map { $0.name },
                                             width: projW, height: projH,
                                             localStorageStore: mountWindow != nil
                                                 ? ScriptLocalStorage(sceneId: project.userStateID, screenId: screenID,
                                                                      baseDirectory: scriptStorageDirectory) : nil)
        }
        sceneScript?.installBoundUserShortcuts(runtimeBoundUserShortcutNames)
        sceneScript?.onOpenUserShortcut = runtimeUserShortcutHandler
        prepareSceneScriptRuntime(package: package, sceneFileName: project.fileName, document: doc)
        sceneScriptBaseDescriptors = scriptLayerDescriptors  // F743(S-35): 라이브 갱신 기준 배열
        sceneScriptImageLayerCount = doc.layers.count  // F723: 텍스트 read-back 인덱스 오프셋(이미지→텍스트 순)
        forwardLit = false  // 마운트 재사용 대비 기본값(2D 브랜치에서만 활성화)
        // 원근 카메라를 지정한 이미지 전용 장면도 빌보드의 부모 변환과 청취자 위치를 공유한다.
        // 메시/빌보드가 하나도 안 올라오면(로드 실패) 기존 2D 폴백 유지.
        if let cam = doc.camera3D, !doc.objects3D.isEmpty || !doc.layers.isEmpty || !doc.particles.isEmpty || !doc.texts.isEmpty {
            // 3D 카메라는 camera 의사-오브젝트가 우선이다(게이트 통과 시) — scene.camera 는 WE 에디터의
            // 수동 카메라라 씬이 실제로 그리는 구도와 다르다. 근거·게이트·A/B 는 camera3DFromObject 주석.
            camera3D = Self.camera3DFromObject(doc.cameraObjects, base: cam) ?? cam
            build3D(doc: doc, package: package, device: device)
            is3D = !meshRenderables.isEmpty || !billboards.isEmpty || !doc.particles.isEmpty
            // 3D 씬 파티클: 기존 CPU 시뮬(buildParticles 공용) 로 구동, encode3D 가 원근 빌보드로 렌더.
            // 종전엔 이 배선이 없어 3D 씬의 파티클 오브젝트가 전량 드롭됐다(B3 분석 §최중요 갭).
            if is3D {
                particleSystems = buildParticles(doc: doc, package: package, device: device)
                particle3DClock = 0
                ensureParticlePipelines(for: particleSystems, device: device)
            }
        }
        // F721(S-12): ortho(2D) 씬의 3D 모델 오브젝트 하이브리드. ortho 씬은 parseCamera 가 camera3D=nil
        // 을 반환해 종전엔 build3D 미진입 → .mdl 오브젝트가 조용히 드롭됐다(실물 3354366708 의 대형 링 3개).
        // 2D 경로(buildLayers/파티클/텍스트)를 그대로 유지하면서 build3D 로 메시/노드만 적재하고,
        // 2D 와 중복되는 부산물(빌보드=2D 레이어, 텍스트 컨트롤러=2D 텍스트)과 그 엔진의 훅 등록은 되돌린다
        // (이중 로드·이중 훅 발화 방지). 노드(3D 오브젝트/그룹) 엔진은 2D 대응물이 없어 유지.
        if doc.camera3D == nil, !doc.objects3D.isEmpty {
            build3D(doc: doc, package: package, device: device)
            if !meshRenderables.isEmpty {
                let dupEngines = Set((billboards.flatMap { $0.scripts.map(\.engine) }
                                      + text3DControllers.map(\.engine)).map { ObjectIdentifier($0) })
                if !dupEngines.isEmpty {
                    eventEngines.removeAll { dupEngines.contains(ObjectIdentifier($0)) }
                    hoverEngineOwners.removeAll { dupEngines.contains(ObjectIdentifier($0.engine)) }
                    pointerEngineOwners.removeAll { dupEngines.contains(ObjectIdentifier($0.engine)) }
                }
                eval3DOrder = eval3DOrder.filter { !$0.bb }   // 빌보드 평가 항목 제거(아래서 billboards 를 비움)
                draw3DOrder = []   // encode3D 는 하이브리드에서 미호출(ortho 메시 패스가 대신 그림)
                billboards = []; billboardDefs = []; text3DControllers = []
                ortho3DHybrid = true
                NSLog("%@", "[Waple] ortho 3D hybrid: \(meshRenderables.count) mesh renderables (2D scene + .mdl objects)")
            } else {
                // 메시가 하나도 안 올라오면(로드 실패) 3D 부산물 전량 폐기 — 종전 2D 전용 경로와 동일(무회귀).
                billboards = []; billboardDefs = []; text3DControllers = []
                nodes3D = []; eval3DOrder = []; draw3DOrder = []; has3DScripts = false
            }
        }
        if !is3D {
            camera3D = nil
            // 2D 포워드 라이팅: 씬 라이트 유니폼(상수) 산출. 게이트(forwardLit2D)=2D+라이트 존재.
            // buildLayers 보다 먼저 — 레이어별 litRect 산출 게이트가 이 값을 참조.
            forwardLit = doc.forwardLit2D && litPipeline != nil
            if forwardLit {
                let u = SceneLight3D.forwardUniforms(doc.lights3D, ambient: doc.ambientColor, skylight: doc.skylightColor)
                lightPositions = u.positions
                lightColorRadius = u.colorRadius
                lightAxisCone = u.axisCone      // F800(S-9)
                lightKindCone = u.kindCone      // F800(S-9)
                lightAmbient = SIMD4(u.ambientTerm.x, u.ambientTerm.y, u.ambientTerm.z, 0)
            }
            layers = buildLayers(doc: doc, package: package, device: device, sceneID: project.id, project: project)
            // 감사 V07: NoInterpolation 무효과 레이어가 있을 때만 nearest 변형 5종 빌드(동일 디스크립터,
            // frag 만 nearestSource 동명 함수로 교체 — 선형 본체와 1:1 대응). 미빌드/nil 이면 encodeLayer 선형 폴터.
            if let libN = libraryNearest, layers.contains(where: { $0.noInterp && $0.effects.isEmpty }) {
                pdesc.fragmentFunction = libN.makeFunction(name: "f_main")
                att.destinationRGBBlendFactor = .oneMinusSourceAlpha
                att.destinationAlphaBlendFactor = .oneMinusSourceAlpha
                pipelineNearest = try? WapleProfiler.pipe { try device.makeRenderPipelineState(descriptor: pdesc) }
                att.destinationRGBBlendFactor = .one
                att.destinationAlphaBlendFactor = .one
                layerAdditiveNearestPipeline = try? WapleProfiler.pipe { try device.makeRenderPipelineState(descriptor: pdesc) }
                bdesc.fragmentFunction = libN.makeFunction(name: "f_blend")
                blendNearestPipeline = try? WapleProfiler.pipe { try device.makeRenderPipelineState(descriptor: bdesc) }
                cdesc.fragmentFunction = libN.makeFunction(name: "f_compose")
                composeNearestPipeline = try? WapleProfiler.pipe { try device.makeRenderPipelineState(descriptor: cdesc) }
                ldesc.fragmentFunction = libN.makeFunction(name: "f_lit")
                litNearestPipeline = try? WapleProfiler.pipe { try device.makeRenderPipelineState(descriptor: ldesc) }
            }
            particleSystems = buildParticles(doc: doc, package: package, device: device)
            ensureParticlePipelines(for: particleSystems, device: device)
            textLayers = buildTexts(doc: doc, package: package, device: device)
            // H4: REFRACT 이미지 레이어 파이프라인 빌드(레이어 중 하나라도 refract 활성 시).
            if layers.contains(where: { $0.refract.enabled && $0.refract.normalTexture != nil }) {
                refractLayerPipeline = refractLayerPipelineBuild(device: device)
            }
        }
        // 씬 오브젝트 순서(z-순서)대로 레이어·파티클·텍스트를 인터리브 드로우.
        // 안정 정렬(order 동률 시 삽입 순서 유지) — 파티클 자식이 부모 뒤에 오도록 보장
        // (자식 스냅샷은 같은 프레임에 부모가 먼저 스텝된 캐시를 읽는다).
        // F721: ortho 하이브리드의 3D 메시도 같은 order 로 인터리브(.mesh3D — encodeDrawPlan 이
        // 연속 런을 한 메시 패스로 묶어 뎁스 공유).
        drawPlan = (layers.enumerated().map { (i, l) in (l.order, DrawItem(kind: .layer, idx: i)) }
                    + particleSystems.enumerated().map { (i, p) in (p.order, DrawItem(kind: .particle, idx: i)) }
                    + textLayers.enumerated().map { (i, t) in (t.order, DrawItem(kind: .text, idx: i)) }
                    + (ortho3DHybrid ? meshRenderables.enumerated().map { (i, m) in (m.order, DrawItem(kind: .mesh3D, idx: i)) } : []))
            .enumerated()
            .sorted { ($0.1.0, $0.0) < ($1.1.0, $1.0) }
            .map { $0.1.1 }
        // F742(S-19): dependencies(F696) depLater 보정 — 의존 타깃이 후순위면 의존자 직전으로 이동.
        drawPlan = Self.applyingDependencies(drawPlan, layers: doc.layers)
        // 디버그: WAPLE_LAYER_TRUNC=n → z-정렬된 draw 앞 n개만(레이어 이분용, 백화 유발 레이어 특정).
        if let t = ProcessInfo.processInfo.environment["WAPLE_LAYER_TRUNC"], let n = Int(t), n >= 0, n < drawPlan.count {
            drawPlan = Array(drawPlan.prefix(n))
        }

        // F486 keeps shader compilation and readback off the main queue. Only the live mount
        // supplies a container, so stills need neither MTKView creation nor view hierarchy changes.
        if let container {
            MainActor.assumeIsolated { installSceneView(in: container, device: device) }
        }

        parallaxEnabled = doc.parallaxEnabled
        orthographicScene = doc.orthographic
        // H4/H5: 시차 상태의 마운트 기본은 중립이다. 종전엔 두 슬롯이 선언 기본 0 에 남아
        // ① `cameraparallax:false` 씬이 `g_ParallaxPosition=(0,0)` → depthparallax 의 `*2−1` 로
        // 영구 최대 편향이 되고 ② `delay>0` 활성 씬도 좌상단에서 중앙으로 튀어 들어왔다.
        // projW/projH 는 위(`projW = Float(max(1, doc.projectionWidth))`)에서 이미 확정돼 있다.
        resetCameraParallaxNeutral()
        parallaxAmount = doc.parallaxAmount
        parallaxMouseInfluence = doc.parallaxMouseInfluence
        parallaxDelay = doc.parallaxDelay
        cameraParallaxRootByOrder = doc.cameraParallaxRootsByOrder()
        cameraParallaxLeafByOrder = Dictionary(uniqueKeysWithValues: doc.parallaxObjects.map { ($0.order, $0) })
        cameraShakeEnabled = doc.cameraShake
        cameraShakeAmplitude = doc.cameraShakeAmplitude
        cameraShakeRoughness = doc.cameraShakeRoughness
        cameraShakeSpeed = doc.cameraShakeSpeed
        // 마우스 모니터는 시차 + 포인터 유니폼(g_PointerPosition — 커서 반응 효과) 공용.
        if parallaxEnabled || hasEffects { startPointerMonitor() }

        effectVertexBuffer = device.makeBuffer(bytes: fullscreenQuad, length: MemoryLayout<SIMD2<Float>>.stride * fullscreenQuad.count)
        // 변환 효과용 인터리브드 쿼드(triangleStrip): pos.xyz + uv.xy. uv 는 손-포팅 vert(ev_main)의
        // ((p+1)*0.5, 1-(p+1)*0.5) 매핑과 동일하게 매칭(오라클 픽셀 일치 보장).
        let interleaved = Self.effectQuad(halfWidth: 1, halfHeight: 1)
        effectQuadInterleaved = device.makeBuffer(bytes: interleaved, length: MemoryLayout<Float>.stride * interleaved.count)
        // F1(flip①): 같은 포지션, uv 는 표준 quadVertices 규약(TL=uv(0,0))으로 반전 — 커스텀 2D 레이어 전용.
        let interleavedLayer: [Float] = [
            -1, -1, 0,  0, 0,
             1, -1, 0,  1, 0,
            -1,  1, 0,  0, 1,
             1,  1, 0,  1, 1,
        ]
        customLayerQuadInterleaved = device.makeBuffer(bytes: interleavedLayer, length: MemoryLayout<Float>.stride * interleavedLayer.count)
        shouldAnimate = hasEffects || hasParticles || hasScriptedText || hasAnimations || has3DScripts || hasVideoLayer
            || cameraPathTimeline != nil
            || cameraZoomAnim != nil  // 카메라 줌 인트로(single)도 연속 재생 필요
            || cameraShakeEnabled     // camerashake 전역 지터는 t 의존 → 연속 재생 필요
        if shouldAnimate {
            if let view = mtkView {
                MainActor.assumeIsolated {
                    view.isPaused = false
                    view.enableSetNeedsDisplay = false
                    view.preferredFramesPerSecond = SceneRenderSettings.maxFPS.rawValue
                }
            }
            // w5d-feature-gaps: 하드코딩 30 대신 사용자 설정(기본 30 — 무회귀). 비디오/웹은 자체
            // 페이싱이라 미적용 — 씬 렌더만 이 상한을 탄다.
            startTime = CFAbsoluteTimeGetCurrent()
            lastFrameTime = startTime
        }
        // 씬 이벤트 배선: cursorClick/Down/Up(전역 클릭 모니터) + cursorMove(마우스 모니터 공용,
        // 시차/효과 없어도 훅 있으면 기동) + 미디어(5초 폴링) — 소비 스크립트가 있을 때만.
        // buildAnimationEventTargets 가 animationlayers 스크립트 엔진을 새로 등록(eventEngines/
        // hoverEngineOwners 경유)하므로 아래 배선 스캔들보다 먼저 호출(의존 리소스는 위에서 이미 완성).
        buildAnimationEventTargets(doc: doc)  // 타임라인/퍼펫 마커 → animationEvent 발화 타깃(오브젝트 스코프)
        // 씬 sound 레이어 재생 — 라이브 한정. 헤드리스(캡처/테스트)는 container.window == nil → 스킵(결정성).
        // 음량은 VideoSettings(배경별) 재사용 → 동영상 설정 메뉴의 음소거/음량이 씬 오디오에도 적용.
        // F538(F-69): volume 프로퍼티 스크립트 엔진(makeScriptEngine)은 아래 이벤트 배선 스캔들과 오디오
        // 프로바이더 기동 게이트(:1129)보다 먼저 생성되어야 훅 등록(eventEngines/hoverEngineOwners)과
        // scriptWantsAudio 승격이 반영된다 — 종전에는 mount 말미 생성이라 훅 배달이 누락됐다.
        // F535(F-50): 멀티모니터에서 동일 씬이 여러 화면에 마운트되면 화멻다 SceneAudioPlayer 가 생겨
        // 같은 사운드가 마운트 시차만큼 어긋나 N중 재생(에코) — 프라이머리(메뉴 바) 화멻만 재생.
        // Explicit ownership also admits a unique secondary scene. Preserve the primary-only
        // default for legacy callers, and never start an audio transport during capture.
        if mountWindow != nil, (audioOutputEnabled != nil || Self.isPrimaryScreenWindow(mountWindow)), !doc.sounds.isEmpty {
            let audio = SceneAudioPlayer()
            // stage 3①: **start 보다 먼저** 먹인다. 나중에 먹이면 첫 곡이 소리부터 내고 꺼진다.
            audio.setMuted(policyMuted || audioOutputEnabled == false)
            // F214: volume 프로퍼티 스크립트(오디오/페이드 구동, 실측 12건) — 엔진은 씬 공유 컨텍스트에서
            // 생성(makeScriptEngine, top-level 사이드이펙트 즉시 실행). tick(time:) 이 draw 루프에서 재평가.
            if doc.sounds.contains(where: { $0.spatialization }) {
                let camera = camera3D.map { c in
                    ResolvedCamera3DFrame(eye: SIMD3(c.eye.x, c.eye.y, c.eye.z),
                        center: SIMD3(c.center.x, c.center.y, c.center.z),
                        up: SIMD3(c.up.x, c.up.y, c.up.z), fov: c.fov)
                }
                updateSceneListener(audio, camera: camera, eye2D: sceneCameraEye2D)
            }
            audio.start(sounds: doc.sounds, package: package,
                        settingVolume: VideoSettings.volume(id: project.id),
                        volumeEngine: { [weak self] snd in
                            guard let src = snd.volumeScript else { return nil }
                            return self?.makeScriptEngine(src, layerName: snd.name.isEmpty ? nil : snd.name,
                                                          scriptPropsJSON: snd.volumeScriptProps)
                        })
            sceneAudio = audio
            // 씬 스크립트 사운드 트리거(getLayer(name).play()/isPlaying()/.volume)를 실제 트랜스포트에 배선.
            // 헤드리스(오디오 미생성)에선 미연결 → 브리지가 안전 no-op(트리거는 무시, 캡처 결정성 유지).
            sceneScript?.soundTransport = audio
        }
        startClickMonitorIfNeeded()
        hasCursorMoveHook = eventEngines.contains(where: { $0.hookNames.contains("cursorMove") })
        buildHoverTargets(doc: doc)   // cursorEnter/Leave 레이어 히트 쿼드 해석
        buildPointerTargets(doc: doc) // U-W5b: cursorMove/Click/Down/Up 배달 범위 해석
        if hasCursorMoveHook || !hoverTargets.isEmpty {
            startPointerMonitor()  // 이미 켜져 있으면 no-op(내부 nil 가드)
        }
        if mountWindow != nil, doc.spritesheetRefreshSync,
           let frameTime = layers.first(where: { !$0.frames.isEmpty })?.frames.first?.time {
            let now = CFAbsoluteTimeGetCurrent()
            let delay = Self.initialSpriteRefreshDelay(now: now, frameTime: Double(frameTime))
            initialPresentNotBefore = now + delay
            startTime += delay
            let generation = sceneMountGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.sceneMountGeneration == generation, self.scenePausedAt == nil else { return }
                self.mtkView?.needsDisplay = true
            }
        }
        applyScriptGeneralSettings(language: Locale.current.language.languageCode?.identifier ?? "en")
        startMediaPollingIfNeeded()
        // 오디오-반응 효과가 있으면 시스템 오디오 스펙트럼 캡처 시작(Screen Recording 권한 필요).
        // E1(⑦): 형제 sceneAudio 블록(:1531)과 동일한 헤드리스 결정성 가드 — 종전엔 이 블록만 누락돼
        // 헤드리스(캡처/테스트) 경로에서도 SCStream 오디오 캡처가 무조건 기동됐다.
        // F833: sceneAudio 는 isPrimaryScreenWindow(프라이머리 1개만) 지만 여기는 window != nil(전 화면)로
        // 다르게 좁힌다 — sceneAudio 는 *재생*(BGM)이라 같은 씬이 여러 화면에 뜨면 사운드가 겹쳐 에코가
        // 나지만(F535), 이건 시스템 오디오를 *읽기*만 한다. 재생과 달리 겹쳐도 부작용이 없고, 그
        // SharedAudioCaptureCore(F536, 파일 말미)가 SCStream 캡처 1개를 여러 구독자가 공유하도록 이미
        // 멀티-구독자로 설계돼 있다 — 그런데 종전엔 프라이머리 게이트를 그대로 재사용해서 보조 모니터
        // SceneRenderer 인스턴스는 currentSpectrum 이 .silent 로 고정됐다(오디오-반응 씬이 보조 모니터에만
        // 있으면 프로세스 전체에서 provider 가 단 하나도 안 뜨는 최악의 경우까지 있었다). 형제
        // WebRenderer(:36,122)는 이 게이트 자체가 없이 마운트마다 무조건 provider 를 만든다 — 안전성의
        // 실증. window != nil 은 헤드리스(캡처/테스트, 위 sceneAudio 주석과 동일 계약) 배제 목적만 남긴다.
        if hasAudio, mountWindow != nil {
            let provider = SystemAudioSpectrumProvider()
            provider.onFrame = { [weak self] spec in
                // spec = 128(64L+64R, 채널별 FFT).
                if spec.count >= 128 {
                    // X-⑩: **소비단 스테이지를 태운다.** 프로듀서 출력은 절대 스케일이라 그대로 쓰면
                    // 레벨이 3.5~5배 모자란다 — 원본은 그룹 피크 정규화 + 1-pole 스무딩 + 슬루 제한을
                    // 거친 값을 셰이더 유니폼에 올린다(`AudioSpectrumProcessor` 주석 참조).
                    //
                    // dt 는 **오디오 콜백 간격**으로 잰다. 원본은 렌더 프레임 dt 를 쓰는데, 우리
                    // 콜백은 렌더 루프 밖(캡처 큐)이라 그 값을 들고 올 수 없다. 공급자가 ~30Hz 로
                    // 도는 것과 렌더가 보통 60Hz 인 것의 차이는 시상수를 2배 늘리는 정도이고,
                    // 헤드리스 캡처는 공급자를 아예 안 켜므로 골든 결정성에는 영향이 없다.
                    guard let renderer = self, renderer.scenePausedAt == nil else { return }
                    let now = ProcessInfo.processInfo.systemUptime
                    let elapsed = now - (renderer.lastAudioFrameUptime ?? now - 1.0 / 30)
                    renderer.lastAudioFrameUptime = now
                    let out = renderer.audioProcessor.process(raw: spec,
                                                              dt: Float(min(max(elapsed, 1.0 / 240), 0.1)))
                    renderer.currentSpectrum = AudioSpectrum16(left: out.left16, right: out.right16)
                    // U/AA: 프로세서가 이미 MAX 로 접어 둔 32밴드를 그대로 싣는다(종전엔 64빈만
                    // 넘겨 호출부가 쌍평균으로 다시 접었다 — `0x1401128e0` 은 `maxss` 다).
                    renderer.setSpectrumBands(out)
                    renderer.sceneScript?.setAudio(left64: out.left64, right64: out.right64)
                } else {
                    guard let renderer = self, renderer.scenePausedAt == nil else { return }
                    let bins = AudioSpectrum16.downsample16(spec)
                    renderer.currentSpectrum = AudioSpectrum16(left: bins, right: bins)
                    // U/AA: 이 가지는 종전에 32/64 유니폼을 **아예 안 채웠다**(g_AudioSpectrum32/64 가
                    // 0 으로 남았다). 축약은 여기서도 MAX 다 — `AudioSpectrum16.groupMax`.
                    let mono64 = AudioSpectrum16.groupMax(spec, binCount: 64)
                    let mono32 = AudioSpectrum16.groupMax(spec, binCount: 32)
                    renderer.setSpectrumBands(left64: mono64, right64: mono64,
                                              left32: mono32, right32: mono32)
                    renderer.sceneScript?.setAudio(left64: spec, right64: spec)  // 모노 폴백(64빈 미만은 JS 가 0 채움)
                }
            }
            provider.start()
            audioProvider = provider
        }
        // 마운트 상주 GPU 메모리(통합메모리이므로 phys_footprint 델타와 함께 리포트).
        if WapleProfiler.enabled { WapleProfiler.deviceAllocatedBytes = device.currentAllocatedSize }
    }


    /// command=copy 통과 파이프라인 캐시(빌드는 SceneRendererResources.passthroughEffectPipeline).
    /// X-⑧: 통과(copy) 파이프라인 캐시 — **포맷별**. 키는 MTLPixelFormat.rawValue.
    /// copy 패스의 타깃 fbo 포맷(r16f 등)에 맞춘 파이프라인이 필요해서 단일 캐시를 쪼갰다.
    var _passthroughPipelines: [UInt: MTLRenderPipelineState] = [:]


    // 효과 패스용 오프스크린 텍스처 풀: 매 프레임 신규 할당(30fps×효과수) 대신 크기별로 재사용.
    // 프레임 내에서는 checkout 을 단조 증가시켜 항상 distinct 텍스처를 보장(src/dst 충돌 방지).
    // 프레임 간 재사용은 비-heap tracked 텍스처라 Metal 자동 hazard tracking 이 동기화를 보장(무손상).
    var texturePool: [String: [MTLTexture]] = [:]
    var pagedTextureSources: [ObjectIdentifier: PagedTextureSource] = [:]
    var compositeLayerTextures: [Int: MTLTexture] = [:]
    var straightCompositePipelines: [MTLPixelFormat: MTLRenderPipelineState] = [:]
    /// 반사 스냅샷 전용 풀(밉체인 보유) — `texturePool` 과 분리한다.
    /// 이유는 `reflectionSnapshot(_:_:_:hdr:)` 주석 참조: 공용 풀에 밉을 켜면 그 풀을 쓰는
    /// 전 경로의 메모리가 1.33배가 되고 blit 정합 전제도 흔들린다.
    var reflectionSnapshotPool: [String: MTLTexture] = [:]
    var poolCheckout: [String: Int] = [:]

    // P⑦: colorBlendMode 레이어 전용 acc 스냅샷 캐시 — 풀에서 레이어마다 새 텍스처를 체크아웃하지 않고
    // 1장을 재사용한다(runBlendModeLayer 참조). 크기/포맷(acc 와 동형) 불일치 시에만 재할당.
    var blendModeSnapshotTexture: MTLTexture?


    /// 마우스 모니터 기동(mount 두 게이트 + resume 공용). 캡처 핀이 걸려 있으면 **아예 켜지 않는다** —
    /// `ParallaxController.start()` 가 즉시 emit() 해서 그 순간의 실제 커서를 pointerUV 로 밀어 넣기
    /// 때문이다(pause() 는 모니터를 멈출 뿐 이미 들어온 값을 되돌리지 않는다).
    /// 기동 지점이 셋이라 한 곳만 막으면 샌다 — 실제로 mount 의 두 번째 게이트(cursorMove/호버 씬)로
    /// 새고 있었다. 근거: spec/golden/nondeterminism.json → oracle.nondet.rootCause.
    func startPointerMonitor() {
        // [2026-08-26] 전역 `SceneRenderer.capturePointerUV` → **인스턴스** 프로퍼티(선언부 정정 문단).
        guard scenePausedAt == nil else { return }
        if let pinned = effectiveCapturePointerUV {
            pointerUV = pinned
            pointerUVLast = pinned
            return
        }
        // [2026-08-25] `ParallaxController` 는 `NSEvent.addGlobalMonitorForEvents` 로 배달한다 —
        // AppKit 전역 모니터 콜백은 메인 스레드다. `startPointerMonitor` 자체는 `mount` 가
        // 오프메인에서 부를 수 있어 비격리로 남지만, **이 클로저가 실행되는 곳은 메인**이다.
        // `AppDelegate:32-34` 규약대로 그 사실을 런타임 단언으로 적는다.
        parallax.onOffset = { [weak self] off in MainActor.assumeIsolated { self?.updateParallax(off) } }
        parallax.start()
    }

    @MainActor func updateParallax(_ off: CGPoint) {
        guard scenePausedAt == nil else { return }
        // 이중 안전망: 핀이 걸린 상태에서 어떤 경로로든 라이브 오프셋이 들어오면 무시한다.
        // [2026-08-26] 인스턴스 핀을 읽는다 — 종전 전역 읽기가 이 `@MainActor` 자리에서
        // 백그라운드 캡처의 쓰기와 레이스를 이뤘다(선언부 정정 ①).
        if let pinned = effectiveCapturePointerUV {
            pointerUV = pinned
            pointerUVLast = pinned
            return
        }
        pointerUV = SceneRenderer.pointerUV(fromNormalized: off)
        if parallaxEnabled {
            // 별도 g_ParallaxPosition 상태는 포인터 이벤트 시점에도 즉시 갱신한다. delay>0은 draw/capture
            // 프레임의 dt만 소비하므로 이벤트 빈도에 따라 수렴 속도가 달라지지 않는다.
            if parallaxDelay <= 0 {
                let now = scenePausedAt ?? CFAbsoluteTimeGetCurrent()
                let time = Float(now - startTime)
                advanceCameraParallax(dt: 0, eye: is3D ? .zero : resolvedCameraEye2D(at: time))
            }
        }
        // cursorMove 훅 배달 — 30Hz 스로틀(웹 전달과 동일 규약, JS 평가 비용 절제).
        if hasCursorMoveHook {
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastCursorMoveAt >= 1.0 / 30, let p = pointerSceneCoords() {
                lastCursorMoveAt = now
                dispatchPointerEvent(hook: "cursorMove", x: p.x, y: p.y)
            }
        }
        // cursorEnter/Leave: 경계 교차 시에만 발송(스로틀 불요 — 전이는 드물고 히트테스트는 저비용).
        if !hoverTargets.isEmpty { updateHover(at: pointerSceneCoords()) }
        mtkView?.needsDisplay = true
    }

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        updateAutomaticProjection(size)
        if size != scriptScreenSize {
            if scriptScreenSize != .zero { resizeSceneScripts(width: Float(size.width), height: Float(size.height)) }
            scriptScreenSize = size
        }
        view.needsDisplay = true
    }

    /// 가림 draw-게이트 전이 처리(F289/F290) — draw() 가 매 프레임(가림 여부 재계산 후) 호출한다.
    /// 가림에 '막 진입'한 프레임에만 시작 시각을 기록하고 오디오를 정지한다(매 프레임 반복 호출 방지).
    /// 가림이 '막 해제'된 프레임엔 그 지속시간만큼 startTime 을 앞으로 보정해(resume() 의 pausedAt
    /// 보정과 동형 공식) time(=nowT−startTime) 이 가림 구간을 건너뛰지 않게 하고, 오디오를 재기동한다.
    /// stopAudio/startAudioIfNeeded 를 주입해 실제 SystemAudioSpectrumProvider(Metal/권한 필요) 없이도
    /// 전이 로직만 단위 테스트할 수 있게 한다.
    func handleOcclusionGate(
        occluded: Bool,
        now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent(),
        stopAudio: () -> Void,
        startAudioIfNeeded: () -> Void
    ) {
        // F534(F-8): 명시 정지(scenePausedAt) 중엔 가림 전이를 처리하지 않는다 — pause() 가 정지 시작
        // 시각을 이미 소유(가림 추적도 이어받음)하고 resume() 이 전체 정지 구간을 단일 보정하므로, 여기서
        // 보정하면 겹친 만큼 씬 시간이 역행하고 startAudioIfNeeded 가 정지 중 캡처를 재기동한다.
        guard scenePausedAt == nil else { return }
        if occluded {
            guard drawGateOccludedSince == nil else { return }   // 이미 가림 추적 중 — 매 프레임 재발화 방지
            drawGateOccludedSince = now
            stopAudio()
        } else if let since = drawGateOccludedSince {
            startTime += max(0, now - since)
            drawGateOccludedSince = nil
            startAudioIfNeeded()
        }
    }

    /// F812: 가림 게이트의 오디오 정지/재기동을 씬 사운드(sceneAudio)까지 대칭화 — 종전엔 스펙트럼
    /// 캡처(audioProvider)만 정지해 가려진 동안 씬 사운드가 계속 재생되는 비대칭이었다. pause()/resume()
    /// 명시 경로(:1604/:1634)와 정합(SceneAudioPlayer.pause/resume 은 멱등 — 명시 정지와 겹쳐도 안전).
    /// 감사 V06: 비디오 레이어도 대칭 정지/재개 — 씬 클록은 가림 구간만큼 동결(F290)하는데 AVPlayer 만
    /// 실시간 진행하면 해제 시 씬 시간과 desync 된다. 헤드리스는 player=nil 이라 pause/resume 무영향
    /// (captureFrames 경로 불변). draw() 의 게이트 클로저가 위임하는 실제 배선(단위 테스트 대상).
    func occlusionStopAudio() {
        audioProvider?.stop()
        sceneAudio?.pause()
        for case let v? in layers.map(\.video) { v.pause() }
    }
    func occlusionStartAudioIfNeeded() {
        if hasAudio { audioProvider?.start() }
        sceneAudio?.resume()
        for case let v? in layers.map(\.video) { v.resume() }
    }

    /// F178(E1-③): idx 가 자식/손자(비루트, particleSystems[idx].childOf != nil)면 childOf 체인을
    /// 루트까지 거슬러 올라가 링크 경로(root→leaf 순)를 모은다. childOf 는 항상 "직계" 부모의 GPU
    /// 배열 인덱스만 담으므로(트리 구조 그대로 buildParticles 가 배선), 중간 자식의 sim 은 더미(step
    /// 미호출)라 경로 전체를 루트의 실제 스텝된 sim 에 물어야 한다(ParticleSimulator.descendantDisplay).
    /// 루트면 nil(호출자는 자기 sim.step 을 직접 쓴다 — 상태 변이는 루트 전용).
    func particleDescendantPath(from idx: Int) -> (root: Int, path: [Int])? {
        guard let firstC = particleSystems[idx].childOf else { return nil }
        var path = [firstC.link]
        var cur = firstC.parent
        while let cc = particleSystems[cur].childOf {
            path.insert(cc.link, at: 0)
            cur = cc.parent
        }
        return (root: cur, path: path)
    }

    /// E1(⑥): draw() 자원 실패 조기 return 경로의 진단 로그 — 원인별 1회만(60fps 루프에서 매프레임
    /// 재실패해도 로그 폭주 방지). 종전엔 이 경로들이 전부 조용히 프레임을 스킵해 "화면이 멈췄다/비었다"
    /// 증상의 원인 특정이 불가능했다.
    var loggedDrawFailureKeys: Set<String> = []
    func logDrawFailureOnce(_ key: String, _ message: String) {
        guard !loggedDrawFailureKeys.contains(key) else { return }
        loggedDrawFailureKeys.insert(key)
        WapleLog.warn("[Waple] draw() \(message)")
    }

    public func draw(in view: MTKView) {
        guard CFAbsoluteTimeGetCurrent() >= initialPresentNotBefore else { return }
        // F4: isGeometryFlipped 멱등 재확인 — WapleMTKView.viewDidMoveToWindow 가 놓칠 수 있는 경로
        // (예: 창 자체는 그대로인데 AppKit 이 백킹 프로퍼티만 재동기화하는 경우) 대비 매 프레임 방어.
        // 값이 이미 일치하면 대입을 건너뛰어(불일치 시에만 재대입) 매 프레임 비용을 최소화한다.
        let wantFlip = SceneLivePresentationFix.needsDesktopFlipY
        if view.layer?.isGeometryFlipped != wantFlip {
            view.layer?.isGeometryFlipped = wantFlip
        }
        // 가림 시 애니메이션 정지(배터리) + 오디오 캡처 중지(F289) + 클록 동결(F290).
        // drawable 획득 전에 검사해 drawable 낭비/stall 방지.
        let animGated = hasEffects || hasParticles || hasScriptedText || hasAnimations || has3DScripts
            || hasVideoLayer || cameraZoomAnim != nil || cameraShakeEnabled || cameraPathTimeline != nil
        let occluded = animGated && view.window?.occlusionState.contains(.visible) == false
        handleOcclusionGate(occluded: occluded,
                            stopAudio: { [weak self] in self?.occlusionStopAudio() },
                            startAudioIfNeeded: { [weak self] in self?.occlusionStartAudioIfNeeded() })
        if occluded { return }
        guard let device, let queue, pipeline != nil,
              let drawable = view.currentDrawable,
              let cb = queue.makeCommandBuffer() else {
            logDrawFailureOnce("resources", "자원 확보 실패(device/queue/pipeline/drawable/commandBuffer 중 하나) — 프레임 스킵")
            return
        }
        // 비디오 레이어 라이브 재생 지연 기동: 첫 draw 도달 = 라이브 컨텍스트 확정(captureFrames 는 draw 를
        // 타지 않음 → 헤드리스 결정적 경로 유지). startLive 는 멱등이라 플래그로 매 프레임 순회만 회피.
        if hasVideoLayer, !videoLayersLive {
            for case let v? in layers.map(\.video) { v.startLive(device: device) }
            videoLayersLive = true
        }
        // 일시정지 중 재드로(호버/리사이즈/이벤트 needsDisplay)는 정지 시점 프레임을 재렌더(시간 동결 —
        // 미래 시간 렌더 후 resume 되감김 점프 방지).
        let nowT = scenePausedAt ?? CFAbsoluteTimeGetCurrent()
        let time = Float(nowT - startTime)
        let dt = SceneRenderer.frameDelta(nowT: nowT, lastFrameTime: lastFrameTime, isPaused: scenePausedAt != nil)
        lastFrameTime = nowT
        frameDT = dt  // g_Frametime(효과 유니폼) — 이번 프레임 전 패스 공용
        // g_PointerPositionLast: 이번 프레임 인코딩이 쓴 포인터를 함수 종료 시 다음 프레임의 '직전'으로 이월
        // (이후의 인코딩 실패 조기 return 포함. 이 지점 앞 가드 return(가림 등)은 프레임 자체가 없어 미이월 —
        // 히스토리는 '마지막으로 그린 프레임'의 포인터를 유지).
        // 프레임 꼬리 2종은 실물 `0x140181615`–`0x14018169e` 와 같은 자리다:
        // ① g_PointerPositionLast 이월 ② g_PointerState 의 "이미 소비했다" 비트(bit1) 갱신 —
        //    `if (s & 1) s |= 2; else s &= ~2;` 이것이 `.z` 를 한 프레임짜리 임펄스로 만든다.
        defer { pointerUVLast = pointerUV; pointerButton.endFrame() }

        // 3D는 shared/object script → camera script → exact shake를 먼저 한 번만 평가한다.
        // 같은 cached eye를 시차와 encode3D가 함께 소비해야 stateful JS 중복 실행과 한 프레임 지연이 없다.
        let cameraFrame3D = is3D ? prepareCamera3DFrame(at: time) : nil
        let frameEye2D = is3D ? SIMD2<Float>.zero : resolvedCameraEye2D(at: time)
        let parallaxEye = cameraFrame3D.map { SIMD2<Float>($0.eye.x, $0.eye.y) } ?? frameEye2D
        let cameraParallaxSettling = advanceCameraParallax(dt: dt, eye: parallaxEye)
        if cameraParallaxSettling, dt > 0, !shouldAnimate { view.needsDisplay = true }
        // interaction은 같은 focus 상태를 쓰되 leaf 기준이다. delay 수렴 중에도 경계를 매 프레임
        // 다시 계산해야 보이는 시차와 hover/click 위치가 함께 움직인다.
        if !hoverTargets.isEmpty {
            MainActor.assumeIsolated { updateHover(at: pointerSceneCoords()) }
        }

        // 애니메이션 이벤트 마커(라이브 재생 전용): 일시정지 중엔 발화 금지 —
        // pause() 후에도 needsDisplay 재드로(호버/리사이즈)가 여길 지나므로 명시 가드.
        if scenePausedAt == nil { tickAnimationEvents(time: time) }

        if !is3D {
            refreshScriptedTexts(device: device, time: time)
            if ortho3DHybrid { evaluate3DScripts(time: time) }
        }
        if scenePausedAt == nil, let sceneAudio {
            if sceneAudio.hasSpatialSound { updateSceneListener(sceneAudio, camera: cameraFrame3D, eye2D: frameEye2D) }
            sceneAudio.tick(time: time)
        }

        // 3D 씬: 메시 + 빌보드 패스(뎁스, per-frame 스크립트) → scene-global finalizer.
        if is3D {
            if scenePausedAt == nil { tickClipAnimationEvents() }
            beginFramePool()
            frameShakeOffset = .zero  // 3D shake는 cached camera pose의 world eye/center에 이미 반영됨.
            guard let cameraFrame3D,
                  let acc = pooledOffscreen(drawable.texture.width, drawable.texture.height, device, bgra: true),
                  encode3D(into: acc, cb: cb, device: device, time: time,
                           particleDelta: dt, cameraFrame: cameraFrame3D) else {
                logDrawFailureOnce("3d-encode", "3D 오프스크린 확보 또는 encode3D 실패 — 프레임 스킵")
                cb.commit(); return
            }
            pushLiveSceneLayers()  // F811(S-35): 3D 빌보드 라이브 채널 소비(2D :1448 과 동일 — JS thisScene.layers 갱신)
            consumeSceneRuntimeCommands()
            guard finalizeScene(
                source: acc,
                destination: drawable.texture,
                commandBuffer: cb,
                device: device, time: time) else {
                logDrawFailureOnce("3d-finalize", "3D finalizeScene 실패 — 프레임 스킵")
                cb.commit()
                return
            }
            // encodeBillboard가 실제 표시 코너를 같은 viewProj로 투영해 남긴 범위를 이제 승격한다.
            // 첫 프레임 전의 `.unhittable` 또는 직전 프레임 쿼드로 입력을 판정하면 안 된다.
            presentInteractionGeometry()
            if !hoverTargets.isEmpty {
                MainActor.assumeIsolated { updateHover(at: pointerSceneCoords()) }
            }
            lastPresentedTexture = drawable.texture
        cb.present(drawable)
            cb.commit()
            return
        }

        // 효과 있는 레이어는 오프스크린 베이스→효과 패스 후 결과 텍스처로 교체.
        publishSceneRuntimeSnapshots(time: time)
        evaluateParticleScripts(time: time)
        consumeSceneRuntimeCommands()
        let displayTextures = buildDisplayTextures(device: device, time: time, cb: cb)
        let textTextures = buildTextDisplayTextures(device: device, time: time, cb: cb)  // F741(S-13)

        // 종횡비 보정 — FitMode 설정에 따라(클릭 역매핑과 동일 공식 = sceneCoords 정합 보장).
        let ds = view.drawableSize
        let viewAspect = Float(ds.width / max(1, ds.height))
        var aspectScale = SceneRenderer.aspectScale(projAspect: projAspect, viewAspect: viewAspect,
                                                    fitMode: SceneRenderSettings.fitMode)
        // camera 의사-오브젝트 zoom: 뷰 스케일(NDC 중심 기준 — 실효 카메라 origin 전수 중립과 일치).
        // 중립(1)/비정상(≤0)은 곱 자체를 스킵 → 카메라 없는 씬의 aspectScale 비트 불변(무회귀 가드).
        let camZoomRaw = cameraZoom(at: time)
        let camZoom = camZoomRaw > 0 ? camZoomRaw : 1
        if camZoom != 1 { aspectScale *= camZoom }
        // F744(S-18): general.zoom 씬 전역 프레이밍 — 침침 줌과 동일 채널(aspectScale 후단곱).
        // 중립(1)/비정상(≤0)은 곱 스킵 → 침침 없는 씬 비트 불변(무회귀 가드는 침침 줌과 동형).
        let sceneZoomEff = sceneZoom > 0 ? sceneZoom : 1
        if sceneZoomEff != 1 { aspectScale *= sceneZoomEff }
        currentCameraZoom = camZoom * sceneZoomEff   // 클릭 역매핑(sceneCoords) 정합 — 합산 줌
        // 같은 final eye를 parallax focus와 2D view에 함께 사용한다. 정적 scene.camera, camera object,
        // exact shake를 별도 NDC 항으로 나누면 둘의 위치가 갈라지므로 여기서 한 번만 변환한다.
        frameShakeOffset = SceneRenderer.cameraEyeNDCOffset(eye: frameEye2D, projW: projW, projH: projH)
        // 누적(acc) 합성: 컴포지션(_rt_) 레이어가 "그 시점까지의 화면"을 샘플할 수 있도록
        // 오프스크린에 합성 후 마지막에 drawable 로 blit(뷰는 mount 에서 framebufferOnly=false).
        // clearenabled=false 면 전용 누적 버퍼(trailAcc — 풀 체크아웃 순서 변동/미정의 초기내용 회피,
        // 프로퍼티 주석 참조)를 쓰고 클리어하지 않는다(프레임 누적 잔상 = 엔진 동작).
        let acc: MTLTexture
        if clearEnabled {
            guard let a = pooledOffscreen(drawable.texture.width, drawable.texture.height, device, bgra: true) else {
                logDrawFailureOnce("2d-acc", "2D 오프스크린(acc) 확보 실패 — 프레임 스킵")
                cb.commit(); return
            }
            acc = a
        } else {
            let dw = drawable.texture.width, dh = drawable.texture.height
            if trailAcc?.width != dw || trailAcc?.height != dh {
                trailAcc = hdrActive ? makeOffscreenHDR(dw, dh, device) : makeOffscreenBGRA(dw, dh, device)
                trailAccPrimed = false   // 신규 할당분은 내용 미정의 — 이번 프레임 1회 클리어로 정의된 시작
            }
            guard let a = trailAcc else {
                logDrawFailureOnce("2d-acc", "2D 오프스크린(acc) 확보 실패 — 프레임 스킵")
                cb.commit(); return
            }
            acc = a
        }
        let accPrime = !clearEnabled && !trailAccPrimed
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = acc
        rpd.colorAttachments[0].clearColor = clearColor
        rpd.colorAttachments[0].loadAction = (clearEnabled || accPrime) ? .clear : .load
        guard let enc = cb.makeRenderCommandEncoder(descriptor: rpd) else {
            logDrawFailureOnce("2d-encoder", "렌더 커맨드 인코더 생성 실패 — 프레임 스킵")
            cb.commit(); return
        }
        if accPrime { trailAccPrimed = true }
        // 씬 오브젝트 순서대로 레이어·파티클·텍스트 인터리브(z-순서 — fg 레이어가 파티클을 가릴 수 있음).
        guard let finalEnc = encodeDrawPlan(startingWith: enc, acc: acc, cb: cb, device: device, time: time,
                                            displayTextures: displayTextures,
                                            textTextures: textTextures,
                                            particleSnapshot: { [self] idx in
                                                // 자식/손자는 루트 sim 캐시를 경로 기반으로 그린다(drawPlan 이
                                                // 루트를 먼저 스텝 — F178: 임의 깊이).
                                                if let (root, path) = particleDescendantPath(from: idx) {
                                                    return particleSystems[root].sim.descendantDisplay(path: path)
                                                }
                                                // 라이브 오디오반응: 신호 주입(무음이면 sim 이 스킵). 헤드리스 캡처는
                                                // captureFrames 의 별도 로컬 sims 라 이 경로 밖 → 무음 A/B 비트동일 유지.
                                                if hasAudio { particleSystems[idx].sim.currentAudio = currentSpectrum }
                                                // WE thisLayer.play/pause 방출 게이트 — 이 클로저는 encodeDrawPlan 이
                                                // particleScriptVisible(=평가) 직후에 부르므로 같은 프레임에 반영된다.
                                                particleSystems[idx].sim.emissionPaused = scriptParticleEmissionPaused[idx] ?? false
                                                return particleSystems[idx].sim.step(dt)
                                            },
                                            particleVisible: { [self] in particleSystems[$0].visible3D },
                                            aspectScale: &aspectScale) else {
            logDrawFailureOnce("2d-drawplan", "encodeDrawPlan 실패 — 프레임 스킵")
            cb.commit(); return
        }
        finalEnc.endEncoding()
        if scenePausedAt == nil { tickClipAnimationEvents() }
        pushLiveSceneLayers()  // F743(S-35): JS thisScene.layers 라이브 갱신(다음 프레임 스크립트 독해용)
        // Image/effect property scripts run during encoding. Drain after the last draw item
        // releases its indices so postprocessing sees this frame's settings.
        consumeSceneRuntimeCommands()
        guard finalizeScene(
            source: acc,
            destination: drawable.texture,
            commandBuffer: cb,
            device: device, time: time) else {
            logDrawFailureOnce("2d-finalize", "2D finalizeScene 실패 — 프레임 스킵")
            cb.commit()
            return
        }
        // 표시 출력의 인코드가 확정된 프레임만 포인터/호버 기하로 승격한다. finalizer 실패 전에
        // publish하면 drawable은 직전 픽셀인데 입력만 실패한 새 프레임 위치를 보게 된다.
        presentInteractionGeometry()
        if !hoverTargets.isEmpty {
            MainActor.assumeIsolated { updateHover(at: pointerSceneCoords()) }
        }
        lastPresentedTexture = drawable.texture
        cb.present(drawable)
        cb.commit()
    }


    /// 합성 스펙트럼 주입(헤드리스 검증/테스트용). 라이브에선 provider 가 갱신.
    public func setSpectrum(_ spectrum: AudioSpectrum16) { currentSpectrum = spectrum }

    /// 프로세서 출력 그대로 밴드 유니폼에 싣는다 — **32밴드를 여기서 다시 접지 않는다.**
    ///
    /// U/AA(2026-08-21): 종전 `setSpectrum64(left:right:)` 는 64빈만 받아 32빈을 `(a+b)/2` 로
    /// **재계산**했는데 실물의 축약은 평균이 아니라 **MAX** 다:
    /// ```
    /// 0x1401128E0  f3 0f 5f 04 8b   maxss xmm0, [rbx+rcx*4]   ; spec32[j] = MAX(spec64[2j], spec64[2j+1])
    /// 0x140112B6F  f3 0f 5f 00      maxss xmm0, [rax]         ; spec16[j] = MAX(spec32[2j], spec32[2j+1])
    /// ```
    /// (32→16 은 `0x140112c94` 이후 완전 언롤 `maxss` 사슬이라 독립 증거가 하나 더 있다.)
    /// `AudioSpectrumProcessor.reduce` 는 이미 MAX 로 접은 `spec32` 를 들고 있는데 호출부가 그걸
    /// 버리고 있었던 것뿐이다 — 접근자가 생겼으니 잘라 쓰기만 한다.
    /// 좁은 피크(순음 저역)에서 평균은 MAX 의 **정확히 절반**이다.
    public func setSpectrumBands(_ out: AudioSpectrumProcessor.Output) {
        setSpectrumBands(left64: out.left64, right64: out.right64,
                         left32: out.left32, right32: out.right32)
    }

    /// 밴드 4배열 직접 주입(모노 폴백/테스트 seam). 길이는 잘라내고 0 으로 채운다.
    public func setSpectrumBands(left64 l64: [Float], right64 r64: [Float],
                                 left32 l32: [Float], right32 r32: [Float]) {
        func fit(_ v: [Float], _ n: Int) -> [Float] {
            Array(v.prefix(n)) + [Float](repeating: 0, count: max(0, n - v.count))
        }
        left64 = fit(l64, 64); right64 = fit(r64, 64)
        left32 = fit(l32, 32); right32 = fit(r32, 32)
    }

    /// 고해상(64빈/채널) 스펙트럼만 있는 주입 seam(테스트/헤드리스). 32빈은 여기서 파생하되
    /// **인접 2빈의 MAX** 다 — `0x1401128e0` 의 `maxss`. 종전 `(a+b)/2` 는 근거 없는 추측이었고,
    /// 좁은 피크에서 값이 절반으로 깎였다. 프로세서 출력이 있으면 `setSpectrumBands(_:)` 를 써라
    /// (그쪽은 파생조차 하지 않는다 — `reduce` 가 접어 둔 `spec32` 를 그대로 싣는다).
    public func setSpectrum64(left: [Float], right: [Float]) {
        let l64 = Array(left.prefix(64)) + [Float](repeating: 0, count: max(0, 64 - left.count))
        let r64 = Array(right.prefix(64)) + [Float](repeating: 0, count: max(0, 64 - right.count))
        setSpectrumBands(left64: l64, right64: r64,
                         left32: (0..<32).map { max(l64[$0 * 2], l64[$0 * 2 + 1]) },
                         right32: (0..<32).map { max(r64[$0 * 2], r64[$0 * 2 + 1]) })
    }

    /// 헤드리스 시각 검증: 레이어(베이스, 효과 제외) + 파티클을 오프스크린에 렌더해 각 time 의 PNG 를 저장.
    /// 시뮬은 t=0 에서 새로 시작해 1/30 스텝으로 각 time 까지 진행(재현 가능) — 2D 는 프레시 로컬 sims,
    /// 3D 는 라이브 sim 을 프레시로 리셋 후 복원(I1). 데스크탑 가림·라이브 재생 상태와 무관.
    @discardableResult
    public func captureFrames(width: Int, height: Int, times: [Float], toDir: URL) -> [URL] {
        // 비디오 레이어는 이제 일반 레이어로 합성된다(스왑 아님) — buildDisplayTextures 가 각 time 의
        // 비디오 프레임(헤드리스=AVAssetImageGenerator@scene-time, 결정적)을 형제 레이어와 함께 렌더한다.
        guard OffscreenCapture.validSize(width: width, height: height), OffscreenCapture.validTimes(times),
              let device, let queue, pipeline != nil,
              let target = makeOffscreenBGRA(width, height, device) else { return [] }
        let savedProjection = SIMD2(projW, projH)
        let savedPuppetPhases = puppetCascadePhase
        let savedPuppetTimes = puppetCascadeLastTime
        let savedPuppetPoses = puppetFramePoses
        puppetCascadePhase.removeAll()
        puppetCascadeLastTime.removeAll()
        puppetFramePoses.removeAll()
        defer {
            puppetCascadePhase = savedPuppetPhases
            puppetCascadeLastTime = savedPuppetTimes
            puppetFramePoses = savedPuppetPoses
        }
        updateAutomaticProjection(CGSize(width: width, height: height))
        defer { projW = savedProjection.x; projH = savedProjection.y; projAspect = projW / projH }
        // 라이브 창에 붙은 인스턴스에서도 진단/썸네일용 캡처 API를 부를 수 있다. encode 경로는
        // 공용이라 캡처의 별도 aspect/time 기하도 pending→presented로 승격하는데, 그대로 두면
        // 다음 물리 입력이 화면에 보이는 프레임이 아니라 마지막 오프스크린 프레임을 히트한다.
        // 헤드리스 인스턴스는 캡처가 유일한 presentation이므로 종전처럼 승격을 남긴다(스냅샷/호환성
        // 진단과 테스트 seam). 실제 NSWindow에 붙은 경우만 세 배열을 값 복사해 정확히 복원한다.
        // mount 시점에는 container.window가 nil이었다가 나중에 붙는 경로가 정식 지원된다. 따라서
        // mount 스냅샷이 아니라 캡처를 시작하는 현재 시점의 presentation attachment를 판정한다.
        let preserveLiveInteraction = (mtkView as? WapleMTKView)?.wapleIsAttachedToWindow == true
        let savedPointerTargets: [PointerTarget]? = preserveLiveInteraction ? pointerTargets : nil
        let savedHoverTargets: [HoverTarget]? = preserveLiveInteraction ? hoverTargets : nil
        let savedPendingInteraction: [Int: PresentedInteractionGeometry]? = preserveLiveInteraction
            ? pendingInteractionGeometry : nil
        defer {
            // Capture can run scripts that add, destroy and reuse a slot. Restore the hit regions
            // only for the very same engine, never for a new object with the previous slot number.
            if let savedPointerTargets, let savedHoverTargets, let savedPendingInteraction {
                let pointers = Dictionary(uniqueKeysWithValues: savedPointerTargets.map { (ObjectIdentifier($0.engine), $0) })
                let hovers = Dictionary(uniqueKeysWithValues: savedHoverTargets.map { (ObjectIdentifier($0.engine), $0) })
                var retained = Set<Int>()
                for i in pointerTargets.indices {
                    if let saved = pointers[ObjectIdentifier(pointerTargets[i].engine)] {
                        pointerTargets[i] = saved
                        if let slot = saved.descriptorIndex { retained.insert(slot) }
                    } else { pointerTargets[i].scope = .unhittable }
                }
                for i in hoverTargets.indices {
                    if let saved = hovers[ObjectIdentifier(hoverTargets[i].engine)] {
                        hoverTargets[i] = saved
                        retained.insert(saved.descriptorIndex)
                    } else { hoverTargets[i].scope = .unhittable }
                }
                pendingInteractionGeometry = savedPendingInteraction.filter { retained.contains($0.key) }
            }
        }
        // 캡처는 라이브 재생 상태를 읽거나 오염시키지 않고 **중립 초점**에서 매 호출을 재현한다.
        // (H4/H5) 종전 `.zero` 는 마운트 기본과는 같았지만 그 기본 자체가 최대 편향이었다.
        // `advanceCaptureCameraParallax` 는 `parallaxEnabled` 로 게이트되므로 비활성 씬의 캡처는
        // 이 리셋값이 그대로 프레임에 실린다 — 여기까지 고쳐야 라이브/캡처가 갈리지 않는다.
        // projW/projH 는 마운트 고정값이라 결정성은 그대로다.
        let savedParallaxFocus = parallaxFocus
        let savedParallaxPosition = parallaxPosition
        resetCameraParallaxNeutral()
        defer {
            parallaxFocus = savedParallaxFocus
            parallaxPosition = savedParallaxPosition
        }
        var captureParallaxClock: Float = 0
        frameDT = 1.0 / 30.0  // g_Frametime: 캡처는 시뮬 스텝과 동일 고정 dt(결정적 — 라이브 dt 오염 차단)
        // Runtime commands and both draw paths must address the same fresh simulator. Restoring
        // the full value also restores child histories, live emission gates and 3D visibility.
        let framePlan = OffscreenCapture.framePlan(times)
        let savedSystems = particleSystems
        let savedEmission = scriptParticleEmissionPaused
        let savedVisibility = scriptParticleVisible
        let savedClock = particle3DClock
        for i in particleSystems.indices {
            particleSystems[i].sim = particleSystems[i].freshSimulator()
        }
        particle3DClock = 0
        defer {
            // Scripts can create/destroy layers during capture. Restore only the live simulators
            // that survived, even when their indices shifted or a deleted slot was reused.
            let indices = Dictionary(savedSystems.indices.map {
                (ObjectIdentifier(savedSystems[$0].scratch), $0)
            }, uniquingKeysWith: { first, _ in first })
            for index in particleSystems.indices {
                guard let old = indices[ObjectIdentifier(particleSystems[index].scratch)] else { continue }
                particleSystems[index].sim = savedSystems[old].sim
                particleSystems[index].visible3D = savedSystems[old].visible3D
                scriptParticleEmissionPaused[index] = savedEmission[old]
                scriptParticleVisible[index] = savedVisibility[old]
            }
            particle3DClock = savedClock
        }
        if is3D {
            var urls: [URL] = []
            for (t, fileName) in framePlan {
                var cameraFrame3D: ResolvedCamera3DFrame?
                // 30Hz replay의 각 substep에서 scripts/pose/shake를 한 번 평가하고, 마지막 결과를
                // encode에 재사용한다. parallax가 꺼졌으면 아래 fallback이 요청 시각을 한 번 평가한다.
                advanceCaptureCameraParallax(to: t, clock: &captureParallaxClock) { [self] sampleTime in
                    let frame = prepareCamera3DFrame(at: sampleTime)
                    cameraFrame3D = frame
                    return frame.map { SIMD2<Float>($0.eye.x, $0.eye.y) } ?? .zero
                }
                if cameraFrame3D == nil { cameraFrame3D = prepareCamera3DFrame(at: t) }
                guard let cb = queue.makeCommandBuffer() else { continue }
                beginFramePool()
                frameShakeOffset = .zero
                // HDR bloom/LDR bloom 모두 readback(target)과 분리된 불변 소스 필요.
                // HDR 은 pooledOffscreen(bgra:true) 이 hdrActive 로 float(rgba16Float) 승격 → >1 보존해 골든 대조.
                // F531(F-5): HDR 씬에서 float 소스 할당 실패 시 target(bgra8) 폴백은 씬 파이프라인(accPixelFormat=
                // float) 포맷 불일치 + finalizer 의 hdrPost 자기샘플(src===dst)이 성립 — 그 프레임은 스킵한다
                // (라이브 draw :1279 와 동일 패턴). LDR bloom 은 target 폴백 안전(finalizer 의 src!==dst 가드).
                let source: MTLTexture
                if hdrActive {
                    guard let s = pooledOffscreen(width, height, device, bgra: true) else { continue }
                    source = s
                } else {
                    source = sceneWantsLDRBloom ? (pooledOffscreen(width, height, device, bgra: true) ?? target) : target
                }
                guard let cameraFrame3D,
                      encode3D(into: source, cb: cb, device: device, time: t,
                               particleDelta: nil, cameraFrame: cameraFrame3D) else { continue }
                pushLiveSceneLayers()  // F811(S-35): 라이브 draw 와 동일 — 캡처 프레임 간 스크립트 연속성(2D F743 과 동형)
                consumeSceneRuntimeCommands()
                guard finalizeScene(
                    source: source,
                    destination: target,
                    commandBuffer: cb,
                    device: device, time: t) else {
                    cb.commit()
                    continue
                }
                presentInteractionGeometry()
                cb.commit()
                cb.waitUntilCompleted()
                guard cb.status == .completed else { continue }
                let url = toDir.appendingPathComponent(fileName)
                if writeFramePNG(target, width: width, height: height, to: url) { urls.append(url) }
            }
            return urls
        }
        var simTime: Float = 0
        let dt: Float = 1.0 / 30.0
        var urls: [URL] = []
        let aspBase = SceneRenderer.aspectScale(projAspect: projAspect,
                                                viewAspect: Float(width) / Float(max(1, height)),
                                                fitMode: captureFitMode ?? SceneRenderSettings.fitMode)
        // clearenabled=false: 캡처 시퀀스도 acc 를 프레임 간 누적(잔상 = 엔진 동작) — 단 첫 프레임은
        // 항상 클리어해 정의된 상태에서 시작(결정론 계약 — 누적 시작점이 미정의 내용이면 A/B 발산).
        var captureAccPrimed = false
        for (t, fileName) in framePlan {
            advanceCaptureCameraParallax(to: t, clock: &captureParallaxClock) { [self] sampleTime in
                resolvedCameraEye2D(at: sampleTime)
            }
            // 파티클 visible 스크립트를 **웜업 스텝 앞에서** t 로 1회 평가한다 — 그 스크립트가 같이
            // 남기는 WE thisLayer.play/pause 방출 게이트가 0→t 리플레이에 반영돼야 하기 때문이다.
            // (라이브 draw 는 encodeDrawPlan 이 시스템별로 "평가 → 스텝" 순이라 이미 같은 순서다.
            //  캡처는 웜업이 프레임 앞에 통째로 있어 여기서 순서를 맞춰준다.) 평가 결과는
            //  particleVisible 로 넘겨 encodeDrawPlan 이 재평가하지 않게 한다(프레임당 1회 계약).
            evaluateParticleScripts(time: t)
            // Rebuild after each frame's structural changes. A parent drives its own children.
            let rootIdxs = particleSystems.indices.filter { particleSystems[$0].childOf == nil }
            for i in rootIdxs { particleSystems[i].sim.emissionPaused = scriptParticleEmissionPaused[i] ?? false }
            if !rootIdxs.isEmpty {
                OffscreenCapture.advance(clock: &simTime, to: t, step: dt) { delta, _ in
                    for i in rootIdxs { _ = particleSystems[i].sim.step(delta) }
                }
            } else { simTime = t }
            guard let cb = queue.makeCommandBuffer() else { continue }
            // 효과 패스(오디오 포함, currentSpectrum 사용) 적용한 표시 텍스처.
            refreshScriptedTexts(device: device, time: t)
            publishSceneRuntimeSnapshots(time: t)
            consumeSceneRuntimeCommands()
            let displayTextures = buildDisplayTextures(device: device, time: t, cb: cb)  // beginFramePool 포함
            let textTextures = buildTextDisplayTextures(device: device, time: t, cb: cb)  // F741(S-13)
            // Finalization snapshots the target lazily if a script enables bloom during encodeDrawPlan.
            // F531(F-5): HDR 씬의 float acc 할당 실패 시 target(bgra8) 폴백은 포맷 불일치/자기샘플 — 프레임 스킵.
            let acc: MTLTexture
            if hdrActive {
                guard let s = pooledOffscreen(width, height, device, bgra: true) else { continue }
                acc = s
            } else {
                acc = sceneWantsLDRBloom ? (pooledOffscreen(width, height, device, bgra: true) ?? target) : target
            }
            let accPrime = !clearEnabled && !captureAccPrimed
            let rpd = MTLRenderPassDescriptor()
            rpd.colorAttachments[0].texture = acc
            rpd.colorAttachments[0].loadAction = (clearEnabled || accPrime) ? .clear : .load
            rpd.colorAttachments[0].clearColor = clearColor
            guard let enc = cb.makeRenderCommandEncoder(descriptor: rpd) else { continue }
            if accPrime { captureAccPrimed = true }
            // camera zoom: 라이브 draw 와 동일하게 t 에 평가(A/B 캡처가 줌 씬을 판독해야 한다).
            var asp = aspBase
            let capZoomRaw = cameraZoom(at: t)
            let capZoom = capZoomRaw > 0 ? capZoomRaw : 1
            if capZoom != 1 { asp *= capZoom }
            let capSceneZoom = sceneZoom > 0 ? sceneZoom : 1  // F744(S-18): 라이브 draw 와 동일 채널
            if capSceneZoom != 1 { asp *= capSceneZoom }
            frameShakeOffset = SceneRenderer.cameraEyeNDCOffset(
                eye: resolvedCameraEye2D(at: t), projW: projW, projH: projH)
            if ortho3DHybrid { evaluate3DScripts(time: t) }  // F721: 라이브 draw 와 동일 — t 시점 노드 스크립트 평가
            // 라이브 draw 와 동일한 씬-순서 인터리브(encodeDrawPlan 공용 — 복제 루프 발산 방지).
            // 파티클은 로컬 sims 의 현재 스냅샷(step(0)) 사용.
            // encodeDrawPlan이 라이브와 같은 root-parallax helper를 사용하므로 캡처도 시차를 보존한다.
            // target 이 곧 누적(acc) — 컴포지션 레이어는 스냅샷 경유(runFrameBufferLayer).
            guard let finalEnc = encodeDrawPlan(startingWith: enc, acc: acc, cb: cb, device: device, time: t,
                                                displayTextures: displayTextures,
                                                textTextures: textTextures,
                                                particleSnapshot: { [self] idx in
                                                    // F178(E1-③): 임의 깊이 — 루트까지 경로를 모아 로컬 sims 배열에서 조회.
                                                    if let (root, path) = particleDescendantPath(from: idx) {
                                                        return particleSystems[root].sim.descendantDisplay(path: path)
                                                    }
                                                    return particleSystems[idx].sim.step(0)
                                                },
                                                particleVisible: { [self] in particleSystems[$0].visible3D },
                                                aspectScale: &asp) else { cb.commit(); continue }
            finalEnc.endEncoding()
            pushLiveSceneLayers()  // F743(S-35): 라이브 draw 와 동일 — 캡처 프레임 간 스크립트 연속성
            consumeSceneRuntimeCommands()
            guard finalizeScene(
                source: acc,
                destination: target,
                commandBuffer: cb,
                device: device, time: t) else {
                cb.commit()
                continue
            }
            // PNG target까지 갈 수 있는 프레임만 표시 기하로 승격(라이브 2D와 같은 순서 계약).
            presentInteractionGeometry()
            cb.commit()
            cb.waitUntilCompleted()
            guard cb.status == .completed else { continue }
            let url = toDir.appendingPathComponent(fileName)
            if writeFramePNG(target, width: width, height: height, to: url) { urls.append(url) }
        }
        return urls
    }


    public func pause() {
        for case let v? in layers.map(\.video) { v.pause() }
        sceneAudio?.pause()
        audioProvider?.stop()
        parallax.stop()
        mediaPoller?.stop()
        if let monitor = clickMonitor { NSEvent.removeMonitor(monitor); clickMonitor = nil }
        clickLatch.cancel()
        pointerButton = PointerButtonState()
        // F289/F290: 가림 draw-게이트가 이미 이 순간을 추적 중이었다면(명시 정지 전부터 가려져 있던
        // 경우) 그 시작 시각을 채택 — resume() 의 단일 보정이 가림+명시정지 전체 구간을 커버하게 해
        // 이중 보정(가림 게이트 보정 + resume 보정이 같은 구간을 겹쳐 세는 것)을 막는다.
        if scenePausedAt == nil { scenePausedAt = drawGateOccludedSince ?? CFAbsoluteTimeGetCurrent() }
        drawGateOccludedSince = nil   // 가림 게이트 추적은 명시 정지가 이어받음
        if let view = mtkView {
            MainActor.assumeIsolated {
                view.isPaused = true
                view.enableSetNeedsDisplay = true
            }
        }
    }

    @MainActor public func resume() {
        if let pausedAt = scenePausedAt {
            let now = CFAbsoluteTimeGetCurrent()
            startTime += now - pausedAt
            lastFrameTime = now
            scenePausedAt = nil
        }
        drawGateOccludedSince = nil   // 명시 재개가 가림 게이트 추적을 이어받음(여전히 가려져 있으면 다음 draw() 가 새로 시작)
        for case let v? in layers.map(\.video) { v.resume() }
        if shouldAnimate {
            mtkView?.isPaused = false
            mtkView?.enableSetNeedsDisplay = false
        } else {
            mtkView?.needsDisplay = true
        }
        if hasAudio { audioProvider?.start() }
        if mtkView != nil {
            startClickMonitorIfNeeded()
            if let mediaPoller { mediaPoller.start() } else { startMediaPollingIfNeeded() }
        }
        // mount 의 두 기동 게이트 합집합과 동일 — 호버/cursorMove 전용 씬도 pause 가 멈춘 마우스 모니터 재기동.
        if parallaxEnabled || hasEffects || hasCursorMoveHook || !hoverTargets.isEmpty { startPointerMonitor() }
        sceneAudio?.resume()
    }

    // MARK: - 재생정책 음량면 (stage 3①·③)

    /// 정책 음소거. 렌더 루프는 건드리지 않는다 — 음소거는 정지가 아니다(프로토콜 주석).
    ///
    /// 씬 비디오 레이어(`layers[].video`)는 손대지 않는다: `SceneVideoLayer` 가 마운트에서
    /// `isMuted = true` 를 무조건 세운다(그 파일 :181 "스코프 밖: 비디오 오디오 트랙") —
    /// 이미 항상 무음이라 음소거할 것이 없다.
    public func setPolicyMuted(_ muted: Bool) {
        policyMuted = muted
        sceneAudio?.setMuted(muted || audioOutputEnabled == false)
    }

    /// 오디오 축의 뺄셈 항. 헤드리스(캡처)에는 `sceneAudio` 자체가 없으므로 false 다.
    public var isPlayingAudio: Bool {
        guard !policyMuted, audioOutputEnabled != false, scenePausedAt == nil, let sceneAudio else { return false }
        return sceneAudio.hasAudibleOutput
    }

    /// GPU 텍스처 풀·캐시 **일괄** 해제. teardown 과 mount 양쪽에서 부른다.
    ///
    /// 이 목록은 종전 teardown 의 긴 대입 나열 속에 손으로 유지돼 있었고, 그래서 같은 종류의 누락이
    /// 반복됐다 — 감사 V06·V07 태그가 각 라운드의 누락분(blendPipeline/composePipeline,
    /// nearest 변형, 효과 쿼드 버퍼 …)을 기록해 두었는데 이번 라운드에도 `reflectionSnapshotPool` 이
    /// 빠져 있었다(드로어블 크기 **mipmapped** 텍스처 — 4K rgba16Float 기준 엔트리당 ≈88MB,
    /// 게다가 mount 에서도 리셋되지 않아 플레이리스트 회전마다 그대로 쌓였다).
    /// 풀을 한 함수에 모아 호출 한 번으로 비운다 — 새 풀을 추가하는 사람은 여기만 보면 된다.
    func releasePooledGPUTextures() {
        texturePool.removeAll(); poolCheckout.removeAll()
        reflectionSnapshotPool.removeAll()
        blendModeSnapshotTexture = nil
        depthTextures.removeAll()
        trailAcc = nil; trailAccPrimed = false
    }

    public func teardown() {
        destroySceneScripts()
        mountedResourceGrants.removeAll()
        scriptScreenSize = .zero
        automaticProjection = false
        initialPresentNotBefore = 0
        colorGradingLUT = nil; colorGradingPass = nil; postProcessIntermediate = nil
        cameraPathTimeline = nil
        cameraFadeAlpha = 0; cameraFadeTint = .zero
        sceneMountGeneration &+= 1
        isOffscreenMount = false
        pointerButton = PointerButtonState()
        lastPresentedTexture = nil
        cloneProjectID = nil
        runtimeSceneDocument = nil
        runtimePackage = nil
        runtimeGeometry = RuntimeGeometry()
        runtimeLayerSlots.removeAll()
        runtimeScriptCommandsApplied = 0
        runtimeTextureAnimations.removeAll()
        runtimeCommandWarnings.removeAll()
        pagedTextureSources.removeAll()
        compositeLayerTextures.removeAll()
        straightCompositePipelines.removeAll()
        for case let v? in layers.map(\.video) { v.teardown() }   // layers = nil (하단) 전에 — 플레이어/텍스처캐시 정리
        hasVideoLayer = false; videoLayersLive = false
        sceneAudio?.teardown(); sceneAudio = nil
        parallax.stop()
        resetCameraParallaxNeutral()   // WE focus/renderState 슬롯도 다음 씬으로 누출 금지(0 이 아니라 중립)
        cameraParallaxRootByOrder.removeAll(keepingCapacity: false)
        cameraParallaxLeafByOrder.removeAll(keepingCapacity: false)
        cameraParallaxFrameOriginByOrder.removeAll(keepingCapacity: false)
        frameShakeOffset = .zero; cameraShakeEnabled = false  // 지터 리셋(mount 가 무조건 덮음 — 재사용 무회귀·stale 애니게이트 방지)
        layerPerspectiveFov = 95  // W-7: 다음 씬 buildLayers 전까지 저작 FOV가 새지 않게 생성자 기본으로.
        parallaxEnabled = false  // teardown 후 resume(:1172 게이트)이 stale parallaxEnabled 로 monitor 를 재기동하지 않도록. mount(:836)이 무조건 덮으므로 재사용 무회귀.
        orthographicScene = true
        if let m = clickMonitor { NSEvent.removeMonitor(m); clickMonitor = nil }
        mediaPoller?.stop(); mediaPoller = nil
        mediaArtworkTexture = nil; mediaPreviousArtworkTexture = nil  // F722: 마운트 재사용 시 이전 씬 아트워크 잔류 방지
        eventEngines = []
        hoverEngineOwners = []; hoverTargets = []; pendingInteractionGeometry.removeAll()
        pointerEngineOwners = []; pointerTargets = []; clickLatch.cancel()
        animEventTargets = []
        hasCursorMoveHook = false
        audioProvider?.stop(); audioProvider = nil; hasAudio = false; hasEffects = false
        if let view = mtkView {
            MainActor.assumeIsolated { view.removeFromSuperview() }
            mtkView = nil
        }
        layers = []; particleSystems = []; hasParticles = false
        particle3DAdditive = nil; particle3DTranslucent = nil; particle3DClock = 0  // 3D 파티클 상태 리셋(마운트 재사용)
        particle3DFogAdditive = nil; particle3DFogTranslucent = nil   // M(④)
        forwardLit = false; litPipeline = nil; spriteFramePipeline = nil  // 라이트/스프라이트 추출 상태 리셋(마운트 간 스테일 방지)
        textLayers = []; textShaderPipelines = nil; hasScriptedText = false; hasAnimations = false
        sceneScript?.localStorageStore?.flush()  // F810: 마운트 해제 시 디바운스 대기분 즉시 기록(드래그 위치 유실 방지)
        sceneScript = nil; sceneScriptImageLayerCount = 0; sceneUserPropertiesJSON = "{}"; variantProperties = [:]
        sceneScriptBaseDescriptors = []; liveLayerStates.removeAll()  // F743(S-35): 마운트 재사용 stale 방지
        scriptVisible.removeAll()
        scriptTextVisible.removeAll()
        scriptParticleVisible.removeAll()
        // 형제 dict 와 같은 이유(마운트 재사용 stale 방지) + 이쪽은 더 고약하다: 스크립트 **없는**
        // 파티클은 이 항목을 다시 쓰지 않으므로, 남아 있으면 다음 씬의 같은 인덱스가 영구 무방출로 굳는다.
        scriptParticleEmissionPaused.removeAll()
        loggedDrawFailureKeys.removeAll()
        puppetCascadePhase.removeAll(); puppetCascadeLastTime.removeAll()
        puppetFramePoses.removeAll()
        additivePipeline = nil; translucentPipeline = nil; refractParticlePipeline = nil; _passthroughPipelines = [:]
        refractParticlePipelineAdditive = nil   // C4-(iii)
        additiveNearestPipeline = nil; translucentNearestPipeline = nil  // 감사 V07: nearest 변형 해제
        blendPipeline = nil; composePipeline = nil          // 감사 V06: 해제 누락분(마운트 반복 시 GPU 리소스 누적 방지)
        pipelineNearest = nil; layerAdditiveNearestPipeline = nil  // 감사 V07: nearest 변형 해제(동일 근거)
        blendNearestPipeline = nil; composeNearestPipeline = nil; litNearestPipeline = nil
        effectVertexBuffer = nil; effectQuadInterleaved = nil  // 감사 V06: 해제 누락분(효과 풀스크린 쿼드 버퍼)
        customLayerQuadInterleaved = nil  // F1(flip①): 커스텀 2D 레이어 전용 쿼드 버퍼
        camera3D = nil; is3D = false; has3DScripts = false; scene3DFog = Scene3DFog(); scene3DEnvironment = nil  // F745
        ortho3DHybrid = false  // F721: 하이브리드 상태 리셋(마운트 재사용)
        scene3DLights = []; scene3DLightRuntimes = []; scene3DShaderLightSlots = [:]
        scene3DAmbient = .zero; scene3DSkylight = .zero
        scene3DLightConfig = nil   // 마운트 재사용 시 이전 씬 예산 잔류 방지(미저작 씬이 종전 폴백으로 복귀)
        nodes3D = []; meshRenderables = []; billboards = []; billboardDefs = []; cameraScripts = []
        text3DControllers = []
        eval3DOrder = []; draw3DOrder = []
        skinBuffersFrameMemo = nil   // 감사 V06: 스킨 버퍼 프레임 메모 해제(마운트 재사용 시 stale 본 버퍼 참조 방지)
        customSkinFrameMemo = nil    // H1: 커스텀 셰이더 CPU 프리스킨 메모도 같은 근거로 해제
        coverage3D = Scene3DCoverage()
        meshPipelineOver = nil; meshPipelineAdditive = nil
        meshPipelineSkin = nil; meshPipelineSkinAdditive = nil
        // 종전 누락(V06/V07 과 같은 종류의 반복): 메시 파이프라인 6종 + 레이어 굴절 파이프라인.
        meshPipelineNormal = nil; meshPipelineNormalAdditive = nil
        meshPipelineRefract = nil; meshPipelineRefractAdditive = nil
        meshPipelineReflect = nil; meshPipelineReflectAdditive = nil
        refractLayerPipeline = nil
        // 종전 누락: 패스 객체 2종(자체 파이프라인·중간 텍스처를 들고 있다 — hdrPost/ldrBloomPass 와 동급).
        volumetricLightPass = nil
        hdrBloomPyramidPass = nil
        shadowPipelineStaticOpaque = nil; shadowPipelineStaticCutout = nil
        shadowPipelineSkinOpaque = nil; shadowPipelineSkinCutout = nil
        pointShadowDepthState = nil; pointShadowAtlas = nil; pointShadowAtlasSlices = 0
        meshDepthStates.removeAll()
        // 풀·캐시는 releasePooledGPUTextures 하나로(texturePool/poolCheckout/reflectionSnapshotPool/
        // blendModeSnapshotTexture/depthTextures/trailAcc) — 함수 주석의 누락 재발 이력 참조.
        releasePooledGPUTextures()
        // S5-2: 위에서 layers/textLayers/meshRenderables/billboards 를 전부 비웠다 =
        // 살아 있는 UniqueFBOStore 가 하나도 없다. 장부도 같이 0 으로 돌린다(마운트 재사용 시
        // 스테일 누적으로 새 씬이 근거 없이 폴백되는 것을 막는다 — mount 는 teardown 을 먼저 부른다).
        uniqueFBOBytesInUse = 0
        sceneIsHDR = false
        hdrPost = nil
        sceneWantsLDRBloom = false
        ldrBloomParameters = .defaults
        ldrBloomPass = nil
        sceneWantsHDRBloom = false
        hdrBloomParameters = .defaults
        hdrBloomPass = nil
        premultipliedDisplayLayers.removeAll()   // DIRECTDRAW 체인 출력 플래그(프레임 상태) 해제
        pipeline = nil; layerAdditivePipeline = nil; layerPremultipliedPipeline = nil
        queue = nil; device = nil
    }
}

extension SceneRenderer: ClonePlaybackSynchronizing {
    @MainActor public func synchronizePlayback(with leader: WallpaperRenderer) {
        guard let leader = leader as? SceneRenderer, leader !== self,
              let cloneProjectID, leader.cloneProjectID == cloneProjectID,
              scenePausedAt == nil, leader.scenePausedAt == nil,
              drawGateOccludedSince == nil, leader.drawGateOccludedSince == nil,
              mtkView != nil, leader.mtkView != nil else { return }
        startTime = leader.startTime
        for layer in layers where layer.video?.isLive == true {
            let source = leader.layers.first { $0.uid == layer.uid }?.video
            VideoRenderer.alignPlayback(layer.video?.player, with: source?.player)
        }
    }
}
