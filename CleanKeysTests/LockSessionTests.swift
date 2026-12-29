import XCTest

final class LockSessionTests: XCTestCase {
    private let start = ContinuousClock.now
    private let durations = [5, 10, 15, 20, 25]
    private let session = LockSession()
    private let tap = FakeTap()

    private func activate(smart: Bool = true, seconds: Int = 15) throws {
        try session.start(seconds: seconds, smart: smart, checkPermission: { true },
                          createTap: { self.tap.makeTap() }, now: { self.start })
    }

    func testInitiallyIdle() {
        XCTAssertEqual(session.state, .idle)
        XCTAssertNil(session.state.deadline)
        XCTAssertNil(session.remainingOrUnlock(at: start))
        XCTAssertFalse(session.beginCleaning(at: start))
    }

    func testNormalCountdownStartsImmediatelyForEveryDuration() throws {
        for seconds in durations {
            try activate(smart: false, seconds: seconds)
            let deadline = start + .seconds(seconds)
            XCTAssertEqual(session.state, .cleaning(until: deadline))
            XCTAssertEqual(session.remainingOrUnlock(at: start), .seconds(seconds))
            XCTAssertEqual(session.remainingOrUnlock(at: deadline - .nanoseconds(1)), .nanoseconds(1))
            XCTAssertNil(session.remainingOrUnlock(at: deadline))
            XCTAssertEqual(session.state, .idle)
        }
        XCTAssertEqual(tap.invalidations, durations.count)
    }

    func testSmartCountdownLocksImmediatelyAndWaits() throws {
        try activate()
        XCTAssertEqual(tap.enables, 1)
        XCTAssertTrue(session.state.isWaiting)
        XCTAssertEqual(session.state, .waiting(until: start + .seconds(10), cleaningSeconds: 15))
    }

    func testNoInputUnlocksAtTenSeconds() throws {
        try activate()
        let deadline = start + .seconds(10)
        XCTAssertEqual(session.remainingOrUnlock(at: deadline - .nanoseconds(1)), .nanoseconds(1))
        XCTAssertEqual(tap.invalidations, 0)
        XCTAssertNil(session.remainingOrUnlock(at: deadline))
        XCTAssertEqual(session.state, .idle)
        XCTAssertEqual(tap.invalidations, 1)
    }

    func testFirstPressStartsSelectedDurationWithoutReplacingTap() throws {
        let press = start + .milliseconds(3250)
        for seconds in durations {
            try activate(seconds: seconds)
            XCTAssertTrue(session.beginCleaning(at: press))
            XCTAssertEqual(session.state, .cleaning(until: press + .seconds(seconds)))
            XCTAssertEqual(session.remainingOrUnlock(at: press), .seconds(seconds))
            session.unlock()
        }
        XCTAssertEqual(tap.enables, durations.count)
    }

    func testLaterPressesNeverExtendCountdown() throws {
        try activate(seconds: 5)
        XCTAssertTrue(session.beginCleaning(at: start))
        for offset in [1, 100, 2000, 4999] {
            XCTAssertFalse(session.beginCleaning(at: start + .milliseconds(offset)))
            XCTAssertEqual(session.state.deadline, start + .seconds(5))
        }
        XCTAssertNil(session.remainingOrUnlock(at: start + .seconds(5)))
    }

    func testLastPossiblePressStaysWithinCombinedLimit() throws {
        try activate(seconds: 25)
        let press = start + .seconds(10) - .nanoseconds(1)
        XCTAssertTrue(session.beginCleaning(at: press))
        XCTAssertEqual(session.state.deadline, start + .seconds(35) - .nanoseconds(1))
        XCTAssertNil(session.remainingOrUnlock(at: start + .seconds(35)))
        XCTAssertEqual(session.state, .idle)
    }

    func testCombinedLimitAlsoCapsOversizedInternalDuration() {
        var state = LockState.start(at: start, seconds: 60, smart: true)
        XCTAssertTrue(state.beginCleaning(at: start + .seconds(9)))
        XCTAssertEqual(state.deadline, start + .seconds(35))
    }

    func testPressAtOrAfterWaitingDeadlineCannotStartCleaning() throws {
        for offset in [Duration.seconds(10), .seconds(10) + .nanoseconds(1), .seconds(60)] {
            try activate()
            let press = start + offset
            XCTAssertFalse(session.beginCleaning(at: press))
            XCTAssertNil(session.remainingOrUnlock(at: press))
            XCTAssertEqual(session.state, .idle)
        }
    }

    func testManualUnlockDuringWaiting() throws {
        try activate()
        session.unlock()
        XCTAssertEqual(session.state, .idle)
        XCTAssertFalse(session.beginCleaning(at: start + .seconds(1)))
        XCTAssertEqual(tap.invalidations, 1)
    }

    func testManualUnlockDuringCleaning() throws {
        try activate()
        XCTAssertTrue(session.beginCleaning(at: start + .seconds(1)))
        session.unlock()
        XCTAssertEqual(session.state, .idle)
        XCTAssertNil(session.remainingOrUnlock(at: start + .seconds(2)))
        XCTAssertEqual(tap.invalidations, 1)
    }

    func testRepeatedCleanupInvalidatesTapAndBothTimersOnlyOnce() throws {
        try activate()
        // Unscheduled timers cannot fire on the test runner's run loop.
        let expiry = Timer(timeInterval: 10, repeats: false) { _ in XCTFail("Unexpected expiry") }
        let updates = Timer(timeInterval: 0.25, repeats: true) { _ in XCTFail("Unexpected update") }
        session.disableTimer = expiry
        session.countdownTimer = updates
        XCTAssertTrue(expiry.isValid && updates.isValid)
        session.unlock()
        session.unlock()
        XCTAssertFalse(expiry.isValid || updates.isValid)
        XCTAssertNil(session.disableTimer)
        XCTAssertNil(session.countdownTimer)
        XCTAssertEqual(tap.invalidations, 1)
        XCTAssertEqual(session.state, .idle)
    }

    func testDelayedWaitingUpdateUnlocksInsteadOfStartingCleaning() throws {
        try activate()
        let late = start + .seconds(12)
        XCTAssertNil(session.remainingOrUnlock(at: late))
        XCTAssertFalse(session.beginCleaning(at: late))
        XCTAssertEqual(tap.invalidations, 1)
    }

    func testDelayedCleaningUpdatesUseOriginalDeadline() throws {
        try activate(seconds: 10)
        XCTAssertTrue(session.beginCleaning(at: start + .seconds(8)))
        XCTAssertEqual(session.remainingOrUnlock(at: start + .milliseconds(15750)), .milliseconds(2250))
        XCTAssertNil(session.remainingOrUnlock(at: start + .seconds(30)))
        XCTAssertEqual(session.state, .idle)
        XCTAssertEqual(tap.invalidations, 1)
    }

    func testSavedDurationsAcceptOnlyMenuChoices() {
        XCTAssertEqual(Array(LockState.cleaningDurations), durations)
        for seconds in durations {
            XCTAssertEqual(LockState.restoredDuration(seconds), seconds)
        }
        for invalid in [Int.min, -1, 0, 4, 6, 14, 24, 26, Int.max] {
            XCTAssertEqual(LockState.restoredDuration(invalid), 10)
        }
    }

    func testPermissionDenialSkipsTapCreationAndAllowsRetry() throws {
        XCTAssertThrowsError(try session.start(seconds: 5, smart: true, checkPermission: { false },
                                                createTap: {
            XCTFail("Denied permission must skip tap creation")
            return self.tap.makeTap()
        })) { XCTAssertEqual($0 as? LockSession.StartError, .permissionDenied) }
        XCTAssertEqual(session.state, .idle)
        try activate()
        XCTAssertEqual(tap.enables, 1)
    }

    func testSetupFailuresLeaveIdleAndAllowRetry() throws {
        for failure in [LockSession.StartError.tapCreation, .sourceCreation] {
            XCTAssertThrowsError(try session.start(seconds: 5, smart: false, checkPermission: { true },
                                                    createTap: { () throws(LockSession.StartError) in throw failure })) {
                XCTAssertEqual($0 as? LockSession.StartError, failure)
            }
            XCTAssertEqual(session.state, .idle)
        }
        try activate()
        XCTAssertEqual(tap.enables, 1)
    }

    func testFailedEnableInvalidatesTapAndAllowsRetry() throws {
        tap.canEnable = false
        XCTAssertThrowsError(try activate()) { XCTAssertEqual($0 as? LockSession.StartError, .tapDisabled) }
        XCTAssertEqual(session.state, .idle)
        XCTAssertEqual(tap.invalidations, 1)
        tap.canEnable = true
        try activate()
        XCTAssertTrue(session.state.isWaiting)
    }

    func testOverlappingStartPreservesFirstSession() throws {
        try activate(smart: false, seconds: 5)
        XCTAssertThrowsError(try activate()) { XCTAssertEqual($0 as? LockSession.StartError, .alreadyActive) }
        XCTAssertEqual(session.state, .cleaning(until: start + .seconds(5)))
        XCTAssertEqual(tap.enables, 1)
    }
}

private final class FakeTap {
    var canEnable = true
    var enables = 0
    var invalidations = 0

    func makeTap() -> LockSession.Tap {
        LockSession.Tap(enable: {
            self.enables += 1
            return self.canEnable
        }, invalidate: {
            self.invalidations += 1
        })
    }
}
