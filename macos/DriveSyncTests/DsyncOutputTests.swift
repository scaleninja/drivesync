import XCTest
@testable import DriveSync

final class DsyncOutputTests: XCTestCase {
    // MARK: Plan lines

    func testAddWithSize() throws {
        let e = try XCTUnwrap(DsyncOutput.planLine("+ photos/2026/a.jpg  1,234,567 B"))
        XCTAssertEqual(e.kind, .add)
        XCTAssertEqual(e.path, "photos/2026/a.jpg")
        XCTAssertEqual(e.note, "1,234,567 B")
        XCTAssertFalse(e.isDirectory)
    }

    func testMkdirLineHasNoNote() throws {
        let e = try XCTUnwrap(DsyncOutput.planLine("+ photos/2026/"))
        XCTAssertEqual(e.kind, .add)
        XCTAssertEqual(e.path, "photos/2026/")
        XCTAssertEqual(e.note, "")
        XCTAssertTrue(e.isDirectory)
    }

    func testModifyNewer() throws {
        let e = try XCTUnwrap(DsyncOutput.planLine("M docs/report.txt  12,340 B, local newer"))
        XCTAssertEqual(e.kind, .modify)
        XCTAssertEqual(e.path, "docs/report.txt")
        XCTAssertEqual(e.note, "12,340 B, local newer")
    }

    func testSkipConflictError() throws {
        XCTAssertEqual(DsyncOutput.planLine("! docs/Budget  skipped: remote is a Google-native document; not overwritten")?.kind, .skip)
        let c = try XCTUnwrap(DsyncOutput.planLine("C notes.txt  conflict: remote is newer"))
        XCTAssertEqual(c.kind, .conflict)
        XCTAssertEqual(c.note, "conflict: remote is newer")
        XCTAssertEqual(DsyncOutput.planLine("E bad.bin  error: permission denied")?.kind, .error)
    }

    func testDeletionLines() throws {
        let file = try XCTUnwrap(DsyncOutput.planLine("D old/report.txt  4,096 B, trash on Drive"))
        XCTAssertEqual(file.kind, .delete)
        XCTAssertEqual(file.path, "old/report.txt")
        let dir = try XCTUnwrap(DsyncOutput.planLine("D old/  delete locally"))
        XCTAssertEqual(dir.path, "old/")
        XCTAssertTrue(dir.isDirectory)
    }

    func testDiffLines() throws {
        let remote = try XCTUnwrap(DsyncOutput.planLine("- notes.txt  remote only, 12 B"))
        XCTAssertEqual(remote.kind, .remoteOnly)
        let mod = try XCTUnwrap(DsyncOutput.planLine("M a.txt  local newer  local: 2026-09-01T10:00:00.000Z  remote: 2026-08-01T10:00:00.000Z"))
        XCTAssertEqual(mod.path, "a.txt")
        XCTAssertEqual(mod.note, "local newer  local: 2026-09-01T10:00:00.000Z  remote: 2026-08-01T10:00:00.000Z")
    }

    func testPathWithSpaces() throws {
        let e = try XCTUnwrap(DsyncOutput.planLine("+ My Documents/2026 Q3/report v2.pdf  8 B"))
        XCTAssertEqual(e.path, "My Documents/2026 Q3/report v2.pdf")
        XCTAssertEqual(e.note, "8 B")
    }

    func testWalkerSkipNotice() throws {
        let e = try XCTUnwrap(DsyncOutput.planLine("! skip     socket.sock  (not a regular file)"))
        XCTAssertEqual(e.kind, .skip)
        XCTAssertEqual(e.path, "")
        XCTAssertEqual(e.note, "socket.sock  (not a regular file)")
    }

    func testNonPlanLinesAreRejected() {
        XCTAssertNil(DsyncOutput.planLine("Addition count 2 src: 1,234,567 B"))
        XCTAssertNil(DsyncOutput.planLine("Everything is up to date."))
        XCTAssertNil(DsyncOutput.planLine("Modification count 1 src: 12,340 B"))
        XCTAssertNil(DsyncOutput.planLine("x failed   a.txt: boom"))
        XCTAssertNil(DsyncOutput.planLine("^ uploaded a.txt"))
        XCTAssertNil(DsyncOutput.planLine(""))
        XCTAssertNil(DsyncOutput.planLine("M"))
    }

    // MARK: Summary lines

    func testSummaryLines() {
        XCTAssertEqual(DsyncOutput.summaryLine("Addition count 2 src: 1,234,567 B"), .additions(2, "1,234,567 B"))
        XCTAssertEqual(DsyncOutput.summaryLine("Modification count 1 src: 12,340 B"), .modifications(1, "12,340 B"))
        XCTAssertEqual(DsyncOutput.summaryLine("Deletion count 3 dst: 99 B"), .deletions(3, "99 B"))
        XCTAssertEqual(DsyncOutput.summaryLine("Skip count 4"), .skips(4))
        XCTAssertEqual(DsyncOutput.summaryLine("Error count 1"), .errors(1))
        XCTAssertEqual(DsyncOutput.summaryLine("Conflict count 2"), .conflicts(2))
        XCTAssertEqual(DsyncOutput.summaryLine("Everything is up to date."), .upToDate)
        XCTAssertEqual(DsyncOutput.summaryLine("Nothing to transfer."), .nothingToTransfer)
        XCTAssertEqual(DsyncOutput.summaryLine("local and remote are in sync"), .inSync)
        XCTAssertEqual(DsyncOutput.summaryLine("3 file(s) differ: 1 local only, 2 remote newer"), .differ(3, "1 local only, 2 remote newer"))
        XCTAssertEqual(DsyncOutput.summaryLine("Deletions move Drive entries to the trash (restorable from Drive for a while)."),
                       .note("Deletions move Drive entries to the trash (restorable from Drive for a while)."))
        XCTAssertNil(DsyncOutput.summaryLine("+ a.txt  1 B"))
    }

    func testSummaryAccumulates() {
        var s = PlanSummary()
        s.apply(.additions(2, "10 B"))
        s.apply(.deletions(1, "5 B"))
        s.apply(.conflicts(1))
        XCTAssertEqual(s.actionCount, 3)
        XCTAssertEqual(s.conflicts, 1)
    }

    // MARK: Prompt

    func testPromptVariants() throws {
        let plain = try XCTUnwrap(DsyncOutput.prompt("Proceed with the changes? [Y/n]: "))
        XCTAssertTrue(plain.defaultYes)
        XCTAssertEqual(plain.deletions, 0)
        XCTAssertFalse(plain.conflictsOnly)

        let conflicts = try XCTUnwrap(DsyncOutput.prompt("Proceed with the non-conflicting changes only? [y/N]: "))
        XCTAssertFalse(conflicts.defaultYes)
        XCTAssertTrue(conflicts.conflictsOnly)

        let deletions = try XCTUnwrap(DsyncOutput.prompt("Proceed with the changes, including 2 deletion(s)? [y/N]: "))
        XCTAssertEqual(deletions.deletions, 2)
        XCTAssertFalse(deletions.defaultYes)

        XCTAssertNil(DsyncOutput.prompt("Proceed with the changes"))
        XCTAssertNil(DsyncOutput.prompt("+ a.txt  1 B"))
    }

    // MARK: Execution lines

    func testExecLines() throws {
        XCTAssertEqual(DsyncOutput.execLine("^ uploaded docs/a.txt"), ExecEvent(verb: "uploaded", rest: "docs/a.txt"))
        XCTAssertEqual(DsyncOutput.execLine("^ updated  docs/a.txt"), ExecEvent(verb: "updated", rest: "docs/a.txt"))
        XCTAssertEqual(DsyncOutput.execLine("v downloaded a.txt"), ExecEvent(verb: "downloaded", rest: "a.txt"))
        XCTAssertEqual(DsyncOutput.execLine("+ mkdir    photos/2026/"), ExecEvent(verb: "mkdir", rest: "photos/2026/"))
        XCTAssertEqual(DsyncOutput.execLine("- trashed  old.txt"), ExecEvent(verb: "trashed", rest: "old.txt"))
        XCTAssertEqual(DsyncOutput.execLine("x failed   a.txt: HTTP 500"), ExecEvent(verb: "failed", rest: "a.txt: HTTP 500"))
        XCTAssertEqual(DsyncOutput.execLine("! skipped  a.txt  changed since the plan"), ExecEvent(verb: "skipped", rest: "a.txt  changed since the plan"))
        XCTAssertEqual(DsyncOutput.execLine("- gone     a.txt  already removed"), ExecEvent(verb: "gone", rest: "a.txt  already removed"))
        XCTAssertNil(DsyncOutput.execLine("+ a.txt  1 B"))
    }

    func testMatchEntryPrefersLongestPathAndExtractsDetail() throws {
        let entries = [
            try XCTUnwrap(DsyncOutput.planLine("+ a/")),
            try XCTUnwrap(DsyncOutput.planLine("+ a/b.txt  1 B")),
            try XCTUnwrap(DsyncOutput.planLine("+ a/b.txt.bak  1 B")),
            try XCTUnwrap(DsyncOutput.planLine("C c.txt  conflict: remote is newer")),
        ]
        let uploaded = try XCTUnwrap(DsyncOutput.matchEntry(for: ExecEvent(verb: "uploaded", rest: "a/b.txt"), in: entries))
        XCTAssertEqual(uploaded.index, 1)
        XCTAssertEqual(uploaded.detail, "")

        let failed = try XCTUnwrap(DsyncOutput.matchEntry(for: ExecEvent(verb: "failed", rest: "a/b.txt.bak: HTTP 500"), in: entries))
        XCTAssertEqual(failed.index, 2)
        XCTAssertEqual(failed.detail, "HTTP 500")

        let mkdir = try XCTUnwrap(DsyncOutput.matchEntry(for: ExecEvent(verb: "mkdir", rest: "a/"), in: entries))
        XCTAssertEqual(mkdir.index, 0)

        let skipped = try XCTUnwrap(DsyncOutput.matchEntry(for: ExecEvent(verb: "skipped", rest: "a/b.txt  changed since the plan"), in: entries))
        XCTAssertEqual(skipped.detail, "changed since the plan")

        // Conflicts are not actions and never match execution events.
        XCTAssertNil(DsyncOutput.matchEntry(for: ExecEvent(verb: "uploaded", rest: "c.txt"), in: entries))
    }

    // MARK: Completion, errors, init

    func testCompletionAndErrors() {
        XCTAssertEqual(DsyncOutput.completion("push complete: 3 change(s)")?.count, 3)
        XCTAssertEqual(DsyncOutput.completion("pull complete: 1 change(s)")?.verb, "pull")
        XCTAssertNil(DsyncOutput.completion("push finished with 1 failure(s) out of 3 item(s)"))
        XCTAssertEqual(DsyncOutput.errorMessage("error: push finished with 1 failure(s) out of 3 item(s)"), "push finished with 1 failure(s) out of 3 item(s)")
        XCTAssertNil(DsyncOutput.errorMessage("warning: something"))
    }

    func testInitOutput() throws {
        let url = try XCTUnwrap(DsyncOutput.authURL("  https://accounts.google.com/o/oauth2/v2/auth?client_id=x&redirect_uri=http%3A%2F%2F127.0.0.1%3A5555"))
        XCTAssertEqual(url.host, "accounts.google.com")
        XCTAssertNil(DsyncOutput.authURL("Authorize this app by visiting:"))

        let done = try XCTUnwrap(DsyncOutput.initialized("Initialized /Users/me/gdrive <-> My Drive/backups/lab (id 1AbCdEf)"))
        XCTAssertEqual(done.localPath, "/Users/me/gdrive")
        XCTAssertEqual(done.remoteFolder, "backups/lab")
        XCTAssertEqual(done.remoteFolderId, "1AbCdEf")
        let root = try XCTUnwrap(DsyncOutput.initialized("Initialized /Users/me/gdrive <-> My Drive/ (id 0AbC)"))
        XCTAssertEqual(root.remoteFolder, "")
    }

    func testStatusLines() {
        let line = DsyncOutput.statusLine("Remote folder   : My Drive/backups (id 1AbC)")
        XCTAssertEqual(line?.key, "Remote folder")
        XCTAssertEqual(line?.value, "My Drive/backups (id 1AbC)")
        XCTAssertEqual(DsyncOutput.statusLine("Local directory : /Users/me/Drive")?.value, "/Users/me/Drive")
        XCTAssertEqual(DsyncOutput.statusLine("Access token    : valid for 59 min (auto-refreshes)")?.key, "Access token")
        // Not status lines.
        XCTAssertNil(DsyncOutput.statusLine("no colon here"))
        XCTAssertNil(DsyncOutput.statusLine("Remote folder   :"))
    }

    func testVersion() {
        XCTAssertEqual(DsyncOutput.version("dsync 0.4.2 (https://scaleninja.com/drivesync/)"), "0.4.2")
    }

    // MARK: Arguments

    func testSyncOptionsArguments() {
        var o = SyncOptions()
        XCTAssertEqual(o.arguments(for: .pull), ["pull", "-j", "8"])
        o.delete = true
        o.force = true
        o.compare = .fast
        o.refresh = true
        o.threads = 4
        XCTAssertEqual(o.arguments(for: .push), ["push", "--delete", "--force", "--fast", "--refresh", "-j", "4"])
        // diff never takes --delete/--force
        XCTAssertEqual(o.arguments(for: .diff), ["diff", "--fast", "--refresh", "-j", "4"])
        o.threads = 999
        XCTAssertEqual(o.arguments(for: .diff).last, "64")
    }

    func testInitArguments() {
        let args = InitSession.arguments(folder: URL(fileURLWithPath: "/tmp/g"), remoteFolder: "a/b", depth: nil)
        XCTAssertEqual(args, ["init", "/tmp/g", "--remote-folder", "a/b"])
        let deep = InitSession.arguments(folder: URL(fileURLWithPath: "/tmp/g"), remoteFolder: "", depth: 2)
        XCTAssertEqual(deep.suffix(2), ["--depth", "2"])
    }

    /// Empty, "/" and "/a/b/" all mean the same place under My Drive.
    func testRemoteFolderNormalization() {
        XCTAssertEqual(InitSession.normalizedRemoteFolder(""), "")
        XCTAssertEqual(InitSession.normalizedRemoteFolder("/"), "")
        XCTAssertEqual(InitSession.normalizedRemoteFolder("  /  "), "")
        XCTAssertEqual(InitSession.normalizedRemoteFolder("backups/lab"), "backups/lab")
        XCTAssertEqual(InitSession.normalizedRemoteFolder("/backups/lab/"), "backups/lab")
        XCTAssertEqual(InitSession.arguments(folder: URL(fileURLWithPath: "/tmp/g"), remoteFolder: "/", depth: nil),
                       ["init", "/tmp/g", "--remote-folder", ""])
    }
}
