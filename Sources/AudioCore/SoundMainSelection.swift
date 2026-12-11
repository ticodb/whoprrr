import Foundation

/// A new macOS default takes precedence over the last picker selection for
/// this session. An explicit picker edit takes precedence over either.
struct SoundMainSelection {
    private var knownPickerUID: String?
    private var knownSystemUID: String?
    private var followedUID: String?
    private var started = false

    mutating func resume(picker: String?, renderer: String) {
        started = true
        knownPickerUID = picker
        knownSystemUID = SoundOutput.uid
        followedUID = renderer
    }

    mutating func select(picker: String?, current: String?, renderer: String?) -> String? {
        if !started || picker != knownPickerUID {
            followedUID = nil
        } else if current != knownSystemUID, current != SoundOutput.uid {
            followedUID = current
        }
        started = true
        knownPickerUID = picker
        knownSystemUID = current
        return followedUID ?? picker ?? (current == SoundOutput.uid ? renderer : current)
    }
}
