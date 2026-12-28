import Foundation
import WapleCore
import WapleLibrary

/// `PlaylistStore`(우리 스키마) → `PlaylistSettings`(WE 스키마) 번역.
///
/// 저장된 목록은 실수 분 간격과 WE의 모드 전체를 사용한다. Waple의 로그인 전용 옵션은
/// 별도 로그인 실행 이벤트에서만 소비하므로 delay를 0으로 넘긴다. WE 원본 파서의 규약은 유지한다.
/// 이전 Bool/정수 분 오버로드는 기존 데이터와 호출부의 동작을 보존한다.
enum PlaylistSettingsBridge {

    static func shouldSchedule(configuration: PlaylistConfiguration) -> Bool {
        configuration.enabled && !configuration.ids.isEmpty && configuration.mode != .never && configuration.mode != .logon
            && (configuration.ids.count > 1 || configuration.beginFirst
                || configuration.mode == .daytime || configuration.mode == .dayOfWeek)
    }

    static func settings(configuration: PlaylistConfiguration) -> PlaylistSettings {
        PlaylistSettings(delayMinutes: configuration.mode == .logon ? 0 : Float(configuration.delayMinutes),
            order: configuration.shuffle ? .random : .sorted,
            mode: configuration.enabled ? configuration.mode : .never,
            videoSequence: configuration.videoSequence, updateOnPause: configuration.updateOnPause,
            beginFirst: configuration.beginFirst, playIntro: configuration.playIntro,
            transitionConfigValue: configuration.transitionConfigValue,
            transitionTimeMillis: configuration.transitionTimeMillis,
            transitionPool: configuration.transitionPool)
    }

    static func items(configuration: PlaylistConfiguration) -> [PlaylistItem] {
        zip(configuration.ids, configuration.effectiveDaytimeEnds)
            .map { PlaylistItem(file: $0.0, daytimeEnd: $0.1, preset: configuration.presetIDs[$0.0] ?? "") }
    }

    static func settings(enabled: Bool, intervalMinutes: Int, shuffle: Bool) -> PlaylistSettings {
        PlaylistSettings(
            delayMinutes: Float(max(intervalMinutes, 1)),
            order: shuffle ? .random : .sorted,
            mode: enabled ? .timer : .never,
            // Legacy callers did not opt into completed-video sequencing.
            videoSequence: false,
            // 종전 `PlaylistScheduling.shouldAdvanceNow(isPaused:)` 와 같은 값 — 정지 중엔 멈춘다.
            updateOnPause: false,
            beginFirst: false,
            playIntro: false,
            // Legacy callers keep their previous hard-cut behavior.
            transitionConfigValue: PlaylistTransitionKind.noTransition.weConfigValue
        )
    }
}

/// 비동기 후보 적용까지 포함한 한 번의 재생목록 전진 결말.
enum PlaylistAdvanceResolution: Equatable {
    case applied(screenKey: String, entryId: String)
    case exhausted(screenKey: String)
    case cancelled(screenKey: String)
}

/// 재생목록 스케줄러의 **앱 측 소비자**. `AppDelegate` 가 붙잡는 것은 이 객체 하나다.
///
/// 왜 `AppDelegate` 밖인가
/// ----------------------
/// `AppDelegate.swift` 는 리눅스 타입체크 제외 파일이라(`APP_EXCLUDED`) 거기 쓴 코드는
/// macOS CI 가 처음 본다. 이 파일은 제외가 아니므로 `linux-render-typecheck.sh --app` 이
/// 매번 타입체크하고, `WapleAppTests` 가 `AppDelegate` 없이 직접 인스턴스화해 판정한다.
/// 그래서 배선의 **판단**은 전부 여기 있고 `AppDelegate` 에는 호출과 마운트만 남는다.
///
/// 시간의 소유자
/// ------------
/// WE 는 프레임 델타를 누적한다(§6.1). 우리는 1초 틱이라 `Date()` 차분을 쓰는데, 그 차분은
/// 절전·시계 조정으로 튈 수 있다 — 그래서 `PlaylistSettings.clampedTickDelta` 의 5초 상한을
/// **순수층이** 걸어 준다. 이 클래스는 마지막 틱 시각만 들고 있는다.
@MainActor
final class PlaylistDriver {

    typealias CandidateApply =
        (String, @escaping (WallpaperApplyResolution) -> Void) -> WallpaperApplyDisposition

    /// One walk survives asynchronous media preparation. No index is mounted twice, even when
    /// beginFirst and the sorted cursor both yield zero, or the shuffle bag refills mid-walk.
    private final class Walk {
        let screenKey: String
        let configurationId: String?
        let entries: [String]
        let settings: PlaylistSettings
        let now: Date
        let apply: CandidateApply
        let completion: (PlaylistAdvanceResolution) -> Void
        var beginning: Bool
        var visited = Set<Int>()
        var drawsLeft: Int

        init(screenKey: String, configurationId: String?, entries: [String], settings: PlaylistSettings,
             now: Date, beginning: Bool, apply: @escaping CandidateApply,
             completion: @escaping (PlaylistAdvanceResolution) -> Void) {
            self.screenKey = screenKey
            self.configurationId = configurationId
            self.entries = entries
            self.settings = settings
            self.now = now
            self.beginning = beginning
            self.apply = apply
            self.completion = completion
            // Partial bag plus one refill covers all available candidates. Clock modes have a
            // single authored slot, so a failure must not switch to a different time or weekday.
            drawsLeft = settings.mode.usesTimerTick ? 2 * entries.count + 1 : 1
        }
    }

    private struct PendingAdvance {
        let token: UInt64
        let walk: Walk
        let index: Int
        let beginning: Bool
    }

    /// 경과시간을 파일에 되쓰는 최소 간격. 매 틱 쓰면 1초마다 디스크가 돌고, 안 쓰면 강제 종료에
    /// 전부 잃는다. 60초면 최악의 손실이 1분치다.
    static let persistIntervalSeconds: TimeInterval = 60

    private var runtime: PlaylistRuntime
    private let stateTime: PlaylistStateTimeStore
    private let calendar: Calendar
    /// 재생목록 순서대로의 라이브러리 엔트리 id. `runtime.items` 의 인덱스와 1:1 이다.
    private var entryIds: [String] = []
    private var screenEntryIds: [String: [String]] = [:]
    private var lastScreenSelections: [String: String] = [:]
    private var begunScreens = Set<String>()
    private var lastScheduledScreen: String?
    private var retryAfter: [String: Date] = [:]
    private var lastConfigurationIds: [String: String] = [:]
    private var lastTick: Date?
    private var lastPersist: Date?
    private var reportedPersistenceError = false
    var onPersistenceFailure: (() -> Void)?
    /// 마지막으로 본 전역 선택. 우리가 건 것도 다음 sync 에서 여기 들어오므로, 값이 어긋난
    /// 한 틱 동안만 adopt 가 한 번 더 돌고(이미 0 인 시계를 0 으로 되돌린다) 그 뒤로 조용하다.
    private var lastGlobalEntryId: String?
    private var hasSynced = false
    /// RendererSwap 하나가 앱 전체 화면 세트를 교체하므로 pending 전진도 전역 한 개만 허용한다.
    /// 같은 1초 틱이 다시 와도 후보/ffmpeg 작업을 중복 시작하지 않는다.
    private var pendingAdvance: PendingAdvance?
    private var nextPendingToken: UInt64 = 0

    init(stateTime: PlaylistStateTimeStore, calendar: Calendar = .current) {
        self.stateTime = stateTime
        self.calendar = calendar
        self.runtime = PlaylistRuntime()
        // 재부팅 너머로 나른 경과시간 — 없으면 전부 0 에서 시작한다(첫 실행과 같다).
        runtime.restoreElapsed(stateTime.elapsedByScreen)
    }

    /// 스토어와 화면 목록을 다시 읽는다. 매 틱 불러도 되도록 싸게 만들어 뒀다(문자열 배열 비교).
    ///
    /// - Parameter screenKeys: **재생목록이 굴리는 화면만** 넘긴다. 사용자가 `monitors.json` 으로
    ///   고정한 화면은 여기 들어오면 안 된다 — 그 화면은 사용자가 그 배경을 못박은 것이다.
    /// - Parameter currentEntryId: 지금 주 화면에 걸린 전역 선택. **이 값이 우리가 마지막으로 건
    ///   것과 다르면 사용자가 직접 바꾼 것**이므로 그 화면의 시계를 되돌린다. 안 그러면 방금 고른
    ///   배경이 몇 초 만에 넘어간다 — 경과시간이 재부팅 너머로 이어지는 지금은 특히 그렇다
    ///   (앱이 뜨자마자 전 회차의 59분이 살아 있을 수 있다).
    func sync(enabled: Bool,
              intervalMinutes: Int,
              shuffle: Bool,
              ids: [String],
              screenKeys: [String],
              currentEntryId: String?) {
        entryIds = ids
        screenEntryIds.removeAll()
        runtime.apply(settings: PlaylistSettingsBridge.settings(enabled: enabled,
                                                               intervalMinutes: intervalMinutes,
                                                               shuffle: shuffle),
                      items: ids.map { PlaylistItem(file: $0) })
        if runtime.activeScreens != screenKeys { runtime.setActiveScreens(screenKeys) }
        // **첫 sync 는 기준선만 잡는다.** 여기서 adopt 하면 앱이 뜨자마자 파일에서 되살린
        // 경과시간이 0 으로 지워져 영속이 통째로 무의미해진다(복원 → 즉시 리셋).
        if hasSynced, currentEntryId != lastGlobalEntryId, let primary = screenKeys.first {
            adopt(entryId: currentEntryId, screenKey: primary)
        }
        lastGlobalEntryId = currentEntryId
        hasSynced = true
    }

    /// Rich per-screen settings retain the old Bool/int API for existing callers.
    func sync(settingsByScreen: [String: PlaylistSettings], itemsByScreen: [String: [PlaylistItem]],
              screenKeys: [String], currentEntryIds: [String: String], configurationIds: [String: String] = [:]) {
        if runtime.activeScreens != screenKeys { runtime.setActiveScreens(screenKeys) }
        for key in screenKeys {
            let settings = settingsByScreen[key] ?? PlaylistSettings(mode: .never)
            let items = itemsByScreen[key] ?? []
            let oldItems = screenEntryIds[key]
            let previouslyBegan = runtime.settings(for: key).beginFirst
            let changedConfiguration = lastConfigurationIds[key] != nil
                && lastConfigurationIds[key] != configurationIds[key]
            runtime.apply(settings: settings, items: items, screenKey: key)
            screenEntryIds[key] = items.map { $0.preset.isEmpty ? $0.file : $0.preset }
            let orderChanged = oldItems != nil && oldItems != screenEntryIds[key]
            if changedConfiguration || orderChanged || previouslyBegan != runtime.settings(for: key).beginFirst {
                begunScreens.remove(key)
                retryAfter.removeValue(forKey: key)
            }
            let current = currentEntryIds[key]
            let index = current.flatMap { screenEntryIds[key]?.firstIndex(of: $0) }
            if oldItems == nil {
                runtime.restoreSelection(index: index, screenKey: key)
            } else if changedConfiguration || current != lastScreenSelections[key] {
                runtime.adopt(index: index, screenKey: key)
                runtime.restoreSelection(index: index, screenKey: key)
            } else if orderChanged {
                runtime.restoreSelection(index: index, screenKey: key)
            }
        }
        lastScreenSelections = currentEntryIds
        lastConfigurationIds = configurationIds
    }

    private func ids(for screenKey: String) -> [String] { screenEntryIds[screenKey] ?? entryIds }

    func shouldAdvanceOnVideoEnd(screenKey: String) -> Bool {
        let entries = ids(for: screenKey)
        return (entries.count > 1 || entries.first != lastScreenSelections[screenKey])
            && runtime.shouldAdvanceOnVideoEnd(screenKey: screenKey)
    }

    func nextScheduledScreen(due: Set<String>, now: Date) -> String? {
        let screens = runtime.activeScreens
        let start = lastScheduledScreen.flatMap { screens.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
        let ordered = screens.dropFirst(start) + screens.prefix(start)
        let next = ordered.first { key in
            due.contains(key) && now >= (retryAfter[key] ?? .distantPast)
        }
        if let next { lastScheduledScreen = next }
        return next
    }

    func needsBeginning(screenKey: String) -> Bool {
        !begunScreens.contains(screenKey) && runtime.settings(for: screenKey).beginFirst
            && !ids(for: screenKey).isEmpty
    }

    @discardableResult
    func requestBeginning(screenKey: String, now: Date, apply: @escaping CandidateApply,
                          completion: @escaping (PlaylistAdvanceResolution) -> Void = { _ in }) -> WallpaperApplyDisposition {
        guard pendingAdvance == nil else { return .pending }
        guard needsBeginning(screenKey: screenKey) else { return .failed }
        begunScreens.insert(screenKey)
        return startWalk(screenKey: screenKey, now: now, beginning: true, apply: apply, completion: completion)
    }

    /// 틱 한 번. **아직 아무것도 걸지 않는다** — 전진하고 싶은 화면 키만 돌려준다.
    ///
    /// - Parameter isVideo: 인트로와 영상 종료 대기를 위해 실제 표시 중인 화면별 유형을 전달한다.
    func tick(now: Date, isPaused: Bool, isVideo: (String) -> Bool = { _ in false }) -> [String] {
        tick(now: now, isPaused: { _ in isPaused }, isVideo: isVideo)
    }

    func tick(now: Date, isPaused: (String) -> Bool, isVideo: (String) -> Bool = { _ in false }) -> [String] {
        let previous = lastTick ?? now
        lastTick = now
        let delta = Float(now.timeIntervalSince(previous))
        let wants = runtime.tick(deltaSeconds: delta,
                                 isPaused: isPaused,
                                 now: PlaylistClockReading(date: now, calendar: calendar),
                                 isVideo: isVideo)
        persistIfDue(now: now)
        return wants
    }

    /// 비동기 선준비가 가능한 후보 적용. `.pending`은 후보를 예약만 하고, 완료 콜백의
    /// `.applied`가 도착했을 때만 runtime cursor/clock을 commit·persist한다.
    ///
    /// 실패 콜백이면 같은 advance의 남은 후보를 즉시 계속 순회한다. 새 사용자 적용이 세대를
    /// 교체해 `.cancelled`가 오면 순회를 중단한다 — 옛 재생목록 요청이 새 선택을 덮지 않는다.
    @discardableResult
    func requestAdvance(
        screenKey: String,
        now: Date,
        apply: @escaping CandidateApply,
        completion: @escaping (PlaylistAdvanceResolution) -> Void = { _ in }
    ) -> WallpaperApplyDisposition {
        guard pendingAdvance == nil else { return .pending }
        return startWalk(screenKey: screenKey, now: now, beginning: false, apply: apply, completion: completion)
    }

    var hasPendingAdvance: Bool { pendingAdvance != nil }

    private func startWalk(screenKey: String, now: Date, beginning: Bool, apply: @escaping CandidateApply,
                           completion: @escaping (PlaylistAdvanceResolution) -> Void) -> WallpaperApplyDisposition {
        let walk = Walk(screenKey: screenKey, configurationId: lastConfigurationIds[screenKey],
                        entries: ids(for: screenKey), settings: runtime.settings(for: screenKey),
                        now: now, beginning: beginning, apply: apply, completion: completion)
        return continueAdvance(walk)
    }

    private func isCurrent(_ walk: Walk) -> Bool {
        runtime.activeScreens.contains(walk.screenKey)
            && lastConfigurationIds[walk.screenKey] == walk.configurationId
            && ids(for: walk.screenKey) == walk.entries
            && runtime.settings(for: walk.screenKey) == walk.settings
    }

    private func continueAdvance(_ walk: Walk) -> WallpaperApplyDisposition {
        let key = walk.screenKey
        let reading = PlaylistClockReading(date: walk.now, calendar: calendar)
        while walk.drawsLeft > 0 && walk.visited.count < walk.entries.count {
            guard isCurrent(walk) else {
                walk.completion(.cancelled(screenKey: key))
                return .failed
            }
            walk.drawsLeft -= 1
            let first = walk.beginning
            walk.beginning = false
            guard let index = first ? 0 : runtime.nextCandidate(screenKey: key, now: reading),
                  walk.entries.indices.contains(index) else { break }
            guard walk.visited.insert(index).inserted else { continue }
            nextPendingToken &+= 1
            let token = nextPendingToken
            let pending = PendingAdvance(token: token, walk: walk, index: index, beginning: first)
            pendingAdvance = pending
            // Application can resolve a request inline (e.g. a synchronous mount failure).
            // Drain these failures iteratively as well as ordinary .failed dispositions.
            var returned = false
            var immediate: WallpaperApplyResolution?
            let disposition = walk.apply(walk.entries[index]) { [weak self] resolution in
                if returned {
                    self?.resolvePendingAdvance(token: token, resolution: resolution)
                } else if immediate == nil {
                    immediate = resolution
                }
            }
            returned = true
            if disposition == .pending && immediate == nil { return .pending }
            let result = immediate ?? (disposition == .applied ? .applied : .failed)
            guard pendingAdvance?.token == token else { return disposition }
            pendingAdvance = nil
            if let outcome = finishAttempt(pending, result) { return outcome }
        }
        delayRetry(screenKey: key, now: walk.now)
        walk.completion(.exhausted(screenKey: key))
        return .failed
    }

    /// nil means the next candidate in this walk should be attempted.
    private func finishAttempt(_ pending: PendingAdvance,
                               _ resolution: WallpaperApplyResolution) -> WallpaperApplyDisposition? {
        let walk = pending.walk
        let key = walk.screenKey
        guard resolution != .cancelled, isCurrent(walk) else {
            if pending.beginning { begunScreens.remove(key) }
            walk.completion(.cancelled(screenKey: key))
            return .failed
        }
        guard resolution == .applied else { return nil }
        let id = walk.entries[pending.index]
        commit(index: pending.index, entryId: id, screenKey: key, beginning: pending.beginning, now: walk.now)
        walk.completion(.applied(screenKey: key, entryId: id))
        return .applied
    }

    private func resolvePendingAdvance(token: UInt64, resolution: WallpaperApplyResolution) {
        guard let pending = pendingAdvance, pending.token == token else { return }
        pendingAdvance = nil
        if finishAttempt(pending, resolution) == nil { _ = continueAdvance(pending.walk) }
    }

    private func commit(index: Int, entryId: String, screenKey: String, beginning: Bool, now: Date) {
        lastScreenSelections[screenKey] = entryId
        retryAfter.removeValue(forKey: screenKey)
        if beginning { runtime.commitBeginning(screenKey: screenKey) }
        else { runtime.commit(index: index, screenKey: screenKey) }
        persist(now: now)
    }

    private func delayRetry(screenKey: String, now: Date) {
        retryAfter[screenKey] = max(now, lastTick ?? now).addingTimeInterval(5)
    }

    /// 사용자가 그 화면의 배경을 직접 바꿨다. 전진이 아니므로 시계만 되돌린다.
    func adopt(entryId: String?, screenKey: String) {
        runtime.adopt(index: entryId.flatMap { ids(for: screenKey).firstIndex(of: $0) }, screenKey: screenKey)
    }

    /// 화면별 경과시간(초) — 진단·테스트용.
    var elapsedByScreen: [String: Float] { runtime.elapsedByScreen }

    /// 지금 상태를 파일에 쓴다. 종료 직전에 부른다.
    func persist(now: Date = Date()) {
        lastPersist = now
        if stateTime.save(runtime.elapsedByScreen, now: now) {
            reportedPersistenceError = false
        } else if !reportedPersistenceError {
            reportedPersistenceError = true
            onPersistenceFailure?()
        }
    }

    private func persistIfDue(now: Date) {
        guard let last = lastPersist else { lastPersist = now; return }
        guard now.timeIntervalSince(last) >= Self.persistIntervalSeconds else { return }
        persist(now: now)
    }
}
