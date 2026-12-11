import AppKit
import AudioCore
import SwiftUI
import XCTest
@testable import Whopper

final class MacVolumeRowRenderTests: XCTestCase {
    @MainActor
    func testRendersAllStatesAtBothMixerWidthsInLightAndDark() throws {
        let adjustable = MacVolumeState(deviceID: 1, volume: 0.67, muted: false)
        let muted = MacVolumeState(deviceID: 1, volume: 0.67, muted: true)
        let disabled = MacVolumeState(deviceID: 2)
        let states = [("normal", adjustable, false), ("muted", muted, false),
                      ("disabled", disabled, false), ("display-link", disabled, true)]

        for (appearance, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
            for width in [360, 626] {
                for (name, state, showsDisplayLink) in states {
                    let view = MacVolumeRow(state: state, value: .constant(state.volume ?? 0),
                                            editingChanged: { _ in }, toggleMute: {},
                                            openDisplayVolume: showsDisplayLink ? {} : nil)
                        .padding(12)
                        .frame(width: CGFloat(width))
                        .background(Color(nsColor: .windowBackgroundColor))
                        .environment(\.colorScheme, scheme)
                    let renderer = ImageRenderer(content: view)
                    renderer.scale = 2
                    let image = try XCTUnwrap(renderer.cgImage)
                    XCTAssertEqual(image.width, width * 2)
                    XCTAssertGreaterThan(image.height, 125)
                    // ImageRenderer lays out the row but substitutes a placeholder for NSSlider.
                    let native = NSHostingView(rootView: view)
                    native.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
                    native.frame.size = native.fittingSize
                    native.layoutSubtreeIfNeeded()
                    let bitmap = try XCTUnwrap(native.bitmapImageRepForCachingDisplay(in: native.bounds))
                    native.cacheDisplay(in: native.bounds, to: bitmap)
                    XCTAssertEqual(Int(bitmap.size.width), width)
                    let slider = try XCTUnwrap(findSlider(in: native))
                    XCTAssertEqual(slider.isEnabled, state.volume != nil)
                    XCTAssertEqual(slider.doubleValue, state.volume ?? 0)
                    XCTAssertEqual(slider.accessibilityLabel(), "Mac volume")
                    if state.volume != nil { XCTAssertEqual(slider.accessibilityValueDescription(), "67%") }
                    if let folder = ProcessInfo.processInfo.environment["WHOPRRR_MAC_VOLUME_SHOTS"] {
                        let url = URL(fileURLWithPath: folder).appendingPathComponent("mac-volume-\(name)-\(width)-\(appearance).png")
                        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                        try png.write(to: url)
                    }
                }
            }
        }
    }

    @MainActor
    private func findSlider(in view: NSView) -> NSSlider? {
        if let slider = view as? NSSlider { return slider }
        return view.subviews.lazy.compactMap { self.findSlider(in: $0) }.first
    }
}
