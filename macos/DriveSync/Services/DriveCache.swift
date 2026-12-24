import Foundation
import SQLite3

/// Read-only access to the remote index dsync keeps in `.gd/cache.db`, which maps every known
/// workspace path to its Google Drive file id. Used to open an exact item on Drive; the plan
/// output itself carries no ids.
///
/// Nothing is ever written. dsync serializes its own runs with a workspace lock, and SQLite
/// allows readers alongside a writer, so a lookup during a sync is safe; a failed lookup simply
/// means the menu item is not offered.
struct DriveCache {
    struct Entry: Hashable {
        let id: String
        let isDirectory: Bool
        /// A Google Docs, Sheets or Slides file, which dsync never transfers.
        let isNativeDocument: Bool

        /// Opens the item in the browser, whatever its type; Drive redirects to the right viewer.
        var url: URL? {
            isDirectory
                ? URL(string: "https://drive.google.com/drive/folders/\(id)")
                : URL(string: "https://drive.google.com/open?id=\(id)")
        }
    }

    let databaseURL: URL

    init(workspace: URL) {
        databaseURL = workspace
            .appendingPathComponent(".gd", isDirectory: true)
            .appendingPathComponent("cache.db")
    }

    var exists: Bool { FileManager.default.fileExists(atPath: databaseURL.path) }

    /// Looks up a workspace-relative path as dsync stores it (no leading or trailing slash).
    func entry(for path: String) -> Entry? {
        let key = Self.normalize(path)
        guard !key.isEmpty, exists else { return nil }
        guard let db = open() else { return nil }
        defer { sqlite3_close(db) }

        var statement: OpaquePointer?
        let sql = "SELECT id, is_dir, native_doc FROM files WHERE path = ?1"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        // SQLITE_TRANSIENT: SQLite copies the bytes, so the Swift string need not outlive the call.
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, key, -1, transient)
        guard sqlite3_step(statement) == SQLITE_ROW, let raw = sqlite3_column_text(statement, 0) else {
            return nil
        }
        return Entry(
            id: String(cString: raw),
            isDirectory: sqlite3_column_int(statement, 1) != 0,
            isNativeDocument: sqlite3_column_int(statement, 2) != 0
        )
    }

    /// dsync prints folders with a trailing slash; the cache stores them without one.
    static func normalize(_ path: String) -> String {
        var p = path
        while p.hasSuffix("/") { p.removeLast() }
        while p.hasPrefix("/") { p.removeFirst() }
        return p
    }

    private func open() -> OpaquePointer? {
        var db: OpaquePointer?
        // Read-only only. A write-ahead log awaiting recovery cannot be opened this way, and
        // recovering it from outside dsync's workspace lock would touch its index behind its
        // back; the menu item simply does not appear in that case.
        if sqlite3_open_v2(databaseURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK {
            return db
        }
        sqlite3_close(db)
        return nil
    }
}
