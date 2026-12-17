import SwiftUI
import AudioCore
import WhopperKit

struct AudioPanel: View {
    @EnvironmentObject var m: AudioModel
    @EnvironmentObject private var features: FeatureStore
    @EnvironmentObject private var nav: WindowNav
    @Environment(\.isMainWindow) private var isMainWindow
    @State private var soundDetails = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PanelHeader(isMainWindow ? nav.audioSection.title : "Audio", symbol: "slider.vertical.3",
                        subtitle: isMainWindow ? nav.audioSection.detail : "Playback, app volumes and effects") {
                ShareSectionButton(section: .audio)
            }
            if !isMainWindow {
                Picker("Audio section", selection: $nav.audioSection) {
                    ForEach(AudioSection.allCases.filter { $0 != .mixer || AppInfo.mixerEnabled }) {
                        Text($0.title).tag($0)
                    }
                }
                .pickerStyle(.menu)
            }
            switch nav.audioSection {
            case .sound:
                if AppInfo.soundEnabled { soundSection }
                else {
                    PlaybackReadout()
                    sleepControl
                }
            case .mixer:
                if AppInfo.mixerEnabled { MixerSection() }
                else { Text("This build keeps per-app levels for a later build.").font(Brand.caption) }
            case .equalizer: eqSection
            case .effects:
                EffectPresetControls()
                Text("Equalizer → Audio Units → Compressor and limiter → Physical output")
                    .font(Brand.caption).foregroundStyle(.secondary)
                if !m.settings.eq.enabled {
                    Text("Effects are saved. Turn on the equalizer to use them.").font(Brand.caption)
                    Button("Open Equalizer") { nav.audioSection = .equalizer }.buttonStyle(.brandQuiet)
                }
                PluginRackView(target: .output)
                DisclosureRow("Output dynamics") { OutputDynamicsView().padding(.top, 5) }
            case .routing:
                PlaybackReadout()
                outputPicker
                if !features.isEnabled(.microphone) {
                    MicrophoneInputSection()
                    Button("Set up Whoprrr Mic") {
                        features.setEnabled(.microphone, true)
                        if isMainWindow { nav.page = .feature(.microphone) }
                        else { Shared.openSection(.feature(.microphone)) }
                    }.buttonStyle(.brandQuiet)
                }
                keepAliveSection
            }
        }
    }

    private var soundStartTitle: String {
        if case .failed = m.soundState { return "Retry Whoprrr Sound" }
        return m.settings.useSoundByDefault ? "Start Whoprrr Sound" : "Try Whoprrr Sound"
    }

    private var soundSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            PlaybackReadout(showPrivacy: true)
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Use Whoprrr Sound by default", isOn: Binding(
                    get: { m.settings.useSoundByDefault }, set: m.setSoundByDefault
                ))
                Text("macOS shows Whoprrr Sound as the output while the equalizer is on.")
                    .font(Brand.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            sleepControl
            ViewThatFits(in: .horizontal) {
                HStack { playbackActions }
                VStack(alignment: .leading, spacing: 7) { playbackActions }
            }
            if let transition = m.lastSoundTransition {
                DisclosureRow("Last playback change") {
                    Text(transition).font(Brand.caption).fixedSize(horizontal: false, vertical: true).padding(.top, 4)
                }
            }
            DisclosureRow("Driver settings", isExpanded: $soundDetails) {
                VStack(alignment: .leading, spacing: 7) {
                    Text(driverStatus).font(Brand.caption)
                    if let version = DriverInstaller.version(at: URL(fileURLWithPath: SoundOutput.driverPath)) {
                        Text("Installed driver build \(version)").font(Brand.caption).foregroundStyle(.secondary)
                    }
                    if let message = m.soundDriverMessage {
                        Text(message).font(Brand.caption).foregroundStyle(StatusChip.Tone.warn.text)
                    }
                    switch m.soundState {
                    case .running, .reconnecting, .starting, .waitingToReturn, .paused:
                        Text("Return to standard playback to change the driver.").font(Brand.caption).foregroundStyle(.secondary)
                    case .off, .failed:
                        HStack {
                            if m.soundDriver != .ready || m.soundDriverUpdateAvailable {
                                Button(m.soundDriver == .missing ? "Install driver" : "Update driver") {
                                    changeSoundDriver(install: true)
                                }.buttonStyle(.brandQuiet)
                            }
                            if m.soundDriver != .missing {
                                Button("Remove driver") { changeSoundDriver(install: false) }.buttonStyle(.brandPlain)
                            }
                        }
                    }
                }.padding(.top, 5)
            }
        }
    }

    @ViewBuilder private var playbackActions: some View {
        switch m.soundState {
        case .starting, .running, .reconnecting:
            Button("Return to standard playback") { m.stopSound() }.buttonStyle(.brandQuiet)
        case .paused:
            Button("Continue at Mac volume") { m.eqEngine.continueAtMacVolume() }.buttonStyle(.brandQuiet)
        case .waitingToReturn:
            EmptyView()
        case .off, .failed:
            if m.soundDriver != .ready {
                Button("Open driver settings") { soundDetails = true }.buttonStyle(.brandQuiet)
            } else if !m.settings.eq.enabled {
                Button("Open Equalizer") { nav.audioSection = .equalizer }.buttonStyle(.brandQuiet)
            } else {
                Button(soundStartTitle) { m.startSound() }
                    .buttonStyle(.brandQuiet).disabled(!m.canStartSound)
            }
        }
        Button("Choose output") { nav.audioSection = .routing }.buttonStyle(.brandPlain)
        if AppInfo.mixerEnabled { Button("Open Mixer") { nav.audioSection = .mixer }.buttonStyle(.brandPlain) }
    }

    private var driverStatus: String {
        switch m.soundDriver {
        case .missing: return "Whoprrr Sound driver is not installed."
        case .needsUpdate: return "Whoprrr Sound needs driver v\(SoundOutput.minimumDriverVersion). Update it here to use Whoprrr Sound."
        case .ready: return "Whoprrr Sound driver installed."
        }
    }

    private func changeSoundDriver(install: Bool) {
        let action = install ? (m.soundDriver == .missing ? "Install" : "Update") : "Remove"
        Shared.confirm("\(action) the Whoprrr Sound driver?",
                       message: install
                        ? "macOS asks for administrator approval. Playback briefly stops while macOS loads the driver."
                        : "macOS asks for administrator approval and briefly interrupts playback while removing the driver.",
                       action: action) {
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
                outputPicker
                if let uid = m.eqDeviceUID {
                    Toggle("Separate settings for \(m.name(for: uid))", isOn: Binding(get: { m.eqPerDevice }, set: { m.setEQPerDevice($0) }))
                        .font(Brand.caption)
                }
                EQBandsView(profile: Binding(get: { m.eqProfile }, set: { m.eqProfile = $0 }))
            }
        }
    }

    private var outputPicker: some View {
        Picker("Processing output", selection: Binding(get: { m.settings.eq.targetUID ?? "" }, set: { m.settings.eq.targetUID = $0.isEmpty ? nil : $0 })) {
            Text("Follow default output").tag("")
            if let uid = m.settings.eq.targetUID, !m.outputDevices.contains(where: { $0.uid == uid }) {
                Text("\(m.name(for: uid)) (disconnected)").tag(uid)
            }
            ForEach(m.outputDevices) { Text($0.name).tag($0.uid) }
        }
    }

    @ViewBuilder private var eqStatus: some View {
        switch m.eqState {
        case .off: if m.settings.eq.enabled { Text("Starting…").font(Brand.caption).foregroundStyle(.secondary) }
        case .running(let d, let muted):
            Text(muted ? "Equalizing \(d)" : "Waiting for the first sound to confirm audio capture on \(d)…")
                .font(Brand.caption).foregroundStyle(muted ? .green : .orange)
        case .handsFree:
            Text("Equalizer pauses while Bluetooth is in call mode.")
                .font(Brand.caption).foregroundStyle(.orange)
        case .unavailable(let why): Text(why).font(Brand.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        case .failed(let why):
            Text(why).font(Brand.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            Button("Check System Audio Recording") { SetupController.shared.guideGrant(.systemAudio) }.buttonStyle(.link).font(Brand.caption)
        }
    }

    private var sleepControl: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Keep this Mac awake", isOn: Binding(get: { m.keepMacAwake }, set: m.setKeepMacAwake))
            Text("Stops idle sleep while Whoprrr’s audio is on. Apps that are playing keep the Mac awake either way.")
                .font(Brand.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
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
                if !m.keepMacAwake, !offline.isEmpty || outputs.contains(where: { m.keepAliveSettings($0.uid).enabled }) {
                    Text("The tone stops while your Mac sleeps.")
                        .font(Brand.caption).foregroundStyle(StatusChip.Tone.warn.text)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

enum AudioSection: String, CaseIterable, Identifiable {
    case sound = "Whoprrr Sound", mixer = "Mixer", equalizer = "Equalizer", effects = "System effects", routing = "Routing"
    var title: String {
        switch self {
        case .sound: "Playback"
        case .mixer: "App volumes"
        case .routing: "Audio devices"
        default: rawValue
        }
    }
    var detail: String {
        switch self {
        case .sound: "Choose how sound reaches your listening device."
        case .mixer: "Balance the apps playing on this Mac."
        case .equalizer: "Adjust the tone for your listening device."
        case .effects: "Effects change the sound from all your apps."
        case .routing: "Choose your speakers or headphones."
        }
    }

    var id: String { rawValue }
}

struct PlaybackReadout: View {
    @EnvironmentObject private var audio: AudioModel
    var showPrivacy = false

    var body: some View {
        BrandCard {
            Label(audio.playbackRoute, systemImage: "speaker.wave.2").font(Brand.headline)
            Text("Physical output: \(audio.playbackOutputName)").font(Brand.callout)
            if case .paused = audio.soundState {
                Text("Whoprrr couldn’t keep your saved app levels. Pause your apps before continuing. Muted apps may play at Mac volume.")
                    .font(Brand.caption).foregroundStyle(StatusChip.Tone.warn.text).fixedSize(horizontal: false, vertical: true)
            }
            if case .failed(let reason) = audio.soundState {
                Text(reason).font(Brand.caption).foregroundStyle(StatusChip.Tone.warn.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if case .waitingToReturn(_, _, let failure) = audio.soundState {
                Text(failure ?? "Whoprrr Sound is waiting to switch so your apps stay at their saved levels.")
                    .font(Brand.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if audio.settings.eq.enabled && AppInfo.mixerEnabled {
                Text(audio.appLevelsAreActive ? "App levels are active for captured audio." : "App levels are saved. They’ll apply when audio processing resumes.")
                    .font(Brand.caption).foregroundStyle(.secondary)
            }
            if showPrivacy, audio.soundUsesBackup {
                Text("macOS shows the microphone light while Sound uses its backup path. Whoprrr isn't recording.")
                    .font(Brand.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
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
            Slider(value: value, in: range, step: step).accessibilityLabel(label)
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
                            .accessibilityLabel("\(Int(profile.bands[i].freq)) hertz gain")
                        Text(label(profile.bands[i].freq)).font(Brand.caption2).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity)
                }
            }
            HStack {
                Text("Preamp").font(Brand.caption)
                Slider(value: $profile.preampDB, in: -12...6, step: 0.5).accessibilityLabel("Preamp")
                    .accessibilityValue(String(format: "%+.1f dB", profile.preampDB))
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
                Circle().fill(Brand.violetBright).frame(width: 12, height: 12).position(x: g.size.width / 2, y: y)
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
            .focusable()
            .onKeyPress(.upArrow) { adjust(by: 0.5); return .handled }
            .onKeyPress(.downArrow) { adjust(by: -0.5); return .handled }
            .accessibilityElement(children: .ignore)
            .accessibilityValue(String(format: "%+.1f dB", value))
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: adjust(by: 0.5)
                case .decrement: adjust(by: -0.5)
                @unknown default: break
                }
            }
    }

    private func adjust(by step: Double) {
        value = min(max(value + step, range.lowerBound), range.upperBound)
    }
}
