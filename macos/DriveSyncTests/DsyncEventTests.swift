import XCTest
@testable import DriveSync

/// Decoding of `dsync --json` events. Every sample here was captured from dsync 0.5.0.
final class DsyncEventTests: XCTestCase {
    private func decode(_ json: String, file: StaticString = #filePath, line: UInt = #line) throws -> DsyncEvent {
        try XCTUnwrap(DsyncEvent.decode(json), "did not decode: \(json)", file: file, line: line)
    }

    func testPlanItems() throws {
        guard case .plan(let dir) = try decode(#"{"dir": true, "event": "plan", "kind": "add", "note": "", "path": "drivesync-probe", "size": null}"#) else {
            return XCTFail("expected a plan event")
        }
        XCTAssertEqual(dir.kind, .add)
        XCTAssertEqual(dir.path, "drivesync-probe")
        XCTAssertTrue(dir.isDirectory)
        XCTAssertNil(dir.size)

        guard case .plan(let file) = try decode(#"{"dir": false, "event": "plan", "kind": "modify", "note": "12,340 B, local newer", "path": "docs/report.txt", "size": 12340}"#) else {
            return XCTFail("expected a plan event")
        }
        XCTAssertEqual(file.kind, .modify)
        XCTAssertEqual(file.size, 12340)
        XCTAssertEqual(file.note, "12,340 B, local newer")

        for (kind, expected) in [("delete", PlanKind.delete), ("skip", .skip), ("conflict", .conflict), ("error", .error)] {
            guard case .plan(let item) = try decode(#"{"event":"plan","kind":"\#(kind)","path":"p","dir":false,"size":null,"note":""}"#) else {
                return XCTFail("expected a plan event")
            }
            XCTAssertEqual(item.kind, expected)
        }
    }

    func testSummary() throws {
        let json = #"{"additions": {"bytes": 2054, "count": 3}, "conflicts": 1, "deletions": {"bytes": 88, "count": 2}, "errors": 0, "event": "summary", "modifications": {"bytes": 12340, "count": 1}, "skips": 4}"#
        guard case .summary(let summary) = try decode(json) else { return XCTFail("expected a summary event") }
        XCTAssertEqual(summary.additions, DsyncEvent.Counted(count: 3, bytes: 2054))
        XCTAssertEqual(summary.modifications.bytes, 12340)
        XCTAssertEqual(summary.deletions.count, 2)
        XCTAssertEqual(summary.skips, 4)
        XCTAssertEqual(summary.conflicts, 1)
    }

    func testPromptProgressResultDone() throws {
        guard case .prompt(let prompt) = try decode(#"{"event":"prompt","question":"Proceed with the changes, including 2 deletion(s)?","default_yes":false,"deletions":2,"conflicts":1}"#) else {
            return XCTFail("expected a prompt event")
        }
        XCTAssertFalse(prompt.defaultYes)
        XCTAssertEqual(prompt.deletions, 2)
        XCTAssertEqual(prompt.conflicts, 1)

        XCTAssertEqual(try decode(#"{"event":"progress","path":"a.bin","bytes":1048576,"total":4194304}"#),
                       .progress(path: "a.bin", bytes: 1_048_576, total: 4_194_304))
        // Downloads without a content length report no total.
        XCTAssertEqual(try decode(#"{"event":"progress","path":"b.bin","bytes":10,"total":null}"#),
                       .progress(path: "b.bin", bytes: 10, total: nil))

        guard case .result(let result) = try decode(#"{"event":"result","path":"a.txt","dir":false,"outcome":"uploaded","detail":""}"#) else {
            return XCTFail("expected a result event")
        }
        XCTAssertEqual(result.outcome, .uploaded)

        guard case .result(let failed) = try decode(#"{"event":"result","path":"b.txt","dir":false,"outcome":"failed","detail":"HTTP 500"}"#) else {
            return XCTFail("expected a result event")
        }
        XCTAssertEqual(failed.outcome, .failed)
        XCTAssertEqual(failed.detail, "HTTP 500")

        guard case .done(let done) = try decode(#"{"event":"done","command":"push","changes":7,"failures":0}"#) else {
            return XCTFail("expected a done event")
        }
        XCTAssertEqual(done.changes, 7)
        XCTAssertEqual(done.failures, 0)
        XCTAssertFalse(done.declined)
        XCTAssertFalse(done.dryRun)

        // `done` is the terminal event: failures are reported there, not as a second error.
        guard case .done(let failed) = try decode(#"{"event":"done","command":"pull","changes":3,"failures":2}"#) else {
            return XCTFail("expected a done event")
        }
        XCTAssertEqual(failed.failures, 2)

        guard case .done(let declined) = try decode(#"{"event":"done","command":"push","changes":0,"failures":0,"declined":true}"#) else {
            return XCTFail("expected a done event")
        }
        XCTAssertTrue(declined.declined)

        guard case .done(let dry) = try decode(#"{"event":"done","command":"push","changes":2,"failures":0,"dry_run":true}"#) else {
            return XCTFail("expected a done event")
        }
        XCTAssertTrue(dry.dryRun)
        XCTAssertEqual(dry.changes, 2)
    }

    func testErrorCodes() throws {
        guard case .failure(let failure) = try decode(#"{"code":"not_workspace","event":"error","message":"not inside a dsync workspace (no .gd directory found); run `dsync init`"}"#) else {
            return XCTFail("expected an error event")
        }
        XCTAssertEqual(failure.code, .notWorkspace)
        XCTAssertFalse(failure.code.needsAuthorization)

        guard case .failure(let transfer) = try decode(#"{"event":"error","code":"transfer_failed","message":"push finished with 3 failure(s) out of 10 item(s)","failures":3,"total":10}"#) else {
            return XCTFail("expected an error event")
        }
        XCTAssertEqual(transfer.failures, 3)
        XCTAssertEqual(transfer.total, 10)
        XCTAssertTrue(transfer.code.isRetryable)

        guard case .failure(let auth) = try decode(#"{"event":"error","code":"auth_expired","message":"token revoked"}"#) else {
            return XCTFail("expected an error event")
        }
        XCTAssertTrue(auth.code.needsAuthorization)

        // A code this app has never heard of must not break the run.
        guard case .failure(let future) = try decode(#"{"event":"error","code":"brand_new_code","message":"?"}"#) else {
            return XCTFail("expected an error event")
        }
        XCTAssertEqual(future.code, .internalError)
    }

    /// `status` reports the local facts; `--check` follows it with a separate `account` event.
    func testStatusAndAccountEvents() throws {
        let statusJSON = """
        {"cache":{"entries":8750,"path":"/x/.gd/cache.db","updated_at":"2026-09-17T16:30:35Z"},
         "case_insensitive":true,"depth":null,"event":"status","ignore_file":{"path":"/x/.driveignore","patterns":2},
         "remote_display":"My Drive","remote_folder":"","remote_folder_id":"0AK",
         "root":"/x","token":{"expires_in_secs":836}}
        """
        guard case .status(let status) = try decode(statusJSON) else { return XCTFail("expected a status event") }
        XCTAssertEqual(status.remoteDisplay, "My Drive")
        XCTAssertEqual(status.remoteFolderID, "0AK")
        XCTAssertEqual(status.cacheEntries, 8750)
        XCTAssertEqual(status.ignorePatterns, 2)
        XCTAssertEqual(status.tokenExpiresInSecs, 836)
        XCTAssertNil(status.depth, "an absent depth means unlimited")

        let accountJSON = #"{"email":"me@example.com","event":"account","name":"Me","remote_folder_ok":true,"storage_limit":21474836480,"storage_usage":9501432160}"#
        guard case .account(let account, let remoteOK) = try decode(accountJSON) else {
            return XCTFail("expected an account event")
        }
        XCTAssertEqual(account.email, "me@example.com")
        XCTAssertEqual(account.storageUsage, 9_501_432_160)
        XCTAssertEqual(remoteOK, true)
        XCTAssertEqual(account.storageDescription?.contains("of"), true)

        // An account event without an email is not usable.
        XCTAssertEqual(DsyncEvent.decode(#"{"event":"account","name":"Me"}"#), .unknown(name: "account"))
    }

    func testPlanDeletionCarriesItsSide() throws {
        guard case .plan(let remote) = try decode(#"{"event":"plan","kind":"delete","path":"old.txt","dir":false,"size":40,"note":"40 B, trash on Drive","side":"remote"}"#) else {
            return XCTFail("expected a plan event")
        }
        XCTAssertEqual(remote.side, .remote)
        guard case .plan(let local) = try decode(#"{"event":"plan","kind":"delete","path":"old.txt","dir":false,"size":40,"note":"40 B, delete locally","side":"local"}"#) else {
            return XCTFail("expected a plan event")
        }
        XCTAssertEqual(local.side, .local)
        guard case .plan(let add) = try decode(#"{"event":"plan","kind":"add","path":"a.txt","dir":false,"size":1,"note":"1 B"}"#) else {
            return XCTFail("expected a plan event")
        }
        XCTAssertNil(add.side, "only deletions carry a side")
    }

    func testCacheEvent() throws {
        XCTAssertEqual(try decode(#"{"event":"cache","entries":8750,"was":8748,"updated_at":"2026-09-18T00:00:00Z"}"#),
                       .cache(entries: 8750, was: 8748, updatedAt: "2026-09-18T00:00:00Z"))
    }

    func testDiffAndOtherEvents() throws {
        let json = #"{"event":"diff","change":"remote_newer","path":"a.txt","local":{"dir":false,"size":10,"mtime_ms":1,"md5":"x"},"remote":{"dir":false,"size":20,"mtime_ms":2,"md5":"y"}}"#
        guard case .diff(let item) = try decode(json) else { return XCTFail("expected a diff event") }
        XCTAssertEqual(item.change, "remote_newer")
        XCTAssertEqual(item.localSize, 10)
        XCTAssertEqual(item.remoteSize, 20)
        XCTAssertTrue(item.existsLocally)
        XCTAssertTrue(item.existsRemotely)

        guard case .diff(let remoteOnly) = try decode(#"{"event":"diff","change":"remote_only","path":"b.txt","local":null,"remote":{"dir":false,"size":5,"mtime_ms":2,"md5":"y"}}"#) else {
            return XCTFail("expected a diff event")
        }
        XCTAssertFalse(remoteOnly.existsLocally)

        XCTAssertEqual(try decode(#"{"event":"phase","message":"Scanning local files..."}"#), .phase(message: "Scanning local files..."))
        XCTAssertEqual(try decode(#"{"event":"outcome","outcome":"up_to_date"}"#), .outcome(.upToDate))
        XCTAssertEqual(try decode(#"{"event":"diff_summary","differ":3,"counts":{"local only":3}}"#), .diffSummary(differ: 3))
        XCTAssertEqual(try decode(#"{"event":"note","text":"Deletions move Drive entries to the trash."}"#),
                       .note(text: "Deletions move Drive entries to the trash."))
        XCTAssertEqual(try decode(#"{"event":"warning","code":"unreadable","path":"x","message":"permission denied"}"#),
                       .warning(code: "unreadable", path: "x", message: "permission denied"))
        XCTAssertEqual(try decode(#"{"event":"initialized","root":"/x","remote_folder":"backups","remote_folder_id":"1A"}"#),
                       .initialized(root: "/x", remoteFolder: "backups", remoteFolderID: "1A"))
        XCTAssertEqual(try decode(#"{"event":"auth_url","url":"https://accounts.google.com/o/oauth2/v2/auth?x=1"}"#),
                       .authURL(URL(string: "https://accounts.google.com/o/oauth2/v2/auth?x=1")!))
        XCTAssertEqual(try decode(#"{"event":"version","version":"0.5.0"}"#), .version("0.5.0"))
    }

    func testNonEventsAndUnknownEvents() throws {
        XCTAssertNil(DsyncEvent.decode(""))
        XCTAssertNil(DsyncEvent.decode("Initialized /x <-> My Drive/ (id 1)"), "text output is not an event")
        XCTAssertNil(DsyncEvent.decode("{not json"))
        XCTAssertNil(DsyncEvent.decode(#"{"no":"event field"}"#))
        // A future event type is reported, not dropped, so the caller can ignore it knowingly.
        XCTAssertEqual(try decode(#"{"event":"item_start","path":"a"}"#), .unknown(name: "item_start"))
    }

    // MARK: - Capabilities

    func testVersionGate() {
        XCTAssertFalse(DsyncCapabilities(version: "0.4.2").supportsJSONOutput)
        XCTAssertTrue(DsyncCapabilities(version: "0.5.0").supportsJSONOutput)
        XCTAssertTrue(DsyncCapabilities(version: "0.5.1").supportsJSONOutput)
        XCTAssertTrue(DsyncCapabilities(version: "1.0.0").supportsStatusCheck)
        XCTAssertFalse(DsyncCapabilities.unknown.supportsJSONOutput, "an unreadable version must not assume new features")
        XCTAssertFalse(DsyncCapabilities(version: "not a version").supportsJSONOutput)
    }

    /// Every command the app runs must use dsync's real flag. A rename that missed one call site
    /// produced `--jsonOutput`, which dsync rejects as a usage error.
    func testTheJSONFlagIsSpelledTheWayDsyncExpects() {
        XCTAssertEqual(DsyncCapabilities.jsonFlag, "--json")

        var options = SyncOptions()
        options.delete = true
        for mode in SyncMode.allCases {
            let arguments = [DsyncCapabilities.jsonFlag] + options.arguments(for: mode)
            XCTAssertEqual(arguments.first, "--json")
            XCTAssertEqual(arguments.dropFirst().first, mode.command)
        }

        let initArguments = InitSession.arguments(folder: URL(fileURLWithPath: "/tmp/g"), remoteFolder: "",
                                                  depth: nil, capabilities: DsyncCapabilities(version: "0.5.0"))
        XCTAssertEqual(initArguments.first, "--json")
        XCTAssertTrue(initArguments.contains("--no-browser"))
        XCTAssertEqual(SetupCheck.arguments(jsonOutput: true, check: true), ["--json", "status", "--check"])
        XCTAssertEqual(SetupCheck.arguments(jsonOutput: false, check: false), ["status"])
    }

    func testSemanticVersionParsing() {
        XCTAssertEqual(SemanticVersion(string: "0.5.0"), SemanticVersion(0, 5, 0))
        XCTAssertEqual(SemanticVersion(string: "v1.2.3"), SemanticVersion(1, 2, 3))
        XCTAssertEqual(SemanticVersion(string: "0.5"), SemanticVersion(0, 5, 0))
        XCTAssertEqual(SemanticVersion(string: "1.0.0-beta.1"), SemanticVersion(1, 0, 0))
        XCTAssertNil(SemanticVersion(string: "dsync"))
        XCTAssertTrue(SemanticVersion(0, 4, 9) < SemanticVersion(0, 5, 0))
        XCTAssertTrue(SemanticVersion(0, 10, 0) > SemanticVersion(0, 9, 9))
    }
}

/// `plan.reason` (dsync 0.5.0+): the stable identifier behind the English `note`.
extension DsyncEventTests {
    func testPlanReasonsDecode() throws {
        let cases: [(String, PlanKind, PlanReason)] = [
            ("local_newer", .modify, .localNewer),
            ("remote_newer", .modify, .remoteNewer),
            ("forced_destination_newer", .modify, .forcedDestinationNewer),
            ("modified_same_mtime", .modify, .modifiedSameMtime),
            ("case_collision", .conflict, .caseCollision),
            ("native_doc_not_overwritten", .skip, .nativeDocNotOverwritten),
            ("native_doc_no_export", .skip, .nativeDocNoExport),
            ("native_doc_not_trashed", .skip, .nativeDocNotTrashed),
            ("type_mismatch", .skip, .typeMismatch),
            ("type_mismatch_below", .skip, .typeMismatchBelow),
            ("outside_sync", .skip, .outsideSync),
            ("unreadable_folder", .skip, .unreadableFolder),
            ("unreadable", .error, .unreadable),
        ]
        for (raw, kind, expected) in cases {
            let json = #"{"event":"plan","kind":"\#(kind.rawValue == "M" ? "modify" : kind == .skip ? "skip" : kind == .conflict ? "conflict" : "error")","path":"p","dir":false,"size":1,"note":"prose","reason":"\#(raw)"}"#
            guard case .plan(let item)? = DsyncEvent.decode(json) else { return XCTFail("expected a plan event for \(raw)") }
            XCTAssertEqual(item.reason, expected, "reason \(raw)")
            XCTAssertFalse(expected.text.isEmpty)
        }
    }

    func testAddsAndDeletesCarryNoReasonAndUnknownOnesAreIgnored() throws {
        guard case .plan(let add)? = DsyncEvent.decode(#"{"event":"plan","kind":"add","path":"a","dir":false,"size":1,"note":"1 B"}"#) else {
            return XCTFail("expected a plan event")
        }
        XCTAssertNil(add.reason)

        guard case .plan(let future)? = DsyncEvent.decode(#"{"event":"plan","kind":"skip","path":"a","dir":false,"size":null,"note":"some new situation","reason":"invented_later"}"#) else {
            return XCTFail("expected a plan event")
        }
        XCTAssertNil(future.reason, "an unknown reason is dropped so the English note is used instead")
        XCTAssertEqual(future.note, "some new situation")
    }

    /// Every reason has to produce a phrase; a missing one would show an empty Details cell.
    func testEveryReasonHasWording() {
        for raw in ["local_newer", "remote_newer", "modified_same_mtime", "case_collision",
                    "type_mismatch", "unreadable", "forced_destination_newer",
                    "native_doc_not_overwritten", "native_doc_no_export", "native_doc_not_trashed",
                    "type_mismatch_below", "outside_sync", "unreadable_folder"] {
            let reason = PlanReason(rawValue: raw)
            XCTAssertNotNil(reason, "\(raw) is documented by dsync and must be known here")
            XCTAssertFalse(reason?.text.isEmpty ?? true, "\(raw) has no wording")
        }
    }
}
