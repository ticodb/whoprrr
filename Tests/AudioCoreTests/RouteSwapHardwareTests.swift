import AppKit
import CoreAudio
import XCTest
@testable import AudioCore

/// The real engine on the Whoprrr Mic loopback, with two stand-in apps, measuring what is heard while apps join and leave.
///   WHOPRRR_HAL_TESTS=1 swift test --filter RouteSwapHardwareTests
/// Inaudible. A running Whoprrr sees the stand-ins too and rebuilds its mixer, so expect dips in anything playing.
@available(macOS 14.2, *)
final class RouteSwapHardwareTests: XCTestCase {
    private let uid = "WhopperMicDevice_UID"
    private let gain: Float = 0.16
    private let musicID = "gg.tico.whoprrr.test.music", tabID = "gg.tico.whoprrr.test.tab"
    private let laterID = "gg.tico.whoprrr.test.later"

    private final class Loopback: AudioSystem, @unchecked Sendable {
        let device: AudioDeviceInfo
        init(_ d: AudioDeviceInfo) {
            // Presented as ordinary hardware: the engine refuses to equalize a virtual device.
            device = AudioDeviceInfo(objectID: d.objectID, uid: d.uid, name: d.name, transport: .usb,
                                     inputChannels: d.inputChannels, outputChannels: d.outputChannels)
        }
        func devices() -> [AudioDeviceInfo] { [device] }
        func defaultInputUID() -> String? { nil }
        func defaultOutputUID() -> String? { device.uid }
        func setDefaultInput(uid: String) -> Bool { false }
        func observe(_ handler: @escaping @Sendable () -> Void) -> @Sendable () -> Void { {} }
    }

    private final class Recording: @unchecked Sendable {
        struct Capture {
            let samples: [Float]
            let receivedFrames: Int
            let elapsed: Double
        }

        private let lock = NSLock()
        private var started: UInt64?
        private var chunks: [(received: UInt64, sampleTime: Double?, samples: [Float])] = []

        func add(_ samples: [Float], sampleTime: Double?, at received: UInt64) {
            lock.withLock {
                guard let started, received >= started else { return }
                chunks.append((received, sampleTime, samples))
            }
        }

        func start() {
            lock.withLock {
                chunks.removeAll(keepingCapacity: true)
                started = DispatchTime.now().uptimeNanoseconds
            }
        }

        func stop(rate: Double) -> Capture {
            let (start, stop, chunks) = lock.withLock {
                let now = DispatchTime.now().uptimeNanoseconds
                let start = started ?? now
                started = nil
                return (start, now, chunks)
            }
            let elapsed = Double(stop - start) / 1e9
            var samples: [Float] = []
            var receivedFrames = 0
            var last: (time: UInt64, sampleTime: Double?, frames: Int)?
            func appendSilence(_ frames: Int) {
                if frames > 0 { samples.append(contentsOf: repeatElement(0, count: frames)) }
            }
            for chunk in chunks {
                let frames = chunk.samples.count
                if let last {
                    let wallGap = Int(Double(chunk.received - last.time) / 1e9 * rate) - frames
                    let sampleGap: Int
                    if let before = last.sampleTime, let after = chunk.sampleTime {
                        sampleGap = Int(after - before) - last.frames
                    } else { sampleGap = 0 }
                    // The device clock can stop along with the callback. Use wall time as a second clock,
                    // with 4 ms of scheduling tolerance between callbacks.
                    appendSilence(max(sampleGap, wallGap - Int(rate * 0.004)))
                } else {
                    appendSilence(Int(Double(chunk.received - start) / 1e9 * rate) - frames)
                }
                samples.append(contentsOf: chunk.samples)
                receivedFrames += frames
                last = (chunk.received, chunk.sampleTime, frames)
            }
            let end = last?.time ?? start
            appendSilence(Int(Double(stop - end) / 1e9 * rate))
            return Capture(samples: samples, receivedFrames: receivedFrames, elapsed: elapsed)
        }
    }

    private final class HandOvers: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var total: Int { lock.withLock { count } }
        func add() { lock.withLock { count += 1 } }
    }

    private let recording = Recording()
    private let handOvers = HandOvers()
    private let playersLock = NSLock()
    private var players: [String: NSRunningApplication] = [:]
    private var acceptsPlayers = false
    private var meter: AudioDeviceIOProcID?
    private var device: AudioDeviceInfo!
    private var rate = 48000.0
    private var folder: URL!
    private var engine: OutputEQEngine?

    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["WHOPRRR_HAL_TESTS"] == "1", "Set WHOPRRR_HAL_TESTS=1")
        device = try XCTUnwrap(HAL.device(uid: uid), "Install the Whoprrr Mic driver")
        rate = HAL.get(device.objectID, kAudioDevicePropertyNominalSampleRate, Double(0)) ?? 48000
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("whoprrr-route-\(UUID().uuidString)")
        let recording = recording
        XCTAssertEqual(AudioDeviceCreateIOProcIDWithBlock(&meter, device.objectID, nil) { _, input, inputTime, _, _ in
            let received = DispatchTime.now().uptimeNanoseconds
            let timestamp = inputTime.pointee
            let sampleTime = timestamp.mFlags.contains(.sampleTimeValid) && timestamp.mSampleTime.isFinite
                ? timestamp.mSampleTime : nil
            guard let b = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)).first,
                  let data = b.mData else { return }
            let p = data.assumingMemoryBound(to: Float.self), channels = max(Int(b.mNumberChannels), 1)
            recording.add((0..<Int(b.mDataByteSize) / 4 / channels).map { p[$0 * channels] }, sampleTime: sampleTime, at: received)
        }, noErr)
        XCTAssertEqual(AudioDeviceStart(device.objectID, meter), noErr)
        playersLock.withLock { acceptsPlayers = true }
    }

    override func tearDown() {
        engine?.stop(); engine = nil
        let launched = playersLock.withLock {
            acceptsPlayers = false
            let launched = Array(players.values)
            players.removeAll()
            return launched
        }
        for app in launched where !app.isTerminated { app.forceTerminate() }
        if let meter { AudioDeviceStop(device.objectID, meter); AudioDeviceDestroyIOProcID(device.objectID, meter) }
        meter = nil
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    private func wait(_ seconds: Double) { Thread.sleep(forTimeInterval: seconds) }

    /// Wraps the tone tool in its own small app, so the mixer sees a separate app with its own bundle id.
    private func launch(_ id: String, amplitude: Double, copy: String = "first", delay: Double = 0) throws {
        let app = folder.appendingPathComponent("\(copy)/\(id).app/Contents")
        try? FileManager.default.removeItem(at: app.deletingLastPathComponent())
        try FileManager.default.createDirectory(at: app.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        let tool = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("audioprobe")
        try FileManager.default.copyItem(at: tool, to: app.appendingPathComponent("MacOS/tone"))
        try (["CFBundleIdentifier": id, "CFBundleExecutable": "tone", "CFBundlePackageType": "APPL", "LSUIElement": true]
             as NSDictionary).write(to: app.appendingPathComponent("Info.plist"))
        let opened = expectation(description: "Open the test tone")
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.activates = false
        configuration.arguments = ["tone", uid, "\(delay)", "60", "\(amplitude)"]
        let key = "\(copy)/\(id)"
        NSWorkspace.shared.openApplication(at: app.deletingLastPathComponent(), configuration: configuration) { application, error in
            XCTAssertNil(error)
            if let application {
                let accepted = self.playersLock.withLock {
                    guard self.acceptsPlayers else { return false }
                    self.players[key] = application
                    return true
                }
                if !accepted && !application.isTerminated { application.forceTerminate() }
            }
            opened.fulfill()
        }
        wait(for: [opened], timeout: 5)
        XCTAssertNotNil(playersLock.withLock { players[key] })
    }

    private func quit(_ id: String, copy: String = "first") {
        let key = "\(copy)/\(id)"
        guard let application = playersLock.withLock({ players[key] }) else { XCTFail("Missing launched test tone"); return }
        if !application.isTerminated { XCTAssertTrue(application.forceTerminate()) }
        let timeout = Date().addingTimeInterval(1)
        while !application.isTerminated, Date() < timeout { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertTrue(application.isTerminated)
        if application.isTerminated { _ = playersLock.withLock { players.removeValue(forKey: key) } }
    }

    private struct Heard: CustomStringConvertible {
        let silentMs: Double, longestMs: Double, peak: Float
        let holes: [String], loud: [Int]
        var description: String {
            String(format: "silent %.0f ms (longest %.0f ms), peak %.3f", silentMs, longestMs, peak)
                + " holes \(holes) loudAt \(loud.prefix(1))-\(loud.suffix(1)) n=\(loud.count)"
        }
    }

    /// The tone is a steady 0.016 after the mixer, so a 2 ms window under half of that is a hole in the sound.
    private func heard(_ capture: Recording.Capture, louderThan limit: Float = 0.024) -> Heard {
        XCTAssertGreaterThan(capture.receivedFrames, 0, "the loopback did not deliver a recording")
        XCTAssertGreaterThan(Double(capture.receivedFrames) / rate, capture.elapsed / 2, "most of the recording was missing")
        let samples = capture.samples
        let window = Int(rate * 0.002), floor = 0.1 * gain / 2
        var silent = 0, run = 0, longest = 0, peak: Float = 0
        var holes: [String] = [], loud: [Int] = []
        for (index, start) in stride(from: 0, to: samples.count, by: window).enumerated() {
            let p = samples[start..<min(start + window, samples.count)].reduce(Float(0)) { max($0, abs($1)) }
            peak = max(peak, p)
            if p > limit { loud.append(index * 2) }
            if p < floor { silent += 1; run += 1; longest = max(longest, run) }
            else { if run > 0 { holes.append("\((index - run) * 2)+\(run * 2)") }; run = 0 }
        }
        if run > 0 { holes.append("tail+\(run * 2)") }
        return Heard(silentMs: Double(silent) * 2, longestMs: Double(longest) * 2, peak: peak, holes: holes, loud: loud)
    }

    private func start() throws {
        try launch(musicID, amplitude: 0.1)
        wait(1)
        var settings = OutputEQSettings()
        settings.enabled = true; settings.targetUID = uid; settings.permissionVerified = true
        var mix = MixSettings()
        mix.set(musicID, volume: Double(gain), muted: false, name: "Music stand-in")
        mix.set(laterID, volume: Double(gain), muted: false, name: "Not running yet")
        engine = OutputEQEngine(system: Loopback(device))
        let handOvers = handOvers
        engine?.onHandOver = { handOvers.add() }
        engine?.apply(settings, mix: mix)
        wait(2)
        recording.start(); wait(0.5)
        let steady = heard(recording.stop(rate: rate))
        XCTAssertGreaterThan(steady.peak, 0.012, "the mixer must be playing the turned-down tone before measuring: \(steady)")
        XCTAssertLessThanOrEqual(steady.longestMs, 30, "\(steady)")
        XCTAssertLessThan(steady.peak, 0.024, "\(steady)")
    }

    private func change(_ what: String, louderThan limit: Float = 0.024, _ act: () throws -> Void) rethrows -> Heard {
        recording.start(); wait(0.2)
        try act()
        wait(2.8)
        let result = heard(recording.stop(rate: rate), louderThan: limit)
        print("ROUTE \(what): \(result)")
        return result
    }

    /// A new audio stream from the turned-down app itself. Two streams at the set level reach 0.032 at most; anything
    /// near the tone's own 0.1 is the app at full volume. The stream exists for a moment before it plays: one that
    /// plays the instant it appears can be heard before the mixer has learnt of it (a known limit).
    func testTurnedDownAppOpeningAnotherStream() throws {
        try start()
        var all: [Heard] = []
        for round in 1...4 {
            all.append(try change("same app opens \(round)", louderThan: 0.05) { try launch(musicID, amplitude: 0.1, copy: "second", delay: 1) })
            all.append(change("same app closes \(round)", louderThan: 0.05) { quit(musicID, copy: "second") })
        }
        for h in all {
            XCTAssertLessThan(h.peak, 0.05, "\(h)")
            XCTAssertLessThanOrEqual(h.longestMs, 500, "\(h)")
        }
    }

    /// A turned-down app that was not running when the route was built, then opened and playing at once.
    func testOpeningATurnedDownApp() throws {
        try start()
        var all: [Heard] = []
        for round in 1...4 {
            all.append(try change("app opens \(round)", louderThan: 0.05) { try launch(laterID, amplitude: 0.1) })
            all.append(change("app quits \(round)", louderThan: 0.05) { quit(laterID) })
        }
        for h in all {
            XCTAssertLessThan(h.peak, 0.05, "\(h)")
            XCTAssertLessThanOrEqual(h.longestMs, 500, "\(h)")
        }
    }

    func testAnotherAppJoiningAndLeaving() throws {
        try start()
        for round in 1...4 {
            let prior = handOvers.total
            let joined = try change("join \(round)") { try launch(tabID, amplitude: 0) }
            XCTAssertEqual(handOvers.total, prior + 1, "the join must exercise the hand-over")
            XCTAssertLessThan(joined.peak, 0.024, "\(joined)")
            XCTAssertLessThanOrEqual(joined.longestMs, 150, "\(joined)")

            let left = change("leave \(round)") { quit(tabID) }
            XCTAssertEqual(handOvers.total, prior + 1, "leaving uses a protected rebuild")
            XCTAssertLessThan(left.peak, 0.024, "\(left)")
            XCTAssertLessThanOrEqual(left.longestMs, 500, "\(left)")
        }
    }
}
