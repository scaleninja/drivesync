import Foundation
import OSLog

/// Diagnostics: messages go to the unified log (subsystem com.scaleninja.DriveSync) and, when the
/// app is launched with DRIVESYNC_TRACE=<file>, are appended to that file as well. Handy for
/// checking a headless launch (CI, scripted smoke tests) where the unified log is not reachable.
enum Trace {
    private static let logger = Logger(subsystem: "com.scaleninja.DriveSync", category: "trace")
    private static let file: URL? = ProcessInfo.processInfo.environment["DRIVESYNC_TRACE"].map { URL(fileURLWithPath: $0) }
    private static let queue = DispatchQueue(label: "com.scaleninja.DriveSync.trace")

    static func log(_ message: String) {
        // Private in the unified log: these messages name folders and paths. The opt-in trace
        // file still gets the full text, which is where diagnostics come from.
        logger.notice("\(message, privacy: .private)")
        guard let file else { return }
        queue.async {
            let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
            if let handle = try? FileHandle(forWritingTo: file) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: Data(line.utf8))
            } else {
                try? line.write(to: file, atomically: true, encoding: .utf8)
            }
        }
    }
}
