import CoreAudio
import Foundation

/// Device-scoped holds are armed before Sound takes the default. Separate scoped
/// renderers play explicitly routed clients on their chosen hardware.
final class SoundPhysicalRoutes {
    private struct Hold {
        let deviceID: AudioObjectID
        let ids: Set<AudioObjectID>
        let bundleIDs: Set<String>
        let tap: MuteHold
    }

    private struct RouteKey: Hashable {
        let uid: String
        let calls: Bool
    }

    private struct Route {
        let deviceID: AudioObjectID
        let plan: MixTapPlan
        let chain: TapChain
        var settings: OutputEQSettings
    }

    private var holds: [String: Hold] = [:]
    private var routes: [RouteKey: Route] = [:]
    private var directAfter = DispatchTime.now()

    static func canUseSound(_ device: AudioDeviceInfo) -> Bool {
        SoundOutput.physical(device) && device.outputChannels == 2
            && device.transport != .airplay && device.transport != .hdmi
    }

    static func canPrearm(_ device: AudioDeviceInfo) -> Bool {
        SoundOutput.physical(device) && device.transport != .bluetooth && device.transport != .airplay
    }

    func arm(devices: [AudioDeviceInfo], mix: MixSettings, apps: [MixApp]) -> Set<String> {
        guard #available(macOS 14.2, *) else { return [] }
        let reduced = apps.filter { mix.apps[$0.id] != nil }
        let ids = Set(reduced.flatMap(\.processIDs))
        var bundles = Set<String>()
        if #available(macOS 26.0, *) {
            bundles = Set(mix.apps.keys).union(reduced.flatMap(\.soundClients).map(\.bundleID))
            if !bundles.isEmpty {
                bundles.formUnion(["com.apple.WebKit.GPU", "com.apple.WebKit.WebContent", "com.apple.WebKit.Networking"])
            }
        }
        let candidates = devices.filter(Self.canPrearm)
        let keep = Set(candidates.map(\.uid))
        holds = holds.filter { keep.contains($0.key) }
        if ids.isEmpty && bundles.isEmpty {
            holds.removeAll()
            return keep
        }
        var ready = Set<String>()
        for device in candidates {
            if let old = holds[device.uid], old.deviceID == device.objectID,
               old.ids == ids, old.bundleIDs == bundles {
                ready.insert(device.uid)
                continue
            }
            do {
                let tap = try MuteHold(processes: ids.sorted(), deviceUID: device.uid,
                                       timeout: .milliseconds(200), bundleIDs: bundles.sorted())
                guard tap.confirmed else { throw TapChain.BuildError.noRender }
                holds[device.uid] = Hold(deviceID: device.objectID, ids: ids, bundleIDs: bundles, tap: tap)
                MixerTrace.logger.notice("sound route hold ready output=\(device.name, privacy: .public) clients=\(ids.count)")
                ready.insert(device.uid)
            } catch {
                MixerTrace.logger.error("sound route hold failed output=\(device.name, privacy: .public) error=\(String(describing: error), privacy: .public)")
            }
        }
        return ready
    }

    func pauseDirectRoutes() {
        for route in routes.values {
            route.chain.suspend()
            route.chain.stop(reason: "Sound output moving")
        }
        routes.removeAll()
        directAfter = .now() + .milliseconds(300)
    }

    func updateDirectRoutes(devices: [AudioDeviceInfo], sound: AudioObjectID, settings: OutputEQSettings,
                            mix: MixSettings, apps: [MixApp], calls: Set<AudioObjectID>) -> Set<String> {
        guard DispatchTime.now() >= directAfter, #available(macOS 14.2, *) else { return [] }
        let outputScope = kAudioObjectPropertyScopeOutput
        let deviceByID = Dictionary(devices.map { ($0.objectID, $0) }, uniquingKeysWith: { first, _ in first })
        var direct: [RouteKey: [String: Set<AudioObjectID>]] = [:]
        var unsupported = Set<String>()
        for app in apps where app.hasPlayedAudio || mix.apps[app.id] != nil {
            for pid in app.processIDs {
                let outputs = HAL.objectIDs(pid, kAudioProcessPropertyDevices, scope: outputScope)
                // A process on two devices may be migrating. Keep the physical hold through the overlap.
                guard !outputs.contains(sound) else { continue }
                for id in outputs {
                    guard let device = deviceByID[id], SoundOutput.physical(device) else { continue }
                    let rate = HAL.get(id, kAudioDevicePropertyNominalSampleRate, Double(0)) ?? 0
                    guard rate.isFinite, rate > 0, !device.isHandsFree(at: rate) else {
                        if mix.apps[app.id] != nil { unsupported.insert(app.id) }
                        continue
                    }
                    let key = RouteKey(uid: device.uid, calls: calls.contains(pid))
                    direct[key, default: [:]][app.id, default: []].insert(pid)
                }
            }
        }
        let plans = direct.mapValues { groups in
            MixTapPlan(apps: groups.keys.sorted().compactMap { id in
                groups[id].map { MixTapPlan.App(id: id, processes: $0.sorted()) }
            })
        }
        // Close every stale connection before starting one. A newly classified call
        // must leave its processed tap before the separate call renderer can play it.
        for key in Array(routes.keys) where routes[key]?.plan != plans[key] {
            routes.removeValue(forKey: key)?.chain.stop(reason: "direct Sound clients moved")
        }
        var failed = unsupported
        for (key, plan) in plans.sorted(by: { ($0.key.uid, $0.key.calls ? 0 : 1) < ($1.key.uid, $1.key.calls ? 0 : 1) }) {
            guard let device = devices.first(where: { $0.uid == key.uid }),
                  let rate = HAL.get(device.objectID, kAudioDevicePropertyNominalSampleRate, Double(0)),
                  rate.isFinite, rate > 0, !device.isHandsFree(at: rate) else { continue }
            if var current = routes[key], current.deviceID == device.objectID, current.plan == plan,
               current.chain.sampleRate == rate, !current.chain.layoutFailed {
                current.chain.updateGains(mix)
                if !key.calls {
                    if settings.profile(for: key.uid) != current.settings.profile(for: key.uid) {
                        current.chain.processor.update(settings.profile(for: key.uid))
                    }
                    if settings.dynamics != current.settings.dynamics { current.chain.dynamics.update(settings.dynamics) }
                    if settings.plugins != current.settings.plugins {
                        current.chain.rack.apply(slots: settings.plugins, sampleRate: rate)
                    }
                }
                current.settings = settings
                routes[key] = current
                failed.formUnion(current.chain.failedApps)
                continue
            }
            routes.removeValue(forKey: key)?.chain.stop(reason: "direct Sound clients changed")
            do {
                let trace = MixerTrace(device: device.name, rate: rate, mix: mix)
                let chain = try TapChain(deviceUID: device.uid, sampleRate: rate, muted: true, renders: true,
                                         profile: settings.profile(for: device.uid), dynamics: settings.dynamics,
                                         mix: mix, plan: plan, trace: trace, reason: "direct Sound clients", gapStart: nil,
                                         onlyPlannedApps: true, bypassesEffects: key.calls, canOpen: {
                    HAL.get(device.objectID, kAudioDevicePropertyNominalSampleRate, Double(0)) == rate
                })
                if !key.calls { chain.rack.apply(slots: settings.plugins, sampleRate: rate) }
                try chain.start {
                    HAL.get(device.objectID, kAudioDevicePropertyNominalSampleRate, Double(0)) == rate
                }
                routes[key] = Route(deviceID: device.objectID, plan: plan, chain: chain, settings: settings)
                failed.formUnion(chain.failedApps)
                MixerTrace.logger.notice("sound route direct output=\(device.name, privacy: .public) call_lane=\(key.calls) apps=\(plan.apps.count)")
            } catch {
                failed.formUnion(plan.apps.map(\.id))
                MixerTrace.logger.error("sound route direct failed output=\(device.name, privacy: .public) error=\(String(describing: error), privacy: .public)")
            }
        }
        return failed
    }

    var hasHolds: Bool { !holds.isEmpty }

    func releaseHolds() { holds.removeAll() }
}
