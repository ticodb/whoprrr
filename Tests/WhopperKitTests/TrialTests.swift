import CryptoKit
import XCTest
@testable import WhopperKit

final class TrialTests: XCTestCase {
    private let signingKey = Curve25519.Signing.PrivateKey()
    private let end = Date(timeIntervalSince1970: 1_800_000_000)
    private let day: TimeInterval = 86_400

    private func payload(trial: Bool = true, expires: Date? = nil) -> LicensePass {
        LicensePass(v: 1, kid: trial ? "t0123456789abcde" : "0123456789abcdef",
                    dev: "mac-1", kind: "mac", mac: true, tv: false, pick: trial,
                    iat: Int(end.timeIntervalSince1970 - 14 * day),
                    exp: Int((expires ?? end).timeIntervalSince1970), trial: trial ? true : nil)
    }

    private func sign(_ payload: LicensePass) throws -> String {
        let body = try JSONEncoder().encode(payload)
        func base64URL(_ data: Data) -> String {
            data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        return try base64URL(body) + "." + base64URL(signingKey.signature(for: body))
    }

    private func state(_ stored: StoredLicense, at date: Date, device: String = "mac-1") -> LicenseState {
        stored.evaluate(deviceId: device, trialDeviceId: device, publicKey: signingKey.publicKey.rawRepresentation,
                        now: date, trialNow: date)
    }

    func testTrialIDMatchesServerVectors() {
        XCTAssertEqual(TrialID.derive(deviceId: String(repeating: "0", count: 64)), "FGR-ARV")
        XCTAssertEqual(TrialID.derive(deviceId: String(repeating: "a", count: 64)), "27E-CDJ")
        XCTAssertEqual(TrialID.derive(deviceId: "3f2b9c4e1d7a8b6c5e4f3a2b1c0d9e8f7a6b5c4d3e2f1a0b9c8d7e6f5a4b3c2d"), "ZD3-BH4")
    }

    func testNoTrialWithoutVerifiedRegistrationAndTrialStopsAtTheSignedSecond() throws {
        var stored = StoredLicense()
        XCTAssertEqual(state(stored, at: end), .trialChecking)
        stored.trialPass = "damaged"
        XCTAssertEqual(state(stored, at: end), .trialChecking)
        let pass = payload()
        stored.trialPass = try sign(pass)
        XCTAssertEqual(state(stored, at: end.addingTimeInterval(-1)), .trial(pass))
        XCTAssertEqual(state(stored, at: end), .trialEnded)
        XCTAssertEqual(state(stored, at: end.addingTimeInterval(-1), device: "other"), .trialChecking)
        XCTAssertFalse(PassVerifier.needsRenewal(pass, now: end, lastAttempt: nil))
    }

    func testPaidPassAlwaysWinsIncludingOfflineRenewal() throws {
        var stored = StoredLicense()
        stored.trialPass = try sign(payload(expires: end.addingTimeInterval(70 * day)))
        let paid = payload(trial: false)
        stored.pass = try sign(paid)
        XCTAssertEqual(state(stored, at: end), .licensed(paid))
        XCTAssertEqual(state(stored, at: end.addingTimeInterval(day)), .expiredOffline(paid))
        XCTAssertEqual(state(stored, at: end.addingTimeInterval(61 * day)),
                       .needsKey(message: "This Mac’s activation ran out. Enter your key to activate it again."))
        stored.clearActivation()
        XCTAssertTrue(state(stored, at: end.addingTimeInterval(61 * day)).isTrial)
    }

    func testOldFileDecodesAndWipeKeepsTrialAndTheDevicesKeyHistory() throws {
        let old = Data(#"{"pass":"old","lastRenewAttempt":1234,"slot":2,"of":3}"#.utf8)
        var stored = try JSONDecoder().decode(StoredLicense.self, from: old)
        XCTAssertEqual(stored.pass, "old")
        XCTAssertEqual(stored.slot, 2)
        XCTAssertNil(stored.trialPass)
        XCTAssertNil(stored.ownKeyIDs)
        stored.trialPass = try sign(payload())
        let oldTrial = stored.trialPass
        var clock = TrialClock(wall: end, uptime: 50)
        let sample = clock.snapshot(wall: end, uptime: 50)
        stored.trialClock = sample
        stored.lastTrialCheck = end
        stored.rememberKey("trial-kid")
        stored.rememberKey("paid-kid")
        stored.clearActivation()
        let reloaded = try JSONDecoder().decode(StoredLicense.self, from: JSONEncoder().encode(stored))
        XCTAssertNil(reloaded.pass)
        XCTAssertNil(reloaded.slot)
        XCTAssertNil(reloaded.lastRenewAttempt)
        XCTAssertEqual(reloaded.trialPass, oldTrial)
        XCTAssertEqual(reloaded.trialClock, sample)
        XCTAssertEqual(reloaded.lastTrialCheck, end)
        XCTAssertEqual(reloaded.ownKeyIDs, ["trial-kid", "paid-kid"])
    }

    func testClockRatchetsAcrossRestartsAndIgnoresRuntimeWallChanges() {
        var clock = TrialClock(wall: end, uptime: 100)
        let shortlyAfter = end.addingTimeInterval(600)
        let rollback = end.addingTimeInterval(-2 * day)
        let saved = clock.snapshot(wall: rollback, uptime: 700)
        XCTAssertTrue(clock.rolledBack)
        XCTAssertEqual(saved.seen, shortlyAfter)
        let restarted = TrialClock(saved: saved, wall: rollback, uptime: 5)
        XCTAssertTrue(restarted.rolledBack)
        XCTAssertEqual(restarted.now(uptime: 15), shortlyAfter.addingTimeInterval(10))
        let oneDayBack = shortlyAfter.addingTimeInterval(-day)
        XCTAssertFalse(TrialClock(saved: saved, wall: oneDayBack, uptime: 0).rolledBack)
    }

    func testServerNowCorrectsAFarFutureClockAndSurvivesRestart() {
        let future = end.addingTimeInterval(2000 * day)
        let server = end.addingTimeInterval(-day)
        var clock = TrialClock(wall: future, uptime: 1)
        clock.synchronize(server: server, wall: future, uptime: 2)
        XCTAssertEqual(clock.now(uptime: 3), server.addingTimeInterval(1))
        let saved = clock.snapshot(wall: future.addingTimeInterval(10), uptime: 12)
        let rebooted = TrialClock(saved: saved, wall: future.addingTimeInterval(40), uptime: 1)
        XCTAssertEqual(rebooted.now(uptime: 1), server.addingTimeInterval(40))
    }

    func testStateGatesAllRuntimeFeaturesLikePaidAndKeepsPermissionParking() {
        let all = Set(Feature.allCases)
        var progress = SetupProgress(step: .complete)
        let trial = LicenseState.trial(payload())
        let paid = LicenseState.licensed(payload(trial: false))
        XCTAssertFalse(trial.isLicensed)
        XCTAssertTrue(trial.canRun)
        XCTAssertEqual(trial.runtimeFeatures(all, progress: progress), paid.runtimeFeatures(all, progress: progress))
        XCTAssertEqual(trial.runtimeFeatures(all, progress: progress), all)
        progress.parked[.microphone] = TasteFinding(.parked, detail: "Test")
        XCTAssertEqual(trial.runtimeFeatures(all, progress: progress), all.subtracting([.microphone]))
        for blocked: LicenseState in [.trialChecking, .trialOffer(retry: false), .trialOffer(retry: true),
                                      .trialWaiting(retry: false), .trialWaiting(retry: true), .trialEnded,
                                      .needsKey(message: nil), .expiredOffline(payload(trial: false))] {
            XCTAssertFalse(blocked.canRun)
            XCTAssertTrue(blocked.runtimeFeatures(all, progress: progress).isEmpty)
        }
    }

    func testTrialShelfLocksAndOldFilesAfterActivation() {
        let trial = payload()
        let paid = payload(trial: false)
        XCTAssertEqual(PicklsssLock.decision(.take, pass: trial), .free)
        XCTAssertEqual(PicklsssLock.decision(.share, pass: trial), .free)
        XCTAssertEqual(PicklsssLock.decision(.takeFromFile(madeBy: trial.kid), pass: paid, ownKeyIDs: [trial.kid]), .free)
        XCTAssertFalse(PicklsssLock.isOwnFile(madeBy: trial.kid, pass: nil, ownKeyIDs: [trial.kid]))
        XCTAssertFalse(PicklsssLock.isOwnFile(madeBy: "someone-else", pass: paid, ownKeyIDs: [trial.kid]))
    }

    func testLastDaysAndMicDeferralBoundaries() {
        XCTAssertNil(TrialStatus(endsAt: end, now: end.addingTimeInterval(-3 * day - 1)).badge)
        XCTAssertEqual(TrialStatus(endsAt: end, now: end.addingTimeInterval(-3 * day)).badge, "3")
        XCTAssertEqual(TrialStatus(endsAt: end, now: end.addingTimeInterval(-3601)).badge, "1")
        XCTAssertEqual(TrialStatus(endsAt: end, now: end.addingTimeInterval(-3600)).badge, "!")
        XCTAssertNil(TrialStatus(endsAt: end, now: end).badge)
        XCTAssertTrue(TrialMicPause.shouldDefer(inUse: true, secondsSinceEnd: 0))
        XCTAssertTrue(TrialMicPause.shouldDefer(inUse: true, secondsSinceEnd: 7199))
        XCTAssertFalse(TrialMicPause.shouldDefer(inUse: true, secondsSinceEnd: 7200))
        XCTAssertFalse(TrialMicPause.shouldDefer(inUse: false, secondsSinceEnd: 0))
    }

    func testRequestHasNoNameOrContactDataAndResponsesUseStatusAndError() throws {
        for mode in [TrialMode.resume, .start] {
            let body = try JSONEncoder().encode(TrialRequest(mode: mode, deviceId: "mac-1", model: "Mac16,1", appVersion: "1.0"))
            let values = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: String])
            XCTAssertEqual(values, ["mode": mode.rawValue, "deviceId": "mac-1", "kind": "mac", "model": "Mac16,1", "appVersion": "1.0"])
        }
        for (status, error, reply) in [(404, "no_trial", TrialReply.noTrial), (503, "trials_off", .disabled),
                                       (503, "busy", .busy), (429, "rate_limited", .busy)] {
            XCTAssertEqual(TrialReply.parse(status: status, body: Data(#"{"error":"\#(error)"}"#.utf8)), reply)
        }
        XCTAssertEqual(TrialReply.parse(status: nil, body: nil), .unreachable)
        XCTAssertEqual(TrialReply.parse(status: 200, body: Data(#"{"status":"ended","pass":"a.b","endsAt":1800000000,"now":1800000000}"#.utf8)),
                       .found(pass: "a.b", now: end, ended: true))
        XCTAssertEqual(TrialReply.parse(status: 200, body: Data(#"{"status":"active","pass":"a.b","now":"2027-01-15T08:00:00.000Z"}"#.utf8)),
                       .found(pass: "a.b", now: end, ended: false))
        XCTAssertEqual(LicenseReplies.renew(status: 403, body: Data(#"{"error":"trial_pass"}"#.utf8)), .tryLater)
    }
}
