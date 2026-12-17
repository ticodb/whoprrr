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

    func testPlaybackPauseNotifiesOncePerPauseAndOpensPlayback() async throws {
        let warning = try XCTUnwrap(PlaybackPause.request(from: .off, to: .paused))
        XCTAssertEqual(warning.content.title, "Playback paused")
        XCTAssertEqual(warning.content.body, PlaybackPause.warning)
        XCTAssertEqual(PlaybackPause.action, "Continue at Mac volume")
        XCTAssertNil(PlaybackPause.request(from: .paused, to: .paused))
        XCTAssertNil(PlaybackPause.request(from: .paused, to: .off))
        XCTAssertNotNil(PlaybackPause.request(from: .off, to: .paused))
        let center = FakeNotificationCenter(status: .authorized)
        await BluetoothMicNotification.post(warning, center: center, isEnabled: { true })
        XCTAssertEqual(center.posted, [warning.identifier])
        var opens = 0
        for action in [UNNotificationDismissActionIdentifier, UNNotificationDefaultActionIdentifier] {
            BluetoothMicNotification.handleResponse(action: action, userInfo: warning.content.userInfo,
                                                    openPlayback: { opens += 1 })
        }
        XCTAssertEqual(opens, 1)
    }

    func testPlaybackPauseNeverAsksForPermissionOrPostsAfterResuming() async throws {
        let warning = try XCTUnwrap(PlaybackPause.request(from: .starting, to: .paused))
        for status in [UNAuthorizationStatus.notDetermined, .denied, .authorized] {
            let center = FakeNotificationCenter(status: status)
            await BluetoothMicNotification.post(warning, center: center, isEnabled: { status != .authorized })
            XCTAssertTrue(center.authorizationRequests.isEmpty)
            XCTAssertTrue(center.posted.isEmpty)
            XCTAssertEqual(center.statusReads, [status])
        }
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
        let start = center.now
        await BluetoothMicNotification.post(request(bundleID: appID), center: center, isEnabled: { true },
                                            waitForSettings: center.wait, now: { center.now })
        XCTAssertEqual(start.duration(to: center.now), .seconds(60))
        XCTAssertEqual(center.statusReads.count, 122)
        XCTAssertEqual(center.authorizationRequests, [.alert])
        XCTAssertTrue(center.posted.isEmpty)
    }

    func testAlreadyDeniedDropsWarningWithoutPromptingOrPolling() async {
        let center = FakeNotificationCenter(status: .denied)
        await BluetoothMicNotification.post(request(bundleID: appID), center: center, isEnabled: { true },
                                            waitForSettings: { _ in
            XCTFail("Unexpected retry for an existing denial")
            throw CancellationError()
        })
        XCTAssertEqual(center.statusReads, [.denied])
        XCTAssertTrue(center.authorizationRequests.isEmpty)
        XCTAssertTrue(center.posted.isEmpty)
    }

    func testEarlyErrorOrFalseWaitsForSettingsToRecordAllow() async {
        let replies: [Result<Bool, Error>] = [.failure(UNError(.notificationsNotAllowed)), .success(false)]
        for result in replies {
            let center = FakeNotificationCenter(status: .notDetermined)
            center.request = { _ in try result.get() }
            let warning = request(bundleID: appID)
            await BluetoothMicNotification.post(warning, center: center, isEnabled: { true }, waitForSettings: { _ in
                XCTAssertTrue(center.posted.isEmpty)
                center.status = .authorized
            })
            XCTAssertEqual(center.authorizationRequests, [.alert])
            XCTAssertEqual(center.posted, [warning.identifier])
        }
    }

    func testFirstWarningSurvivesInterimDenialAfterAuthorizationError() async {
        let center = FakeNotificationCenter(status: .notDetermined)
        center.request = {
            $0.status = .denied
            throw UNError(.notificationsNotAllowed)
        }
        let warning = request(bundleID: appID)
        let allowTime = center.now + .seconds(3)
        await BluetoothMicNotification.post(warning, center: center, isEnabled: { true }, waitForSettings: { duration in
            XCTAssertEqual(duration, .milliseconds(500))
            XCTAssertTrue(center.posted.isEmpty)
            center.wait(duration)
            if center.now >= allowTime { center.status = .authorized }
        }, now: { center.now })
        XCTAssertEqual(center.now, allowTime)
        XCTAssertEqual(center.statusReads, [.notDetermined] + Array(repeating: .denied, count: 6) + [.authorized])
        XCTAssertEqual(center.authorizationRequests, [.alert])
        XCTAssertEqual(center.posted, [warning.identifier])
    }

    func testEarlyErrorFollowedByDenialDoesNotPost() async {
        let center = FakeNotificationCenter(status: .notDetermined)
        center.request = { _ in throw UNError(.notificationsNotAllowed) }
        let start = center.now
        await BluetoothMicNotification.post(request(bundleID: appID), center: center, isEnabled: { true }, waitForSettings: { duration in
            center.wait(duration)
            center.status = .denied
        }, now: { center.now })
        XCTAssertEqual(start.duration(to: center.now), .seconds(60))
        XCTAssertEqual(center.authorizationRequests, [.alert])
        XCTAssertTrue(center.posted.isEmpty)
    }

    func testWarningIsDiscardedIfAudioIsDisabledWhileWaiting() async {
        let center = FakeNotificationCenter(status: .notDetermined)
        var enabled = true
        await BluetoothMicNotification.post(request(bundleID: appID), center: center, isEnabled: { enabled }, waitForSettings: { _ in
            center.status = .authorized
            enabled = false
        })
        XCTAssertEqual(center.statusReads, [.notDetermined, .notDetermined])
        XCTAssertTrue(center.posted.isEmpty)
    }
}

@MainActor
private final class FakeNotificationCenter: BluetoothMicNotificationCenter {
    var status: UNAuthorizationStatus
    var request: (FakeNotificationCenter) throws -> Bool = { _ in false }
    private(set) var now = ContinuousClock.now
    private(set) var statusReads: [UNAuthorizationStatus] = []
    private(set) var authorizationRequests: [UNAuthorizationOptions] = []
    private(set) var posted: [String] = []

    init(status: UNAuthorizationStatus) {
        self.status = status
    }

    func wait(_ duration: Duration) { now += duration }

    func authorizationStatus() async -> UNAuthorizationStatus {
        statusReads.append(status)
        return status
    }

    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool {
        authorizationRequests.append(options)
        return try request(self)
    }

    func add(_ request: UNNotificationRequest) async throws {
        posted.append(request.identifier)
    }
}
