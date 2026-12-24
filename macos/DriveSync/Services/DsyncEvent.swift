import Foundation

/// One line of `dsync --json` output: a JSON object tagged by its `event` field.
///
/// Unknown events and unknown enum values are kept rather than rejected, so a newer dsync can add
/// events without breaking this app.
enum DsyncEvent: Equatable {
    case phase(message: String)
    case plan(PlanItem)
    case summary(Summary)
    case note(text: String)
    case outcome(Outcome)
    case prompt(Prompt)
    case progress(path: String, bytes: Int64, total: Int64?)
    case result(Result)
    /// The terminal event of a run. `failures` > 0 means the process also exits 2, with no
    /// separate error event; `declined` means the user answered no; `dryRun` means `changes`
    /// counts what would have happened.
    case done(Done)
    case warning(code: String?, path: String?, message: String)
    case failure(Failure)
    case diff(DiffItem)
    case diffSummary(differ: Int)
    case status(Status)
    /// Follows `status` when `--check` contacted Drive.
    case account(Account, remoteFolderOK: Bool?)
    /// `update-cache` finished.
    case cache(entries: Int, was: Int?, updatedAt: String?)
    case initialized(root: String, remoteFolder: String, remoteFolderID: String)
    case authURL(URL)
    case version(String)
    /// An event this version of the app does not know about.
    case unknown(name: String)

    // MARK: - Payloads

    struct PlanItem: Equatable {
        let kind: PlanKind
        /// Workspace-relative, `/` separated, never with a trailing slash.
        let path: String
        let isDirectory: Bool
        let size: Int64?
        /// dsync's own wording for why, e.g. "12,340 B, local newer". English; shown only when
        /// `reason` is missing or unknown.
        let note: String
        /// Why this row is what it is, as a stable identifier. Absent on additions and deletions.
        let reason: PlanReason?
        /// For a deletion: which side loses the item.
        let side: Side?

        enum Side: String, Equatable {
            case remote, local
        }
    }

    struct Done: Equatable {
        let command: String
        let changes: Int
        let failures: Int
        let declined: Bool
        let dryRun: Bool
    }

    struct Counted: Equatable {
        let count: Int
        let bytes: Int64
    }

    struct Summary: Equatable {
        let additions: Counted
        let modifications: Counted
        let deletions: Counted
        let skips: Int
        let errors: Int
        let conflicts: Int
    }

    enum Outcome: String, Equatable {
        case upToDate = "up_to_date"
        case nothingToTransfer = "nothing_to_transfer"
        case inSync = "in_sync"
    }

    struct Prompt: Equatable {
        let question: String
        let defaultYes: Bool
        let deletions: Int
        let conflicts: Int
    }

    /// What happened to one planned item.
    struct Result: Equatable {
        enum Outcome: String, Equatable {
            case uploaded, updated, downloaded, mkdir, trashed, deleted, gone, skipped, failed
        }
        let path: String
        let isDirectory: Bool
        let outcome: Outcome?
        /// Raw outcome string, kept for anything this app does not know.
        let rawOutcome: String
        let detail: String
    }

    struct Failure: Equatable {
        let code: DsyncErrorCode
        let message: String
        /// Extra machine-readable fields, e.g. failures/total for transfer_failed.
        let failures: Int?
        let total: Int?
        let conflicts: Int?
    }

    struct DiffItem: Equatable {
        let change: String
        let path: String
        let localSize: Int64?
        let remoteSize: Int64?
        let localIsDirectory: Bool
        let remoteIsDirectory: Bool
        let localMtimeMs: Int64?
        let remoteMtimeMs: Int64?
        var existsLocally: Bool { localMtimeMs != nil || localSize != nil || localIsDirectory }
        var existsRemotely: Bool { remoteMtimeMs != nil || remoteSize != nil || remoteIsDirectory }
    }

    /// Persisted in the app's preferences so the menu and Settings can name the account
    /// without contacting Drive on every launch.
    struct Account: Equatable, Hashable, Codable {
        let email: String
        let name: String?
        let storageUsage: Int64?
        let storageLimit: Int64?

        /// "9.5 GB of 20 GB used", when Drive reported both numbers.
        var storageDescription: String? {
            guard let storageUsage else { return nil }
            let used = ByteCountFormatter.string(fromByteCount: storageUsage, countStyle: .file)
            guard let storageLimit else {
                return String(localized: "\(used) used", comment: "Drive storage with no known limit")
            }
            let limit = ByteCountFormatter.string(fromByteCount: storageLimit, countStyle: .file)
            return String(localized: "\(used) of \(limit) used", comment: "Drive storage use, e.g. 9.5 GB of 20 GB used")
        }
    }

    struct Status: Equatable, Hashable {
        let root: String
        let remoteFolder: String
        let remoteFolderID: String
        let remoteDisplay: String
        let depth: Int?
        let cacheEntries: Int?
        let cacheUpdatedAt: String?
        let ignorePatterns: Int?
        let ignorePath: String?
        let caseInsensitive: Bool?
        let tokenExpiresInSecs: Int64?
    }

    // MARK: - Decoding

    /// Returns nil for a line that is not a JSON event (a blank line, or text output from a dsync
    /// too old to know `--json`).
    static func decode(_ line: String) -> DsyncEvent? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let name = object["event"] as? String
        else { return nil }
        return decode(name: name, object: object)
    }

    private static func decode(name: String, object: [String: Any]) -> DsyncEvent {
        func string(_ key: String) -> String? { object[key] as? String }
        func int(_ key: String) -> Int? { (object[key] as? NSNumber)?.intValue }
        func int64(_ key: String) -> Int64? { (object[key] as? NSNumber)?.int64Value }
        func bool(_ key: String) -> Bool? { object[key] as? Bool }

        switch name {
        case "phase":
            return .phase(message: string("message") ?? "")
        case "plan":
            return .plan(PlanItem(
                kind: PlanKind(eventKind: string("kind") ?? ""),
                path: string("path") ?? "",
                isDirectory: bool("dir") ?? false,
                size: int64("size"),
                note: string("note") ?? "",
                reason: string("reason").flatMap(PlanReason.init(rawValue:)),
                side: string("side").flatMap(PlanItem.Side.init(rawValue:))
            ))
        case "summary":
            return .summary(Summary(
                additions: counted(object["additions"]),
                modifications: counted(object["modifications"]),
                deletions: counted(object["deletions"]),
                skips: int("skips") ?? 0,
                errors: int("errors") ?? 0,
                conflicts: int("conflicts") ?? 0
            ))
        case "note":
            return .note(text: string("text") ?? "")
        case "outcome":
            return .outcome(Outcome(rawValue: string("outcome") ?? "") ?? .nothingToTransfer)
        case "prompt":
            return .prompt(Prompt(
                question: string("question") ?? "",
                defaultYes: bool("default_yes") ?? false,
                deletions: int("deletions") ?? 0,
                conflicts: int("conflicts") ?? 0
            ))
        case "progress":
            return .progress(path: string("path") ?? "", bytes: int64("bytes") ?? 0, total: int64("total"))
        case "result":
            let raw = string("outcome") ?? ""
            return .result(Result(
                path: string("path") ?? "",
                isDirectory: bool("dir") ?? false,
                outcome: Result.Outcome(rawValue: raw),
                rawOutcome: raw,
                detail: string("detail") ?? ""
            ))
        case "done":
            return .done(Done(
                command: string("command") ?? "",
                changes: int("changes") ?? 0,
                failures: int("failures") ?? 0,
                declined: bool("declined") ?? false,
                dryRun: bool("dry_run") ?? false
            ))
        case "warning":
            return .warning(code: string("code"), path: string("path"), message: string("message") ?? "")
        case "error":
            return .failure(Failure(
                code: DsyncErrorCode(rawValue: string("code") ?? "") ?? .internalError,
                message: string("message") ?? "",
                failures: int("failures"),
                total: int("total"),
                conflicts: int("conflicts")
            ))
        case "diff":
            let local = object["local"] as? [String: Any]
            let remote = object["remote"] as? [String: Any]
            return .diff(DiffItem(
                change: string("change") ?? "",
                path: string("path") ?? "",
                localSize: (local?["size"] as? NSNumber)?.int64Value,
                remoteSize: (remote?["size"] as? NSNumber)?.int64Value,
                localIsDirectory: (local?["dir"] as? Bool) ?? false,
                remoteIsDirectory: (remote?["dir"] as? Bool) ?? false,
                localMtimeMs: (local?["mtime_ms"] as? NSNumber)?.int64Value,
                remoteMtimeMs: (remote?["mtime_ms"] as? NSNumber)?.int64Value
            ))
        case "diff_summary":
            return .diffSummary(differ: int("differ") ?? 0)
        case "account":
            guard let email = string("email") else { return .unknown(name: name) }
            return .account(
                Account(
                    email: email,
                    name: string("name"),
                    storageUsage: int64("storage_usage"),
                    storageLimit: int64("storage_limit")
                ),
                remoteFolderOK: bool("remote_folder_ok")
            )
        case "cache":
            return .cache(entries: int("entries") ?? 0, was: int("was"), updatedAt: string("updated_at"))
        case "status":
            let cache = object["cache"] as? [String: Any]
            let ignore = object["ignore_file"] as? [String: Any]
            let token = object["token"] as? [String: Any]
            return .status(Status(
                root: string("root") ?? "",
                remoteFolder: string("remote_folder") ?? "",
                remoteFolderID: string("remote_folder_id") ?? "",
                remoteDisplay: string("remote_display") ?? "",
                depth: int("depth"),
                cacheEntries: (cache?["entries"] as? NSNumber)?.intValue,
                cacheUpdatedAt: cache?["updated_at"] as? String,
                ignorePatterns: (ignore?["patterns"] as? NSNumber)?.intValue,
                ignorePath: ignore?["path"] as? String,
                caseInsensitive: bool("case_insensitive"),
                tokenExpiresInSecs: (token?["expires_in_secs"] as? NSNumber)?.int64Value
            ))
        case "initialized":
            return .initialized(
                root: string("root") ?? "",
                remoteFolder: string("remote_folder") ?? "",
                remoteFolderID: string("remote_folder_id") ?? ""
            )
        case "auth_url":
            if let url = string("url").flatMap(URL.init(string:)) { return .authURL(url) }
            return .unknown(name: name)
        case "version":
            return .version(string("version") ?? "")
        default:
            return .unknown(name: name)
        }
    }

    private static func counted(_ value: Any?) -> Counted {
        guard let dict = value as? [String: Any] else { return Counted(count: 0, bytes: 0) }
        return Counted(
            count: (dict["count"] as? NSNumber)?.intValue ?? 0,
            bytes: (dict["bytes"] as? NSNumber)?.int64Value ?? 0
        )
    }
}

/// dsync's stable failure identifiers (`output::ErrorCode`). Every fatal error still exits 2, so
/// the code is what tells the app which recovery to offer.
enum DsyncErrorCode: String, Equatable, CaseIterable {
    case usage
    case notWorkspace = "not_workspace"
    case noCredentials = "no_credentials"
    case authExpired = "auth_expired"
    case authFailed = "auth_failed"
    case remoteFolderMissing = "remote_folder_missing"
    case pathInvalid = "path_invalid"
    case conflicts
    case deleteRefused = "delete_refused"
    case transferFailed = "transfer_failed"
    case api
    case io
    case internalError = "internal"

    /// Whether re-running the same command could plausibly succeed.
    var isRetryable: Bool {
        switch self {
        case .api, .io, .transferFailed: return true
        default: return false
        }
    }

    /// Whether the folder has to be authorized again before anything can work.
    var needsAuthorization: Bool {
        self == .noCredentials || self == .authExpired || self == .authFailed
    }
}

extension PlanKind {
    /// Maps dsync's `plan.kind` to the marker-based kind this app already uses.
    init(eventKind: String) {
        switch eventKind {
        case "add": self = .add
        case "modify": self = .modify
        case "delete": self = .delete
        case "skip": self = .skip
        case "conflict": self = .conflict
        case "error": self = .error
        default: self = .skip
        }
    }
}
