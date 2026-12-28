import SwiftUI

/// 검색(디스커버) 탭 — Steam QueryFiles 정렬 4종을 가로 레일 행으로 조합한다. 신규 네트워크 코드 없음
/// (WorkshopClient 재사용, 스펙 §디스커버). 행별 로드는 동시에, 실패는 행 단위로 격리한다.
@MainActor
final class DiscoverViewModel: ObservableObject {
    enum RowState: Equatable {
        case loading
        case loaded([WorkshopItem])
        /// 연관값은 **이미 현지화된 문구**다 — 뷰가 그대로 표시한다(§5.0).
        case failed(String)
    }

    struct Row: Identifiable, Equatable {
        let sort: WorkshopSort
        var state: RowState = .loading
        var id: Int { sort.rawValue }

        /// 레일 제목. **이미 현지화된 문자열**이다 — `WorkshopSort.label` 과 같은 이유로
        /// enum 계산 프로퍼티는 커버리지 스캐너에 잡히지 않아, 감싸지 않으면 영어 시스템에서
        /// 레일 제목만 한국어로 남는다.
        ///
        /// 정렬 라벨(`WorkshopSort.label`)과 문구가 다른 것은 의도다 — 이쪽은 편집자가 붙인
        /// 진열대 이름이고, 저쪽은 메뉴에서 고르는 축의 이름이라 어투가 다르다.
        var title: String {
            switch sort {
            case .trend: return NSLocalizedString("인기 급상승", comment: "디스커버 레일 제목")
            case .latest: return NSLocalizedString("최신 등록", comment: "디스커버 레일 제목")
            case .subscriptions: return NSLocalizedString("구독 순", comment: "디스커버 레일 제목")
            case .votes: return NSLocalizedString("평점 순", comment: "디스커버 레일 제목")
            }
        }
    }

    static let rowSorts: [WorkshopSort] = [.trend, .latest, .subscriptions, .votes]
    static let rowItemCount = 12

    @Published private(set) var rows: [Row] = DiscoverViewModel.rowSorts.map { Row(sort: $0) }

    private let client: WorkshopClient
    private let keyProvider: () -> String?
    private var attemptedLoad = false
    /// 마지막으로 로드한 키. 키가 바뀌면(재발급/계정 변경) 낡은 레일을 버리고 재로드한다.
    private var loadedKey: String?
    private var generation = UUID()
    private var requests: [Int: UUID] = [:]
    private var settled: [Int: RowState] = [:]

    init(client: WorkshopClient = .live(),
         keyProvider: @escaping () -> String? = { SteamAPIKeyStore.load() }) {
        self.client = client
        self.keyProvider = keyProvider
    }

    /// 키를 바꾸거나 다시 진입하면 이전 그룹 전체를 무효화한다. 개별 재시도는 해당 행만 교체한다.
    func loadIfNeeded() async {
        guard !Task.isCancelled else { return }
        let key = keyProvider()
        guard !attemptedLoad || key != loadedKey else { return }
        let batch = UUID()
        generation = batch
        loadedKey = key
        attemptedLoad = false
        requests.removeAll()
        settled.removeAll()
        rows = Self.rowSorts.map { Row(sort: $0) }
        guard let key else { return }
        await withTaskGroup(of: Void.self) { group in
            for index in rows.indices {
                requests[index] = batch
                group.addTask { await self.loadRow(at: index, key: key, request: batch) }
            }
        }
        guard batch == generation, !Task.isCancelled, key == keyProvider() else { return }
        // URLSession 단독 취소로 결과가 없는 행도 탭 재진입 시 다시 불러온다.
        attemptedLoad = settled.count == rows.count
    }

    func reload(_ sort: WorkshopSort) async {
        guard !Task.isCancelled else { return }
        guard let key = keyProvider(), key == loadedKey else {
            await loadIfNeeded()
            return
        }
        guard let index = rows.firstIndex(where: { $0.sort == sort }) else { return }
        let request = UUID()
        requests[index] = request
        rows[index].state = .loading
        await loadRow(at: index, key: key, request: request)
    }

    private func loadRow(at index: Int, key: String, request: UUID) async {
        guard requests[index] == request, !Task.isCancelled else { return }
        let result: RowState?
        do {
            let items = try await client.search(apiKey: key, page: 1, numPerPage: Self.rowItemCount,
                                                searchText: "", sort: rows[index].sort)
            result = .loaded(items)
        } catch {
            result = isCancellation(error) ? nil : .failed((error as? LocalizedError)?.errorDescription
                                                          ?? error.localizedDescription)
        }
        guard requests[index] == request, key == keyProvider() else { return }
        requests[index] = nil
        if let result, !Task.isCancelled { settled[index] = result }
        rows[index].state = settled[index] ?? .loading
    }
}

/// .task 취소(탭 이탈 등) 식별 — URLSession 은 경로/OS 에 따라 CancellationError 또는
/// URLError.cancelled 로 throw 하므로 둘 다 취소로 본다.
private func isCancellation(_ error: Error) -> Bool {
    error is CancellationError || (error as? URLError)?.code == .cancelled
}
