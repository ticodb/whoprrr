import AudioCore
import CoreAudio
import CWhoprrrProbe
import Darwin
import Foundation

private struct ProofFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private func proofOptions(_ args: ArraySlice<String>, defaults: [String: Double], usage: String) throws -> [String: Double] {
    var options = defaults
    var seen: Set<String> = []
    var tokens = args.makeIterator()
    while let option = tokens.next() {
        guard defaults[option] != nil, seen.insert(option).inserted,
              let text = tokens.next(), let value = Double(text), value.isFinite else {
            throw ProofFailure(usage)
        }
        options[option] = value
    }
    guard options["--seconds", default: 0] > 0 else { throw ProofFailure(usage) }
    return options
}

private func requireAudioSuccess(_ status: OSStatus, _ step: String) throws {
    guard status == noErr else { throw ProofFailure("\(step) failed (OSStatus \(status))") }
}

private func streamIDs(_ device: AudioObjectID, scope: AudioObjectPropertyScope) throws -> [AudioStreamID] {
    var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: scope,
                                             mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    let stride = UInt32(MemoryLayout<AudioStreamID>.stride)
    let direction = scope == kAudioObjectPropertyScopeInput ? "input" : "output"
    try requireAudioSuccess(AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size), "Query \(direction) stream count")
    guard size.isMultiple(of: stride) else { throw ProofFailure("Invalid \(direction) stream list size \(size)") }
    if size == 0 { return [] }
    var streams = [AudioStreamID](repeating: 0, count: Int(size / stride))
    try streams.withUnsafeMutableBufferPointer { buffer in
        try requireAudioSuccess(AudioObjectGetPropertyData(device, &address, 0, nil, &size, buffer.baseAddress!),
                                "Read \(direction) streams")
    }
    guard size == streams.count * Int(stride) else { throw ProofFailure("The \(direction) stream list changed. Try again.") }
    return streams
}

private func sampleRate(_ stream: AudioStreamID) throws -> Double {
    var address = AudioObjectPropertyAddress(mSelector: kAudioStreamPropertyVirtualFormat, mScope: kAudioObjectPropertyScopeGlobal,
                                             mElement: kAudioObjectPropertyElementMain)
    var format = AudioStreamBasicDescription()
    var size = UInt32(MemoryLayout.size(ofValue: format))
    try requireAudioSuccess(AudioObjectGetPropertyData(stream, &address, 0, nil, &size, &format), "Read output stream format")
    let channels = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0 ? 1 : format.mChannelsPerFrame
    guard format.mFormatID == kAudioFormatLinearPCM,
          format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
          format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
          format.mBitsPerChannel == 32, channels > 0, UInt64(format.mBytesPerFrame) == UInt64(channels) * 4,
          format.mSampleRate > 0, format.mSampleRate <= Double(UInt32.max) else {
        throw ProofFailure("Output stream \(stream) must use native Float32 PCM.")
    }
    return format.mSampleRate
}

private func disableInputs(_ device: AudioObjectID, proc: AudioDeviceIOProcID, count: Int) throws {
    if count == 0 {
        print("Input stream usage skipped (device has no input streams).")
        return
    }
    let offset = MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn)!
    let size = offset + count * MemoryLayout<UInt32>.stride
    let data = UnsafeMutableRawPointer.allocate(byteCount: max(size, MemoryLayout<AudioHardwareIOProcStreamUsage>.stride),
                                                alignment: MemoryLayout<AudioHardwareIOProcStreamUsage>.alignment)
    defer { data.deallocate() }
    data.initializeMemory(as: UInt8.self, repeating: 0, count: size)
    data.storeBytes(of: unsafeBitCast(proc, to: UnsafeMutableRawPointer.self), as: UnsafeMutableRawPointer.self)
    data.storeBytes(of: UInt32(count), toByteOffset: MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mNumberStreams)!,
                    as: UInt32.self)
    var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyIOProcStreamUsage,
                                             mScope: kAudioObjectPropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
    let status = AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(size), data)
    print("Input stream usage set to all off (OSStatus \(status)).")
    try requireAudioSuccess(status, "Disable input streams")
}

func runOutputOnly(_ args: ArraySlice<String>, system: CoreAudioSystem) throws {
    let usage = "usage: audioprobe output-only <device-uid> [--seconds 20] [--level -50]"
    guard let uid = args.first, !uid.hasPrefix("--") else { throw ProofFailure(usage) }
    let options = try proofOptions(args.dropFirst(), defaults: ["--seconds": 20, "--level": -50], usage: usage)
    let seconds = options["--seconds", default: 20]
    let settings = KeepAliveSettings(levelDB: options["--level", default: -50], frequencyHz: 440).clamped
    guard let device = system.devices().first(where: { $0.uid == uid && $0.hasOutput }),
          ![.virtual, .aggregate, .airplay].contains(device.transport) else {
        throw ProofFailure("No physical output device with UID \(uid). Use audioprobe list.")
    }
    let inputCount = try streamIDs(device.objectID, scope: kAudioObjectPropertyScopeInput).count
    print("\(device.name) (\(device.uid)): \(inputCount) input stream(s).")
    let outputRates = try streamIDs(device.objectID, scope: kAudioObjectPropertyScopeOutput).map(sampleRate)
    guard let rate = outputRates.first, outputRates.allSatisfy({ $0 == rate }) else {
        throw ProofFailure("The output streams must share one sample rate.")
    }
    // Each buffer starts with the same phase, including when a device uses planar buffers.
    let generators = (0..<device.outputChannels).map { _ in ToneGenerator(settings: settings, sampleRate: rate) }
    nonisolated(unsafe) var renderedCycles = 0
    nonisolated(unsafe) var inputCycles = 0
    var procID: AudioDeviceIOProcID?
    let status = AudioDeviceCreateIOProcIDWithBlock(&procID, device.objectID, nil) { _, input, _, output, _ in
        // Some duplex devices still supply non-nil pointers after disabling input.
        // Count them without reading their contents or interrupting output.
        if UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)).contains(where: { $0.mData != nil }) {
            inputCycles += 1
        }
        var didRender = false
        for (index, buffer) in UnsafeMutableAudioBufferListPointer(output).enumerated() {
            let channels = Int(buffer.mNumberChannels)
            guard channels > 0, let data = buffer.mData, index < generators.count else { continue }
            let frames = Int(buffer.mDataByteSize) / (MemoryLayout<Float>.stride * channels)
            generators[index].fill(data.assumingMemoryBound(to: Float.self), frames: frames, channels: channels)
            didRender = didRender || frames > 0
        }
        if didRender { renderedCycles += 1 }
    }
    try requireAudioSuccess(status, "Create output IOProc")
    guard let proc = procID else { throw ProofFailure("Core Audio returned no IOProc.") }
    defer { AudioDeviceDestroyIOProcID(device.objectID, proc) }
    try disableInputs(device.objectID, proc: proc, count: inputCount)
    try requireAudioSuccess(AudioDeviceStart(device.objectID, proc), "Start output IOProc")
    print("Playing 440 Hz at \(settings.levelDB) dBFS for \(seconds) s. Check Control Center now.")
    Thread.sleep(forTimeInterval: seconds)
    try requireAudioSuccess(AudioDeviceStop(device.objectID, proc), "Stop output IOProc")
    print("Rendered cycles: \(renderedCycles), cycles with input buffers: \(inputCycles).")
    guard renderedCycles > 0 else { throw ProofFailure("The output IOProc did not render any audio.") }
}

private func openProofReadOnly(size: Int) throws -> Int32 {
    let deadline = ProcessInfo.processInfo.systemUptime + 40
    print("Waiting up to 40 s for \(WHOPRRR_PROBE_NAME).")
    repeat {
        let fd = WhoprrrProbeOpen(false)
        if fd >= 0 {
            var info = stat()
            if fstat(fd, &info) == -1 {
                let error = errno
                close(fd)
                throw ProofFailure("fstat failed (errno \(error)).")
            }
            guard info.st_uid != geteuid(), info.st_mode & 0o777 == 0o644 else {
                close(fd)
                throw ProofFailure("Expected a 0644 shared-memory object owned by the driver host (uid \(info.st_uid), mode \(String(info.st_mode & 0o777, radix: 8))).")
            }
            if info.st_size >= size { return fd }
            close(fd)
        } else if errno != ENOENT {
            throw ProofFailure("Read-only shm_open failed (errno \(errno)). Check the probe driver log.")
        }
        Thread.sleep(forTimeInterval: 0.1)
    } while ProcessInfo.processInfo.systemUptime < deadline
    throw ProofFailure("The shared-memory object did not become ready. Check the probe driver log.")
}

func runSharedMemoryProbe(_ args: ArraySlice<String>) throws {
    let options = try proofOptions(args, defaults: ["--seconds": 40], usage: "usage: audioprobe shm-probe [--seconds 40]")
    guard geteuid() != 0 else { throw ProofFailure("Run shm-probe as your normal user, without sudo.") }
    let size = WhoprrrProbeHeaderSize()
    let fd = try openProofReadOnly(size: size)
    let mapping = mmap(nil, size, PROT_READ, MAP_SHARED, fd, 0)
    let mapError = mapping == MAP_FAILED || mapping == nil ? errno : 0
    let closeError = close(fd) == -1 ? errno : 0
    guard let mapping, mapping != MAP_FAILED else { throw ProofFailure("Read-only mmap failed (errno \(mapError)).") }
    defer { munmap(mapping, size) }
    guard closeError == 0 else { throw ProofFailure("Closing the read-only descriptor failed (errno \(closeError)).") }
    print("Opened and mapped shared memory read-only.")

    let writer = WhoprrrProbeOpen(true)
    let writeError = writer == -1 ? errno : 0
    if writer >= 0 { close(writer) }
    let writeRefused = writeError == EACCES || writeError == EPERM
    print("Read-write shm_open errno=\(writeError). Permission denied: \(writeRefused ? "yes" : "no").")

    let deadline = ProcessInfo.processInfo.systemUptime + options["--seconds", default: 40]
    var nextReport = ProcessInfo.processInfo.systemUptime
    var firstCounter: UInt32?
    var unlinkCounter: UInt32?
    var unlinkError: Int32 = -1
    var counter: UInt32 = 0
    var setupSucceeded = false
    var nameGone = false
    repeat {
        var snapshot = WhoprrrProbeSnapshot()
        if WhoprrrProbeRead(mapping, &snapshot) {
            counter = snapshot.counter
            if firstCounter == nil {
                firstCounter = counter
                print("Driver errno: shm_open=\(snapshot.openError), ftruncate=\(snapshot.truncateError), mmap=\(snapshot.mapError), close=\(snapshot.closeError).")
                setupSucceeded = [snapshot.openError, snapshot.truncateError, snapshot.mapError, snapshot.closeError].allSatisfy { $0 == 0 }
            }
            if snapshot.unlinkError != unlinkError {
                unlinkError = snapshot.unlinkError
                print("Driver shm_unlink errno=\(unlinkError).")
                if unlinkError == 0 {
                    let reopened = WhoprrrProbeOpen(false)
                    let reopenError = reopened == -1 ? errno : 0
                    if reopened >= 0 { close(reopened) }
                    nameGone = reopenError == ENOENT
                    unlinkCounter = counter
                    print("Read-only reopen errno=\(reopenError). Name gone: \(nameGone ? "yes" : "no").")
                }
            }
            if ProcessInfo.processInfo.systemUptime >= nextReport {
                print("Counter: \(counter)")
                nextReport = ProcessInfo.processInfo.systemUptime + 5
            }
        }
        Thread.sleep(forTimeInterval: 0.1)
    } while ProcessInfo.processInfo.systemUptime < deadline

    let advanced = firstCounter.map { counter > $0 } ?? false
    let advancedAfterUnlink = unlinkCounter.map { counter > $0 } ?? false
    print("Final counter: \(counter). Advanced: \(advanced ? "yes" : "no"). Advanced after unlink: \(advancedAfterUnlink ? "yes" : "no").")
    guard setupSucceeded, writeRefused, nameGone, advanced, advancedAfterUnlink else {
        throw ProofFailure("Shared-memory proof failed. Check the output and the probe driver log.")
    }
    print("Shared-memory proof passed.")
}
