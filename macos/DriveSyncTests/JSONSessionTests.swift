import XCTest
@testable import DriveSync

/// SyncSession driven by `dsync --json` events: plan, prompt, byte progress, per-item
/// results, and stable error codes. The fake dsync emits the same JSON lines dsync 0.5.0 does.
@MainActor
final class JSONSessionTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("Porcelain-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func fakeDsync(_ body: String) throws -> URL {
        let script = tempDir.appendingPathComponent("dsync.sh")
        try ("#!/bin/bash\n" + body).write(to: script, atomically: true, encoding: .utf8)
        setenv("DSYNC_FAKE_SCRIPT", script.path, 1)
        return try XCTUnwrap(Bundle(for: JSONSessionTests.self).url(forResource: "fake-dsync", withExtension: "sh"))
    }

    private func makeSession(_ dsync: URL, mode: SyncMode = .push, options: SyncOptions = SyncOptions()) -> SyncSession {
        SyncSession(folder: SyncFolder(path: tempDir.path), dsync: dsync, mode: mode, options: options,
                    capabilities: DsyncCapabilities(version: "0.5.0"))
    }

    private func wait(for session: SyncSession, toReach phase: SyncSession.Phase, timeout: TimeInterval = 5) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while session.phase != phase {
            if Date() > deadline {
                return XCTFail("timed out waiting for \(phase); phase is \(session.phase), log: \(session.log.map(\.text))")
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    func testPlanPromptProgressAndResults() async throws {
        let dsync = try fakeDsync(#"""
        echo "$@" > "$(dirname "$0")/args.txt"
        echo '{"event":"phase","message":"Scanning local files..."}'
        echo '{"event":"plan","kind":"add","path":"photos","dir":true,"size":null,"note":""}'
        echo '{"event":"plan","kind":"add","path":"photos/a.jpg","dir":false,"size":1000,"note":"1,000 B"}'
        echo '{"event":"plan","kind":"modify","path":"docs/report.txt","dir":false,"size":3000,"note":"3,000 B, local newer"}'
        echo '{"event":"plan","kind":"conflict","path":"notes.txt","dir":false,"size":null,"note":"remote is newer"}'
        echo '{"event":"plan","kind":"delete","path":"old.txt","dir":false,"size":40,"note":"40 B, trash on Drive","side":"remote"}'
        echo '{"event":"summary","additions":{"count":2,"bytes":1000},"modifications":{"count":1,"bytes":3000},"deletions":{"count":1,"bytes":40},"skips":0,"errors":0,"conflicts":1}'
        echo '{"event":"note","text":"Deletions move Drive entries to the trash."}'
        echo '{"event":"prompt","question":"Proceed with the non-conflicting changes only, including 1 deletion(s)?","default_yes":false,"deletions":1,"conflicts":1}'
        read answer
        if [ "$answer" != "y" ]; then exit 0; fi
        echo '{"event":"result","path":"photos","dir":true,"outcome":"mkdir","detail":""}'
        echo '{"event":"progress","path":"photos/a.jpg","bytes":500,"total":1000}'
        echo '{"event":"progress","path":"photos/a.jpg","bytes":1000,"total":1000}'
        echo '{"event":"result","path":"photos/a.jpg","dir":false,"outcome":"uploaded","detail":""}'
        echo '{"event":"result","path":"docs/report.txt","dir":false,"outcome":"failed","detail":"HTTP 500"}'
        echo '{"event":"result","path":"old.txt","dir":false,"outcome":"trashed","detail":""}'
        echo '{"event":"done","command":"push","changes":3,"failures":1}'
        exit 2
        """#)
        var options = SyncOptions()
        options.delete = true
        let session = makeSession(dsync, options: options)
        defer { session.close(); AppState.shared.removeFolder(id: session.folder.id) }

        session.check()
        try await wait(for: session, toReach: .awaitingConfirmation)

        let args = try String(contentsOf: tempDir.appendingPathComponent("args.txt")).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(args, "--json push --delete -j 8")
        XCTAssertTrue(session.usesJSONOutput)
        XCTAssertEqual(session.entries.map(\.path), ["photos/", "photos/a.jpg", "docs/report.txt", "notes.txt", "old.txt"])
        XCTAssertEqual(session.entries[1].size, 1000)
        XCTAssertTrue(session.entries[4].note.contains("Google Drive"), "a deletion says where the item goes: \(session.entries[4].note)")
        XCTAssertEqual(session.actionCount, 4)
        XCTAssertEqual(session.conflictCount, 1)
        XCTAssertEqual(session.deletionCount, 1)
        XCTAssertEqual(session.summary.additions?.count, 2)
        XCTAssertEqual(session.summary.additions?.bytes, "1,000 B")
        XCTAssertEqual(session.summary.transferBytes, 4000)
        XCTAssertEqual(session.summary.notes, ["Deletions move Drive entries to the trash."])
        XCTAssertEqual(session.prompt?.deletions, 1)
        XCTAssertTrue(session.prompt?.conflictsOnly == true)

        session.apply()
        try await wait(for: session, toReach: .failed)

        XCTAssertEqual(session.entries[0].status, .done("mkdir"))
        XCTAssertEqual(session.entries[1].status, .done("uploaded"))
        XCTAssertEqual(session.entries[2].status, .failed("HTTP 500"))
        XCTAssertEqual(session.entries[3].status, .pending, "a conflict is never touched")
        XCTAssertEqual(session.entries[4].status, .done("trashed"))
        XCTAssertEqual(session.doneCount, 3)
        XCTAssertEqual(session.failedCount, 1)
        XCTAssertEqual(session.errorCode, .transferFailed, "done carries the verdict; there is no second error event")
        XCTAssertEqual(session.recovery, .retry)
        XCTAssertNotNil(session.errorMessage)
    }

    func testByteProgressDrivesTheBar() async throws {
        let dsync = try fakeDsync(#"""
        echo '{"event":"plan","kind":"add","path":"big.bin","dir":false,"size":1000,"note":"1,000 B"}'
        echo '{"event":"summary","additions":{"count":1,"bytes":1000},"modifications":{"count":0,"bytes":0},"deletions":{"count":0,"bytes":0},"skips":0,"errors":0,"conflicts":0}'
        echo '{"event":"prompt","question":"Proceed with the changes?","default_yes":true,"deletions":0,"conflicts":0}'
        read answer
        echo '{"event":"progress","path":"big.bin","bytes":250,"total":1000}'
        sleep 0.4
        echo '{"event":"result","path":"big.bin","dir":false,"outcome":"uploaded","detail":""}'
        echo '{"event":"done","command":"push","changes":1,"failures":0}'
        """#)
        let session = makeSession(dsync)
        defer { session.close(); AppState.shared.removeFolder(id: session.folder.id) }

        session.check()
        try await wait(for: session, toReach: .awaitingConfirmation)
        XCTAssertEqual(session.bytesTotal, 1000)

        session.apply()
        // Catch the quarter-way point before the result event completes the file.
        let deadline = Date().addingTimeInterval(3)
        while session.bytesDone == 0, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(session.bytesDone, 250)
        XCTAssertEqual(session.progressFraction, 0.25)
        XCTAssertEqual(session.entries[0].fraction, 0.25)
        XCTAssertEqual(session.entries[0].percentText, "25%")

        try await wait(for: session, toReach: .completed)
        XCTAssertEqual(session.bytesDone, 1000, "a finished item counts its whole size")
        XCTAssertEqual(session.entries[0].status, .done("uploaded"))
    }

    /// A "no" answer ends the run through `done`, with nothing transferred.
    func testDeclinedRunEndsCleanly() async throws {
        let dsync = try fakeDsync(#"""
        echo '{"event":"plan","kind":"add","path":"a.txt","dir":false,"size":3,"note":"3 B"}'
        echo '{"event":"summary","additions":{"count":1,"bytes":3},"modifications":{"count":0,"bytes":0},"deletions":{"count":0,"bytes":0},"skips":0,"errors":0,"conflicts":0}'
        echo '{"event":"prompt","question":"Proceed with the changes?","default_yes":true,"deletions":0,"conflicts":0}'
        read answer
        if [ "$answer" = "n" ]; then
          echo '{"event":"done","command":"push","changes":0,"failures":0,"declined":true}'
          exit 0
        fi
        echo '{"event":"done","command":"push","changes":1,"failures":0}'
        """#)
        let session = makeSession(dsync)
        defer { session.close(); AppState.shared.removeFolder(id: session.folder.id) }

        session.check()
        try await wait(for: session, toReach: .awaitingConfirmation)
        session.decline()
        try await wait(for: session, toReach: .cancelled)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(session.phase, .cancelled, "a declined run is not a failure")
        XCTAssertNil(session.errorCode)
        XCTAssertEqual(session.entries[0].status, .pending)
        XCTAssertEqual(AppState.shared.lastRuns[session.folder.id]?.summary, "Declined")
    }

    func testErrorCodesMapToRecoveries() async throws {
        let cases: [(String, DsyncErrorCode, SyncSession.Recovery?)] = [
            ("auth_expired", .authExpired, .authorize),
            ("not_workspace", .notWorkspace, .setUpAgain),
            ("remote_folder_missing", .remoteFolderMissing, .setUpAgain),
            ("conflicts", .conflicts, .useForce),
            ("api", .api, .retry),
            ("delete_refused", .deleteRefused, nil),
        ]
        for (code, expected, recovery) in cases {
            let dsync = try fakeDsync("""
            echo '{"event":"error","code":"\(code)","message":"something went wrong"}'
            exit 2
            """)
            let session = makeSession(dsync)
            session.check()
            try await wait(for: session, toReach: .failed)
            XCTAssertEqual(session.errorCode, expected)
            XCTAssertEqual(session.recovery, recovery, "recovery for \(code)")
            XCTAssertEqual(session.errorMessage, "something went wrong")
            session.close()
            AppState.shared.removeFolder(id: session.folder.id)
        }
    }

    func testUpToDateAndDiff() async throws {
        let upToDate = try fakeDsync("""
        echo '{"event":"phase","message":"Scanning local files..."}'
        echo '{"event":"summary","additions":{"count":0,"bytes":0},"modifications":{"count":0,"bytes":0},"deletions":{"count":0,"bytes":0},"skips":0,"errors":0,"conflicts":0}'
        echo '{"event":"outcome","outcome":"up_to_date"}'
        """)
        let session = makeSession(upToDate, mode: .pull)
        session.check()
        try await wait(for: session, toReach: .upToDate)
        XCTAssertEqual(session.summary.outcome, .upToDate)
        session.close()
        AppState.shared.removeFolder(id: session.folder.id)

        let diff = try fakeDsync(#"""
        echo '{"event":"diff","change":"local_only","path":"a.txt","local":{"dir":false,"size":3,"mtime_ms":1,"md5":"x"},"remote":null}'
        echo '{"event":"diff","change":"remote_newer","path":"b.txt","local":{"dir":false,"size":4,"mtime_ms":1,"md5":"x"},"remote":{"dir":false,"size":9,"mtime_ms":2,"md5":"y"}}'
        echo '{"event":"diff_summary","differ":2,"counts":{"local only":1,"remote newer":1}}'
        exit 1
        """#)
        let compare = makeSession(diff, mode: .diff)
        defer { compare.close(); AppState.shared.removeFolder(id: compare.folder.id) }
        compare.check()
        try await wait(for: compare, toReach: .completed)
        XCTAssertEqual(compare.entries.map(\.kind), [.add, .modify])
        XCTAssertEqual(compare.entries.map(\.path), ["a.txt", "b.txt"])
        XCTAssertEqual(compare.summary.outcome, .differ(count: 2, detail: ""))
        XCTAssertNil(compare.errorCode)
    }

    func testWarningsAndUnknownEventsAreSurvivable() async throws {
        let dsync = try fakeDsync(#"""
        echo '{"event":"plan","kind":"error","path":"locked.bin","dir":false,"size":null,"note":"permission denied"}'
        echo '{"event":"warning","code":"unreadable","path":"locked.bin","message":"permission denied"}'
        echo '{"event":"warning","code":"special_file","path":"socket","message":"not a regular file"}'
        echo '{"event":"item_from_the_future","path":"x"}'
        echo '{"event":"summary","additions":{"count":0,"bytes":0},"modifications":{"count":0,"bytes":0},"deletions":{"count":0,"bytes":0},"skips":0,"errors":1,"conflicts":0}'
        echo '{"event":"outcome","outcome":"nothing_to_transfer"}'
        """#)
        let session = makeSession(dsync)
        defer { session.close(); AppState.shared.removeFolder(id: session.folder.id) }
        session.check()
        try await wait(for: session, toReach: .completed)
        XCTAssertEqual(session.entries.count, 1)
        XCTAssertEqual(session.entries[0].status, .failed("permission denied"))
        XCTAssertEqual(session.summary.notes, ["not a regular file"])
        XCTAssertEqual(session.summary.errors, 1)
        XCTAssertNil(session.errorCode, "warnings are not failures")
    }
}

/// The wizard's half of the JSON mode integration.
@MainActor
final class JSONInitTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("PorcelainInit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func fakeDsync(_ body: String) throws -> URL {
        let script = tempDir.appendingPathComponent("dsync.sh")
        try ("#!/bin/bash\n" + body).write(to: script, atomically: true, encoding: .utf8)
        setenv("DSYNC_FAKE_SCRIPT", script.path, 1)
        return try XCTUnwrap(Bundle(for: JSONInitTests.self).url(forResource: "fake-dsync", withExtension: "sh"))
    }

    func testArgumentsUseNoBrowserAndPorcelainWhenAvailable() {
        let folder = URL(fileURLWithPath: "/tmp/g")
        let modern = InitSession.arguments(folder: folder, remoteFolder: "backups/lab", depth: nil,
                                           capabilities: DsyncCapabilities(version: "0.5.0"))
        XCTAssertEqual(modern, ["--json", "init", "/tmp/g", "--remote-folder", "backups/lab", "--no-browser"])

        let old = InitSession.arguments(folder: folder, remoteFolder: "backups/lab", depth: 2,
                                        capabilities: DsyncCapabilities(version: "0.4.2"))
        XCTAssertEqual(old, ["init", "/tmp/g", "--remote-folder", "backups/lab", "--depth", "2"])
        XCTAssertFalse(old.contains("--no-browser"), "an older dsync would reject the flag")
    }

    func testConsentURLAndOutcomeFromEvents() async throws {
        let dsync = try fakeDsync(#"""
        if [ -z "$GOOGLE_CLIENT_ID" ]; then echo '{"event":"error","code":"usage","message":"no client"}'; exit 2; fi
        echo '{"event":"auth_url","url":"https://accounts.google.com/o/oauth2/v2/auth?client_id=abc"}'
        sleep 0.2
        echo '{"event":"initialized","root":"/tmp/gdrive","remote_folder":"backups/lab","remote_folder_id":"1XYZ"}'
        """#)
        let creds = tempDir.appendingPathComponent("client_secret.json")
        try #"{"installed":{"client_id":"id","client_secret":"secret"}}"#.write(to: creds, atomically: true, encoding: .utf8)

        let session = InitSession()
        var opened: [URL] = []
        session.openURL = { opened.append($0) }   // never launch a browser from a test
        session.start(dsync: dsync, folder: URL(fileURLWithPath: "/tmp/gdrive"), remoteFolder: "backups/lab",
                      depth: nil, credentials: creds, capabilities: DsyncCapabilities(version: "0.5.0"))

        let deadline = Date().addingTimeInterval(5)
        while session.phase != .succeeded, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(session.phase, .succeeded)
        XCTAssertEqual(session.authURL?.host, "accounts.google.com")
        XCTAssertEqual(opened.count, 1, "the app opens the consent page exactly once")
        XCTAssertEqual(session.outcome?.remoteFolder, "backups/lab")
        XCTAssertEqual(session.outcome?.remoteFolderId, "1XYZ")
        XCTAssertEqual(session.outcome?.remoteDisplay, "My Drive/backups/lab")
    }

    func testFailureCarriesItsCode() async throws {
        let dsync = try fakeDsync("""
        echo '{"event":"error","code":"auth_failed","message":"Google did not return a refresh token"}'
        exit 2
        """)
        let creds = tempDir.appendingPathComponent("client_secret.json")
        try #"{"installed":{"client_id":"id","client_secret":"secret"}}"#.write(to: creds, atomically: true, encoding: .utf8)

        let session = InitSession()
        session.openURL = { _ in XCTFail("nothing should be opened on failure") }
        session.start(dsync: dsync, folder: URL(fileURLWithPath: "/tmp/gdrive"), remoteFolder: "",
                      depth: nil, credentials: creds, capabilities: DsyncCapabilities(version: "0.5.0"))

        let deadline = Date().addingTimeInterval(5)
        while session.phase != .failed, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(session.phase, .failed)
        XCTAssertEqual(session.errorCode, .authFailed)
        XCTAssertEqual(session.errorMessage, "Google did not return a refresh token")
    }
}

/// Behaviour that only shows up under load or at the edges of a run.
@MainActor
final class SessionRobustnessTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("Robust-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func fakeDsync(_ body: String) throws -> URL {
        let script = tempDir.appendingPathComponent("dsync.sh")
        try ("#!/bin/bash\n" + body).write(to: script, atomically: true, encoding: .utf8)
        setenv("DSYNC_FAKE_SCRIPT", script.path, 1)
        return try XCTUnwrap(Bundle(for: SessionRobustnessTests.self).url(forResource: "fake-dsync", withExtension: "sh"))
    }

    private func makeSession(_ dsync: URL, mode: SyncMode = .push) -> SyncSession {
        SyncSession(folder: SyncFolder(path: tempDir.path), dsync: dsync, mode: mode, options: SyncOptions(),
                    capabilities: DsyncCapabilities(version: "0.5.0"))
    }

    private func wait(for session: SyncSession, toReach phase: SyncSession.Phase, timeout: TimeInterval = 20) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while session.phase != phase {
            if Date() > deadline { return XCTFail("timed out waiting for \(phase); phase is \(session.phase)") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    /// A run over thousands of files must not keep every output line in memory.
    func testTheOutputLogIsTrimmed() async throws {
        let dsync = try fakeDsync(#"""
        for i in $(seq 1 6000); do
          echo "{\"event\":\"plan\",\"kind\":\"add\",\"path\":\"f$i.txt\",\"dir\":false,\"size\":1,\"note\":\"1 B\"}"
        done
        echo '{"event":"summary","additions":{"count":6000,"bytes":6000},"modifications":{"count":0,"bytes":0},"deletions":{"count":0,"bytes":0},"skips":0,"errors":0,"conflicts":0}'
        echo '{"event":"outcome","outcome":"nothing_to_transfer"}'
        echo '{"event":"done","command":"push","changes":0,"failures":0}'
        """#)
        let session = makeSession(dsync)
        defer { session.close(); AppState.shared.removeFolder(id: session.folder.id) }
        session.check()
        try await wait(for: session, toReach: .completed)

        XCTAssertEqual(session.entries.count, 6000, "every planned row is kept")
        XCTAssertLessThanOrEqual(session.log.count, 5000, "the log is capped")
        XCTAssertGreaterThan(session.droppedLogLines, 0, "the window can say that output was trimmed")
    }

    /// dsync killed without a word: no done, no error, just a non-zero exit.
    func testProcessThatDiesWithoutAnyEvent() async throws {
        let dsync = try fakeDsync("""
        echo '{"event":"phase","message":"Scanning local files..."}'
        kill -9 $$
        """)
        let session = makeSession(dsync)
        defer { session.close(); AppState.shared.removeFolder(id: session.folder.id) }
        session.check()
        try await wait(for: session, toReach: .failed)
        XCTAssertNotNil(session.errorMessage, "a silent death still has to say something")
    }

    /// Progress can go backwards after a retry; the aggregate must follow it rather than run away.
    func testProgressThatGoesBackwards() async throws {
        let dsync = try fakeDsync(#"""
        echo '{"event":"plan","kind":"add","path":"big.bin","dir":false,"size":1000,"note":"1,000 B"}'
        echo '{"event":"summary","additions":{"count":1,"bytes":1000},"modifications":{"count":0,"bytes":0},"deletions":{"count":0,"bytes":0},"skips":0,"errors":0,"conflicts":0}'
        echo '{"event":"prompt","question":"Proceed with the changes?","default_yes":true,"deletions":0,"conflicts":0}'
        read answer
        echo '{"event":"progress","path":"big.bin","bytes":800,"total":1000}'
        echo '{"event":"note","text":"retrying in 1.0s (connection reset)"}'
        echo '{"event":"progress","path":"big.bin","bytes":200,"total":1000}'
        sleep 0.3
        echo '{"event":"result","path":"big.bin","dir":false,"outcome":"uploaded","detail":""}'
        echo '{"event":"done","command":"push","changes":1,"failures":0}'
        """#)
        let session = makeSession(dsync)
        defer { session.close(); AppState.shared.removeFolder(id: session.folder.id) }
        session.check()
        try await wait(for: session, toReach: .awaitingConfirmation)
        session.apply()

        let deadline = Date().addingTimeInterval(3)
        while session.bytesDone == 0, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        // Whatever order the two reports arrive in, the total never exceeds the plan.
        XCTAssertLessThanOrEqual(session.bytesDone, 1000)
        try await wait(for: session, toReach: .completed)
        XCTAssertEqual(session.bytesDone, 1000)
        XCTAssertEqual(session.progressFraction, nil, "the bar is only shown while applying")
        XCTAssertTrue(session.summary.notes.contains { $0.contains("retrying") })
    }

    /// A comparison never prompts, so its stdin is closed at once and it cannot hang the window.
    func testComparisonClosesItsInput() async throws {
        let dsync = try fakeDsync(#"""
        if read -t 1 line; then echo '{"event":"error","code":"internal","message":"stdin was left open"}'; exit 2; fi
        echo '{"event":"outcome","outcome":"in_sync"}'
        """#)
        let session = makeSession(dsync, mode: .diff)
        defer { session.close(); AppState.shared.removeFolder(id: session.folder.id) }
        session.check()
        try await wait(for: session, toReach: .upToDate)
        XCTAssertNil(session.errorCode)
    }
}

/// Work is serialized per folder, because dsync takes a workspace lock.
@MainActor
final class SessionRegistryTests: XCTestCase {
    func testABusyFolderIsReported() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Registry-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appendingPathComponent("dsync.sh")
        try "#!/bin/bash\nsleep 5\n".write(to: script, atomically: true, encoding: .utf8)
        setenv("DSYNC_FAKE_SCRIPT", script.path, 1)
        let launcher = try XCTUnwrap(Bundle(for: SessionRegistryTests.self).url(forResource: "fake-dsync", withExtension: "sh"))

        let folder = SyncFolder(path: dir.path)
        XCTAssertFalse(SessionRegistry.shared.isBusy(folderID: folder.id))

        let session = SyncSession(folder: folder, dsync: launcher, mode: .push, options: SyncOptions(),
                                  capabilities: DsyncCapabilities(version: "0.5.0"))
        session.check()
        XCTAssertTrue(SessionRegistry.shared.isBusy(folderID: folder.id), "a running check makes the folder busy")

        session.stop()
        session.close()
        AppState.shared.removeFolder(id: folder.id)
        XCTAssertFalse(SessionRegistry.shared.isBusy(folderID: folder.id), "a closed session releases the folder")
    }
}

/// Regressions found in the production review.
@MainActor
final class SessionLifecycleTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("Lifecycle-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func fakeDsync(_ body: String) throws -> URL {
        let script = tempDir.appendingPathComponent("dsync.sh")
        try ("#!/bin/bash\n" + body).write(to: script, atomically: true, encoding: .utf8)
        setenv("DSYNC_FAKE_SCRIPT", script.path, 1)
        return try XCTUnwrap(Bundle(for: SessionLifecycleTests.self).url(forResource: "fake-dsync", withExtension: "sh"))
    }

    private func makeSession(_ dsync: URL, mode: SyncMode = .push) -> SyncSession {
        SyncSession(folder: SyncFolder(path: tempDir.path), dsync: dsync, mode: mode, options: SyncOptions(),
                    capabilities: DsyncCapabilities(version: "0.5.0"))
    }

    private func wait(for session: SyncSession, toReach phase: SyncSession.Phase, timeout: TimeInterval = 10) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while session.phase != phase {
            if Date() > deadline { return XCTFail("timed out waiting for \(phase); phase is \(session.phase)") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    /// Stop, then immediately Check Again: the first process's late exit must not settle the
    /// second run, which used to leave the window with buttons that did nothing.
    func testStopThenCheckAgainIsNotWedgedByTheOldProcess() async throws {
        let dsync = try fakeDsync(#"""
        echo '{"event":"plan","kind":"add","path":"a.txt","dir":false,"size":1,"note":"1 B"}'
        echo '{"event":"summary","additions":{"count":1,"bytes":1},"modifications":{"count":0,"bytes":0},"deletions":{"count":0,"bytes":0},"skips":0,"errors":0,"conflicts":0}'
        echo '{"event":"prompt","question":"Proceed with the changes?","default_yes":true,"deletions":0,"conflicts":0}'
        read answer
        echo '{"event":"done","command":"push","changes":1,"failures":0}'
        """#)
        let session = makeSession(dsync)
        defer { session.close(); AppState.shared.removeFolder(id: session.folder.id) }

        session.check()
        try await wait(for: session, toReach: .awaitingConfirmation)
        session.stop()                      // declines, process winding down
        session.check()                     // user immediately retries
        try await wait(for: session, toReach: .awaitingConfirmation)

        XCTAssertEqual(session.entries.count, 1, "the second run's plan replaced the first")
        session.apply()                     // the button must still be connected to a process
        try await wait(for: session, toReach: .completed)
        XCTAssertEqual(session.doneCount, 0)
        XCTAssertNil(session.errorCode)
    }

    /// dsync exiting while the prompt is on screen must settle the window rather than leave it
    /// waiting for an answer nothing will read.
    func testConfirmationWithoutAProcessSettlesTheWindow() async throws {
        let dsync = try fakeDsync(#"""
        echo '{"event":"plan","kind":"add","path":"a.txt","dir":false,"size":1,"note":"1 B"}'
        echo '{"event":"summary","additions":{"count":1,"bytes":1},"modifications":{"count":0,"bytes":0},"deletions":{"count":0,"bytes":0},"skips":0,"errors":0,"conflicts":0}'
        echo '{"event":"prompt","question":"Proceed with the changes?","default_yes":true,"deletions":0,"conflicts":0}'
        exit 0
        """#)
        let session = makeSession(dsync)
        defer { session.close(); AppState.shared.removeFolder(id: session.folder.id) }
        session.check()
        let deadline = Date().addingTimeInterval(5)
        while session.phase == .idle || session.phase == .checking, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try await Task.sleep(nanoseconds: 400_000_000)   // the process is gone by now
        XCTAssertNotEqual(session.phase, .awaitingConfirmation, "the window does not sit on a dead prompt")
        // And the buttons, if the user got to them first, do not leave it there either.
        session.apply()
        XCTAssertNotEqual(session.phase, .awaitingConfirmation)
    }

    /// Switching direction after a run clears the plan rather than relabelling it.
    func testChangingDirectionResetsThePlan() async throws {
        let dsync = try fakeDsync(#"""
        echo '{"event":"plan","kind":"add","path":"a.txt","dir":false,"size":1,"note":"1 B"}'
        echo '{"event":"summary","additions":{"count":1,"bytes":1},"modifications":{"count":0,"bytes":0},"deletions":{"count":0,"bytes":0},"skips":0,"errors":0,"conflicts":0}'
        echo '{"event":"outcome","outcome":"nothing_to_transfer"}'
        echo '{"event":"done","command":"push","changes":0,"failures":0}'
        """#)
        let session = makeSession(dsync)
        defer { session.close(); AppState.shared.removeFolder(id: session.folder.id) }
        session.check()
        try await wait(for: session, toReach: .completed)
        XCTAssertEqual(session.entries.count, 1)

        session.reset()
        XCTAssertEqual(session.phase, .idle)
        XCTAssertTrue(session.entries.isEmpty)
        XCTAssertEqual(session.actionCount, 0)
        XCTAssertNil(session.summary.outcome)
    }

    /// Deleted items are not part of the transfer total, so they must not inflate the progress.
    func testDeletionsDoNotCountTowardsTransferredBytes() async throws {
        let dsync = try fakeDsync(#"""
        echo '{"event":"plan","kind":"add","path":"a.txt","dir":false,"size":100,"note":"100 B"}'
        echo '{"event":"plan","kind":"delete","path":"old.bin","dir":false,"size":900,"note":"900 B","side":"remote"}'
        echo '{"event":"summary","additions":{"count":1,"bytes":100},"modifications":{"count":0,"bytes":0},"deletions":{"count":1,"bytes":900},"skips":0,"errors":0,"conflicts":0}'
        echo '{"event":"prompt","question":"Proceed with the changes, including 1 deletion(s)?","default_yes":false,"deletions":1,"conflicts":0}'
        read answer
        echo '{"event":"result","path":"a.txt","dir":false,"outcome":"uploaded","detail":""}'
        echo '{"event":"result","path":"old.bin","dir":false,"outcome":"trashed","detail":""}'
        echo '{"event":"done","command":"push","changes":2,"failures":0}'
        """#)
        let session = makeSession(dsync)
        defer { session.close(); AppState.shared.removeFolder(id: session.folder.id) }
        session.check()
        try await wait(for: session, toReach: .awaitingConfirmation)
        XCTAssertEqual(session.bytesTotal, 100, "deletions move no bytes")
        session.apply()
        try await wait(for: session, toReach: .completed)
        XCTAssertEqual(session.bytesDone, 100, "the trashed file's size is not transferred")
        XCTAssertEqual(session.doneCount, 2)
    }

    /// The counters the window reads on every redraw have to match the rows.
    func testCountsTrackTheRows() async throws {
        let dsync = try fakeDsync(#"""
        echo '{"event":"plan","kind":"add","path":"a.txt","dir":false,"size":1,"note":"1 B"}'
        echo '{"event":"plan","kind":"conflict","path":"b.txt","dir":false,"size":null,"note":"remote is newer"}'
        echo '{"event":"plan","kind":"delete","path":"c.txt","dir":false,"size":2,"note":"2 B","side":"local"}'
        echo '{"event":"summary","additions":{"count":1,"bytes":1},"modifications":{"count":0,"bytes":0},"deletions":{"count":1,"bytes":2},"skips":0,"errors":0,"conflicts":1}'
        echo '{"event":"prompt","question":"Proceed with the non-conflicting changes only, including 1 deletion(s)?","default_yes":false,"deletions":1,"conflicts":1}'
        read answer
        echo '{"event":"result","path":"a.txt","dir":false,"outcome":"failed","detail":"boom"}'
        echo '{"event":"result","path":"c.txt","dir":false,"outcome":"deleted","detail":""}'
        echo '{"event":"done","command":"pull","changes":1,"failures":1}'
        exit 2
        """#)
        let session = makeSession(dsync, mode: .pull)
        defer { session.close(); AppState.shared.removeFolder(id: session.folder.id) }
        session.check()
        try await wait(for: session, toReach: .awaitingConfirmation)
        XCTAssertEqual(session.actionCount, 2)
        XCTAssertEqual(session.conflictCount, 1)
        XCTAssertEqual(session.deletionCount, 1)

        session.apply()
        try await wait(for: session, toReach: .failed)
        XCTAssertEqual(session.failedCount, 1)
        XCTAssertEqual(session.doneCount, 1)
        XCTAssertEqual(session.terminalCount, 2)
        XCTAssertEqual(session.errorCode, .transferFailed)
    }
}

/// Failures keep their reason all the way from dsync to the window and the folder's history.
@MainActor
final class FailureReportingTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("Failures-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    func testAnAbusiveFileIsExplainedAndRemembered() async throws {
        let script = tempDir.appendingPathComponent("dsync.sh")
        // The detail is one JSON string inside the event, exactly as dsync sends it.
        try #"""
        #!/bin/bash
        echo '{"event":"plan","kind":"add","path":"docs/receipt.pdf","dir":false,"size":120,"note":"120 B"}'
        echo '{"event":"plan","kind":"add","path":"docs/ok.txt","dir":false,"size":10,"note":"10 B"}'
        echo '{"event":"summary","additions":{"count":2,"bytes":130},"modifications":{"count":0,"bytes":0},"deletions":{"count":0,"bytes":0},"skips":0,"errors":0,"conflicts":0}'
        echo '{"event":"prompt","question":"Proceed with the changes?","default_yes":true,"deletions":0,"conflicts":0}'
        read answer
        echo '{"event":"result","path":"docs/ok.txt","dir":false,"outcome":"downloaded","detail":""}'
        echo '{"event":"result","path":"docs/receipt.pdf","dir":false,"outcome":"failed","detail":"Drive API error 403 Forbidden: {\n  \"error\": {\n    \"code\": 403,\n    \"message\": \"This file has been identified as malware or spam and cannot be downloaded.\",\n    \"errors\": [\n      {\n        \"message\": \"This file has been identified as malware or spam and cannot be downloaded.\",\n        \"domain\": \"global\",\n        \"reason\": \"cannotDownloadAbusiveFile\"\n      }\n    ]\n  }\n}"}'
        echo '{"event":"done","command":"pull","changes":1,"failures":1}'
        exit 2
        """#.write(to: script, atomically: true, encoding: .utf8)
        setenv("DSYNC_FAKE_SCRIPT", script.path, 1)
        let launcher = try XCTUnwrap(Bundle(for: FailureReportingTests.self).url(forResource: "fake-dsync", withExtension: "sh"))

        let session = SyncSession(folder: SyncFolder(path: tempDir.path), dsync: launcher, mode: .pull,
                                  options: SyncOptions(), capabilities: DsyncCapabilities(version: "0.5.0"))
        defer { session.close() }

        session.check()
        var deadline = Date().addingTimeInterval(5)
        while session.phase != .awaitingConfirmation, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        session.apply()
        deadline = Date().addingTimeInterval(5)
        while session.phase != .failed, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }

        XCTAssertEqual(session.phase, .failed)
        let failed = try XCTUnwrap(session.entries.first { $0.path == "docs/receipt.pdf" })
        let info = try XCTUnwrap(failed.failure, "the row keeps what Google said")
        XCTAssertEqual(info.reason, "cannotDownloadAbusiveFile")
        XCTAssertEqual(info.statusCode, 403)
        XCTAssertTrue(failed.detailText.contains("malware"), "the Details cell explains it: \(failed.detailText)")
        XCTAssertFalse(failed.detailText.contains("{"), "and does not show raw JSON")

        XCTAssertEqual(session.failureGroups.map(\.label), ["Blocked by Google"])
        XCTAssertEqual(session.failureGroups.first?.count, 1)
        XCTAssertTrue(session.failureReport.contains("docs/receipt.pdf"))
        XCTAssertTrue(session.failureReport.contains("cannotDownloadAbusiveFile"))

        // The reason outlives the window.
        let run = try XCTUnwrap(AppState.shared.lastRuns[session.folder.id])
        XCTAssertEqual(run.failures.count, 1)
        XCTAssertEqual(run.failures.first?.path, "docs/receipt.pdf")
        XCTAssertEqual(run.failures.first?.info.reason, "cannotDownloadAbusiveFile")
        AppState.shared.removeFolder(id: session.folder.id)
    }
}

/// Running a second check in the same window.
@MainActor
final class RepeatedCheckTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("Repeat-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func wait(for session: SyncSession, toReach phase: SyncSession.Phase, timeout: TimeInterval = 10) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while session.phase != phase {
            if Date() > deadline { return XCTFail("timed out waiting for \(phase); phase is \(session.phase)") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    /// The window is reused after a partial pull: plan 5, transfer 3, check again and find 2.
    /// The second plan's numbers must replace the first one's, since the Pull button is titled
    /// from them.
    func testASecondCheckReplacesTheFirstPlansNumbers() async throws {
        // The fake plans five files on the first run and two on the second, the way dsync would
        // after three of them arrived.
        let script = tempDir.appendingPathComponent("dsync.sh")
        let state = tempDir.appendingPathComponent("runs.txt")
        try #"""
        #!/bin/bash
        STATE="$(dirname "$0")/runs.txt"
        RUN=$(cat "$STATE" 2>/dev/null || echo 0)
        echo $((RUN + 1)) > "$STATE"
        if [ "$RUN" = "0" ]; then
          for i in 1 2 3 4 5; do
            echo "{\"event\":\"plan\",\"kind\":\"add\",\"path\":\"f$i.bin\",\"dir\":false,\"size\":100,\"note\":\"100 B\"}"
          done
          echo '{"event":"summary","additions":{"count":5,"bytes":500},"modifications":{"count":0,"bytes":0},"deletions":{"count":0,"bytes":0},"skips":0,"errors":0,"conflicts":0}'
          echo '{"event":"prompt","question":"Proceed with the changes?","default_yes":true,"deletions":0,"conflicts":0}'
          read answer
          for i in 1 2 3; do
            echo "{\"event\":\"result\",\"path\":\"f$i.bin\",\"dir\":false,\"outcome\":\"downloaded\",\"detail\":\"\"}"
          done
          echo '{"event":"done","command":"pull","changes":3,"failures":0}'
        else
          for i in 4 5; do
            echo "{\"event\":\"plan\",\"kind\":\"add\",\"path\":\"f$i.bin\",\"dir\":false,\"size\":100,\"note\":\"100 B\"}"
          done
          echo '{"event":"summary","additions":{"count":2,"bytes":200},"modifications":{"count":0,"bytes":0},"deletions":{"count":0,"bytes":0},"skips":0,"errors":0,"conflicts":0}'
          echo '{"event":"prompt","question":"Proceed with the changes?","default_yes":true,"deletions":0,"conflicts":0}'
          read answer
        fi
        """#.write(to: script, atomically: true, encoding: .utf8)
        setenv("DSYNC_FAKE_SCRIPT", script.path, 1)
        _ = state
        let launcher = try XCTUnwrap(Bundle(for: RepeatedCheckTests.self).url(forResource: "fake-dsync", withExtension: "sh"))

        let session = SyncSession(folder: SyncFolder(path: tempDir.path), dsync: launcher, mode: .pull,
                                  options: SyncOptions(), capabilities: DsyncCapabilities(version: "0.5.0"))
        defer { session.close(); AppState.shared.removeFolder(id: session.folder.id) }

        session.check()
        try await wait(for: session, toReach: .awaitingConfirmation)
        XCTAssertEqual(session.actionCount, 5)
        XCTAssertEqual(session.bytesTotal, 500)

        session.apply()
        try await wait(for: session, toReach: .completed)
        XCTAssertEqual(session.doneCount, 3)

        // Check Again in the same window.
        session.check()
        try await wait(for: session, toReach: .awaitingConfirmation)
        XCTAssertEqual(session.entries.count, 2)
        XCTAssertEqual(session.actionCount, 2, "the Pull button is titled from this; it must follow the new plan")
        XCTAssertEqual(session.doneCount, 0, "the previous run's results are gone")
        XCTAssertEqual(session.terminalCount, 0)
        XCTAssertEqual(session.bytesTotal, 200)
        XCTAssertEqual(session.bytesDone, 0)
        XCTAssertEqual(session.summary.additions?.count, 2)
        XCTAssertTrue(session.failures.isEmpty)
    }
}

/// The Details column is built from `size` and `reason`, so it reads in the user's language
/// instead of repeating dsync's English note.
@MainActor
final class PlanDetailTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("Detail-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func run(_ planLines: [String], mode: SyncMode = .push) async throws -> SyncSession {
        let script = tempDir.appendingPathComponent("dsync.sh")
        let body = (["#!/bin/bash"] + planLines.map { "echo '\($0)'" } + [
            "echo '{\"event\":\"summary\",\"additions\":{\"count\":1,\"bytes\":1},\"modifications\":{\"count\":0,\"bytes\":0},\"deletions\":{\"count\":0,\"bytes\":0},\"skips\":0,\"errors\":0,\"conflicts\":0}'",
            "echo '{\"event\":\"outcome\",\"outcome\":\"nothing_to_transfer\"}'",
            "echo '{\"event\":\"done\",\"command\":\"push\",\"changes\":0,\"failures\":0}'",
        ]).joined(separator: "\n")
        try body.write(to: script, atomically: true, encoding: .utf8)
        setenv("DSYNC_FAKE_SCRIPT", script.path, 1)
        let launcher = try XCTUnwrap(Bundle(for: PlanDetailTests.self).url(forResource: "fake-dsync", withExtension: "sh"))
        let session = SyncSession(folder: SyncFolder(path: tempDir.path), dsync: launcher, mode: mode,
                                  options: SyncOptions(), capabilities: DsyncCapabilities(version: "0.5.0"))
        session.check()
        let deadline = Date().addingTimeInterval(5)
        while session.phase != .completed, session.phase != .upToDate, session.phase != .failed, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        return session
    }

    func testDetailsComeFromTheReasonNotTheEnglishNote() async throws {
        let session = try await run([
            #"{"event":"plan","kind":"modify","path":"a.txt","dir":false,"size":12340,"note":"12,340 B, local newer","reason":"local_newer"}"#,
            #"{"event":"plan","kind":"skip","path":"Budget","dir":false,"size":null,"note":"skipped: remote is a Google-native document; not overwritten","reason":"native_doc_not_overwritten"}"#,
            #"{"event":"plan","kind":"conflict","path":"notes.txt","dir":false,"size":40,"note":"conflict: remote is newer","reason":"remote_newer"}"#,
            #"{"event":"plan","kind":"error","path":"locked.bin","dir":false,"size":null,"note":"error: permission denied","reason":"unreadable"}"#,
        ])
        defer { session.close(); AppState.shared.removeFolder(id: session.folder.id) }

        let details = session.entries.map(\.detailText)
        XCTAssertTrue(details[0].contains(PlanReason.localNewer.text), details[0])
        XCTAssertFalse(details[0].contains("12,340 B"), "the size is formatted for the locale, not copied from dsync")
        XCTAssertEqual(details[1], PlanReason.nativeDocNotOverwritten.text)
        XCTAssertTrue(details[2].contains(PlanReason.remoteNewer.text), details[2])
        XCTAssertEqual(details[3], PlanReason.unreadable.text)
        for detail in details {
            XCTAssertFalse(detail.contains("skipped:"), "dsync's English prose is not shown: \(detail)")
            XCTAssertFalse(detail.contains("conflict:"), "dsync's English prose is not shown: \(detail)")
        }
    }

    func testAdditionsShowOnlyTheirSizeAndFoldersNothing() async throws {
        let session = try await run([
            #"{"event":"plan","kind":"add","path":"photos","dir":true,"size":null,"note":""}"#,
            #"{"event":"plan","kind":"add","path":"photos/a.jpg","dir":false,"size":2048,"note":"2,048 B"}"#,
        ])
        defer { session.close(); AppState.shared.removeFolder(id: session.folder.id) }
        XCTAssertEqual(session.entries[0].detailText, "", "a new folder has nothing to explain")
        XCTAssertFalse(session.entries[1].detailText.isEmpty)
        XCTAssertFalse(session.entries[1].detailText.contains("2,048 B"), "the size is formatted here")
    }

    /// A reason this version has never heard of, or a dsync too old to send one, keeps the note.
    func testUnknownOrMissingReasonFallsBackToDsyncsWording() async throws {
        let session = try await run([
            #"{"event":"plan","kind":"skip","path":"x","dir":false,"size":null,"note":"skipped: some brand new situation","reason":"invented_later"}"#,
            #"{"event":"plan","kind":"modify","path":"y","dir":false,"size":null,"note":"12,340 B, local newer"}"#,
        ])
        defer { session.close(); AppState.shared.removeFolder(id: session.folder.id) }
        XCTAssertEqual(session.entries[0].detailText, "skipped: some brand new situation")
        XCTAssertEqual(session.entries[1].detailText, "12,340 B, local newer")
    }

    /// A failure replaces the plan's wording with Google's, and the two never both appear.
    func testAFailureTakesOverTheDetailsCell() async throws {
        let session = try await run([
            #"{"event":"plan","kind":"modify","path":"a.txt","dir":false,"size":10,"note":"10 B, local newer","reason":"local_newer"}"#,
        ])
        defer { session.close(); AppState.shared.removeFolder(id: session.folder.id) }
        XCTAssertTrue(session.entries[0].detailText.contains(PlanReason.localNewer.text))

        var entry = session.entries[0]
        entry.failure = FailureInfo.parse(#"Drive API error 403 Forbidden: {"error":{"code":403,"message":"nope","errors":[{"reason":"storageQuotaExceeded"}]}}"#)
        XCTAssertEqual(entry.detailText, entry.failure?.explanation)
        XCTAssertFalse(entry.detailText.contains(PlanReason.localNewer.text))
    }
}
