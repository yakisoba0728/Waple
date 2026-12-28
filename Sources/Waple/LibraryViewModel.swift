import Foundation
import Combine
import WapleCore
import WapleLibrary
import WapleRender

/// 엔트리 하나의 프리뷰 해석 결과. 근거는 `LibraryViewModel.previewState(for:)`.
enum EntryPreviewState: Equatable {
    case image(URL)
    /// 폴더는 있는데 프리뷰 파일이 없다 — 정상 상태다(가져온 동영상 등).
    case noPreview
    /// 북마크가 끊겼거나 원본 폴더가 사라졌다 — 적용하면 실패한다.
    case missingFolder
}

/// AppDelegate가 배경 적용 요청을 받은 시점의 결과. ffmpeg 선변환은 렌더러 교체
/// 전에 비동기로 완료되므로 `pending`을 동기 성공으로 위장하지 않는다.
enum WallpaperApplyDisposition: Equatable {
    case applied
    case pending
    case failed
}

/// `.pending` 요청의 최종 결과. `cancelled`는 더 최신 적용 요청이 세대를 교체한 경우라
/// 실패 후보를 계속 순회하면 안 된다 — 사용자가 고른 새 배경을 옛 재생목록 콜백이 덮게 된다.
enum WallpaperApplyResolution: Equatable {
    case applied
    case failed
    case cancelled
}

/// 뷰모델과 @Published 상태는 메인 큐에서만 읽고 쓴다. 임포트 큐에는 동기화된
/// LibraryStore와 메인에서 미리 읽은 불변 입력만 전달한다. 준비 클로저를 백그라운드에서
/// 뷰모델을 통해 읽으면 메인에서 같은 변수를 바꾸는 것과 경합하므로 반드시 미리 복사한다.
///
/// **원래 맞는 표기는 `@MainActor` 다.** 못 쓰는 이유는 코드가 아니라 빌드 구성이다 —
/// `VideoRenderer` 가 같은 이유로 같은 결론을 적어 둔 것과 동일하다. 테스트 타깃은 아직
/// Swift 5·minimal 이고 비격리 XCTest 메서드에서 이 타입을 직접 만들어 구동하는 파일이 넷
/// (`LibraryViewModelTests`·`VideoImportFixRegressionTests`·`LibraryRemovalTests`·
/// `LibraryApplyBranchTests`)이다. 소스에 `@MainActor` 를 붙이면 그 호출들이 **에러**가 되어
/// `swift test` 가 통째로 안 선다(같은 리포에서 `WorkshopViewModel`/`DiscoverViewModel` 을
/// `@MainActor` 로 올릴 때 그 테스트 넷이 전부 `@MainActor` 로 함께 올라간 이유가 이것이다).
/// **그 네 파일을 같은 커밋에서 `@MainActor` 로 올릴 때 이 표기를 `@MainActor` 로 교체할 것.**
final class LibraryViewModel: ObservableObject, @unchecked Sendable {
    private var presetTypes: [String: WallpaperType] = [:]
    private var playlistPresetsByFolder: [URL: [LibraryEntry]]?
    private struct WorkshopSourceStamp: Equatable {
        let type: WallpaperType
        let name: String?
        let inode: UInt64
        let size: UInt64
        let modified: Date
    }
    private var workshopSources: [URL: (stamp: WorkshopSourceStamp, valid: Bool)] = [:]
    @Published private(set) var entries: [LibraryEntry] = [] {
        didSet { presetTypes.removeAll(); playlistPresetsByFolder = nil }
    }
    @Published var selectedId: String?
    // MARK: - 브라우즈 상태(메인창 UI) — selectedId(=적용됨)와 구분되는 패널 포커스.
    @Published var focusedId: String?
    /// 우측 정보 패널 노출 여부(툴바 토글이 소유하던 로컬 @State 를 승격 — selectForPropertiesView 가
    /// focusedId 와 함께 갱신할 수 있어야 하기 때문. 기본 true(기존 동작 무회귀).
    @Published var panelVisible = true
    @Published var searchText = ""
    @Published var criteria = LibraryFilterCriteria()
    @Published var activeFolder: String?
    @Published var sortOrder: LibrarySortOrder = .recentFirst

    /// F840: 필터 결과 캐시. 종전에는 **읽을 때마다** 전체 엔트리를 걸러·정렬하고 Set 두 개
    /// (allTags/allRatings)를 새로 만들었다. WallpaperGridView.body 가 한 패스에서 이 값을 세 번
    /// 읽으므로 검색어 한 글자마다 전 엔트리 필터+정렬이 3회 돌았다.
    /// 무효화는 `objectWillChange` 구독 하나로 한다(init) — 입력(entries/searchText/criteria/
    /// sortOrder/activeFolder/폴더·즐겨찾기 스토어)이 바뀌는 모든 경로가 이미 그 신호를 낸다
    /// (@Published 대입은 자동, 스토어 변경 경로는 명시 `objectWillChange.send()`).
    /// 입력을 일일이 열거해 키를 만드는 대신 이 신호를 쓰면 "새 입력을 추가하며 무효화를 빠뜨리는"
    /// 실수 자체가 생기지 않는다.
    private var filteredCache: [LibraryEntry]?
    private var invalidationCancellable: AnyCancellable?

    var filteredEntries: [LibraryEntry] {
        if let cached = filteredCache { return cached }
        // 폴더는 사이드바가 고르는 걸러보기다 — 고르지 않았으면 좁히지 않는다(LibraryFolders 참조).
        // 폴더 안에서의 검색은 그 폴더 안에서 한다: 사이드바가 폴더를 강조하고 있는데 결과가
        // 폴더 밖까지 나오면 좌측 강조가 거짓말이 된다.
        let scoped = LibraryFolders.scoped(entries, folders: folders.folders, active: activeFolder)
        // r3-M24: "전체 선택 = 무필터" 판정의 모집단을 **명시적으로** 넘긴다. 안 넘기면 필터가
        // 폴더로 좁혀진 `scoped` 에서 모집단을 유도하는데, 사용자가 고른 태그/등급은 팝오버가
        // 나열한 `availableTags`/`availableRatings`(= 전체 엔트리)에서 왔다 — 두 집합이 다르면
        // 폴더 안에서 그 축이 통째로 건너뛰어져 필터가 조용히 무필터가 된다.
        let result = LibraryFiltering.apply(scoped, search: searchText, criteria: criteria,
                                            sort: sortOrder, isFavorite: { self.favorites.isFavorite($0) },
                                            availableTags: Set(availableTags),
                                            availableRatings: Set(availableRatings))
        filteredCache = result
        return result
    }
    var availableTags: [String] {
        Array(Set(entries.flatMap { $0.tags ?? [] })).sorted()
    }
    var availableRatings: [String] {
        Array(Set(entries.compactMap(\.contentRating))).sorted()
    }
    var focusedEntry: LibraryEntry? { entries.first { $0.id == focusedId } }
    /// 전역 선택 엔트리(selectedId) — 하단 바 제목 표시, 디스플레이 시트 미할당 모니터 미리보기
    /// 폴백(w5d-displays) 등이 공유. 없으면 nil.
    var globalEntry: LibraryEntry? { entries.first { $0.id == selectedId } }
    typealias PlaybackSlot = (screenKey: String, id: String, type: WallpaperType)
    var playbackSlots: (() -> [PlaybackSlot])?
    var canApplyGlobal: () -> Bool = { true }
    var appliedTitle: String? { nowPlayingEntry?.title }

    /// The global selection can be a dormant fallback when all connected screens are assigned.
    var nowPlayingEntry: LibraryEntry? {
        let mounted = playbackSlots?()
        let ids = mounted?.sorted { $0.screenKey < $1.screenKey }.map(\.id)
            ?? NowPlayingSubtitle.sortedAssignedIds(monitors.all)
        let global = globalEntry.flatMap { mounted == nil || ids.contains($0.id) ? $0 : nil }
        return NowPlayingSubtitle.displayedEntry(global: global, assignedIds: ids, entries: entries)
    }

    func playbackType(for entry: LibraryEntry) -> WallpaperType {
        if let mounted = playbackSlots?().first(where: { $0.id == entry.id }) { return mounted.type }
        let type = WallpaperType.from(entry.typeRaw)
        guard type == .preset else { return type }
        if let cached = presetTypes[entry.userStateID] { return cached }
        guard let folder = store.resolveFolderURL(for: entry),
              let project = try? ProjectJSONParser.parse(folderURL: folder),
              let resolved = resolvePreset(project, folder: folder) else { return type }
        presetTypes[entry.userStateID] = resolved.type
        return resolved.type
    }

    func resolvePreset(_ project: WallpaperProject, folder: URL) -> WallpaperProject? {
        PresetResolver.resolve(project: project, originalFolder: folder,
            dependencyFolder: { id in
                guard let match = self.store.entries.first(where: { $0.id == id })
                    ?? self.store.entries.first(where: { $0.workshopItemID == id }) else { return nil }
                return self.store.resolveFolderURL(for: match)
            }, parse: { try? ProjectJSONParser.parse(folderURL: $0) })
    }

    /// 설정 창에서 같은 실제 원본을 쓰는 프리셋만 제시한다. 목록이 바뀌면 의존 관계를 다시 계산한다.
    func playlistPresets(for sourceID: String) -> [LibraryEntry] {
        guard let source = entries.first(where: { $0.id == sourceID }),
              WallpaperType.from(source.typeRaw) != .preset, isSupported(source),
              let folder = store.resolveFolderURL(for: source) else { return [] }
        if playlistPresetsByFolder == nil {
            var cache = [URL: [LibraryEntry]]()
            for entry in entries where WallpaperType.from(entry.typeRaw) == .preset {
                guard let root = presetSourceFolder(entry) else { continue }
                cache[root, default: []].append(entry)
            }
            playlistPresetsByFolder = cache
        }
        return playlistPresetsByFolder?[folder.resolvingSymlinksInPath().standardizedFileURL] ?? []
    }

    private func presetSourceFolder(_ entry: LibraryEntry) -> URL? {
        guard let folder = store.resolveFolderURL(for: entry),
              let parsed = try? ProjectJSONParser.parse(folderURL: folder), parsed.type == .preset,
              let resolved = resolvePreset(parsed, folder: folder), resolved.type.isSupportedInMVP else { return nil }
        return resolved.folderURL.resolvingSymlinksInPath().standardizedFileURL
    }

    /// 저장된 바인딩이 다른 설치를 가리키게 된 경우 임의의 배경으로 전환하지 않는다.
    func validatesPlaylistPreset(_ preset: LibraryEntry, for sourceID: String) -> Bool {
        guard let source = entries.first(where: { $0.id == sourceID }),
              WallpaperType.from(source.typeRaw) != .preset,
              let folder = store.resolveFolderURL(for: source) else { return false }
        return presetSourceFolder(preset) == folder.resolvingSymlinksInPath().standardizedFileURL
    }

    func openInteraction(for entry: LibraryEntry, applying: Bool) {
        guard entries.contains(where: { $0.userStateID == entry.userStateID }),
              playbackType(for: entry) == .web else { return }
        guard applying else { onOpenInteraction?(entry); return }
        let outcome = apply(entry) { [weak self] result in
            if result == .applied { self?.onOpenInteraction?(entry) }
        }
        if outcome == .applied { onOpenInteraction?(entry) }
    }

    /// 적용 요청을 AppDelegate 로 전달한다. `pending`은 선변환 중이므로 선택을
    /// 아직 영속하지 않고, AppDelegate의 실제 교체 성공 콜백을 받은 이 타입이 commit한다.
    /// 완료 콜백은 반환값이 `.pending`일 때만 나중에 정확히 한 번 호출한다.
    var onApply: ((LibraryEntry, URL, @escaping (WallpaperApplyResolution) -> Void) -> WallpaperApplyDisposition)?
    var onCancelPendingApply: (() -> Void)?
    private var pendingApplyEntryId: String?
    private var applyGeneration: UInt64 = 0

    /// 사용자에게 보여줄 메시지를 AppDelegate 로 전달한다.
    ///
    /// **오류 전용이 아니라 알림 채널이다.** 싱크는 상태 배너이고 배너는 중립 스타일
    /// (info 글리프)이라, 성공("배경 3개를 가져왔습니다")·부분 실패 안내도 같은 통로로 나간다.
    /// 종전 이름은 `onError` 였고 그 사실과 어긋나 있었다 — 이름만 보고 "오류일 때만 부른다"
    /// 고 읽으면 성공 통지용 채널을 새로 파게 된다. 이름을 고치려면 배선하는 AppDelegate 를
    /// 만져야 해서 Unit B 가 마감(Unit E)으로 넘겼고, 2026-08-17 여기서 닫았다.
    ///
    /// **넘어가는 값은 이미 현지화가 끝난 문자열이다.** 싱크가 받는 타입이 String 이라
    /// 거기서는 자동 번역이 걸리지 않는다 — 그 자리에 도착한 뒤에는 손쓸 방법이 없으므로
    /// 만드는 쪽에서 완성한다. 리터럴이 NSLocalizedString 안에 남아 현지화 커버리지 오라클에
    /// 그대로 잡히는 것도 이 방향을 고른 이유다(청사진 §5.0 의 권장안 (a)).
    var onNotify: ((String) -> Void)?

    private let store: LibraryStore
    let playlist: PlaylistStore
    let monitors: MonitorAssignmentStore
    let favorites: FavoritesStore
    let folders: FolderStore
    private let userShortcuts: UserShortcutStore

    /// 화면 목록 제공(키+표시명) — AppDelegate 주입.
    var screensProvider: (() -> [(key: String, name: String)])?
    /// 모니터 할당 변경 → 즉시 재적용 트리거.
    var onAssignmentsChanged: (() -> Void)?
    var playbackContainsEntry: (String) -> Bool = { _ in false }
    var onPlaybackPermissionChanged: ((LibraryEntry) -> Void)?
    /// 재생목록 변경 → 타이머 재구성 트리거.
    var onPlaylistChanged: (() -> Void)?
    /// 웹 조작 창 열기(적용된 웹 월페이퍼의 입력 프록시) — AppDelegate 주입.
    var onOpenInteraction: ((LibraryEntry) -> Void)?
    /// 툴바 설정 버튼 → AppDelegate.openSettings (SP5′).
    var onOpenSettings: (() -> Void)?
    /// 빈 라이브러리 상태의 "창작마당 열기" → MainWindowView 가 탭 전환(뷰 로컬 상태라 AppDelegate 아님).
    var onOpenWorkshop: (() -> Void)?
    /// 현재 적용 중인 동영상 프로젝트 id들(w5d-settings-ia, 하단 바 음량/배속 대상) — AppDelegate 주입.
    /// SettingsViewModel 이 쓰던 것과 동일 소스(VideoSettingsTarget.projectIds).
    var videoTargetIds: () -> [String] = { [] }
    /// 음량/배속 변경 반영(F820: 라이브 반영 — AppDelegate.applyLiveVideoSettings 주입, 리마운트 없음).
    var onVideoSettingsChanged: (() -> Void)?
    /// 하단 바: 재생목록 다음으로 — AppDelegate 주입.
    var onAdvancePlaylist: (() -> Void)?
    /// 하단 바: 전역 일시정지 토글(새 상태 반환) — AppDelegate 주입.
    var onTogglePause: (() -> Bool)?
    @Published var isPaused = false

    init(store: LibraryStore, playlist: PlaylistStore, monitors: MonitorAssignmentStore,
         favorites: FavoritesStore, folders: FolderStore, userShortcuts: UserShortcutStore? = nil) {
        self.store = store
        let base = store.storageDirectory
        self.videoPrepare = { VideoImport.prepare(from: $0, baseDirectory: base) }
        self.playlist = playlist
        self.monitors = monitors
        self.favorites = favorites
        self.folders = folders
        self.userShortcuts = userShortcuts ?? UserShortcutStore(baseDirectory: store.storageDirectory)
        self.entries = store.entries
        self.selectedId = store.selectedId
        playlist.onSaveFailure = { [weak self] in self?.reportSaveFailure("playlist.json") }
        // F840: 어떤 입력이 바뀌든 ObservableObject 는 objectWillChange 를 먼저 낸다(willSet 시점) —
        // 그 순간 캐시를 버리면 다음 읽기가 새 값으로 다시 계산한다.
        invalidationCancellable = objectWillChange.sink { [weak self] _ in
            self?.filteredCache = nil
        }
    }

    func reportSaveFailure(_ filename: String) {
        onNotify?(String(format: NSLocalizedString("변경 내용을 저장하지 못했습니다. 저장 공간과 쓰기 권한을 확인하세요. (%@)",
                                                  comment: "설정 저장 실패와 대상 파일"), filename))
    }

    // MARK: - 재생목록/모니터별

    func isInPlaylist(_ entry: LibraryEntry) -> Bool { playlist.ids.contains(entry.id) }

    func updatePlaylist(id: String, _ edit: (inout PlaylistConfiguration) -> Void) {
        guard playlist.updateConfiguration(id: id, edit) else { return }
        objectWillChange.send()
        onPlaylistChanged?()
    }

    func togglePlaylist(_ entry: LibraryEntry, playlistId: String? = nil) {
        if let playlistId, playlistId != playlist.selectedPlaylistId { return }
        guard playlist.toggle(entry.id) else { return }
        objectWillChange.send()
        onPlaylistChanged?()
    }

    var screens: [(key: String, name: String)] { screensProvider?() ?? [] }

    func assign(_ entry: LibraryEntry, toScreen key: String) {
        guard monitors.setAssignment(entry.id, for: key) else { return reportSaveFailure("monitors.json") }
        objectWillChange.send()
        onAssignmentsChanged?()
    }

    func clearAssignment(forScreen key: String) {
        guard monitors.setAssignment(nil, for: key) else { return reportSaveFailure("monitors.json") }
        objectWillChange.send()
        onAssignmentsChanged?()
    }

    func assignedEntryTitle(forScreen key: String) -> String? {
        guard let id = monitors.assignment(for: key) else { return nil }
        return entries.first(where: { $0.id == id })?.title
    }

    /// 화면에 할당된 라이브러리 엔트리(썸네일 로딩용). 미할당/유실 id → nil(전역 배경).
    func assignedEntry(forScreen key: String) -> LibraryEntry? {
        guard let id = monitors.assignment(for: key) else { return nil }
        return entries.first { $0.id == id }
    }

    // MARK: - 즐겨찾기/제거

    func isFavorite(_ entry: LibraryEntry) -> Bool { favorites.isFavorite(entry.id) }

    func toggleFavorite(_ entry: LibraryEntry) {
        guard favorites.toggle(entry.id) else { return reportSaveFailure("favorites.json") }
        objectWillChange.send()
    }

    func moveToFolder(_ entry: LibraryEntry, folder: String?) {
        guard folders.move(entry.id, to: folder) else { return reportSaveFailure("folders.json") }
        objectWillChange.send()
    }

    /// 폴더 삭제(담긴 항목은 남는다).
    ///
    /// **보고 있던 폴더를 지우면 선택도 함께 푼다.** 안 그러면 `activeFolder` 가 없는 폴더를
    /// 가리킨 채 남아 그리드가 0건이 되는데, 그 0 은 검색·필터가 활성이 아니라 무결과 안내도
    /// 뜨지 않는다 — 아무 메시지 없는 빈 화면이고, 사이드바의 그 행도 이미 사라져서 되돌아갈
    /// 곳이 보이지 않는다. 폴더 삭제 진입점이 인스펙터라 삭제하는 쪽과 보고 있는 쪽이 다를 수
    /// 있으므로, 정리를 스토어 호출부마다 맡기지 않고 여기 한 곳에 둔다.
    func deleteFolder(_ name: String) {
        guard folders.removeFolder(name) else { return reportSaveFailure("folders.json") }
        if activeFolder == name { activeFolder = nil }
        objectWillChange.send()
    }

    /// 그리드 우클릭 "선택(속성 보기)" 진입점(w5d-settings-ia) — 포커스와 함께 정보 패널을 노출한다.
    /// 패널이 접힌 상태에서 focusedId 만 바꾸면 라벨이 약속한 속성이 어디에도 나타나지 않는 데드엔드가
    /// 된다 — 포커스 설정과 패널 노출을 하나로 묶어 항상 결과가 보이게 한다.
    func selectForPropertiesView(_ entry: LibraryEntry) {
        focusedId = entry.id
        panelVisible = true
    }

    /// 적용 중인(전역 선택된) 배경이 라이브러리에서 제거되면, AppDelegate 의
    /// 전역 선택(currentFolderURL/currentProjectId) 도 함께 지우도록 알린다(F070) — 안 하면 스테일한
    /// currentFolderURL 이 남아, 이후 화면 변경·할당 변경 재적용(applyCurrentSelection)이 라이브러리
    /// 에서 이미 사라진 배경을 전역으로 되살린다(제거는 파일을 보존하므로 폴더 자체는 여전히 유효해
    /// apply 가 조용히 성공해버린다).
    /// 모니터 할당이 함께 있어도 발화한다 — 그 경우에도 재적용(onAssignmentsChanged) 전에
    /// 전역 선택이 비워져야 부활을 막을 수 있다.
    var onGlobalSelectionRemoved: (() -> Void)?
    /// Remove persisted entry resources, invalidating live script stores before their next flush.
    /// AppDelegate also clears app-owned per-entry playback overrides through this hook.
    var onRemoveScriptStorage: ((LibraryEntry) -> Void)?

    /// 라이브러리에서 제거하고 원본 파일은 보존한다. 보조 화면의 재생목록 항목을
    /// 지우면 자동 전환을 꺼 두었더라도 전역 배경을 다시 배정한다.
    func remove(_ entry: LibraryEntry) {
        guard entries.contains(where: { $0.userStateID == entry.userStateID }) else { return }
        guard store.remove(id: entry.id) else {
            onNotify?(NSLocalizedString("라이브러리에서 배경을 지우지 못했습니다.", comment: "library index write failed on removal"))
            return
        }
        if pendingApplyEntryId == entry.id {
            applyGeneration &+= 1
            pendingApplyEntryId = nil
            onCancelPendingApply?()
        }
        let hadAssignment = monitors.all.values.contains(entry.id)
        // F070: 전역 선택이었는지는 할당과 무관하게 판정한다 — 할당이 병존하면 onAssignmentsChanged
        // 경유 applyCurrentSelection 이 스테일 currentFolderURL 을 재적용해 제거된 배경을 되살리므로,
        // 그 전에 전역 선택을 비우는 통지(onGlobalSelectionRemoved)가 반드시 필요하다.
        let wasGlobalSelection = selectedId == entry.id
        let wasOnSecondary = !wasGlobalSelection && playbackContainsEntry(entry.id)
        // F069: 재생목록에 없던 항목을 제거할 때도 무조건 onPlaylistChanged 를 호출하면 자동전환
        // 카운트다운이 불필요하게 리셋된다 — 제거 전에 실제 포함 여부를 확인해 두었다가 가드한다.
        let wasInPlaylist = playlist.savedPlaylists.contains { $0.ids.contains(entry.id) || $0.presetIDs.values.contains(entry.id) }
        playlist.remove(entry.id)
        if !monitors.removeAssignments(entryId: entry.id) { reportSaveFailure("monitors.json") }
        if !favorites.remove(entry.id) { reportSaveFailure("favorites.json") }
        if !folders.removeEntry(entry.id) { reportSaveFailure("folders.json") }
        // r3-M65: 속성 편집값도 함께 지운다. 종전엔 위 다섯 스토어만 정리해 `waple.userprops.<id>`
        // 가 UserDefaults 에 영구히 남았다 — 같은 id 를 다시 쓰는 경로(관리 폴더 **밖** 원본을
        // 다시 가져오기 · 고아 폴더 정리 후 재사용)에서 새 배경이 남의 편집값을 물려받는다.
        // 확인 대화상자 문구도 이 정리를 명시한다(`WallpaperGridView`·`SelectionPanelView`).
        //
        // Mount resolution now preserves library identity. Delegate cleanup invalidates live
        // script stores as well as their file, so a delayed flush cannot resurrect removed data.
        UserPropertyStore.reset(id: entry.userStateID)
        UserPropertyStore.resetPermissions(id: entry.userStateID)
        VideoSettings.reset(id: entry.id)
        do { try userShortcuts.remove(entryID: entry.userStateID) }
        catch { onNotify?(NSLocalizedString("사용자 바로가기 연결을 지우지 못했습니다.", comment: "바로가기 제거 실패")) }
        onRemoveScriptStorage?(entry)
        entries = store.entries
        if selectedId == entry.id { selectedId = nil }
        if focusedId == entry.id { focusedId = nil }
        if wasInPlaylist { onPlaylistChanged?() }
        // F070: 전역 선택 정리 통지는 재적용 트리거(onAssignmentsChanged → applyCurrentSelection)보다
        // 먼저 본다 — 순서가 뒤집히면 스테일 currentFolderURL 의 재적용이 먼저 일어나 부활한다.
        if wasGlobalSelection { onGlobalSelectionRemoved?() }
        if hadAssignment || wasOnSecondary { onAssignmentsChanged?() }
    }

    /// 임포트 무거운 I/O(zip 해제·동영상 복사/프리뷰 디코드) 전용 직렬 큐(A2) — 메인 스레드 정지 방지.
    /// 직렬로 두어 종전(메인 직렬)과 같은 순차 실행을 유지한다(동명 관리 디렉터리 유일화 판정 경합 방지).
    private let importQueue = DispatchQueue(label: "waple.library.import", qos: .userInitiated)

    /// 진행 중인 임포트가 있는가.
    ///
    /// 백그라운드화(A2·F582)로 UI 정지는 없어졌지만, 그 대가로 **아무 일도 일어나지 않는
    /// 것처럼 보이게** 됐다 — 큰 zip 을 고르면 수 초 동안 화면에 아무 변화가 없고, 사용자는
    /// 실패한 줄 알고 다시 고른다. 개수가 아니라 불리언인 이유는 진행률을 알 수 없기
    /// 때문이다(ditto 해제·동영상 디코드는 중간 보고가 없다) — 알 수 없는 진행률을 가짜
    /// 막대로 그리느니 비결정 스피너가 정직하다.
    @Published private(set) var isImporting = false
    /// 동시에 여러 번 가져오기를 걸 수 있다(드롭 연타). 마지막 하나가 끝날 때만 표시를 내린다.
    private var importsInFlight = 0

    private func beginImport() {
        importsInFlight += 1
        isImporting = true
    }

    private func endImport() {
        importsInFlight = max(0, importsInFlight - 1)
        isImporting = importsInFlight > 0
    }

    /// 여러 배경을 한 번에 가져온 결과를 사용자에게 알린다.
    ///
    /// 종전에는 **전량 실패일 때만** 말했다. 다섯 중 셋만 들어오면 화면은 조용하고, 왜 둘이
    /// 빠졌는지는 로그(F584)를 봐야만 알 수 있었다 — 사용자에게 그 로그는 없는 것과 같다.
    /// 성공도 알린다: 이미 있던 배경을 다시 가져오면 그리드가 그대로라 아무 일도 안 일어난
    /// 것처럼 보인다.
    private func reportImport(imported: Int, attempted: Int, emptyMessage: String) {
        if attempted == 0 || (imported == 0 && attempted > 0) {
            onNotify?(emptyMessage)
        } else if imported < attempted {
            onNotify?(String(format: NSLocalizedString("%lld개 중 %lld개만 가져왔습니다. 나머지는 project.json 이 없거나 읽을 수 없습니다.",
                                                      comment: "부분 임포트 실패"),
                            attempted, imported))
        } else {
            onNotify?(String(format: NSLocalizedString("배경 %lld개를 가져왔습니다.", comment: "임포트 완료"),
                            imported))
        }
    }

    static let importStorageFailure = NSLocalizedString("가져온 배경을 라이브러리에 저장하지 못했습니다.",
                                                        comment: "library storage write failed")

    /// 임포트 큐에서 순회부터 최종 저장까지 맡는다. 다른 편집이 뒤따랐을 수 있으므로
    /// 메인 큐에서는 완료 시점의 스냅샷 대신 스토어의 최신 항목을 읽는다.
    private func runImport(emptyMessage: String,
                           work: @escaping @Sendable (LibraryStore) throws -> (imported: Int, attempted: Int)) {
        let store = self.store
        beginImport()
        importQueue.async { [weak self] in
            let result = Result { try work(store) }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                defer { self.endImport() }
                switch result {
                case .success(let outcome):
                    self.entries = store.entries
                    self.reportImport(imported: outcome.imported, attempted: outcome.attempted, emptyMessage: emptyMessage)
                case .failure(let error):
                    self.onNotify?(error is LibraryStore.PersistenceError ? Self.importStorageFailure : emptyMessage)
                }
            }
        }
    }

    func importParent(_ url: URL) {
        let initial = store.entries
        runImport(emptyMessage: NSLocalizedString("가져온 배경이 없습니다. 선택한 폴더에 유효한 project.json 이 있는지 확인하세요.",
                                                  comment: "상위 폴더 가져오기 전량 실패")) { store in
            let folders = store.scanImportableFolders(in: url)
            return (try store.importFoldersPersisting(folders, keepingRemovalsSince: initial).count, folders.count)
        }
    }

    func importZip(_ url: URL) {
        runImport(emptyMessage: NSLocalizedString("zip 에서 가져온 배경이 없습니다. project.json 이 포함돼 있는지 확인하세요.",
                                                  comment: "zip 가져오기 전량 실패")) { store in
            guard let temp = store.extractZipToTemp(url) else { return (0, 0) }
            let result = try store.importExtractedZipPersisting(temp)
            return (result.imported.count, result.attempted)
        }
    }

    /// 확장자 기반 임포트 라우팅(zip/동영상/이미지/폴더) — NSOpenPanel·드래그앤드롭 결과 URL 하나를 적절한
    /// store 임포트로 보낸다. WallpaperGridView(툴바·드롭)·NowPlayingBar(하단 가져오기)·AppDelegate
    /// (온보딩 "가져오기…", ImportPanel 경유)가 공유해 판정 로직이 여러 벌로 갈라지지 않게 한다.
    func routeImport(_ url: URL) {
        if url.hasDirectoryPath { importParent(url) }
        else if url.pathExtension.lowercased() == "zip" { importZip(url) }
        else if VideoImport.isVideoFile(url) { importVideoFile(url) }
        else if ImageImport.isImageFile(url) {
            let base = store.storageDirectory
            let failure = String(format: NSLocalizedString("이미지를 가져오지 못했습니다. 파일 형식과 크기를 확인하세요. %@", comment: "이미지 임포트 실패"),
                                 url.lastPathComponent)
            importMedia(url, failure: failure) { ImageImport.prepare(from: $0, baseDirectory: base) }
        } else { importParent(url) }
    }

    var videoPrepare: @Sendable (URL) -> URL?

    func importVideoFile(_ url: URL) {
        let failure = String(format: NSLocalizedString("동영상 가져오기에 실패했습니다: %@", comment: "동영상 임포트 실패"),
                             url.lastPathComponent)
        importMedia(url, failure: failure, prepare: videoPrepare)
    }

    /// 준비 클로저의 반환 폴더는 이 작업 전용이다. 인덱스 저장에 실패하면 해당 폴더만 정리한다.
    private func importMedia(_ url: URL, failure: String, prepare: @escaping @Sendable (URL) -> URL?) {
        runImport(emptyMessage: failure) { store in
            guard let folder = prepare(url) else { return (0, 1) }
            do { try store.importFolder(folder) }
            catch {
                try? FileManager.default.removeItem(at: folder)
                throw error
            }
            return (1, 1)
        }
    }

    /// 워크샵 다운로드로 받은 배경 폴더 1개를 라이브러리에 가져온다(기존 importFolder 재사용). 실패 → nil.
    @discardableResult
    func importDownloaded(_ folderURL: URL, workshopItemID: String? = nil) -> LibraryEntry? {
        do { return try registerDownload(folderURL, workshopItemID: workshopItemID) }
        catch is LibraryStore.PersistenceError { onNotify?(Self.importStorageFailure); return nil }
        catch {
            onNotify?(String(format: NSLocalizedString("다운로드한 폴더를 가져오지 못했습니다: %@",
                                                      comment: "워크샵 다운로드분 임포트 실패"),
                            folderURL.lastPathComponent))
            return nil
        }
    }

    func registerDownload(_ folderURL: URL, workshopItemID: String?, rating: Double? = nil) throws -> LibraryEntry {
        try validateWorkshopFolder(folderURL)
        let entry = try store.importFolder(folderURL, workshopItemID: workshopItemID, rating: rating)
        entries = store.entries
        return entry
    }

    func isUsableWorkshopEntry(_ entry: LibraryEntry) -> Bool {
        guard let folder = store.resolveFolderURL(for: entry) else { return false }
        return (try? validateWorkshopFolder(folder)) != nil
    }

    enum WorkshopInstallError: LocalizedError {
        case dependency(String)
        case unsupported(String)

        var errorDescription: String? {
            switch self {
            case .dependency(let id):
                return String(format: NSLocalizedString("프리셋의 원본 배경 ‘%@’을 찾거나 열 수 없습니다. 원본을 먼저 설치한 뒤 다시 시도하세요.", comment: "워크샵 프리셋 원본 누락"), id)
            case .unsupported(let type):
                return String(format: NSLocalizedString("‘%@’ 형식은 Waple에서 재생할 수 없습니다.", comment: "워크샵 미지원 유형"), type)
            }
        }
    }

    private func validateWorkshopFolder(_ folder: URL) throws {
        let parsed = try ProjectJSONParser.parse(folderURL: folder)
        guard let project = resolvePreset(parsed, folder: folder) else {
            throw WorkshopInstallError.dependency(parsed.dependency ?? parsed.title)
        }
        guard project.type.isSupportedInMVP else {
            throw WorkshopInstallError.unsupported(project.type.storageString)
        }
        guard hasWorkshopSource(project) else {
            if let dependency = parsed.dependency, parsed.type == .preset {
                throw WorkshopInstallError.dependency(dependency)
            }
            throw ProjectParseError.fileNotFound
        }
    }

    /// 영상의 코덱 지원은 준비 시점에 판정한다. 여기서는 설치 원본이 실제로 있는지 검사한다.
    /// 매 타일 갱신마다 패키지 전체를 읽지 않도록 장면 원본 변경 시에만 목차와 문서를 다시 검증한다.
    private func hasWorkshopSource(_ project: WallpaperProject) -> Bool {
        let folder = project.folderURL
        if project.type != .scene {
            guard let file = WallpaperPathSecurity.containedFileURL(project.fileName, root: folder),
                  let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isReadableKey, .fileSizeKey]),
                  values.isRegularFile == true, values.isReadable == true, (values.fileSize ?? 0) > 0 else { return false }
            guard project.type.isImage else { return true }
            return cachedWorkshopSource(file, for: project) {
                (try? StillImageRenderer.decode(project: project)) != nil
            }
        }
        let source = ScenePackage.resolveMountSource(folderURL: folder, fileName: project.fileName,
                                                    hasDependency: project.dependency != nil)
        let file: URL
        switch source {
        case .package(let package):
            file = package
        case .directory:
            let names = [project.fileName, "scene.json", "gifscene.json"].compactMap { $0 }
            guard let url = names.lazy.compactMap({ WallpaperPathSecurity.containedFileURL($0, root: folder) })
                .first(where: { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }),
                  url.lastPathComponent.lowercased() != "project.json" else { return false }
            file = url
        }
        return cachedWorkshopSource(file, for: project) {
            switch source {
            case .package:
                let package = try? ScenePackage.parse(ScenePackage.readData(at: file, in: folder, mapped: true))
                return package.flatMap { SceneDocument.sourceJSON(package: $0, sceneFileName: project.fileName) } != nil
            case .directory:
                let data = try? WallpaperPathSecurity.readRegularFile(file, in: folder, maximumBytes: 1 << 30, mapped: true)
                return data.flatMap(AssetJSON.dictionary) != nil
            }
        }
    }

    /// Cache the verdict only. A tile refresh must not retain decoded images or package data.
    private func cachedWorkshopSource(_ file: URL, for project: WallpaperProject, validate: () -> Bool) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let inode = attributes[.systemFileNumber] as? NSNumber,
              let size = attributes[.size] as? NSNumber, size.uint64Value > 0,
              let modified = attributes[.modificationDate] as? Date,
              FileManager.default.isReadableFile(atPath: file.path) else { return false }
        let stamp = WorkshopSourceStamp(type: project.type, name: project.fileName,
                                        inode: inode.uint64Value, size: size.uint64Value, modified: modified)
        if let cached = workshopSources[file], cached.stamp == stamp { return cached.valid }
        let valid = validate()
        if workshopSources.count >= 256 { workshopSources.removeAll(keepingCapacity: true) }
        workshopSources[file] = (stamp, valid)
        return valid
    }

    /// 적용 요청의 세 상태를 그대로 돌려준다. 특히 `.pending`을 Bool 성공으로 접지 않는다 —
    /// 재생목록은 RendererSwap 성공 뒤에만 시계/커서를 확정해야 한다.
    @discardableResult
    func apply(_ entry: LibraryEntry,
               completion: @escaping (WallpaperApplyResolution) -> Void = { _ in })
        -> WallpaperApplyDisposition {
        guard canApplyGlobal() else {
            onNotify?(NSLocalizedString("배경을 적용할 화면이 없습니다. 디스플레이에서 화면 고정을 해제하세요.", comment: "모든 화면에 고정 배정"))
            return .failed
        }
        guard entries.contains(where: { $0.userStateID == entry.userStateID }),
              let folder = store.resolveFolderURL(for: entry) else {
            onNotify?(String(format: NSLocalizedString("‘%@’의 폴더를 찾을 수 없습니다. 다시 가져오세요.",
                                                      comment: "적용 실패 — 폴더 해석 불가"),
                            entry.title))
            return .failed
        }
        // 성공이 확인된 뒤에만 선택을 영속·강조한다. pending 시에도 기존 선택을 유지해
        // 변환 실패가 새 선택으로 보이는 상태를 만들지 않는다.
        applyGeneration &+= 1
        let generation = applyGeneration
        pendingApplyEntryId = entry.id
        let disposition = onApply?(entry, folder) { [weak self] resolution in
            guard let self, self.applyGeneration == generation,
                  self.entries.contains(where: { $0.userStateID == entry.userStateID }) else {
                completion(.cancelled)
                return
            }
            self.pendingApplyEntryId = nil
            if resolution == .applied { self.commitAppliedSelection(entryId: entry.id) }
            completion(resolution)
        } ?? .failed
        if disposition != .pending, applyGeneration == generation { pendingApplyEntryId = nil }
        guard disposition != .failed else {
            onNotify?(String(format: NSLocalizedString("‘%@’을(를) 적용하지 못했습니다.",
                                                      comment: "적용 실패 — 마운트 거부"),
                            entry.title))
            return .failed
        }
        if disposition == .applied { commitAppliedSelection(entryId: entry.id) }
        return disposition
    }

    private func commitAppliedSelection(entryId: String) {
        guard entries.contains(where: { $0.id == entryId }) else { return }
        let saved = store.select(entryId)
        selectedId = entryId
        if !saved {
            onNotify?(NSLocalizedString("배경을 적용했지만 선택을 저장하지 못했습니다. 다시 실행하면 이전 선택이 복원됩니다.",
                                        comment: "현재 적용과 다음 시작 선택이 다름"))
        }
    }

    /// Finder에서 보기 등 파일시스템 접근용 폴더 URL(w5d-library). 해석 실패(북마크 stale·손상 등) → nil.
    func folderURL(for entry: LibraryEntry) -> URL? {
        store.resolveFolderURL(for: entry)
    }

    func previewURL(for entry: LibraryEntry) -> URL? {
        guard case .image(let url) = previewState(for: entry) else { return nil }
        return url
    }

    /// 타일이 그려야 할 프리뷰 상태.
    ///
    /// **폴더 유실과 프리뷰 부재를 가른다.** 둘 다 화면에서는 똑같이 회색 사진 글리프로
    /// 보이는데 원인도 대응도 전혀 다르다 — 앞은 원본이 사라졌거나 북마크가 끊긴 것이라
    /// 다시 가져와야 하고(적용하면 실패한다), 뒤는 프리뷰 파일만 없는 정상 상태다.
    /// 종전에는 `previewURL` 이 둘 다 nil 로 뭉개서 구분할 방법이 없었다.
    ///
    /// 한 번의 북마크 해석으로 둘을 함께 결정하는 것이 요점이다. 호출부가 `previewURL` 과
    /// `folderURL` 을 따로 물으면 타일마다 해석이 두 번 일어나고, 그리드는 body 평가마다
    /// 타일 수만큼 그걸 반복한다.
    func previewState(for entry: LibraryEntry) -> EntryPreviewState {
        guard let folder = store.resolveFolderURL(for: entry) else { return .missingFolder }
        let file = entry.previewName ?? (WallpaperType.from(entry.typeRaw).isImage ? entry.fileName : nil)
        guard let preview = WallpaperPathSecurity.containedFileURL(file, root: folder) else {
            return .noPreview
        }
        return .image(preview)
    }

    func isSupported(_ entry: LibraryEntry) -> Bool {
        let type = WallpaperType.from(entry.typeRaw)
        return (type == .preset ? playbackType(for: entry) : type).isSupportedInMVP
    }

    /// id(드래그앤드롭 등 문자열 페이로드로 전달된 경우) → 지원되는 실제 엔트리. 존재하지 않거나
    /// 미지원 타입이면 nil(w5d-displays — 디스플레이 시트 레일 드래그 대상 검증에 사용).
    func supportedEntry(forId id: String) -> LibraryEntry? {
        guard let entry = entries.first(where: { $0.id == id }), isSupported(entry) else { return nil }
        return entry
    }

    /// Only declared shortcut names can be installed in the script's allowlist.
    func shortcutBindings(for entryID: String) -> [String: URL] {
        guard let entry = entries.first(where: { $0.id == entryID }) else { return [:] }
        let allowed = Set(editableProperties(for: entry).filter { $0.type.lowercased() == "usershortcut" }.map(\.key))
        return userShortcuts.bindings(for: entry.userStateID).filter { allowed.contains($0.key) }.mapValues(\.targetURL)
    }

    @discardableResult
    func setShortcutBinding(_ url: URL?, propertyKey: String, for entry: LibraryEntry) -> Bool {
        guard entries.contains(where: { $0.userStateID == entry.userStateID }),
              editableProperties(for: entry).contains(where: { $0.key == propertyKey && $0.type.lowercased() == "usershortcut" }) else { return false }
        do { try userShortcuts.set(url, propertyKey: propertyKey, entryID: entry.userStateID) }
        catch {
            onNotify?(NSLocalizedString("바로가기를 저장하지 못했습니다. 앱 또는 올바른 http/https 웹 주소를 선택하세요.", comment: "바로가기 대상 검증/저장 실패"))
            return false
        }
        objectWillChange.send()
        if url == nil { refreshPlaybackPermissions(for: entry) }
        else { refreshPlayback(for: entry) }
        return true
    }

    // MARK: - 유저 속성 편집

    /// 편집 가능한 속성 목록(기본값 + 저장된 오버라이드 병합).
    func editableProperties(for entry: LibraryEntry) -> [WallpaperProperty] {
        guard let folder = store.resolveFolderURL(for: entry) else { return [] }
        let parsed = try? ProjectJSONParser.parse(folderURL: folder)
        let resolved = parsed.flatMap { resolvePreset($0, folder: folder) }
        let propertyRoot = resolved?.folderURL ?? folder
        guard let props = try? WallpaperProperties.parse(folderURL: propertyRoot) else { return [] }
        let overrides = UserPropertyStore.overrides(
            id: entry.userStateID,
            presetOverrides: resolved?.presetOverrides ?? [:],
            presetResourceRoot: resolved?.presetFolderURL,
            presetResourceRoots: resolved?.presetResourceRoots ?? [:]
        )
        return WallpaperProperties.applying(overrides: overrides, to: props)
    }

    func setProperty(key: String, value: PropertyValue, for entry: LibraryEntry, fromResourcePicker: Bool = false) {
        guard entries.contains(where: { $0.userStateID == entry.userStateID }) else { return }
        var absolutePath: String?
        if fromResourcePicker, case .string(let path) = value { absolutePath = path }
        let previous = UserPropertyStore.resourceGrants(id: entry.userStateID)[key]
        if absolutePath != nil || previous != nil {
            UserPropertyStore.setResourceGrant(absolutePath: absolutePath, key: key, id: entry.userStateID)
        }
        UserPropertyStore.set(value, key: key, id: entry.userStateID)
        if previous != nil { refreshPlaybackPermissions(for: entry) }
        else { refreshPlayback(for: entry) }
    }

    func resetProperties(for entry: LibraryEntry) {
        guard entries.contains(where: { $0.userStateID == entry.userStateID }) else { return }
        UserPropertyStore.reset(id: entry.userStateID)
        do { try userShortcuts.remove(entryID: entry.userStateID) }
        catch { onNotify?(NSLocalizedString("사용자 바로가기 연결을 지우지 못했습니다.", comment: "바로가기 초기화 실패")) }
        refreshPlaybackPermissions(for: entry)
    }

    func refreshPlaybackPermissions(for entry: LibraryEntry) {
        if let onPlaybackPermissionChanged { onPlaybackPermissionChanged(entry) }
        else { refreshPlayback(for: entry) }
    }

    /// 현재 적용 중인 배경이면 즉시 재적용(변경 반영 — fit-mode 패턴).
    func refreshPlayback(for entry: LibraryEntry) {
        guard entries.contains(where: { $0.userStateID == entry.userStateID }) else { return }
        if selectedId == entry.id {
            guard let folder = store.resolveFolderURL(for: entry) else { return }
            _ = onApply?(entry, folder, { _ in })
            return
        }
        if monitors.all.values.contains(entry.id) || playbackContainsEntry(entry.id) {
            onAssignmentsChanged?()
        }
    }
}
