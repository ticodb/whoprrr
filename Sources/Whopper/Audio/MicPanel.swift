import SwiftUI
import AppKit
import AudioCore
import WhopperKit

struct MicPanel: View {
    @EnvironmentObject var m: AudioModel
    @State private var micTest: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            PanelHeader("Microphone", symbol: "mic", subtitle: "Effects for every app")
            SectionControls("audio.mic", share: .microphone)
            MicrophoneInputSection()
            Divider()
            DisclosureRow("Driver settings") { driverSection.padding(.top, 5) }
            BrandCard {
                Label(m.microphoneCaptureTitle, systemImage: "mic").font(Brand.headline)
                if m.settings.mic.enabled, m.micPermission == .granted {
                    engineStatus
                    if case .running = m.micState {
                        MicMeterView(meter: m.micLevelMeter).accessibilityHidden(true)
                    }
                    Button(micTest == nil ? "Test microphone" : "Stop microphone test") { toggleTest() }
                        .buttonStyle(.brandQuiet)
                        .disabled(!m.micLoaded || m.settings.mic.sourceUID == nil || (micTest == nil && (m.testingMic || microphoneIsInUse)))
                } else if m.settings.mic.enabled { permissionStatus }
                Text("Whoprrr processes mic audio on this Mac and doesn’t upload it. Your calling or recording app can send or save the processed audio.")
                    .font(Brand.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            Toggle("Process my mic and send it to Whoprrr Mic", isOn: Binding(get: { m.settings.mic.enabled }, set: { m.enableMic($0) }))
                .disabled(!m.micLoaded)
            if m.settings.mic.enabled {
                Picker("Microphone source", selection: Binding(get: { m.settings.mic.sourceUID ?? "" }, set: { m.settings.mic.sourceUID = $0.isEmpty ? nil : $0 })) {
                    Text("Choose a source").tag("")
                    if let source = m.settings.mic.sourceUID, !m.inputDevices.contains(where: { $0.uid == source }) {
                        Text("\(m.name(for: source)) (unavailable)").tag(source)
                    }
                    ForEach(m.inputDevices) { Text($0.name).tag($0.uid) }
                }
                if let mic = m.micDevice {
                    Label("Choose \(mic.name) in your call or recording app to use the processed input.", systemImage: "arrow.turn.down.right")
                        .font(Brand.caption).foregroundStyle(.secondary)
                }
                slider("Gain", Binding(get: { m.settings.mic.gainDB }, set: { m.settings.mic.gainDB = $0 }), -12...24, "dB")
                HStack {
                    Toggle("Cut rumble below", isOn: Binding(get: { m.settings.mic.highPassEnabled }, set: { m.settings.mic.highPassEnabled = $0 }))
                    Slider(value: Binding(get: { m.settings.mic.highPassHz }, set: { m.settings.mic.highPassHz = $0 }), in: 40...200, step: 5).accessibilityLabel("Rumble cutoff frequency")
                        .accessibilityValue("\(Int(m.settings.mic.highPassHz)) hertz")
                    Text("\(Int(m.settings.mic.highPassHz)) Hz").font(Brand.caption.monospacedDigit()).frame(width: 56, alignment: .trailing)
                }
                gate; compressor
                Divider()
                PluginRackView(target: .mic)
                Divider()
                DisclosureRow("Equalizer") {
                    VStack(alignment: .leading) {
                        Toggle("Enabled", isOn: Binding(get: { m.settings.mic.eq.enabled }, set: { m.settings.mic.eq.enabled = $0 }))
                        EQBandsView(profile: Binding(get: { m.settings.mic.eq }, set: { var n = $0; n.enabled = m.settings.mic.eq.enabled; m.settings.mic.eq = n }))
                    }
                }
            }
        }
        .onDisappear(perform: stopTest)
        .onChange(of: m.micPermission) { _, permission in if permission != .granted { stopTest() } }
        .onChange(of: m.settings.mic.enabled) { _, enabled in if !enabled { stopTest() } }
        .onAppear(perform: m.refreshMicPermission)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            m.refreshMicPermission()
        }
    }

    private var microphoneIsInUse: Bool {
        if case .running = m.micState { return true }
        return false
    }

    private func toggleTest() {
        if micTest != nil { stopTest(); return }
        m.beginMicTest()
        micTest = Task {
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            stopTest()
        }
    }

    private func stopTest() {
        guard let test = micTest else { return }
        micTest = nil
        test.cancel()
        m.endMicTest()
    }

    // MARK: Driver

    private var driverSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: m.micLoaded ? "checkmark.circle.fill" : (m.driverInstalled ? "arrow.triangle.2.circlepath" : "circle.dashed"))
                    .foregroundStyle(m.micLoaded ? .green : .secondary)
                Text(driverStatus).font(Brand.callout)
                Spacer()
                if !m.driverInstalled || m.micDriverNeedsUpdate || !m.micLoaded {
                    Button(installAction, action: confirmInstall).buttonStyle(.brandQuiet)
                }
                if m.driverInstalled {
                    Button("Remove driver") {
                        Shared.confirm("Remove the Whoprrr Mic driver?",
                                       message: "macOS will ask for administrator approval and briefly interrupt audio.", action: "Remove") {
                            m.uninstallDriver()
                        }
                    }.buttonStyle(.brandPlain)
                }
            }
            if m.driverInstalled,
               let version = DriverInstaller.version(at: URL(fileURLWithPath: WhopperMic.driverPath)) {
                Text("Installed driver build \(version)").font(Brand.caption).foregroundStyle(.secondary)
            }
            if let msg = m.installMessage { Text(msg).font(Brand.caption).foregroundStyle(.orange) }
        }
    }

    private var driverStatus: String {
        if let mic = m.micDevice { return "\(mic.name) is available" }
        if m.driverInstalled { return "Waiting for macOS to load Whoprrr Mic" }
        return "Install the virtual mic to send effects to other apps."
    }

    private var installAction: String {
        if !m.driverInstalled { return "Install driver" }
        if m.micDriverNeedsUpdate { return "Update driver" }
        return "Reinstall driver"
    }

    private func confirmInstall() {
        Shared.confirm("\(installAction) for Whoprrr Mic?",
                       message: "macOS will ask for administrator approval and briefly interrupt audio.", action: installAction) {
            m.installDriver()
        }
    }

    private var permissionStatus: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Allow microphone access to start processing your input.").font(Brand.caption).foregroundStyle(.secondary)
            Button("Open Microphone permission guide") { stopTest(); SetupController.shared.guideGrant(.microphone) }
                .buttonStyle(.brandQuiet)
        }
    }

    @ViewBuilder private var engineStatus: some View {
        switch m.micState {
        case .off: EmptyView()
        case .driverMissing: Text("Whoprrr Mic is not loaded.").font(Brand.caption).foregroundStyle(.orange)
        case .sourceMissing: Text("Choose a microphone to process.").font(Brand.caption).foregroundStyle(.orange)
        case .waiting: Text("The physical microphone opens when a call or recording app uses Whoprrr Mic.")
            .font(Brand.caption).foregroundStyle(.secondary)
        case .running: if m.testingMic { Text("The microphone closes when this test ends unless an app is using Whoprrr Mic.").font(Brand.caption) }
        case .failed(let w): Text(w).font(Brand.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Controls

    private func slider(_ label: String, _ v: Binding<Double>, _ r: ClosedRange<Double>, _ unit: String) -> some View {
        HStack {
            Text(label).font(Brand.callout).frame(width: 90, alignment: .leading)
            Slider(value: v, in: r, step: 0.5).accessibilityLabel(label)
                .accessibilityValue(String(format: "%+.1f %@", v.wrappedValue, unit))
            Text(String(format: "%+.1f %@", v.wrappedValue, unit)).font(Brand.caption.monospacedDigit()).frame(width: 64, alignment: .trailing)
        }
    }

    private var gate: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Noise gate", isOn: Binding(get: { m.settings.mic.gate.enabled }, set: { m.settings.mic.gate.enabled = $0 }))
            if m.settings.mic.gate.enabled {
                slider("Threshold", Binding(get: { m.settings.mic.gate.thresholdDB }, set: { m.settings.mic.gate.thresholdDB = $0 }), -80...(-20), "dB")
            }
        }
    }

    private var compressor: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Compressor", isOn: Binding(get: { m.settings.mic.compressor.enabled }, set: { m.settings.mic.compressor.enabled = $0 }))
            if m.settings.mic.compressor.enabled {
                slider("Threshold", Binding(get: { m.settings.mic.compressor.thresholdDB }, set: { m.settings.mic.compressor.thresholdDB = $0 }), -50...0, "dB")
                slider("Ratio", Binding(get: { m.settings.mic.compressor.ratio }, set: { m.settings.mic.compressor.ratio = $0 }), 1...10, ":1")
                slider("Make-up", Binding(get: { m.settings.mic.compressor.makeupDB }, set: { m.settings.mic.compressor.makeupDB = $0 }), 0...18, "dB")
            }
        }
    }
}

private struct MicMeterView: View {
    @ObservedObject var meter: MicLevelMeter

    var body: some View {
        VStack(spacing: 3) {
            bar("In", meter.levels.input)
            bar("Out", meter.levels.output)
        }
    }

    private func bar(_ label: String, _ peak: Float) -> some View {
        let db = peak > 0.00001 ? 20 * log10(Double(peak)) : -90
        let f = min(max((db + 60) / 60, 0), 1)
        return HStack(spacing: 6) {
            Text(label).font(Brand.caption2).frame(width: 22, alignment: .leading)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(.quaternary)
                    Capsule().fill(db > -3 ? Color.red : db > -12 ? Color.orange : Color.green).frame(width: g.size.width * f)
                }
            }.frame(height: 6)
            Text(db <= -89 ? "–∞" : String(format: "%.0f", db)).font(Brand.caption2.monospacedDigit()).frame(width: 28, alignment: .trailing)
        }
    }
}

struct MicrophoneInputSection: View {
    @EnvironmentObject private var m: AudioModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionLabel("Microphone input")
            SectionControls("audio.inputPin")
            Toggle("Always use this input", isOn: Binding(
                get: { m.settings.inputPin.enabled },
                set: { m.settings.inputPin.enabled = $0 }))
            Picker("Input", selection: Binding(get: { m.pinnedUID ?? "" }, set: { m.setPinned($0.isEmpty ? nil : $0) })) {
                Text("Choose an input").tag("")
                if let p = m.pinnedUID, !m.inputDevices.contains(where: { $0.uid == p }) {
                    Text("\(m.name(for: p)) (not connected)").tag(p)
                }
                ForEach(m.inputDevices) { Text($0.name).tag($0.uid) }
            }
            Text(micStatus).font(Brand.caption).foregroundStyle(micStatusColor).fixedSize(horizontal: false, vertical: true)
            Text("Keeps Bluetooth headsets and other devices from taking over the system input. Apps that choose their own microphone can still use a different input.")
                .font(Brand.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var micStatus: String {
        guard m.settings.inputPin.enabled else { return "Off. Current input: \(m.defaultInputUID.map(m.name(for:)) ?? "none")." }
        guard let s = m.pinStatus else { return "Starting…" }
        guard let pinned = m.pinnedUID else { return "Pick an input to keep." }
        if !s.preferredConnected { return "\(m.name(for: pinned)) is not connected. Using \(s.activeUID.map(m.name(for:)) ?? "none") until it is." }
        if s.backedOff { return "Another app keeps changing the input, so Whoprrr paused for a moment." }
        return "Holding \(s.activeUID.map(m.name(for:)) ?? "?")\(s.corrections > 0 ? " (restored \(s.corrections)×)" : "")."
    }
    private var micStatusColor: Color {
        guard m.settings.inputPin.enabled, let s = m.pinStatus else { return .secondary }
        return s.backedOff || !s.preferredConnected ? .orange : .green
    }
}
