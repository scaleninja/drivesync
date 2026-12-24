import SQLite3
import XCTest
@testable import DriveSync

/// The reader for dsync's remote index. The schema mirrors `cache.rs`: one row per remote path
/// with its Drive file id.
final class DriveCacheTests: XCTestCase {
    private var workspace: URL!

    override func setUpWithError() throws {
        workspace = FileManager.default.temporaryDirectory.appendingPathComponent("DriveCacheTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: workspace.appendingPathComponent(".gd"), withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: workspace)
    }

    private func makeDatabase(rows: [(path: String, id: String, isDir: Bool, native: Bool)]) throws {
        let path = workspace.appendingPathComponent(".gd/cache.db").path
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        let schema = """
        CREATE TABLE files (path TEXT PRIMARY KEY, id TEXT NOT NULL, mtime_ms INTEGER NOT NULL,
            md5 TEXT, is_dir INTEGER NOT NULL, native_doc INTEGER NOT NULL, size INTEGER);
        """
        XCTAssertEqual(sqlite3_exec(db, schema, nil, nil, nil), SQLITE_OK)
        for row in rows {
            let sql = """
            INSERT INTO files(path, id, mtime_ms, md5, is_dir, native_doc, size)
            VALUES ('\(row.path)', '\(row.id)', 1, NULL, \(row.isDir ? 1 : 0), \(row.native ? 1 : 0), 10);
            """
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        }
    }

    func testLooksUpFilesAndFolders() throws {
        try makeDatabase(rows: [
            ("docs", "folder-id", true, false),
            ("docs/report.txt", "file-id", false, false),
            ("docs/Budget", "doc-id", false, true),
        ])
        let cache = DriveCache(workspace: workspace)
        XCTAssertTrue(cache.exists)

        let file = try XCTUnwrap(cache.entry(for: "docs/report.txt"))
        XCTAssertEqual(file.id, "file-id")
        XCTAssertFalse(file.isDirectory)
        XCTAssertEqual(file.url?.absoluteString, "https://drive.google.com/open?id=file-id")

        // dsync prints folders with a trailing slash; the cache stores them without one.
        let folder = try XCTUnwrap(cache.entry(for: "docs/"))
        XCTAssertEqual(folder.id, "folder-id")
        XCTAssertTrue(folder.isDirectory)
        XCTAssertEqual(folder.url?.absoluteString, "https://drive.google.com/drive/folders/folder-id")

        XCTAssertTrue(try XCTUnwrap(cache.entry(for: "docs/Budget")).isNativeDocument)
    }

    func testUnknownPathsAndMissingDatabaseReturnNil() throws {
        let empty = DriveCache(workspace: workspace)
        XCTAssertFalse(empty.exists)
        XCTAssertNil(empty.entry(for: "anything"))

        try makeDatabase(rows: [("a.txt", "id", false, false)])
        let cache = DriveCache(workspace: workspace)
        XCTAssertNil(cache.entry(for: "not-there.txt"), "a file that is only local has no Drive id yet")
        XCTAssertNil(cache.entry(for: ""))
        XCTAssertNil(cache.entry(for: "/"))
    }

    func testQuoteInPathIsNotInjected() throws {
        try makeDatabase(rows: [("a.txt", "id", false, false)])
        let cache = DriveCache(workspace: workspace)
        // Bound as a parameter, so this is a lookup that finds nothing, not SQL.
        XCTAssertNil(cache.entry(for: "' OR 1=1 --"))
        XCTAssertNotNil(cache.entry(for: "a.txt"), "the table is still intact")
    }

    func testDamagedDatabaseIsIgnored() throws {
        let path = workspace.appendingPathComponent(".gd/cache.db")
        try Data("this is not a database".utf8).write(to: path)
        XCTAssertNil(DriveCache(workspace: workspace).entry(for: "a.txt"))
    }

    func testNormalizeMatchesDsyncPaths() {
        XCTAssertEqual(DriveCache.normalize("docs/"), "docs")
        XCTAssertEqual(DriveCache.normalize("/docs/a.txt"), "docs/a.txt")
        XCTAssertEqual(DriveCache.normalize("a//"), "a", "every trailing slash is stripped")
        XCTAssertEqual(DriveCache.normalize(""), "")
    }
}
