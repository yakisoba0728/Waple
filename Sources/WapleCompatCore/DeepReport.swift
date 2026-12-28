import Foundation
import WapleRender

enum Report {
    static func pct(_ n: Int, _ d: Int) -> String {
        guard d > 0 else { return "n/a" }
        return String(format: "%.1f%%", Double(n) * 100.0 / Double(d))
    }

    static func render(agg: DeepAgg, root: URL, assetsDir: URL?, projectCount: Int,
                       translateElapsed: TimeInterval, elapsed: TimeInterval) -> String {
        var L: [String] = []
        func p(_ s: String) { L.append(s) }

        p("# Waple Deep Compatibility Report")
        p("")
        p("- root: `\(root.path)`")
        p("- base assets: `\(assetsDir?.path ?? "none")`")
        p("- bundled fallback: \(BaseAssetsSettings.bundledAssetsDirectory?.path ?? "none")")
        p("- projects scanned: \(projectCount)")
        p("- wall clock: \(String(format: "%.1fs", elapsed)) (translate+decode \(String(format: "%.1fs", translateElapsed)), compile \(String(format: "%.1fs", elapsed - translateElapsed)))")
        p("")

        // ---- project-level ----
        p("## Project-level support (core assets)")
        let types = Set(agg.projTypeTotal.keys).union(agg.projTypeSupported.keys).sorted()
        var totalAll = 0, supAll = 0
        p("| type | total | supported | rate |")
        p("|------|------:|----------:|-----:|")
        for t in types {
            let tot = agg.projTypeTotal[t] ?? 0
            let sup = agg.projTypeSupported[t] ?? 0
            totalAll += tot; supAll += sup
            p("| \(t) | \(tot) | \(sup) | \(pct(sup, tot)) |")
        }
        p("| **ALL** | **\(totalAll)** | **\(supAll)** | **\(pct(supAll, totalAll))** |")
        p("")
        p("The supported column counts core assets. Scenes require document, texture, model and particle parsing.")
        p("Images use the app's decoder. Web projects require a readable entry. Presets require a mountable dependency type.")
        p("The video count includes readable conversion candidates. Only native videos are probed for AVFoundation playback.")
        p("")
        p("## Strict project checks")
        let issues = agg.strictIssues
        let unverified = issues.values.filter { $0.allSatisfy(\.unverified) }.count
        p("- strict projects: passed=\(projectCount - issues.count) failed=\(issues.count - unverified) unverified=\(unverified)")
        p("- --strict requires the core checks, active effect shaders, scene audio and local conversion support.")
        p("- Missing Metal, an exhausted Ogg budget and WebM fallback without ffmpeg leave affected checks unverified.")
        p("- Each project is counted once. A failed check takes precedence over an unverified check.")
        for id in issues.keys.sorted() {
            guard let reasons = issues[id] else { continue }
            p("- \(id): \(reasons.map(\.rawValue).sorted().joined(separator: ", "))")
        }
        p("")
        p("project.json parsed: \(agg.projectJSONOK)/\(agg.projectJSONTotal) (\(pct(agg.projectJSONOK, agg.projectJSONTotal)))")
        p("properties parsed: \(agg.propsProjects); display conditions evaluable: \(agg.conditionsEvaluable)/\(agg.conditionsTotal) (\(pct(agg.conditionsEvaluable, agg.conditionsTotal)))")
        p("")

        // ---- scenes ----
        p("## Scenes")
        p("- SceneDocument parsed: \(agg.sceneParseOK)/\(agg.sceneAttempt) (\(pct(agg.sceneParseOK, agg.sceneAttempt)))")
        p("- scenes with parsed core assets (document, tex, model, particle): \(agg.sceneSupported)/\(agg.sceneAttempt) (\(pct(agg.sceneSupported, agg.sceneAttempt)))")
        p("- layers: \(agg.layerCount) (puppet: \(agg.puppetLayers), with-effects: \(agg.effectLayers)); particle objs: \(agg.particleObjs); text: \(agg.textObjs); 3D objs: \(agg.model3DObjs); lights: \(agg.lightObjs); sound objs: \(agg.soundObjs)")
        p("")

        // ---- TEX ----
        p("## Textures (.tex, pkg-internal)")
        p("- entries parsed by TexImage: \(agg.texParseOK)/\(agg.texAttempt) (\(pct(agg.texParseOK, agg.texAttempt)))")
        p("- image pages RGBA-decoded: \(agg.texPageOK)/\(agg.texPageAttempt) (\(pct(agg.texPageOK, agg.texPageAttempt)))")
        p("- TEXS sheets: \(agg.texWithFrames) tex, \(agg.framesTotal) frames (rotated: \(agg.framesRotated)); multi-image atlases: \(agg.atlasMulti); IsGif flagged: \(agg.gifFlagged); video-tex: \(agg.videoTex)")
        p("")
        p("| format bucket | pages | decoded | rate |")
        p("|---------------|------:|--------:|-----:|")
        for k in agg.texByFormat.keys.sorted() {
            let e = agg.texByFormat[k]!
            p("| \(k) | \(e.att) | \(e.ok) | \(pct(e.ok, e.att)) |")
        }
        p("")
        if !agg.texFailSamples.isEmpty {
            p("### TEX decode failures (samples)")
            for k in agg.texFailSamples.keys.sorted() {
                p("- **\(k)**: \(agg.texFailSamples[k]!.joined(separator: " | "))")
            }
            p("")
        }

        // ---- stock asset textures ----
        p("## Stock asset textures (assets/**/*.tex)")
        p("- parsed: \(agg.assetTexParseOK)/\(agg.assetTexAttempt) (\(pct(agg.assetTexParseOK, agg.assetTexAttempt))); pages decoded: \(agg.assetTexPageOK)")
        p("| format bucket | pages | decoded | rate |")
        p("|---------------|------:|--------:|-----:|")
        for k in agg.assetTexByFormat.keys.sorted() {
            let e = agg.assetTexByFormat[k]!
            p("| \(k) | \(e.att) | \(e.ok) | \(pct(e.ok, e.att)) |")
        }
        p("")

        // ---- shaders ----
        p("## Effect shaders (GLSL -> Metal translate path)")
        p("- effect instances referenced by scenes: \(agg.effectInstances)")
        p("- stock fallback candidates with missing shader source: \(agg.effectHandPort)")
        p("- shader passes with missing source: \(agg.effectShaderMissing)")
        p("- **GLSL translate**: \(agg.translateOK)/\(agg.translateAttempt) (\(pct(agg.translateOK, agg.translateAttempt)))")
        if agg.metalDeviceUnavailable {
            // F140: 조용한 0/0="n/a" 대신 이유를 명시 — 헤드리스/무-Metal 환경에서 컴파일 검증이
            // 전혀 수행되지 않았음을 알린다. 엄격 모드는 해당 프로젝트를 미검증으로 분류한다.
            p("- **Metal compile**: SKIPPED — no Metal-capable GPU device on this host (compile verification NOT performed, not the same as 0%)")
        } else {
            p("- **Metal compile** (unique MSL): \(agg.compileOK)/\(agg.compileAttempt) (\(pct(agg.compileOK, agg.compileAttempt)))")
        }
        p("Checks use initial visibility and active passes. Stock fallback availability is reported separately.")
        p("Metal checks compile the library and look up both entry points. Pipeline creation and rendered output are not tested.")
        p("")
        if !agg.translateFailSamples.isEmpty {
            p("### translate failures (samples)")
            for s in agg.translateFailSamples.prefix(20) { p("- \(s)") }
            p("")
        }
        if !agg.compileFailClusters.isEmpty {
            p("### Metal compile failure clusters")
            for k in agg.compileFailClusters.keys.sorted(by: { agg.compileFailClusters[$0]!.count > agg.compileFailClusters[$1]!.count }) {
                p("- **\(k)**")
                for s in agg.compileFailClusters[k]! { p("    - \(s)") }
            }
            p("")
        }

        // ---- models ----
        p("## Models (.mdl)")
        p("- parsed (Model3D or PuppetModel): \(agg.mdlOK)/\(agg.mdlAttempt) (\(pct(agg.mdlOK, agg.mdlAttempt)))")
        p("| magic | files | parsed | rate |")
        p("|-------|------:|-------:|-----:|")
        for k in agg.mdlByMagic.keys.sorted() {
            let e = agg.mdlByMagic[k]!
            p("| \(k) | \(e.att) | \(e.ok) | \(pct(e.ok, e.att)) |")
        }
        if !agg.mdlFailSamples.isEmpty {
            p("")
            p("### model parse failures (samples)")
            for k in agg.mdlFailSamples.keys.sorted() { p("- **\(k)**: \(agg.mdlFailSamples[k]!.joined(separator: " | "))") }
        }
        p("")

        // ---- particles ----
        p("## Particles (particles/*.json)")
        p("- parsed: \(agg.particleParseOK)/\(agg.particleFileAttempt) (\(pct(agg.particleParseOK, agg.particleFileAttempt)))")
        p("- ParticleSimulator built: \(agg.particleSimOK)/\(agg.particleFileAttempt) (\(pct(agg.particleSimOK, agg.particleFileAttempt)))")
        if !agg.particleFailSamples.isEmpty { p("- failures: \(agg.particleFailSamples.joined(separator: " | "))") }
        p("")

        // ---- videos ----
        p("## Videos")
        p("- total: \(agg.videoTotal)")
        p("- native container + AVFoundation playable: \(agg.videoNativePlayable) (\(pct(agg.videoNativePlayable, agg.videoTotal)))")
        p("- native container but not playable: \(agg.videoNativeUnplayable)")
        p("- non-native (webm/... -> FFmpegConverter, supported-in-principle): \(agg.videoConvertible)")
        p("- unknown container or unreadable entry: \(agg.videoUnknownContainer)")
        p("- ffmpeg present on this machine: \(agg.ffmpegAvailable)")
        p("- Conversion candidates are checked for nonzero file size and converter availability. No conversion or WebKit playback runs.")
        if !agg.videoFailSamples.isEmpty { p("- fail/unknown samples: \(agg.videoFailSamples.joined(separator: " | "))") }
        p("")

        // ---- web ----
        p("## Web")
        p("- total: \(agg.webTotal); index present: \(agg.webIndexPresent) (\(pct(agg.webIndexPresent, agg.webTotal)))")
        p("- randomFile bridge usage: \(agg.webRandomFile); serviceWorker: \(agg.webServiceWorker)")
        p("")

        // ---- audio ----
        p("## Scene audio (sound layers)")
        p("- referenced sound files present in pkg: \(agg.soundPresent)/\(agg.soundRefs) (\(pct(agg.soundPresent, agg.soundRefs)))")
        p("- native files opened with positive duration: \(agg.nativeSoundOK)/\(agg.nativeSoundAttempt) (no audio playback)")
        p("- by extension: " + agg.soundByExt.keys.sorted().map { "\($0)=\(agg.soundByExt[$0]!)" }.joined(separator: ", "))
        if agg.oggRefs > 0 {
            // F681: 시간 예산으로 걸러넘긴 파일은 시도 분모에서 제외하고 별도 표기(실패로 오분류 금지).
            let oggAttempted = agg.oggRefs - agg.oggSkippedBudget
            let oggSkipNote = agg.oggSkippedBudget > 0
                ? ", skipped(time-budget, 누적 \(String(format: "%.1f", agg.oggBudget))s 상한)=\(agg.oggSkippedBudget)"
                : ""
            p("- ogg(Vorbis) pure-Swift decode: \(agg.oggDecodeOK)/\(oggAttempted) OK (\(pct(agg.oggDecodeOK, oggAttempted))), fail=\(agg.oggDecodeFail), NaN/Inf=\(agg.oggNaN), silent=\(agg.oggSilent)\(oggSkipNote)")
            p("  - channels: " + agg.oggChannels.keys.sorted().map { "\($0)ch=\(agg.oggChannels[$0]!)" }.joined(separator: ", ")
              + " | rates: " + agg.oggRates.keys.sorted().map { "\($0)=\(agg.oggRates[$0]!)" }.joined(separator: ", "))
            if !agg.oggFailSamples.isEmpty { p("  - flagged: " + agg.oggFailSamples.joined(separator: ", ")) }
        }
        p("")

        // ---- properties ----
        p("## Property types (across all projects)")
        p("- " + agg.propertyTypeCounts.keys.sorted().map { "\($0)=\(agg.propertyTypeCounts[$0]!)" }.joined(separator: ", "))
        if !agg.unsupportedPropertyTypes.isEmpty {
            p("- not editable by Waple panel: " + agg.unsupportedPropertyTypes.keys.sorted().map { "\($0)=\(agg.unsupportedPropertyTypes[$0]!)" }.joined(separator: ", "))
        }
        p("")

        return L.joined(separator: "\n")
    }
}
