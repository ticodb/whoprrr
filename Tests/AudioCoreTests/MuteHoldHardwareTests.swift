import CoreAudio
import XCTest
@testable import AudioCore

/// What actually reaches a device while the mixer changes routes. Opt in, because it needs real Core Audio:
///   WHOPRRR_HAL_TESTS=1 swift test --filter MuteHoldHardwareTests
/// It plays into the Whoprrr Mic loopback, so nothing is audible, and reads that loopback back (Microphone access).
/// A running Whoprrr sees the tone as the terminal's app and rebuilds its mixer: pause anything turned down first.
@available(macOS 14.2, *)
final class MuteHoldHardwareTests: XCTestCase {
    private let uid = "WhopperMicDevice_UID"
    private let gain: Float = 0.16
    /// The tone peaks at 0.1 and the mixer replays it at 0.016, so anything above this is the app at its own volume.
    private let leak: Float = 0.05

    private var deviceID: AudioObjectID = 0
    private var meter: AudioDeviceIOProcID?
    private let peaks = Peaks()
    private var players: [Process] = []

    private final class Peaks: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Float]?
        func add(_ v: Float) { lock.lock(); values?.append(v); lock.unlock() }
        func start() { lock.lock(); values = []; lock.unlock() }
        func stop() -> [Float] { lock.lock(); defer { values = nil; lock.unlock() }; return values ?? [] }
    }

    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["WHOPRRR_HAL_TESTS"] == "1", "Set WHOPRRR_HAL_TESTS=1")
        deviceID = try XCTUnwrap(HAL.device(uid: uid), "Install the Whoprrr Mic driver").objectID
        let peaks = peaks
        XCTAssertEqual(AudioDeviceCreateIOProcIDWithBlock(&meter, deviceID, nil) { _, input, _, _, _ in
            var peak: Float = 0
            for b in UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)) {
                guard let data = b.mData else { continue }
                let p = data.assumingMemoryBound(to: Float.self)
                for i in 0..<Int(b.mDataByteSize) / 4 { peak = max(peak, abs(p[i])) }
            }
            peaks.add(peak)
        }, noErr)
        XCTAssertEqual(AudioDeviceStart(deviceID, meter), noErr)
    }

    override func tearDown() {
        players.forEach { $0.terminate(); $0.waitUntilExit() }
        players = []
        if let meter { AudioDeviceStop(deviceID, meter); AudioDeviceDestroyIOProcID(deviceID, meter) }
        meter = nil
    }

    private func wait(_ seconds: Double) { Thread.sleep(forTimeInterval: seconds) }

    /// Starts a tone process that begins playing after `delay`, and returns its audio process object.
    private func player(delay: Double) throws -> AudioObjectID {
        let p = Process(), out = Pipe()
        p.executableURL = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("audioprobe")
        p.arguments = ["tone", uid, "\(delay)", "20"]
        p.standardOutput = out
        try p.run()
        players.append(p)
        XCTAssertFalse(out.fileHandleForReading.availableData.isEmpty, "the tone process did not start")
        var address = HAL.address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = p.processIdentifier, object = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        XCTAssertEqual(AudioObjectGetPropertyData(HAL.system, &address, 4, &pid, &size, &object), noErr)
        XCTAssertNotEqual(object, 0)
        return object
    }

    private func chain(_ process: AudioObjectID) throws -> TapChain {
        var mix = MixSettings()
        mix.set("tone", volume: Double(gain), muted: false, name: "Tone")
        let trace = MixerTrace(device: "loopback", rate: 48000, mix: mix)
        let chain = try TapChain(deviceUID: uid, sampleRate: 48000, muted: true, renders: true, profile: .flat,
                                 mix: mix, plan: MixTapPlan(apps: [.init(id: "tone", processes: [process])]),
                                 fadeIn: true, trace: trace, reason: "hardware test", gapStart: nil)
        try chain.start()
        return chain
    }

    private func waitForRender(_ chain: TapChain) {
        let end = Date().addingTimeInterval(1.5)
        while chain.renderedAt == 0, Date() < end { wait(0.002) }
        XCTAssertNotEqual(chain.renderedAt, 0, "the route never rendered")
    }

    private func assertQuiet(_ values: [Float], _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(values.isEmpty, what, file: file, line: line)
        let loud = values.filter { $0 > leak }.count
        XCTAssertEqual(loud, 0, "\(what): \(loud) of \(values.count) cycles at the app's own volume", file: file, line: line)
    }

    func testRouteChangeNeverReturnsTheAppToItsOwnVolume() throws {
        let process = try player(delay: 0)
        wait(0.4)
        peaks.start(); wait(0.3)
        XCTAssertGreaterThan(peaks.stop().max() ?? 0, leak, "the loopback must hear the tone; allow Microphone access")
        var old: TapChain? = try chain(process)
        waitForRender(try XCTUnwrap(old)); wait(0.3)
        for round in 1...5 {
            peaks.start()
            var hold: MuteHold? = try MuteHold(processes: [process], deviceUID: uid)
            old?.stop(reason: "hardware test"); old = nil
            wait(0.2) // longer than the rebuild in the field
            let new = try chain(process)
            waitForRender(new)
            hold = nil
            XCTAssertNil(hold)
            wait(0.2)
            assertQuiet(peaks.stop(), "route change \(round)")
            old = new
        }
        old?.stop(reason: "hardware test")
    }

    func testHoldIsInForceBeforeAnIdleProcessStarts() throws {
        let process = try player(delay: 0.8)
        let hold = try MuteHold(processes: [process], deviceUID: uid)
        XCTAssertTrue(hold.confirmed, "an idle process must not delay the hold")
        peaks.start(); wait(1.4)
        assertQuiet(peaks.stop(), "playback starting under a hold")
        withExtendedLifetime(hold) {}
    }

    func testRouteBuiltWhileIdleHoldsTheAppWhenItStarts() throws {
        let process = try player(delay: 2.5)
        let route = try chain(process)
        wait(1.8)
        peaks.start(); wait(1.4)
        assertQuiet(peaks.stop(), "playback starting on an idle route")
        route.stop(reason: "hardware test")
    }

    func testUnidentifiedAudioOnASharedOnlyRoute() throws {
        var mix = MixSettings()
        mix.set("tone", volume: Double(gain), muted: false, name: "Tone")
        mix.set("closed-mute", volume: 0.8, muted: true, name: "Closed mute")
        mix.set("closed-zero", volume: 0, muted: false, name: "Closed zero")
        let rate = try XCTUnwrap(HAL.get(deviceID, kAudioDevicePropertyNominalSampleRate, Double(0)))
        XCTAssertEqual(rate, 48000, "audioprobe generates its reference tone at 48 kHz")
        var dynamics = OutputDynamicsSettings()
        dynamics.compressor.enabled = true
        dynamics.compressor.thresholdDB = 0
        dynamics.compressor.makeupDB = 6
        dynamics.limiterEnabled = true
        dynamics.ceilingDB = -18
        let trace = MixerTrace(device: "loopback", rate: rate, mix: mix)
        // Keep the source in the shared tap to isolate the interval before it can be attributed.
        let route = try TapChain(deviceUID: uid, sampleRate: rate, muted: true, renders: true, profile: .flat,
                                 dynamics: dynamics, mix: mix, trace: trace, reason: "hardware test", gapStart: nil,
                                 measuresOutputPeak: true)
        try route.start()
        defer { route.stop(reason: "hardware test") }

        func play() throws -> (loopback: [Float], rendered: Float) {
            let probe = Process()
            probe.executableURL = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("audioprobe")
            probe.arguments = ["tone", uid, "0.12", "0.22"]
            probe.standardOutput = FileHandle.nullDevice
            _ = route.takeOutputPeak()
            peaks.start()
            try probe.run()
            probe.waitUntilExit()
            XCTAssertEqual(probe.terminationStatus, 0)
            wait(0.04)
            return (peaks.stop(), route.takeOutputPeak())
        }

        // The makeup takes the 0.1 tone above the limiter ceiling. A pre-effects
        // gain would keep it below the limiter and produce a louder result.
        let wetPeak = Float(pow(10.0, dynamics.ceilingDB / 20))
        let expected = wetPeak * gain
        let tolerance: Float = 0.003
        let rounds = 96
        var loopbackOver = 0, rendererOver = 0, missingOutput = 0, dropoutCycles = 0
        var highestLoopback: Float = 0, highestRenderer: Float = 0
        for _ in 0..<rounds {
            let measurement = try play()
            let loopbackPeak = measurement.loopback.max() ?? 0
            if loopbackPeak > expected + tolerance { loopbackOver += 1 }
            if measurement.rendered > expected + tolerance { rendererOver += 1 }
            if loopbackPeak < expected - tolerance || measurement.rendered < expected - tolerance { missingOutput += 1 }
            // Within the steady tone, flag cycles below the expected level. The
            // first and last partial cycles and silence outside the tone are normal.
            if let first = measurement.loopback.firstIndex(where: { $0 >= expected - tolerance }),
               let last = measurement.loopback.lastIndex(where: { $0 >= expected - tolerance }) {
                dropoutCycles += measurement.loopback[first...last].filter { $0 < expected - tolerance }.count
            }
            highestLoopback = max(highestLoopback, loopbackPeak)
            highestRenderer = max(highestRenderer, measurement.rendered)
        }
        print("SHARED: \(loopbackOver)/\(rounds) loopback starts over level (peak \(highestLoopback)), \(rendererOver)/\(rounds) over renderer level (peak \(highestRenderer)), \(missingOutput) below level, \(dropoutCycles) quiet cycles within tones")
        XCTAssertEqual(loopbackOver, 0)
        XCTAssertEqual(rendererOver, 0)
        XCTAssertEqual(missingOutput, 0)
        XCTAssertEqual(dropoutCycles, 0)

        mix.reset("tone")
        route.updateGains(mix)
        let control = try play()
        XCTAssertEqual(control.loopback.max() ?? 0, wetPeak, accuracy: tolerance)
        XCTAssertEqual(control.rendered, wetPeak, accuracy: tolerance)
    }
}
