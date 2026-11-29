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
        private let lock = NSLock()
        private var samples: [Float]?
        func add(_ new: [Float]) { lock.lock(); samples?.append(contentsOf: new); lock.unlock() }
        func start() { lock.lock(); samples = []; samples?.reserveCapacity(48000 * 20); lock.unlock() }
        func stop() -> [Float] { lock.lock(); defer { samples = nil; lock.unlock() }; return samples ?? [] }
    }

    private let recording = Recording()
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
        XCTAssertEqual(AudioDeviceCreateIOProcIDWithBlock(&meter, device.objectID, nil) { _, input, _, _, _ in
            guard let b = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)).first,
                  let data = b.mData else { return }
            let p = data.assumingMemoryBound(to: Float.self), channels = max(Int(b.mNumberChannels), 1)
            recording.add((0..<Int(b.mDataByteSize) / 4 / channels).map { p[$0 * channels] })
        }, noErr)
        XCTAssertEqual(AudioDeviceStart(device.objectID, meter), noErr)
    }

    override func tearDown() {
        engine?.stop(); engine = nil
        for id in [musicID, tabID, laterID] { quit(id) }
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
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        open.arguments = ["-n", "-g", app.deletingLastPathComponent().path, "--args", "tone", uid, "\(delay)", "60", "\(amplitude)"]
        try open.run(); open.waitUntilExit()
        XCTAssertEqual(open.terminationStatus, 0)
    }

    private func quit(_ id: String, copy: String = "") {
        let pkill = Process()
        pkill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        pkill.arguments = ["-f", "\(copy.isEmpty ? "" : copy + "/")\(id).app/Contents/MacOS/tone"]
        try? pkill.run(); pkill.waitUntilExit()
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
    private func heard(_ samples: [Float], louderThan limit: Float = 0.024) -> Heard {
        let window = Int(rate * 0.002), floor = 0.1 * gain / 2
        var silent = 0, run = 0, longest = 0, peak: Float = 0
        var holes: [String] = [], loud: [Int] = []
        for (index, start) in stride(from: 0, to: samples.count - window, by: window).enumerated() {
            let p = samples[start..<start + window].reduce(Float(0)) { max($0, abs($1)) }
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
        engine?.apply(settings, mix: mix)
        wait(2)
        recording.start(); wait(0.5)
        let steady = heard(recording.stop())
        XCTAssertEqual(steady.silentMs, 0, "the mixer must be playing the turned-down tone before measuring: \(steady)")
        XCTAssertLessThan(steady.peak, 0.024, "\(steady)")
    }

    private func change(_ what: String, louderThan limit: Float = 0.024, _ act: () throws -> Void) rethrows -> Heard {
        recording.start(); wait(0.2)
        try act()
        wait(2.8)
        let result = heard(recording.stop(), louderThan: limit)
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
        for h in all { XCTAssertLessThan(h.peak, 0.05, "\(h)") }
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
            XCTAssertLessThanOrEqual(h.longestMs, 150, "\(h)")
        }
    }

    func testAnotherAppJoiningAndLeaving() throws {
        try start()
        var all: [Heard] = []
        for round in 1...4 {
            all.append(try change("join \(round)") { try launch(tabID, amplitude: 0) })
            all.append(change("leave \(round)") { quit(tabID) })
        }
        for h in all {
            XCTAssertLessThan(h.peak, 0.024, "nothing may be louder than the set level, or doubled: \(h)")
            XCTAssertLessThanOrEqual(h.longestMs, 80, "\(h)")
        }
    }
}
