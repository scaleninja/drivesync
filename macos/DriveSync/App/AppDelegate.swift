import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: StatusItemController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // No Dock icon: the app lives in the menu bar. LSUIElement says the same in Info.plist;
        // this makes it true even when the binary is launched directly.
        NSApp.setActivationPolicy(.accessory)
        statusItem = StatusItemController()
        let state = AppState.shared
        Trace.log("launched; sandboxed=\(Sandbox.isActive) folders=\(state.folders.count) dsync=\(state.dsync?.url.path ?? "none")")
        if state.folders.isEmpty {
            // First launch: nothing configured yet, so start the wizard.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                WindowRouter.shared.showOnboarding()
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        SessionRegistry.shared.stopAll()
        return .terminateNow
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }
}
