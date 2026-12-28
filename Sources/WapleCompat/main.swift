import Foundation
import WapleCompatCore
import WapleCore
import WapleRender

struct WapleCompatCLI {
    var rootPath: String = NSHomeDirectory() + "/Downloads/wallpaper_dev"
    var outputJSON = false
    var strict = false
    var deep = false
    var scriptsEnabled = false
    var requireComplete = false
    var only: String? = nil
    var decodeOggIn: String? = nil       // dev 하니스: ogg → 원시 float32 인터리브 PCM(stdout)
    var decodeNaive = false
    var captureOut: String? = nil        // --capture <outDir>: 씬 스냅샷 캡처 + 매니페스트
    var compareBaseline: String? = nil   // --compare <baselineDir>: 현재 빌드 캡처 vs 베이스라인 diff
    var label: String? = nil             // --label <name>: 베이스라인 폴더명(기본 git sha)
    var profileOut: String? = nil        // --profile <outDir>: 단일 씬(--only 필수) 성능 실측 JSON
    var inventoryOut: String? = nil      // --inventory <csv>: 표본 선정용 씬별 메타(파스만)
    var visBlastOut: String? = nil       // --vis-blast <csv>: W3-① C8 가시성 상속 코퍼스 블라스트 반경(파스만)
    var remount = false                  // --remount: 프로세스 내 2차 마운트(웜) 비용 측정
    var frameRes = "1920x1080"           // --frame-res WxH: 실해상도 프레임 타이밍(GPU 예산 분모)
    var snapshotSelfCheckPass: (root: String, out: String, sceneIDs: [String])? = nil

    mutating func parse(arguments: [String]) throws {
        var iterator = arguments.dropFirst().makeIterator()
        // 값 누락 시 조용한 무시 금지 — CI 의 `--capture`(outDir 누락)가 기본 스캔 후 exit 0 으로 오인됨.
        func value(for option: String) throws -> String {
            guard let v = iterator.next() else { throw CLIError.missingValue(option) }
            return v
        }
        while let arg = iterator.next() {
            switch arg {
            case "--json":
                outputJSON = true
            case "--strict":
                strict = true
            case "--deep":
                deep = true
            case "--scripts":
                scriptsEnabled = true
            case "--require-complete":
                requireComplete = true
            case "--only":
                only = try value(for: "--only")
            case "--decode-ogg":
                decodeOggIn = try value(for: "--decode-ogg")
            case "--naive":
                decodeNaive = true
            case "--capture":
                captureOut = try value(for: "--capture")
            case "--compare":
                compareBaseline = try value(for: "--compare")
            case "--label":
                label = try value(for: "--label")
            case "--profile":
                profileOut = try value(for: "--profile")
            case "--inventory":
                inventoryOut = try value(for: "--inventory")
            case "--vis-blast":
                visBlastOut = try value(for: "--vis-blast")
            case "--remount":
                remount = true
            case "--frame-res":
                frameRes = try value(for: "--frame-res")
            case "--snapshot-self-check-pass":
                let root = try value(for: "--snapshot-self-check-pass")
                let out = try value(for: "--snapshot-self-check-pass")
                var sceneIDs: [String] = []
                while let id = iterator.next() { sceneIDs.append(id) }
                snapshotSelfCheckPass = (root, out, sceneIDs)
            case "--help", "-h":
                printUsage()
                Foundation.exit(0)
            default:
                if arg.hasPrefix("-") {
                    throw CLIError.unknownOption(arg)
                }
                rootPath = arg
            }
        }
    }

    /// F150: 상호배타 최상위 모드 플래그(우선순위: inventory>vis-blast>profile>capture>compare>decode-ogg>deep>기본)를
    /// 둘 이상 주면 실제 실행되는 것 1개만 밝히고 나머지는 무시됨을 stderr 로 경고(실행 자체는 그대로 —
    /// 발견성만 개선. 값 누락은 이미 `value(for:)` 의 missingValue 로 막혀 있었는데 이 조합만 사각지대였다).
    /// `--only`/`--json`/`--strict` 가 현재 모드에서 아예 소비되지 않는 조합도 함께 경고한다.
    private func warnIgnoredFlagCombinations() {
        let given: [(String, Bool)] = [
            ("--inventory", inventoryOut != nil),
            ("--vis-blast", visBlastOut != nil),
            ("--profile", profileOut != nil),
            ("--capture", captureOut != nil),
            ("--compare", compareBaseline != nil),
            ("--decode-ogg", decodeOggIn != nil),
            ("--deep", deep),
        ]
        let active = given.filter(\.1).map(\.0)
        if active.count > 1 {
            fputs("WapleCompat: \u{26A0}\u{FE0F} 상호배타 모드 플래그 \(active.count)개 동시 지정(\(active.joined(separator: ", "))) — 우선순위상 '\(active[0])'만 실행되고 나머지는 무시됩니다.\n", stderr)
        }
        // F521: --only 소비 여부는 실제 실행 모드(active.first — 우선순위 최상위) 기준으로 판정.
        // 종전 `!deep && profileOut == nil` 조건은 --deep+--capture+--only 처럼 deep 이 우선순위에서
        // 밀린 조합을 건너뛰었다(capture 가 실행되고 --only 는 무시되는데 무경고).
        let activeMode = active.first
        if requireComplete, activeMode != "--capture", activeMode != "--compare" {
            fputs("WapleCompat: --require-complete applies only to --capture and --compare.\n", stderr)
        }
        if scriptsEnabled, activeMode != "--capture", activeMode != "--compare", activeMode != "--profile" {
            fputs("WapleCompat: --scripts applies only to --capture, --compare and --profile.\n", stderr)
        }
        if let o = only, activeMode != "--deep", activeMode != "--profile" {
            fputs("WapleCompat: \u{26A0}\u{FE0F} --only \(o) 는 --deep 또는 --profile 모드에서만 적용됩니다 — 현재 모드(\(activeMode ?? "기본 스캔"))에서는 무시됩니다.\n", stderr)
        }
        // F521: decode-ogg 도 --json/--strict 미적용 모드 — 종전 목록 누락으로 무경고였다.
        if (outputJSON || strict), (inventoryOut != nil || visBlastOut != nil || profileOut != nil || captureOut != nil || compareBaseline != nil || decodeOggIn != nil) {
            fputs("WapleCompat: \u{26A0}\u{FE0F} --json/--strict 는 capture/compare/profile/inventory/decode-ogg 모드에 적용되지 않습니다(해당 모드는 자체 exit code 로만 결과를 알립니다).\n", stderr)
        }
    }

    func run() throws {
        if let pass = snapshotSelfCheckPass {
            let root = NSString(string: pass.root).expandingTildeInPath
            let out = NSString(string: pass.out).expandingTildeInPath
            Foundation.exit(SnapshotPipeline.runSelfCheckPass(
                root: root, outDir: URL(fileURLWithPath: out, isDirectory: true), sceneIDs: pass.sceneIDs,
                scriptsEnabled: scriptsEnabled))
        }
        let root = NSString(string: rootPath).expandingTildeInPath
        warnIgnoredFlagCombinations()
        if let inv = inventoryOut {
            let code = ProfilePipeline.runInventory(root: root, outCSV: URL(fileURLWithPath: NSString(string: inv).expandingTildeInPath))
            Foundation.exit(code)
        }
        if let vb = visBlastOut {
            let code = ProfilePipeline.runVisBlast(root: root, outCSV: URL(fileURLWithPath: NSString(string: vb).expandingTildeInPath))
            Foundation.exit(code)
        }
        if let out = profileOut {
            guard let id = only else { fputs("WapleCompat: --profile requires --only <sceneID>\n", stderr); Foundation.exit(2) }
            let parts = frameRes.lowercased().split(separator: "x", omittingEmptySubsequences: false)
            guard parts.count == 2, let fw = Int(parts[0]), let fh = Int(parts[1]) else {
                fputs("WapleCompat: --frame-res requires a resolution such as 1920x1080\n", stderr)
                Foundation.exit(2)
            }
            let code = ProfilePipeline.runProfile(root: root, outDir: URL(fileURLWithPath: NSString(string: out).expandingTildeInPath),
                                                  only: id, remount: remount, frameW: fw, frameH: fh,
                                                  scriptsEnabled: scriptsEnabled)
            Foundation.exit(code)
        }
        if let out = captureOut {
            let code = SnapshotPipeline.runCapture(root: root, outDir: URL(fileURLWithPath: NSString(string: out).expandingTildeInPath),
                                                   label: label, scriptsEnabled: scriptsEnabled, requireComplete: requireComplete)
            Foundation.exit(code)
        }
        if let baseline = compareBaseline {
            let code = SnapshotPipeline.runCompare(root: root, baselineDir: URL(fileURLWithPath: NSString(string: baseline).expandingTildeInPath),
                                                   scriptsEnabled: scriptsEnabled, requireComplete: requireComplete)
            Foundation.exit(code)
        }
        if let inPath = decodeOggIn {
            let data = try Data(contentsOf: URL(fileURLWithPath: inPath))
            let audio = try OggVorbisDecoder.decode(data, useFastIMDCT: !decodeNaive)
            fputs("ch=\(audio.channels) sr=\(audio.sampleRate) frames=\(audio.frameCount)\n", stderr)
            audio.samples.withUnsafeBytes { FileHandle.standardOutput.write(Data($0)) }
            return
        }
        if deep {
            let (report, unsupported, projectsFound) = DeepScan.run(rootPath: rootPath, only: only, strict: strict)
            // 감사 V06: 프로젝트 0개(루트/--only 오지정)면 형제 모드 F520 가드와 동일하게 exit 2
            // — "0건 리포트 + exit 0" 의 CI false-green 차단.
            guard projectsFound else { Foundation.exit(2) }
            print(report)
            // F151: --deep 은 예전엔 항상 return→exit 0 이라 --strict 와 병행해도 실패를 절대 못 잡았다.
            // Strict requires completed checks, including any pending shader compilation.
            if strict, unsupported > 0 {
                Foundation.exit(1)
            }
            return
        }
        let report = try WallpaperCompatibilityAnalyzer.scan(
            rootURL: URL(fileURLWithPath: NSString(string: rootPath).expandingTildeInPath, isDirectory: true)
        )

        // [2026-08-27] 7개 모드 중 **이 기본 스캔만** 0건 가드가 없었다. 형제 여섯은 전부 있다
        // ([정정 2026-09-01] 종전 이 목록은 줄 번호로 가리켰고 `--deep(:142)` 은 이미 11줄
        //  어긋나 있었다 — 실제 가드는 이 파일 위쪽 `guard projectsFound else { exit(2) }` 다.
        //  줄 번호는 다음 커밋에 바로 썩으므로 **심볼**로 적는다):
        //   --deep       이 파일의 `guard projectsFound else` (DeepScan.run 반환값)
        //   --capture    SnapshotPipeline.runCapture 의 `guard !folders.isEmpty`
        //   --compare    SnapshotCompare.runCompare 의 `baseline.entries.isEmpty` 가드와
        //                그 뒤 compared 비율 하한
        //   --inventory  ProfilePipeline.runInventory 의 `guard !folders.isEmpty`
        //   --vis-blast  ProfilePipeline.runVisBlast 의 `guard !folders.isEmpty`
        //   --profile    ProfilePipeline.runProfile 의 `scene not found` 가드
        //                (+ 공용 `reportDrops` 의 rows==0 → exit 2)
        //
        // `scan` 은 **컨테이너를 못 읽을 때만** throw 한다. 읽히는데 0건이면 그냥
        // `totalProjects: 0` 리포트를 돌려주므로(WallpaperCompatibilityAnalyzer.swift 참조)
        // 아래 `--strict` 게이트는 `blockedProjects > 0` 이 거짓이라 **exit 0** 을 낸다.
        //
        // 그 경로가 AGENTS.md 「코퍼스」 절이 실측으로 기록한 함정 그 자체다 — 심링크 코퍼스는
        // `.isDirectoryKey` 필터에 걸려 `totalProjects=0` 이 된다. 오타 난 루트도 같다.
        // 즉 종전에는 "아무것도 안 봤다" 가 `--strict` 를 쓰는 게이트에 **통과로 읽혔다.**
        // 회귀(1)와 구분되도록 환경 오류(2)로 낸다 — golden-gate.sh 와 같은 구분이다.
        guard report.summary.totalProjects > 0 else {
            FileHandle.standardError.write(Data("""
                [compat] ⚠️ 프로젝트 0개 — 아무것도 검사하지 않았다(무회귀 아님).
                  root: \(rootPath)
                  · 루트 경로 오타인가?
                  · 심링크로 만든 축소 코퍼스인가? `.isDirectoryKey` 필터가 걸러낸다(APFS 클론 cp -Rc 를 써라).

                """.utf8))
            Foundation.exit(2)
        }

        if outputJSON {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(report)
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data("\n".utf8))
        } else {
            print(report.markdown())
        }

        if strict, report.summary.blockedProjects > 0 {
            Foundation.exit(1)
        }
    }

    // F149: 종전엔 --json/--strict/경로만 안내해 --deep·--capture 등 대다수 서브모드가 은폐돼 있었다.
    // parse(arguments:)가 처리하는 공개 옵션을 나열한다.
    private func printUsage() {
        print("""
        Usage: WapleCompat [mode flags] [--json] [--strict] [wallpaper_dev_or_backgrounds_path]

        Default mode: scans Wallpaper Engine project folders (WallpaperCompatibilityAnalyzer) and
        reports Waple compatibility risks. Default path: ~/Downloads/wallpaper_dev

        Select one mode. If several are present, the first in the list below takes priority.
          --inventory <csv>       Write per-scene metadata CSV (parse-only, for sample selection).
          --vis-blast <csv>       W3-① C8 visibility-inheritance blast radius: per-scene count of
                                   layers/texts/particles newly marked hidden by the inheritance
                                   pass (parse-only, WAPLE_VIS_INHERIT=0/on diff — no --capture).
          --profile <outDir>      Perf-profile a single scene (requires --only <sceneID>).
          --capture <outDir>      Capture pixel snapshots of the corpus + write a manifest.
                                   Existing <outDir>/<label> is refused (exit 2); use a new label
                                   or output root for every attempt, including failed retries.
                                   Failed attempts may leave diagnostic output; check exit status.
          --compare <baselineDir> Capture twice in fresh processes + diff; report current determinism and its loss.
          --decode-ogg <file>     Decode one .ogg (Vorbis) to raw float32 PCM on stdout (dev harness).
          --deep                  Deep compat scan: real parse/decode/translate/compile over the
                                   corpus (see DeepScan report for exact "supported" criteria).

        Modifiers:
          --json                  Default-mode output as JSON instead of markdown.
          --strict                Default mode: exit 1 if any project is blocked (severity=error).
                                   --deep mode: exit 1 on failed or unverified project checks,
                                   including shaders, sound references and conversion availability.
          --only <id>             Restrict --deep or --profile to one project folder name.
          --label <name>          --capture: baseline folder name (default: short git SHA).
                                   Must be one directory component; existing labels are never replaced.
          --scripts               Enable SceneScript for trusted --capture, --compare or --profile inputs.
                                   Default off. Older baselines used scripts and require this flag.
                                   A setting mismatch stops comparison before mounting (exit 2).
          --require-complete      Require all --capture scenes and self-checks or all --compare inputs.
                                   Default coverage floor is 90%. Missing current self-checks always
                                   invalidate comparisons. Two nondeterministic runs remain advisory.
          WAPLE_CAPTURE_TIME      Environment override for snapshots, up to 64 comma-separated times
                                   from 0 to 600 seconds (default 6). Over-budget requests exit 2.
          --remount               --profile: also measure a second (warm) in-process mount.
          --frame-res <WxH>       --profile: capture resolution (default 1920x1080).
          --naive                 --decode-ogg: use the naive (non-fast-IMDCT) decode path.
          --help, -h               Print this message and exit 0.

        Default path (when no mode flag / no positional arg is given): ~/Downloads/wallpaper_dev
        """)
    }

    enum CLIError: Error, CustomStringConvertible {
        case unknownOption(String)
        case missingValue(String)

        var description: String {
            switch self {
            case .unknownOption(let option):
                return "unknown option: \(option)"
            case .missingValue(let option):
                return "missing value for option: \(option)"
            }
        }
    }
}

var cli = WapleCompatCLI()
do {
    try cli.parse(arguments: CommandLine.arguments)
    try cli.run()
} catch {
    fputs("WapleCompat: \(error)\n", stderr)
    Foundation.exit(2)
}
