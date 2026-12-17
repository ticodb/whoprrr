import Foundation
import WhopperKit

/// Hardware-level key remaps via `/usr/bin/hidutil`. Used for Caps Lock and modifier keys, which an event tap
/// cannot remap cleanly. Keep a write-ahead record so a crash cannot make our own remaps the next baseline.
public final class HIDUtil: @unchecked Sendable {
    public static let shared = HIDUtil()
    typealias Runner = ([String]) -> (ok: Bool, out: String)
    private let run: Runner
    private let directory: URL
    private let lock = NSLock()
    private var owner: Int32 = -1
    private var overridden = Set<HIDMapping>()
    private var record: URL { directory.appendingPathComponent("hid-recovery.json") }
    private struct Change: Codable {
        let before: [HIDMapping]
        let applied: [HIDMapping]

        func undo(in live: [HIDMapping]) -> [HIDMapping] {
            let ours = Set(applied).intersection(live)
            let kept = live.filter { !ours.contains($0) }
            let freed = Set(ours.map(\.src)).subtracting(kept.map(\.src))
            return kept + before.filter { freed.contains($0.src) }
        }
    }

    public convenience init() {
        self.init(directory: JSONStore<InputSettings>.directory(), run: Self.execute)
    }

    init(directory: URL, run: @escaping Runner) {
        self.directory = directory
        self.run = run
    }

    private static func execute(_ args: [String]) -> (ok: Bool, out: String) {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/hidutil"); p.arguments = args
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return (false, "\(error)") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus == 0, String(data: data, encoding: .utf8) ?? "")
    }

    public static func json(_ maps: [HIDMapping]) -> String {
        let items = maps.map { "{\"HIDKeyboardModifierMappingSrc\":\($0.src),\"HIDKeyboardModifierMappingDst\":\($0.dst)}" }
        return "{\"UserKeyMapping\":[\(items.joined(separator: ","))]}"
    }

    /// Mappings currently in force (ours or anyone's).
    public func current() -> [HIDMapping] { readMappings() ?? [] }

    private func readMappings() -> [HIDMapping]? {
        let result = run(["property", "--get", "UserKeyMapping"])
        return result.ok ? Self.table(result.out) : nil
    }

    public static func parse(_ text: String) -> [HIDMapping] { table(text) ?? [] }

    // Each service prints an OpenStep property list. Refuse partial reads and divergent
    // per-device tables: a global --set cannot safely round-trip those.
    private static func table(_ text: String) -> [HIDMapping]? {
        var body: String?
        var mappings: [HIDMapping]?
        for line in text.components(separatedBy: .newlines) {
            if let key = line.range(of: "UserKeyMapping") {
                guard body == nil else { return nil }
                body = String(line[key.upperBound...]).trimmingCharacters(in: .whitespaces)
            } else if body != nil {
                body?.append("\n" + line)
            }
            guard let value = body?.trimmingCharacters(in: .whitespacesAndNewlines), value.hasSuffix(")") else { continue }
            body = nil
            if value == "(null)" {
                if mappings == nil { mappings = [] }
                continue
            }
            guard let rows = try? PropertyListSerialization.propertyList(from: Data(value.utf8), format: nil)
                    as? [[String: String]] else { return nil }
            var service: [HIDMapping] = []
            for row in rows {
                guard row.count == 2, let src = row["HIDKeyboardModifierMappingSrc"].flatMap(UInt64.init),
                      let dst = row["HIDKeyboardModifierMappingDst"].flatMap(UInt64.init) else { return nil }
                let mapping = HIDMapping(src: src, dst: dst)
                if !service.contains(mapping) { service.append(mapping) }
            }
            if let mappings, !mappings.isEmpty, Set(mappings) != Set(service) { return nil }
            mappings = service
        }
        return body == nil ? mappings : nil
    }

    // Keep the lock on a separate inode across atomic record replacements. The kernel releases it
    // on a crash. A second copy must neither roll back nor take ownership of the first copy's keys.
    private func acquire() throws -> Bool {
        if owner >= 0 { return true }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("hid-recovery.lock").path
        owner = open(path, O_RDWR | O_CREAT | O_EXLOCK | O_NONBLOCK | O_CLOEXEC, 0o600)
        return owner >= 0
    }

    private func release() {
        if owner >= 0 { close(owner); owner = -1 }
    }

    deinit { release() }

    @discardableResult
    public func apply(_ maps: [HIDMapping]) -> Bool {
        lock.lock(); defer { lock.unlock() }
        do {
            guard try acquire() else { return false }
            let exists = FileManager.default.fileExists(atPath: record.path)
            var hold = exists
            defer { if !hold { release() } }
            overridden.formIntersection(maps)
            if !exists && maps.isEmpty { return true }
            guard var live = readMappings() else { return false }
            if exists {
                let previous: Change
                do {
                    previous = try JSONDecoder().decode(Change.self, from: Data(contentsOf: record))
                } catch is DecodingError {
                    try FileManager.default.moveItem(at: record, to: record.appendingPathExtension("bad-" + UUID().uuidString))
                    hold = false
                    return false
                }
                // A replacement on the same key wins, even if the old rule is still enabled.
                // An empty table after a reboot does not mean the user replaced a key.
                for pair in previous.applied where maps.contains(pair) && !live.contains(pair) {
                    if live.contains(where: { $0.src == pair.src }) && !previous.before.contains(where: { live.contains($0) && $0.src == pair.src }) {
                        overridden.insert(pair)
                    }
                }
                if !maps.isEmpty, maps == previous.applied, Set(maps).isSubset(of: live) { return true }
                // Finish the previous transaction before replacing its record. If interrupted after
                // this write, replay is harmless: displaced pairs are restored only for live matches.
                let restored = previous.undo(in: live)
                if restored != live {
                    guard run(["property", "--set", Self.json(restored)]).ok else { return false }
                    live = restored
                }
                try FileManager.default.removeItem(at: record)
            }
            hold = false
            let requested = maps.filter { !overridden.contains($0) }
            guard !requested.isEmpty else { return true }
            let keys = Set(requested.map(\.src))
            let merged = live.filter { !keys.contains($0.src) } + requested
            let change = Change(before: live, applied: requested)
            try JSONEncoder().encode(change).write(to: record, options: .atomic)
            hold = true
            return merged == live || run(["property", "--set", Self.json(merged)]).ok
        } catch {
            return false
        }
    }

    @discardableResult
    public func restore() -> Bool { apply([]) }
}
