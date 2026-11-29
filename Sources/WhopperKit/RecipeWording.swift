import Foundation

/// Wording for recipe versions and automatic switches.
public enum RecipeWording {
    /// "Audio", "Audio and Windows", "Audio, Windows and Clipboard".
    public static func list(_ items: [String]) -> String {
        switch items.count {
        case 0: return ""
        case 1: return items[0]
        default: return items.dropLast().joined(separator: ", ") + " and " + items[items.count - 1]
        }
    }

    public static func otherRecipes(_ recipes: [Recipe], activeID: UUID?) -> [Recipe] {
        recipes.filter { $0.id != activeID }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public static func otherRecipesTitle(_ count: Int) -> String {
        count == 1 ? "1 other recipe" : "\(count) other recipes"
    }

    public static func gearStatus(_ recipe: Recipe, connected: [DeviceSignature]) -> String {
        let count = recipe.devices.count
        guard count > 0 else { return "Not tied to any gear" }
        let present = recipe.gear(connected: connected).present.count
        switch present {
        case 0: return "Not connected"
        case count: return "All gear connected"
        default: return "\(present) of \(count) gear connected"
        }
    }

    /// The recipe menu item that swaps the current and the previous version.
    public static func goBackTitle(_ previous: RecipeVersion, now: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
        if previous.isNewer {
            switch dayName(previous.savedAt, now: now, calendar: calendar, locale: locale) {
            case .today: return "Go forward to the version you saved today"
            case .yesterday: return "Go forward to the version you saved yesterday"
            case .weekday(let w): return "Go forward to the version you saved on \(w)"
            case .date(let d): return "Go forward to the version you saved on \(d)"
            }
        }
        switch dayName(previous.replacedAt, now: now, calendar: calendar, locale: locale) {
        case .today: return "Go back to the version before today’s save"
        case .yesterday: return "Go back to the version before yesterday’s save"
        case .weekday(let w): return "Go back to the version before \(w)’s save"
        case .date(let d): return "Go back to the version before the save on \(d)"
        }
    }

    public static func restorePointDate(_ date: Date, now: Date = .now, calendar: Calendar = .current, locale: Locale = .current) -> String {
        let day: String
        switch dayName(date, now: now, calendar: calendar, locale: locale) {
        case .today: day = "Today"
        case .yesterday: day = "Yesterday"
        case .weekday(let name), .date(let name): day = name
        }
        return day + " " + formatted(date, calendar, locale) { $0.dateFormat = "HH:mm" }
    }

    // MARK: Auto-switch

    public static func switchQuestionTitle(candidate: String) -> String { "Switch to \(candidate)?" }
    public static func switchQuestionDetail(candidate: String, current: String, parts: [String]) -> String {
        let setting = parts.count == 1 ? "setting" : "settings"
        return "\(candidate) has its own \(list(parts)) \(setting). Yours is not saved in \(current) yet."
    }
    public static func saveThenSwitch(current: String) -> String { "Add to \(current), then switch" }
    public static let switchWithoutSaving = "Switch without it"
    public static func stay(current: String) -> String { "Stay on \(current)" }

    // MARK: Days

    enum Day { case today, yesterday, weekday(String), date(String) }

    static func dayName(_ date: Date, now: Date, calendar: Calendar, locale: Locale) -> Day {
        if calendar.isDate(date, inSameDayAs: now) { return .today }
        if let y = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: y) { return .yesterday }
        let start = calendar.startOfDay(for: now)
        if let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: start).day, days > 0, days < 7 {
            return .weekday(formatted(date, calendar, locale) { $0.setLocalizedDateFormatFromTemplate("EEEE") })
        }
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        return .date(formatted(date, calendar, locale) { $0.setLocalizedDateFormatFromTemplate(sameYear ? "d MMM" : "d MMM y") })
    }

    private static func formatted(_ date: Date, _ calendar: Calendar, _ locale: Locale, _ configure: (DateFormatter) -> Void) -> String {
        let f = DateFormatter()
        f.locale = locale; f.calendar = calendar; f.timeZone = calendar.timeZone
        configure(f)
        return f.string(from: date)
    }
}
