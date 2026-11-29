import Foundation

/// The sections the shared-setup format can carry independently.
public enum SharedSection: String, CaseIterable, Sendable {
    case audio, microphone, keys, windows, clipboard, display

    public var title: String { PicklsssWords.partTitle(rawValue) }

    public var recipePart: String {
        switch self {
        case .microphone: "audio"
        case .keys: "input"
        default: rawValue
        }
    }

    public func usesGear(_ kind: DeviceSignature.Kind) -> Bool {
        switch self {
        case .audio: kind == .audioInput || kind == .audioOutput
        case .microphone: kind == .audioInput
        case .keys: kind == .logitech
        case .windows: kind == .display
        case .clipboard, .display: false
        }
    }

    public static func onlyPart(_ parts: [String]) -> SharedSection? {
        guard parts.count == 1, let part = parts.first else { return nil }
        return Self(rawValue: part)
    }
}

public enum ShelfKind: String, CaseIterable, Identifiable, Sendable {
    case everything = "Everything"
    case recipes = "Recipes"
    case equalizer = "Equalizer"
    case microphone = "Microphone"
    case keysAndMouse = "Keys and mouse"
    case windows = "Windows"
    case clipboard = "Clipboard"

    public var id: Self { self }

    public init(section: SharedSection) {
        switch section {
        case .audio: self = .equalizer
        case .microphone: self = .microphone
        case .keys: self = .keysAndMouse
        case .windows: self = .windows
        case .clipboard: self = .clipboard
        case .display: self = .everything
        }
    }

    public func includes(_ card: ShelfCard) -> Bool {
        if self == .everything { return true }
        if self == .recipes { return card.parts.count > 1 }
        guard let section = SharedSection.onlyPart(card.parts) else { return false }
        return ShelfKind(section: section) == self
    }
}
