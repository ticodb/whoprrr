import Foundation

/// Facts about this build, in one place so the About page, diagnostics and bug reports agree.
enum AppInfo {
    static let name = "Whoprrr"
    static let tagline = "Your Mac, stacked your way."
    /// Public project home. Change here (and in README/docs) if the repository moves.
    static let repoURL = URL(string: "https://github.com/ticodb/whoprrr")!
    static var issuesURL: URL { repoURL.appendingPathComponent("issues/new/choose") }
    static var licenseName: String { "MIT License" }

    static var version: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev" }
    static var isQA: Bool { Bundle.main.object(forInfoDictionaryKey: "WhoprrrQA") as? Bool == true }
    static var soundEnabled: Bool { Bundle.main.object(forInfoDictionaryKey: "WhoprrrSoundEnabled") as? Bool == true }
    static var mixerEnabled: Bool { Bundle.main.object(forInfoDictionaryKey: "WhoprrrMixerEnabled") as? Bool ?? true }
    static var build: String { Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0" }
    /// "beta 1", "rc 2"… empty for a final release.
    static var channel: String { Bundle.main.infoDictionary?["WhoprrrReleaseLabel"] as? String ?? "" }
    static var versionLine: String { "Version \(version)" + (channel.isEmpty ? "" : " \(channel)") + " (build \(build))" }
    /// "0.9.0 beta 6 (build 32)", for the menu-bar panel.
    static var shortVersionLine: String { version + (channel.isEmpty ? "" : " \(channel)") + " (build \(build))" }
    static var isBeta: Bool { channel.lowercased().contains("beta") }
}
