import XCTest
@testable import DriveSync

final class FolderAccessTests: XCTestCase {
    func testBookmarkRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("FolderAccessTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let bookmark = try XCTUnwrap(FolderAccess.makeBookmark(for: dir))
        var stale = false
        let resolved = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &stale)
        XCTAssertEqual(resolved.standardizedFileURL.resolvingSymlinksInPath().path, dir.standardizedFileURL.resolvingSymlinksInPath().path)
        XCTAssertFalse(stale)
    }

    @MainActor
    func testFolderWithoutBookmarkNeedsGrantOnlyInSandbox() {
        let folder = SyncFolder(path: "/nonexistent/DriveSyncTests")
        let state = FolderAccess.shared.state(of: folder)
        if Sandbox.isActive {
            XCTAssertEqual(state, .needsGrant)
        } else {
            XCTAssertEqual(state, .unreachable("The folder no longer exists at this path."))
        }
        XCTAssertFalse(FolderAccess.shared.hasAccess(folder))
    }

    func testSyncFolderDecodesWithoutBookmark() throws {
        let json = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","path":"/tmp/x"}"#
        let folder = try JSONDecoder().decode(SyncFolder.self, from: Data(json.utf8))
        XCTAssertNil(folder.bookmark)
        XCTAssertEqual(folder.path, "/tmp/x")
    }
}
