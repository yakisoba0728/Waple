import Foundation

/// 즐겨찾기 id 집합(favorites.json 영속) — 스토어 손상 백업 규약 공유.
public final class FavoritesStore {
    private let fileURL: URL
    public private(set) var ids: Set<String> = []
    private var corrupt = false
    private var loadFailed = false

    public init(baseDirectory: URL) {
        fileURL = baseDirectory.appendingPathComponent("favorites.json")
        guard let data = readStoreFile(fileURL, what: "favorites.json", note: "starting empty", loadFailed: &loadFailed) else { return }
        do { ids = try JSONDecoder().decode(Set<String>.self, from: data) }
        catch { NSLog("%@", "[Waple] favorites.json corrupt — preserving, starting empty: \(error)"); corrupt = true }
    }

    public func isFavorite(_ id: String) -> Bool { ids.contains(id) }

    @discardableResult
    public func toggle(_ id: String) -> Bool {
        var next = ids
        if !next.insert(id).inserted { next.remove(id) }
        return commit(next)
    }

    @discardableResult
    public func remove(_ id: String) -> Bool {
        guard ids.contains(id) else { return true }
        return commit(ids.subtracting([id]))
    }

    private func commit(_ next: Set<String>) -> Bool {
        guard saveStoreFile(next, at: fileURL, loadFailed: loadFailed, corrupt: &corrupt) else { return false }
        ids = next
        return true
    }
}
