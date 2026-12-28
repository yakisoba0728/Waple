import Foundation

/// 손상된 스토어 JSON 을 덮어쓰기 전 1회 백업(rename). Library/Playlist/Monitor 스토어가 공유한다.
///
/// **[2026-09-01 r2-H20] 이 백업이 실제로 보장하는 것은 "무음 파괴를 막는다" 까지다.**
/// 남긴 `<파일>.corrupt-<ms>` 를 **다시 읽거나 사용자에게 알리는 코드는 리포 전체에 0건**이다
/// (`Sources/`·`Tests/`·`scripts/` 전수 grep). 즉 여기서 말하는 "복구 가능" 은
///   · ○ 원본 바이트가 디스크에 **남아 있다**(사용자가 Finder/터미널로 직접 꺼낼 수 있다),
///   · ○ 아래 `NSLog` 로 **경로가 콘솔에 남는다**,
///   · ✗ 앱 안에 복구 UI 도, 자동 재시도도, 알림도 **없다**
/// 는 뜻이다. 종전 문면("복구 가능한 사용자 설정의 무음 파괴를 막는다")은 앱이 복구 경로를
/// 제공하는 것처럼 읽혔다 — 복구 UI 는 `Sources/Waple` 소관이라 여기서 만들지 않고 사실만 적는다.
///
/// 백업 파일은 **누적된다**(정리·회전 코드도 없다). 반복 손상 시 스토어 디렉터리에
/// `.corrupt-*` 가 계속 쌓인다는 점도 함께 기록해 둔다.
func backupCorruptStoreFile(_ url: URL, _ corrupt: inout Bool) -> Bool {
    guard corrupt else { return true }
    // ms 해상도: 같은 초 내 재손상 시 백업 파일명 충돌 → moveItem 실패 → 원본 유실 방지.
    let backup = url.appendingPathExtension("corrupt-\(Int(Date().timeIntervalSince1970 * 1000))")
    do {
        try FileManager.default.moveItem(at: url, to: backup)
        // move 가 실제로 성공했을 때만 플래그를 내린다(F252) — 성공 전에 미리 꺼두면(종전 버그) move
        // 가 실패했을 때 원본이 여전히 백업되지 않았는데도 호출부 save() 가 곧장 덮어써 복구 가능한
        // 사용자 설정을 무음 파괴하고, 다음 save() 의 백업 재시도(새 ms 타임스탬프)까지 영구히 막았다.
        corrupt = false
        NSLog("%@", "[Waple] backed up corrupt \(url.lastPathComponent) to \(backup.path)")
        return true
    } catch {
        NSLog("%@", "[Waple] failed to back up corrupt \(url.lastPathComponent): \(error)")
        return false
    }
}

/// 스토어 파일 load 3분기 공통 규약: 파일없음=정상(최초 실행) / 읽기실패=일시적일 수 있음(loadFailed) / 성공=Data.
/// 디코드 실패(=corrupt, 타입이 제각각이라 호출자 몫)만 진짜 손상이다 — 읽기실패(권한·잠금 등)는 원본이
/// 멀쩡할 수 있으므로 corrupt 로 오판하지 않는다. loadFailed 를 세우면 호출자는 save() 를 건너뛰어,
/// 비어있는 메모리 상태로 멀쩡한 원본을 덮어쓰는 걸 막아야 한다.
func readStoreFile(_ url: URL, what: String, note: String, loadFailed: inout Bool) -> Data? {
    do { return try Data(contentsOf: url) }
    catch CocoaError.fileReadNoSuchFile {
        // 보조 저장소만 독립 사용해도 첫 쓰기가 성공해야 한다. 로드 이후 사라진 디렉터리는
        // 저장 시 임의로 다시 만들지 않는다(외장 볼륨 마운트 해제 등).
        do { try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true) }
        catch { NSLog("%@", "[Waple] cannot prepare storage for \(what): \(error)") }
        return nil
    }
    catch {
        NSLog("%@", "[Waple] \(what) unreadable — \(note): \(error)")
        loadFailed = true
        return nil
    }
}

/// 편집본의 원자적 쓰기가 성공한 뒤에만 호출자가 메모리 상태를 바꾼다.
/// 읽기 오류와 손상 원본 백업 실패는 디스크 쓰기 실패와 똑같이 UI까지 전달한다.
func saveStoreFile<Value: Encodable>(_ value: Value, at url: URL, loadFailed: Bool, corrupt: inout Bool,
                                      backup: (URL, inout Bool) -> Bool = backupCorruptStoreFile) -> Bool {
    guard !loadFailed, backup(url, &corrupt) else {
        NSLog("%@", "[Waple] preserving unreadable or unbacked original at \(url.path)")
        return false
    }
    do {
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
        return true
    } catch {
        NSLog("%@", "[Waple] save failed at \(url.path): \(error)")
        return false
    }
}

/// 모니터별 배경 할당(화면 키 → 라이브러리 엔트리 id). 미할당 화면은 전역 선택을 따른다.
/// 화면 키는 CGDirectDisplayID 문자열(앱 쪽에서 생성) — 디스플레이 재연결에도 안정적.
public final class MonitorAssignmentStore {
    private let fileURL: URL
    private let backupCorruptFile: (URL, inout Bool) -> Bool
    private var map: [String: String] = [:]
    /// 로드 시 손상(파일은 있으나 디코드 실패) 발견 → 다음 save() 가 덮어쓰기 전에 백업(데이터 손실 방지).
    private var corrupt = false
    /// 로드 시 읽기 자체가 실패(권한·잠금 등 일시적) → 원본이 멀쩡할 수 있어 save() 를 건너뛴다.
    private var loadFailed = false

    public convenience init(baseDirectory: URL) {
        self.init(baseDirectory: baseDirectory, backupCorruptFile: backupCorruptStoreFile)
    }

    /// 백업 실패 호출자 경계를 결정적으로 검증하기 위한 내부 주입점. 공개 API 는 위 convenience init 하나다.
    init(baseDirectory: URL, backupCorruptFile: @escaping (URL, inout Bool) -> Bool) {
        fileURL = baseDirectory.appendingPathComponent("monitors.json")
        self.backupCorruptFile = backupCorruptFile
        guard let data = readStoreFile(fileURL, what: "monitors.json", note: "starting empty", loadFailed: &loadFailed) else { return }
        do { map = try JSONDecoder().decode([String: String].self, from: data) }
        catch { NSLog("%@", "[Waple] monitors.json corrupt — preserving, starting empty: \(error)"); corrupt = true }
    }

    public func assignment(for screenKey: String) -> String? { map[screenKey] }

    @discardableResult
    public func setAssignment(_ entryId: String?, for screenKey: String) -> Bool {
        var next = map
        next[screenKey] = entryId
        return commit(next)
    }

    /// 현재 할당 전체(설정 UI 표시용).
    public var all: [String: String] { map }

    /// 라이브러리 제거 연동: 이 엔트리를 가리키는 화면 할당 전부 해제(orphan 정리).
    @discardableResult
    public func removeAssignments(entryId: String) -> Bool {
        commit(map.filter { $0.value != entryId })
    }

    private func commit(_ next: [String: String]) -> Bool {
        guard next != map else { return true }
        guard saveStoreFile(next, at: fileURL, loadFailed: loadFailed, corrupt: &corrupt,
                            backup: backupCorruptFile) else { return false }
        map = next
        return true
    }
}
