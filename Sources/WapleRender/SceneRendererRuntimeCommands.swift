import Foundation
import Metal
import QuartzCore
import WapleCore

/// An independent sprite clock is created only after a script takes control. `join` removes it.
struct SceneRuntimeTextureAnimationState {
    var anchorTime: Float = 0
    var anchorPosition: Float = 0
    var rate: Float = 1
    var playing = true

    func position(at time: Float) -> Float {
        anchorPosition + (playing ? (time - anchorTime) * rate : 0)
    }

    mutating func anchor(at time: Float) { anchorPosition = position(at: time); anchorTime = time }
}

extension SceneRenderer {
    func prepareSceneScriptRuntime(package: ScenePackage, sceneFileName: String?, document: SceneDocument) {
        guard let sceneScript else { return }
        sceneScript.installModules(package: package)
        let source = SceneDocument.sourceJSON(package: package, sceneFileName: sceneFileName)
        let objects = source?["objects"] as? [[String: Any]] ?? []
        var configurations: [[String: Any]] = []
        for (index, layer) in document.layers.enumerated() where objects.indices.contains(layer.order) {
            configurations.append(["slot": index, "configuration": objects[layer.order]])
        }
        for (index, text) in document.texts.enumerated() where objects.indices.contains(text.order) {
            configurations.append(["slot": document.layers.count + index, "configuration": objects[text.order]])
        }
        for (index, particle) in document.particles.enumerated() where objects.indices.contains(particle.order) {
            configurations.append(["slot": document.layers.count + document.texts.count + index,
                                   "configuration": objects[particle.order]])
        }
        if let json = SceneScriptRuntime.json(configurations) {
            sceneScript.context.evaluateScript("__wapleSetInitialConfigurations(\(json));")
        }
        var settings: [String: Any] = ["clearenabled": document.clearEnabled,
            "clearcolor": ["x": document.clearColor.x, "y": document.clearColor.y, "z": document.clearColor.z],
            "zoom": document.zoom, "bloom": document.bloom,
            "bloomstrength": document.hdr ? document.bloomHDRStrength : document.bloomStrength,
            "bloomthreshold": document.hdr ? document.bloomHDRThreshold : document.bloomThreshold,
            "ambientcolor": [document.ambientColor.x, document.ambientColor.y, document.ambientColor.z],
            "skylightcolor": [document.skylightColor.x, document.skylightColor.y, document.skylightColor.z],
            "camerafade": document.cameraFade, "camerashake": document.cameraShake,
            "camerashakespeed": document.cameraShakeSpeed, "camerashakeamplitude": document.cameraShakeAmplitude,
            "camerashakeroughness": document.cameraShakeRoughness,
            "cameraparallax": document.parallaxEnabled, "cameraparallaxamount": document.parallaxAmount,
            "cameraparallaxdelay": document.parallaxDelay,
            "cameraparallaxmouseinfluence": document.parallaxMouseInfluence]
        if let camera = document.sceneCamera {
            settings["fov"] = camera.fov
            settings["nearz"] = camera.nearZ
            settings["farz"] = camera.farZ
            settings["camera"] = ["eye": [camera.eye.x, camera.eye.y, camera.eye.z],
                "center": [camera.center.x, camera.center.y, camera.center.z],
                "up": [camera.up.x, camera.up.y, camera.up.z]]
        }
        if let json = SceneScriptRuntime.json(settings) { sceneScript.context.evaluateScript("__wapleConfigureScene(\(json));") }
    }

    func resizeSceneScripts(width: Float, height: Float) {
        sceneScript?.setScreenResolution(width: width, height: height)
        let event = "new Vec2(\(TextScriptEngine.jsNumber(width)),\(TextScriptEngine.jsNumber(height)))"
        for engine in eventEngines where engine.hookNames.contains("resizeScreen") { engine.callHook("resizeScreen", eventJS: event) }
    }

    func destroySceneScripts() {
        for engine in eventEngines where engine.hookNames.contains("destroy") { engine.callHook("destroy") }
    }

    public func applyScriptGeneralSettings(language: String) {
        guard let json = SceneScriptRuntime.json(["language": language]) else { return }
        for engine in eventEngines where engine.hookNames.contains("applyGeneralSettings") {
            engine.callHook("applyGeneralSettings", eventJS: json)
        }
    }

    public func setScriptUserShortcutHandler(names: Set<String>, handler: @escaping (String) -> Void) {
        runtimeBoundUserShortcutNames = names
        runtimeUserShortcutHandler = handler
        sceneScript?.installBoundUserShortcuts(names)
        sceneScript?.onOpenUserShortcut = handler
    }

    func consumeSceneRuntimeCommands() {
        guard let sceneScript else { return }
        let time = Float(sceneScript.context.evaluateScript("engine.runtime")?.toDouble() ?? 0)
        let commands = sceneScript.drainRuntimeCommands()
        // A script can create and dispose an object before the next draw. At consumption time
        // that slot may already belong to a different object. Do not run the retired script's
        // init hook against its successor or allocate intermediate GPU resources.
        var pending: [Int: [Int]] = [:]
        var cancelled = Set<Int>()
        for (index, command) in commands.enumerated() {
            if command.operation == .create { pending[command.slot] = [index] }
            else { pending[command.slot]?.append(index) }
            if command.operation == .destroy, let indices = pending.removeValue(forKey: command.slot) {
                cancelled.formUnion(indices)
            }
        }
        for (index, command) in commands.enumerated() where !cancelled.contains(index) {
            if apply3DRuntimeCommand(command) { runtimeScriptCommandsApplied += 1; continue }
            let applied: Bool
            switch command.operation {
            case .geometry: applied = applyRuntimeGeometry(command)
            case .create: applied = createRuntimeLayer(command)
            case .setProperty, .reparent:
                // Transform setters update the JS world matrix immediately. The draw reads that matrix.
                applied = runtimeGeometry.layerModels[command.slot] != nil
            case .destroy: applied = destroyRuntimeLayer(slot: command.slot)
            case .sort: applied = sortRuntimeLayer(command)
            case .textureAnimation: applied = applyRuntimeTextureAnimation(command, time: time)
            case .video:
                if let video = layers.first(where: { $0.uid == command.slot })?.video,
                   let action = command.arguments["action"] as? String {
                    applied = video.applyRuntime(action: action, value: command.arguments["value"])
                } else { applied = false }
            case .particle: applied = applyRuntimeParticle(command)
            case .camera: applied = applyRuntimeCamera(command)
            case .scene: applied = applyRuntimeScene(command)
            default: applied = false
            }
            if applied { runtimeScriptCommandsApplied += 1 }
            else {
                let key = command.operation.rawValue + ":" + String(describing: command.arguments["action"] ?? "")
                if runtimeCommandWarnings.count < 64, runtimeCommandWarnings.insert(key).inserted {
                    WapleLog.warn("[Waple] SceneScript command has no compatible target: " + key)
                }
            }
        }
    }

    func publishSceneRuntimeSnapshots(time: Float) {
        let snapshots = layers.compactMap { layer -> SceneScriptRuntimeLayerSnapshot? in
            var values: [String: Any] = [:]
            if !layer.frames.isEmpty {
                let position = runtimeTextureAnimations[layer.uid]?.position(at: time) ?? time
                values["textureAnimation"] = [
                    "frame": TexImage.spriteFrameIndex(frames: layer.frames, time: position),
                    "frameCount": layer.frames.count,
                    "duration": runtimeSpriteDurations(layer.frames).reduce(0, +),
                    "rate": runtimeTextureAnimations[layer.uid]?.rate ?? 1,
                    "playing": runtimeTextureAnimations[layer.uid]?.playing ?? true
                ] as [String: Any]
            }
            if let video = layer.video { values["videoTexture"] = video.runtimeSnapshot(at: time) }
            return values.isEmpty ? nil : SceneScriptRuntimeLayerSnapshot(slot: layer.uid, values: values)
        }
        let particles = particleSystems.compactMap { system -> SceneScriptRuntimeLayerSnapshot? in
            guard system.childOf == nil, let slot = system.runtimeSlot else { return nil }
            return SceneScriptRuntimeLayerSnapshot(slot: slot, values: ["particle": ["playing": system.sim.isPlaying]])
        }
        sceneScript?.publishRuntimeLayers(snapshots + particles)
    }

    private func applyRuntimeParticle(_ command: SceneScriptRuntimeCommand) -> Bool {
        guard let index = particleSystems.firstIndex(where: { $0.childOf == nil && $0.runtimeSlot == command.slot }),
              let action = command.arguments["action"] as? String else { return false }
        switch action {
        case "play": particleSystems[index].sim.play()
        case "pause": particleSystems[index].sim.emissionPaused = true
        case "stop": particleSystems[index].sim.stop()
        case "emit":
            let raw = (command.arguments["count"] as? NSNumber)?.doubleValue ?? 1
            guard raw.isFinite, raw > 0,
                  let count = Int(exactly: min(raw.rounded(.towardZero), 65_536)) else { return false }
            particleSystems[index].sim.emitParticles(count)
        default: return false
        }
        scriptParticleEmissionPaused[index] = particleSystems[index].sim.emissionPaused
        return true
    }

    func runtimeSpriteFrameIndex(_ layer: GPULayer, time: Float) -> Int {
        TexImage.spriteFrameIndex(frames: layer.frames,
                                  time: runtimeTextureAnimations[layer.uid]?.position(at: time) ?? time)
    }

    private func runtimeSpriteDurations(_ frames: [TexImage.TexFrame]) -> [Float] {
        let useFallback = frames.reduce(Float(0)) { $0 + max(0, $1.time.isFinite ? $1.time : 0) } <= 0.0001
        return frames.map { useFallback ? TexImage.fallbackFrameTime : max(0.0001, $0.time.isFinite ? $0.time : 0.0001) }
    }

    private func applyRuntimeTextureAnimation(_ command: SceneScriptRuntimeCommand, time: Float) -> Bool {
        guard let layer = layers.first(where: { $0.uid == command.slot }), !layer.frames.isEmpty,
              let action = command.arguments["action"] as? String, time.isFinite else { return false }
        if action == "join" { runtimeTextureAnimations.removeValue(forKey: command.slot); return true }
        var state = runtimeTextureAnimations[command.slot]
            ?? SceneRuntimeTextureAnimationState(anchorTime: time, anchorPosition: time)
        state.anchor(at: time)
        switch action {
        case "play": state.playing = true
        case "pause": state.playing = false
        case "stop": state.playing = false; state.anchorPosition = 0
        case "setRate":
            guard let value = command.arguments["value"] as? NSNumber, value.floatValue.isFinite else { return false }
            state.rate = value.floatValue
        case "setFrame":
            guard let value = command.arguments["value"] as? NSNumber, value.doubleValue.isFinite else { return false }
            let bounded = max(0, min(Double(layer.frames.count - 1), value.doubleValue))
            guard let frame = safeInt(bounded) else { return false }
            let durations = runtimeSpriteDurations(layer.frames)
            state.anchorPosition = durations.prefix(frame).reduce(0, +)
        default: return false
        }
        runtimeTextureAnimations[command.slot] = state
        return true
    }

    private func runtimeDrawItem(slot: Int) -> DrawItem? {
        if let index = particleSystems.firstIndex(where: { $0.runtimeSlot == slot && $0.childOf == nil }) {
            return DrawItem(kind: .particle, idx: index)
        }
        if runtimeGeometry.layerModels[slot] != nil { return DrawItem(kind: .geometry, idx: slot) }
        if let index = layers.firstIndex(where: { $0.uid == slot }) { return DrawItem(kind: .layer, idx: index) }
        if let index = textLayers.firstIndex(where: { sceneScriptImageLayerCount + $0.uid == slot }) {
            return DrawItem(kind: .text, idx: index)
        }
        return nil
    }

    private func attachRuntimeHooks(slot: Int) {
        let zero = Vec2(x: 0, y: 0)
        for owner in pointerEngineOwners where owner.descriptorIndex == slot {
            pointerTargets.append(PointerTarget(engine: owner.engine, descriptorIndex: slot,
                scope: .unhittable, parallaxOrigin: zero, parallaxDepth: zero))
        }
        for owner in hoverEngineOwners where owner.descriptorIndex == slot {
            hoverTargets.append(HoverTarget(engine: owner.engine, descriptorIndex: slot,
                scope: .unhittable, parallaxOrigin: zero, parallaxDepth: zero, inside: false))
        }
        hasCursorMoveHook = eventEngines.contains { $0.hookNames.contains("cursorMove") }
    }

    private func detachRuntimeHooks(slot: Int) {
        runtimeLayerSlots.remove(slot)
        for engine in eventEngines where engine.descriptorIndex == slot && engine.hookNames.contains("destroy") {
            engine.callHook("destroy")
        }
        eventEngines.removeAll { $0.descriptorIndex == slot }
        pointerEngineOwners.removeAll { $0.descriptorIndex == slot }
        hoverEngineOwners.removeAll { $0.descriptorIndex == slot }
        if pointerTargets.contains(where: { $0.descriptorIndex == slot }) { clickLatch.cancel() }
        pointerTargets.removeAll { $0.descriptorIndex == slot }
        hoverTargets.removeAll { $0.descriptorIndex == slot }
        animEventTargets.removeAll { target in target.engines.contains { $0.descriptorIndex == slot } }
        pendingInteractionGeometry.removeValue(forKey: slot)
        liveLayerStates.removeValue(forKey: slot)
        hasCursorMoveHook = eventEngines.contains { $0.hookNames.contains("cursorMove") }
    }

    private func destroyRuntimeLayer(slot: Int) -> Bool {
        if is3D, let index = billboards.firstIndex(where: { $0.layerIndex == slot }) {
            destroyRuntimeBillboard(at: index)
            return true
        }
        guard let item = runtimeDrawItem(slot: slot) else { return false }
        switch item.kind {
        case .particle:
            removeParticleTree(root: item.idx)
            detachRuntimeHooks(slot: slot)
            return true
        case .geometry:
            runtimeGeometry.removeLayer(slot: slot)
        case .layer:
            layers[item.idx].video?.teardown()
            releaseUniqueEffectTextures(layers[item.idx].effects)
            if let id = layers[item.idx].def?.id { compositeLayerTextures.removeValue(forKey: id) }
            layers.remove(at: item.idx)
            hasVideoLayer = layers.contains { $0.video != nil }
            puppetCascadePhase.removeValue(forKey: slot)
            puppetCascadeLastTime.removeValue(forKey: slot)
            puppetFramePoses.removeValue(forKey: slot)
            premultipliedDisplayLayers.remove(slot)
            scriptVisible.removeValue(forKey: slot)
            runtimeTextureAnimations.removeValue(forKey: slot)
        case .text:
            scriptTextVisible.removeValue(forKey: textLayers[item.idx].uid)
            releaseUniqueEffectTextures(textLayers[item.idx].effects)
            textLayers.remove(at: item.idx)
        default: return false
        }
        detachRuntimeHooks(slot: slot)
        drawPlan = drawPlan.compactMap { existing in
            guard existing.kind == item.kind else { return existing }
            if existing.idx == item.idx { return nil }
            if existing.kind == .geometry { return existing }
            return DrawItem(kind: existing.kind, idx: existing.idx > item.idx ? existing.idx - 1 : existing.idx)
        }
        return true
    }

    private func releaseUniqueEffectTextures(_ effects: [EffectGPU]) {
        for effect in effects {
            guard case .translated(_, _, let store) = effect.bind else { continue }
            for case let texture? in store.textures {
                uniqueFBOBytesInUse -= Self.uniqueFBOBytes(texture)
            }
            store.textures.removeAll()
            store.pendingClear.removeAll()
        }
    }

    private func sortRuntimeLayer(_ command: SceneScriptRuntimeCommand) -> Bool {
        guard let value = command.arguments["index"] as? NSNumber, value.doubleValue.isFinite,
              let index = safeInt(max(0, min(4096, value.doubleValue))) else { return false }
        if is3D, let previous = draw3DOrder.firstIndex(where: {
            $0.bb && billboards[$0.idx].layerIndex == command.slot
        }) {
            let moved = draw3DOrder.remove(at: previous)
            draw3DOrder.insert(moved, at: min(index, draw3DOrder.count))
            return true
        }
        guard let item = runtimeDrawItem(slot: command.slot),
              let previous = drawPlan.firstIndex(where: { $0.kind == item.kind && $0.idx == item.idx }) else { return false }
        if item.kind == .particle {
            let range = particleTreeRange(root: item.idx)
            let matches: (DrawItem) -> Bool = { $0.kind == .particle && range.contains($0.idx) }
            let group = drawPlan.filter(matches)
            drawPlan.removeAll(where: matches)
            drawPlan.insert(contentsOf: group, at: min(index, drawPlan.count))
        } else {
            drawPlan.remove(at: previous)
            drawPlan.insert(item, at: min(index, drawPlan.count))
        }
        return true
    }

    private func createRuntimeLayer(_ command: SceneScriptRuntimeCommand) -> Bool {
        guard command.slot >= 0, command.slot < 4096, runtimeDrawItem(slot: command.slot) == nil,
              !billboards.contains(where: { $0.layerIndex == command.slot }),
              let device, let package = runtimePackage,
              var configuration = command.arguments["configuration"] as? [String: Any] else { return false }
        if let id = (configuration["model"] as? [String: Any])?["__wapleGeometryID"] as? Int {
            guard runtimeGeometry.models[id]?.retired == false else { return false }
            runtimeGeometry.layerModels[command.slot] = id
            drawPlan.append(DrawItem(kind: .geometry, idx: command.slot))
            return activateRuntimeLayer(slot: command.slot)
        }
        if let asset = configuration["asset"] as? String {
            guard let path = WallpaperPathSecurity.normalizedRelativePath(asset) else { return false }
            if let data = quietAssetData(path, package: package), let assetConfiguration = AssetJSON.dictionary(data) {
                configuration = assetConfiguration.merging(configuration) { _, override in override }
            } else { return false }
        }
        configuration.removeValue(forKey: "asset")
        // Vec objects serialize with x/y/z members; the scene parser accepts authored vector strings.
        for key in ["origin", "angles", "scale", "color", "size", "parallaxDepth", "padding", "backgroundcolor"] {
            if let vector = configuration[key] as? [String: Any] {
                let components = ["x", "y", "z", "w"].compactMap { vector[$0] as? NSNumber }
                configuration[key] = components.map { $0.stringValue }.joined(separator: " ")
            } else if let vector = configuration[key] as? [NSNumber] {
                configuration[key] = vector.map { $0.stringValue }.joined(separator: " ")
            }
        }
        let scene: [String: Any] = ["general": ["orthogonalprojection": ["width": projW, "height": projH]], "objects": [configuration]]
        guard let data = try? JSONSerialization.data(withJSONObject: scene) else { return false }
        let documentPackage = ScenePackage.assemble([("scene.json", data)])
        guard let document = try? SceneDocument.parse(package: documentPackage, assets: { [weak self] name in
            package.data(for: name) ?? self?.quietAssetData(name, package: package)
        }) else { return false }
        if !document.particles.isEmpty {
            return createRuntimeParticle(document, slot: command.slot, package: package, device: device)
        }
        if is3D {
            return createRuntimeBillboard(document, slot: command.slot, package: package, device: device)
        }
        if !document.texts.isEmpty {
            guard var text = buildTexts(doc: document, package: package, device: device, runtimeSlot: command.slot).first else { return false }
            text.uid = command.slot - sceneScriptImageLayerCount
            textLayers.append(text)
            drawPlan.append(DrawItem(kind: .text, idx: textLayers.count - 1))
        } else if !document.layers.isEmpty {
            guard var layer = buildLayers(doc: document, package: package, device: device,
                                          sceneID: "runtime", runtimeSlot: command.slot).first else { return false }
            layer.def = document.layers.first
            if videoLayersLive, scenePausedAt == nil { layer.video?.startLive(device: device) }
            layers.append(layer)
            addAnimationEventTarget(layer)
            drawPlan.append(DrawItem(kind: .layer, idx: layers.count - 1))
        } else { return false }
        return activateRuntimeLayer(slot: command.slot)
    }

    /// buildParticles walks each tree depth first. Its indices are local to the returned array.
    private func createRuntimeParticle(_ document: SceneDocument, slot: Int,
                                       package: ScenePackage, device: MTLDevice) -> Bool {
        var group = buildParticles(doc: document, package: package, device: device, runtimeSlot: slot)
        guard !group.isEmpty else { return false }
        ensureParticlePipelines(for: group, device: device)
        let offset = particleSystems.count
        for index in group.indices {
            if let child = group[index].childOf {
                group[index].childOf = (parent: child.parent + offset, link: child.link)
            }
            drawPlan.append(DrawItem(kind: .particle, idx: offset + index))
        }
        particleSystems.append(contentsOf: group)
        return activateRuntimeLayer(slot: slot)
    }

    private func particleTreeRange(root: Int) -> Range<Int> {
        var end = root + 1
        while end < particleSystems.count, particleSystems[end].childOf != nil { end += 1 }
        return root..<end
    }

    private func removeParticleTree(root: Int) {
        let removed = particleTreeRange(root: root)
        particleSystems.removeSubrange(removed)
        for index in root..<particleSystems.count {
            if let child = particleSystems[index].childOf {
                particleSystems[index].childOf = (parent: child.parent - removed.count, link: child.link)
            }
        }
        func remap(_ old: [Int: Bool]) -> [Int: Bool] {
            var result = [Int: Bool]()
            for (index, value) in old where !removed.contains(index) {
                result[index < root ? index : index - removed.count] = value
            }
            return result
        }
        scriptParticleVisible = remap(scriptParticleVisible)
        scriptParticleEmissionPaused = remap(scriptParticleEmissionPaused)
        hasParticles = !particleSystems.isEmpty
        drawPlan = drawPlan.compactMap { item in
            guard item.kind == .particle, item.idx >= root else { return item }
            return removed.contains(item.idx) ? nil : DrawItem(kind: .particle, idx: item.idx - removed.count)
        }
    }

    /// Image definitions stay parallel to the image prefix of billboards. Text controllers
    /// have their own indices because a static text layer has no controller.
    private func createRuntimeBillboard(_ document: SceneDocument, slot: Int,
                                        package: ScenePackage, device: MTLDevice) -> Bool {
        let references = billboardDefs.reduce(into: [Int: String]()) { names, layer in
            if layer.id != 0, !layer.textureEntryName.isEmpty { names[layer.id] = layer.textureEntryName }
        }
        let order = (draw3DOrder.last?.order ?? -1) + 1
        if var layer = document.layers.first {
            layer.order = order
            guard let image = makeImageBillboard(layer, slot: slot, package: package, device: device,
                                                 compositeImageTextures: references) else { return false }
            billboards.insert(image, at: billboardDefs.count)
            billboardDefs.append(layer)
            addAnimationEventTarget(image, definition: layer)
        } else if var text = document.texts.first {
            text.order = order
            var controllerIndex: Int?
            if let script = text.script,
               let engine = makeScriptEngine(script, layerName: text.name.isEmpty ? nil : text.name,
                                             currentLayerIndex: slot, scriptPropsJSON: text.scriptProps),
               engine.hasUpdate {
                controllerIndex = text3DControllers.count
                text3DControllers.append((engine, engine.evaluate(current: text.text) ?? text.text))
            }
            guard let billboard = makeTextBillboard(text, slot: slot, controllerIndex: controllerIndex,
                                                   package: package, device: device,
                                                   compositeImageTextures: references) else {
                if controllerIndex != nil { text3DControllers.removeLast() }
                detachRuntimeHooks(slot: slot)
                return false
            }
            billboards.append(billboard)
        } else { return false }
        rebuild3DDrawOrders()
        has3DScripts = true
        return activateRuntimeLayer(slot: slot)
    }

    private func destroyRuntimeBillboard(at index: Int) {
        let bb = billboards.remove(at: index)
        if billboardDefs.indices.contains(index) { billboardDefs.remove(at: index) }
        if let controller = bb.textState?.controllerIndex {
            text3DControllers.remove(at: controller)
            for other in billboards {
                guard let state = other.textState, let previous = state.controllerIndex, previous > controller else { continue }
                state.controllerIndex = previous - 1
            }
        }
        releaseUniqueEffectTextures(bb.effects)
        detachRuntimeHooks(slot: bb.layerIndex)
        rebuild3DDrawOrders()
    }

    private func activateRuntimeLayer(slot: Int) -> Bool {
        runtimeLayerSlots.insert(slot)
        attachRuntimeHooks(slot: slot)
        hasAnimations = true
        shouldAnimate = true
        guard mtkView != nil else { return true }
        let generation = sceneMountGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self, self.sceneMountGeneration == generation, self.scenePausedAt == nil,
                  self.shouldAnimate else { return }
            self.startMediaPollingIfNeeded()
            if self.hasCursorMoveHook || !self.hoverTargets.isEmpty { self.startPointerMonitor() }
            self.mtkView?.isPaused = false
            self.mtkView?.enableSetNeedsDisplay = false
        }
        return true
    }

    private func applyRuntimeCamera(_ command: SceneScriptRuntimeCommand) -> Bool {
        guard let values = command.arguments["transforms"] as? [String: Any] else { return false }
        func vector(_ value: Any?) -> SIMD3<Float>? {
            guard let fields = value as? [String: NSNumber] else { return nil }
            let result = SIMD3(fields["x"]?.floatValue ?? 0, fields["y"]?.floatValue ?? 0, fields["z"]?.floatValue ?? 0)
            return result.x.isFinite && result.y.isFinite && result.z.isFinite ? result : nil
        }
        guard let eye = vector(values["eye"]), let center = vector(values["center"]), let up = vector(values["up"]) else { return false }
        if let camera = camera3D {
            camera3D = SceneCamera3D(eye: Vec3(x: eye.x, y: eye.y, z: eye.z),
                                    center: Vec3(x: center.x, y: center.y, z: center.z),
                                    up: Vec3(x: up.x, y: up.y, z: up.z),
                                    fov: camera.fov, nearZ: camera.nearZ, farZ: camera.farZ)
        } else { sceneCameraEye2D = SIMD2(eye.x, eye.y) }
        return true
    }

    private func applyRuntimeScene(_ command: SceneScriptRuntimeCommand) -> Bool {
        guard let name = command.arguments["property"] as? String else { return false }
        let raw = command.arguments["value"]
        let number = (raw as? NSNumber)?.floatValue
        func scalar() -> Float? {
            guard let number, number.isFinite else { return nil }
            return number
        }
        func color() -> SIMD3<Float>? {
            guard let value = raw as? [String: NSNumber],
                  let r = value["x"]?.floatValue, let g = value["y"]?.floatValue, let b = value["z"]?.floatValue,
                  r.isFinite, g.isFinite, b.isFinite else { return nil }
            return SIMD3(r, g, b)
        }
        switch name {
        case "clearenabled":
            guard let value = raw as? Bool else { return false }
            clearEnabled = value
        case "clearcolor":
            guard let rgb = color() else { return false }
            clearColor = MTLClearColor(red: Double(rgb.x), green: Double(rgb.y), blue: Double(rgb.z), alpha: 1)
        case "ambientcolor":
            guard let rgb = color() else { return false }
            scene3DAmbient = rgb
            lightAmbient = SIMD4(rgb.x, rgb.y, rgb.z, 0)
        case "skylightcolor":
            guard let rgb = color() else { return false }
            scene3DSkylight = rgb
        case "zoom":
            guard let value = scalar(), value > 0 else { return false }
            sceneZoom = value
        case "bloom":
            guard let value = raw as? Bool, let device else { return false }
            let enabled = value && ProcessInfo.processInfo.environment["WAPLE_NO_BLOOM"] == nil
            sceneWantsLDRBloom = enabled && !sceneIsHDR
            sceneWantsHDRBloom = enabled && sceneIsHDR
            if sceneWantsLDRBloom && ldrBloomPass == nil { ldrBloomPass = LDRBloomPass(device: device) }
            if sceneWantsHDRBloom && hdrBloomPass == nil { hdrBloomPass = HDRBloomPass(device: device) }
            if sceneWantsHDRBloom && hdrBloomPyramidPass == nil {
                hdrBloomPyramidPass = HDRBloomPyramidPass(device: device)
            }
        case "bloomstrength", "bloomthreshold":
            guard let value = scalar(), value >= 0 else { return false }
            let strength = name == "bloomstrength"
            if sceneIsHDR {
                let current = hdrBloomParameters
                let scaled = value * Float(hdrBloomPyramidLevels) * HDRBloomPass.strengthScale
                guard !strength || scaled.isFinite else { return false }
                if strength { hdrBloomPyramidStrength = value }
                hdrBloomParameters = HDRBloomParameters(strength: strength ? scaled : current.strength,
                    threshold: strength ? current.threshold : value, feather: current.feather, tint: current.tint)
            } else {
                let current = ldrBloomParameters
                ldrBloomParameters = LDRBloomParameters(strength: strength ? value : current.strength,
                    threshold: strength ? current.threshold : value, tint: current.tint)
            }
        case "fov", "nearz", "farz":
            guard let value = scalar(), let camera = camera3D else { return false }
            let near = name == "nearz" ? value : camera.nearZ
            let far = name == "farz" ? value : camera.farZ
            guard near > 0 && far > near else { return false }
            camera3D = SceneCamera3D(eye: camera.eye, center: camera.center, up: camera.up,
                fov: name == "fov" ? CameraMotion.clampedFovDegrees(value) : camera.fov,
                nearZ: near, farZ: far)
        case "camerafade", "camerashake", "cameraparallax":
            guard let enabled = raw as? Bool else { return false }
            if name == "camerafade" { runtimeSceneDocument?.cameraFade = enabled }
            if name == "camerashake" { cameraShakeEnabled = enabled }
            if name == "cameraparallax" { parallaxEnabled = enabled }
        case "camerashakespeed", "camerashakeamplitude", "camerashakeroughness",
             "cameraparallaxamount", "cameraparallaxdelay", "cameraparallaxmouseinfluence":
            guard let value = scalar() else { return false }
            switch name {
            case "camerashakespeed": cameraShakeSpeed = value
            case "camerashakeamplitude": cameraShakeAmplitude = value
            case "camerashakeroughness": cameraShakeRoughness = value
            case "cameraparallaxamount": parallaxAmount = value
            case "cameraparallaxdelay": parallaxDelay = max(0, value)
            default: parallaxMouseInfluence = value
            }
        default: return false
        }
        return true
    }
}
