import SwiftUI

/// The change viewer: runs a check, shows dsync's plan as a table, and applies it on request.
struct SyncWindowView: View {
    @Environment(AppState.self) private var appState
    let request: SyncRequest

    @State private var session: SyncSession?
    @State private var confirmDeletions = false
    @State private var confirmStop = false
    @State private var showLog = false
    @State private var needsAccess = false
    @State private var selection = Set<PlanEntry.ID>()

    // No session is built here: a SwiftUI view's initializer runs again on every update, and
    // constructing one per call would register a throwaway session each time. It is created once
    // in `onAppear`.

    var body: some View {
        Group {
            if let session {
                content(session)
            } else {
                unavailable
            }
        }
        .frame(minWidth: 860, minHeight: 560)
        .onAppear {
            if session == nil, let folder = appState.folder(id: request.folderID), let dsync = appState.dsync {
                session = SyncSession(folder: folder, dsync: dsync.url, mode: request.mode,
                                      options: appState.defaultOptions)
            }
            guard let session else { return }
            if !appState.hasAccess(session.folder) {
                needsAccess = true
            } else if session.phase == .idle {
                session.check()
            }
        }
        .onDisappear { session?.close() }
        .task {
            if let session { await appState.refreshAccount(for: session.folder) }
        }
    }

    private var unavailable: some View {
        ContentUnavailableView {
            Label("Cannot sync", systemImage: "exclamationmark.triangle")
        } description: {
            if appState.dsync == nil {
                Text("The dsync tool is missing from this build of DriveSync, so nothing can be synced.")
            } else {
                Text("This folder is no longer registered with DriveSync.")
            }
        }
    }

    // MARK: - Layout

    @ViewBuilder
    private func content(_ session: SyncSession) -> some View {
        @Bindable var session = session
        VStack(spacing: 0) {
            header(session)
            Divider()
            optionsBar(session)
            Divider()
            mainArea(session)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer(session)
        }
        .background(WindowTitleUpdater(folder: session.folder, mode: session.mode))
        .confirmationDialog(
            String(localized: "Apply \(Plural.changes(session.actionCount)) including \(Plural.deletions(session.deletionCount))?",
                   comment: "Confirmation title. First value is a count of changes, second a count of deletions"),
            isPresented: $confirmDeletions,
            titleVisibility: .visible
        ) {
            Button("Apply and Delete", role: .destructive) { session.apply() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(session.mode == .push
                 ? "Deleted items are moved to the Google Drive trash."
                 : "Deleted local files are moved to the Trash.")
        }
        .confirmationDialog(
            "Stop the running transfer?",
            isPresented: $confirmStop,
            titleVisibility: .visible
        ) {
            Button("Stop", role: .destructive) { session.stop() }
            Button("Keep Running", role: .cancel) {}
        } message: {
            Text("Files already transferred stay in place. Re-run the check to continue later.")
        }
    }

    private func header(_ session: SyncSession) -> some View {
        @Bindable var session = session
        return HStack(spacing: 12) {
            Image(systemName: "folder.fill")
                .font(.system(size: 28))
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(session.folder.name)
                    .font(.title2.weight(.semibold))
                HStack(spacing: 6) {
                    Text(session.folder.path)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Image(systemName: "arrow.left.arrow.right")
                    Text(appState.remoteDescription(for: session.folder))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .font(.callout)
                .foregroundStyle(.secondary)
            }
            Spacer()
            Picker("Direction", selection: $session.mode) {
                ForEach(SyncMode.allCases) { mode in
                    Label(mode.title, systemImage: mode.systemImage).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 300)
            .disabled(!session.canChangeOptions)
            .onChange(of: session.mode) { _, _ in
                // The plan on screen belongs to the previous direction; keeping it would label
                // a push plan as a comparison.
                session.reset()
            }
        }
        .padding(16)
    }

    private func optionsBar(_ session: SyncSession) -> some View {
        @Bindable var session = session
        return HStack(spacing: 18) {
            options(session)
                .toggleStyle(.checkbox)
                .disabled(!session.canChangeOptions)
            Spacer(minLength: 12)
            // The buttons sit with the options rather than in the status bar, so the run controls
            // are next to what they act on.
            HStack(spacing: 10) {
                actionButtons(session)
            }
            .layoutPriority(1)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
        .onChange(of: session.options) { _, newValue in
            // Remember the comparison and index settings; Trash missing and Force stay per-run.
            var defaults = newValue
            defaults.delete = false
            defaults.force = false
            appState.defaultOptions = defaults
        }
    }

    @ViewBuilder
    private func options(_ session: SyncSession) -> some View {
        @Bindable var session = session
        HStack(spacing: 18) {
            HStack(spacing: 6) {
                Picker(selection: $session.options.compare) {
                    ForEach(CompareMode.allCases) { Text($0.title).tag($0) }
                } label: {
                    Text("Compare", comment: "Label for the file comparison method picker")
                }
                .frame(maxWidth: 260)
                InfoTip(
                    title: "How files are compared",
                    detail: """
                    Checksum (default): contents are compared with an MD5 checksum. Drive supplies checksums for its own files, and local checksums are cached and recomputed only when a file's size or date changes.

                    Fast: files with the same size and modification date are treated as identical without being read. Quicker on large folders, but a change that kept both the size and the date is missed.

                    Verify: every local file is read and hashed again instead of trusting the cache. Use it after restoring a backup, or when a tool rewrote files without changing their dates.
                    """,
                    flag: "--fast, --verify"
                )
            }

            HStack(spacing: 6) {
                Toggle(isOn: $session.options.refresh) {
                    Text("Re-index Drive", comment: "Checkbox: list the whole Drive folder again instead of using the stored index")
                }
                InfoTip(
                    title: "Re-index Drive",
                    detail: "Lists the whole Drive folder again instead of using the stored index. DriveSync normally updates that index incrementally, which is much faster. Use this if Drive and DriveSync appear to disagree about what is there.",
                    flag: "--refresh"
                )
            }

            if session.mode.transfers {
                HStack(spacing: 6) {
                    Toggle(isOn: $session.options.delete) {
                        Text("Trash missing", comment: "Checkbox: move items that no longer exist on the source side to the trash")
                    }
                    InfoTip(
                        title: session.mode == .push ? "Trash missing files on Drive" : "Trash missing local files",
                        detail: session.mode == .push
                            ? "After the uploads, anything in the Drive folder that no longer exists in the local folder is moved to the Drive trash, where Google keeps it for a while."
                            : "After the downloads, any file in the local folder that no longer exists in the Drive folder is moved to the Trash.",
                        flag: "--delete",
                        extra: "Deletions are listed in the plan before anything happens, and are skipped if any transfer fails. With this off, nothing is ever deleted."
                    )
                }

                HStack(spacing: 6) {
                    Toggle(isOn: $session.options.force) {
                        Text("Force", comment: "Checkbox: overwrite files that would otherwise be reported as conflicts")
                    }
                    InfoTip(
                        title: "Overwrite conflicts",
                        detail: "Also transfers files that would otherwise be reported as conflicts: where the file at the destination is newer, or where both sides changed since the last sync.",
                        flag: "--force",
                        extra: "Names that differ only in upper and lower case are never overwritten, even with this on."
                    )
                }
            }
        }
    }

    @ViewBuilder
    private func actionButtons(_ session: SyncSession) -> some View {
        switch session.phase {
        case .idle, .upToDate, .completed, .failed, .cancelled:
            Button {
                session.check()
            } label: {
                Label(session.phase == .idle ? "Check" : "Check Again", systemImage: "magnifyingglass")
            }
            .keyboardShortcut("r")
            .buttonStyle(.borderedProminent)
        case .checking:
            ProgressView().controlSize(.small)
            Button("Stop") { session.stop() }
        case .awaitingConfirmation:
            Button("Cancel") { session.decline() }
                .keyboardShortcut(.cancelAction)
            Button {
                if session.deletionCount > 0 { confirmDeletions = true } else { session.apply() }
            } label: {
                Label(applyTitle(session), systemImage: session.mode.systemImage)
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.borderedProminent)
            .tint(session.deletionCount > 0 ? .red : .accentColor)
        case .applying:
            ProgressView().controlSize(.small)
            Button("Stop") { confirmStop = true }
        }
    }

    /// Shown above a plan whose run failed, so the reason and its recovery are not buried in the
    /// footer's single truncated line.
    @ViewBuilder
    private func failureBanner(_ session: SyncSession) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.octagon.fill")
                .foregroundStyle(.red)
            VStack(alignment: .leading, spacing: 4) {
                Text(failureTitle(session)).fontWeight(.semibold)
                if let message = session.errorMessage {
                    Text(message)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                if let hint = failureHint(session) {
                    Text(hint).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !session.failureGroups.isEmpty {
                    // What actually went wrong, counted, so the reason is visible without
                    // reading every row.
                    HStack(spacing: 6) {
                        ForEach(session.failureGroups.prefix(4), id: \.label) { group in
                            SummaryChip(text: "\(group.label) · \(group.count)", color: .red)
                        }
                    }
                    .padding(.top, 2)
                }
            }
            Spacer(minLength: 0)
            VStack(alignment: .trailing, spacing: 6) {
                recoveryButton(session)
                if !session.failures.isEmpty {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(session.failureReport, forType: .string)
                    } label: {
                        Label("Copy Report", systemImage: "doc.on.doc")
                    }
                    .controlSize(.small)
                }
            }
        }
        .padding(12)
        .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private func failureTitle(_ session: SyncSession) -> String {
        switch session.errorCode {
        case .noCredentials, .authExpired:
            return String(localized: "Authorization needed", comment: "Failure title: the folder has to be authorized again")
        case .authFailed:
            return String(localized: "Google refused the sign-in", comment: "Failure title: authorization failed")
        case .notWorkspace:
            return String(localized: "Not set up with dsync", comment: "Failure title: the folder has no .gd state")
        case .remoteFolderMissing:
            return String(localized: "The Drive folder is gone", comment: "Failure title: the remote folder was deleted or moved")
        case .api:
            return String(localized: "Google Drive could not be reached", comment: "Failure title: network or API problem")
        case .io:
            return String(localized: "A disk problem stopped the run", comment: "Failure title: local filesystem error")
        case .deleteRefused:
            return String(localized: "Deletion refused", comment: "Failure title: the --delete guard stopped the run")
        default:
            return String(localized: "dsync failed", comment: "Failure title with no more specific cause")
        }
    }

    private func failureHint(_ session: SyncSession) -> String? {
        switch session.errorCode {
        case .noCredentials, .authExpired:
            return String(localized: "The stored sign-in is no longer valid. Authorize the folder again to continue.",
                          comment: "Failure hint for an expired or missing authorization")
        case .remoteFolderMissing:
            return String(localized: "The folder this one mirrors was deleted, moved or trashed on Google Drive.",
                          comment: "Failure hint when the remote folder disappeared")
        case .deleteRefused:
            return String(localized: "The source side is empty, so every item on the other side would have been deleted. Nothing was changed.",
                          comment: "Failure hint for the empty-source deletion guard")
        case .api:
            return String(localized: "Check your connection and try again. Nothing was left half-transferred.",
                          comment: "Failure hint for a Drive API or network problem")
        default:
            return nil
        }
    }

    @ViewBuilder
    private func recoveryButton(_ session: SyncSession) -> some View {
        switch session.recovery {
        case .authorize, .setUpAgain:
            Button {
                WindowRouter.shared.showOnboarding(reauthorizing: session.folder)
            } label: {
                Text("Set Up Again…", comment: "Button that reopens the wizard after an authorization failure")
            }
            .buttonStyle(.borderedProminent)
        case .useForce:
            Button {
                session.options.force = true
                session.check()
            } label: {
                Text("Check With Force", comment: "Button that re-runs the check with the Force option on")
            }
            .buttonStyle(.borderedProminent)
        case .retry:
            Button {
                session.check()
            } label: {
                Text("Try Again", comment: "Button that re-runs a failed check")
            }
            .buttonStyle(.borderedProminent)
        case nil:
            EmptyView()
        }
    }

    private func applyTitle(_ session: SyncSession) -> String {
        let n = session.actionCount
        switch session.mode {
        case .pull: return String(localized: "Pull \(Plural.changes(n))", comment: "Button that downloads the planned changes")
        case .push: return String(localized: "Push \(Plural.changes(n))", comment: "Button that uploads the planned changes")
        case .diff: return String(localized: "Apply", comment: "Button that applies the planned changes")
        }
    }

    @ViewBuilder
    private func mainArea(_ session: SyncSession) -> some View {
        if needsAccess {
            ContentUnavailableView {
                Label("Permission needed", systemImage: "lock.folder")
            } description: {
                Text("DriveSync does not have access to this folder. Select it once to allow it.", comment: "Shown in the sync window when the app lacks permission for the folder")
                Text(verbatim: session.folder.path).font(.callout).foregroundStyle(.secondary)
            } actions: {
                Button("Grant Access…") {
                    if appState.grantAccess(to: session.folder) {
                        needsAccess = false
                        session.check()
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        } else {
            phaseArea(session)
        }
    }

    @ViewBuilder
    private func phaseArea(_ session: SyncSession) -> some View {
        switch session.phase {
        case .idle:
            ContentUnavailableView {
                Label(session.mode.longTitle, systemImage: session.mode.systemImage)
            } description: {
                Text("Click Check to see what would change. Nothing is transferred until you confirm.")
            }
        case .checking where session.entries.isEmpty:
            VStack(spacing: 12) {
                ProgressView()
                Text(session.statusMessage)
                    .foregroundStyle(.secondary)
            }
        case .upToDate:
            ContentUnavailableView {
                Label(session.mode == .diff ? "Local and Drive are in sync" : "Everything is up to date", systemImage: "checkmark.circle.fill")
            } description: {
                Text("Nothing differs between the local folder and Google Drive.", comment: "Shown when a check found no differences")
            }
        case .failed where session.entries.isEmpty:
            ContentUnavailableView {
                Label(failureTitle(session), systemImage: "xmark.octagon.fill")
            } description: {
                VStack(spacing: 8) {
                    Text(session.errorMessage ?? String(localized: "Unknown error", comment: "Placeholder when dsync failed without a message"))
                        .textSelection(.enabled)
                    if let hint = failureHint(session) {
                        Text(hint).foregroundStyle(.secondary)
                    }
                }
            } actions: {
                recoveryButton(session)
                Button("Show Output") { showLog = true }
            }
        case .cancelled where session.entries.isEmpty:
            ContentUnavailableView {
                Label("Stopped", systemImage: "stop.circle")
            } description: {
                Text(session.statusMessage)
            }
        default:
            planView(session)
        }
    }

    private func planView(_ session: SyncSession) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if session.phase == .failed {
                failureBanner(session)
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
            }
            summaryRow(session)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            Table(session.entries, selection: $selection) {
                TableColumn("Change") { entry in
                    KindBadge(kind: entry.kind, mode: session.mode)
                }
                .width(min: 90, ideal: 110, max: 140)
                TableColumn("Path") { entry in
                    HStack(spacing: 6) {
                        Image(nsImage: FileIcons.icon(for: entry.path, root: session.folder.url))
                            .resizable()
                            .frame(width: 16, height: 16)
                        Text(entry.path.isEmpty ? "—" : entry.path)
                            .font(.system(.body, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .help(entry.path)
                }
                TableColumn("Details") { entry in
                    Text(entry.detailText)
                        .foregroundStyle(entry.failure == nil ? Color.secondary : Color.red)
                        .lineLimit(1)
                        .help(entry.failure?.raw ?? entry.note)
                        .textSelection(.enabled)
                }
                TableColumn("Status") { entry in
                    if entry.status == .pending, let fraction = entry.fraction {
                        HStack(spacing: 6) {
                            ProgressView(value: fraction)
                                .progressViewStyle(.linear)
                                .frame(width: 60)
                            Text(entry.percentText)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    } else if let failure = entry.failure {
                        Label(failure.shortLabel, systemImage: "xmark.circle.fill")
                            .foregroundStyle(.red)
                            .lineLimit(1)
                            .help(failure.raw)
                    } else {
                        StatusLabel(status: entry.status)
                    }
                }
                .width(min: 130, ideal: 160, max: 220)
            }
            .contextMenu(forSelectionType: PlanEntry.ID.self) { ids in
                rowMenu(session, ids: ids)
            } primaryAction: { ids in
                // Double-click reveals the file, like Finder's own default.
                if let entry = entries(session, ids).first, let url = localURL(session, entry) {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }
        }
    }

    // MARK: - Row menu

    private func entries(_ session: SyncSession, _ ids: Set<PlanEntry.ID>) -> [PlanEntry] {
        session.entries.filter { ids.contains($0.id) && !$0.path.isEmpty }
    }

    /// The local file, if it is on disk right now.
    private func localURL(_ session: SyncSession, _ entry: PlanEntry) -> URL? {
        let url = session.folder.url.appendingPathComponent(DriveCache.normalize(entry.path))
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// The item on Drive, if dsync's index knows it. Files about to be uploaded are not there yet.
    private func driveURL(_ session: SyncSession, _ entry: PlanEntry) -> URL? {
        DriveCache(workspace: session.folder.url).entry(for: entry.path)?.url
    }

    @ViewBuilder
    private func rowMenu(_ session: SyncSession, ids: Set<PlanEntry.ID>) -> some View {
        let chosen = entries(session, ids)
        if chosen.count == 1, let entry = chosen.first {
            if let url = localURL(session, entry) {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } label: {
                    Label("Show in Finder", systemImage: "folder")
                }
            }
            if let url = driveURL(session, entry) {
                Button {
                    NSWorkspace.shared.open(url)
                } label: {
                    Label("Open on Google Drive", systemImage: "safari")
                }
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url.absoluteString, forType: .string)
                } label: {
                    Label("Copy Google Drive Link", systemImage: "link")
                }
            }
            if let failure = entry.failure {
                Divider()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(failure.report(path: entry.path), forType: .string)
                } label: {
                    Label("Copy Error Report", systemImage: "exclamationmark.bubble")
                }
            }
            Divider()
            Button {
                copyPaths(chosen)
            } label: {
                Label("Copy Path", systemImage: "doc.on.doc")
            }
        } else if chosen.count > 1 {
            let urls = chosen.compactMap { localURL(session, $0) }
            if !urls.isEmpty {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting(urls)
                } label: {
                    Label("Show in Finder", systemImage: "folder")
                }
            }
            Button {
                copyPaths(chosen)
            } label: {
                Label("Copy Paths", systemImage: "doc.on.doc")
            }
        }
    }

    private func copyPaths(_ entries: [PlanEntry]) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(entries.map(\.path).joined(separator: "\n"), forType: .string)
    }

    @ViewBuilder
    private func summaryRow(_ session: SyncSession) -> some View {
        let s = session.summary
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if session.mode == .diff {
                    if case .differ(let n, let detail) = s.outcome {
                        SummaryChip(text: detail.isEmpty ? Plural.differences(n) : "\(Plural.differences(n)): \(detail)",
                                    color: .blue, systemImage: "arrow.left.arrow.right")
                    }
                } else {
                    if let a = s.additions {
                        SummaryChip(text: "\(Plural.additions(a.count)) · \(a.bytes)", color: .green, systemImage: "plus")
                    }
                    if let m = s.modifications {
                        SummaryChip(text: "\(Plural.updates(m.count)) · \(m.bytes)", color: .blue, systemImage: "arrow.triangle.2.circlepath")
                    }
                    if let d = s.deletions {
                        SummaryChip(text: "\(Plural.deletions(d.count)) · \(d.bytes)", color: .red, systemImage: "trash")
                    }
                    if s.conflicts > 0 {
                        SummaryChip(text: Plural.conflicts(s.conflicts), color: .orange, systemImage: "exclamationmark.triangle")
                    }
                    if s.skips > 0 {
                        SummaryChip(text: Plural.skipped(s.skips), color: .secondary, systemImage: "minus.circle")
                    }
                    if s.errors > 0 {
                        SummaryChip(text: Plural.errors(s.errors), color: .red, systemImage: "xmark.octagon")
                    }
                }
                if session.phase == .checking {
                    ProgressView().controlSize(.small)
                    Text(session.statusMessage).foregroundStyle(.secondary).font(.callout)
                }
                Spacer()
            }
            if session.phase == .awaitingConfirmation, let prompt = session.prompt {
                Text(prompt.conflictsOnly
                     ? String(localized: "Conflicts are never overwritten; only the other changes will be applied. Turn on Force to overwrite them.",
                              comment: "Shown at the confirmation step when the plan contains conflicts")
                     : (prompt.deletions > 0
                        ? String(localized: "The plan includes \(Plural.deletions(prompt.deletions)). Nothing else will be asked once you confirm.",
                                 comment: "Shown at the confirmation step when the plan contains deletions")
                        : String(localized: "Review the plan, then confirm to apply it.",
                                 comment: "Shown at the confirmation step")))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            ForEach(s.notes, id: \.self) { note in
                Text(note).font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func footer(_ session: SyncSession) -> some View {
        VStack(spacing: 0) {
            if let fraction = session.progressFraction {
                HStack(spacing: 10) {
                    ProgressView(value: fraction)
                        .progressViewStyle(.linear)
                    Text(session.transferDescription)
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
            }
            HStack(spacing: 10) {
                statusIcon(session)
                Text(footerText(session))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Spacer()
                if let duration = Formatting.duration(from: session.startedAt, to: session.finishedAt), session.finishedAt != nil {
                    Text(duration).foregroundStyle(.secondary).font(.callout)
                }
                Button {
                    let text = session.log.map(\.text).joined(separator: "\n")
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .help("Copy dsync output")
                Toggle(isOn: $showLog) {
                    Text("Output", comment: "Toggle that shows the raw dsync output")
                }
                .toggleStyle(.button)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            if showLog {
                Divider()
                VStack(spacing: 0) {
                    if session.droppedLogLines > 0 {
                        Text("Earlier output was trimmed to keep memory in check.",
                             comment: "Shown above the output pane when old lines were dropped")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 8)
                            .padding(.top, 4)
                    }
                    LogView(lines: session.log)
                }
                .frame(height: 180)
            }
        }
    }

    @ViewBuilder
    private func statusIcon(_ session: SyncSession) -> some View {
        switch session.phase {
        case .completed where session.failedCount == 0:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .completed, .failed:
            Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
        case .upToDate:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .cancelled:
            Image(systemName: "stop.circle").foregroundStyle(.secondary)
        case .awaitingConfirmation:
            Image(systemName: "questionmark.circle.fill").foregroundStyle(.orange)
        default:
            Image(systemName: "circle.dotted").foregroundStyle(.secondary)
        }
    }

    private func footerText(_ session: SyncSession) -> String {
        switch session.phase {
        case .idle: return String(localized: "Ready", comment: "Status line before a check has been run")
        case .checking, .applying: return session.statusMessage
        case .awaitingConfirmation:
            return String(localized: "Review the plan and confirm.", comment: "Status line while waiting for the user to confirm")
        case .upToDate:
            return session.mode == .diff
                ? String(localized: "The local folder and Google Drive match.", comment: "Status line: a comparison found no differences")
                : String(localized: "Everything is up to date.", comment: "Status line: nothing needed transferring")
        case .completed:
            if let error = session.errorMessage { return error }
            if case .differ(let n, _) = session.summary.outcome { return Plural.differences(n) }
            if session.summary.outcome == .nothingToTransfer {
                return String(localized: "Nothing to transfer.", comment: "Status line: the plan contained nothing transferable")
            }
            if session.stageWasExecuting {
                return String(localized: "Done: \(Plural.changes(session.doneCount)).", comment: "Status line after a finished transfer")
            }
            return String(localized: "Done", comment: "Status line after a finished run")
        case .failed: return session.errorMessage ?? String(localized: "Failed", comment: "Status line: the run failed")
        case .cancelled: return session.statusMessage
        }
    }
}

/// Reaches the hosting `NSWindow` from SwiftUI so the window's title can follow the direction
/// chosen inside it. An invisible backing view is the only way to get at it: these windows are
/// `NSWindow`s created by `WindowRouter`, not SwiftUI scenes, so `navigationTitle` has nothing
/// to bind to.
private struct WindowTitleUpdater: NSViewRepresentable {
    let folder: SyncFolder
    let mode: SyncMode

    func makeNSView(context: Context) -> NSView { NSView(frame: .zero) }

    func updateNSView(_ view: NSView, context: Context) {
        let folder = folder, mode = mode
        // The view has no window yet while SwiftUI is mounting it.
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            WindowRouter.shared.syncWindow(window, changedTo: mode, folder: folder)
        }
    }
}
