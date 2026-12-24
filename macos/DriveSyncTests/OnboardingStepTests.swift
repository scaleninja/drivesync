import XCTest
@testable import DriveSync

/// The wizard's step plan. The regression these cover: the plan used to be recomputed from disk
/// on every render, so a successful `dsync init` (which creates .gd) silently removed the
/// Authorize step the wizard was standing on, and Continue and Back stopped working.
final class OnboardingStepTests: XCTestCase {
    typealias Step = OnboardingView.Step

    func testPlanForNewFolderIncludesSetupSteps() {
        XCTAssertEqual(Step.plan(needsInit: true), [.welcome, .folder, .credentials, .authorize, .done])
    }

    func testPlanForAlreadyInitializedFolderSkipsSetup() {
        XCTAssertEqual(Step.plan(needsInit: false), [.welcome, .folder, .done])
    }

    func testNavigationThroughFullPlan() {
        let plan = Step.plan(needsInit: true)
        XCTAssertEqual(Step.next(after: .welcome, in: plan), .folder)
        XCTAssertEqual(Step.next(after: .credentials, in: plan), .authorize)
        XCTAssertEqual(Step.next(after: .authorize, in: plan), .done)
        XCTAssertNil(Step.next(after: .done, in: plan))
        XCTAssertEqual(Step.previous(before: .authorize, in: plan), .credentials)
        XCTAssertNil(Step.previous(before: .welcome, in: plan))
    }

    /// Authorize is not part of the short plan; navigation must report that rather than
    /// silently doing nothing forever.
    func testStepOutsidePlanHasNoNeighbours() {
        let plan = Step.plan(needsInit: false)
        XCTAssertNil(Step.next(after: .authorize, in: plan))
        XCTAssertNil(Step.previous(before: .authorize, in: plan))
    }

    /// "Set Up Again…" used to land in the short plan, because the folder still had its config:
    /// an expired sign-in could never be renewed from the app.
    func testSigningInAgainRunsTheFullPlan() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("DriveSyncTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        let config = WorkspaceConfig.configURL(for: url)
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"remote_folder":"backups/lab","remote_folder_id":"1AbC","depth":-1}"#.utf8).write(to: config)

        let folder = SyncFolder(path: url.standardizedFileURL.path)
        XCTAssertNil(OnboardingView.reusableConfig(at: url, reauthorizing: folder))
        XCTAssertNil(OnboardingView.reusableConfig(at: folder.url, reauthorizing: folder))

        let other = SyncFolder(path: "/tmp/another-folder")
        XCTAssertEqual(OnboardingView.reusableConfig(at: url, reauthorizing: nil)?.remoteFolder, "backups/lab")
        XCTAssertEqual(OnboardingView.reusableConfig(at: url, reauthorizing: other)?.remoteFolder, "backups/lab")
    }
}
