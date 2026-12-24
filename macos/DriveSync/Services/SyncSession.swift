import Foundation
import Observation
import OSLog

/// Drives one `dsync push|pull|diff` run: starts the command, collects the plan it prints, waits
/// at the confirmation prompt for the user's answer, then follows the execution output.
@MainActor
@Observable
final class SyncSession: Identifiable {
    enum Phase: Hashable {
        case idle
        /// dsync is scanning and printing the plan.
        case checking
        /// The plan is complete and dsync is waiting for y/n.
        case awaitingConfirmation
        /// The user confirmed; transfers are running.
        case applying
        /// Nothing differs.
        case upToDate
        /// The run finished (transfers done, or a diff / a plan with nothing transferable).
        case completed
        case failed
        case cancelled
    }

    private enum Stage { case planning, executing }

    let id = UUID()
    let folder: SyncFolder
    let dsync: URL
    var mode: SyncMode
    var options: SyncOptions

    private(set) var phase: Phase = .idle
    private(set) var entries: [PlanEntry] = []
    private(set) var summary = PlanSummary()
    private(set) var log: [LogLine] = []
    private(set) var prompt: Prompt?
    private(set) var statusMessage = ""
    private(set) var errorMessage: String?
    private(set) var completionMessage: String?
    private(set) var commandLine = ""
    private(set) var startedAt: Date?
    private(set) var finishedAt: Date?
    /// Stable failure identifier from dsync, when it reported one.
    private(set) var errorCode: DsyncErrorCode?
    /// Bytes transferred so far and bytes the plan will move, for the progress bar.
    private(set) var bytesDone: Int64 = 0
    private(set) var bytesTotal: Int64 = 0
    /// Whether this run is being driven by dsync's JSON event stream. Re-read for every check,
    /// so a Re-detect in Settings takes effect without reopening the window.
    private(set) var usesJSONOutput: Bool
    private let fixedCapabilities: DsyncCapabilities?

    private var process: DsyncProcess?
    /// Bumped on every check, so a previous process whose output or exit arrives late cannot
    /// touch the state of the run that replaced it.
    private var generation = 0
    private var stage: Stage = .planning
    private var declined = false
    private var stopped = false
    /// Output lines dropped from the start of the log once it hit its limit.
    private(set) var droppedLogLines = 0

    /// The text-mode prompt this run already answered, for stripping it off a line that carries it.
    private var consumedPrompt: String?

    /// The terminal `done` event, once it arrives.
    private var finished: DsyncEvent.Done?
    /// Bytes reported per path by `progress` events, for the aggregate.
    private var progressByPath: [String: Int64] = [:]
    private var indexByPath: [String: Int] = [:]

    init(folder: SyncFolder, dsync: URL, mode: SyncMode, options: SyncOptions,
         capabilities: DsyncCapabilities? = nil) {
        self.folder = folder
        self.dsync = dsync
        self.mode = mode
        self.options = options
        self.fixedCapabilities = capabilities
        self.usesJSONOutput = (capabilities ?? AppState.shared.capabilities).supportsJSONOutput
        SessionRegistry.shared.register(self)
    }

    // MARK: - Derived state

    var isBusy: Bool { phase == .checking || phase == .applying }
    var canChangeOptions: Bool { !isBusy && phase != .awaitingConfirmation }
    var actionEntries: [PlanEntry] { entries.filter { $0.kind.isAction } }
    var hasPlanContent: Bool { !entries.isEmpty }

    /// Counts are kept as the plan is built and as results arrive. A plan can hold thousands of
    /// rows, and re-scanning them for every event and every redraw made the window crawl.
    private(set) var actionCount = 0
    private(set) var deletionCount = 0
    private(set) var conflictCount = 0
    private(set) var doneCount = 0
    private(set) var failedCount = 0
    /// Rows that have reached a final state, whatever it is.
    private(set) var terminalCount = 0

    /// 0…1 while transferring, from bytes when dsync reports them and from item counts otherwise.
    var progressFraction: Double? {
        guard phase == .applying else { return nil }
        if bytesTotal > 0 { return min(1, Double(bytesDone) / Double(bytesTotal)) }
        guard actionCount > 0 else { return nil }
        return min(1, Double(terminalCount) / Double(actionCount))
    }

    /// Failures grouped by what went wrong, most common first, for the summary above the table.
    var failureGroups: [(label: String, count: Int)] {
        var counts: [String: Int] = [:]
        for failure in failures { counts[failure.info.shortLabel, default: 0] += 1 }
        return counts.sorted { ($0.value, $1.key) > ($1.value, $0.key) }
            .map { (label: $0.key, count: $0.value) }
    }

    /// Every failure as text, for the clipboard.
    var failureReport: String {
        failures.map { $0.info.report(path: $0.path) }.joined(separator: "\n\n")
    }

    /// "12.4 MB of 340 MB" while transferring, else the item counts.
    var transferDescription: String {
        if bytesTotal > 0 {
            let done = ByteCountFormatter.string(fromByteCount: bytesDone, countStyle: .file)
            let total = ByteCountFormatter.string(fromByteCount: bytesTotal, countStyle: .file)
            return String(localized: "\(done) of \(total)", comment: "Transfer progress in bytes, e.g. 12.4 MB of 340 MB")
        }
        return statusMessage
    }

    /// What the user can do about `errorCode`, if anything.
    var recovery: Recovery? {
        guard let errorCode, phase == .failed else { return nil }
        switch errorCode {
        case .noCredentials, .authExpired, .authFailed: return .authorize
        case .notWorkspace: return .setUpAgain
        case .remoteFolderMissing: return .setUpAgain
        case .conflicts: return .useForce
        case .api, .io, .transferFailed: return .retry
        default: return nil
        }
    }

    enum Recovery: Hashable {
        /// The folder needs `dsync init` again (revoked token, or never authorized).
        case authorize
        /// The workspace or its Drive folder is gone; it has to be set up again.
        case setUpAgain
        /// Conflicts blocked the run; Force would overwrite them.
        case useForce
        /// Transient: running again may work.
        case retry
    }
    /// True once the user confirmed and dsync started transferring.
    var stageWasExecuting: Bool { stage == .executing }

    // MARK: - Actions

    /// Empties everything that belongs to one run. Both starting a new check and switching
    /// direction go through here, so neither can inherit the previous run's rows or counts.
    private func clearPlan() {
        entries = []
        indexByPath = [:]
        progressByPath = [:]
        summary = PlanSummary()
        prompt = nil
        consumedPrompt = nil
        errorMessage = nil
        errorCode = nil
        completionMessage = nil
        finished = nil
        statusMessage = ""
        bytesDone = 0
        bytesTotal = 0
        actionCount = 0
        deletionCount = 0
        conflictCount = 0
        doneCount = 0
        failedCount = 0
        terminalCount = 0
        failures = []
        declined = false
        stopped = false
        stage = .planning
    }

    /// Throws away the plan on screen: used when the direction changes, so the window never
    /// shows one run's plan under another run's heading.
    func reset() {
        stop()
        generation += 1
        clearPlan()
        log = []
        droppedLogLines = 0
        phase = .idle
        startedAt = nil
        finishedAt = nil
    }

    func check() {
        guard !isBusy, phase != .awaitingConfirmation else { return }
        // A process from a stopped run may still be winding down; it must not outlive this one.
        process?.terminate()
        process = nil
        generation += 1
        usesJSONOutput = (fixedCapabilities ?? AppState.shared.capabilities).supportsJSONOutput
        clearPlan()
        log = []
        droppedLogLines = 0
        phase = .checking
        FileIcons.forgetPaths()
        startedAt = Date()
        finishedAt = nil
        statusMessage = String(localized: "Scanning local files and refreshing the Drive index…",
                               comment: "Progress message while dsync builds the plan")

        var args = options.arguments(for: mode)
        if usesJSONOutput { args.insert(DsyncCapabilities.jsonFlag, at: 0) }
        let proc = DsyncProcess(executable: dsync, arguments: args, currentDirectory: folder.url)
        commandLine = proc.commandLine
        record(LogLine(text: "$ " + proc.commandLine, isError: false))
        Trace.log("starting \(proc.commandLine) in \(folder.path)")
        let run = generation
        proc.onLine = { [weak self] line in
            guard let self, run == generation else { return }
            handle(line)
        }
        proc.onPartial = { [weak self] partial in
            guard let self, run == generation else { return }
            handlePartial(partial)
        }
        proc.onExit = { [weak self] status in
            guard let self, run == generation else { return }
            handleExit(status)
        }
        process = proc
        do {
            try proc.start()
            if !mode.transfers { proc.closeStdin() }
        } catch {
            process = nil
            phase = .failed
            errorMessage = String(localized: "Could not start dsync: \(error.localizedDescription)",
                                  comment: "The dsync process failed to launch. The value is the system error")
            statusMessage = ""
            finishedAt = Date()
        }
    }

    /// Answers the prompt with "y".
    func apply() {
        guard phase == .awaitingConfirmation else { return }
        guard let process else {
            phase = .failed
            errorMessage = String(localized: "dsync stopped before the changes could be applied.",
                                  comment: "The dsync process disappeared while the plan was waiting for confirmation")
            return
        }
        stage = .executing
        phase = .applying
        statusMessage = mode == .push
            ? String(localized: "Uploading…", comment: "Progress message while files are sent to Google Drive")
            : String(localized: "Downloading…", comment: "Progress message while files are fetched from Google Drive")
        record(LogLine(text: "y", isError: false))
        process.write("y\n")
        process.closeStdin()
    }

    /// Answers the prompt with "n"; dsync exits without touching anything.
    func decline() {
        guard phase == .awaitingConfirmation else { return }
        guard let process else {
            // The prompt is on screen but the process is gone: settle the window rather than
            // leaving a button that does nothing.
            phase = .cancelled
            return
        }
        declined = true
        phase = .cancelled
        statusMessage = String(localized: "Declined. Nothing was changed.",
                               comment: "Shown after the user cancels at the confirmation step")
        record(LogLine(text: "n", isError: false))
        process.write("n\n")
        process.closeStdin()
    }

    /// Stops whatever is running. At the prompt this declines; during a transfer it kills dsync.
    func stop() {
        switch phase {
        case .awaitingConfirmation:
            decline()
        case .checking, .applying:
            stopped = true
            generation += 1          // anything still in flight belongs to a run that is over
            phase = .cancelled
            statusMessage = String(localized: "Stopped.", comment: "Shown after the user stops a running transfer")
            process?.terminate()
            process = nil
        default:
            break
        }
    }

    /// Called when the window goes away.
    func close() {
        stop()
        SessionRegistry.shared.unregister(self)
    }

    // MARK: - Output handling

    /// How many output lines the Output pane keeps. A run over thousands of files emits an event
    /// per item plus byte progress, so the log is trimmed rather than grown without bound.
    private static let logLimit = 5000
    /// Dropped in one go once the limit is passed, so trimming is rare rather than per line.
    private static let logTrimBlock = 1000

    private func record(_ line: LogLine) {
        log.append(line)
        guard log.count > Self.logLimit else { return }
        // Trimmed in blocks: dropping one line per append would memmove the whole array for
        // every event of a long run.
        let drop = log.count - Self.logLimit + Self.logTrimBlock
        let removed = min(drop, log.count)
        log.removeFirst(removed)
        droppedLogLines += removed
    }

    private func handle(_ line: DsyncProcess.Line) {
        let text = line.text
        record(LogLine(text: text, isError: line.stream == .stderr))
        guard !text.isEmpty else { return }

        if usesJSONOutput {
            if let event = DsyncEvent.decode(text) {
                apply(event)
            } else if line.stream == .stderr {
                // JSON mode keeps stderr empty, so anything here is a crash or a wrapper message.
                errorMessage = text
            }
            return
        }
        handleText(line)
    }

    // MARK: - Machine-readable events

    private func apply(_ event: DsyncEvent) {
        switch event {
        case .phase(let message):
            if phase == .checking || phase == .applying { statusMessage = message }

        case .plan(let item):
            let path = item.isDirectory && !item.path.hasSuffix("/") ? item.path + "/" : item.path
            append(PlanEntry(kind: item.kind, path: path, note: note(for: item), size: item.size))

        case .summary(let payload):
            summary.apply(payload) { DsyncOutput.formatBytes($0) }
            bytesTotal = summary.transferBytes

        case .note(let text):
            summary.notes.append(text)

        case .outcome(let outcome):
            switch outcome {
            case .upToDate: summary.outcome = .upToDate
            case .nothingToTransfer: summary.outcome = .nothingToTransfer
            case .inSync: summary.outcome = .inSync
            }

        case .prompt(let prompt):
            self.prompt = Prompt(
                question: prompt.question,
                defaultYes: prompt.defaultYes,
                deletions: prompt.deletions,
                conflictsOnly: prompt.conflicts > 0
            )
            phase = .awaitingConfirmation
            statusMessage = ""

        case .progress(let path, let bytes, let total):
            // After a retry dsync can report fewer bytes than before, so the running total is
            // adjusted by the difference rather than accumulated.
            bytesDone += bytes - (progressByPath[path] ?? 0)
            progressByPath[path] = bytes
            if let index = indexByPath[path] {
                entries[index].transferred = bytes
                if entries[index].size == nil { entries[index].size = total }
            }

        case .result(let result):
            applyResult(result)

        case .done(let done):
            finished = done
            if done.declined {
                // dsync exits 0 after a "no"; the window already says so.
                completionMessage = nil
            } else if done.failures == 0 {
                completionMessage = done.dryRun
                    ? nil
                    : String(localized: "\(Plural.changes(done.changes)) applied.",
                             comment: "Result line after a finished transfer")
            }

        case .warning(let code, let path, let message):
            // A file that could not be read is already an E row; other warnings are notices.
            if code == "unreadable", let path, let index = indexByPath[path] {
                setStatus(.failed(message), at: index)
            } else {
                summary.notes.append(message)
            }

        case .failure(let failure):
            errorCode = failure.code
            errorMessage = failure.message

        case .diff(let item):
            let kind: PlanKind
            switch item.change {
            case "local_only": kind = .add
            case "remote_only": kind = .remoteOnly
            case "type_mismatch", "case_collision": kind = .skip
            case "unreadable": kind = .error
            default: kind = .modify
            }
            let isDirectory = item.localIsDirectory || item.remoteIsDirectory
            let path = isDirectory && !item.path.hasSuffix("/") ? item.path + "/" : item.path
            append(PlanEntry(kind: kind, path: path, note: DsyncOutput.diffNote(for: item),
                             size: item.localSize ?? item.remoteSize))

        case .diffSummary(let differ):
            summary.outcome = .differ(count: differ, detail: "")

        case .account, .cache, .initialized, .status, .authURL, .version, .unknown:
            break
        }
    }

    /// Records a planned row and keeps the counts that the window reads on every redraw.
    private func append(_ entry: PlanEntry) {
        indexByPath[entry.path] = entries.count
        entries.append(entry)
        if entry.kind.isAction { actionCount += 1 }
        if entry.kind == .delete { deletionCount += 1 }
        if entry.kind == .conflict { conflictCount += 1 }
        if entry.status.isTerminal { terminalCount += 1 }
    }

    /// Every item that failed in this run, kept so the reason survives the window closing.
    private(set) var failures: [FailureRecord] = []

    /// Moves a row to a new status, keeping the counts in step.
    private func setStatus(_ status: EntryStatus, at index: Int) {
        let previous = entries[index].status
        guard previous != status else { return }
        if case .done = previous { doneCount -= 1 }
        if case .failed = previous { failedCount -= 1 }
        if previous.isTerminal { terminalCount -= 1 }
        entries[index].status = status
        if case .done = status { doneCount += 1 }
        if case .failed(let detail) = status {
            failedCount += 1
            // Google's answer arrives as a block of JSON; the row shows the sentence inside it
            // and the whole thing stays available for a report.
            let info = FailureInfo.parse(detail)
            entries[index].failure = info
            failures.append(FailureRecord(path: entries[index].path, info: info))
        }
        if status.isTerminal { terminalCount += 1 }
    }

    /// The Details text for a planned row, built from the size and the stable reason so it reads
    /// in the user's language. dsync's English `note` is the fallback for a reason this version
    /// does not know, and for a dsync too old to send one.
    private func note(for item: DsyncEvent.PlanItem) -> String {
        let size = item.size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        let phrase: String?
        switch item.kind {
        case .delete:
            phrase = item.side.map { side in
                side == .remote
                    ? String(localized: "moved to the Google Drive trash", comment: "Where a deleted Drive item goes")
                    : String(localized: "moved to the Trash", comment: "Where a deleted local file goes")
            }
        case .add:
            phrase = nil                      // the size says everything there is to say
        default:
            guard let reason = item.reason else { return item.note }
            phrase = reason.text
        }
        switch (size, phrase) {
        case (let size?, let phrase?): return "\(size) · \(phrase)"
        case (let size?, nil): return size
        case (nil, let phrase?): return phrase
        case (nil, nil): return item.note
        }
    }

    private func applyResult(_ result: DsyncEvent.Result) {
        let path = result.isDirectory && !result.path.hasSuffix("/") ? result.path + "/" : result.path
        if let index = indexByPath[path] {
            switch result.outcome {
            case .failed: setStatus(.failed(result.detail), at: index)
            case .skipped: setStatus(.skipped(result.detail), at: index)
            case .gone: setStatus(.gone, at: index)
            case .none: setStatus(.done(result.rawOutcome), at: index)
            case .some(let outcome): setStatus(.done(outcome.rawValue), at: index)
            }
            // Deleted items are not part of the transfer total, so they must not count towards it.
            if case .done = entries[index].status, entries[index].kind != .delete,
               let size = entries[index].size {
                bytesDone += size - (progressByPath[result.path] ?? 0)
                progressByPath[result.path] = size
                entries[index].transferred = size
            }
        } else if result.outcome == .failed {
            summary.notes.append(result.detail.isEmpty ? result.path : "\(result.path): \(result.detail)")
        }
        statusMessage = String(localized: "\(terminalCount) of \(actionCount) done",
                               comment: "Transfer progress, e.g. 3 of 12 done")
    }

    // MARK: - Text output (dsync older than 0.5.0)

    private func handleText(_ line: DsyncProcess.Line) {
        var text = line.text
        // dsync before 0.5.0 writes the prompt without a newline, so the next line can arrive
        // glued to it if the answer went out while that output was already in flight.
        if let question = consumedPrompt, text.hasPrefix(question) {
            text = String(text.dropFirst(question.count))
            consumedPrompt = nil
            if text.isEmpty { return }
        }
        switch stage {
        case .planning:
            if line.stream == .stderr {
                handlePlanningStderr(text)
                return
            }
            if let entry = DsyncOutput.planLine(text) {
                append(entry)
                return
            }
            if let summaryLine = DsyncOutput.summaryLine(text) {
                summary.apply(summaryLine)
                return
            }
        case .executing:
            if let event = DsyncOutput.execLine(text) {
                applyEvent(event)
                return
            }
            if DsyncOutput.completion(text) != nil {
                completionMessage = text
                return
            }
            if line.stream == .stderr {
                if let message = DsyncOutput.errorMessage(text) {
                    errorMessage = message
                } else if text.hasPrefix("skipping ") {
                    summary.notes.append(text)
                }
            }
        }
    }

    private func handlePlanningStderr(_ text: String) {
        if let message = DsyncOutput.errorMessage(text) {
            // "error: could not read X" lines are hashing problems that also appear as E lines;
            // the final "error: ..." from main() is the one worth showing.
            if !message.hasPrefix("could not read ") { errorMessage = message }
        } else if text.hasPrefix("waiting for another dsync instance") {
            statusMessage = String(localized: "Waiting for another dsync run on this folder to finish…",
                                   comment: "Another dsync process holds the workspace lock")
        } else if let entry = DsyncOutput.planLine(text), entry.kind == .skip {
            append(entry)
        } else if text.hasPrefix("warning:") || text.hasPrefix("removed ") {
            summary.notes.append(text)
        }
    }

    private func handlePartial(_ partial: String) {
        // JSON mode sends the prompt as an event on its own line.
        guard !usesJSONOutput, stage == .planning, phase == .checking else { return }
        guard let found = DsyncOutput.prompt(partial) else { return }
        process?.consumePartial(partial)
        consumedPrompt = partial
        prompt = found
        phase = .awaitingConfirmation
        statusMessage = ""
        record(LogLine(text: partial, isError: false))
    }

    private func applyEvent(_ event: ExecEvent) {
        let status: EntryStatus
        var detail = ""
        if let match = DsyncOutput.matchEntry(for: event, in: entries) {
            detail = match.detail
            switch event.verb {
            case "failed": status = .failed(detail)
            case "skipped": status = .skipped(detail)
            case "gone": status = .gone
            default: status = .done(event.verb)
            }
            setStatus(status, at: match.index)
        } else if event.verb == "failed" {
            // A failure dsync reports for something that was not in the plan (rare).
            summary.notes.append("failed: \(event.rest)")
        }
        statusMessage = String(localized: "\(terminalCount) of \(actionCount) done",
                               comment: "Transfer progress, e.g. 3 of 12 done")
    }

    private func handleExit(_ status: Int32) {
        process = nil
        finishedAt = Date()
        defer { recordRun(); releaseIfDetached() }

        if declined || stopped { return }

        if usesJSONOutput {
            // `done` is the last event of a run that got that far, and `error` of one that did
            // not; either settles the verdict without reading the exit status.
            if let finished {
                phase = finished.failures > 0 ? .failed
                    : (finished.declined ? .cancelled : .completed)
                if phase == .failed, errorMessage == nil {
                    errorCode = errorCode ?? .transferFailed
                    errorMessage = String(localized: "\(Plural.items(finished.failures)) could not be transferred.",
                                          comment: "Some items failed during a run. The value is a count of items")
                }
                statusMessage = ""
                return
            }
            if errorCode != nil {
                phase = .failed
                statusMessage = ""
                return
            }
        }
        switch stage {
        case .planning:
            if mode == .diff {
                switch status {
                case 0: phase = .upToDate
                case 1: phase = .completed
                default: phase = .failed
                }
            } else if status == 0 {
                if usesJSONOutput, summary.outcome == nil, !hasPlanContent {
                    // dsync exited cleanly without saying anything at all, which is not the same
                    // as "nothing to do".
                    phase = .failed
                    errorMessage = String(localized: "dsync finished without reporting anything.",
                                          comment: "dsync exited successfully but produced no events")
                    statusMessage = ""
                    return
                }
                // Exit 0 without a prompt: nothing to do (possibly with skips/conflicts listed).
                phase = summary.outcome == .nothingToTransfer || hasPlanContent ? .completed : .upToDate
            } else {
                phase = .failed
            }
        case .executing:
            phase = status == 0 ? .completed : .failed
        }
        if phase == .failed, errorMessage == nil {
            errorMessage = String(localized: "dsync exited with status \(status).",
                                  comment: "dsync failed without reporting a reason. The value is the exit code")
        }
        if phase == .completed, stage == .executing, failedCount > 0 { phase = .failed }
        statusMessage = ""
    }

    /// Releases a detached session once its work is over.
    private func releaseIfDetached() {
        SessionRegistry.shared.finished(self)
    }

    private func recordRun() {
        let summaryText: String
        var ok = true
        switch phase {
        case .upToDate:
            summaryText = mode == .diff
                ? String(localized: "In sync", comment: "Menu summary: comparison found no differences")
                : String(localized: "Up to date", comment: "Menu summary: nothing needed transferring")
        case .completed:
            switch mode {
            case .diff:
                if case .differ(let n, _) = summary.outcome {
                    summaryText = Plural.differences(n)
                } else {
                    summaryText = String(localized: "Compared", comment: "Menu summary: a comparison finished")
                }
            case .pull, .push:
                if stage == .executing {
                    summaryText = mode == .pull
                        ? String(localized: "Pulled \(Plural.changes(doneCount))", comment: "Menu summary after a download, e.g. Pulled 3 changes")
                        : String(localized: "Pushed \(Plural.changes(doneCount))", comment: "Menu summary after an upload, e.g. Pushed 3 changes")
                } else {
                    summaryText = String(localized: "Nothing to transfer", comment: "Menu summary: the plan was empty")
                }
            }
        case .failed:
            ok = false
            summaryText = stage == .executing && failedCount > 0
                ? String(localized: "\(failedCount) failed", comment: "Menu summary: this many transfers failed")
                : String(localized: "Failed", comment: "Menu summary: the run failed")
        case .cancelled:
            summaryText = declined || finished?.declined == true
                ? String(localized: "Declined", comment: "Menu summary: the user cancelled at the confirmation step")
                : String(localized: "Stopped", comment: "Menu summary: the user stopped the run")
        default:
            return
        }
        AppState.shared.recordRun(
            for: folder.id,
            LastRun(date: Date(), mode: mode, summary: summaryText, succeeded: ok, failures: failures)
        )
    }
}

/// Keeps track of live sessions so their dsync processes can be stopped when the app quits.
@MainActor
final class SessionRegistry {
    static let shared = SessionRegistry()
    private let sessions = NSHashTable<SyncSession>.weakObjects()
    /// Sessions whose window has closed while a confirmed transfer was still running. Held
    /// strongly so the work finishes, and released as soon as it does.
    private var detached: [SyncSession] = []

    func register(_ session: SyncSession) { sessions.add(session) }
    func unregister(_ session: SyncSession) { sessions.remove(session) }

    /// Whether a run is under way for this folder. dsync serializes work on a workspace with a
    /// lock, so anything else that needs the lock should wait rather than queue up behind it.
    func isBusy(folderID: UUID) -> Bool {
        sessions.allObjects.contains { $0.folder.id == folderID && $0.isBusy }
    }

    /// Keeps a session alive after its window closed, until the run ends.
    func detach(_ session: SyncSession) {
        guard !detached.contains(where: { $0 === session }) else { return }
        detached.append(session)
    }

    func finished(_ session: SyncSession) {
        detached.removeAll { $0 === session }
    }

    func stopAll() {
        for session in sessions.allObjects { session.stop() }
        detached.removeAll()
    }
}
