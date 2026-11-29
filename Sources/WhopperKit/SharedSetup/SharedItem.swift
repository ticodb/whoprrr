import Foundation

/// Parts used only by the single-item shelf format. A card identifies its kind without exposing its document.
public enum SharedItemKind: String, CaseIterable, Codable, Sendable {
    // Version 2 was already used in older shelf requests as an unknown format.
    public static let formatVersion = 3

    case mouseRule = "mouse-rule"
    case keyRule = "key-rule"
    case windowLayout = "window-layout"
    case outputChain = "output-chain"
    case microphoneChain = "microphone-chain"

    public static func only(_ parts: [String]) -> Self? {
        guard parts.count == 1, let part = parts.first else { return nil }
        return Self(rawValue: part)
    }

    public var title: String {
        switch self {
        case .mouseRule: "Mouse button rule"
        case .keyRule: "Key rule"
        case .windowLayout: "Window layout"
        case .outputChain: "System output plugin chain"
        case .microphoneChain: "Microphone plugin chain"
        }
    }

    public var symbol: String {
        switch self {
        case .mouseRule: "computermouse"
        case .keyRule: "keyboard"
        case .windowLayout: "rectangle.split.2x2"
        case .outputChain: "speaker.wave.2"
        case .microphoneChain: "mic"
        }
    }

    var gearRole: String? {
        switch self {
        case .mouseRule: "mouse"
        case .keyRule: "keyboard"
        default: nil
        }
    }

    var permissions: [String] {
        switch self {
        case .mouseRule, .keyRule: ["accessibility", "inputMonitoring"]
        case .windowLayout: ["accessibility"]
        case .outputChain: ["systemAudio"]
        case .microphoneChain: ["microphone"]
        }
    }

    func requirements(for value: JSONValue) -> SharedRequirements {
        let plugins = (value["plugins"]?.array ?? []).compactMap { $0["name"]?.string }
        var seen = Set<String>()
        return SharedRequirements(plugins: plugins.filter { seen.insert($0).inserted }, permissions: permissions)
    }
}

public extension SharedSetup {
    var itemKind: SharedItemKind? {
        guard formatVersion == SharedItemKind.formatVersion else { return nil }
        return SharedItemKind.only(parts)
    }
}
