import AudioCore
import DisplayCore
import SwiftUI
import WhopperKit

struct MacVolumeControl: View {
    @EnvironmentObject private var nav: WindowNav
    @EnvironmentObject private var audio: AudioModel
    @EnvironmentObject private var displays: AppModel
    @EnvironmentObject private var features: FeatureStore
    @Environment(\.isMainWindow) private var isMainWindow
    @StateObject private var model = MacVolumeModel(control: CoreAudioMacVolume())
    @State private var defaultOutput: AudioDeviceInfo?
    @State private var reportedVolumeOn: DisplayTarget?

    private var surfaceIsOpen: Bool { isMainWindow ? nav.windowOpen : nav.drawerOpen }
    private var disabledOutputID: UInt32? { model.state.volume == nil ? model.state.deviceID : nil }

    private var displayLink: DisplayVolumeLink? {
        guard features.isEnabled(.display), displays.registry.snapshotIsCurrent else { return nil }
        let soundOutputUID: String?
        switch audio.soundState {
        case .running, .waitingToReturn: soundOutputUID = audio.eqDeviceUID
        default: soundOutputUID = nil
        }
        return DisplayVolumeLink.match(volume: model.state, defaultOutput: defaultOutput,
                                       soundOutputUID: soundOutputUID, devices: audio.devices,
                                       snapshot: displays.registry.snapshot, reportedVolumeOn: reportedVolumeOn)
    }

    var body: some View {
        let outputID = disabledOutputID
        let link = displayLink
        MacVolumeRow(state: model.state,
                     value: Binding(get: { model.state.volume ?? 0 }, set: model.setVolume),
                     editingChanged: model.editingChanged, toggleMute: model.toggleMute,
                     openDisplayVolume: link?.canOpen == true ? openDisplayVolume : nil)
            .onAppear { updateObservation(surfaceIsOpen) }
            .onChange(of: surfaceIsOpen) { _, isOpen in updateObservation(isOpen) }
            .onDisappear { model.stop() }
            .task(id: outputID) { await readDefaultOutput(outputID) }
            .task(id: link?.target) { await verifyVolume(on: link?.target) }
    }

    private func updateObservation(_ isOpen: Bool) {
        if isOpen { model.start() } else { model.stop() }
    }

    private func readDefaultOutput(_ id: UInt32?) async {
        guard let id else { defaultOutput = nil; return }
        let info = await Task.detached { CoreAudioSystem.shared.deviceInfo(for: id) }.value
        if !Task.isCancelled { defaultOutput = info }
    }

    private func verifyVolume(on target: DisplayTarget?) async {
        guard let target else { reportedVolumeOn = nil; return }
        let value = try? await displays.controller.read(.volume, target: target, logFailures: false)
        if !Task.isCancelled { reportedVolumeOn = value == nil ? nil : target }
    }

    private func openDisplayVolume() {
        guard let link = displayLink, link.canOpen else { return }
        displays.select(link.target.uuid)
        if isMainWindow { nav.page = .feature(.display) }
        else { Shared.openSection(.feature(.display)) }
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
