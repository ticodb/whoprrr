import Foundation
import AppKit

/// Installs the bundled Whoprrr Mic driver into /Library/Audio/Plug-Ins/HAL. That folder is root-owned, so macOS shows its
/// standard administrator password prompt; coreaudiod is then restarted to load the driver (audio drops for a moment).
@MainActor
enum DriverInstaller {
    static let target = "/Library/Audio/Plug-Ins/HAL/WhopperMic.driver"
    static var bundled: URL? { Bundle.main.resourceURL?.appendingPathComponent("WhopperMic.driver") }

    static func version(at driver: URL) -> Int? {
        let plist = driver.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let info = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let text = info["CFBundleVersion"] as? String else { return nil }
        return Int(text)
    }

    private static func shq(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// Returns an error message, or nil on success.
    static func install() -> String? {
        install(from: bundled, to: target)
    }

    static func install(from src: URL?, to target: String) -> String? {
        guard let src, FileManager.default.fileExists(atPath: src.path) else {
            return "The driver is not bundled with this build. Run scripts/build-app.sh."
        }
        let cmd = "set -e; rm -rf \(shq(target)); cp -R \(shq(src.path)) \(shq(target)); chown -R root:wheel \(shq(target)); chmod -R go-w \(shq(target)); killall coreaudiod || true"
        return runAsAdmin(cmd)
    }

    static func uninstall() -> String? {
        uninstall(at: target)
    }

    static func uninstall(at target: String) -> String? {
        runAsAdmin("rm -rf \(shq(target)); killall coreaudiod || true")
    }

    private static func runAsAdmin(_ shell: String) -> String? {
        let escaped = shell.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        var err: NSDictionary?
        NSAppleScript(source: "do shell script \"\(escaped)\" with administrator privileges")?.executeAndReturnError(&err)
        if let err {
            let n = err[NSAppleScript.errorNumber] as? Int
            if n == -128 { return "Cancelled." }
            return (err[NSAppleScript.errorMessage] as? String) ?? "Installation failed."
        }
        return nil
    }
}
