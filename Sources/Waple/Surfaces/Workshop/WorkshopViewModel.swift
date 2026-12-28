import SwiftUI
import Combine
import WapleLibrary

// Steam 워크샵 검색·페이징·다운로드 상태머신. 순수 로직(WorkshopAPI/SteamCmdDownloader)을 얇게 배선한다.
// @MainActor — async 클라이언트/다운로더 콜백이 오프메인에서 재개되므로 @Published 변경을 전부 메인으로 모은다.
// keyProvider — Keychain(SteamAPIKeyStore) 직독을 주입으로 바꿔 네트워크리스 테스트를 가능하게 한다.
// downloader·steamcmdAvailable — SteamCmdDownloader 정적 호출/실행파일 탐지를 주입으로 바꿔
// 다운로드 상태머신을 steamcmd 없이 테스트한다(기본값=현행 정적 호출).
@MainActor
final class WorkshopViewModel: ObservableObject {
    @Published var searchText = ""
    @Published var sort: WorkshopSort = .subscriptions
    @Published private(set) var results: [WorkshopItem] = []
    @Published private(set) var isSearching = false
    @Published private(set) var isLoadingMore = false
    @Published private(set) var canLoadMore = false
    /// 상태/오류 문구. **여기 담기는 값은 이미 현지화돼 있다** — 뷰는 `Text(message)` 로
    /// 그대로 표시한다. 그 오버로드(`Text(_ content: some StringProtocol)`)는 번역을 하지
    /// 않으므로, 번역은 문자열을 **만드는 쪽**에서 끝나 있어야 한다(청사진 §5.0 (a)).
    /// 대안이던 `LocalizedStringKey` 로 타입을 바꾸는 길은 대입문이라 어떤 스캔 패턴에도
    /// 걸리지 않아, 런타임 버그 하나를 고치면서 오라클 사각지대를 새로 만든다.
    @Published var statusMessage: String?
    /// [2026-08-25] **검색 실패를 빈 상태와 구분한다.**
    ///
    /// 종전에는 실패해도 `results` 를 비우고 `statusMessage` 만 세웠고, 뷰는 그걸 작은 캡션으로
    /// 흘린 뒤 **"결과 없음 — 검색어를 바꿔보세요"** 를 크게 그렸다. 즉 네트워크·API 키 오류가
    /// "검색어를 바꾸면 될 일" 처럼 보였다. 사용자가 할 수 있는 행동(재시도)도 화면에 없었다.
    ///
    /// 형제 화면은 이미 갈라 놨다 — `DiscoverViewModel.RowState.failed` + `DiscoverView:56-64`
    /// 가 실패에 경고 아이콘과 "다시 시도" 버튼을 준다. 이 축을 같은 형태로 맞춘다.
    ///
    /// **`loadMore` 실패는 여기 안 든다.** 그쪽은 `results` 를 유지하므로 화면이 비지 않고,
    /// 캡션 한 줄이 맞는 표현이다(그래서 캡션 자체는 남는다).
    @Published private(set) var searchFailed = false
    @Published private(set) var hasAPIKey: Bool
    @Published private(set) var apiKeyRevision: UInt64 = 0
    @Published var apiKeyInput = ""
    @Published var usernameInput: String
    @Published private(set) var downloads: [String: DownloadUIState] = [:]

    let steamcmdAvailable: Bool
    let pageSize = 30

    private let client: WorkshopClient
    private let library: LibraryViewModel
    private let keyProvider: () -> String?
    private let keySaver: (String) -> SteamAPIKeyStore.SaveFailure?
    private let downloader: Downloader
    private let usernameSaver: (String) -> Void
    private var libraryCancellable: AnyCancellable?
    private var downloadTasks: [String: SteamCmdDownloader.DownloadTask] = [:]
    private var downloadGenerations: [String: UUID] = [:]
    private var page = 1
    private var committedQuery: (text: String, sort: WorkshopSort)?
    private var pagingFailure: String?
    private var attemptedInitialLoad = false
    // F492: steamcmd 출력 신호(다운로드별) — 완료 콜백의 nil 하나로는 원인을 알 수 없어,
    // ERROR!/성공 라인 관측 여부로 실패 유형(로그인 계열 vs 그 외)을 나누는 데 쓴다.
    private var sawErrorSignal = Set<String>()
    private var sawSuccessSignal = Set<String>()
    // 요청 세대. 정렬 급변경마다 새 search 가 뜨고 응답이 경합한다 — 시작 시 증가·캡처하고,
    // 응답 적용 직전에 최신 세대와 비교해 낡은 응답(다른 정렬/이전 검색)을 폐기한다.
    private var searchEpoch = 0

    struct DownloadUIState: Equatable {
        enum Phase: Equatable {
            case downloading(Double?), verifying, committing, importing, done, failed, cancelled
        }
        var phase: Phase
        var entryId: String?   // 임포트된 라이브러리 엔트리 id(적용용)
        /// [2026-08-25] 실패 사유(실패가 아니면 nil). 타일이 `.help()` 툴팁으로 보여준다.
        ///
        /// 종전에는 사유가 `statusMessage`(화면 전역 캡션)에만 있었다. 그래서 타일은 "다운로드 실패"
        /// 만 말하고 **왜인지는 다른 자리**에 있었고, 여러 개를 동시에 받다 실패하면 어느 타일의
        /// 사유인지도 알 수 없었다. 더 나쁜 것은 `importDownloaded` nil 분기다 — 거기서는
        /// `statusMessage` 를 **아예 세우지 않아** 실패 사유가 어디에도 없었다.
        ///
        /// **기본값을 주지 않는다.** `= nil` 로 쓰면 멤버와이즈 이니셜라이저에 기본값이 생겨
        /// 기존 생성부 넷이 그대로 컴파일된다 — 컴파일러가 아무것도 안 잡는다. 넷을 강제로
        /// 다시 보게 하려고 일부러 뺐다.
        var failureReason: String?
    }

    /// 다운로드 실행 심 — 시그니처는 SteamCmdDownloader.download 와 같다(테스트에서 콜백 캡처용).
    /// 콜백 둘이 `@Sendable` 인 것은 그쪽 시그니처를 따라간 것이다(백그라운드 큐 → 메인 큐를 거쳐
    /// 불린다는 사실). 심의 파라미터 위치는 반변이라 `@Sendable` 아닌 클로저를 받는 테스트 페이크도
    /// 그대로 대입된다 — 넓은 쪽이 좁은 쪽 자리에 들어가는 방향이기 때문이다.
    typealias Downloader = (_ itemId: String, _ username: String,
                            _ progress: @escaping @Sendable (SteamCmdDownloader.Progress) -> Void,
                            _ completion: @escaping @Sendable (URL?) -> Void) -> SteamCmdDownloader.DownloadTask?

    init(client: WorkshopClient = .live(), library: LibraryViewModel,
         keyProvider: @escaping () -> String? = { SteamAPIKeyStore.load() },
         keySaver: @escaping (String) -> SteamAPIKeyStore.SaveFailure? = { SteamAPIKeyStore.save($0) },
         steamcmdAvailable: Bool = SteamCmdDownloader.isAvailable,
         usernameProvider: () -> String = { SteamCmdDownloader.username },
         usernameSaver: @escaping (String) -> Void = { SteamCmdDownloader.username = $0 },
         downloader: @escaping Downloader = { itemId, username, progress, completion in
             SteamCmdDownloader.download(itemId: itemId, username: username,
                                         progress: progress, completion: completion)
         }) {
        self.client = client
        self.library = library
        self.keyProvider = keyProvider
        self.keySaver = keySaver
        self.steamcmdAvailable = steamcmdAvailable
        self.downloader = downloader
        self.usernameSaver = usernameSaver
        self.hasAPIKey = keyProvider() != nil
        self.usernameInput = usernameProvider()
        libraryCancellable = library.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    // MARK: - API 키

    func saveAPIKey() {
        let previous = keyProvider()
        // F491: 저장 실패(SaveFailure)를 버리고 구키 존재(keyProvider)만으로 성공 판정하던 함정 —
        // ACL 거부 시 구키를 계속 쓰는데 사용자는 새 키가 저장된 줄 알았다. 실패는 메시지로 표면화하고
        // 입력을 유지해 재시도할 수 있게 한다.
        if let failure = keySaver(apiKeyInput) {
            hasAPIKey = keyProvider() != nil
            statusMessage = failure.message
            return
        }
        let saved = keyProvider()
        if previous != saved { invalidateSearch(hasKey: saved != nil) }
        else { hasAPIKey = saved != nil }
        if hasAPIKey {
            apiKeyInput = ""
            statusMessage = nil
        } else {
            statusMessage = NSLocalizedString("API 키를 저장하지 못했습니다.",
                                             comment: "저장은 성공했다는데 다시 읽으면 키가 없다")
        }
    }

    func clearAPIKey() {
        // F493: 삭제 실패를 무시하고 hasAPIKey = false 로 두면 stale 키가 Keychain 에 남아 다음 실행
        // 때 부활한다 — 실패를 표면화하고 상태를 그대로 유지한다.
        if let failure = keySaver("") {
            statusMessage = failure.message
            return
        }
        invalidateSearch(hasKey: false)
    }

    private func invalidateSearch(hasKey: Bool) {
        searchEpoch &+= 1
        hasAPIKey = hasKey
        apiKeyRevision &+= 1
        page = 1
        results = []
        committedQuery = nil
        canLoadMore = false
        attemptedInitialLoad = false
        isSearching = false
        isLoadingMore = false
        searchFailed = false
        statusMessage = nil
        pagingFailure = nil
    }

    // MARK: - 검색·페이징

    /// 탭 첫 진입 시 기본 목록(빈 검색 + 현재 정렬) 자동 로드 — 재진입에는 재요청하지 않는다.
    func searchIfNeeded() async {
        guard hasAPIKey, !attemptedInitialLoad else { return }
        await search()
    }

    func search() async {
        guard let key = keyProvider() else { invalidateSearch(hasKey: false); return }
        searchEpoch &+= 1
        let epoch = searchEpoch
        let query = (text: searchText, sort: sort)
        isSearching = true
        isLoadingMore = false
        statusMessage = nil
        pagingFailure = nil
        searchFailed = false
        // 최신 세대만 isSearching 을 내린다 — 낡은 search 가 먼저 끝나도 스피너를 끄지 않게.
        defer { if epoch == searchEpoch { isSearching = false } }
        do {
            let fetched = try await client.search(apiKey: key, page: 1, numPerPage: pageSize,
                                                  searchText: query.text, sort: query.sort)
            guard epoch == searchEpoch, !Task.isCancelled, key == keyProvider() else { return }
            page = 1
            committedQuery = query
            var known = Set<String>()
            results = fetched.filter { known.insert($0.id).inserted }
            canLoadMore = fetched.count == pageSize
            if fetched.isEmpty {
                statusMessage = NSLocalizedString("결과가 없습니다.", comment: "검색 결과 0건")
            }
            // 성공 완료 시점에만 시도로 센다 — 실패/취소된 첫 로드는 탭 재진입 시 자동 재시도돼야 한다.
            attemptedInitialLoad = true
        } catch {
            // 탭 이탈 등으로 .task 가 취소된 경우 — 실패가 아니므로 결과/메시지를 건드리지 않는다.
            if isCancellation(error) { return }
            guard epoch == searchEpoch, !Task.isCancelled, key == keyProvider() else { return }
            results = []
            committedQuery = nil
            canLoadMore = false
            searchFailed = true
            statusMessage = (error as? LocalizedError)?.errorDescription
                ?? String(format: NSLocalizedString("검색 실패: %@", comment: "분류되지 않은 검색 오류"),
                          error.localizedDescription)
        }
    }

    /// 그리드 마지막 타일 onAppear 에서 호출 — 다음 페이지를 append(중복 id 는 버린다: ForEach id 충돌 방지).
    func loadMore() async {
        guard canLoadMore, !isLoadingMore, !isSearching, let key = keyProvider(), let query = committedQuery else { return }
        let epoch = searchEpoch
        isLoadingMore = true
        defer { if epoch == searchEpoch { isLoadingMore = false } }
        // page 는 append 가 실제 반영될 때만 올린다 — 검색이 끼어들어 폐기되면 page 를 건드리지 않아
        // pagination gap(중간 페이지 건너뜀)을 원천 차단한다. 실패 시에도 page 미변경이라 재시도가 같은 페이지.
        let nextPage = page + 1
        do {
            let batch = try await client.search(apiKey: key, page: nextPage, numPerPage: pageSize,
                                                searchText: query.text, sort: query.sort)
            guard epoch == searchEpoch, !Task.isCancelled, key == keyProvider() else { return }
            page = nextPage
            var known = Set(results.map(\.id))
            results.append(contentsOf: batch.filter { known.insert($0.id).inserted })
            canLoadMore = batch.count == pageSize
            if let pagingFailure, statusMessage == pagingFailure { statusMessage = nil }
            pagingFailure = nil
        } catch {
            if isCancellation(error) { return }   // 취소는 실패가 아니다 — page/results/메시지 미변경
            guard epoch == searchEpoch, !Task.isCancelled, key == keyProvider() else { return }
            pagingFailure = (error as? LocalizedError)?.errorDescription
                ?? String(format: NSLocalizedString("더 불러오기 실패: %@", comment: "다음 페이지 로드 오류"),
                          error.localizedDescription)
            statusMessage = pagingFailure
        }
    }

    // MARK: - 다운로드 → 임포트 → 적용 (레거시 그대로 이동)

    private func installedEntry(for item: WorkshopItem) -> LibraryEntry? {
        library.entries.last { $0.workshopItemID == item.id && library.isUsableWorkshopEntry($0) }
    }

    func downloadState(for item: WorkshopItem) -> DownloadUIState? {
        if let entry = installedEntry(for: item) {
            return DownloadUIState(phase: .done, entryId: entry.id, failureReason: nil)
        }
        guard let state = downloads[item.id], state.phase != .done else { return nil }
        return state
    }

    func download(_ item: WorkshopItem) {
        guard installedEntry(for: item) == nil else { return }
        guard steamcmdAvailable else {
            statusMessage = NSLocalizedString("steamcmd 가 필요합니다: brew install steamcmd",
                                              comment: "다운로더 미설치")
            return
        }
        let username = usernameInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !username.isEmpty else {
            statusMessage = NSLocalizedString("steamcmd 로그인 계정(username)을 먼저 입력하세요.",
                                              comment: "계정 미입력")
            return
        }
        if downloadGenerations[item.id] != nil {
            guard downloads[item.id]?.phase == .failed else { return }
            cancelDownload(item)
        }
        usernameSaver(username)
        let generation = UUID()
        downloadGenerations[item.id] = generation
        downloads[item.id] = DownloadUIState(phase: .downloading(nil), entryId: nil, failureReason: nil)
        sawErrorSignal.remove(item.id)   // F492: 재시도 시 이전 실행의 신호가 섞이지 않게 초기화
        sawSuccessSignal.remove(item.id)
        downloadTasks[item.id] = downloader(item.id, username,
            { [weak self] progress in Task { @MainActor in
                guard let self, self.downloadGenerations[item.id] == generation else { return }
                self.applyProgress(item.id, progress)
            } },
            { [weak self] url in Task { @MainActor in
                guard let self, self.downloadGenerations[item.id] == generation else { return }
                self.downloadGenerations.removeValue(forKey: item.id)
                self.downloadTasks.removeValue(forKey: item.id)
                self.finishDownload(item, url)
            } })
    }

    func cancelDownload(_ item: WorkshopItem) {
        guard downloadGenerations.removeValue(forKey: item.id) != nil else { return }
        downloadTasks.removeValue(forKey: item.id)?.cancel()
        sawErrorSignal.remove(item.id)
        sawSuccessSignal.remove(item.id)
        downloads[item.id] = DownloadUIState(phase: .cancelled, entryId: nil, failureReason: nil)
    }

    private func applyProgress(_ id: String, _ p: SteamCmdDownloader.Progress) {
        guard var state = downloads[id], state.phase != .done else { return }
        switch p {
        case .downloading(let v): state.phase = .downloading(v.flatMap { (0...100).contains($0) ? $0 : nil })
        case .verifying: state.phase = .verifying
        case .committing: state.phase = .committing
        case .success:
            state.phase = .importing
            sawSuccessSignal.insert(id)   // F492
        case .failed:
            state.phase = .failed
            sawErrorSignal.insert(id)   // F492
        }
        downloads[id] = state
    }

    private func finishDownload(_ item: WorkshopItem, _ url: URL?) {
        guard let url else {
            // [2026-08-25] 사유를 먼저 만들고 상태에 함께 싣는다 — 종전엔 상태를 먼저 넣고
            // 사유는 `statusMessage` 에만 남겨서 타일이 "왜" 를 말하지 못했다.
            let reason: String
            // F492: 원인 불문 로그인 오진단 방지 — 관측된 steamcmd 신호로 실패 유형을 나눈다.
            // ERROR! 라인은 로그인/세션 계열이 대표적이라 기존 안내를 유지하고, 성공 후 폴더 부재와
            // 무신호(타임아웃·실행 실패·네트워크)는 로그인 무관 원인을 안내한다.
            // 보간 대신 포맷 지정자 — 번역문에서 배경 제목과 계정명의 어순이 원문과 다를 수 있고,
            // 보간으로 만든 문자열은 애초에 번역 대상이 되지 않는다(§5.0).
            if sawSuccessSignal.contains(item.id) {
                reason = String(
                    format: NSLocalizedString("‘%@’ 다운로드는 완료됐지만 결과 폴더를 찾지 못했습니다 — steamcmd 의 content 폴더 위치를 확인하세요.",
                                              comment: "성공 신호는 봤는데 폴더가 없다"),
                    item.title)
            } else if sawErrorSignal.contains(item.id) {
                reason = String(
                    format: NSLocalizedString("‘%@’ 다운로드 실패 — 터미널에서 `steamcmd +login %@` 로 1회 로그인해 세션을 캐시했는지 확인하세요.",
                                              comment: "ERROR! 라인 관측 — 로그인/세션 계열이 대표적"),
                    item.title, usernameInput)
            } else {
                reason = String(
                    format: NSLocalizedString("‘%@’ 다운로드 실패 — steamcmd 가 완료 신호를 내지 않았습니다(시간 초과·네트워크·실행 오류 가능). 터미널에서 `steamcmd +login %@` 세션 캐시를 확인하고 직접 시도해 원인을 파악하세요.",
                                              comment: "무신호 실패 — 로그인 무관 원인"),
                    item.title, usernameInput)
            }
            statusMessage = reason
            downloads[item.id] = DownloadUIState(phase: .failed, entryId: nil, failureReason: reason)
            sawErrorSignal.remove(item.id)
            sawSuccessSignal.remove(item.id)
            return
        }
        sawErrorSignal.remove(item.id)
        sawSuccessSignal.remove(item.id)
        let entry: LibraryEntry
        do { entry = try library.registerDownload(url, workshopItemID: item.id, rating: item.voteScore) }
        catch {
            // [2026-08-25] **이 분기는 사유를 아예 안 남기고 있었다.** 다운로드는 성공했는데
            // 라이브러리 임포트가 실패한 경우인데, 타일은 "다운로드 실패" 만 말하고 화면 어디에도
            // 왜인지가 없었다(위 세 분기와 달리 `statusMessage` 도 안 세웠다). 문구를 새로 만든다.
            let reason = (error as? LibraryViewModel.WorkshopInstallError)?.errorDescription
                ?? (error is LibraryStore.PersistenceError ? LibraryViewModel.importStorageFailure : String(
                format: NSLocalizedString("‘%@’ 은(는) 받았지만 라이브러리에 넣지 못했습니다. project.json 또는 재생 파일을 읽을 수 없습니다.",
                                          comment: "다운로드는 성공, 임포트 실패"),
                item.title))
            statusMessage = reason
            downloads[item.id] = DownloadUIState(phase: .failed, entryId: nil, failureReason: reason)
            return
        }
        downloads[item.id] = DownloadUIState(phase: .done, entryId: entry.id, failureReason: nil)
    }

    func apply(_ item: WorkshopItem) {
        guard let entryId = downloadState(for: item)?.entryId,
              let entry = library.entries.first(where: { $0.id == entryId }) else { return }
        _ = library.apply(entry)
    }
}

/// .task 취소(탭 이탈 등) 식별 — URLSession 은 경로/OS 에 따라 CancellationError 또는
/// URLError.cancelled 로 throw 하므로 둘 다 취소로 본다.
private func isCancellation(_ error: Error) -> Bool {
    error is CancellationError || (error as? URLError)?.code == .cancelled
}
