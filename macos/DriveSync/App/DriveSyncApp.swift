import AppKit

enum WindowID {
    static let sync = "sync"
    static let onboarding = "onboarding"
    static let settings = "settings"
}

/// The app owns its menu bar item and its windows in AppKit, and draws their contents with
/// SwiftUI. A `MenuBarExtra` scene cannot render the menu this app needs, and an accessory app
/// has no window at launch to take SwiftUI's window-opening action from.
@main
enum DriveSyncMain {
    static func main() {
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        // Held for the lifetime of the process; NSApplication's delegate is a weak reference.
        Self.delegate = delegate
        application.run()
    }

    private static var delegate: AppDelegate?
}
