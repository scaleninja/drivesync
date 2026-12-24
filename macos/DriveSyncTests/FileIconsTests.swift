import AppKit
import XCTest
@testable import DriveSync

final class FileIconsTests: XCTestCase {
    private func png(_ image: NSImage) -> Data? {
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }

    func testFileTypesGetDifferentIcons() {
        let pdf = FileIcons.icon(for: "docs/report.pdf", root: nil)
        let folder = FileIcons.icon(for: "docs/", root: nil)
        let unknown = FileIcons.icon(for: "data.madeupextension", root: nil)
        for icon in [pdf, folder, unknown] {
            XCTAssertEqual(icon.size, NSSize(width: 16, height: 16))
        }
        XCTAssertNotEqual(png(pdf), png(folder), "a PDF and a folder should not share an icon")
        XCTAssertNotEqual(png(pdf), png(unknown))
    }

    func testLocalFileUsesItsRealIcon() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("FileIconsTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("%PDF-1.4".utf8).write(to: dir.appendingPathComponent("real.pdf"))

        let onDisk = FileIcons.icon(for: "real.pdf", root: dir)
        let byExtension = FileIcons.icon(for: "missing.pdf", root: dir)
        XCTAssertEqual(onDisk.size, NSSize(width: 16, height: 16))
        // Both are PDFs, so the icons match; the point is that a missing file still gets one.
        XCTAssertEqual(png(onDisk), png(byExtension))
    }

    func testIconsAreCachedByExtension() {
        let first = FileIcons.icon(for: "a/one.txt", root: nil)
        let second = FileIcons.icon(for: "b/two.txt", root: nil)
        XCTAssertTrue(first === second, "the same file type should reuse one image")
    }
}

extension FileIconsTests {
    /// A table of thousands of rows redraws constantly, so a path is only looked up once.
    func testPathLookupsAreCachedAndCanBeCleared() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("FileIconsCache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("x".utf8).write(to: dir.appendingPathComponent("real.txt"))

        FileIcons.forgetPaths()
        let first = FileIcons.icon(for: "real.txt", root: dir)
        let second = FileIcons.icon(for: "real.txt", root: dir)
        XCTAssertTrue(first === second, "the same path reuses one image")

        FileIcons.forgetPaths()
        let third = FileIcons.icon(for: "real.txt", root: dir)
        XCTAssertFalse(first === third, "clearing the cache looks the file up again")
        XCTAssertEqual(third.size, FileIcons.size)
    }
}

/// Paths shown in the menu, which is only as wide as its widest item.
final class ShortPathTests: XCTestCase {
    func testHomeIsAbbreviated() {
        let home = NSHomeDirectory()
        XCTAssertEqual(Formatting.shortPath("\(home)/Drive"), "~/Drive")
        XCTAssertEqual(Formatting.shortPath("\(home)/Documents/Sync"), "~/Documents/Sync")
    }

    func testShortPathsAreLeftAlone() {
        XCTAssertEqual(Formatting.shortPath("/Volumes/Media/Drive"), "/Volumes/Media/Drive")
        XCTAssertEqual(Formatting.shortPath("/tmp"), "/tmp")
    }

    func testLongPathsKeepTheDiskAndTheFolder() {
        let long = "/Volumes/ExtMedia/Documents/Archive/2026/Quarter Four/Receipts/Scanned"
        let short = Formatting.shortPath(long)
        XCTAssertLessThanOrEqual(short.count, 45, short)
        XCTAssertTrue(short.hasPrefix("/Volumes/"), "the disk stays visible: \(short)")
        XCTAssertTrue(short.hasSuffix("Scanned"), "the folder stays visible: \(short)")
        XCTAssertTrue(short.contains("…"))
    }

    func testTheLimitIsRespectedForAnyDepth() {
        for depth in 1...12 {
            let path = "/Volumes/Disk/" + (1...depth).map { "level\($0)" }.joined(separator: "/")
            XCTAssertLessThanOrEqual(Formatting.shortPath(path).count, 45, path)
        }
    }
}
