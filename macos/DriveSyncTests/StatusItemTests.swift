import AppKit
import XCTest
@testable import DriveSync

/// The menu bar menu. It is built in AppKit so each folder can show three lines of mixed
/// typography, which means the structure is worth asserting: there is no way to see it from a
/// test otherwise.
@MainActor
final class StatusItemTests: XCTestCase {
    private var controller: StatusItemController!
    private var folder: SyncFolder!
    private var tempDir: URL!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("Menu-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        folder = AppState.shared.addFolder(at: tempDir)
        controller = StatusItemController()
    }

    override func tearDown() async throws {
        AppState.shared.removeFolder(id: folder.id)
        controller = nil
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        controller.menuNeedsUpdate(menu)
        return menu
    }

    /// The row for this test's folder. The menu also lists whatever folders the machine running
    /// the tests happens to have, so the row is found by the id its actions carry rather than by
    /// position.
    private func folderItem(in menu: NSMenu) throws -> NSMenuItem {
        let item = menu.items.first { menuItem in
            menuItem.submenu?.items.contains { $0.representedObject as? UUID == folder.id } ?? false
        }
        return try XCTUnwrap(item, "no row for the test folder")
    }

    func testTheMenuHasTheGlobalActions() throws {
        let menu = buildMenu()
        let titles = menu.items.map(\.title)
        for expected in ["Add Folder…", "Settings…", "About DriveSync", "Quit DriveSync"] {
            XCTAssertTrue(titles.contains(expected), "missing \(expected): \(titles)")
        }
        XCTAssertEqual(menu.items.first { $0.title == "Settings…" }?.keyEquivalent, ",")
        XCTAssertEqual(menu.items.first { $0.title == "Quit DriveSync" }?.keyEquivalent, "q")
        XCTAssertFalse(titles.contains { $0.hasPrefix("dsync ") },
                       "the version belongs in Settings, not the menu: \(titles)")
    }

    func testAFolderReadsAsItsNameFollowedByTheAccount() throws {
        let item = try folderItem(in: buildMenu())
        let title = try XCTUnwrap(item.attributedTitle, "the folder item needs mixed typography")
        XCTAssertFalse(title.string.contains("\n"), "one line: \(title.string)")
        XCTAssertTrue(title.string.hasPrefix(folder.name), "the name leads: \(title.string)")
        XCTAssertGreaterThan(title.string.count, folder.name.count, "the account follows it")

        // The name is the ordinary menu text.
        let nameFont = try XCTUnwrap(title.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        XCTAssertEqual(nameFont.pointSize, NSFont.menuFont(ofSize: 0).pointSize)
        XCTAssertEqual(title.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, .labelColor)

        // The account is a size smaller and faded.
        let accountIndex = folder.name.count + 2
        let accountFont = try XCTUnwrap(title.attribute(.font, at: accountIndex, effectiveRange: nil) as? NSFont)
        XCTAssertLessThan(accountFont.pointSize, nameFont.pointSize, "the account is smaller")
        XCTAssertEqual(title.attribute(.foregroundColor, at: accountIndex, effectiveRange: nil) as? NSColor,
                       .secondaryLabelColor, "the account is faded")
    }

    /// The submenu's order is the order a person works in: push, pull, compare, then the two
    /// ways of looking at the folder.
    func testTheSubmenuListsEveryActionInOrder() throws {
        let submenu = try XCTUnwrap(try folderItem(in: buildMenu()).submenu)
        let titles = submenu.items.filter { $0.action != nil }.map(\.title)
        XCTAssertEqual(titles, [
            "Push to Drive…",
            "Pull from Drive…",
            "Compare local and Drive…",
            "Open in Finder",
            "Open on Google Drive",
        ])
        // Every action knows which folder it belongs to.
        for item in submenu.items where item.action != nil {
            XCTAssertEqual(item.representedObject as? UUID, folder.id, item.title)
        }
    }

    /// What happened last belongs at the top of the submenu, above the actions.
    func testTheSubmenuLeadsWithTheLastRun() throws {
        let run = LastRun(date: Date(), mode: .push, summary: "Pushed 3 changes", succeeded: true)
        AppState.shared.recordRun(for: folder.id, run)
        defer { AppState.shared.removeFolder(id: folder.id) }

        let submenu = try XCTUnwrap(try folderItem(in: buildMenu()).submenu)
        let first = try XCTUnwrap(submenu.items.first)
        XCTAssertTrue(first.title.hasPrefix("Pushed 3 changes"), first.title)
        XCTAssertTrue(first.title.contains("·"), "and how long ago: \(first.title)")
        XCTAssertFalse(first.isEnabled, "it is a statement, not an action")
        XCTAssertTrue(submenu.items[1].isSeparatorItem, "then the actions")

        // The top-level line stays as the name and the account.
        let title = try XCTUnwrap(try folderItem(in: buildMenu()).attributedTitle).string
        XCTAssertFalse(title.contains("Pushed"), "the run is in the submenu, not the menu: \(title)")
    }

    /// A folder that is not set up cannot sync, and the menu has to say so rather than offering
    /// actions that would fail.
    func testAFolderWithoutDsyncStateOffersNoSyncActions() throws {
        let submenu = try XCTUnwrap(try folderItem(in: buildMenu()).submenu)
        let drive = try XCTUnwrap(submenu.items.first { $0.title == "Open on Google Drive" })
        XCTAssertFalse(drive.isEnabled, "the temp folder has no .gd, so there is nothing to open")
        let finder = try XCTUnwrap(submenu.items.first { $0.title == "Open in Finder" })
        XCTAssertTrue(finder.isEnabled, "the folder itself exists")
    }

    func testTheMenuSaysSoWhenThereAreNoFolders() throws {
        // Only meaningful when this test's folder is the only one; the machine running the tests
        // may have real folders registered, and removing those would be destructive.
        try XCTSkipUnless(AppState.shared.folders.count == 1, "other folders are registered on this machine")
        AppState.shared.removeFolder(id: folder.id)
        let menu = buildMenu()
        XCTAssertTrue(menu.items.contains { $0.title == "No folders yet" }, menu.items.map(\.title).description)
        XCTAssertNil(menu.items.first { $0.submenu != nil }, "no folder rows remain")
        folder = AppState.shared.addFolder(at: tempDir)   // restored for tearDown
    }
}

/// The direction can be changed inside a sync window, and the window has to follow it: the title
/// named the action the window was opened with, which is no longer the action its buttons perform.
@MainActor
final class SyncWindowTitleTests: XCTestCase {
    private var folder: SyncFolder!
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("drivesync-title-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        folder = AppState.shared.addFolder(at: tempDir)
    }

    override func tearDownWithError() throws {
        AppState.shared.removeFolder(id: folder.id)
        try? FileManager.default.removeItem(at: tempDir)
    }

    /// A bare window stands in for the hosted one: `syncWindow` is what the view calls, and going
    /// through `WindowRouter.showSync` would put a real window on screen during the test run.
    private func window(for mode: SyncMode) -> NSWindow {
        let window = NSWindow()
        window.title = "\(folder.name) — \(mode.longTitle)"
        window.identifier = NSUserInterfaceItemIdentifier("\(WindowID.sync).\(folder.id.uuidString).\(mode.rawValue)")
        return window
    }

    func testTheTitleFollowsTheChosenDirection() {
        let window = window(for: .diff)
        for mode in SyncMode.allCases {
            WindowRouter.shared.syncWindow(window, changedTo: mode, folder: folder)
            XCTAssertEqual(window.title, "\(folder.name) — \(mode.longTitle)")
        }
    }

    /// Re-keying is what keeps the menu's Push action pointed at a window switched to Push.
    func testTheWindowIsRekeyedToTheChosenDirection() {
        let window = window(for: .diff)
        WindowRouter.shared.syncWindow(window, changedTo: .push, folder: folder)
        XCTAssertEqual(window.identifier?.rawValue,
                       "\(WindowID.sync).\(folder.id.uuidString).\(SyncMode.push.rawValue)")
    }
}
