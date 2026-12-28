import XCTest
import simd
@testable import WapleCore

/// 자식 파티클 시스템(실물 children[] 107링크): eventfollow 49(부모 파티클 추종),
/// 무type/static 40(상시 앰비언트 — 링크 origin 고정), eventspawn 12(스폰 지점 1회 버스트),
/// eventdeath 6(사망 지점 1회 버스트 — rain splash). 부모 sim 이 자식 sim 들을 구동하고
/// childDisplay(linkIndex) 로 링크별 표시 스냅샷을 노출한다(렌더러가 링크별 머티리얼로 드로우).
final class ParticleChildrenTests: XCTestCase {
    private func childDef(burst: Int = 0, rate: Float = 200, lifetime: Float = 0.5,
                          maxCount: Int = 8) -> ParticleSystemDef {
        ParticleSystemDef(
            emitters: [.box(origin: Vec3(x: 0, y: 0, z: 0), distanceMax: Vec3(x: 0, y: 0, z: 0),
                            rate: rate, burst: burst)],
            initializers: [.lifetimeRandom(min: lifetime, max: lifetime)],
            operators: [],
            renderer: .sprite, maxCount: maxCount, startTime: 0, material: nil)
    }

    private func parentDef(children: [ChildLink], emitters: [Emitter],
                           velocity: Vec3 = Vec3(x: 0, y: 0, z: 0),
                           lifetime: Float = 10, maxCount: Int = 4) -> ParticleSystemDef {
        ParticleSystemDef(
            emitters: emitters,
            initializers: [.lifetimeRandom(min: lifetime, max: lifetime),
                           .velocityRandom(min: velocity, max: velocity)],
            operators: [.movement(gravity: Vec3(x: 0, y: 0, z: 0), drag: 0)],
            renderer: .sprite, maxCount: maxCount, startTime: 0, material: nil,
            children: children)
    }

    private func burstEmitter(_ n: Int) -> Emitter {
        .box(origin: Vec3(x: 0, y: 0, z: 0), distanceMax: Vec3(x: 0, y: 0, z: 0), rate: 0, burst: n)
    }

    func testTwoManualEmissionsTriggerEachBirthOnceEvenWhenSteppingAtZero() {
        let link = ChildLink(def: childDef(burst: 2, rate: 0, lifetime: 2, maxCount: 10),
                             trigger: .spawnBurst, maxInstances: 4, probability: 1,
                             origin: Vec3(x: 0, y: 0, z: 0))
        var sim = ParticleSimulator(def: parentDef(children: [link], emitters: [burstEmitter(4)],
                                                   lifetime: 10, maxCount: 4), seed: 33)
        sim.stop()
        XCTAssertEqual(sim.emitParticles(), 1)
        XCTAssertEqual(sim.emitParticles(), 1)
        XCTAssertEqual(sim.step(0).count, 2)
        XCTAssertEqual(sim.childDisplay(0).count, 4)
        _ = sim.step(0)
        XCTAssertEqual(sim.childDisplay(0).count, 4)
        XCTAssertEqual(sim.emitParticles(), 1)
        _ = sim.step(0.05)
        XCTAssertEqual(sim.childDisplay(0).count, 6)
        sim.stop()
        XCTAssertTrue(sim.childDisplay(0).isEmpty)
    }

    func testFollowChild_trailsMovingParent() {
        let link = ChildLink(def: childDef(), trigger: .follow, maxInstances: 5,
                             probability: 1, origin: Vec3(x: 0, y: 0, z: 0))
        var sim = ParticleSimulator(def: parentDef(children: [link], emitters: [burstEmitter(1)],
                                                   velocity: Vec3(x: 100, y: 0, z: 0)),
                                    seed: 31)
        // maxCount 캡이 스폰을 배치 동기화 → lifetime 주기마다 전멸 비트가 있다.
        // 특정 스텝이 아니라 말미 3스텝 합집합으로 단언(비트 공진 회피).
        var kids: [Particle] = []
        for i in 0..<20 {
            _ = sim.step(0.05)   // t=1: 부모 x≈100
            if i >= 17 { kids.append(contentsOf: sim.childDisplay(0)) }
        }
        XCTAssertFalse(kids.isEmpty, "follow 자식이 방출돼야 함")
        // 트레일: 자식은 스폰 시점의 부모 위치에 남는다 — 전부 이동 경로(0..100) 위.
        for k in kids {
            XCTAssertGreaterThanOrEqual(k.pos.x, -0.01)
            XCTAssertLessThanOrEqual(k.pos.x, 100.01)
        }
        // 최신 스폰은 부모 현재 위치 부근(자식 수명 0.5 → 최근 0.5s 내 스폰만 생존 = x≥95-ε... 보수적으로 >50)
        XCTAssertGreaterThan(kids.map(\.pos.x).max() ?? -1, 50)
    }

    func testAlwaysChild_runsAtLinkOriginWithoutParentParticles() {
        let link = ChildLink(def: childDef(), trigger: .always, maxInstances: 1,
                             probability: 1, origin: Vec3(x: 500, y: -20, z: 0))
        var sim = ParticleSimulator(def: parentDef(children: [link], emitters: []), seed: 32)
        var kids: [Particle] = []
        for i in 0..<10 {
            _ = sim.step(0.05)
            if i >= 7 { kids.append(contentsOf: sim.childDisplay(0)) }   // 전멸 비트 공진 회피(말미 합집합)
        }
        XCTAssertFalse(kids.isEmpty, "부모 파티클이 없어도 상시 자식은 동작")
        for k in kids {
            XCTAssertEqual(k.pos.x, 500, accuracy: 0.01)
            XCTAssertEqual(k.pos.y, -20, accuracy: 0.01)
        }
    }

    /// `children[].flags & 1`은 부모의 살아 있는 파티클 위치를 자식 CP에 매 프레임 공급한다.
    /// 실제 thunderbolt_child_spawner → thunderbolt_beam_child가 `startIndex:1`로 부모
    /// 파티클을 CP1/CP2에 받고, beam child의 mapsequencebetween(CP0→CP1)이 첫 점까지의
    /// 번개 선분을 만든다. CP0은 저작 원점 그대로 남아야 한다.
    func testChildControlPointFeedDrivesMapSequenceBetweenAtRuntime() {
        let childJSON = """
        {"flags":1,
         "controlpoint":[{"offset":"0 0 0"},{"offset":"0 0 0"}],
         "emitter":[{"name":"boxrandom","rate":0,"instantaneous":3,"distancemax":"0 0 0"}],
         "initializer":[{"name":"lifetimerandom","min":10,"max":10},
                        {"name":"mapsequencebetweencontrolpoints","count":3,
                         "controlpointstart":0,"controlpointend":1}],
         "renderer":[{"name":"sprite"}],"maxcount":3}
        """
        let child = ParticleSystemDef.parse(json(childJSON), material: nil)

        let parentJSON = """
        {"flags":1,
         "controlpoint":[{"offset":"100 0 0"},{"offset":"200 0 0"}],
         "emitter":[{"name":"boxrandom","rate":0,"instantaneous":2,"distancemax":"0 0 0"}],
         "initializer":[{"name":"lifetimerandom","min":10,"max":10},
                        {"name":"mapsequencebetweencontrolpoints","count":2,
                         "controlpointstart":0,"controlpointend":1}],
         "children":[{"name":"beam.json","type":"static","flags":1,
                      "controlpointstartindex":1,"maxcount":1}],
         "renderer":[{"name":"sprite"}],"maxcount":2}
        """
        let parent = ParticleSystemDef.parse(json(parentJSON), material: nil) { path in
            path == "beam.json" ? child : nil
        }

        var sim = ParticleSimulator(def: parent, seed: 403)
        _ = sim.step(0.01)
        let beam = sim.childDisplay(0)

        XCTAssertEqual(beam.count, 3)
        XCTAssertEqual(beam[0].pos.x, 0, accuracy: 1e-5)
        XCTAssertEqual(beam[1].pos.x, 50, accuracy: 1e-5)
        XCTAssertEqual(beam[2].pos.x, 100, accuracy: 1e-5)
    }

    /// 자식 시스템도 루트 scene object를 owner로 보유하므로 opcode4는 루트의
    /// `instanceoverride.count`를 읽는다. 자식 JSON 자체에는 전체 오버라이드를 재적용하지 않고,
    /// 이미 저작된 8개 방출에 대해 between count 4 × owner count 2의 step 1/7만 공유한다.
    func testResolvedChildBetweenBit4UsesRootOwnerCount() {
        let child = ParticleSystemDef.parse(json("""
        {"flags":1,
         "controlpoint":[{"offset":"0 0 0"},{"offset":"7 0 0"}],
         "emitter":[{"name":"boxrandom","rate":0,"instantaneous":8,"distancemax":"0 0 0"}],
         "initializer":[{"name":"lifetimerandom","min":10,"max":10},
                        {"name":"mapsequencebetweencontrolpoints","count":4,"flags":16}],
         "renderer":[{"name":"sprite"}],"maxcount":8}
        """), material: nil)
        var override = ParticleInstanceOverride()
        override.count = 2
        let parent = ParticleSystemDef.parse(json("""
        {"children":[{"name":"beam.json","type":"static","maxcount":1}],
         "renderer":[{"name":"sprite"}],"maxcount":0}
        """), material: nil, instanceOverride: override) { path in
            path == "beam.json" ? child : nil
        }

        var sim = ParticleSimulator(def: parent, seed: 405)
        _ = sim.step(0.01)
        let beam = sim.childDisplay(0)

        XCTAssertEqual(beam.count, 8, "자식의 authored burst/maxcount는 루트 count로 재스케일하지 않는다")
        for (particle, expectedX) in zip(beam, (0...7).map(Float.init)) {
            XCTAssertEqual(particle.pos.x, expectedX, accuracy: 1e-5)
        }
    }

    /// bit4가 없으면 owner count를 공유해도 opcode4 레코드가 없으므로 authored 1/(4-1)을 유지한다.
    /// 링크를 새 def로 재구성하는 과정에서 여섯 필드도 모두 그대로 남아야 한다.
    func testResolvedChildWithoutBetweenBit4KeepsAuthoredStepAndLinkFields() {
        let child = ParticleSystemDef.parse(json("""
        {"flags":1,
         "controlpoint":[{"offset":"0 0 0"},{"offset":"7 0 0"}],
         "emitter":[{"name":"boxrandom","rate":0,"instantaneous":4,"distancemax":"0 0 0"}],
         "initializer":[{"name":"lifetimerandom","min":10,"max":10},
                        {"name":"mapsequencebetweencontrolpoints","count":4,"flags":0}],
         "renderer":[{"name":"sprite"}],"maxcount":4}
        """), material: nil)
        var override = ParticleInstanceOverride()
        override.count = 2
        let parent = ParticleSystemDef.parse(json("""
        {"children":[{"name":"beam.json","type":"static","maxcount":9,"probability":1,
                      "origin":"11 0 0","controlpointstartindex":3,"flags":4}],
         "renderer":[{"name":"sprite"}],"maxcount":0}
        """), material: nil, instanceOverride: override) { _ in child }

        let link = parent.children[0]
        XCTAssertEqual(link.trigger, .always)
        XCTAssertEqual(link.maxInstances, 9)
        XCTAssertEqual(link.probability, 1)
        XCTAssertEqual(link.origin, Vec3(x: 11, y: 0, z: 0))
        XCTAssertEqual(link.controlPointStartIndex, 3)
        XCTAssertEqual(link.flags, 4)

        var sim = ParticleSimulator(def: parent, seed: 406)
        _ = sim.step(0.01)
        let beam = sim.childDisplay(0)

        XCTAssertEqual(beam.count, 4, "전체 override를 자식 emitter/maxcount에 재적용하면 안 된다")
        let expected: [Float] = [0, 7.0 / 3.0, 14.0 / 3.0, 7]
        for (particle, expectedX) in zip(beam, expected) {
            XCTAssertEqual(particle.pos.x, expectedX, accuracy: 1e-5)
        }
    }

    /// 동적 CP 선분이 110→120으로 늘어나면, 직전 선분의 절반(x=55)에 있던 입자는
    /// 현재 선분의 절반(x=60)으로 따라가야 한다. 현재 선분 안인지 클램프만 하는 정적 축약식은
    /// x=55에 그대로 남아 이 테스트를 실패한다.
    func testChildControlPointFeedMovesMaintainedParticlesWithTheSegment() {
        let child = ParticleSystemDef.parse(json("""
        {"controlpoint":[{"offset":"0 0 0"},{"offset":"0 0 0"}],
         "emitter":[{"name":"boxrandom","rate":0,"instantaneous":1,
                     "origin":"55 10 0","distancemax":"0 0 0"}],
         "initializer":[{"name":"lifetimerandom","min":10,"max":10}],
         "operator":[{"name":"maintaindistancebetweencontrolpoints",
                      "controlpointstart":0,"controlpointend":1}],
         "renderer":[{"name":"sprite"}],"maxcount":1}
        """), material: nil)
        let parent = ParticleSystemDef.parse(json("""
        {"emitter":[{"name":"boxrandom","rate":0,"instantaneous":1,
                     "origin":"100 0 0","distancemax":"0 0 0"}],
         "initializer":[{"name":"lifetimerandom","min":10,"max":10},
                        {"name":"velocityrandom","min":"100 0 0","max":"100 0 0"}],
         "operator":[{"name":"movement"}],
         "children":[{"name":"beam.json","type":"static","flags":1,
                      "controlpointstartindex":1,"maxcount":1}],
         "renderer":[{"name":"sprite"}],"maxcount":1}
        """), material: nil) { _ in child }

        var sim = ParticleSimulator(def: parent, seed: 404)
        _ = sim.step(0.1)  // CP1: 0→110, 직전 선분 퇴화라 첫 프레임은 보정 스킵
        var beam = sim.childDisplay(0)
        XCTAssertEqual(beam.count, 1)
        XCTAssertEqual(beam[0].pos, SIMD3(55, 10, 0))

        _ = sim.step(0.1)  // CP1: 110→120, 축 비율 1/2을 새 선분으로 재매핑
        beam = sim.childDisplay(0)
        XCTAssertEqual(beam.count, 1)
        XCTAssertEqual(beam[0].pos.x, 60, accuracy: 1e-5)
        XCTAssertEqual(beam[0].pos.y, 10, accuracy: 1e-5, "수직 성분은 월드축 그대로 보존")
    }

    /// F178(E1-③): 손자(2단) 자식 — 시뮬은 깊이4 재귀를 지원하므로 자식의 자식도 실제로 스텝·방출된다.
    /// descendantDisplay(path:) 로 루트에서 경로([자식링크, 손자링크])를 따라 조회 가능해야 한다.
    func testGrandchildAlwaysChild_reachableViaDescendantDisplay() {
        let grandLink = ChildLink(def: childDef(), trigger: .always, maxInstances: 1,
                                  probability: 1, origin: Vec3(x: 999, y: 42, z: 0))
        let childWithGrandchild = ParticleSystemDef(
            emitters: [], initializers: [.lifetimeRandom(min: 10, max: 10)],
            operators: [], renderer: .sprite, maxCount: 4, startTime: 0, material: nil,
            children: [grandLink])
        let link = ChildLink(def: childWithGrandchild, trigger: .always, maxInstances: 1,
                             probability: 1, origin: Vec3(x: 500, y: -20, z: 0))
        var sim = ParticleSimulator(def: parentDef(children: [link], emitters: []), seed: 40)
        var grandkids: [Particle] = []
        for i in 0..<10 {
            _ = sim.step(0.05)
            if i >= 7 { grandkids.append(contentsOf: sim.descendantDisplay(path: [0, 0])) }
        }
        XCTAssertFalse(grandkids.isEmpty, "손자도 경로 기반으로 조회 가능해야 함(시뮬은 이미 깊이4 지원)")
        for k in grandkids {
            XCTAssertEqual(k.pos.x, 999, accuracy: 0.01)
            XCTAssertEqual(k.pos.y, 42, accuracy: 0.01)
        }
        // 직계 자식(childWithGrandchild) 자체는 emitters:[] 라 파티클을 방출하지 않음 — path:[0] 은 빈 배열(무회귀 가드).
        XCTAssertTrue(sim.descendantDisplay(path: [0]).isEmpty)
    }

    func testSpawnBurstChild_firesOnceThenDrains() {
        let link = ChildLink(def: childDef(burst: 3, rate: 0, lifetime: 0.2, maxCount: 10),
                             trigger: .spawnBurst, maxInstances: 4,
                             probability: 1, origin: Vec3(x: 0, y: 0, z: 0))
        var sim = ParticleSimulator(def: parentDef(children: [link], emitters: [burstEmitter(1)],
                                                   lifetime: 10), seed: 33)
        _ = sim.step(0.05)
        XCTAssertEqual(sim.childDisplay(0).count, 3, "스폰 버스트 3개")
        for _ in 0..<10 { _ = sim.step(0.05) }   // 자식 수명 0.2 소진
        XCTAssertTrue(sim.childDisplay(0).isEmpty, "원샷 — 재버스트 없이 소진 유지")
    }

    func testDeathBurstChild_firesAtDeathPosition() {
        // 부모: 버스트 1, vel(10,0,0), 수명 0.5 → t=0.75 스텝에서 컬(사망 위치 x≈7.5).
        let link = ChildLink(def: childDef(burst: 4, rate: 0, lifetime: 5, maxCount: 10),
                             trigger: .deathBurst, maxInstances: 4,
                             probability: 1, origin: Vec3(x: 0, y: 0, z: 0))
        var sim = ParticleSimulator(def: parentDef(children: [link], emitters: [burstEmitter(1)],
                                                   velocity: Vec3(x: 10, y: 0, z: 0),
                                                   lifetime: 0.5, maxCount: 1), seed: 34)
        _ = sim.step(0.25)   // age .25
        _ = sim.step(0.25)   // age .50 (생존: 컬은 age>lifetime)
        _ = sim.step(0.25)   // age .75 → 컬, 사망 x=7.5
        let kids = sim.childDisplay(0)
        XCTAssertEqual(kids.count, 4, "사망 버스트 4개")
        for k in kids { XCTAssertEqual(k.pos.x, 7.5, accuracy: 0.26) }
    }

    func testProbabilityZero_spawnsNoChildren() {
        let link = ChildLink(def: childDef(), trigger: .follow, maxInstances: 5,
                             probability: 0, origin: Vec3(x: 0, y: 0, z: 0))
        var sim = ParticleSimulator(def: parentDef(children: [link], emitters: [burstEmitter(2)]),
                                    seed: 35)
        for _ in 0..<10 { _ = sim.step(0.05) }
        XCTAssertTrue(sim.childDisplay(0).isEmpty)
    }

    func testMaxInstancesCap() {
        // 부모 4개 동시 생존, 링크 캡 2 → 자식 인스턴스는 2개 부모에만 붙는다.
        let link = ChildLink(def: childDef(rate: 20, lifetime: 5), trigger: .follow,
                             maxInstances: 2, probability: 1, origin: Vec3(x: 0, y: 0, z: 0))
        var sim = ParticleSimulator(def: parentDef(children: [link], emitters: [burstEmitter(4)],
                                                   lifetime: 10, maxCount: 4), seed: 36)
        for _ in 0..<20 { _ = sim.step(0.05) }
        // rate 20/s × 1s × 2인스턴스 ≈ 40 총이지만 수명 5s 라 전부 생존 → 인스턴스별 maxCount 8 캡 × 2 = 16 상한.
        // F389: 상한(<=16)과 비어있지 않음만으론 링크 캡이 2→1로 붕괴해도(각 인스턴스 8 캡 그대로 <=8<=16)
        // green 을 유지한다 — 하한(>8)을 추가해 "2개 인스턴스가 실제로 기여했다"를 직접 단언.
        let count = sim.childDisplay(0).count
        XCTAssertLessThanOrEqual(count, 16)
        XCTAssertGreaterThan(count, 8, "2개 인스턴스(각 캡 8)가 기여해야 함 — 8 이하면 링크 캡이 1로 붕괴")
    }

    func testParse_childLinksRealKeys() {
        let stub = childDef()
        let json: [String: Any] = [
            "emitter": [["name": "boxrandom", "rate": 10, "distancemax": 0]],
            "renderer": [["name": "sprite"]],
            "maxcount": 85,
            "children": [
                ["id": 10, "name": "particles/a.json", "maxcount": 85, "type": "eventfollow"],
                ["id": 11, "name": "particles/b.json"],                          // 무type → always
                ["id": 12, "name": "particles/c.json", "type": "eventdeath", "probability": 0.5],
                ["id": 13, "name": "particles/d.json", "type": "eventspawn",
                 "origin": "10 20 0"],
                ["id": 14, "name": "particles/missing.json", "type": "eventfollow"],  // 리졸브 실패 → 드롭
            ],
        ]
        let def = ParticleSystemDef.parse(json, material: nil) { path in
            path == "particles/missing.json" ? nil : stub
        }
        XCTAssertEqual(def.children.count, 4)
        XCTAssertEqual(def.children[0].trigger, .follow)
        XCTAssertEqual(def.children[0].maxInstances, 85)
        XCTAssertEqual(def.children[0].probability, 1)
        XCTAssertEqual(def.children[1].trigger, .always)
        XCTAssertEqual(def.children[2].trigger, .deathBurst)
        XCTAssertEqual(def.children[2].probability, 0.5)
        XCTAssertEqual(def.children[3].trigger, .spawnBurst)
        XCTAssertEqual(def.children[3].origin, Vec3(x: 10, y: 20, z: 0))
        // **[2026-08-20] 링크 `maxcount` 부재 기본은 상수 10 이다.** children 주입기
        // 0x1401c1430 이 `mov r8d, 0xa`(0x1401c16f5) → `H_INT`(0x1401c1705) 로 심는다 —
        // 같은 주입기가 origin·angles·scale·probability·type·controlpointstartindex·flags 도
        // 함께 심는다. 종전 "always → 1, 이벤트류 → 부모 maxcount" 는 근거 없는 유추였고,
        // 동봉 자식 선언의 72%가 이 키를 생략하므로 `static` 자식이 특히 1 vs 10 으로 갈렸다.
        XCTAssertEqual(def.children[1].maxInstances, 10, "always 도 10 — 종전엔 1")
        XCTAssertEqual(def.children[2].maxInstances, 10, "부모 maxcount(85)를 승계하지 않는다")
    }

    func testNoChildren_childDisplayOutOfRangeIsEmpty() {
        var sim = ParticleSimulator(def: parentDef(children: [], emitters: [burstEmitter(1)]), seed: 37)
        _ = sim.step(0.1)
        XCTAssertTrue(sim.childDisplay(0).isEmpty)   // 방어적 — 크래시 금지
    }


    /// CP `flags & 4` — 자식 CP 를 **부모 시스템의 `parentcontrolpoint` 번째 CP** 에 부착한다.
    ///
    /// 실물 마스터 디스패치 0x14022e3e0: `test dl, 4` @0x14022e66e 로 갈라져, 부모 포인터
    /// `[r14+0x10]`(0x14022e677)을 잡고 `parentcontrolpoint`(`[cp+0xc4]`, 0x14022e684)를 읽어
    /// 부모의 CP 개수 `[r8+0x44]` 로 경계검사한 뒤(0x14022e68b) `[r8+0x400] + idx*0xd0` 로 집는다.
    /// **자기 배열이 아니라 부모 배열**이다.
    ///
    /// 도달: 동봉 실자산 `presets/lightning/…/thunderbolt_child_spawner.json` — CP1 이
    /// `flags=4, parentcontrolpoint=1` 이고 자기 offset 은 `"0 0 0"` 인데, 그 시스템의
    /// `controlpointattract` 가 CP1 을 겨냥한다. 부모 `thunderbolt` 의 CP1 은 `(0, −450, 0)` 이므로
    /// 부착 전에는 인력 중심이 **450 단위 어긋난 원점**이었다.
    func testChildControlPointAttachesToParentWhenFlagBitTwoSet() {
        let child = """
        {"emitter":[{"name":"boxrandom","rate":1}],"renderer":[{"name":"sprite"}],
         "controlpoint":[{"id":0,"offset":"0 0 0","flags":0,"parentcontrolpoint":0},
                         {"id":1,"offset":"0 0 0","flags":4,"parentcontrolpoint":1}],
         "operator":[{"name":"controlpointattract","controlpoint":1,"scale":200,"threshold":20000}],
         "maxcount":10}
        """
        let parent = ParticleSystemDef.parse(json("""
        {"emitter":[{"name":"boxrandom","rate":1}],"renderer":[{"name":"sprite"}],
         "controlpoint":[{"id":0,"offset":"0 0 0"},{"id":1,"offset":"0 -450 0"}],
         "children":[{"name":"child.json","type":"eventfollow"}],
         "maxcount":10}
        """), material: nil) { _ in
            ParticleSystemDef.parse(json(child), material: nil)
        }

        XCTAssertEqual(parent.children.count, 1)
        let c = parent.children[0].def
        XCTAssertEqual(c.controlPointFlags[1], 4, "flags 를 파스해야 한다")
        XCTAssertEqual(c.controlPointParent[1], 1, "parentcontrolpoint 를 파스해야 한다")
        XCTAssertEqual(c.controlPoints[1], Vec3(x: 0, y: -450, z: 0), "부모 CP1 을 물려받아야 한다")
        // 재베이크까지 되어야 실제 인력 중심이 옮겨진다 — 파스만 하고 끝내면 유령 필드가 된다.
        var target: Vec3? = nil
        for op in c.operators { if case let .controlPointAttract(_, _, t, _, _) = op { target = t } }
        XCTAssertEqual(target, Vec3(x: 0, y: -450, z: 0), "attract target 이 재베이크돼야 한다")
    }

    /// `flags` 에 bit2 가 없으면 `parentcontrolpoint` 는 **완전히 무시**된다(실물도 그 분기에 못 간다).
    /// 동봉에도 그런 원소가 많다 — 키 존재 108건 중 실제 소비는 7건뿐이다.
    func testChildControlPointIgnoresParentIndexWithoutFlagBitTwo() {
        let child = """
        {"emitter":[{"name":"boxrandom","rate":1}],"renderer":[{"name":"sprite"}],
         "controlpoint":[{"id":0,"offset":"0 0 0"},{"id":1,"offset":"7 7 7","parentcontrolpoint":1}],
         "operator":[{"name":"controlpointattract","controlpoint":1,"scale":200,"threshold":20000}],
         "maxcount":10}
        """
        let parent = ParticleSystemDef.parse(json("""
        {"emitter":[{"name":"boxrandom","rate":1}],"renderer":[{"name":"sprite"}],
         "controlpoint":[{"id":0,"offset":"0 0 0"},{"id":1,"offset":"0 -450 0"}],
         "children":[{"name":"child.json"}],"maxcount":10}
        """), material: nil) { _ in ParticleSystemDef.parse(json(child), material: nil) }

        let c = parent.children[0].def
        XCTAssertEqual(c.controlPoints[1], Vec3(x: 7, y: 7, z: 7), "bit2 가 없으면 자기 offset 그대로")
        var target: Vec3? = nil
        for op in c.operators { if case let .controlPointAttract(_, _, t, _, _) = op { target = t } }
        XCTAssertEqual(target, Vec3(x: 7, y: 7, z: 7))
    }

    /// 자식 CP를 부모 CP로 갈아끼울 때 vortex의 authored offset은 정확히 한 번만 더해져야 한다.
    /// 첫 파스에서 `oldCP + offset`을 구운 뒤 재베이크가 그 값을 다시 offset으로 쓰면 oldCP가 중복된다.
    func testParentAttachedChildVortexRebakeAddsAuthoredOffsetExactlyOnce() {
        let child = """
        {"controlpoint":[{},
                          {"offset":"10 0 0","flags":4,"parentcontrolpoint":1}],
         "operator":[{"name":"vortex","controlpoint":1,"offset":"1 2 3"}],
         "renderer":[{"name":"sprite"}],"maxcount":1}
        """
        let parent = ParticleSystemDef.parse(json("""
        {"controlpoint":[{}, {"offset":"100 0 0"}],
         "children":[{"name":"child.json"}],
         "renderer":[{"name":"sprite"}],"maxcount":1}
        """), material: nil) { _ in ParticleSystemDef.parse(json(child), material: nil) }

        guard case let .vortex(_, _, _, _, _, center, _, _, _) = parent.children[0].def.operators[0] else {
            return XCTFail("child vortex missing")
        }
        XCTAssertEqual(center, Vec3(x: 101, y: 2, z: 3),
                       "parent CP100 + authored offset1; old child CP10 must not survive rebake")
    }

    /// `flags & 4` 부착은 파스 시점 복사로 끝나지 않는다. 부모의 live 위치와 각도를 매 스텝
    /// 자식 CP에 전달해야 자식 emitter/베이크 오퍼레이터가 같은 현재 프레임을 본다.
    func testParentAttachedChildControlPointTracksRuntimePositionAndAngle() {
        func kf(_ frame: Float, _ value: Float) -> PropertyKeyframe {
            PropertyKeyframe(frame: frame, value: value,
                             frontEnabled: false, frontX: 0, frontY: 0,
                             backEnabled: false, backX: 0, backY: 0)
        }
        func animation(_ end: Vec3) -> PropertyAnimation {
            PropertyAnimation(tracks: [
                [kf(0, 0), kf(1, end.x)],
                [kf(0, 0), kf(1, end.y)],
                [kf(0, 0), kf(1, end.z)]
            ], fps: 1, length: 1, mode: "single", relative: false)
        }

        let child = """
        {"flags":1,
         "controlpoint":[{}, {"offset":"0 0 0","flags":4,"parentcontrolpoint":1}],
         "emitter":[{"name":"sphererandom","controlpoint":1,
                      "directions":"1 0 0","sign":"1 0 0",
                      "distancemin":2,"distancemax":2,
                      "speedmin":4,"speedmax":4,"rate":0,"instantaneous":1}],
         "initializer":[{"name":"lifetimerandom","min":10,"max":10}],
         "renderer":[{"name":"sprite"}],"maxcount":1}
        """
        let parent = ParticleSystemDef.parse(json("""
        {"flags":1,
         "controlpoint":[{}, {"offset":"0 0 0"}],
         "children":[{"name":"child.json","type":"static"}],
         "renderer":[{"name":"sprite"}],"maxcount":1}
        """), material: nil) { _ in ParticleSystemDef.parse(json(child), material: nil) }
        var simulator = ParticleSimulator(
            def: parent, seed: 409,
            instanceOverrideAnimations: [
                "controlpoint1": animation(Vec3(x: 10, y: 0, z: 0)),
                "controlpointangle1": animation(Vec3(x: 0, y: 0, z: .pi / 2))
            ])

        _ = simulator.step(1)
        let particle = simulator.childDisplay(0)[0]
        XCTAssertEqual(particle.pos.x, 10, accuracy: 1e-5)
        XCTAssertEqual(particle.pos.y, 6, accuracy: 1e-5)
        XCTAssertEqual(particle.vel.x, 0, accuracy: 1e-5)
        XCTAssertEqual(particle.vel.y, 4, accuracy: 1e-5)
    }

    // MARK: - r2-C1: 부모 CP 피드 · emitOrigin 이중가산

    /// **회귀 핀(r2-C1).** `children[].flags & 1`(부모 CP 피드)이 켜진 `eventfollow` 링크에서
    /// 부모 파티클 위치가 두 항에 동시에 실렸다: `applyParentControlPointFeed` 가 자식 CP 슬롯을
    /// 부모 위치로 덮고(→ `emitterControlPointFrame` 의 `frame.translation`), 같은 값이
    /// `emitOrigin`(`p.pos + link.origin`)에도 들어가 `spawn` 말미에 한 번 더 더해졌다.
    ///
    /// 동봉 `presets/lightning/particles/presets/thunderbolt.json` 체인이 정확히 이 모양이다
    /// (자식 링크 `type:"eventfollow"` · `flags:1` · `controlpointstartindex:null`→슬롯0).
    /// 여기서는 부모를 (100,0,0) 한 개로 고정해 자식이 200 이 아니라 **100** 에 서는지 본다.
    func testFollowChildWithControlPointFeed_addsParentPositionExactlyOnce() {
        let child = ParticleSystemDef.parse(json("""
        {"controlpoint":[{"offset":"0 0 0"}],
         "emitter":[{"name":"boxrandom","rate":0,"instantaneous":1,
                     "origin":"0 0 0","distancemax":"0 0 0"}],
         "initializer":[{"name":"lifetimerandom","min":10,"max":10}],
         "renderer":[{"name":"sprite"}],"maxcount":1}
        """), material: nil)
        let parent = ParticleSystemDef.parse(json("""
        {"emitter":[{"name":"boxrandom","rate":0,"instantaneous":1,
                     "origin":"100 0 0","distancemax":"0 0 0"}],
         "initializer":[{"name":"lifetimerandom","min":10,"max":10}],
         "children":[{"name":"child.json","type":"eventfollow","flags":1,
                      "probability":1,"maxcount":1,"origin":"0 0 0"}],
         "renderer":[{"name":"sprite"}],"maxcount":1}
        """), material: nil) { _ in child }

        var sim = ParticleSimulator(def: parent, seed: 410)
        _ = sim.step(0.1)
        let kids = sim.childDisplay(0)
        XCTAssertEqual(kids.count, 1)
        XCTAssertEqual(kids[0].pos.x, 100, accuracy: 1e-4,
                       "부모 위치는 CP 피드와 emitOrigin 중 한 번만 실려야 한다(이중가산이면 200)")
        XCTAssertEqual(kids[0].pos.y, 0, accuracy: 1e-4)
    }

    /// 이중가산 억제의 **반대편 가드**. `type:"static"`(→`.always`) 링크는 `emitOrigin` 이
    /// 링크 origin 뿐이라(생성 자리 `makeInstance(uid: 0, origin: s3(link.origin))`) 부모 위치를
    /// 싣는 경로가 CP 피드 하나뿐이다 — 여기서 평행이동까지 눌러 버리면 자식이 부모를 놓친다.
    /// 억제 조건이 `emitOrigin 이 부모 위치를 실었는가` AND `그 슬롯이 피드로 덮였는가` 인 이유다.
    func testStaticChildWithControlPointFeed_keepsParentPositionFromTheFeed() {
        let child = ParticleSystemDef.parse(json("""
        {"controlpoint":[{"offset":"0 0 0"}],
         "emitter":[{"name":"boxrandom","rate":0,"instantaneous":1,
                     "origin":"0 0 0","distancemax":"0 0 0"}],
         "initializer":[{"name":"lifetimerandom","min":10,"max":10}],
         "renderer":[{"name":"sprite"}],"maxcount":1}
        """), material: nil)
        let parent = ParticleSystemDef.parse(json("""
        {"emitter":[{"name":"boxrandom","rate":0,"instantaneous":1,
                     "origin":"100 0 0","distancemax":"0 0 0"}],
         "initializer":[{"name":"lifetimerandom","min":10,"max":10}],
         "children":[{"name":"child.json","type":"static","flags":1,
                      "probability":1,"maxcount":1,"origin":"0 0 0"}],
         "renderer":[{"name":"sprite"}],"maxcount":1}
        """), material: nil) { _ in child }

        var sim = ParticleSimulator(def: parent, seed: 411)
        _ = sim.step(0.1)
        let kids = sim.childDisplay(0)
        XCTAssertEqual(kids.count, 1)
        XCTAssertEqual(kids[0].pos.x, 100, accuracy: 1e-4,
                       "static 링크는 CP 피드가 부모 위치의 유일한 경로 — 눌러서는 안 된다")
        XCTAssertEqual(kids[0].pos.y, 0, accuracy: 1e-4)
    }

    /// **회귀 핀(r2-H7).** 부모 CP 피드가 **끊긴 뒤**(부모 파티클 사망) 자식의
    /// `previousRuntimeControlPoints` 가 얼어붙어, `maintaindistancebetweencontrolpoints` 가
    /// 매 프레임 낡은 선분을 재사상하며 입자를 밀어내던 결함.
    ///
    /// 종전 동기화는 `updateControlPointPositionAnimations` **안**에 있었고 그 함수는
    /// `instanceoverride.controlpointN` 이 없으면 즉시 반환한다 — 자식 시스템은 전건이 그 모양이라
    /// 동기화가 아예 안 돌았다. 피드가 살아 있는 동안은 `beginExternalControlPointUpdate` 가
    /// 잡아 주므로 결함이 안 보이고, **피드가 멈춘 프레임부터** 드러난다.
    func testChildControlPointFeedStopping_freezesTheSegmentInsteadOfDriftingTheParticle() {
        let child = ParticleSystemDef.parse(json("""
        {"controlpoint":[{"offset":"0 0 0"},{"offset":"0 0 0"}],
         "emitter":[{"name":"boxrandom","rate":0,"instantaneous":1,
                     "origin":"55 10 0","distancemax":"0 0 0"}],
         "initializer":[{"name":"lifetimerandom","min":10,"max":10}],
         "operator":[{"name":"maintaindistancebetweencontrolpoints",
                      "controlpointstart":0,"controlpointend":1}],
         "renderer":[{"name":"sprite"}],"maxcount":1}
        """), material: nil)
        // 부모 수명 0.25 → 세 번째 0.1 스텝(age 0.3)에서 컬. 그 뒤 피드는 빈 배열이라
        // applyParentControlPointFeed 가 조기 반환한다.
        let parent = ParticleSystemDef.parse(json("""
        {"emitter":[{"name":"boxrandom","rate":0,"instantaneous":1,
                     "origin":"100 0 0","distancemax":"0 0 0"}],
         "initializer":[{"name":"lifetimerandom","min":0.25,"max":0.25},
                        {"name":"velocityrandom","min":"100 0 0","max":"100 0 0"}],
         "operator":[{"name":"movement"}],
         "children":[{"name":"beam.json","type":"static","flags":1,
                      "controlpointstartindex":1,"maxcount":1}],
         "renderer":[{"name":"sprite"}],"maxcount":1}
        """), material: nil) { _ in child }

        var sim = ParticleSimulator(def: parent, seed: 412)
        _ = sim.step(0.1)   // CP1 0→110(직전 선분 퇴화 — 보정 스킵)
        _ = sim.step(0.1)   // CP1 110→120, 축 비율 1/2 재매핑 → x=60
        XCTAssertEqual(sim.childDisplay(0)[0].pos.x, 60, accuracy: 1e-4)

        // 이 스텝에서 부모가 컬된다(age 0.3 > lifetime 0.25). 컬은 stepChildren **앞**이라
        // 이번 프레임의 cpFeed 가 이미 비고, 따라서 자식은 beginExternalControlPointUpdate 를
        // 못 받는다 — 결함이 드러나는 정확히 그 한 프레임이다.
        //
        // **여기서 단언을 멈춘다.** 다음 스텝은 `particles.isEmpty` 라 부모 이미터가 재버스트하고
        // (`e.burst > 0, wasEmpty` 갈래) 피드가 되살아나 CP1 이 120 → 100 으로 되돌아간다 —
        // 그건 이 결함과 무관한 재버스트 거동이라 여기서 잠글 대상이 아니다.
        _ = sim.step(0.1)
        // 기대값은 직접 계산했다: 선분이 얼어붙으면 정적 분기(ap==a, bp==b)라 x=60 유지.
        // previous 가 110 에 얼어붙은 채면 "이동" 분기가 돌아 60 → **65.4545…** 로 밀린다.
        XCTAssertEqual(sim.childDisplay(0)[0].pos.x, 60, accuracy: 1e-4,
                       "피드가 멈추면 선분도 멈춘다 — 낡은 직전 선분으로 재사상하면 65.45 로 밀린다")
    }
}
