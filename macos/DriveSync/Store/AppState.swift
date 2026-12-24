import AppKit
import Foundation
import Observation

/// App-wide state persisted in UserDefaults: registered folders, dsync location, defaults.
@MainActor
@Observable
final class AppState {
    static let shared = AppState()

    private enum Key {
        static let folders = "folders"
        static let dsyncPath = "dsyncPath"
        static let defaultOptions = "defaultOptions"
        static let lastRuns = "lastRuns"
        static let accounts = "accounts"
    }

    var folders: [SyncFolder] {
        didSet { save(folders, key: Key.folders) }
    }

    /// User override for the dsync executable; empty means auto-detect.
    var dsyncPathOverride: String {
        didSet {
            UserDefaults.standard.set(dsyncPathOverride, forKey: Key.dsyncPath)
            refreshDsync()
        }
    }

    var defaultOptions: SyncOptions {
        didSet { save(defaultOptions, key: Key.defaultOptions) }
    }

    private(set) var lastRuns: [UUID: LastRun] {
        didSet { save(lastRuns, key: Key.lastRuns) }
    }

    /// Google account per folder, as `dsync status --check` reports it.
    private(set) var accounts: [UUID: DsyncEvent.Account] {
        didSet { save(accounts, key: Key.accounts) }
    }

    private(set) var dsync: DsyncLocation?
    private(set) var dsyncVersion: String?
    /// What the detected dsync supports. Machine-readable output and its friends need 0.5.0.
    var capabilities: DsyncCapabilities { DsyncCapabilities(version: dsyncVersion) }
    private var accountLookupsInFlight: Set<UUID> = []
    /// When each folder's account was last confirmed with Drive, so launching with several
    /// folders does not make an API call for each one every time.
    private var accountsCheckedAt: [UUID: Date] = [:]
    /// How long a confirmed account is trusted before it is checked again.
    private static let accountFreshness: TimeInterval = 6 * 60 * 60

    init() {
        let defaults = UserDefaults.standard
        folders = Self.load([SyncFolder].self, key: Key.folders) ?? []
        dsyncPathOverride = defaults.string(forKey: Key.dsyncPath) ?? ""
        defaultOptions = Self.load(SyncOptions.self, key: Key.defaultOptions) ?? SyncOptions()
        lastRuns = Self.load([UUID: LastRun].self, key: Key.lastRuns) ?? [:]
        accounts = Self.load([UUID: DsyncEvent.Account].self, key: Key.accounts) ?? [:]
        refreshDsync()
        activateAllFolders()
    }

    // MARK: - dsync

    func refreshDsync() {
        let location = DsyncLocator.locate(override: dsyncPathOverride)
        dsync = location
        dsyncVersion = nil
        guard let location else { return }
        Task.detached(priority: .utility) {
            let version = DsyncLocator.version(of: location.url)
            await MainActor.run {
                guard self.dsync == location else { return }
                self.dsyncVersion = version
                Trace.log("dsync \(version ?? "?") at \(location.url.path); json=\(self.capabilities.supportsJSONOutput)")
            }
            // Naming the account needs `status --check`, so it can only start once the version
            // is known.
            await self.refreshAccounts()
        }
    }

    /// Names the tool for the About panel and the wizard. Where it came from is not worth saying:
    /// the shipping app can only run the copy inside its own bundle.
    var dsyncStatusText: String {
        guard dsync != nil else {
            return String(localized: "dsync not found", comment: "Shown in the menu when the dsync tool is missing")
        }
        return dsyncVersion.map { "dsync \($0)" } ?? "dsync"
    }

    // MARK: - Folders

    func folder(id: UUID) -> SyncFolder? {
        folders.first { $0.id == id }
    }

    /// Registers a folder chosen in an open panel (so the app currently has access to it).
    @discardableResult
    func addFolder(at url: URL) -> SyncFolder {
        let path = url.standardizedFileURL.path
        let bookmark = Sandbox.isActive ? FolderAccess.makeBookmark(for: url) : nil
        if let index = folders.firstIndex(where: { $0.path == path }) {
            // Replace the stored bookmark whenever the old one no longer opens the folder, not
            // only when there was none: re-picking the folder is how a user repairs access.
            if let bookmark, !hasAccess(folders[index]) {
                FolderAccess.shared.deactivate(folders[index].id)
                folders[index].bookmark = bookmark
                FolderAccess.shared.activate(folders[index])
            }
            return folders[index]
        }
        let folder = SyncFolder(path: path, bookmark: bookmark)
        folders.append(folder)
        FolderAccess.shared.activate(folder)
        return folder
    }

    func removeFolder(id: UUID) {
        accountsCheckedAt[id] = nil
        FolderAccess.shared.deactivate(id)
        folders.removeAll { $0.id == id }
        lastRuns[id] = nil
        accounts[id] = nil
    }

    // MARK: - Folder access (sandbox)

    func hasAccess(_ folder: SyncFolder) -> Bool {
        FolderAccess.shared.hasAccess(folder)
    }

    func accessState(_ folder: SyncFolder) -> FolderAccess.State {
        FolderAccess.shared.state(of: folder)
    }

    private func activateAllFolders() {
        for index in folders.indices {
            let result = FolderAccess.shared.activate(folders[index])
            if let path = result.resolvedPath { folders[index].path = path }
            if let bookmark = result.refreshedBookmark { folders[index].bookmark = bookmark }
        }
    }

    /// Re-establishes access to a folder that has no usable bookmark (for example one registered
    /// by a build that ran outside the sandbox). Returns true once the folder is reachable.
    @discardableResult
    func grantAccess(to folder: SyncFolder) -> Bool {
        guard let index = folders.firstIndex(where: { $0.id == folder.id }) else { return false }
        guard let url = FolderAccess.shared.requestGrant(for: folder) else { return false }
        FolderAccess.shared.deactivate(folder.id)
        folders[index].path = url.standardizedFileURL.path
        folders[index].bookmark = Sandbox.isActive ? FolderAccess.makeBookmark(for: url) : nil
        let result = FolderAccess.shared.activate(folders[index])
        if result.state == .reachable {
            Task { await refreshAccount(for: folders[index]) }
            return true
        }
        return false
    }

    // MARK: - Google account

    /// "My Drive/backups (name@gmail.com)" once the account is known, else just the remote path.
    func remoteDescription(for folder: SyncFolder) -> String {
        guard hasAccess(folder) else {
            return String(localized: "access needed", comment: "Shown instead of the Drive folder when the app has no permission to use the local folder")
        }
        guard let account = accounts[folder.id] else { return folder.remoteDisplay }
        return "\(folder.remoteDisplay) (\(account.email))"
    }

    func recordAccount(_ account: DsyncEvent.Account, for id: UUID) {
        accounts[id] = account
    }

    /// Asks dsync who the folder is signed in as. One authenticated Drive call, made by dsync
    /// itself, so the app never touches the stored tokens or the OAuth client secret.
    func refreshAccount(for folder: SyncFolder, force: Bool = false) async {
        guard hasAccess(folder), folder.isInitialized,
              let dsync = dsync?.url, capabilities.supportsStatusCheck,
              !accountLookupsInFlight.contains(folder.id),
              !SessionRegistry.shared.isBusy(folderID: folder.id) else { return }
        if !force, accounts[folder.id] != nil,
           let checked = accountsCheckedAt[folder.id],
           Date().timeIntervalSince(checked) < Self.accountFreshness {
            return
        }
        accountLookupsInFlight.insert(folder.id)
        defer { accountLookupsInFlight.remove(folder.id) }
        let check = SetupCheck()
        await check.run(folder: folder, dsync: dsync, capabilities: capabilities)
        if case .ok(let report)? = check.outcome, let account = report.account {
            accounts[folder.id] = account
            accountsCheckedAt[folder.id] = Date()
            Trace.log("account for \(folder.name) resolved through dsync")
        }
    }

    func refreshAccounts() async {
        for folder in folders {
            await refreshAccount(for: folder)
        }
    }

    func recordRun(for id: UUID, _ run: LastRun) {
        lastRuns[id] = run
    }

    // MARK: - Persistence

    private func save<T: Encodable>(_ value: T, key: String) {
        if let data = try? JSONEncoder().encode(value) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    private static func load<T: Decodable>(_ type: T.Type, key: String) -> T? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}
