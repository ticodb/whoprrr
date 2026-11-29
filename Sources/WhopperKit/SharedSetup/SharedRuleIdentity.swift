import Foundation

/// Older versions preserve rule IDs when saving but omit fields they do not know.
public enum SharedRuleIdentity {
    private static let signature: [UInt8] = [0x57, 0x48, 0x4F, 0x50]  // WHOP

    /// A custom (version 8) UUID keeps the rule recognizable after an older app saves it.
    public static func mark(_ id: UUID = UUID()) -> UUID {
        var bytes = id.uuid
        withUnsafeMutableBytes(of: &bytes) { buffer in
            for (index, byte) in signature.enumerated() { buffer[index] = byte }
            buffer[6] = (buffer[6] & 0x0F) | 0x80
            buffer[8] = (buffer[8] & 0x3F) | 0x80
        }
        return UUID(uuid: bytes)
    }

    public static func isMarked(_ id: UUID) -> Bool {
        var bytes = id.uuid
        return withUnsafeBytes(of: &bytes) { buffer in
            buffer[6] >> 4 == 8 && buffer.prefix(signature.count).elementsEqual(signature)
        }
    }
}
