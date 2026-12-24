import AppKit
import UniformTypeIdentifiers

/// Finder's own icons for the paths in a plan. A file that exists locally gets its real icon,
/// including any custom one; anything that only exists on Drive gets the system icon for its
/// file type, taken from the extension.
///
/// Both lookups touch the disk, and a table can hold thousands of rows that are redrawn on every
/// scroll, so results are cached. The per-path cache is bounded and is cleared when a window
/// builds a new plan, since files appear and disappear between runs.
enum FileIcons {
    static let size = NSSize(width: 16, height: 16)
    /// Enough for a long table without holding an icon for every file in a large sync.
    private static let pathCacheLimit = 2000

    private static let lock = NSLock()
    private static var byType: [String: NSImage] = [:]
    private static var byPath: [String: NSImage] = [:]

    /// - Parameters:
    ///   - path: workspace-relative path as the app stores it (folders end in "/").
    ///   - root: the local folder, when one is known.
    static func icon(for path: String, root: URL?) -> NSImage {
        if let root {
            let key = "\(root.path)/\(path)"
            lock.lock()
            let hit = byPath[key]
            lock.unlock()
            if let hit { return hit }

            let local = root.appendingPathComponent(DriveCache.normalize(path))
            if FileManager.default.fileExists(atPath: local.path) {
                let icon = NSWorkspace.shared.icon(forFile: local.path)
                icon.size = size
                lock.lock()
                if byPath.count >= pathCacheLimit { byPath.removeAll(keepingCapacity: true) }
                byPath[key] = icon
                lock.unlock()
                return icon
            }
        }
        if path.hasSuffix("/") { return typeIcon(key: "public.folder", type: .folder) }
        let ext = (path as NSString).pathExtension.lowercased()
        guard !ext.isEmpty else { return typeIcon(key: "public.data", type: .data) }
        return typeIcon(key: "ext:\(ext)", type: UTType(filenameExtension: ext) ?? .data)
    }

    /// Drops the per-path cache, so a file created or deleted since the last run gets a fresh icon.
    static func forgetPaths() {
        lock.lock()
        byPath.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    private static func typeIcon(key: String, type: UTType) -> NSImage {
        lock.lock()
        let hit = byType[key]
        lock.unlock()
        if let hit { return hit }

        let icon = NSWorkspace.shared.icon(for: type)
        icon.size = size
        lock.lock()
        byType[key] = icon
        lock.unlock()
        return icon
    }
}
