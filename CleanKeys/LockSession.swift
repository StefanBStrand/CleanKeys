import Foundation

// Own the lifetime of one lock. Only the app supplies a real event tap.
final class LockSession {
    struct Tap {
        let enable: () -> Bool
        let invalidate: () -> Void
    }

    enum StartError: Error {
        case alreadyActive, permissionDenied, tapCreation, sourceCreation, tapDisabled
    }

    private(set) var state = LockState.idle
    private var tap: Tap?
    var disableTimer: Timer?
    var countdownTimer: Timer?

    func start(seconds: Int, smart: Bool,
               checkPermission: () -> Bool,
               createTap: () throws(StartError) -> Tap,
               now: () -> ContinuousClock.Instant = { .now }) throws(StartError) {
        guard state == .idle, tap == nil else { throw .alreadyActive }
        guard checkPermission() else { throw .permissionDenied }
        let tap = try createTap()
        self.tap = tap
        state = .start(at: now(), seconds: seconds, smart: smart)
        guard tap.enable() else {
            unlock()
            throw .tapDisabled
        }
    }

    func beginCleaning(at now: ContinuousClock.Instant) -> Bool {
        state.beginCleaning(at: now)
    }

    // Incoming events and timer updates must enforce the same exclusive deadline.
    func remainingOrUnlock(at now: ContinuousClock.Instant) -> Duration? {
        guard let deadline = state.deadline else { return nil }
        guard now < deadline else {
            unlock()
            return nil
        }
        return now.duration(to: deadline)
    }

    func unlock() {
        state = .idle
        let activeTap = tap
        tap = nil
        activeTap?.invalidate()
        disableTimer?.invalidate()
        disableTimer = nil
        countdownTimer?.invalidate()
        countdownTimer = nil
    }
}
