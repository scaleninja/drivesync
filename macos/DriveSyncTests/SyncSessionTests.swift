import XCTest
@testable import DriveSync

/// Drives SyncSession and DsyncProcess against a shell script that behaves like dsync 0.4.x:
/// prints a plan as text, stops at the confirmation prompt (no trailing newline), reads the
/// answer, then prints execution lines. Real dsync needs OAuth, so this covers the process
/// plumbing instead. The JSON mode path has its own tests.
@MainActor
final class SyncSessionTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("DriveSyncTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    /// Writes the fake dsync behaviour to a temp script and returns the executable to run. The
    /// sandbox forbids executing files in the container, so the executable is a launcher inside
    /// the test bundle that runs the temp script with /bin/bash (see Resources/fake-dsync.sh).
    private func fakeDsync(_ body: String) throws -> URL {
        let script = tempDir.appendingPathComponent("dsync.sh")
        try ("#!/bin/bash\n" + body).write(to: script, atomically: true, encoding: .utf8)
        setenv("DSYNC_FAKE_SCRIPT", script.path, 1)
        let launcher = try XCTUnwrap(Bundle(for: SyncSessionTests.self).url(forResource: "fake-dsync", withExtension: "sh"))
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: launcher.path), "launcher must be executable in the bundle")
        return launcher
    }

    private func wait(for session: SyncSession, toReach phase: SyncSession.Phase, timeout: TimeInterval = 5) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while session.phase != phase {
            if Date() > deadline {
                XCTFail("timed out waiting for \(phase); phase is \(session.phase), log: \(session.log.map(\.text))")
                return
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func makeSession(_ dsync: URL, mode: SyncMode = .push, options: SyncOptions = SyncOptions()) -> SyncSession {
        let folder = SyncFolder(path: tempDir.path)
        // 0.4.2 has no --json, so the session falls back to parsing text.
        return SyncSession(folder: folder, dsync: dsync, mode: mode, options: options,
                           capabilities: DsyncCapabilities(version: "0.4.2"))
    }

    /// A pipe read can end anywhere, including inside a character. Decoding each read on its own
    /// garbled the path, and later events for that file no longer matched its row.
    func testCharactersSplitAcrossReadsArriveIntact() async throws {
        let dsync = try fakeDsync(#"""
        printf '\346'; sleep 0.3; printf '\227\245\346\234'; sleep 0.3; printf '\254.txt\r\ntail \303'; sleep 0.3; printf '\251'
        """#)
        let process = DsyncProcess(executable: dsync, arguments: [], currentDirectory: tempDir)
        var lines: [String] = []
        let done = expectation(description: "exits")
        process.onLine = { lines.append($0.text) }
        process.onExit = { _ in done.fulfill() }
        try process.start()
        await fulfillment(of: [done], timeout: 10)
        XCTAssertEqual(lines, ["\u{65E5}\u{672C}.txt", "tail \u{E9}"])
    }

    func testPlanPromptApplyAndExecution() async throws {
        let dsync = try fakeDsync("""
        echo "$@" > "$(dirname "$0")/args.txt"
        echo "+ photos/"
        echo "+ photos/a.jpg  1,234 B"
        echo "M docs/report.txt  12,340 B, local newer"
        echo "C notes.txt  conflict: remote is newer"
        echo "D old.txt  5 B, trash on Drive"
        echo "Addition count 2 src: 1,234 B"
        echo "Modification count 1 src: 12,340 B"
        echo "Deletion count 1 dst: 5 B"
        echo "Deletions move Drive entries to the trash (restorable from Drive for a while)."
        echo "Conflict count 1"
        printf "Proceed with the non-conflicting changes only, including 1 deletion(s)? [y/N]: "
        read answer
        if [ "$answer" != "y" ]; then exit 0; fi
        echo "+ mkdir    photos/"
        echo "^ uploaded photos/a.jpg"
        echo "x failed   docs/report.txt: HTTP 500" >&2
        echo "- trashed  old.txt"
        echo "push complete: 3 change(s)"
        echo "error: push finished with 1 failure(s) out of 4 item(s)" >&2
        exit 2
        """)
        var options = SyncOptions()
        options.delete = true
        let session = makeSession(dsync, mode: .push, options: options)
        defer { session.close(); AppState.shared.removeFolder(id: session.folder.id) }

        session.check()
        try await wait(for: session, toReach: .awaitingConfirmation)

        let args = try String(contentsOf: tempDir.appendingPathComponent("args.txt")).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(args, "push --delete -j 8")
        XCTAssertEqual(session.entries.map(\.path), ["photos/", "photos/a.jpg", "docs/report.txt", "notes.txt", "old.txt"])
        guard session.entries.count == 5 else { return XCTFail("plan not parsed: \(session.errorMessage ?? "no error")") }
        XCTAssertEqual(session.actionCount, 4)
        XCTAssertEqual(session.deletionCount, 1)
        XCTAssertEqual(session.conflictCount, 1)
        XCTAssertEqual(session.summary.additions?.count, 2)
        XCTAssertEqual(session.summary.deletions?.bytes, "5 B")
        XCTAssertEqual(session.summary.notes.count, 1)
        let prompt = try XCTUnwrap(session.prompt)
        XCTAssertTrue(prompt.conflictsOnly)
        XCTAssertEqual(prompt.deletions, 1)
        XCTAssertFalse(prompt.defaultYes)

        session.apply()
        // dsync exits non-zero when an item fails, so the run ends in failure even though most
        // of the plan went through.
        try await wait(for: session, toReach: .failed)

        XCTAssertEqual(session.entries[0].status, .done("mkdir"))
        XCTAssertEqual(session.entries[1].status, .done("uploaded"))
        XCTAssertEqual(session.entries[2].status, .failed("HTTP 500"))
        XCTAssertEqual(session.entries[3].status, .pending)   // conflict: never touched
        XCTAssertEqual(session.entries[4].status, .done("trashed"))
        XCTAssertEqual(session.doneCount, 3)
        XCTAssertEqual(session.failedCount, 1)
        XCTAssertEqual(session.completionMessage, "push complete: 3 change(s)")
        XCTAssertEqual(session.errorMessage, "push finished with 1 failure(s) out of 4 item(s)")
        XCTAssertEqual(AppState.shared.lastRuns[session.folder.id]?.summary, "1 failed")
    }

    func testDeclineLeavesEverythingUntouched() async throws {
        let dsync = try fakeDsync("""
        echo "+ a.txt  1 B"
        echo "Addition count 1 src: 1 B"
        printf "Proceed with the changes? [Y/n]: "
        read answer
        if [ "$answer" = "n" ]; then exit 0; fi
        echo "^ uploaded a.txt"
        echo "push complete: 1 change(s)"
        """)
        let session = makeSession(dsync)
        defer { session.close(); AppState.shared.removeFolder(id: session.folder.id) }

        session.check()
        try await wait(for: session, toReach: .awaitingConfirmation)
        session.decline()
        try await wait(for: session, toReach: .cancelled)
        // Give the process time to exit; the phase must stay cancelled even though exit was 0.
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(session.phase, .cancelled)
        XCTAssertEqual(session.entries.first?.status, .pending)
        XCTAssertNil(session.completionMessage)
    }

    func testUpToDate() async throws {
        let dsync = try fakeDsync("""
        echo "Everything is up to date."
        exit 0
        """)
        let session = makeSession(dsync, mode: .pull)
        defer { session.close(); AppState.shared.removeFolder(id: session.folder.id) }
        session.check()
        try await wait(for: session, toReach: .upToDate)
        XCTAssertEqual(session.summary.outcome, .upToDate)
    }

    func testNothingToTransferWithConflictsIsCompletedNotUpToDate() async throws {
        let dsync = try fakeDsync("""
        echo "C notes.txt  conflict: remote is newer"
        echo "Conflict count 1"
        echo "Conflicts are never overwritten: both sides differ and the destination is not older, or names collide."
        echo "Resolve them manually (see \\`dsync diff\\`), or re-run with --force to overwrite newer/modified files."
        echo "Nothing to transfer."
        exit 0
        """)
        let session = makeSession(dsync)
        defer { session.close(); AppState.shared.removeFolder(id: session.folder.id) }
        session.check()
        try await wait(for: session, toReach: .completed)
        XCTAssertEqual(session.summary.outcome, .nothingToTransfer)
        XCTAssertEqual(session.conflictCount, 1)
        XCTAssertEqual(session.summary.notes.count, 2)
    }

    func testDiffExitCodes() async throws {
        let dsync = try fakeDsync("""
        echo "+ a.txt  local only, 3 B"
        echo "- b.txt  remote only, 4 B"
        echo "2 file(s) differ: 1 local only, 1 remote only"
        exit 1
        """)
        let session = makeSession(dsync, mode: .diff)
        defer { session.close(); AppState.shared.removeFolder(id: session.folder.id) }
        session.check()
        try await wait(for: session, toReach: .completed)
        XCTAssertEqual(session.entries.map(\.kind), [.add, .remoteOnly])
        XCTAssertEqual(session.summary.outcome, .differ(count: 2, detail: "1 local only, 1 remote only"))
        XCTAssertNil(session.errorMessage)
    }

    func testErrorExit() async throws {
        let dsync = try fakeDsync("""
        echo "error: not inside a dsync workspace (no .gd directory found); run \\`dsync init\\`" >&2
        exit 2
        """)
        let session = makeSession(dsync)
        defer { session.close(); AppState.shared.removeFolder(id: session.folder.id) }
        session.check()
        try await wait(for: session, toReach: .failed)
        XCTAssertEqual(session.errorMessage, "not inside a dsync workspace (no .gd directory found); run `dsync init`")
    }

    func testStopKillsProcess() async throws {
        let dsync = try fakeDsync("""
        echo "+ a.txt  1 B"
        sleep 30
        """)
        let session = makeSession(dsync)
        defer { session.close(); AppState.shared.removeFolder(id: session.folder.id) }
        session.check()
        let deadline = Date().addingTimeInterval(5)
        while session.entries.isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(session.phase, .checking)
        session.stop()
        try await wait(for: session, toReach: .cancelled)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(session.phase, .cancelled)
    }

    func testInitSessionParsesConsentURLAndOutcome() async throws {
        let dsync = try fakeDsync("""
        if [ -z "$GOOGLE_CLIENT_ID" ] || [ -z "$GOOGLE_CLIENT_SECRET" ]; then echo "error: no client in env" >&2; exit 2; fi
        echo "Authorize this app by visiting:"
        echo ""
        echo "  https://accounts.google.com/o/oauth2/v2/auth?client_id=abc&redirect_uri=http%3A%2F%2F127.0.0.1%3A5555"
        echo ""
        echo "Waiting for the browser redirect..."
        sleep 0.2
        echo "Initialized $2 <-> My Drive/$4 (id 1XYZ)"
        exit 0
        """)
        let session = InitSession()
        var opened: [URL] = []
        session.openURL = { opened.append($0) }   // never launch a browser from a test
        let folder = tempDir.appendingPathComponent("gdrive")
        let creds = tempDir.appendingPathComponent("client_secret.json")
        try #"{"installed":{"client_id":"id.apps.googleusercontent.com","client_secret":"sec","project_id":"p"}}"#
            .write(to: creds, atomically: true, encoding: .utf8)
        session.start(dsync: dsync, folder: folder, remoteFolder: "backups/lab", depth: nil, credentials: creds)
        let deadline = Date().addingTimeInterval(5)
        while session.phase != .succeeded, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(session.phase, .succeeded)
        XCTAssertEqual(session.authURL?.host, "accounts.google.com")
        XCTAssertEqual(opened, [session.authURL].compactMap { $0 }, "the consent page is opened exactly once, by the app")
        XCTAssertEqual(session.outcome?.remoteFolder, "backups/lab")
        XCTAssertEqual(session.outcome?.localPath, folder.path)
        XCTAssertEqual(session.outcome?.remoteFolderId, "1XYZ")
    }
}
