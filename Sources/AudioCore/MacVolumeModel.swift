import Combine
import Foundation

public struct MacVolumeState: Equatable, Sendable {
    public var deviceID: UInt32?
    public var volume: Double?
    public var muted: Bool?

    public init(deviceID: UInt32? = nil, volume: Double? = nil, muted: Bool? = nil) {
        self.deviceID = deviceID
        self.volume = volume
        self.muted = muted
    }
}

/// One observation of the default output. Deliver snapshots on the main actor and finish a
/// volume write after delivering its readback, even if the output changed or rejected the write.
public protocol MacVolumeControlling {
    func observe(_ update: @escaping @MainActor (MacVolumeState) -> Void) -> AnyCancellable
    func setVolume(_ value: Double, on deviceID: UInt32, finished: @escaping @MainActor () -> Void)
    func toggleMute(on deviceID: UInt32)
}

@MainActor
public final class MacVolumeModel: ObservableObject {
    @Published public private(set) var state = MacVolumeState()

    private let control: MacVolumeControlling
    private let now: () -> TimeInterval
    private var observation: AnyCancellable?
    private var observationID: UUID?
    private var output = MacVolumeState()
    private var isEditing = false
    private var drag: Drag?

    private struct Drag {
        let deviceID: UInt32
        var preview: Double?
        var pending: Double?
        var lastWrite: TimeInterval?
        var writeID: UUID?
    }

    public init(control: MacVolumeControlling, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.control = control
        self.now = now
    }

    public func start() {
        guard observation == nil else { return }
        let id = UUID()
        observationID = id
        observation = control.observe { [weak self] output in
            guard let self, self.observationID == id else { return }
            self.output = output
            if output.deviceID != self.drag?.deviceID || output.volume == nil { self.drag = nil }
            self.publish()
        }
    }

    public func stop() {
        observationID = nil
        observation?.cancel()
        observation = nil
        isEditing = false
        drag = nil
        output = MacVolumeState()
        publish()
    }

    public func editingChanged(_ editing: Bool) {
        guard editing != isEditing else { return }
        isEditing = editing
        if editing {
            if let deviceID = output.deviceID, output.volume != nil { drag = Drag(deviceID: deviceID) }
        } else {
            writePending(at: now())
            if drag?.writeID == nil { drag = nil }
            publish()
        }
    }

    public func setVolume(_ value: Double) {
        guard value.isFinite else { return }
        let discrete = !isEditing
        if discrete { editingChanged(true) }
        defer { if discrete { editingChanged(false) } }
        guard var drag else { return }
        let level = min(max(value, 0), 1)
        guard level != (drag.preview ?? output.volume) else { return }
        drag.preview = level
        drag.pending = level
        self.drag = drag
        publish()
        let time = now()
        // Follow the gesture locally and cap HAL writes at 30 Hz, with a final write on release.
        if drag.lastWrite.map({ time - $0 >= 1.0 / 30 }) ?? true { writePending(at: time) }
    }

    public func toggleMute() {
        guard let deviceID = output.deviceID, output.volume != nil, output.muted != nil else { return }
        control.toggleMute(on: deviceID)
    }

    private func writePending(at time: TimeInterval) {
        guard var drag, let level = drag.pending else { return }
        let id = UUID()
        drag.pending = nil
        drag.lastWrite = time
        drag.writeID = id
        self.drag = drag
        control.setVolume(level, on: drag.deviceID) { [weak self] in
            guard let self, self.drag?.writeID == id else { return }
            self.drag?.writeID = nil
            if !self.isEditing { self.drag = nil }
            self.publish()
        }
    }

    private func publish() {
        var visible = output
        if let preview = drag?.preview { visible.volume = preview }
        if visible != state { state = visible }
    }
}
