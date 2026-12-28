import Foundation
import AppKit
import CoreGraphics
#if os(Linux)
import Glibc
#else
import Darwin
#endif
import WapleCore
import WapleRender
import WapleSnapshot

/// 씬 픽셀 스냅샷 회귀 파이프라인(캡처/비교 드라이버).
/// 렌더러는 호출만 — SceneRenderer.mount/captureFrames/pause/setSpectrum 공개 API 재사용.
/// 헤드리스 캡처 규약은 RealPackagesGroundTruthTests 와 동일:
/// nowPlaying 스텁 + 고정 시각 t + 오디오 무신호(pause+silent) + 고정 파티클 시드로 결정성 확보.
public enum SnapshotPipeline {

    // 고정 캡처 조건(변경 시 베이스라인 재생성 필요).
    // WAPLE_THUMB_W/H: 골든 대비 고해상 단건 캘리브 캡처용 오버라이드(예: HDR bloom #22 — 256×144 는
    // 글로우 반경/강도 판독 불가). 스냅샷 비교는 크기 불일치를 즉시 명시 오류로 거른다(SnapshotCompare).
    private static func dimension(_ key: String, fallback: Int) -> Int {
        guard let raw = ProcessInfo.processInfo.environment[key] else { return fallback }
        // A supplied but malformed dimension must reach the size validator.
        return Int(raw) ?? 0
    }
    static let thumbW = dimension("WAPLE_THUMB_W", fallback: OffscreenCapture.sceneWidth)
    static let thumbH = dimension("WAPLE_THUMB_H", fallback: OffscreenCapture.sceneHeight)
    static let captureT = OffscreenCapture.sceneTime   // 인트로 페이드가 끝난 정상상태(GT 규약과 동일)
    /// F2-puppet①: 애니메이션 시간의존 누적 결함(퍼펫 등)은 t=6.0 단일 프레임으로 노출되지 않는다.
    /// WAPLE_CAPTURE_TIME=<초>(콤마구분 복수 가능, 예 "0,2,6,12,30")로 캡처 시각을 오버라이드할 수 있게
    /// 확장 — 미설정 시 [captureT] 그대로라 코퍼스 --capture/--compare(베이스라인)는 무회귀. 다중 시각을
    /// 지정하면 captureFrame() 이 한 마운트에서 전부 렌더하고, runCapture() 가 captureT 에 대응하는
    /// 프레임만 기존 <id>.png 캐논 썸네일/매니페스트 entry 로 쓰며 나머지는 진단용 <id>_t<초>.png 로
    /// thumbs/ 옆에 남긴다(매니페스트 스키마 불변 — SnapshotEntry/SnapshotManifest 필드 추가 없음).
    private static let capturePlan = SnapshotCapturePlan(
        ProcessInfo.processInfo.environment["WAPLE_CAPTURE_TIME"], fallback: [captureT])
    static let captureTimes = capturePlan.times

    /// 8K UHD까지 수용하되 한 RGBA 버퍼가 128 MiB를 넘지 않게 한다. 곱하기 전에 경계를 검사한다.
    static func validFrameSize(width: Int, height: Int) -> Bool {
        OffscreenCapture.validSize(width: width, height: height)
    }

    static func validateCaptureSettings() -> Bool {
        guard !capturePlan.exceedsBudget, OffscreenCapture.validTimes(captureTimes) else {
            fputs("[snap] WAPLE_CAPTURE_TIME requires at most \(SnapshotCapturePlan.maximumFrameCount) finite times in 0...\(SnapshotCapturePlan.maximumTime) seconds\n", stderr)
            return false
        }
        guard validFrameSize(width: thumbW, height: thumbH) else {
            fputs("[snap] invalid WAPLE_THUMB_W/H: \(thumbW)x\(thumbH) (1...16384 per axis, at most 33554432 pixels)\n", stderr)
            return false
        }
        return true
    }

    /// 캐논(매니페스트 entry/self-check/해시 대상) 캡처 시각 — captureTimes 에 captureT 가 포함되면 그것,
    /// 아니면(명시적으로 6.0 을 뺀 진단 실행) 첫 값으로 폴백. 기본 경로(오버라이드 없음)에선 항상 captureT.
    static let primaryCaptureTime: Float = captureTimes.contains(captureT) ? captureT : (captureTimes.first ?? captureT)
    /// 저장이 아니라 **계산** 프로퍼티다. `FitMode` 는 WapleRender 의 public enum 이라 자동
    /// `Sendable` 추론을 못 받고, `static let` 이면 "비-Sendable 타입의 전역 가변 상태" 경고가
    /// 붙는다(엄격 동시성). 값이 상수 하나뿐이라 매번 만들어도 되고 그러면 공유 상태 자체가 없다.
    static var fitMode: FitMode { .fill }
    /// 벽시계 텍스트(시계/날짜 레이어)가 재캡처마다 동일 픽셀이 되도록 JS Date 무인자/now 를 핀하는 고정
    /// epoch(ms) — 임의 상수(2024-01-01 12:00:00 UTC = KST 21:00:00). 변경 시 시계/날짜 씬 베이스라인
    /// 재생성 필요. S4①(2026-07-27): getHours() 등 로컬 getter 는 TextScriptEngine.dateOverrideJS 가
    /// KST(UTC+9) 고정 오프셋으로 계산하므로 이 상수의 "KST 21:00" 해석은 캡처 머신의 실제 시스템 TZ 와
    /// 무관하게 항상 성립(호스트 TZ 미고정이 원인이던 하네스 결함 수정).
    static let captureEpochMillis = OffscreenCapture.sceneEpochMillis
    /// F1-nondet(2026-07-28): 씬 스크립트 `Math.random()` 결정화 시드 — 임의 상수(변경 시 팔레트/랜덤
    /// 분기 의존 씬 베이스라인 재생성 필요). TextScriptEngine.captureRandomSeed 참고(팔레트 컨트롤러
    /// 실물 3300031038 — localStorage 미보유 헤드리스 마운트마다 다른 초기 팔레트를 골라 셀프체크
    /// 비결정으로 잡히던 근본원인).
    static let captureRandomSeed = OffscreenCapture.sceneRandomSeed

    /// 캡처 포인터 핀 값(0..1 UV, 상단 원점) — 마우스 미구동 규약과 동일한 중앙.
    /// 변경 시 포인터 반응 씬(g_PointerPosition 소비) 베이스라인 재생성 필요.
    /// [2026-08-26] 적용 지점은 `pinRenderSettings`(프로세스 전역)가 아니라 **캡처 렌더러 인스턴스**다 —
    /// `captureFrame` 이 `SceneRenderer()` 생성 직후 `r.capturePointerUV` 에 대입한다(그 주석 참조).
    static let capturePointerUV = OffscreenCapture.scenePointerUV

    /// 폴링 없이 항상 "정지" — 미디어 씬이 osascript 를 스폰하지 않게(결정적·TCC 무).
    struct StoppedNowPlaying: NowPlayingProvider { func fetch() -> NowPlayingInfo? { nil } }

    enum Frame { case pixels([UInt8], png: URL); case empty }

    // A repeatable black or white frame may still be an intentional transition.
    static func solidEndpoint(_ rgba: [UInt8]) -> String? {
        guard let level = rgba.first, level == 0 || level == 255, rgba.count.isMultiple(of: 4) else { return nil }
        for i in stride(from: 0, to: rgba.count, by: 4) {
            if rgba[i] != level || rgba[i + 1] != level || rgba[i + 2] != level { return nil }
        }
        return level == 0 ? "black" : "white"
    }

    static func warnIfSolidEndpoint(_ rgba: [UInt8], id: String) {
        guard let color = solidEndpoint(rgba) else { return }
        fputs("[snap] ⚠️ \(id) at \(primaryCaptureTime)s: solid \(color) frame. Check another capture time.\n", stderr)
    }

    /// `--capture` 셀프체크 전용 내부 모드. 공개 CLI 표면이 아니라 부모 프로세스가 같은
    /// WapleCompat 실행파일을 한 번 더 띄울 때만 사용한다.
    static let selfCheckPassFlag = "--snapshot-self-check-pass"

    // MARK: 씬 열거

    /// F520: DeepScan.projectContainer 와 동일 규칙 — root 가 개발 루트(하위에 backgrounds/ 디렉터리)면
    /// 그 backgrounds 를, backgrounds 디렉터리 자체(또는 단일 씬 폴더)가 직접 지정되면 그대로 쓴다.
    /// 종전엔 무조건 <root>/backgrounds 만 열어서 직접 지정 시 scenes=0 인데도 exit 0 이었다.
    ///
    /// **[2026-08-21 클러스터 BE] 그 "동일 규칙" 이 사실이 아니었다.** 형제 규칙의 **첫 분기**가
    /// 여기 없었다: `<root>/backgrounds/project.json` 이 있으면 `backgrounds` 자체가 프로젝트
    /// 폴더이므로 컨테이너는 `root` 여야 하는데, 이 사본은 그 경우에도 `backgrounds` 를 골라
    /// 컨테이너를 한 칸 깊게 잡았다(그러면 그 프로젝트 자신은 후보에서 사라진다).
    /// 설치본·동봉 도달 0건(두 트리에 `backgrounds` 라는 이름의 프로젝트 폴더가 없다) —
    /// 그래서 주석과 코드가 갈린 채로 남아 있었다. 이제 **사본을 지우고 형제 함수를 부른다.**
    static func sceneContainer(root: String) -> URL {
        WallpaperCompatibilityAnalyzer.projectContainerURL(for: URL(fileURLWithPath: NSString(string: root).expandingTildeInPath))
    }

    struct SceneDiscovery {
        var folders: [URL] = []
        var excludedProjects: [String: String] = [:]
    }

    static func sceneFolders(root: String, matchingIDs: Set<String>? = nil) -> [URL] {
        discoverScenes(root: root, matchingIDs: matchingIDs).folders
    }

    /// Readable metadata decides the type, even when a video has a stale scene.pkg.
    /// When the type cannot be read, keep recognizable scene sources for the failure log.
    static func discoverScenes(root: String, matchingIDs: Set<String>? = nil) -> SceneDiscovery {
        let base = sceneContainer(root: root)
        let fm = FileManager.default
        func hasMetadata(_ url: URL) -> Bool {
            fm.fileExists(atPath: url.appendingPathComponent("project.json").path)
        }
        func hasSceneSource(_ url: URL) -> Bool {
            ScenePackage.legacyPackageURL(in: url) != nil || ["scene.json", "gifscene.json"].contains { name in
                guard let file = WallpaperPathSecurity.containedFileURL(name, root: url) else { return false }
                return (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            }
        }

        var folders: [URL]
        if hasMetadata(base) || hasSceneSource(base) {
            folders = [base]
        } else {
            folders = (try? WallpaperCompatibilityAnalyzer.projectFolders(in: base)) ?? []
            let children = (try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: [.isDirectoryKey],
                                                        options: [.skipsHiddenFiles])) ?? []
            // A known project's folder still exists after losing its metadata. Comparing it
            // must report a regression, even if there are no remaining scene files.
            for child in children where matchingIDs?.contains(child.lastPathComponent) != false {
                guard (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                      !hasMetadata(child) else { continue }
                if matchingIDs != nil || hasSceneSource(child) {
                    folders.append(child)
                }
            }
        }
        var discovery = SceneDiscovery()
        for folder in folders.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let id = folder.lastPathComponent
            if let matchingIDs {
                // A changed type or unreadable project is a regression for an existing entry.
                if matchingIDs.contains(id) { discovery.folders.append(folder) }
                continue
            }
            do {
                let raw = try ProjectJSONParser.readObject(in: folder)
                let project = ProjectJSONParser.parse(json: raw, folderURL: folder)
                if project.type == .scene { discovery.folders.append(folder) }
                else { discovery.excludedProjects[id] = "type=\(project.type.storageString)" }
            } catch {
                if hasSceneSource(folder) { discovery.folders.append(folder) }
                else { discovery.excludedProjects[id] = "project.json: \(error), no recognizable scene source" }
            }
        }
        return discovery
    }

    // MARK: 단일 캡처(마운트 → 고정조건 렌더 → 256×144 PNG)

    /// 프레임을 내면 .pixels(정규화 RGBA + PNG경로), 픽셀이 없으면(비디오-백드 등) .empty.
    /// 마운트 스로우는 호출자로 전파(→ failures 버킷). captureTimes 가 복수면 한 마운트에서 전부 렌더해
    /// tmp 에 frame_t<초>.png 로 남기고(진단용, runCapture 가 골라 복사), 반환값은 항상 primaryCaptureTime
    /// 프레임 하나 — 기본 경로(오버라이드 없음)에선 종전과 완전히 동일한 단일 프레임 캡처.
    static func captureFrame(project: WallpaperProject, into tmp: URL, scriptsEnabled: Bool = false) throws -> Frame {
        // F2-puppet①: tmp 는 runCapture 호출 전체(전 씬 + self-check 2차 캡처)에 걸쳐 재사용되는 PID-스코프
        // 고정 경로 — 이번 호출이 특정 시각의 프레임을 못 내면(writeFramePNG 실패) 그 파일명 자리에 "이전
        // 씬/이전 호출"이 남긴 동명 PNG가 그대로 남아 있을 수 있다. 매 호출 시작에 이번에 요청한 시각들의
        // 예상 파일명을 먼저 지워 "이번 호출이 실제로 쓴 파일만" 아래서 보이게 한다.
        let fm = FileManager.default
        for t in captureTimes {
            try? fm.removeItem(at: tmp.appendingPathComponent(OffscreenCapture.frameFileName(for: t, among: captureTimes)))
        }
        let urls = try MainActor.assumeIsolated {
            try OffscreenCapture.scene(project: project, width: thumbW, height: thumbH,
                                       times: captureTimes, toDir: tmp, scriptsEnabled: scriptsEnabled)
        }
        let primaryName = OffscreenCapture.frameFileName(for: primaryCaptureTime, among: captureTimes)
        guard let png = urls.first(where: { $0.lastPathComponent == primaryName }),
              let rgba = pngToRGBA(png, width: thumbW, height: thumbH) else { return .empty }
        return .pixels(rgba, png: png)
    }

    /// PNG → width×height RGBA8(premultipliedLast) 정규화 바이트. 캡처/비교가 동일 경로로 로드해야 diff 가 일관.
    /// F147: 원본 PNG 픽셀 크기가 요청 크기와 다르면(캡처 경로 해상도 버그 등) 조용히 리스케일해 삼키지
    /// 않고 stderr 경고 — diff 수학 자체는 항상 같은 길이 배열끼리 비교해야 하므로 리샘플은 유지하되
    /// 불일치 사실만 드러낸다(호출자는 이미 매니페스트 크기로 요청해 정상 caso 는 항상 일치).
    static func pngToRGBA(_ url: URL, width: Int, height: Int) -> [UInt8]? {
        guard validFrameSize(width: width, height: height),
              let img = NSImage(contentsOf: url),
              let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        if cg.width != width || cg.height != height {
            fputs("[snap] ⚠️ PNG 실제 크기(\(cg.width)x\(cg.height)) ≠ 요청 크기(\(width)x\(height)) — \(url.lastPathComponent), 강제 리스케일해 비교합니다\n", stderr)
        }
        var px = [UInt8](repeating: 0, count: width * height * 4)
        // F840: `&px` 를 CGContext(data:) 에 넘기면 inout 로 만든 임시 포인터가 호출 밖으로
        // 새어나간다(UB — 유효 수명이 생성 호출 뿐인데 컨텍스트가 draw 까지 붙잡는다).
        // 형제(ArtworkColors.palette · TexDecoder.draw · TextRasterizer.render)와 동일 형태.
        // [2026-08-27] 여기는 **골든 비교의 기준선 로더**다 — 조용히 어긋난 픽셀이 회귀 판정에
        // 그대로 들어간다. F840 이 형제 넷을 고칠 때 빠져 있었다.
        let ok = px.withUnsafeMutableBytes { ptr -> Bool in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(data: base, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .none   // 1:1 이라 무관하나 결정성 위해 고정
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard ok else { return nil }
        return px
    }

    // MARK: --capture (자기-일관 셀프체크 포함 → 결정/비결정 자동 분류)

    /// 셀프체크 패스를 별도 프로세스로 실행한다. 호출부가 이 함수 하나를 거치므로 테스트에서
    /// 실제 새 PID와 경로 인자 보존을 검증할 수 있다.
    ///
    /// **⚠️ 벽시계 상한이 없다**(r3-O4). `waitUntilExit()` 만 쓰므로 자식이 걸리면 영구 블록이다.
    /// 리포의 `Process()` 7자리 중 이 자리 · 아래 `gitSHA()` · `AppDelegate` 의 헬퍼 기동
    /// **3자리**가 무상한이고, 나머지 4자리(`FFmpegConverter.runOnce` ·
    /// `NowPlayingProvider` · `ZipImporter` · `SteamCmdDownloader`)는 timeout 을 받는다.
    /// 재현: `grep -rn 'Process()' Sources` → 7, 각 자리 앞뒤에서 `timeout` 유무 확인.
    ///
    /// 여기는 **의도적으로** 남긴다: 이 경로는 개발자가 손으로 돌리는 코퍼스 캡처 CLI 이고
    /// (`--capture` 셀프체크), 자식이 부모와 같은 실행파일이라 걸리면 Ctrl-C 가 정답이다.
    /// 상한을 붙이면 대형 코퍼스(수백 씬)의 정상 실행을 잘라 거짓 실패를 만든다.
    /// 앱 수명주기 안에서 도는 자리(`AppDelegate`)에는 같은 논리가 성립하지 않는다 — 그쪽은
    /// 이 레인 소유가 아니라 보고서로 넘긴다.
    static func launchSelfCheckPass(executableURL: URL, root: String, outDir: URL,
                                    sceneIDs: [String] = [], scriptsEnabled: Bool = false) throws -> Int32 {
        let process = Process()
        process.executableURL = executableURL
        // The helper consumes everything after the two paths as literal scene IDs.
        process.arguments = (scriptsEnabled ? ["--scripts"] : []) + [selfCheckPassFlag, root, outDir.path] + sceneIDs
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    static func selfCheckPassExitCode(failures: [String], empties: [String]) -> Int32 {
        failures.isEmpty && empties.isEmpty ? 0 : 1
    }

    /// 부모 `runCapture`가 결정성 판정에 사용할 독립 캡처 한 벌을 만든다.
    /// 장면마다 프로세스를 띄우지 않고 한 helper 프로세스가 정렬된 코퍼스를 한 번 순회한다.
    public static func runSelfCheckPass(root: String, outDir: URL, sceneIDs: [String] = [],
                                        scriptsEnabled: Bool = false) -> Int32 {
        guard validateCaptureSettings() else { return 2 }
        let fm = FileManager.default
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(
            "waple_snap_self_\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        try? fm.removeItem(at: tmp)
        do {
            try fm.createDirectory(at: outDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        } catch {
            fputs("[snap self-check] 폴더 생성 실패: \(error)\n", stderr)
            return 2
        }
        defer { try? fm.removeItem(at: tmp) }

        let restore = pinRenderSettings(root: root)
        defer { restore() }
        let folders = sceneFolders(root: root, matchingIDs: sceneIDs.isEmpty ? nil : Set(sceneIDs))
        guard !folders.isEmpty else {
            fputs("[snap self-check] 씬 0개: \(root)\n", stderr)
            return 2
        }

        var failures: [String] = []
        var empties: [String] = []
        if !sceneIDs.isEmpty {
            let missing = Set(sceneIDs).subtracting(folders.map(\.lastPathComponent)).sorted()
            if !missing.isEmpty {
                failures.append(contentsOf: missing)
                fputs("[snap self-check] missing projects: \(missing.joined(separator: ","))\n", stderr)
            }
        }
        for folder in folders {
            let id = folder.lastPathComponent
            autoreleasepool {
                do {
                    let project = try ProjectJSONParser.parse(folderURL: folder)
                    guard project.type == .scene,
                          case let .pixels(_, png) = try captureFrame(project: project, into: tmp, scriptsEnabled: scriptsEnabled) else {
                        empties.append(id)
                        return
                    }
                    let destination = outDir.appendingPathComponent("\(id).png")
                    try? fm.removeItem(at: destination)
                    try fm.copyItem(at: png, to: destination)
                } catch {
                    failures.append(id)
                    fputs("[snap self-check] 캡처 실패 \(id): \(error)\n", stderr)
                }
            }
        }
        if !empties.isEmpty {
            fputs("[snap self-check] 무픽셀 \(empties.count)씬: \(empties.prefix(12).joined(separator: ","))\n", stderr)
        }
        return selfCheckPassExitCode(failures: failures, empties: empties)
    }

    static func prepareCaptureDestination(outDir: URL, label: String) throws -> URL {
        guard WallpaperPathSecurity.normalizedPathComponent(label) == label else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let destination = outDir.appendingPathComponent(label, isDirectory: true)
        // 같은 label의 재실행·동시 실행은 기존 정상 기준선을 건드리기 전에 거부한다.
        guard mkdir(destination.path, 0o755) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO,
                             userInfo: [NSFilePathErrorKey: destination.path])
        }
        return destination
    }

    public static func runCapture(root: String, outDir: URL, label: String?, scriptsEnabled: Bool = false,
                                  requireComplete: Bool = false) -> Int32 {
        guard validateCaptureSettings() else { return 2 }
        let start = Date()
        let sha = gitSHA()
        let lbl = label ?? sha
        let dst: URL
        do { dst = try prepareCaptureDestination(outDir: outDir, label: lbl) }
        catch {
            fputs("[snap] capture destination unavailable (choose a new --label): \(error)\n", stderr)
            return 2
        }
        let thumbs = dst.appendingPathComponent("thumbs", isDirectory: true)
        // 동시 실행과 중단된 실행의 프레임을 섞지 않도록 매번 별도 경로를 쓴다.
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("waple_snap_cap_\(UUID().uuidString)", isDirectory: true)
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: thumbs, withIntermediateDirectories: true)
            try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        } catch {
            fputs("[snap] capture directory creation failed: \(error)\n", stderr)
            return 2
        }
        defer { try? fm.removeItem(at: tmp) }

        let restore = pinRenderSettings(root: root)
        defer { restore() }

        let discovery = discoverScenes(root: root)
        let folders = discovery.folders
        // F520: 루트 오지정(backgrounds/단일 씬 폴더 미지정, 경로 오타 등)으로 씬 0개면 빈 매니페스트를
        // 쓰고 exit 0 → CI 가 성공으로 오인(F150/F151 이 막은 바로 그 류). 경고 후 비정상 종료.
        if folders.isEmpty {
            fputs("[snap] ⚠️ 씬 0개 — root 가 개발 루트/backgrounds/단일 씬 폴더 중 하나인지 확인: \(root)\n", stderr)
            // Preserve an explicit reason even when every discovered project was excluded.
            if discovery.excludedProjects.isEmpty { return 2 }
        }

        // 결정성 셀프체크는 반드시 새 프로세스에서 캡처한다. 같은 프로세스 재마운트는
        // 프로세스별 RNG/해시 시드와 정적 캐시를 공유해 실행 간 차이를 검출하지 못한다.
        let selfCheckDir = tmp.appendingPathComponent("self-check", isDirectory: true)
        if !folders.isEmpty {
            try? fm.removeItem(at: selfCheckDir)
            try? fm.createDirectory(at: selfCheckDir, withIntermediateDirectories: true)
            let helperPath = ProcessInfo.processInfo.environment["WAPLE_SNAPSHOT_HELPER"]
                ?? CommandLine.arguments[0]
            do {
                let status = try launchSelfCheckPass(
                    executableURL: URL(fileURLWithPath: helperPath).standardizedFileURL,
                    root: root,
                    outDir: selfCheckDir, scriptsEnabled: scriptsEnabled)
                if status != 0 {
                    fputs("[snap] ⚠️ 별도 프로세스 셀프체크 패스 exit \(status) — 산출된 프레임만 판정에 사용합니다\n", stderr)
                }
            } catch {
                // 독립 캡처를 못 했다면 결정적이라고 낙관하지 않는 보수적 방향이다.
                fputs("[snap] ⚠️ 별도 프로세스 셀프체크 시작 실패: \(error)\n", stderr)
            }
        }
        var entries: [SnapshotEntry] = [], empties: [String] = []
        var failureReasons: [String: String] = [:]
        var nonDet: [String] = []
        let canonicalNames = Set(folders.map { "\($0.lastPathComponent).png" })
        // H13(2026-09-01): 셀프체크 2차 캡처가 실제로 픽셀을 낸 씬 수. 아래 하한의 모집단이다.
        var selfChecked = 0

        for folder in folders {
            let id = folder.lastPathComponent
            autoreleasepool {
                do {
                    let project = try ProjectJSONParser.parse(folderURL: folder)
                    guard case let .pixels(rgba1, png1) = try captureFrame(project: project, into: tmp, scriptsEnabled: scriptsEnabled) else {
                        empties.append(id); return
                    }
                    warnIfSolidEndpoint(rgba1, id: id)
                    // 썸네일 복사는 2차 캡처 전에 — 캡처 파일명이 고정(frame_t6.0.png)이라 셀프체크가
                    // png1 을 덮어쓰면 썸네일(2차)과 manifest hash/meanLuma(1차 rgba1)가 영구 불일치.
                    do { try fm.copyItem(at: png1, to: thumbs.appendingPathComponent("\(id).png")) }
                    catch {
                        failureReasons[id] = "thumbnail: \(error)"
                        fputs("[snap] 썸네일 복사 실패 \(id): \(error)\n", stderr)
                        return
                    }
                    // F2-puppet①: WAPLE_CAPTURE_TIME 로 다중 시각을 지정했으면 진단용 부가 프레임을
                    // <id>_t<초>.png 로 thumbs/ 옆에 남긴다(매니페스트 entry/self-check 은 캐논 1장만 —
                    // 스키마 불변). 셀프체크(2차 캡처)가 tmp 를 덮어쓰기 전에 먼저 복사해야 한다.
                    if captureTimes.count > 1 {
                        for t in captureTimes where t != primaryCaptureTime {
                            let name = OffscreenCapture.frameFileName(for: t, among: captureTimes)
                            let src = tmp.appendingPathComponent(name)
                            guard fm.fileExists(atPath: src.path) else { continue }
                            let diagnosticName = id + String(name.dropFirst("frame".count))
                            guard !canonicalNames.contains(diagnosticName) else { continue }
                            let dst = thumbs.appendingPathComponent(diagnosticName)
                            try? fm.copyItem(at: src, to: dst)
                        }
                    }
                    // 셀프체크: 위에서 독립 WapleCompat 프로세스가 산출한 같은 씬의 프레임과 대조한다.
                    //
                    // **[정정 2026-09-01] 이 필드가 답하는 축을 과장해 적고 있었다.**
                    // 종전 주석은 "이제 … `deterministic`이 실행 간 재현성을 답한다" 였다. 이 저장소
                    // 자신의 통제 실험이 그 반대를 이미 확정해 뒀다 —
                    // `spec/golden/gate-analysis.json` 의 `oracle.gate.selfCheckIsIntraProcess`
                    // (`empiricalClaimResolved.controlledProbe`: 같은 날 별도 프로세스 2회 캡처
                    // runA/runB 각 170종 → **차이 0종**; `status`: "축이 '실행 간'이 아니라
                    // **'세션 간'** 이다 — 같은 세션 안에서는 프로세스를 갈라도 전 코퍼스가 비트동일").
                    // 즉 프로세스 분리는 **같은 세션 안에서는 그 29종을 원리적으로 못 잡는다.**
                    // 이 필드가 실제로 답하는 것은 "같은 세션 안에서 두 프로세스가 같은 픽셀을
                    // 내는가" 다. 세션을 건너뛴 재현성(불안정 29종, `oracle.nondet.unstableSet`)은
                    // 여기서 재지 못하며 커밋된 기준선 대조에서만 드러난다.
                    // 프로세스 분리 자체는 유지한다 — 정본의 `fixDirection` 이 지시한 방향이고
                    // 프로세스 내 재마운트보다 좁게 틀리지 않는다. 다만 **잡는다고 적지 않는다.**
                    // F522: 스키마 규약(SnapshotEntry.selfMaxDiff "셀프체크 안 했으면 -1")에 맞춰 2차 캡처가
                    // 픽셀을 내지 못하면 -1 유지 — 종전엔 0 이 기록돼 "실행했는데 최대차 0"과 구분 불가였다.
                    var deterministic = true, selfMax = -1, note: String? = nil
                    let selfCheckPNG = selfCheckDir.appendingPathComponent("\(id).png")
                    if let rgba2 = pngToRGBA(selfCheckPNG, width: thumbW, height: thumbH) {
                        selfChecked += 1
                        let sd = diffRGBA(rgba1, rgba2)
                        selfMax = sd.maxAbsDiff
                        deterministic = passes(sd, .selfConsistent)
                        if !deterministic { note = "self-diff mean=\(String(format: "%.2f", sd.meanAbsDiff)) frac=\(String(format: "%.4f", sd.fracExceeding))"; nonDet.append(id) }
                    } else {
                        deterministic = false; note = "cross-process capture unavailable"; nonDet.append(id)
                    }
                    entries.append(SnapshotEntry(id: id, width: thumbW, height: thumbH,
                                                 hash: fnv1a(rgba1), meanLuma: meanLuma(rgba: rgba1),
                                                 deterministic: deterministic, selfMaxDiff: selfMax, note: note))
                } catch {
                    let stage = error is ProjectParseError ? "project.json" : "mount"
                    failureReasons[id] = "\(stage): \(error)"
                    fputs("[snap] \(stage) FAILED \(id): \(error)\n", stderr)
                }
            }
        }

        let failures = failureReasons.keys.sorted()
        let manifest = SnapshotManifest(
            gitSHA: sha, label: lbl, thumbWidth: thumbW, thumbHeight: thumbH,
            captureTime: primaryCaptureTime, createdAt: ISO8601DateFormatter().string(from: Date()),
            entries: entries.sorted { $0.id < $1.id }, empties: empties.sorted(), failures: failures,
            activeDebugGates: activeDebugGates(), failureReasons: failureReasons,
            excludedProjects: discovery.excludedProjects, scriptsEnabled: scriptsEnabled)
        do {
            try manifest.encoded().write(to: dst.appendingPathComponent("manifest.json"))
        } catch {
            fputs("[snap] manifest write failed: \(error)\n", stderr); return 2
        }

        let det = entries.count - nonDet.count
        let dt = Date().timeIntervalSince(start)
        print("""
        [snap capture] \(lbl)  (git \(sha))  SceneScript=\(scriptsEnabled ? "on" : "off")
          scenes=\(folders.count)  captured=\(entries.count)  empty=\(empties.count)  failed=\(failures.count)  excluded=\(discovery.excludedProjects.count)
          determinism: 결정 \(det) / 비결정 \(nonDet.count)\(nonDet.isEmpty ? "" : "  " + nonDet.prefix(12).joined(separator: ","))
          셀프체크 성립: \(selfChecked)/\(entries.count) (2차 캡처가 픽셀을 낸 씬)
          empties(범위 밖 비디오-백드 추정 포함): \(empties.prefix(20).joined(separator: ","))\(empties.count > 20 ? " …+\(empties.count - 20)" : "")
          elapsed=\(String(format: "%.1f", dt))s  →  \(dst.path)
        """)
        if !failures.isEmpty { fputs("[snap] ⚠️ \(failures.count) 씬 캡처 실패: \(failures.joined(separator: ","))\n", stderr) }
        if requireComplete && !empties.isEmpty {
            fputs("[snap] --require-complete: no canonical frame for \(empties.joined(separator: ", "))\n", stderr)
            return 2
        }

        // **H13(2026-09-01) 셀프체크 모집단 하한.**
        // helper가 만든 프레임이 없으면 selfMaxDiff=-1로 저장한다. 비교는 이 항목에
        // 엄격 임계를 쓰지만 기준선의 결정성을 확인하지 못한 사실은 여전히 남는다.
        //
        // 90% 인 이유는 `SnapshotCompare.runCompare` 의 compared 하한과 같다 — 판정 임계가
        // 아니라 **하네스 온전성** 기준이라 느슨해도 잡으려는 것(전건/대량 소실)을 놓치지 않는다.
        // 정수 산술로 쓴다(비율을 Double 로 냈다가 되돌리면
        // `scripts/spec/check_int_narrowing.py` 가 막는 부류가 된다).
        let minSelfCheckedPercent = requireComplete ? 100 : 90
        if !entries.isEmpty, selfChecked * 100 < entries.count * minSelfCheckedPercent {
            let pct = selfChecked * 100 / entries.count
            fputs("[snap] ❌ 셀프체크가 \(selfChecked)/\(entries.count) (\(pct)%) 씬에서만 성립 — "
                  + "하한 \(minSelfCheckedPercent)% 미만. 별도 프로세스 셀프체크 helper 가 못 떴거나 "
                  + "중간에 죽었다(WAPLE_SNAPSHOT_HELPER 확인). 결정성 검증 범위가 부족해 "
                  + "기준선으로 사용할 수 없습니다.\n", stderr)
            return 2
        }
        guard !entries.isEmpty || !failures.isEmpty else {
            fputs("[snap] no scenes produced a canonical frame\n", stderr)
            return 2
        }
        return failures.isEmpty ? 0 : 1
    }

    // MARK: 공용 설정 핀(base-assets + fitMode + 스크립트 결정성) — GT 하니스와 동일 규약
    //
    // [2026-08-26] 여기 남은 넷은 전부 **프로세스 전역 설정**이다. 포인터 핀은 인스턴스 성질이라
    // 아래 본문 주석의 근거로 `captureFrame` 쪽 인스턴스 대입으로 옮겼다.

    static func pinRenderSettings(root: String) -> () -> Void {
        // Assigning the resolved value back to the caller would persist automatic choices
        // as explicit preferences. Keep all writes in a short-lived CLI suite instead.
        let originalRender = SceneRenderSettings.defaults
        let originalAssets = BaseAssetsSettings.defaults
        let rootURL = URL(fileURLWithPath: NSString(string: root).expandingTildeInPath, isDirectory: true).standardizedFileURL
        let assets = DeepScan.assetsDirectory(for: rootURL)
        let suite = "waple.capture.\(UUID().uuidString)"
        let pinned = UserDefaults(suiteName: suite)!
        SceneRenderSettings.defaults = pinned
        BaseAssetsSettings.defaults = pinned
        SceneRenderSettings.fitMode = fitMode
        BaseAssetsSettings.baseAssetsDirectory = assets
        let oldEpoch = TextScriptEngine.captureDateEpochMillis
        TextScriptEngine.captureDateEpochMillis = captureEpochMillis
        let oldRandomSeed = TextScriptEngine.captureRandomSeed
        TextScriptEngine.captureRandomSeed = captureRandomSeed
        // [2026-08-26] ~~포인터 핀(2026-08-02) — 이걸 안 하면 캡처 시점의 **실제 마우스 커서 위치**가
        // g_PointerPosition 으로 들어가 픽셀에 구워진다. 중앙 고정 = 마우스 미구동 규약.~~
        // → **포인터 핀만 여기서 뺐다.** 이유는 이 함수가 핀하는 나머지와 성질이 다르기 때문이다:
        // fitMode·base-assets·TextScriptEngine 2종은 **프로세스 전역 설정**이라 전역 핀이 맞지만,
        // 포인터 핀이 게이트하는 것은 **렌더러 인스턴스 하나**의 라이브 모니터 설치 여부다.
        // 전역으로 두면 캡처가 핀을 쥔 수 초 동안 마운트되는 **라이브** 씬까지 게이트되고
        // (커서 반응이 다음 재마운트까지 사망), 백그라운드 캡처의 쓰기와 메인 액터의 읽기가
        // 레이스를 이룬다. 이제 하네스가 만든 렌더러에 직접 대입한다(`captureFrame` 위 · 근거는
        // `SceneRenderer` 클래스 선언의 [2026-08-26 정정] 문단). 핀 **값**은 위 `capturePointerUV` 상수 그대로다.
        //
        // 이 파일 밖 도달점이 하나 있었다 — `ProfilePipeline.runProfile` 은 이 함수를 부른 뒤
        // `SceneRenderer()` 를 직접 만든다(ProfilePipeline.swift). 종전엔 그 인스턴스가 이 전역
        // 핀을 공짜로 받았는데, 전역을 없애면 **그 파일이 전역 이름을 한 번도 안 쓰기 때문에
        // 컴파일은 통과하고 핀만 조용히 사라진다.** 같은 커밋에서 생성 직후 명시 대입을 넣어 막았다.
        //
        // 그래서 규약을 여기 못 박는다: **`SceneRenderer` 를 직접 만드는 캡처 하네스는 생성 직후
        // `r.capturePointerUV` 를 대입해야 한다.** 이 함수는 더 이상 그것을 대신해 주지 않는다 —
        // 여기가 거는 것은 fitMode·base-assets·captureEpoch·randomSeed 넷뿐이다.
        // 현재 도달점은 셋: `captureFrame`(아래) · `ProfilePipeline.runProfile` · `AppDelegate.captureSceneStill`.
        return {
            SceneRenderSettings.defaults = originalRender
            BaseAssetsSettings.defaults = originalAssets
            pinned.removePersistentDomain(forName: suite)
            TextScriptEngine.captureDateEpochMillis = oldEpoch
            TextScriptEngine.captureRandomSeed = oldRandomSeed
        }
    }

    /// F145: 렌더 출력을 변형하는 WAPLE_* 디버그 게이트(mount/encode 시 ProcessInfo 에서 라이브로 읽힘 —
    /// pinRenderSettings 가 핀하는 fitMode/base-assets/captureEpoch 와 달리 이들은 캡처 파이프라인이
    /// 중화하지 않는다) 중 현재 활성인 것만 이름을 모아 매니페스트에 기록. 캡처 당시 상태를 남겨야
    /// runCompare 가 베이스라인과의 게이트 불일치(=오염 가능성)를 사후에라도 경고할 수 있다.
    static func activeDebugGates() -> [String] {
        let env = ProcessInfo.processInfo.environment
        var active: [String] = []
        if env["WAPLE_NO_BLOOM"] != nil { active.append("WAPLE_NO_BLOOM") }
        if let v = env["WAPLE_LAYER_TRUNC"], Int(v) != nil { active.append("WAPLE_LAYER_TRUNC=\(v)") }
        if let v = env["WAPLE_MP_TRUNC"], Int(v) != nil { active.append("WAPLE_MP_TRUNC=\(v)") }
        if let v = env["WAPLE_EFFECT_SKIP"], !v.isEmpty { active.append("WAPLE_EFFECT_SKIP=\(v)") }
        if env["WAPLE_DISABLE_TRANSLATED"] == "1" { active.append("WAPLE_DISABLE_TRANSLATED=1") }
        if env["WAPLE_BC_NATIVE"] == "0" { active.append("WAPLE_BC_NATIVE=0") }
        // F2-puppet 지적: WAPLE_CAPTURE_TIME(위 captureTimes)도 캡처 시각을 바꿔 diff 결과를 좌우하는
        // 렌더-변형 게이트인데 이 목록에 빠져 있으면 runCompare 의 F145 게이트 불일치 경고와 매니페스트의
        // activeDebugGates 기록 양쪽에서 누락된다. fallback([captureT])과 실제로 다를 때만 등재해
        // "값은 있지만 기본값과 같아 무효과"인 경우를 활성으로 오표기하지 않는다.
        if env["WAPLE_CAPTURE_TIME"] != nil, captureTimes != [captureT] {
            active.append("WAPLE_CAPTURE_TIME=\(captureTimes.map { "\($0)" }.joined(separator: ","))")
        }
        return active.sorted()
    }

    /// cwd 의 git HEAD 단축 sha(레이블 기본값용 — 코드 리포 버전이 의도, 코퍼스 root 와 무관).
    /// 리포 밖에서 실행하면 "unknown" — 그럴 땐 --label 로 지정.
    static func gitSHA() -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["rev-parse", "--short", "HEAD"]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "unknown" }
        p.waitUntilExit()
        let s = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return s.isEmpty ? "unknown" : s
    }
}
