import CoreAudio
import Foundation
import CMixerDSP
import os

struct MixerTrace {
    static let logger = Logger(subsystem: "gg.tico.whoprrr", category: "audio")
    let device: String
    let rate: Double
    let adjusted: String

    init(device: String, rate: Double, mix: MixSettings) {
        self.device = device
        self.rate = rate
        adjusted = mix.apps.keys.sorted().map { "\($0)=\(mix.apps[$0]?.gain ?? 1)" }.joined(separator: ",")
    }

    func log(_ event: String, reason: String, kind: String, gapStart: UInt64?, at time: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        let gap = gapStart.map { Double(time >= $0 ? time - $0 : 0) / 1_000_000 } ?? 0
        Self.logger.notice("\(event, privacy: .public) reason=\(reason, privacy: .public) output=\(device, privacy: .public) rate=\(rate, privacy: .public) tap=\(kind, privacy: .public) adjusted=\(adjusted, privacy: .public) gap_ms=\(gap, privacy: .public)")
    }
}

/// A private HAL tap. Its lifetime also bounds any unconditional mute.
final class ProcessTap {
    let objectID: AudioObjectID
    let uid: String
    private let described: AnyObject

    @available(macOS 14.2, *)
    init(_ description: CATapDescription, name: String, behavior: CATapMuteBehavior) throws {
        description.name = name
        description.isPrivate = true
        description.muteBehavior = behavior
        var id = AudioObjectID(0)
        let status = AudioHardwareCreateProcessTap(description, &id)
        guard status == noErr, id != 0 else { throw TapChain.BuildError.tap(status) }
        objectID = id
        uid = HAL.string(id, kAudioTapPropertyUID) ?? description.uuid.uuidString
        described = description
    }

    /// Changes which processes a running tap captures (or, for an exclusion tap, leaves out). The tap keeps
    /// running and keeps its mute behaviour.
    @available(macOS 14.2, *)
    func setProcesses(_ processes: [AudioObjectID]) -> Bool {
        guard let description = described as? CATapDescription else { return false }
        let previous = description.processes
        description.processes = processes
        var address = HAL.address(kAudioTapPropertyDescription)
        var value = Unmanaged.passUnretained(description)
        let status = AudioObjectSetPropertyData(objectID, &address, 0, nil, UInt32(MemoryLayout.size(ofValue: value)), &value)
        if status != noErr { description.processes = previous }
        return status == noErr
    }

    var planar: Bool? {
        guard let format = HAL.get(objectID, kAudioTapPropertyFormat, AudioStreamBasicDescription()),
              format.mFormatID == kAudioFormatLinearPCM, format.mChannelsPerFrame == 2,
              format.mBitsPerChannel == 32, format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0 else { return nil }
        let planar = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        return format.mBytesPerFrame == (planar ? 4 : 8) ? planar : nil
    }

    deinit {
        if #available(macOS 14.2, *) {
            let status = AudioHardwareDestroyProcessTap(objectID)
            if status != noErr {
                MixerTrace.logger.error("tap destruction failed status=\(status, privacy: .public)")
            }
        }
    }
}

/// A mute that is in force for as long as this object lives.
///
/// Core Audio applies a tap's mute only once a client has read the tap: a `.muted` tap on its own leaves the app
/// playing at its own volume. So a hold carries a private aggregate whose IO proc reads the tap, writes silence and
/// keeps nothing, and is not handed out until that proc has run (or the wait gives up).
final class MuteHold {
    private let tap: ProcessTap
    private var aggregateID = AudioObjectID(0)
    private var procID: AudioDeviceIOProcID?
    /// False when no IO cycle arrived in time, so the mute may not be in force yet.
    private(set) var confirmed = false

    @available(macOS 14.2, *)
    init(processes: [AudioObjectID], deviceUID: String, timeout: DispatchTimeInterval = .milliseconds(500)) throws {
        let description = CATapDescription(processes: processes, deviceUID: deviceUID, stream: 0)
        tap = try ProcessTap(description, name: "Whoprrr mixer transition", behavior: .muted)
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Whoprrr hold",
            kAudioAggregateDeviceUIDKey: "gg.tico.whopper.eq.hold.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceMainSubDeviceKey: deviceUID,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: deviceUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tap.uid, kAudioSubTapDriftCompensationKey: true]],
        ]
        var status = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID)
        guard status == noErr, aggregateID != 0 else { throw TapChain.BuildError.aggregate(status) }
        let firstCycle = DispatchSemaphore(value: 0)
        var signalled = false // IO thread only
        status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, nil) { _, _, _, output, _ in
            for buffer in UnsafeMutableAudioBufferListPointer(output) {
                if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
            }
            if !signalled { signalled = true; firstCycle.signal() }
        }
        guard status == noErr, let procID else { throw TapChain.BuildError.start(status) }
        status = AudioDeviceStart(aggregateID, procID)
        guard status == noErr else { throw TapChain.BuildError.start(status) }
        confirmed = firstCycle.wait(timeout: .now() + timeout) == .success
    }

    deinit {
        // The aggregate goes first; the tap, and with it the mute, is released after this body.
        if let procID {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
        }
        if aggregateID != 0 { AudioHardwareDestroyAggregateDevice(aggregateID) }
    }
}

/// Owns the private taps and their single aggregate device. All HAL calls belong on the control thread.
final class TapRouting {
    private var taps: [ProcessTap] = []
    private(set) var aggregateID: AudioObjectID = 0
    private(set) var appIDs: [String] = []
    private var appProcesses: [[AudioObjectID]] = []
    private var ownProcesses: [AudioObjectID] = []
    private(set) var failedApps: Set<String> = []
    private(set) var streams: [WhoprrrTapStream] = []
    private(set) var inputBufferCount: UInt32 = 0
    private(set) var kind = "this output only"
    private let trace: MixerTrace
    private let gapStart: UInt64?
    private var closed = false

    @available(macOS 14.2, *)
    init(deviceUID: String, muted: Bool, plan: MixTapPlan, mix: MixSettings,
         trace: MixerTrace, reason: String, gapStart: UInt64?) throws {
        self.trace = trace
        self.gapStart = gapStart
        let behavior: CATapMuteBehavior = muted ? .mutedWhenTapped : .unmuted
        // Build both tap kinds with the same scope. An app with a failed adjusted
        // tap stays out of the shared stream unless the shared gain is safe for it.
        let own = Self.ownProcess()
        func makeTaps(scoped: Bool) throws -> (ProcessTap, [(ProcessTap, Bool)], [String], Set<String>) {
            let resolved = plan.resolve(own: own) { app -> (ProcessTap, Bool)? in
                let description = scoped
                    ? CATapDescription(processes: app.processes, deviceUID: deviceUID, stream: 0)
                    : CATapDescription(stereoMixdownOfProcesses: app.processes)
                guard let tap = try? ProcessTap(description, name: "Whoprrr app tap", behavior: behavior),
                      let planar = tap.planar else { return nil }
                return (tap, planar)
            }
            guard resolved.failed.isDisjoint(with: mix.apps.keys) else { throw TapChain.BuildError.mixLayout }
            let global: ProcessTap
            if scoped {
                let description = CATapDescription(excludingProcesses: resolved.exclusions, deviceUID: deviceUID, stream: 0)
                guard let tap = try? ProcessTap(description, name: "Whoprrr EQ tap", behavior: behavior),
                      tap.planar != nil else { throw TapChain.BuildError.outputFormat }
                global = tap
            } else {
                let description = CATapDescription(stereoGlobalTapButExcludeProcesses: resolved.exclusions)
                global = try ProcessTap(description, name: "Whoprrr EQ tap", behavior: behavior)
            }
            return (global, resolved.taps, resolved.ids, resolved.failed)
        }
        do {
            let global: ProcessTap
            let individual: [(ProcessTap, Bool)]
            do {
                (global, individual, appIDs, failedApps) = try makeTaps(scoped: true)
            } catch TapChain.BuildError.outputFormat where mix.apps.isEmpty {
                kind = "all outputs"
                (global, individual, appIDs, failedApps) = try makeTaps(scoped: false)
            }
            taps = [global] + individual.map { $0.0 }
            ownProcesses = own
            appProcesses = appIDs.map { id in plan.apps.first { $0.id == id }?.processes ?? [] }

            let uids = taps.map(\.uid)
            let aggregate: [String: Any] = [
                kAudioAggregateDeviceNameKey: "Whoprrr EQ",
                kAudioAggregateDeviceUIDKey: "gg.tico.whopper.eq.\(UUID().uuidString)",
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceMainSubDeviceKey: deviceUID,
                kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: deviceUID]],
                kAudioAggregateDeviceTapListKey: uids.map { [kAudioSubTapUIDKey: $0, kAudioSubTapDriftCompensationKey: true] },
                kAudioAggregateDeviceTapAutoStartKey: true,
            ]
            var id = AudioObjectID(0)
            let status = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &id)
            guard status == noErr, id != 0 else { throw TapChain.BuildError.aggregate(status) }
            aggregateID = id

            guard let planar = global.planar, HAL.aggregateTapUIDs(id) == uids,
                  let physical = HAL.device(uid: deviceUID),
                  let aggregateBuffers = HAL.inputBufferChannels(id) else { throw TapChain.BuildError.mixLayout }
            let gains = [Float(1)] + appIDs.map { mix.apps[$0]?.gain ?? 1 }
            var expected = HAL.inputBufferChannels(physical.objectID) ?? []
            // Tap buffers follow hardware inputs in tap-list order. Check here and again in the IO callback.
            for (planar, gain) in zip([planar] + individual.map { $0.1 }, gains) {
                streams.append(WhoprrrTapStream(firstBuffer: UInt32(expected.count), planar: planar, gain: gain))
                expected.append(contentsOf: planar ? [1, 1] : [2])
            }
            guard expected == aggregateBuffers else { throw TapChain.BuildError.mixLayout }
            inputBufferCount = UInt32(expected.count)
            trace.log("build", reason: reason, kind: kind, gapStart: gapStart)
        } catch {
            trace.log("build failed", reason: "\(reason): \(error)", kind: kind, gapStart: gapStart)
            close(reason: "build failed", trace: trace, gapStart: gapStart)
            throw error
        }
    }

    /// Whether `plan` names exactly the apps that already have a tap here, so only their process lists differ.
    func canRetarget(_ plan: MixTapPlan) -> Bool {
        kind == "this output only" && failedApps.isEmpty && plan.apps.map(\.id) == appIDs
    }

    /// Whether any process in `plan` is one its app's tap does not capture yet.
    func gains(_ plan: MixTapPlan) -> Bool {
        zip(plan.apps, appProcesses).contains { !Set($0.processes).isSubset(of: $1) }
    }

    /// Moves processes between the running taps without rebuilding them. The app taps change first, so a new
    /// process is never left without a mute; the shared tap then lets go of it.
    func retarget(_ plan: MixTapPlan) -> Bool {
        guard #available(macOS 14.2, *), !closed, canRetarget(plan) else { return false }
        let alive = MixProcessMonitor.readProcessIDs() ?? []
        let next = Self.retargeted(appProcesses, to: plan, alive: alive)
        for (index, processes) in next.enumerated() where processes != appProcesses[index] {
            guard taps[index + 1].setProcesses(processes) else { return false }
            appProcesses[index] = processes
        }
        guard taps[0].setProcesses(ownProcesses + appProcesses.flatMap { $0 }) else { return false }
        trace.log("retargeted", reason: "audio processes changed", kind: kind, gapStart: nil)
        return true
    }

    /// The process list each app tap should have next. A tap lets go of a live process only when another app's tap
    /// is taking it: one that merely dropped out of the plan may still be playing, and the shared stream would
    /// play it at full volume. Ended processes are dropped, because Core Audio refuses a list that names one.
    static func retargeted(_ current: [[AudioObjectID]], to plan: MixTapPlan, alive: Set<AudioObjectID>) -> [[AudioObjectID]] {
        let claimed = Set(plan.apps.flatMap(\.processes))
        return zip(current, plan.apps).map { held, app in
            Set(app.processes).union(held.filter { alive.contains($0) && !claimed.contains($0) }).sorted()
        }
    }

    private static func ownProcess() -> [AudioObjectID] {
        // Our output must never loop back into our own tap.
        var pid = getpid(), own = AudioObjectID(0)
        var address = HAL.address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        _ = AudioObjectGetPropertyData(HAL.system, &address, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &own)
        return own == 0 ? [] : [own]
    }

    func close(reason: String, trace: MixerTrace, gapStart: UInt64?) {
        guard !closed else { return }
        closed = true
        if aggregateID != 0 { AudioHardwareDestroyAggregateDevice(aggregateID); aggregateID = 0 }
        taps.removeAll()
        trace.log("teardown", reason: reason, kind: kind, gapStart: gapStart)
    }

    deinit { close(reason: "routing disposed", trace: trace, gapStart: gapStart) }
}

extension HAL {
    static func aggregateTapUIDs(_ id: AudioObjectID) -> [String]? {
        var address = address(kAudioAggregateDevicePropertyTapList)
        var list: Unmanaged<CFArray>?
        var size = UInt32(MemoryLayout.size(ofValue: list))
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &list) == noErr else { return nil }
        return list?.takeRetainedValue() as? [String]
    }

    static func inputBufferChannels(_ id: AudioObjectID) -> [UInt32]? {
        var address = address(kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr else { return nil }
        if size == 0 { return [] }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return nil }
        return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self)).map(\.mNumberChannels)
    }
}
