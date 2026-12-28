import Foundation
import simd

// MARK: - 요소 타입

public enum Emitter: Equatable {
    /// 평면화 가능한 구 분포. dir = normalize(randUnit ⊙ directions); pos = origin + dir*rand(distMin,distMax).
    /// burst = 실물 "instantaneous"(버스트 개수, 0=연속 rate 방출). sign = 축별 방향 강제(+1/-1, 0=무클램프).
    case sphere(origin: Vec3, directions: Vec3, distanceMin: Float, distanceMax: Float,
                rate: Float, burst: Int, sign: Vec3)
    /// 박스 분포. 기본 pos.axis = origin.axis + rand(-distanceMax.axis, +distanceMax.axis).
    /// F620: 실물 speedmin/speedmax(초기속도)와 F627 distancemin(코너 쌍)은 케이스 시그니처 무회귀를
    /// 위해 def.emitterSpeed/def.boxDistanceMin 병렬 배열에 둔다(emitterAudio 와 동형).
    case box(origin: Vec3, distanceMax: Vec3, rate: Float, burst: Int)

    public var rate: Float {
        switch self {
        case let .sphere(_, _, _, _, r, _, _): return r
        case let .box(_, _, r, _): return r
        }
    }

    public var burst: Int {
        switch self {
        case let .sphere(_, _, _, _, _, b, _): return b
        case let .box(_, _, _, b): return b
        }
    }
}

/// `inherit*valuefromevent` 의 `input` 열거 — 부모 파티클 이벤트에서 **어떤 채널을 어떻게**
/// 가져올지 고른다. 이 저장소에서 직접 확인한 것:
///
/// - 키 이름은 `value` 가 아니라 **`input`** 이다(`lea rdx, 0x14048f74c "input"`
///   @0x1401cb09d 이니셜라이저 · @0x1401cf192 오퍼레이터). `"value"` 를 읽는 코드는 없다.
/// - 문자열→정수 매퍼는 0x1402611f0 이고 테이블은 **0x140484d90**(8바이트 포인터 배열)이다.
///   슬롯 0..13 이 아래 14값이고, 14번 `none` · 15번 `sine` 부터는 **다른 열거**(파형)다.
/// - 주입 기본값이 두 원소에서 **서로 다르다**: 이니셜라이저는 `[0x140484d90]` = 슬롯 0 =
///   `setcolor`(주입기 0x1401bc980), 오퍼레이터는 `[0x140484db0]` = 슬롯 4 =
///   `setcoloropacity`(주입기 0x1401c0080). 동봉 자산 2건이 둘 다 `input` 을 생략하므로
///   **이 기본값이 곧 실효값**이다.
///
/// 인식 실패는 매퍼가 15를 돌려주고 핸들러의 `cmp eax,0xd / ja` 에 걸려 그 원소가 통째로
/// no-op 이 된다 — 그래서 `init?` 이 `nil` 을 내고 호출부가 원소별 주입 기본을 적용한다.
public enum EventValueInput: Int, Equatable {
    case setColor = 0, multiplyColor, setOpacity, multiplyOpacity
    case setColorOpacity, multiplyColorOpacity
    case setVelocity, addVelocity, setSize, multiplySize
    case setRotation, addRotation, setAngularVelocity, addAngularVelocity

    /// WE 표기(소문자) → 열거. 키 부재이거나 미인식이면 `nil`(호출부가 원소별 주입 기본을 쓴다).
    public init?(weName: String?) {
        switch weName?.lowercased() {
        case "setcolor": self = .setColor
        case "multiplycolor": self = .multiplyColor
        case "setopacity": self = .setOpacity
        case "multiplyopacity": self = .multiplyOpacity
        case "setcoloropacity": self = .setColorOpacity
        case "multiplycoloropacity": self = .multiplyColorOpacity
        case "setvelocity": self = .setVelocity
        case "addvelocity": self = .addVelocity
        case "setsize": self = .setSize
        case "multiplysize": self = .multiplySize
        case "setrotation": self = .setRotation
        case "addrotation": self = .addRotation
        case "setangularvelocity": self = .setAngularVelocity
        case "addangularvelocity": self = .addAngularVelocity
        default: return nil
        }
    }
}

public enum Initializer: Equatable {
    case lifetimeRandom(min: Float, max: Float, exponent: Float = 1)
    case sizeRandom(min: Float, max: Float, exponent: Float = 1)
    /// 0..255. [보존/추측] 한 t 로 min↔max 색 라인을 보간; WE RGB 축별 draw 반증 시 color만 재검토.
    case colorRandom(min: Vec3, max: Vec3, exponent: Float = 1)
    case alphaRandom(min: Float, max: Float, exponent: Float)
    /// [보존/추측] 방향/회전 스프레드 보존을 위해 성분별 독립 t를 사용한다.
    case velocityRandom(min: Vec3, max: Vec3, exponent: Float = 1)
    case rotationRandom(min: Vec3, max: Vec3, exponent: Float = 1)          // radians
    case angularVelocityRandom(min: Vec3, max: Vec3, exponent: Float = 1)   // radians/s
    case turbulentVelocityRandom(speedMin: Float, speedMax: Float, scale: Float, offset: Float)
    /// 실물 `colorlist`. `colors` 는 0..1(실물 "r g b" 문자열 목록) — 균등 랜덤 선택.
    ///
    /// **[2026-08-21 귀속 정정] `huenoise`/`saturationnoise`/`valuenoise` 는 `hsvcolorrandom` 이
    /// 아니라 이 원소의 키다.** 종전에는 셋을 `hsvColorRandom` 에 달아 두고 hsv 브랜치에서 읽었는데,
    /// 실물은 정반대다. 이 저장소에서 세 갈래로 확인했다:
    ///   ① 세 문자열의 `lea` 참조가 **각각 3건뿐**이고(0x14048f5c0 / 0x14048f5d0 / 0x14048f5e0),
    ///      그중 둘은 주입기(0x1401ba823·0x1401ba846 계열), 나머지 하나가 리더다.
    ///   ② 그 리더 셋(`huenoise`@0x1401c7e1e · `saturationnoise`@0x1401c7e5d ·
    ///      `valuenoise`@0x1401c7e92)이 전부 게이트 `stricmp` vs `"colorlist"`(0x1401c7b56)와
    ///      다음 게이트 `"alpharandom"`(0x1401c7f37) **사이**에 있다. 같은 블록의 첫 키가 `colors`
    ///      (0x1401c7b96)이고, 저장은 `[init+0x24]`(0x1401c7e64) · `[init+0x28]`(0x1401c7e99) ·
    ///      `[init+0x2c]`(0x1401c7ec7) 이다.
    ///   ③ `hsvcolorrandom` 브랜치(게이트 0x1401c783a)가 읽는 키는 `huemin`(0x1401c7872) ·
    ///      `huemax`(0x1401c78a2) · `saturationmin`(0x1401c78d6) · `saturationmax`(0x1401c7909) ·
    ///      `valuemin`(0x1401c793d) · `valuemax`(0x1401c7971) · `huesteps`(0x1401c79a5) **일곱뿐**이고
    ///      노이즈 세 문자열의 `lea` 가 하나도 없다.
    /// 부재 기본은 셋 다 **0**(실수 태그 3, `xor esi,esi`@0x1401ba762 → `mov [rax], rsi`
    /// @0x1401ba865·0x1401ba911·0x1401ba9b9; 게이트 `find`@0x1401ba82a 계열).
    /// 동봉 도달 0건 — 그래서 종전 오귀속이 관측으로는 드러나지 않았다.
    ///
    /// **파스·보존 전용**(시뮬 미배선 — 색 목록 선택에 어떻게 섞이는지는 미측정).
    case colorList(colors: [Vec3],
                   hueNoise: Float = 0, satNoise: Float = 0, valNoise: Float = 0)
    /// S5④: HSV 공간 색 랜덤(magic_color_sparkle 등 프리셋 — 실물 예제 huemin/huemax/saturationmin/max/
    /// valuemin/max, 전부 0..1 스케일). 종전 case 이름 불인식 → 전 initializer drop(무색 랜덤 = 백색 고정).
    ///
    /// **[정정 2026-08-21] 이 자리에 있던 두 서술이 둘 다 반증됐다.** 종전 주석은 (a) h/s/v 가
    /// "채널별 독립 t" 이고 (b) `huesteps` 는 "미구현 — 연속 hue 랜덤으로 근사" 라고 적었는데,
    /// 실물 핸들러(0x14023b74a)를 명령 단위로 옮겨 보니 **hue 는 언제나 이산**이고 연속 hue
    /// 경로가 아예 없다. `huesteps` 는 구현됐고(`ParticleSimulator` 의 `.hsvColorRandom` 분기 ①),
    /// sat/value 만 평범한 선형 range 2드로다(②). `huesteps` 를 안 적은 씬은 실물에서 **단일 색**이
    /// 된다 — 동봉 도달 5건 중 3건(magic_color_sparkle 등)이 그 경우다.
    case hsvColorRandom(hueMin: Float, hueMax: Float, satMin: Float, satMax: Float, valMin: Float, valMax: Float,
                        hueSteps: Int = 0)
    // hueSteps = 실물키 huesteps(@0x48f570, 리더 0x1401c79a5 — 코퍼스 실측 6/12, 이산 색상환 스텝 수).
    // **[2026-08-21] hueNoise/satNoise/valNoise 를 여기서 걷어냈다** — 그 셋은 `colorlist` 의 키다
    // (근거는 `colorList` 주석). hsv 브랜치(게이트 0x1401c783a)는 그 문자열을 `lea` 하지도 않는다.
    /// `mapsequencearoundcontrolpoint`(opid 13) / `mapsequencebetweencontrolpoints`(opid 14).
    ///
    /// **[확정, 2026-08-21 전면 정정] 이 둘은 스프라이트시트 프레임 선택이 아니라 *위치*
    /// 이니셜라이저다.** 종전 주석("스프라이트시트 프레임 선택(스폰 시 확정)")은 근거가 없었다.
    /// 이 저장소에서 직접 다시 떠서 확인한 것:
    ///   · 이니셜라이저 점프테이블 `0x14023fa78` 의 13번 = `0x14023c4cf`(around),
    ///     14번 = `0x14023ca93`(between). 할당기 썽크가 opcode 를 찍는다 —
    ///     `0x1401d88f0`(`mov byte [rdx],0xd`, 레코드 `0x5c`) / `0x1401d8930`(`0xe`, `0x38`).
    ///   · 두 핸들러가 만지는 SoA 슬롯을 **전수로** 뽑으면
    ///     around  : `+0x2b0/+0x2b8/+0x2c0`(위치) · `+0x2c8/+0x2d0/+0x2d8`(속도) · `+0x400`(CP)
    ///     between : 위 여섯 + `+0x278`(기준 size, `0x14023cd7f`) · `+0x20`(시스템 flags 판독)
    ///     뿐이고, **스프라이트 시퀀스 슬롯 `+0x268` 은 어느 쪽도 한 번도 참조하지 않는다**
    ///     (`[rdi + 0x268]` 매치 0건).
    ///   · `+0x268` 이 시퀀스 슬롯인 근거는 이니셜라이저 프롤로그다 —
    ///     `cmp [rdi+0x48], r13d`(`0x14023b4e9`)가 같으면 `[rdi+0x268]` 에 0 을 쓰고
    ///     (`0x14023b4ef`–`0x14023b4f6`), 아니면 파티클 난수 `[rdi+0x338]` 값을 옮겨 담는다
    ///     (`0x14023b4fc`–`0x14023b50e`). `remapinitialvalue` 의 출력 arm `0x14023ce8b` 도 여기 쓴다.
    /// 실물 between 의 산식 전문은 `docs/re/particle-control-points.md` §5.2 —
    /// `CP[start]→CP[end]` 선분 위 매개변수 자리로 파티클을 **옮기고**, 축 수직 성분은 보존하며,
    /// 레코드에 남는 누산기 `t` 가 스폰마다 `1/(count−1)` 씩 전진한다(파티클 위치에서 유도하는
    /// 값이 아니다). `count` 는 시트 프레임 수가 아니라 **시퀀스 스텝 수**다.
    ///
    /// **[2026-08-21 해소 — 걷어냈다] Waple 시뮬의 `p.frame = t·count`(`ParticleSimulator`
    /// `case .mapSequence`)는 실물에 대응이 없었다.** 걷어내도 **그림이 바뀌지 않는다는 것**까지
    /// 코퍼스로 확인했다 — 동봉·설치 두 코퍼스에서 `mapsequence*` 를 선언한 파티클은
    /// 각각 **17파일 / 19선언**이고, 그 머티리얼이 가리키는 텍스처는 다섯 종
    /// (`particle/halo`, `particle/halo_2`, `particle/beam/beam_0`, `particle/beam/beam_2`,
    /// `particle/misc/star_0`)뿐인데 **다섯 다 `.tex` 에 TEXS 섹션이 없다**. 렌더러의 시트 분기는
    /// `if !sys.frames.isEmpty` 안에 있고 `frames` 는 TEXS 에서만 온다
    /// (`SceneRendererResources.resolveTextureWithFrames`) — 즉 `p.frame >= 0` 분기
    /// (`SceneRendererFrameEncoder.swift:123`/`:264`, `SceneRenderer3D.swift:2367`)는 이 19건에서
    /// **애초에 도달하지 않는다**. `animationmode` 도 19건 전부 부재라 `randomframe` 경로와도
    /// 겹치지 않는다.
    /// **[2026-08-21 재측정 — 도달 0 을 다시 확인했다]** 위 판정을 관용 파서로 다시 셌다:
    /// 동봉 `.json` 1,698 중 `initializer[].name` 이 `mapsequence*` 인 파티클 **17파일 / 19선언**
    /// (between 12 · around 7), 설치본 2,143 중에서도 **똑같이 17 / 19**. 그 머티리얼 8종이
    /// 가리키는 텍스처는 위 다섯 종뿐이고, `measure_tex_deep.parse_tex` 로 열면 다섯 다
    /// `texs = None` 이다. **양성 대조**로 같은 트리의 `.tex` 311개 중 **52개는 TEXS 를 갖고 있다**
    /// (`particle/fire/fire1..3` `TEXS0002`, `particle/shape/*_sheet` `TEXS0003` 등) — 즉 탐지가
    /// 도는데 이 다섯만 없는 것이다. 그리고 19선언 전부 `animationmode: null` 이다.
    /// → **`p.frame >= 0` 분기를 실제로 지나는 mapsequence 자산은 0건이다.**
    ///
    /// **[2026-08-21 삭제 근거 — x86 을 다시 떴다]** 위 도달 논증은 "지워도 안전하다" 만 말한다.
    /// "왜 틀렸나" 는 이니셜라이저 VM(`0x14023b340`–`0x14023fbbc`) 쪽이다:
    ///   · 점프테이블 `0x14023fa78`(진입 `movzx eax,[r14]` `0x14023b5c0` → `jmp rax` `0x14023b5d3`)
    ///     에서 opid 13 암 = `0x14023c4cf`, opid 14 암 = `0x14023ca93`, opid 15 암 = `0x14023ce53`.
    ///   · 두 mapsequence 암이 만지는 SoA 슬롯 전수: 위치 `+0x2b0/+0x2b8/+0x2c0` ·
    ///     속도 `+0x2c8/+0x2d0/+0x2d8` · CP 배열 `+0x400`(+ between 만 `+0x278`·`+0x20`).
    ///     **시퀀스 슬롯 `+0x268` 은 0회.**
    ///   · VM 전체에서 `+0x268` 을 건드리는 자리는 셋뿐 — 스폰 프롤로그 둘
    ///     (`0x14023b4ef` 가 0, `0x14023b503` 가 난수 배열 `[rdi+0x338]` 복사; 게이트
    ///     `cmp [rdi+0x48], r13d` `0x14023b4e9`)과 **다른 암** opid 17(`0x14023ce8b`, 읽기 전용).
    ///     곧 시퀀스 인덱스는 **스폰 때 `animationmode` 하나로 확정**되고 그 뒤 이니셜라이저가
    ///     고치지 않는다.
    ///   · 그리고 시트 전진의 형태 자체가 `t·count` 같은 연속값이 아니다 — 이미지 경로는 씬
    ///     프레임 카운터로 프레임당 1회 게이트된 **정수 전진**, 파티클 경로는 셰이더의
    ///     `floor(lifetime·numFrames)` 다(`docs/re/sprite-occlusion.md` §10.2 · §10.4.3).
    /// 짝 테스트 셋(`Tests/WapleCoreTests/TexFramesAndMapSequenceTests.swift` 의
    /// `testMapSequenceBetween_projectsOntoSegment` / `…_clampsOutsideSegment` /
    /// `testMapSequenceAround_angleToSequence`)은 같은 커밋에서 "시퀀스 슬롯을 만지지 않는다" 를
    /// 단언하는 쪽으로 뒤집었다.
    ///
    /// **[2026-08-31] 두 위치 산식을 모두 시뮬레이터에 배선했다.**
    ///   · 산술 — `MapSequenceBetweenSolver` / `MapSequenceAroundSolver`가 실물 핸들러
    ///     `0x14023ca93`–`0x14023ce53` / `0x14023c4cf`–`0x14023ca93`를 옮겼고, 오라클로 잠겨 있다
    ///     (`Tests/WapleCoreTests/ParticleMapSequenceOracleTests.swift`).
    ///   · 페이로드 — `MapSequenceBetweenSpec` / `MapSequenceAroundSpec` 이 파스한다
    ///     (`def.mapSequenceBetween` / `def.mapSequenceAround`, 선언당 하나).
    ///   · 위치 대입은 **화면을 실제로 바꾼다** — 동봉 `between` 12선언 중 `flags & 4`(크기 축소)가
    ///     선 것이 **8선언**이고(`flags` 저작 분포 4×2 · 7×3 · 3×1 · 15×2 · 23×1 · 19×1),
    ///     `flags & 1`(수직 성분 수렴)은 **10선언**이다. around도 설치 에셋 7파일에 도달하며,
    ///     CP 회전 기저·원 궤도·접선/반경/축 속도·z→x→y 난수 소비와 선언 상태를 함께 배선했다.
    ///   · 케이스 시그니처는 **흔들지 않았다** — 페이로드는 def 배열에 있으므로
    ///     `SceneRendererResources.swift` 의 `if case .mapSequence(_, true, _)` 패턴은 그대로 산다.
    ///     이니셜라이저 인스턴스별 solver 슬롯이 `t`/`step`을 다음 스폰까지 보존한다.
    ///     `p.frame` 대입 제거도 위에서 끝냈다.
    ///
    /// 실물 `arcamount` 는 이 케이스가 아니라 **def 레벨 `mapSequenceArcAmount`** 에 싣는다
    /// (`mapSequenceAxis` 와 같은 관례 — 시뮬레이터의 `case .mapSequence` 패턴과
    /// `SceneRendererResources` 의 `if case .mapSequence(_, true, _)` 를 흔들지 않기 위해서다).
    /// **[2026-08-21 실측]** `mapsequencebetweencontrolpoints`
    /// **전용** 키다 — 주입기가 갈린다:
    ///   between  : `0x1401bc080`–`0x1401bc470` — `count`·`bounds`·`limitbehavior`·
    ///              `controlpointstart`·`controlpointend`·`flags`·**`arcamount`**·`arcdirection`·
    ///              `sizereductionamount`. `arcamount` 는 `H_FLOAT`(0x1401d7d30) 호출 @0x1401bc3dd,
    ///              키 `lea`@0x1401bc3d3, 기본 상수 **0.3**(`movss` @0x1401bc3cb ← 0x140492694).
    ///   around   : `0x1401bbc90`–`0x1401bc080` — `count`·`bounds`·`speedmin`·`speedmax`·`axis`·
    ///              `limitbehavior`·`controlpoint`·`flags`. **`arcamount` 가 없다.**
    /// 소비도 between 분기에만 있다 — 게이트 `stricmp` vs `"mapsequencebetweencontrolpoints"`
    /// (0x1401ca1e1, 문자열 0x14048fe20) → 바인더 호출 0x1401ca214 → 리더 `lea`@0x1401ca482 →
    /// `asFloat`(0x1401ca4b0) → `movss [init+0x20]`(0x1401ca4bc).
    /// 형제 `arcdirection` 은 바로 다음 `[init+0x24..0x2c]`.
    ///
    /// 동봉 도달 6건(파일 6) — 전건 `initializer[].name == "mapsequencebetweencontrolpoints"`
    /// (thunderbolt/thunderbolt_beam_child 각 0.1 ×4, dischargearc 0.44 ×2).
    /// around 분기는 이 키를 실을 수 없으므로 파스도 하지 않는다(0.3 이 아니라 **부재**를 뜻하는
    /// nil 로 남긴다 — 유령 기본값을 만들지 않기 위해서다).
    /// 두 분기 모두 선언별 시뮬 소비다. 시퀀스 프레임 슬롯은 어느 쪽도 건드리지 않는다.
    case mapSequence(count: Float, mirror: Bool, between: Bool)
    /// `positionoffsetrandom` — 이름과 달리 **균일난수 오프셋이 아니라 fBm 노이즈 변위**다.
    /// 로케일도 그렇게 적는다: "Offsets the position of the particle with fractal brownian motion."
    ///
    /// **[2026-08-20 전면 정정]** 종전 시그니처는 `offsetmin`/`offsetmax` 였는데 그 둘은 이 원소의
    /// 키가 **아니다** — `layerimage` **이미터**의 키다. 이 저장소에서 직접 확인했다:
    /// 두 문자열(0x14048f580 / 0x14048f598)을 참조하는 `lea` 는 각각 두 곳뿐이고
    /// (0x1401b9bdf·0x1401c6ba7 / 0x1401b9bf9·0x1401c6cde), 그 중 파서 쪽은 게이트
    /// `stricmp` vs `"layerimage"`(0x1401c6ae4) 바로 뒤 `speedmin`/`speedmax` 와 같은 블록에 있다.
    /// `positionoffsetrandom` 브랜치(게이트 0x1401c9041)에는 그 `lea` 가 하나도 없다.
    /// 그래서 종전 파스는 **동봉 5건 전건에서 nil** 이었고(키가 없으니), 오프셋 0 을 내면서
    /// 파티클당 RNG 를 3번 낭비했다.
    ///
    /// 실제 키는 여섯이고 파스 순서도 이렇다(전부 게이트 뒤 브랜치에서 확인):
    ///   `scale`      0x1401c9079   asFloat, 부재 0        (공간 주파수)
    ///   `distance`   0x1401c90a9   asFloat, 부재 0        (변위 크기)
    ///   `timescale`  0x1401c90de   asFloat, 부재 0        (시간 진행 속도)
    ///   `directions` 0x1401c9113   "x y z", 주입 기본      (축별 게이트/배수)
    ///   `sign`       0x1401c9230   "x y z", 주입 기본 "0 0 0"
    ///   `octaves`    0x1401c9349   asInt,   부재 0 → [1,8] 클램프
    ///
    /// `directions` 기본값은 씬 플래그로 갈린다 — 주입기 0x1401bb660 이 `cmovne` 로
    /// `"1 1 0"`(플래그≠0) / `"1 1 1"`(플래그=0) 을 고른다(0x1401bb672–0x1401bb684).
    /// **같은 플래그를 쓰는 `distancemax` 주입기**(0x1401b944f: `je` → 1.0, 그 외 → 256.0)와
    /// 대조하면 **플래그≠0 = 직교(ortho)** 다. Waple 은 다른 자리에서도 일관되게 직교 분기를
    /// 택하므로(그쪽 256) 여기서도 `"1 1 0"` 을 쓴다. 동봉 5건이 전부 이 키를 생략하므로
    /// 이 선택이 곧 실효값이다.
    ///
    /// **RNG 드로 0.** 핸들러 0x14023c09a–0x14023c3a1 전 구간에 난수 호출(0x1401f87a0)이 없다 —
    /// 호출은 노이즈 3회(0x14027b170)와 abs 2회(0x1401e2880)뿐이다. 변위는 위치·시간의 결정론적
    /// 함수다. 종전 3드로를 걷어냈으므로 **이 원소를 쓰는 시스템의 난수열이 이동한다**(동봉 5건).
    case positionOffsetRandom(directions: Vec3, sign: Vec3, scale: Float,
                              distance: Float, timescale: Float, octaves: Int)
    /// 파스·보존 전용(이벤트 시스템 연동 보류 — 시뮬레이터 무시, RNG 드로 0).
    /// 실물 inheritcontrolpointvelocity. 주입기 0x1401bad80..0x1401bb00e, 게이트 `stricmp`@0x1401c8586,
    /// 이니셜라이저 VM opcode 8 → 핸들러 0x14023bc32(오퍼레이터 VM 과 **다른** 인터프리터
    /// 0x14023b340, 점프테이블 0x14023fa78, 스폰 시 1회 실행).
    ///
    /// **[2026-08-20 키 정정]** `scale` 은 이 원소의 키가 **아니다** — 주입기에도 핸들러에도
    /// "scale" 문자열 참조가 없다(유령 필드였다). 실물 키는 `min`(0.1, movabs 0x3fb99999a0000000
    /// @0x1401bade5) · `max`(0.2, 0x3fc99999a0000000 @0x1401baea3) · `controlpoint`(0)뿐이고,
    /// 파스가 `min` 과 **`max − min`** 을 각각 레코드 +0x04/+0x08 에 저장한다(0x1401c865d `subss`).
    ///
    /// 의미: **CP 속도 벡터에 곱하는 균일 난수 스칼라 배율의 범위**(3성분 공통).
    ///   `v = (CP.pos − CP.prevPos) / [ctx+0x150]` ; `s = min + U[0,1)·(max − min)` ; `vel += M₃ₓ₃·(s·v)`
    /// RNG 는 **드로 1회**(0x14023bd06 → 0x1401f87a0, `(r>>8)/2^24`) — 구현하면 이후 이니셜라이저의
    /// RNG 시퀀스가 밀리므로 시뮬 착지는 별도 라운드로 미룬다. `controlpoint` 클램프는 없다
    /// (대신 CP 배열 크기를 인덱스에 맞춰 키운다 — controlpointattract 의 `>=7u → 7` 과 다르다).
    case inheritControlPointVelocity(controlPoint: Int, min: Float, max: Float)
    /// 파스·보존 전용(이벤트 값 채널 미구현). 실물 **`inheritinitialvaluefromevent`** —
    /// 이니셜라이저다. 형제 `inheritvaluefromevent` 는 **오퍼레이터**이므로 `ParticleOperator`
    /// 쪽에 있다(종전에는 둘을 여기 한 케이스로 뭉쳐 놓아, WE 가 절대 내보내지 않는 JSON 모양을
    /// 파스하고 있었다). 섹션 근거는 세 갈래가 일치한다:
    ///   ① 자산 실측 — 동봉/설치본 각 1건이 정확히 `initializer[]` vs `operator[]` 에 있다
    ///   ② 로케일 키 — `ui_editor_particle_element_initializer_…` vs `…_operator_…`
    ///   ③ x86 — 이니셜라이저 게이트 `stricmp`@0x1401cb069, 오퍼레이터 게이트 @0x1401cf157
    /// 주입 기본은 `setcolor`(0x1401bc980 → 테이블 슬롯 0). 실물 도달 1건은 `input` 을 생략한다.
    case inheritInitialValueFromEvent(input: EventValueInput)
    /// 파스·보존 전용(이벤트 시스템 연동 보류). 실물 remapinitialvalue — 출력 구간
    /// (`outputrangemin`/`outputrangemax`)은 아래 2026-08-25 정정대로 실물 키로 읽고,
    /// transform·CP 넷 등 나머지 키는 여전히 미파스 보존이다.
    ///
    /// **[2026-08-21] `inputrangemin`/`inputrangemax` 를 실었다.** 이니셜라이저 주입기
    /// `0x1401bc4b0`–`0x1401bc980` 이 오퍼레이터판(`0x1401bfbb0`)과 **바이트 구조까지 같고**
    /// 부재 기본도 같다(min 0 @0x1401bc58c · max 1 @0x1401bc676). 리더는
    /// `inputrangemin`@0x1401ca89d → `[init+0x18..0x20]`, `inputrangemax`@0x1401ca9eb →
    /// `[init+0x24..0x2c]` 로 vec3-또는-스칼라를 담는다. 자세한 유도는 `RemapSpec.inMin` 주석.
    /// 동봉 도달: `inputrangemax` 3건(thunderbolt_beam_child ×2 = 50, remapinitialvalue 프리뷰 = 300),
    /// `inputrangemin` 0건.
    ///
    /// **반증 메모 — `min`/`max` 는 이 원소의 키가 아니다.** `remapinitialvalue` 분기는
    /// 게이트 `stricmp`(`lea rdx,"remapinitialvalue"` @`0x1401ca6cd`, 미일치 시
    /// `jne 0x1401cb057` @`0x1401ca6db`)부터 그 미일치 목적지까지, 곧
    /// **`0x1401ca6cd`–`0x1401cb057`** 이다. 그 안의 키 `lea` 는 **전수 17개**다:
    /// `operation`(`0x1401ca70c`) · `input`(`0x1401ca744`) · `output`(`0x1401ca77e`) ·
    /// `inputcomponent`(`0x1401ca7b9`) · `outputcomponent`(`0x1401ca7f4`) ·
    /// `transformfunction`(`0x1401ca82f`) · `flags`(`0x1401ca86a`) ·
    /// `inputrangemin`(`0x1401ca89d`) · `inputrangemax`(`0x1401ca9eb`) ·
    /// `outputrangemin`(`0x1401cab52`) · `outputrangemax`(`0x1401cacab`) ·
    /// `inputcontrolpoint0`(`0x1401cae52`) · `outputcontrolpoint0`(`0x1401cae82`) ·
    /// `inputcontrolpoint1`(`0x1401caf0a`) · `outputcontrolpoint1`(`0x1401caf3a`) ·
    /// `transforminputscale`(`0x1401cafe5`) · `transformoctaves`(`0x1401cb015`).
    /// **`"min"`/`"max"` 를 `lea` 하는 명령이 하나도 없다.**
    ///
    /// > **2026-08-21 정정** — 종전 이 문단은 구간을 `0x1401ca6f0`–`0x1401cad60` 으로 적었다.  [VA-정정]
    /// > 그 시작은 **명령 경계가 아니다**(`0x1401ca6ef` 의 `xor ecx, ecx` 한복판 +1).
    /// > 그리고 끝 `0x1401cad60` 이 너무 일러 **키 목록이 11개에서 잘려 있었다** —
    /// > CP 넷과 `transforminputscale`·`transformoctaves` 여섯이 그 뒤에 있다.
    /// > 판정(= `min`/`max` 가 유령 키다)은 구간을 넓혀도 그대로다.
    ///
    /// > **[2026-08-25 정정 — 유령 키 `min`/`max` 를 갈아냈다.]** 종전 이 케이스는
    /// > `min:`/`max:` 로 `"min"`/`"max"` 를 읽었는데 그 둘은 위 반증 메모대로 유령 키라,
    /// > **동봉 도달 3건 전건이 nil** 이었다(프리뷰 1 · thunderbolt_beam_child ×2).
    /// > 실물 키는 `outputrangemin`/`outputrangemax` 다. x86 lea 전수 판정을 문자열 수준에서
    /// > 독립 재검증했다(`Waple-wallpaper-source/binaries` 전 바이너리 바이트 검색,
    /// > ASCII·UTF-16LE 양쪽, stdlib 파이썬):
    /// >   · `outputrangemin`/`outputrangemax` 는 파서를 가진 네 바이너리에서 각각 **정확히
    /// >     1회** 히트한다 — wallpaper32.exe 0x3dc960/0x3dc92c · wallpaper64.exe
    /// >     0x48e710/0x48e688 · wallpaper64_rich.exe 는 wallpaper64 와 **같은 오프셋**(Rich 헤더
    /// >     주입 +0xD0 는 .rdata 배치를 안 옮긴다) · wallpaperui.exe 0xad27c8/0xad2800.
    /// >     그 자리는 리더가 읽는 키들이 한 덩어리로 박힌 .rdata 군이다 — wallpaper64.exe 기준:
    /// >     operation@0x48e610 · input@0x48e61c · output@0x48e624 · inputcomponent@0x48e630 ·
    /// >     outputrangemax@0x48e688 · inputcontrolpoint0@0x48e698 · outputcontrolpoint0@0x48e6c8 ·
    /// >     outputcomponent@0x48e6e0 · inputrangemin@0x48e6f0 · inputrangemax@0x48e700 ·
    /// >     **outputrangemin@0x48e710** · blendinstart/end·blendoutstart/end@0x48e720–0x48e750 ·
    /// >     transformfunction@0x48e778 · transforminputscale@0x48e790 · transformoctaves@0x48e7a8.
    /// >   · 독립 토큰 `"min"`/`"max"`(널 종결)는 각 파일에 **한 쌍씩**밖에 없고 전부 이 군 밖이다 —
    /// >     wallpaper64.exe 0x4879c0/0x4879c4(remapinitialvalue@0x48ed10 에서 약 29KB 떨어진 별개
    /// >     군), wallpaper32.exe 0x3d6b6c/0x3d6b68, wallpaperui.exe 0xad2564/0xad2584(offsetmin/
    /// >     offsetmax·huemin/max 사이의 이니셜라이저 기본값 군 — `lifetimerandom` 류의 진짜
    /// >     min/max 다).
    /// >   · scenescript64.dll · webwallpaper64.exe 는 remapinitialvalue/outputrange*/initialvalue
    /// >     전부 **0회** — 파티클 키 테이블은 주 실행파일(+UI 사본)에만 있다.
    /// >   · UTF-16LE 히트는 전 바이너리 0회 — 키는 전부 ASCII다.
    ///
    /// `nil` = **키 부재**다. 오퍼레이터판 `RemapSpec`(outMin/outMax, 부재 기본 0/1 —
    /// `RemapOperation.swift` 의 0x1401bfe64·0x1401bff52)과 달리 여기선 부재 기본을 심지 않는데,
    /// 오퍼레이터 쪽 기본은 실측됐지만 **이니셜라이저 주입기의 outputrange* 부재 기본 VA 는 아직
    /// 못 따왔다**(inputrange* 만 0x1401bc58c/0x1401bc676 가 실측돼 있다). 소비를 붙일 때 먼저
    /// 측정하고 심을 것 — 지금은 보존이 계약이다.
    case remapInitialValue(output: String?, outputMin: Vec3?, outputMax: Vec3?,
                           inputMin: Vec3 = Vec3(x: 0, y: 0, z: 0),
                           inputMax: Vec3 = Vec3(x: 1, y: 1, z: 1))
}

/// 시퀀스 인덱스(스폰 시 0..count) → 시트 프레임 인덱스. mirror=핑퐁(주기 2N-2), 아니면 순환.
public func sheetFrameIndex(sequence: Float, frameCount: Int, mirror: Bool) -> Int {
    guard frameCount > 0, sequence.isFinite else { return 0 }
    let rounded = sequence.rounded(.down)
    let s = rounded <= 0 ? 0 : (rounded >= Float(Int.max) ? Int.max : Int(rounded))
    guard frameCount > 1 else { return 0 }
    if mirror {
        let period = 2 * frameCount - 2
        let m = s % period
        return m < frameCount ? m : period - m
    }
    return s % frameCount
}

/// vortex_v2 ring 키. **[2026-08-20 주소 정정]** 종전 주석의 `@0x48e8a8–0x48e8e0` 은 틀렸다 —
/// 그 자리는 `fogstartdensity`/`camerafade` 류의 카메라·포그 키다. 실측 RVA 는
/// ringradius 0x48faa8 · ringpulldistance 0x48fab8 · ringpullforce 0x48fad0 · ringwidth 0x48fae0.
/// (같은 주석 블록의 다른 주소들도 같은 폭으로 어긋나 있었다 — 아래 `case vortex` 참조.)
///
/// **WE 는 이 네 키를 vortex_v2 에서 무조건 주입한다** — 직교/원근 두 분기 어디로 가든 주입은
/// 일어나고 값만 갈린다(0x1401bf632 `test sil,sil` → ortho 300/50/10/50, 원근 1.0/0.25/0.05/0.2).
/// 따라서 "키가 하나도 없으면 링이 없다"는 상태는 WE 에 대응물이 없다.
///
/// 다만 **힘의 형태는 아직 측정된 것이 아니다.** 아래 [추정] 은 유지한다: 회전면 반경 dist 가
/// 링 대역(|dist−radius| ≤ width/2) 밖이고 pullDistance 이내이면 링 원주를 향한 반경 방향
/// 인력(pullForce)을 가한다. 상수는 실측이고 수식은 추정이라는 뜻이다 — 둘을 섞어 읽지 마라.
public struct VortexRing: Equatable {
    public let radius: Float
    public let pullDistance: Float
    public let pullForce: Float
    public let width: Float
    public init(radius: Float, pullDistance: Float, pullForce: Float, width: Float) {
        self.radius = radius; self.pullDistance = pullDistance
        self.pullForce = pullForce; self.width = width
    }
}

/// 충돌 오퍼레이터 6종의 형상 이름. **형상 파라미터는 아직 안 읽는다** — 아래
/// `CollisionOperator` 주석의 "미파스" 목록 참조.
///
/// 게이트는 전부 `stricmp`(0x1402c10d0) 이고 파서 함수 `0x1401cc605`–`0x1401cfe16` 안에 있다:
///   `collisionplane`  @0x1401cf1f8 · `collisionsphere` @0x1401cf410 · `collisionbox`   @0x1401cf655
///   `collisionbounds` @0x1401cf6de · `collisionquad`   @0x1401cf737 · `collisionmodel` @0x1401cfd9f
/// 여섯 분기 전부가 공통 리더 `0x1401c03f0` 을 부른다
/// (0x1401cf239 · 0x1401cf451 · 0x1401cf692 · 0x1401cf71b · 0x1401cf77a · 0x1401cfde0).
public enum CollisionShape: String, Equatable {
    case plane, sphere, box, bounds, quad, model
}

/// `operator[].collisionbehavior` — 충돌 뒤 파티클을 어떻게 할지.
///
/// 리더 `0x1401c03f0` 이 `asString` 후 길이+`memcmp`(0x140420ff0)로 갈라 `[op+0x10]` 에 정수를 쓴다:
///   `"slide"`(len 5, @0x14048fb04)  → **1**  (0x1401c0485)
///   `"stop"` (len 4, @0x140473b34)  → **2**  (0x1401c04b4)
///   `"delete"`(len 6, @0x14048fb0c) → **3**  (0x1401c04e3)
///   그 외(= `"bounce"` 포함)        → **0**  (0x1401c04ec)
/// 주입 기본은 문자열 **`"bounce"`**(@0x14048fb50, 길이 6 — `mov dword [rsi+4], eax` @0x1401c01c8 +
/// `mov word [rsi+8], ax` @0x1401c01d5 로 6바이트를 복사; 게이트 `find`@0x1401c017f, 주입
/// 블록 0x1401c018d–0x1401c024e). 즉 **부재 = bounce = 0** 이고, 인식 못 한 문자열도 0 으로 접힌다.
public enum CollisionBehavior: Int, Equatable {
    case bounce = 0, slide = 1, stop = 2, delete = 3
    /// 원본 매퍼와 동일한 접기 — 인식 실패는 `bounce`(0)다.
    public init(weName: String?) {
        switch weName {
        case "slide": self = .slide
        case "stop": self = .stop
        case "delete": self = .delete
        default: self = .bounce
        }
    }
}

public enum ParticleOperator: Equatable {
    /// 중력 + 선형 drag. `flags` 는 실물 파스 페이로드 +0x0c(0x1401cb39d 로 `"flags"` 를 만들고
    /// 0x1401cb3ce 정수 게터 → 0x1401cb3d3 `mov [r14+0xc], eax`; 같은 페이로드의 +0x00 이 gravity,
    /// +0x10 이 drag) 이고, 런타임 오브젝트에선 0x10 헤더가 앞에 붙어 +0x1c 가 된다.
    ///
    /// **bit0 = 중력이 월드 공간 벡터** — 오퍼레이터 VM op 0x01 핸들러(0x14023fdc9)가
    /// `test byte [r14+0x1c], 1`(0x14023fde2) 로 이 비트를 보고, 켜져 있으면 오브젝트 행렬의
    /// 3×3 회전부를 뽑아(0x14023fdfd → 0x1400dd7d0) 중력에 곱한다(0x14023fe13 → 0x1401f87e0).
    /// 곱셈은 `out.x = dot(row0, v)` 꼴이라 행이 오브젝트의 월드 기저벡터인 행우선 행렬에서는
    /// **월드 → 로컬** 변환이다. 즉 저작된 중력을 시뮬 공간(오브젝트 로컬)으로 옮긴다.
    ///
    /// 시스템 최상위 `flags & 1`(worldspace) 이면 이미 월드 공간 시뮬이라 변환을 **건너뛴다**
    /// (0x14023fde9 `test byte [rsi+0x20], 1` → `jne` 스킵). Waple 도 같은 게이트를 탄다 —
    /// worldspace 는 SceneRenderer3D 가 오브젝트 행렬 m 을 우회하는 그 비트다.
    ///
    /// 동봉 도달 6건(`flags: 1`): rain_splashes_droplets ×2 · water_impact ×2 ·
    /// water_impact_droplets ×2. 그중 4건은 시스템 flags 가 0/부재라 실제로 회전을 받는다.
    case movement(gravity: Vec3, drag: Float, flags: Int = 0)
    case alphaFade(fadeInTime: Float, fadeOutTime: Float)          // 수명 비율 0..1 경계 시각
    /// 수명 비율 구간에서 factor를 보간해 현재 크기에 곱한다.
    case sizeChange(startTime: Float, startValue: Float, endValue: Float, endTime: Float = 1)
    /// 수명 비율 구간에서 RGB factor를 성분별 보간해 현재 색에 곱한다.
    case colorChange(startTime: Float, startValue: Vec3, endValue: Vec3, endTime: Float = 1)
    /// 각가속 + 선형 movement(위 61행)와 대칭인 drag 감쇠(기본 0=무감쇠, 종전 동작 무회귀).
    case angularMovement(force: Vec3, drag: Float = 0)
    /// 위상 진동: alpha ×= lerp(scaleMin, scaleMax, 0.5(1+sin(2πf·(age/lifetime)+phase))). 파티클별 f/phase 는
    /// 스폰 시 range(min,max) 샘플(phasemin/max 부재 시 0 — 전 파티클 동위상, fireworks 근동기 의도).
    /// f 단위 = 수명당 진동 횟수(F832, WE 공식 디자이너 문서 operator.html — oscillate 3종 공통).
    case oscillateAlpha(frequencyMin: Float, frequencyMax: Float, scaleMin: Float, scaleMax: Float,
                        phaseMin: Float = 0, phaseMax: Float = 0)
    case oscillatePosition(frequencyMin: Float, frequencyMax: Float, scaleMin: Float, scaleMax: Float,
                           phaseMin: Float, phaseMax: Float, mask: Vec3)
    /// 컨트롤포인트로의 인력/척력. 주입기 0x1401bdee0..0x1401be293(5조각), 게이트 `stricmp`@0x1401cc9da.
    ///
    /// **[2026-08-20] 대상은 `origin` 도 `offset` 도 아니라 컨트롤포인트다.**
    /// "origin" 은 이 원소의 주입기·핸들러 구간에 참조가 아예 없고(유령 키), `offset` 은 파스는
    /// 되지만 **런타임에서 위치로 쓰이지 않는다** — 핸들러의 유일한 참조가
    /// `lea r8, [r14+0x10]`(0x14024194e)이고 그건 삭제 함수에 넘기는 베이스 포인터다.
    /// 실제 대상은 `CP[controlpoint].worldPos`(0x140241769–0x140241794 → 0x140241856 `subps`).
    ///
    /// **[2026-08-20 미해결]** `deleteThreshold` 를 Bool 로 두고 있으나 실물은 **실수 거리**다:
    /// 주입이 jsoncpp type tag 3(`mov byte [rbp-0x50],3` @0x1401be1a9, `cvtps2pd` @0x1401be1ca)이고
    /// 읽기도 `asFloat`(0x1401ccbaa) 직후 **`mulss xmm6,xmm6`**(0x1401ccbef)로 제곱해 레코드에 넣는다.
    /// 부재 기본은 ortho **15.0** / 원근 0.5 — 동봉 `controlpointattract`(all 34 · unique 29)가 **전건 이 키를 생략**하므로
    /// 기본값이 항상 발화하는 자리다. 다만 그 제곱값이 어느 방향 비교에 쓰이는지, `flags`(기본 **2**,
    /// 유일하게 magic_vortex_orb 만 `0` 으로 끈다)가 게이트인지가 아직 미측정이라 **타입을 바꾸지
    /// 않았다**. 측정 없이 Bool→Float 로 바꾸면 전 인스턴스에서 파티클을 지우기 시작한다.
    /// `flags` 기본은 **2**(주입기 0x1401be245 `mov qword [rbp-0x58], 2`). 비트는 핸들러가
    /// 딱 두 곳에서만 읽는다:
    ///   · bit0(1) — **근접 삭제 활성화**(0x14024193d). 기본값 2 에는 없으므로 **기본은 꺼짐**.
    ///   · bit1(2) — **오버슛 클램프**(0x140241750 → 0x1402418dc–0x1402418e4):
    ///     `if (dist < step) step = dist` — 이번 스텝의 속도 증분을 CP 까지의 거리로 상한.
    /// 동봉 `controlpointattract`(all 34 · unique 29) 중 `flags` 를 적는 것은
    /// `magic_vortex_orb`(0) 하나뿐이고, 그것이 끄는 건
    /// **오버슛 클램프 하나**다(bit0 은 기본값에서도 이미 꺼져 있다).
    case controlPointAttract(scale: Float, threshold: Float, target: Vec3, deleteThreshold: Bool = false,
                             flags: Int = 2)
    /// 컨트롤포인트 중심의 반지름 `distance` 구면으로 **위치를 투영**한다(속도는 안 건드린다).
    /// 주입기 0x1401be2a0..0x1401be5d0(5조각), 게이트 `stricmp`@0x1401ccdcc, VM opcode 0x0b,
    /// 런타임 핸들러 0x14024197a. 레코드: distance @+0x10 · variablestrength @+0x14 ·
    /// controlpoint @+0x60(stride 0xd0, 배열 `[sys+0x400]`).
    ///
    /// 실측 루프(0x140241bd0..0x140241cbc, 4-wide SIMD)를 그대로 옮기면:
    ///     p  = pos + O ;  d = p − C
    ///     k  = (distance / |M·d| − 1) · s
    ///     pos' = p + k·d                       // 0x140241c96·0x140241c9e·0x140241caa 에 저장
    /// `M`/`O` 는 CP 의 변환 행렬·원점 합성인데, 유일한 실사용처(Magic "Vortex orb")의 CP0 이
    /// `{"id": 0}` = 시스템 원점이라 M = I · O = 0 으로 축약된다. 그래서 **G-C2-02(CP 전면 지원)
    /// 없이도 원본과 같아진다** — 종전 "CP 지원 없으면 어차피 no-op" 판단은 이 원소엔 거짓이다
    /// (외부 분기가 `입자 수 == 0` 하나뿐이라 퇴화 가드가 아예 없다).
    ///
    /// `s` 는 0x140241992 의 `ucomiss` 분기다:
    ///   · variablestrength ≠ 0 → `clamp01(variablestrength · dt)`
    ///     (0x1402419a0 `mulss xmm0, [rbp+0x2008]` = arg2 = **생 dt**, 0x1401d8df0 = clamp01)
    ///   · variablestrength = 0 → **상수 1.0** — 반지름 `distance` 구면으로의 즉시 투영이다.
    ///
    /// **[2026-08-20 정정]** 종전엔 후자를 "VM 의 2번째 인자 `dt·min(1,0.025/dt)^0.7`
    /// (0x140237724–0x14023774f) — 매우 느린 수렴이지 즉시 스냅이 아니다" 라고 적었다. 틀렸다.
    /// 같을 때 실행하는 것은 `movaps xmm11, xmm2`(base 0x14024199a · ext 0x140241cef)이고, 그
    /// `xmm2` 는 핸들러 인자가 아니라 **op 디스패치 프리앰블이 opcode 마다 새로 심는 스칼라
    /// 상수 1.0** 이다(`movss xmm2, [0x140492704]` @0x14023fd77 → `jmp rax` @0x14023fdc7 까지
    /// 재대입 없음). 호출부에서 xmm2 레지스터가 3번째 인자 dtScaled 를 나르는 것과 혼동한
    /// 것이다 — dtScaled 는 프리앰블이 `[rbp+0x5f0]`/xmm8 에 따로 보관한다.
    /// 이름 그대로 `variablestrength` 를 적어야 비로소 "가변(연성)" 수렴이 된다.
    case maintainDistanceToControlPoint(distance: Float, variableStrength: Float, target: Vec3)
    /// 무리 행동(분리·정렬·응집). 주입기 0x1401bf700, 게이트 `stricmp`@0x1401ce402
    /// (문자열 `"boids"`@0x14048ff7c — 전 바이너리 lea 참조 1곳 0x1401ce3fb), VM opcode 0x11 →
    /// 핸들러 **0x140244121**. 컨트롤포인트를 전혀 참조하지 않는 순수 입자간 상호작용이다.
    ///
    /// 실측 구조(0x140244121–0x14024421e 앞머리 + 0x140244304– 내부 루프):
    /// ```
    ///   N     = count/100 + 1              ; magic-div 0x51eb851f, shr 6 → +1 (0x140244153–0x140244167)
    ///   phase = frameCounter % N           ; [ctx+0x144] (0x140244161, 0x14024416d)
    ///   sepF  = separationfactor·N·dtScaled ; 0x1402441ab  (아래 둘도 동형)
    ///   for 4-입자 그룹 g where g ≡ phase (mod N):     ; i = phase·4, step N·4
    ///     for each j (살아있고 j ≠ i):
    ///       d = pos[i] − pos[j] ; L = |d|            ; rsqrtps 근사
    ///       if L < separationthreshold: sepAcc += (separationthreshold/L − 1)·d ; sepCnt++
    ///       if L < neighborthreshold:   velAcc += vel[j] ; posAcc += pos[j] ; nCnt++
    ///     dv = (sepCnt ? sepF/sepCnt·sepAcc : 0)
    ///        + (nCnt ? aliF·(velAcc/nCnt − vel[i]) + cohF·(posAcc/nCnt − pos[i]) : 0)
    ///     v = vel[i] + dv
    ///     if (flags & 1) && max(|vel[i]|², maxspeed²) < |v|²: v *= maxspeed/|v|
    ///     vel[i] = v                       ; 위치는 건드리지 않는다
    /// ```
    /// `N` 곱셈은 서브샘플링 보상이다. 분리항이 `maintaindistancetocontrolpoint` 와 **같은
    /// `(threshold/L − 1)` 형태**를 쓴다.
    ///
    /// 부재 기본값(실측): separationthreshold ortho **20**(0x1401bf726) / 원근 0.02 ·
    /// neighborthreshold **50**(0x1401bf7f5) / 0.2 · maxspeed **500**(0x1401bf8c4) / 1 ·
    /// separationfactor **15**(f64 @0x140492818, 플래그 무관) · alignmentfactor **1**(0x1401bf9fd) ·
    /// cohesionfactor **2**(0x1401bfa14) · flags **1**(`mov qword [rbp-0x40], 1` @0x1401bfa69).
    /// flags bit0 = 속도 상한 활성화 — **기본이 켜져 있다**. 동봉 실사용 2종은 `flags: 0` 으로 끈다.
    case boids(separationThreshold: Float, neighborThreshold: Float, maxSpeed: Float,
               separationFactor: Float, alignmentFactor: Float, cohesionFactor: Float, flags: Int)
    /// 축 기준 소용돌이. 실물키: axis, distanceinner/outer, speedinner/outer, offset(중심).
    /// 확장 키. **[2026-08-20 주소 정정]** 이 블록의 RVA 가 전부 계통적으로 어긋나 있었다
    /// (0x48e7c8 은 `"olor"` 중간, 0x48e7e0 은 `fogdistancestart`). 실측:
    /// centerforce 0x48f9f8 · variablestrength 0x48fa08 · reductioninner 0x48fa40 ·
    /// reductionouter 0x48f9c8 · ring 0x48faa8/0x48fab8/0x48fad0/0x48fae0.
    ///
    /// centerforce 는 축 중심을 향한 반경 인력(의미 명확, 구현). **참조가 전 바이너리에 단 2곳**
    /// — vortex_v2 주입기(lea @0x1401bf5f5)와 vortex_v2 핸들러(@0x1401ce07a)뿐이라 자매
    /// `vortex` 와는 무관하다.
    ///
    /// variablestrength/reductioninner/reductionouter 는 **여기 소유가 아니다**:
    /// variablestrength 는 maintaindistancetocontrolpoint 계열, reduction* 는
    /// reducemovementnearcontrolpoint 계열만 참조한다. 두 vortex 어느 쪽도 읽지 않는다 —
    /// 파스·보존 전용으로 남기되 기본값을 심으면 안 된다.
    /// `flags` 는 파스만 하는 값이 아니라 **동작을 가르는 게이트**다(실측):
    ///   · bit0 — 축 성분 제거(축 투영). **비면 `radial = d` 3D 전체**를 쓴다.
    ///     런타임이 `andps xmm2, mask`(0x140243316)로 `proj` 를 통째로 0 으로 만든다.
    ///   · bit1 — vortex_v2 의 `centerforce` 파스 게이트(`test r14b,2` / `je` @0x1401ce074).
    ///   · bit2 — vortex_v2 의 ring 모드(`test byte [r14+0x110],4` @0x1402434eb).
    /// 기본 0 이라 셋 다 꺼져 있다. 동봉 실코퍼스: vortex 는 1·1·부재×5, vortex_v2 는
    /// 3·2·2·2·부재 — **bit2 를 가진 인스턴스가 하나도 없다**.
    case vortex(axis: Vec3, distanceInner: Float, distanceOuter: Float,
                speedInner: Float, speedOuter: Float, offset: Vec3,
                centerForce: Float = 0, ring: VortexRing? = nil, flags: Int = 0)
    /// 결정적 노이즈 흐름장 난류. 실물키(정찰 55인스턴스): speedmin/speedmax(파티클별 속도 범위),
    /// scale(공간 주파수), timescale(시간 진화 속도), mask(축별 게이트 "x y z"),
    /// phasemin/phasemax(파티클별 위상 오프셋).
    ///
    /// **난류는 위치가 아니라 속도에 더한다** — 핸들러 프리앰블이 잡는 포인터가 못박는다
    /// (0x1402429dd–0x140242a05):
    ///   `rcx/rdx/r8  = [sys+0x2b0/0x2b8/0x2c0]` = **위치** — 노이즈 좌표를 만드는 데만 읽는다
    ///   `r15/r12/r13 = [sys+0x2c8/0x2d0/0x2d8]` = **속도** — 꼬리에서 여기에 누적한다
    /// 꼬리 0x140242d3a–0x140242d54: `addps xmm, [r15+rdi*4]` → `movups [r15+rdi*4], xmm` ×3.
    /// 즉 난류는 **가속(force)** 이고, 저작 순서상 movement 의 적분 뒤에 실리므로 다음 프레임
    /// 변위에 나타나며 뒤따르는 `reducemovementnearcontrolpoint` 의 감쇠를 그대로 받는다.
    ///
    /// **[2026-08-20 해소] 배수 사슬을 전부 닫았다.** 종전 주석은 여기가 "절반만 추적됐다"며
    /// 수정을 미뤄 뒀는데, 남아 있던 `dtScaled` 삽입점이 확정됐다 — 사슬 전체는 이렇다:
    ///
    ///     ph = r·(pmax − pmin) + t·timescale        0x140242a70 → 0x140242a81  (pmin 은 미참조)
    ///     c  = (pos + ph) · scale                   0x140242a93/97/9c → 0x140242aa1/a5/a9
    ///     n  = ( N(c.z,c.x,c.y), N(c.y,c.z,c.x), N(c.x,c.y,c.z) )   순환치환, 가산 오프셋 없음
    ///     v += n ⊙ (mask · dtScaled) · (smin + r·(smax−smin)) · audio · blendW
    ///          mask·dtScaled 는 루프 밖에서 한 번 굳힌다 0x1402429cf/0x140242a14/0x140242a37
    ///          노이즈에 곱함 0x140242cfc/d0f/d18 → speed 곱함 0x140242d2e/32/36 → 속도에 addps
    ///
    /// 전부 스칼라 곱이라 곱하는 **순서**는 산술적으로 무관하다. 중요한 것은 dt 가 정확히 한 번
    /// 선형으로만 들어간다는 것 — 숨은 배수가 없으니 "배수를 틀려 발산" 할 여지가 없다.
    /// (오디오 배수는 동봉 코퍼스 도달 0. `audioResponse` = 0x14022a8a0, 구간 MAX.)
    ///
    /// 부재 기본값은 주입기 0x1401beb80 에서 온다 — timescale 은 **0(정적장)이 아니다**
    /// (직교 20.0 / 원근 1.0). 파스 지점 주석 참조.
    case turbulence(speedMin: Float, speedMax: Float, scale: Float, timeScale: Float,
                    mask: Vec3, phaseMin: Float, phaseMax: Float)
    /// 크기 진동: size ×= lerp(scaleMin, scaleMax, 0.5(1+sin(2πf·(age/lifetime)+phase))). 파티클별 f/phase 스폰 샘플.
    case oscillateSize(frequencyMin: Float, frequencyMax: Float, scaleMin: Float, scaleMax: Float,
                       phaseMin: Float, phaseMax: Float)
    /// 수명 비율 구간에서 alpha factor를 보간해 현재 알파에 곱한다.
    case alphaChange(startTime: Float, endTime: Float, startValue: Float, endValue: Float)
    /// 노이즈 리맵: velocity = 범위 보간(덮어쓰기, 매 스텝) / speed = 적분 속도 배수(비파괴 — 복리 방지).
    /// 노이즈 입력은 파티클별 위상 + age (근사 — WE 정의 미공개, 유계·탈동기·결정성 보장).
    case remapValue(output: RemapOutput, fbm: Bool, inputScale: Float)
    /// remapvalue 확장 파이프라인(엔진 어휘 전종 — input/operation/transform/동사형 출력/blend 창).
    /// 확장 키가 하나라도 있거나 출력이 velocity/speed 외 동사형이면 이 케이스로 파스된다.
    case remapValueEx(spec: RemapSpec)
    /// `capvelocity` — 속도 크기 상한. 실물 VM 핸들러 op 0x12 @0x1402446fd:
    /// `s = min(1, maxspeed·rsqrt(|v|²)); v *= s` — 방향 보존 스칼라 클램프다.
    /// 실물 주입기 0x1401bfab0: `maxspeed` 부재 기본값 = **100**(0x1404928f8, 2D 픽셀 단위 경로)
    /// / 1.0(0x140492704, 월드 단위 경로). Waple 은 2D 픽셀 경로만 쓰므로 100 을 심는다.
    case capVelocity(maxSpeed: Float)
    /// `reducemovementnearcontrolpoint` — CP 근처에서 속도를 감쇠. 실물 VM 핸들러 op 0x0d
    /// @0x14024268f 를 그대로 옮긴 식(레지스터 주석은 ParticleSimulator.applyReduceMovement 참조):
    /// `t = clamp01((|p−cp| − distIn)·invRange); r = clamp01((redIn + t·redDelta)·dt); v *= (1 − r)`.
    /// `invRange`/`redDelta` 는 ctor(0x1401cd38d–0x1401cd3e7)가 미리 계산해 레코드에 굽는 값이고,
    /// 퇴화 케이스의 대입값(invRange=−0.0, redDelta=1.0)까지 원본과 같게 재현한다.
    /// 실물 주입기 0x1401be810 부재 기본값: controlpoint=0(정수) · distanceinner=100 · distanceouter=350
    /// · reductioninner=100(0x140492840, 조건 없는 double) · reductionouter=0.
    case reduceMovementNearControlPoint(distanceInner: Float, distanceOuter: Float,
                                        reductionInner: Float, reductionOuter: Float,
                                        target: Vec3)
    /// `maintaindistancebetweencontrolpoints` — 이름과 달리 **거리 유지가 아니라 위치 보정**이다.
    /// 로케일도 그렇게 적는다: "Lock the particle position between two control points."
    ///
    /// 실물 오퍼레이터 base opcode 12 → 핸들러 0x140242058(테이블 0x14024bb58, 인덱스 = tag−1).
    /// 게이트 `stricmp`@0x1401ccf82. 이 저장소에서 직접 확인한 것:
    ///   · 핸들러가 읽고 쓰는 것은 **위치 배열뿐**이다 — `[sys+0x2b0/0x2b8/0x2c0]` 을 rdx/r8/r9 로
    ///     잡고(0x140242216–0x140242226) 같은 곳에 되쓴다(0x1402422fb·0x14024231e·0x140242323).
    ///     속도 배열(0x2c8/0x2d0/0x2d8)은 등장하지 않는다.
    ///   · RNG 호출(0x1401f87a0)이 **없다** → 난수열 무영향(골든 리시드 불필요).
    ///   · 세그먼트가 퇴화하면 스킵한다 — `comiss` 로 `|D|²`·`|Dp|²` 를 2⁻⁴⁶ 와 비교
    ///     (0x1402421ff·0x14024220c). 방향은 `rsqrtps`(0x14024222d/31) 근사다.
    ///   · 축 성분을 `minps`/`maxps` 로 [0,1] 에 가둔다(0x1402422cd/d1) → 세그먼트 밖으로 못 나간다.
    ///
    /// 키는 둘뿐이다. 주입기 0x1401be5d0 이 기본값을 심는다 — `controlpointstart` = **0**
    /// (`mov [rax], r14`, r14=0 @0x1401be5f1), `controlpointend` = **1**(`mov qword [rax],1`
    /// @0x1401be71a). 파스는 둘 다 `cmp eax,7 / jae → 7` 로 자르는데 **부호 없는 비교**라 음수도
    /// 7 이 된다(0x1401ccfed · 0x1401cd0c1) — `clampControlPoint` 가 같은 규약이다.
    /// 블렌드 창이 비자명하면 ext opcode 0x22 로 덮이지만(`mov r9d,0x22`@0x1401cd165) 동봉 도달 0.
    case maintainDistanceBetweenControlPoints(start: Int, end: Int)
    /// 파스·보존 전용(이벤트 값 채널 미구현). 실물 **`inheritvaluefromevent`** — **오퍼레이터**다.
    /// 종전에는 이 이름이 `Initializer.inheritValueFromEvent` 로 들어가 있어 **도달 불가**였다:
    /// WE 는 이 이름을 `operator[]` 에만 내보내는데 Waple 은 `initializer[]` 에서만 받았고,
    /// 그래서 실자산에서는 오퍼레이터 파스의 `default` 로 떨어져 경고와 함께 드롭됐다.
    ///
    /// 섹션 근거(세 갈래 일치): ① 자산 실측 — 동봉/설치본 각 1건이 `operator[]` 에 있다
    /// ② 로케일 키 `ui_editor_particle_element_operator_inheritvaluefromevent`
    /// ③ x86 게이트 `stricmp`@0x1401cf157(이니셜라이저 게이트 @0x1401cb069 와 다른 루프).
    ///
    /// 하위 키는 `input` 하나뿐이고(0x1401cf192), 주입 기본이 형제와 **다르다** —
    /// `setcoloropacity`(주입기 0x1401c0080 → 테이블 슬롯 4). 이니셜라이저 쪽은 `setcolor`(슬롯 0)다.
    case inheritValueFromEvent(input: EventValueInput)
}

/// 충돌 오퍼레이터 6종(`collisionplane`/`sphere`/`box`/`bounds`/`quad`/`model`).
/// **파스·보존 전용 — 시뮬 미구현.** 종전에는 여섯 이름이 전부
/// `SP4 unsupported operator dropped` 로 사라져 def 에 흔적도 남지 않았다.
///
/// 여기서 읽는 것은 여섯 분기가 **공통으로** 쓰는 두 키뿐이다(공통 리더 `0x1401c03f0`,
/// 공통 주입기 `0x1401c00a0`–`0x1401c03ec`):
///   `collisionbehavior` — `CollisionBehavior` 주석(부재 `"bounce"` → 0)
///   `bouncefactor`      — 아래 반사 계수 규약
///
/// **`bouncefactor` 변환 규약.** 리더가 `asFloat`(0x1401c0438) 한 값 `e` 를 그대로 담지 않고
/// **`-(1.0 + e)`** 로 바꿔 4채널 브로드캐스트한다:
///   `movss xmm1, [0x1404929b8]`(= -1.0f) @0x1401c043d
///   `subss xmm1, xmm0`                   @0x1401c044f   → xmm1 = -1.0 - e
///   `shufps xmm1, xmm1, 0`               @0x1401c0465
///   `movups [op+0x00], xmm1`             @0x1401c0469
/// 주입 기본은 **0.5**(`movabs rcx, 0x3fe0000000000000` @0x1401c0100 → `[rax]` @0x1401c010a,
/// 게이트 `find`@0x1401c00be). 즉 부재 시 저장값은 -1.5 다.
/// 이 저장소의 모델은 **저작값 `e` 를 그대로** 들고, 변환은 `reflectionCoefficient` 로 노출한다
/// (원본의 부호 규약을 시뮬이 재유도하다 틀리는 것을 막으려는 것이다).
///
/// **미파스(의미 미측정이라 유령 필드를 만들지 않는다).** 형상 키는 분기마다 다르고
/// 기본값 주입기(`0x1401c0860` → `0x1401c00a0`, 호출부 0x1401cf687·0x1401cf710·0x1401cfdd5)를
/// 아직 안 읽었다. 분기별로 `lea` 가 확인된 것만 적어 둔다:
///   plane  `plane`(0x1401cf23e) · `controlpoint`(0x1401cf342) · `distance`(0x1401cf386)
///   sphere `origin`(0x1401cf456) · `controlpoint`(0x1401cf556) · `radius`(0x1401cf58e) ·
///          `flags`(0x1401cf5fb)
///   box    `controlpoint`(0x1401cf697)
///   quad   `controlpoint`(0x1401cf77f) · `origin`(0x1401cf7b5) · `plane`(0x1401cf8c9) ·
///          `forward`(0x1401cf9be) · `size`(0x1401cfab0) · `flags`(0x1401cfd0a)
/// 동봉 도달: `collisionbehavior` 2건(collisionsphere · collisionquad, 둘 다 `"slide"`) ·
/// `bouncefactor` 1건(collisionplane, 0.69999999).
///
/// **왜 `ParticleOperator` 케이스가 아닌가.** 케이스를 하나 늘리면 `ParticleSimulator` 의
/// 전수 `switch` 가 전부 깨지는데, 시뮬 배선은 이 라운드의 범위가 아니다(형상 파라미터를
/// 아직 안 읽었으니 배선할 것도 없다). 그래서 `operatorBlends` 와 같은 **병렬 보존 테이블**로
/// 둔다 — 원본 `operator[]` 에서의 위치는 `sourceIndex` 로 남겨, 나중에 케이스로 승격할 때
/// 순서를 복원할 수 있게 한다.
public struct CollisionOperator: Equatable {
    public let shape: CollisionShape
    public let behavior: CollisionBehavior
    /// 저작값 `e` 그대로. 실물 저장 표현은 `reflectionCoefficient` 를 쓸 것.
    public let bounceFactor: Float
    /// 원본 `operator[]` 배열에서 이 원소가 몇 번째 오브젝트였는지(0-기반).
    /// `ParticleSystemDef.operators` 와는 별개 축이다 — 지원하지 않는 이름은 그쪽에서 드롭되므로
    /// 인덱스가 어긋난다. 나중에 `ParticleOperator` 케이스로 승격할 때 원래 순서를 되찾기 위한 값이다.
    public let sourceIndex: Int
    /// 실물이 레코드에 담는 값 — `-(1 + bouncefactor)`(0x1401c043d–0x1401c0469).
    public var reflectionCoefficient: Float { -(1 + bounceFactor) }
    public init(shape: CollisionShape, behavior: CollisionBehavior,
                bounceFactor: Float, sourceIndex: Int) {
        self.shape = shape; self.behavior = behavior
        self.bounceFactor = bounceFactor; self.sourceIndex = sourceIndex
    }
}

public enum RemapOutput: Equatable {
    /// 레거시 출력 "velocity" — 엔진 어휘 setvelocity 계열로 해석(매 스텝 덮어쓰기). 동작 무회귀.
    case velocity(min: Vec3, max: Vec3)
    /// 레거시 출력 "speed" — 엔진 어휘 multiplyspeed 계열로 해석(적분 속도 비파괴 배수). 동작 무회귀.
    case speed(min: Float, max: Float)
}

/// **레거시 융합 동사 — `remapvalue` 의 실물 어휘가 아니다(파생 뷰).**
///
/// [정정 2026-08-21] 종전 주석은 출처를 "wallpaper64.exe 스트링 @0x491fd0–0x4920b0" 이라 적었다.
/// 그 구간(VA `0x140491fd0`–`0x1404920bb`)은 포인터 표 `0x140484d90`–`0x140484e00` 의 14항이 가리키는
/// 문자열들이고, 그 표의 인덱서 `0x1402611f0` 을 부르는 곳은 **딱 둘 — 전부 이벤트 상속 원소**다
/// (`0x1401cb0d0` = `inheritinitialvaluefromevent`, `0x1401cf1c5` = `inheritvaluefromevent`).
/// `remapvalue` 게이트(`0x1401ce660`)·`remapinitialvalue` 게이트(`0x1401ca6cd`) 는 그 표를 **한 번도
/// 부르지 않는다**. 게다가 13종 중 `multiplyspeed` 는 바이너리 전수 검색 **0건**이라 Waple 이 지어낸
/// 값이다(`setspeed` 도 0건).
///
/// 실물 `remapvalue` 는 융합 동사가 없다. `output`(채널) · `operation`(산술) · `outputcomponent`(축)를
/// **각각 다른 필드**에 저장한다(`[op+0x08]` / `[op+0x00]` / `[op+0x10]` — §4). 그래서 이 열거는
/// 이제 `RemapSpec` 의 **읽기 전용 파생 뷰**이고, 시뮬레이터의 산술은 이것이 아니라
/// `outputChannel × operation × outputComponent` 세 축이 고른다.
///
/// 남겨 두는 이유는 둘뿐이다: (a) 직접 조립한 def·기존 테스트가 이 철자를 쓴다,
/// (b) 자산이 `output` 자리에 이 융합 철자를 적어 놓았을 때 (채널, 산술) 쌍으로 되풀어야 한다.
public enum RemapVerb: String, Equatable {
    case setVelocity = "setvelocity"
    case addVelocity = "addvelocity"
    case multiplySpeed = "multiplyspeed"
    case setOpacity = "setopacity"
    case multiplyOpacity = "multiplyopacity"
    case setColor = "setcolor"
    case multiplyColor = "multiplycolor"
    case setSize = "setsize"
    case multiplySize = "multiplysize"
    case setRotation = "setrotation"
    case addRotation = "addrotation"
    case setAngularVelocity = "setangularvelocity"
    case addAngularVelocity = "addangularvelocity"
}

/// remapvalue 입력 소스. **실물은 `input` 과 `output` 이 같은 20항 채널 표(`0x140484e80`)를 쓴다**
/// (매퍼 `0x140260f50`, 저장 `[op+0x04]`@`0x1401ce71e` / `[op+0x08]`@`0x1401ce759`). 이 열거는 그중
/// Waple 이 **입력으로 의미를 매긴 11종**만 담은 부분집합이다 — 전체 20종은 `RemapChannel` 에 있다.
/// (둘을 한 열거로 합치는 것은 별건이다. 입력 쪽은 "무엇을 읽나", 출력 쪽은 "어디에 쓰나" 라
/// 미구현 항목의 집합이 다르다. **[미해결]** — 통합하려면 입력 20종 전부의 소스를 확정해야 한다.)
///
/// [추정] 시계열 류(layertime/runtime/timeofday)는 헤드리스 결정성 우선으로 시뮬 누적시간 근사.
/// directiontocontrolpoint 는 `inputcomponent` 로 성분 축약(§ `RemapComponent`).
public enum RemapInput: String, Equatable {
    case lifetimeFraction = "lifetimefraction"
    case particleSystemTime = "particlesystemtime"
    case layerTime = "layertime"
    case velocity = "velocity"
    case deltaToControlPoint = "deltatocontrolpoint"
    case distanceToControlPoint = "distancetocontrolpoint"
    case directionToControlPoint = "directiontocontrolpoint"
    case positionBetweenControlPoints = "positionbetweentwocontrolpoints"
    case layerOrigin = "layerorigin"
    case runtime = "runtime"
    case timeOfDay = "timeofday"
}

/// remapvalue `operation` — **적용 산술**이다. 값 곡선이 아니다.
///
/// 어휘: 문자열 포인터 표 `0x140484f20` 4슬롯(표 순서 = 인덱스) — `remap`(`0x140491f6c`) ·
/// `multiply`(`0x140491f78`) · `add`(`0x140491f2c`) · `subtract`(`0x140491f30`).
/// 매퍼 `0x140260fb0` 은 루프가 아니라 **언롤 4연쇄**다(`0x140260fc0`/`0x140260fd2`/`0x140260fea`/
/// `0x140261002` 가 네 슬롯을 rip-상대로 직접 읽는다). 못 찾으면 `mov eax,5`(`0x140261018`).
///
/// **[반증 2026-08-21] 종전의 "단항 셰이핑(`subtract` → `v = 1 − v01`)" 해석은 틀렸다.**
/// VM opid 19 핸들러(`0x140244874`–`0x140246ec0`) 안에서 `operation`(= `[r14+0x10]`)을 읽는 곳은
/// 정확히 **32곳**이고 **최소 주소가 `0x1402459a7`** 이다 — `output` 점프테이블(`jmp rcx`
/// @`0x1402459a5`)보다 **뒤**다. 즉 값 산출 구간 `0x140244874`–`0x1402459a5` 는 `operation` 을
/// 한 번도 읽지 않는다(이 저장소에서 구간 전체를 덤프해 세었다). 산술은 전부 **목적지 배열**
/// 상대다 — `output:"size"` 케이스(`0x140245a1d`)를 그대로 옮기면:
/// ```
///   0 remap    movaps xmm0,[rsp+0x70]   ; movups [dst] ← v          (0x140245a7c)  = 덮어쓰기
///   1 multiply mulps  xmm3,[dst]        ; movups [dst] ← v·dst      (0x140245a68)
///   2 add      addps  xmm3,[dst]        ; movups [dst] ← v+dst      (0x140245a54)
///   3 subtract movups xmm0,[dst]; subps xmm0,xmm3 ; [dst] ← dst−v   (0x140245a3d)
///   그 밖(4·5)  jne 0x140246e57 → 그 4-파티클 그룹 통째 무동작
/// ```
/// 로케일이 같은 말을 한다 — `ui_editor_particle_remap_value_operation_remap = 'Assign'`(ko '지정').
/// `remap` 은 "리맵(곡선)" 이 아니라 **덮어쓰기**다.
///
/// **부재 기본값은 `remap` 이 아니라 `multiply` 다.** 주입기 `0x1401bfbba` 가
/// `mov r8,[0x140484f28]`(= `"multiply"`) 로 심는다(형제 `remapinitialvalue` 주입기 `0x1401bc4ba` 동일).
/// 동봉 `remapvalue` 12건 중 **5건(unique 4)이 `operation` 부재**다.
///
/// 미지 문자열은 매퍼가 `5` 를 돌려 **무동작**이 되지만(위 `jne`), Waple 은 열거에 그 자리가 없어
/// `nil → 기본 multiply` 로 떨어진다. **[미해결]** — "미지 문자열 = 오퍼레이터 무동작" 을 재현하려면
/// 센티넬 케이스를 하나 더 둬야 한다. 동봉 도달 0건이라 지금은 두지 않았다.
public enum RemapOperation: String, Equatable {
    case remap, multiply, add, subtract
}

/// `remapvalue` / `remapinitialvalue` 의 `input`·`output` 이 **공유**하는 채널 20종.
///
/// 어휘: 문자열 포인터 표 `0x140484e80`–`0x140484f18`(20 슬롯, **표 순서가 곧 인덱스**).
/// 매퍼 `0x140260f50` 은 `stricmp` 선형 탐색 루프이고(`cmp ebx,0x14` @`0x140260f82`), 못 찾으면
/// `mov eax,0x15`(=21) 센티넬(`0x140260f87`). 이 저장소에서 20슬롯을 덤프해 아래 순서를 확인했다.
///
/// **출력으로 쓸 때 실제로 무언가 하는 것은 18종뿐이다.** VM 핸들러가
/// `mov eax,[r14+0x18]` / `dec eax` / `cmp eax,0x11` / `ja`(`0x14024598a`–`0x140245993`) 로 자르고
/// 18항 점프테이블 `0x14024bcb4` 로 흩는다:
///   · `lifetimefraction`(0) · `layerorigin`(19) → `ja` 로 탈락 = **무동작**
///   · `runtime`(9) · `timeofday`(10) · `particlesystemtime`(11) · `layertime`(12) → 테이블 네 칸이
///     전부 공통 꼬리 `0x140246e52` = **무동작**(표를 덤프해 확인)
///   · 나머지 14종이 목적지 배열에 쓴다. 그중 **6종만** `outputcomponent` 스위치를 갖는다
///     (`[r14+0x20]` 읽기 6곳: color `0x140245fce` · position `0x140246252` · velocity `0x1402464e6`
///      · controlpoint `0x1402467c6` · deltatocontrolpoint `0x140246aaf` · directiontocontrolpoint
///      `0x140246c7d`). 스칼라 채널(size·opacity·maxlifetime·speed·rotation·angularspeed)은 없다.
///
/// Waple 의 소비 범위는 `ParticleSimulator` 의 적용 표에 적었다 — 9종 구현, 5종 무동작(실물과 같음),
/// CP 계열 5종 **[미해결] 미구현**.
public enum RemapChannel: String, Equatable, CaseIterable {
    case lifetimeFraction = "lifetimefraction"                        // 0  출력 무동작
    case maxLifetime = "maxlifetime"                                  // 1  [rsi+0x260]
    case size                                                         // 2  [rsi+0x270]
    case opacity                                                      // 3  [rsi+0x310]
    case speed                                                        // 4  [rsi+0x2c8/0x2d0/0x2d8]
    case rotation                                                     // 5  [rsi+0x290]      = rot.z
    case angularSpeed = "angularspeed"                                // 6  [rsi+0x2a8]      = angvel.z
    case distanceToControlPoint = "distancetocontrolpoint"            // 7
    case positionBetweenTwoControlPoints = "positionbetweentwocontrolpoints"  // 8
    case runtime                                                      // 9  출력 무동작
    case timeOfDay = "timeofday"                                      // 10 출력 무동작
    case particleSystemTime = "particlesystemtime"                    // 11 출력 무동작
    case layerTime = "layertime"                                      // 12 출력 무동작
    case color                                                        // 13 [rsi+0x2f8/0x300/0x308]
    case position                                                     // 14 [rsi+0x2b0/0x2b8/0x2c0]
    case velocity                                                     // 15 [rsi+0x2c8/0x2d0/0x2d8]
    case controlPoint = "controlpoint"                                // 16 [rsi+0x400]
    case deltaToControlPoint = "deltatocontrolpoint"                  // 17
    case directionToControlPoint = "directiontocontrolpoint"          // 18
    case layerOrigin = "layerorigin"                                  // 19 출력 무동작

    /// 실물 표(`0x140484e80`) 의 슬롯 번호. 선언 순서가 표 순서라 그대로 쓴다.
    public var weIndex: Int { Self.allCases.firstIndex(of: self) ?? -1 }

    /// `outputcomponent`(`[r14+0x20]`) 스위치를 갖는 벡터 채널인가 — 실물 6종.
    public var hasOutputComponentSwitch: Bool {
        switch self {
        case .color, .position, .velocity, .controlPoint,
             .deltaToControlPoint, .directionToControlPoint: return true
        default: return false
        }
    }

    /// 출력으로 왔을 때 실물이 **아무 일도 하지 않는** 채널인가 — 6종이다.
    /// `lifetimefraction`(0)·`layerorigin`(19)은 `dec`+`cmp eax,0x11`+`ja`(0x140245993)로 탈락하고,
    /// `runtime`(9)·`timeofday`(10)·`particlesystemtime`(11)·`layertime`(12)은 점프테이블
    /// `0x14024bcb4` 의 네 칸이 전부 공통 꼬리 `0x140246e52` 를 가리킨다(표를 덤프해 확인).
    public var isNoOpOutput: Bool {
        switch self {
        case .lifetimeFraction, .runtime, .timeOfDay, .particleSystemTime, .layerTime, .layerOrigin:
            return true
        default: return false
        }
    }
}

/// `inputcomponent` / `outputcomponent` 의 축 8종.
///
/// 어휘: 문자열 포인터 표 `0x140484e40`–`0x140484e78`(8 슬롯), 매퍼 `0x140261030` 은 언롤 8연쇄이고
/// 못 찾으면 `9`. 파스 저장은 `inputcomponent`→`[op+0x0c]`(`0x1401ce794`) ·
/// `outputcomponent`→`[op+0x10]`(`0x1401ce7cf`), 둘 다 부재 기본 `"all"`
/// (주입기 `0x1401bfc0b`·`0x1401bfc21` 이 `[0x140484e40]` 를 심는다).
///
/// **입력 쪽(`[r14+0x1c]`, 축약)** — `0x140244ffe`–`0x140245091`. `dec`+`cmp eax,6`+`ja` 로
/// 1..7 만 받고 7항 점프테이블 `0x14024bc80` 으로 흩는다(이 저장소에서 표를 덤프했다):
/// ```
///   0 all      (ja 로 탈락) 세 성분을 그대로 둔다 — 이후 파이프라인이 3성분 독립으로 흐른다
///   1 x / 2 y / 3 z         고른 성분을 세 자리에 브로드캐스트 (0x140245022 / …29 / …34)
///   4 sum      x+y+z                                        (0x140245059)
///   5 average  (x+y+z)·⅓   상수 0x140492db0 = 0.33333334    (0x140245043)
///   6 max      maxps 연쇄                                    (0x140245068)
///   7 min      minps 연쇄                                    (0x140245077)
/// ```
/// **출력 쪽(`[r14+0x20]`, 축 선택)** — 벡터 채널 6종만. `all`=세 배열 전부, `x`/`y`/`z`=한 배열.
/// 값의 레인도 같이 고른다(`x`→x레인 `xmm3`, `y`→y레인 `[rbp-0x80]`, `z`→z레인 `[rbp-0x70]` —
/// color 케이스 `0x1402460ed`/`0x140246071`/`0x140245ff5` 에서 확인). `sum`/`average`/`max`/`min`
/// 은 출력에 오면 `jne 0x140246e52` 로 **무동작**이다(`0x140245fef`).
public enum RemapComponent: String, Equatable, CaseIterable {
    case all, x, y, z, sum, average, max, min
}

/// remapvalue transformfunction(엔진 어휘).
///
/// **[2026-08-20] 셋이 빠져 있었다.** 엔진의 문자열 포인터 표 `0x140484e00` 은 NULL 종단까지
/// **일곱**이다: `none`(0x14047709c) · **`sine`**(0x140491fc0) · **`square`**(0x140491fc8) ·
/// **`saw`**(0x140491f84) · `triangle`(0x140491f88) · `simplexnoise`(0x140491f98) ·
/// `fbmnoise`(0x140491fa8). 종전 열거는 뒤 셋만 갖고 있었다.
///
/// **도달이 0 이 아니다** — 동봉+설치본 실측: `simplexnoise` 12건 · `fbmnoise` 6건 ·
/// **`sine` 4건**(`assets/presets/lightning/…/thunderbolt.json` 과 그 프리뷰·설치본 사본).
/// 그 4건은 지금까지 `RemapTransform(rawValue:)` 가 nil 을 내서 **변환 없음**으로 떨어졌고,
/// `transforminputscale: 6` 과 겹쳐 `clamp(6t,0,1)` 이 곧바로 1.0 에 붙었다 — 번개의 깜빡임이
/// 통째로 사라진 상태였다.
///
/// `none` 은 열거에 넣지 않는다. `RemapTransform(rawValue:"none")` 이 nil 을 내고 소비 쪽
/// `case .none` 이 이미 `clamp(x,0,1)` 이라 **실물과 같은 결과**이고, 케이스를 만들면
/// `Optional.none` 과 이름이 부딪힌다.
///
/// **[추정] 파형 세 종의 모양.** 실물 계산은 이 오퍼레이터 핸들러(op 0x13 → `0x140244874`)
/// 안에 없다 — 파서가 별도로 발행하는 "값 공급자" 레코드 쪽이고 그 소비 VM 은 아직 못 뜯었다.
/// 그래서 **이미 있던 `triangle` 이 세운 가족 규약을 일관되게 완성**하는 쪽을 택했다 —
/// 단위 주기 `f = frac(x)`, 출력 [0,1], `f=0` 에서 0 에서 출발:
/// ```
///   triangle = 1 − |2f − 1|          (기존, 이 규약의 기준)
///   sine     = 0.5 − 0.5·cos(2πf)    ← triangle 과 같은 위상(0에서 출발, f=0.5 에서 최대)
///   saw      = f
///   square   = f < 0.5 ? 0 : 1
/// ```
/// 위상이 실물과 어긋날 가능성은 남아 있다. 다만 **오늘의 상태(변환 자체가 소실)보다는
/// 확실히 낫다** — 진동이 아예 없던 자리에 같은 주기의 진동이 생긴다. 실물 확인이 되면
/// 이 블록을 근거로 교체할 것.
public enum RemapTransform: String, Equatable {
    case sine, square, saw, triangle, simplexnoise, fbmnoise
}

/// remapvalue 확장 스펙(엔진 어휘 전종 파스). 의미 구현 가능한 것만 시뮬레이터가 소비하고
/// 나머지(outputcontrolpoint0/1, multiply/average operation)는 보존 전용.
/// 오퍼레이터 페이드 창(G-C2-03). 공용 파서 **0x1401c2a40 .. 0x1401c2e4e**(`.pdata` 5조각)가
/// 네 키를 읽어 파라미터 넷을 굽고, 런타임 **0x14022a530**(`.pdata` 엔트리 없는 리프, SSE packed)
/// 가 그것으로 수명 비율 `f = age/lifetime` 에 대한 가중치를 낸다.
///
/// 키와 부재 기본값(전부 플래그 무관, ortho/원근 분기 없음):
/// `blendinstart` 0 · `blendinend` 0 · `blendoutstart` **1.0**(movabs @0x1401c2c26) ·
/// `blendoutend` **1.0**(f64 @0x140492778, 로드 @0x1401c2cd3).
///
/// 유도(0x1401c2d80–0x1401c2e04), `eps = 1e-4`(@0x1404925fc):
/// ```
///   inStart = min(blendinstart, blendinend − eps)      ; 0x1401c2d9f–0x1401c2da8
///   outEnd  = max(blendoutend,  blendoutstart + eps)   ; 0x1401c2dae–0x1401c2db7
///   P0 = inStart · P1 = rcp(blendinend − inStart) · P2 = outEnd · P3 = rcp(outEnd − blendoutstart)
/// ```
/// 런타임: `w = clamp01((f − P0)·P1) · clamp01((P2 − f)·P3)`.
/// **세 번째 파라미터는 outStart 가 아니라 outEnd 다** — 이 자리를 틀리면 페이드아웃이 뒤집힌다.
///
/// 활성화 게이트(0x1401c2deb–0x1401c2e33). 통과할 때만 레코드의 opcode 를 base → ext 로
/// 승격하고, 아니면 가중 코드가 **아예 실행되지 않는다**(w ≡ 1):
/// ```
///   (blendinend > 0.01 || blendoutstart < 0.99)
///   && (blendoutstart − blendinend > 0.01 || inDur > 0.01 || outDur > 0.01)
/// ```
/// 기본값 0/0/1/1 은 첫 조건에서 탈락한다.
///
/// 적용은 오퍼레이터마다 필드별 `new = old + w·(unweighted − old)` 다. 스케일 계수 자리에서는
/// `s = 1 + w·(s₀ − 1)` 로 보이지만 그건 같은 lerp 의 특수형이다.
public struct BlendWindow: Equatable, Sendable {
    public let inStart: Float
    public let invInDur: Float
    public let outEnd: Float
    public let invOutDur: Float
    /// 게이트를 통과했는가. false 면 가중치는 항상 1 이다.
    public let active: Bool

    public init(inStart bis: Float, inEnd bie: Float, outStart bos: Float, outEnd boe: Float) {
        let eps: Float = 1e-4
        let start = min(bis, bie - eps)
        let end = max(boe, bos + eps)
        let inDur = bie - start
        let outDur = end - bos
        inStart = start
        outEnd = end
        invInDur = 1 / inDur
        invOutDur = 1 / outDur
        active = (bie > 0.01 || bos < 0.99)
            && (bos - bie > 0.01 || inDur > 0.01 || outDur > 0.01)
    }

    /// 창 없음(가중치 항상 1). 직접 조립한 def 나 인덱스 밖 접근의 기본값이다.
    public static let identity = BlendWindow(inStart: 0, inEnd: 0, outStart: 1, outEnd: 1)

    /// `f` = 파티클 수명 비율(age/lifetime). 실물은 `rcpps` 근사라 비트동일 재현은 불가능하다.
    public func weight(lifeFraction f: Float) -> Float {
        guard active else { return 1 }
        let a = max(0, min(1, (f - inStart) * invInDur))
        let b = max(0, min(1, (outEnd - f) * invOutDur))
        return a * b
    }
}

public struct RemapSpec: Equatable {
    /// **레거시 융합 동사(읽기 뷰).** 시뮬레이터는 이것을 쓰지 않는다 — 아래 세 축이 정본이다.
    /// 자산이 `output` 자리에 융합 철자(`"multiplysize"` 등)를 적었으면 그 철자를 그대로 담고,
    /// 아니면 (채널, 산술) 쌍에서 되푼다. 대응하는 융합 이름이 없는 조합(예: `position`+`add`)은
    /// `nil` 이다 — 실물엔 융합 이름 자체가 없으므로 이게 정직한 표현이다(`RemapVerb` 주석 참조).
    public let verb: RemapVerb?
    /// **축 ① — `output` 채널.** 파스 저장 `[op+0x08]`(`0x1401ce759`), VM `[r14+0x18]`(`0x14024598a`).
    /// 부재 기본은 `.size` 다(주입기 `0x1401bfbf5` → `[0x140484e90]` = `"size"`).
    public let outputChannel: RemapChannel
    /// **축 ② — `operation` 산술.** 파스 저장 `[op+0x00]`(`0x1401ce6e4`), VM `[r14+0x10]`(`0x1402459a7` 이후).
    /// 부재 기본은 `.multiply` 다(주입기 `0x1401bfbba` → `[0x140484f28]` = `"multiply"`).
    public let operation: RemapOperation
    /// **축 ③ — `outputcomponent`.** 파스 저장 `[op+0x10]`(`0x1401ce7cf`), VM `[r14+0x20]`.
    /// 벡터 채널 6종에서만 읽힌다. 부재 기본 `.all`(주입기 `0x1401bfc21`). 동봉 도달 **0건**.
    public let outputComponent: RemapComponent
    /// `inputcomponent` — 입력 벡터의 축약. 파스 저장 `[op+0x0c]`(`0x1401ce794`), VM `[r14+0x1c]`
    /// (`0x140244ffe`). 부재 기본 `.all`(주입기 `0x1401bfc0b`). 동봉 도달 **0건**.
    public let inputComponent: RemapComponent
    /// nil = input 키 부재 → 레거시 동형 노이즈 입력((remapPhase+age)·K·inputScale).
    /// (실물 부재 기본은 `"lifetimefraction"` — 주입기 `0x1401bfbdf` → `[0x140484e80]`.
    /// Waple 은 종전 노이즈 경로와의 비트동일을 지키려고 nil 을 그대로 둔다. **[미해결]**)
    public let input: RemapInput?
    /// nil = `transformfunction` 부재/미지 문자열 → **변환을 통째로 건너뛴다**(`v = t`).
    /// 그때는 `transforminputscale` 을 **곱하지 않는다** — `dec`+`cmp eax,5`+`ja`
    /// (`0x140245137`–`0x14024513c`)가 0(none)과 센티넬 ≥7 을 `0x140245928` 로 보내는데,
    /// 그 자리는 `movaps xmm12,[0x140483640]` 한 줄만 하고 곧장 출력 매핑(`0x140245779`)으로 뛴다.
    /// 스케일은 여섯 암 **안에서만** 곱해진다(`mulps xmm7,xmm8/xmm9`).
    public let transform: RemapTransform?
    public let octaves: Int                   // transformoctaves (기본 3)
    public let inputScale: Float              // transforminputscale (기본 1)
    /// **`flags` — 클램프 비트 둘이 전부다.** 파스 저장 `[op+0x1c]`, VM `[r14+0x2c]`.
    ///
    /// **[2026-08-21 실측 — 종전에는 이 필드가 아예 없었다.]** 직접 다시 뜬 근거:
    ///   · 파스 — `remapvalue` 분기에서 `operator[]`(`0x140087640` @`0x1401ce829`) →
    ///     **`asUInt`(`0x140085f70`) 직독** @`0x1401ce831` → `mov dword ptr [rsi+0x1c], eax`
    ///     @`0x1401ce83d`. **`isNumeric`(`0x140088880`) 게이트가 없다** — 브리프 함정 18 그대로
    ///     `{"flags": true}` 는 1 로 들어온다.
    ///     (함정 16: `lea rdx,"flags"` 는 `0x1401ce803` 인데 그 **바로 뒤**의
    ///      `mov [rsi+0x14], eax` 는 앞 키 `transformfunction` 의 스토어다. 한 칸 밀린다.)
    ///   · 소비 — VM opid 19 핸들러가 `[r14+0x2c]` 를 **정확히 두 번** 읽는다:
    ///     `mov ecx,[r14+0x2c]`(`0x140244986`) · `movzx r9d, byte [r14+0x2c]`(`0x140244996`).
    ///     bit0 은 `and r9b,1`(`0x1402449a0`) → 정규화 직후 `t` 클램프 게이트
    ///     (`test r9b,r9b` `0x1402450be`/`0x140245105`), bit1 은 `shr ecx,1`(`0x140244a21`) +
    ///     `and cl,1`(`0x140244a2a`) → 출력 매핑 직후 클램프 게이트(`test cl,cl` `0x140245791`).
    ///     페이드창 변종(opid 39)도 같은 모양이다(`0x140246fc9`·`0x140246fd9`·`0x140246fe3`,
    ///     `shr ecx,1` `0x140247075` · `and cl,1` `0x14024707e`).
    ///     **오퍼레이터 VM 전체(`0x14023fbc0`–`0x14024be38`)에서 `[r14+0x2c]` 를 읽는 자리는 그
    ///     넷뿐이다** — 곧 **bit2 이상은 죽어 있다**.
    ///   · 부재 기본 = **int 1**. `remapvalue` 주입기(`0x1401bfbb0`–`0x1401c0080`)의 키 목록에
    ///     `flags` 가 없고, 대신 꼬리에서 공유 주입기로 **점프**한다(`jmp 0x1401d8040`
    ///     @`0x1401c001a`; 짝인 `remapinitialvalue` 주입기는 @`0x1401bc91a`).
    ///     이미지 전체에서 `0x1401d8040` 으로 오는 `call`/`jmp` 는 **그 둘뿐**이다.
    ///     그 함수는 `find("flags")`(`0x1401d8057`)가 노드를 찾으면 아무것도 안 하고
    ///     (`jne 0x1401d810b`), 없을 때만 타입 태그 1(int, `0x1401d8071`)에 값 1
    ///     (`mov qword ptr [rax], 1` `0x1401d809d`)을 심는다.
    ///
    /// 기본 1 의 뜻: **`t` 는 기본으로 잘리고 출력은 기본으로 안 잘린다.** 동봉 자산이 정확히 그
    /// 규약에 기댄다 — `rain_screen` 의 `simplexnoise` 항목은 `flags` 를 안 쓰면서
    /// `outputrangemin:"-100 -50 0"`/`outputrangemax:"100 -500 0"` 을 쓰고(출력 클램프가 켜져
    /// 있으면 전부 죽는다), 같은 파일의 `fbmnoise` 항목만 `flags: 3` 으로 둘 다 켠다.
    public let flags: Int
    public let outMin: Vec3                   // outputrangemin (스칼라 브로드캐스트)
    public let outMax: Vec3                   // outputrangemax
    /// `inputrangemin` / `inputrangemax` — 입력 신호를 [0,1] 로 정규화하는 **구간**이다.
    ///
    /// **[2026-08-21 실측 — 종전 파스가 이 둘을 통째로 안 읽었다.]** 짝인 `outputrange*` 는
    /// 읽으면서 입력 구간만 빠져 있었고, 그 결과 입력이 언제나 `[0,1]` 로 가정됐다
    /// (`ParticleSimulator.remapEval` 2단계 `clamp(x,0,1)`). 동봉 자산이
    /// `inputrangemin:150 / inputrangemax:200`(거리 단위)으로 좁히는 자리에서는 리맵이 통째로
    /// 뭉개진다 — 150 이상이 전부 1 로 포화한다.
    ///
    /// 주입기(부재 기본):
    ///   오퍼레이터 `0x1401bfbb0`–`0x1401c0080` — `inputrangemin` 게이트 `find`@0x1401bfc48,
    ///     부재 시 `mov qword ptr [rax], rbp`(rbp=0) @0x1401bfc8c → **int 0**;
    ///     `inputrangemax` 게이트 `find`@0x1401bfd3b, 부재 시
    ///     `mov qword ptr [rax], 1` @0x1401bfd76 → **int 1**.
    ///   이니셜라이저 `0x1401bc4b0`–`0x1401bc980` — 같은 구조·같은 상수
    ///     (0x1401bc58c → 0 · 0x1401bc676 → 1). 두 주입기는 키 목록도 순서도 동일하다.
    ///
    /// 리더는 `outputrange*` 와 **완전히 같은** vec3-또는-스칼라 경로다(문자열 `"x y z"` 3성분,
    /// 아니면 `asFloat` 1개를 3성분 브로드캐스트):
    ///   `remapinitialvalue`(이니셜라이저) `inputrangemin`@0x1401ca89d → `[init+0x18..0x20]`,
    ///     `inputrangemax`@0x1401ca9eb → `[init+0x24..0x2c]`
    ///   `remapvalue`(오퍼레이터) `inputrangemin`@0x1401ce836 · `inputrangemax`@0x1401ce98c
    ///
    /// 런타임은 파스 시각에 **역수를 미리 굽는다**(오퍼레이터 레코드, 페이로드 기준):
    ///   `span = inputrangemax − inputrangemin`(vec3 sub 0x14005f0a0, 호출 @0x1401ceaf0)
    ///   성분이 **정확히 0** 이면 `0x34000000`(= 2⁻²³ ≈ 1.1920929e-07)으로 치환(0x1401cedf3)
    ///   `rcpps` → 페이로드 `+0x50/+0x60/+0x70`(0x1401cee4a·0x1401cee5a·0x1401cee6a),
    ///   `inputrangemin` 자체는 `+0x20/+0x30/+0x40`(0x1401cee1a·0x1401cee2a·0x1401cee3a)
    /// VM opid 19 핸들러(`0x140244874`–`0x140246ec0`)가 그걸로
    ///   `t = (x − inputrangemin) · rcp(span)` (`subps`@0x1402450fa · `mulps`@0x1402450fd,
    ///    3성분 판은 0x140245096–0x1402450b2)
    /// 을 계산하고, **`flags & 1` 일 때만** `[0,1]` 로 클램프한다
    /// (`minps` 1.0 @0x14024510a · `maxps` 0 @0x140245117; 게이트 `and r9b,1` @0x1402449a0).
    ///
    /// 기본 `(0,0,0)`/`(1,1,1)` 이면 `t = x` 라 종전 동작과 같다 — **키를 안 쓰는 자산은 무회귀**다.
    ///
    /// **[2026-08-21] 시뮬 배선 완료.** `ParticleSimulator.remapNormalizeInput(_:_:)` 이 위 식을
    /// 그대로 걸고, `remapEval` 이 입력 신호와 `transforminputscale` **사이**에서 부른다
    /// (실물도 정규화가 transform 디스패치 `0x14024512c` 앞이다). 종전에는 이 두 필드를 파스만
    /// 하고 아무도 읽지 않아, 프리뷰 씬의 `inputrangemin:150`/`inputrangemax:200` 같은 값이
    /// `.none` transform 의 `[0,1]` 클램프에 통째로 뭉개졌다.
    ///
    /// **[2026-08-21 해소] `flags & 1` 게이트도 이제 옮겼다.** 종전 이 자리에 남아 있던
    /// "**[미해결]** — `RemapSpec` 이 `flags` 를 안 들고 있다" 는 위 `flags` 필드가 닫는다.
    /// `remapEval` 은 `t` 를 `flags & 1` 일 때만 자르고(`0x1402450be`/`0x140245105`),
    /// 출력은 `flags & 2` 일 때만 자른다(`0x140245791`). 다만 **`input` 부재(=`RemapInput` nil,
    /// Waple 레거시 노이즈 클록)에서는 bit0 을 걸지 않는다** — 그 신호는 실물의
    /// `lifetimefraction`(주입 기본) 이 아니라 유계가 아닌 대체물이라, 자르면 파형이 얼어붙는다.
    /// 그 갭 자체는 `input` 필드 주석의 **[미해결]** 그대로다.
    public let inMin: Vec3                    // inputrangemin (부재 int 0 → (0,0,0))
    public let inMax: Vec3                    // inputrangemax (부재 int 1 → (1,1,1))
    /// blendinstart/end · blendoutstart/end. 실물 RVA 는 **0x48f850/0x48f860/0x48f870/0x48f880**
    /// (종전 주석의 0x48e650–0x48e680 은 어긋난 주소다). 부재 기본은 0/0/**1**/**1** 이고
    /// 유도·게이트는 `BlendWindow` 주석 참조 — 종전의 "전부 0 이면 무창" 은 기본값부터 틀렸다.
    public let blendInStart: Float
    public let blendInEnd: Float
    public let blendOutStart: Float
    public let blendOutEnd: Float
    public let inputCP0: Int                  // inputcontrolpoint0 (기본 0)
    public let inputCP1: Int                  // inputcontrolpoint1 (기본 1)
    public let outputCP0: Int                 // outputcontrolpoint0/1 — 파스·보존 전용(소비처 보류)
    public let outputCP1: Int
    /// **레거시 별칭(읽기 뷰) — 실물 키가 아니다.** `wallpaper64.exe` 에 `component` 라는 독립 키
    /// 문자열이 **없다**(ASCII·UTF-16LE 전수 0건; 있는 것은 `inputcomponent`@`0x14048f760` 과
    /// `outputcomponent`@`0x14048f810` 뿐이고 둘 다 `lea rdx` 로 실제 적재된다). 동봉 도달도 0건이다.
    /// 0=x / 1=y / 2=z 라는 종전 표현을 `inputComponent` 에서 되푼 것뿐이다.
    public var component: Int {
        switch inputComponent {
        case .y: return 1
        case .z: return 2
        default: return 0
        }
    }
    /// 네 키에서 유도한 페이드 창. 게이트 판정까지 포함한다.
    public var blendWindow: BlendWindow {
        BlendWindow(inStart: blendInStart, inEnd: blendInEnd,
                    outStart: blendOutStart, outEnd: blendOutEnd)
    }
    /// 정본 이니셜라이저 — 실물의 세 축을 그대로 받는다.
    public init(outputChannel: RemapChannel, operation: RemapOperation,
                outputComponent: RemapComponent = .all, inputComponent: RemapComponent = .all,
                verb: RemapVerb? = nil,
                input: RemapInput?, transform: RemapTransform?, octaves: Int, inputScale: Float,
                // 부재 기본은 **int 1**(공유 주입 꼬리 `0x1401d8040`) — 직접 조립한 def 도
                // 그 기본을 받아야 파스 경로와 관측이 같다.
                flags: Int = RemapValueMath.InjectedDefault.flags,
                outMin: Vec3, outMax: Vec3,
                blendInStart: Float, blendInEnd: Float, blendOutStart: Float, blendOutEnd: Float,
                inputCP0: Int, inputCP1: Int, outputCP0: Int, outputCP1: Int,
                inMin: Vec3 = Vec3(x: 0, y: 0, z: 0), inMax: Vec3 = Vec3(x: 1, y: 1, z: 1)) {
        self.outputChannel = outputChannel; self.operation = operation
        self.outputComponent = outputComponent; self.inputComponent = inputComponent
        self.verb = verb ?? RemapSpec.fusedVerb(outputChannel, operation)
        self.input = input
        self.transform = transform; self.octaves = octaves; self.inputScale = inputScale
        self.flags = flags
        self.outMin = outMin; self.outMax = outMax
        self.inMin = inMin; self.inMax = inMax
        self.blendInStart = blendInStart; self.blendInEnd = blendInEnd
        self.blendOutStart = blendOutStart; self.blendOutEnd = blendOutEnd
        self.inputCP0 = inputCP0; self.inputCP1 = inputCP1
        self.outputCP0 = outputCP0; self.outputCP1 = outputCP1
    }

    /// **레거시 호환 이니셜라이저.** 융합 동사 하나로 (채널, 산술) 두 축을 세운다.
    ///
    /// `operation:` 인자는 **축으로 쓰이지 않는다** — 융합 동사가 이미 산술을 담고 있어서
    /// (`.addVelocity` = velocity + add) 둘이 어긋나면 동사가 이긴다. 직접 조립한 def 와
    /// 기존 테스트가 `RemapSpec(verb: .addVelocity, …, operation: .remap, …)` 처럼 산술 자리를
    /// 무의미하게 채워 두고 있었고, 그때 기대되는 동작은 언제나 **동사 쪽**이었다.
    /// `component:` 는 `inputComponent` 로 간다(0=x/1=y/2=z, 그 밖은 `.all`).
    public init(verb: RemapVerb, input: RemapInput?, operation: RemapOperation,
                transform: RemapTransform?, octaves: Int, inputScale: Float,
                flags: Int = RemapValueMath.InjectedDefault.flags,
                outMin: Vec3, outMax: Vec3,
                blendInStart: Float, blendInEnd: Float, blendOutStart: Float, blendOutEnd: Float,
                inputCP0: Int, inputCP1: Int, outputCP0: Int, outputCP1: Int, component: Int,
                // 뒤에 붙인 이유는 순서 호환뿐이다 — 의미상으로는 outMin/outMax 의 짝이다.
                inMin: Vec3 = Vec3(x: 0, y: 0, z: 0), inMax: Vec3 = Vec3(x: 1, y: 1, z: 1)) {
        let axes = RemapSpec.axes(of: verb)
        self.init(outputChannel: axes.channel, operation: axes.operation,
                  outputComponent: .all,
                  inputComponent: RemapSpec.legacyComponent(component),
                  verb: verb, input: input, transform: transform, octaves: octaves,
                  inputScale: inputScale, flags: flags, outMin: outMin, outMax: outMax,
                  blendInStart: blendInStart, blendInEnd: blendInEnd,
                  blendOutStart: blendOutStart, blendOutEnd: blendOutEnd,
                  inputCP0: inputCP0, inputCP1: inputCP1,
                  outputCP0: outputCP0, outputCP1: outputCP1, inMin: inMin, inMax: inMax)
    }

    /// 융합 동사 → (채널, 산술). 실물엔 이 방향의 표가 없다 — Waple 어휘의 되풀이다.
    public static func axes(of verb: RemapVerb) -> (channel: RemapChannel, operation: RemapOperation) {
        switch verb {
        case .setVelocity:         return (.velocity, .remap)
        case .addVelocity:         return (.velocity, .add)
        case .multiplySpeed:       return (.speed, .multiply)
        case .setOpacity:          return (.opacity, .remap)
        case .multiplyOpacity:     return (.opacity, .multiply)
        case .setColor:            return (.color, .remap)
        case .multiplyColor:       return (.color, .multiply)
        case .setSize:             return (.size, .remap)
        case .multiplySize:        return (.size, .multiply)
        case .setRotation:         return (.rotation, .remap)
        case .addRotation:         return (.rotation, .add)
        case .setAngularVelocity:  return (.angularSpeed, .remap)
        case .addAngularVelocity:  return (.angularSpeed, .add)
        }
    }

    /// (채널, 산술) → 융합 동사. 대응 이름이 없는 조합은 nil 이다(실물엔 융합 이름이 없다).
    public static func fusedVerb(_ channel: RemapChannel, _ operation: RemapOperation) -> RemapVerb? {
        switch (channel, operation) {
        case (.velocity, .remap):        return .setVelocity
        case (.velocity, .add):          return .addVelocity
        case (.speed, .multiply):        return .multiplySpeed
        case (.opacity, .remap):         return .setOpacity
        case (.opacity, .multiply):      return .multiplyOpacity
        case (.color, .remap):           return .setColor
        case (.color, .multiply):        return .multiplyColor
        case (.size, .remap):            return .setSize
        case (.size, .multiply):         return .multiplySize
        case (.rotation, .remap):        return .setRotation
        case (.rotation, .add):          return .addRotation
        case (.angularSpeed, .remap):    return .setAngularVelocity
        case (.angularSpeed, .add):      return .addAngularVelocity
        default:                         return nil
        }
    }

    /// 레거시 `component:`(0=x/1=y/2=z) → 축. 그 밖은 실물 기본 `.all`.
    static func legacyComponent(_ i: Int) -> RemapComponent {
        switch i {
        case 0: return .x
        case 1: return .y
        case 2: return .z
        default: return .all
        }
    }
}

/// F622: 실물 def 최상위 "animationmode"(스프라이트시트 재생 모드). 부재/미지 = frametime 기반
/// 기본 재생(기존 폴터). sequence = 수명에 걸쳐 순차 재생(×sequencemultiplier — 프레임 수가
/// 필요해 렌더 경로 소비, 본 갭에서는 파스·보존), randomframe = 스폰 시 랜덤 프레임 1개 고정
/// (시뮬이 p.frame 을 스폰 확정 → 정지 파티클의 프레임 깜빡임 해소).
public enum ParticleAnimationMode: String, Equatable {
    case sequence
    case randomframe
}

/// F626: 실물 렌더러 "orientation"(공식 문서: screen=기본 빌보드, upright=Y축 고정, fixed=축 고정).
/// 파스·보존 전용 — 실제 쿼드 배향은 WapleRender 경로 소비(본 갭 스코프 밖).
public enum ParticleOrientation: Equatable {
    case screen
    case upright
    case fixed(axis: Vec3)
}

/// 파티클 렌더러. sprite = 빌보드 쿼드. F790 부터 분화 — rope/ropeTrail 만 위치 히스토리 리본,
/// spriteTrail 은 WE 공식 의미(속도 방향 신장 쿼드 — spriteTrailStretch 참고)로 정정.
/// isTrail 은 3D 경로 호환을 위해 spriteTrail 을 여전히 포함(2D 경로만 신장 쿼드로 분기).
public enum RendererKind: Equatable {
    case sprite
    case spriteTrail(maxLength: Float, length: Float, minLength: Float)
    case rope(subdivision: Int)
    case ropeTrail(length: Float, subdivision: Int)
    case unsupported(String)

    /// 히스토리 리본 계열인가. spriteTrail 은 2D 경로에선 F790 신장 쿼드로 분기하고
    /// 리본을 그리지 않는다 — 이 플래그는 3D 경로 소비·refract 제외 판정 호환으로 유지.
    public var isTrail: Bool {
        switch self {
        case .spriteTrail, .rope, .ropeTrail: return true
        default: return false
        }
    }

    /// C4-(iii): REFRACT 디스패치 게이트 전용 — rope/ropeTrail(위치 히스토리 리본)만 배제한다.
    /// spriteTrail(F790 신장 쿼드)은 sprite 와 동형의 쿼드 지오메트리라 REFRACT 정접 대상(코퍼스
    /// additive+REFRACT 10씬 중 rain_on_the_glass1 등 spriteTrail 실측) — isTrail(위, 벡터
    /// reservation/appendRibbon 분기용)과 달리 spriteTrail 을 false 로 분리한다.
    public var isRopeTrail: Bool {
        switch self {
        case .rope, .ropeTrail: return true
        default: return false
        }
    }

    /// 리본에 보관할 위치 히스토리 샘플 수(step 당 1샘플, captureFrames=30fps 가정).
    /// spriteTrail=maxlength(세그먼트 수 근사), ropeTrail=length(초)×30, rope=subdivision(F629,
    /// 부재/0 시 종전 고정 16). F625: 캡 24→240 — maxlength 100/ropetrail 수초 트레일이 24샘플
    /// (30fps 0.8초)로 절단됐다. WE spritetrail 의 length 는 "speed×length 신장" 의미(공식 문서)라
    /// 샘플 수에 쓰지 않는다(속도-신장 렌더 = F790 에서 2D 경로 소비. 히스토리는 3D 경로 호환으로 유지).
    public var trailSampleCount: Int {
        func clamp(_ v: Int) -> Int { min(240, max(4, v)) }
        func clampedRounded(_ value: Float) -> Int? {
            guard value.isFinite, value > 0 else { return nil }
            if value >= 240 { return 240 }
            return clamp(Int(value.rounded()))
        }
        switch self {
        case let .spriteTrail(maxLength, _, _):
            return clampedRounded(maxLength) ?? 8
        case .rope:
            // **[2026-08-20]** 종전엔 `subdivision` 을 샘플 수로 썼다(F629). 그 매핑은 WE 근거가
            // 없다 — 실물 `subdivision` 은 커브 세분 횟수([0,32] 클램프)이지 히스토리 길이가
            // 아니다. 이제 주입 기본이 4 로 확정됐으므로 그 값을 그대로 흘리면 부재 11건의
            // 샘플이 16 → 4 로 **눈에 보이게 줄어든다** — 근거 없는 매핑에 새 정밀도를 얹는 꼴이다.
            // 리본 지오메트리를 실측할 때까지 대역값 16 을 유지한다.
            return 16
        case let .ropeTrail(length, subdivision):
            return clampedRounded(length * 30) ?? clampedRounded(Float(subdivision)) ?? 12
        default:
            return 0
        }
    }

    /// spritetrail = "속도 방향으로 신장된 쿼드". **WE 가 셰이더 원문을 동봉한다** —
    /// `assets/shaders/common_particles.h`:
    ///
    /// ```glsl
    /// float trailLength = length(localVelocity);
    /// localVelocity /= trailLength;
    /// up = localVelocity * max(g_RenderVar0.z, min(trailLength * g_RenderVar0.x, g_RenderVar0.y));
    /// ```
    /// 그리고 `ComputeParticlePosition` 이 두 축 모두에 `positionAndSize.w`(= size)를 곱한다:
    /// ```glsl
    /// positionAndSize.xyz + (positionAndSize.w * right * (uvs.x-0.5)
    ///                      - positionAndSize.w * up   * (uvs.y-0.5) * textureRatio)
    /// ```
    /// 비-트레일 경로에서 `up` 은 단위벡터이므로, 트레일의 `up` 크기가 곧 **size 배수**다.
    /// `g_RenderVar0 = (length, maxlength, minlength)` — 클램프 순서가 `max(min, min(·, max))` 라
    /// `minlength > maxlength` 면 minlength 가 이긴다.
    ///
    /// **[2026-08-20] H3 핫픽스를 되돌린다.** H3 는 `length` 부재 시 신장을 항등 1 로 돌렸고
    /// 근거를 "length 는 speed 의 유일한 승수라 부재 시엔 신장 자체가 정의되지 않는다" 로 적었다.
    /// 그 전제가 틀렸다 — 주입기 0x1401c0af0 이 부재에도 `length` 에 **0.05**(0x1401c0b55),
    /// `maxlength` 에 **10.0**(0x1401c0c13)을 심으므로 신장은 언제나 정의된다.
    ///
    /// H3 가 관측한 회귀(rain_on_the_glass 흰 스미어)의 실제 원인은 그 직전 폴백
    /// `mul = 1` → `s = speed`(수백)였다. `s = speed·0.05` 는 그보다 20배 작다 — 즉 H3 는
    /// **한 번도 시험되지 않은 값**을 두고 반대편 극단(무신장)으로 넘어간 것이다. 다만
    /// `maxlength = 6` 인 그 프리셋은 실물에서도 speed 120 부터 포화하므로 **WE 자신이 굵은
    /// 스트릭을 그린다** — H3 가 "명백한 회귀" 로 판정한 비교 대상은 WE 가 아니라 Waple 의 옛
    /// 리본 구현이었다.
    ///
    /// 결과적으로 `length` 부재 13건 · `maxlength` 부재 11건(동봉 44 중)의 **그림이 달라진다** —
    /// Mac 골든 재검토 대상이다. 근거가 바이트(주입기)와 WE 동봉 셰이더 원문 둘이라, 관측
    /// 판단(옛 구현과의 비교)보다 우선한다.
    public func spriteTrailStretch(speed: Float) -> Float {
        guard case let .spriteTrail(maxLength, length, minLength) = self else { return 1 }
        // 셰이더 원문 그대로: max(minlength, min(speed·length, maxlength)).
        // 종전엔 `min`/`max` 순서가 반대였고(minlength > maxlength 에서 갈린다),
        // `maxLength <= 0` 을 1 로 바꿔치는 보정이 있었다 — 실물은 그 값을 그대로 써서
        // 신장 0(퇴화 쿼드)을 만든다. 동봉 저작값에 0 은 없다(2·3·20·1.5).
        return max(minLength, min(speed * length, maxLength))
    }
}

public enum BlendKind: Equatable { case additive, translucent, alphaToCoverage }

public struct ParticleMaterial: Equatable {
    /// Source is resolved by the renderer from the mounted package. Keep empty texture
    /// slots in place and resolve user bindings with the same precedence as image passes.
    public struct Shader: Equatable {
        public let name: String
        public let combos: [String: Int]
        public let constants: [String: [Float]]
        public let textures: [String?]
    }
    public private(set) var shader: Shader?
    public let textureName: String?
    public let blend: BlendKind
    /// REFRACT 콤보(스크린 굴절): 노멀맵(normalTextureName=textures[1]) 의 xy 로 씬 컬러 타깃을 재샘플해 곱한다.
    public let refract: Bool
    public let normalTextureName: String?
    public let refractAmount: Float   // g_RefractAmount (WE 기본 0.05)
    /// M(④): combos.FOG(genericparticle.frag/genericropeparticle.frag 기본 1 — 명시 0 만 씬 포그 제외).
    /// 메시 경로(SceneRenderer3D.loadMesh3DMaterial `foggy`)와 동일 기본값·게이트 규약.
    public let foggy: Bool
    /// C4-(ii): g_Overbright(genericparticle.frag/genericropeparticle.frag — material 유니폼,
    /// 기본 1.0, range [0,5]). RGB 만 곱(알파 제외). 기본 1 이면 렌더 비트동일(무회귀).
    public let overbright: Float
    public init(textureName: String?, blend: BlendKind,
                refract: Bool = false, normalTextureName: String? = nil, refractAmount: Float = 0.05,
                foggy: Bool = true, overbright: Float = 1) {
        self.textureName = textureName; self.blend = blend
        self.refract = refract; self.normalTextureName = normalTextureName; self.refractAmount = refractAmount
        self.foggy = foggy; self.overbright = overbright
    }

    public static func parse(_ json: [String: Any], userProps: [String: Any] = [:]) -> ParticleMaterial {
        guard let passes = json["passes"] as? [Any], let p0 = passes.first as? [String: Any] else {
            return ParticleMaterial(textureName: nil, blend: .translucent)
        }
        let blend: BlendKind
        switch (p0["blending"] as? String)?.lowercased() {
        case "additive": blend = .additive
        case "alphatocoverage": blend = .alphaToCoverage
        default: blend = .translucent
        }
        // Slots are positional. A missing albedo uses the white fallback and must not
        // promote a normal or a later mask into texture 0.
        let slots = p0["textures"] as? [Any] ?? []
        func textureName(_ index: Int) -> String? {
            guard slots.indices.contains(index), let name = slots[index] as? String, !name.isEmpty else { return nil }
            return name
        }
        let albedo = textureName(0)
        // combos.REFRACT==1 + textures[1] 노멀맵 + constantshadervalues.ui_editor_properties_refract_amount.
        // 콤보 값은 이 파일의 pint 로 읽는다(종전 `as? NSNumber`.intValue 직접 캐스트 — 헬퍼 우회).
        // 파티클 규약은 **문자열 스칼라 거부·언랩 없음**(이 파일의 `pint`/`strictInt` 헬퍼 주석)이라
        // pint = strictInt 를 쓴다 —
        // 씬 경로(SceneDocument 의 intVal)처럼 "1" 을 받아주지 않는 것은 이 파일의 의도된 계약이다.
        var refractComboRaw: Any? = nil
        if let combos = p0["combos"] as? [String: Any] { refractComboRaw = combos["REFRACT"] }
        let refract = pint(refractComboRaw) == 1
        let normalName = textureName(1)
        var refractAmount = pfloat((p0["constantshadervalues"] as? [String: Any])?["ui_editor_properties_refract_amount"]) ?? 0.05
        // C⑦a: usershadervalues — {JSON 키=user property 키, JSON 값=셰이더 상수 토큰}(SceneDocument
        // 이미지 레이어 경로와 동일 방향 정정). 파스 시점에 userProps 룩업(런타임 변경은 정적 해석).
        if let usv = p0["usershadervalues"] as? [String: Any] {
            for (userKey, v) in usv {
                guard let token = v as? String, token == "ui_editor_properties_refract_amount" else { continue }
                if let raw = userProps[userKey], let f = pfloat(raw) { refractAmount = f }
            }
        }
        // M(④): FOG 콤보 기본 1(WE 선언) — 명시 0 만 제외. 메시 경로(SceneRenderer3D:608)와 동일하게
        // 키 대소문자 무시(REFRACT 는 기존 정확일치 관례 보존 — 섞지 않음).
        var foggy = true
        if let combos = p0["combos"] as? [String: Any],
           let v = combos.first(where: { $0.key.lowercased() == "fog" })?.value {
            foggy = ((v as? NSNumber)?.intValue ?? 1) != 0
        }
        // C4-(ii): constantshadervalues.ui_editor_properties_overbright(refract_amount 와 동일 파스 패턴).
        // 미명시 시 WE 기본 1.0(무변화 — 60씬 중 값이 다른 씬만 실질 변화).
        let overbright = pfloat((p0["constantshadervalues"] as? [String: Any])?["ui_editor_properties_overbright"]) ?? 1
        var result = ParticleMaterial(textureName: albedo, blend: blend,
                                      refract: refract && normalName != nil, normalTextureName: normalName,
                                      refractAmount: refractAmount, foggy: foggy, overbright: overbright)
        result.shader = SceneDocument.particleShader(p0, userProps: userProps)
        return result
    }
}

// MARK: - 자식 시스템 링크 (실물 children[] — 107링크 실측)

/// 자식 발화 방식. 실물 type: eventfollow(부모 파티클 추종) / 무type·static(상시, 링크 origin 고정) /
/// eventspawn(부모 스폰 지점 1회) / eventdeath(부모 사망 지점 1회 — rain splash).
public enum ChildTrigger: Equatable { case always, follow, spawnBurst, deathBurst }

public struct ChildLink: Equatable {
    public let def: ParticleSystemDef
    public let trigger: ChildTrigger
    public let maxInstances: Int
    public let probability: Float
    public let origin: Vec3
    /// `children[].controlpointstartindex` — 자식 시스템이 부모 CP 배열을 볼 때의 **시작 인덱스**.
    ///
    /// **[2026-08-21 실측]** 주입기 `0x1401c1430`–`0x1401c179d`(children 바인더:
    /// `origin`·`angles`·`scale`·`probability`(1.0)·`maxcount`(10)·`type`·**`controlpointstartindex`**·
    /// `flags`)가 `xor r8d, r8d`(0x1401c1720) → `H_INT`(0x1401d7be0, 호출 @0x1401c172d)로
    /// **기본 0** 을 심는다(키 `lea`@0x1401c1723). 리더는 `lea`@0x1401d09c4 →
    /// `asUInt`(0x140085f70 @0x1401d09d6) → 자식 디스크립터 `[+0x4f8]`(0x1401d09db).
    ///
    /// 동봉 도달 14건(파일 8) 중 **12건이 JSON `null`** 이다 — `asUInt(null) = 0` 이라 원본에서도
    /// 0 으로 접힌다. 여기서도 `pint(null) = nil → 0` 이라 같은 결과다(기본 0 폴백 필수).
    /// 값이 실린 2건은 `thunderbolt_child_spawner` 의 `1`(preview 사본 포함).
    /// `ParticleSimulator.stepChildren`가 매 프레임 이 슬롯부터 부모 파티클 위치를 공급한다.
    /// 현재 런타임 CP를 직접 읽는 `mapsequencebetweencontrolpoints`·CP remap 입력·
    /// `maintaindistancebetweencontrolpoints`가 이 값을 소비한다. 파스 때 target을 굽는 다른 CP
    /// 베이크 target 오퍼레이터도 runtime CP 이동분을 합성한다. 부모→자식 비항등 mixed-space
    /// 4×4 변환만 현재 3×3+translation 모델의 별도 잔여다.
    public let controlPointStartIndex: Int
    /// `children[].flags` — **`controlPointStartIndex` 의 게이트**다. bit0 이 서야 자식 CP 피드가 켜진다.
    ///
    /// **[2026-08-21 실측]** 파스는 `controlpointstartindex` **바로 앞** 자리다 — 같은 children
    /// 리더 안에서 키 `lea "flags"`@`0x1401d09a3` → `find`(`0x140086de0` @`0x1401d09aa`) →
    /// `asUInt`(`0x140085f70` @`0x1401d09b2`) → 자식 디스크립터 `[rbp+0x4f4]`(= 링크 `+0x64`,
    /// 스토어 `0x1401d09be`). 형제 `controlpointstartindex` 는 `+0x68`(`0x1401d09db`)이다.
    /// 주입 기본은 **0**(`xor r8d,r8d`@`0x1401c1732` → `H_INT`@`0x1401c173f`, 키 `lea`@`0x1401c1735`).
    /// **함정 16 자리다** — 인접 `lea` 로 귀속하면 `controlpointstartindex` 의 `xor`@`0x1401c1720`
    /// 를 `flags` 것으로 잘못 읽는다. 두 쌍을 각각 떠서 확인했다.
    ///
    /// 실물 소비는 두 겹 게이트다(`docs/re/particle-control-points.md` §6):
    ///   ① 자식 스폰 `0x14022c3c0`: `test byte [링크+0x64],1`@`0x14022cccb` 가 서면
    ///      `or byte [sys+0x3f6],1`@`0x14022ccd1`(피드 on) · `mov [sys+0x44],8`@`0x14022ccda`
    ///      (**자식 CP 개수를 8 로 강제**) · `movzx [링크+0x68]`@`0x14022cce3` → `[sys+0x3f5]`.
    ///      서지 않으면 `and byte [sys+0x3f6],0xfe`@`0x14022ccf8` 로 끈다.
    ///   ② 매 프레임 피드 `0x14022a580`–`0x14022a898`: 진입 즉시 `test byte [rdx+0x64],1`
    ///      @`0x14022a593` → 아니면 반환(`je 0x14022a883`). 통과하면 슬롯 `edx = [링크+0x68]`
    ///      @`0x14022a710` 부터 `edx < 8` 인 동안, **살아 있는** 부모 파티클
    ///      (lifetime != 0 — `ucomiss`@`0x14022a749`)의 위치를 변환해 자식 CP `+0x30/+0x34/+0x38`
    ///      에 채운다. CP 자신의 `flags & 0x10005` 이면 그 슬롯은 건너뛰는데
    ///      (`test dword [r9+r8+0xc0],0x10005`@`0x14022a765`) **`edx` 를 전진시키지 않아**
    ///      (`inc edx` 는 `0x14022a787`, 스킵 경로는 `0x14022a81d`) 배정이 그 슬롯에서 정체한다.
    ///
    /// 동봉/설치 코퍼스 도달: `children[].flags` bit0 이 선 링크 **4건**, `controlpointstartindex`
    /// 에 값이 실린 것 **2건**(`thunderbolt_child_spawner` 계열).
    ///
    /// **[해소 2026-08-31]** 런타임 CP 작업 배열을 mapsequence·remap·maintain-between이
    /// 직접 읽고, target 베이크형 attract/vortex/maintain/reduce는 정적 target에 live CP
    /// 이동분을 합성한다. 남은 것은 비항등 mixed-space 부모→자식 transform-stack 4×4 변환이다.
    public let flags: Int
    public init(def: ParticleSystemDef, trigger: ChildTrigger, maxInstances: Int,
                probability: Float, origin: Vec3, controlPointStartIndex: Int = 0,
                flags: Int = 0) {
        self.def = def; self.trigger = trigger; self.maxInstances = maxInstances
        self.probability = probability; self.origin = origin
        self.controlPointStartIndex = controlPointStartIndex
        self.flags = flags
    }
    /// 자식 CP 피드 게이트(`flags & 1`) — 실물 `0x14022cccb`/`0x14022a593` 과 같은 판정.
    /// `ParticleSimulator.stepChildren`가 소비한다.
    public var feedsControlPoints: Bool { flags & 1 != 0 }
}

// MARK: - 인스턴스 오버라이드 (scene object "instanceoverride")

/// 씬 오브젝트의 파티클 인스턴스 모디파이어 — 동일 프리셋 def 를 인스턴스별로 다양화하는 장치
/// (실측 127씬/866건: 눈·불티·버블 재사용). 스칼라는 프리셋 값에 곱하는 **배수**(WE 에디터
/// Count/Rate/Size/… 인스턴스 슬라이더 — 실물 shimmering_particles alpha:10 등 >1 도 유효),
/// controlPoints 는 CP 오프셋 **절대 대체**. 씬 규약 값 언랩({user,value}/문자열)은 SceneDocument 책임.
public struct ParticleInstanceOverride: Equatable {
    public var count: Float? = nil      // maxcount·버스트(instantaneous) 배수
    public var rate: Float? = nil       // 이미터 rate 배수
    public var size: Float? = nil
    public var alpha: Float? = nil
    public var speed: Float? = nil      // 초기 속도(velocityrandom/turbulent) 배수
    public var lifetime: Float? = nil
    /// colorn × brightness × color/255 합성 색 배수(0..1 스페이스, 성분별 곱).
    public var colorMultiplier: Vec3? = nil
    /// controlpointN "x y z" — CP 오프셋 절대 대체(id 0..7).
    public var controlPoints: [Int: Vec3] = [:]
    /// `controlpointangleN` "x y z" — CP **프레임 방향** 절대 대체(id 0..7), 단위 **라디안**.
    ///
    /// 인스턴스 디스크립터 등록부 `0x14024d940`–`0x14024e96e` 의 24개 중 17..24번이 이것이고,
    /// 타입 2(vec3) · `instance+0x150 + 12·i` 다(`controlpointangle0` 등록 `0x14024e09f`,
    /// 이후 `0x14024e20a` · `0x14024e375` · `0x14024e498` · `0x14024e5bb` · `0x14024e6de` ·
    /// `0x14024e801` · `0x14024e924`). 짝인 `controlpointN` 은 `+0xf0 + 12·i` 다.
    /// 생성자 `0x14024d760` 이 **`.x` 만** `FLT_MAX`(`0x14024d813`–`0x14024d8a9`)로 깔아
    /// "지정 안 됨" 을 값 0 과 구분한다 — 그래서 위치와 각도는 **서로 독립**으로 지정된다.
    /// 여기서는 Optional 사전 자체가 그 센티널 역할을 한다.
    ///
    /// 소비(런타임): CP 갱신 `0x14022bd40`–`0x14022c30a` 가 `[sys+0x400] + i·0xD0` 레코드의
    /// `+0x80` 부터에 **회전 3행**을 쓰고(`0x14022bfcd`·`0x14022bff6`·`0x14022bfff` /
    /// `0x14022c00b`·`0x14022c031`·`0x14022c03a` / `0x14022c057`·`0x14022c060`·`0x14022c069`),
    /// `+0xb0` 에 위치 행을 쓴다(`0x14022c08f`–`0x14022c0af`). 두 소스가 독립이라
    /// **각도가 CP 위치를 회전시키는 게 아니라 CP 프레임의 방향을 준다**.
    /// 식은 `SceneDocument` 의 오브젝트 `angles`(`setAngles` `0x1401dd630`)와 **완전히 동일** —
    /// `cz·cy, cy·sz, −sy / sy·cz·sx−cx·sz, sy·sz·sx+cx·cz, sx·cy / cx·cz·sy+sx·sz, cx·sz·sy−sx·cz, cx·cy`
    /// (`0x14041a2e0`=cosf, `0x14041a9c0`=sinf). 즉 **라디안 · 파일 순서 (x,y,z) · `Rz(z)·Ry(y)·Rx(x)`**.
    ///
    /// **[확정, 2026-08-21] 소비처를 특정했다 — "미확정" 을 닫는다.** 이 저장소에서 직접 다시 떠서
    /// 확인한 두 곳이고, 둘 다 `+0x00..0x3f`(= base 4×4 를 오브젝트 변환과 합성한 **현재 프레임**
    /// 월드 4×4)를 읽는다:
    ///   ① **이미터 VM**(`0x1402378a0`–`0x14023b33d`) — CP 인덱스를 `imul …,0xd0` 로 잡아
    ///      **행0·행1·행2(회전 3×3)와 행3(위치)을 전부** 읽는다. arm A(`cmp al,1` @`0x140237c18`)는
    ///      행1 `movups` @`0x140237c42` · 행2 @`0x140237c48` · 행3 @`0x140237c54` · 행0 성분
    ///      `0x140237c5a`/`0x140237c5f`/`0x140237c4e`/`0x140237c86`, arm B(`cmp al,2` @`0x14023847f`)는
    ///      행1·행2 @`0x1402384c8`/`0x1402384cd` · 행3 @`0x1402384c2`/`0x1402384d2`/`0x1402384ea` ·
    ///      행0 @`0x140238502`/`0x1402384f6`/`0x1402384d8`. 즉 이미터에 `controlpoint` 를 붙이면
    ///      **방출 원점뿐 아니라 방출 기저(방향)까지 CP 프레임을 탄다**.
    ///   ② **이니셜라이저 opid 13 `mapsequencearoundcontrolpoint`**(`0x14023c4cf`) —
    ///      스냅샷(`0x14024f2d0` @`0x14023c524`, `0x40`바이트)을 `0x1400dd7d0` @`0x14023c537` 로
    ///      **4×4(stride 0x10) → 3×3(stride 0xc)** 축소한 뒤, 그 3×3 으로 페이로드의 기저벡터 셋
    ///      (`[r14+0x2c]`·`[r14+0x38]`·`[r14+0x44]`)을 `0x140184440`(`out = v·M3`)로 돌린다
    ///      (`0x14023c577`/`0x14023c58e`/`0x14023c5a5`). CP 회전을 읽는 유일한 이니셜라이저다.
    /// 오퍼레이터 VM 은 대조군이다 — 스냅샷을 4×4 통째로 뜨고도 `0x14022a120` 으로
    /// `+0x30/+0x34/+0x38`(위치)만 뽑아 쓴다(`docs/re/particle-operator-vm.md` §7).
    ///
    /// **[해소 2026-08-31 · 정적/동적 경로]** 살아 있는 scene override 각도는
    /// `ParticleSystemDef.controlPointFrameAngles`로 분리돼 이미터와 opid 13 두 소비자에 배선됐다.
    /// `{animation:…}` 각도 트랙도 `ParticleSimulator`가 per-step live 프레임으로 갱신한다.
    /// `controlpointN` 위치 트랙도 per-step live 배열을 갱신하고, target 베이크형 네 오퍼레이터는
    /// binding이 보존한 정적 target에 현재 CP 이동분을 합성한다. flags&4 자식은 부모 live 위치/각도를
    /// 이어받는다. object-world/pointer와 비항등 mixed-space 4×4 합성은 별도 경계다.
    /// 동봉/설치 코퍼스 도달은 `controlpointangle1` 6 오브젝트 · `controlpointangle2` 1 오브젝트다
    /// (`docs/re/particle-control-points.md` §8.1).
    public var controlPointAngles: [Int: Vec3] = [:]
    public init() {}
    public var isEmpty: Bool {
        count == nil && rate == nil && size == nil && alpha == nil && speed == nil
            && lifetime == nil && colorMultiplier == nil
            && controlPoints.isEmpty && controlPointAngles.isEmpty
    }
}

// MARK: - 오디오반응 (실측 audioprocessing* — 이미터/이니셜라이저/오퍼레이터 부착, 본 구현은 이미터 rate 스코프)

/// 이미터·오퍼레이터 오디오반응 파라미터(WE audioprocessing*).
///
/// 축약은 **경로마다 다르다.** 셰이더 경로는 구간평균(`pulse.vert` 원문의 `/= (max−min+1)`)이고,
/// CPU 파티클 경로는 구간 **MAX** 다(실물 0x14022a8a0 이 러닝 MAX 를 잡고 나눗셈이 없다 —
/// `AudioResponse.Reduction` 참조). 그 뒤는 같다:
/// smoothstep(bounds) → pow(exponent) → saturate → ×1 = rate 배수(0..1).
/// mode 1..3(L/R/Both평균)만 활성 — 0/부재는 nil(무반응, 기존 rate 유지 → 무음 폴백의 근거).
public struct AudioProcessing: Equatable {
    public let mode: Int
    public let freqStart: Float
    public let freqEnd: Float
    public let bounds: SIMD2<Float>
    public let exponent: Float
    public init(mode: Int, freqStart: Float, freqEnd: Float, bounds: SIMD2<Float>, exponent: Float) {
        self.mode = mode; self.freqStart = freqStart; self.freqEnd = freqEnd
        self.bounds = bounds; self.exponent = exponent
    }

    /// 이미터/오퍼레이터 json 의 audioprocessing* 키 → AudioProcessing. mode 1..3 아니면 nil.
    ///
    /// **[2026-08-20] 기본값을 셰이더 경로에서 유추하지 않는다.** 종전엔 "셰이더 오디오 경로
    /// (SceneRendererResources.audioParams)와 정합" 이라며 freqEnd 15 · exponent 1 을 썼는데,
    /// 파티클 경로는 자체 주입기(0x1401c1e20)를 가지고 값이 다르다. 실측은 아래 각 자리에.
    /// bounds 문자열 `"0.8 1.0"` 의 RVA 는 0x48f3b8 이다 — 종전 `@0x48f3b8` 은 파일 오프셋이고
    /// (+0x1200), "귀속 추정" 표기도 과소였다(태그 4 · len 7 로 확정된다).
    static func parse(_ o: [String: Any]) -> AudioProcessing? {
        guard let mode = strictInt(o["audioprocessingmode"]), mode >= 1, mode <= 3 else { return nil }
        return AudioProcessing(
            mode: mode,
            // 부재 기본값은 전부 주입기 0x1401c1e20 실측이다. 종전엔 freqEnd 15 · exponent 1 로
            // **셰이더 오디오 경로에서 유추**했는데, 파티클 경로는 자체 기본값 집합을 가진다.
            freqStart: strictFloat(o["audioprocessingfrequencystart"]) ?? 0,   // 0x1401c20eb, 값 0
            // **[2026-08-20 정정] 15 가 아니라 1 이다** — `mov r8d, 1` @0x1401c212e → `H_INT`
            // @0x1401c213e. 15 는 23.4Hz–14.7kHz 를 한 덩어리로 뭉개고, 1 은 23.4–187.5Hz
            // 두 밴드만 고른다. 저역 반응이 통째로 달라진다.
            freqEnd: strictFloat(o["audioprocessingfrequencyend"]) ?? 1,
            // 문자열 `"0.8 1.0"`@0x14048f3b8(len 7), 태그 4 — 종전 "귀속 추정" 표기는 과소였다.
            bounds: bounds2(o["audioprocessingbounds"]) ?? SIMD2(0.8, 1.0),
            // **[2026-08-20 정정] 1 이 아니라 2.0 이다** — `movabs rcx, 0x4000000000000000`
            // @0x1401c1f77 → `mov [rax], rcx` @0x1401c1f81 (태그 3 = double).
            exponent: strictFloat(o["audioprocessingexponent"]) ?? 2)
    }
}

/// "min max" 문자열 → SIMD2(앞 두 성분). vec3 파서는 3성분 요구라 2성분 bounds 전용.
private func bounds2(_ v: Any?) -> SIMD2<Float>? {
    guard let s = v as? String else { return nil }
    let parts = s.split(separator: " ").compactMap { Float($0) }
    guard parts.count >= 2 else { return nil }
    return SIMD2(parts[0], parts[1])
}

/// rope/ropetrail 렌더러 확장 키. 파스·모델 노출 전용 — 렌더 소비는 WapleRender 배선 보류.
///
/// **[2026-08-20 전면 정정]** 종전 주석의 스트링 클러스터 `@0x48e9b0–0x48ea18` 은 파일
/// 오프셋이었다(RVA 는 +0x1200 = `0x48fbb0–0x48fc18`; `0x48e9b0` 을 RVA 로 읽으면
/// `"winddirection"` 에 착지한다). 타입·기본값·귀속도 셋 다 틀려 있었다.
///
/// **어느 렌더러가 어느 키를 읽는가** — 각 키 문자열의 lea 참조를 세 핸들러 구간
/// (spritetrail 0x1401cfe16–0x1401cff28 · rope 0x1401cff28–0x1401d00b4 ·
/// ropetrail 0x1401d00b4–0x1401d02d9)으로 갈라 전수 확인했다:
///   · spritetrail = length · maxlength · minlength
///   · rope        = subdivision · uvscale · uvscrolling · **uvsmoothing**
///   · ropetrail   = length · segments · subdivision · uvscale · uvscrolling · **fadealpha · fadesize**
/// 교집합은 uvscale·uvscrolling·subdivision 뿐이다. 종전엔 여섯 키를 두 렌더러에 뭉뚱그려
/// 읽었는데, `uvsmoothing` 은 rope 전용이고 `fade*`/`segments` 는 ropetrail 전용이다.
///
/// **타입** — `fadealpha`/`fadesize`/`uvscrolling`/`uvsmoothing` 은 실수량이 아니라 **불리언
/// 체크박스**다(주입 태그 5, 소비는 비트 세팅). 동봉 자산도 전건 JSON `true`/`false` 리터럴이다
/// (`uvscrolling: true` 8건 · `uvsmoothing: false` 12건 · `fadealpha: true` 4건). Swift 쪽
/// `strictFloat(true)` 가 1.0 을 돌려주는 바람에 "페이드량 1.0" 처럼 보였을 뿐이다.
///
/// **주입 기본값**(부재 시) — rope 주입기 0x1401c0c90 · ropetrail 0x1401c1070:
///   · rope.uvsmoothing = **true**  (태그 5, 값 바이트 1 @0x1401c0dd3) ← 부재 13/25 건이 여기 걸린다
///   · rope.uvscrolling = false     (태그 5, 값 r14b, `xor r14d,r14d` @0x1401c0cc0)
///   · uvscale          = 1         (rope 0x1401c0fd7 / ropetrail `H_INT` r8d=1 @0x1401c13a3)
///   · ropetrail.segments = **4**   (`mov qword [rax], 4` @0x1401c119c, 핸들러 clamp [2,32])
///   · ropetrail.fadealpha/fadesize = false (`H_BOOL` r8d=0 @0x1401c13c5 / 0x1401c13e1)
public struct RopeRenderOptions: Equatable {
    /// ropetrail 전용 · 불리언.
    public var fadeAlpha: Bool = false
    public var fadeSize: Bool = false
    /// rope·ropetrail 공통. 핸들러는 `asFloat` 후 **역수** `1/uvscale` 을 시스템에 싣고,
    /// `uvscale == 0` 이면 아무것도 쓰지 않는다(0x1401d0014 · 0x1401d0285). 여기선 원값을 보존한다.
    public var uvScale: Float = 1
    public var uvScrolling: Bool = false
    /// rope 전용 · 불리언 · **부재 기본 true**.
    public var uvSmoothing: Bool = true
    /// ropetrail 전용.
    public var segments: Int = 4
    public init() {}
}

// MARK: - 주기(periodic) 방출

/// 이미터 주기 방출. RVA 는 전부 실측이다(종전엔 파일 오프셋을 RVA 로 적어 +0x1200 어긋났고,
/// delay 둘은 물음표가 붙은 추정이었다 — `scripts/dev/check-rdata-citations.py` 참조):
/// minperiodicduration @0x48f3c0 · maxperiodicduration @0x48f3d8 · minperiodicdelay @0x48f3f0 ·
/// maxperiodicdelay @0x48f408 · maxtoemitperperiod @0x48f4b8 (0x48f3c0–0x48f4b8 클러스터). [추정] 의미론(WE 에디터 어휘 규약): ON 윈도우(duration 구간 랜덤)
/// 동안 rate/burst 방출(창당 maxtoemitperperiod 상한, 0=무상한) → OFF 딜레이(delay 구간 랜덤) → 반복.
/// rate==0 && burst==0 이면 창 내에 maxtoemitperperiod 를 균등 분배(암시 rate = quota/duration).
/// 키 부재 이미터(nil)는 기존 방출 경로(RNG 드로 순서 포함)와 비트동일.
public struct PeriodicEmission: Equatable {
    public let durationMin: Float   // minperiodicduration
    public let durationMax: Float   // maxperiodicduration (부재 시 0 — 주입 없음)
    public let delayMin: Float      // minperiodicdelay
    public let delayMax: Float      // maxperiodicdelay (부재 시 0 — 주입 없음)
    public let maxPerPeriod: Int    // maxtoemitperperiod (0 = 창 내 상한 없음)
    public init(durationMin: Float, durationMax: Float, delayMin: Float, delayMax: Float, maxPerPeriod: Int) {
        self.durationMin = durationMin; self.durationMax = durationMax
        self.delayMin = delayMin; self.delayMax = delayMax
        self.maxPerPeriod = maxPerPeriod
    }
}

/// 이미터 방출 창 — `emitter[].duration` / `emitter[].delay`(둘 다 **초**).
///
/// **[2026-08-21 실측]** 이 저장소에서 파서·런타임을 명령 단위로 확인했다. 두 키는
/// min/max 쌍이 **아니다** — 각각 스칼라 하나이고, 파서가 그 하나를 레코드의 **두 칸**에
/// 복사한다(작업용 카운트다운 + 원본 보존).
///
/// 파서 `0x1401c1c70`(이미터 base 파서, 페이로드 = 레코드+0x10):
///   `rate`     → `[+0x00]` (0x1401c1ca5)
///   `duration` → `[+0x04]`(0x1401c1cc7) **와 `[+0x0c]`**(0x1401c1cf4 — `eax = [rdi+4]` 재적재)
///   `delay`    → `[+0x08]`(0x1401c1cfa) **와 `[+0x10]`**(0x1401c1cff, 같은 xmm0)
/// 둘 다 `operator[](begin,end)`(0x140086de0) → `asFloat`(0x140086220) 이고 **부재 기본은 0**이다
/// (없는 멤버는 null 로 생기고 `asFloat(null) = 0`). 별도 상수 주입기가 없다.
///
/// > 종전 보고서(`docs/re/bundled-key-coverage.md:273-274`)는 짝을 뒤집어 적었다 —
/// > "`[+4]`/`[+8]` = duration, `[+0x0c]`/`[+0x10]` = delay". 실제는 (`+4`,`+0xc`)=duration ·
/// > (`+8`,`+0x10`)=delay 다. 이 주석이 정본이다.
///
/// 소비(파티클 tick `0x1402378a0`–`0x14023b33d`, `r15` = 이미터 레코드, `xmm8`=0 · `xmm14`=dt):
///   ① 방출 게이트 `0x1402379ea`: `comiss xmm8, [r15+0x18]` → `jb` — **delay > 0 이면 이번 프레임
///      방출 없음**(`[r15+0x18]` = 페이로드 `+0x08`).
///   ② 방출 게이트 `0x140237af1`–`0x140237afb`: `xmm0 = [r15+0x14]`(= 페이로드 `+0x04`),
///      `comiss xmm0, xmm8` → `jb` — **duration < 0 이면 방출 없음**.
///   ③ 레코드 꼬리 `0x140238461`–`0x140238475`: `delay > 0` 이면 `delay -= dt` 하고 **거기서 끝**
///      (duration 은 아직 안 깎는다 — 즉 delay 는 duration 앞에 온다).
///   ④ `0x14023ae24`–`0x14023ae46`: `delay <= 0` 이 되면 `duration > 0` 인 동안 `duration -= dt`,
///      0 이하로 내려간 프레임에 `[r15+0x14] = -1.0f`(`0xbf800000` @0x14023ae3f)로 못 박고
///      이미터를 은퇴시킨다(`0x14023ae67` `or dword [rcx+0x4c], 0x80000000` → 다음 프레임
///      `0x1402379d9` `test ebx,ebx / js` 에서 영구 스킵).
///   ⑤ `0x14023ae48`: `duration <= 0` 인데 `rate > 0`(`comiss xmm8, [rcx+0x10]` → `jb`)이면
///      은퇴하지 않는다 — **`duration == 0` = 무한 방출**이다.
///
/// 즉 `duration == 0`(동봉 32건 중 30건)은 "0초 방출" 이 아니라 **무제한**이고,
/// `duration == 1` + `delay == 0.2`(2건, thunderbolt_beam_child)는 0.2초 대기 → 1초 방출 → 은퇴다.
/// `delay == 0`(2건)은 대기 없음.
///
/// 동봉 도달: `duration` 32건(파일 32) · `delay` 4건(파일 4) — 전건 `emitter[]`.
/// 시뮬 배선 완료 — `ParticleSimulator.windowBlocksEmission(_:)`(게이트 ①②·은퇴)와
/// `stepEmitterWindows(_:)`(꼬리 카운트다운 ③④)가 소비한다. 전건 `.unbounded` 면 상태 배열을
/// 아예 비워 종전 경로와 비트동일이다(동봉 30/32 가 그 경로).
public struct EmitterWindow: Equatable, Sendable {
    /// ON 창 길이(초). **0 = 무한**(위 ⑤). 음수는 실물에서 즉시 게이트 차단(위 ②).
    public let duration: Float
    /// 방출 시작 전 대기(초). 0 = 대기 없음.
    public let delay: Float
    public init(duration: Float, delay: Float) {
        self.duration = duration; self.delay = delay
    }
    /// 키가 둘 다 부재라 실물 기본(0/0)과 완전히 같은 창 — 기존 방출 경로와 비트동일.
    public static let unbounded = EmitterWindow(duration: 0, delay: 0)
}

// MARK: - 시스템 정의

/// 오퍼레이터 → CP 인덱스 바인딩. `controlpointattract`/`vortex`/`maintaindistancetocontrolpoint`/
/// `reducemovementnearcontrolpoint` 의 target 은 파스 때 CP 좌표로 **베이크**되는데, 자식 시스템의
/// CP 가 `flags & 4` 로 부모 CP 에 부착되면 그 베이크를 **다시** 해야 한다. 그러려면 "어느
/// 오퍼레이터가 어느 CP 를 봤는지" 를 남겨 둬야 한다.
public struct ControlPointBinding: Equatable {
    public let op: Int
    public let cp: Int
    /// vortex/vortex_v2의 CP와 별개인 저작 offset. 이를 보존해야 부모 CP 부착으로 target을
    /// 다시 구울 때 `oldCP + offset + newCP`가 되는 비멱등 재베이크를 피할 수 있다.
    /// 다른 오퍼레이터는 nil이며, 공개 직접 조립 호환을 위해 기본값도 nil이다.
    public let authoredOffset: Vec3?
    public init(op: Int, cp: Int, authoredOffset: Vec3? = nil) {
        self.op = op; self.cp = cp; self.authoredOffset = authoredOffset
    }
}

/// `mapsequencebetweencontrolpoints`(opid 14) 의 **페이로드 전문**. 레코드 `0x38` / 페이로드 `0x34`
/// (할당기 썽크 `0x1401d8930` — `mov byte [rdx],0xe` / `mov word [rdx+2],0x38`),
/// 파스 `0x1401ca1cf`–`0x1401ca628`, 주입기 `0x1401bc080`–`0x1401bc419`.
///
/// **[2026-08-21 실측 — 이 저장소에서 직접 다시 떴다]** 파스가 쓰는 페이로드 베이스(`rdi`)는
/// 핸들러가 읽는 레코드 베이스(`r14`)보다 **4 작다**(썽크가 `lea rax,[rdx+4]` 로 페이로드
/// 포인터를 돌려주기 때문이다 — `0x1401d88fd` 계열):
///
/// | 페이로드 | 내용 | 파스 스토어 | 핸들러 로드 |
/// | --- | --- | --- | --- |
/// | `+0x00` | 스텝 `1 / max(count − 1, 1e-4)` | `0x1401ca29d` `divss` → `0x1401ca2af` | `[r14+4]` `0x14023cda2` |
/// | `+0x04` | 시퀀스 누산기 `t`(초기 **0**) | `0x1401ca296` | `[r14+8]` `0x14023cdb4` |
/// | `+0x08` | `bounds[0]` | `0x1401ca367` | `[r14+0xc]` `0x14023cc34` |
/// | `+0x0c` | `bounds[1] − bounds[0]` | `0x1401ca383` | `[r14+0x10]` `0x14023cc25` |
/// | `+0x10` | `limitbehavior == "mirror"` | `0x1401ca3ca` | `[r14+0x14]` `0x14023cdc6` |
/// | `+0x14` | `controlpointstart` | `0x1401ca449` | `[r14+0x18]` `0x14023cadb` |
/// | `+0x18` | `controlpointend` | `0x1401ca456` | `[r14+0x1c]` `0x14023cac1` |
/// | `+0x1c` | `flags` | `0x1401ca489` | `[r14+0x20]` `0x14023cc4b` |
/// | `+0x20` | `arcamount` | `0x1401ca4bc` | `[r14+0x24]` `0x14023ccd5` |
/// | `+0x24..0x2c` | `arcdirection` | `0x1401ca5d0`·`0x1401ca5dc` | `[r14+0x28]` `0x14023ccc5` |
/// | `+0x30` | `sizereductionamount` | `0x1401ca607` | `[r14+0x34]` `0x14023cd75` |
///
/// CP 인덱스 클램프는 `0x1401ca435`–`0x1401ca456` — `cmp r,7` + `cmovb`(**부호 없는** below)라
/// 음수는 7 이 된다. 그리고 파스 꼬리 `0x1401ca60c`–`0x1401ca628` 이 정의의 CP 개수(`[def+0x2c]`)를
/// `max(현재, start+1, end+1)` 로 밀어 올린다.
///
/// `ParticleSimulator`가 선언별 `MapSequenceBetweenSolver`와 1:1로 소비한다. 실제 위치·속도·기준
/// 크기 대입과 누산기 보존은 통합 테스트로 잠겨 있다. 근거는 `Initializer.mapSequence` 주석과
/// `docs/re/particle-control-points.md` §9.
public struct MapSequenceBetweenSpec: Equatable {
    /// `count` — 시트 프레임 수가 **아니라** 시퀀스 스텝 수. 주입 기본 **32**
    /// (`mov qword [rax],0x20` @`0x1401bc0db`, 인라인 int 노드).
    public var count: Float
    /// `limitbehavior == "mirror"`. 주입 기본 문자열 **`"repeat"`**(`0x1401bc2b0`–`0x1401bc2ce`,
    /// 상수 `0x14048f6f8`). 판정은 `0x14000d010`(대소문자 무시 비교) @`0x1401ca3bb`.
    public var mirror: Bool
    /// `bounds[0]`. 주입 기본 문자열 **`"0 1"`**(`0x1401bc1d0`–`0x1401bc1ee`, 상수 `0x14048f734`).
    public var boundsMin: Float
    /// `bounds[1] − bounds[0]` — 파스가 **차를 굽는다**(`subss` @`0x1401ca37b`).
    public var boundsSpan: Float
    /// `controlpointstart`(≤7 클램프). 주입 기본 **0**(int 노드 직접 조립 `0x1401bc35e`–`0x1401bc39f`).
    public var cpStart: Int
    /// `controlpointend`(≤7 클램프). 주입 기본 **1**(`mov r8d,1` @`0x1401bc3a4` → `H_INT` @`0x1401bc3b4`).
    public var cpEnd: Int
    /// `flags` — bit0 수직성분×arc · bit1 속도×arc · bit2 `sizereductionamount` · bit3 `arcamount`.
    /// 주입 기본 **0**(`xor r8d,r8d` @`0x1401bc3b9` → `H_INT` @`0x1401bc3c6`).
    /// **함정 16**: 바로 앞 `mov r8d,1` 은 `controlpointend` 것이다 — 인접 `lea` 로 귀속하면
    /// 여기 기본이 1 로 잘못 읽힌다.
    ///
    /// bit4(`0x10`)는 핸들러가 아니라 두 번째 스트림 opcode 4의 producer 게이트다.
    /// `(flags & 0x10) != 0 && (system.flags & 0x20) == 0`일 때 `0x1401d8950`이 만든 레코드를
    /// `FUN_1401d15a0`의 `0x1401d186a`–`0x1401d189c`가 매 시스템 업데이트 소비해
    /// `step = 1 / max(count * instanceoverride.count - 1, 1e-4)`를 **양수로 다시 대입**한다.
    /// 따라서 mirror가 직전 스폰에서 부호를 뒤집어도 다음 업데이트에 양수로 초기화된다.
    /// 동봉·설치 도달은 `thunderbolt.json`의 flags 23과 `thunderbolt_beam_child.json`의
    /// flags 19 두 선언이다. 전체 레코드 레이아웃과 deep-copy/rebase 근거는
    /// `docs/re/particle-control-points.md` §5.4.
    public var flags: Int
    /// `arcamount`. 주입 기본 **0.3**(`movss xmm2,[0x140492694]` @`0x1401bc3cb` → `H_FLOAT` @`0x1401bc3dd`).
    public var arcAmount: Float
    /// `arcdirection`. 주입 기본 문자열 **`"0 1 0"`**(`0x1401bc3e2` → `H_STRING` @`0x1401bc3f3`,
    /// 상수 `0x14048f6d0`). 동봉·설치 저작 **0건**.
    public var arcDirection: Vec3
    /// `sizereductionamount`. 주입 기본 **0.9**(`movss xmm2,[0x1404926e8]` @`0x1401bc3f8` →
    /// `H_FLOAT` @`0x1401bc40a`). 동봉·설치 저작 **0건**.
    public var sizeReduction: Float

    /// 파스가 페이로드 `+0x00` 에 굽는 초기 스텝. 분모 하한 **1e-4**
    /// (`0x1404925fc`, 적재 `0x1401c70a1` — 이니셜라이저 루프 진입 **전에** 한 번 잡고
    /// 루프 전체를 지배한다. 루프 백에지 `0x1401c70c0` 이 `xmm10 = 1.0` 을 매 회 다시 잡는다).
    /// **`around`(opid 13)와 다르다** — 그쪽은 `−1` 이 없다(`MapSequenceAroundSpec.step`).
    public var step: Float { 1 / max(count - 1, 1e-4) }

    /// 두 번째 스트림 opcode 4가 opid 14 페이로드 `+0x00`에 다시 쓰는 step.
    /// `nil`이면 producer 레코드가 없으므로 현재 step을 그대로 보존해야 한다.
    public func opcode4Step(instanceCountMultiplier: Float, systemFlags: Int) -> Float? {
        guard flags & 0x10 != 0, systemFlags & 0x20 == 0 else { return nil }
        return 1 / max(count * instanceCountMultiplier - 1, 1e-4)
    }

    public init(count: Float, mirror: Bool, boundsMin: Float, boundsSpan: Float,
                cpStart: Int, cpEnd: Int, flags: Int,
                arcAmount: Float, arcDirection: Vec3, sizeReduction: Float) {
        self.count = count; self.mirror = mirror
        self.boundsMin = boundsMin; self.boundsSpan = boundsSpan
        self.cpStart = cpStart; self.cpEnd = cpEnd; self.flags = flags
        self.arcAmount = arcAmount; self.arcDirection = arcDirection
        self.sizeReduction = sizeReduction
    }
}

/// `mapsequencearoundcontrolpoint`(opid 13) 의 페이로드 중 **파스↔핸들러 대응이 확정된 것만**.
/// 레코드 `0x5c` / 페이로드 `0x58`(썽크 `0x1401d88f0` — `mov byte [rdx],0xd` / `mov word [rdx+2],0x5c`),
/// 파스 `0x1401c9930`–`0x1401ca1c2`, 주입기 `0x1401bbc90`–`0x1401bc074`.
///
/// **[2026-08-31 해소]** `speedmin`/`speedmax`는 둘 다 **vec3**이고 자리·기본값·소비식까지
/// opid 13 명령열에서 닫혔다:
///   · 파스 — `speedmin` → 페이로드 `+0x10/+0x14/+0x18`(`movsd` @`0x1401c9d82` + `mov` @`0x1401c9d9b`),
///     `speedmax` → `+0x1c/+0x20/+0x24`(`0x1401c9db5` / `0x1401c9dbd`). 키 `lea` 는
///     `0x1401c9b69`(min) · `0x1401c9c73`(max), 값은 `0x140085ca0`(asString) 뒤 `strtod` ×3.
///   · 주입 기본 — **둘 다 `"0 0 0"`**(상수 `0x14048f4d4`; min 조립 `0x1401bbeb3`–`0x1401bbeda`,
///     max `0x1401bbf7b` `mov edx,5`). 즉 부재면 속도 기여가 0 이다.
///   · 소비 — 핸들러 `0x14023c4cf` 가 여섯 성분을 **전부** 읽는다:
///     min `[r14+0x14]`(`0x14023c7d9`) · `[r14+0x18]`(`0x14023c7f9`) · `[r14+0x1c]`(`0x14023c7a0`),
///     span(max−min) `[r14+0x20]`(`0x14023c7d3`) · `[r14+0x24]`(`0x14023c7ef`) ·
///     `[r14+0x28]`(`0x14023c752`). Swift 모델은 raw max를 보존해 solver에서 span을 계산한다.
///     사이에 균일난수 `0x1401f87a0` 호출이 정확히 셋(`0x14023c74d`·`0x14023c7c7`·`0x14023c7ea`)
///     끼어 기저벡터 셋(페이로드 `+0x28`/`+0x34`/`+0x40`, 조립 `0x1401c19e0` @`0x1401c9ed4`)과
///     섞여 `T·lerp(minX,maxX,rx) + R·lerp(minY,maxY,ry) + D·lerp(minZ,maxZ,rz)`가 된다.
///     여기서 `R=cosθ·C+sinθ·B`, `T=−sinθ·C+cosθ·B`이고 RNG 호출은 **z→x→y**다.
///
/// **[미해결 — 2026-08-21 신규] `around` 파스는 `flags` 를 한 번도 읽지 않는다.** 주입기는
/// `flags` 기본 0 을 DOM 에 심지만(`xor r8d,r8d` @`0x1401bc002` → `H_INT` @`0x1401bc00f`),
/// `0x1401c9930`–`0x1401ca1c2` 어디에도 `"flags"`(`0x14048f4cc`) `lea` 가 없다. 그런데
/// `0x1401ca184 test byte [rsi+0x54],1` 이 그 자리를 읽어 두 번째 스트림 레코드
/// (썽크 `0x1401d8910`, opcode 3, `0x24`)를 찍을지 고른다. **그래서 이 구조체에는 `flags` 를
/// 싣지 않는다** — 읽히지 않는 값을 필드로 만들면 유령이 된다.
///
/// `ParticleSimulator`가 선언별 `MapSequenceAroundSolver`를 보존해 위치·속도·누산기를 소비한다.
public struct MapSequenceAroundSpec: Equatable {
    /// 주입 기본 **32**(`mov qword [rax],0x20` @`0x1401bbceb`).
    public var count: Float
    /// `limitbehavior == "mirror"`. 주입 기본 `"repeat"`(`H_STRING` @`0x1401bbfeb`, 상수 `0x14048f6f8`).
    public var mirror: Bool
    /// `bounds[0]`. 주입 기본 `"0 1"`(`0x1401bbd93`–`0x1401bbe13`, 상수 `0x14048f734`).
    public var boundsMin: Float
    /// `bounds[1] − bounds[0]`.
    public var boundsSpan: Float
    /// 주입 기본 `"0 0 0"`(`0x14048f4d4`).
    public var speedMin: Vec3
    /// 주입 기본 `"0 0 0"`(`0x14048f4d4`).
    /// 원본 payload는 파스 중 `max−min` span으로 바꾸지만 이 모델은 JSON의 raw max를 보존한다.
    public var speedMax: Vec3
    /// `axis` — 주입 기본 **`"0 0 1"`**(`lea r8,[0x14048f6e0]` @`0x1401bbfc4` → `H_STRING` @`0x1401bbfd5`).
    /// Waple 의 `mapSequenceAxis` z축 레거시 기본과 같은 값이다.
    public var axis: Vec3
    /// `controlpoint`(≤7 클램프, `cmovb` @`0x1401c9b72` → `mov [rsi+0x50]` @`0x1401c9b75`).
    /// 주입 기본 **0**(`xor r8d,r8d` @`0x1401bbff0` → `H_INT` @`0x1401bbffd`).
    public var controlPoint: Int

    /// **`between` 과 다르다 — `−1` 이 없다.** `around` 는 `asFloat(count)` 를 곧장
    /// `comiss xmm14`(1e-4) 와 비교하고(`0x1401c99a5`) `1.0 / 그것`을 굽는다(`0x1401c99ef`).
    /// `between` 은 그 앞에 `subss xmm0, xmm10`(=−1.0) 이 하나 더 있다(`0x1401ca249`).
    public var step: Float { 1 / max(count, 1e-4) }

    public init(count: Float, mirror: Bool, boundsMin: Float, boundsSpan: Float,
                speedMin: Vec3, speedMax: Vec3, axis: Vec3, controlPoint: Int) {
        self.count = count; self.mirror = mirror
        self.boundsMin = boundsMin; self.boundsSpan = boundsSpan
        self.speedMin = speedMin; self.speedMax = speedMax
        self.axis = axis; self.controlPoint = controlPoint
    }
}

public struct ParticleSystemDef: Equatable {
    public let emitters: [Emitter]
    public let initializers: [Initializer]
    /// `var` 인 이유: 자식 CP 가 `flags & 4` 로 부모 CP 에 부착되면 CP 를 베이크해 간 오퍼레이터
    /// target 을 **재베이크**해야 한다(`controlPointBindings` 주석).
    public var operators: [ParticleOperator]
    public let renderer: RendererKind
    public let maxCount: Int
    /// Seconds of simulation to run at creation. Emitter delay is a separate per-emitter field.
    public let startTime: Float
    public let material: ParticleMaterial?
    public private(set) var children: [ChildLink]
    /// 컨트롤포인트 오프셋(id 0..7, 시스템 로컬 좌표). mapsequence/트리거류가 참조.
    public var controlPoints: [Vec3] = Array(repeating: Vec3(x: 0, y: 0, z: 0), count: 8)
    /// 컨트롤포인트 **프레임 방향**(id 0..7, 라디안, `Rz·Ry·Rx`). 위치와 **쌍**이다.
    ///
    /// 정의 단계에서부터 쌍이다 — 파티클 `.json` 의 `controlpoint[]` 파서
    /// (`0x1401c5490`–`0x1401d152c` 안 `0x1401d04ec`–`0x1401d0814`, 고정 8회 루프,
    /// 슬롯 = `shl rdi,5` = 인덱스×32)가 `offset`(`0x1401d05b6` → `+0xac+32i`) 옆에서
    /// **`angles`** 를 읽어 `+0xb8+32i` 에 심는다(판독 `0x1401d06ce`, 스토어 `0x1401d07c9`).
    /// 씬 쪽 짝은 `ParticleInstanceOverride.controlPointAngles`(그 주석에 런타임 소비 VA 정리).
    ///
    /// 동봉 도달 **0** — 파티클 250파일 1,836 CP 원소 중 `angles` 를 저작한 것이 하나도 없다.
    /// 그래도 스키마의 정본이라 파스해 둔다(유령 필드가 아니라 **실물 등록 키**다).
    ///
    /// **[확정, 2026-08-21] "소비처 미확정" 을 닫는다 — 다만 이 필드(파티클 `.json` 쪽)와 씬 쪽
    /// `controlpointangleN` 은 운명이 다르다. 그 구분이 여기서 제일 중요하다.**
    ///
    /// ① **런타임 CP 회전의 소비처는 둘로 확정됐다** — 이미터 VM(`0x1402378a0`–`0x14023b33d`,
    ///    4×4 전체)과 이니셜라이저 opid 13 `mapsequencearoundcontrolpoint`(`0x14023c4cf`,
    ///    `0x14024f2d0`@`0x14023c537` 앞 스냅샷을 `0x1400dd7d0` 으로 4×4→3×3 축소해 기저벡터
    ///    셋을 `0x140184440` 로 회전). VA 상세는 `ParticleInstanceOverride.controlPointAngles`
    ///    주석과 `docs/re/particle-control-points.md` §4.2/§4.3.
    ///
    /// ② **그런데 파티클 `.json` 의 `controlpoint[].angles` 는 그 회전에 도달하지 못한다.**
    ///    CP 배열 생성자 `0x14022c3c0`–`0x14022cf93` 을 이 저장소에서 직접 다시 떠서 확인했다:
    ///    루프(`0x14022cdc0`–`0x14022cf55`, 슬롯 `shl rcx,5` = 인덱스×32)가 디스크립터에서
    ///    읽는 것은 `+0xbc`(flags → CP `+0xc0` @`0x14022cde4`) · `+0xc0`(parentcontrolpoint →
    ///    CP `+0xc4` @`0x14022ce4b`) · `+0xc4/+0xc8/+0xcc`(offset → CP `+0xb0/+0xb4/+0xb8`
    ///    @`0x14022ceb1`/`0x14022cec1`/`0x14022ced1`) **셋뿐**이고, base 4×4 의 회전 3행
    ///    `+0x80/+0x90/+0xa0` 에는 **항등행렬을 넣는다**(`0x14022cdf4`–`0x14022ce2d` 가
    ///    `+0x40..0x7f` 에 항등을 깔고 `0x14022ce42`/`0x14022ce59`/`0x14022ce68` 이 그것을
    ///    `+0x80/+0x90/+0xa0` 로 복사). `angles` 가 앉는 자리(디스크립터 `+0xd0+32i`)를
    ///    **한 번도 읽지 않는다**. 즉 이 필드는 파스는 되지만 실물 base 행렬에 반영되지 않는다.
    ///    **[미해결]** 그 12바이트를 읽는 다른 지점은 못 찾았다 — 전수 반증은 아니다. 다만
    ///    `angles` 저작이 동봉·설치 두 코퍼스에서 **0건**(파티클류 289/296 파일, CP 원소
    ///    1,816/1,856)이라 실효 도달도 0이다.
    ///
    /// ③ 살아 있는 것은 **씬 쪽 `instanceoverride.controlpointangleN`** 이다 — 그쪽은
    ///    `0x14022bd40`–`0x14022c30a` 가 `cos/sin` 으로 만든 3행을 CP `+0x80/+0x90/+0xa0` 에
    ///    **직접 쓴다**(`0x14022bfcd` 이하). 그래서 §2.2 경로만 회전을 실제로 만든다.
    ///
    /// `controlPointAngles` 자체는 두 입력 원천을 보존하는 스키마 필드다. 이 중 실제 CP 행렬을
    /// 쓰는 씬 override만 아래 `controlPointFrameAngles`에도 복사되어 opid 13이 소비한다.
    /// 자식 CP 부착(`flags & 4`)의 회전 합성은 별도 규약이라 여기서 추정하지 않는다.
    public var controlPointAngles: [Vec3] = Array(repeating: Vec3(x: 0, y: 0, z: 0), count: 8)
    /// 현재 CP 3×3을 실제로 바꾸는 각도만 담는다. 파티클 JSON `controlpoint[].angles`는 생성자가
    /// 읽지 않으므로 이 배열에 들어오지 않고, 적용 게이트를 통과한
    /// `instanceoverride.controlpointangleN`만 들어온다. 이미터와 `mapsequencearoundcontrolpoint`가 소비한다.
    public var controlPointFrameAngles: [Vec3] = Array(repeating: Vec3(x: 0, y: 0, z: 0), count: 8)
    /// `controlpoint[].flags`. 실물 CP 구조체 `+0xc0`(런타임) / 디스크립터 `+0xa4`(파스).
    /// 마스터 디스패치 0x14022e3e0 이 비트로 갈라진다 — 이 저장소에서 직접 확인한 것:
    ///   `bt edx, 0x10` @0x14022e468 → **bit16**: 이 CP 는 엔진 갱신을 통째로 건너뛴다(remap 출력 대상)
    ///   `test dl, 1`  @0x14022e472 → **bit0**: CP 를 마우스 포인터 위치로 구동
    ///   `test dl, 4`  @0x14022e66e → **bit2**: CP 를 **부모 파티클 시스템**의 CP 에 부착
    ///   `test dl, 8`  @0x14022e6b3 → **bit3**: bit2 의 하위 수정자(부모 행렬을 그대로 복사)
    /// Waple 이 소비하는 것은 **bit2 뿐**이다 — bit0 은 헤드리스에 커서가 없고, bit3·bit16 은 동봉
    /// 코퍼스 도달 0 이며, bit4(0x10)는 실물 런타임이 아예 읽지 않는다(동봉 관측 10건, 소비 지점 0).
    public var controlPointFlags: [Int] = Array(repeating: 0, count: 8)
    /// `controlpoint[].parentcontrolpoint`. **`flags & 4` 일 때만** 소비된다(0x14022e684).
    /// 가리키는 것은 자기 배열이 아니라 **부모 시스템의 CP 배열**이다 — 실물이 부모 포인터
    /// `[r14+0x10]` 를 잡고(0x14022e677) 그 `+0x44`(부모 CP 개수)로 경계검사한 뒤
    /// `[r8+0x400] + idx*0xd0` 로 부모 CP 를 집는다(0x14022e695–0x14022e6a1). 자기참조가 아니다.
    public var controlPointParent: [Int] = Array(repeating: 0, count: 8)
    /// CP 좌표를 베이크해 간 오퍼레이터들 — 부모 CP 부착 후 재베이크에 쓴다.
    public var controlPointBindings: [ControlPointBinding] = []
    /// 이미터별 오디오반응(emitters 와 병렬; nil=무반응). 비어 있으면 전 이미터 무반응(기존 def·테스트 호환).
    public var emitterAudio: [AudioProcessing?] = []
    /// F620: 이미터별 speedmin/speedmax(emitters 와 병렬) — 방출 방향을 따르는 초기속도
    /// (WE 문서: "particle speed in conjunction with a movement Operator"). (0,0)=무속도(기존 동작).
    public var emitterSpeed: [SIMD2<Float>] = []
    /// 이미터별 `controlpoint`(emitters 와 병렬). 부재 기본은 CP0이며, 실물의 `asUInt` 뒤
    /// unsigned `< 7` 클램프를 그대로 써 범위 밖 값(음수 포함)은 CP7이 된다.
    /// Emitter 케이스 시그니처를 넓히지 않는 것은 emitterAudio/emitterSpeed와 같은 호환 관례다.
    public var emitterControlPoints: [Int] = []
    /// F627: box 이미터별 distancemin(emitters 와 병렬; sphere 는 nil — 구 distancemin 은 케이스 필드).
    /// nil = ±distanceMax 대칭 레거시. 실물은 distancemin/distancemax 코너 쌍(음수·혼합 부호 유효).
    public var boxDistanceMin: [Vec3?] = []
    /// F624: vortex 오퍼레이터별 오디오반응(def.operators 중 vortex 출현 순 병렬; nil=묵반응).
    /// WE 문서: vortex 오디오반응은 "particle speed 를 오디오에 연결" → 속도 배수.
    public var vortexAudio: [AudioProcessing?] = []
    /// G-C2-03 오퍼레이터별 페이드 창(`operators` 와 1:1 병렬). 비어 있으면 창 없음으로 본다
    /// (직접 조립한 def 의 무회귀 경로). 대상 원소 13종은 `BlendWindow` 주석 참조 —
    /// **대상이 아닌 원소가 키를 적어도 WE 는 무시하므로** 소비 여부는 시뮬레이터가 가른다.
    public var operatorBlends: [BlendWindow] = []
    /// 충돌 오퍼레이터 6종의 **파스·보존 테이블**(시뮬 미소비). `operators` 와는 별개 축이다 —
    /// 유도·근거·미파스 목록은 `CollisionOperator` 주석 참조.
    public var collisionOperators: [CollisionOperator] = []
    /// 이미터별 주기 방출(emitters 와 병렬; nil=무주기 — 기존 rate/burst 경로 비트동일).
    /// 병렬 배열 관례(emitterAudio/emitterSpeed/boxDistanceMin 동형) — Emitter 케이스 시그니처 무회귀.
    public var emitterPeriodic: [PeriodicEmission?] = []
    /// 이미터별 방출 창(emitters 와 병렬 — `emitterAudio`/`emitterSpeed`/`emitterPeriodic` 동형).
    /// 비어 있으면 창 없음(= 전 이미터 `.unbounded`)으로 본다 — 직접 조립한 def 의 무회귀 경로.
    /// 유도·소비 근거는 `EmitterWindow` 주석. 소비처는 `ParticleSimulator` 의 방출 게이트와
    /// 창 카운트다운 두 곳이다.
    public var emitterWindow: [EmitterWindow] = []
    /// 이미터별 `cone`(**`sphererandom` 전용** — emitters 와 병렬, 다른 이미터는 항상 0).
    /// 비어 있으면 전 이미터 0(= 원뿔 없음)으로 본다 — 직접 조립한 def 의 무회귀 경로.
    /// 구 이미터의 극축 표본 하한에 사용한다. 변환식은 `emitterConeThreshold(_:)` 참고.
    public var emitterCone: [Float] = []
    /// F623: 실물 def "flags" 비트(1=worldspace, 4=perspective z-원근).
    ///
    /// [정정 2026-08-01] 종전 주석은 "파스·보존 전용(렌더 소비는 후속)" 이라고 적혀 있었는데
    /// **bit1 은 이미 소비된다** — SceneRenderer3D.swift:2050 `(sys.def.flags & 1)`.
    /// 실제 소비 현황(코퍼스 전수 실측, spec/engine/particle-fields.json):
    ///   bit1 worldspace  — 58씬 저작 · **소비됨**
    ///   bit2 (의미 미상) — 26씬 저작 · 미소비
    ///   bit4 perspective — **70씬 저작 · 미소비** (현재 최대 갭)
    /// bit4 는 번들 프리셋 A/B 가 '깊이 정렬' 이 아니라 '원근 **크기 스케일**' 을 지지한다
    /// (bit4 조는 z 부피에 뿌리면서 sizechange·oscillatesize 를 0/30 으로 안 쓴다 —
    ///  엔진이 z 로 크기를 만들어 준다는 뜻). 다만 **공식은 모른다** — 기준 거리도 1/z 여부도
    /// 미확인이라 그럴듯한 원근식을 지어 넣으면 안 된다(스케일 부재보다 더 눈에 띌 수 있다).
    public var flags: Int = 0
    /// F622: 스프라이트시트 재생 모드/배속. animationMode nil = frametime 기반 기본 재생(기존 폴터).
    public var animationMode: ParticleAnimationMode? = nil
    public var sequenceMultiplier: Float = 1
    /// F626: 렌더러 orientation(기본 screen — 기존 스크린 빌보드 폴터와 동일).
    public var orientation: ParticleOrientation = .screen
    /// F630: mapsequencearoundcontrolpoint "axis"(회전 평면 선택, 기본 z축=XY 평면 레거시).
    /// 이 스칼라는 호환용 "마지막 지정이 승" 보존값이고, 실제 시뮬 소비는 선언별
    /// `mapSequenceAround[].axis`를 쓴다. opid 13은 시퀀스 슬롯 `+0x268`을 건드리지 않고,
    /// 이 축으로 만든 D/B/C를 CP 3×3과 합성해 위치·속도를 갱신한다.
    public var mapSequenceAxis: Vec3? = nil
    /// `mapsequencebetweencontrolpoints` 의 `arcamount`(부재 주입 기본 **0.3**).
    /// nil = 그 이니셜라이저가 없었다(= 이 시스템에 실릴 수 없는 키다). 마지막 지정이 승 —
    /// `mapSequenceAxis` 와 같은 관례다. 유도·소비 근거는 `Initializer.mapSequence` 주석.
    /// 호환용 마지막 지정 스칼라. 실제 시뮬 소비는 선언별 `mapSequenceBetween[].arcAmount`를 쓴다.
    public var mapSequenceArcAmount: Float? = nil
    /// `mapsequencebetweencontrolpoints` 선언 **하나당 하나**. `mapSequenceAxis`/`mapSequenceArcAmount`
    /// 가 "마지막이 승" 인 def 레벨 스칼라인 것과 달리 이쪽은 **배열**이다 —
    /// `controlpointstart`/`controlpointend`/`flags` 는 선언마다 다를 수 있어서 접으면 잃는다.
    /// (동봉·설치 코퍼스에서 한 파일이 `between` 을 둘 이상 선언하는 경우는 없지만, 구조적으로
    /// 접을 이유가 없다.) 선언 순서 = JSON `initializer[]` 순서.
    ///
    /// 선언별 시뮬 소비 배열 — `MapSequenceBetweenSpec` 주석 참조.
    public var mapSequenceBetween: [MapSequenceBetweenSpec] = []
    /// Waple에는 런타임 프로퍼티 애니메이션 배선이 아직 없으므로 파스 시점의
    /// `instanceoverride.count`만 보존한다. 직접 조립한 def/override 부재는 엔진 기본 1.
    public var instanceCountMultiplier: Float = 1
    /// `mapsequencearoundcontrolpoint` 선언당 하나. 위와 같은 이유로 배열이며 선언별 solver가 소비한다.
    public var mapSequenceAround: [MapSequenceAroundSpec] = []
    /// rope/ropetrail 렌더러 확장 키(@0x48fbb0–0x48fc18) — 모델 노출 전용(렌더 소비 보류).
    public var ropeOptions: RopeRenderOptions? = nil

    /// `emitter[].cone` 의 **실물 저장 표현** — `-cos(cone · π)`.
    ///
    /// **실측(2026-08-21).** 이미터 팩토리가 `Json::Value::operator[]`(`0x140086de0`) 로 `"cone"`
    /// 노드를 잡아 `asFloat`(`0x140086220`, 호출 `0x1401c61b5`) 한 값에
    ///   `mulss xmm0, xmm11`  `0x1401c61ba`  — xmm11 = **π**(`0x140492834`, 적재 `0x1401c5c03`)
    ///   `call 0x1400d2a10`   `0x1401c61bf`  — `→ jmp 0x14041a2e0` = **`cosf`**
    ///                                         (|x| 가 아주 작으면 `1.0`@`0x140471cb8` 반환,
    ///                                          `cmp eax,0x3f490fdb`(π/4) 가지치기)
    ///   `xorps xmm0, xmm15`  `0x1401c61c4`  — xmm15 = `-0.0`(`0x140492ff0`, 적재 `0x1401c5bac`) = **부호 반전**
    ///   `movss [emit+0xe4], xmm0`           `0x1401c61ce`
    /// 를 걸어 담는다. 바로 다음 명령이 이미터 타이밍 리더 호출(`0x1401c61d6` → `0x1401c1c70`)이라
    /// 이 `rsi` 가 이미터 레코드인 것도 같은 자리에서 확정된다.
    ///
    /// 즉 `cone` 은 **반회전 단위**다 — 0 → −1, 0.5(90°) → 0, 1(180°) → +1.
    /// 부재 기본은 **0**(`xorps xmm2,xmm2` `0x1401b94ab` → `H_FLOAT` `0x1401b94b8`,
    /// 바인더 `0x1401b9100`–`0x1401b992c`), 그리고 `cone` 은 그 바인더(= `sphererandom`
    /// 키 집합 `flags/origin/directions/sign/distancemin/distancemax/speedmin/speedmax/
    /// controlpoint/cone`)에만 있다.
    ///
    /// **동봉 도달 2건(파일 2, 설치본도 같은 2건) — 전건 `sphererandom` 의 `cone: 0`**
    /// (`presets/magic/particles/presets/magic_vortex_orb.json` 과 그 previewvortexorb 사본).
    /// `cone == 0` 은 저장값 −1 이고 그건 부재와 완전히 같으므로 **실효 도달 0** 이다 —
    /// 이 키로 그림이 바뀌는 동봉 씬은 없다.
    ///
    /// 런타임 0x140237dd7–0x140237e0b는 이 값을 하한으로 +1까지 균일하게 뽑는다.
    /// 0x140237e65–0x140237ea5에서 이 성분은 X축, 나머지 원주는 Y·Z축에 대응한다.
    public static func emitterConeThreshold(_ cone: Float) -> Float {
        -cosf(cone * Float.pi)
    }

    public init(emitters: [Emitter], initializers: [Initializer], operators: [ParticleOperator],
                renderer: RendererKind, maxCount: Int, startTime: Float, material: ParticleMaterial?,
                children: [ChildLink] = []) {
        self.emitters = emitters; self.initializers = initializers; self.operators = operators
        self.renderer = renderer; self.maxCount = maxCount; self.startTime = startTime; self.material = material
        self.children = children
    }

    /// `remapvalue` 의 `output` 문자열 → **실물 축 둘**(채널, 산술).
    ///
    /// **[2026-08-21] 종전 구현은 두 축을 하나로 뭉개고 있었다.** `remapVerb(_:operation:)` 이
    /// (채널 × operation) → 13종 융합 동사를 골랐는데, 실물은 `output` 과 `operation` 을
    /// **각각 다른 필드에** 저장하고(`[op+0x08]`@`0x1401ce759` / `[op+0x00]`@`0x1401ce6e4`)
    /// VM 이 **output 을 먼저** 18-way 로 흩은 뒤(`jmp rcx`@`0x1402459a5`) 그 안에서 산술 4갈래를
    /// 고른다(`mov ecx,[r14+0x10]` 최초 등장 `0x1402459a7`). 융합 동사 문자열은 파스 어디에도
    /// 생기지 않는다. 자세한 반증은 `docs/re/remap-operation.md`.
    ///
    /// 여기서 고친 것 넷:
    ///   ① `operation` 부재 기본이 `remap`(=덮어쓰기)이었다 → **`multiply`**(주입기 `0x1401bfbba`).
    ///      동봉 도달 5건(unique 4). 그중 그림이 바뀌는 것은 `thunderbolt.json` 계열의
    ///      `output:"opacity"` **2건**뿐이다(`output:"speed"` 3건은 확장 키가 없어 레거시
    ///      `.remapValue(.speed)` 경로를 타고, 그쪽은 이미 곱하기였다).
    ///   ② `output` 부재가 드롭이었다 → 주입기 `0x1401bfbf5` 가 **`"size"`** 를 심으므로 드롭이 아니다.
    ///   ③ `color`/`opacity`/`size` 가 `multiply` 만 곱이고 나머지 전부 set 이었다 → 4산술 전부.
    ///   ④ `rotation`/`angularspeed` 가 `add`/`subtract` 만 가산이었다 → 4산술 전부.
    ///
    /// 미지 문자열은 여기서 `nil` 을 내 오퍼레이터가 드롭된다. 실물은 매퍼 센티넬 `0x15` 가
    /// `dec`+`cmp 0x11`+`ja`(`0x140245993`)에 걸려 **무동작**이 되므로 관측은 같다.
    ///
    /// - Returns: (채널, 산술, 자산이 융합 철자를 썼다면 그 동사). 채널을 못 고르면 nil.
    private static func remapAxes(_ output: String?, operation: RemapOperation?)
        -> (channel: RemapChannel, operation: RemapOperation, fused: RemapVerb?)? {
        // 주입기 `0x1401bfbba` 가 심는 부재 기본. 로케일 'Assign' 이 말하듯 `remap` 이 아니다.
        let injectedOperation = operation ?? .multiply
        guard let raw = output?.lowercased() else {
            // `output` 부재 → 주입기 `0x1401bfbf5` 가 `[0x140484e90]` = "size" 를 심는다.
            return (.size, injectedOperation, nil)
        }
        // 자산·직접 조립 def 가 융합 철자를 썼으면 거기서 두 축을 되푼다. 다만 `operation` 키가
        // 명시돼 있으면 **명시 쪽이 산술 축을 이긴다** — 실물엔 두 필드가 따로 있기 때문이다.
        if let fused = RemapVerb(rawValue: raw) {
            let axes = RemapSpec.axes(of: fused)
            return (axes.channel, operation ?? axes.operation, fused)
        }
        guard let channel = RemapChannel(rawValue: raw) else { return nil }
        return (channel, injectedOperation, nil)
    }

    /// initializer JSON 배열 → (이니셜라이저 목록, mapSequenceAxis) 조립.
    /// F630: mapsequencearoundcontrolpoint "axis" — 마지막 지정 축이 승.
    ///
    /// **반증 기록 — `wraploop` 은 파티클 `initializer[]` 키가 아니다(2026-08-21).**
    /// 커버리지 보고서 두 편이 소속을 놓고 엇갈렸는데(`initializer` vs `animation.options`),
    /// 두 갈래로 확인한 결과 **`animation.options` 쪽이 맞다** — 여기서 파스하면 안 된다.
    ///   ① 자산 — 동봉 트리의 `wraploop` 7건(파일 6)이 **전건** `…/animation/options` 경로다
    ///      (`objects[].origin`·`instanceoverride.controlpoint1`·`controlpointangle1`·
    ///       `effects[].passes[].constantshadervalues.multiply` 아래). `initializer[]` 도달 0건.
    ///      값은 `null` 5 · `true` 2 라 실효 도달은 2건뿐이다.
    ///   ② x86 — 유일한 소비 지점 `0x1401a96b0`–`0x1401a98a8` 이
    ///      `length`(0x1401a96d2) · `fps`(0x1401a96f8) · `mode`(0x1401a9744) · `random`(0x1401a9777) ·
    ///      `startpaused`(0x1401a979d) · **`wraploop`**(0x1401a97c3) 을 한 블록에서 `find` 하고
    ///      각각 값 태그 5(bool)를 검사한다(`cmp byte [rdi+8], 5` @0x1401a97df 계열).
    ///      파티클 이니셜라이저 바인더 어디에도 이 문자열 `lea` 가 없다.
    /// 착지 자리는 `WapleCore/PropertyAnimation.swift` 의 options 파스이고 **이 파일 밖**이다.
    private static func parseInitializers(_ jsonArray: [Any], orthographic: Bool)
        -> (inits: [Initializer], mapSeqAxis: Vec3?, mapSeqArcAmount: Float?,
            mapSeqBetween: [MapSequenceBetweenSpec], mapSeqAround: [MapSequenceAroundSpec]) {
        var inits: [Initializer] = []
        var mapSeqAxis: Vec3? = nil   // F630: mapsequencearoundcontrolpoint "axis"
        // `arcamount` 는 between 분기 전용이라 케이스 연관값이 아니라 여기서 걷어 def 에 싣는다.
        var mapSeqArcAmount: Float? = nil
        // 페이로드 전문(선언당 하나). 케이스 시그니처를 흔들지 않으려고 def 에 싣는다 —
        // `mapSequenceAxis` 와 같은 관례지만 이쪽은 선언별 값이라 **배열**이다.
        var mapSeqBetween: [MapSequenceBetweenSpec] = []
        var mapSeqAround: [MapSequenceAroundSpec] = []
        for case let i as [String: Any] in jsonArray {
            switch i["name"] as? String {
            case "lifetimerandom":
            // [2026-08-20] **부재 기본값은 중립값이 아니라 원본 주입기 상수다.** WE 는 원소 팩토리
            // 직전에 기본값 주입기를 돌린다 — `if (!json.find(k)) json[k] = C;` 꼴이고, 상수 C 는
            // 코드에만 있어서 자산 통계로는 절대 복원되지 않는다. 아래 값은 전부 그 주입기를
            // 디스어셈블해 읽은 것이다(주입기 = `Json::Value::find`(0x140087490) 호출 뒤
            // `test rax,rax` / `jne`(키 있으면 건너뜀) 패턴).
            // lifetimerandom 주입기 0x1401b9c40: max 만 1.0(0x1401b9d12) 을 심고 min 은 상수를
            // 심지 않는다 = **0**. 실물 도달 0건이지만 기록을 맞춘다.
                inits.append(.lifetimeRandom(min: injected(i, "min", 0), max: injected(i, "max", 1),
                                             exponent: pexponent(i["exponent"]) ?? 1))
            case "sizerandom":
                // 주입기 0x1401b9e70(게이트 `stricmp` "sizerandom"). 둘 다 ortho/원근 조건부다:
                //   min: `test dl,dl` → ortho **5.0**(0x140492858) / 원근 0.001(0x140492608) @0x1401b9e96
                //   max: `test sil,sil` → ortho **50.0**(0x1404928cc) / 원근 1.0(0x140492704) @0x1401b9f6a
                // 종전 1/1 은 "중립값" 추정이었다 — 어느 분기에도 없는 값이다. 동봉 287 인스턴스가
                // 전건 min·max 를 명시하므로 관측 회귀는 0이고, 키를 뺀 씬에서만 갈린다.
                inits.append(.sizeRandom(min: injected(i, "min", orthographic ? 5 : 0.001), max: injected(i, "max", orthographic ? 50 : 1),
                                         exponent: pexponent(i["exponent"]) ?? 1))
            case "colorrandom":
            // colorrandom 주입기 0x1401ba110: min = "0 0 0"(0x1401ba16e), max = "255 255 255"
            // (0x1401ba264), exponent = 1.0(0x1401ba332). 종전 min 기본값 (255,255,255)는
            // "중립값" 추정이었다. 실물 도달 0건(258건 전건 min 명시)이라 동작 변화는 없다.
                inits.append(.colorRandom(min: injectedVec3(i, "min", Vec3(x: 0, y: 0, z: 0)),
                                          max: injectedVec3(i, "max", Vec3(x: 255, y: 255, z: 255)),
                                          exponent: pexponent(i["exponent"]) ?? 1))
            case "alpharandom":
                // **[2026-08-20 정정] 추론이 아니라 실측이다.** 아래 옛 주석은 "같은 스위치의 관례상
                // 부재 기본값은 중립값" 이라는 유추로 min 을 1 로 놓았는데, 원본 주입기
                // 0x1401baa10 이 min = **0.05**(0x1401baa70) · max = 1.0(0x1401baaec) 를 심는다.
                // 즉 WE 의 중립은 불투명(1)이 아니라 거의 투명(0.05)이다.
                //
                // 옛 주석이 든 반증은 여전히 유효하되 결론이 달라진다: `wind-blur.json {"min":0.8}`
                // 은 min 이 명시돼 있어 영향 없고, min/max 둘 다 부재인 것은 동봉 `alpharandom`(all 53 · unique 35) 중 **1건**뿐이다.
                // 그 1건이 [0.05,1] 로 바뀐다 — [1,1] 고정보다 원본에 맞다.
                // (032b66d 의 ??0 은 여전히 틀렸다. 0.05 는 0 이 아니다.)
                inits.append(.alphaRandom(min: injected(i, "min", 0.05), max: injected(i, "max", 1),
                                          exponent: pexponent(i["exponent"]) ?? 1))
            case "velocityrandom":
                // 주입기 0x1401bac50(게이트 `stricmp` "velocityrandom"). 둘 다 문자열 주입이고
                // ortho/원근 조건부다(`test bl,bl` → `cmovne`):
                //   min: ortho **"-32 -32 0"**(0x14048f660) / 원근 "-1 -1 -1"(0x14048f670) @0x1401bac6d
                //   max: ortho **"32 32 0"**(0x14048f680) / 원근 "1 1 1"(0x14048f4ec)   @0x1401bac93
                // 종전 (0,0,0)/(0,0,0) 은 어느 분기에도 없는 값이라 "속도 없음" 을 만들었다.
                // 동봉 120 인스턴스가 전건 min·max 를 명시하므로 관측 회귀는 0이다.
                inits.append(.velocityRandom(min: injectedVec3(i, "min", orthographic ? Vec3(x: -32, y: -32, z: 0) : Vec3(x: -1, y: -1, z: -1)),
                                             max: injectedVec3(i, "max", orthographic ? Vec3(x: 32, y: 32, z: 0) : Vec3(x: 1, y: 1, z: 1)),
                                             exponent: pexponent(i["exponent"]) ?? 1))
            case "rotationrandom":
                // **min/max 는 파티클 디스패처의 초기화자 쪽 유일한 태그 게이트다**
                // (`call isNumeric` 0x1401c8d67 · 0x1401c8e90). 세 갈래로 갈린다:
                //   · 태그 1..3 → `asFloat`(0x1401c8d73 · 0x1401c8e9c) 결과를 **z 성분에만** 쓴다
                //     (`movss [rbp+0xe8]` 0x1401c8d78 · `movss [rbp+0x3d8]` 0x1401c8ea1).
                //   · 태그 4 → "x y z" 를 임시 버퍼에 풀고 통째로 복사한다
                //     (`movsd [rbp+0xe0] ← [rbp+0x278]` + `mov [rbp+0xe8] ← [rbp+0x280]`,
                //      0x1401c8e71–0x1401c8e87) — 그래서 목적지 레이아웃이 x/y/z 이고
                //     숫자 분기의 `+0xe8` 이 **z** 임이 확정된다. x·y 는 진입부 0-초기화
                //     (0x1401c8cf9 · 0x1401c8d09) 그대로 0 이다.
                //   · 그 외(불리언·배열·객체) → 아무것도 저장하지 않는다 → 0 벡터.
                // 종전 Waple 은 문자열만 읽어 **숫자 저작을 통째로 버렸다**. 동봉 도달 2건
                // (`presets/lightshafts/particles/presets/light_shafts_1.json` 과 그 프리뷰 사본,
                // 둘 다 `min:-0.4 · max:-0.3`) — 좁은 z 밴드 대신 부재 기본 2π 풀턴으로 돌고 있었다.
                // 전수: `rotationrandom` 189개 중 min 문자열 24·숫자 4, max 문자열 53·숫자 4.
                inits.append(.rotationRandom(min: injectedVec3ZScalar(i, "min", Vec3(x: 0, y: 0, z: 0)),
                                             // 부재 기본 max (0,0,2π) — **키 귀속 확정**(2026-08-20).
                                             // 주입기 0x1401bb390 이 min="0 0 0"(0x1401bb3ee),
                                             // max="0 0 6.28318530717"(0x1401bb4c0) 를 심는다.
                                             // 키가 **있는데** 못 읽히면 주입이 안 일어나 0 벡터다.
                                             max: injectedVec3ZScalar(i, "max", Vec3(x: 0, y: 0, z: 6.28318530717)),
                                             exponent: pexponent(i["exponent"]) ?? 1))
            case "angularvelocityrandom":
            // 주입기 0x1401bb9c0: min = "0 0 -5"(0x1401bba1e, 길이 6) · max = "0 0 5"(0x1401bbafe,
            // 길이 5) · exponent = 1.0(0x1401bbbe0). 종전 (0,0,0)/(0,0,0)은 **회전이 아예 없다**.
            // 동봉 `angularvelocityrandom`(all 46 · unique 26) 중 min·max 를 둘 다 생략한 것이
            // **all 8 · unique 4** — 그것들이 안 돌고 있었다.
                inits.append(.angularVelocityRandom(min: injectedVec3(i, "min", Vec3(x: 0, y: 0, z: -5)),
                                                    max: injectedVec3(i, "max", Vec3(x: 0, y: 0, z: 5)),
                                                    exponent: pexponent(i["exponent"]) ?? 1))
            case "turbulentvelocityrandom":
                // 주입기 **0x1401bb030** — 귀속 사슬: `stricmp`@0x1401c874f 'turbulentvelocityrandom'
                // → 호출부 0x1401c8782. (주의: 바로 앞 0x1401bad80 은 'inheritcontrolpointvelocity'
                // 의 주입기다. `.pdata` 조각이 연속이라 두 함수를 하나로 병합하면 이 셋이 통째로
                // 엉뚱한 원소에 붙는다 — 0x1401bad80 은 0x1401bb00c 에서 `ret` 하고 0x1401bb030 이
                // 새 프롤로그다. 함수 경계는 xref 가 있는 조각 시작으로 잡아야 한다.)
                //
                // speedmin/speedmax 는 **직교투영 플래그 의존**(아래 `injected` 주석 참조):
                // ortho 100/250(0x1401bb056·0x1401bb12a), 원근 0.5/1.0(0x1401bb060·0x1401bb134).
                // 어느 분기든 0 이 아니다 — 종전 0 은 난류 초기속도를 통째로 껐다.
                inits.append(.turbulentVelocityRandom(speedMin: injected(i, "speedmin", orthographic ? 100 : 0.5),   // 0x1401bb07b
                                                      speedMax: injected(i, "speedmax", orthographic ? 250 : 1),  // 0x1401bb14d
                                                      scale: injected(i, "scale", 1),          // 0x1401bb338 (플래그 무관)
                                                      offset: injected(i, "offset", 0)))       // 0x1401bb34a (플래그 무관)
            case "colorlist":
                // 실물: colors = ["r g b", ...] 0..1 스케일(colorrandom 의 0..255 와 다름 — 실측).
                let colors = (i["colors"] as? [Any] ?? []).compactMap { pvec3($0) }
                // **[2026-08-21 귀속 정정]** huenoise/saturationnoise/valuenoise 는 이 브랜치의
                // 키다(리더 0x1401c7e1e · 0x1401c7e5d · 0x1401c7e92 — 게이트 `"colorlist"`
                // @0x1401c7b56 와 다음 게이트 `"alpharandom"`@0x1401c7f37 사이). 종전엔
                // `hsvcolorrandom` 에서 읽었다. 부재 기본은 셋 다 실수 0(0x1401ba762 → 0x1401ba865).
                if !colors.isEmpty {
                    inits.append(.colorList(colors: colors,
                                            hueNoise: injected(i, "huenoise", 0),
                                            satNoise: injected(i, "saturationnoise", 0),
                                            valNoise: injected(i, "valuenoise", 0)))
                }
            case "hsvcolorrandom":
                // **[2026-08-20 정정] "데모 예제 = 기본값" 추정은 6필드 중 4필드가 틀렸다.**
                // 주입기 0x1401ba3e0 — 귀속 사슬: `stricmp`(0x1402c10d0) 호출 @0x1401c783a 가
                // 'hsvcolorrandom' 과 비교 → 같으면 0x1401c786d 에서 이 함수를 부른다. 두 번째 호출부
                // 0x1401c4b31 은 `memcmp`(0x140420ff0) 호출 @0x1401c4b20 으로 **같은 문자열**을
                // 비교하는 다른 디스패처라, 두 경로 모두 같은 원소를 가리킨다(귀속 단일).
                //
                // WE 의 중립은 "채도·명도 고정 1" 이 아니라 **0.5 에서 1 까지 무작위**다. 그리고
                // max 는 min 을 **승계하지 않는다** — 둘 다 독립 상수다. saturationmin 만 준
                // 자산(magic_color_sparkle 류)은 종전 [min,min] 고정이었지만 원본은 [min,1] 이다.
                let hueMin = injected(i, "huemin", 0)            // 0x1401ba408 (레지스터 0)
                let hueMax = injected(i, "huemax", 1)            // 0x1401ba4b7
                let satMin = injected(i, "saturationmin", 0.5)   // 0x1401ba669 → movsd @0x140492758
                let satMax = injected(i, "saturationmax", 1)     // 0x1401ba6d9 (승계 아님 — 상수)
                let valMin = injected(i, "valuemin", 0.5)        // 0x1401ba6f0
                let valMax = injected(i, "valuemax", 1)          // 0x1401ba716 (승계 아님 — 상수)
                inits.append(.hsvColorRandom(hueMin: hueMin, hueMax: hueMax,
                                             satMin: satMin, satMax: satMax,
                                             valMin: valMin, valMax: valMax,
                                             // huesteps 부재 기본은 0(연속)이 아니라 **6**(0x1401ba56d,
                                             // 인라인 tag=int) — 6단 색상환 양자화다.
                                             hueSteps: max(0, injectedInt(i, "huesteps", 6))))
                                             // huenoise/saturationnoise/valuenoise 는 **여기서 읽지 않는다** —
                                             // `colorlist` 의 키다(위 colorlist 케이스 주석 참조).
            case "mapsequencearoundcontrolpoint":
                // count 부재 기본은 0(= 시퀀스 없음)이 아니라 **32**(주입기 0x1401bbc90, 인라인
                // tag=int @0x1401bbcaf). 게이트: `stricmp`@0x1401c993a → 호출부 0x1401c9970.
                inits.append(.mapSequence(count: injected(i, "count", 32),
                                          mirror: (i["limitbehavior"] as? String) == "mirror", between: false))
                // F630: "0 1 0" 같은 회전축 — 각도 평면 선택(기본 z축 레거시, 마지막 지정 승).
                mapSeqAxis = pvec3(i["axis"]) ?? mapSeqAxis
                // 선언별 런타임 페이로드 — 근거는 `MapSequenceAroundSpec` 주석.
                // `flags` 는 **일부러 안 싣는다**: around 파스는 그 키를 읽지 않는다(미해결).
                let ab = mapSeqBoundsPair(i["bounds"])
                mapSeqAround.append(MapSequenceAroundSpec(
                    count: injected(i, "count", 32),
                    mirror: (i["limitbehavior"] as? String) == "mirror",
                    boundsMin: ab.x, boundsSpan: ab.y - ab.x,
                    speedMin: injectedVec3(i, "speedmin", Vec3(x: 0, y: 0, z: 0)),
                    speedMax: injectedVec3(i, "speedmax", Vec3(x: 0, y: 0, z: 0)),
                    axis: injectedVec3(i, "axis", Vec3(x: 0, y: 0, z: 1)),
                    controlPoint: mapSeqClampCP(i["controlpoint"], injected: 0)))
            case "mapsequencebetweencontrolpoints":
                // count 부재 기본 **32**(주입기 0x1401bc080, 인라인 tag=int @0x1401bc09f).
                // 게이트: `stricmp`@0x1401ca1e1 → 호출부 0x1401ca214.
                // arcamount 부재 기본 **0.3**(주입기 0x1401bc080, `movss xmm2, [0x140492694]`
                // @0x1401bc3cb → H_FLOAT @0x1401bc3dd). 리더 0x1401ca482 → [init+0x20].
                inits.append(.mapSequence(count: injected(i, "count", 32),
                                          mirror: (i["limitbehavior"] as? String) == "mirror", between: true))
                mapSeqArcAmount = injected(i, "arcamount", 0.3)
                // 페이로드 전문(파스·보존 전용) — 근거는 `MapSequenceBetweenSpec` 주석.
                let bb = mapSeqBoundsPair(i["bounds"])
                mapSeqBetween.append(MapSequenceBetweenSpec(
                    count: injected(i, "count", 32),
                    mirror: (i["limitbehavior"] as? String) == "mirror",
                    boundsMin: bb.x, boundsSpan: bb.y - bb.x,
                    cpStart: mapSeqClampCP(i["controlpointstart"], injected: 0),
                    cpEnd: mapSeqClampCP(i["controlpointend"], injected: 1),
                    flags: injectedInt(i, "flags", 0),
                    arcAmount: injected(i, "arcamount", 0.3),
                    arcDirection: injectedVec3(i, "arcdirection", Vec3(x: 0, y: 1, z: 0)),
                    sizeReduction: injected(i, "sizereductionamount", 0.9)))
            case "positionoffsetrandom":
                // `octaves` 클램프는 **부호 없는** 비교다 — `cmp eax,8 / jae → 8` 뒤 `cmp eax,1 /
                // cmovb → 1`(0x1401c9387–0x1401c9399). 음수는 8 로 간다.
                //
                // **[2026-08-25] 판정과 결과가 서로 다른 값 위에서 돌고 있었다.** 종전 코드는
                // 비교만 `Int32(truncatingIfNeeded:)` 로 좁히고 결과로는 **안 좁힌 원값**을 돌려줬다:
                //
                //     UInt32(bitPattern: Int32(truncatingIfNeeded: raw)) >= 8 ? 8 : max(1, raw)
                //                                                                        ~~~
                // `octaves: 4294967296`(=2³²) 은 절단하면 0 이라 `>= 8` 을 통과하고, `max(1, raw)`
                // 가 2³² 을 그대로 살려 보낸다. 이 값은 `ParticleSimulator.fbm` 의 `for _ in 0..<octaves`
                // 반복 횟수가 되고 그 fbm 은 **스폰 1개당 축마다 호출**되므로, 파티클 하나만 생겨도
                // 렌더 스레드가 사실상 영구 정지한다. `eax` 는 32비트 레지스터고 실물은 그 폭 위에서만
                // 판정·소비한다 — 좁힌 값을 **그대로 써야** 실물과 같다.
                //
                // 도달 가능한 저작값(8·-1·0..7)에서는 결과가 종전과 **비트동일**하다. 달라지는 것은
                // 32비트 절단이 필요한 |값| ≥ 2³¹ 뿐이고, 그건 원래 실물과 갈려 있던 자리다.
                let rawOctaves = pint(i["octaves"]) ?? 0
                let octaves32 = UInt32(bitPattern: Int32(truncatingIfNeeded: rawOctaves))
                let octaves = octaves32 >= 8 ? 8 : Int(max(1, octaves32))
                inits.append(.positionOffsetRandom(
                    directions: pvec3(i["directions"]) ?? (orthographic ? Vec3(x: 1, y: 1, z: 0) : Vec3(x: 1, y: 1, z: 1)),   // 주입 기본(직교 분기)
                    sign: pvec3(i["sign"]) ?? Vec3(x: 0, y: 0, z: 0),               // 주입 기본 "0 0 0"
                    scale: pfloat(i["scale"]) ?? 0,        // asFloat(null) = 0 (0x1400862ad)
                    distance: pfloat(i["distance"]) ?? 0,
                    timescale: pfloat(i["timescale"]) ?? 0,
                    octaves: octaves))
            case "inheritcontrolpointvelocity":
                // 이벤트 시스템 연동 보류 — 파스·보존까지만(시뮬 무시).
                inits.append(.inheritControlPointVelocity(
                    controlPoint: pint(i["controlpoint"]) ?? 0,
                    min: injected(i, "min", 0.1),      // 0x1401bade5 (플래그 무관)
                    max: injected(i, "max", 0.2)))     // 0x1401baea3 (플래그 무관)
            case "inheritinitialvaluefromevent":
                // 이벤트 값 채널 미구현 — 파스·보존까지만(시뮬 무시).
                // 하위 키는 `input` 하나뿐이다(0x1401cb09d). 부재 시 주입 기본 `setcolor`.
                inits.append(.inheritInitialValueFromEvent(
                    input: EventValueInput(weName: i["input"] as? String) ?? .setColor))
            case "remapinitialvalue":
                // 이벤트 시스템 연동 보류 — 파스·보존까지만(시뮬 무시).
                inits.append(.remapInitialValue(
                    output: i["output"] as? String,
                    // [2026-08-25] 실물 키는 outputrangemin/outputrangemax 다 — 종전에 읽던
                    // "min"/"max" 는 유령 키라 동봉 3건 전건이 nil 이었다(케이스 주석 툼스톤:
                    // wallpaper64.exe 0x48e710/0x48e688 · 인접 군 operation@0x48e610 등).
                    outputMin: pvec3OrScalar(i["outputrangemin"]),
                    outputMax: pvec3OrScalar(i["outputrangemax"]),
                    // 주입기 0x1401bc4b0: 부재 inputrangemin = int 0(0x1401bc58c) ·
                    // inputrangemax = int 1(0x1401bc676).
                    inputMin: injectedVec3OrScalar(i, "inputrangemin", Vec3(x: 0, y: 0, z: 0)),
                    inputMax: injectedVec3OrScalar(i, "inputrangemax", Vec3(x: 1, y: 1, z: 1))))
            case let other:
                WapleLog.warn("[Waple] SP4 unsupported initializer dropped: \(other ?? "nil")")
            }
        }
        return (inits, mapSeqAxis, mapSeqArcAmount, mapSeqBetween, mapSeqAround)
    }

    /// operator JSON 배열 → (파싱된 오퍼레이터, attract CP 인덱스 쌍, vortex 오디오반응) 조립.
    /// controlpointattract 의 CP id 는 controlpoint 배열이 오퍼레이터보다 뒤에 파스되므로
    /// (ops 인덱스, cpid) 만 보관했다가 def 조립 직전에 target 재조립(감사 V04).
    /// 컨트롤포인트 인덱스 클램프. WE 는 세 원소에서 **같은 규약**을 쓴다 —
    /// `ebx = 7; cmp eax, ebx; cmovb ebx, eax` (vortex 0x1401cdc11–0x1401cdc1c ·
    /// vortex_v2 0x1401ce1b1–0x1401ce1c2) 또는 `cmp eax,7 / jae → mov eax,7`
    /// (controlpointattract 0x1401ccc65 → 0x1401ccd01 · maintaindistancetocontrolpoint
    /// 0x1401cce37·0x1401cce9c). 비교가 **부호 없는** `cmovb`/`jae` 라서 음수도 7 로 간다 —
    /// `min(max(cp,0),7)` 로 두면 음수가 0 이 되어 갈린다.
    /// **도수 인용 규약.** 아래 주석들이 "동봉 N건" 을 인용할 때는 반드시 범위를 밝힌다 —
    /// `all`(파일 전수, 프리뷰 사본 포함) 또는 `unique`(파일 내용 sha256 중복 제거).
    /// 동봉 트리에는 프리셋 원본과 **바이트 동일한 프리뷰 사본**이 섞여 있어 그냥 세면 거의
    /// 두 배가 된다. 범위 없이 쓴 숫자들이 실제로 서로 어긋났다(`controlpointattract` 를
    /// "35인스턴스" 라고 적었는데 all 34 · unique 29 로 **어느 쪽도 아니었다**).
    /// 정본은 `spec/assets/particle-corpus.json`(생성기 `measure_particle_corpus.py`)이고
    /// `check_particle_corpus_census.py` 가 자산과의 일치를 CI 에서 강제한다.
    /// **[2026-09-01 r4-07]** 형제 `ParticleControlPointLimits.clampIndex` 로 위임한다.
    /// 종전 `(cp < 0 || cp >= 7) ? 7 : cp` 는 **32비트 절단이 없어** 같은 입력에서 형제와 다른
    /// CP 를 골랐다 — 엔진은 `ecx` 하위 32비트만 보고 `cmp r,7`/`cmovb`(부호 없는 below) 하므로
    /// `4294967299`(2³²+3) 은 절단하면 3 이라 **3** 이 맞는데 여기서는 7 로 접혔다.
    /// 판정식(0..<7 유지, 나머지 7)은 그대로다 — 절단만 더해져 실물과 같아진다.
    /// 도달: 저작 `controlpoint` 는 전부 0..7 이라 동봉·설치 코퍼스 도수 0(spec/assets/particle-corpus.json).
    private static func clampControlPoint(_ cp: Int) -> Int {
        ParticleControlPointLimits.clampIndex(cp)
    }

    private static func parseOperators(_ jsonArray: [Any], orthographic: Bool) -> (ops: [ParticleOperator],
                                                               attractCPIds: [(op: Int, cp: Int)],
                                                               vortexAudio: [AudioProcessing?],
                                                               blends: [BlendWindow],
                                                               collisions: [CollisionOperator]) {
        var ops: [ParticleOperator] = []
        // 충돌 6종 — `ParticleOperator` 케이스가 아니라 병렬 보존 테이블이다(`CollisionOperator` 주석).
        var collisions: [CollisionOperator] = []
        var opElementIndex = -1
        var attractCPIds: [(op: Int, cp: Int)] = []
        // F624: vortex 출현 순 병렬 오디오반응(WE: vortex 오디오반응 = particle speed 를 오디오에 연결).
        var vortexAudio: [AudioProcessing?] = []
        // G-C2-03 페이드 창은 **오퍼레이터마다 enum 연관값을 늘리는 대신 병렬 테이블**로 둔다.
        // 대상이 13종인데(BlendWindow 주석) 그만큼 case 를 바꾸면 소비처가 전부 어긋나고,
        // 창의 산술은 원소와 무관하게 동일하다 — 자리를 하나만 두는 편이 옳다.
        // 인덱스는 `ops` 와 1:1 이다(원소 하나가 ops 를 0개 또는 1개 추가하므로 아래 while 로 맞춘다).
        var blends: [BlendWindow] = []
        for case let o as [String: Any] in jsonArray {
            opElementIndex += 1
            defer {
                // WE 는 이 네 키를 **공용 파서 하나**(0x1401c2a40)에서만 읽는다. 대상이 아닌 원소가
                // 키를 적어 놓아도(동봉에 실제로 있다) 무시되므로, 소비 여부는 시뮬레이터가 가른다.
                let w = BlendWindow(inStart: pfloat(o["blendinstart"]) ?? 0,
                                    inEnd: pfloat(o["blendinend"]) ?? 0,
                                    outStart: pfloat(o["blendoutstart"]) ?? 1,
                                    outEnd: pfloat(o["blendoutend"]) ?? 1)
                while blends.count < ops.count { blends.append(w) }
            }
            switch o["name"] as? String {
            case "movement":
                ops.append(.movement(gravity: pvec3(o["gravity"]) ?? Vec3(x: 0, y: 0, z: 0),
                                     drag: pfloat(o["drag"]) ?? 0,
                                     flags: pint(o["flags"]) ?? 0))   // 0x1401cb3d3 — 부재 시 0
            case "alphafade":
                // **[2026-08-20] 부재 기본값은 0 이 아니라 0.5 다.** 원본 주입기 0x1401bce50 이
                // `fadeintime`(0x1401bce63) · `fadeouttime`(0x1401bcf23) 둘 다에
                // `movabs rbp, 0x3fe0000000000000`(= 0.5, 0x1401bce71) 을 심는다 — `Json::Value::find`
                // (0x140087490) 가 null 을 낼 때만이다.
                //
                // 상수 확인(재검증 2026-08-20): `movabs rbp, 0x3fe0000000000000`(0x1401bce71)
                // = f64 **0.5** 하나를 `fadeintime`·`fadeouttime` **양쪽에 재사용**한다.
                // 각 키 앞의 `find` → `test rax,rax` → `jne` 가 키가 있으면 주입을 건너뛴다.
                //
                // 이게 이번 라운드에서 도달이 가장 큰 자리다. **[2026-08-20 범위 명시]** 종전
                // "177건 중 97건" 은 범위 표기가 없었다 — 동봉 트리를 **내용 해시로 중복 제거**한
                // 값이다(프리뷰 사본이 원본과 바이트 동일이라 그렇게 세지 않으면 두 배로 뛴다).
                // 실측을 다시 하면:
                //   · 동봉 트리 전체(사본 포함)   250건 — fadeouttime 부재 138 · fadeintime 부재 29
                //   · 내용 해시 중복 제거          178건 — fadeouttime 부재  94 · fadeintime 부재 20
                // 어느 범위로 보든 **fadeouttime 부재가 절반을 넘는다**는 것이 요지다.
                //
                // fadeOut 0 은 `fadeFactor` 에서 페이드를 통째로 끄므로, 그 인스턴스들은 수명
                // 끝에 **팝** 하고 사라졌다 — WE 는 수명의 마지막 50% 에 걸쳐 서서히 사라진다.
                ops.append(.alphaFade(fadeInTime: injected(o, "fadeintime", 0.5),
                                      fadeOutTime: injected(o, "fadeouttime", 0.5)))
            case "sizechange":
                ops.append(.sizeChange(startTime: pfloat(o["starttime"]) ?? 0,
                                       startValue: pfloat(o["startvalue"]) ?? 1,
                                       endValue: pfloat(o["endvalue"]) ?? 0,
                                       endTime: pfloat(o["endtime"]) ?? 1))
            case "colorchange":
                ops.append(.colorChange(startTime: pfloat(o["starttime"]) ?? 0,
                                        startValue: pvec3(o["startvalue"]) ?? Vec3(x: 1, y: 1, z: 1),
                                        endValue: pvec3(o["endvalue"]) ?? Vec3(x: 0, y: 0, z: 0),
                                        endTime: pfloat(o["endtime"]) ?? 1))
            case "angularmovement":
                // F188: drag 파싱 — movement(위 497-498행)의 선형 drag 와 대칭(부재 시 0, 무회귀).
                ops.append(.angularMovement(force: pvec3(o["force"]) ?? Vec3(x: 0, y: 0, z: 0),
                                            drag: pfloat(o["drag"]) ?? 0))
            case "oscillatealpha":
                // fmax 부재 시 fmin 승계(scaleMax 와 동일 패턴) — 역범위 rng.range(fmin, 0) 방지(감사 V03).
                // scalemax 기본은 scalemin 승계가 아니라 1 고정(비퇴화, F189/F190) — 자매 oscillatesize 는
                // scale 생략 시 상수(무진동)가 정답이지만, alpha 는 scale 생략 인스턴스(데모·
                // magic_color_sparkle 등)도 트윙클을 내야 한다(실측: smax 가 smin 을 승계하면 scale
                // 전체 생략은 진폭 0, scalemin 단독 지정은 진폭이 상수로 죽는다 — WE 데모는 frequency 만
                // 지정하고도 가시 진동을 낸다).
                // **[2026-08-20] 주파수 기본값은 승계가 아니라 고정 상수다.** 주입기 0x1401bd910 이
                // frequencymin = 1.0(0x1401bd979) · frequencymax = **10.0**(0x1401bda2f) ·
                // scalemax = 1.0(0x1401bdb85, `movsd` @0x140492778) 을 심는다. 즉 fmax 는 fmin 을
                // 승계하지 않는다 — 위 "역범위 방지" 주석의 승계는 이제 불필요하다(둘 다 상수라
                // 역범위가 생기지 않는다). frequency 0 은 sin 을 상수로 만들어 연산자를 무력화하므로
                // 동봉 `oscillatealpha`(all 36 · unique 24) 중 frequencymin 부재 all 6·unique 3,
                // frequencymax 부재 all 4·unique 2 가 죽어 있었다.
                let smin = pfloat(o["scalemin"]) ?? 0
                let fmin = injected(o, "frequencymin", 1)
                ops.append(.oscillateAlpha(frequencyMin: fmin, frequencyMax: injected(o, "frequencymax", 10),
                                           scaleMin: smin, scaleMax: injected(o, "scalemax", 1),
                                           phaseMin: injected(o, "phasemin", 0), phaseMax: injected(o, "phasemax", 2 * .pi)))
            case "oscillateposition":
                // 주입기 0x1401bd5d0: frequencymin = 1.0(0x1401bd716) · frequencymax = **5.0**
                // (0x1401bd7cc). 자매 alpha/size 는 10.0 인데 **여기만 5.0** 이다 — 승계였다면
                // 절대 나오지 않을 값이라, 이 하나가 "고정 상수" 해석의 반증 가능한 증거다.
                let smin = pfloat(o["scalemin"]) ?? 0
                let fmin = injected(o, "frequencymin", 1)
                // **[2026-08-20 정정] 조건의 출처를 박았다 — 실측 동작은 0.5 가 아니라 10.0 이다.**
                // 종전 주석은 "파티클 시스템 최상위 JSON `flags` 에 bit10 이 없다" 로 0.5 를 골랐는데,
                // 그 bit10 은 JSON `flags` 가 아니라 **C++ 오브젝트 플래그**다(아래 `injected` 주석).
                // 동봉 두 트리 scene.json 355개 중 347개(97.7%)가 세운다.
                ops.append(.oscillatePosition(frequencyMin: fmin, frequencyMax: injected(o, "frequencymax", 5),
                                              scaleMin: smin, scaleMax: injected(o, "scalemax", orthographic ? 10 : 0.5),   // 0x1401bd8b5 (원근 0.5)
                                              phaseMin: injected(o, "phasemin", 0), phaseMax: injected(o, "phasemax", 2 * .pi),
                                              mask: injectedVec3(o, "mask", orthographic ? Vec3(x: 1, y: 1, z: 0) : Vec3(x: 1, y: 1, z: 1))))
            case "controlpointattract":
                // **[2026-08-20] 대상은 항상 컨트롤포인트다.** 런타임 핸들러(0x14024172d)는
                // `[r14+0xb4]`(cp 인덱스)로 `[sys+0x400]` 배열에서 CP 를 꺼내 그 위치만 쓴다
                // (0x140241769–0x140241794 복사·splat → 0x140241856 이후 `subps`).
                // `offset`(레코드 +0x10)은 **위치로 전혀 쓰이지 않는다** — 전 핸들러에서 참조가
                // `lea r8, [r14+0x10]`(0x14024194e) 한 곳뿐이고, 그건 삭제 함수에 넘기는 베이스
                // 포인터로 그쪽은 `[r8+0x50]`(= deletethreshold²)만 읽는다.
                //
                // 그래서 (a) `controlpoint` 부재 시에도 **CP0 을 바인딩**하고(주입 기본 0),
                // (b) `offset` 을 target 으로 쓰지 않는다. 동봉 `controlpointattract`(all 34 · unique 29) 중 cp 미지정 all 9·unique 8 은
                // 전건 CP0 이 원점이라 관측은 안 바뀌지만, CP 를 옮긴 씬에서 갈린다.
                //
                // 클램프는 **부호 없는** `cmp eax,7 / jae → mov eax,7`(0x1401ccc65 → 0x1401ccd01)
                // 이라 음수도 7 로 간다. `cpid < 8` 로 통과시키던 종전 규약과 다르다.
                attractCPIds.append((op: ops.count, cp: clampControlPoint(pint(o["controlpoint"]) ?? 0)))
                ops.append(.controlPointAttract(
                    scale: injected(o, "scale", orthographic ? 512 : 20),          // 0x140492934 (원근 20.0 @0x14049288c)
                    threshold: injected(o, "threshold", orthographic ? 512 : 5),  // 0x140492934 (원근 5.0 @0x140492858)
                    // 위 주석 참조 — 아래 CP 재베이크가 항상 덮어쓴다. `offset` 은 런타임에서
                    // 위치로 쓰이지 않으므로 여기서도 읽지 않는다.
                    target: Vec3(x: 0, y: 0, z: 0),
                    deleteThreshold: (pint(o["deletethreshold"]) ?? 0) != 0,
                    flags: pint(o["flags"]) ?? 2))   // 0x1401be245 — 주입 기본 2
            case "boids":
                ops.append(.boids(
                    separationThreshold: injected(o, "separationthreshold", orthographic ? 20 : 0.02),  // 0x1401bf726 (원근 0.02)
                    neighborThreshold: injected(o, "neighborthreshold", orthographic ? 50 : 0.2),      // 0x1401bf7f5 (원근 0.2)
                    maxSpeed: injected(o, "maxspeed", orthographic ? 500 : 1),                       // 0x1401bf8c4 (원근 1.0)
                    separationFactor: injected(o, "separationfactor", 15),        // f64 @0x140492818, 플래그 무관
                    alignmentFactor: injected(o, "alignmentfactor", 1),           // 0x1401bf9fd
                    cohesionFactor: injected(o, "cohesionfactor", 2),             // 0x1401bfa14
                    flags: pint(o["flags"]) ?? 1))                                // 0x1401bfa69 — 기본 1
            case "maintaindistancetocontrolpoint":
                // WE 는 `controlpoint` 부재 시 0 을 심는다(int 헬퍼 @0x1401be1fd 계열) — 실사용
                // 인스턴스(magic_vortex_orb)가 정확히 그 경우다. 이 원소는 지금까지 통째로
                // 드롭돼 있었으므로 CP0 바인딩에 회귀 위험이 없다.
                attractCPIds.append((op: ops.count, cp: clampControlPoint(pint(o["controlpoint"]) ?? 0)))
                ops.append(.maintainDistanceToControlPoint(
                    distance: injected(o, "distance", orthographic ? 200 : 1),          // 0x1401be2bc (원근 1.0 @0x1401be2c6)
                    variableStrength: injected(o, "variablestrength", 0),  // 0x1401be4d9, 플래그 무관
                    target: Vec3(x: 0, y: 0, z: 0)))                 // 아래 CP 재베이크에서 채운다
            case "vortex":
                // 중심은 `offset` 이 아니라 **CP 위치 + offset** 이다(실측 0x1402431be–0x14024322c:
                // `[r14+0xc0]` = cp 인덱스 → stride 0xd0 배열 `[sys+0x400]` → translation 을 splat 한 뒤
                // `addps` 로 offset 세 성분을 더한다). 아래 CP 재베이크에서 합쳐 굽는다 —
                // 동봉 `vortex`(all 9 · unique 7)는 전건 CP0 = 원점이라 관측은 안 바뀌지만, CP 를 옮긴 씬에서 갈린다.
                attractCPIds.append((op: ops.count, cp: clampControlPoint(pint(o["controlpoint"]) ?? 0)))
                // 주입기 0x1401bef00 .. 0x1401bf2c6 (`.pdata` 3조각 — 언와인드 체인으로 병합해야
                // 한다. 조각 하나만 읽으면 `speedinner` 의 상수가 **3번째 조각 첫 명령**
                // 0x1401bf22e 라 통째로 안 보인다). 게이트 `stricmp`@0x1401cd8a9 → "vortex",
                // 주입기 호출 @0x1401cd8e1.
                //
                // 종전 `?? 0` 은 소용돌이를 **아예 안 돌게** 만들었다: dOut(0) > dIn(0) 이 거짓 →
                // 보간 t = 0 → speed = sIn = 0 → 접선 가속이 0 이다. 실코퍼스 9건 중
                // distance* 부재 2건 · speedinner 부재 1건이 그 상태였다.
                ops.append(.vortex(axis: pvec3(o["axis"]) ?? Vec3(x: 0, y: 0, z: 1),   // "0 0 1", 플래그 무관
                                   // 아래 셋만 ortho/원근 조건부다(`test sil` → 0x14010daa0 이 읽는
                                   // `[scene+0x118]` bit10 = general.orthogonalprojection).
                                   distanceInner: injected(o, "distanceinner", orthographic ? 500 : 1),   // 0x1401bf0e3 (원근 1.0)
                                   distanceOuter: injected(o, "distanceouter", orthographic ? 650 : 2),   // 0x1401bf1ad (원근 2.0)
                                   speedInner: injected(o, "speedinner", orthographic ? 2500 : 1),        // 0x1401bf22e (원근 1.0)
                                   speedOuter: injected(o, "speedouter", 0),           // 0x1401bf24f xorps, 플래그 무관
                                   offset: pvec3(o["offset"]) ?? Vec3(x: 0, y: 0, z: 0),  // "0 0 0", 플래그 무관
                                   // `centerforce` 는 v1 의 키가 **아니다** — "centerforce"@0x14048f9f8
                                   // 를 집는 lea 가 전 바이너리에 2곳뿐이고 둘 다 v2 다(주입기
                                   // 0x1401bf5f5 ∈ 0x1401bf2d0, ctor 0x1401ce07a ∈ vortex_v2 구간).
                                   // 종전엔 주석으로 그렇게 적어 놓고 코드는 키를 **읽었다** —
                                   // `{"name":"vortex","centerforce":5}` 면 WE 는 무시하는데 Waple 은
                                   // 반경 감쇠를 걸었다. 상수 0 으로 못박는다.
                                   centerForce: 0,
                                   flags: pint(o["flags"]) ?? 0))
                vortexAudio.append(AudioProcessing.parse(o))
            case "vortex_v2":
                // v2 의 중심은 **CP 위치 그대로**다 — v1 과 달리 offset 을 더하지 않는다
                // (프리앰블에 `addps [r14+0x10..0x30]` 이 없다). v2 는 offset 키 자체를 읽지 않아
                // 파스가 (0,0,0) 을 넣으므로, 아래 재베이크의 "CP + offset" 이 자동으로 CP 가 된다.
                attractCPIds.append((op: ops.count, cp: clampControlPoint(pint(o["controlpoint"]) ?? 0)))
                // 주입기 0x1401bf2d0 .. 0x1401bf6f8 (`.pdata` 3조각). **진입점 주의**: `centerforce`
                // 주입 호출부 0x1401bf5ff 이 속한 조각의 시작(0x1401bf3c8)은 진입점이 아니다 —
                // 그 조각만 읽으면 수치 주입 12개 중 11개를 놓친다. 게이트 `stricmp`@0x1401cde40.
                //
                // [2026-08-20 정정] 종전 주석의 "speedouter 부재 = speedinner 승계" 는 틀렸다.
                // 주입기는 0x1401bf5e0 에서 `xorps xmm2,xmm2` 로 **0.0** 을 심고 플래그와도
                // 무관하다(자매 vortex 의 0x1401bf24f 도 동일). 승계 규칙은 WE 에 없다.
                //
                // [2026-08-20 정정] `offset` 은 vortex_v2 에 **없다**. "offset" 문자열을 lea 로
                // 집는 곳이 전 바이너리에 10군데인데, vortex_v2 주입기 구간과 그 핸들러
                // (0x1401cde7e..0x1401ce3f0) 안에는 하나도 없다 — 자매 `vortex` 쪽
                // (0x1401bef1a·0x1401bef69, 핸들러 0x1401cd8e6)에만 있다. JSON 에 적어도 WE 는
                // 무시하므로 여기서도 무시한다(실코퍼스 5건 전부 부재라 관측 무영향).
                //
                // **[2026-08-20 재정정 — 주입과 소비는 다르다]** ring 4키는 주입기에서 무조건
                // 주입되지만(0x1401bf632 의 `test sil,sil` 은 "어떤 값이냐"만 가른다), **소비는
                // `flags & 4` 게이트를 지나야 한다**: 런타임이 `test byte [r14+0x110], 4`
                // (0x1402434eb) 로 보고 비면 `je 0x1402437f8`(0x14024356f)로 **비-ring 루프**로
                // 간다. 즉 주입 상수는 JSON 에 실리지만 힘으로는 쓰이지 않는다.
                //
                // 이 구분을 놓쳐 직전 커밋에서 ring 을 항상 켰다 — 동봉 vortex_v2 5건의 flags 는
                // 3·2·2·2·부재로 **어느 것도 bit2(=4)를 갖지 않으므로 실코퍼스에서 ring 은 한 번도
                // 켜지지 않는다**. `magic_vortex_orb` 는 ring 키를 적어 두고도 flags 가 2라 꺼져 있다.
                //
                // **상수는 실측이지만 링의 힘 수식은 여전히 추정이다** — VortexRing 주석 참조.
                let v2Flags = pint(o["flags"]) ?? 0
                let v2Ring: VortexRing? = (v2Flags & 4) == 0 ? nil : VortexRing(
                    radius: injected(o, "ringradius", orthographic ? 300 : 1),             // 0x1401bf637 (원근 1.0)
                    pullDistance: injected(o, "ringpulldistance", orthographic ? 50 : 0.25),  // 0x1401bf644 (원근 0.25)
                    pullForce: injected(o, "ringpullforce", orthographic ? 10 : 0.05),        // 0x1401bf65e (원근 0.05)
                    width: injected(o, "ringwidth", orthographic ? 50 : 0.2))                // xmm6 @0x1401bf6b5 (원근 0.2)
                ops.append(.vortex(axis: pvec3(o["axis"]) ?? Vec3(x: 0, y: 0, z: 1),  // "0 0 1", 플래그 무관
                                   distanceInner: injected(o, "distanceinner", orthographic ? 500 : 1),  // 0x1401bf3df (원근 1.0)
                                   distanceOuter: injected(o, "distanceouter", orthographic ? 650 : 2),  // 0x1401bf4a4 (원근 2.0)
                                   speedInner: injected(o, "speedinner", orthographic ? 2500 : 1),       // 0x1401bf56e (원근 1.0)
                                   speedOuter: injected(o, "speedouter", 0),          // 0x1401bf5e0 xorps, 플래그 무관
                                   offset: Vec3(x: 0, y: 0, z: 0),                    // WE 는 읽지 않는다(위 참조)
                                   // vortex_v2 **만** centerforce 를 심는다(0x1401bf5ff, 플래그 무관 1.0).
                                   // 자매 `vortex`(주입기 0x1401bef00)는 centerforce 문자열조차 없으므로
                                   // 그쪽 `?? 0` 은 옳다 — 두 원소를 같이 고치면 안 된다.
                                   // `flags & 2` 일 때만 읽는다 — 아니면 핸들러가 0x1401ce0b0 에서
                                   // `xorps xmm9,xmm9` 로 0 을 굽는다(`test r14b,2` / `je` @0x1401ce074).
                                   centerForce: (v2Flags & 2) != 0 ? injected(o, "centerforce", 1) : 0,
                                   // `variablestrength`/`reductioninner`/`reductionouter` 는 v2 의 키도
                                   // 아니다. 각 문자열의 lea 를 전수로 보면 전자는 주입기 0x1401be2a0 과
                                   // ctor 0x1401ccf0b(= maintaindistancetocontrolpoint), 후자 둘은 주입기
                                   // 0x1401be810 과 ctor 0x1401cd252/0x1401cd285
                                   // (= reducemovementnearcontrolpoint) 에만 있다. 소용돌이 어느 쪽도
                                   // 읽지 않으므로 "파스·보존" 필드째 들어냈다.
                                   ring: v2Ring, flags: v2Flags))
                vortexAudio.append(AudioProcessing.parse(o))
            case "turbulence":
                // **[2026-08-20 정정] 종전 상수는 추정이었고, 진짜 주입기는 0x1401beb80 이다.**
                // 귀속 사슬: `stricmp`(0x1402c10d0) 호출 @0x1401cd423 이 'turbulence' 와 비교 →
                // 같으면 0x1401cd45c 에서 0x1401beb80 을 부른다. (종전 조사에서 "0x1401bb32x 근처"
                // 로 본 timescale/scale = 1.0/1.0 은 **turbulentvelocityrandom** 것이다 — 위 참조.)
                //
                // scale 0.01 은 우연히 맞았다(ortho 분기). timescale 0 은 **양쪽 분기 어디에도 없다**:
                // ortho 20.0(0x1401bebb1) · 원근 1.0(xmm7 @0x1401beba5). 정적장이 아니라 시간에 따라
                // 흐르는 장이다. mask 도 ortho 는 (1,1,0) — 2D 씬에서 z 를 잠근다.
                ops.append(.turbulence(speedMin: injected(o, "speedmin", orthographic ? 500 : 1),      // 0x1401bed85 (원근 1.0)
                                       speedMax: injected(o, "speedmax", orthographic ? 1000 : 5),     // 0x1401bee64 (원근 5.0)
                                       scale: injected(o, "scale", orthographic ? 0.01 : 0.5),           // 0x1401becc5 (원근 0.5)
                                       timeScale: injected(o, "timescale", orthographic ? 20 : 1),     // 0x1401bebd4 (원근 1.0)
                                       mask: injectedVec3(o, "mask", orthographic ? Vec3(x: 1, y: 1, z: 0) : Vec3(x: 1, y: 1, z: 1)), // 0x1401bec98 (원근 "1 1 1")
                                       phaseMin: injected(o, "phasemin", 0),        // 0x1401beec5 (플래그 무관)
                                       phaseMax: injected(o, "phasemax", 0)))       // 0x1401beeed (플래그 무관)
            case "oscillatesize":
                // 주입기 0x1401bdbf0: frequencymin = 1.0(0x1401bdc59) · frequencymax = 10.0
                // (0x1401bdd0f) · scalemin = **0.8**(0x1401bddc5) · scalemax = **1.2**
                // (0x1401bde6f, `movsd` @0x140492790). 종전 (1, 승계)는 진폭 0(= 무진동)이라
                // 동봉 `oscillatesize`(all 8 · unique 5) 중 scalemin 부재 all 2·unique 1,
                // scalemax 부재 all 2·unique 1 이 죽어
                // 있었다. WE 는 크기를 ±20% 로 맥동시킨다.
                let smin = injected(o, "scalemin", 0.8)
                let fmin = injected(o, "frequencymin", 1)
                ops.append(.oscillateSize(frequencyMin: fmin, frequencyMax: injected(o, "frequencymax", 10),
                                          scaleMin: smin, scaleMax: injected(o, "scalemax", 1.2),
                                          phaseMin: injected(o, "phasemin", 0), phaseMax: injected(o, "phasemax", 2 * .pi)))
            case "alphachange":
                ops.append(.alphaChange(startTime: pfloat(o["starttime"]) ?? 0,
                                        endTime: pfloat(o["endtime"]) ?? 1,
                                        startValue: pfloat(o["startvalue"]) ?? 1,
                                        endValue: pfloat(o["endvalue"]) ?? 0))
            case "remapvalue":
                // Original operation mapper returns sentinel5 for an unknown token; its VM arm is a no-op.
                if let token = o["operation"] as? String, RemapOperation(rawValue: token.lowercased()) == nil {
                    break
                }
                let fbm = (o["transformfunction"] as? String) == "fbmnoise"
                // 부재 기본 2.0 — 주입기 0x1401bfbb0(게이트 `stricmp`@0x1401ce667 'remapvalue'
                // → 호출부 0x1401ce6a0), 실수 주입기 호출 @0x1401bfff3. 플래그 무관.
                let scale = injected(o, "transforminputscale", 2)
                let outputName = (o["output"] as? String)?.lowercased()
                // 확장 키(엔진 어휘) 존재 여부 — 전부 부재 + 레거시 출력(velocity/speed)이면
                // 기존 .remapValue 경로(시뮬 비트동일 무회귀).
                // `inputrangemin`/`inputrangemax` 도 확장 키다 — 레거시 경로(.remapValue)에는
                // 입력 구간을 실을 자리가 없어서, 이 둘이 있으면 반드시 Ex 경로로 보내야 한다.
                // (동봉 도달은 0 — `inputrange*` 를 쓰는 3+1건이 전부 output=color 라 이미 Ex 였다.)
                // `inputcomponent`/`outputcomponent` 는 **실물 키**다(`0x14048f760`/`0x14048f810`).
                // `component` 는 Waple 레거시 별칭이라 남겨 둔다 — 셋 다 동봉 도달 0건이다.
                //
                // `flags`도 확장 키다. 레거시 `.remapValue`에는 플래그 슬롯이 없어, 명시 flags:3인
                // rain speed 3건을 그쪽으로 보내면 VM의 bit1 출력 클램프(`[0,1]`)가 소실된다.
                // 원본 파스 `[op+0x1c]`(0x1401ce829–0x1401ce83d), 소비/클램프
                // 0x140244986·0x140245791–0x1402457a3. inputrange*와 같은 정보보존 경계다.
                let extKeys = ["input", "operation", "transformoctaves", "flags",
                               "blendinstart", "blendinend", "blendoutstart", "blendoutend",
                               "inputcontrolpoint0", "inputcontrolpoint1",
                               "outputcontrolpoint0", "outputcontrolpoint1",
                               "inputcomponent", "outputcomponent", "component",
                               "inputrangemin", "inputrangemax"]
                let hasExt = extKeys.contains { o[$0] != nil }
                // `operation` 은 산술 축(아래 remapAxes)과 RemapSpec 양쪽이 쓴다 — 한 번만 판다.
                let parsedOperation = (o["operation"] as? String).flatMap { RemapOperation(rawValue: $0.lowercased()) }
                if !hasExt, outputName == "velocity" {
                    ops.append(.remapValue(output: .velocity(min: pvec3OrScalar(o["outputrangemin"]) ?? Vec3(x: 0, y: 0, z: 0),
                                                             max: pvec3OrScalar(o["outputrangemax"]) ?? Vec3(x: 0, y: 0, z: 0)),
                                           fbm: fbm, inputScale: scale))
                } else if !hasExt, outputName == "speed" {
                    ops.append(.remapValue(output: .speed(min: pfloat(o["outputrangemin"]) ?? 0,
                                                          max: pfloat(o["outputrangemax"]) ?? 1),
                                           fbm: fbm, inputScale: scale))
                } else if let axes = remapAxes(outputName, operation: parsedOperation) {
                    let spec = RemapSpec(
                        outputChannel: axes.channel,
                        operation: axes.operation,
                        // 주입기 `0x1401bfc21`/`0x1401bfc0b` 둘 다 `[0x140484e40]` = "all".
                        outputComponent: premapcomponent(o["outputcomponent"]) ?? .all,
                        // `component` 는 실물 키가 아니다(바이너리 0건) — Waple 레거시 별칭이라
                        // `inputcomponent` 가 없을 때만 본다. 둘 다 동봉 도달 0건.
                        inputComponent: premapcomponent(o["inputcomponent"])
                            ?? pcomponent(o["component"]).map { RemapSpec.legacyComponent($0) } ?? .all,
                        verb: axes.fused,
                        input: (o["input"] as? String).flatMap { RemapInput(rawValue: $0.lowercased()) },
                        transform: (o["transformfunction"] as? String).flatMap { RemapTransform(rawValue: $0.lowercased()) },
                        // [2026-08-25] 상한을 건다. 하한만 있고 상한이 없어서 이 값이
                        // `ParticleSimulator.remapNoiseOctaves` 의 `for _ in 0..<max(1, octaves)` 반복 횟수로
                        // 그대로 들어갔다 — 파티클마다 **매 스텝** 도는 루프라 큰 값 하나로 멈춘다.
                        //
                        // 32 는 발명한 수가 아니라 **수렴점 실측**이다. `remapNoiseOctaves` 는
                        // `amp *= 0.5` 로 기여가 반씩 줄어 어느 지점부터 `sum` 의 ulp 아래로 떨어진다.
                        // 실제 `SimplexNoise.snoise1` 로 무작위 20,000 표본(x ∈ ±10⁶, salt ∈ ±10³)을
                        // 돌려 출력이 더 이상 변하지 않는 최소 옥타브를 재니 **최악 25** 였고
                        // 512 까지 안정이었다. 32 는 그 위 여유 7 이다 — 즉 도달 가능한 어떤
                        // 저작값에서도 결과가 비트동일하고, 바뀌는 것은 벽시계뿐이다.
                        // (참고: `snoise1` 은 `fold()` 가 비유한값을 0 으로 막으므로 `t *= 2` 가
                        //  inf 로 넘쳐도 NaN 은 나지 않는다 — 여기서 막는 것은 발산이 아니라 정지다.)
                        octaves: min(32, max(1, pint(o["transformoctaves"]) ?? 3)),
                        inputScale: scale,
                        // 부재만 주입(int 1) — 공유 꼬리 `0x1401d8040` 이 `find` 로 게이트한다.
                        // 리더는 `asUInt`(`0x140085f70` @`0x1401ce831`) **직독**이고 `isNumeric`
                        // 게이트가 없다 → JSON 불리언은 1/0 으로 들어온다(함정 18).
                        // `strictInt` 가 `NSNumber`(=`__NSCFBoolean`) 를 그대로 받아 그 규약을 만족한다.
                        flags: injectedInt(o, "flags", RemapValueMath.InjectedDefault.flags),
                        outMin: pvec3OrScalar(o["outputrangemin"]) ?? Vec3(x: 0, y: 0, z: 0),
                        outMax: pvec3OrScalar(o["outputrangemax"]) ?? Vec3(x: 1, y: 1, z: 1),
                        blendInStart: pfloat(o["blendinstart"]) ?? 0,
                        blendInEnd: pfloat(o["blendinend"]) ?? 0,
                        // 부재 기본은 0 이 아니라 **1.0** 이다(0x1401c2c26 movabs / 0x1401c2cd3).
                        blendOutStart: pfloat(o["blendoutstart"]) ?? 1,
                        blendOutEnd: pfloat(o["blendoutend"]) ?? 1,
                        inputCP0: clampControlPoint(pint(o["inputcontrolpoint0"]) ?? 0),
                        inputCP1: clampControlPoint(pint(o["inputcontrolpoint1"]) ?? 1),
                        outputCP0: clampControlPoint(pint(o["outputcontrolpoint0"]) ?? 0),
                        outputCP1: clampControlPoint(pint(o["outputcontrolpoint1"]) ?? 1),
                        // 주입기 0x1401bfbb0: 부재 시 min=int 0(0x1401bfc8c) · max=int 1(0x1401bfd76).
                        // 리더는 outputrange* 와 같은 vec3-또는-스칼라(0x1401ce836 / 0x1401ce98c).
                        inMin: injectedVec3OrScalar(o, "inputrangemin", Vec3(x: 0, y: 0, z: 0)),
                        inMax: injectedVec3OrScalar(o, "inputrangemax", Vec3(x: 1, y: 1, z: 1)))
                    ops.append(.remapValueEx(spec: spec))
                } else {
                    // 실물 매퍼(0x140260f50)가 못 찾으면 센티넬 0x15 를 내고, VM 이
                    // `dec`+`cmp 0x11`+`ja`(0x140245993)로 걸러 **무동작**이 된다. 드롭과 관측이 같다.
                    WapleLog.warn("[Waple] remapvalue unknown output channel dropped: \(outputName ?? "nil")")
                }
            case "capvelocity":
                // G-C2-01. 주입기 0x1401bfab0 이 `maxspeed` 부재에 100 을 심는다(2D 경로 상수
                // 0x1404928f8; 월드 단위 경로는 1.0). 동봉 `capvelocity`(all 3 · unique 3)는 전건 maxspeed 명시라
                // 이 기본값이 실제로 도달하진 않지만 기록을 원본에 맞춘다.
                //
                // blendinstart/blendinend(동봉 `capvelocity` 3건 전건 보유)는 **여기서 소비하지 않는다** — 실물은
                // 블렌드 창이 유의미할 때만 opcode 를 0x12→0x26 으로 올려 가중 핸들러
                // (0x140244790)를 타고, 그 가중치는 `w=clamp01((f−inStart)·invIn)·clamp01((outStart−f)·invOut)`
                // (0x14022a530) 로 `s = 1 + w·(s₀−1)` 를 만든다. 오퍼레이터 공통 블렌딩은 G-C2-03 의
                // 몫이라 여기선 무가중(w≡1) 적용이다 — 드롭보다 원본에 가깝고, G-C2-03 이 들어오면
                // 이 자리만 가중치를 곱하면 된다.
                ops.append(.capVelocity(maxSpeed: injected(o, "maxspeed", orthographic ? 100 : 1)))
            case "reducemovementnearcontrolpoint":
                // G-C2-01. 동봉 9인스턴스(오퍼레이터 미구현 중 최다)로 도달이 가장 크다.
                // controlpoint 는 주입기 0x1401be834–0x1401be87f 가 **정수 0 을 심으므로**
                // (타입 태그 1=intValue @0x1401be862, 값 0 @0x1401be87f) 키 부재도 CP0 바인딩이다.
                // 실제로 thunderbolt.json 은 CP 무명시(→CP0)와 controlpoint:1 을 한 쌍으로 쓴다.
                // **[2026-08-20]** 종전 주석의 "controlpointattract 의 '키 있을 때만' 규약과
                // 다르다" 는 이제 사실이 아니다 — 그쪽도 항상 CP 를 바인딩하도록 고쳤다.
                // 클램프도 `clampControlPoint` 로 통일한다(0x1401cd2ec·0x1401cd351 의 `cmp eax,7`
                // 은 부호 없는 비교라 음수도 7 이다 — `min(max(0,cp),7)` 은 0 으로 보냈다).
                attractCPIds.append((op: ops.count, cp: clampControlPoint(pint(o["controlpoint"]) ?? 0)))
                ops.append(.reduceMovementNearControlPoint(
                    distanceInner: injected(o, "distanceinner", 100),
                    distanceOuter: injected(o, "distanceouter", 350),
                    reductionInner: injected(o, "reductioninner", 100),
                    reductionOuter: injected(o, "reductionouter", 0),
                    target: Vec3(x: 0, y: 0, z: 0)))
            case "maintaindistancebetweencontrolpoints":
                ops.append(.maintainDistanceBetweenControlPoints(
                    start: clampControlPoint(injectedInt(o, "controlpointstart", 0)),
                    end: clampControlPoint(injectedInt(o, "controlpointend", 1))))
            case "inheritvaluefromevent":
                // 이벤트 값 채널 미구현 — 파스·보존까지만(시뮬 무시). 주입 기본은 이니셜라이저
                // 형제와 다르다: `setcoloropacity`(0x1401c0080 → 테이블 슬롯 4).
                ops.append(.inheritValueFromEvent(
                    input: EventValueInput(weName: o["input"] as? String) ?? .setColorOpacity))
            case "collisionplane", "collisionsphere", "collisionbox",
                 "collisionbounds", "collisionquad", "collisionmodel":
                // 파스·보존 전용(시뮬 미구현) — 형상 키는 아직 안 읽는다. 근거는 `CollisionOperator` 주석.
                // 공통 두 키만 담는다: 주입 기본 behavior "bounce"(0x1401c018d 블록) · bouncefactor 0.5
                // (`movabs 0x3fe0000000000000` @0x1401c0100), 리더 0x1401c0403 / 0x1401c0429.
                let shapeName = String((o["name"] as? String ?? "").dropFirst("collision".count))
                guard let shape = CollisionShape(rawValue: shapeName) else {
                    WapleLog.warn("[Waple] SP4 unsupported operator dropped: \(o["name"] as? String ?? "nil")")
                    break
                }
                collisions.append(CollisionOperator(
                    shape: shape,
                    behavior: CollisionBehavior(weName: o["collisionbehavior"] as? String),
                    bounceFactor: injected(o, "bouncefactor", 0.5),
                    sourceIndex: opElementIndex))
            case let other:
                WapleLog.warn("[Waple] SP4 unsupported operator dropped: \(other ?? "nil")")
            }
        }
        return (ops, attractCPIds, vortexAudio, blends, collisions)
    }

    /// resolveChild: 자식 json 경로 → def (호출측이 pkg/머티리얼/재귀 리졸브 담당). nil 리졸브 = 링크 드롭+로그.
    /// instanceOverride: 씬 오브젝트 "instanceoverride". 정적 파스 적용은 루트 def 전용이고 전체
    /// 오버라이드는 자식에 넘기지 않는다. 단, 런타임 owner가 공유하는 `count` 배수만 opcode4를 위해
    /// 모든 자식/손자 def의 `instanceCountMultiplier`에 재귀 주입한다.
    /// 파스 **중** 적용해야 하는 이유: controlpointattract 의 target 이 CP 로 베이크되므로(아래 attractCPIds
    /// 재바인딩) CP 오버라이드는 베이크 전에 반영돼야 한다 — 사후 def 복제는 이 지점에 못 미친다.
    public static func parse(_ json: [String: Any], material: ParticleMaterial?,
                             orthographic: Bool = true, instanceOverride: ParticleInstanceOverride? = nil,
                             resolveChild: ((String) -> ParticleSystemDef?)? = nil) -> ParticleSystemDef {
        var emitters: [Emitter] = []
        // emitters 와 병렬(같은 case 에서 함께 append) — 오디오반응 rate 변조에 이미터별 파라미터 공급.
        var emitterAudio: [AudioProcessing?] = []
        // F620/F627: speedmin/speedmax·box distancemin 도 emitters 와 병렬로 함께 append.
        var emitterSpeed: [SIMD2<Float>] = []
        // sphererandom(+0xe0)/boxrandom(+0x98)의 controlpoint. 런타임 레코드는 각각 +0xf0/+0xa8.
        var emitterControlPoints: [Int] = []
        var boxDistanceMin: [Vec3?] = []
        // 주기 방출(minperiodicduration…maxtoemitperperiod @0x48f3c0–0x48f4b8)도 emitters 와 병렬.
        var emitterPeriodic: [PeriodicEmission?] = []
        // 방출 창(duration/delay) — 세 이미터 케이스에서 emitters 와 함께 append.
        var emitterWindow: [EmitterWindow] = []
        // cone — sphererandom 바인더에만 있는 키(0x1401b94ae). 다른 이미터는 0 으로 채워 병렬 유지.
        var emitterCone: [Float] = []
        /// `emitter[].duration` / `emitter[].delay`. 파서 0x1401c1c70 이 `asFloat` 로 읽고
        /// **부재 기본은 0**(주입 상수 없음 — null 의 asFloat). 의미·소비 지점은 `EmitterWindow` 주석.
        /// 세 이미터 이름이 같은 base 파서를 공유하므로(호출부 0x1401c61d6 · 0x1401c691e ·
        /// 0x1401c6e28) sphererandom/boxrandom/layerimage 모두 같은 규약이다.
        func parseWindow(_ e: [String: Any]) -> EmitterWindow {
            EmitterWindow(duration: injected(e, "duration", 0), delay: injected(e, "delay", 0))
        }
        /// **[2026-08-20] "[추정]" 을 뗀다 — 이미터 base 파서(0x1401c1c70)를 끝까지 읽었다.**
        ///
        /// 다섯 키의 저장 위치와 처리가 전부 확정이다:
        ///   minperiodicduration → [+0x18](0x1401c1d66)   maxperiodicduration → [+0x1c](0x1401c1dac)
        ///   minperiodicdelay    → [+0x20](0x1401c1d89)   maxperiodicdelay    → [+0x24](0x1401c1dcf)
        ///   maxtoemitperperiod  (0x1401c1dd4)
        /// 그리고 함수 꼬리(0x1401c1deb-0x1401c1e0c)가 **min 을 max 로 클램프**한다:
        ///   `[+0x18] = minss([+0x1c], [+0x18])` · `[+0x20] = minss([+0x24], [+0x20])`
        /// max 는 건드리지 않는다 — 즉 min > max 면 min 이 내려가고 범위가 [max, max] 가 된다.
        ///
        /// **부재 기본값은 0 이 아니다** — 다섯 키 전부 주입 대상이다. 이미터 기본값 주입기
        /// (진입 **0x1401b8df0**)의 꼬리 0x1401b907d-0x1401b90f5 가 심는다:
        ///     minperiodicduration = 2.0(0x1401b907d)   maxperiodicduration = 3.0(0x1401b9094)
        ///     minperiodicdelay    = 1.0(0x1401b90ab)   maxperiodicdelay    = 2.0(0x1401b90c2)
        ///     maxtoemitperperiod  = 0  (정수 헬퍼 0x1401d7be0 으로 tail-jmp)
        /// 실수 주입은 공용 헬퍼 0x1401d7d30 이 한다 — `strlen` → `find`(0x140087490) →
        /// `test rax,rax` / `jne`(있으면 건너뜀) → `cvtss2sd` → 저장. 여기도 **부재일 때만**이다.
        ///
        /// **[정정 2026-08-20] 이 자리를 한 번 틀렸다.** 직전 커밋은 "주기 키에는 기본값 주입이
        /// 없다(= 전부 0)" 고 적었는데 정반대다. 원인은 디스어셈블 방법이었다 — 주입기를
        /// 0x1401b8e09 부터 **고정 바이트 창**으로 읽었는데 그 주소는 함수 진입이 아니라 체인된
        /// `.pdata` 조각의 경계였고, 창이 `instantaneous` 블록에서 끊겨 주기 꼬리를 통째로 놓쳤다.
        /// 교훈: 함수 경계는 `.pdata` 로 잡되 **체인된 조각을 병합**해야 한다. 고정 창은 안 된다.
        ///
        /// 실물 도달 0: 주기 키를 쓰는 이미터 5개(thunderbolt ×2, thunderbolt_beam_child ×2,
        /// water_droplets_periodic)가 네 min/max 를 **전건 명시**하고 전건 min ≤ max 다.
        /// 워크샵 자산이 max 를 생략하면 직전 코드는 창 길이가 0 으로 붕괴해 방출이 죽었다.
        func parsePeriodic(_ e: [String: Any]) -> PeriodicEmission? {
            let dMin = pfloat(e["minperiodicduration"]), dMax = pfloat(e["maxperiodicduration"])
            let pMin = pfloat(e["minperiodicdelay"]), pMax = pfloat(e["maxperiodicdelay"])
            let quota = pint(e["maxtoemitperperiod"])
            guard dMin != nil || dMax != nil || pMin != nil || pMax != nil || quota != nil else { return nil }
            let dLo = injected(e, "minperiodicduration", 2), dHi = injected(e, "maxperiodicduration", 3)
            let pLo = injected(e, "minperiodicdelay", 1), pHi = injected(e, "maxperiodicdelay", 2)
            // 꼬리 클램프(0x1401c1deb-0x1401c1e0c): min 만 max 로 내린다. max 는 안 건드린다.
            return PeriodicEmission(durationMin: Swift.min(dLo, dHi), durationMax: dHi,
                                    delayMin: Swift.min(pLo, pHi), delayMax: pHi,
                                    maxPerPeriod: max(0, quota ?? 0))
        }
        // **[2026-08-20] `rate` 부재 기본값은 0 이 아니라 10.0 이다.** 이미터 기본값 주입기
        // 0x1401b8e09 가 `movabs rcx, 0x4024000000000000`(= 10.0, 0x1401b8e59) 을 심는다 —
        // `Json::Value::find`(0x140087490) 가 null 을 낼 때만이다. 실물 도달은 293건 중 4건
        // (sphererandom 2 + boxrandom 2)으로 작지만, 그 4건은 종전에 **연속 방출이 없었다**.
        //
        // 테스트 픽스처 9곳이 `instantaneous` 만 주고 `rate` 를 생략하고 있었다 — 전부
        // "버스트 전용" 의도라 `"rate":0` 을 명시해 기본값과 분리했다. 픽스처가 기본값에
        // 묵시적으로 기대던 것을 드러낸 것이지, 기대를 바꾼 게 아니다.
        for case let e as [String: Any] in (json["emitter"] as? [Any] ?? []) {
            // F620: speedmin 부재 시 0, speedmax 부재 시 speedmin 승계(고정속도) — 부호 있는 초기속도.
            let speedMin = pfloat(e["speedmin"]) ?? 0
            let speedMax = pfloat(e["speedmax"]) ?? speedMin
            switch e["name"] as? String {
            case "sphererandom":
                emitters.append(.sphere(
                    origin: pvec3(e["origin"]) ?? Vec3(x: 0, y: 0, z: 0),
                    // 부재 기본 (1,1,0) — **인접 추정이 아니라 실측이다**(2026-08-20). 주입기가
                    // 0x1401b9339 에서 `mov eax, [0x14048f488]` + 0x1401b934c 의 5번째 바이트를
                    // 복사해 길이 5 문자열 "1 1 0" 을 만든다(find @0x1401b92fd, tag=4).
                    directions: injectedVec3(e, "directions", Vec3(x: 1, y: 1, z: 0)),
                    distanceMin: injected(e, "distancemin", 0),    // 0x1401b944a (플래그 무관)
                    // distancemax 는 직교투영 플래그 의존: ortho **256**(0x1401b9454), 원근 1.0
                    // (0x1401b945e). 주입기 0x1401b9100, 게이트 `stricmp`@0x1401c5c7c 'sphererandom'
                    // → 호출부 0x1401c5cb2. 도달 2/542 로 작지만 0 은 어느 분기도 아니다.
                    distanceMax: injected(e, "distancemax", orthographic ? 256 : 1),  // 0x1401b9470
                    rate: injected(e, "rate", 10),   // 주입기 0x1401b8e09 → 10.0(0x1401b8e59). 위 주석 참조.
                    burst: pint(e["instantaneous"]) ?? 0,
                    sign: pvec3(e["sign"]) ?? Vec3(x: 0, y: 0, z: 0)))
                emitterAudio.append(AudioProcessing.parse(e))
                emitterSpeed.append(SIMD2(speedMin, speedMax))
                emitterControlPoints.append(ParticleControlPointLimits.clampIndex(pint(e["controlpoint"]) ?? 0))
                boxDistanceMin.append(nil)
                emitterPeriodic.append(parsePeriodic(e))
                emitterWindow.append(parseWindow(e))
                // 부재 기본 0(`xorps xmm2,xmm2`@0x1401b94ab → H_FLOAT@0x1401b94b8).
                // 변환식·도달은 `ParticleSystemDef.emitterConeThreshold(_:)` 주석.
                emitterCone.append(injected(e, "cone", 0))
            case "boxrandom":
                emitters.append(.box(
                    origin: pvec3(e["origin"]) ?? Vec3(x: 0, y: 0, z: 0),
                    // 부재 기본은 (0,0,0)(= 원점 붕괴)이 아니다. 문자열 주입기 0x1401d7e80 호출
                    // @0x1401b9838(주입기 0x1401b9520, 게이트 `stricmp`@0x1401c6397 → 호출부
                    // 0x1401c63cd)이 심는데, **플래그 무관이 아니라 조건부**다:
                    //     0x1401b971b  lea rsi, "1 1 1"          ; 원근 기본
                    //     0x1401b981d  lea rax, "256 256 0"      ; 직교 기본
                    //     0x1401b9824  test r15b, r15b / cmovne rsi, rax
                    // 직교가 실물 씬의 대부분(동봉 트리 169/171 · 두 트리+설치본 347/355)이고,
                    // 원근 판정 씬은 조건부 상수 원소를 아예 안 쓴다 → **(256, 256, 0)** 이 실측 동작이다.
                    // z=0 인 것도 직교 서사와 맞는다(turbulence 의 mask "1 1 0" 과 같은 이유).
                    // 51건 중 4건이 생략한다.
                    // (`layerimage` 주입기 0x1401b9930 에는 distancemax 가 **없으므로** 그쪽은 안 건드린다.)
                    distanceMax: injectedVec3OrScalar(e, "distancemax", orthographic ? Vec3(x: 256, y: 256, z: 0) : Vec3(x: 1, y: 1, z: 1)),
                    rate: injected(e, "rate", 10),   // 주입기 0x1401b8e09 → 10.0(0x1401b8e59). 위 주석 참조.
                    burst: pint(e["instantaneous"]) ?? 0))
                emitterAudio.append(AudioProcessing.parse(e))
                emitterSpeed.append(SIMD2(speedMin, speedMax))
                emitterControlPoints.append(ParticleControlPointLimits.clampIndex(pint(e["controlpoint"]) ?? 0))
                boxDistanceMin.append(pvec3OrScalar(e["distancemin"]))
                emitterPeriodic.append(parsePeriodic(e))
                emitterWindow.append(parseWindow(e))
                emitterCone.append(0)      // boxrandom 바인더(0x1401b9520)에 cone 이 없다.
            case "layerimage":
                // E1(②): layerimage(레이어 이미지 픽셀에서 방출) — 케이스 자체가 없어 무조건 드롭돼
                // 이 이미터만 가진 시스템은 emitters=[] 로 파티클을 0개도 생성하지 못했다. 픽셀 불투명
                // 분포 샘플링은 디코드 텍스처(WapleRender 전용) 접근이 필요해 파스 단계(WapleCore)에서는
                // 불가 — sphererandom/boxrandom과 동일한 공용 필드(origin/distancemax/distancemin/rate/
                // instantaneous)만 읽어 균등 박스 방출로 폴백한다. 캐비엇: 이미지 알파 마스크는 반영하지
                // 않음(균등분포) — 코퍼스 실측 n=1(rate 외 필드 미관측)이라 이 필드들은 부재 시 boxrandom과
                // 동일한 원점 스폰(distanceMax=0)으로 퇴화한다(무크래시, "0개"보다는 개선).
                emitters.append(.box(
                    origin: pvec3(e["origin"]) ?? Vec3(x: 0, y: 0, z: 0),
                    distanceMax: pvec3OrScalar(e["distancemax"]) ?? Vec3(x: 0, y: 0, z: 0),
                    rate: injected(e, "rate", 10),   // 주입기 0x1401b8e09 → 10.0(0x1401b8e59). 위 주석 참조.
                    burst: pint(e["instantaneous"]) ?? 0))
                emitterAudio.append(AudioProcessing.parse(e))
                // layerimage 만 speed 기본이 0 이 아니다 — 주입기 0x1401b9930 이 speedmin=0.1
                // (0x1401b9a5d) · speedmax=0.2(0x1401b9b1b) 를 심는다(둘 다 플래그 무관).
                // sphererandom/boxrandom 주입기는 둘 다 0.0 이라 위 공용 계산이 그대로 맞다.
                emitterSpeed.append(SIMD2(injected(e, "speedmin", 0.1), injected(e, "speedmax", 0.2)))
                // layerimage의 독립 CP 페이로드는 확인하지 않았다. .box 폴백의 병렬성만 CP0으로 유지한다.
                emitterControlPoints.append(0)
                boxDistanceMin.append(pvec3OrScalar(e["distancemin"]))
                emitterPeriodic.append(parsePeriodic(e))
                emitterWindow.append(parseWindow(e))
                emitterCone.append(0)      // layerimage 바인더(0x1401b9930)에도 cone 이 없다.
            case let other:
                WapleLog.warn("[Waple] SP4 unsupported emitter dropped: \(other ?? "nil")")
            }
        }

        var (inits, mapSeqAxis, mapSeqArcAmount, mapSeqBetween, mapSeqAround)
            = Self.parseInitializers(json["initializer"] as? [Any] ?? [], orthographic: orthographic)

        // 인스턴스 오버라이드(배수) 적용 — 이미터 rate/버스트, 이니셜라이저 min/max.
        // 배수 대상 이니셜라이저가 프리셋에 없으면 주입(스폰 기본 1 × 배수 = 배수 자체; m==1 은 무의미라
        // 생략). speed 는 속도원 부재 시 0×배수=0 — 주입 없음. 색 배수는 colorrandom(0..255)·colorlist
        // (0..1) 양쪽에 성분별 곱(선형 배수라 스페이스 무관), 색 이니셜라이저 부재 시 colorList([배수]) 주입
        // (스폰 기본 백색 × 배수 = 배수 자체).
        if let ov = instanceOverride, !ov.isEmpty {
            func mul(_ v: Vec3, _ m: Vec3) -> Vec3 { Vec3(x: v.x * m.x, y: v.y * m.y, z: v.z * m.z) }
            func scale(_ v: Vec3, _ m: Float) -> Vec3 { Vec3(x: v.x * m, y: v.y * m, z: v.z * m) }
            func scaledBurst(_ b: Int, _ m: Float) -> Int { saturatedCount(Float(b) * m) }  // 감사 V06: 포화 클램프
            if ov.rate != nil || ov.count != nil {
                let rm = ov.rate ?? 1, cm = ov.count ?? 1
                emitters = emitters.map { e in
                    switch e {
                    case let .sphere(origin, directions, dMin, dMax, rate, burst, sign):
                        return .sphere(origin: origin, directions: directions, distanceMin: dMin,
                                       distanceMax: dMax, rate: rate * rm, burst: scaledBurst(burst, cm), sign: sign)
                    case let .box(origin, distanceMax, rate, burst):
                        return .box(origin: origin, distanceMax: distanceMax,
                                    rate: rate * rm, burst: scaledBurst(burst, cm))
                    }
                }
            }
            inits = inits.map { i in
                switch i {
                case let .lifetimeRandom(mn, mx, e) where ov.lifetime != nil:
                    return .lifetimeRandom(min: mn * ov.lifetime!, max: mx * ov.lifetime!, exponent: e)
                case let .sizeRandom(mn, mx, e) where ov.size != nil:
                    return .sizeRandom(min: mn * ov.size!, max: mx * ov.size!, exponent: e)
                case let .alphaRandom(mn, mx, e) where ov.alpha != nil:
                    return .alphaRandom(min: mn * ov.alpha!, max: mx * ov.alpha!, exponent: e)
                case let .velocityRandom(mn, mx, e) where ov.speed != nil:
                    return .velocityRandom(min: scale(mn, ov.speed!), max: scale(mx, ov.speed!), exponent: e)
                case let .turbulentVelocityRandom(sMin, sMax, sc, off) where ov.speed != nil:
                    return .turbulentVelocityRandom(speedMin: sMin * ov.speed!, speedMax: sMax * ov.speed!,
                                                    scale: sc, offset: off)
                case let .colorRandom(mn, mx, e) where ov.colorMultiplier != nil:
                    return .colorRandom(min: mul(mn, ov.colorMultiplier!), max: mul(mx, ov.colorMultiplier!), exponent: e)
                case let .colorList(colors, hn, sn, vn) where ov.colorMultiplier != nil:
                    return .colorList(colors: colors.map { mul($0, ov.colorMultiplier!) },
                                      hueNoise: hn, satNoise: sn, valNoise: vn)
                default:
                    return i
                }
            }
            func lacks(_ isKind: (Initializer) -> Bool) -> Bool { !inits.contains(where: isKind) }
            if let m = ov.size, m != 1, lacks({ if case .sizeRandom = $0 { return true } else { return false } }) {
                inits.append(.sizeRandom(min: m, max: m))
            }
            if let m = ov.alpha, m != 1, lacks({ if case .alphaRandom = $0 { return true } else { return false } }) {
                inits.append(.alphaRandom(min: m, max: m, exponent: 1))
            }
            if let m = ov.lifetime, m != 1, lacks({ if case .lifetimeRandom = $0 { return true } else { return false } }) {
                inits.append(.lifetimeRandom(min: m, max: m))
            }
            if let c = ov.colorMultiplier, c != Vec3(x: 1, y: 1, z: 1),
               lacks({ if case .colorRandom = $0 { return true }
                       if case .colorList = $0 { return true } else { return false } }) {
                inits.append(.colorList(colors: [c]))
            }
        }

        var (ops, attractCPIds, vortexAudio, operatorBlends, collisionOps) =
            Self.parseOperators(json["operator"] as? [Any] ?? [], orthographic: orthographic)

        // **[2026-08-20] `renderer` 키 부재는 "미지원" 이 아니라 sprite 다.** 파서가
        // `isArray`(0x1400888a0)에 실패하면 그 자리에서 오브젝트(태그 7)를 만들어
        // `{name:"sprite"}` 를 **주입한다**(0x1401c58a9–0x1401c58ce).
        //
        // **빈 배열 `[]` 은 다르다** — isArray 를 통과하므로 주입이 걸리지 않고 렌더러가 0개로
        // 남는다. 종전엔 두 경우를 `.unsupported("none")` 하나로 뭉갰다(동봉 부재 6 · 빈 배열 4).
        let rawRenderer = json["renderer"]
        var renderer: RendererKind = (rawRenderer as? [Any]) == nil ? .sprite : .unsupported("none")
        var orientation: ParticleOrientation = .screen
        var ropeOpts: RopeRenderOptions? = nil
        if let r0 = (rawRenderer as? [Any])?.first as? [String: Any] {
            let n = r0["name"] as? String ?? "none"
            switch n {
            case "sprite": renderer = .sprite
            case "spritetrail":
                // F790: minlength 추가 파스(JSON null → pfloat nil → 0 = 클램프 부재).
                //
                // **[2026-08-20 기본값 정정]** 주입기 0x1401c0af0 은 `length` 에 0.05
                // (`movabs rcx, 0x3fa99999a0000000` @0x1401c0b55, 태그 3)를, `maxlength` 에 10.0
                // (`0x4024000000000000` @0x1401c0c13)을 심는다. `minlength` 는 **주입하지 않는다**
                // (그 키의 lea 가 주입기 안에 없다) — 부재는 0 = 하한 없음이 맞다.
                //
                // 종전 0/0 은 `spriteTrailStretch` 의 `guard length > 0` 폴백을 태워 **부재
                // 인스턴스의 신장을 항등 1 로** 만들었다. 즉 H3 핫픽스의 전제("length 부재 시엔
                // 신장 자체가 정의되지 않는다")가 무너진다 — WE 는 부재에도 0.05 를 심으므로
                // 신장은 언제나 정의된다. 동봉 44건 중 length 부재 13 · maxlength 부재 11 이
                // 이 경로다: 신장이 1 → `clamp(speed·0.05, minlength, 10)` 으로 바뀐다.
                // **2D spritetrail 의 그림이 실제로 달라지는 변경이다** — 골든 재검토 대상.
                renderer = .spriteTrail(maxLength: injected(r0, "maxlength", 10),
                                        length: injected(r0, "length", 0.05),
                                        minLength: pfloat(r0["minlength"]) ?? 0)
            case "rope":
                // 주입 4(`mov qword [rax], 4` @0x1401c0d00), 핸들러 clamp [0,32](0x1401cffbd).
                renderer = .rope(subdivision: min(32, max(0, pint(r0["subdivision"]) ?? 4)))
            case "ropetrail":
                // 주입 length 1.0(`0x3ff0000000000000` @0x1401c10da), 핸들러 `maxss 0.001` 하한
                // (0x1401d0149). subdivision 주입 1(`mov qword [rax], 1` @0x1401c128a), clamp [0,32].
                renderer = .ropeTrail(length: max(0.001, injected(r0, "length", 1)),
                                      subdivision: min(32, max(0, pint(r0["subdivision"]) ?? 1)))
            default:
                renderer = .unsupported(n); WapleLog.warn("[Waple] SP4 unsupported renderer (drawn as sprite): \(n)")
            }
            // F626: orientation("screen"/"upright"/"fixed") + axis — 파스·보존(렌더 소비는 후속).
            switch r0["orientation"] as? String {
            case "upright": orientation = .upright
            case "fixed": orientation = .fixed(axis: pvec3(r0["axis"]) ?? Vec3(x: 0, y: 0, z: 1))
            default: orientation = .screen
            }
            // rope/ropetrail 확장 키 — **렌더러마다 읽는 키가 다르다**(RopeRenderOptions 주석의
            // 핸들러별 lea 전수 참조). 부재 기본값은 주입기 실측이라 이제 "키가 하나도 없으면 nil"
            // 이 아니라 **항상 주입값으로 채운 옵션**을 싣는다 — 부재는 "값 없음" 이 아니라
            // "엔진 기본값" 이기 때문이다(rope 의 uvsmoothing 부재 13건이 전부 true 로 간다).
            switch renderer {
            case .rope:
                var opts = RopeRenderOptions()
                opts.uvScale = injected(r0, "uvscale", 1)              // 0x1401c0fd7
                opts.uvScrolling = pbool(r0["uvscrolling"]) ?? false   // 태그 5, r14b = 0
                opts.uvSmoothing = pbool(r0["uvsmoothing"]) ?? true    // 태그 5, 값 1 @0x1401c0dd3
                ropeOpts = opts
            case .ropeTrail:
                var opts = RopeRenderOptions()
                opts.uvScale = injected(r0, "uvscale", 1)              // H_INT r8d=1 @0x1401c13a3
                opts.uvScrolling = pbool(r0["uvscrolling"]) ?? false   // 태그 5, bpl = 0 (`xor ebp,ebp`@0x1401c109a)
                opts.fadeAlpha = pbool(r0["fadealpha"]) ?? false       // H_BOOL r8d=0 @0x1401c13c5
                opts.fadeSize = pbool(r0["fadesize"]) ?? false         // H_BOOL r8d=0 @0x1401c13e1
                // 주입 4(0x1401c119c), 핸들러 clamp [2,32](0x1401d0186).
                opts.segments = min(32, max(2, pint(r0["segments"]) ?? 4))
                ropeOpts = opts
            default: break
            }
        }

        // **[2026-08-20] 부재 기본 100 은 근거가 없었다 — 실물은 0 이다.** `maxcount` 에는
        // 주입기가 없고, 파서가 `isNumeric`(0x140088880)에 실패하면 `xor r15d,r15d` →
        // `mov [r13], eax` 로 **0** 을 심는다(0x1401c5784–0x1401c57a2). 동봉 289 시스템이
        // 전건 저작하므로 도달은 0이다.
        //
        // 0 하한과 65536 상한은 그대로 둔다 — 실물엔 없는 **Waple 의 의도된 가드**다
        // (음수가 시뮬 버스트 Range 상한으로 흘러 트랩, 감사 V02 / 코퍼스 100000 설정 씬의
        // CPU 시뮬 과부하, 감사 D-corpus G7).
        //
        // **불리언도 여기서 걸린다**(2026-08-21 태그 전수). `isNumeric` 은 태그 1/2/3 만 참이므로
        // `{"maxcount":true}` 는 실물에서 **0** 이다 — `strictInt` 만 쓰면 `__NSCFBoolean` 이
        // `as? Int` 로 1 이 되어 파티클 1개짜리 시스템이 된다. `numericInt` 가 그 자리를 막는다.
        var maxCount = max(0, numericInt(json["maxcount"]) ?? 0)
        if let m = instanceOverride?.count {
            maxCount = saturatedCount(Float(maxCount) * m)  // 감사 V06: Int 범위 밖 곱 트랩 — 포화 클램프
        }
        // 상한 65536: 코퍼스 100000 설정 씨 CPU 시뮬 과부하 방지(감사 D-corpus G7).
        maxCount = min(65536, maxCount)

        var children: [ChildLink] = []
        if let resolve = resolveChild {
            for case let c as [String: Any] in (json["children"] as? [Any] ?? []) {
                guard let path = c["name"] as? String else { continue }
                guard let childDef = resolve(path) else {
                    WapleLog.warn("[Waple] particle child resolve failed, dropped: \(path)")
                    continue
                }
                let trigger: ChildTrigger
                switch c["type"] as? String {
                case nil, "static": trigger = .always
                case "eventfollow": trigger = .follow
                case "eventspawn": trigger = .spawnBurst
                case "eventdeath": trigger = .deathBurst
                case let other:
                    WapleLog.warn("[Waple] particle child unknown type '\(other ?? "")' → follow 취급: \(path)")
                    trigger = .follow
                }
                // 자식 maxInstances 에도 루트 maxCount 와 **같은 상한**을 건다
                // (이 파일의 `maxCount = min(65536, maxCount)` 자리와 같은 값·같은 근거).
                // 루트는 음수 0 클램프 + 65536 상한으로 CPU 시뮬을 묶어두는데 이 자리만 pint 원값을
                // 그대로 썼다 — 자식 인스턴스는 스폰된 부모 파티클 하나당 ParticleSimulator 를 통째로
                // 하나씩 할당하므로(`ParticleSimulator.makeInstance`) 루트 파티클 한 개보다 훨씬 비싼 단위인데
                // 상한이 없었다. 새 한계를 발명하지 않고 루트와 같은 값을 쓰고, 잘리면 로그를 남긴다.
                // **[2026-08-20] 자식 `maxcount` 부재 기본은 상수 10 이다** — children 주입기
                // 0x1401c1430 이 `mov r8d, 0xa` → `H_INT` 로 심는다(0x1401c16f5–0x1401c1705).
                // 종전 `trigger == .always ? 1 : 루트 maxcount` 는 근거 없는 유추였고, 동봉
                // 자식 선언의 72%가 이 키를 생략한다 — `static` 자식이 특히 1 vs 10 으로 갈렸다.
                let rawMaxInstances = max(0, pint(c["maxcount"]) ?? 10)
                let maxInstances = min(65536, rawMaxInstances)
                if maxInstances != rawMaxInstances {
                    WapleLog.warn("[Waple] particle child maxcount \(rawMaxInstances) → \(maxInstances) 클램프: \(path)")
                }
                children.append(ChildLink(
                    def: childDef, trigger: trigger,
                    maxInstances: maxInstances,
                    probability: pfloat(c["probability"]) ?? 1,
                    origin: pvec3(c["origin"]) ?? Vec3(x: 0, y: 0, z: 0),
                    // 주입 기본 0(`xor r8d,r8d` @0x1401c1720 → H_INT @0x1401c172d).
                    // 동봉 14건 중 12건이 `null` — `asUInt(null)=0` 과 같은 자리로 접힌다.
                    controlPointStartIndex: injectedInt(c, "controlpointstartindex", 0),
                    // 짝인 게이트. 주입 기본 0(`xor r8d,r8d` @0x1401c1732 → H_INT @0x1401c173f) ·
                    // 리더 `asUInt` @0x1401d09b2 → 링크 `+0x64`(0x1401d09be). 형제 키와 같은
                    // `asInt` 규약이라 `null`/부재 모두 0 으로 접힌다.
                    flags: injectedInt(c, "flags", 0)))
            }
        }

        var controlPoints = Array(repeating: Vec3(x: 0, y: 0, z: 0), count: 8)
        // **[2026-08-20] 슬롯은 `id` 가 아니라 배열 위치다.** 실물 파서는 고정 8회를 돌며
        // (`inc r14d` / `cmp r14d, 8` @0x1401d0807–0x1401d080a) `operator[](i)`(0x140086540)로
        // 원소를 꺼내고, 슬롯 주소를 `shl rdi, 5` + `[rdi + r13 + 0xa4]`(0x1401d0593–0x1401d05ae)
        // 로 **인덱스 × 32** 에서 만든다. `"id"` 문자열은 이 경로에서 한 번도 참조되지 않는다.
        // 원소가 오브젝트(태그 7)가 아니면 그 자리를 건너뛴다(`cmp byte [rax+8],7` @0x1401d053e).
        //
        // 종전엔 `cp["id"]` 로 슬롯을 골라, **`id` 가 없는 CP 를 통째로 버렸다**. 동봉 코퍼스는
        // 1816 원소가 전건 `id == 배열인덱스`라 도달이 0이지만 모델이 틀렸다.
        //
        // 읽는 키는 offset·angles·flags·parentcontrolpoint 넷이다(0x1401d0552·0x1401d06ce·
        // 0x1401d0561·0x1401d0573 — 뒤 둘은 uint 주입기 0x1401d8280, 기본 0).
        // **[2026-08-21] `angles` 도 파스한다.** 종전 주석의 "의미 미측정" 은 닫혔다 —
        // 씬 쪽 `controlpointangleN` 의 런타임 소비(`0x14022bf3d`–`0x14022c0b6`)가 이 슬롯과
        // **같은 CP 레코드 `+0x80`** 을 채우므로 의미가 같다(라디안, `Rz·Ry·Rx`).
        // 단, 이 authored 값은 CP 생성자가 안 읽어 런타임에는 inert다. 살아 있는 씬 override만
        // `controlPointFrameAngles`로 분리해 opid 13이 소비한다.
        var controlPointAngles = Array(repeating: Vec3(x: 0, y: 0, z: 0), count: 8)
        // 파티클 JSON angles는 보존만 하고 여기에 넣지 않는다. 실물 CP 생성자의 base 3×3은
        // identity이며, 살아 있는 scene instance override만 아래 블록에서 이 배열을 덮는다.
        var controlPointFrameAngles = Array(repeating: Vec3(x: 0, y: 0, z: 0), count: 8)
        var controlPointFlags = Array(repeating: 0, count: 8)
        var controlPointParent = Array(repeating: 0, count: 8)
        for (slot, element) in (json["controlpoint"] as? [Any] ?? []).enumerated() where slot < 8 {
            guard let cp = element as? [String: Any] else { continue }   // 비-오브젝트는 그 자리를 비운다
            if let off = pvec3(cp["offset"]) { controlPoints[slot] = off }
            if let ang = pvec3(cp["angles"]) { controlPointAngles[slot] = ang }   // +0xb8+32i, 0x1401d07c9
            // 둘 다 uint 주입기(0x1401d8280)로 기본 0 — 부재는 "값 없음" 이 아니라 0 이다.
            controlPointFlags[slot] = pint(cp["flags"]) ?? 0
            controlPointParent[slot] = pint(cp["parentcontrolpoint"]) ?? 0
        }
        // Remap ownership is established before instance overrides (0x1401d086c / initializer0x1401cafce).
        for op in ops {
            guard case let .remapValueEx(spec) = op, spec.outputChannel == .controlPoint else { continue }
            controlPointFlags[clampControlPoint(spec.outputCP0)] |= ParticleControlPointFlag.remapOutput
        }
        for case let initializer as [String: Any] in (json["initializer"] as? [Any] ?? []) {
            guard initializer["name"] as? String == "remapinitialvalue",
                  (initializer["output"] as? String)?.lowercased() == "controlpoint" else { continue }
            let slot = clampControlPoint(pint(initializer["outputcontrolpoint0"]) ?? 0)
            controlPointFlags[slot] |= ParticleControlPointFlag.remapOutput
        }
        // 인스턴스 CP 오버라이드(절대 대체)는 attract target 재베이크 **전에** — 재베이크 후면 attract 가
        // 프리셋 CP 를 계속 본다(실측: CP 오버라이드 51오브젝트 중 22가 attract 보유).
        //
        // **[2026-08-21] 적용 게이트.** 실물은 CP 갱신 진입부에서
        //   `test dword [rdi + i*0xD0 + 0xC0], 0x10005` / `jne` (`0x14022bf26`, 건너뛰기 대상 `0x14022c17d`)
        // 로 **위치도 각도도 통째로 건너뛴다**. `0x10005` = bit0|bit2|bit16 이고 의미는
        // `controlPointFlags` 선언부 주석과 같다 — bit0 마우스 구동 · bit2 부모 CP 부착 ·
        // bit16 remap 출력(엔진이 로드 시 `|= 0x10000`, `0x1401d086c`). 종전 Waple 은 무조건
        // 대체라 마우스 구동 CP 나 부모 부착 CP 까지 덮어썼다.
        //
        // **값 16 을 bit16 으로 읽지 말 것** — 동봉 파티클 250파일 1,856 CP 원소의 `flags` 분포는
        // 부재 44 · 0:1757 · 1:28 · 2:10 · 4:7 · **16:10** 이고, `16` 은 **bit4**(0x10)라
        // 게이트 대상이 **아니다**. 비트로 풀어 걸리는 것은 `1`(bit0) 28 + `4`(bit2) 7 = 35 원소뿐이다.
        // 실측(동봉+설치본 전수): `instanceoverride.controlpoint*` 를 가진 35 오브젝트가
        // 참조하는 CP 중 `flags & 0x10005` 가 서는 것은 **0건** — 그림이 바뀌는 씬 0.
        //
        // **[미해결]** bit16 은 Waple 이 아직 세지 않는다(remap 출력 CP 표시 미구현). 마스크는
        // 실물대로 `0x10005` 로 두되, 현재 유효한 것은 저작 가능한 bit0·bit2 둘뿐이다.
        if let ov = instanceOverride {
            func cpOverrideBlocked(_ id: Int) -> Bool { controlPointFlags[id] & 0x10005 != 0 }
            for (id, off) in ov.controlPoints
            where id >= 0 && id < 8 && !cpOverrideBlocked(id)
                && !ParticleControlPointMath.isUnspecified(off.x) {
                controlPoints[id] = off
            }
            for (id, ang) in ov.controlPointAngles
            where id >= 0 && id < 8 && !cpOverrideBlocked(id)
                && !ParticleControlPointMath.isUnspecified(ang.x) {
                controlPointAngles[id] = ang
                controlPointFrameAngles[id] = ang
            }
        }
        let cpBindings = attractCPIds.map { item -> ControlPointBinding in
            guard ops.indices.contains(item.op),
                  case let .vortex(_, _, _, _, _, offset, _, _, _) = ops[item.op]
            else { return ControlPointBinding(op: item.op, cp: item.cp) }
            // 아직 첫 bake 전이므로 이 offset은 v1의 authored 값 또는 v2의 정확한 0이다.
            return ControlPointBinding(op: item.op, cp: item.cp, authoredOffset: offset)
        }
        Self.bakeControlPointTargets(&ops, bindings: cpBindings, controlPoints: controlPoints)
        // `flags & 4` 인 **자식** CP 를 부모 CP 로 갈아끼우고 그 자식의 target 을 재베이크한다.
        // 실물은 매 프레임 current 4×4를 갱신한다. Waple 모델에는 부모/자식별 transform-stack
        // 행렬이 없으므로, 여기서는 부모 정적 위치+live 각도를 전달한다. 이는 현재 번들의
        // parent/child worldspace, bit3 wholesale, 그리고 identity bridge인 local/local에 정확하다.
        // 비항등 mixed-space bridge는 별도 4×4 런타임 모델이 필요해 근사로 남는다.
        // 순서가 중요하다 — 부모의 `controlPoints` 가 인스턴스 오버라이드까지 반영해 확정된 **뒤**여야
        // 자식이 최종값을 본다(바로 위 오버라이드 블록과 같은 이유).
        children = children.map { link in
            var childDef = link.def
            var changed = false
            for i in 0..<min(8, childDef.controlPointFlags.count)
            where childDef.controlPointFlags[i] & 4 != 0 {
                let parentIdx = childDef.controlPointParent[i]
                // 실물 경계검사 `cmp [r8+0x44], eax; jbe` @0x14022e68b — 범위 밖이면 부착하지 않는다.
                guard parentIdx >= 0, parentIdx < controlPoints.count else { continue }
                childDef.controlPoints[i] = controlPoints[parentIdx]
                if childDef.controlPointFrameAngles.indices.contains(i),
                   controlPointFrameAngles.indices.contains(parentIdx) {
                    // authored `controlPointAngles`는 스키마 보존값이므로 덮지 않는다.
                    childDef.controlPointFrameAngles[i] = controlPointFrameAngles[parentIdx]
                }
                changed = true
            }
            guard changed else { return link }
            Self.bakeControlPointTargets(&childDef.operators, bindings: childDef.controlPointBindings,
                                         controlPoints: childDef.controlPoints)
            return ChildLink(def: childDef, trigger: link.trigger, maxInstances: link.maxInstances,
                             probability: link.probability, origin: link.origin,
                             controlPointStartIndex: link.controlPointStartIndex,
                             flags: link.flags)
        }

        var def = ParticleSystemDef(
            emitters: emitters, initializers: inits, operators: ops, renderer: renderer,
            // `starttime` 도 태그 게이트다 — `call isNumeric`(0x1401c56b5) → 참이면
            // `asFloat`(0x1401c56c5), 거짓이면 `xorps xmm0,xmm0`(0x1401c56cc) → **0.0**.
            maxCount: maxCount, startTime: numericFloat(json["starttime"]) ?? 0, material: material,
            children: children)
        def.controlPoints = controlPoints
        def.controlPointAngles = controlPointAngles
        def.controlPointFrameAngles = controlPointFrameAngles
        // 인스턴스 오버라이드는 emitters 를 .map(순서/개수 보존)만 하므로 emitterAudio 병렬성 유지.
        def.emitterAudio = emitterAudio
        def.emitterSpeed = emitterSpeed
        def.emitterControlPoints = emitterControlPoints
        def.boxDistanceMin = boxDistanceMin
        def.emitterPeriodic = emitterPeriodic
        def.emitterWindow = emitterWindow
        // 전건 0 이면(= 동봉 전건) 배열 자체를 비워 둔다 — 직접 조립한 def 와 같은 모양이 된다.
        def.emitterCone = emitterCone.contains(where: { $0 != 0 }) ? emitterCone : []
        def.vortexAudio = vortexAudio
        def.operatorBlends = operatorBlends
        def.collisionOperators = collisionOps
        // F623. **def 최상위 `flags` 는 태그 게이트**다 — `call isNumeric`(0x1401c56d8) → 거짓이면
        // `xor ecx,ecx`(0x1401c56ee). 오퍼레이터/컨트롤포인트의 동명 `flags` 는 게이트가 없어
        // (`pint` 유지) 불리언을 1/0 으로 받는다 — 같은 키 이름이라도 자리마다 규약이 다르다.
        def.flags = numericInt(json["flags"]) ?? 0
        def.inheritOwnerInstanceCountMultiplier(instanceOverride?.count ?? 1)
        // F622: animationmode("sequence"/"randomframe")·sequencemultiplier(배속, 기본 1).
        def.animationMode = (json["animationmode"] as? String).flatMap { ParticleAnimationMode(rawValue: $0) }
        // `sequencemultiplier` 도 태그 게이트다(`call isNumeric` 0x1401c574d). 실패 분기는 0 이
        // 아니라 **1.0**(0x1401c5769 `movss xmm10,[0x140492704]`)이다 — 함정 15 그대로,
        // 게이트 실패는 "저장 안 함" 이지 "0" 이 아니다. `?? 1` 이 그 자리를 그대로 재현한다.
        def.sequenceMultiplier = numericFloat(json["sequencemultiplier"]) ?? 1
        def.orientation = orientation
        def.mapSequenceAxis = mapSeqAxis
        def.mapSequenceArcAmount = mapSeqArcAmount
        def.mapSequenceBetween = mapSeqBetween
        def.mapSequenceAround = mapSeqAround
        def.ropeOptions = ropeOpts
        def.controlPointFlags = controlPointFlags
        def.controlPointParent = controlPointParent
        def.controlPointBindings = cpBindings
        return def
    }

    /// 자식 시스템 생성자도 루트 scene object 포인터를 owner로 받으므로, opcode4 런타임 파라미터의
    /// `instanceoverride.count`는 트리 전체가 같은 값을 읽는다. 이미 파스된 자식의 emitter/maxCount 등
    /// 정적 필드는 건드리지 않고 이 런타임 배수만 재귀적으로 교체한다.
    private mutating func inheritOwnerInstanceCountMultiplier(_ multiplier: Float) {
        instanceCountMultiplier = multiplier
        children = children.map { link in
            var childDef = link.def
            childDef.inheritOwnerInstanceCountMultiplier(multiplier)
            return ChildLink(def: childDef, trigger: link.trigger, maxInstances: link.maxInstances,
                             probability: link.probability, origin: link.origin,
                             controlPointStartIndex: link.controlPointStartIndex,
                             flags: link.flags)
        }
    }

    /// CP 좌표를 오퍼레이터 target 으로 굽는다. 파스 시 1회, 그리고 자식이 `flags & 4` 로 부모 CP 를
    /// 물려받았을 때 1회 더 — 그래서 함수로 뺐다.
    private static func bakeControlPointTargets(_ ops: inout [ParticleOperator],
                                                bindings: [ControlPointBinding],
                                                controlPoints: [Vec3]) {
        for b in bindings {
            let (i, cpid) = (b.op, b.cp)
            guard i < ops.count, cpid >= 0, cpid < controlPoints.count else { continue }
            switch ops[i] {
            case let .controlPointAttract(scale, threshold, _, deleteThreshold, flags):
                ops[i] = .controlPointAttract(scale: scale, threshold: threshold,
                                              target: controlPoints[cpid],
                                              deleteThreshold: deleteThreshold, flags: flags)
            case let .vortex(axis, dIn, dOut, sIn, sOut, offset, cf, ring, flags):
                let authoredOffset = b.authoredOffset ?? offset
                ops[i] = .vortex(axis: axis, distanceInner: dIn, distanceOuter: dOut,
                                 speedInner: sIn, speedOuter: sOut,
                                 offset: Vec3(x: controlPoints[cpid].x + authoredOffset.x,
                                              y: controlPoints[cpid].y + authoredOffset.y,
                                              z: controlPoints[cpid].z + authoredOffset.z),
                                 centerForce: cf, ring: ring, flags: flags)
            case let .maintainDistanceToControlPoint(distance, vs, _):
                ops[i] = .maintainDistanceToControlPoint(distance: distance, variableStrength: vs,
                                                         target: controlPoints[cpid])
            case let .reduceMovementNearControlPoint(dIn, dOut, rIn, rOut, _):
                // attract 와 같은 자리에서 CP 를 굽는다(인스턴스 오버라이드 반영 후).
                ops[i] = .reduceMovementNearControlPoint(distanceInner: dIn, distanceOuter: dOut,
                                                         reductionInner: rIn, reductionOuter: rOut,
                                                         target: controlPoints[cpid])
            default:
                break
            }
        }
    }
}

// MARK: - 파싱 헬퍼 (공용 JSONNumerics 위임 — 파티클 규약: 문자열 스칼라 거부, 언랩 없음)

private func pfloat(_ v: Any?) -> Float? { strictFloat(v) }

/// **기본값 주입기 규약** — 원본은 원소 팩토리 직전에 `if (!json.find(k)) json[k] = C;` 를 돌린다.
/// 결정적으로 **키가 없을 때만** 상수를 심는다. 키가 **있는데 값이 못 읽히는 경우**
/// (`"rate": 1e300` 처럼 Float 범위를 넘는 값)는 주입 대상이 **아니다** — 원본에서도
/// `find` 가 노드를 찾으므로 주입을 건너뛰고 그 노드의 `asFloat` 결과를 쓴다.
///
/// 이 구분이 없으면 `pfloat(d[k]) ?? C` 가 두 경우를 뭉뚱그려, 신뢰불가 입력이 오히려
/// **엔진 기본값으로 승격**된다. 실제로 그렇게 넣었다가
/// `testHugeNumericParticleValuesDefaultInsteadOfTrapping`(rate 1e300 → 0 기대)이 잡았다.
private func injected(_ d: [String: Any], _ key: String, _ constant: Float) -> Float {
    d[key] == nil ? constant : (pfloat(d[key]) ?? 0)
}

/// `injected(_:_:_:)` 의 Vec3 판(문자열 `"x y z"` 규약). 부재만 주입, 그 외는 0 벡터.
private func injectedVec3(_ d: [String: Any], _ key: String, _ constant: Vec3) -> Vec3 {
    d[key] == nil ? constant : (pvec3(d[key]) ?? Vec3(x: 0, y: 0, z: 0))
}

/// `injected(_:_:_:)` 의 Int 판. 원본은 실수(0x1401d7d30)·정수(**0x1401d7be0**, 값 태그 1)·
/// 문자열(0x1401d7e80, 태그 4)·불(0x1401d8120, 태그 5) 네 종류의 주입기를 쓴다.
private func injectedInt(_ d: [String: Any], _ key: String, _ constant: Int) -> Int {
    d[key] == nil ? constant : (pint(d[key]) ?? 0)
}

/// `injectedVec3(_:_:_:)` 의 스칼라 브로드캐스트 허용판 — 값이 **있을 때**의 파싱 경로는
/// `pvec3OrScalar` 그대로 두고 부재일 때만 상수를 심는다(이미터 `distancemax` 용).
private func injectedVec3OrScalar(_ d: [String: Any], _ key: String, _ constant: Vec3) -> Vec3 {
    d[key] == nil ? constant : (pvec3OrScalar(d[key]) ?? Vec3(x: 0, y: 0, z: 0))
}

/// **직교투영 분기 — 위 주입 상수 중 일부는 씬 단위 플래그에 따라 값이 둘이다.**
///
/// 주입기들은 두 번째 인자로 `bool` 을 받는다(호출부가 전부 `movzx edx, byte ptr [rbp+0x2238]`
/// 로 넘긴다 — 예: 0x1401c5cb2 · 0x1401c8782 · 0x1401cd45c · 0x1401cde79 · 0x1401cc0bd).
/// 그 바이트는 디스패처(0x1401c5490) 진입 직후 0x1401c5b75 의 접근자 `0x14010daa0` 결과이고,
/// 접근자는 `[rcx+0x118] >> 10 & 1` 을 읽는다. 그 비트는 0x14018768a 에서
/// `scene.general.orthogonalprojection`(키 문자열 @0x1401874ec) 이
/// `auto: true` 이거나 `width`·`height` 가 **둘 다 0 이 아닐 때** 세워진다
/// (0x140187565 / 0x1401875df → `[+0xe0]` bit3 → `[+0x118]` bit10; 기본은 0x1401872ca 에서 clear).
///
/// 즉 **직교(2D 픽셀 좌표) 씬이면 세워진다**. 상수의 성격도 그와 일치한다 —
/// 세워졌을 때는 픽셀 스케일(속도 100/250, 반경 300, 거리 256), 아니면 단위 스케일(0.5/1.0, 1.0).
/// `turbulence` 의 mask 가 ortho 에서 (1,1,0) 으로 z 를 잠그는 것이 결정적 방증이다.
///
/// 동봉 두 트리의 `scene.json` 355개 중 **347개(97.7%)** 가 이 비트를 세운다
/// (`orthogonalprojection` 부재 8건만 clear). 그래서 위 상수들은 **ortho 분기**를 채택했고,
/// 원근 분기 값은 각 자리 주석에 함께 남겼다.
///
/// 이 사실은 종전 `oscillateposition.scalemax` 판단(“JSON `flags` 에 bit10 이 없으니 0.5”)을
/// 뒤집는다 — 그 bit10 은 JSON `flags` 키가 아니라 C++ 오브젝트 플래그였다.
private enum OrthogonalProjectionBranch {}
/// **[2026-08-21 정정] `exponent` 에는 태그 게이트가 없다** — 종전 이 헬퍼는 JSON 불리언을
/// 배제했는데, 그건 실물과 반대다. 초기화자 7종의 `exponent` 리더를 전수로 떴다:
/// `0x1401c720f`(lifetimerandom) · `0x1401c73e6`(sizerandom) · `0x1401c7798`(colorrandom) ·
/// `0x1401c8011`(alpharandom) · `0x1401c82df`(velocityrandom) · `0x1401c901b`(rotationrandom) ·
/// `0x1401c967f`(angularvelocityrandom). **일곱 전부** `operator[]`(0x140087640) 직후
/// `mov rcx,rax; call asFloat`(0x140086220) 이고 `isNumeric`(0x140088880) 호출이 앞에 없다.
/// `asFloat` 는 태그 5 를 1.0/0.0 으로 내므로 `{"exponent":false}` 는 실물에서 **0.0** 이다
/// (종전 Waple 은 nil → `?? 1` 로 1.0 이었다 — 반대 방향의 divergence).
/// 동봉·설치본 JSON 3,655개에 불리언 `exponent` 는 **0건**이라 도달은 없다. 워크샵 대비 정합이다.
private func pexponent(_ v: Any?) -> Float? { pfloat(v) }
private func pint(_ v: Any?) -> Int? { strictInt(v) }
/// jsoncpp `asBool`(0x140086300) 대응 — `movzx eax, byte [rcx]` 로 **태그와 무관하게** 값
/// 워드의 하위 바이트를 본다. 즉 실물은 JSON `true`/`false` 뿐 아니라 숫자 0/비0 도 받는다.
/// 동봉 자산은 rope/ropetrail 불리언 키를 전건 JSON 리터럴로 적지만(`uvscrolling: true` 8건 ·
/// `uvsmoothing: false` 12건 · `fadealpha: true` 4건), 워크샵이 `1`/`0` 을 적을 수 있어 둘 다 받는다.
/// 읽을 수 없는 값(문자열·범위 밖)은 nil 을 돌려 **부재와 구분**한다 — 주입은 부재에만 일어난다.
private func pbool(_ v: Any?) -> Bool? {
    if v == nil || v is NSNull { return nil }
    if let b = v as? Bool { return b }
    if let i = strictInt(v) { return i != 0 }
    return nil
}
/// 감사 V06: Float→Int 스케일 변환 포화 클램프 — 곱이 Int 범위를 넘는(또는 NaN) 워크샵 입력의
/// Int() 변환 트랩(SIGTRAP, maxcount 1e9 × override count 1e12 실재현) 방지.
/// 0 하한은 V02 음수 클램프와 동일 정책, 상한 포화는 sheetFrameIndex(:52)와 동형.
private func saturatedCount(_ v: Float) -> Int {
    let p = v.rounded()
    guard p.isFinite else { return 0 }
    return p <= 0 ? 0 : (p >= Float(Int.max) ? Int.max : Int(p))
}
/// `mapsequence*` 의 `bounds` — 실물은 `asString`(`0x140085ca0`) 뒤 **`strtod` 2회**로 읽는다
/// (between `0x1401ca2d0`–`0x1401ca354`, around `0x1401c9a22`–`0x1401c9ab5`).
/// 스캔 규약이 형제 vec3 파서와 같다: 첫 토큰 → **첫 공백까지 전진 → 공백 스킵** → 둘째 토큰.
/// 버퍼는 스캔 전에 0 으로 채워지므로(`0x14019e8d0` @`0x1401ca2e3`) **토큰이 하나뿐이면 둘째는 0** 이다.
/// 오디오의 `bounds2` 가 성분 2개를 요구하는 것과 다르다 — 그래서 이 자리에 따로 둔다.
///
/// 주입기 규약(부재에만 상수 주입, 있는데 못 읽히면 0)을 그대로 따른다: 부재 → `"0 1"`,
/// 문자열이 아니거나 숫자를 하나도 못 뽑으면 `(0, 0)`.
/// **[미해결]** `strtod` 는 `"abc"` 에도 0 을 돌려주므로 실물은 "못 읽음" 과 "0" 을 구분하지 않는다.
/// 여기 `(0, 0)` 폴백이 그 자리를 재현하지만, 부분 접두 숫자(`"1abc 2"`)까지는 안 맞춘다 —
/// 동봉·설치 코퍼스의 `bounds` 저작은 전건 `"0 1"`(2선언)이라 도달이 없다.
private func mapSeqBoundsPair(_ v: Any?) -> Vec2 {
    guard v != nil else { return Vec2(x: 0, y: 1) }             // 주입 기본 "0 1"
    guard let s = v as? String else { return Vec2(x: 0, y: 0) }
    let f = floatList(s)
    guard !f.isEmpty else { return Vec2(x: 0, y: 0) }
    return Vec2(x: f[0], y: f.count >= 2 ? f[1] : 0)
}

/// `mapsequence*` 의 CP 인덱스 클램프 — `cmp r,7` + `cmovb`(**부호 없는** below)다
/// (between `0x1401ca435`–`0x1401ca456`, around `0x1401c9b64`–`0x1401c9b75`).
/// 즉 음수는 거대한 부호 없는 수가 되어 **7 로 접힌다**. 값은 `asUInt`(`0x140085f70`) 로 읽으므로
/// 불리언도 1/0 으로 받는다(함정 18) — `injectedInt` 가 그 규약이다.
///
/// **[2026-09-01 r3-M5]** 종전 식은 **판정과 결과가 서로 다른 값 위에서** 돌았다:
/// `UInt32(bitPattern: Int32(truncatingIfNeeded: raw)) < 7 ? raw : 7` — 비교만 32비트로 좁히고
/// 결과로는 안 좁힌 `raw`(Int, 64비트)를 그대로 돌려줬다. `raw = 2³²+1` 이면 절단값 1 이 `< 7` 을
/// 통과해 **4294967297** 이 CP 인덱스로 나간다. 엔진은 32비트 레지스터라 자연 절단되지만 Swift Int
/// 는 아니다. 형제 `ParticleControlPointLimits.clampIndex` 가 이 규약의 정본이라 그리로 위임한다.
///
/// (`docs/full-audit-2026-08-26.md` 의 반례 "-1 입력 시 -1 반환" 은 틀렸다 —
///  `UInt32(bitPattern: Int32(-1)) = 4294967295 ≥ 7` 이라 종전 식도 -1 은 7 로 접었다.
///  실패하는 것은 **절단으로 작아지는** 입력 쪽이다.)
private func mapSeqClampCP(_ v: Any?, injected constant: Int) -> Int {
    let raw = v == nil ? constant : (pint(v) ?? 0)
    return ParticleControlPointLimits.clampIndex(raw)
}

private func pvec3(_ v: Any?) -> Vec3? { stringVec3(v) }
/// `rotationrandom` 전용 — "x y z" 문자열, 또는 **숫자 스칼라를 z 성분에만**(x·y = 0).
/// 이 자리는 태그 게이트가 실재하므로 숫자 분기는 `numericFloat`(불리언 거부)를 쓴다.
/// 위 `pvec3OrScalar`(3축 브로드캐스트)와는 **다른 규약**이다 — 그쪽은 게이트가 없고 여기는 있다.
private func pvec3OrZScalar(_ v: Any?) -> Vec3? {
    if let vec = pvec3(v) { return vec }
    if let z = numericFloat(v) { return Vec3(x: 0, y: 0, z: z) }
    return nil
}
/// `pvec3OrZScalar` 의 주입기 규약 판 — 부재에만 상수를 심고, 있는데 못 읽히면 0 벡터.
private func injectedVec3ZScalar(_ d: [String: Any], _ key: String, _ constant: Vec3) -> Vec3 {
    d[key] == nil ? constant : (pvec3OrZScalar(d[key]) ?? Vec3(x: 0, y: 0, z: 0))
}
/// "x y z" 벡터 또는 단일 스칼라(브로드캐스트).
private func pvec3OrScalar(_ v: Any?) -> Vec3? {
    if let vec = pvec3(v) { return vec }
    if let s = pfloat(v) { return Vec3(x: s, y: s, z: s) }
    return nil
}
/// `inputcomponent`/`outputcomponent` 문자열 → 축 8종(매퍼 0x140261030, 표 0x140484e40).
/// 실물 매퍼는 `stricmp` 라 대소문자를 무시한다. 못 찾으면 nil → 호출부가 실물 부재 기본 `.all` 로.
/// (미지 문자열은 실물에선 `9` 센티넬이 되어 그 오퍼레이터가 **무동작**이 된다 — **[미해결]**,
/// 동봉 도달 0건이라 재현하지 않았다.)
private func premapcomponent(_ v: Any?) -> RemapComponent? {
    guard let s = v as? String else { return nil }
    return RemapComponent(rawValue: s.lowercased())
}

/// **레거시 별칭** `component`: "x"/"y"/"z" 문자열 또는 0/1/2 숫자 → 0/1/2.
/// 실물 키가 아니다(`wallpaper64.exe` 전수 0건) — 직접 조립한 def·기존 테스트 호환 전용이다.
private func pcomponent(_ v: Any?) -> Int? {
    if let s = v as? String {
        switch s.lowercased() {
        case "x": return 0
        case "y": return 1
        case "z": return 2
        default: return Int(s)
        }
    }
    return pint(v)
}
