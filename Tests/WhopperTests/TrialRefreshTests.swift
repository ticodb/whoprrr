import CryptoKit
import XCTest
import WhopperKit
@testable import Whopper

@MainActor
final class TrialRefreshTests: XCTestCase {
    private let key = Curve25519.Signing.PrivateKey()
    private let now = Int(Date().timeIntervalSince1970)
    private let device = String(repeating: "a", count: 64)
    private let day = 86_400

    func testActiveTrialPicksUpAnExtensionOnLaunchOrOnTheNextDueCheck() async throws {
        let original = try signedPass(expires: now + day)
        let extended = try signedPass(expires: now + 8 * day)
        for launch in [true, false] {
            let fixture = try fixture(trialPass: original, lastCheck: now - (launch ? 0 : day + 1))
            defer { fixture.cleanUp() }
            fixture.replies.append(found(extended))
            XCTAssertEqual(fixture.license.trialStatus?.daysLeft, 1)
            XCTAssertEqual(fixture.license.trialID, "27E-CDJ")

            await fixture.license.maintenance(launch: launch)

            XCTAssertEqual(fixture.modes, ["resume"])
            XCTAssertEqual(fixture.license.trialStatus?.daysLeft, 8)
            XCTAssertEqual(fixture.license.trialStatus?.endsAt, Date(timeIntervalSince1970: Double(now + 8 * day)))
            XCTAssertEqual(fixture.store.load(default: StoredLicense()).trialPass, extended)
            await fixture.license.maintenance()
            XCTAssertEqual(fixture.modes, ["resume"], "The active trial keeps the existing daily check interval.")
        }
    }

    func testPausedTrialRecoversOnLaunchOrWhenTheScreenChecksAgain() async throws {
        let expired = try signedPass(expires: now - 1)
        let extended = try signedPass(expires: now + 7 * day)
        for launch in [true, false] {
            let fixture = try fixture(trialPass: expired, lastCheck: now)
            defer { fixture.cleanUp() }
            fixture.replies = launch ? [found(extended)] : [(nil, nil), found(extended)]
            XCTAssertEqual(fixture.license.state, .trialEnded)
            XCTAssertEqual(fixture.license.trialID, "27E-CDJ")

            await fixture.license.maintenance(launch: true)
            if !launch {
                XCTAssertFalse(fixture.license.canRun, "An offline check adds no grace.")
                XCTAssertFalse(fixture.license.canRestartTrial)
                await fixture.license.checkPausedTrial()
            }

            XCTAssertEqual(fixture.modes, launch ? ["resume"] : ["resume", "resume"])
            XCTAssertTrue(fixture.license.isTrial)
            XCTAssertEqual(fixture.license.trialStatus?.daysLeft, 7)
        }
    }

    func testPausedTrialOffersStartOnlyAfterTheServerReportsNoTrial() async throws {
        let expired = try signedPass(expires: now - 1)
        let fresh = try signedPass(expires: now + 14 * day)
        let fixture = try fixture(trialPass: expired)
        defer { fixture.cleanUp() }
        fixture.replies = [found(expired, ended: true), (404, Data(#"{"error":"no_trial"}"#.utf8)),
                           (nil, nil), found(fresh)]

        await fixture.license.startTrial()
        XCTAssertTrue(fixture.modes.isEmpty)
        await fixture.license.checkPausedTrial()
        XCTAssertFalse(fixture.license.canRestartTrial)
        await fixture.license.checkPausedTrial()
        XCTAssertTrue(fixture.license.canRestartTrial)
        XCTAssertEqual(fixture.license.state, .trialEnded)
        XCTAssertEqual(fixture.license.trialID, "27E-CDJ")
        XCTAssertEqual(fixture.store.load(default: StoredLicense()).trialPass, expired)

        await fixture.license.startTrial()
        XCTAssertEqual(fixture.license.state, .trialEnded)
        XCTAssertTrue(fixture.license.canRestartTrial)
        XCTAssertNotNil(fixture.license.trialRestartNotice)
        await fixture.license.startTrial()

        XCTAssertEqual(fixture.modes, ["resume", "resume", "start", "start"])
        XCTAssertTrue(fixture.license.isTrial)
        XCTAssertFalse(fixture.license.canRestartTrial)
        XCTAssertTrue(fixture.license.showsTrialStart)
        XCTAssertNil(fixture.license.trialRestartNotice)
        XCTAssertEqual(fixture.license.trialStatus?.daysLeft, 14)
    }

    func testPaidMacAndUnregisteredMacHideTheTrialID() async throws {
        let trial = try signedPass(expires: now - 1)
        let paid = try signedPass(expires: now + day, trial: false)
        let licensed = try fixture(trialPass: trial, paidPass: paid)
        defer { licensed.cleanUp() }
        XCTAssertTrue(licensed.license.isLicensed)
        XCTAssertNil(licensed.license.trialID)
        await licensed.license.checkPausedTrial()
        XCTAssertTrue(licensed.modes.isEmpty)

        let unregistered = try fixture()
        defer { unregistered.cleanUp() }
        unregistered.replies = [(nil, nil), (404, Data(#"{"error":"no_trial"}"#.utf8))]
        XCTAssertNil(unregistered.license.trialID)
        await unregistered.license.maintenance(launch: true)
        XCTAssertEqual(unregistered.license.state, .trialWaiting(retry: false))
        await unregistered.license.retryTrial()
        XCTAssertEqual(unregistered.license.state, .trialOffer(retry: false))
        XCTAssertNil(unregistered.license.trialID)
        XCTAssertFalse(unregistered.license.canRun)
    }

    private func signedPass(expires: Int, trial: Bool = true) throws -> String {
        let payload: [String: Any] = ["v": 1, "kid": trial ? "t0123456789abcde" : "0123456789abcdef",
                                      "dev": trial ? device : "paid-device", "kind": "mac", "mac": true, "tv": false,
                                      "pick": trial, "iat": now - day, "exp": expires, "trial": trial]
        let body = try JSONSerialization.data(withJSONObject: payload)
        func base64URL(_ data: Data) -> String {
            data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        return try base64URL(body) + "." + base64URL(key.signature(for: body))
    }

    private func found(_ pass: String, ended: Bool = false) -> (Int?, Data?) {
        (200, Data(#"{"status":"\#(ended ? "ended" : "active")","pass":"\#(pass)","now":\#(now)}"#.utf8))
    }

    private func fixture(trialPass: String? = nil, paidPass: String? = nil, lastCheck: Int? = nil) throws -> Fixture {
        let fixture = try Fixture()
        var stored = StoredLicense()
        stored.trialPass = trialPass
        stored.pass = paidPass
        stored.lastTrialCheck = lastCheck.map { Date(timeIntervalSince1970: Double($0)) }
        XCTAssertTrue(fixture.store.save(stored))
        fixture.license = LicenseController(store: fixture.store, defaults: fixture.defaults, deviceId: "paid-device",
                                            trialDeviceId: device, server: URL(string: "https://example.invalid")!,
                                            publicKey: key.publicKey.rawRepresentation) { [unowned fixture] request in
            XCTAssertEqual(request.url?.path, "/api/trial")
            XCTAssertEqual(request.httpMethod, "POST")
            let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: String]
            XCTAssertEqual(body?["deviceId"], self.device)
            fixture.modes.append(body?["mode"] ?? "")
            guard !fixture.replies.isEmpty else {
                XCTFail("Unexpected request")
                return (nil, nil)
            }
            return fixture.replies.removeFirst()
        }
        return fixture
    }

    private final class Fixture {
        let id = UUID().uuidString
        let directory: URL
        let store: JSONStore<StoredLicense>
        let defaults: UserDefaults
        var license: LicenseController!
        var modes: [String] = []
        var replies: [(Int?, Data?)] = []

        init() throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("WhoprrrTrialTests-\(id)")
            store = JSONStore(url: directory.appendingPathComponent("license.json"))
            defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        }

        func cleanUp() {
            defaults.removePersistentDomain(forName: id)
            try? FileManager.default.removeItem(at: directory)
        }
    }
}
