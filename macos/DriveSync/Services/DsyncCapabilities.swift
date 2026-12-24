import Foundation

/// What the dsync on this machine can do. The copy bundled with the app is always current, but a
/// Homebrew or custom-path install may be older, so every feature added in 0.5.0 is gated.
struct DsyncCapabilities: Equatable {
    /// The version string dsync reported, e.g. "0.5.0".
    let version: String?

    static let jsonOutputSince = SemanticVersion(0, 5, 0)

    private var semantic: SemanticVersion? { version.flatMap(SemanticVersion.init(string:)) }

    /// `--json`, `--dry-run`, `--skip-conflicts`, `status --check`, `init --no-browser` and
    /// stable error codes all arrived together in 0.5.0.
    var supportsJSONOutput: Bool {
        guard let semantic else { return false }
        return semantic >= Self.jsonOutputSince
    }
    var supportsStatusCheck: Bool { supportsJSONOutput }
    var supportsNoBrowser: Bool { supportsJSONOutput }
    var supportsSkipConflicts: Bool { supportsJSONOutput }
    var supportsDryRun: Bool { supportsJSONOutput }

    /// The flag that turns on machine-readable output.
    static let jsonFlag = "--json"


    static let unknown = DsyncCapabilities(version: nil)
}

struct SemanticVersion: Comparable, Equatable {
    let major: Int, minor: Int, patch: Int

    init(_ major: Int, _ minor: Int, _ patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    /// Parses "0.5.0", "0.5", "1.2.3-beta" and "v0.5.0"; anything else is nil.
    init?(string: String) {
        var text = string.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("v") { text.removeFirst() }
        let core = text.split(separator: "-", maxSplits: 1).first.map(String.init) ?? text
        let parts = core.split(separator: ".").map { Int($0) }
        guard let first = parts.first, let major = first else { return nil }
        self.major = major
        self.minor = parts.count > 1 ? (parts[1] ?? 0) : 0
        self.patch = parts.count > 2 ? (parts[2] ?? 0) : 0
    }

    static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }
}
