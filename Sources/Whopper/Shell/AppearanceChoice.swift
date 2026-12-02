import SwiftUI
import AppKit

/// The window's look: the Mac's setting, or always light, or always dark. One icon in the header steps through the three.
enum AppearanceChoice: String, CaseIterable {
    case light, dark, system

    static let storageKey = "whoprrr.appearance"

    static var stored: AppearanceChoice {
        AppearanceChoice(rawValue: UserDefaults.standard.string(forKey: storageKey) ?? "") ?? .system
    }

    /// Light, then dark, then the Mac's own setting, then light again.
    var next: AppearanceChoice {
        switch self {
        case .light: .dark
        case .dark: .system
        case .system: .light
        }
    }

    var symbol: String {
        switch self {
        case .light: "sun.max"
        case .dark: "moon"
        case .system: "circle.lefthalf.filled"
        }
    }

    var title: String {
        switch self {
        case .light: "Light"
        case .dark: "Dark"
        case .system: "Same as Mac"
        }
    }

    @MainActor
    func apply() {
        switch self {
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        case .system: NSApp.appearance = nil
        }
    }
}
