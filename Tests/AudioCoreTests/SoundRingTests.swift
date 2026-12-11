import XCTest
import CoreAudio
import CMixerDSP
import CSoundRingFixtures
@testable import AudioCore

final class SoundRingTests: XCTestCase {
    private final class Fixture: @unchecked Sendable {
        let region: UnsafeMutableRawPointer
        let reader: OpaquePointer
        let left = UnsafeMutablePointer<Float>.allocate(capacity: 512)
        let right = UnsafeMutablePointer<Float>.allocate(capacity: 512)
        let call = UnsafeMutablePointer<Float>.allocate(capacity: 1024)

        init() {
            region = sound_ring_fixture_create()!
            reader = whoprrr_sound_ring_reader_create(region)!
            whoprrr_sound_ring_configure(reader, 48_000, 512, 512)
        }

        func write(_ start: Int, _ count: Int, frequency: Double = 0) {
            sound_ring_fixture_write(region, Int64(start), UInt32(count), 512, frequency)
        }

        func render(_ frames: UInt32 = 512, scalar: Double = 1) -> Int {
            Int(whoprrr_sound_ring_render(reader, scalar, left, right, call, frames))
        }

        var stats: WhoprrrSoundRingStats { whoprrr_sound_ring_stats(reader) }

        deinit {
            whoprrr_sound_ring_reader_destroy(reader)
            sound_ring_fixture_destroy(region)
            left.deallocate()
            right.deallocate()
            call.deallocate()
        }
    }

    func testUnityIsExactAndOutputMoveKeepsCursor() {
        let ring = Fixture()
        ring.write(0, 2_048)
        XCTAssertEqual(ring.render(), 512)
        XCTAssertEqual(ring.left[0], 0) // New epoch fades in.
        XCTAssertEqual(ring.left[511], 1_279)
        ring.write(2_048, 512)
        XCTAssertEqual(ring.render(), 512)
        for i in 0..<512 {
            let expected = Float(1_280 + i)
            XCTAssertEqual(ring.left[i], expected)
            XCTAssertEqual(ring.right[i], -expected)
            XCTAssertEqual(ring.call[2 * i], 0.25 * expected)
            XCTAssertEqual(ring.call[2 * i + 1], 0.5 * expected)
        }
        whoprrr_sound_ring_configure(ring.reader, 48_000, 256, 512)
        ring.write(2_560, 512)
        XCTAssertEqual(ring.render(256), 256)
        XCTAssertEqual(ring.left[0], 1_792)
        XCTAssertEqual(whoprrr_sound_ring_delay(ring.reader), 1_032)
    }

    func testUnderflowDoesNotReplayAndStopDrainsThePublishedTail() {
        let ring = Fixture()
        XCTAssertEqual(ring.render(), 0)
        ring.write(0, 2_048)
        XCTAssertEqual(ring.render(), 512)
        XCTAssertEqual(ring.render(), 512)
        let short = ring.render()
        XCTAssertGreaterThan(short, 0)
        XCTAssertLessThan(short, 512)
        XCTAssertGreaterThan(ring.stats.underflowFrames, 0)
        let last = ring.left[short - 1]
        XCTAssertEqual(ring.render(), 0)
        ring.write(2_048, 512)
        XCTAssertGreaterThan(ring.render(), 0)
        XCTAssertGreaterThan(ring.left[0], last)
        sound_ring_fixture_stop(ring.region)
        _ = ring.render()
        _ = ring.render()
        XCTAssertEqual(ring.render(), 0)
    }

    func testLappedRegionRejectsOldSamplesAndEpochAndRevokeGatePlayback() {
        let ring = Fixture()
        ring.write(0, 2_048)
        XCTAssertEqual(ring.render(), 512)
        // The writer has started reusing slots without publishing its new end.
        sound_ring_fixture_invalidate(ring.region, 2_048)
        XCTAssertEqual(ring.render(), 0)
        ring.write(2_048, 17_000)
        XCTAssertEqual(ring.render(), 0)
        XCTAssertGreaterThan(ring.stats.overrunFrames, 0)
        XCTAssertEqual(ring.render(), 512)
        XCTAssertGreaterThan(ring.left[511], 17_000)
        sound_ring_fixture_reset(ring.region, 30_000)
        XCTAssertFalse(whoprrr_sound_ring_can_play(ring.reader))
        XCTAssertEqual(ring.render(), 0)
        ring.write(30_000, 2_048)
        XCTAssertEqual(ring.render(), 512)
        XCTAssertEqual(ring.left[0], 0)
        XCTAssertEqual(ring.stats.epochChanges, 1)
        sound_ring_fixture_revoke(ring.region)
        XCTAssertFalse(whoprrr_sound_ring_can_play(ring.reader))
        XCTAssertEqual(ring.render(), 0)
    }

    func testDriftingClocksConvergeWithoutDroppingFrames() {
        for ppm in [-500.0, -50, 50, 500] {
            let ring = Fixture()
            let clock = 1 + ppm / 1_000_000
            var end = 2_048
            ring.write(0, end)
            var fillTotal = 0
            var fillSamples = 0
            for callback in 0..<8_000 {
                let available = 2_048 + Int(Double(callback * 512) * clock)
                if available > end {
                    ring.write(end, available - end, frequency: 1_000)
                    end = available
                }
                if ring.render() != 512 { return XCTFail("Short read at \(ppm) ppm in callback \(callback)") }
                if callback >= 5_000 {
                    let stats = ring.stats
                    XCTAssertEqual(stats.underflowFrames, 0)
                    XCTAssertEqual(stats.overrunFrames, 0)
                    fillTotal += Int(stats.fillFrames)
                    fillSamples += 1
                }
            }
            XCTAssertLessThan(abs(fillTotal / fillSamples - 1_280), 40, "steady-state fill at \(ppm) ppm")
            XCTAssertEqual(ring.stats.overrunFrames, 0)
        }
    }

    func testDriverCycleJitterDoesNotStarveTheReader() {
        let ring = Fixture()
        var end = 2_048
        ring.write(0, end)
        for callback in 0..<2_500 {
            // At 500 ppm, a 512-frame writer cycle shifts past the output
            // callback every 2,000 cycles. The fill guard covers this step.
            let available = 2_048 + Int(Double(callback) * 0.9995) * 512
            if available > end {
                ring.write(end, available - end)
                end = available
            }
            if ring.render() != 512 { return XCTFail("Short read in callback \(callback)") }
        }
        XCTAssertEqual(ring.stats.underflowFrames, 0)
    }

    func testSincQualityAndRatioChanges() {
        for frequency in [1_000.0, 10_000] {
            for ppm in [-200.0, 200] {
                let ring = Fixture()
                var end = 2_048
                ring.write(0, end, frequency: frequency)
                var position = 768.0
                var sourceEnd = Double(end)
                var squaredError = 0.0
                var signal = 0.0
                var previous: Float?
                for block in 0..<70 {
                    let scalar = 1 + (block < 35 ? ppm : -ppm) / 1_000_000
                    XCTAssertEqual(ring.render(scalar: scalar), 512)
                    for i in 0..<512 {
                        let actual = ring.left[i]
                        if block > 0 {
                            let expected = sin((position + Double(i) * scalar) * 2 * .pi * frequency / 48_000)
                            squaredError += pow(Double(actual) - expected, 2)
                            signal += expected * expected
                            if frequency == 1_000, let previous, abs(actual - previous) > 0.14 {
                                return XCTFail("Discontinuity at \(ppm) ppm")
                            }
                        }
                        previous = actual
                    }
                    position += 512 * scalar
                    sourceEnd += 512 * scalar
                    let next = Int(sourceEnd.rounded())
                    ring.write(end, next - end, frequency: frequency)
                    end = next
                }
                let signalToError = 10 * log10(signal / squaredError)
                XCTAssertGreaterThan(signalToError, frequency == 1_000 ? 75 : 55, "\(frequency) Hz, \(ppm) ppm")
            }
        }
    }

    func testConcurrentNumberedFramesStayInOrderAcrossWraps() {
        let ring = Fixture()
        ring.write(0, 2_048)
        let writer = DispatchGroup()
        writer.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            for start in stride(from: 2_048, to: 1_026_048, by: 512) {
                ring.write(start, 512)
                if start % 4096 == 0 { Thread.sleep(forTimeInterval: 0.000_050) }
            }
            writer.leave()
        }
        var previous: Float = 0
        var delivered = 0
        for callback in 0..<3_000 {
            let count = ring.render()
            // Ignore the fade on each position recovery. In a stable window the
            // numbered samples are monotonic and all four channels agree.
            if count == 512 {
                let last = ring.left[511]
                guard last > previous else { return XCTFail("Replayed data in callback \(callback)") }
                previous = last
                for i in 481..<512 {
                    if ring.left[i] <= ring.left[i - 1] || ring.right[i] != -ring.left[i]
                        || ring.call[2 * i] != ring.left[i] * 0.25 || ring.call[2 * i + 1] != ring.left[i] * 0.5 {
                        return XCTFail("Stale or mismatched frame in callback \(callback)")
                    }
                }
                delivered += count
            }
            if count == 0 { Thread.sleep(forTimeInterval: 0.000_030) }
        }
        writer.wait()
        XCTAssertGreaterThan(delivered, 2_048)
    }

    func testHandshakeFallbackRevocationAndRestart() throws {
        let fixture = Fixture()
        var requests: [String] = []
        var nonce = ""
        var present = false
        var permitted = true
        var validLayout = true
        var goodAck = true
        var unmaps = 0
        let transport = SoundRing.Transport(
            hasProperty: { present },
            set: { values in
                let op = values["op"] as! String
                requests.append(op)
                if op == "attach" {
                    nonce = values["nonce"] as! String
                    return permitted ? noErr : kAudioHardwareIllegalOperationError
                }
                return op == "ack" && !goodAck ? kAudioHardwareIllegalOperationError : noErr
            },
            get: { ["nonce": nonce, "name": "/" + String(repeating: "a", count: 24)] },
            map: { _ in validLayout ? UnsafeRawPointer(fixture.region) : nil },
            unmap: { _ in unmaps += 1 }
        )
        XCTAssertThrowsError(try SoundRing(transport: transport))
        XCTAssertEqual(requests, [])
        present = true
        permitted = false
        XCTAssertThrowsError(try SoundRing(transport: transport))
        XCTAssertEqual(requests, ["attach"])
        permitted = true
        validLayout = false
        XCTAssertThrowsError(try SoundRing(transport: transport))
        XCTAssertEqual(Array(requests.suffix(2)), ["attach", "detach"])
        validLayout = true
        goodAck = false
        XCTAssertThrowsError(try SoundRing(transport: transport))
        XCTAssertEqual(Array(requests.suffix(3)), ["attach", "ack", "detach"])
        XCTAssertEqual(unmaps, 1)

        goodAck = true
        let ring = try SoundRing(transport: transport)
        let firstNonce = nonce
        let now = DispatchTime.now()
        XCTAssertTrue(ring.isUsable(now: now))
        XCTAssertFalse(ring.isUsable(now: now + .seconds(2)))
        fixture.write(0, 512)
        XCTAssertTrue(ring.isUsable(now: now + .seconds(2)))
        sound_ring_fixture_revoke(fixture.region)
        XCTAssertFalse(ring.isUsable(now: now + .seconds(2)))
        ring.detach()
        let newFixture = Fixture()
        var restarted = transport
        restarted.map = { _ in UnsafeRawPointer(newFixture.region) }
        let replacement = try SoundRing(transport: restarted)
        XCTAssertNotEqual(nonce, firstNonce)
        XCTAssertTrue(replacement.isUsable())
    }

    func testMissingAttachReplyIsReadOnceAndDetached() {
        var reads = 0
        var writes: [String] = []
        let transport = SoundRing.Transport(
            hasProperty: { true },
            set: { values in
                writes.append(values["op"] as! String)
                return noErr
            },
            get: { reads += 1; return nil },
            map: { _ in XCTFail("Missing reply must not be mapped"); return nil },
            unmap: { _ in XCTFail("Nothing was mapped") }
        )
        XCTAssertThrowsError(try SoundRing(transport: transport))
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(writes, ["attach", "detach"])
    }

    func testOnlyQAUsesReadbackOverrides() {
        for override in ["tap", "driverInput", "old"] {
            XCTAssertEqual(SoundReadback.preferred(isQA: false, override: override), .sharedRing)
        }
        XCTAssertEqual(SoundReadback.preferred(isQA: true, override: "tap"), .tap)
        XCTAssertEqual(SoundReadback.preferred(isQA: true, override: "driverInput"), .driverInput)
        XCTAssertEqual(SoundReadback.preferred(isQA: true, override: nil), .sharedRing)
    }
}
