import Foundation

/// Reapplies one restore transition on top of the current files. A later change wins
/// wherever it overlaps the transition. Arrays and coupled recipe files move as units.
public struct BackupRestoreHistory {
    public let from: WhopperBackup
    public let to: WhopperBackup

    public init(from: WhopperBackup, to: WhopperBackup) {
        self.from = from
        self.to = to
    }

    public func applying(to current: WhopperBackup) -> (backup: WhopperBackup, preservedEdits: Bool) {
        typealias Component = WhopperBackup.Component
        let recipeFiles: Set<Component> = [.recipes, .presets, .saveDraft]
        let movesRecipes = recipeFiles.contains { !from.matches($0, in: to) }
        let recipeConflict = movesRecipes && recipeFiles.contains { !current.matches($0, in: from) }
        var kept = recipeConflict
        var files: [Component: Data] = [:]

        for component in Component.allCases {
            if from.matches(component, in: to) || (recipeConflict && recipeFiles.contains(component)) {
                files[component] = current[component]
            } else if current.matches(component, in: from) {
                files[component] = to[component]
            } else if current.matches(component, in: to) {
                files[component] = current[component]
            } else if let original = from[component].flatMap(JSONValue.parse),
                      let replacement = to[component].flatMap(JSONValue.parse),
                      let latest = current[component].flatMap(JSONValue.parse) {
                files[component] = Self.merge(original, replacement, latest, kept: &kept)?.encoded()
            } else {
                files[component] = current[component]
                kept = true
            }
        }

        return (WhopperBackup(madeWithKeyID: WhopperBackup.localKeyID, appVersion: current.appVersion, files: files), kept)
    }

    private static func merge(_ original: JSONValue?, _ replacement: JSONValue?, _ current: JSONValue?,
                              kept: inout Bool) -> JSONValue? {
        if original == replacement || replacement == current { return current }
        if original == current { return replacement }
        guard let original = original?.object, let replacement = replacement?.object, let latest = current?.object else {
            kept = true
            return current
        }
        var merged = latest
        for key in Set(original.keys).union(replacement.keys) where original[key] != replacement[key] {
            merged[key] = merge(original[key], replacement[key], latest[key], kept: &kept)
        }
        return .object(merged)
    }
}
