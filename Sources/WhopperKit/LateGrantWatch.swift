/// Notices a permission being allowed after work that needs it has already started. macOS does not hand the permission to
/// something built before it was given (a system audio tap stays silent), so whatever was built has to be built again.
public struct LateGrantWatch: Sendable {
    public private(set) var wasMissing = false

    public init() {}

    /// True once, when a permission seen missing is now granted. An unreadable status says nothing either way.
    public mutating func grantArrived(_ status: PermissionStatus) -> Bool {
        switch status {
        case .denied, .notDetermined:
            wasMissing = true
            return false
        case .granted:
            defer { wasMissing = false }
            return wasMissing
        default:
            return false
        }
    }
}
