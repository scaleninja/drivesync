import Foundation

struct DsyncLocation: Hashable {
    /// Where this copy of dsync came from. Only ever `.bundled` in a sandboxed build; the others
    /// exist for running the app straight from Xcode against a locally built dsync.
    enum Source: String, Hashable {
        case custom, homebrew, system, bundled
    }

    let url: URL
    let source: Source
}

/// Finds the dsync executable: a user-specified path first, then Homebrew / common install
/// locations, then the copy shipped inside the app bundle.
enum DsyncLocator {
    static let searchPaths = [
        "/opt/homebrew/bin/dsync",
        "/usr/local/bin/dsync",
        "/opt/local/bin/dsync",
        "~/.cargo/bin/dsync",
    ]

    static var bundledURL: URL? {
        let url = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/dsync")
        return isExecutable(url) ? url : nil
    }

    static func locate(override: String) -> DsyncLocation? {
        // A sandboxed app may only run code inside its own bundle.
        if Sandbox.isActive {
            return bundledURL.map { DsyncLocation(url: $0, source: .bundled) }
        }
        let custom = (override as NSString).expandingTildeInPath
        if !custom.isEmpty {
            let url = URL(fileURLWithPath: custom)
            if isExecutable(url) { return DsyncLocation(url: url, source: .custom) }
        }
        for path in searchPaths {
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            guard isExecutable(url) else { continue }
            let resolved = url.resolvingSymlinksInPath().path
            let source: DsyncLocation.Source = resolved.contains("/Cellar/") || resolved.contains("/homebrew/") ? .homebrew : .system
            return DsyncLocation(url: url, source: source)
        }
        if let bundled = bundledURL {
            return DsyncLocation(url: bundled, source: .bundled)
        }
        return nil
    }

    static func isExecutable(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
            && !isDir.boolValue
            && FileManager.default.isExecutableFile(atPath: url.path)
    }

    /// Runs `dsync version` and returns the version number. Blocking; call off the main thread.
    static func version(of url: URL) -> String? {
        let process = Process()
        process.executableURL = url
        process.arguments = ["version"]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        else { return nil }
        return DsyncOutput.version(text) ?? text
    }
}
