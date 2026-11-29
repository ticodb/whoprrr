import Foundation

public struct RestorePointStore: Sendable {
    public enum Reason: String, Codable, Sendable {
        case editing = "After editing"
        case restore = "Before restoring"
        case opening = "Before opening a backup file"
        case picklsss = "Before taking a Picklsss update"
        case update = "Before updating Whoprrr"
    }

    public struct Point: Identifiable, Sendable {
        public let id: URL
        public let date: Date
        public let reason: String
        public let summary: String
        public let contents: Contents

        public enum Contents: Sendable {
            case backup(WhopperBackup)
            case newer
            case damaged
        }
    }

    private struct Header: Decodable { let version: Int }

    private struct Metadata: Codable {
        var version = 1
        let date: Date
        let reason: Reason
        let summary: String
    }

    public let directory: URL
    private let validate: @Sendable (WhopperBackup) throws -> Void

    public init(directory: URL, validate: @escaping @Sendable (WhopperBackup) throws -> Void = { _ in }) {
        self.directory = directory
        self.validate = validate
    }

    public func list() throws -> [Point] {
        let folders: [URL]
        do {
            folders = try FileManager.default.contentsOfDirectory(at: directory,
                includingPropertiesForKeys: [.creationDateKey, .isDirectoryKey], options: [.skipsHiddenFiles])
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }

        return folders.compactMap { folder -> Point? in
            guard UUID(uuidString: folder.lastPathComponent) != nil,
                  let properties = try? folder.resourceValues(forKeys: [.creationDateKey, .isDirectoryKey]),
                  properties.isDirectory == true else { return nil }
            let metadataData = try? Data(contentsOf: folder.appendingPathComponent("point.json"))
            let decoder = JSONDecoder()
            let metadata = metadataData.flatMap { try? decoder.decode(Metadata.self, from: $0) }
            let version = metadataData.flatMap { try? decoder.decode(Header.self, from: $0).version }
            let contents: Point.Contents
            do {
                if let version, version > 1 { throw WhopperBackup.Problem.newerVersion(version) }
                let backup = try WhopperBackup.decode(Data(contentsOf: folder.appendingPathComponent("settings.whoprrr-backup")))
                guard metadata?.version == 1 else { throw WhopperBackup.Problem.unreadable }
                try check(backup)
                contents = .backup(backup)
            } catch WhopperBackup.Problem.newerVersion {
                contents = .newer
            } catch {
                contents = .damaged
            }
            return Point(id: folder, date: metadata?.date ?? properties.creationDate ?? .distantPast,
                         reason: metadata?.reason.rawValue ?? "", summary: metadata?.summary ?? "", contents: contents)
        }.sorted {
            if $0.date != $1.date { return $0.date > $1.date }
            return $0.id.lastPathComponent > $1.id.lastPathComponent
        }
    }

    /// Call on a serial background queue. The finished folder appears with both files at once.
    @discardableResult
    public func keep(_ backup: WhopperBackup, reason: Reason, now: Date = .now,
                     calendar: Calendar = .current) throws -> Bool {
        try check(backup)
        var existing = try list()
        let previous = existing.lazy.compactMap { point -> WhopperBackup? in
            if case .backup(let backup) = point.contents { return backup }
            return nil
        }.first
        let changed = WhopperBackup.Component.allCases.filter { !backup.matches($0, in: previous) }
        let wrote = previous == nil || !changed.isEmpty
        if wrote {
            let fm = FileManager.default
            let id = UUID().uuidString
            let staging = directory.appendingPathComponent("." + id, isDirectory: true)
            let target = directory.appendingPathComponent(id, isDirectory: true)
            let summary = changed.isEmpty ? "Settings saved" : changed.map(\.restoreTitle).joined(separator: ", ")
            let metadata = Metadata(date: now, reason: reason, summary: summary)
            try fm.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            defer { try? fm.removeItem(at: staging) }
            try JSONEncoder().encode(metadata).write(to: staging.appendingPathComponent("point.json"))
            try backup.encoded().write(to: staging.appendingPathComponent("settings.whoprrr-backup"))
            try fm.moveItem(at: staging, to: target)
            existing = try list()
        }
        let cutoff = calendar.date(byAdding: .day, value: -29, to: calendar.startOfDay(for: now)) ?? now
        var days = Set<Date>()
        var index = 0
        for point in existing {
            guard case .backup = point.contents else { continue }
            let day = calendar.startOfDay(for: point.date)
            let latestThatDay = days.insert(day).inserted
            if index >= 20, !(day >= cutoff && latestThatDay) {
                try FileManager.default.removeItem(at: point.id)
            }
            index += 1
        }
        return wrote
    }

    private func check(_ backup: WhopperBackup) throws {
        _ = try backup.recipeContents()
        _ = try backup.presetCount()
        try backup.validateDraft()
        for component in WhopperBackup.Component.allCases {
            if let data = backup[component] {
                _ = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
            }
        }
        try validate(backup)
    }
}
