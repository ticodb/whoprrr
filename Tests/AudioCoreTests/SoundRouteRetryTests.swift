import CoreAudio
import XCTest
@testable import AudioCore

final class SoundRouteRetryTests: XCTestCase {
    private let start = DispatchTime(uptimeNanoseconds: 10_000_000_000)

    func testHoldFailurePreservesTheTransientDeviceError() {
        let error = SoundSession.Problem.protection(TapChain.BuildError.tap(kAudioHardwareBadObjectError))
        XCTAssertTrue(SoundRouteRetry.isTransient(error))
    }

    func testSuccessfulStatusWithoutATapIsATransientFailure() {
        let error = TapChain.BuildError.tap(noErr)
        XCTAssertEqual(error.description, "Core Audio did not make the system audio tap available in time.")
        XCTAssertTrue(SoundRouteRetry.isTransient(error))
    }

    func testDeviceAvailabilityAndFirstCallbackFailuresAreTransient() {
        let errors: [Error] = [
            TapChain.BuildError.aggregate(kAudioHardwareBadDeviceError),
            TapChain.BuildError.start(kAudioHardwareNotReadyError),
            TapChain.BuildError.deviceUnavailable,
            TapChain.BuildError.noRender,
            SoundSession.Problem.gainTable(kAudioHardwareNotRunningError),
            SoundSession.Problem.missingOutput,
            SoundSession.Problem.defaultOutputUnavailable,
            SoundSession.Problem.processesUnavailable
        ]
        for error in errors {
            XCTAssertTrue(SoundRouteRetry.isTransient(error), "\(error)")
        }
    }

    func testUnavailableDefaultKeepsItsRetryDeadlineAcrossNotifications() {
        var retry = SoundRouteRetry()
        XCTAssertEqual(retry.recordFailure(SoundSession.Problem.defaultOutputUnavailable, at: start),
                       .scheduled(attempt: 1, delayMS: 500))
        XCTAssertTrue(retry.waitingForDefault)
        for ms in 0..<500 {
            XCTAssertNil(retry.attempt(at: start + .milliseconds(ms)))
        }
        XCTAssertEqual(retry.attempt(at: start + .milliseconds(500)), 1)
    }

    func testPermanentFailuresRemainBlockedAfterAServiceRestart() {
        let errors: [Error] = [
            TapChain.BuildError.unsupportedOS,
            TapChain.BuildError.mixLayout,
            SoundSession.Problem.protection(TapChain.BuildError.outputFormat),
            TapChain.BuildError.tap(kAudioHardwareIllegalOperationError),
            SoundSession.Problem.handsFreeOutput,
            SoundSession.Problem.watchdog
        ]
        for error in errors {
            var retry = SoundRouteRetry(serviceRestarted: true)
            XCTAssertEqual(retry.recordFailure(error, at: start), .blocked, "\(error)")
            XCTAssertNil(retry.attempt(at: start + .seconds(10)))
        }
    }

    func testMissingDriverRetriesOnlyDuringServiceRecovery() {
        XCTAssertFalse(SoundRouteRetry.isTransient(SoundSession.Problem.missingDriver))
        XCTAssertTrue(SoundRouteRetry.isTransient(SoundSession.Problem.missingDriver, serviceRestarted: true))
    }

    func testRetriesWaitHalfOneAndTwoSecondsThenStop() {
        var retry = SoundRouteRetry()
        var now = start
        let error = SoundSession.Problem.missingOutput
        XCTAssertEqual(retry.attempt(at: now), 0)
        for (index, delay) in [500, 1_000, 2_000].enumerated() {
            XCTAssertEqual(retry.recordFailure(error, at: now), .scheduled(attempt: index + 1, delayMS: delay))
            XCTAssertTrue(retry.isPending)
            XCTAssertNil(retry.attempt(at: now + .milliseconds(delay - 1)))
            now = now + .milliseconds(delay)
            XCTAssertEqual(retry.attempt(at: now), index + 1)
        }
        XCTAssertEqual(retry.recordFailure(error, at: now), .exhausted)
        XCTAssertFalse(retry.isPending)
        XCTAssertNil(retry.attempt(at: now + .seconds(10)))
    }

    func testOnlySuccessfulLaunchWithoutAnInvalidIdentityCanRetry() {
        for (status, matching, verified, retry) in [(Int32(0), false, false, true), (0, true, true, true),
                                                    (0, true, false, false), (1, false, false, false),
                                                    (-1, false, false, false)] {
            let problem = SoundRecovery.startFailure(status: status, matchingReply: matching, verified: verified)
            XCTAssertEqual(SoundRouteRetry.isTransient(problem), retry)
        }
    }

    func testLateRecoveryBacksOffAndManualRetryGetsAFreshBudget() {
        var retry = SoundRouteRetry()
        var now = start
        for (index, delay) in [2_000, 5_000, 10_000].enumerated() {
            XCTAssertEqual(retry.recordFailure(SoundSession.Problem.recoveryTimeout, at: now),
                           .scheduled(attempt: index + 1, delayMS: delay))
            XCTAssertNil(retry.attempt(at: now + .milliseconds(delay - 1)))
            now = now + .milliseconds(delay)
            XCTAssertEqual(retry.attempt(at: now), index + 1)
        }
        XCTAssertEqual(retry.recordFailure(SoundSession.Problem.recoveryTimeout, at: now), .exhausted)
        XCTAssertNil(retry.attempt(at: now + .seconds(30)))
        retry = SoundRouteRetry()
        XCTAssertEqual(retry.attempt(at: now), 0)
        _ = retry.recordFailure(SoundSession.Problem.recoveryTimeout, at: now)
        XCTAssertEqual(retry.recordFailure(SoundSession.Problem.watchdog, at: now), .blocked)
    }

    func testLoginGuardStopsAStartedRetrySequence() {
        var retry = SoundRouteRetry(serviceRestarted: true)
        let error = SoundSession.Problem.loginGuard
        XCTAssertFalse(SoundRouteRetry.isTransient(error))
        XCTAssertFalse(SoundRouteRetry.isTransient(error, serviceRestarted: true))
        XCTAssertEqual(retry.recordFailure(SoundSession.Problem.missingDriver, at: start),
                       .scheduled(attempt: 1, delayMS: 500))
        XCTAssertEqual(retry.recordFailure(error, at: start + .milliseconds(500)), .blocked)
        XCTAssertFalse(retry.isPending)
        XCTAssertNil(retry.attempt(at: start + .seconds(10)))
    }
}
