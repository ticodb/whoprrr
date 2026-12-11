import AudioCore
import DisplayCore

struct DisplayVolumeLink {
    let target: DisplayTarget
    let canOpen: Bool

    static func match(volume: MacVolumeState, defaultOutput: AudioDeviceInfo?,
                      soundState: OutputEQEngine.SoundState, devices: [AudioDeviceInfo],
                      snapshot: DisplayController.Snapshot, reportedVolumeOn: DisplayTarget?) -> Self? {
        guard volume.volume == nil, let defaultOutput, defaultOutput.objectID == volume.deviceID else { return nil }
        let output: AudioDeviceInfo
        if defaultOutput.uid == SoundOutput.uid {
            let physicalUID: String
            switch soundState {
            case .running(_, let uid), .waitingToReturn(_, let uid): physicalUID = uid
            default: return nil
            }
            guard let physical = devices.first(where: { $0.uid == physicalUID }) else { return nil }
            output = physical
        } else {
            output = defaultOutput
        }
        guard output.transport == .displayPort || output.transport == .hdmi else { return nil }

        // Count every matching external display before considering which ones can answer DDC.
        let matches = snapshot.displays.filter { !$0.isBuiltIn && $0.identity.productName == output.name }
        guard matches.count == 1, let display = matches.first, display.hasEndpoint else { return nil }
        let target = DisplayTarget(uuid: display.uuid, identity: display.identity, generation: snapshot.generation)
        return Self(target: target, canOpen: target == reportedVolumeOn)
    }
}
