import AppKit
import Carbon.HIToolbox
import SwiftUI

/// A native slider with stepped values and a tinted track. AppKit leaves tick-mark tracks unfilled.
struct BrandSlider: NSViewRepresentable {
    @Environment(\.isEnabled) private var isEnabled
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let label: String
    var valueDescription: String? = nil
    var tint = Brand.violetBright
    var onEditingChanged: (Bool) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> Control {
        let slider = Control(frame: .zero)
        slider.target = context.coordinator
        slider.action = #selector(Coordinator.adjusted(_:))
        slider.isContinuous = true
        return slider
    }

    func updateNSView(_ slider: Control, context: Context) {
        context.coordinator.slider = self
        slider.minValue = range.lowerBound
        slider.maxValue = range.upperBound
        slider.altIncrementValue = step
        slider.doubleValue = value
        slider.isEnabled = isEnabled
        slider.trackFillColor = NSColor(tint)
        slider.setAccessibilityLabel(label)
        slider.setAccessibilityValueDescription(valueDescription)
        slider.editingChanged = onEditingChanged
    }

    final class Coordinator {
        var slider: BrandSlider

        init(_ slider: BrandSlider) { self.slider = slider }

        @objc func adjusted(_ control: Control) {
            let lower = slider.range.lowerBound
            let steps = ((control.doubleValue - lower) / slider.step).rounded()
            let value = min(max(lower + steps * slider.step, lower), slider.range.upperBound)
            control.doubleValue = value
            guard slider.value != value else { return }
            if !control.isTracking { slider.onEditingChanged(true) }
            slider.value = value
            if !control.isTracking { slider.onEditingChanged(false) }
        }
    }

    final class Control: NSSlider {
        var editingChanged: ((Bool) -> Void)?
        private(set) var isTracking = false

        override func mouseDown(with event: NSEvent) {
            guard isEnabled else { return }
            isTracking = true
            editingChanged?(true)
            super.mouseDown(with: event)
            isTracking = false
            editingChanged?(false)
        }

        override func keyDown(with event: NSEvent) {
            guard isEnabled else { return }
            switch Int(event.keyCode) {
            case kVK_LeftArrow, kVK_DownArrow: _ = adjust(by: -altIncrementValue)
            case kVK_RightArrow, kVK_UpArrow: _ = adjust(by: altIncrementValue)
            default: super.keyDown(with: event)
            }
        }

        override func accessibilityPerformIncrement() -> Bool { adjust(by: altIncrementValue) }
        override func accessibilityPerformDecrement() -> Bool { adjust(by: -altIncrementValue) }

        private func adjust(by increment: Double) -> Bool {
            guard isEnabled else { return false }
            doubleValue = min(max(doubleValue + increment, minValue), maxValue)
            return sendAction(action, to: target)
        }
    }
}
