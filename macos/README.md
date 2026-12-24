# DriveSync for macOS

DriveSync is a menu bar app by ScaleNinja Software LLP that keeps local folders in sync with
Google Drive. Download it from <https://scaleninja.com/drivesync/>. It is built on
[`dsync`](https://github.com/scaleninja/drivesync), ScaleNinja's command-line tool, a small, fast
utility that keeps a local folder and a Google Drive folder in sync. Both are open source under the
MIT License. Every action shows dsync's plan first, and nothing is transferred or deleted until you
confirm.

- **Onboarding wizard**: pick a local folder and a Drive folder, hand over the OAuth client JSON
  from your own Google Cloud project, and the app runs `dsync init` for you (Google's consent page
  opens in the browser).
- **Pull / Push / Compare windows**: the plan dsync prints is parsed into a table (additions,
  updates, deletions, conflicts, skips, errors) with per-file status as the transfer runs.
- **Options with explanations**: Compare, Re-index Drive, Trash missing and Force each have an
  ⓘ button that says what the option does and names the dsync flag behind it. Deletions are red,
  off by default, and ask once more before they are applied.
- **Localized** into English, German, Spanish, French, Italian, Japanese, Korean, Brazilian
  Portuguese, Romanian, Simplified Chinese and Swedish.
- **Finder icons and a right-click menu** in the plan table: real file-type icons, plus Show in
  Finder, Open on Google Drive and Copy Path. The Drive link is exact, read from the file ids in
  dsync's own `.gd/cache.db` index.
- **Live byte progress** during transfers: a progress bar with bytes moved against the plan's
  total, and a per-file percentage in the table.
- **Google account and storage**: `dsync status --check` names the signed-in account and reports
  how full the Drive is. The app never reads the stored tokens or the OAuth client secret itself.
- **Failures you can act on**: dsync's stable error codes become a title, an explanation and the
  right button, for example Set Up Again after an expired sign-in or Check With Force when
  conflicts blocked the run.
- **Per-file failures explained**: when Google refuses an item, the row shows what Google said
  rather than the word "failed", with the machine reason kept for support. Reasons are grouped
  above the table, copyable per row or as a report, and the last run's failures stay in Settings
  after the window is closed.
- **About panel** from the menu, linking to <https://scaleninja.com/drivesync/>.
- **Setup check**: after the wizard, and on demand from Settings, DriveSync runs
  `dsync status --check`, which reads the workspace, refreshes the token, confirms the Drive
  folder still exists and names the account. A folder that cannot reach Drive says so at once
  instead of at the first sync.
- **dsync discovery**: the shipping app is sandboxed, so it always runs the copy bundled inside
  it at `Contents/Helpers/dsync`; Settings names that version and its path. Only an unsandboxed
  development build looks elsewhere (a custom path, then Homebrew, then the bundled copy).

Requires macOS 14 (Sonoma) or later.

## Build

Open `DriveSync.xcodeproj` in Xcode 26 or later. The project file is checked in and is the
single source of truth; there is no generator or Makefile. Signing is automatic with the
ScaleNinja team; to run your own build, choose your team and a bundle identifier of your own under
Signing & Capabilities, or use the ad-hoc flags below.

- **Run**: select the DriveSync scheme and press ⌘R. The app has no Dock icon; look for the
  sync glyph in the menu bar.
- **Test**: ⌘U runs the parser tests and the session tests, which drive the process plumbing
  with a fake dsync shell script (real dsync needs OAuth).
- **Ship**: `Tools/make-dmg.sh` makes the notarised DMG; see [Releasing](#releasing-the-dmg).

From a terminal:

```bash
xcodebuild -project DriveSync.xcodeproj -scheme DriveSync -configuration Release build
xcodebuild -project DriveSync.xcodeproj -scheme DriveSync -destination 'platform=macOS' test
```

Add `CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM=` for an ad-hoc signed build
without a developer account, or where the keychain cannot be unlocked (CI, SSH) and team signing
fails with `errSecInternalComponent`.

For a scripted smoke test, launch the executable directly with a trace file; key events (launch,
window opened, dsync command started) are appended to it as well as to the unified log:

```bash
DRIVESYNC_TRACE=/tmp/drivesync.log /path/to/DriveSync.app/Contents/MacOS/DriveSync
```

The app icon is the Icon Composer document `AppIcon.icon`; Xcode compiles it into `Assets.car`
and `AppIcon.icns`. The menu bar glyph is the same mark rendered as a template image.

`bin/dsync` (0.8.0) is the copy bundled into the app at `Contents/Helpers/dsync`, universal for
arm64 and x86_64. This one was built from the `v0.8.0` tag (`make macos-arm64 macos-x86_64` in the
dsync repository, then `lipo`). Published releases are one binary per architecture, so replacing it
with a later one means merging the two assets, and then refreshing the licence notices, which name
the version they were generated for:

```bash
curl -fL -o /tmp/dsync-arm64  https://github.com/scaleninja/drivesync/releases/latest/download/dsync-macos-arm64
curl -fL -o /tmp/dsync-x86_64 https://github.com/scaleninja/drivesync/releases/latest/download/dsync-macos-x86_64
lipo -create /tmp/dsync-arm64 /tmp/dsync-x86_64 -output bin/dsync && chmod 755 bin/dsync
Tools/update-notices.sh
```

## How it drives dsync

dsync runs as a child process with stdin, stdout and stderr piped and the sync folder as the
working directory. With dsync 0.5.0 or newer every command gets `--json`, so stdout carries one
JSON event per line and stderr stays empty. The contract is documented in dsync's own README
under "Machine-readable output".

| App action | Command |
|---|---|
| Pull / Push (check) | `dsync --json pull\|push [--delete] [--force] [--fast\|--verify] [--refresh] -j N` |
| Compare | `dsync --json diff [--fast\|--verify] [--refresh] -j N` |
| Onboarding | `dsync --json init <folder> --remote-folder <path> [--depth N] --no-browser` |
| Setup check, account | `dsync --json status --check` (the account arrives as its own event) |

`DsyncEvent.swift` decodes the events: `plan` rows build the table, `summary` fills the chips and
the byte total, `prompt` moves the window to the confirmation step, `progress` drives the bars, and
`result` marks each row done or failed. `done` is the terminal event and carries the verdict, so
the app reads `failures`, `declined` and `dry_run` from it rather than guessing from the exit
status; `error` carries a stable code when a run stopped before that. Unknown events and unknown
codes are kept rather than rejected, so a newer dsync cannot break the app. Confirming writes `y`
to dsync's stdin; cancelling writes `n`, and a comparison never has its stdin left open.

The Details column is written by the app rather than copied from dsync: `plan.reason` says why a
row is what it is (`local_newer`, `native_doc_not_overwritten`, `case_collision`, …), `side` says
where a deletion goes, and `size` is formatted for the user's locale. `PlanReason` turns each
value into a phrase, shared with the comparison view so both word the same situation identically.
A reason this version does not know, or a dsync too old to send one, falls back to dsync's
English `note`; when an item fails, Google's own explanation replaces that text.

The OAuth client reaches `dsync init` through `GOOGLE_CLIENT_ID` and `GOOGLE_CLIENT_SECRET` in
the environment, never as a file path or a command-line argument, and `--no-browser` means dsync
does not try to launch a browser from inside the sandbox: the app opens the consent URL from the
`auth_url` event itself.

**Older dsync.** `DsyncCapabilities` gates every 0.5.0 feature on the version dsync reports. A
Homebrew install that is still on 0.4.x falls back to the original text parser in
`DsyncOutput.swift`, loses byte progress and error codes, and the setup check then only proves
that the folder is readable. Both paths have their own tests.

Registered folders are stored in the app's preferences (path, security-scoped bookmark and the
last known account); the remote folder, depth and Drive id are read from the folder's own
`.gd/config.json`. Tokens never leave `.gd/`.

## The menu bar item and the windows

The status item, its menu and the app's windows are AppKit; only their contents are SwiftUI.
`MenuBarExtra` cannot render a menu item with mixed typography, and each folder is shown as its
name beside a dimmed path, then the account with its Drive folder, then when it last ran, with
every action in a submenu. Hosting the windows in `NSWindow` follows from that: an accessory app
has no window at launch to take SwiftUI's `openWindow` action from, and it also gives the control
this app wants — floating above other applications, one window per folder and direction, and a
remembered frame.

`StatusItemTests` builds the menu and asserts its structure and typography, since there is no way
to click it from a test.

## Localization

The UI ships in eleven languages. All user-facing strings live in
`DriveSync/Localizable.xcstrings`; English is the source language and the keys are the English
text. Swift code uses `Text("…", comment: "…")` in SwiftUI and `String(localized:comment:)`
elsewhere, and `SWIFT_EMIT_LOC_STRINGS` is on, so Xcode keeps the catalog in sync with the code.

Counted nouns go through `Plural` in `DriveSync/Support/Formatting.swift` rather than string
concatenation, so each language gets its own plural rules: one form for Japanese, Korean and
Chinese, two for German and Swedish, three for Romanian (20 takes "de"). Sentences that carry
more than one value use positional placeholders (`%1$@`, `%2$@`) so translations may reorder them.

After changing any user-visible string, build once and run `python3 Tools/update-catalog.py`. It
lists keys the code has but the catalog lacks, keys no code uses any more, and any translation
whose placeholder count no longer matches the English.

Two checks keep this honest, and both belong in any pass over user-facing text:

```bash
python3 Tools/check-strings.py     # finds text that reaches the user without String(localized:)
python3 Tools/update-catalog.py    # finds keys the code has and the catalog lacks, and vice versa
```

The first exists because the second cannot see the problem it catches: a plain Swift literal
assigned to something the user reads is invisible to the compiler's extractor, so it never
reaches the catalog and no test notices. That regression has already happened once here.

`DriveSyncTests/LocalizationTests.swift` reads the compiled `.strings` and `.stringsdict` out of
the built app and fails if a language is missing a key, leaves one empty, uses the wrong plural
categories, or drops a placeholder. Product names are deliberately not translated: DriveSync,
dsync, ScaleNinja, Google Drive and the "My Drive" path prefix that dsync itself prints.

## Layout

```
DriveSync.xcodeproj          the project (checked in)
AppIcon.icon/                Icon Composer app icon
bin/dsync                    bundled CLI -> Contents/Helpers/dsync
DriveSync/App                AppKit entry point, status item and its menu, window routing,
                             About panel, AppInfo
DriveSync/Models             SyncFolder, SyncMode/Options, plan models
DriveSync/Services           DsyncEvent (JSON mode), DsyncOutput (text fallback), DsyncProcess,
                             FailureInfo (reads Google's error out of a failed result),
                             DsyncCapabilities, SyncSession, InitSession, SetupCheck, locator,
                             FolderAccess (sandbox), DriveCache (reader for dsync's .gd/cache.db)
DriveSync/Store              AppState (persistence)
DriveSync/Views              sync window, onboarding wizard, settings, ⓘ popovers
DriveSync/Localizable.xcstrings  all UI strings in eleven languages
DriveSync/THIRD-PARTY-NOTICES.md  licences of the crates linked into the bundled dsync
Tools/update-catalog.py      reports strings missing from the catalog after a build
Tools/check-strings.py       finds user-facing text that was never localized
Tools/update-notices.sh      refreshes THIRD-PARTY-NOTICES.md from the dsync repository
Tools/make-dmg.sh            builds, notarises and packages the direct-download DMG
DriveSyncTests               parser, session (fake dsync), bundled-dsync, and localization tests
Distribution/                entitlements the bundled dsync is signed with
LICENSE.md                   MIT License, for the app and for dsync
```

## Releasing the DMG

Raise `CURRENT_PROJECT_VERSION` (and `MARKETING_VERSION` for a new version) in the project first.
`Tools/make-dmg.sh` then makes the drag-to-install DMG the website offers. It archives
a Release build signed with the team's Developer ID Application certificate, notarises and staples
the app, lays out the DMG, then signs, notarises and staples that too, checking each step.

```bash
xcrun notarytool store-credentials scaleninja-notary --apple-id <id> --team-id <team>   # once
Tools/make-dmg.sh                          # DriveSync-<version>-<build>.dmg in this folder
Tools/make-dmg.sh path/to/DriveSync.app    # package an app that is already notarised
Tools/make-dmg.sh --dev                    # ad-hoc signed, not notarised: to look at the layout
```

`--help` lists the options: the certificate, the notarytool profile, the logos and the output file.
The app has no updater of its own: a new version is a new DMG.

## The sandbox

The app runs in the App Sandbox, with a universal bundled helper and a privacy manifest. What that
means in practice:

- The app is sandboxed (`DriveSync/DriveSync.entitlements`): network client (the Drive API),
  network server (the loopback port `dsync init` listens on for Google's redirect), user-selected
  read/write, and app-scoped bookmarks.
- Folders are reachable across launches through security-scoped bookmarks stored with each
  folder (`FolderAccess`). Access is started at launch and held for the session, so config reads,
  the account lookup and dsync child processes all work. A folder with no usable bookmark shows a
  "Grant Access…" button in Settings, the menu and the sync window.
- `Contents/Helpers/dsync` is signed by the "Sign bundled dsync and emit its dSYM" build phase
  with exactly `com.apple.security.app-sandbox` and `com.apple.security.inherit`, so it runs
  inside the app's sandbox and inherits its file and network access. The phase fails the build if
  those entitlements do not end up on the helper.
- The same phase writes `dsync.dSYM` into `$(DWARF_DSYM_FOLDER_PATH)`, so an archive carries a
  dSYM for the helper beside the app's own. If `bin/dsync.dSYM` exists it is used, which is
  what you want once a dsync release ships one: crash reports for the helper then symbolicate.
  Otherwise the phase runs `dsymutil` on the signed copy, which records the UUIDs and nothing
  else, since dsync is built with `strip = true` and carries no DWARF. Either way the build fails
  if the dSYM's UUIDs do not match the binary that ships, which is what catches a stale
  `bin/dsync.dSYM` left behind by an older helper.
- In a sandboxed build dsync is always the bundled copy; the Homebrew and custom-path lookup is
  skipped, since a sandboxed app may only execute code inside its own bundle.
- The bundled helper is universal (arm64 + x86_64). A test reads its Mach-O header and fails if a slice is missing.
- The OAuth client is passed to `dsync init` in its environment (`GOOGLE_CLIENT_ID`,
  `GOOGLE_CLIENT_SECRET`) rather than as `--credentials <path>`, so the secret never appears in
  the command line and the child never opens the file. The app opens the consent URL itself with
  `NSWorkspace`, so dsync does not need to spawn `/usr/bin/open`.
- `PrivacyInfo.xcprivacy` declares no tracking and no collected data, with the required reason
  for reading and writing user defaults.

**Checks that already pass**

- `codesign -d --entitlements :- DriveSync.app` shows the five sandbox entitlements
  (`get-task-allow` appears only in development builds, never in a distribution archive).
- `codesign -d --entitlements :- DriveSync.app/Contents/Helpers/dsync` shows sandbox + inherit.
- `codesign --verify --deep --strict DriveSync.app` passes.
- The test suite runs in the sandboxed app as its test host, and its bundled-dsync tests execute
  the real helper, including a `dsync status` against a bookmarked folder.

## dsync integration notes

dsync 0.5.0 introduced the machine-readable surface this app is built on, and two rounds of review
closed the gaps the integration hit: phases announce the remote-listing step, `status --check`
reports the token after refreshing it, `done` is a terminal event carrying `dry_run` and
`declined`, deletions carry their `side`, warnings carry a path, and a 401 or a grant-level 403
maps to `auth_failed`. dsync 0.6.0 added `plan.reason`, which gives every row a stable identifier
so the interface can be written in the user's language instead of echoing English prose; the app
reads it when it is there and falls back to dsync's English `note` when it is not, so no version
gate is needed for it.

What the GUI would still use, none of it blocking:

1. **Stable keys in `diff_summary.counts`.** The per-item `diff` events use `local_only`; the
   summary counts are keyed by the English label "local only". The app counts rows itself, so
   this is consistency rather than need.
2. **A plan identity.** A hash of the planned actions in `summary`, and a way to refuse an apply
   whose plan no longer matches, would make a two-phase "plan now, apply later" flow safe. That
   is what scheduled background checks will want.
3. **Cancellation.** The app sends SIGTERM to stop a transfer. dsync installs no handler, so the
   guarantee that a re-run is clean rests on the resumable-upload design rather than on an
   explicit "cancelled" event and a clean shutdown.
4. **A terminal event for every command.** `done` closes a push or pull, but `diff` ends with
   `diff_summary`, `status` with `account`, and `update-cache` with `cache`. A reader has to know
   which event ends which command; one terminal shape would be simpler.
5. **`acknowledgeAbuse` for blocked downloads.** Google refuses files it has flagged as malware
   or spam unless the request carries `acknowledgeAbuse=true`, which the owner is entitled to
   set. A `--acknowledge-abuse` flag, off by default, would let those files be pulled; the app
   would offer it as a per-run option. Today the window can only explain why they failed.

## License and attribution

DriveSync and dsync, the command-line tool bundled at `Contents/Helpers/dsync`, are open-source
projects by ScaleNinja under the MIT License. See `LICENSE.md`; dsync's notice is also inside the
app (About DriveSync → Acknowledgements).

dsync statically links 167 Rust crates, so the app distributes those too, under MIT, Apache-2.0,
ISC, BSD, Unicode-3.0 and CDLA-Permissive terms — all of which ask for their notice to travel with
the binary, and none of which are copyleft. `DriveSync/THIRD-PARTY-NOTICES.md` carries them and
ships as a bundle resource at `Contents/Resources/THIRD-PARTY-NOTICES.md`, which is what
"accompanies the distribution" means for an app the user downloads from the store. It is
deliberately not surfaced in the interface: the canonical copy, with its history, lives in the
dsync repository, and the copy here exists to travel with the binary.

Regenerate it with `Tools/update-notices.sh` whenever `bin/dsync` is replaced with a different
dsync version — it calls the generator in the dsync repository for the two macOS architectures the
helper is built for. Since no code reads the file, `BundledNoticesTests` is what keeps it present
and current: it fails if the resource is missing, was generated for the wrong platforms, or names
a different dsync version than the helper that ships beside it.
