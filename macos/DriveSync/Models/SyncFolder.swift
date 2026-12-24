import Foundation

/// A local folder the user has registered with DriveSync. The remote side lives in the
/// folder's own `.gd/config.json`, written by `dsync init`, so only the path is stored here.
struct SyncFolder: Identifiable, Codable, Hashable {
    let id: UUID
    var path: String
    /// Security-scoped bookmark (sandboxed build) that keeps the folder reachable across launches.
    var bookmark: Data?

    init(id: UUID = UUID(), path: String, bookmark: Data? = nil) {
        self.id = id
        self.path = path
        self.bookmark = bookmark
    }

    var name: String { (path as NSString).lastPathComponent }
    var url: URL { URL(fileURLWithPath: path, isDirectory: true) }
    var exists: Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }
    var isInitialized: Bool { WorkspaceConfig.exists(at: url) }
    var config: WorkspaceConfig? { WorkspaceConfig.load(from: url) }
    var remoteDisplay: String {
        config?.remoteDisplay ?? String(localized: "not set up", comment: "Shown instead of a Drive folder when dsync has not initialized the folder")
    }
}

/// The subset of `.gd/config.json` the app needs. The OAuth client fields are deliberately
/// not decoded.
struct WorkspaceConfig: Decodable, Hashable {
    let remoteFolder: String
    let remoteFolderId: String
    let depth: Int

    enum CodingKeys: String, CodingKey {
        case remoteFolder = "remote_folder"
        case remoteFolderId = "remote_folder_id"
        case depth
    }

    static func configURL(for folder: URL) -> URL {
        folder.appendingPathComponent(".gd", isDirectory: true).appendingPathComponent("config.json")
    }

    static func exists(at folder: URL) -> Bool {
        FileManager.default.fileExists(atPath: configURL(for: folder).path)
    }

    static func load(from folder: URL) -> WorkspaceConfig? {
        guard let data = try? Data(contentsOf: configURL(for: folder)) else { return nil }
        return try? JSONDecoder().decode(WorkspaceConfig.self, from: data)
    }

    /// "My Drive" is Google's own name for the root of a Drive and is left as dsync prints it,
    /// so the path always matches what `dsync status` and the CLI show.
    var remoteDisplay: String {
        remoteFolder.isEmpty ? "My Drive" : "My Drive/\(remoteFolder)"
    }

    var driveURL: URL? {
        guard !remoteFolderId.isEmpty else { return nil }
        return URL(string: "https://drive.google.com/drive/folders/\(remoteFolderId)")
    }

    var depthDisplay: String {
        depth < 0 ? String(localized: "unlimited", comment: "Folder depth setting: no limit on subfolder levels") : String(depth)
    }
}

enum SyncMode: String, Codable, CaseIterable, Identifiable, Hashable {
    /// Declaration order is presentation order: the menu and the window's direction picker both
    /// read `allCases`. Values are encoded by name, so this order is free to change.
    case push, pull, diff

    var id: String { rawValue }

    var title: String {
        switch self {
        case .pull: return String(localized: "Pull", comment: "Download changes from Google Drive")
        case .push: return String(localized: "Push", comment: "Upload changes to Google Drive")
        case .diff: return String(localized: "Compare", comment: "Compare the local folder with Google Drive without changing anything")
        }
    }

    var longTitle: String {
        switch self {
        case .pull: return String(localized: "Pull from Drive", comment: "Download changes from Google Drive")
        case .push: return String(localized: "Push to Drive", comment: "Upload changes to Google Drive")
        case .diff: return String(localized: "Compare local and Drive", comment: "Compare both sides without changing anything")
        }
    }

    var systemImage: String {
        switch self {
        case .pull: return "icloud.and.arrow.down"
        case .push: return "icloud.and.arrow.up"
        case .diff: return "arrow.left.arrow.right"
        }
    }

    /// The dsync subcommand.
    var command: String { rawValue }

    var transfers: Bool { self != .diff }
}

enum CompareMode: String, Codable, CaseIterable, Identifiable, Hashable {
    /// dsync default: size first, then MD5 (cached by size and mtime).
    case standard
    /// `--fast`: equal size and mtime is trusted without reading the file.
    case fast
    /// `--verify`: re-hash every local file instead of trusting the hash cache.
    case verify

    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: return String(localized: "Checksum (default)", comment: "Compare mode: compare file contents by MD5")
        case .fast: return String(localized: "Fast (size and date)", comment: "Compare mode: trust equal size and modification date")
        case .verify: return String(localized: "Verify (re-read every file)", comment: "Compare mode: re-hash every local file")
        }
    }

    /// The dsync flag this mode passes, if any.
    var flag: String? {
        switch self {
        case .standard: return nil
        case .fast: return "--fast"
        case .verify: return "--verify"
        }
    }
}

struct SyncOptions: Codable, Hashable {
    /// `--delete`: after the transfers, remove from the destination what no longer exists on the source.
    var delete = false
    /// `--force`: also overwrite conflicts.
    var force = false
    /// `--refresh`: ignore the cached remote index and re-list the whole remote tree.
    var refresh = false
    var compare: CompareMode = .standard
    /// `-j`: parallel streams (1...64).
    var threads = 8

    func arguments(for mode: SyncMode) -> [String] {
        var args = [mode.command]
        if mode.transfers {
            if delete { args.append("--delete") }
            if force { args.append("--force") }
        }
        switch compare {
        case .standard: break
        case .fast: args.append("--fast")
        case .verify: args.append("--verify")
        }
        if refresh { args.append("--refresh") }
        args += ["-j", String(min(max(threads, 1), 64))]
        return args
    }
}

/// Identifies a sync window: one per folder and direction.
struct SyncRequest: Codable, Hashable {
    let folderID: UUID
    let mode: SyncMode
}

struct LastRun: Codable, Hashable {
    var date: Date
    var mode: SyncMode
    var summary: String
    var succeeded: Bool
    /// What failed, so the reason survives the window being closed. Capped: a run against a
    /// failing disk could otherwise record thousands of entries in the preferences.
    var failures: [FailureRecord]

    static let keptFailures = 50

    init(date: Date, mode: SyncMode, summary: String, succeeded: Bool, failures: [FailureRecord] = []) {
        self.date = date
        self.mode = mode
        self.summary = summary
        self.succeeded = succeeded
        self.failures = Array(failures.prefix(Self.keptFailures))
    }

    /// Runs recorded before failures were kept decode with none.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        date = try container.decode(Date.self, forKey: .date)
        mode = try container.decode(SyncMode.self, forKey: .mode)
        summary = try container.decode(String.self, forKey: .summary)
        succeeded = try container.decode(Bool.self, forKey: .succeeded)
        failures = try container.decodeIfPresent([FailureRecord].self, forKey: .failures) ?? []
    }
}
