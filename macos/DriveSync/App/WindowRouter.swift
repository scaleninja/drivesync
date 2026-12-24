import AppKit
import SwiftUI

/// Opens the app's windows. Each one is an `NSWindow` hosting a SwiftUI view rather than a
/// SwiftUI scene: a menu bar app has no window at launch, so there is nowhere to pick up
/// SwiftUI's `openWindow` action from, and hosting the views directly also gives the control a
/// menu bar app needs — floating above other applications, one window per folder and direction,
/// and a frame that is remembered between launches.
@MainActor
final class WindowRouter: NSObject, NSWindowDelegate {
    static let shared = WindowRouter()

    private var controllers: [String: NSWindowController] = [:]

    // MARK: - Opening

    /// With `folder`, the wizard signs that registered folder in to Google again instead of
    /// adding a new one. A wizard left open would come forward as it was, so it is closed first.
    func showOnboarding(reauthorizing folder: SyncFolder? = nil) {
        if folder != nil { dismiss(id: WindowID.onboarding) }
        present(id: WindowID.onboarding,
                title: String(localized: "Add Folder to DriveSync", comment: "Title of the setup wizard window"),
                resizable: false) {
            OnboardingView(reauthorizing: folder)
        }
    }

    func showSettings() {
        present(id: WindowID.settings,
                title: String(localized: "DriveSync Settings", comment: "Title of the settings window"),
                resizable: false) {
            SettingsView()
        }
    }

    func showSync(_ folder: SyncFolder, mode: SyncMode) {
        // One window per folder and direction, so choosing the same action twice brings the
        // existing window forward instead of starting a second run against the same folder.
        present(id: syncID(folder: folder, mode: mode),
                title: "\(folder.name) — \(mode.longTitle)",
                resizable: true,
                defaultSize: NSSize(width: 980, height: 640)) {
            SyncWindowView(request: SyncRequest(folderID: folder.id, mode: mode))
        }
    }

    /// The direction can be changed from inside a sync window, so its title and its identity have
    /// to follow: the title names the action the buttons now perform, and re-keying keeps the
    /// menu's matching action pointed at this window instead of opening a second one. If a window
    /// for the new direction already exists, this one keeps its old key and only the title moves.
    func syncWindow(_ window: NSWindow, changedTo mode: SyncMode, folder: SyncFolder) {
        let title = "\(folder.name) — \(mode.longTitle)"
        if window.title != title { window.title = title }

        let id = syncID(folder: folder, mode: mode)
        // A key already in use belongs to another window: leave this one where it is, or closing
        // either window would clear the other's entry.
        guard window.identifier?.rawValue != id, controllers[id] == nil else { return }
        if let old = window.identifier?.rawValue, let controller = controllers[old] {
            controllers[old] = nil
            controllers[id] = controller
        }
        window.identifier = NSUserInterfaceItemIdentifier(id)
    }

    private func syncID(folder: SyncFolder, mode: SyncMode) -> String {
        "\(WindowID.sync).\(folder.id.uuidString).\(mode.rawValue)"
    }

    /// Closes a window the app opened, if it is open.
    func dismiss(id: String) {
        controllers[id]?.close()
        controllers[id] = nil
    }

    // MARK: - Hosting

    private func present<Content: View>(id: String,
                                        title: String,
                                        resizable: Bool,
                                        defaultSize: NSSize? = nil,
                                        @ViewBuilder content: () -> Content) {
        if let existing = controllers[id] {
            focus(existing.window)
            return
        }

        let hosting = NSHostingController(rootView: content().environment(AppState.shared))
        let window = NSWindow(contentViewController: hosting)
        window.title = title
        window.identifier = NSUserInterfaceItemIdentifier(id)
        window.styleMask = resizable
            ? [.titled, .closable, .miniaturizable, .resizable]
            : [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.delegate = self
        // Above other applications: a window opened from the menu bar would otherwise disappear
        // behind whatever the user switches to, and there is no Dock icon to bring it back.
        window.level = .floating
        window.collectionBehavior.insert(.moveToActiveSpace)
        if let defaultSize { window.setContentSize(defaultSize) }
        // Remembered per window kind; sync windows share one frame so they do not stack up.
        window.setFrameAutosaveName("DriveSync.\(id.split(separator: ".").first.map(String.init) ?? id)")
        if window.frame.origin == .zero { window.center() }

        let controller = NSWindowController(window: window)
        controllers[id] = controller
        focus(window)
        Trace.log("opened window \(id)")
    }

    private func focus(_ window: NSWindow?) {
        guard let window else { return }
        // Cooperative activation can leave an accessory app's window behind the frontmost app.
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let id = window.identifier?.rawValue else { return }
        controllers[id] = nil
    }
}
