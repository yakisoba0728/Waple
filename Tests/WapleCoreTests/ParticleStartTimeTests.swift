import XCTest
import simd
@testable import WapleCore

final class ParticleStartTimeTests: XCTestCase {
    private func definition(start: Float, rate: Float = 30, burst: Int = 0,
                            delay: Float = 0, duration: Float = 0, maxCount: Int = 100,
                            renderer: RendererKind = .sprite) -> ParticleSystemDef {
        let zero = Vec3(x: 0, y: 0, z: 0)
        let speed = Vec3(x: 3, y: 0, z: 0)
        var def = ParticleSystemDef(
            emitters: [.box(origin: zero, distanceMax: zero, rate: rate, burst: burst)],
            initializers: [.lifetimeRandom(min: 1000, max: 1000),
                           .velocityRandom(min: speed, max: speed), .sizeRandom(min: 5, max: 15)],
            operators: [.movement(gravity: zero, drag: 0)],
            renderer: renderer, maxCount: maxCount, startTime: start, material: nil)
        def.emitterWindow = [.init(duration: duration, delay: delay)]
        return def
    }

    func testStartTimeAdvancesTheWholeSimulationOnceBeforeTheFirstSnapshot() throws {
        var warm = ParticleSimulator(def: definition(start: 1), seed: 42)
        var replay = ParticleSimulator(def: definition(start: 0), seed: 42)
        for _ in 0..<20 { _ = replay.step(0.05) }
        let initial = warm.step(0)
        XCTAssertEqual(initial.count, 30)
        XCTAssertEqual(try XCTUnwrap(initial.first).pos.x, 3, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(initial.last).age, 0.05, accuracy: 0.0001)
        XCTAssertEqual(warm.step(0).map(\.pos), replay.step(0).map(\.pos))
        let continued = warm.step(0.1), expected = replay.step(0.1)
        XCTAssertEqual(continued.map(\.size), expected.map(\.size))
        XCTAssertEqual(continued.map(\.age), expected.map(\.age))

        var firstLive = ParticleSimulator(def: definition(start: 1), seed: 42)
        XCTAssertEqual(firstLive.step(0.1).map(\.pos), expected.map(\.pos))
        firstLive.stop()
        XCTAssertTrue(firstLive.step(0).isEmpty)
        firstLive.play()
        XCTAssertEqual(firstLive.step(0).map(\.size), initial.map(\.size))
    }

    func testPreSimulationHonorsTheEmitterDelayDurationAndManualBirthTime() throws {
        var sim = ParticleSimulator(def: definition(start: 1, delay: 0.2, duration: 0.3), seed: 19)
        var ref = ParticleSimulator(def: definition(start: 0, delay: 0.2, duration: 0.3), seed: 19)
        for _ in 0..<20 { _ = ref.step(0.05) }
        XCTAssertGreaterThan(ref.liveCount, 0)
        XCTAssertEqual(sim.step(0).map(\.age), ref.step(0).map(\.age))
        XCTAssertEqual(sim.step(5).count, ref.liveCount)
        var manual = ParticleSimulator(def: definition(start: 50, rate: 0), seed: 12)
        XCTAssertEqual(manual.emitParticles(1), 1)
        XCTAssertEqual(try XCTUnwrap(manual.step(0).first).age, 0)
        XCTAssertEqual(try XCTUnwrap(manual.step(0.125).first).age, 0.125)
    }

    func testSceneSpawnSizeIsAppliedBeforeInitializersAndSurvivesRestartAndChildCreation() throws {
        let base = definition(start: 0, rate: 0, burst: 1)
        let child = ParticleSystemDef(emitters: base.emitters, initializers: [], operators: [],
                                      renderer: .sprite, maxCount: 1, startTime: 0, material: nil)
        let link = ChildLink(def: child, trigger: .always, maxInstances: 1, probability: 1,
                             origin: Vec3(x: 0, y: 0, z: 0))
        let parent = ParticleSystemDef(emitters: base.emitters,
            initializers: [.sizeRandom(min: 8, max: 8), .sizeRandom(min: 3, max: 3)],
            operators: [], renderer: .sprite, maxCount: 1, startTime: 0.1, material: nil, children: [link])
        var scene = ParticleSimulator(scene: parent, seed: 12)
        for _ in 0..<2 {
            XCTAssertEqual(try XCTUnwrap(scene.step(0).first).initialSize, 12)
            XCTAssertEqual(try XCTUnwrap(scene.childDisplay(0).first).size, 0.5)
            scene.stop()
            scene.play()
        }
        var standalone = ParticleSimulator(def: child, seed: 12)
        XCTAssertEqual(try XCTUnwrap(standalone.step(0).first).size, 1)
    }

    func testPreSimulationHandlesFractionalAndUntrustedTimesWithBoundedWork() throws {
        for start: Float in [-1, .nan, .infinity, 0.0125, .greatestFiniteMagnitude] {
            var sim = ParticleSimulator(def: definition(start: start, rate: 0, burst: 1), seed: 654)
            let p = try XCTUnwrap(sim.step(0).first)
            let expected: Float = start.isFinite && start > 0 ? min(600, max(0.05, start)) : 0
            XCTAssertEqual(p.age, expected, accuracy: expected > 1 ? 0.1 : 0.00001)
            XCTAssertEqual(sim.step(0).first?.age, p.age)
        }
    }

    func testPreSimulationUsesCapacityDependentTicksAndRestartsTrailAtTheCurrentPosition() throws {
        for (limit, age) in [(499, Float(0.15)), (500, Float(0.2))] {
            let def = definition(start: 0.11, rate: 0, burst: 1, maxCount: limit,
                                 renderer: .ropeTrail(length: 1, subdivision: 0))
            var sim = ParticleSimulator(def: def, seed: 1)
            let p = try XCTUnwrap(sim.step(0).first)
            XCTAssertEqual(p.age, age, accuracy: 0.0001)
            XCTAssertEqual(p.pos.x, 3 * age, accuracy: 0.0001)
            XCTAssertEqual(p.history, [p.pos])
            let next = try XCTUnwrap(sim.step(0.05).first)
            XCTAssertEqual(next.history, [p.pos, next.pos])
        }
    }

    func testPreSimulationBudgetIncludesTheCapacityOfDescendantSystems() throws {
        let child = definition(start: 0, rate: 0, burst: 1, maxCount: 65_536)
        // At full capacity one warm-up tick alone would exceed the budget. A
        // regular initial burst must still run and produce both generations.
        for count in [65_536, Int.max] {
            let link = ChildLink(def: child, trigger: .follow, maxInstances: count, probability: 1,
                                 origin: Vec3(x: 0, y: 0, z: 0))
            let parent = ParticleSystemDef(emitters: child.emitters, initializers: child.initializers,
                operators: [], renderer: .sprite, maxCount: 65_536, startTime: 1, material: nil, children: [link])
            var sim = ParticleSimulator(scene: parent, seed: 12)
            XCTAssertEqual(try XCTUnwrap(sim.step(0).first).age, 0)
            XCTAssertEqual(try XCTUnwrap(sim.childDisplay(0).first).age, 0)
        }
    }

    private func emitted(_ directions: String, min: Float = 0, cone: Float = 0) -> [Particle] {
        let data: [String: Any] = [
            "emitter": [["name": "sphererandom", "origin": "4 5 6", "directions": directions,
                         "instantaneous": 32, "rate": 0, "distancemin": Double(min), "distancemax": 10,
                         "speedmin": 1, "speedmax": 1, "cone": Double(cone)]],
            "initializer": [["name": "lifetimerandom", "min": 1, "max": 1]],
            "maxcount": 32
        ]
        var simulator = ParticleSimulator(def: .parse(data, material: nil), seed: 234)
        return simulator.step(0)
    }

    func testSphericalDirectionsScaleTheEmissionEllipsoidAndKeepUnitSpeed() throws {
        let origin = SIMD3<Float>(4, 5, 6)
        let base = emitted("1 1 1"), scaled = emitted("1.8 0.2 1")
        XCTAssertEqual(scaled.count, 32)
        XCTAssertEqual(base.count, scaled.count)
        var extent: Float = 0
        for (a, b) in zip(base, scaled) {
            let displacement = b.pos - origin
            let expected = (a.pos - origin) * SIMD3<Float>(1.8, 0.2, 1)
            XCTAssertLessThan(simd_length(displacement - expected), 0.00001)
            XCTAssertLessThan(simd_length(b.vel - simd_normalize(displacement)), 0.00001)
            extent = max(extent, abs(displacement.x))
        }
        XCTAssertGreaterThan(extent, 10)
        // The fixed minimum is measured along a unit vector. Only the span is stretched.
        for p in emitted("2 0 0", min: 10) {
            XCTAssertEqual(abs(p.pos.x - 4), 10, accuracy: 0.0001)
            XCTAssertEqual(p.pos.y, 5)
            XCTAssertEqual(p.pos.z, 6)
        }
    }

    func testSphereRadiusIsUniformByVolumeAndConeLimitsThePolarAxis() throws {
        let origin = SIMD3<Float>(4, 5, 6)
        // The first emitter uses the third random draw for enclosed volume.
        var rng = SplitMix64(seed: 234)
        _ = rng.nextFloat()
        _ = rng.nextFloat()
        let fraction = rng.nextFloat()
        let first = try XCTUnwrap(emitted("1 1 1").first)
        let normalized = simd_length(first.pos - origin) / 10
        XCTAssertEqual(normalized * normalized * normalized, fraction, accuracy: 0.00001)
        let hemisphere = emitted("1 1 1", cone: 0.5)
        XCTAssertTrue(hemisphere.allSatisfy { $0.pos.x >= origin.x - 0.00001 })
        XCTAssertTrue(hemisphere.contains { abs($0.pos.y - origin.y) > 1 })
        let narrow = try XCTUnwrap(emitted("1 1 1", min: 2, cone: 1).first)
        XCTAssertEqual(narrow.pos.x, 4 + 2 + 8 * normalized, accuracy: 0.00001)
        XCTAssertEqual(narrow.pos.y, 5, accuracy: 0.00001)
        XCTAssertEqual(narrow.pos.z, 6, accuracy: 0.00001)
    }
}
