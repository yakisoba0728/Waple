import Foundation
import simd
import WapleCore

extension SceneRenderer {
    private struct RibbonPoint {
        var position: SIMD3<Float>
        var size: Float
        var color: SIMD4<Float>
        var v: Float
    }

    /// The bundled editor describes rope as a connection between particles in spawn order.
    /// Only ropetrail follows one particle's recorded positions. Both feed genericropeparticle.
    @discardableResult
    func appendParticleRibbon(_ particles: [Particle], system: GPUParticleSystem,
                              world: simd_float4x4? = nil, eye: SIMD3<Float>? = nil,
                              forward: SIMD3<Float> = SIMD3(0, 0, -1),
                              into vertices: inout [Float]) -> Bool {
        guard let first = particles.first else { return false }
        let is3D = world != nil
        let worldSpace = (system.def.flags & 1) != 0
        let options = system.def.ropeOptions ?? RopeRenderOptions()
        let uvScale = options.uvScale.isFinite && abs(options.uvScale) > 1e-6 ? 1 / options.uvScale : 1
        let scale: Float
        if let world, !worldSpace {
            let column = world.columns.0
            scale = simd_length(SIMD3(column.x, column.y, column.z))
        } else { scale = 1 }
        guard scale.isFinite, scale > 0 else { return false }

        func position(_ local: SIMD3<Float>) -> SIMD3<Float> {
            if let world {
                if worldSpace { return local }
                let point = world * SIMD4(local.x, local.y, local.z, 1)
                return SIMD3(point.x, point.y, point.z)
            }
            return SIMD3(system.origin.x + system.scale.x * local.x, system.origin.y + system.scale.y * local.y, 0)
        }
        func node(_ p: Particle, _ local: SIMD3<Float>, _ uv: Float, _ fade: Float) -> RibbonPoint {
            let width = is3D ? p.size * scale : max(0.5, p.size)
            return RibbonPoint(position: position(local), size: width * (options.fadeSize ? fade : 1),
                color: SIMD4(p.color.x, p.color.y, p.color.z, p.alpha * (options.fadeAlpha ? fade : 1)), v: uv * uvScale)
        }
        let subdivisions: Int
        var nodes: [RibbonPoint] = []
        switch system.def.renderer {
        case .rope(let subdivision):
            guard particles.count >= 2 else { return false }
            subdivisions = min(32, max(0, subdivision))
            let count = min(particles.count, 65_536)
            nodes.reserveCapacity(count)
            // ParticleSimulator appends in birth order and preserves surviving order on expiry.
            // In this mode the last particle has v=0 (genericropeparticle.vert).
            let phase = options.uvScrolling && first.age.isFinite ? first.age : 0
            for i in 0..<count {
                let fraction = Float(i) / Float(count - 1)
                nodes.append(node(particles[i], particles[i].pos, 1 - fraction + phase, 1))
            }
            if options.uvSmoothing {
                var lengths: [Float] = [0]
                for i in 1..<count {
                    lengths.append(lengths[i - 1] + simd_distance(nodes[i].position, nodes[i - 1].position))
                }
                if let total = lengths.last, total.isFinite, total > 1e-6 {
                    for i in nodes.indices { nodes[i].v = (1 - lengths[i] / total + phase) * uvScale }
                }
            }
        case .ropeTrail(let length, let subdivision):
            let history = first.history
            guard history.count > 1 else { return false }
            subdivisions = min(32, max(0, subdivision))
            let segments = min(history.count - 1, min(32, max(2, options.segments)))
            let phase = options.uvScrolling && first.age.isFinite && length.isFinite && length > 0
                ? (first.age / length).truncatingRemainder(dividingBy: 1) : 0
            for i in 0...segments {
                let t = Float(i) / Float(segments)
                let offset = t * Float(history.count - 1)
                let a = min(history.count - 2, Int(offset))
                let local = history[a] + (history[a + 1] - history[a]) * (offset - Float(a))
                let uv = options.uvScrolling ? 1 - t + phase : t
                // The trail shader's optional size/alpha envelope is sinusoidal at both ends.
                nodes.append(node(first, local, uv, max(0, sin(t * .pi))))
            }
        default: return false
        }

        let quad = system.frames.isEmpty ? nil : TexImage.sheetFrameQuadUV(
            system.frames[min(system.frames.count - 1, max(0, Self.framePair(for: first, system: system).current))],
            textureWidth: system.texture.width, textureHeight: system.texture.height)
        let vf = is3D ? ParticleShaders.vertexFloats3D : ParticleShaders.vertexFloats2D
        let start = vertices.count
        // Limit geometry expansion independently of the number of particles or subdivisions.
        let maxFloats = 16 * 1024 * 1024
        func push(_ p: SIMD3<Float>, _ right: Bool, _ v: Float, _ color: SIMD4<Float>) {
            var uv = SIMD2<Float>(right ? 1 : 0, v)
            if let quad {
                let a = quad.corner(right ? 1 : 0), b = quad.corner(right ? 2 : 3)
                let f = (0...1).contains(v) ? v : v - floor(v)
                uv = SIMD2(a.0, a.1) + (SIMD2(b.0, b.1) - SIMD2(a.0, a.1)) * f
            }
            if is3D { vertices.append(contentsOf: [p.x, p.y, p.z]) }
            else {
                let clip = sceneToNDC(p.x, p.y)
                vertices.append(contentsOf: [clip.x, clip.y])
            }
            // The bundled rope shader has no spritesheet crossfade variant.
            vertices.append(contentsOf: [uv.x, uv.y, color.x, color.y, color.z, color.w, uv.x, uv.y, 0, 0])
        }
        func side(_ tangent: SIMD3<Float>, facing: SIMD3<Float>, width: Float,
                  fallback: SIMD3<Float>) -> SIMD3<Float> {
            var axis = simd_cross(facing, tangent)
            if simd_length_squared(axis) < 1e-10 { axis = simd_cross(forward, fallback) }
            let n = simd_length(axis)
            return n > 1e-6 && n.isFinite ? axis * (width / n) : .zero
        }
        for i in 0..<(nodes.count - 1) {
            let a = nodes[i], b = nodes[i + 1]
            let delta = b.position - a.position
            let distance = simd_length_squared(delta)
            guard distance.isFinite, distance > 1e-12, a.size.isFinite, b.size.isFinite else { continue }
            let facing = eye.map { (a.position + b.position) * 0.5 - $0 } ?? forward
            let ta = b.position - nodes[max(0, i - 1)].position
            let tb = nodes[min(nodes.count - 1, i + 2)].position - a.position
            let ra = side(ta, facing: facing, width: a.size, fallback: delta)
            let rb = side(tb, facing: facing, width: b.size, fallback: delta)
            // genericropeparticle.geom uses +/-size, tangents scaled by 0.15, and a smoothstep
            // parameter for its cubic subdivision. Color, width and UV interpolate at that parameter.
            let cp1 = a.position + ta * 0.15
            let cp2 = b.position - tb * 0.15
            var previous = a, previousRight = ra
            for part in 1...(subdivisions + 1) {
                if vertices.count > maxFloats - 6 * vf { return true }
                let t = Float(part) / Float(subdivisions + 1)
                let s = t * t * (3 - 2 * t)
                let one = 1 - s
                let left = a.position * (one * one * one) + cp1 * (3 * s * one * one)
                let right = cp2 * (3 * one * s * s) + b.position * (s * s * s)
                var next = b
                next.position = left + right
                next.color = a.color * one + b.color * s
                next.v = a.v * one + b.v * s
                let offset = ra * one + rb * s
                push(previous.position - previousRight, false, previous.v, previous.color)
                push(previous.position + previousRight, true, previous.v, previous.color)
                push(next.position + offset, true, next.v, next.color)
                push(previous.position - previousRight, false, previous.v, previous.color)
                push(next.position + offset, true, next.v, next.color)
                push(next.position - offset, false, next.v, next.color)
                previous = next; previousRight = offset
            }
        }
        return vertices.count > start
    }
}
