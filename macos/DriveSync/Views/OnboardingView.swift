import SwiftUI
import UniformTypeIdentifiers

/// The add-folder wizard: pick a local folder, provide an OAuth client JSON, run `dsync init`.
struct OnboardingView: View {
    enum Step: Hashable, CaseIterable {
        case welcome, folder, credentials, authorize, done

        /// The steps to show. A folder dsync has already initialized skips the Google client and
        /// authorization steps. The plan is fixed when the folder is chosen: after a successful
        /// `dsync init` the folder does have a config, and recomputing here would drop the step
        /// the wizard is standing on and strand the Continue button.
        static func plan(needsInit: Bool) -> [Step] {
            needsInit ? [.welcome, .folder, .credentials, .authorize, .done] : [.welcome, .folder, .done]
        }

        static func next(after step: Step, in plan: [Step]) -> Step? {
            guard let index = plan.firstIndex(of: step), index + 1 < plan.count else { return nil }
            return plan[index + 1]
        }

        static func previous(before step: Step, in plan: [Step]) -> Step? {
            guard let index = plan.firstIndex(of: step), index > 0 else { return nil }
            return plan[index - 1]
        }

        var title: String {
            switch self {
            case .welcome: return String(localized: "Welcome", comment: "Wizard step name")
            case .folder: return String(localized: "Folder", comment: "Wizard step name: choosing the folders")
            case .credentials: return String(localized: "Google client", comment: "Wizard step name: providing the OAuth client")
            case .authorize: return String(localized: "Authorize", comment: "Wizard step name: signing in to Google")
            case .done: return String(localized: "Done", comment: "Wizard step name: finished")
            }
        }
    }

    /// A registered folder whose sign-in no longer works, or whose Drive folder is gone. Its
    /// existing config must not shorten the plan: running `dsync init` again is the whole point.
    private let reauthorizing: SyncFolder?

    init(reauthorizing: SyncFolder? = nil) {
        self.reauthorizing = reauthorizing
    }

    @Environment(AppState.self) private var appState

    @State private var step: Step = .welcome
    @State private var folderURL: URL?
    @State private var remoteFolder = ""
    @State private var unlimitedDepth = true
    @State private var depth = 1
    @State private var credentialsURL: URL?
    @State private var credentialsCheck: CredentialsCheck?
    @State private var initSession = InitSession()
    @State private var addedFolder: SyncFolder?
    @State private var dropTargeted = false
    /// The workspace config found when the folder was chosen. Captured once: after a successful
    /// init the folder has a config on disk, and re-reading it would drop the Authorize step the
    /// wizard is standing on.
    @State private var configAtSelection: WorkspaceConfig?
    @State private var registrationError: String?
    @State private var setupCheck = SetupCheck()

    private static let setupGuide = AppInfo.dsyncSetupGuide
    private static let setupWalkthrough = URL(string: "https://github.com/scaleninja/drivesync/blob/main/docs/SETUP.md")!
    private static let enableAPI = URL(string: "https://console.cloud.google.com/flows/enableapi?apiid=drive.googleapis.com")!
    private static let consentScreen = URL(string: "https://console.cloud.google.com/auth/overview")!
    private static let credentialsPage = URL(string: "https://console.cloud.google.com/apis/credentials")!

    /// The config that lets the wizard skip `dsync init` for the folder at `url`: the one already
    /// there, unless this folder is the one being signed in again.
    static func reusableConfig(at url: URL, reauthorizing: SyncFolder?) -> WorkspaceConfig? {
        url.standardizedFileURL.path == reauthorizing?.path ? nil : WorkspaceConfig.load(from: url)
    }

    private var existingConfig: WorkspaceConfig? { configAtSelection }
    private var needsInit: Bool { configAtSelection == nil }
    private var steps: [Step] { Step.plan(needsInit: needsInit) }

    var body: some View {
        VStack(spacing: 0) {
            stepIndicator
                .padding(.horizontal, 24)
                .padding(.vertical, 14)
            Divider()
            ScrollView {
                stepContent
                    .padding(24)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            navigation
                .padding(.horizontal, 24)
                .padding(.vertical, 12)
        }
        .frame(width: 680, height: 600)
        .onAppear {
            reset()
            Trace.log("onboarding window appeared; dsync=\(appState.dsync?.url.path ?? "none")")
        }
        .onDisappear { initSession.cancel() }
        .onChange(of: initSession.phase) { _, phase in
            // Authorization finished: move on without waiting for another click.
            if phase == .succeeded, step == .authorize { goForward() }
        }
    }

    // MARK: - Step indicator

    private var stepIndicator: some View {
        HStack(spacing: 0) {
            ForEach(Array(steps.enumerated()), id: \.element) { index, s in
                let current = steps.firstIndex(of: step) ?? 0
                HStack(spacing: 6) {
                    ZStack {
                        Circle()
                            .fill(index <= current ? Color.accentColor : Color.secondary.opacity(0.25))
                            .frame(width: 22, height: 22)
                        if index < current {
                            Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(.white)
                        } else {
                            Text("\(index + 1)").font(.caption.bold()).foregroundStyle(index == current ? .white : .secondary)
                        }
                    }
                    Text(s.title)
                        .font(.callout)
                        .fontWeight(index == current ? .semibold : .regular)
                        .foregroundStyle(index == current ? .primary : .secondary)
                }
                if index < steps.count - 1 {
                    Rectangle()
                        .fill(Color.secondary.opacity(0.25))
                        .frame(height: 1)
                        .padding(.horizontal, 8)
                }
            }
        }
    }

    // MARK: - Steps

    @ViewBuilder
    private var stepContent: some View {
        switch step {
        case .welcome: welcomeStep
        case .folder: folderStep
        case .credentials: credentialsStep
        case .authorize: authorizeStep
        case .done: doneStep
        }
    }

    private var welcomeStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 64, height: 64)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Welcome to DriveSync").font(.title.weight(.semibold))
                    Text("Keep a local folder and a Google Drive folder in sync, from the menu bar.")
                        .foregroundStyle(.secondary)
                }
            }
            Text("DriveSync is built on dsync, ScaleNinja's open-source command-line tool for keeping a local folder and a Google Drive folder in sync. It shows you exactly what would change, on either side, and transfers nothing until you confirm. It never deletes anything unless you ask for it with the Delete option.")
                .fixedSize(horizontal: false, vertical: true)

            GroupBox("This wizard will") {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Pick the local folder and the Drive folder to pair it with", systemImage: "1.circle")
                    Label("Take the OAuth client JSON you create in your own Google Cloud project", systemImage: "2.circle")
                    Label("Run dsync init, which opens Google's consent page in your browser", systemImage: "3.circle")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }

            if let dsync = appState.dsync {
                InfoBox(style: .success, text: String(localized: "Using \(appState.dsyncStatusText) at \(dsync.url.path)", comment: "Which copy of the dsync tool will be used. First value is the version, second the path"))
            } else {
                InfoBox(style: .error, text: String(localized: "The dsync tool is missing from this build of DriveSync, so nothing can be synced.",
                                                    comment: "Shown in Settings when the bundled command-line tool is absent"))
            }
            Text("Tokens are stored in a .gd folder inside the synced folder (mode 0600) and are never uploaded. The client secret file is read once by dsync init; you can delete it afterwards.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var folderStep: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Choose the folder to sync").font(.title2.weight(.semibold))

            VStack(alignment: .leading, spacing: 8) {
                Text("Local folder").font(.headline)
                HStack {
                    Text(folderURL?.path ?? "No folder selected")
                        .foregroundStyle(folderURL == nil ? .secondary : .primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                    Button("Choose…") {
                        if let url = NSOpenPanel.chooseFolder(
                            title: String(localized: "Choose a folder to sync", comment: "Open panel title"),
                            message: String(localized: "This folder will mirror a folder in your Google Drive. You can create a new empty folder.", comment: "Open panel message")) {
                            folderURL = url
                            configAtSelection = Self.reusableConfig(at: url, reauthorizing: reauthorizing)
                            if let config = configAtSelection {
                                remoteFolder = config.remoteFolder
                            }
                        }
                    }
                }
                Text("Keep it on a local disk; network shares are not supported by dsync.")
                    .font(.callout).foregroundStyle(.secondary)
            }

            if let config = existingConfig {
                InfoBox(style: .info, text: String(localized: "This folder is already set up with dsync and syncs with \(config.remoteDisplay) (depth \(config.depthDisplay)). It will be added as it is, with no new authorization.", comment: "The chosen folder already has dsync state. First value is the Drive folder, second the depth setting"))
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Google Drive folder").font(.headline)
                    TextField("Path under My Drive", text: $remoteFolder, prompt: Text("/ (the root of My Drive), or a path such as backups/lab", comment: "Placeholder in the Drive folder field"))
                        .textFieldStyle(.roundedBorder)
                    Text("Relative to My Drive and created there if it does not exist. Leave it empty, or enter /, to sync with the root of My Drive.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                DisclosureGroup("Advanced") {
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle("Sync all subfolders (unlimited depth)", isOn: $unlimitedDepth)
                        if !unlimitedDepth {
                            Stepper(value: $depth, in: 1...64) {
                                Text("Depth: \(Plural.levels(depth))", comment: "Folder depth setting. The value is a count of subfolder levels")
                            }
                        }
                    }
                    .padding(.top, 6)
                }
            }
            if let url = folderURL, url.standardizedFileURL.path != reauthorizing?.path,
               appState.folders.contains(where: { $0.path == url.standardizedFileURL.path }) {
                InfoBox(style: .warning, text: String(localized: "This folder is already in DriveSync.", comment: "The chosen folder is already registered"))
            }
        }
    }

    private var credentialsStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Provide your Google OAuth client").font(.title2.weight(.semibold))
            Text("dsync talks to Drive with an OAuth client that you (or your Workspace admin) create in your own Google Cloud project, so no credentials are baked into the app and nobody else shares your API quota. It takes about ten minutes.")
                .fixedSize(horizontal: false, vertical: true)

            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    stepRow(1, "Create a project and enable the Google Drive API.", link: Self.enableAPI, label: "Open the enable-API flow")
                    stepRow(2, "OAuth consent screen: choose External, name the app, add yourself under Test users. Click Publish app so the login does not expire every 7 days.", link: Self.consentScreen, label: "Open Google Auth Platform")
                    stepRow(3, "Credentials → Create credentials → OAuth client ID, type Desktop app, then Download JSON.", link: Self.credentialsPage, label: "Open Credentials")
                }
                .padding(4)
            }
            HStack(spacing: 16) {
                Link(destination: Self.setupGuide) { Label("Setup guide", systemImage: "book") }
                Link(destination: Self.setupWalkthrough) { Label("Step-by-step with screenshots", systemImage: "photo.on.rectangle") }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: "client_secret.json").font(.headline)
                HStack {
                    Text(credentialsURL?.path ?? "Drop the downloaded JSON here or choose it")
                        .foregroundStyle(credentialsURL == nil ? .secondary : .primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(dropTargeted ? Color.accentColor : Color.clear, lineWidth: 2))
                    Button("Choose…") {
                        if let url = NSOpenPanel.chooseFile(
                            title: String(localized: "Choose client_secret.json", comment: "Open panel title. Keep the file name as it is"),
                            message: String(localized: "The OAuth client JSON you downloaded from the Google Cloud Console", comment: "Open panel message"),
                            allowedExtensions: ["json"]) {
                            setCredentials(url)
                        }
                    }
                }
                .dropDestination(for: URL.self) { urls, _ in
                    guard let url = urls.first else { return false }
                    setCredentials(url)
                    return true
                } isTargeted: { dropTargeted = $0 }

                if let check = credentialsCheck {
                    InfoBox(style: check.isValid ? .success : .error, text: check.message)
                }
            }
        }
    }

    private func stepRow(_ n: Int, _ text: String, link: URL, label: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "\(n).circle.fill").foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 3) {
                Text(text).fixedSize(horizontal: false, vertical: true)
                Link(label, destination: link).font(.callout)
            }
        }
    }

    private var authorizeStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Authorize with Google").font(.title2.weight(.semibold))
            if let folderURL {
                let remote = InitSession.normalizedRemoteFolder(remoteFolder)
                let target = remote.isEmpty
                    ? String(localized: "My Drive (root)", comment: "The top level of the user's Google Drive")
                    : "My Drive/\(remote)"
                Text("\(folderURL.path) will be paired with \(target).",
                     comment: "Pairing preview. First value is the local path, second the Drive folder")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Text("DriveSync now runs dsync init and opens Google's sign-in page in your browser: pick the account you added as a test user, click through the \"unverified app\" notice (it is your own client), and allow Drive access. dsync receives the code on a local port and stores the tokens in the folder's .gd directory.")
                .fixedSize(horizontal: false, vertical: true)

            if let folderURL, credentialsCheck?.isValid == true {
                Text((["dsync"] + InitSession.arguments(folder: folderURL, remoteFolder: remoteFolder, depth: unlimitedDepth ? nil : depth, capabilities: appState.capabilities)).map(quoted).joined(separator: " "))
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            }

            switch initSession.phase {
            case .idle:
                Button {
                    startInit()
                } label: {
                    Label("Authorize with Google", systemImage: "person.badge.key")
                }
                .buttonStyle(.borderedProminent)
                .disabled(appState.dsync == nil || folderURL == nil || credentialsCheck?.isValid != true)
            case .starting:
                HStack {
                    ProgressView().controlSize(.small)
                    Text(initSession.statusMessage.isEmpty
                         ? String(localized: "Starting dsync…", comment: "Progress while dsync init launches")
                         : initSession.statusMessage)
                }
            case .waitingForBrowser:
                HStack { ProgressView().controlSize(.small); Text("Waiting for you to finish in the browser (up to 10 minutes)…") }
                if let url = initSession.authURL {
                    HStack {
                        Button("Open the consent page again") { NSWorkspace.shared.open(url) }
                        Button("Copy link") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(url.absoluteString, forType: .string)
                        }
                    }
                }
                Button("Cancel") { initSession.cancel() }
            case .succeeded:
                if let outcome = initSession.outcome {
                    InfoBox(style: .success, text: String(localized: "Authorized. \(outcome.localPath) is now paired with \(outcome.remoteDisplay).", comment: "dsync init succeeded. First value is the local path, second the Drive folder"))
                }
            case .failed:
                InfoBox(style: .error, text: initSession.errorMessage
                        ?? String(localized: "Authorization did not finish.", comment: "dsync init failed without a message"))
                if let hint = authorizationHint {
                    Text(hint).font(.callout).foregroundStyle(.secondary)
                }
                Button("Try Again") { startInit() }
            }

            if let registrationError {
                InfoBox(style: .error, text: registrationError)
            }
            if !initSession.log.isEmpty {
                DisclosureGroup("dsync output") {
                    LogView(lines: initSession.log)
                        .frame(height: 140)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }
            }
        }
    }

    private var doneStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 36)).foregroundStyle(.green)
                Text("Folder added").font(.title2.weight(.semibold))
            }
            if let folder = addedFolder {
                InfoBox(style: .info, text: String(localized: "\(folder.path) is paired with \(folder.remoteDisplay).", comment: "Folder pairing summary. First value is the local path, second the Drive folder"))
                setupCheckResult(for: folder)
                Text("Use the menu bar item to pull, push or compare at any time. Every run shows the plan first; nothing is transferred until you confirm.")
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button {
                        WindowRouter.shared.showSync(folder, mode: .pull)
                        WindowRouter.shared.dismiss(id: WindowID.onboarding)
                    } label: {
                        Label("Pull from Drive now", systemImage: "icloud.and.arrow.down")
                    }
                    Button {
                        WindowRouter.shared.showSync(folder, mode: .push)
                        WindowRouter.shared.dismiss(id: WindowID.onboarding)
                    } label: {
                        Label("Push to Drive now", systemImage: "icloud.and.arrow.up")
                    }
                }
            }
        }
    }

    /// What to try after `dsync init` failed, chosen from dsync's error code where possible.
    private var authorizationHint: String? {
        if initSession.errorMessage?.contains("did not return a refresh token") == true {
            return String(localized: "Google issues the refresh token only once per client. Remove the app at myaccount.google.com/permissions, then try again.",
                          comment: "Hint when Google withheld the refresh token")
        }
        switch initSession.errorCode {
        case .authFailed, .authExpired:
            return String(localized: "Check that the account you chose is listed as a test user on the consent screen, and that the Google Drive API is enabled in the project.",
                          comment: "Hint after Google refused the authorization")
        case .api:
            return String(localized: "Google Drive could not be reached. Check your connection and try again.",
                          comment: "Hint after a network failure during authorization")
        case .pathInvalid:
            return String(localized: "Choose a folder on a local disk that DriveSync is allowed to use.",
                          comment: "Hint when the chosen folder cannot be used")
        default:
            return nil
        }
    }

    private func runCheck(for folder: SyncFolder) {
        guard let dsync = appState.dsync?.url else { return }
        Task { await setupCheck.run(folder: folder, dsync: dsync, capabilities: appState.capabilities) }
    }

    /// What the check proved, in one sentence.
    private func checkedMessage(_ report: SetupCheck.Report) -> String {
        guard report.contactedDrive else {
            return String(localized: "Checked: dsync can read this folder. Update dsync to also verify the connection to Google Drive.",
                          comment: "Setup check passed but the installed dsync is too old to contact Drive")
        }
        if let email = report.account?.email {
            return String(localized: "Checked: dsync reached \(report.remoteDisplay) as \(email).",
                          comment: "Setup check passed. First value is the Drive folder, second the account email")
        }
        return String(localized: "Checked: dsync reached \(report.remoteDisplay).",
                      comment: "Setup check passed without an account email")
    }

    /// Result of the post-setup check: dsync can read the folder and the stored credentials
    /// still work against Google.
    @ViewBuilder
    private func setupCheckResult(for folder: SyncFolder) -> some View {
        if setupCheck.isRunning {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Checking the folder and the connection to Google Drive…")
            }
            .font(.callout)
        } else {
            switch setupCheck.outcome {
            case .ok(let report):
                InfoBox(style: .success, text: checkedMessage(report))
            case .failed(let message, _):
                VStack(alignment: .leading, spacing: 8) {
                    InfoBox(style: .warning, text: String(localized: "The folder was added, but the check did not pass: \(message)",
                                                          comment: "Setup check failed; the value is the error message"))
                    Button {
                        runCheck(for: folder)
                    } label: {
                        Label("Check Again", systemImage: "arrow.clockwise")
                    }
                }
            case nil:
                EmptyView()
            }
        }
    }

    // MARK: - Navigation

    private var navigation: some View {
        HStack {
            if step != .welcome, step != .done {
                Button("Back") { goBack() }
                    .disabled(initSession.isRunning)
            }
            Spacer()
            if step != .done {
                Button("Cancel") {
                    initSession.cancel()
                    WindowRouter.shared.dismiss(id: WindowID.onboarding)
                }
                .keyboardShortcut(.cancelAction)
            }
            Button(step == .done ? "Finish" : "Continue") { goForward() }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!canContinue)
        }
    }

    private var canContinue: Bool {
        switch step {
        case .welcome: return true
        case .folder: return folderURL != nil
        case .credentials: return credentialsCheck?.isValid == true
        case .authorize: return initSession.phase == .succeeded
        case .done: return true
        }
    }

    private func goForward() {
        if step == .done {
            WindowRouter.shared.dismiss(id: WindowID.onboarding)
            return
        }
        guard let next = Step.next(after: step, in: steps) else { return }
        if next == .done {
            guard let url = folderURL else { return }
            // Only register a folder dsync has actually set up, so an interrupted wizard can
            // never leave an unusable entry behind.
            guard WorkspaceConfig.exists(at: url) else {
                registrationError = "DriveSync could not find the .gd folder that dsync init creates in \(url.lastPathComponent). Run the authorization step again."
                return
            }
            let folder = appState.addFolder(at: url)
            addedFolder = folder
            runCheck(for: folder)
        }
        step = next
    }

    private func goBack() {
        guard let previous = Step.previous(before: step, in: steps) else { return }
        step = previous
    }

    /// Fresh state each time the window is shown (a closed Window scene keeps its view state).
    private func reset() {
        initSession.cancel()
        step = .welcome
        folderURL = nil
        configAtSelection = nil
        remoteFolder = ""
        unlimitedDepth = true
        depth = 1
        credentialsURL = nil
        credentialsCheck = nil
        initSession = InitSession()
        addedFolder = nil
        registrationError = nil
        setupCheck = SetupCheck()

        if let folder = reauthorizing {
            step = .folder
            folderURL = folder.url
            if let config = folder.config {
                remoteFolder = config.remoteFolder
                unlimitedDepth = config.depth < 0
                if config.depth >= 0 { depth = config.depth }
            }
        }
    }

    private func setCredentials(_ url: URL) {
        credentialsURL = url
        credentialsCheck = CredentialsCheck.check(url)
    }

    private func startInit() {
        guard let dsync = appState.dsync?.url, let folderURL, let credentialsURL else { return }
        registrationError = nil
        initSession.start(dsync: dsync, folder: folderURL, remoteFolder: remoteFolder,
                          depth: unlimitedDepth ? nil : depth, credentials: credentialsURL,
                          capabilities: appState.capabilities)
    }

    private func quoted(_ arg: String) -> String {
        arg.contains(" ") ? "\"\(arg)\"" : arg
    }
}
