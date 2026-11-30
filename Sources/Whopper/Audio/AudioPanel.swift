import SwiftUI
import AudioCore
import WhopperKit

struct AudioPanel: View {
    @EnvironmentObject var m: AudioModel
    @EnvironmentObject private var features: FeatureStore
    @State private var soundDetails = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PanelHeader("Audio", symbol: "slider.vertical.3", subtitle: "Equalizer, effects, routing") {
                ShareSectionButton(section: .audio)
            }
            if AppInfo.mixerEnabled {
                MixerSection()
            } else {
                BrandCard {
                    Label("This build includes the equalizer. Per-app mixer settings are kept for a later build.", systemImage: "info.circle")
                        .font(Brand.caption).foregroundStyle(.secondary)
                }
            }
            eqSection
            if AppInfo.soundEnabled { soundSection }
            if m.settings.eq.enabled {
                Divider()
                SectionLabel("System effects")
                SectionControls("audio.outputfx")
                OutputDynamicsView()
                PluginRackView(target: .output)
            }
            if !features.isEnabled(.microphone) {
                Divider()
                MicrophoneInputSection()
            }
            Divider()
            keepAliveSection
        }
    }

    private var soundSection: some View {
        BrandCard {
            HStack {
                SectionLabel("Whoprrr Sound")
                Spacer(minLength: 0)
                StatusChip(text: "Beta", tone: .neutral)
            }
            switch m.soundState {
            case .off:
                Text("Try a new route for Mac playback. Whoprrr applies app volumes and mutes before sounds are mixed together.")
                    .font(Brand.caption).foregroundStyle(.secondary)
            case .starting:
                Label("Checking the playback route…", systemImage: "waveform")
                    .font(Brand.caption)
            case .running(let output, _):
                Label("Playing through \(output)", systemImage: "speaker.wave.2")
                    .font(Brand.subheadline.weight(.semibold)).foregroundStyle(StatusChip.Tone.good.text)
            case .failed(let message):
                Text(message).font(Brand.caption).foregroundStyle(StatusChip.Tone.warn.text)
            }
            HStack {
                switch m.soundState {
                case .starting: EmptyView()
                case .running:
                    Button("Return to standard playback") { m.stopSound() }.buttonStyle(.brandQuiet)
                case .off, .failed:
                    if m.soundDriverInstalled {
                        Button("Try Whoprrr Sound") { m.startSound() }
                            .buttonStyle(.brandQuiet).disabled(!m.canStartSound)
                        Button("Remove driver…") { changeSoundDriver(install: false) }.buttonStyle(.brandPlain)
                    } else {
                        Button("Install driver…") { changeSoundDriver(install: true) }.buttonStyle(.brandQuiet)
                    }
                }
            }
            if let message = m.soundDriverMessage {
                Text(message).font(Brand.caption).foregroundStyle(StatusChip.Tone.warn.text)
            }
            if m.soundDriverInstalled && !m.settings.eq.enabled {
                Text("Turn on the equalizer to try Sound.").font(Brand.caption).foregroundStyle(.secondary)
            }
            DisclosureRow("How Sound routes playback", isExpanded: $soundDetails) {
                Text("Sound processes apps using your Mac’s default output. Apps sent to a specific device play there directly. Some browser audio can appear under a helper process. Whoprrr returns playback to your previous output when you stop Sound.")
                    .font(Brand.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 5)
            }
        }
    }

    private func changeSoundDriver(install: Bool) {
        Shared.confirm(install ? "Install the Whoprrr Sound driver?" : "Remove the Whoprrr Sound driver?",
                       message: install
                        ? "macOS asks for administrator approval and briefly interrupts playback during installation. You can try Sound from Audio once it’s installed."
                        : "macOS asks for administrator approval and briefly interrupts playback while removing the driver.",
                       action: install ? "Install" : "Remove") {
            m.changeSoundDriver(install: install)
        }
    }

    // MARK: Equalizer

    private var eqSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionLabel("Equalizer")
                Spacer()
                Toggle("Equalizer", isOn: Binding(get: { m.settings.eq.enabled }, set: { m.settings.eq.enabled = $0 })).toggleStyle(.switch).labelsHidden().controlSize(.regular)
            }
            SectionControls("audio.eq")
            eqStatus
            if m.settings.eq.enabled || m.eqProfile != .flat {
                HStack {
                    Picker("Output", selection: Binding(get: { m.settings.eq.targetUID ?? "" }, set: { m.settings.eq.targetUID = $0.isEmpty ? nil : $0 })) {
                        Text("Follow default output").tag("")
                        ForEach(m.outputDevices.filter { $0.transport != .virtual }) { Text($0.name).tag($0.uid) }
                    }.labelsHidden()
                }
                if let uid = m.eqDeviceUID {
                    Toggle("Separate settings for \(m.name(for: uid))", isOn: Binding(get: { m.eqPerDevice }, set: { m.setEQPerDevice($0) }))
                        .font(Brand.caption)
                }
                EQBandsView(profile: Binding(get: { m.eqProfile }, set: { m.eqProfile = $0 }))
            }
        }
    }

    @ViewBuilder private var eqStatus: some View {
        switch m.eqState {
        case .off: if m.settings.eq.enabled { Text("Starting…").font(Brand.caption).foregroundStyle(.secondary) }
        case .running(let d, let muted):
            Text(muted ? "Equalizing \(d)" : "Waiting for the first sound to confirm audio capture on \(d)…")
                .font(Brand.caption).foregroundStyle(muted ? .green : .orange)
        case .unavailable(let why): Text(why).font(Brand.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        case .failed(let why):
            Text(why).font(Brand.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            Button("Open System Audio Recording settings") { NSWorkspace.shared.open(Permission.systemAudio.settingsURL) }.buttonStyle(.link).font(Brand.caption)
        }
    }

    // MARK: Keep-alive

    private var keepAliveSection: some View {
        let outputs = m.outputDevices.filter {
            $0.transport == .bluetooth || m.keepAliveSettings($0.uid).enabled
        }
        let live = Set(outputs.map(\.uid))
        let offline = m.settings.keepAlive.filter { $0.value.enabled && !live.contains($0.key) }.keys.sorted()
        return VStack(alignment: .leading, spacing: 8) {
            SectionLabel("Keep speakers awake")
            SectionControls("audio.keepAlive")
            if outputs.isEmpty && offline.isEmpty {
                Text("No Bluetooth speakers are connected.").font(Brand.caption).foregroundStyle(.secondary)
            } else {
                Text("Plays an inaudible tone to keep speakers from turning off during silence.")
                    .font(Brand.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                ForEach(outputs) { d in
                    KeepAliveRow(uid: d.uid, name: d.name, connected: true, bluetooth: d.transport == .bluetooth)
                }
                ForEach(offline, id: \.self) { uid in
                    KeepAliveRow(uid: uid, name: m.name(for: uid), connected: false, bluetooth: false)
                }
            }
        }
    }
}

struct KeepAliveRow: View {
    @EnvironmentObject var m: AudioModel
    let uid: String, name: String, connected: Bool, bluetooth: Bool
    var body: some View {
        let s = m.keepAliveSettings(uid)
        HStack(alignment: .top, spacing: 8) {
            DisclosureRow {
                VStack(alignment: .leading, spacing: 4) {
                    tuner("Level", value: Binding(get: { s.levelDB }, set: { var n = s; n.levelDB = $0; m.setKeepAlive(uid, n) }),
                          range: -90...(-30), step: 1, unit: "dBFS")
                    tuner("Tone", value: Binding(get: { s.frequencyHz }, set: { var n = s; n.frequencyHz = $0; m.setKeepAlive(uid, n) }),
                          range: 20...1000, step: 5, unit: "Hz")
                    tuner("Pulse every", value: Binding(get: { s.pulseEverySeconds }, set: { var n = s; n.pulseEverySeconds = $0; m.setKeepAlive(uid, n) }),
                          range: 0...120, step: 5, unit: s.pulseEverySeconds == 0 ? "continuous" : "s")
                    Text("If the speaker still sleeps, raise the level a few dB. Every speaker's auto-off is different.")
                        .font(Brand.caption2).foregroundStyle(.secondary)
                }.padding(.leading, 24)
            } label: {
                HStack {
                    Image(systemName: bluetooth ? "dot.radiowaves.left.and.right" : "speaker.wave.2")
                        .frame(width: 18).foregroundStyle(.secondary).accessibilityHidden(true)
                    Text(name).lineLimit(1)
                    Spacer()
                    if s.enabled { statusDot }
                }
                .accessibilityElement(children: .combine)
            }
            Toggle("Keep \(name) awake", isOn: Binding(
                get: { s.enabled },
                set: { var n = s; n.enabled = $0; m.setKeepAlive(uid, n) }
            ))
            .toggleStyle(.switch).labelsHidden().controlSize(.regular)
            .frame(height: 32)
        }
    }

    private var statusDot: some View {
        let st = m.keepAliveStatus[uid]
        let ok = st?.running == true
        return Text(ok ? "running" : (connected ? (st?.error ?? "starting") : "waiting for device"))
            .font(Brand.caption2).foregroundStyle(ok ? .green : .orange)
    }

    private func tuner(_ label: String, value: Binding<Double>, range: ClosedRange<Double>, step: Double, unit: String) -> some View {
        HStack {
            Text(label).font(Brand.caption).frame(width: 78, alignment: .leading)
            Slider(value: value, in: range, step: step)
            Text(unit == "continuous" ? unit : "\(Int(value.wrappedValue)) \(unit)").font(Brand.caption.monospacedDigit()).frame(width: 82, alignment: .trailing)
        }
    }
}


struct EQBandsView: View {
    @Binding var profile: EQProfile
    private func label(_ f: Double) -> String { f >= 1000 ? "\(Int(f / 1000))k" : "\(Int(f))" }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .bottom, spacing: 4) {
                ForEach(profile.bands.indices, id: \.self) { i in
                    VStack(spacing: 2) {
                        Text(String(format: "%+.0f", profile.bands[i].gainDB)).font(.system(size: 9).monospacedDigit()).foregroundStyle(.secondary)
                        VSlider(value: Binding(get: { profile.bands[i].gainDB }, set: { profile.bands[i].gainDB = $0 }), range: -12...12)
                        Text(label(profile.bands[i].freq)).font(Brand.caption2).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity)
                }
            }
            HStack {
                Text("Preamp").font(Brand.caption)
                Slider(value: $profile.preampDB, in: -12...6, step: 0.5)
                Text(String(format: "%+.1f dB", profile.preampDB)).font(Brand.caption.monospacedDigit()).frame(width: 56, alignment: .trailing)
                Button("Auto") { profile.preampDB = profile.autoPreampDB }.controlSize(.regular).help("Lower the preamp by the largest boost so nothing clips")
            }
        }
    }
}

/// Vertical slider with a centre detent at 0.
struct VSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    private let height: CGFloat = 110

    var body: some View {
        GeometryReader { g in
            let span = range.upperBound - range.lowerBound
            let y = CGFloat(1 - (value - range.lowerBound) / span) * g.size.height
            ZStack(alignment: .top) {
                Capsule().fill(.quaternary).frame(width: 4).frame(maxWidth: .infinity)
                Rectangle().fill(.secondary.opacity(0.4)).frame(width: 12, height: 1).position(x: g.size.width / 2, y: g.size.height / 2)
                Circle().fill(Color.accentColor).frame(width: 12, height: 12).position(x: g.size.width / 2, y: y)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { d in
                let t = 1 - min(max(d.location.y / g.size.height, 0), 1)
                var v = range.lowerBound + Double(t) * span
                if abs(v) < 0.6 { v = 0 }
                value = (v * 2).rounded() / 2
            })
            .onTapGesture(count: 2) { value = 0 }
        }.frame(width: 22, height: height)
    }
}
