import Foundation
import Metal
import simd
import WapleCore

/// SceneScript IModelData. A layer references a model, so a single update affects every instance.
/// The descriptor owns the original packing for replaceData and immutable GPU buffers for each
/// committed revision. Metal retains old buffers until draws already in flight have completed.
extension SceneRenderer {
    struct RuntimeGeometry {
        struct Layout {
            let fields: [String]
            let stride: Int
            let normal, tangent, uv, color: Int?

            init?(_ fields: [String]) {
                let order = ["position", "normal", "tangentSigned", "uv", "color"]
                let widths = [3, 3, 4, 2, 4]
                guard fields.first == "position", fields.count <= order.count else { return nil }
                var offsets: [String: Int] = [:]
                var last = -1, count = 0
                for name in fields {
                    guard let index = order.firstIndex(of: name), index > last else { return nil }
                    offsets[name] = count
                    last = index
                    count += widths[index]
                }
                self.fields = fields
                stride = count
                normal = offsets["normal"]
                tangent = offsets["tangentSigned"]
                uv = offsets["uv"]
                color = offsets["color"]
            }
        }

        struct Vertices {
            let layout: Layout
            let source: [Float]
            let buffer: MTLBuffer
            let lower: SIMD3<Float>
            let upper: SIMD3<Float>
            var count: Int { source.count / layout.stride }
            // mv_main consumes position, normal, tangent, UV0/1, then the procedural RGBA attribute.
            static let stride = 18

            init?(_ values: [Float], layout: Layout, device: MTLDevice) {
                guard values.count <= 1_048_576, values.count % layout.stride == 0,
                      values.count / layout.stride >= 3, values.allSatisfy(\.isFinite) else { return nil }
                var packed = [Float]()
                packed.reserveCapacity(values.count / layout.stride * Self.stride)
                var minimum = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
                var maximum = -minimum
                for offset in Swift.stride(from: 0, to: values.count, by: layout.stride) {
                    let p = SIMD3(values[offset], values[offset + 1], values[offset + 2])
                    minimum = simd_min(minimum, p)
                    maximum = simd_max(maximum, p)
                    packed.append(contentsOf: values[offset..<offset + 3])
                    if let n = layout.normal { packed.append(contentsOf: values[offset + n..<offset + n + 3]) }
                    else { packed.append(contentsOf: [0, 0, 1]) }
                    if let t = layout.tangent { packed.append(contentsOf: values[offset + t..<offset + t + 4]) }
                    else { packed.append(contentsOf: [1, 0, 0, 1]) }
                    if let uv = layout.uv { packed.append(contentsOf: values[offset + uv..<offset + uv + 2]) }
                    else { packed.append(contentsOf: [0, 0]) }
                    packed.append(contentsOf: [0, 0])
                    if let c = layout.color { packed.append(contentsOf: values[offset + c..<offset + c + 4]) }
                    else { packed.append(contentsOf: [1, 1, 1, 1]) }
                }
                guard let buffer = device.makeBuffer(bytes: packed, length: packed.count * MemoryLayout<Float>.stride)
                else { return nil }
                self.layout = layout
                source = values
                self.buffer = buffer
                lower = minimum
                upper = maximum
            }
        }

        struct Indices {
            let buffer: MTLBuffer
            let count: Int
            let size: Int
            let maximum: Int

            init?(_ values: [NSNumber], size: Int, device: MTLDevice) {
                guard size == 2 || size == 4, !values.isEmpty, values.count <= 1_048_576,
                      values.count % 3 == 0 else { return nil }
                var indices = [UInt32]()
                indices.reserveCapacity(values.count)
                for value in values {
                    guard let index = UInt32(exactly: value.doubleValue),
                          size == 4 || index <= UInt16.max else { return nil }
                    indices.append(index)
                }
                guard let maximum = indices.max(),
                      let buffer = device.makeBuffer(bytes: indices, length: indices.count * MemoryLayout<UInt32>.stride)
                else { return nil }
                self.buffer = buffer
                self.maximum = Int(maximum)
                self.count = values.count
                self.size = size
            }
        }

        struct Material {
            let info: Mesh3DMaterialInfo?
            let texture: MTLTexture
            let normal: (texture: MTLTexture, formatCode: Float)?
            let mask: MTLTexture?
        }
        struct Shape {
            let vertices: Vertices
            let indices: Indices?
            let dynamicVertices: Bool
            let dynamicIndices: Bool
            let material: Material
            var bytes: Int {
                vertices.source.count * MemoryLayout<Float>.stride + vertices.buffer.length + (indices?.buffer.length ?? 0)
            }
        }
        struct Model {
            var shapes: [Shape] = []
            var bounds: (SIMD3<Float>, SIMD3<Float>)?
            var retired = false
            var bytes: Int { shapes.reduce(0) { $0 + $1.bytes } }
        }

        var models: [Int: Model] = [:]
        var layerModels: [Int: Int] = [:]
        var screenPipelines: [Bool: MTLRenderPipelineState] = [:]
        var bytes = 0

        mutating func releaseIfUnused(_ id: Int) {
            guard models[id]?.retired == true, !layerModels.values.contains(id) else { return }
            bytes -= models.removeValue(forKey: id)?.bytes ?? 0
        }

        mutating func removeLayer(slot: Int) {
            if let id = layerModels.removeValue(forKey: slot) { releaseIfUnused(id) }
        }
    }

    private func updatedShape(_ patch: [String: Any], previous: RuntimeGeometry.Shape?,
                              applying: Bool, package: ScenePackage, device: MTLDevice) -> RuntimeGeometry.Shape? {
        let dynamicVertices = patch["isVertexBufferDynamic"] as? Bool ?? previous?.dynamicVertices ?? false
        let dynamicIndices = patch["isIndexBufferDynamic"] as? Bool ?? previous?.dynamicIndices ?? false
        if applying {
            guard let previous, patch["vertexFormat"] == nil, patch["material"] == nil,
                  patch["isVertexBufferDynamic"] == nil, patch["isIndexBufferDynamic"] == nil,
                  patch["vertexBuffer"] == nil || previous.dynamicVertices,
                  patch["indexBuffer"] == nil || previous.dynamicIndices else { return nil }
        }
        let vertices: RuntimeGeometry.Vertices
        if let previous, patch["vertexBuffer"] == nil, patch["vertexFormat"] == nil {
            vertices = previous.vertices
        } else {
            guard let fields = patch["vertexFormat"] as? [String] ?? previous?.vertices.layout.fields,
                  let layout = RuntimeGeometry.Layout(fields) else { return nil }
            let values: [Float]
            if let numbers = patch["vertexBuffer"] as? [NSNumber], numbers.count <= 1_048_576 {
                values = numbers.map(\.floatValue)
            } else if let previous, patch["vertexBuffer"] == nil {
                values = previous.vertices.source
            } else { return nil }
            guard !applying || previous?.vertices.source.count == values.count,
                  let updated = RuntimeGeometry.Vertices(values, layout: layout, device: device) else { return nil }
            vertices = updated
        }
        var indices = previous?.indices
        if let raw = patch["indexBuffer"] {
            if raw is NSNull, !applying { indices = nil }
            else {
                guard let values = raw as? [NSNumber], let size = patch["indexSize"] as? Int,
                      !applying || (indices?.size == size && indices?.count == values.count),
                      let updated = RuntimeGeometry.Indices(values, size: size, device: device) else { return nil }
                indices = updated
            }
        }
        guard indices.map({ $0.maximum < vertices.count }) ?? (vertices.count % 3 == 0) else { return nil }
        let material: RuntimeGeometry.Material
        if let raw = patch["material"] {
            guard let asset = (raw as? [String: Any])?["__wapleAsset"] as? String,
                  let path = WallpaperPathSecurity.normalizedRelativePath(asset),
                  let data = quietAssetData(path, package: package), AssetJSON.dictionary(data) != nil,
                  let info = loadMesh3DMaterial(path, package: package, device: device) else { return nil }
            let normal = resolveNormalMapFormat(info.normalTextureName, package: package, device: device)
            let mask = info.maskTextureName.flatMap { resolveTexture($0, package: package, device: device) }
            material = .init(info: info, texture: info.texture, normal: normal, mask: mask)
        } else if let previous { material = previous.material }
        else {
            guard let white = makeTexture(Data([255, 255, 255, 255]), 1, 1, device) else { return nil }
            material = .init(info: nil, texture: white, normal: nil, mask: nil)
        }
        return RuntimeGeometry.Shape(vertices: vertices, indices: indices, dynamicVertices: dynamicVertices,
                                     dynamicIndices: dynamicIndices, material: material)
    }

    func applyRuntimeGeometry(_ command: SceneScriptRuntimeCommand) -> Bool {
        guard let action = command.arguments["action"] as? String, let id = command.arguments["geometryID"] as? Int,
              id > 0, let device, let package = runtimePackage else { return false }
        let previous = runtimeGeometry.models[id]
        guard previous?.retired != true else { return false }
        if action == "destroy" {
            guard previous != nil else { return false }
            runtimeGeometry.models[id]?.retired = true
            runtimeGeometry.releaseIfUnused(id)
            return true
        }
        var model = previous ?? RuntimeGeometry.Model()
        let source: [String: Any]
        if action == "create" {
            guard previous == nil, runtimeGeometry.models.count < 4096,
                  let configuration = command.arguments["configuration"] as? [String: Any] else { return false }
            source = configuration
            func vector(_ key: String) -> SIMD3<Float>? {
                guard let values = configuration[key] as? [NSNumber], values.count == 3 else { return nil }
                let v = values.map(\.floatValue)
                return v.allSatisfy(\.isFinite) ? SIMD3(v[0], v[1], v[2]) : nil
            }
            if let lo = vector("boundingBoxMins"), let hi = vector("boundingBoxMaxs") {
                model.bounds = (simd_min(lo, hi), simd_max(lo, hi))
            }
        } else {
            guard previous != nil, action == "apply" || action == "replace" else { return false }
            source = command.arguments
        }
        guard let patches = source["shapes"] as? [Any], (1...256).contains(patches.count) else { return false }
        var shapes: [RuntimeGeometry.Shape] = []
        var bytes = runtimeGeometry.bytes - model.bytes
        for i in 0..<max(patches.count, model.shapes.count) {
            let old = model.shapes.indices.contains(i) ? model.shapes[i] : nil
            if patches.indices.contains(i) {
                if patches[i] is NSNull, old != nil, action == "replace" { continue }
                guard let patch = patches[i] as? [String: Any],
                      let next = updatedShape(patch, previous: old, applying: action == "apply",
                                              package: package, device: device) else { return false }
                shapes.append(next)
                bytes += next.bytes
            } else if let old {
                shapes.append(old)
                bytes += old.bytes
            }
            guard bytes <= 64 * 1024 * 1024 else { return false }
        }
        model.shapes = shapes
        runtimeGeometry.models[id] = model
        runtimeGeometry.bytes = bytes
        return true
    }
}

extension SceneRenderer {
    private func runtimeScreenPipeline(additive: Bool, device: MTLDevice) -> MTLRenderPipelineState? {
        if let cached = runtimeGeometry.screenPipelines[additive] { return cached }
        guard let library = try? WapleProfiler.compile(Mesh3DShaders.source, {
            try device.makeLibrary(source: Mesh3DShaders.source, options: nil)
        }) else { return nil }
        let pipeline = mesh3DPipeline(lib: library, vertex: "mv_main", additive: additive,
                                      device: device, screenSpace: true)
        runtimeGeometry.screenPipelines[additive] = pipeline
        return pipeline
    }

    /// SceneScript positions in 2D are pixels in the same y-up canvas as image and particle layers.
    func runtimeCanvasProjection(_ aspect: SIMD2<Float>) -> simd_float4x4 {
        simd_float4x4(columns: (SIMD4(2 * aspect.x / max(projW, 1), 0, 0, 0),
                               SIMD4(0, 2 * aspect.y / max(projH, 1), 0, 0),
                               SIMD4(0, 0, 0, 0), SIMD4(-aspect.x, -aspect.y, 0.5, 1)))
    }

    func encodeRuntimeGeometry(slot: Int, projection: simd_float4x4, aspect: SIMD2<Float>,
                               into encoder: MTLRenderCommandEncoder, device: MTLDevice) {
        let zero = Vec2(x: 0, y: 0)
        pendingInteractionGeometry[slot] = PresentedInteractionGeometry(scope: .unhittable,
            parallaxOrigin: zero, parallaxDepth: zero)
        guard let id = runtimeGeometry.layerModels[slot], let model = runtimeGeometry.models[id],
              !model.shapes.isEmpty,
              let numbers = sceneScript?.context.evaluateScript("__wapleGeometryState(\(slot))")?.toArray() as? [NSNumber],
              numbers.count == 20 else { return }
        let floats = numbers.map(\.floatValue)
        guard floats.allSatisfy(\.isFinite), floats[19] > 0 else { return }
        func vector(_ n: Int) -> SIMD4<Float> { SIMD4(floats[n], floats[n + 1], floats[n + 2], floats[n + 3]) }
        let transform = simd_float4x4(columns: (vector(0), vector(4), vector(8), vector(12)))
        let mvp = projection * transform
        let normal = Scene3DMath.normalMatrix4x4(transform)
        let tint = vector(16)
        let bounds = model.bounds ?? model.shapes.reduce((model.shapes[0].vertices.lower, model.shapes[0].vertices.upper)) {
            (simd_min($0.0, $1.vertices.lower), simd_max($0.1, $1.vertices.upper))
        }
        let (lo, hi) = bounds
        let z = (lo.z + hi.z) * 0.5
        if let quad = Self.projectedBillboardHitQuad(tl: SIMD3(lo.x, hi.y, z), tr: SIMD3(hi.x, hi.y, z),
                br: SIMD3(hi.x, lo.y, z), bl: SIMD3(lo.x, lo.y, z), viewProj: mvp,
                projW: projW, projH: projH, interactionScale: aspect) {
            pendingInteractionGeometry[slot]?.scope = .object(quad)
        }
        for shape in model.shapes {
            let material = shape.material
            let info = material.info
            let additive = info?.additive == true
            let hasNormal = is3D && (material.normal != nil || material.mask != nil)
            let pipeline: MTLRenderPipelineState?
            if hasNormal { pipeline = additive ? meshPipelineNormalAdditive : meshPipelineNormal }
            else if is3D { pipeline = additive ? meshPipelineAdditive : meshPipelineOver }
            else { pipeline = runtimeScreenPipeline(additive: additive, device: device) }
            guard let pipeline else { continue }
            let specular = info?.specularTint ?? SIMD3<Float>(repeating: 1)
            let fog: Float = is3D && scene3DFog.enabled && info?.foggy != false ? (additive ? 2 : 1) : 0
            let lighting = info?.unlit == false && shape.vertices.layout.normal != nil
            var u = MeshUniform(mvp: mvp, model: transform, normalMatrix: normal,
                tint: tint * (info?.tint ?? SIMD4(repeating: 1)),
                material: SIMD4(info?.roughness ?? 0.7, info?.metallic ?? 0, info?.alphaCutoff ?? 0, lighting ? 1 : 0),
                specularTint: SIMD4(specular.x, specular.y, specular.z, fog),
                rim: SIMD4(info?.rimAmount ?? 2, info?.rimExponent ?? 4,
                           info?.rimLighting == true ? 1 : 0, info?.shadingGradient == true ? 1 : 0),
                extra: SIMD4(sceneIsHDR ? (info?.brightness ?? 1) : 1, Float(RuntimeGeometry.Vertices.stride), 0, 0))
            if is3D && coverage3D.active { u.extra.w = 1 }
            encoder.setRenderPipelineState(is3D ? coverage3D.pipeline(pipeline, covered: u.material.z > 0) : pipeline)
            if is3D {
                encoder.setDepthStencilState(meshDepthState(test: info?.depthTest ?? true,
                                                          write: info?.depthWrite ?? true, device: device))
            }
            encoder.setFrontFacing(.counterClockwise)
            encoder.setCullMode(info?.cullBack == false ? .none : .back)
            encoder.setVertexBuffer(shape.vertices.buffer, offset: 0, index: 0)
            encoder.setVertexBytes(&u, length: MemoryLayout<MeshUniform>.stride, index: 1)
            encoder.setFragmentBytes(&u, length: MemoryLayout<MeshUniform>.stride, index: 1)
            encoder.setFragmentTexture(material.texture, index: 0)
            if is3D { encoder.setFragmentTexture(info?.gradientTexture ?? material.texture, index: 2) }
            if hasNormal {
                encoder.setFragmentTexture(material.normal?.texture ?? material.texture, index: 3)
                encoder.setFragmentTexture(material.mask ?? material.texture, index: 4)
                var parameters = SIMD4<Float>(material.normal?.formatCode ?? 0, material.mask == nil ? 0 : 1,
                                              material.normal == nil ? 0 : 1, 0)
                encoder.setFragmentBytes(&parameters, length: MemoryLayout<SIMD4<Float>>.stride, index: 5)
            }
            if let indices = shape.indices {
                encoder.drawIndexedPrimitives(type: .triangle, indexCount: indices.count, indexType: .uint32,
                                              indexBuffer: indices.buffer, indexBufferOffset: 0)
            } else {
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: shape.vertices.count)
            }
        }
        encoder.setCullMode(.none)
    }
}
