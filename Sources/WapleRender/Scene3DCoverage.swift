import Metal
import WapleCore

/// A render pass needs the same sample count for every pipeline and attachment, even
/// when only one surface uses alpha-to-coverage. Build all replacements before switching
/// the pass. Failure to allocate or compile any one of them leaves the single-sample path.
final class Scene3DCoverage {
    private struct Variant {
        let regular: MTLRenderPipelineState
        let covered: MTLRenderPipelineState
    }
    private var descriptors: [ObjectIdentifier: MTLRenderPipelineDescriptor] = [:]
    private var variants: [ObjectIdentifier: Variant] = [:]
    private var compilationFailed = false
    private(set) var color: MTLTexture?
    private(set) var depth: MTLTexture?
    var active: Bool { color != nil && depth != nil }
    private static let samples = 4
    private static let byteLimit = 160 * 1024 * 1024

    func makePipeline(_ descriptor: MTLRenderPipelineDescriptor, device: MTLDevice) -> MTLRenderPipelineState? {
        guard let pipeline = try? WapleProfiler.pipe({ try device.makeRenderPipelineState(descriptor: descriptor) })
        else { return nil }
        if descriptor.depthAttachmentPixelFormat == .depth32Float {
            descriptors[ObjectIdentifier(pipeline)] = descriptor
        }
        return pipeline
    }

    private func compile(_ pd: MTLRenderPipelineDescriptor, device: MTLDevice) throws -> Variant {
        let attachment = pd.colorAttachments[0]!
        let blend = attachment.isBlendingEnabled
        let mask = attachment.writeMask
        defer {
            pd.rasterSampleCount = 1
            pd.isAlphaToCoverageEnabled = false
            attachment.isBlendingEnabled = blend
            attachment.writeMask = mask
        }
        pd.rasterSampleCount = Self.samples
        let regular = try WapleProfiler.pipe { try device.makeRenderPipelineState(descriptor: pd) }
        // renderState.blend.table slot 3. Alpha controls sample coverage, never a second blend.
        pd.isAlphaToCoverageEnabled = true
        attachment.isBlendingEnabled = false
        attachment.writeMask = [.red, .green, .blue]
        let covered = try WapleProfiler.pipe { try device.makeRenderPipelineState(descriptor: pd) }
        return Variant(regular: regular, covered: covered)
    }

    func prepare(target: MTLTexture, device: MTLDevice, requested: Bool) {
        let bytesPerSample = (target.pixelFormat == .rgba16Float ? 8 : 4) + 4
        guard requested, !compilationFailed, !descriptors.isEmpty, device.supportsTextureSampleCount(Self.samples),
              target.height > 0, target.width <= Self.byteLimit / bytesPerSample / Self.samples / target.height
        else { color = nil; depth = nil; return }
        do {
            for (id, pd) in descriptors where variants[id] == nil {
                variants[id] = try compile(pd, device: device)
            }
        } catch {
            compilationFailed = true
            color = nil; depth = nil; variants.removeAll()
            WapleLog.warn("[Waple] 3D multisampling unavailable: \(error)")
            return
        }
        if let color, depth != nil, color.width == target.width, color.height == target.height,
           color.pixelFormat == target.pixelFormat { return }
        color = nil; depth = nil
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: target.pixelFormat, width: target.width,
                                                         height: target.height, mipmapped: false)
        td.textureType = .type2DMultisample
        td.sampleCount = Self.samples
        td.usage = .renderTarget
        td.storageMode = .private
        guard let newColor = device.makeTexture(descriptor: td) else { return }
        td.pixelFormat = .depth32Float
        guard let newDepth = device.makeTexture(descriptor: td) else { return }
        color = newColor; depth = newDepth
    }

    func pipeline(_ original: MTLRenderPipelineState, covered: Bool = false) -> MTLRenderPipelineState {
        guard active, let variant = variants[ObjectIdentifier(original)] else { return original }
        return covered ? variant.covered : variant.regular
    }

    func attach(to pass: MTLRenderPassDescriptor, resolvingInto target: MTLTexture, preserve: Bool) {
        guard let color, let depth else { return }
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].resolveTexture = target
        pass.colorAttachments[0].storeAction = preserve ? .storeAndMultisampleResolve : .multisampleResolve
        pass.depthAttachment.texture = depth
    }
}
