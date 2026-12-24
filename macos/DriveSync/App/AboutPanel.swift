import AppKit

/// The standard macOS About panel (icon, name, version and copyright from Info.plist) with a
/// credits block: what the app is, who makes it, and where dsync's source lives.
enum AboutPanel {
    @MainActor
    static func show() {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineSpacing = 2
        let base: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: paragraph,
        ]
        let credits = NSMutableAttributedString()
        credits.append(NSAttributedString(string: "\(AppInfo.tagline)\n\(AppInfo.builtOn)\n\n", attributes: base))
        credits.append(link(String(localized: "Product page",
                                   comment: "Link in the About window that opens the DriveSync website"),
                            to: AppInfo.productPage, base))
        credits.append(NSAttributedString(string: "\n", attributes: base))
        credits.append(link(String(localized: "dsync source on GitHub",
                                   comment: "Link in the About window that opens the dsync repository"),
                            to: AppInfo.dsyncSource, base))
        credits.append(NSAttributedString(string: "\n", attributes: base))
        credits.append(link(String(localized: "License Agreement",
                                   comment: "Link in the About window to the agreement the app is licensed under"),
                            to: AppInfo.licenseAgreement, base))
        credits.append(NSAttributedString(string: "\n\n\(AppState.shared.dsyncStatusText)\n\n", attributes: base))

        var small = base
        small[.font] = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize - 2)
        small[.foregroundColor] = NSColor.secondaryLabelColor
        credits.append(NSAttributedString(string: "Acknowledgements\n\(AppInfo.dsyncLicense)", attributes: small))

        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
        // The panel opens behind the frontmost app unless it is told otherwise, and an accessory
        // app has no Dock icon to click to bring it back.
        NSApp.windows.last { $0.isVisible && $0.title.localizedCaseInsensitiveContains("about") }?
            .orderFrontRegardless()
        Trace.log("about panel shown")
    }

    private static func link(_ text: String, to url: URL, _ base: [NSAttributedString.Key: Any]) -> NSAttributedString {
        var attributes = base
        attributes[.link] = url
        attributes[.foregroundColor] = NSColor.linkColor
        return NSAttributedString(string: text, attributes: attributes)
    }
}
