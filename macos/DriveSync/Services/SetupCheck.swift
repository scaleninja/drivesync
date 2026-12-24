import Foundation
import Observation

/// Verifies a folder end to end with a single `dsync status --check`: dsync can read the
/// workspace, the stored credentials still work, the Drive folder is still there, and the
/// account is named. Before dsync 0.5.0 there was no such command, so the check falls back to a
/// plain `status`, which proves only that the workspace is readable.
@MainActor
@Observable
final class SetupCheck {
    enum Outcome: Hashable {
        case ok(Report)
        case failed(message: String, code: DsyncErrorCode?)

        var succeeded: Bool {
            if case .ok = self { return true }
            return false
        }
    }

    struct Report: Hashable {
        let remoteDisplay: String
        let account: DsyncEvent.Account?
        /// False when dsync could not be asked to contact Drive (a version older than 0.5.0).
        let contactedDrive: Bool
        let cacheEntries: Int?
        let ignorePatterns: Int?
    }

    private(set) var isRunning = false
    private(set) var outcome: Outcome?
    private(set) var log: [LogLine] = []
    /// The folder being checked, so one instance can serve a list of folders.
    private(set) var folderID: UUID?

    private var process: DsyncProcess?

    nonisolated static func arguments(jsonOutput: Bool, check: Bool) -> [String] {
        var arguments: [String] = []
        if jsonOutput { arguments.append(DsyncCapabilities.jsonFlag) }
        arguments.append("status")
        if check { arguments.append("--check") }
        return arguments
    }

    func run(folder: SyncFolder, dsync: URL, capabilities: DsyncCapabilities) async {
        guard !isRunning else { return }
        isRunning = true
        folderID = folder.id
        outcome = nil
        log = []
        defer { isRunning = false }

        let jsonOutput = capabilities.supportsJSONOutput
        let check = capabilities.supportsStatusCheck
        let arguments = Self.arguments(jsonOutput: jsonOutput, check: check)

        let (status, lines) = await run(arguments: arguments, in: folder.url, dsync: dsync)
        log = lines.map { LogLine(text: $0, isError: false) }

        guard status == 0 else {
            let code = errorCode(from: lines, jsonOutput: jsonOutput)
            let message = failureMessage(from: lines, jsonOutput: jsonOutput)
            outcome = .failed(message: message, code: code)
            Trace.log("setup check failed for \(folder.name): exit \(status), \(code?.rawValue ?? "no code"), \(message)")
            return
        }

        if jsonOutput {
            let events = lines.compactMap(DsyncEvent.decode)
            guard let status = events.compactMap(statusPayload).last else {
                outcome = .failed(message: failureMessage(from: lines, jsonOutput: true), code: nil)
                return
            }
            // `--check` follows the status with an account event.
            var account: DsyncEvent.Account?
            var remoteFolderOK: Bool?
            for event in events {
                if case .account(let payload, let ok) = event {
                    account = payload
                    remoteFolderOK = ok
                }
            }
            if let account { AppState.shared.recordAccount(account, for: folder.id) }
            outcome = .ok(Report(
                remoteDisplay: status.remoteDisplay,
                account: account,
                contactedDrive: check && remoteFolderOK != false,
                cacheEntries: status.cacheEntries,
                ignorePatterns: status.ignorePatterns
            ))
        } else {
            // Text output: take the remote folder line and nothing else.
            let remote = lines.compactMap(DsyncOutput.statusLine).first { $0.key == "Remote folder" }?.value
            outcome = .ok(Report(
                remoteDisplay: remote ?? folder.remoteDisplay,
                account: nil,
                contactedDrive: false,
                cacheEntries: nil,
                ignorePatterns: nil
            ))
        }
        Trace.log("setup check passed for \(folder.name)")
    }

    private func statusPayload(_ event: DsyncEvent) -> DsyncEvent.Status? {
        if case .status(let payload) = event { return payload }
        return nil
    }

    private func failureMessage(from lines: [String], jsonOutput: Bool) -> String {
        if jsonOutput {
            for line in lines.reversed() {
                if case .failure(let failure)? = DsyncEvent.decode(line) { return failure.message }
            }
        }
        if let message = lines.compactMap(DsyncOutput.errorMessage).last { return message }
        return lines.last ?? String(localized: "dsync could not read this folder.",
                                    comment: "Setup check failure with no further detail")
    }

    private func errorCode(from lines: [String], jsonOutput: Bool) -> DsyncErrorCode? {
        guard jsonOutput else { return nil }
        for line in lines.reversed() {
            if case .failure(let failure)? = DsyncEvent.decode(line) { return failure.code }
        }
        return nil
    }

    private func run(arguments: [String], in folder: URL, dsync: URL) async -> (Int32, [String]) {
        await withCheckedContinuation { continuation in
            var lines: [String] = []
            let proc = DsyncProcess(executable: dsync, arguments: arguments, currentDirectory: folder)
            process = proc
            proc.onLine = { lines.append($0.text) }
            proc.onExit = { [weak self] status in
                self?.process = nil
                continuation.resume(returning: (status, lines))
            }
            do {
                try proc.start()
                proc.closeStdin()
            } catch {
                process = nil
                continuation.resume(returning: (-1, [error.localizedDescription]))
            }
        }
    }
}
