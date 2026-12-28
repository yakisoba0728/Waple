import Foundation
import WapleCore
import WapleLibrary

/// 유형 필터 축. **표시 라벨은 더 이상 여기 없다** — 유형이 사이드바 항목으로 승격하면서
/// 라벨의 주인이 사이드바(`SidebarView`)가 됐다. 계산 프로퍼티로 남겨 두면 사이드바 문구와
/// 두 벌이 되고, 두 벌은 갈라진다(종전 라벨은 사이드바가 쓰는 "씬" 이 아니라 "장면" 이었다).
/// `.all` 은 사이드바 행이 아니라 이 열거의 '무필터' 값이다(`LibraryFiltering.entryType` 참조).
enum LibraryTypeFilter: String, CaseIterable {
    case all, scene, video, web, image
}

enum LibrarySortOrder: String, CaseIterable {
    case recentFirst, name
    /// 정렬 메뉴 표시 라벨.
    ///
    /// 열거형 계산 프로퍼티는 현지화 오라클의 사각지대다 — 스캐너는 정해진 표시 API 이름 뒤의
    /// 리터럴만 찾으므로 `return "최근 추가순"` 은 어떤 패턴에도 안 걸리고, 호출부는
    /// `Text(order.label)` 비현지화 오버로드로 붙는다. 컴파일도 되고 테스트도 초록인데
    /// 영어 시스템에서 정렬 메뉴만 한국어로 남는다(2026-08-17 실측 결함).
    /// 여기서 완성해 넘기면 리터럴이 오라클에 잡히고 값도 이미 번역돼 있다.
    var label: String {
        switch self {
        case .recentFirst: return NSLocalizedString("최근 추가순", comment: "라이브러리 정렬")
        case .name: return NSLocalizedString("이름순", comment: "라이브러리 정렬")
        }
    }
}

/// 필터 기준(사이드바 상태). 빈 집합 = 그 축 무필터.
struct LibraryFilterCriteria: Equatable {
    var types: Set<LibraryTypeFilter> = []
    var tags: Set<String> = []
    var ratings: Set<String> = []
    var favoritesOnly = false
    var isActive: Bool { !types.isEmpty || !tags.isEmpty || !ratings.isEmpty || favoritesOnly }
}

/// 그리드 표시용 순수 필터/정렬 — 스토어 순서(추가순)를 입력으로 받는다.
enum LibraryFiltering {
    /// - Parameters:
    ///   - availableTags: "전체 선택 = 무필터" 판정의 모집단. **팝오버가 나열하는 것과 같은
    ///     집합이어야 한다.** nil 이면 입력 엔트리에서 유도한다(순수 단위 테스트 편의 — 폴더
    ///     스코프가 없는 호출부에서는 두 값이 같다).
    ///   - availableRatings: 나이등급 축의 같은 것.
    static func apply(_ entries: [LibraryEntry], search: String,
                      criteria: LibraryFilterCriteria, sort: LibrarySortOrder,
                      isFavorite: (String) -> Bool,
                      availableTags: Set<String>? = nil,
                      availableRatings: Set<String>? = nil) -> [LibraryEntry] {
        var out = entries
        // 감사 V06: 선택 집합이 그 축의 available 전체를 덮으면(사이드바 '전체' 버튼 또는 개별 토글
        // 전부 체크) 그 축은 무필터로 간주 — 종전엔 이 상태도 필터 활성이라 태그/등급 없는 배경이 전부
        // 숨겨졌다.
        //
        // **[r3-M24] 그 모집단은 호출부가 준다 — 입력 엔트리에서 유도하면 안 된다.**
        // 종전 주석은 "필터가 켜진 상태에선 입력이 전체 엔트리라 같은 집합이 된다" 는 전제로
        // `entries` 에서 유도했는데, 사이드바 폴더가 생기면서 그 전제가 깨졌다:
        // `LibraryViewModel.filteredEntries` 는 `LibraryFolders.scoped` 로 **폴더 범위만** 넘긴다.
        // 반면 태그/등급 팝오버 목록은 `availableTags`/`availableRatings`(전체 엔트리)에서 온다.
        // 그래서 폴더를 고르면 좁아진 쪽이 모집단이 되고, 사용자가 팝오버에서 고른 집합이
        // `isSuperset(of:)` 를 **쉽게** 만족해 그 축이 통째로 건너뛰어졌다 — 필터를 켰는데
        // 아무것도 걸러지지 않는 조용한 붕괴다(극단: 폴더 안 배경에 태그가 하나도 없으면
        // 모집단이 빈 집합이라 어떤 선택도 superset 이 된다).
        let allTags = availableTags ?? Set(entries.flatMap { $0.tags ?? [] })
        let allRatings = availableRatings ?? Set(entries.compactMap(\.contentRating))
        // 감사 V07: 유형 축도 동일 규약 — available 은 사이드바가 나열하는 고정 3종(동적 유도 불필요).
        // 3종 전부 체크 = 무필터 — entryType 이 .all 로 매핑되는 배경(preset 등)도 그대로 보인다.
        let allTypes = Set(LibraryTypeFilter.allCases).subtracting([.all])
        let q = search.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty {
            // 제목뿐 아니라 태그·지역화 유형 라벨까지 매칭(합집합) — 사용자가 장르/테마 단어로 검색해도
            // 그 메타데이터가 태그에만 있어 0건이 되던 문제(w5d-library). 제목 매칭 우선순위는 그대로
            // 유지(먼저 검사) — 이후 sort 단계는 매칭 경로를 구분하지 않는다(기존과 동일 규약).
            out = out.filter { entry in
                matches(entry.title, q)
                    || (entry.tags ?? []).contains { matches($0, q) }
                    || matches(NowPlayingSubtitle.typeLabel(entry.typeRaw), q)
            }
        }
        if !criteria.types.isEmpty, !criteria.types.isSuperset(of: allTypes) {   // 감사 V07: 전체 선택 = 무필터
            out = out.filter { criteria.types.contains(entryType($0)) }
        }
        if !criteria.tags.isEmpty, !criteria.tags.isSuperset(of: allTags) {   // 감사 V06: 전체 선택 = 무필터
            out = out.filter { !(criteria.tags.isDisjoint(with: $0.tags ?? [])) }
        }
        if !criteria.ratings.isEmpty, !criteria.ratings.isSuperset(of: allRatings) {   // 감사 V06: 동일
            out = out.filter { $0.contentRating.map { criteria.ratings.contains($0) } ?? false }
        }
        if criteria.favoritesOnly {
            out = out.filter { isFavorite($0.id) }
        }
        switch sort {
        case .recentFirst: return out.reversed()   // 스토어는 import 순 append — 역순 = 최신순
        // 이름순은 실행 로케일과 무관하게 결정적이어야 한다(ko 로케일은 한글을 라틴보다 앞세움) —
        // 로케일 미지정 비교(케이스 무시·숫자 인지)로 고정.
        case .name: return out.sorted {
            $0.title.compare($1.title, options: [.caseInsensitive, .numeric]) == .orderedAscending
        }
        }
    }

    /// 검색/필터가 활성인데 결과가 0건인가(그리드 dead-end 판정, w5d-library). 활성이 아니면(예: 빈
    /// 폴더를 그냥 탐색 중) 대상이 아니다 — 그 경우는 원래 비어있을 수 있는 정상 상태다.
    static func isSearchOrFilterDeadEnd(searchText: String, criteria: LibraryFilterCriteria, filteredCount: Int) -> Bool {
        let active = !searchText.trimmingCharacters(in: .whitespaces).isEmpty || criteria.isActive
        return active && filteredCount == 0
    }

    private static func matches(_ text: String, _ q: String) -> Bool {
        text.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    static func entryType(_ e: LibraryEntry) -> LibraryTypeFilter {
        let type = WallpaperType.from(e.typeRaw)
        if type.isImage { return .image }
        switch type {
        case .scene: return .scene
        case .video: return .video
        case .web: return .web
        default: return .all   // preset 등 — 타입 필터에 안 걸리고 '전체'에만 표시
        }
    }
}

/// 폴더 스코프.
///
/// ## 루트가 더 이상 걸러내지 않는다 (2026-08-17)
///
/// 종전에는 WE 의 디렉터리 모델을 따랐다 — 루트 = 폴더 타일 + 미소속 항목, 폴더 안 = 그
/// 폴더 항목만. 그 모델은 **그리드에 폴더 타일이 있다는 전제**로만 성립한다. 폴더가
/// 사이드바로 올라가고 타일이 사라지면, 루트에서 걸러낸 항목은 그리드 어디에서도 보이지
/// 않게 된다. 모든 배경을 폴더에 넣은 사용자는 '전체' 를 눌렀을 때 아무 메시지도 없는 빈
/// 스크롤 영역을 본다(무결과 안내는 검색·필터가 활성일 때만 뜬다) — 조용한 데드엔드다.
///
/// 사이드바 모델에서 폴더는 디렉터리가 아니라 **걸러보기**다. 그래서 '전체' 는 말 그대로
/// 전체이고, 폴더 행을 고르면 그 폴더로 좁힌다. 한 배경이 '전체' 와 자기 폴더 양쪽에
/// 보이는 것은 사진 앱의 앨범과 같은 관계라 낯설지 않다.
enum LibraryFolders {
    /// - Parameter active: 사이드바에서 고른 폴더. nil = 좁히지 않음.
    static func scoped(_ entries: [LibraryEntry], folders: [FolderStore.Folder],
                       active: String?) -> [LibraryEntry] {
        guard let active else { return entries }
        let ids = folders.first { $0.name == active }?.ids ?? []
        return entries.filter { ids.contains($0.id) }
    }
}
