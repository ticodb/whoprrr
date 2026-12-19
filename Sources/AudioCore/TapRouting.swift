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
    private let description: CATapDescription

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
        self.description = description
    }

    @available(macOS 14.2, *)
    func setProcesses(_ processes: [AudioObjectID]) -> Bool {
        let previous = description.processes
        description.processes = processes
        var address = HAL.address(kAudioTapPropertyDescription)
        var value = Unmanaged.passUnretained(description)
        let status = AudioObjectSetPropertyData(objectID, &address, 0, nil,
                                                UInt32(MemoryLayout.size(ofValue: value)), &value)
        if status != noErr { description.processes = previous }
        return status == noErr
    }

    @available(macOS 14.2, *)
    func exclude(_ processes: Set<AudioObjectID>) {
        _ = setProcesses(Set(description.processes).union(processes).sorted())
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
final class MuteHold: MixerMuteHold, SoundTransitionMute {
    static let aggregateUIDPrefix = "gg.tico.whopper.eq.hold."

    private let tap: ProcessTap
    private(set) var processes: Set<AudioObjectID>
    let deviceUID: String
    private var aggregateID = AudioObjectID(0)
    private var procID: AudioDeviceIOProcID?
    private let firstCycle = DispatchSemaphore(value: 0)
    private var started = false
    /// False when no IO cycle arrived in time, so the mute may not be in force yet.
    private(set) var confirmed = false

    @available(macOS 14.2, *)
    init(processes: [AudioObjectID], deviceUID: String,
         timeout: DispatchTimeInterval = .milliseconds(500), bundleIDs: [String] = [],
         processWide: Bool = false, canOpen: () -> Bool = { true }) throws {
        guard canOpen() else { throw TapChain.BuildError.outputFormat }
        self.processes = Set(processes)
        self.deviceUID = deviceUID
        let description = processWide
            ? CATapDescription(stereoMixdownOfProcesses: processes)
            : CATapDescription(processes: processes, deviceUID: deviceUID, stream: 0)
        if #available(macOS 26.0, *), !bundleIDs.isEmpty {
            // The macOS 15 CI SDK lacks these public macOS 26 properties.
            guard description.responds(to: NSSelectorFromString("setBundleIDs:")),
                  description.responds(to: NSSelectorFromString("setProcessRestoreEnabled:")) else {
                throw TapChain.BuildError.outputFormat
            }
            description.setValue(bundleIDs, forKey: "bundleIDs")
            description.setValue(true, forKey: "processRestoreEnabled")
        }
        // Preparing a process-wide tap must leave Sound playback audible until IO starts.
        let behavior: CATapMuteBehavior = processWide ? .mutedWhenTapped : .muted
        tap = try ProcessTap(description, name: "Whoprrr mixer transition", behavior: behavior)
        do {
            try prepare(processWide: processWide)
            if !processWide {
                guard canOpen() else { throw TapChain.BuildError.outputFormat }
                try arm(timeout: timeout)
            }
        } catch { close(); throw error }
    }

    private func prepare(processWide: Bool) throws {
        var aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Whoprrr hold",
            kAudioAggregateDeviceUIDKey: Self.aggregateUIDPrefix + UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceMainSubDeviceKey: deviceUID,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: deviceUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tap.uid, kAudioSubTapDriftCompensationKey: true]],
        ]
        if processWide { aggregate[kAudioAggregateDeviceTapAutoStartKey] = true }
        var status = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID)
        guard status == noErr, aggregateID != 0 else { throw TapChain.BuildError.aggregate(status) }
        let clock = HAL.device(uid: deviceUID)
        let hardwareInputs = clock.map { HAL.inputStreamCount($0.objectID) } ?? 0
        var tapBuffer: Int?
        if processWide {
            guard let clock, let clockBuffers = HAL.inputBufferChannels(clock.objectID),
                  let aggregateBuffers = HAL.inputBufferChannels(aggregateID),
                  HAL.aggregateTapUIDs(aggregateID) == [tap.uid],
                  aggregateBuffers.count > clockBuffers.count, aggregateBuffers.starts(with: clockBuffers)
            else { throw TapChain.BuildError.mixLayout }
            tapBuffer = clockBuffers.count
        }
        var signalled = false // IO thread only
        status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, nil) { [firstCycle, tapBuffer] _, input, _, output, _ in
            for buffer in UnsafeMutableAudioBufferListPointer(output) {
                if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
            }
            guard !signalled else { return }
            if let tapBuffer {
                let inputs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
                guard tapBuffer < inputs.count, inputs[tapBuffer].mData != nil, inputs[tapBuffer].mDataByteSize > 0
                else { return }
            }
            signalled = true
            firstCycle.signal()
        }
        guard status == noErr, let procID else { throw TapChain.BuildError.start(status) }
        try HAL.disableHardwareInputs(on: aggregateID, procID: procID, count: hardwareInputs)
    }

    func arm(timeout: DispatchTimeInterval = .milliseconds(200)) throws {
        guard !confirmed, let procID else { return }
        if !started {
            let status = AudioDeviceStart(aggregateID, procID)
            guard status == noErr else { throw TapChain.BuildError.start(status) }
            started = true
        }
        confirmed = firstCycle.wait(timeout: .now() + timeout) == .success
    }

    /// A false result tells the owner to release this hold so the exempt client can play.
    func retain(_ desired: Set<AudioObjectID>) -> Bool {
        let remaining = processes.intersection(desired)
        return !remaining.isEmpty && updateProcesses(remaining)
    }

    func updateProcesses(_ desired: Set<AudioObjectID>) -> Bool {
        guard #available(macOS 14.2, *) else { return false }
        if desired == processes { return true }
        guard tap.setProcesses(desired.sorted()) else { return false }
        processes = desired
        return true
    }

    private func close() {
        // The aggregate goes first; the tap, and with it the mute, is released after this body.
        if let procID {
            if started { AudioDeviceStop(aggregateID, procID) }
            AudioDeviceDestroyIOProcID(aggregateID, procID)
            self.procID = nil
        }
        if aggregateID != 0 { AudioHardwareDestroyAggregateDevice(aggregateID); aggregateID = 0 }
    }

    deinit { close() }
}

/// Owns the private taps and their single aggregate device. All HAL calls belong on the control thread.
protocol EQRouting: AnyObject {
    var aggregateID: AudioObjectID { get }
    var appIDs: [String] { get }
    var failedApps: Set<String> { get }
    var streams: [WhoprrrTapStream] { get }
    var inputBufferCount: UInt32 { get }
    var hardwareInputStreams: Int { get }
    var disabledExtraInputs: Set<Int> { get }
    var appStreamOffset: UInt32 { get }
    var kind: String { get }
    func close(reason: String, trace: MixerTrace, gapStart: UInt64?)
}

extension EQRouting {
    var disabledExtraInputs: Set<Int> { [] }
    var appStreamOffset: UInt32 { 1 }
}

final class TapRouting: EQRouting {
    private var taps: [ProcessTap] = []
    private(set) var aggregateID: AudioObjectID = 0
    private(set) var appIDs: [String] = []
    private(set) var failedApps: Set<String> = []
    private(set) var streams: [WhoprrrTapStream] = []
    private(set) var inputBufferCount: UInt32 = 0
    private(set) var hardwareInputStreams = 0
    private(set) var kind = "this output only"
    private(set) var appStreamOffset: UInt32 = 1
    private let trace: MixerTrace
    private let gapStart: UInt64?
    private var closed = false

    @available(macOS 14.2, *)
    init(deviceUID: String, muted: Bool, plan: MixTapPlan, mix: MixSettings,
         trace: MixerTrace, reason: String, gapStart: UInt64?, bypassedProcesses: [AudioObjectID] = [],
         onlyPlannedApps: Bool = false, canOpen: () -> Bool = { true }) throws {
        self.trace = trace
        self.gapStart = gapStart
        let behavior: CATapMuteBehavior = muted ? .mutedWhenTapped : .unmuted
        // Build both tap kinds with the same scope. An app with a failed adjusted
        // tap stays out of the shared stream unless the shared gain is safe for it.
        let own = Self.ownProcess()
        func makeTaps(scoped: Bool) throws -> (ProcessTap?, [(ProcessTap, Bool)], [String], Set<String>) {
            let resolved = plan.resolve(own: own + bypassedProcesses) { app -> (ProcessTap, Bool)? in
                guard canOpen() else { return nil }
                let description = scoped
                    ? CATapDescription(processes: app.processes, deviceUID: deviceUID, stream: 0)
                    : CATapDescription(stereoMixdownOfProcesses: app.processes)
                guard let tap = try? ProcessTap(description, name: "Whoprrr app tap", behavior: behavior),
                      let planar = tap.planar else { return nil }
                return (tap, planar)
            }
            guard resolved.failed.isDisjoint(with: mix.apps.keys) else { throw TapChain.BuildError.mixLayout }
            if onlyPlannedApps { return (nil, resolved.taps, resolved.ids, resolved.failed) }
            guard canOpen() else { throw TapChain.BuildError.outputFormat }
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
            let global: ProcessTap?
            let individual: [(ProcessTap, Bool)]
            do {
                (global, individual, appIDs, failedApps) = try makeTaps(scoped: true)
            } catch TapChain.BuildError.outputFormat where mix.apps.isEmpty {
                kind = "all outputs"
                (global, individual, appIDs, failedApps) = try makeTaps(scoped: false)
            }
            let shared = global.map { [$0] } ?? []
            appStreamOffset = UInt32(shared.count)
            taps = shared + individual.map { $0.0 }
            guard !taps.isEmpty else { throw TapChain.BuildError.mixLayout }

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
            guard canOpen() else { throw TapChain.BuildError.outputFormat }
            var id = AudioObjectID(0)
            let status = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &id)
            guard status == noErr, id != 0 else { throw TapChain.BuildError.aggregate(status) }
            aggregateID = id

            guard HAL.aggregateTapUIDs(id) == uids,
                  let physical = HAL.device(uid: deviceUID),
                  let aggregateBuffers = HAL.inputBufferChannels(id) else { throw TapChain.BuildError.mixLayout }
            hardwareInputStreams = HAL.inputStreamCount(physical.objectID)
            let gains = shared.map { _ in Float(1) } + appIDs.map { mix.apps[$0]?.gain ?? 1 }
            var expected = HAL.inputBufferChannels(physical.objectID) ?? []
            // Tap buffers follow hardware inputs in tap-list order. Check here and again in the IO callback.
            let sharedLayout = shared.compactMap(\.planar)
            guard sharedLayout.count == shared.count else { throw TapChain.BuildError.mixLayout }
            for (planar, gain) in zip(sharedLayout + individual.map { $0.1 }, gains) {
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

    private static func ownProcess() -> [AudioObjectID] {
        // Our output must never loop back into our own tap.
        var pid = getpid(), own = AudioObjectID(0)
        var address = HAL.address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        _ = AudioObjectGetPropertyData(HAL.system, &address, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &own)
        return own == 0 ? [] : [own]
    }

    @available(macOS 14.2, *)
    func excludeFromSharedTap(_ processes: Set<AudioObjectID>) {
        if appStreamOffset > 0 { taps.first?.exclude(processes) }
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
    static func inputStreamCount(_ id: AudioObjectID) -> Int {
        objectIDs(id, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput).count
    }

    static func disableHardwareInputs(on id: AudioObjectID, procID: AudioDeviceIOProcID, count: Int,
                                      extra: Set<Int> = [], all: Bool = false) throws {
        guard all || count > 0 || !extra.isEmpty else { return }
        let streams: Int
        if all {
            var selector = address(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput)
            var size: UInt32 = 0
            let status = AudioObjectGetPropertyDataSize(id, &selector, 0, nil, &size)
            let stride = UInt32(MemoryLayout<AudioStreamID>.stride)
            guard status == noErr, size.isMultiple(of: stride) else { throw TapChain.BuildError.mixLayout }
            streams = Int(size / stride)
            if streams == 0 { return }
        } else {
            streams = inputStreamCount(id)
        }
        let disabled = all ? streams : count
        guard streams >= disabled, extra.allSatisfy({ $0 >= 0 && $0 < streams }) else { throw TapChain.BuildError.mixLayout }

        // Core Audio expects one flag per stream, including the tap or Sound return. The first
        // flags belong to the physical device, which is the first subdevice in these aggregates.
        let offset = MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn)!
        let size = offset + streams * MemoryLayout<UInt32>.stride
        let data = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: MemoryLayout<AudioHardwareIOProcStreamUsage>.alignment)
        defer { data.deallocate() }
        let usage = data.bindMemory(to: AudioHardwareIOProcStreamUsage.self, capacity: 1)
        usage.initialize(to: AudioHardwareIOProcStreamUsage(mIOProc: unsafeBitCast(procID, to: UnsafeMutableRawPointer.self),
                                                            mNumberStreams: UInt32(streams), mStreamIsOn: 0))
        for index in 0..<streams {
            data.storeBytes(of: UInt32(index < disabled || extra.contains(index) ? 0 : 1), toByteOffset: offset + index * MemoryLayout<UInt32>.stride, as: UInt32.self)
        }
        var address = address(kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeInput)
        let status = AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(size), data)
        guard status == noErr else { throw TapChain.BuildError.start(status) }
    }

    static func aggregateTapUIDs(_ id: AudioObjectID) -> [String]? {
        var address = address(kAudioAggregateDevicePropertyTapList)
        var list: Unmanaged<CFArray>?
        var size = UInt32(MemoryLayout.size(ofValue: list))
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &list) == noErr else { return nil }
        return list?.takeRetainedValue() as? [String]
    }

    static func inputBufferChannels(_ id: AudioObjectID) -> [UInt32]? {
        bufferChannels(id, scope: kAudioObjectPropertyScopeInput)
    }

    static func bufferChannels(_ id: AudioObjectID, scope: AudioObjectPropertyScope) -> [UInt32]? {
        var address = address(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr else { return nil }
        if size == 0 { return [] }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return nil }
        return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self)).map(\.mNumberChannels)
    }
}
