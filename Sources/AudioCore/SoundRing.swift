import Foundation
import CoreAudio
import CMixerDSP

/// A single read-only attachment. The output IOProc may move between devices
/// without changing the attachment or rewinding its reader.
final class SoundRing {
    static let selector: AudioObjectPropertySelector = 0x77736d78 // 'wsmx'

    enum Failure: Error, CustomStringConvertible {
        case missingProperty, attach(OSStatus), reply, layout, ack(OSStatus), allocation

        var description: String {
            switch self {
            case .missingProperty: "property missing"
            case .attach(let status): "attach status=\(status)"
            case .reply: "invalid attach reply"
            case .layout: "read-only map or layout validation failed"
            case .ack(let status): "ack status=\(status)"
            case .allocation: "reader allocation failed"
            }
        }
    }

    struct Transport {
        var hasProperty: () -> Bool
        var set: (NSDictionary) -> OSStatus
        var get: () -> NSDictionary?
        var map: (String) -> UnsafeRawPointer?
        var unmap: (UnsafeRawPointer) -> Void

        init(device: AudioObjectID) {
            hasProperty = {
                var address = HAL.address(SoundRing.selector)
                return AudioObjectHasProperty(device, &address)
            }
            set = { HAL.set(device, SoundRing.selector, Unmanaged.passUnretained($0)) }
            get = {
                let initial: Unmanaged<CFDictionary>? = nil
                return HAL.get(device, SoundRing.selector, initial)?.map { $0.takeRetainedValue() as NSDictionary }
            }
            map = { name in name.withCString { whoprrr_sound_ring_map($0) } }
            unmap = { whoprrr_sound_ring_unmap($0) }
        }

        init(hasProperty: @escaping () -> Bool, set: @escaping (NSDictionary) -> OSStatus,
             get: @escaping () -> NSDictionary?, map: @escaping (String) -> UnsafeRawPointer?,
             unmap: @escaping (UnsafeRawPointer) -> Void) {
            self.hasProperty = hasProperty
            self.set = set
            self.get = get
            self.map = map
            self.unmap = unmap
        }
    }

    private let transport: Transport
    private let nonce: String
    private let region: UnsafeRawPointer
    let reader: OpaquePointer
    private var detached = false
    private var lastHeartbeat: UInt64?
    private var lastAdvance = DispatchTime.now()

    static func attach(to device: AudioObjectID) throws -> SoundRing {
        let ring = try SoundRing(transport: Transport(device: device))
        MixerTrace.logger.notice("sound route ring attached driver=\(device)")
        return ring
    }

    init(transport: Transport) throws {
        guard transport.hasProperty() else { throw Failure.missingProperty }
        let nonce = UUID().uuidString
        func set(_ op: String) -> OSStatus { transport.set(["op": op, "nonce": nonce]) }
        let attached = set("attach")
        guard attached == noErr else { throw Failure.attach(attached) }
        var ready = false
        defer { if !ready { _ = set("detach") } }
        guard let reply = transport.get(), reply["nonce"] as? String == nonce,
              let name = reply["name"] as? String, name.utf8.count == Int(WhoprrrSoundRingNameLength),
              name.utf8.first == 47, name.utf8.dropFirst().allSatisfy({ (97...122).contains($0) || (50...55).contains($0) })
        else { throw Failure.reply }
        guard let region = transport.map(name) else { throw Failure.layout }
        defer { if !ready { transport.unmap(region) } }
        let ack = set("ack")
        guard ack == noErr else { throw Failure.ack(ack) }
        guard let reader = whoprrr_sound_ring_reader_create(region) else { throw Failure.allocation }
        self.transport = transport
        self.nonce = nonce
        self.region = region
        self.reader = reader
        ready = true
    }

    var status: WhoprrrSoundRingStatus { whoprrr_sound_ring_status(region) }

    func isUsable(now: DispatchTime = .now()) -> Bool {
        guard !detached else { return false }
        let status = status
        if status.revoked {
            logLost("revoked")
            return false
        }
        if !status.running || lastHeartbeat != status.heartbeat {
            lastHeartbeat = status.heartbeat
            lastAdvance = now
        }
        if now >= lastAdvance + .milliseconds(1250) {
            logLost("writer stalled")
            return false
        }
        return true
    }

    private var loggedLoss = false
    private func logLost(_ reason: String) {
        guard !loggedLoss else { return }
        loggedLoss = true
        MixerTrace.logger.notice("sound route ring lost reason=\(reason, privacy: .public)")
    }

    func detach() {
        guard !detached else { return }
        detached = true
        let status = transport.set(["op": "detach", "nonce": nonce])
        MixerTrace.logger.notice("sound route ring detach status=\(status)")
    }

    deinit {
        detach()
        whoprrr_sound_ring_reader_destroy(reader)
        transport.unmap(region)
    }
}
