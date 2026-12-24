import Foundation

/// dsync's stable identifier for why a planned row is what it is (`plan.reason`, dsync 0.5.0+).
///
/// The event also carries `note`, but that is English prose and may change wording; the reason
/// will not. Rendering from the reason is what lets the Details column speak the user's language.
/// An unrecognised value falls back to `note`, so a newer dsync can add reasons freely.
enum PlanReason: String, Hashable {
    // Shared with `diff.change`.
    case localNewer = "local_newer"
    case remoteNewer = "remote_newer"
    case modifiedSameMtime = "modified_same_mtime"
    case caseCollision = "case_collision"
    case typeMismatch = "type_mismatch"
    case unreadable
    // Planning only.
    case forcedDestinationNewer = "forced_destination_newer"
    case nativeDocNotOverwritten = "native_doc_not_overwritten"
    case nativeDocNoExport = "native_doc_no_export"
    case nativeDocNotTrashed = "native_doc_not_trashed"
    case typeMismatchBelow = "type_mismatch_below"
    case outsideSync = "outside_sync"
    case unreadableFolder = "unreadable_folder"

    /// One phrase for the Details column. The row's badge already says whether this is an update,
    /// a conflict or a skip, so the phrase only has to say what is true of the file.
    var text: String {
        switch self {
        case .localNewer:
            return String(localized: "the local file is newer", comment: "Comparison detail")
        case .remoteNewer:
            return String(localized: "the file on Drive is newer", comment: "Comparison detail")
        case .modifiedSameMtime:
            return String(localized: "the contents differ, with the same date", comment: "Comparison detail")
        case .caseCollision:
            return String(localized: "the name differs only in upper and lower case", comment: "Comparison detail")
        case .typeMismatch:
            return String(localized: "a folder on one side, a file on the other", comment: "Comparison detail")
        case .unreadable:
            return String(localized: "the local file could not be read", comment: "Comparison detail")
        case .forcedDestinationNewer:
            return String(localized: "forced: the copy being replaced is newer",
                          comment: "Plan detail: --force overwrote a newer file at the destination")
        case .nativeDocNotOverwritten:
            return String(localized: "a Google document on Drive; not overwritten",
                          comment: "Plan detail: Google Docs, Sheets and Slides are never overwritten")
        case .nativeDocNoExport:
            return String(localized: "a Google document; there is no file to download",
                          comment: "Plan detail: Google Docs, Sheets and Slides have no binary contents")
        case .nativeDocNotTrashed:
            return String(localized: "a Google document; not moved to the trash",
                          comment: "Plan detail: Google Docs, Sheets and Slides are never deleted")
        case .typeMismatchBelow:
            return String(localized: "below a path that is a folder on one side and a file on the other",
                          comment: "Plan detail: the item sits under a folder/file mismatch")
        case .outsideSync:
            return String(localized: "exists locally as a symlink, a special file or an ignored folder",
                          comment: "Plan detail: the local item is of a kind dsync does not sync")
        case .unreadableFolder:
            return String(localized: "below a local folder that could not be read",
                          comment: "Plan detail: the item sits under an unreadable folder")
        }
    }
}
