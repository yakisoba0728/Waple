import Foundation
import WapleCore

/// 가변 상태와 파일 교체는 lock으로 직렬화한다. 폴더 순회·파싱·북마크 생성·병합·인코딩과
/// 임시 파일 쓰기는 잠금 밖에서 한다. 준비 중 다른 편집이 끝났다면 새 인덱스에 다시 병합한다.
public final class LibraryStore: @unchecked Sendable {
    private let baseDirectory: URL
    public var storageDirectory: URL { baseDirectory }
    private let indexURL: URL
    private let lock = NSLock()
    private var current = Index(entries: [], selectedId: nil)
    private var revision = 0
    public var entries: [LibraryEntry] { lock.withLock { current.entries } }
    public var selectedId: String? { lock.withLock { current.selectedId } }
    var saveCount: Int { lock.withLock { revision } }

    private let stageIndex: @Sendable (Data, URL) throws -> Void

    public convenience init(baseDirectory: URL) {
        self.init(baseDirectory: baseDirectory, stageIndex: { try $0.write(to: $1, options: .withoutOverwriting) })
    }

    init(baseDirectory: URL, stageIndex: @escaping @Sendable (Data, URL) throws -> Void) {
        self.stageIndex = stageIndex
        self.baseDirectory = baseDirectory
        self.indexURL = baseDirectory.appendingPathComponent("library.json")
        do {
            try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        } catch {
            NSLog("%@", "[Waple] failed to create library directory at \(baseDirectory.path): \(error)")
        }
        load()
        backfillMetadataIfNeeded()
    }

    public static func defaultBaseDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return appSupport.appendingPathComponent("Waple", isDirectory: true)
    }

    private struct Index: Codable, Equatable {
        var entries: [LibraryEntry]
        var selectedId: String?
    }

    /// load() 가 손상된 인덱스를 발견하면 true. 다음 저장은 덮어쓰기 전에 원본을 백업해
    /// 복구 가능한 파일을 무음으로 파괴하는 것을 막는다.
    private var indexCorrupt = false
    /// load() 에서 읽기 자체가 실패(권한·잠금 등 일시적) → 원본이 멀쩡할 수 있어 저장을 건너뛴다.
    private var indexLoadFailed = false

    private func load() {
        guard let data = readStoreFile(indexURL, what: "library index at \(indexURL.path)",
                                       note: "starting empty", loadFailed: &indexLoadFailed) else { return }
        do {
            current = try JSONDecoder().decode(Index.self, from: data)
        } catch {
            NSLog("%@", "[Waple] library index corrupt at \(indexURL.path): \(error) — preserving file, starting empty")
            indexCorrupt = true
        }
    }

    public enum PersistenceError: Error {
        case indexUnavailable
        case indexWriteFailed(Error)
    }

    /// update는 한 번 이상 실행될 수 있다. 파일 이동·삭제와 같은 부작용은 호출 전에 별도로 준비한다.
    private func edit<Result>(_ update: (inout Index) -> Result) throws -> Result {
        guard !indexLoadFailed else { throw PersistenceError.indexUnavailable }
        while true {
            let (snapshot, version) = lock.withLock { (current, revision) }
            var next = snapshot
            let result = update(&next)
            if next == snapshot {
                // A no-op still observes a version. A concurrent removal can make an otherwise
                // identical reimport stale while project bookmarks are being resolved.
                if lock.withLock({ revision == version }) { return result }
                continue
            }

            let temp = baseDirectory.appendingPathComponent(".library-\(UUID().uuidString).tmp")
            var published = false
            defer { if !published { try? FileManager.default.removeItem(at: temp) } }
            do { try stageIndex(JSONEncoder().encode(next), temp) }
            catch { throw PersistenceError.indexWriteFailed(error) }

            published = try lock.withLock {
                guard revision == version else { return false }
                guard backupCorruptStoreFile(indexURL, &indexCorrupt) else { throw PersistenceError.indexUnavailable }
                // 같은 디렉터리의 파일을 원자적으로 교체한다. 실패하면 이전 파일과 메모리 모두 유지한다.
                guard rename(temp.path, indexURL.path) == 0 else {
                    throw PersistenceError.indexWriteFailed(NSError(domain: NSPOSIXErrorDomain, code: Int(errno)))
                }
                current = next
                revision &+= 1
                return true
            }
            if published { return result }
        }
    }

    private struct Prepared {
        let project: WallpaperProject
        let source: URL
        let bookmark: Data
        let workshopItemID: String?
        let rating: Double?

        init(_ folder: URL, workshopItemID: String? = nil, rating: Double? = nil) throws {
            project = try ProjectJSONParser.parse(folderURL: folder)
            source = folder.resolvingSymlinksInPath().standardizedFileURL
            bookmark = try folder.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            self.workshopItemID = workshopItemID
            self.rating = rating.flatMap { (0...1).contains($0) ? $0 : nil }
        }
    }

    @discardableResult
    public func importFolder(_ folderURL: URL, workshopItemID: String? = nil,
                             rating: Double? = nil) throws -> LibraryEntry {
        let initial = entries
        let candidate = try Prepared(folderURL, workshopItemID: workshopItemID, rating: rating)
        guard let entry = try merge([candidate], keepingRemovalsSince: initial).first else {
            throw CocoaError(.userCancelled)
        }
        return entry
    }

    /// 같은 실제 폴더를 다시 가져오면 설치 ID·평점·원격 ID를 보존하고 맨 뒤로 옮긴다.
    /// 이름이 같은 별도 폴더는 숫자 접미사로 구분한다. 일반 배치는 각 배경당 한 번만 순회한다.
    private func merge(_ candidates: [Prepared], reuseExisting: Bool = true,
                       keepingRemovalsSince initial: [LibraryEntry] = []) throws -> [LibraryEntry] {
        guard !candidates.isEmpty else { return [] }
        return try edit { index in
            var rows: [LibraryEntry?] = index.entries
            var positions: [String: [Int]] = [:]
            var used = Set<String>()
            var nextSuffix: [String: Int] = [:]
            func record(_ id: String, at offset: Int) {
                used.insert(id)
                guard reuseExisting else { return }
                positions[id, default: []].append(offset)
                if let separator = id.lastIndex(of: "-"), Int(id[id.index(after: separator)...]) != nil {
                    positions[String(id[..<separator]), default: []].append(offset)
                }
            }
            for (offset, existing) in index.entries.enumerated() { record(existing.id, at: offset) }

            // If a user unregisters a source after the import was requested, an optimistic retry
            // must not reinstall it under the newly freed ID. A later, explicit import is allowed.
            var removedSources = Set<URL>()
            if !initial.isEmpty && initial != index.entries {
                let retained = Set(index.entries.map(\.userStateID))
                for old in initial where !retained.contains(old.userStateID) {
                    if let folder = resolveFolderURL(for: old, refreshing: false) {
                        removedSources.insert(folder.resolvingSymlinksInPath().standardizedFileURL)
                    }
                }
            }
            let imported = candidates.compactMap { item -> LibraryEntry? in
                guard !removedSources.contains(item.source) else { return nil }
                let project = item.project
                let base = project.id
                let matching = positions[base]?.first { offset in
                    guard let prior = rows[offset] else { return false }
                    return resolveFolderURL(for: prior, refreshing: false)?
                        .resolvingSymlinksInPath().standardizedFileURL == item.source
                }
                let existing = matching.flatMap { rows[$0] }
                var id = existing?.id ?? base
                if let matching { rows[matching] = nil }
                else if used.contains(base) {
                    var suffix = nextSuffix[base] ?? 2
                    while used.contains("\(base)-\(suffix)") { suffix += 1 }
                    id = "\(base)-\(suffix)"
                    nextSuffix[base] = suffix + 1
                }
                let entry = LibraryEntry(
                    id: id, title: project.title, typeRaw: project.type.storageString,
                    fileName: project.fileName, previewName: project.previewName,
                    bookmark: item.bookmark, tags: project.tags, contentRating: project.contentRating,
                    rating: item.rating ?? existing?.rating,
                    workshopItemID: item.workshopItemID ?? existing?.workshopItemID ?? Self.steamWorkshopItemID(for: item.source),
                    installationID: existing != nil ? existing?.installationID : UUID()
                )
                record(id, at: rows.count)
                rows.append(entry)
                return entry
            }
            index.entries = rows.compactMap { $0 }
            return imported
        }
    }

    @discardableResult
    public func importParent(_ parentURL: URL) -> [LibraryEntry] {
        let initial = entries
        return importFolders(scanImportableFolders(in: parentURL), keepingRemovalsSince: initial)
    }

    /// importParent 의 1단계 — 가져올 배경 폴더 후보 나열(순수 I/O, entries/index 무접촉).
    /// F582: 백그라운드 큐에서 호출 가능(메인 스레드 동기 I/O 방지 — LibraryViewModel.importParent 가
    /// importQueue 경유로 이 단계를 백그라운드에서 돌린다).
    public func scanImportableFolders(in parentURL: URL) -> [URL] {
        let fm = FileManager.default
        // 사용자가 상위 폴더가 아니라 개별 배경 폴더(project.json 포함)를 직접 고른 경우,
        // 하위 폴더만 순회하면 아무것도 가져오지 못한다. 자신이 배경 폴더면 직접 가져온다.
        if fm.fileExists(atPath: parentURL.appendingPathComponent("project.json").path) {
            return [parentURL]
        }
        let subs = (try? fm.contentsOfDirectory(
            at: parentURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        return subs.filter { sub in
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: sub.path, isDirectory: &isDir) && isDir.boolValue
        }
    }

    /// scanImportableFolders 결과를 순서대로 가져온다.
    /// F582: 일괄 임포트는 폴더마다 저장하지 않고 마지막에 한 번만 저장한다(호출마다 전체
    /// 인덱스 재작성이 누적되는 O(n²) 방지).
    @discardableResult
    public func importFolders(_ folderURLs: [URL]) -> [LibraryEntry] {
        importFolders(folderURLs, keepingRemovalsSince: entries)
    }

    private func importFolders(_ folderURLs: [URL], keepingRemovalsSince initial: [LibraryEntry]) -> [LibraryEntry] {
        do { return try importFoldersPersisting(folderURLs, keepingRemovalsSince: initial) }
        catch {
            NSLog("%@", "[Waple] failed to commit imported folders: \(error)")
            return []
        }
    }

    /// For queued requests, supply the library snapshot taken before dispatch and folder enumeration.
    public func importFoldersPersisting(_ folderURLs: [URL],
                                        keepingRemovalsSince initial: [LibraryEntry]? = nil) throws -> [LibraryEntry] {
        let prior = initial ?? entries
        return try merge(folderURLs.compactMap { try? Prepared($0) }, keepingRemovalsSince: prior)
    }

    /// zip 을 임시 디렉터리에 풀어, 담긴 모든 배경을 가져온다(작업 4).
    /// 배경 폴더는 관리 위치(base/imported/<폴더명>)로 **이동**해 북마크가 임시 정리 후에도 유효하게 한다
    /// (importFolder 는 폴더를 그 자리에서 북마크만 하므로, 임시 해제물을 지우면 엔트리가 깨진다).
    /// `extract` 주입으로 테스트 가능(기본 ditto). 가져온 엔트리 반환.
    @discardableResult
    public func importZip(_ zipURL: URL,
                          extract: (URL, URL) throws -> Bool = ZipImporter.dittoExtract) -> [LibraryEntry] {
        guard let temp = extractZipToTemp(zipURL, extract: extract) else { return [] }
        return importExtractedZip(temp)
    }

    /// zip 해제 단계(A2 — ditto waitUntilExit 블로킹 구간을 백그라운드 큐로 넘기기 위한 분리).
    /// 스토어 상태(entries/index)를 전혀 건드리지 않으므로 백그라운드 호출이 안전하다.
    /// 성공 시 해제된 임시 디렉터리(호출자가 importExtractedZip 에 넘겨 등록·정리), 실패 시 nil(정리됨).
    public func extractZipToTemp(_ zipURL: URL,
                                 extract: (URL, URL) throws -> Bool = ZipImporter.dittoExtract) -> URL? {
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent("WapleZip-\(UUID().uuidString)", isDirectory: true)
        guard (try? fm.createDirectory(at: temp, withIntermediateDirectories: true)) != nil,
              (try? extract(zipURL, temp)) == true else {
            try? fm.removeItem(at: temp)
            return nil
        }
        return temp
    }

    /// extractZipToTemp 가 해제해 둔 임시 디렉터리의 배경들을 관리 위치로 옮겨 가져온다.
    /// temp 는 성공/실패 무관하게 항상 정리된다.
    @discardableResult
    public func importExtractedZip(_ temp: URL) -> [LibraryEntry] {
        importExtractedZipCounting(temp).imported
    }

    /// 위와 같되 **시도한 개수**를 함께 돌려준다.
    ///
    /// 성공 개수만으로는 부분 실패를 사용자에게 전할 수 없다 — zip 안에 배경이 다섯인데 셋만
    /// 들어와도 화면에는 아무 말이 없고, 왜 둘이 빠졌는지는 로그(F584)를 봐야만 알 수 있었다.
    /// 시도 수를 아는 것은 이 루프뿐이라 여기서 함께 내보낸다. 기존 반환형을 바꾸지 않으려고
    /// 메서드를 더한 것이다 — 이 타깃의 시그니처 변경은 최소로 한다.
    public func importExtractedZipCounting(_ temp: URL) -> (imported: [LibraryEntry], attempted: Int) {
        do { return try importExtractedZipPersisting(temp) }
        catch {
            NSLog("%@", "[Waple] failed to commit imported archive: \(error)")
            return ([], 0)
        }
    }

    public func importExtractedZipPersisting(_ temp: URL) throws -> (imported: [LibraryEntry], attempted: Int) {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: temp) }   // 임시 해제 작업공간 정리
        let importedDir = baseDirectory.appendingPathComponent("imported", isDirectory: true)
        let roots = ZipImporter.findProjectRoots(in: temp, fileManager: fm)
        guard !roots.isEmpty else { return ([], 0) }
        try fm.createDirectory(at: importedDir, withIntermediateDirectories: true)
        let entries = self.entries
        var candidates: [Prepared] = []
        var movedFolders: [URL] = []
        var reservedNames = Set(entries.map(\.id))
        for entry in entries {
            if let folder = resolveFolderURL(for: entry, refreshing: false),
               folder.deletingLastPathComponent().standardizedFileURL.path == importedDir.standardizedFileURL.path {
                reservedNames.insert(folder.lastPathComponent)
            }
        }
        for root in roots {
            guard let project = try? ProjectJSONParser.parse(folderURL: root) else { continue }
            // An archive can claim any workshop ID. Never replace another managed folder from its claim.
            let baseName = WallpaperPathSecurity.normalizedPathComponent(project.id) ?? root.lastPathComponent
            let name = uniqueManagedName(baseName, reservedNames: reservedNames, in: importedDir, fm: fm)
            let dest = importedDir.appendingPathComponent(name, isDirectory: true)
            do {
                try fm.moveItem(at: root, to: dest)
            } catch {
                NSLog("%@", "[Waple] failed to move \(root.path) into library: \(error) — skipping")
                continue
            }
            do {
                candidates.append(try Prepared(dest))
                movedFolders.append(dest)
                reservedNames.insert(name)
            } catch {
                NSLog("%@", "[Waple] failed to register imported folder \(dest.path): \(error) — rolling back")
                try? fm.removeItem(at: dest)
            }
        }
        do { return (try merge(candidates, reuseExisting: false), roots.count) }
        catch {
            for folder in movedFolders { try? fm.removeItem(at: folder) }
            throw error
        }
    }

    private func uniqueManagedName(_ base: String, reservedNames: Set<String>, in importedDir: URL, fm: FileManager) -> String {
        func isTaken(_ name: String) -> Bool {
            reservedNames.contains(name) || fm.fileExists(atPath: importedDir.appendingPathComponent(name).path)
        }
        guard isTaken(base) else { return base }
        var n = 2
        while isTaken("\(base)-\(n)") { n += 1 }
        return "\(base)-\(n)"
    }

    /// 이미 전환된 화면과 다음 실행에 복원할 선택을 구분한다.
    @discardableResult
    public func select(_ id: String) -> Bool {
        do { try edit { $0.selectedId = id } }
        catch {
            NSLog("%@", "[Waple] failed to save selected wallpaper: \(error)")
            return false
        }
        return true
    }

    /// 엔트리 제거(파일은 건드리지 않음 — 인덱스 등록 해제). 선택 중이었으면 선택 해제.
    /// 스토어 간 orphan 정리는 호출자(LibraryViewModel.remove)가 오케스트레이션한다.
    @discardableResult
    public func remove(id: String) -> Bool {
        do {
            try edit { index in
                index.entries.removeAll { $0.id == id }
                if index.selectedId == id { index.selectedId = nil }
            }
        } catch {
            NSLog("%@", "[Waple] failed to remove library entry: \(error)")
            return false
        }
        return true
    }

    public func resolveFolderURL(for entry: LibraryEntry) -> URL? {
        resolveFolderURL(for: entry, refreshing: true)
    }

    private func resolveFolderURL(for entry: LibraryEntry, refreshing: Bool) -> URL? {
        var stale = false
        let resolved: URL
        do {
            resolved = try URL(
                resolvingBookmarkData: entry.bookmark,
                options: [], relativeTo: nil, bookmarkDataIsStale: &stale
            )
        } catch {
            NSLog("%@", "[Waple] failed to resolve bookmark for entry \(entry.id) (\(entry.title)): \(error)")
            return nil
        }
        // macOS 가 stale 을 표시하면 북마크를 재생성·영속화해야 향후 해석 실패를 막는다.
        // F840: 그 영속화를 **다음 런루프로 미룬다**. resolveFolderURL 은 LibraryViewModel.previewState
        // 경유로 SwiftUI `body` 평가 중에 불린다 — 종전에는 그 자리에서 entries 를 변형하고
        // library.json 을 통째로 다시 쓰는 동기 디스크 I/O 가 일어났다(뷰 업데이트 중 상태 변경 +
        // 그리드 스크롤마다 쓰기). 해석 결과는 지금 그대로 돌려주고 저장만 뒤로 미루면
        // 재해석 비용도, 저장 목적(다음 실행에서의 해석 실패 방지)도 그대로다.
        if refreshing, stale, let fresh = try? resolved.bookmarkData(
            options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
            let entryId = entry.id
            let original = entry.bookmark
            DispatchQueue.main.async { [weak self] in
                guard let self, original != fresh else { return }
                do {
                    try self.edit { index in
                        guard let idx = index.entries.firstIndex(where: { $0.id == entryId }),
                              index.entries[idx].bookmark == original else { return }
                        index.entries[idx].bookmark = fresh
                    }
                } catch { NSLog("%@", "[Waple] failed to refresh bookmark for \(entryId): \(error)") }
            }
        }
        return resolved
    }

    /// 워크샵 평점 저장(0…1). 미존재 id 는 no-op.
    @discardableResult
    public func setRating(_ rating: Double, id: String) -> Bool {
        guard (0...1).contains(rating) else { return false }
        do {
            return try edit { index in
                guard let i = index.entries.firstIndex(where: { $0.id == id }) else { return false }
                index.entries[i].rating = rating
                return true
            }
        } catch {
            NSLog("%@", "[Waple] failed to save workshop rating: \(error)")
            return false
        }
    }

    private static func steamWorkshopItemID(for folder: URL) -> String? {
        let components = Array(folder.pathComponents.suffix(5))
        guard components.count == 5,
              components.prefix(4).elementsEqual(["steamapps", "workshop", "content", "431960"]),
              let id = components.last, (1...20).contains(id.utf8.count),
              id.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return id
    }

    /// 구버전 인덱스(tags==nil) 엔트리의 tags/contentRating 을 디스크 project.json 에서 1회 백필.
    ///
    /// **[2026-09-01 r3-M64] 실패 두 종류를 가른다.**
    /// `tags == nil` 은 "아직 백필 안 함" 이고 `[]` 는 "백필했는데 태그가 없더라" 다 —
    /// 재시도 조건이 `== nil` 이라 **`[]` 로 마킹하면 영영 다시 안 본다.** 그런데 종전에는
    /// **북마크 해석 실패도** 같은 `[]` 로 마킹했다. 북마크 해석 실패는 외장 볼륨 미마운트·
    /// 네트워크 볼륨 미연결처럼 **일시적**일 수 있는데(그래서 `resolveFolderURL` 은 stale
    /// 북마크를 재생성·영속화하는 경로까지 갖고 있다), `init` 이 무조건 이 함수를 부르므로
    /// **볼륨을 안 꽂은 채 한 번만 기동해도 그 배경의 태그가 영구 소실**됐다.
    ///
    /// 이제 해석 실패(`resolveFolderURL == nil`)는 `nil` 로 남겨 다음 실행에 다시 시도한다.
    /// 폴더는 열렸는데 `project.json` 파스가 실패한 경우만 `[]` 로 못 박는다 — 그쪽은
    /// 볼륨이 붙어 있는 상태에서 관측한 **안정적** 결과다.
    ///
    /// 비용: 미해석 엔트리 수만큼 북마크 해석이 매 실행 1회 더 돈다(디스크 읽기는 없다).
    /// 종전의 "매 실행 재시도 I/O 를 막는다" 는 목적은 **파스 I/O** 쪽에서 그대로 유지된다.
    private func backfillMetadataIfNeeded() {
        do { try edit { backfillMetadata(in: &$0.entries) } }
        catch { NSLog("%@", "[Waple] failed to update library metadata: \(error)") }
    }

    private func backfillMetadata(in entries: inout [LibraryEntry]) {
        for i in entries.indices where entries[i].tags == nil || entries[i].workshopItemID == nil {
            guard let folder = resolveFolderURL(for: entries[i], refreshing: entries[i].tags == nil) else {
                continue   // 일시적일 수 있다 — nil 로 남겨 다음 실행에 재시도
            }
            if entries[i].workshopItemID == nil,
               let id = Self.steamWorkshopItemID(for: folder),
               let manifest = WallpaperPathSecurity.containedFileURL("project.json", root: folder),
               (try? manifest.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                entries[i].workshopItemID = id
            }
            guard entries[i].tags == nil else { continue }
            guard let project = try? ProjectJSONParser.parse(folderURL: folder) else {
                entries[i].tags = []   // 볼륨은 붙어 있는데 project.json 이 없거나 깨졌다(안정적)
                continue
            }
            entries[i].tags = project.tags
            entries[i].contentRating = project.contentRating
        }
    }
}
