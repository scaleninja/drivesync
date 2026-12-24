import XCTest
@testable import DriveSync

/// Exercises the real bundled dsync from inside the app's sandbox (the test host is DriveSync.app).
final class BundledDsyncTests: XCTestCase {
    private func bundledDsync() throws -> URL {
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/dsync")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: helper.path), "no bundled dsync in this build")
        return helper
    }

    func testBundledDsyncIsUniversalAndRunnable() throws {
        let dsync = try bundledDsync()
        let version = try XCTUnwrap(DsyncLocator.version(of: dsync))
        XCTAssertTrue(DsyncCapabilities(version: version).supportsJSONOutput,
                      "the bundled dsync must support --json; found \(version)")
        let archs = try Self.architectures(of: dsync)
        XCTAssertTrue(archs.contains("arm64"), "\(archs)")
        XCTAssertTrue(archs.contains("x86_64"), "the store build must run on Intel too: \(archs)")
    }

    /// Reads the Mach-O (or fat) header. Shelling out to `lipo` is not an option: the test host
    /// runs in the app sandbox.
    static func architectures(of url: URL) throws -> Set<String> {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        func be32(_ offset: Int) -> UInt32 {
            data[offset..<offset + 4].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        }
        func le32(_ offset: Int) -> UInt32 {
            data[offset..<offset + 4].reversed().reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        }
        func name(_ cpu: UInt32) -> String? {
            switch cpu {
            case 0x0100_0007: return "x86_64"
            case 0x0100_000C: return "arm64"
            default: return nil
            }
        }
        let magic = be32(0)
        // FAT_MAGIC / FAT_CIGAM (32-bit entries), big-endian header.
        if magic == 0xCAFE_BABE || magic == 0xBEBA_FECA {
            let count = Int(magic == 0xCAFE_BABE ? be32(4) : le32(4))
            var found: Set<String> = []
            for i in 0..<count {
                let cpu = magic == 0xCAFE_BABE ? be32(8 + i * 20) : le32(8 + i * 20)
                if let n = name(cpu) { found.insert(n) }
            }
            return found
        }
        // Thin MH_MAGIC_64 / MH_CIGAM_64.
        let cpu = magic == 0xCFFA_EDFE ? le32(4) : be32(4)
        return Set([name(cpu)].compactMap { $0 })
    }

    /// The bundled dsync really speaks JSON mode: a status run in a folder that is not a
    /// workspace must produce a single JSON error event with a stable code, and nothing on stderr.
    func testBundledDsyncEmitsPorcelainErrors() throws {
        let dsync = try bundledDsync()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("NotAWorkspace-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let process = Process()
        process.executableURL = dsync
        process.arguments = ["--json", "status"]
        process.currentDirectoryURL = dir
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        let stdout = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let stderr = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()

        XCTAssertEqual(process.terminationStatus, 2)
        XCTAssertEqual(stderr, "", "JSON mode keeps stderr empty")
        let events = stdout.split(separator: "\n").compactMap { DsyncEvent.decode(String($0)) }
        guard case .failure(let failure)? = events.last else {
            return XCTFail("expected an error event, got: \(stdout)")
        }
        XCTAssertEqual(failure.code, .notWorkspace)
    }

    /// dsync must be able to read and write a folder the user granted through a security-scoped
    /// bookmark, which is what the sandboxed app relies on. Skipped when no folder is
    /// registered on this machine.
    @MainActor
    func testBundledDsyncCanReadABookmarkedWorkspace() async throws {
        let dsync = try bundledDsync()
        let state = AppState.shared
        guard let folder = state.folders.first(where: { $0.isInitialized && state.hasAccess($0) }) else {
            throw XCTSkip("no initialized folder with access on this Mac")
        }
        let session = SyncSession(folder: folder, dsync: dsync, mode: .diff, options: SyncOptions())
        defer { session.close() }

        // `dsync status` only reads. Run it through the same process plumbing the app uses.
        let process = DsyncProcess(executable: dsync, arguments: ["status"], currentDirectory: folder.url)
        var lines: [String] = []
        let done = expectation(description: "status exits")
        process.onLine = { line in lines.append(line.text) }
        process.onExit = { status in
            XCTAssertEqual(status, 0, "dsync status failed: \(lines.joined(separator: "\n"))")
            done.fulfill()
        }
        try process.start()
        process.closeStdin()
        await fulfillment(of: [done], timeout: 30)

        XCTAssertTrue(lines.contains { $0.hasPrefix("Local directory") }, lines.joined(separator: "\n"))
        XCTAssertTrue(lines.contains { $0.hasPrefix("Remote folder") }, lines.joined(separator: "\n"))
    }
}

/// The licences of everything linked into the bundled helper travel with the app: the notices
/// ship as a bundle resource, which is what "accompanies the distribution" means for the crates
/// dsync links. Nothing in the app reads the file, so these tests are the only thing standing
/// between it and a silent disappearance.
final class BundledNoticesTests: XCTestCase {
    private func notices() throws -> String {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "THIRD-PARTY-NOTICES", withExtension: "md"),
                                "THIRD-PARTY-NOTICES.md is not in the app bundle")
        return try String(contentsOf: url, encoding: .utf8)
    }

    func testTheNoticesAreBundledAndSubstantial() throws {
        let text = try notices()
        XCTAssertGreaterThan(text.count, 100_000, "the notices look truncated: \(text.count) characters")
        for marker in ["MIT License", "Apache License", "## Licence texts"] {
            XCTAssertTrue(text.contains(marker), "missing \(marker)")
        }
    }

    /// The crates whose terms are strictest about attribution; losing one of these to a
    /// regeneration mistake is the failure worth catching.
    func testTheStrictlyAttributedCratesAreCovered() throws {
        let text = try notices()
        for crate in ["ring", "rustls", "webpki-roots", "subtle"] {
            XCTAssertTrue(text.contains("| \(crate) |"), "\(crate) is not listed in the components table")
        }
    }

    func testTheNoticesAreForTheMacBuild() throws {
        let text = try notices()
        XCTAssertTrue(text.contains("aarch64-apple-darwin") && text.contains("x86_64-apple-darwin"),
                      "the app ships a universal helper, so both macOS targets belong in the notices")
        XCTAssertFalse(text.contains("| windows-sys |"),
                       "regenerated for the wrong targets: Windows-only crates are not in this app")
    }

    /// Catches the helper being replaced without `Tools/update-notices.sh` being re-run.
    func testTheNoticesMatchTheBundledDsyncVersion() throws {
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/dsync")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: helper.path), "no bundled dsync in this build")
        let version = try XCTUnwrap(DsyncLocator.version(of: helper))
        XCTAssertTrue(try notices().contains("dsync \(version) links"),
                      "the notices were generated for a different dsync than the one bundled (\(version))")
    }
}
