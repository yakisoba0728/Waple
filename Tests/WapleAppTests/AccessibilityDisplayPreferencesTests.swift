import XCTest
import AppKit
import Observation
@testable import Waple

@MainActor
final class AccessibilityDisplayPreferencesTests: XCTestCase {
    private final class ObservationFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func invalidate() { lock.withLock { value = true } }
        var invalidated: Bool { lock.withLock { value } }
    }

    func testWorkspaceNotificationInvalidatesObservedSnapshotImmediately() {
        let center = NotificationCenter()
        var next = AccessibilityDisplayPreferences.Snapshot(reduceMotion: false, reduceTransparency: false,
                                                            differentiateWithoutColor: false, increaseContrast: false)
        let preferences = AccessibilityDisplayPreferences(center: center, read: { next })
        let flag = ObservationFlag()
        withObservationTracking {
            _ = preferences.snapshot.reduceMotion
        } onChange: {
            flag.invalidate()
        }
        next.reduceMotion = true
        next.reduceTransparency = true
        center.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        XCTAssertTrue(flag.invalidated)
        XCTAssertTrue(preferences.snapshot.reduceMotion)
        XCTAssertTrue(preferences.snapshot.reduceTransparency)
    }

    func testUnchangedWorkspaceNotificationDoesNotInvalidateViews() {
        let center = NotificationCenter()
        let snapshot = AccessibilityDisplayPreferences.Snapshot(reduceMotion: true, reduceTransparency: true,
                                                                differentiateWithoutColor: true, increaseContrast: true)
        let preferences = AccessibilityDisplayPreferences(center: center, read: { snapshot })
        let flag = ObservationFlag()
        withObservationTracking { _ = preferences.snapshot } onChange: { flag.invalidate() }
        center.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        XCTAssertFalse(flag.invalidated)
    }
}
