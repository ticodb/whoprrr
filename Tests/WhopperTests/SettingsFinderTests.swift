import AppKit
import SwiftUI
import XCTest
@testable import Whopper

final class SettingsFinderTests: XCTestCase {
    @MainActor
    func testSearchFindsSymptomAndKeepsAudioSectionsDistinct() {
        let results = SettingsDestination.search("sound stopped", among: SettingsDestination.all)
        XCTAssertEqual(results.map(\.title), ["Playback"])
        let nav = WindowNav()
        results.first?.open(in: nav)
        XCTAssertEqual(nav.page, .feature(.audio))
        XCTAssertEqual(nav.audioSection, .sound)
        XCTAssertEqual(SettingsDestination.search("mic presets", among: SettingsDestination.all).first?.page, .feature(.microphone))
        XCTAssertEqual(SettingsDestination.search("mixer", among: SettingsDestination.all).first?.audio, .mixer)
        XCTAssertEqual(SettingsDestination.search("clipboard disappeared", among: SettingsDestination.all).first?.page,
                       .feature(.clipboard))
    }

    @MainActor
    func testNativeContextHelpRendersInBothAppearances() throws {
        let destination = try XCTUnwrap(SettingsDestination.all.first { $0.page == .backups })
        for scheme: ColorScheme in [.light, .dark] {
            let view = SettingsGuideSheet(destination: destination).frame(width: 460, height: 240)
                .background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, scheme)
            let renderer = ImageRenderer(content: view)
            let image = try XCTUnwrap(renderer.cgImage)
            XCTAssertEqual(image.width, 460)
            XCTAssertEqual(image.height, 240)
        }
    }
}
