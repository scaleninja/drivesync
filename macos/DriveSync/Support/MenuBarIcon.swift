import AppKit

/// The status item glyph: the sync arrows and ScaleNinja mark from AppIcon.icon, without the
/// tile, as a template image so it follows the menu bar appearance. The viewBox is cropped to
/// the glyph's bounds instead of the tile's padding.
///
/// Drawn lighter than the app icon: thinner arrows, a smaller mark and a touch of transparency
/// put about as much ink on the bar as one of Apple's own symbols. At the app icon's weight it
/// was the heaviest item up there.
enum MenuBarIcon {
    private static let viewBox = (x: 8.0, y: 15.0, width: 112.0, height: 98.0)

    /// Status items are 22 pt tall and system symbols about 16-18 pt. The width follows the
    /// glyph's aspect ratio.
    static let pointHeight: CGFloat = 18

    private static let svg = """
    <svg xmlns="http://www.w3.org/2000/svg" viewBox="\(viewBox.x) \(viewBox.y) \(viewBox.width) \(viewBox.height)" fill="none">
      <g opacity=".85">
        <path d="M44 27a42 42 0 0 1 61 39" stroke="black" stroke-width="7.5" stroke-linecap="round"/>
        <path d="m94 60 11 17 11-17" fill="black"/>
        <path d="M84 101A42 42 0 0 1 23 62" stroke="black" stroke-width="7.5" stroke-linecap="round"/>
        <path d="m12 68 11-17 11 17" fill="black"/>
        <g fill="black" transform="translate(24.3 22.5) scale(.62)">
          <path d="M57 41h14L48 81H34z"/>
          <path d="m71 41 23 40H79L57 41z"/>
          <path d="M34 81h60l-7 12H41z"/>
        </g>
      </g>
    </svg>
    """

    static let image: NSImage = {
        let image = NSImage(data: Data(svg.utf8)) ?? NSImage(systemSymbolName: "arrow.triangle.2.circlepath", accessibilityDescription: "DriveSync")!
        let width = (pointHeight * viewBox.width / viewBox.height).rounded()
        image.size = NSSize(width: width, height: pointHeight)
        image.isTemplate = true
        return image
    }()
}
