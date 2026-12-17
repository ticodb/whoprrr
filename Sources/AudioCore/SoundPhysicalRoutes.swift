import CoreAudio
import Foundation

protocol SoundTransitionMute: AnyObject {
    var processes: Set<AudioObjectID> { get }
    var confirmed: Bool { get }
    func updateProcesses(_ processes: Set<AudioObjectID>) -> Bool
    func arm(timeout: DispatchTimeInterval) throws
}

/// Device-scoped holds are armed before Sound takes the default. Separate scoped
/// renderers play explicitly routed clients on their chosen hardware.
final class SoundPhysicalRoutes {
    private struct Hold {
        let deviceID: AudioObjectID
        let bundleIDs: Set<String>
        let tap: MuteHold
    }

    private struct Transition {
        let deviceID: AudioObjectID
        let bundleIDs: Set<String>
        let tap: any SoundTransitionMute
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
        let bluetooth: Bool
    }

    private var holds: [String: Hold] = [:]
    private var preparedTransition: Transition?
    private var activeTransition: Transition?
    private var transitionError: String?
    private var routes: [RouteKey: Route] = [:]
    private var directAfter = DispatchTime.now()
    private var bluetoothAfter = DispatchTime.now()
    private var deviceIDs: Set<AudioObjectID>?
    private var arrivals: [AudioObjectID: DispatchTime] = [:]
    private var coveredAt: [String: DispatchTime] = [:]
    private var bluetoothDevices = Set<AudioObjectID>()
    private let listenerQueue: DispatchQueue
    var onBluetoothChange: (() -> Void)?
    private lazy var bluetoothListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        self?.onBluetoothChange?()
    }

    typealias TransitionBuilder = (Set<AudioObjectID>, String, Set<String>) throws -> any SoundTransitionMute
    private let transitionClock: () -> AudioDeviceInfo?
    private let makeTransition: TransitionBuilder

    init(queue: DispatchQueue, transitionClock: @escaping () -> AudioDeviceInfo? = SoundPhysicalRoutes.physicalClock,
         makeTransition: @escaping TransitionBuilder = SoundPhysicalRoutes.makeTransition) {
        listenerQueue = queue
        self.transitionClock = transitionClock
        self.makeTransition = makeTransition
    }

    private static func physicalClock() -> AudioDeviceInfo? {
        let devices = HAL.allDevices().filter(canPrearm)
        return devices.first { $0.transport == .builtIn } ?? devices.first
    }

    private static func makeTransition(_ processes: Set<AudioObjectID>, _ clockUID: String,
                                       _ bundles: Set<String>) throws -> any SoundTransitionMute {
        guard #available(macOS 14.2, *) else { throw TapChain.BuildError.unsupportedOS }
        return try MuteHold(processes: processes.sorted(), deviceUID: clockUID,
                            bundleIDs: bundles.sorted(), processWide: true)
    }

    static func canUseSound(_ device: AudioDeviceInfo) -> Bool {
        SoundOutput.physical(device) && device.outputChannels == 2
            && device.transport != .airplay && device.transport != .hdmi && device.transport != .displayPort
    }

    static func canPrearm(_ device: AudioDeviceInfo) -> Bool {
        SoundOutput.physical(device) && device.transport != .bluetooth && device.transport != .airplay
    }

    func arm(devices: [AudioDeviceInfo], target: AudioDeviceInfo, moving: Bool, mix: MixSettings,
             apps: [MixApp], processes: Set<AudioObjectID>, excluding calls: Set<AudioObjectID>,
             keeping previousUID: String?) throws {
        guard #available(macOS 14.2, *) else { throw TapChain.BuildError.unsupportedOS }
        let now = DispatchTime.now()
        let present = Set(devices.map(\.objectID))
        if let deviceIDs {
            for id in present.subtracting(deviceIDs) { arrivals[id] = now + .seconds(3) }
        }
        deviceIDs = present
        arrivals = arrivals.filter { present.contains($0.key) && now < $0.value }
        let routed = Set(processes.flatMap {
            HAL.objectIDs($0, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput)
        })
        let candidates = devices.filter { device in
            Self.canPrearm(device) && (device.uid == target.uid || device.uid == previousUID || routed.contains(device.objectID)
                || arrivals[device.objectID] != nil)
        }
        if moving { coveredAt[target.uid] = nil }
        let keep = Set(candidates.map(\.uid))
        holds = holds.filter { keep.contains($0.key) }
        let (ids, bundles) = holdClients(mix: mix, apps: apps, excluding: calls)
        var targetError: Error?
        for device in candidates {
            if device.uid != target.uid, device.uid != previousUID,
               let covered = coveredAt[device.uid], now >= covered + .seconds(3) {
                holds[device.uid] = nil
            } else {
                do { try armHold(on: device, ids: ids, bundles: bundles) }
                catch { if device.uid == target.uid { targetError = error } }
            }
        }
        if let targetError { throw SoundSession.Problem.protection(targetError) }
    }

    var transitionProcesses: Set<AudioObjectID> { activeTransition?.tap.processes ?? [] }

    /// Prepare the tap and IO proc while Sound is playing. When replacing an
    /// active hold, leave it running until the new membership is confirmed.
    func transitionHold(mix: MixSettings, apps: [MixApp], unresolved: Set<AudioObjectID>,
                        excluding calls: Set<AudioObjectID>, arm: Bool) -> SoundHandBack.Hold {
        let (reduced, savedBundles) = holdClients(mix: mix, apps: apps, excluding: calls)
        let ids = reduced.union(unresolved)
        if ids.isEmpty, savedBundles.isEmpty, !mix.apps.isEmpty, !arm {
            // On older systems the only membership can be a process ID. Keep
            // its aggregate available while all adjusted apps are between clients.
            if let preparedTransition, preparedTransition.bundleIDs.isEmpty {
                _ = preparedTransition.tap.updateProcesses([])
            }
            return .pending
        }
        let bundles = savedBundles.subtracting(apps.filter { !calls.isDisjoint(with: $0.processIDs) }.map(\.id))
        guard !ids.isEmpty || !bundles.isEmpty else {
            releaseTransitionHold()
            return .notNeeded
        }
        guard #available(macOS 14.2, *) else { return .pending }
        do {
            // A Sound-clocked aggregate registers another client on the virtual
            // driver. Keep the hold independent of its IO and sample-rate changes.
            guard let clock = transitionClock() else { throw TapChain.BuildError.deviceUnavailable }
            if let activeTransition, activeTransition.deviceID == clock.objectID,
               activeTransition.bundleIDs == bundles {
                guard activeTransition.tap.updateProcesses(ids) else { throw TapChain.BuildError.mixLayout }
                return .transition
            }
            if preparedTransition?.deviceID != clock.objectID || preparedTransition?.bundleIDs != bundles {
                let tap = try makeTransition(ids, clock.uid, bundles)
                preparedTransition = Transition(deviceID: clock.objectID, bundleIDs: bundles, tap: tap)
            }
            guard let preparedTransition else { return .pending }
            // Helpers can join, leave or briefly lose attribution without changing
            // which apps have saved levels. Update the existing tap membership.
            guard preparedTransition.tap.updateProcesses(ids) else { throw TapChain.BuildError.mixLayout }
            guard arm else { return .pending }
            try preparedTransition.tap.arm(timeout: .milliseconds(200))
            guard preparedTransition.tap.confirmed else {
                // AudioDeviceStart succeeded. A process-wide tap can still be
                // waiting for its first buffer, especially before app audio starts.
                // Keep the prepared IOProc so the next arm checks the same signal.
                let message = "waiting for tap audio"
                if transitionError != message {
                    MixerTrace.logger.notice("sound route transition hold pending clock=\(clock.name, privacy: .public) clients=\(ids.count) reason=first tap buffer")
                    transitionError = message
                }
                return .pending
            }
            activeTransition = preparedTransition
            self.preparedTransition = nil
            transitionError = nil
            MixerTrace.logger.notice("sound route transition hold ready clock=\(clock.name, privacy: .public) clients=\(ids.count)")
            return .transition
        } catch {
            let message = String(describing: error)
            if message != transitionError {
                MixerTrace.logger.error("sound route transition hold could not arm: \(message, privacy: .public)")
                transitionError = message
            }
            return .pending
        }
    }

    func releaseTransitionHold() {
        activeTransition = nil
        preparedTransition = nil
        transitionError = nil
    }

    private func holdClients(mix: MixSettings, apps: [MixApp],
                             excluding calls: Set<AudioObjectID>) -> (Set<AudioObjectID>, Set<String>) {
        let reduced = apps.filter { mix.apps[$0.id] != nil }
        let ids = Set(reduced.flatMap(\.processIDs)).subtracting(calls)
        var bundles = Set<String>()
        if #available(macOS 26.0, *) {
            // Shared WebKit helpers can belong to unrelated apps. Their process IDs,
            // when attributed above, keep the hold scoped to the adjusted app.
            bundles = Set(mix.apps.keys.filter { !$0.hasPrefix("com.apple.WebKit.") })
        }
        return (ids, bundles)
    }

    private func armHold(on device: AudioDeviceInfo, ids: Set<AudioObjectID>,
                         bundles: Set<String>) throws {
        if ids.isEmpty && bundles.isEmpty {
            holds[device.uid] = nil
            return
        }
        if let old = holds[device.uid], old.deviceID == device.objectID, old.bundleIDs == bundles {
            guard old.tap.updateProcesses(ids) else { throw TapChain.BuildError.mixLayout }
            return
        }
        guard #available(macOS 14.2, *) else { throw TapChain.BuildError.unsupportedOS }
        do {
            let tap = try MuteHold(processes: ids.sorted(), deviceUID: device.uid,
                                   timeout: .milliseconds(200), bundleIDs: bundles.sorted())
            guard tap.confirmed else { throw TapChain.BuildError.noRender }
            holds[device.uid] = Hold(deviceID: device.objectID, bundleIDs: bundles, tap: tap)
            MixerTrace.logger.notice("sound route hold ready output=\(device.name, privacy: .public) clients=\(ids.count)")
        } catch {
            MixerTrace.logger.error("sound route hold failed output=\(device.name, privacy: .public) error=\(String(describing: error), privacy: .public)")
            throw error
        }
    }

    func releaseCovered(on covered: Set<String>, keeping protectedUID: String? = nil) {
        let now = DispatchTime.now()
        coveredAt = coveredAt.filter { covered.contains($0.key) && $0.key != protectedUID }
        for uid in holds.keys where uid != protectedUID && covered.contains(uid) && coveredAt[uid] == nil { coveredAt[uid] = now }
        holds = holds.filter { uid, _ in
            coveredAt[uid].map { now < $0 + .seconds(3) } ?? true
        }
    }

    func pauseBluetoothRoutes() {
        for key in Array(routes.keys) where routes[key]?.bluetooth == true {
            routes.removeValue(forKey: key)?.chain.stop(reason: "Bluetooth output changed")
        }
        bluetoothAfter = .now() + .milliseconds(500)
    }

    private func observeBluetooth(_ devices: Set<AudioObjectID>) -> Set<AudioObjectID> {
        var rate = HAL.address(kAudioDevicePropertyNominalSampleRate)
        var streams = HAL.address(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput)
        for id in bluetoothDevices.subtracting(devices) {
            AudioObjectRemovePropertyListenerBlock(id, &rate, listenerQueue, bluetoothListener)
            AudioObjectRemovePropertyListenerBlock(id, &streams, listenerQueue, bluetoothListener)
            bluetoothDevices.remove(id)
        }
        for id in devices.subtracting(bluetoothDevices) {
            guard AudioObjectAddPropertyListenerBlock(id, &rate, listenerQueue, bluetoothListener) == noErr else { continue }
            guard AudioObjectAddPropertyListenerBlock(id, &streams, listenerQueue, bluetoothListener) == noErr else {
                AudioObjectRemovePropertyListenerBlock(id, &rate, listenerQueue, bluetoothListener)
                continue
            }
            bluetoothDevices.insert(id)
        }
        return bluetoothDevices
    }

    func pauseDirectRoutes() {
        for route in routes.values {
            route.chain.suspend()
            route.chain.stop(reason: "Sound output moving")
        }
        routes.removeAll()
        _ = observeBluetooth([])
        directAfter = .now() + .milliseconds(300)
    }

    func updateDirectRoutes(devices: [AudioDeviceInfo], sound: AudioObjectID, settings: OutputEQSettings,
                            mix: MixSettings, apps: [MixApp], calls: Set<AudioObjectID>) -> Set<String> {
        guard DispatchTime.now() >= directAfter, #available(macOS 14.2, *) else { return [] }
        let outputScope = kAudioObjectPropertyScopeOutput
        let deviceByID = Dictionary(devices.map { ($0.objectID, $0) }, uniquingKeysWith: { first, _ in first })
        var bluetoothCandidates = Set<AudioObjectID>()
        var direct: [RouteKey: [String: Set<AudioObjectID>]] = [:]
        var unsupported = Set<String>()
        for app in apps where app.hasPlayedAudio || mix.apps[app.id] != nil {
            for pid in app.processIDs {
                let outputs = HAL.objectIDs(pid, kAudioProcessPropertyDevices, scope: outputScope)
                // A process on two devices may be migrating. Keep the physical hold through the overlap.
                guard !outputs.contains(sound) else { continue }
                for id in outputs {
                    guard let device = deviceByID[id], SoundOutput.physical(device) else { continue }
                    if device.transport == .bluetooth {
                        bluetoothCandidates.insert(id)
                        if !calls.isEmpty || DispatchTime.now() < bluetoothAfter {
                            if mix.apps[app.id] != nil { unsupported.insert(app.id) }
                            continue
                        }
                    }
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
        let observedBluetooth = observeBluetooth(bluetoothCandidates)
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
            if device.transport == .bluetooth, !observedBluetooth.contains(device.objectID) {
                routes.removeValue(forKey: key)?.chain.stop(reason: "Bluetooth output monitoring unavailable")
                failed.formUnion(plan.apps.map(\.id))
                continue
            }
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
                routes[key] = Route(deviceID: device.objectID, plan: plan, chain: chain, settings: settings,
                                    bluetooth: device.transport == .bluetooth)
                failed.formUnion(chain.failedApps)
                MixerTrace.logger.notice("sound route direct output=\(device.name, privacy: .public) call_lane=\(key.calls) apps=\(plan.apps.count)")
            } catch {
                failed.formUnion(plan.apps.map(\.id))
                MixerTrace.logger.error("sound route direct failed output=\(device.name, privacy: .public) error=\(String(describing: error), privacy: .public)")
            }
        }
        return failed
    }

    var coveredDirectOutputs: Set<String> {
        let byOutput = Dictionary(grouping: routes, by: { $0.key.uid })
        return Set(byOutput.compactMap { uid, entries in
            entries.allSatisfy { _, route in
                route.chain.renderedAt != 0 && !route.chain.layoutFailed && route.chain.failedApps.isEmpty
            } ? uid : nil
        })
    }

    var hasHolds: Bool { !holds.isEmpty }

    func keepHandBackHold(on uid: String) {
        holds = holds.filter { $0.key == uid }
        coveredAt.removeAll()
    }

    func releaseHolds() {
        holds.removeAll()
        coveredAt.removeAll()
        arrivals.removeAll()
        deviceIDs = nil
    }
}
