import XCTest
import WapleCore
import WapleLibrary
@testable import Waple

@MainActor
final class PlaylistFeatureRuntimeTests: XCTestCase {
    private func withDriver(_ body: (PlaylistDriver) throws -> Void) rethrows {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(PlaylistDriver(stateTime: PlaylistStateTimeStore(baseDirectory: root)))
    }

    func testPerScreenFractionalAndUpdateOnPauseSettingsReachTheScheduler() {
        withDriver { driver in
            driver.sync(settingsByScreen: [
                "fast": PlaylistSettings(delayMinutes: 0.01, order: .sorted, updateOnPause: true),
                "slow": PlaylistSettings(delayMinutes: 1, order: .sorted)
            ], itemsByScreen: ["fast": [PlaylistItem(file: "a"), PlaylistItem(file: "b")],
                               "slow": [PlaylistItem(file: "x"), PlaylistItem(file: "y")]],
                screenKeys: ["fast", "slow"], currentEntryIds: [:])
            let now = Date(timeIntervalSince1970: 1000)
            _ = driver.tick(now: now, isPaused: true)
            XCTAssertEqual(driver.tick(now: now.addingTimeInterval(1), isPaused: true), ["fast"])
            XCTAssertEqual(driver.elapsedByScreen["slow"], 0)
            var applied: [String] = []
            XCTAssertEqual(driver.requestAdvance(screenKey: "fast", now: now) { id, _ in
                applied.append(id); return .applied
            }, .applied)
            XCTAssertEqual(applied, ["a"])
        }
    }

    func testPendingBeginningLatchesIntroOnlyAfterSuccessfulMount() {
        withDriver { driver in
            driver.sync(settingsByScreen: ["screen": PlaylistSettings(delayMinutes: 0.01,
                order: .sorted, videoSequence: false, beginFirst: true, playIntro: true)],
                itemsByScreen: ["screen": [PlaylistItem(file: "intro"), PlaylistItem(file: "regular")]],
                screenKeys: ["screen"], currentEntryIds: [:])
            var finish: ((WallpaperApplyResolution) -> Void)?
            XCTAssertFalse(driver.shouldAdvanceOnVideoEnd(screenKey: "screen"))
            XCTAssertEqual(driver.requestBeginning(screenKey: "screen", now: Date()) { id, callback in
                XCTAssertEqual(id, "intro"); finish = callback; return .pending
            }, .pending)
            XCTAssertFalse(driver.shouldAdvanceOnVideoEnd(screenKey: "screen"))
            finish?(.applied)
            XCTAssertTrue(driver.shouldAdvanceOnVideoEnd(screenKey: "screen"))
            driver.sync(settingsByScreen: ["screen": PlaylistSettings(delayMinutes: 0.01,
                order: .sorted, videoSequence: false, beginFirst: true, playIntro: true)],
                itemsByScreen: ["screen": [PlaylistItem(file: "intro"), PlaylistItem(file: "regular")]],
                screenKeys: ["screen"], currentEntryIds: ["screen": "intro"])
            XCTAssertTrue(driver.shouldAdvanceOnVideoEnd(screenKey: "screen"))
            XCTAssertFalse(driver.needsBeginning(screenKey: "screen"))
            _ = driver.requestAdvance(screenKey: "screen", now: Date()) { id, _ in
                XCTAssertEqual(id, "regular"); return .applied
            }
            XCTAssertFalse(driver.shouldAdvanceOnVideoEnd(screenKey: "screen"))
        }
    }

    func testDisablingAnActiveIntroLetsTheNextTimerAdvanceExactlyOnce() {
        withDriver { driver in
            let now = Date(timeIntervalSince1970: 1000)
            @MainActor func sync(_ intro: Bool, entry: String? = "intro", mode: PlaylistMode = .timer) {
                let settings = PlaylistSettings(delayMinutes: 0.01, order: .sorted, mode: mode,
                                                videoSequence: false, beginFirst: true, playIntro: intro)
                driver.sync(settingsByScreen: ["screen": settings],
                            itemsByScreen: ["screen": [PlaylistItem(file: "intro"), PlaylistItem(file: "next")]],
                            screenKeys: ["screen"], currentEntryIds: entry.map { ["screen": $0] } ?? [:])
            }
            sync(true, entry: nil)
            _ = driver.requestBeginning(screenKey: "screen", now: now) { _, _ in .applied }
            _ = driver.tick(now: now, isPaused: false, isVideo: { _ in true })
            XCTAssertTrue(driver.shouldAdvanceOnVideoEnd(screenKey: "screen"))
            sync(false)
            XCTAssertFalse(driver.shouldAdvanceOnVideoEnd(screenKey: "screen"))
            let due = driver.tick(now: now.addingTimeInterval(1), isPaused: false, isVideo: { _ in true })
            XCTAssertEqual(due, ["screen"])
            var applied = [String]()
            for key in due {
                _ = driver.requestAdvance(screenKey: key, now: now) { id, _ in applied.append(id); return .applied }
            }
            XCTAssertEqual(applied, ["next"])
            sync(true, entry: "next")
            XCTAssertFalse(driver.shouldAdvanceOnVideoEnd(screenKey: "screen"))
            XCTAssertFalse(driver.needsBeginning(screenKey: "screen"))
            XCTAssertEqual(driver.tick(now: now.addingTimeInterval(1.1), isPaused: false, isVideo: { _ in true }), [])
            sync(false, entry: "next", mode: .never)
            XCTAssertFalse(driver.shouldAdvanceOnVideoEnd(screenKey: "screen"))
        }
    }

    func testDaytimeReorderRefreshesCurrentIndexByID() {
        withDriver { driver in
            let settings = ["screen": PlaylistSettings(mode: .daytime)]
            let first = PlaylistItem(file: "a", daytimeEnd: 1)
            let second = PlaylistItem(file: "b", daytimeEnd: 1)
            let now = Date()
            driver.sync(settingsByScreen: settings, itemsByScreen: ["screen": [first, second]],
                        screenKeys: ["screen"], currentEntryIds: ["screen": "a"])
            XCTAssertTrue(driver.tick(now: now, isPaused: false).isEmpty)
            driver.sync(settingsByScreen: settings, itemsByScreen: ["screen": [second, first]],
                        screenKeys: ["screen"], currentEntryIds: ["screen": "a"])
            XCTAssertEqual(driver.tick(now: now, isPaused: false), ["screen"])
        }
    }

    func testFailedDaytimeCandidateDoesNotRepeatOrBlockAnotherDisplay() {
        withDriver { driver in
            let now = Date()
            let due: Set<String> = ["a", "b"]
            let items = [PlaylistItem(file: "bad", daytimeEnd: 1), PlaylistItem(file: "other", daytimeEnd: 1)]
            driver.sync(settingsByScreen: ["a": PlaylistSettings(mode: .daytime)],
                        itemsByScreen: ["a": items], screenKeys: ["a", "b"], currentEntryIds: [:])
            XCTAssertEqual(driver.nextScheduledScreen(due: due, now: now), "a")
            var attempted: [String] = []
            XCTAssertEqual(driver.requestAdvance(screenKey: "a", now: now) { id, _ in
                attempted.append(id)
                return .failed
            }, .failed)
            XCTAssertEqual(attempted, ["bad"])
            XCTAssertEqual(driver.nextScheduledScreen(due: due, now: now), "b")
            XCTAssertNil(driver.nextScheduledScreen(due: ["a"], now: now))
            XCTAssertEqual(driver.nextScheduledScreen(due: due, now: now.addingTimeInterval(6)), "a")
        }
    }

    func testSingletonVideoEndDoesNotRemountTheCurrentEntry() {
        withDriver { driver in
            driver.sync(settingsByScreen: ["screen": PlaylistSettings(videoSequence: true)],
                        itemsByScreen: ["screen": [PlaylistItem(file: "only")]],
                        screenKeys: ["screen"], currentEntryIds: ["screen": "only"])
            XCTAssertFalse(driver.shouldAdvanceOnVideoEnd(screenKey: "screen"))
        }
    }

    func testSingleTimerEntryDoesNotScheduleRepeatedRemountsButCanBeginOnce() {
        var configuration = PlaylistConfiguration(enabled: true, ids: ["only"])
        XCTAssertFalse(PlaylistSettingsBridge.shouldSchedule(configuration: configuration))
        configuration.beginFirst = true
        XCTAssertTrue(PlaylistSettingsBridge.shouldSchedule(configuration: configuration))
        configuration.mode = .daytime
        configuration.beginFirst = false
        XCTAssertTrue(PlaylistSettingsBridge.shouldSchedule(configuration: configuration))
    }

    func testSavedConfigurationFlagsAndEndpointsAreConsumedByTheProductionBridge() {
        let configuration = PlaylistConfiguration(enabled: true, delayMinutes: 0.125,
            mode: .daytime, ids: ["a", "b"], shuffle: true, videoSequence: true,
            updateOnPause: true, beginFirst: true, playIntro: true, daytimeEnds: ["a": 0.4])
        let settings = PlaylistSettingsBridge.settings(configuration: configuration)
        XCTAssertEqual(settings.delayMinutes, 0.125)
        XCTAssertEqual(settings.mode, .daytime)
        XCTAssertTrue(settings.videoSequence)
        XCTAssertTrue(settings.updateOnPause)
        XCTAssertEqual(PlaylistSettingsBridge.items(configuration: configuration), [
            PlaylistItem(file: "a", daytimeEnd: 0.4), PlaylistItem(file: "b", daytimeEnd: 1)])
    }

    func testLoginOnlyDoesNotArmTimerOrVideoEndEvenAlongsideATimedScreen() {
        let configuration = PlaylistConfiguration(enabled: true, delayMinutes: 0.01, mode: .logon,
                                                 ids: ["a", "b"], videoSequence: true, beginFirst: true)
        XCTAssertFalse(PlaylistSettingsBridge.shouldSchedule(configuration: configuration))
        withDriver { driver in
            let settings = PlaylistSettingsBridge.settings(configuration: configuration)
            let items = PlaylistSettingsBridge.items(configuration: configuration)
            driver.sync(settingsByScreen: ["login": settings, "clock": PlaylistSettings(delayMinutes: 0.01)],
                        itemsByScreen: ["login": items, "clock": items], screenKeys: ["login", "clock"],
                        currentEntryIds: [:])
            let now = Date()
            _ = driver.tick(now: now, isPaused: false)
            XCTAssertEqual(driver.tick(now: now.addingTimeInterval(1), isPaused: false), ["clock"])
            XCTAssertFalse(driver.shouldAdvanceOnVideoEnd(screenKey: "login"))
            XCTAssertFalse(driver.needsBeginning(screenKey: "login"))
            XCTAssertEqual(driver.elapsedByScreen["login"], 0)
        }
        XCTAssertEqual(PlaylistSettings(mode: .logon).normalized().delayMinutes, PlaylistSettings.defaultDelayMinutes,
                       "WE parser may retain a delay. Waple's login-only setting must not change that contract.")
    }

    func testPresetIdentityFlowsThroughPendingMountRestartAndSubsequentOrder() {
        withDriver { driver in
            let items = [PlaylistItem(file: "base", preset: "variant"), PlaylistItem(file: "next")]
            let settings = PlaylistSettings(order: .sorted)
            driver.sync(settingsByScreen: ["s": settings], itemsByScreen: ["s": items],
                        screenKeys: ["s"], currentEntryIds: [:])
            var resolve: ((WallpaperApplyResolution) -> Void)?
            var result: PlaylistAdvanceResolution?
            _ = driver.requestAdvance(screenKey: "s", now: Date(), apply: { id, finish in
                XCTAssertEqual(id, "variant")
                resolve = finish
                return .pending
            }, completion: { result = $0 })
            XCTAssertNil(result)
            resolve?(.applied)
            XCTAssertEqual(result, .applied(screenKey: "s", entryId: "variant"))
        }
        withDriver { driver in
            let items = [PlaylistItem(file: "base", preset: "variant"), PlaylistItem(file: "next")]
            driver.sync(settingsByScreen: ["s": PlaylistSettings(order: .sorted)], itemsByScreen: ["s": items],
                        screenKeys: ["s"], currentEntryIds: ["s": "variant"])
            _ = driver.requestAdvance(screenKey: "s", now: Date()) { id, _ in
                XCTAssertEqual(id, "next")
                return .applied
            }
        }
    }

    func testSavedSlotPresetReachesRuntimeAndBadBindingsArePrunedOnRemoval() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let json = #"{"configurations":[{"ids":["base","other"],"presetIDs":{"base":"variant","other":"other","orphan":"that"}}]}"#
        try Data(json.utf8).write(to: root.appendingPathComponent("playlist.json"))
        let playlist = PlaylistStore(baseDirectory: root)
        XCTAssertEqual(PlaylistSettingsBridge.items(configuration: playlist.configuration).map(\.preset), ["variant", ""])
        XCTAssertEqual(playlist.next(after: nil), "variant")
        XCTAssertEqual(playlist.next(after: "variant"), "other")
        playlist.remove("variant")
        XCTAssertEqual(playlist.configuration.ids, ["base", "other"])
        XCTAssertEqual(PlaylistSettingsBridge.items(configuration: playlist.configuration).map(\.preset), ["", ""])
        XCTAssertEqual(PlaylistStore(baseDirectory: root).next(after: nil), "base")
    }


    func testElapsedWriteFailureIsReportedOnceUntilStorageRecovers() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let driver = PlaylistDriver(stateTime: PlaylistStateTimeStore(baseDirectory: root))
        let target = root.appendingPathComponent(PlaylistStateTimeStore.fileName)
        var errors = 0
        driver.onPersistenceFailure = { errors += 1 }
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        driver.persist()
        driver.persist()
        XCTAssertEqual(errors, 1)
        try FileManager.default.removeItem(at: target)
        driver.persist()
        XCTAssertNotNil(PlaylistStateTimeFile.decode(try Data(contentsOf: target)))
        try FileManager.default.removeItem(at: target)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        driver.persist()
        XCTAssertEqual(errors, 2)
    }


    func testFailedBeginFirstWithoutIntroStillTriesEveryOtherEntryExactlyOnce() {
        for asynchronous in [false, true] {
            withDriver { driver in
                let items = ["broken", "unavailable", "valid"].map { PlaylistItem(file: $0) }
                let settings = PlaylistSettings(order: .sorted, beginFirst: true, playIntro: false)
                driver.sync(settingsByScreen: ["screen": settings], itemsByScreen: ["screen": items],
                            screenKeys: ["screen"], currentEntryIds: [:])
                var tries: [String] = []
                var pending: ((WallpaperApplyResolution) -> Void)?
                var finished: [PlaylistAdvanceResolution] = []
                driver.requestBeginning(screenKey: "screen", now: Date()) { id, callback in
                    tries.append(id)
                    if asynchronous && tries.count == 1 {
                        pending = callback
                        return .pending
                    }
                    return id == "valid" ? .applied : .failed
                } completion: { finished.append($0) }
                pending?(.failed)
                XCTAssertEqual(tries, ["broken", "unavailable", "valid"])
                XCTAssertEqual(finished, [.applied(screenKey: "screen", entryId: "valid")])
                XCTAssertFalse(driver.hasPendingAdvance)
            }
        }
    }

    func testChangingPlaylistWhileFirstMovieIsLoadingCannotAdvanceTheReplacementOnFailure() {
        withDriver { driver in
            @MainActor func set(_ configurationID: String, _ ids: [String]) {
                driver.sync(settingsByScreen: ["screen": PlaylistSettings(order: .sorted)],
                            itemsByScreen: ["screen": ids.map { PlaylistItem(file: $0) }],
                            screenKeys: ["screen"], currentEntryIds: [:],
                            configurationIds: ["screen": configurationID])
            }
            set("A", ["shared", "A2"])
            var attempts: [String] = []
            var finish: ((WallpaperApplyResolution) -> Void)?
            var result: PlaylistAdvanceResolution?
            driver.requestAdvance(screenKey: "screen", now: Date()) { id, resolve in
                attempts.append(id)
                finish = resolve
                return .pending
            } completion: { result = $0 }
            set("B", ["shared", "B2"])
            finish?(.failed)
            XCTAssertEqual(attempts, ["shared"])
            XCTAssertEqual(result, .cancelled(screenKey: "screen"))
            XCTAssertFalse(driver.hasPendingAdvance)
        }
    }

    func testFailedShuffledEntriesAreNotMountedTwiceWhenTheBagRefills() {
        withDriver { driver in
            let ids = ["a", "b", "c", "d", "e"]
            driver.sync(settingsByScreen: ["screen": PlaylistSettings(order: .random)],
                        itemsByScreen: ["screen": ids.map { PlaylistItem(file: $0) }],
                        screenKeys: ["screen"], currentEntryIds: ["screen": "a"])
            var attempts: [String] = []
            driver.requestAdvance(screenKey: "screen", now: Date()) { id, _ in
                attempts.append(id)
                return .failed
            }
            XCTAssertEqual(attempts.count, Set(attempts).count)
            XCTAssertEqual(Set(attempts), Set(ids.dropFirst()))
        }
    }


    func testThousandsOfUnavailableItemsAndInlineFailedCallbacksCompleteOneWalk() {
        withDriver { driver in
            let ids = (0..<12_000).map(String.init)
            driver.sync(enabled: true, intervalMinutes: 1, shuffle: false, ids: ids,
                        screenKeys: ["screen"], currentEntryId: nil)
            var count = 0
            var answers: [PlaylistAdvanceResolution] = []
            let outcome = driver.requestAdvance(screenKey: "screen", now: Date()) { id, resolve in
                count += 1
                if id == ids.last { return .applied }
                if count.isMultiple(of: 2) { resolve(.failed); return .pending }
                return .failed
            } completion: { answers.append($0) }
            XCTAssertEqual(outcome, .applied)
            XCTAssertEqual(count, ids.count)
            XCTAssertEqual(answers, [.applied(screenKey: "screen", entryId: "11999")])
            XCTAssertFalse(driver.hasPendingAdvance)
        }
    }

}
