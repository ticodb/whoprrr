import UserNotifications
import XCTest
@testable import AudioCore
@testable import Whopper

@MainActor
final class BluetoothMicNotificationTests: XCTestCase {
    private let appID = "net.whatsapp.WhatsApp"

    private func request(bundleID: String?) -> UNNotificationRequest {
        let use = BluetoothMicUse(appName: "WhatsApp", appBundleID: bundleID, appPID: 123,
                                  speakerName: "Xiaomi SO New", speakerUID: "speaker")
        return BluetoothMicNotification.request(for: use, microphoneChoice: "Choose RØDE PodMic as the microphone")
    }

    func testDefaultClickRoundTripsAppIdentityAndActivatesIt() async {
        let content = request(bundleID: appID).content
        XCTAssertEqual(content.title, "WhatsApp is using the speaker’s microphone")
        XCTAssertEqual(content.body, "That switches Xiaomi SO New to call quality. Choose RØDE PodMic as the microphone in WhatsApp’s settings.")

        var activated = false
        BluetoothMicNotification.handleResponse(action: UNNotificationDefaultActionIdentifier, userInfo: content.userInfo,
                                                activate: { bundleID, pid in
            XCTAssertEqual(bundleID, self.appID)
            XCTAssertEqual(pid, 123)
            activated = true
            return true
        }, open: { _ in XCTFail("The app already activated") })
        XCTAssertTrue(activated)
    }

    func testDefaultClickFallsBackToOpeningTheBundle() async {
        var opened: [String] = []
        BluetoothMicNotification.handleResponse(action: UNNotificationDefaultActionIdentifier,
                                                userInfo: request(bundleID: appID).content.userInfo,
                                                activate: { _, _ in false }, open: { opened.append($0) })
        XCTAssertEqual(opened, [appID])
    }

    func testDismissAndMissingBundleIDDoNothing() async {
        for (action, bundleID) in [(UNNotificationDismissActionIdentifier, appID),
                                   (UNNotificationDefaultActionIdentifier, nil)] {
            BluetoothMicNotification.handleResponse(action: action, userInfo: request(bundleID: bundleID).content.userInfo,
                                                    activate: { _, _ in XCTFail("Unexpected activation"); return false },
                                                    open: { _ in XCTFail("Unexpected open") })
        }
    }

    func testAlreadyAuthorizedPostsWithoutPrompting() async {
        let center = FakeNotificationCenter(status: .authorized)
        let warning = request(bundleID: appID)
        await BluetoothMicNotification.post(warning, center: center, isEnabled: { true })
        XCTAssertTrue(center.authorizationRequests.isEmpty)
        XCTAssertEqual(center.posted, [warning.identifier])
    }

    func testFirstGrantPostsTheOriginalWarning() async {
        let center = FakeNotificationCenter(status: .notDetermined)
        center.request = {
            $0.status = .authorized
            return true
        }
        let warning = request(bundleID: appID)
        await BluetoothMicNotification.post(warning, center: center, isEnabled: { true })
        XCTAssertEqual(center.authorizationRequests, [.alert])
        XCTAssertEqual(center.posted, [warning.identifier])
    }

    func testFirstDenialDoesNotPost() async {
        let center = FakeNotificationCenter(status: .notDetermined)
        center.request = {
            $0.status = .denied
            return false
        }
        await BluetoothMicNotification.post(request(bundleID: appID), center: center, isEnabled: { true })
        XCTAssertEqual(center.authorizationRequests, [.alert])
        XCTAssertTrue(center.posted.isEmpty)
    }

    func testEarlyErrorOrFalseWaitsForSettingsToRecordAllow() async {
        let replies: [Result<Bool, Error>] = [.failure(AuthorizationError.earlyReply), .success(false)]
        for result in replies {
            let center = FakeNotificationCenter(status: .notDetermined)
            center.request = { _ in try result.get() }
            let warning = request(bundleID: appID)
            await BluetoothMicNotification.post(warning, center: center, isEnabled: { true }, waitForSettings: {
                XCTAssertTrue(center.posted.isEmpty)
                center.status = .authorized
            })
            XCTAssertEqual(center.authorizationRequests, [.alert])
            XCTAssertEqual(center.posted, [warning.identifier])
        }
    }

    func testEarlyErrorFollowedByDenialDoesNotPost() async {
        let center = FakeNotificationCenter(status: .notDetermined)
        center.request = { _ in throw AuthorizationError.earlyReply }
        await BluetoothMicNotification.post(request(bundleID: appID), center: center, isEnabled: { true }, waitForSettings: {
            center.status = .denied
        })
        XCTAssertEqual(center.authorizationRequests, [.alert])
        XCTAssertTrue(center.posted.isEmpty)
    }

    func testWarningIsDiscardedIfAudioIsDisabledWhileWaiting() async {
        let center = FakeNotificationCenter(status: .notDetermined)
        var enabled = true
        await BluetoothMicNotification.post(request(bundleID: appID), center: center, isEnabled: { enabled }, waitForSettings: {
            center.status = .authorized
            enabled = false
        })
        XCTAssertTrue(center.posted.isEmpty)
    }
}

private enum AuthorizationError: Error {
    case earlyReply
}

@MainActor
private final class FakeNotificationCenter: BluetoothMicNotificationCenter {
    var status: UNAuthorizationStatus
    var request: (FakeNotificationCenter) throws -> Bool = { _ in false }
    private(set) var authorizationRequests: [UNAuthorizationOptions] = []
    private(set) var posted: [String] = []

    init(status: UNAuthorizationStatus) {
        self.status = status
    }

    func authorizationStatus() async -> UNAuthorizationStatus { status }

    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool {
        authorizationRequests.append(options)
        return try request(self)
    }

    func add(_ request: UNNotificationRequest) async throws {
        posted.append(request.identifier)
    }
}
