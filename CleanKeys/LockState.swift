enum LockState: Equatable {
    static let cleaningRange = 5...25
    static let cleaningDurations = stride(from: cleaningRange.lowerBound, through: cleaningRange.upperBound, by: 5)
    static let waitLimit = 10

    case idle
    case waiting(until: ContinuousClock.Instant, cleaningSeconds: Int)
    case cleaning(until: ContinuousClock.Instant)

    var deadline: ContinuousClock.Instant? {
        switch self {
        case .idle: return nil
        case .waiting(let until, _), .cleaning(let until): return until
        }
    }

    var isWaiting: Bool {
        if case .waiting = self { return true }
        return false
    }

    static func restoredDuration(_ saved: Int) -> Int {
        cleaningDurations.contains(saved) ? saved : 10
    }

    static func start(at now: ContinuousClock.Instant, seconds: Int, smart: Bool) -> Self {
        if smart {
            return .waiting(until: now.advanced(by: .seconds(waitLimit)), cleaningSeconds: seconds)
        }
        return .cleaning(until: now.advanced(by: .seconds(seconds)))
    }

    mutating func beginCleaning(at now: ContinuousClock.Instant) -> Bool {
        guard case .waiting(let timeout, let seconds) = self, now < timeout else { return false }
        // The waiting deadline is 10 seconds after activation. Never exceed 35 seconds total.
        let hardLimit = timeout.advanced(by: .seconds(Self.cleaningRange.upperBound))
        self = .cleaning(until: min(now.advanced(by: .seconds(seconds)), hardLimit))
        return true
    }
}
