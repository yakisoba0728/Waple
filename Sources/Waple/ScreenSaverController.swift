import AppKit
import WapleCore
import WapleRender

// 화면보호기 연동(feat/screensaver).
// 순수 결정 로직(ScreenSaverLogic — moduleDict 조립/설치 경로/대상 동영상)과
// 부수효과(ScreenSaverController — 설치/선택/해제/설정 열기)를 분리해 로직을 WapleAppTests 에서 검증한다.
// 상태는 전부 CFPreferences 에 있으므로 둘 다 인스턴스 없는 enum 이다.

/// 시스템 화면보호기 설정을 쓰기 전에 설치 위치와 비디오 설정을 결정한다.
enum ScreenSaverLogic {
    static let saverName = "Waple"
    /// 화면보호기(AVFoundation)가 확실히 재생하는 컨테이너 — WapleSaverView.m 의 목록과 일치해야 한다.
    static let videoExtensions: Set<String> = ["mp4", "mov", "m4v"]

    /// com.apple.screensaver 도메인의 moduleDict 값(어떤 화면보호기를 쓸지 시스템에 지정).
    static func moduleDict(installedPath: String) -> [String: Any] {
        ["moduleName": saverName, "path": installedPath, "type": 0]
    }

    /// 설치 목적지: <Screen Savers 디렉터리>/Waple.saver
    static func installDestination(screenSaversDirectory: URL) -> URL {
        screenSaversDirectory.appendingPathComponent("\(saverName).saver")
    }

    /// The three values are synchronized together; changing non-video backgrounds preserves the last video.
    static func videoConfiguration(
        for projects: [WallpaperProject],
        preparedVideoURLs: [URL: URL] = [:],
        fitMode: FitMode,
        rate: (String) -> Float,
        isRegularFile: (URL) -> Bool = {
            (try? $0.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
        }
    ) -> [String: Any]? {
        for project in projects where project.type == .video {
            guard let source = WallpaperPathSecurity.containedFileURL(project.fileName, root: project.folderURL)
            else { continue }
            let url = preparedVideoURLs[source.standardizedFileURL] ?? source
            guard url.isFileURL, videoExtensions.contains(url.pathExtension.lowercased()), isRegularFile(url)
            else { continue }
            let speed = rate(project.id)
            let safeRate = speed.isFinite ? max(VideoSettings.minRate, min(VideoSettings.maxRate, speed)) : 1
            return ["videoPath": url.path, "videoFitMode": fitMode.rawValue, "videoPlaybackRate": NSNumber(value: safeRate)]
        }
        return nil
    }

    /// enable 시 현재 시스템 선택(moduleDict)을 백업해 둘지 판정.
    /// 사용자의 실제 화면보호기일 때만 true — disable 이 이 백업을 원복한다.
    /// 이미 Waple(재활성)이면 첫 enable 때 만든 원본 백업을 덮어쓰지 않도록 false,
    /// 선택 없음(nil)이면 복원=제거가 원상("없음")복구이므로 백업 불필요 → false.
    static func shouldBackup(current: [String: Any]?) -> Bool {
        guard let current else { return false }
        return (current["moduleName"] as? String) != saverName
    }

    /// F489: enable 시 옛 백업을 폐기해야 하는가 — 현재 선택이 '없음'(nil)일 때만.
    /// Waple 활성 중 사용자가 시스템 설정에서 직접 선택을 해제한 뒤 재활성한 경우로, 최초 enable 때의
    /// 옛 백업은 스테일이다(그대로 두면 disable 이 '없음'이 아니라 옛 saver 를 복원한다). Waple 자신이
    /// 선택돼 있으면(재활성) 기존 백업 유지 → false, 다른 saver 면 shouldBackup 이 새로 덮어씀 → false.
    static func shouldDiscardBackup(current: [String: Any]?) -> Bool {
        current == nil
    }

    /// F489: disable 시 백업 원복 가능 여부 — 현재 시스템 선택이 Waple 일 때만 true. enable→disable
    /// 사이 사용자가 시스템 설정에서 직접 다른 saver/'없음'으로 바꿨다면 그 최신 선택을 존중해
    /// 옛 백업으로 덮어쓰지 않는다.
    static func shouldRestoreBackup(current: [String: Any]?) -> Bool {
        (current?["moduleName"] as? String) == saverName
    }
}

/// 시스템 설정과 앱 백업은 서로 다른 CFPreferences 도메인이다.
/// 두 쓰기의 순서와 재시도는 실제 사용자 설정을 바꾸지 않고도 검증할 수 있어야 한다.
struct ScreenSaverSelection {
    enum Field { case system, backup }
    typealias Selection = [String: Any]
    let read: (Field) throws -> Selection?
    let write: (Field, Selection?) -> Bool

    enum Failure: LocalizedError {
        case read, backup, selection, cleanup, playback

        var errorDescription: String? {
            switch self {
            case .read:
                return NSLocalizedString("기존 화면보호기 설정을 읽을 수 없습니다.", comment: "화면보호기 읽기 실패")
            case .backup:
                return NSLocalizedString("기존 화면보호기를 백업할 수 없어 변경하지 않았습니다.", comment: "백업 실패")
            case .selection:
                return NSLocalizedString("시스템 화면보호기 선택을 저장하지 못했습니다. 다시 시도하세요.", comment: "시스템 설정 실패")
            case .cleanup:
                return NSLocalizedString("기존 화면보호기 백업을 정리하지 못했습니다.", comment: "백업 정리 실패")
            case .playback:
                return NSLocalizedString("화면보호기 재생 설정을 저장하지 못했습니다.", comment: "화면보호기 재생 설정 실패")
            }
        }
    }

    func enable(installedPath: String) throws {
        let current = try read(.system)
        if ScreenSaverLogic.shouldBackup(current: current) || ScreenSaverLogic.shouldDiscardBackup(current: current) {
            guard write(.backup, current) else { throw Failure.backup }
        }
        guard write(.system, ScreenSaverLogic.moduleDict(installedPath: installedPath)) else {
            throw Failure.selection
        }
    }

    func disable() throws {
        let backup = try read(.backup)
        if ScreenSaverLogic.shouldRestoreBackup(current: try read(.system)) {
            guard write(.system, backup) else { throw Failure.selection }
        }
        if backup != nil, !write(.backup, nil) { throw Failure.cleanup }
    }
}

/// 설치/선택/해제 부수효과. 메뉴 토글과 AppDelegate.apply 훅에서 호출한다.
enum ScreenSaverController {
    // 아래 넷은 **저장 프로퍼티가 아니라 계산 프로퍼티**다. `CFString` 은 Sendable 이 아니라
    // `static let` 으로 두면 "비-Sendable 타입의 전역 가변 상태" 경고가 붙는데(엄격 동시성),
    // 값이 전부 리터럴 브리지라 매번 새로 만들어도 되고 그러면 공유 상태 자체가 없어진다.
    // `nonisolated(unsafe)` 로 덮는 것보다 이쪽이 정직하다 — 실제로 공유할 이유가 없는 상수다.
    // 브리지 비용은 무시할 수준이다(호출 자체가 CFPreferences 디스크 I/O).

    /// saver 가 읽는 앱→saver 공유 도메인(~/Library/Preferences/kr.yaki.waple.saver.plist).
    private static var saverDomain: CFString { "kr.yaki.waple.saver" as CFString }
    /// 시스템 화면보호기 선택 도메인(ByHost).
    private static var systemDomain: CFString { "com.apple.screensaver" as CFString }
    private static var moduleDictKey: CFString { "moduleDict" as CFString }
    /// enable 이 덮어쓰기 전에 사용자의 원래 화면보호기 선택을 보관하는 키(앱 소유 도메인).
    private static var backupKey: CFString { "backupModuleDict" as CFString }

    private static func location(_ field: ScreenSaverSelection.Field) -> (key: CFString, domain: CFString, host: CFString) {
        switch field {
        case .system: return (moduleDictKey, systemDomain, kCFPreferencesCurrentHost)
        case .backup: return (backupKey, saverDomain, kCFPreferencesAnyHost)
        }
    }

    private static var selection: ScreenSaverSelection {
        ScreenSaverSelection(read: { field in
            let key = location(field)
            guard CFPreferencesSynchronize(key.domain, kCFPreferencesCurrentUser, key.host) else {
                throw ScreenSaverSelection.Failure.read
            }
            guard let raw = CFPreferencesCopyValue(key.key, key.domain, kCFPreferencesCurrentUser, key.host) else {
                return nil
            }
            guard let value = raw as? [String: Any] else { throw ScreenSaverSelection.Failure.read }
            return value
        }, write: { field, value in
            let key = location(field)
            let prior = CFPreferencesCopyValue(key.key, key.domain, kCFPreferencesCurrentUser, key.host)
            CFPreferencesSetValue(key.key, value as CFDictionary?, key.domain, kCFPreferencesCurrentUser, key.host)
            guard CFPreferencesSynchronize(key.domain, kCFPreferencesCurrentUser, key.host) else {
                // SetValue는 동기화 전에 캐시를 바꾼다. 실패한 원복을 다음 토글이 성공으로 읽지 않게 한다.
                CFPreferencesSetValue(key.key, prior, key.domain, kCFPreferencesCurrentUser, key.host)
                return false
            }
            return true
        })
    }

    static var screenSaversDirectory: URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Screen Savers")
    }

    /// 현재 시스템에 선택된 화면보호기가 Waple 인가(메뉴 체크 상태).
    static var isSelected: Bool {
        guard let dict = CFPreferencesCopyValue(moduleDictKey, systemDomain,
                                                kCFPreferencesCurrentUser,
                                                kCFPreferencesCurrentHost) as? [String: Any] else { return false }
        return dict["moduleName"] as? String == ScreenSaverLogic.saverName
    }

    /// 켜기: ① 번들 saver 를 ~/Library/Screen Savers 로 설치(덮어쓰기)
    ///       ② 현재 배경이 동영상이면 경로 기록 ③ 백업 후 moduleDict 로 시스템 선택.
    static func enable(currentProjects: [WallpaperProject], preparedVideoURLs: [URL: URL] = [:]) throws {
        guard let bundled = Bundle.main.url(forResource: ScreenSaverLogic.saverName,
                                            withExtension: "saver") else {
            // F840: 이 문자열은 AppDelegate.toggleScreenSaverCore 의 알림에 `error.localizedDescription`
            // 으로 그대로 실려 사용자에게 보인다 — 생 리터럴이면 영어 UI 에서 사유만 한국어로 남는다
            // (그 호출부 주석이 "이 파일은 동결이라 손대지 않았다(보고)"로 남겨 둔 자리다).
            throw NSError(domain: "Waple", code: 1, userInfo: [NSLocalizedDescriptionKey:
                NSLocalizedString("앱 번들에 Waple.saver 가 없습니다 — scripts/package-app.sh 로 패키징한 앱에서 실행하세요.",
                                  comment: "화면보호기 설치 실패 — 앱 번들에 .saver 부재")])
        }
        let dest = ScreenSaverLogic.installDestination(screenSaversDirectory: screenSaversDirectory)
        try installBundle(from: bundled, to: dest)

        guard syncVideoPath(for: currentProjects, preparedVideoURLs: preparedVideoURLs) else {
            throw ScreenSaverSelection.Failure.playback
        }
        try selection.enable(installedPath: dest.path)
    }

    static func installBundle(from bundled: URL, to destination: URL) throws {
        let fm = FileManager.default
        let directory = destination.deletingLastPathComponent()
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        // 기존 번들을 건드리기 전에 같은 볼륨에 복사를 완료한다.
        let staged = directory.appendingPathComponent(".Waple-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: staged) }
        try fm.copyItem(at: bundled, to: staged)
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: staged)
        } else {
            try fm.moveItem(at: staged, to: destination)
        }
    }

    /// 끄기: 백업된 사용자 화면보호기가 있으면 원복(백업 소거), 없으면 선택 제거.
    /// 설치 파일은 남긴다(재활성 대비, 무해). enable 이 사용자 원본을 backupKey 에 보관해 둔다.
    /// F489: enable→disable 사이 사용자가 시스템 설정에서 직접 다른 saver/'없음'으로 바꿨다면
    /// 현재 선택이 Waple 이 아니므로 옛 백업으로 덮어쓰지 않고 그대로 존중한다(백업만 폐기).
    static func disable() throws {
        try selection.disable()
    }

    /// Leave the most recent video available when the user revokes the separate snapshot option.
    static func setSnapshot(_ url: URL?) -> Bool {
        CFPreferencesSetValue("snapshotPath" as CFString, url?.path as CFString?, saverDomain,
                              kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        return CFPreferencesSynchronize(saverDomain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }

    /// 현재 배경이 동영상이면 그 경로를 saver 도메인에 기록. 아니면 기존 값 유지
    /// (마지막 동영상을 계속 재생 — 검은 화면보다 낫다). AppDelegate.apply 성공 경로에서 호출.
    @discardableResult
    static func syncVideoPath(for projects: [WallpaperProject], preparedVideoURLs: [URL: URL] = [:]) -> Bool {
        guard let configuration = ScreenSaverLogic.videoConfiguration(for: projects,
            preparedVideoURLs: preparedVideoURLs, fitMode: SceneRenderSettings.fitMode,
            rate: VideoSettings.rate(id:)) else { return true }
        CFPreferencesSetMultiple(configuration as CFDictionary, ["snapshotPath"] as CFArray, saverDomain,
                                 kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        return CFPreferencesSynchronize(saverDomain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }

    /// 시스템 설정의 잠금 화면 패널 열기(화면보호기 확인/시작 대기시간 조정용).
    static func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Lock-Screen-Settings.extension"),
           NSWorkspace.shared.open(url) { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/System Settings.app"))
    }
}
