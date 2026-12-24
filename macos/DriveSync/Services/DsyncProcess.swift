import Foundation

/// Runs one dsync command with piped stdin/stdout/stderr and delivers output line by line on
/// the main actor. The unterminated tail of stdout is reported separately so the confirmation
/// prompt (printed without a newline) can be detected.
final class DsyncProcess {
    enum Stream { case stdout, stderr }

    struct Line {
        let text: String
        let stream: Stream
    }

    var onLine: (@MainActor (Line) -> Void)?
    var onPartial: (@MainActor (String) -> Void)?
    var onExit: (@MainActor (Int32) -> Void)?

    let commandLine: String

    private let process = Process()
    private let stdinPipe = Pipe()
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()
    private let queue = DispatchQueue(label: "com.scaleninja.DriveSync.dsync-io")
    /// Bytes after the last newline of each stream. Bytes, not text: a read can end in the middle
    /// of a multi-byte character, so only complete lines are decoded.
    private var buffers: [Stream: Data] = [:]
    private var finished = false

    init(executable: URL, arguments: [String], currentDirectory: URL?, environmentOverrides: [String: String] = [:]) {
        process.executableURL = executable
        process.arguments = arguments
        if let currentDirectory { process.currentDirectoryURL = currentDirectory }
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        var env = ProcessInfo.processInfo.environment
        // `dsync init` launches the browser with /usr/bin/open; make sure it is reachable even
        // when the app was started from a minimal environment.
        let required = ["/usr/bin", "/bin", "/usr/sbin", "/sbin", "/opt/homebrew/bin", "/usr/local/bin"]
        var path = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        for dir in required where !path.contains(dir) { path.append(dir) }
        env["PATH"] = path.joined(separator: ":")
        env["NO_COLOR"] = "1"
        for (key, value) in environmentOverrides { env[key] = value }
        process.environment = env

        commandLine = ([executable.lastPathComponent] + arguments).joined(separator: " ")
    }

    var isRunning: Bool { process.isRunning }

    func start() throws {
        install(stdoutPipe.fileHandleForReading, stream: .stdout)
        install(stderrPipe.fileHandleForReading, stream: .stderr)
        process.terminationHandler = { [weak self] proc in
            self?.finish(status: proc.terminationStatus)
        }
        do {
            try process.run()
        } catch {
            // The handlers are already installed; leaving them would leak the descriptors.
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            try? stdinPipe.fileHandleForWriting.close()
            throw error
        }
    }

    /// Writes to dsync's stdin (used to answer the confirmation prompt).
    func write(_ text: String) {
        let handle = stdinPipe.fileHandleForWriting
        try? handle.write(contentsOf: Data(text.utf8))
    }

    func closeStdin() {
        try? stdinPipe.fileHandleForWriting.close()
    }

    /// Drops `text` from the front of the unterminated stdout buffer once the caller has handled
    /// it. Only dsync older than 0.5.0 needs this: its confirmation prompt has no trailing
    /// newline and, with stdin piped, nothing echoes the answer, so whatever it prints next would
    /// be glued onto the prompt.
    ///
    /// The caller runs on the main actor, so more output can arrive first and turn the prompt
    /// into the head of a complete line; the caller strips it from that line instead.
    func consumePartial(_ text: String) {
        queue.async { [self] in
            let handled = Data(text.utf8)
            if let buffer = buffers[.stdout], buffer.starts(with: handled) {
                buffers[.stdout] = Data(buffer.dropFirst(handled.count))
            }
        }
    }

    /// SIGTERM. dsync installs no handler, so this stops it immediately; an interrupted push or
    /// pull can simply be re-run.
    func terminate() {
        if process.isRunning { process.terminate() }
    }

    // MARK: - Reading

    private func install(_ handle: FileHandle, stream: Stream) {
        // The read itself happens on `queue`, not in the callback: the final drain in `finish`
        // runs on the same queue, so the two can never read the descriptor at once or deliver
        // chunks out of order.
        handle.readabilityHandler = { [weak self] h in
            guard let self else { return }
            queue.async {
                guard !self.finished else { return }
                let data = h.availableData
                if data.isEmpty {
                    h.readabilityHandler = nil
                    return
                }
                self.consume(data, stream: stream)
            }
        }
    }

    private func consume(_ data: Data, stream: Stream) {
        var pending = ((buffers[stream] ?? Data()) + data)[...]
        while let newline = pending.firstIndex(of: UInt8(ascii: "\n")) {
            emit(pending[..<newline], stream: stream)
            pending = pending[pending.index(after: newline)...]
        }
        buffers[stream] = Data(pending)
        if stream == .stdout, !pending.isEmpty {
            let partial = String(decoding: pending, as: UTF8.self)
            DispatchQueue.main.async { [self] in
                MainActor.assumeIsolated { onPartial?(partial) }
            }
        }
    }

    private func emit(_ line: Data, stream: Stream) {
        let text = String(decoding: line, as: UTF8.self).replacingOccurrences(of: "\r", with: "")
        let item = Line(text: text, stream: stream)
        DispatchQueue.main.async { [self] in
            MainActor.assumeIsolated { onLine?(item) }
        }
    }

    private func finish(status: Int32) {
        queue.async { [self] in
            guard !finished else { return }
            finished = true
            for (handle, stream) in [(stdoutPipe.fileHandleForReading, Stream.stdout),
                                     (stderrPipe.fileHandleForReading, Stream.stderr)] {
                handle.readabilityHandler = nil
                let rest = handle.readDataToEndOfFile()
                if !rest.isEmpty { consume(rest, stream: stream) }
                if let leftover = buffers[stream], !leftover.isEmpty {
                    buffers[stream] = nil
                    emit(leftover, stream: stream)
                }
            }
            try? stdinPipe.fileHandleForWriting.close()
            DispatchQueue.main.async { [self] in
                MainActor.assumeIsolated { onExit?(status) }
            }
        }
    }
}
