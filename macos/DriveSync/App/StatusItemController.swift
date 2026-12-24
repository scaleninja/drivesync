import AppKit

/// The menu bar item and its menu.
///
/// Built with AppKit rather than SwiftUI's `MenuBarExtra`, which renders a menu item as one
/// plain string: each folder here is its name followed by the account it syncs as, a size
/// smaller and dimmed, which needs an attributed title. The menu is rebuilt each time it opens,
/// so it always reflects the current folders, accounts and results.
@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private var appState: AppState { AppState.shared }

    override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        statusItem.button?.image = MenuBarIcon.image
        statusItem.button?.toolTip = AppInfo.name
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        Trace.log("status item ready")
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if appState.folders.isEmpty {
            menu.addItem(disabled(String(localized: "No folders yet", comment: "Menu item when no folder has been added")))
        } else {
            for folder in appState.folders {
                menu.addItem(item(for: folder))
                menu.addItem(.separator())
            }
        }
        menu.addItem(action(String(localized: "Add Folder…", comment: "Menu item that opens the setup wizard"),
                            symbol: "plus", #selector(addFolder)))
        let settings = action(String(localized: "Settings…", comment: "Menu item that opens Settings"),
                              symbol: "gearshape", #selector(openSettings))
        settings.keyEquivalent = ","
        menu.addItem(settings)
        menu.addItem(action(String(localized: "About DriveSync", comment: "Menu item that opens the About window"),
                            symbol: "info.circle", #selector(showAbout)))
        menu.addItem(.separator())
        let quit = action(String(localized: "Quit DriveSync", comment: "Menu item that quits the app"),
                          symbol: nil, #selector(quit))
        quit.keyEquivalent = "q"
        menu.addItem(quit)
    }

    // MARK: - A folder

    /// One line: the folder's name, with the account it syncs with beside it. What happened
    /// last, and everything that can be done with the folder, is in the submenu.
    private func item(for folder: SyncFolder) -> NSMenuItem {
        let item = NSMenuItem()
        item.attributedTitle = title(for: folder)
        item.submenu = submenu(for: folder)
        item.representedObject = folder.id
        return item
    }

    private var nameAttributes: [NSAttributedString.Key: Any] {
        [.font: NSFont.menuFont(ofSize: 0), .foregroundColor: NSColor.labelColor]
    }

    /// A size down from the menu text, and dimmed, so the account reads as a note on the name
    /// rather than as part of it.
    private var accountAttributes: [NSAttributedString.Key: Any] {
        [.font: NSFont.menuFont(ofSize: NSFont.menuFont(ofSize: 0).pointSize - 2),
         .foregroundColor: NSColor.secondaryLabelColor]
    }

    private func title(for folder: SyncFolder) -> NSAttributedString {
        let title = NSMutableAttributedString(string: folder.name, attributes: nameAttributes)
        if let account = accountLine(for: folder) {
            title.append(NSAttributedString(string: "  \(account)", attributes: accountAttributes))
        }
        return title
    }

    /// The account the folder syncs as, or what is standing in the way of knowing it.
    private func accountLine(for folder: SyncFolder) -> String? {
        guard appState.hasAccess(folder) else {
            return String(localized: "access needed", comment: "Shown instead of the Drive folder when the app has no permission to use the local folder")
        }
        if let email = appState.accounts[folder.id]?.email { return email }
        guard folder.isInitialized else {
            return String(localized: "not set up", comment: "Shown instead of a Drive folder when dsync has not initialized the folder")
        }
        return folder.remoteDisplay
    }

    /// "Pushed 3 changes · 2 hr ago", with the leading failure reason when there was one.
    private func statusLine(for folder: SyncFolder) -> String? {
        guard let run = appState.lastRuns[folder.id] else { return nil }
        var line = String(localized: "\(run.summary) · \(Formatting.relativeDate(run.date))",
                          comment: "Menu: what the last run did and how long ago it was")
        if let first = run.failures.first {
            let reason = run.failures.count == 1
                ? first.info.shortLabel
                : String(localized: "\(first.info.shortLabel) and \(Plural.items(run.failures.count - 1)) more",
                         comment: "Menu: the first failure reason and how many others there were")
            line += " · \(reason)"
        }
        return line
    }

    private func submenu(for folder: SyncFolder) -> NSMenu {
        let menu = NSMenu()
        if let status = statusLine(for: folder) {
            menu.addItem(disabled(status))
            menu.addItem(.separator())
        }
        if !appState.hasAccess(folder) {
            menu.addItem(action(String(localized: "Grant Access…", comment: "Menu item that reopens the folder picker to restore access"),
                                symbol: "lock.folder", #selector(grantAccess), folder: folder))
            menu.addItem(.separator())
        }
        for mode in SyncMode.allCases {
            let item = action("\(mode.longTitle)…", symbol: mode.systemImage, #selector(sync), folder: folder)
            item.tag = SyncMode.allCases.firstIndex(of: mode) ?? 0
            item.isEnabled = appState.hasAccess(folder)
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let finder = action(String(localized: "Open in Finder", comment: "Menu item that opens the folder in Finder, showing what is inside it"),
                            symbol: "folder", #selector(openInFinder), folder: folder)
        finder.isEnabled = folder.exists
        menu.addItem(finder)
        let drive = action(String(localized: "Open on Google Drive", comment: "Menu item that opens the folder on the Drive website"),
                           symbol: "safari", #selector(openOnDrive), folder: folder)
        drive.isEnabled = folder.config?.driveURL != nil
        menu.addItem(drive)
        return menu
    }

    // MARK: - Items

    private func disabled(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func action(_ title: String, symbol: String?, _ selector: Selector, folder: SyncFolder? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
        item.target = self
        item.representedObject = folder?.id
        if let symbol {
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        }
        return item
    }

    private func folder(from sender: Any?) -> SyncFolder? {
        guard let id = (sender as? NSMenuItem)?.representedObject as? UUID else { return nil }
        return appState.folder(id: id)
    }

    // MARK: - Actions

    @objc private func addFolder() { WindowRouter.shared.showOnboarding() }
    @objc private func openSettings() { WindowRouter.shared.showSettings() }
    @objc private func showAbout() { AboutPanel.show() }
    @objc private func quit() { NSApp.terminate(nil) }

    @objc private func sync(_ sender: NSMenuItem) {
        guard let folder = folder(from: sender),
              SyncMode.allCases.indices.contains(sender.tag) else { return }
        WindowRouter.shared.showSync(folder, mode: SyncMode.allCases[sender.tag])
    }

    @objc private func grantAccess(_ sender: NSMenuItem) {
        guard let folder = folder(from: sender) else { return }
        appState.grantAccess(to: folder)
    }

    /// Opens the folder itself, so Finder shows what is inside it rather than highlighting it in
    /// its parent.
    @objc private func openInFinder(_ sender: NSMenuItem) {
        guard let folder = folder(from: sender) else { return }
        NSWorkspace.shared.open(folder.url)
    }

    @objc private func openOnDrive(_ sender: NSMenuItem) {
        guard let url = folder(from: sender)?.config?.driveURL else { return }
        NSWorkspace.shared.open(url)
    }
}
