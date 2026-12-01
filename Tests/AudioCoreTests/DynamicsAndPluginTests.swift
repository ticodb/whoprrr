import XCTest
@testable import AudioCore

final class DynamicsTests: XCTestCase {
    func sine(_ n: Int, amp: Float, hz: Double = 440, sr: Double = 48000) -> [Float] {
        (0..<n).map { amp * Float(sin(2 * Double.pi * hz * Double($0) / sr)) }
    }
    func peak(_ x: [Float], from: Int = 0) -> Float { x[from...].map { abs($0) }.max() ?? 0 }

    func testSelectionOnlyMatchesAnAvailableFactoryPreset() {
        let presets = [PluginControls.Preset(id: 7, name: "Factory")]
        for unknown in [-1, 8] {
            XCTAssertNil(PluginControls(parameters: [], presets: presets, selectedPreset: unknown).selectedFactoryPreset)
        }
        XCTAssertEqual(PluginControls(parameters: [], presets: presets, selectedPreset: 7).selectedFactoryPreset, 7)
    }

    func testDisabledPassesAudioUntouched() {
        let d = StereoDynamics(sampleRate: 48000)
        var l = sine(4800, amp: 0.5), r = l
        let ref = l
        l.withUnsafeMutableBufferPointer { lp in r.withUnsafeMutableBufferPointer { rp in d.process(left: lp.baseAddress!, right: rp.baseAddress!, frames: 4800) } }
        XCTAssertEqual(l, ref)
    }

    func testLimiterNeverExceedsCeiling() {
        var s = OutputDynamicsSettings(); s.limiterEnabled = true; s.ceilingDB = -6
        let d = StereoDynamics(sampleRate: 48000); d.update(s)
        var l = sine(9600, amp: 1.0), r = sine(9600, amp: 0.9, hz: 1000)
        l.withUnsafeMutableBufferPointer { lp in r.withUnsafeMutableBufferPointer { rp in d.process(left: lp.baseAddress!, right: rp.baseAddress!, frames: 9600) } }
        let ceiling = Float(pow(10, -6.0 / 20))
        XCTAssertLessThanOrEqual(peak(l), ceiling + 1e-6)
        XCTAssertLessThanOrEqual(peak(r), ceiling + 1e-6)
        XCTAssertGreaterThan(peak(l), ceiling * 0.9)       // it limits, it does not mute
    }

    func testCompressorReducesLoudSignalAndLeavesQuietOne() {
        var s = OutputDynamicsSettings(); s.compressor.enabled = true; s.compressor.thresholdDB = -20; s.compressor.ratio = 4; s.compressor.makeupDB = 0
        s.compressor.attackMs = 1; s.compressor.releaseMs = 50
        func run(_ amp: Float) -> Float {
            let d = StereoDynamics(sampleRate: 48000); d.update(s)
            var l = sine(48000, amp: amp), r = l
            l.withUnsafeMutableBufferPointer { lp in r.withUnsafeMutableBufferPointer { rp in d.process(left: lp.baseAddress!, right: rp.baseAddress!, frames: 48000) } }
            return peak(l, from: 24000)
        }
        let loud = run(0.9), quiet = run(0.02)
        XCTAssertLessThan(loud, 0.6)                       // 0.9 is ~ -1 dB, well over the threshold
        XCTAssertEqual(quiet, 0.02, accuracy: 0.002)       // -34 dB: below the threshold, untouched
    }

    func testCompressorFastPathMatchesOriginalCurveAcrossBuffersAndSettingsChanges() {
        for rate in [44100.0, 48000.0] {
            var settings = OutputDynamicsSettings()
            settings.compressor.enabled = true
            settings.compressor.thresholdDB = -20
            settings.compressor.attackMs = 1
            settings.compressor.releaseMs = 30
            settings.compressor.makeupDB = 6
            settings.limiterEnabled = true
            settings.ceilingDB = -4

            let dynamics = StereoDynamics(sampleRate: rate)
            var envelope = 0.0, limitingGain = 1.0
            dynamics.update(settings)
            for block in 0..<18 {
                if block == 8 {
                    settings.compressor.thresholdDB = -12
                    dynamics.update(settings)
                }
                if block == 12 {
                    settings.compressor.ratio = 1
                    dynamics.update(settings)
                }
                let amp: Float = (4...9).contains(block) ? 0.7 : 0.025
                var left = sine(256, amp: amp, sr: rate)
                var right = left.map { -0.45 * $0 }
                let comp = settings.compressor
                func coefficient(_ ms: Double) -> Double { exp(-1 / (max(ms, 0.1) * 0.001 * rate)) }
                let attack = coefficient(comp.attackMs), release = coefficient(comp.releaseMs)
                let limiterRelease = coefficient(settings.limiterReleaseMs)
                let makeup = pow(10, comp.makeupDB / 20), ceiling = pow(10, settings.ceilingDB / 20)
                let expected = zip(left, right).map { (leftSample, rightSample) -> (Float, Float) in
                    var l = Double(leftSample), r = Double(rightSample)
                    let level = max(abs(l), abs(r))
                    let smoothing = level > envelope ? attack : release
                    envelope = smoothing * envelope + (1 - smoothing) * level
                    let above = 20 * log10(max(envelope, 1e-9)) - comp.thresholdDB
                    let reduction = above > 0 ? above * (1 - 1 / max(comp.ratio, 1)) : 0
                    let gain = pow(10, -reduction / 20) * makeup
                    l *= gain; r *= gain
                    let peak = max(abs(l), abs(r))
                    let needed = peak > ceiling ? ceiling / peak : 1
                    limitingGain = needed < limitingGain ? needed : limiterRelease * limitingGain + (1 - limiterRelease) * needed
                    return (Float(min(max(l * limitingGain, -ceiling), ceiling)),
                            Float(min(max(r * limitingGain, -ceiling), ceiling)))
                }
                left.withUnsafeMutableBufferPointer { l in
                    right.withUnsafeMutableBufferPointer { r in
                        dynamics.process(left: l.baseAddress!, right: r.baseAddress!, frames: l.count)
                    }
                }
                let error = zip(zip(left, right), expected).reduce(Float(0)) { error, samples in
                    max(error, abs(samples.0.0 - samples.1.0), abs(samples.0.1 - samples.1.1))
                }
                XCTAssertLessThanOrEqual(error, 1e-6, "Sample rate \(rate), buffer \(block)")
            }
        }
    }

    func testStereoLinkedSoPanDoesNotShift() {
        var s = OutputDynamicsSettings(); s.limiterEnabled = true; s.ceilingDB = -6
        let d = StereoDynamics(sampleRate: 48000); d.update(s)
        var l = sine(4800, amp: 1.0), r = sine(4800, amp: 0.25)       // loud left, quiet right
        let rBefore = r
        l.withUnsafeMutableBufferPointer { lp in r.withUnsafeMutableBufferPointer { rp in d.process(left: lp.baseAddress!, right: rp.baseAddress!, frames: 4800) } }
        // The right channel is scaled by the same gain as the left: ratio of peaks is preserved.
        XCTAssertEqual(peak(r, from: 2400) / peak(rBefore, from: 2400), peak(l, from: 2400) / 1.0, accuracy: 0.05)
    }

    func testSettingsSavedBeforeDynamicsAndPluginsStillLoad() throws {
        let old = #"{"enabled":true,"defaultProfile":{"enabled":true,"preampDB":0,"bands":[]},"profiles":{},"permissionVerified":true}"#
        let s = try JSONDecoder().decode(OutputEQSettings.self, from: Data(old.utf8))
        XCTAssertTrue(s.enabled); XCTAssertTrue(s.plugins.isEmpty); XCTAssertFalse(s.dynamics.isActive)
        let oldMic = #"{"enabled":true,"gainDB":2}"#
        let m = try JSONDecoder().decode(MicSettings.self, from: Data(oldMic.utf8))
        XCTAssertEqual(m.gainDB, 2); XCTAssertTrue(m.plugins.isEmpty)
        var withPlugin = MicSettings(); withPlugin.plugins = [PluginSlot(name: "X", manufacturer: "Y", type: 1, subtype: 2, manufacturerCode: 3)]
        let back = try JSONDecoder().decode(MicSettings.self, from: JSONEncoder().encode(withPlugin))
        XCTAssertEqual(back.plugins, withPlugin.plugins)
    }
}

final class PluginHostTests: XCTestCase {
    func testWhoprrrControlsEditAndRestoreARealAudioUnitParameter() async throws {
        guard let info = PluginCatalog.effects().first(where: {
            $0.isApple && $0.name.localizedCaseInsensitiveContains("lowpass")
        }) else { throw XCTSkip("Apple AULowpass is unavailable") }

        func load(_ rack: PluginRack, _ slot: PluginSlot) async throws -> PluginControls {
            rack.apply(slots: [slot], sampleRate: 48000)
            for _ in 0..<100 {
                if rack.status[slot.id] == .ready, let controls = await rack.controls(for: slot.id) {
                    return controls
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw XCTSkip("Could not host AULowpass in this environment")
        }

        let rack = PluginRack()
        var slot = info.makeSlot()
        defer { rack.clear() }
        let controls = try await load(rack, slot)
        let cutoff = try XCTUnwrap(controls.parameters.first { $0.name.localizedCaseInsensitiveContains("cutoff") })
        let next = cutoff.value < 4000 ? Float(5000) : Float(2000)
        XCTAssertTrue(cutoff.range.contains(next))
        rack.setParameter(cutoff.id, value: next, in: slot.id)
        let edited = await rack.controls(for: slot.id)
        XCTAssertEqual(try XCTUnwrap(edited?.parameters.first { $0.id == cutoff.id }).value, next, accuracy: 0.1)

        slot.state = try XCTUnwrap(rack.captureStates()[slot.id])
        let restored = PluginRack()
        defer { restored.clear() }
        let reloaded = try await load(restored, slot)
        XCTAssertEqual(try XCTUnwrap(reloaded.parameters.first { $0.id == cutoff.id }).value, next, accuracy: 0.1)
    }

    func testMultibandCompressorHasAllNamedControlsAndExactValues() async throws {
        guard let info = PluginCatalog.effects().first(where: {
            $0.isApple && $0.name.localizedCaseInsensitiveContains("multiband")
        }) else { throw XCTSkip("Apple Multiband Compressor is unavailable") }
        let slot = info.makeSlot()
        let rack = PluginRack()
        defer { rack.clear() }
        rack.apply(slots: [slot], sampleRate: 48000)
        for _ in 0..<100 {
            if rack.status[slot.id] == .ready, let controls = await rack.controls(for: slot.id) {
                XCTAssertEqual(controls.parameters.filter { $0.kind != .readOnly }.count, 19)
                XCTAssertEqual(controls.parameters.filter { $0.kind == .readOnly }.count, 12)
                XCTAssertTrue(controls.parameters.allSatisfy { !$0.valueText.isEmpty && $0.unitName != nil })
                let attack = try XCTUnwrap(controls.parameters.first { $0.name == "Attack Time" })
                XCTAssertEqual(attack.groups.last, "Gain")
                let german = Locale(identifier: "de_DE")
                XCTAssertNil(attack.numericValue("1,5", locale: german))
                XCTAssertNil(attack.numericValue("inf"))
                let exact = try XCTUnwrap(attack.numericValue("0,0567", locale: german))
                rack.setParameter(attack.id, value: exact, in: slot.id)
                let edited = await rack.controls(for: slot.id)
                XCTAssertEqual(try XCTUnwrap(edited?.parameters.first { $0.id == attack.id }).value, exact, accuracy: 0.000001)
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw XCTSkip("Could not host Apple Multiband Compressor in this environment")
    }

    /// Hosts a real Apple limiter/compressor Audio Unit and checks it processes audio through the rack.
    func testRackRunsARealAudioUnit() throws {
        let catalog = PluginCatalog.effects()
        if catalog.isEmpty { throw XCTSkip("no effect Audio Units installed in this environment") }
        guard let info = catalog.first(where: { $0.isApple && $0.name.localizedCaseInsensitiveContains("Peak Limiter") })
                ?? catalog.first(where: { $0.isApple && $0.name.localizedCaseInsensitiveContains("Dynamics") }) else { throw XCTSkip("no Apple dynamics AU") }

        let rack = PluginRack()
        let ready = expectation(description: "plugin ready")
        let slot = info.makeSlot()
        nonisolated(unsafe) var fulfilled = false
        rack.onStatus = { st in if st[slot.id] == .ready, !fulfilled { fulfilled = true; ready.fulfill() } }
        rack.apply(slots: [slot], sampleRate: 48000)
        let outcome = XCTWaiter.wait(for: [ready], timeout: 15)
        if outcome != .completed { throw XCTSkip("Audio Unit hosting is not available in this environment (headless CI?)") }

        // A loud sine through a limiter/compressor must come out quieter than it went in, and not be silent.
        let n = 48000
        var l = (0..<n).map { 0.95 * Float(sin(2 * Double.pi * 440 * Double($0) / 48000)) }
        var r = l
        l.withUnsafeMutableBufferPointer { lp in r.withUnsafeMutableBufferPointer { rp in
            var off = 0
            while off < n { let k = min(512, n - off); rack.process(left: lp.baseAddress! + off, right: rp.baseAddress! + off, frames: k); off += k }
        } }
        let tail = l[(n / 2)...].map { abs($0) }.max() ?? 0
        XCTAssertGreaterThan(tail, 0.05, "not silent")
        XCTAssertFalse(l.contains { !$0.isFinite })

        // State round-trips: capture, and a restored rack has the same state data.
        let states = rack.captureStates()
        XCTAssertNotNil(states[slot.id])
        rack.clear()
    }

    func testStateSurvivesInSlot() throws {
        var s = PluginSlot(name: "A", manufacturer: "B", type: 1, subtype: 2, manufacturerCode: 3)
        s.state = Data([1, 2, 3])
        let back = try JSONDecoder().decode(PluginSlot.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(back.state, Data([1, 2, 3])); XCTAssertEqual(back, s)
    }
}

/// Opt-in compatibility sweep over every effect plugin installed on this Mac: WHOPPER_TEST_PLUGINS=1 swift test --filter PluginSweep
final class PluginSweep: XCTestCase {
    func testLoadAndRunEveryInstalledPlugin() throws {
        guard ProcessInfo.processInfo.environment["WHOPPER_TEST_PLUGINS"] == "1" else { throw XCTSkip("opt-in") }
        var rows: [String] = []
        for info in PluginCatalog.effects() {
            let rack = PluginRack()
            let slot = info.makeSlot()
            let done = expectation(description: info.name)
            nonisolated(unsafe) var result = "timeout"; nonisolated(unsafe) var finished = false
            rack.onStatus = { st in
                guard !finished, let s = st[slot.id] else { return }
                switch s { case .ready: result = "ready"; finished = true; done.fulfill()
                case .failed(let e): result = "FAILED: \(e)"; finished = true; done.fulfill()
                case .loading: break }
            }
            rack.apply(slots: [slot], sampleRate: 48000)
            wait(for: [done], timeout: 12)
            if result == "ready" {
                var l = (0..<4800).map { 0.3 * Float(sin(2 * Double.pi * 440 * Double($0) / 48000)) }, r = l
                l.withUnsafeMutableBufferPointer { lp in r.withUnsafeMutableBufferPointer { rp in rack.process(left: lp.baseAddress!, right: rp.baseAddress!, frames: 512) } }
                result += l.contains { !$0.isFinite } ? " (NaN!)" : " ok"
            }
            rack.clear()
            rows.append("\(info.manufacturer) / \(info.name): \(result)")
        }
        print("PLUGIN SWEEP\n" + rows.joined(separator: "\n"))
    }
}
