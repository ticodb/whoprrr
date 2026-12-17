import SwiftUI
import AudioCore

struct MixerSection: View {
    @EnvironmentObject private var model: AudioModel

    private struct Row: Identifiable {
        let id: String
        let name: String
        let app: MixApp?

        var status: String {
            guard let app else { return "Not running" }
            return app.isPlaying ? "Playing" : "Running"
        }
    }

    private var rows: [Row] {
        let apps = Dictionary(model.mixApps.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let adjusted = model.settings.mix.apps
        let ids = Set(adjusted.keys).union(model.mixApps.filter {
            $0.hasPlayedAudio
        }.map(\.id))
        return ids.map { id in
            Row(id: id, name: apps[id]?.name ?? adjusted[id].flatMap { $0.name.isEmpty ? nil : $0.name } ?? "An app that isn’t running", app: apps[id])
        }.sorted {
            if ($0.app == nil) != ($1.app == nil) { return $0.app != nil }
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            PlaybackReadout()
            MacVolumeControl()
            SectionLabel("App levels")
            SectionControls("audio.mix")
            content
            if model.mixSaveFailed {
                HStack(alignment: .firstTextBaseline) {
                    Text("Audio settings couldn’t be saved.").foregroundStyle(.orange)
                    Button("Retry save") { model.flushMixerSettings() }.buttonStyle(.brandQuiet)
                }.font(Brand.caption)
            }
        }
    }

    private var captureIsActive: Bool {
        model.appLevelsAreActive
    }

    @ViewBuilder private var content: some View {
        if !model.settings.eq.enabled {
            message("Equalizer is off. Changes here are saved for the next time it runs.")
        } else if case .handsFree(let muted) = model.eqState {
            message(muted
                    ? "Bluetooth is in call mode. Apps you turned down stay muted until stereo returns."
                    : "Bluetooth is in call mode. Whoprrr couldn’t mute every app you turned down.")
        } else if case .running = model.eqState, !captureIsActive {
            message("Waiting for an audio signal. Saved levels are applied when capture is verified.")
        } else if !captureIsActive {
            message("Capture is unavailable. Apps may play at their macOS levels. Your mixer settings are kept.")
        }
        if let app = model.callBypassApps.first {
            if model.settings.useSoundByDefault, case .running = model.soundState {
                message(model.callBypassApps.count == 1
                        ? "\(app) plays without effects while it uses the mic."
                        : "Apps using the mic play without effects.")
            } else {
                message(model.callBypassApps.count == 1
                        ? "\(app) plays directly while it uses the mic."
                        : "Apps using the mic play directly.")
            }
        }
        let channels = rows
        let running = channels.filter { $0.app != nil }
        let offline = channels.filter { $0.app == nil }
        if channels.isEmpty, captureIsActive {
            message("Apps appear here after they play sound.")
        }
        if !running.isEmpty { channelList(running) }
        if !offline.isEmpty {
            DisclosureRow("Saved apps not running") { channelList(offline) }
        }
    }

    private func channelList(_ rows: [Row]) -> some View {
        BrandCard {
            VStack(spacing: 0) {
                ForEach(rows) { row in
                    if row.id != rows.first?.id { Divider() }
                    channel(row)
                }
            }
        }
    }

    private func message(_ text: String) -> some View {
        BrandCard { Text(text).font(Brand.caption).foregroundStyle(.secondary) }
    }

    private func channel(_ row: Row) -> some View {
        let adjusted = model.settings.mix.apps[row.id]
        let muted = adjusted?.muted ?? false
        let volume = Binding<Double>(
            get: { model.settings.mix.apps[row.id]?.volume ?? 1 },
            set: { value in
                model.settings.mix.set(row.id, volume: value, muted: model.settings.mix.apps[row.id]?.muted ?? false, name: row.name)
            })
        let percent = "\(Int((volume.wrappedValue * 100).rounded()))%"
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                icon(row).opacity(row.app == nil ? 0.55 : 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.name).font(Brand.caption.weight(.semibold))
                        .foregroundStyle(row.app == nil || muted ? .secondary : .primary).lineLimit(1)
                        .help(row.name)
                    Text(row.app != nil && !captureIsActive ? "Saved level" : row.status).font(Brand.caption2).foregroundStyle(.secondary)
                }.frame(minWidth: 104, idealWidth: 144, maxWidth: 144, alignment: .leading)

                BrandSlider(value: volume, range: 0...1, step: 0.01, label: "\(row.name) volume",
                            valueDescription: muted ? "\(percent), muted" : percent,
                            tint: muted || row.app == nil ? .secondary : Brand.violetBright)
                Text(muted ? "Muted" : percent)
                    .font(Brand.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 43, alignment: .trailing)
                    .accessibilityHidden(true)
                Button {
                    model.settings.mix.set(row.id, volume: volume.wrappedValue,
                                           muted: !(model.settings.mix.apps[row.id]?.muted ?? false), name: row.name)
                } label: {
                    Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2")
                        .frame(width: 26, height: 26)
                        .background(muted ? Color.primary.opacity(0.10) : .clear, in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(muted ? "Unmute \(row.name)" : "Mute \(row.name)")
                .help(muted ? "Unmute \(row.name)" : "Mute \(row.name)")
                ZStack {
                    Color.clear.frame(width: 22, height: 26).accessibilityHidden(true)
                    if adjusted != nil {
                        Menu {
                            Button("Reset") { model.settings.mix.reset(row.id) }
                                .accessibilityLabel("Reset \(row.name) volume")
                        } label: {
                            Image(systemName: "gearshape").frame(width: 22)
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .accessibilityLabel("\(row.name) options")
                        .help("\(row.name) options")
                    }
                }.frame(width: 22)
            }
            if model.mixFailures.contains(row.id), adjusted != nil {
                Text("Saved level could not be applied. This app may play at its macOS volume.")
                    .font(Brand.caption2).foregroundStyle(.secondary).padding(.leading, 36)
            }
        }.padding(.vertical, 5)
    }

    private func icon(_ row: Row) -> some View {
        let url = row.app?.bundleURL ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: row.id)
        return Group {
            if let url {
                Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().scaledToFit()
            } else {
                Image(systemName: "app")
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
            }
        }.frame(width: 26, height: 26).accessibilityHidden(true)
    }
}
