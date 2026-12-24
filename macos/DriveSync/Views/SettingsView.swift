import SwiftUI

struct SettingsView: View {
    @Environment(AppState.self) private var appState
    @State private var launchAtLogin = LaunchAtLogin.isEnabled
    @State private var launchError: String?
    @State private var folderToRemove: SyncFolder?
    @State private var setupCheck = SetupCheck()
    @State private var expandedFailures: UUID?

    var body: some View {
        @Bindable var appState = appState
        Form {
            Section("General") {
                Toggle("Launch at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, on in
                        do {
                            try LaunchAtLogin.setEnabled(on)
                            launchError = nil
                        } catch {
                            launchError = error.localizedDescription
                            launchAtLogin = LaunchAtLogin.isEnabled
                        }
                    }
                if let launchError {
                    Text(launchError).font(.callout).foregroundStyle(.red)
                }
            }

            Section("Sync defaults") {
                Stepper("Parallel transfers: \(appState.defaultOptions.threads)", value: $appState.defaultOptions.threads, in: 1...64)
                Picker("Compare files by", selection: $appState.defaultOptions.compare) {
                    ForEach(CompareMode.allCases) { Text($0.title).tag($0) }
                }
                Text("The Delete and Force options are chosen per run in the sync window and are never on by default.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Section {
                if appState.folders.isEmpty {
                    Text("No folders yet.").foregroundStyle(.secondary)
                }
                ForEach(appState.folders) { folder in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "folder.fill")
                            .foregroundStyle(.tint)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(folder.name).fontWeight(.medium)
                            detailRow(label: Text("Local folder", comment: "Label before the local folder path"),
                                      value: folder.path)
                            detailRow(label: Text("Google Drive", comment: "Label before the Drive folder and account"),
                                      value: appState.remoteDescription(for: folder))
                            if appState.hasAccess(folder), !folder.isInitialized {
                                Label("Not set up with dsync. Remove it and add it again to finish setup.", systemImage: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                    .font(.callout)
                            }
                            if !appState.hasAccess(folder) {
                                HStack(spacing: 8) {
                                    Label(accessMessage(for: folder), systemImage: "exclamationmark.triangle.fill")
                                        .foregroundStyle(.orange)
                                        .font(.callout)
                                    Button("Grant Access…") { appState.grantAccess(to: folder) }
                                        .controlSize(.small)
                                }
                            }
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 4) {
                            Button {
                                if let dsync = appState.dsync?.url {
                                    Task { await setupCheck.run(folder: folder, dsync: dsync, capabilities: appState.capabilities) }
                                }
                            } label: {
                                Text("Check", comment: "Button that verifies a folder's dsync setup and Drive connection")
                            }
                            .controlSize(.small)
                            .disabled(appState.dsync == nil || setupCheck.isRunning
                                      || !appState.hasAccess(folder)
                                      || SessionRegistry.shared.isBusy(folderID: folder.id))
                            Button {
                                folderToRemove = folder
                            } label: {
                                Text("Remove", comment: "Button that forgets a folder")
                            }
                            .controlSize(.small)
                        }
                    }
                    if setupCheck.folderID == folder.id {
                        checkResult
                    }
                    if let run = appState.lastRuns[folder.id], !run.failures.isEmpty {
                        lastFailures(run, folder: folder)
                    }
                }
                Button {
                    WindowRouter.shared.showOnboarding()
                } label: {
                    Label("Add Folder…", systemImage: "plus")
                }
            } header: {
                Text("Folders")
            } footer: {
                Text("Removing a folder only forgets it here; the folder, its .gd state and its Drive contents are left untouched.")
            }

            Section {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: "dsync \(appState.dsyncVersion ?? "—")")
                    if let dsync = appState.dsync {
                        Text(verbatim: dsync.url.path)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .lineLimit(2)
                            .truncationMode(.middle)
                    }
                }
                if appState.dsync == nil {
                    InfoBox(style: .warning, text: String(localized: "The dsync tool is missing from this build of DriveSync, so nothing can be synced.",
                                                          comment: "Shown in Settings when the bundled command-line tool is absent"))
                }
            } header: {
                Text("Command-line Tool", comment: "Settings section showing the bundled dsync version and path")
            }

            Section("Help") {
                Link("DriveSync product page", destination: AppInfo.productPage)
                Link("Setting up a Google OAuth client (dsync guide)", destination: AppInfo.dsyncSetupGuide)
            }
        }
        .formStyle(.grouped)
        .task(id: appState.folders.count) { await appState.refreshAccounts() }
        .frame(width: 560)
        .frame(minHeight: 620)
        .confirmationDialog(
            "Remove \(folderToRemove?.name ?? "folder") from DriveSync?",
            isPresented: Binding(get: { folderToRemove != nil }, set: { if !$0 { folderToRemove = nil } }),
            titleVisibility: .visible
        ) {
            Button("Remove", role: .destructive) {
                if let folder = folderToRemove { appState.removeFolder(id: folder.id) }
                folderToRemove = nil
            }
            Button("Cancel", role: .cancel) { folderToRemove = nil }
        } message: {
            Text("Nothing on disk or on Drive is deleted.")
        }
    }

    /// One "label   value" line. Laid out with a fixed-width label rather than a Grid, so the
    /// two lines cannot shift relative to each other however long the values are.
    private func detailRow(label: Text, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            label
                .foregroundStyle(.secondary)
                .frame(width: 96, alignment: .leading)
            Text(value)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .font(.callout)
    }

    @ViewBuilder
    private var checkResult: some View {
        if setupCheck.isRunning {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Checking…")
            }
            .font(.callout)
        } else {
            switch setupCheck.outcome {
            case .ok(let report):
                VStack(alignment: .leading, spacing: 2) {
                    Label(reachedMessage(report), systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    if let storage = report.account?.storageDescription {
                        Text(storage).foregroundStyle(.secondary)
                    }
                }
                .font(.callout)
            case .failed(let message, _):
                Label(message, systemImage: "xmark.octagon.fill")
                    .foregroundStyle(.red)
                    .font(.callout)
                    .textSelection(.enabled)
            case nil:
                EmptyView()
            }
        }
    }

    /// What failed the last time this folder ran, kept after the window closed. Google's
    /// explanation is the useful part, so it is what the list shows.
    @ViewBuilder
    private func lastFailures(_ run: LastRun, folder: SyncFolder) -> some View {
        DisclosureGroup(isExpanded: Binding(
            get: { expandedFailures == folder.id },
            set: { expandedFailures = $0 ? folder.id : nil }
        )) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(run.failures) { failure in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(failure.path)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        Text(failure.info.explanation)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                        if let reason = failure.info.reason {
                            Text(verbatim: reason)
                                .font(.caption.monospaced())
                                .foregroundStyle(.tertiary)
                                .textSelection(.enabled)
                        }
                    }
                }
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(
                        run.failures.map { $0.info.report(path: $0.path) }.joined(separator: "\n\n"),
                        forType: .string
                    )
                } label: {
                    Label("Copy Report", systemImage: "doc.on.doc")
                }
                .controlSize(.small)
            }
            .font(.callout)
            .padding(.top, 4)
        } label: {
            Label(
                String(localized: "\(Plural.items(run.failures.count)) failed in the last run",
                       comment: "Settings: how many items failed the last time this folder ran"),
                systemImage: "exclamationmark.triangle.fill"
            )
            .foregroundStyle(.orange)
            .font(.callout)
        }
    }

    private func reachedMessage(_ report: SetupCheck.Report) -> String {
        guard report.contactedDrive else {
            return String(localized: "This folder is readable. Update dsync to also check the Drive connection.",
                          comment: "Folder check passed but the installed dsync cannot contact Drive")
        }
        if let email = report.account?.email {
            return String(localized: "Reached \(report.remoteDisplay) as \(email).",
                          comment: "Folder check passed. First value is the Drive folder, second the account email")
        }
        return String(localized: "Reached \(report.remoteDisplay).", comment: "Folder check passed without an account email")
    }

    private func accessMessage(for folder: SyncFolder) -> String {
        switch appState.accessState(folder) {
        case .reachable: return ""
        case .needsGrant: return String(localized: "DriveSync needs permission to use this folder.", comment: "The app has no security-scoped access to a registered folder")
        case .unreachable(let why): return why
        }
    }

}
