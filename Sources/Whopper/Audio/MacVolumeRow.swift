import AudioCore
import SwiftUI

struct MacVolumeControl: View {
    @EnvironmentObject private var nav: WindowNav
    @Environment(\.isMainWindow) private var isMainWindow
    @StateObject private var model = MacVolumeModel(control: CoreAudioMacVolume())

    private var surfaceIsOpen: Bool { isMainWindow ? nav.windowOpen : nav.drawerOpen }

    var body: some View {
        MacVolumeRow(state: model.state,
                     value: Binding(get: { model.state.volume ?? 0 }, set: model.setVolume),
                     editingChanged: model.editingChanged, toggleMute: model.toggleMute)
            .onAppear { updateObservation(surfaceIsOpen) }
            .onChange(of: surfaceIsOpen) { _, isOpen in updateObservation(isOpen) }
            .onDisappear { model.stop() }
    }

    private func updateObservation(_ isOpen: Bool) {
        if isOpen { model.start() } else { model.stop() }
    }
}

struct MacVolumeRow: View {
    let state: MacVolumeState
    @Binding var value: Double
    let editingChanged: (Bool) -> Void
    let toggleMute: () -> Void
    var openDisplayVolume: (() -> Void)?

    private var hasVolume: Bool { state.volume != nil }
    private var isMuted: Bool { state.muted == true }
    private var muteAction: String { isMuted ? "Unmute" : "Mute" }
    private var percent: String { "\(Int((value * 100).rounded()))%" }

    var body: some View {
        BrandCard {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 10) {
                    Text("Mac volume")
                        .font(Brand.caption.weight(.semibold))
                        .frame(minWidth: 104, idealWidth: 144, maxWidth: 144, alignment: .leading)
                    BrandSlider(value: $value, range: 0...1, step: 0.01, label: "Mac volume",
                                valueDescription: hasVolume ? percent : "Not available on this output",
                                tint: isMuted ? .secondary : Brand.violetBright,
                                onEditingChanged: editingChanged)
                        .disabled(!hasVolume)
                        .opacity(hasVolume ? 1 : 0.45)
                    Text(hasVolume ? (isMuted ? "Muted" : percent) : "")
                        .font(Brand.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 43, alignment: .trailing)
                        .accessibilityHidden(true)
                    Button(action: toggleMute) {
                        Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2")
                            .frame(width: 26, height: 26)
                            .background(isMuted ? Color.primary.opacity(0.10) : .clear, in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(muteAction)
                    .hoverTip(muteAction)
                    .disabled(!hasVolume || state.muted == nil)
                }
                if hasVolume {
                    Text("Moves the Mac's own volume, the same as the volume keys.")
                        .font(Brand.caption).foregroundStyle(.secondary)
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 6) { unavailableMessage }
                        VStack(alignment: .leading, spacing: 2) { unavailableMessage }
                    }
                    .font(Brand.caption)
                }
            }
            .padding(.vertical, 5)
        }
    }

    @ViewBuilder private var unavailableMessage: some View {
        Text("This output's volume is set on the device itself.")
            .foregroundStyle(.secondary)
        if let openDisplayVolume {
            Button(action: openDisplayVolume) {
                Text("Open display volume").underline().foregroundStyle(Brand.accentText)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(.isLink)
        }
    }
}
