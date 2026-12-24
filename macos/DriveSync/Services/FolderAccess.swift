import AppKit
import Foundation
import Observation

/// Whether this process runs inside the App Sandbox (every signed build). Getting this wrong
/// in either direction is costly: a sandboxed build that thinks it is not would skip every
/// security scope and run the wrong copy of dsync, so two independent signals are used.
enum Sandbox {
    static let isActive: Bool = {
        if ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil { return true }
        // A sandboxed process has its home redirected into its container.
        return NSHomeDirectory().contains("/Library/Containers/")
    }()
}

/// Keeps user-granted folder access alive. In the sandboxed build a registered folder is
/// reachable only through the security-scoped bookmark created from the URL the user picked
/// in the open panel. Access is started once per launch and held for the app's lifetime, so
/// config reads, the account lookup and dsync child processes (which inherit the sandbox) all
/// work. Outside the sandbox every path is reachable and this only tracks existence.
@MainActor
@Observable
final class FolderAccess {
    enum State: Hashable {
        case reachable
        /// Registered before the sandboxed build, or the bookmark was lost: the user must pick
        /// the folder again.
        case needsGrant
        case unreachable(String)
    }

    struct Activation {
        let state: State
        /// The bookmark resolved to a different location (the folder was moved).
        let resolvedPath: String?
        /// A fresh bookmark to store when the old one was reported stale.
        let refreshedBookmark: Data?
    }

    static let shared = FolderAccess()

    private var active: [UUID: URL] = [:]
    private var states: [UUID: State] = [:]

    nonisolated static let missingFolderMessage = String(
        localized: "The folder no longer exists at this path.",
        comment: "Shown when a registered folder has been deleted or moved"
    )

    /// True when the folder lives on a volume that is not mounted right now, which reads very
    /// differently to the user than a missing folder or a missing permission.
    nonisolated static func volumeIsUnmounted(_ folder: SyncFolder) -> Bool {
        let path = folder.path
        guard path.hasPrefix("/Volumes/") else { return false }
        let name = path.split(separator: "/").dropFirst().first.map(String.init) ?? ""
        guard !name.isEmpty else { return false }
        return !FileManager.default.fileExists(atPath: "/Volumes/\(name)")
    }

    nonisolated static func makeBookmark(for url: URL) -> Data? {
        try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    /// Resolves the folder's bookmark and starts access.
    @discardableResult
    func activate(_ folder: SyncFolder) -> Activation {
        guard Sandbox.isActive else {
            let state: State = folder.exists ? .reachable : .unreachable(Self.missingFolderMessage)
            states[folder.id] = state
            return Activation(state: state, resolvedPath: nil, refreshedBookmark: nil)
        }
        if active[folder.id] != nil {
            return Activation(state: .reachable, resolvedPath: nil, refreshedBookmark: nil)
        }
        guard let data = folder.bookmark else {
            states[folder.id] = .needsGrant
            return Activation(state: .needsGrant, resolvedPath: nil, refreshedBookmark: nil)
        }
        var stale = false
        do {
            let url = try URL(resolvingBookmarkData: data, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &stale)
            guard url.startAccessingSecurityScopedResource() else {
                states[folder.id] = .needsGrant
                return Activation(state: .needsGrant, resolvedPath: nil, refreshedBookmark: nil)
            }
            active[folder.id] = url
            states[folder.id] = .reachable
            let moved = url.standardizedFileURL.path != folder.path ? url.standardizedFileURL.path : nil
            let refreshed = stale ? Self.makeBookmark(for: url) : nil
            Trace.log("folder access active for \(folder.name)\(stale ? " (bookmark refreshed)" : "")")
            return Activation(state: .reachable, resolvedPath: moved, refreshedBookmark: refreshed)
        } catch {
            states[folder.id] = .needsGrant
            Trace.log("bookmark for \(folder.name) could not be resolved: \(error.localizedDescription)")
            return Activation(state: .needsGrant, resolvedPath: nil, refreshedBookmark: nil)
        }
    }

    func deactivate(_ id: UUID) {
        active[id]?.stopAccessingSecurityScopedResource()
        active[id] = nil
        states[id] = nil
    }

    func hasAccess(_ folder: SyncFolder) -> Bool {
        state(of: folder) == .reachable
    }

    func state(of folder: SyncFolder) -> State {
        if Self.volumeIsUnmounted(folder) {
            // Remember that the disk was away, so the next look re-resolves the bookmark instead
            // of trusting a failure recorded while the volume was missing.
            states[folder.id] = nil
            return .unreachable(String(localized: "The disk this folder is on is not connected.",
                                       comment: "Shown when a registered folder lives on an unmounted volume"))
        }
        if let known = states[folder.id] { return known }
        // No cached answer: try now. A disk plugged in after launch gets picked up here.
        if Sandbox.isActive, folder.bookmark != nil {
            return activate(folder).state
        }
        if Sandbox.isActive { return .needsGrant }
        return folder.exists ? .reachable : .unreachable(Self.missingFolderMessage)
    }

    /// Asks the user to pick the folder again so a new bookmark can be made. Returns the chosen
    /// URL (which may be a new location if the folder was moved), or nil if cancelled.
    func requestGrant(for folder: SyncFolder) -> URL? {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.title = String(localized: "Allow access to \(folder.name)", comment: "Open panel title; the value is the folder name")
        panel.message = String(localized: "DriveSync needs your permission to read and write this folder. Select it and click Allow.",
                               comment: "Open panel message when re-granting folder access")
        panel.prompt = String(localized: "Allow", comment: "Open panel button that grants access to a folder")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = folder.url
        return panel.runModal() == .OK ? panel.url : nil
    }
}
