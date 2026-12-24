import Foundation

/// Line markers dsync prints in a plan (`push`/`pull`) or a `diff` listing.
enum PlanKind: String, CaseIterable, Hashable {
    case add = "+"
    case modify = "M"
    case delete = "D"
    case skip = "!"
    case conflict = "C"
    case error = "E"
    /// Only in `diff`: present on Drive but not locally.
    case remoteOnly = "-"

    /// Whether dsync will act on this line when the plan is confirmed.
    var isAction: Bool {
        switch self {
        case .add, .modify, .delete: return true
        case .skip, .conflict, .error, .remoteOnly: return false
        }
    }

    var title: String {
        switch self {
        case .add: return String(localized: "Add", comment: "Planned change: the file will be created")
        case .modify: return String(localized: "Update", comment: "Planned change: the file will be overwritten")
        case .delete: return String(localized: "Delete", comment: "Planned change: the file will be moved to the trash")
        case .skip: return String(localized: "Skip", comment: "Planned change: the file is skipped for a structural reason")
        case .conflict: return String(localized: "Conflict", comment: "Planned change: both sides changed, so nothing is done")
        case .error: return String(localized: "Error", comment: "Planned change: the local file could not be read")
        case .remoteOnly: return String(localized: "Only on Drive", comment: "Comparison result: the file exists on Google Drive but not locally")
        }
    }

    /// In `diff` output `+` means local-only rather than "will be added".
    func title(for mode: SyncMode) -> String {
        if mode == .diff, self == .add {
            return String(localized: "Only local", comment: "Comparison result: the file exists locally but not on Google Drive")
        }
        return title
    }

    var systemImage: String {
        switch self {
        case .add: return "plus.circle.fill"
        case .modify: return "arrow.triangle.2.circlepath.circle.fill"
        case .delete: return "trash.circle.fill"
        case .skip: return "minus.circle.fill"
        case .conflict: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        case .remoteOnly: return "icloud.circle.fill"
        }
    }
}

enum EntryStatus: Hashable {
    case pending
    /// Transfer or deletion happened; the payload is dsync's verb (uploaded, downloaded, mkdir, trashed...).
    case done(String)
    case failed(String)
    case skipped(String)
    /// Deletion target had already disappeared.
    case gone

    var isTerminal: Bool { self != .pending }
}

struct PlanEntry: Identifiable, Hashable {
    let id = UUID()
    let kind: PlanKind
    /// Workspace-relative path. With the text parser folders carry a trailing slash, as dsync
    /// prints them; in JSON mode the slash is added from the event's `dir` flag, so the rest of
    /// the app sees one shape.
    let path: String
    let note: String
    /// Bytes to transfer, when dsync reported a size.
    var size: Int64?
    var status: EntryStatus = .pending
    /// Bytes transferred so far, from `progress` events. Nil until the transfer starts.
    var transferred: Int64?
    /// Why this item could not be transferred, parsed from what Google said.
    var failure: FailureInfo?

    var isDirectory: Bool { path.hasSuffix("/") }

    /// What the Details column shows: the reason it failed once it has, else the plan's own note.
    var detailText: String { failure?.explanation ?? note }

    /// "42%" for the Status column while a file is in flight.
    var percentText: String {
        guard let fraction else { return "" }
        return fraction.formatted(.percent.precision(.fractionLength(0)))
    }

    /// 0…1 while transferring, 1 once finished, nil when there is nothing to measure.
    var fraction: Double? {
        if case .done = status { return 1 }
        guard let size, size > 0, let transferred else { return nil }
        return min(1, Double(transferred) / Double(size))
    }

    init(kind: PlanKind, path: String, note: String, size: Int64? = nil, status: EntryStatus = .pending) {
        self.kind = kind
        self.path = path
        self.note = note
        self.size = size
        self.status = status
    }
}

/// The count lines dsync prints after the plan.
struct PlanSummary: Hashable {
    enum Outcome: Hashable {
        case upToDate
        case nothingToTransfer
        case inSync
        case differ(count: Int, detail: String)
    }

    var additions: (count: Int, bytes: String)?
    var modifications: (count: Int, bytes: String)?
    var deletions: (count: Int, bytes: String)?
    var skips = 0
    var errors = 0
    var conflicts = 0
    var notes: [String] = []
    var outcome: Outcome?

    static func == (lhs: PlanSummary, rhs: PlanSummary) -> Bool {
        lhs.additions?.count == rhs.additions?.count && lhs.additions?.bytes == rhs.additions?.bytes
            && lhs.modifications?.count == rhs.modifications?.count && lhs.modifications?.bytes == rhs.modifications?.bytes
            && lhs.deletions?.count == rhs.deletions?.count && lhs.deletions?.bytes == rhs.deletions?.bytes
            && lhs.skips == rhs.skips && lhs.errors == rhs.errors && lhs.conflicts == rhs.conflicts
            && lhs.notes == rhs.notes && lhs.outcome == rhs.outcome
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(additions?.count)
        hasher.combine(modifications?.count)
        hasher.combine(deletions?.count)
        hasher.combine(skips)
        hasher.combine(errors)
        hasher.combine(conflicts)
        hasher.combine(outcome)
    }

    mutating func apply(_ line: SummaryLine) {
        switch line {
        case .additions(let n, let bytes): additions = (n, bytes)
        case .modifications(let n, let bytes): modifications = (n, bytes)
        case .deletions(let n, let bytes): deletions = (n, bytes)
        case .skips(let n): skips = n
        case .errors(let n): errors = n
        case .conflicts(let n): conflicts = n
        case .note(let text): notes.append(text)
        case .upToDate: outcome = .upToDate
        case .nothingToTransfer: outcome = .nothingToTransfer
        case .inSync: outcome = .inSync
        case .differ(let n, let detail): outcome = .differ(count: n, detail: detail)
        }
    }

    var actionCount: Int {
        (additions?.count ?? 0) + (modifications?.count ?? 0) + (deletions?.count ?? 0)
    }

    /// Bytes the transfers will move, from the JSON summary event.
    var transferBytes: Int64 = 0

    /// Fills in from a JSON `summary` event, which carries exact byte counts.
    mutating func apply(_ event: DsyncEvent.Summary, formatter: (Int64) -> String) {
        if event.additions.count > 0 { additions = (event.additions.count, formatter(event.additions.bytes)) }
        if event.modifications.count > 0 { modifications = (event.modifications.count, formatter(event.modifications.bytes)) }
        if event.deletions.count > 0 { deletions = (event.deletions.count, formatter(event.deletions.bytes)) }
        skips = event.skips
        errors = event.errors
        conflicts = event.conflicts
        transferBytes = event.additions.bytes + event.modifications.bytes
    }
}

enum SummaryLine: Hashable {
    case additions(Int, String)
    case modifications(Int, String)
    case deletions(Int, String)
    case skips(Int)
    case errors(Int)
    case conflicts(Int)
    case note(String)
    case upToDate
    case nothingToTransfer
    case inSync
    case differ(Int, String)
}

/// dsync's confirmation question, e.g. `Proceed with the changes, including 2 deletion(s)? [y/N]: `.
struct Prompt: Hashable {
    let question: String
    let defaultYes: Bool
    let deletions: Int
    let conflictsOnly: Bool
}

/// One line printed while a confirmed plan executes, e.g. `^ uploaded docs/a.txt`.
struct ExecEvent: Hashable {
    let verb: String
    /// Everything after the verb: the path, possibly followed by `: error` or `  reason`.
    let rest: String
}

struct InitOutcome: Hashable {
    let localPath: String
    let remoteFolder: String
    let remoteFolderId: String

    /// "My Drive" when dsync initialized against the root, else "My Drive/<path>".
    var remoteDisplay: String {
        remoteFolder.isEmpty ? "My Drive" : "My Drive/\(remoteFolder)"
    }
}

struct LogLine: Identifiable, Hashable {
    let id = UUID()
    let text: String
    let isError: Bool
}
