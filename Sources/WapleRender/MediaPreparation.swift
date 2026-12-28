import Foundation

/// One event for initial readiness, then at most one terminal failure for this mount.
/// A synchronous mount error is still thrown to the caller.
public enum MediaPreparationEvent {
    case ready
    case failed(Error)
}

public protocol MediaPreparationReporting: AnyObject {
    /// Install before mount, capturing the display, request generation and candidate identity.
    @MainActor var onPreparationEvent: (@MainActor (MediaPreparationEvent) -> Void)? { get set }
}

/// The owner invalidates asynchronous producers before replacing a mount. This state machine also
/// coalesces KVO, decoder and navigation events that report the same failure on the current mount.
@MainActor
final class MediaPreparation {
    var handler: (@MainActor (MediaPreparationEvent) -> Void)?
    private enum State { case idle, loading, ready, failed }
    private var state: State = .idle
    private var timeout: Task<Void, Never>?

    func begin() {
        cancel()
        state = .loading
    }

    func armTimeout(after seconds: UInt64 = 30, failure: @escaping @MainActor () -> Void) {
        timeout?.cancel()
        guard state == .loading, handler != nil else { return }
        timeout = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: seconds * 1_000_000_000) }
            catch { return }
            guard self?.state == .loading, !Task.isCancelled else { return }
            failure()
        }
    }

    func ready() {
        guard state == .loading else { return }
        timeout?.cancel()
        timeout = nil
        state = .ready
        handler?(.ready)
    }

    @discardableResult
    func fail(_ error: Error) -> Bool {
        guard state == .loading || state == .ready else { return false }
        timeout?.cancel()
        timeout = nil
        state = .failed
        handler?(.failed(error))
        return true
    }

    func cancel() {
        timeout?.cancel()
        timeout = nil
        state = .idle
    }
}
