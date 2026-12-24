import AppKit
import Foundation
import Observation

/// Runs `dsync init` for the onboarding wizard and tracks the browser authorization.
@MainActor
@Observable
final class InitSession {
    enum Phase: Hashable {
        case idle
        case starting
        /// The consent URL was printed; dsync is waiting on its loopback port.
        case waitingForBrowser
        case succeeded
        case failed
    }

    private(set) var phase: Phase = .idle
    private(set) var authURL: URL?
    private(set) var log: [LogLine] = []
    private(set) var errorMessage: String?
    private(set) var outcome: InitOutcome?
    private(set) var commandLine = ""
    private(set) var errorCode: DsyncErrorCode?
    /// How the consent page is opened. Injected so tests never launch a browser.
    var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }
    private(set) var statusMessage = ""

    private var process: DsyncProcess?
    private var cancelled = false
    private var browserOpened = false
    private var usesJSONOutput = false

    var isRunning: Bool { phase == .starting || phase == .waitingForBrowser }

    /// The remote folder as dsync wants it: a path under My Drive, where "" and "/" both mean
    /// the root of My Drive.
    nonisolated static func normalizedRemoteFolder(_ input: String) -> String {
        input.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    /// The OAuth client is passed in the environment, not as `--credentials <path>`: the secret
    /// stays out of the command line, and the sandboxed child never needs to open the file.
    nonisolated static func arguments(folder: URL, remoteFolder: String, depth: Int?,
                                      capabilities: DsyncCapabilities = .unknown) -> [String] {
        var args: [String] = []
        if capabilities.supportsJSONOutput { args.append(DsyncCapabilities.jsonFlag) }
        args += ["init", folder.path, "--remote-folder", normalizedRemoteFolder(remoteFolder)]
        if let depth, depth > 0 { args += ["--depth", String(depth)] }
        // The app opens the consent page itself, so dsync must not try to launch a browser from
        // inside the sandbox. Older versions are stopped by emptying PATH instead.
        if capabilities.supportsNoBrowser { args.append("--no-browser") }
        return args
    }

    func start(dsync: URL, folder: URL, remoteFolder: String, depth: Int?, credentials: URL,
               capabilities: DsyncCapabilities = .unknown) {
        guard !isRunning else { return }
        guard let client = CredentialsCheck.clientPair(from: credentials) else {
            phase = .failed
            errorMessage = String(localized: "The client JSON could not be read. Choose the file you downloaded from the Google Cloud Console again.",
                                  comment: "dsync init could not start because the OAuth client file is unusable")
            return
        }
        phase = .starting
        authURL = nil
        log = []
        errorMessage = nil
        outcome = nil
        cancelled = false
        browserOpened = false

        usesJSONOutput = capabilities.supportsJSONOutput
        let args = Self.arguments(folder: folder, remoteFolder: remoteFolder, depth: depth, capabilities: capabilities)
        // init resolves the directory argument itself; run from the user's home so a folder that
        // does not exist yet is fine. PATH is emptied so dsync cannot find `open`: the app opens
        // the consent URL itself once it appears in the output, which also works in the sandbox.
        var environment = [
            "GOOGLE_CLIENT_ID": client.id,
            "GOOGLE_CLIENT_SECRET": client.secret,
        ]
        if !capabilities.supportsNoBrowser {
            // Without --no-browser, dsync spawns `open` itself; an empty PATH stops it.
            environment["PATH"] = "/var/empty"
        }
        let proc = DsyncProcess(executable: dsync, arguments: args,
                                currentDirectory: FileManager.default.homeDirectoryForCurrentUser,
                                environmentOverrides: environment)
        commandLine = proc.commandLine
        log.append(LogLine(text: "$ " + proc.commandLine, isError: false))
        proc.onLine = { [weak self] line in self?.handle(line) }
        proc.onExit = { [weak self] status in self?.handleExit(status) }
        process = proc
        do {
            try proc.start()
        } catch {
            process = nil
            phase = .failed
            errorMessage = String(localized: "Could not start dsync: \(error.localizedDescription)",
                                  comment: "The dsync process failed to launch. The value is the system error")
        }
    }

    func cancel() {
        guard isRunning else { return }
        cancelled = true
        phase = .idle
        process?.terminate()
    }

    private func handle(_ line: DsyncProcess.Line) {
        log.append(LogLine(text: line.text, isError: line.stream == .stderr))
        let text = line.text
        if usesJSONOutput, let event = DsyncEvent.decode(text) {
            switch event {
            case .authURL(let url):
                authURL = url
                phase = .waitingForBrowser
                openBrowserOnce(url)
            case .initialized(let root, let remoteFolder, let remoteFolderID):
                outcome = InitOutcome(localPath: root, remoteFolder: remoteFolder, remoteFolderId: remoteFolderID)
            case .failure(let failure):
                errorCode = failure.code
                errorMessage = failure.message
            case .phase(let message):
                if phase == .starting { statusMessage = message }
            default:
                break
            }
            return
        }
        if let url = DsyncOutput.authURL(text) {
            authURL = url
            phase = .waitingForBrowser
            openBrowserOnce(url)
        } else if text.hasPrefix("Waiting for the browser redirect") {
            phase = .waitingForBrowser
        } else if let result = DsyncOutput.initialized(text) {
            outcome = result
        } else if line.stream == .stderr, let message = DsyncOutput.errorMessage(text) {
            errorMessage = message
        }
    }

    private func openBrowserOnce(_ url: URL) {
        guard !browserOpened else { return }
        browserOpened = true
        openURL(url)
    }

    private func handleExit(_ status: Int32) {
        process = nil
        if cancelled { return }
        if status == 0, outcome != nil {
            phase = .succeeded
        } else {
            phase = .failed
            if errorMessage == nil {
                errorMessage = String(localized: "dsync init exited with status \(status).",
                                      comment: "dsync init failed without reporting a reason. The value is the exit code")
            }
        }
    }
}
