import AppKit
import AudioCore
import SwiftUI
import WhopperKit
import XCTest
@testable import Whopper

final class EffectPresetControlsRenderTests: XCTestCase {
    @MainActor
    func testLibraryRendersInBothAppearancesAndWithLongNames() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let recipes = RecipeStore(url: dir.appendingPathComponent("recipes.json"))
        let library = PresetLibrary(url: dir.appendingPathComponent("presets.json"))
        let bar = SaveBarController(store: recipes, draftURL: dir.appendingPathComponent("draft.json"))
        let audio = AudioModel(store: JSONStore(url: dir.appendingPathComponent("audio.json")))
        recipes.register(audio)
        _ = recipes.create(name: "Desk 2", symbol: "house", includes: ["audio"], devices: [], autoApply: false)

        func render(_ name: String, width: CGFloat, appearance: ColorScheme, open: Bool) throws {
            let view = VStack(alignment: .leading, spacing: 13) {
                PanelHeader("System effects", symbol: "slider.vertical.3", subtitle: "Effects change the sound from all your apps.")
                EffectPresetControls(showLibrary: open)
                Text("Equalizer → Audio Units → Compressor and limiter → Physical output")
                    .font(Brand.caption).foregroundStyle(.secondary)
            }
            .padding(16)
            .frame(width: width, alignment: .leading)
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.colorScheme, appearance)
            .environmentObject(recipes)
            .environmentObject(library)
            .environmentObject(bar)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.cgImage)
            XCTAssertEqual(image.width, Int(width * 2))
            XCTAssertGreaterThan(image.height, 100)
            if let folder = ProcessInfo.processInfo.environment["WHOPRRR_EFFECT_PRESET_SHOTS"] {
                let url = URL(fileURLWithPath: folder).appendingPathComponent(name + ".png")
                let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
                try png.write(to: url)
            }
        }

        try render("effect-presets-empty", width: 360, appearance: .light, open: true)
        audio.settings.eq.dynamics.limiterEnabled = false
        let reuse = SectionReuse("audio.outputfx")
        XCTAssertTrue(reuse.saveCopy(named: "Multiband, comp, no limiter for XM 4 wired", notes: "", in: library, recipes: recipes))
        audio.settings.eq.dynamics.limiterEnabled = true
        XCTAssertTrue(reuse.saveCopy(named: "Quiet evening", notes: "", in: library, recipes: recipes))
        try render("effect-presets-closed", width: 626, appearance: .dark, open: false)
        try render("effect-presets-open", width: 626, appearance: .dark, open: true)
        try render("effect-presets-compact", width: 360, appearance: .light, open: true)
    }
}
