import XCTest
import simd
@testable import WapleCore

final class ParticleSimulatorTests: XCTestCase {
    /// 결정적 스폰을 위한 def: box 이미터(distanceMax 0 → 정확히 origin), 고정 속도/수명.
    private func linearDef(velocity: Vec3 = Vec3(x: 10, y: 0, z: 0),
                           lifetime: Float = 100, maxCount: Int = 1,
                           gravity: Vec3 = Vec3(x: 0, y: 0, z: 0), drag: Float = 0,
                           operators extra: [ParticleOperator] = []) -> ParticleSystemDef {
        ParticleSystemDef(
            emitters: [.box(origin: Vec3(x: 0, y: 0, z: 0), distanceMax: Vec3(x: 0, y: 0, z: 0), rate: 1000, burst: 0)],
            initializers: [.lifetimeRandom(min: lifetime, max: lifetime),
                           .sizeRandom(min: 5, max: 5),
                           .velocityRandom(min: velocity, max: velocity),
                           .alphaRandom(min: 1, max: 1, exponent: 1)],
            operators: [.movement(gravity: gravity, drag: drag)] + extra,
            renderer: .sprite, maxCount: maxCount, startTime: 0, material: nil)
    }

    func testManualEmissionRespectsCapacityAndRestartWhileLeavingEmitterPaused() throws {
        var sim = ParticleSimulator(def: linearDef(lifetime: 3, maxCount: 4), seed: 55)
        sim.stop()
        XCTAssertEqual(sim.emitParticles(-1), 0)
        XCTAssertEqual(sim.liveCount, 0)
        XCTAssertEqual(sim.emitParticles(), 1)
        XCTAssertTrue(sim.isPlaying)
        XCTAssertTrue(sim.emissionPaused)
        let first = try XCTUnwrap(sim.step(0.25).first)
        XCTAssertEqual(first.pos.x, 2.5, accuracy: 0.001)
        XCTAssertEqual(first.size, 5)
        XCTAssertEqual(sim.liveCount, 1)
        XCTAssertEqual(sim.emitParticles(Int.max), 3)
        XCTAssertEqual(sim.emitParticles(1), 0)
        XCTAssertEqual(sim.step(0).count, 4)
        XCTAssertEqual(sim.step(0).count, 4)
        sim.stop()
        XCTAssertFalse(sim.isPlaying)
        XCTAssertTrue(sim.step(0).isEmpty)
        sim.play()
        XCTAssertFalse(sim.emissionPaused)
        XCTAssertEqual(sim.step(0.25).count, 4)
    }

    func testMovementTrajectory() {
        var sim = ParticleSimulator(def: linearDef(), seed: 1)
        let a = sim.step(1.0)
        XCTAssertEqual(a.count, 1)
        XCTAssertEqual(a[0].pos.x, 10, accuracy: 0.001)  // spawn@0 → integrate vel*1
        XCTAssertEqual(a[0].pos.y, 0, accuracy: 0.001)
        let b = sim.step(1.0)
        XCTAssertEqual(b[0].pos.x, 20, accuracy: 0.001)
    }

    /// emissionPaused 계약(WE `thisLayer.pause()` = IParticleSystem.pause 의 결선 대상): 방출만 멈추고
    /// 기존 파티클의 적분·노화는 계속돼 수명대로 빠진다. "시뮬레이션 통째 정지"가 아니다 — 얼려버리면
    /// 실물 3737268876 rainfall 이 pause 될 때 빗줄기가 공중에 멈춰 선다. 종전엔 이 필드가 internal 이라
    /// 부모 sim(고아/원샷 자식) 외에는 세울 수 없었고, 스크립트 play/pause 는 결선 자체가 없었다.
    func testEmissionPausedStopsSpawningButKeepsIntegrating() {
        var sim = ParticleSimulator(def: linearDef(lifetime: 3, maxCount: 8), seed: 1)
        _ = sim.step(1.0)
        XCTAssertEqual(sim.liveCount, 8, "정상 방출")
        sim.emissionPaused = true
        let after = sim.step(1.0)
        XCTAssertEqual(sim.liveCount, 8, "pause 후 신규 방출 없음")
        XCTAssertEqual(after[0].pos.x, 20, accuracy: 0.001, "기존 파티클은 계속 움직여야(정지 아님)")
        _ = sim.step(3.0)
        XCTAssertEqual(sim.liveCount, 0, "수명이 다하면 드레인돼 비어야")
        sim.emissionPaused = false
        _ = sim.step(1.0)
        XCTAssertEqual(sim.liveCount, 8, "play 로 되돌리면 방출 재개")
    }

    func testVelocityInitializerMovesWithoutMovementOperator() {
        let def = ParticleSystemDef(
            emitters: [.box(origin: Vec3(x: 0, y: 0, z: 0), distanceMax: Vec3(x: 0, y: 0, z: 0), rate: 1000, burst: 0)],
            initializers: [.lifetimeRandom(min: 100, max: 100),
                           .velocityRandom(min: Vec3(x: 10, y: 0, z: 0), max: Vec3(x: 10, y: 0, z: 0))],
            operators: [], renderer: .sprite, maxCount: 1, startTime: 0, material: nil)
        var sim = ParticleSimulator(def: def, seed: 1)

        let parts = sim.step(1.0)

        XCTAssertEqual(parts[0].pos.x, 10, accuracy: 0.001)
    }

    func testMultipleMovementOperatorsIntegratePositionOnce() {
        let def = linearDef(operators: [.movement(gravity: Vec3(x: 0, y: 0, z: 0), drag: 0)])
        var sim = ParticleSimulator(def: def, seed: 1)

        let parts = sim.step(1.0)

        XCTAssertEqual(parts[0].pos.x, 10, accuracy: 0.001)
    }

    func testGravityAccelerates() {
        var sim = ParticleSimulator(def: linearDef(velocity: Vec3(x: 0, y: 0, z: 0), gravity: Vec3(x: 0, y: -10, z: 0)), seed: 2)
        let a = sim.step(1.0)            // vel.y = -10, pos.y = -10
        XCTAssertEqual(a[0].pos.y, -10, accuracy: 0.001)
        let b = sim.step(1.0)            // vel.y = -20, pos.y = -30
        XCTAssertEqual(b[0].pos.y, -30, accuracy: 0.001)
    }

    func testMaxCountCap() {
        var sim = ParticleSimulator(def: linearDef(lifetime: 100, maxCount: 5), seed: 3)
        for _ in 0..<20 { let parts = sim.step(0.1); XCTAssertLessThanOrEqual(parts.count, 5) }
        XCTAssertEqual(sim.liveCount, 5)
    }

    func testCullInvariant() {
        // 수명 1, 계속 방출 — 항상 age<=lifetime 이어야(컬 동작 증명).
        var sim = ParticleSimulator(def: linearDef(lifetime: 1, maxCount: 10), seed: 4)
        for _ in 0..<60 {
            let parts = sim.step(0.1)
            XCTAssertTrue(parts.allSatisfy { $0.age <= $0.lifetime + 1e-4 })
        }
    }

    func testAlphaFadeIn() {
        // fadeInTime=1(전체 수명), lifetime=10 → age=5(n=0.5)에서 alpha≈0.5.
        var sim = ParticleSimulator(def: linearDef(velocity: Vec3(x: 0, y: 0, z: 0), lifetime: 10, maxCount: 1,
                                                   operators: [.alphaFade(fadeInTime: 1, fadeOutTime: 0)]), seed: 5)
        var last: [Particle] = []
        for _ in 0..<5 { last = sim.step(1.0) }  // age = 5
        XCTAssertEqual(last[0].age, 5, accuracy: 0.001)
        XCTAssertEqual(last[0].alpha, 0.5, accuracy: 0.02)
    }

    /// WE 의 `fadeouttime` 은 말미 지속시간이 아니라 정규화 수명상의 페이드 시작점이다.
    /// 따라서 0.8이면 n=0.8 전까지 1을 유지하고, 남은 0.2 동안 1→0으로 내려간다.
    func testAlphaFadeOutTimeIsStartPoint() {
        var sim = ParticleSimulator(def: linearDef(
            velocity: Vec3(x: 0, y: 0, z: 0), lifetime: 10, maxCount: 1,
            operators: [.alphaFade(fadeInTime: 0, fadeOutTime: 0.8)]), seed: 5)

        let before = sim.step(7)[0]
        XCTAssertEqual(before.alpha, 1, accuracy: 1e-5, "fade 시작점 전에는 완전 불투명")

        let halfway = sim.step(2)[0]
        XCTAssertEqual(halfway.alpha, 0.5, accuracy: 1e-5, "0.8→1.0 구간의 절반")
    }

    func testSizeChange() throws {
        // initialSize 5, startValue 0.2 → endValue 1.0 over life(10). n=0.5 → mult 0.6 → size 3.
        var sim = ParticleSimulator(def: linearDef(velocity: Vec3(x: 0, y: 0, z: 0), lifetime: 10, maxCount: 1,
                                                   operators: [.sizeChange(startTime: 0, startValue: 0.2, endValue: 1)]), seed: 6)
        let a = sim.step(0.01)  // acc=0.01*1000=10 → 1 spawn; n≈0 → size≈5*0.2=1
        XCTAssertEqual(a[0].size, 1.0, accuracy: 0.1)
        var last: [Particle] = []
        for _ in 0..<50 { last = sim.step(0.1) }  // age≈5.01, n≈0.5
        let s = try XCTUnwrap(last.first)
        XCTAssertEqual(s.age, 5.01, accuracy: 0.05)
        XCTAssertEqual(s.size, 3.0, accuracy: 0.15)
    }

    func testChangeIntervalsUseNormalizedLifetime() {
        let operators: [ParticleOperator] = [
            .sizeChange(startTime: 0.2, startValue: 0.2, endValue: 0.8, endTime: 0.6),
            .colorChange(startTime: 0.2,
                         startValue: Vec3(x: 1, y: 0.5, z: 0.25),
                         endValue: Vec3(x: 0.2, y: 1, z: 0.75),
                         endTime: 0.6),
            .alphaChange(startTime: 0.2, endTime: 0.6, startValue: 1, endValue: 0),
        ]
        var short = ParticleSimulator(def: linearDef(velocity: Vec3(x: 0, y: 0, z: 0),
                                                      lifetime: 10, operators: operators), seed: 7)
        var long = ParticleSimulator(def: linearDef(velocity: Vec3(x: 0, y: 0, z: 0),
                                                     lifetime: 20, operators: operators), seed: 7)

        let a = short.step(4)[0]
        let b = long.step(8)[0]
        for p in [a, b] {
            XCTAssertEqual(p.size, 2.5, accuracy: 1e-5)
            XCTAssertEqual(p.color.x, 0.6, accuracy: 1e-5)
            XCTAssertEqual(p.color.y, 0.75, accuracy: 1e-5)
            XCTAssertEqual(p.color.z, 0.5, accuracy: 1e-5)
            XCTAssertEqual(p.alpha, 0.5, accuracy: 1e-5)
        }
    }

    func testChangeEndTimeBeyondLifetimeRemainsIncompleteAtDeath() {
        let operators: [ParticleOperator] = [
            .sizeChange(startTime: 0, startValue: 1, endValue: 0, endTime: 2),
            .colorChange(startTime: 0,
                         startValue: Vec3(x: 1, y: 1, z: 1),
                         endValue: Vec3(x: 0, y: 0, z: 0),
                         endTime: 2),
            .alphaChange(startTime: 0, endTime: 2, startValue: 1, endValue: 0),
        ]
        var sim = ParticleSimulator(def: linearDef(velocity: Vec3(x: 0, y: 0, z: 0),
                                                    lifetime: 10, operators: operators), seed: 8)

        let p = sim.step(10)[0]
        XCTAssertEqual(p.size, 2.5, accuracy: 1e-5)
        XCTAssertEqual(p.color.x, 0.5, accuracy: 1e-5)
        XCTAssertEqual(p.color.y, 0.5, accuracy: 1e-5)
        XCTAssertEqual(p.color.z, 0.5, accuracy: 1e-5)
        XCTAssertEqual(p.alpha, 0.5, accuracy: 1e-5)
    }

    func testChangeZeroLengthIntervalStepsAtStart() {
        let operators: [ParticleOperator] = [
            .sizeChange(startTime: 0.5, startValue: 1, endValue: 0.2, endTime: 0.5),
            .colorChange(startTime: 0.5,
                         startValue: Vec3(x: 1, y: 1, z: 1),
                         endValue: Vec3(x: 0.2, y: 0.3, z: 0.4),
                         endTime: 0.5),
            .alphaChange(startTime: 0.5, endTime: 0.5, startValue: 1, endValue: 0.25),
        ]
        var sim = ParticleSimulator(def: linearDef(velocity: Vec3(x: 0, y: 0, z: 0),
                                                    lifetime: 10, operators: operators), seed: 9)

        let before = sim.step(4)[0]
        XCTAssertEqual(before.size, 5, accuracy: 1e-5)
        XCTAssertEqual(before.color.x, 1, accuracy: 1e-5)
        XCTAssertEqual(before.alpha, 1, accuracy: 1e-5)

        let at = sim.step(1)[0]
        XCTAssertEqual(at.size, 1, accuracy: 1e-5)
        XCTAssertEqual(at.color.x, 0.2, accuracy: 1e-5)
        XCTAssertEqual(at.color.y, 0.3, accuracy: 1e-5)
        XCTAssertEqual(at.color.z, 0.4, accuracy: 1e-5)
        XCTAssertEqual(at.alpha, 0.25, accuracy: 1e-5)
    }

    func testChangeReverseIntervalUsesSignedSpan() {
        let op = ParticleOperator.sizeChange(startTime: 0.8, startValue: 1, endValue: 0, endTime: 0.2)
        var sim = ParticleSimulator(def: linearDef(velocity: Vec3(x: 0, y: 0, z: 0),
                                                    lifetime: 10, operators: [op]), seed: 10)

        XCTAssertEqual(sim.step(1)[0].size, 0, accuracy: 1e-5)
        XCTAssertEqual(sim.step(4)[0].size, 2.5, accuracy: 1e-5)
        XCTAssertEqual(sim.step(3)[0].size, 5, accuracy: 1e-5)
    }

    func testMultipleChangeOperatorsMultiplyAllFactors() {
        let operators: [ParticleOperator] = [
            .sizeChange(startTime: 0, startValue: 0.5, endValue: 0.5),
            .sizeChange(startTime: 0, startValue: 0.4, endValue: 0.4),
            .colorChange(startTime: 0,
                         startValue: Vec3(x: 0.5, y: 0.8, z: 0.6),
                         endValue: Vec3(x: 0.5, y: 0.8, z: 0.6)),
            .colorChange(startTime: 0,
                         startValue: Vec3(x: 0.4, y: 0.5, z: 0.25),
                         endValue: Vec3(x: 0.4, y: 0.5, z: 0.25)),
            .alphaChange(startTime: 0, endTime: 1, startValue: 0.5, endValue: 0.5),
            .alphaChange(startTime: 0, endTime: 1, startValue: 0.4, endValue: 0.4),
        ]
        var sim = ParticleSimulator(def: linearDef(velocity: Vec3(x: 0, y: 0, z: 0),
                                                    lifetime: 10, operators: operators), seed: 11)

        let p = sim.step(0.01)[0]
        XCTAssertEqual(p.size, 1, accuracy: 1e-5)
        XCTAssertEqual(p.color.x, 0.2, accuracy: 1e-5)
        XCTAssertEqual(p.color.y, 0.4, accuracy: 1e-5)
        XCTAssertEqual(p.color.z, 0.15, accuracy: 1e-5)
        XCTAssertEqual(p.alpha, 0.2, accuracy: 1e-5)
    }

    func testDeterministic() {
        let def = linearDef(velocity: Vec3(x: 3, y: 7, z: 0), maxCount: 50)
        var a = ParticleSimulator(def: def, seed: 99)
        var b = ParticleSimulator(def: def, seed: 99)
        for _ in 0..<30 {
            let pa = a.step(0.1), pb = b.step(0.1)
            XCTAssertEqual(pa.count, pb.count)
            if let x = pa.first, let y = pb.first {
                XCTAssertEqual(x.pos.x, y.pos.x, accuracy: 1e-5)
                XCTAssertEqual(x.age, y.age, accuracy: 1e-5)
            }
        }
    }

    // MARK: - 트레일 히스토리 / 힘 오퍼레이터

    private func trailDef(renderer: RendererKind, velocity: Vec3 = Vec3(x: 100, y: 0, z: 0),
                          operators extra: [ParticleOperator] = [.movement(gravity: Vec3(x: 0, y: 0, z: 0), drag: 0)]) -> ParticleSystemDef {
        ParticleSystemDef(
            emitters: [.box(origin: Vec3(x: 0, y: 0, z: 0), distanceMax: Vec3(x: 0, y: 0, z: 0), rate: 1000, burst: 0)],
            initializers: [.lifetimeRandom(min: 100, max: 100), .sizeRandom(min: 5, max: 5),
                           .velocityRandom(min: velocity, max: velocity), .alphaRandom(min: 1, max: 1, exponent: 1)],
            operators: extra, renderer: renderer, maxCount: 1, startTime: 0, material: nil)
    }

    func testTrailHistoryAccumulatesAndCaps() {
        // rope → 16 샘플. 이동하는 파티클의 히스토리가 궤적을 따라 쌓이고 상한에서 클램프.
        var sim = ParticleSimulator(def: trailDef(renderer: .rope(subdivision: 0)), seed: 1)
        var last: [Particle] = []
        for _ in 0..<30 { last = sim.step(1.0 / 30.0) }
        let p = last[0]
        XCTAssertEqual(p.history.count, 16)                 // 상한 클램프
        // oldest→newest 정렬, 마지막=현재 위치.
        XCTAssertEqual(p.history.last!.x, p.pos.x, accuracy: 1e-4)
        XCTAssertLessThan(p.history.first!.x, p.history.last!.x)  // 이동 방향(+x) 으로 단조 증가
    }

    func testSpriteRendererHasNoHistory() {
        var sim = ParticleSimulator(def: trailDef(renderer: .sprite), seed: 1)
        var last: [Particle] = []
        for _ in 0..<10 { last = sim.step(0.1) }
        XCTAssertTrue(last[0].history.isEmpty)  // 스프라이트는 히스토리 미기록
    }

    func testStepZeroDoesNotDuplicateHistory() {
        var sim = ParticleSimulator(def: trailDef(renderer: .rope(subdivision: 0)), seed: 1)
        _ = sim.step(1.0 / 30.0)
        let a = sim.step(1.0 / 30.0)[0].history.count
        let b = sim.step(0)[0].history.count   // step(0) 는 히스토리 미기록
        XCTAssertEqual(a, b)
    }

    // F177: spriteTrail/rope/ropeTrail 리본이 oscillateposition 진동을 반영해야 — 종전엔 history 가
    // 진동 전 base pos 만 기록해(display() 의 oscPos 오프셋은 반환 스냅샷 d.pos 에만 더해짐) 리본만
    // 진동이 소실됐다(sprite 의 appendQuad 는 d.pos 를 써서 정상 반영, trail 의 appendRibbon 은 history
    // 를 써서 비대칭이었다).

    func testTrailHistoryReflectsOscillatePositionOffset() {
        let def = ParticleSystemDef(
            emitters: [.box(origin: Vec3(x: 0, y: 0, z: 0), distanceMax: Vec3(x: 0, y: 0, z: 0), rate: 1000, burst: 0)],
            // freq 는 rad/s 다(F832 반증 — OscillateFrequencyUnitTests 참조). f=1 이면 30스텝
            // (age 0..1s)에서 θ 가 0..1 rad 을 훑어 y 오프셋이 0..42 로 벌어진다.
            initializers: [.lifetimeRandom(min: 2, max: 2),
                           .velocityRandom(min: Vec3(x: 0, y: 0, z: 0), max: Vec3(x: 0, y: 0, z: 0))],
            operators: [.movement(gravity: Vec3(x: 0, y: 0, z: 0), drag: 0),
                        .oscillatePosition(frequencyMin: 1, frequencyMax: 1, scaleMin: 50, scaleMax: 50,
                                           phaseMin: 0, phaseMax: 0, mask: Vec3(x: 0, y: 1, z: 0))],
            renderer: .rope(subdivision: 0), maxCount: 1, startTime: 0, material: nil)
        var sim = ParticleSimulator(def: def, seed: 1)
        var last: [Particle] = []
        for _ in 0..<30 { last = sim.step(1.0 / 30.0) }
        let p = last[0]
        // 정지 파티클(속도 0)이라도 오실레이션이 y 를 흔들어야 — base pos 만 기록했다면 전 샘플 y=0.
        let ys = p.history.map { $0.y }
        XCTAssertGreaterThan(ys.max()! - ys.min()!, 10, "히스토리가 진동 y 오프셋을 반영해야(F177)")
        // 마지막 히스토리 샘플은 같은 스텝의 반환 스냅샷 d.pos(진동 반영)와 일치해야.
        XCTAssertEqual(p.history.last!.y, p.pos.y, accuracy: 1e-3)
    }

    /// **[2026-08-20 F832 반증에 맞춰 전제 교체]** 종전 이 테스트는 `freq=0` 으로 두고
    /// "`sin(phase)` 만 남아 상수 오프셋" 이 스폰 시드와 스텝 기록 양쪽에 실리는지 봤다. 그 전제가
    /// 죽었다 — 실물 오프셋은 `scale·(sin θ(t) − sin θ(0))` 이라 **스폰에서 정확히 0** 이고,
    /// `freq=0` 이면 θ 가 상수라 오프셋이 항상 0 이다(위상이 무엇이든).
    ///
    /// 지키려던 성질(F177: 스폰 시드와 스텝 기록이 **같은 규약**으로 오프셋을 반영한다)은 그대로
    /// 유효하므로, 판정만 "둘 다 오프셋 0" 과 "이후 샘플은 진동을 따라간다" 로 바꾼다.
    func testTrailHistorySpawnSeedUsesSameOscillateConventionAsSteps() {
        let def = ParticleSystemDef(
            emitters: [.box(origin: Vec3(x: 0, y: 0, z: 0), distanceMax: Vec3(x: 0, y: 0, z: 0), rate: 1000, burst: 0)],
            initializers: [.lifetimeRandom(min: 100, max: 100)],
            operators: [.oscillatePosition(frequencyMin: 1, frequencyMax: 1, scaleMin: 20, scaleMax: 20,
                                           phaseMin: .pi / 2, phaseMax: .pi / 2, mask: Vec3(x: 0, y: 1, z: 0))],
            renderer: .rope(subdivision: 0), maxCount: 1, startTime: 0, material: nil)
        var sim = ParticleSimulator(def: def, seed: 1)
        var p = sim.step(1.0 / 30.0)[0]
        XCTAssertEqual(p.history.count, 2, "스폰 시드 + 1스텝 기록")
        // 위상이 0 이 아닌데도 스폰 시드는 0 — 텔레스코핑의 직접 증거다.
        XCTAssertEqual(p.history[0].y, 0, accuracy: 1e-4, "스폰 시드 오프셋은 0")
        XCTAssertEqual(p.history.last!.y, p.pos.y, accuracy: 1e-3, "마지막 기록은 스냅샷과 일치")
        // 충분히 흐른 뒤에는 실제로 흔들린다(단언이 공허해지지 않게).
        for _ in 0..<60 { p = sim.step(1.0 / 30.0)[0] }
        XCTAssertGreaterThan(abs(p.pos.y), 5, "이후에는 진동이 보여야 한다")
    }

    /// **[2026-08-20 픽스처 정정]** 종전엔 `threshold: 0` 이었는데 실물은 그 경우
    /// `dist < threshold` 가 거짓이라 **아무 힘도 주지 않는다**. 종전 코드의
    /// `threshold > 0 ? min(1, threshold/dist) : 1` 이 0 을 "감쇠 없음(=1)" 으로 해석해
    /// 우연히 통과하던 자리다. 주입 기본값과 같은 512 로 바꿨다.
    func testControlPointAttractPullsTowardTarget() {
        let def = ParticleSystemDef(
            emitters: [.box(origin: Vec3(x: 100, y: 0, z: 0), distanceMax: Vec3(x: 0, y: 0, z: 0), rate: 1000, burst: 0)],
            initializers: [.lifetimeRandom(min: 100, max: 100)],
            operators: [.movement(gravity: Vec3(x: 0, y: 0, z: 0), drag: 0),
                        .controlPointAttract(scale: 1000, threshold: 512, target: Vec3(x: 0, y: 0, z: 0))],
            renderer: .sprite, maxCount: 1, startTime: 0, material: nil)
        var sim = ParticleSimulator(def: def, seed: 1)
        var last: [Particle] = []
        for _ in 0..<10 { last = sim.step(0.05) }
        XCTAssertLessThan(last[0].vel.x, 0)       // 원점(-x) 방향으로 가속
        XCTAssertLessThan(last[0].pos.x, 100)     // 실제로 원점 쪽으로 이동
    }

    /// 감쇠 곡선의 **모양**을 못박는다. 실물은 `(1 − dist/threshold)·scale·dt` 로 dist→0 에서
    /// 최대, threshold 에서 0, 그 밖은 하드 컷오프다(0x1402418ce–0x1402418d8, 0x1402418c2).
    /// 종전의 `min(1, threshold/dist)` 는 정반대 모양이었다 — threshold 안쪽 전부 포화이고
    /// 밖에서는 1/r 로 무한히 이어졌다. **부호만 보는 단언으로는 그 역전을 못 잡는다.**
    func testControlPointAttractAttenuationIsLinearRampNotSaturating() {
        func firstStepVelX(atX x: Float, threshold: Float, flags: Int = 2) -> Float {
            let def = ParticleSystemDef(
                emitters: [.box(origin: Vec3(x: x, y: 0, z: 0), distanceMax: Vec3(x: 0, y: 0, z: 0),
                                rate: 1000, burst: 0)],
                initializers: [.lifetimeRandom(min: 100, max: 100)],
                operators: [.controlPointAttract(scale: 3000, threshold: threshold,
                                                 target: Vec3(x: 0, y: 0, z: 0), flags: flags)],
                renderer: .sprite, maxCount: 1, startTime: 0, material: nil)
            var sim = ParticleSimulator(def: def, seed: 1)
            return sim.step(1.0 / 60.0)[0].vel.x
        }
        // **[2026-08-20 dtScaled]** 스텝을 0.05(20fps)에서 1/60 로 바꾸고 그만큼 계수를 키웠다.
        // 힘 계수는 이제 생 dt 가 아니라 `dtScaled = dt·min(1, 0.025/dt)^0.7` 를 받는데,
        // 0.05 는 40fps 아래라 배수 0.6156 이 걸려 이 테스트들이 재려던 **곡선 모양**이 가려진다.
        // 1/60 은 배수가 정확히 1.0 이라 산술이 그대로 드러난다 — 기대값은 전부 종전과 같다
        // (1000 × 0.05 = 50 = 3000 / 60).

        // **오버슛 클램프를 피하는 거리에서 본다.** step = (1 − d/100)·50 이므로 d < 33.3 이면
        // `dist < step` 이 되어 flags bit1(기본 ON)이 step 을 dist 로 잘라, 감쇠 곡선이 가려진다.
        // dist 40 → (1 − 0.4)·3000/60 = 30
        XCTAssertEqual(firstStepVelX(atX: 40, threshold: 100), -30, accuracy: 0.01)
        // dist 75 → (1 − 0.75)·3000/60 = 12.5. **포화 모델이면 40 일 때와 같았을** 자리다.
        XCTAssertEqual(firstStepVelX(atX: 75, threshold: 100), -12.5, accuracy: 0.01)
        // threshold 밖은 정확히 0 — 종전 모델은 여기서도 계속 당겼다.
        XCTAssertEqual(firstStepVelX(atX: 150, threshold: 100), 0, accuracy: 1e-5)
        // threshold 0 은 "감쇠 없음" 이 아니라 **무동작**이다.
        XCTAssertEqual(firstStepVelX(atX: 25, threshold: 0), 0, accuracy: 1e-5)
    }

    /// `flags` bit1 = 오버슛 클램프(0x140241750 → 0x1402418dc–0x1402418e4).
    /// **주입 기본이 2 라 기본으로 켜져 있다** — CI 가 이걸 잡아 줬다(위 테스트의 첫 기대값을
    /// 클램프를 빼고 계산했다가 −37.5 대신 −25 가 나왔다).
    func testControlPointAttractOvershootClampIsOnByDefault() {
        func velX(flags: Int) -> Float {
            let def = ParticleSystemDef(
                emitters: [.box(origin: Vec3(x: 25, y: 0, z: 0), distanceMax: Vec3(x: 0, y: 0, z: 0),
                                rate: 1000, burst: 0)],
                initializers: [.lifetimeRandom(min: 100, max: 100)],
                operators: [.controlPointAttract(scale: 3000, threshold: 100,
                                                 target: Vec3(x: 0, y: 0, z: 0), flags: flags)],
                renderer: .sprite, maxCount: 1, startTime: 0, material: nil)
            var sim = ParticleSimulator(def: def, seed: 1)
            return sim.step(1.0 / 60.0)[0].vel.x
        }
        // **[2026-08-20 dtScaled]** 스텝을 0.05(20fps)에서 1/60 로 바꾸고 그만큼 계수를 키웠다.
        // 힘 계수는 이제 생 dt 가 아니라 `dtScaled = dt·min(1, 0.025/dt)^0.7` 를 받는데,
        // 0.05 는 40fps 아래라 배수 0.6156 이 걸려 이 테스트들이 재려던 **곡선 모양**이 가려진다.
        // 1/60 은 배수가 정확히 1.0 이라 산술이 그대로 드러난다 — 기대값은 전부 종전과 같다
        // (1000 × 0.05 = 50 = 3000 / 60).
        // 미가공 step = (1 − 25/100)·3000/60 = 37.5 인데 dist 25 보다 크다 → dist 로 잘린다.
        XCTAssertEqual(velX(flags: 2), -25, accuracy: 0.01, "기본 flags 2 → 클램프 ON")
        XCTAssertEqual(velX(flags: 0), -37.5, accuracy: 0.01, "bit1 을 끄면 잘리지 않는다")
    }

    func testControlPointAttractRepelsWithNegativeScale() {
        // scale<0 → 대상에서 밀려남(원점 근처 스폰 → +로 밀림). 유계(속도 상한 미붕괴).
        let def = ParticleSystemDef(
            emitters: [.box(origin: Vec3(x: 10, y: 0, z: 0), distanceMax: Vec3(x: 0, y: 0, z: 0), rate: 1000, burst: 0)],
            initializers: [.lifetimeRandom(min: 100, max: 100)],
            operators: [.movement(gravity: Vec3(x: 0, y: 0, z: 0), drag: 0),
                        .controlPointAttract(scale: -800, threshold: 64, target: Vec3(x: 0, y: 0, z: 0))],
            renderer: .sprite, maxCount: 1, startTime: 0, material: nil)
        var sim = ParticleSimulator(def: def, seed: 1)
        var last: [Particle] = []
        for _ in 0..<50 { last = sim.step(0.05) }
        XCTAssertGreaterThan(last[0].pos.x, 10)                    // 대상에서 멀어짐(+x)
        XCTAssertLessThan(simd_length(last[0].vel), 5001)         // 속도 상한으로 유계
        XCTAssertFalse(last[0].pos.x.isNaN)
    }

    /// **[2026-08-20 계약 정정 2건]**
    ///
    /// ① **회전 방향.** 실물 접선은 `cross(n, axis)`(0x14024338d/0x14024339f/0x1402433a2)이지
    /// `cross(axis, radial)` 이 아니다. 종전 주석의 "cross(z, +x) = +y" 는 피연산자 순서를
    /// 뒤집은 것이고, 실물은 `x̂ × ẑ = −ŷ` 다. Waple 이 반대로 돌고 있었다.
    ///
    /// ② **픽스처.** 종전엔 `distanceInner = distanceOuter = 0` 으로 두고 "램프 없음 → speedInner
    /// 사용" 을 기대했는데, 실물은 그 경우 invRange 를 0 이 아니라 **1.0** 으로 굽는다(폭 1 램프).
    /// 그러면 dist = 50 에서 t = 1 → speed = speedOuter = 0 이 되어 아무 일도 안 일어난다.
    /// 그래서 dOut 을 100 으로 벌려 t = 0.5, speed = 100 이 되게 했다.
    func testVortexAddsTangentialVelocity() {
        let def = ParticleSystemDef(
            emitters: [.box(origin: Vec3(x: 50, y: 0, z: 0), distanceMax: Vec3(x: 0, y: 0, z: 0), rate: 1000, burst: 0)],
            initializers: [.lifetimeRandom(min: 100, max: 100)],
            operators: [.movement(gravity: Vec3(x: 0, y: 0, z: 0), drag: 0),
                        .vortex(axis: Vec3(x: 0, y: 0, z: 1), distanceInner: 0, distanceOuter: 100,
                                speedInner: 600, speedOuter: 0, offset: Vec3(x: 0, y: 0, z: 0))],
            renderer: .sprite, maxCount: 1, startTime: 0, material: nil)
        var sim = ParticleSimulator(def: def, seed: 1)
        // **[2026-08-20 dtScaled]** 스텝을 0.05(20fps)에서 1/60 로 바꾸고 그만큼 계수를 키웠다.
        // 힘 계수는 이제 생 dt 가 아니라 `dtScaled = dt·min(1, 0.025/dt)^0.7` 를 받는데,
        // 0.05 는 40fps 아래라 배수 0.6156 이 걸려 이 테스트들이 재려던 **곡선 모양**이 가려진다.
        // 1/60 은 배수가 정확히 1.0 이라 산술이 그대로 드러난다 — 기대값은 전부 종전과 같다
        // (1000 × 0.05 = 50 = 3000 / 60).
        let a = sim.step(1.0 / 60.0)
        XCTAssertLessThan(a[0].vel.y, 0, "x̂ × ẑ = −ŷ — 양수면 회전이 거꾸로다")
        XCTAssertEqual(a[0].vel.y, -5, accuracy: 0.01, "speed 300 × dt 1/60")
    }

    /// `distanceInner == distanceOuter` 는 "램프 없음" 이 아니라 **폭 1 램프**다(invRange = 1.0).
    /// 굽는 시점의 `dIn==dOut ? 1.0 : rcpps(dOut−dIn)` 분기를 못박는다 — 종전 코드는 이 경우와
    /// `dOut < dIn` 을 모두 t = 0(= speedInner 고정)으로 접었다.
    func testVortexDegenerateRangeIsUnitWidthRampNotDisabled() {
        func velY(atX x: Float) -> Float {
            let def = ParticleSystemDef(
                emitters: [.box(origin: Vec3(x: x, y: 0, z: 0), distanceMax: Vec3(x: 0, y: 0, z: 0),
                                rate: 1000, burst: 0)],
                initializers: [.lifetimeRandom(min: 100, max: 100)],
                operators: [.vortex(axis: Vec3(x: 0, y: 0, z: 1), distanceInner: 0, distanceOuter: 0,
                                    speedInner: 600, speedOuter: 0, offset: Vec3(x: 0, y: 0, z: 0))],
                renderer: .sprite, maxCount: 1, startTime: 0, material: nil)
            var sim = ParticleSimulator(def: def, seed: 1)
            return sim.step(1.0 / 60.0)[0].vel.y
        }
        // **[2026-08-20 dtScaled]** 스텝을 0.05(20fps)에서 1/60 로 바꾸고 그만큼 계수를 키웠다.
        // 힘 계수는 이제 생 dt 가 아니라 `dtScaled = dt·min(1, 0.025/dt)^0.7` 를 받는데,
        // 0.05 는 40fps 아래라 배수 0.6156 이 걸려 이 테스트들이 재려던 **곡선 모양**이 가려진다.
        // 1/60 은 배수가 정확히 1.0 이라 산술이 그대로 드러난다 — 기대값은 전부 종전과 같다
        // (1000 × 0.05 = 50 = 3000 / 60).
        // dist 0.5 → t = 0.5 → speed = 300 → vel.y = −5
        XCTAssertEqual(velY(atX: 0.5), -5, accuracy: 0.01)
        // dist 50 → t 가 1 로 클램프 → speed = speedOuter = 0. 종전 규약이면 200 이 나왔을 자리다.
        XCTAssertEqual(velY(atX: 50), 0, accuracy: 0.001, "폭 1 램프를 넘으면 speedOuter 다")
    }

    // MARK: - angularmovement drag (F188, movement 의 선형 drag 와 대칭)

    func testAngularMovementNoDragAccumulatesUnbounded() {
        // drag=0(기본) 은 종전 동작 그대로 등가속 누적(무회귀).
        let def = ParticleSystemDef(
            emitters: [.box(origin: Vec3(x: 0, y: 0, z: 0), distanceMax: Vec3(x: 0, y: 0, z: 0), rate: 1000, burst: 0)],
            initializers: [.lifetimeRandom(min: 100, max: 100)],
            operators: [.angularMovement(force: Vec3(x: 0, y: 0, z: 10))],
            renderer: .sprite, maxCount: 1, startTime: 0, material: nil)
        var sim = ParticleSimulator(def: def, seed: 1)
        let a = sim.step(1.0)[0]
        let b = sim.step(1.0)[0]
        XCTAssertEqual(a.angularVel.z, 10, accuracy: 1e-4)
        XCTAssertEqual(b.angularVel.z, 20, accuracy: 1e-4, "무감쇠 등가속 누적(무회귀)")
    }

    func testAngularMovementDragDampensAngularVelocity() {
        // 각속도가 drag 로 감쇠돼 force/drag 정상상태로 수렴해야(무감쇠 단조누적과 대비).
        let def = ParticleSystemDef(
            emitters: [.box(origin: Vec3(x: 0, y: 0, z: 0), distanceMax: Vec3(x: 0, y: 0, z: 0), rate: 1000, burst: 0)],
            initializers: [.lifetimeRandom(min: 100, max: 100)],
            operators: [.angularMovement(force: Vec3(x: 0, y: 0, z: 10), drag: 2)],
            renderer: .sprite, maxCount: 1, startTime: 0, material: nil)
        var sim = ParticleSimulator(def: def, seed: 1)
        var last: [Particle] = []
        for _ in 0..<200 { last = sim.step(0.05) }
        XCTAssertLessThan(last[0].angularVel.z, 10, "감쇠로 유계(무감쇠라면 단조 누적해 200스텝 후 10 을 크게 상회)")
        XCTAssertGreaterThan(last[0].angularVel.z, 0)
    }

    // MARK: - 난류(turbulence)

    /// 정적 파티클(vel 0, gravity 0)에 turbulence 만 작용 — 이류 격리용. origin 은 격자 밖(0.25,0.25) 좌표.
    private func turbDef(speedMin: Float = 100, speedMax: Float = 100, scale: Float = 0.01, timeScale: Float = 0,
                         mask: Vec3 = Vec3(x: 1, y: 1, z: 1), phaseMin: Float = 0, phaseMax: Float = 0,
                         origin: Vec3 = Vec3(x: 25, y: 25, z: 0), maxCount: Int = 1) -> ParticleSystemDef {
        ParticleSystemDef(
            emitters: [.box(origin: origin, distanceMax: Vec3(x: 0, y: 0, z: 0), rate: 1000, burst: 0)],
            initializers: [.lifetimeRandom(min: 1000, max: 1000)],
            operators: [.movement(gravity: Vec3(x: 0, y: 0, z: 0), drag: 0),
                        .turbulence(speedMin: speedMin, speedMax: speedMax, scale: scale, timeScale: timeScale,
                                    mask: mask, phaseMin: phaseMin, phaseMax: phaseMax)],
            renderer: .sprite, maxCount: maxCount, startTime: 0, material: nil)
    }

    /// `velocityrandom` 은 이미터 초기속도를 **덮지 않고 더한다**(실물 0x14023bbea–0x14023bbf7 의
    /// `addss`). 판정을 결정적으로 만들려고 velocityrandom 의 범위를 0 으로 잡았다 — 덮어쓰던
    /// 종전 구현에서는 vel 이 정확히 0 이 되고, 누적하면 이미터가 준 속도가 그대로 남는다.
    /// (범위가 0 이라 draw 값도 0 이므로 RNG 소비량과 무관하게 판정이 성립한다.)
    func testVelocityRandomAddsToEmitterSpeedInsteadOfReplacingIt() {
        var def = ParticleSystemDef(
            emitters: [.sphere(origin: Vec3(x: 0, y: 0, z: 0), directions: Vec3(x: 1, y: 0, z: 0),
                               distanceMin: 0, distanceMax: 0, rate: 1000, burst: 0,
                               sign: Vec3(x: 1, y: 0, z: 0))],
            initializers: [.lifetimeRandom(min: 1000, max: 1000),
                           .velocityRandom(min: Vec3(x: 0, y: 0, z: 0), max: Vec3(x: 0, y: 0, z: 0))],
            operators: [], renderer: .sprite, maxCount: 1, startTime: 0, material: nil)
        def.emitterSpeed = [SIMD2<Float>(100, 100)]   // y > x 가 아니므로 고정속도(추가 draw 없음)

        var sim = ParticleSimulator(def: def, seed: 5)
        let last = sim.step(1.0 / 60.0)
        XCTAssertEqual(last.count, 1)
        XCTAssertGreaterThan(simd_length(last[0].vel), 1.0,
                             "velocityrandom 이 이미터 초기속도를 덮어썼다")
    }

    func testTurbulenceMovesStaticParticle() {
        // vel/gravity 0 → turbulence 만이 유일한 이동원(ember 실물 패턴). 위치가 스폰에서 벗어나야.
        var sim = ParticleSimulator(def: turbDef(speedMin: 100, speedMax: 100), seed: 1)
        var last: [Particle] = []
        for _ in 0..<30 { last = sim.step(1.0 / 30.0) }
        let d = simd_length(last[0].pos - SIMD3<Float>(25, 25, 0))
        XCTAssertGreaterThan(d, 1.0)  // 눈에 띄게 이동
        XCTAssertFalse(last[0].pos.x.isNaN)
    }

    func testTurbulenceZeroSpeedIsNoOp() {
        var sim = ParticleSimulator(def: turbDef(speedMin: 0, speedMax: 0), seed: 1)
        var last: [Particle] = []
        for _ in 0..<30 { last = sim.step(1.0 / 30.0) }
        XCTAssertEqual(last[0].pos.x, 25, accuracy: 1e-4)  // 이동 없음
        XCTAssertEqual(last[0].pos.y, 25, accuracy: 1e-4)
    }

    func testTurbulenceMaskGatesAxes() {
        // mask (1,0,0) → x 만 섭동, y·z 는 스폰값 유지(ember mask "1 0 0" 실물).
        var sim = ParticleSimulator(def: turbDef(speedMin: 150, speedMax: 150, mask: Vec3(x: 1, y: 0, z: 0)), seed: 2)
        var last: [Particle] = []
        for _ in 0..<30 { last = sim.step(1.0 / 30.0) }
        XCTAssertEqual(last[0].pos.y, 25, accuracy: 1e-4)   // y 고정
        XCTAssertEqual(last[0].pos.z, 0, accuracy: 1e-4)    // z 고정
        XCTAssertNotEqual(last[0].pos.x, 25, accuracy: 0.5) // x 이동
    }

    func testTurbulenceDeterministic() {
        let def = turbDef(speedMin: 50, speedMax: 200, timeScale: 50, phaseMin: 2, phaseMax: 8, maxCount: 20)
        var a = ParticleSimulator(def: def, seed: 42)
        var b = ParticleSimulator(def: def, seed: 42)
        for _ in 0..<40 {
            let pa = a.step(1.0 / 30.0), pb = b.step(1.0 / 30.0)
            XCTAssertEqual(pa.count, pb.count)
            if let x = pa.first, let y = pb.first {
                XCTAssertEqual(x.pos.x, y.pos.x, accuracy: 1e-6)
                XCTAssertEqual(x.pos.y, y.pos.y, accuracy: 1e-6)
            }
        }
    }

    func testTurbulenceBoundedBySpeed() {
        // 난류는 **속도**에 누적한다(실물 0x140242d3a–0x140242d54 가 `[sys+0x2c8/0x2d0/0x2d8]` 에
        // `addps`). 그래서 종전의 `disp ≤ speed·√3·T` 는 더 이상 성립하지 않는다 — 그건 위치
        // 이류의 상한이었다. 속도 누적의 참 상한은 |noise| ≤ 1 에서 바로 나온다:
        //     |v(t)| ≤ speed·√3·t   ⇒   |Δp| ≤ ∫|v| ≤ speed·√3·T²/2
        // 이 테스트가 지키는 것은 여전히 같은 성질(폭주/NaN 없음)이고, 상한만 옳은 것으로 바꿨다.
        let speed: Float = 300, T: Float = 5.0
        var sim = ParticleSimulator(def: turbDef(speedMin: speed, speedMax: speed, timeScale: 200), seed: 3)
        var last: [Particle] = []
        let steps = 150
        for _ in 0..<steps { last = sim.step(T / Float(steps)) }
        let disp = simd_length(last[0].pos - SIMD3<Float>(25, 25, 0))
        XCTAssertLessThanOrEqual(disp, speed * sqrtf(3) * T * T / 2 * 1.01)
        XCTAssertFalse(last[0].pos.x.isNaN)
        XCTAssertFalse(last[0].pos.y.isNaN)
    }

    /// 위치 이류와 속도 누적을 **결정적으로** 가르는 회귀.
    ///
    /// 이 정의에는 중력도 drag 도 velocityRandom 도 없다 — 즉 난류를 빼면 `vel` 을 건드리는 것이
    /// 하나도 없다. 그래서 판정이 깔끔하다: 위치에 이류하던 종전 구현에서 `vel` 은 **정확히 0**이고,
    /// 속도에 누적하는 실물 방식에서는 0이 아니다(실물 0x140242d3a–0x140242d54 가
    /// `[sys+0x2c8/0x2d0/0x2d8]` 에 `addps`+`movups`).
    ///
    /// 변위 크기로 재려 하면 안 된다 — 노이즈장이 시간에 따라 변하고 가속이 위치를 되먹이므로
    /// 단일 실현의 변위는 카오스적이라 T 에 대해 단조롭지 않다(실측으로 확인했다).
    func testTurbulenceAccumulatesIntoVelocityNotPosition() {
        var sim = ParticleSimulator(def: turbDef(speedMin: 200, speedMax: 200, timeScale: 5), seed: 11)
        var last: [Particle] = []
        for _ in 0..<120 { last = sim.step(1.0 / 60.0) }
        XCTAssertGreaterThan(simd_length(last[0].vel), 1.0, "난류가 속도에 누적되지 않았다")
    }

    func testTurbulenceSpeedScalesDisplacement() {
        // 짧은 구간(경로 발산 전)에서 큰 speed → 큰 변위(파라미터 영향 증명).
        func disp(_ s: Float) -> Float {
            var sim = ParticleSimulator(def: turbDef(speedMin: s, speedMax: s), seed: 7)
            var last: [Particle] = []
            for _ in 0..<3 { last = sim.step(1.0 / 30.0) }
            return simd_length(last[0].pos - SIMD3<Float>(25, 25, 0))
        }
        XCTAssertGreaterThan(disp(500), disp(20))
    }

    func testColorNormalization() {
        let def = ParticleSystemDef(
            emitters: [.box(origin: Vec3(x: 0, y: 0, z: 0), distanceMax: Vec3(x: 0, y: 0, z: 0), rate: 1000, burst: 0)],
            initializers: [.lifetimeRandom(min: 100, max: 100), .colorRandom(min: Vec3(x: 255, y: 0, z: 0), max: Vec3(x: 255, y: 0, z: 0))],
            operators: [], renderer: .sprite, maxCount: 1, startTime: 0, material: nil)
        var sim = ParticleSimulator(def: def, seed: 7)
        let a = sim.step(0.1)
        XCTAssertEqual(a[0].color.x, 1.0, accuracy: 0.001)  // 255/255
        XCTAssertEqual(a[0].color.y, 0.0, accuracy: 0.001)
    }

    /// colorrandom 은 단일 난수 t 로 3채널 동시 보간(min→max 직선). min=(255,0,0)→max=(0,255,0)
    /// 이면 모든 파티클이 c.x+c.y==1, c.z==0 (채널독립 박스였다면 합이 1 에서 벗어난다).
    func testColorRandomSingleTStaysOnLine() {
        let def = ParticleSystemDef(
            emitters: [.box(origin: Vec3(x: 0, y: 0, z: 0), distanceMax: Vec3(x: 0, y: 0, z: 0), rate: 1000, burst: 0)],
            initializers: [.lifetimeRandom(min: 100, max: 100),
                           .colorRandom(min: Vec3(x: 255, y: 0, z: 0), max: Vec3(x: 0, y: 255, z: 0))],
            operators: [], renderer: .sprite, maxCount: 64, startTime: 0, material: nil)
        var sim = ParticleSimulator(def: def, seed: 99)
        let ps = sim.step(0.1)
        XCTAssertGreaterThan(ps.count, 4)
        for p in ps {
            XCTAssertEqual(p.color.x + p.color.y, 1.0, accuracy: 0.001)   // min→max 직선 위
            XCTAssertEqual(p.color.z, 0.0, accuracy: 0.001)
        }
    }

    // MARK: - hsvcolorrandom (S5④)

    /// 채도=0 이면 hue/value 무관 그레이(무채색) — HSV→RGB 경계값 검증.
    func testHSVColorRandomZeroSaturationIsGray() {
        let def = ParticleSystemDef(
            emitters: [.box(origin: Vec3(x: 0, y: 0, z: 0), distanceMax: Vec3(x: 0, y: 0, z: 0), rate: 1000, burst: 0)],
            initializers: [.lifetimeRandom(min: 100, max: 100),
                           .hsvColorRandom(hueMin: 0, hueMax: 1, satMin: 0, satMax: 0, valMin: 0.5, valMax: 0.5)],
            operators: [], renderer: .sprite, maxCount: 1, startTime: 0, material: nil)
        var sim = ParticleSimulator(def: def, seed: 7)
        let a = sim.step(0.1)
        XCTAssertEqual(a[0].color.x, 0.5, accuracy: 0.001)
        XCTAssertEqual(a[0].color.y, 0.5, accuracy: 0.001)
        XCTAssertEqual(a[0].color.z, 0.5, accuracy: 0.001)
    }

    /// hue=0(적) 고정, s=v=1 → 순수 빨강(1,0,0). WE HSV 색상환 원점 검증.
    func testHSVColorRandomHueZeroIsPureRed() {
        let def = ParticleSystemDef(
            emitters: [.box(origin: Vec3(x: 0, y: 0, z: 0), distanceMax: Vec3(x: 0, y: 0, z: 0), rate: 1000, burst: 0)],
            initializers: [.lifetimeRandom(min: 100, max: 100),
                           .hsvColorRandom(hueMin: 0, hueMax: 0, satMin: 1, satMax: 1, valMin: 1, valMax: 1)],
            operators: [], renderer: .sprite, maxCount: 1, startTime: 0, material: nil)
        var sim = ParticleSimulator(def: def, seed: 7)
        let a = sim.step(0.1)
        XCTAssertEqual(a[0].color.x, 1.0, accuracy: 0.001)
        XCTAssertEqual(a[0].color.y, 0.0, accuracy: 0.001)
        XCTAssertEqual(a[0].color.z, 0.0, accuracy: 0.001)
    }

    /// **[2026-08-21 전제 정정]** 종전 이 테스트는 "hue 범위가 넓으면 색이 다양해야 한다" 를
    /// 요구했는데, 실물은 **`huesteps` 없이는 hue 를 랜덤화하지 않는다.** 파스가 굽는
    /// `hueStep` 이 0 이 되고(0x1401c79ef 가드 → 0x1401c7a52 에 0 저장) 런타임 인덱스도 0 으로
    /// 고정돼(0x14023b786/0x14023b78d) `hue = huemin` 한 색이 된다. 동봉 magic_color_sparkle 은
    /// 실제로 `huesteps` 를 안 적으므로 실물에서 **단일 색**이다.
    ///
    /// 그래서 이 테스트는 두 가지를 함께 고정한다 — 키 없으면 단색, 키 있으면 그 계단 수만큼.
    func testHSVColorRandomProducesVariedColors() {
        let def = ParticleSystemDef(
            emitters: [.box(origin: Vec3(x: 0, y: 0, z: 0), distanceMax: Vec3(x: 0, y: 0, z: 0), rate: 1000, burst: 0)],
            initializers: [.lifetimeRandom(min: 100, max: 100),
                           .hsvColorRandom(hueMin: 0.49, hueMax: 0.93, satMin: 1, satMax: 1, valMin: 1, valMax: 1)],
            operators: [], renderer: .sprite, maxCount: 64, startTime: 0, material: nil)
        var sim = ParticleSimulator(def: def, seed: 99)
        let ps = sim.step(0.1)
        XCTAssertGreaterThan(ps.count, 4)
        let distinctR = Set(ps.map { ($0.color.x * 1000).rounded() }).count
        XCTAssertEqual(distinctR, 1, "huesteps 부재 → 실물은 hue 를 huemin 으로 고정한다(0x14023b78d)")
        for p in ps {
            XCTAssertFalse(p.color.x.isNaN); XCTAssertFalse(p.color.y.isNaN); XCTAssertFalse(p.color.z.isNaN)
            XCTAssertGreaterThanOrEqual(p.color.x, 0); XCTAssertLessThanOrEqual(p.color.x, 1)
        }

        // `huesteps` 를 적으면 그때 비로소 갈린다 — 그리고 **이산**이다(계단 수 이하).
        let stepped = ParticleSystemDef(
            emitters: [.box(origin: Vec3(x: 0, y: 0, z: 0), distanceMax: Vec3(x: 0, y: 0, z: 0), rate: 1000, burst: 0)],
            initializers: [.lifetimeRandom(min: 100, max: 100),
                           .hsvColorRandom(hueMin: 0, hueMax: 1, satMin: 1, satMax: 1,
                                           valMin: 1, valMax: 1, hueSteps: 6)],
            operators: [], renderer: .sprite, maxCount: 64, startTime: 0, material: nil)
        var s2 = ParticleSimulator(def: stepped, seed: 99)
        let qs = s2.step(0.1)
        let distinctQ = Set(qs.map { "\(($0.color.x * 1000).rounded())/\(($0.color.y * 1000).rounded())" }).count
        XCTAssertGreaterThan(distinctQ, 1, "huesteps=6 이면 색이 갈려야 한다")
        XCTAssertLessThanOrEqual(distinctQ, 6, "이산 계단이라 6색을 넘을 수 없다")
    }

    /// hue 범위가 비유한을 낳을 수 있는 극단값(Float.greatestFiniteMagnitude)이어도 Int(hh) 트랩
    /// (NaN/Inf 는 Swift 에서 크래시) 없이 무채색 폴백해야 한다 — "오역보다 폴백" 가드 증명.
    func testHSVColorRandomExtremeHueRangeDoesNotCrash() {
        let def = ParticleSystemDef(
            emitters: [.box(origin: Vec3(x: 0, y: 0, z: 0), distanceMax: Vec3(x: 0, y: 0, z: 0), rate: 1000, burst: 0)],
            initializers: [.lifetimeRandom(min: 100, max: 100),
                           .hsvColorRandom(hueMin: -Float.greatestFiniteMagnitude, hueMax: Float.greatestFiniteMagnitude,
                                          satMin: 1, satMax: 1, valMin: 1, valMax: 1)],
            operators: [], renderer: .sprite, maxCount: 8, startTime: 0, material: nil)
        var sim = ParticleSimulator(def: def, seed: 11)
        let ps = sim.step(0.1)
        XCTAssertGreaterThan(ps.count, 0)
        for p in ps {
            XCTAssertFalse(p.color.x.isNaN); XCTAssertFalse(p.color.y.isNaN); XCTAssertFalse(p.color.z.isNaN)
        }
    }

    // MARK: - oscillatealpha (F184/F189/F190)

    /// WE 는 공용 파티클 난수 r을 주파수·위상뿐 아니라 alpha/size 진폭에도 사용한다.
    /// θ=0이면 factor = scaleMin + r·(scaleMax-scaleMin)·0.5 이다.
    func testOscillateAlphaAndSizeScaleAmplitudeBySharedRandom() {
        let def = ParticleSystemDef(
            emitters: [.box(origin: Vec3(x: 0, y: 0, z: 0), distanceMax: Vec3(x: 0, y: 0, z: 0),
                            rate: 1000, burst: 0)],
            initializers: [.lifetimeRandom(min: 20, max: 20),
                           .sizeRandom(min: 5, max: 5),
                           .alphaRandom(min: 1, max: 1, exponent: 1)],
            operators: [
                .oscillateAlpha(frequencyMin: 0, frequencyMax: 0,
                                scaleMin: 0.2, scaleMax: 0.8, phaseMin: 0, phaseMax: 0),
                .oscillateSize(frequencyMin: 0, frequencyMax: 0,
                               scaleMin: 0.5, scaleMax: 1.5, phaseMin: 0, phaseMax: 0),
            ],
            renderer: .sprite, maxCount: 1, startTime: 0, material: nil)
        var sim = ParticleSimulator(def: def, seed: 23)

        let p = sim.step(0.01)[0]
        XCTAssertEqual(p.alpha, 0.2 + p.sharedRandom * 0.3, accuracy: 1e-6)
        XCTAssertEqual(p.size, 5 * (0.5 + p.sharedRandom * 0.5), accuracy: 1e-6)
    }

    /// 자매 oscillateSize 와 동형 — trough=scaleMin, peak=scaleMin+r·span.
    /// 구 감산식 "1-scale*osc" 대비: peak 는 항상 1 로 고정되고 trough 만 scale 로 눌렸다.
    func testOscillateAlphaLerpsBetweenScaleMinAndMax() {
        let def = ParticleSystemDef(
            emitters: [.box(origin: Vec3(x: 0, y: 0, z: 0), distanceMax: Vec3(x: 0, y: 0, z: 0), rate: 1000, burst: 0)],
            initializers: [.lifetimeRandom(min: 20, max: 20), .alphaRandom(min: 1, max: 1, exponent: 1)],
            operators: [.oscillateAlpha(frequencyMin: 1, frequencyMax: 1, scaleMin: 0.2, scaleMax: 0.9)],
            renderer: .sprite, maxCount: 1, startTime: 0, material: nil)
        var sim = ParticleSimulator(def: def, seed: 3)
        var minA: Float = 1, maxA: Float = 0
        var sharedRandom: Float = 0
        // freq 는 rad/s 다(F832 반증). f=1 이면 마루가 age=π/2≈1.57s, 골이 3π/2≈4.71s 이므로
        // 극값을 둘 다 훑으려면 6s 가 필요하다(종전 1.5s 는 마루 직전까지밖에 못 갔다).
        for _ in 0..<600 {
            let ps = sim.step(0.01)
            if let p = ps.first {
                sharedRandom = p.sharedRandom
                minA = min(minA, p.alpha); maxA = max(maxA, p.alpha)
            }
        }
        XCTAssertEqual(minA, 0.2, accuracy: 0.02, "trough 는 scaleMin")
        XCTAssertEqual(maxA, 0.2 + sharedRandom * 0.7, accuracy: 0.02,
                       "peak 는 공용 난수로 줄인 scale span")
    }

    /// F189 종단검증: 파서 기본값(scalemin 0, scalemax 1)이 시뮬까지 살아남아 0..1 전 구간을
    /// 진동해야 한다(WE 데모: frequency 만 지정해도 가시 트윙클).
    func testOscillateAlphaScaleOmittedDefaultsStillOscillate() {
        let def = ParticleSystemDef(
            emitters: [.box(origin: Vec3(x: 0, y: 0, z: 0), distanceMax: Vec3(x: 0, y: 0, z: 0), rate: 1000, burst: 0)],
            initializers: [.lifetimeRandom(min: 20, max: 20), .alphaRandom(min: 1, max: 1, exponent: 1)],
            operators: [.oscillateAlpha(frequencyMin: 1, frequencyMax: 1, scaleMin: 0, scaleMax: 1)],
            renderer: .sprite, maxCount: 1, startTime: 0, material: nil)
        var sim = ParticleSimulator(def: def, seed: 4)
        var minA: Float = 1, maxA: Float = 0
        var sharedRandom: Float = 0
        for _ in 0..<600 {   // 6s 스윕 — 마루 π/2·골 3π/2 를 모두 지난다(상기 동일)
            let ps = sim.step(0.01)
            if let p = ps.first {
                sharedRandom = p.sharedRandom
                minA = min(minA, p.alpha); maxA = max(maxA, p.alpha)
            }
        }
        XCTAssertLessThan(minA, 0.05, "0 근접까지 어두워져야")
        XCTAssertEqual(maxA, sharedRandom, accuracy: 0.02, "기본 span 0...1도 r로 줄인 peak")
    }

    /// phasemin=phasemax=0이면 파형의 위상은 같지만, 공용 난수 r이 진폭을 파티클별로 가른다.
    /// 종전엔 위상까지 rng.nextFloat()*2π로 갈라져 이 둘을 구분하지 못했다.
    func testOscillateAlphaPhaseRangeZeroSyncsParticles() {
        let def = ParticleSystemDef(
            emitters: [.box(origin: Vec3(x: 0, y: 0, z: 0), distanceMax: Vec3(x: 0, y: 0, z: 0), rate: 1000, burst: 0)],
            initializers: [.lifetimeRandom(min: 100, max: 100), .alphaRandom(min: 1, max: 1, exponent: 1)],
            operators: [.oscillateAlpha(frequencyMin: 1, frequencyMax: 1, scaleMin: 0, scaleMax: 1,
                                        phaseMin: 0, phaseMax: 0)],
            renderer: .sprite, maxCount: 40, startTime: 0, material: nil)
        var sim = ParticleSimulator(def: def, seed: 5)
        let ps = sim.step(0.2)
        XCTAssertGreaterThan(ps.count, 4, "테스트 유효성 전제(다수 스폰)")
        let osc01 = 0.5 * (1 + sin(Float(0.2)))
        for p in ps {
            XCTAssertEqual(p.alpha, p.sharedRandom * osc01, accuracy: 1e-5,
                           "동일 위상, 파티클별 r 진폭")
        }
        XCTAssertGreaterThan(Set(ps.map { ($0.alpha * 1000).rounded() }).count, 1,
                             "위상은 같아도 r 진폭은 파티클마다 달라야")
    }

    /// 명시적 phasemin/max 범위가 있으면 파티클별로 위상이 갈라져야(데스싱크).
    func testOscillateAlphaPhaseRangeDesyncsParticles() {
        let def = ParticleSystemDef(
            emitters: [.box(origin: Vec3(x: 0, y: 0, z: 0), distanceMax: Vec3(x: 0, y: 0, z: 0), rate: 1000, burst: 0)],
            initializers: [.lifetimeRandom(min: 100, max: 100), .alphaRandom(min: 1, max: 1, exponent: 1)],
            operators: [.oscillateAlpha(frequencyMin: 1, frequencyMax: 1, scaleMin: 0, scaleMax: 1,
                                        phaseMin: 0, phaseMax: 1)],
            renderer: .sprite, maxCount: 40, startTime: 0, material: nil)
        var sim = ParticleSimulator(def: def, seed: 5)
        let ps = sim.step(0.2)
        XCTAssertGreaterThan(ps.count, 4, "테스트 유효성 전제(다수 스폰)")
        let distinctAlphas = Set(ps.map { ($0.alpha * 1000).rounded() })
        XCTAssertGreaterThan(distinctAlphas.count, 1, "위상 range 가 있으면 파티클 간 alpha 가 갈라져야")
    }
}
