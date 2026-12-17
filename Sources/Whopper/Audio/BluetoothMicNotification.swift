import AppKit
import AudioCore
import OSLog
import UserNotifications

@MainActor
protocol BluetoothMicNotificationCenter {
    func authorizationStatus() async -> UNAuthorizationStatus
    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool
    func add(_ request: UNNotificationRequest) async throws
}

extension UNUserNotificationCenter: BluetoothMicNotificationCenter {
    func authorizationStatus() async -> UNAuthorizationStatus {
        await notificationSettings().authorizationStatus
    }
}

enum PlaybackPause {
    static let warning = "Whoprrr couldn’t keep your saved app levels. Pause your apps before continuing. Muted apps may play at Mac volume."
    static let action = "Continue at Mac volume"

    static func request(from previous: OutputEQEngine.SoundState, to next: OutputEQEngine.SoundState) -> UNNotificationRequest? {
        guard next == .paused, previous != .paused else { return nil }
        let content = UNMutableNotificationContent()
        content.title = "Playback paused"
        content.body = warning
        content.userInfo["openPlayback"] = true
        return UNNotificationRequest(identifier: "playback-paused", content: content, trigger: nil)
    }
}

@MainActor
enum BluetoothMicNotification {
    private static let logger = Logger(subsystem: "gg.tico.whoprrr", category: "audio")

    static var center: UNUserNotificationCenter? {
        // The screenshot and icon scripts run the unbundled SwiftPM executable.
        guard Bundle.main.bundleURL.pathExtension == "app", Bundle.main.bundleIdentifier != nil else { return nil }
        return .current()
    }

    static func request(for use: BluetoothMicUse, microphoneChoice: String) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = "\(use.appName) is using the speaker’s microphone"
        content.body = "That switches \(use.speakerName) to call quality. \(microphoneChoice) in \(use.appName)’s settings."
        content.userInfo["appBundleID"] = use.appBundleID
        content.userInfo["appPID"] = use.appPID
        return UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
    }

    static func post(
        _ request: UNNotificationRequest,
        center: BluetoothMicNotificationCenter,
        isEnabled: () -> Bool,
        waitForSettings: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        now: () -> ContinuousClock.Instant = { .now }
    ) async {
        var status = await center.authorizationStatus()
        guard isEnabled() else { return }
        // Only the existing Bluetooth microphone warning may prompt.
        if status == .notDetermined, request.content.userInfo["appBundleID"] != nil {
            let granted: Bool
            do { granted = try await center.requestAuthorization(options: [.alert]) }
            catch {
                granted = false
                let error = error as NSError
                logger.notice("Notification authorization request failed: \(error.domain, privacy: .public) (\(error.code))")
            }

            // macOS can report a failed request and denied settings while Allow is still on screen.
            let deadline = now() + .seconds(60)
            while isEnabled() {
                status = await center.authorizationStatus()
                if canPost(status) || (granted && status != .notDetermined) { break }

                let remaining = now().duration(to: deadline)
                guard isEnabled(), remaining > .zero else { return }
                do { try await waitForSettings(min(.milliseconds(500), remaining)) } catch { return }
            }
        }

        guard isEnabled(), canPost(status) else { return }
        do { try await center.add(request) }
        catch {
            let error = error as NSError
            logger.error("Audio warning could not be posted: \(error.domain, privacy: .public) (\(error.code))")
        }
    }

    private static func canPost(_ status: UNAuthorizationStatus) -> Bool {
        switch status {
        case .authorized, .provisional, .ephemeral: return true
        default: return false
        }
    }

    static func handleResponse(
        action: String,
        userInfo: [AnyHashable: Any],
        openPlayback: @MainActor () -> Void = {
            Shared.nav.audioSection = .sound
            Shared.openSection(.feature(.audio))
        },
        activate: @MainActor (String, pid_t?) -> Bool = { activateCallApp(bundleID: $0, pid: $1) },
        open: @MainActor (String) -> Void = { openCallApp(bundleID: $0) }
    ) {
        guard action == UNNotificationDefaultActionIdentifier else { return }
        if userInfo["openPlayback"] as? Bool == true { openPlayback(); return }
        guard let bundleID = userInfo["appBundleID"] as? String, !bundleID.isEmpty else { return }
        if !activate(bundleID, userInfo["appPID"] as? pid_t) { open(bundleID) }
    }

    private static func activateCallApp(bundleID: String, pid: pid_t?) -> Bool {
        let matchingPID = pid.flatMap { NSRunningApplication(processIdentifier: $0) }
        let app = matchingPID.flatMap { $0.bundleIdentifier == bundleID && !$0.isTerminated ? $0 : nil }
            ?? NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first { !$0.isTerminated }
        guard let app else { return false }
        NSApp.yieldActivation(to: app)
        return app.activate(from: .current, options: [])
    }

    private static func openCallApp(bundleID: String) {
        let workspace = NSWorkspace.shared
        guard let url = workspace.urlForApplication(withBundleIdentifier: bundleID) else { return }
        workspace.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }
}
