import Foundation

enum Formatting {
    private static let relative: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .short
        return f
    }()

    /// A path as a person reads it: the home folder as "~", and a long one shortened in the
    /// middle. A menu is as wide as its widest item, so an unshortened path can stretch it right
    /// across the screen.
    static func shortPath(_ path: String, limit: Int = 44) -> String {
        let tilde = (path as NSString).abbreviatingWithTildeInPath
        guard tilde.count > limit else { return tilde }
        // Keep the start (which disk or which home) and the end (which folder), drop the middle.
        let keepTail = max(limit / 2, 12)
        let keepHead = max(limit - keepTail - 1, 6)
        let head = tilde.prefix(keepHead)
        let tail = tilde.suffix(keepTail)
        return "\(head)…\(tail)"
    }

    static func relativeDate(_ date: Date) -> String {
        relative.localizedString(for: date, relativeTo: Date())
    }

    static func duration(from start: Date?, to end: Date?) -> String? {
        guard let start else { return nil }
        let seconds = (end ?? Date()).timeIntervalSince(start)
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = seconds < 60 ? [.second] : [.minute, .second]
        formatter.unitsStyle = .abbreviated
        return formatter.string(from: seconds)
    }
}

/// Counted nouns. Each is its own localized format string so translators can give it the plural
/// forms their language needs; English "1 change / 2 changes" is only one of the possible rules.
enum Plural {
    static func changes(_ n: Int) -> String {
        String(localized: "\(n) changes", comment: "Number of files that will be or were transferred")
    }
    static func additions(_ n: Int) -> String {
        String(localized: "\(n) additions", comment: "Number of files that will be created")
    }
    static func updates(_ n: Int) -> String {
        String(localized: "\(n) updates", comment: "Number of files that will be overwritten")
    }
    static func deletions(_ n: Int) -> String {
        String(localized: "\(n) deletions", comment: "Number of files that will be moved to the trash")
    }
    static func conflicts(_ n: Int) -> String {
        String(localized: "\(n) conflicts", comment: "Number of files changed on both sides")
    }
    static func skipped(_ n: Int) -> String {
        String(localized: "\(n) skipped", comment: "Number of files skipped for a structural reason")
    }
    static func errors(_ n: Int) -> String {
        String(localized: "\(n) errors", comment: "Number of files that could not be read")
    }
    static func differences(_ n: Int) -> String {
        String(localized: "\(n) differences", comment: "Number of files that differ between the two sides")
    }
    static func levels(_ n: Int) -> String {
        String(localized: "\(n) levels", comment: "Number of subfolder levels to sync")
    }
    static func items(_ n: Int) -> String {
        String(localized: "\(n) items", comment: "Number of files, used in failure messages")
    }
    static func patterns(_ n: Int) -> String {
        String(localized: "\(n) patterns", comment: "Number of ignore patterns in the .driveignore file")
    }
}
