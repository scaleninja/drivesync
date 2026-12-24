// SPDX-License-Identifier: MIT
// Copyright (c) 2026 ScaleNinja
// DriveSync (dsync) — https://github.com/scaleninja/drivesync

mod auth;
mod cache;
mod config;
mod drive;
mod output;
mod progress;
mod sync;

#[cfg(test)]
mod regression_tests;

use anyhow::{Context, Result};
use cache::Cache;
use clap::{Parser, Subcommand};
use config::{load_json, save_json, Config, Credentials, Workspace, GD_DIR};
use drive::Drive;
use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

#[derive(Parser)]
#[command(
    name = "dsync",
    version,
    about = "DriveSync: push, pull and diff a local directory against Google Drive",
    long_about = None,
    after_help = "Home:   https://scaleninja.com/drivesync/\nSource: https://github.com/scaleninja/drivesync (MIT)"
)]
struct Cli {
    /// Machine-readable output: one JSON event per line on stdout, nothing on stderr
    #[arg(long, global = true)]
    json: bool,
    #[command(subcommand)]
    cmd: Cmd,
}

#[derive(clap::Args, Clone)]
struct SyncOpts {
    /// Relative path to operate on (default: current directory)
    #[arg(default_value = ".")]
    path: String,
    /// Overwrite even when the destination copy is newer or content differs at equal mtime
    #[arg(long)]
    force: bool,
    /// Apply changes without asking for confirmation (refused if there are conflicts)
    #[arg(long, short = 'y')]
    no_prompt: bool,
    /// Number of parallel transfer streams
    #[arg(long, short = 'j', default_value_t = 8, value_parser = clap::value_parser!(u16).range(1..=64))]
    threads: u16,
    /// Ignore the cache and re-list the whole remote tree
    #[arg(long)]
    refresh: bool,
    /// Trust equal size and mtime instead of verifying MD5 (rsync-style quick check)
    #[arg(long, conflicts_with = "verify")]
    fast: bool,
    /// Re-read every file that needs hashing instead of trusting the local hash cache
    #[arg(long)]
    verify: bool,
    /// After the transfers, remove from the destination whatever no longer exists on the source
    /// (push: moved to the Drive trash; pull: moved to the Trash on macOS, deleted on Linux).
    /// Listed in the plan first; skipped entirely if any transfer failed
    #[arg(long)]
    delete: bool,
    /// Print the plan and exit without asking or changing anything (exit status 1 if anything
    /// would change)
    #[arg(long)]
    dry_run: bool,
    /// When the plan has conflicts, transfer everything else: with --no-prompt instead of
    /// refusing, interactively with the usual prompt instead of a "no" default
    #[arg(long)]
    skip_conflicts: bool,
}

#[derive(Subcommand)]
enum Cmd {
    /// Initialize DIR as a sync root and authorize with Google Drive
    Init {
        /// Directory to initialize (default: current directory)
        #[arg(default_value = ".")]
        dir: String,
        /// Remote folder path under "My Drive" (created if missing; default: My Drive root)
        #[arg(long, default_value = "")]
        remote_folder: String,
        /// Traversal depth from the sync root (-1 = unlimited)
        #[arg(long, default_value_t = -1, allow_hyphen_values = true)]
        depth: i32,
        /// OAuth client id (or env GOOGLE_CLIENT_ID)
        #[arg(long, env = "GOOGLE_CLIENT_ID")]
        client_id: Option<String>,
        /// OAuth client secret (or env GOOGLE_CLIENT_SECRET)
        #[arg(long, env = "GOOGLE_CLIENT_SECRET", hide_env_values = true)]
        client_secret: Option<String>,
        /// Path to a client_secret.json downloaded from Google Cloud Console
        #[arg(long, conflicts_with_all = ["client_id", "client_secret"])]
        credentials: Option<String>,
        /// Print the authorization URL instead of opening a browser
        #[arg(long)]
        no_browser: bool,
    },
    /// Upload local changes to Google Drive
    Push(SyncOpts),
    /// Download remote changes from Google Drive
    Pull(SyncOpts),
    /// Show the workspace configuration and cache state
    Status {
        /// Also contact Drive: verify the credentials and remote folder, print the account
        #[arg(long)]
        check: bool,
    },
    /// List files that differ between local and remote (exit status 1 if any do)
    Diff {
        /// Relative path to compare (default: current directory)
        #[arg(default_value = ".")]
        path: String,
        /// Ignore the cache and re-list the whole remote tree
        #[arg(long)]
        refresh: bool,
        /// Trust equal size and mtime instead of verifying MD5 (rsync-style quick check)
        #[arg(long, conflicts_with = "verify")]
        fast: bool,
        /// Re-read every file that needs hashing instead of trusting the local hash cache
        #[arg(long)]
        verify: bool,
        /// Number of threads used for hashing
        #[arg(long, short = 'j', default_value_t = 8, value_parser = clap::value_parser!(u16).range(1..=64))]
        threads: u16,
    },
    /// Refresh the local index of remote files (incrementally, or fully with --refresh)
    UpdateCache {
        /// Ignore the cache and re-list the whole remote tree
        #[arg(long)]
        refresh: bool,
    },
    /// Print the CLI version
    Version,
}

fn main() {
    // Every command returns before the process exits, so locks and the cache close cleanly.
    // Exit status: 0 success, 1 `diff` found differences, 2 an error or a failed transfer.
    let cli = match Cli::try_parse() {
        Ok(cli) => cli,
        Err(e) => {
            use clap::error::ErrorKind::{DisplayHelp, DisplayVersion};
            // Sniffed from the raw arguments (which may not be UTF-8) up to the `--` terminator.
            // `--help` and `--version` stay plain text: they are for people.
            let json_requested = std::env::args_os()
                .skip(1)
                .take_while(|a| a.as_os_str() != "--")
                .any(|a| a.as_os_str() == "--json");
            if json_requested && !matches!(e.kind(), DisplayHelp | DisplayVersion) {
                output::set_json_mode(true);
                let message = e.to_string();
                let message = message
                    .trim_start_matches("error: ")
                    .lines()
                    .next()
                    .unwrap_or_default()
                    .to_string();
                output::fatal(&output::coded(output::ErrorCode::Usage, message));
                std::process::exit(2);
            }
            e.exit()
        }
    };
    output::set_json_mode(cli.json);
    let code = match run(cli.cmd) {
        Ok(code) => code,
        Err(e) => {
            output::fatal(&e);
            2
        }
    };
    std::process::exit(code);
}

/// Runs a command and returns the process exit code (`diff` and `--dry-run` use 1 to mean
/// "differences found" / "changes would be made").
fn run(cmd: Cmd) -> Result<i32> {
    match cmd {
        Cmd::Init {
            dir,
            remote_folder,
            depth,
            client_id,
            client_secret,
            credentials,
            no_browser,
        } => init(
            &dir,
            &remote_folder,
            depth,
            client_id,
            client_secret,
            credentials,
            no_browser,
        )
        .map(|()| 0),
        Cmd::Push(o) => push(&o),
        Cmd::Pull(o) => pull(&o),
        Cmd::Status { check } => status(check).map(|()| 0),
        Cmd::UpdateCache { refresh } => update_cache(refresh).map(|()| 0),
        Cmd::Diff {
            path,
            refresh,
            fast,
            verify,
            threads,
        } => diff(&path, refresh, fast, verify, threads.into()),
        Cmd::Version => {
            output::out(
                serde_json::json!({ "event": "version", "version": env!("CARGO_PKG_VERSION") }),
                || {
                    format!(
                        "dsync {} (https://scaleninja.com/drivesync/)",
                        env!("CARGO_PKG_VERSION")
                    )
                },
            );
            Ok(0)
        }
    }
}

fn http() -> reqwest::blocking::Client {
    // The default timeout bounds each metadata request and, for downloads, each read of the body,
    // so a stalled connection fails and is retried instead of hanging forever. Requests that carry
    // a large body set their own budget (see `drive::transfer_timeout`).
    reqwest::blocking::Client::builder()
        .connect_timeout(std::time::Duration::from_secs(30))
        .tcp_keepalive(std::time::Duration::from_secs(60))
        .timeout(std::time::Duration::from_secs(120))
        .build()
        .expect("http client")
}

fn init(
    dir: &str,
    remote_folder: &str,
    depth: i32,
    client_id: Option<String>,
    client_secret: Option<String>,
    credentials: Option<String>,
    no_browser: bool,
) -> Result<()> {
    use output::ErrorCode::Usage;
    // A client bundled at build time is used only as a whole, never mixed with a partial override.
    let bundled = match (
        option_env!("DSYNC_CLIENT_ID"),
        option_env!("DSYNC_CLIENT_SECRET"),
    ) {
        (Some(id), Some(secret)) => Some((id.to_string(), secret.to_string())),
        _ => None,
    };
    let (client_id, client_secret) = match (credentials, client_id, client_secret) {
        (Some(file), _, _) => {
            let v: serde_json::Value = load_json(Path::new(&file))?;
            if v.get("installed").is_none() && v.get("web").is_some() {
                // A "Web application" client only accepts pre-registered redirect URIs, and the
                // loopback port here is chosen at run time, so Google would reject the redirect.
                fail!(Usage, "{file} is a 'Web application' OAuth client; create one of type 'Desktop app' instead");
            }
            let app = v.get("installed").context("client_secret.json has no 'installed' section")?;
            let get = |k: &str| app.get(k).and_then(|x| x.as_str()).map(String::from).with_context(|| format!("client_secret.json missing {k}"));
            (get("client_id")?, get("client_secret")?)
        }
        (None, Some(id), Some(secret)) => (id, secret),
        (None, None, None) => match bundled {
            Some(pair) => pair,
            None => fail!(Usage, "missing --client-id/--client-secret (or GOOGLE_CLIENT_ID/GOOGLE_CLIENT_SECRET, or --credentials client_secret.json)"),
        },
        _ => fail!(Usage, "--client-id and --client-secret must be given together"),
    };
    if depth != -1 && depth < 1 {
        fail!(
            Usage,
            "--depth must be -1 (unlimited) or a positive number of levels"
        );
    }
    let root = sync::absolutize(dir)?;
    let mut config = Config {
        client_id,
        client_secret,
        remote_folder: remote_folder.trim_matches('/').to_string(),
        remote_folder_id: String::new(),
        depth,
    };

    // Nothing on disk changes until Google has accepted the authorization.
    let http = http();
    let creds = auth::Auth::login(&http, &config, no_browser)?;
    if std::fs::symlink_metadata(root.join(GD_DIR)).is_ok_and(|m| m.file_type().is_symlink()) {
        fail!(
            output::ErrorCode::PathInvalid,
            "{} is a symlink; dsync state must be a real directory",
            root.join(GD_DIR).display()
        );
    }
    std::fs::create_dir_all(root.join(GD_DIR))?;
    let ws = Workspace {
        root: root.clone(),
        config: config.clone(),
    };
    let mut lock = lock(&ws)?;
    let _guard = lock.write()?;
    for stale in ["cache.db", "cache.db-wal", "cache.db-shm"] {
        let _ = std::fs::remove_file(ws.gd(stale)); // a re-init may point at another folder
    }
    let creds_path = ws.gd("credentials.json");
    let drive = Drive::new(
        http.clone(),
        auth::Auth::new(http, config.clone(), creds.clone(), creds_path.clone()),
    );
    let root_id = drive.file_id("root")?; // real id, so Changes-feed parent ids can be matched
    config.remote_folder_id = drive
        .resolve_folder(&root_id, &config.remote_folder, true)?
        .context("resolving remote folder")?;
    save_json(&creds_path, &creds)?;
    save_json(&ws.gd("config.json"), &config)?;
    if !root.join(config::IGNORE_FILE).exists() {
        std::fs::write(
            root.join(config::IGNORE_FILE),
            "# gitignore-style patterns for files dsync should not sync\n.DS_Store\n._*\nThumbs.db\ndesktop.ini\n",
        )?;
    }
    output::out(
        serde_json::json!({
            "event": "initialized",
            "root": root.to_string_lossy(),
            "remote_folder": config.remote_folder,
            "remote_folder_id": config.remote_folder_id,
        }),
        || {
            format!(
                "Initialized {} <-> My Drive/{} (id {})",
                root.display(),
                config.remote_folder,
                config.remote_folder_id
            )
        },
    );
    Ok(())
}

fn open(ws: &mut Workspace) -> Result<Drive> {
    let creds_path = ws.gd("credentials.json");
    let creds: Credentials = load_json(&creds_path).map_err(|e| {
        output::coded(
            output::ErrorCode::NoCredentials,
            format!("no credentials ({e:#}); run `dsync init`"),
        )
    })?;
    let http = http();
    let mut drive = Drive::new(
        http.clone(),
        auth::Auth::new(http, ws.config.clone(), creds, creds_path),
    );
    if output::json_mode() {
        drive = drive.with_progress(std::sync::Arc::new(|path, bytes, total| {
            output::emit(serde_json::json!({
                "event": "progress",
                "path": path,
                "bytes": bytes,
                "total": total,
            }));
        }));
    }
    if ws.config.remote_folder_id == "root" {
        // Older workspaces stored the alias; the Changes feed reports real parent ids.
        ws.config.remote_folder_id = drive.file_id("root")?;
        save_json(&ws.gd("config.json"), &ws.config)?;
    }
    Ok(drive)
}

/// Resolve a user-supplied path to (absolute local path, workspace-relative path). The path is
/// taken in its on-disk spelling (see `real_path`), so on a case-insensitive filesystem
/// `push Docs` means the folder stored as `docs` and lines up with the remote index rather than
/// planning a second copy of everything under a differently-cased name.
fn target(ws: &Workspace, path: &str) -> Result<(std::path::PathBuf, String)> {
    use output::ErrorCode::PathInvalid;
    let typed = sync::absolutize(path)?;
    if std::fs::symlink_metadata(&typed).is_ok_and(|m| m.file_type().is_symlink()) {
        fail!(
            PathInvalid,
            "{} is a symlink; dsync does not follow symlinks",
            typed.display()
        );
    }
    let abs = real_path(&typed);
    let rel =
        sync::rel_path(&ws.root, &abs).map_err(|e| output::coded(PathInvalid, format!("{e:#}")))?;
    if sync::is_reserved(&rel) {
        fail!(PathInvalid, "{rel} is reserved for dsync's own state");
    }
    Ok((abs, rel))
}

/// The on-disk form of `abs`: symlinked prefixes are resolved (`/tmp` is `/private/tmp` on macOS,
/// and the workspace root, found via `getcwd`, is always in resolved form) and existing components
/// take the case and Unicode normalization the filesystem stored them under. Components that do
/// not exist yet are kept as typed.
fn real_path(abs: &Path) -> std::path::PathBuf {
    let mut existing = abs.to_path_buf();
    let mut missing = Vec::new();
    while !existing.exists() {
        match existing.file_name() {
            Some(n) => missing.push(n.to_os_string()),
            None => return abs.to_path_buf(),
        }
        existing.pop();
    }
    // `dunce` strips the `\\?\` verbatim prefix Windows would otherwise add, which would not
    // line up with the workspace root.
    let mut out = dunce::canonicalize(&existing).unwrap_or(existing);
    for n in missing.into_iter().rev() {
        out.push(n);
    }
    out
}

/// The workspace lock. Every command that touches the cache (push, pull, diff, update-cache,
/// init) holds it exclusively: even `diff` writes the index and the hash cache, so two instances
/// never interleave their updates. `status` only reads and takes no lock.
fn lock(ws: &Workspace) -> Result<fd_lock::RwLock<std::fs::File>> {
    let file = std::fs::OpenOptions::new()
        .create(true)
        .write(true)
        .truncate(false)
        .open(ws.gd("lock"))?;
    let mut lock = fd_lock::RwLock::new(file);
    if lock.try_write().is_err() {
        output::err(
            serde_json::json!({ "event": "phase", "message": "waiting for another dsync instance to finish" }),
            || "waiting for another dsync instance to finish...".to_string(),
        );
    }
    Ok(lock)
}

/// Whether the workspace filesystem folds case (macOS and Windows defaults). Probed by looking
/// up the always-present `config.json` under another spelling; nothing is written.
fn case_insensitive_fs(ws: &Workspace) -> bool {
    ws.gd("config.json").is_file() && ws.gd("CONFIG.JSON").is_file()
}

type Snapshot = BTreeMap<String, sync::Entry>;

struct Snap {
    local: Snapshot,
    remote: Snapshot,
    collisions: BTreeSet<String>,
}

/// Snapshot both sides of the subtree at `rel`: the local walk and the refreshed remote index,
/// both filtered by the same ignore and reserved-path rules, with local hashes where needed.
fn snapshot(
    ws: &Workspace,
    drive: &Drive,
    cache: &Cache,
    abs: &Path,
    rel: &str,
    o: &SyncOpts,
) -> Result<Snap> {
    let spinner = progress::Spinner::start("Scanning local files...");
    let ignore = sync::load_ignore(&ws.root)?;
    if !rel.is_empty() && sync::is_excluded(&ws.root, &ignore, abs) {
        spinner.finish();
        fail!(
            output::ErrorCode::PathInvalid,
            "{rel} is excluded by {}",
            config::IGNORE_FILE
        );
    }
    let mut local = sync::local_walk(&ws.root, abs, ws.config.depth, &ignore)?;
    cache.prune_local_hashes(rel, &local)?;
    spinner.phase(
        if o.refresh {
            "Listing the remote tree..."
        } else {
            "Refreshing remote index..."
        }
        .to_string(),
    );
    cache::refresh(
        drive,
        cache,
        &ws.config.remote_folder_id,
        ws.config.depth,
        o.refresh,
    )?;
    let mut remote = cache.load(rel)?;
    sync::filter_remote(&ignore, &mut remote);
    spinner.finish();
    sync::fill_hashes(
        &ws.root,
        cache,
        &mut local,
        &remote,
        o.fast,
        o.verify,
        o.threads.into(),
    )?;
    let collisions = if case_insensitive_fs(ws) {
        // What the selected path or a parent of it collides with lies outside the subtree loaded.
        let mut others = BTreeMap::new();
        if !rel.is_empty() {
            others = cache.load("")?;
            others.retain(|p, _| sync::is_other_spelling(p, rel));
        }
        sync::filter_remote(&ignore, &mut others);
        if others.is_empty() {
            sync::case_collisions(&local, &remote)
        } else {
            local.keys().chain(remote.keys()).cloned().collect()
        }
    } else {
        BTreeSet::new()
    };
    Ok(Snap {
        local,
        remote,
        collisions,
    })
}

fn push(o: &SyncOpts) -> Result<i32> {
    let mut ws = Workspace::find()?;
    // Local checks first: a bad path should not need credentials or the lock to be reported.
    let (abs, rel) = target(&ws, &o.path)?;
    if !abs.exists() {
        fail!(
            output::ErrorCode::PathInvalid,
            "{} does not exist",
            abs.display()
        );
    }
    let drive = open(&mut ws)?;
    let mut lock = lock(&ws)?;
    let _guard = lock.write()?;
    let cache = Cache::open_or_rebuild(&ws.gd("cache.db"))?;
    let snap = snapshot(&ws, &drive, &cache, &abs, &rel, o)?;
    let mut plan = sync::plan_push(&snap.local, &snap.remote, o.force, &snap.collisions);
    if o.delete {
        let (deletions, skips) = sync::plan_deletions(
            &ws.root,
            &snap.local,
            &snap.remote,
            &snap.collisions,
            sync::Side::Remote,
        );
        plan.deletions = deletions;
        plan.skips.extend(skips);
        sync::check_deletions(&plan, has_content(&snap.local, &rel))?;
    }
    if o.dry_run {
        let something = sync::list_plan(&plan, &snap.local, &snap.remote);
        return finish_dry_run("push", &plan, something);
    }
    match sync::confirm(
        &plan,
        &snap.local,
        &snap.remote,
        o.no_prompt,
        o.skip_conflicts,
    )? {
        sync::Decision::Proceed => {}
        sync::Decision::Nothing => return finish("push", 0, plan.errors.len()),
        sync::Decision::Declined => return finish_declined("push"),
    }
    // Folder that will hold the pushed subtree; created on demand (every level recorded in the
    // cache) so the executor can hang the subtree off it.
    let base_rel = if abs.is_file() {
        sync::parent_of(&rel).to_string()
    } else {
        rel.clone()
    };
    let base_id = ensure_remote_folder(&drive, &cache, &ws, &base_rel)?;
    let mut total = plan.actions.len();
    let transfer_failures = sync::exec_push(
        &drive,
        &cache,
        &ws.root,
        &ws.config.remote_folder_id,
        &base_rel,
        &base_id,
        plan.actions,
        o.threads.into(),
    )?;
    let mut failures = transfer_failures + plan.errors.len();
    if !plan.deletions.is_empty() {
        if transfer_failures > 0 {
            skip_deletions(plan.deletions.len(), transfer_failures);
        } else {
            let planned = plan.deletions.len();
            let done = sync::exec_delete_remote(
                &drive,
                &cache,
                &ws.root,
                &ws.config.remote_folder_id,
                plan.deletions,
                o.threads.into(),
            )?;
            total += planned - done.skipped;
            failures += done.failed;
        }
    }
    finish("push", total, failures)
}

/// Whether the source side of `--delete` holds anything besides the selected folder itself and
/// the ignore file `init` creates, i.e. whether syncing it with `--delete` would clear the other side.
fn has_content(side: &Snapshot, rel: &str) -> bool {
    side.keys().any(|p| p != rel && p != config::IGNORE_FILE)
}

/// rsync's rule: deletions are skipped when a transfer failed, so a partial run can never remove
/// what it failed to copy. (Local files that could not be read do not count: they exist on both
/// sides, and planning already leaves everything below an unreadable folder alone.)
fn skip_deletions(planned: usize, failures: usize) {
    let message = format!(
        "skipping {planned} deletion(s) because {failures} transfer(s) failed; re-run once they succeed"
    );
    output::err(
        serde_json::json!({
            "event": "warning",
            "code": "deletions_skipped",
            "planned": planned,
            "failures": failures,
            "message": message,
        }),
        || message.clone(),
    );
}

fn pull(o: &SyncOpts) -> Result<i32> {
    let mut ws = Workspace::find()?;
    let (abs, rel) = target(&ws, &o.path)?;
    let drive = open(&mut ws)?;
    let mut lock = lock(&ws)?;
    let _guard = lock.write()?;
    let cache = Cache::open_or_rebuild(&ws.gd("cache.db"))?;
    let stale = sync::remove_stale_parts(&ws.root, &abs);
    if stale > 0 {
        output::warning(&format!(
            "removed {stale} temp file(s) left by an interrupted download"
        ));
    }
    let snap = snapshot(&ws, &drive, &cache, &abs, &rel, o)?;
    if snap.remote.is_empty() && !rel.is_empty() {
        fail!(
            output::ErrorCode::PathInvalid,
            "remote path '{rel}' does not exist under My Drive/{}",
            ws.config.remote_folder
        );
    }
    let mut plan = sync::plan_pull(&snap.local, &snap.remote, o.force, &snap.collisions);
    if o.delete {
        let (deletions, skips) = sync::plan_deletions(
            &ws.root,
            &snap.local,
            &snap.remote,
            &snap.collisions,
            sync::Side::Local,
        );
        plan.deletions = deletions;
        plan.skips.extend(skips);
        sync::check_deletions(&plan, has_content(&snap.remote, &rel))?;
    }
    if o.dry_run {
        let something = sync::list_plan(&plan, &snap.local, &snap.remote);
        return finish_dry_run("pull", &plan, something);
    }
    match sync::confirm(
        &plan,
        &snap.local,
        &snap.remote,
        o.no_prompt,
        o.skip_conflicts,
    )? {
        sync::Decision::Proceed => {}
        sync::Decision::Nothing => return finish("pull", 0, plan.errors.len()),
        sync::Decision::Declined => return finish_declined("pull"),
    }
    let mut total = plan.actions.len();
    let transfer_failures =
        sync::exec_pull(&drive, &cache, &ws.root, plan.actions, o.threads.into())?;
    let mut failures = transfer_failures + plan.errors.len();
    if !plan.deletions.is_empty() {
        if transfer_failures > 0 {
            skip_deletions(plan.deletions.len(), transfer_failures);
        } else {
            let planned = plan.deletions.len();
            let done = sync::exec_delete_local(&ws.root, plan.deletions, &sync::remove_local);
            total += planned - done.skipped;
            failures += done.failed;
        }
    }
    finish("pull", total, failures)
}

/// Make sure the folder at workspace path `rel` ("" = the sync root) exists on Drive, creating
/// any missing level and recording each one in the index. Drive is consulted for every level
/// the index does not know, so a folder created elsewhere is adopted rather than duplicated.
fn ensure_remote_folder(drive: &Drive, cache: &Cache, ws: &Workspace, rel: &str) -> Result<String> {
    drive.check_folder(&ws.config.remote_folder_id)?;
    let mut id = ws.config.remote_folder_id.clone();
    let mut path = String::new();
    for part in rel.split('/').filter(|p| !p.is_empty()) {
        path = sync::join_rel(&path, part);
        id = match cache.entry(&path)?.filter(|e| e.is_dir).and_then(|e| e.id) {
            Some(child) => {
                if !drive
                    .live_folder_parents(&child)?
                    .is_some_and(|parents| parents.contains(&id))
                {
                    fail!(
                        output::ErrorCode::RemoteFolderMissing,
                        "remote folder {path} moved, was trashed or deleted; re-run to re-plan"
                    );
                }
                child
            }
            None => {
                let f = drive.find_or_create_folder(&id, part)?;
                cache.upsert(&path, &f.to_entry())?;
                f.id
            }
        };
    }
    Ok(id)
}

/// The end of a run. In JSON mode `done` is always the last event and the exit status carries the
/// verdict (2 when anything failed); in text mode a run with failures ends with a coded error.
fn finish(verb: &str, total: usize, failures: usize) -> Result<i32> {
    if output::json_mode() {
        output::emit(serde_json::json!({
            "event": "done",
            "command": verb,
            "changes": total,
            "failures": failures,
        }));
        return Ok(if failures > 0 { 2 } else { 0 });
    }
    if failures > 0 {
        return Err(output::coded_with(
            output::ErrorCode::TransferFailed,
            format!(
                "{verb} finished with {failures} failure(s) out of {} item(s)",
                total + failures
            ),
            serde_json::json!({ "failures": failures, "total": total + failures }),
        ));
    }
    if total > 0 {
        println!("{verb} complete: {total} change(s)");
    }
    Ok(0)
}

/// The user answered no: nothing ran, nothing failed.
fn finish_declined(verb: &str) -> Result<i32> {
    if output::json_mode() {
        output::emit(serde_json::json!({
            "event": "done",
            "command": verb,
            "changes": 0,
            "failures": 0,
            "declined": true,
        }));
    }
    Ok(0)
}

/// The end of a dry run: `changes` counts what would be done. Exit status 2 when the plan already
/// holds failures (local files that could not be read, which the real run reports the same way),
/// 1 when anything would change, 0 otherwise.
fn finish_dry_run(verb: &str, plan: &sync::Plan, something: bool) -> Result<i32> {
    let planned = plan.actions.len() + plan.deletions.len();
    let errors = plan.errors.len();
    if output::json_mode() {
        output::emit(serde_json::json!({
            "event": "done",
            "command": verb,
            "changes": planned,
            "failures": errors,
            "dry_run": true,
        }));
    } else if errors > 0 {
        return Err(output::coded_with(
            output::ErrorCode::TransferFailed,
            format!(
                "{verb} dry run: {errors} local file(s) could not be read; the real run would fail"
            ),
            serde_json::json!({ "failures": errors, "total": planned + errors }),
        ));
    }
    Ok(if errors > 0 {
        2
    } else if something {
        1
    } else {
        0
    })
}

fn diff(path: &str, refresh: bool, fast: bool, verify: bool, threads: usize) -> Result<i32> {
    let mut ws = Workspace::find()?;
    let (abs, rel) = target(&ws, path)?;
    let drive = open(&mut ws)?;
    let mut lock = lock(&ws)?;
    let _guard = lock.write()?;
    let cache = Cache::open_or_rebuild(&ws.gd("cache.db"))?;
    let opts = SyncOpts {
        path: path.into(),
        force: false,
        no_prompt: false,
        threads: threads as u16,
        refresh,
        fast,
        verify,
        delete: false,
        dry_run: false,
        skip_conflicts: false,
    };
    let snap = snapshot(&ws, &drive, &cache, &abs, &rel, &opts)?;
    let mut changes = sync::diff(&snap.local, &snap.remote);
    for p in &snap.collisions {
        if !changes.iter().any(|(c, _)| c == p) {
            changes.push((p.clone(), sync::Change::TypeMismatch));
        }
    }
    changes.sort();
    if changes.is_empty() {
        output::out(
            serde_json::json!({ "event": "outcome", "outcome": "in_sync" }),
            || "local and remote are in sync".to_string(),
        );
        return Ok(0);
    }
    let side = |e: Option<&sync::Entry>| {
        e.map(|e| {
            serde_json::json!({
                "dir": e.is_dir,
                "size": e.size,
                "mtime_ms": e.mtime_ms,
                "md5": e.md5,
            })
        })
    };
    let mut counts = BTreeMap::new();
    for (p, change) in &changes {
        let collision = snap.collisions.contains(p);
        let (label, key) = if collision {
            ("case collision", "case_collision")
        } else {
            (change.label(), change.key())
        };
        output::out(
            serde_json::json!({
                "event": "diff",
                "change": key,
                "path": p,
                "local": side(snap.local.get(p)),
                "remote": side(snap.remote.get(p)),
            }),
            || {
                if collision {
                    sync::line("C", p, "name differs only by case from another entry")
                } else {
                    sync::diff_line(p, *change, snap.local.get(p), snap.remote.get(p))
                }
            },
        );
        *counts.entry(label).or_insert(0usize) += 1;
    }
    let summary: Vec<String> = counts
        .iter()
        .map(|(label, n)| format!("{n} {label}"))
        .collect();
    output::out(
        serde_json::json!({
            "event": "diff_summary",
            "differ": changes.len(),
            "counts": counts,
        }),
        || format!("{} file(s) differ: {}", changes.len(), summary.join(", ")),
    );
    Ok(1)
}

fn update_cache(refresh: bool) -> Result<()> {
    let mut ws = Workspace::find()?;
    let drive = open(&mut ws)?;
    let mut lock = lock(&ws)?;
    let _guard = lock.write()?;
    let cache = Cache::open_or_rebuild(&ws.gd("cache.db"))?;
    let before = cache.count()?;
    let spinner = progress::Spinner::start(if refresh {
        "Listing the remote tree..."
    } else {
        "Refreshing remote index..."
    });
    cache::refresh(
        &drive,
        &cache,
        &ws.config.remote_folder_id,
        ws.config.depth,
        refresh,
    )?;
    spinner.finish();
    let (entries, updated_at) = (cache.count()?, cache.updated_at()?);
    output::out(
        serde_json::json!({
            "event": "cache",
            "entries": entries,
            "was": before,
            "updated_at": updated_at,
        }),
        || {
            format!(
                "cache updated: {entries} entries (was {before}), {}",
                updated_at.clone().unwrap_or_default()
            )
        },
    );
    Ok(())
}

fn status(check: bool) -> Result<()> {
    let mut ws = Workspace::find()?;
    // Opening may rewrite a legacy remote-folder alias to the real id, so it happens before the
    // facts are reported.
    let drive = if check { Some(open(&mut ws)?) } else { None };
    let c = ws.config.clone();
    let remote = if c.remote_folder.is_empty() {
        "My Drive".to_string()
    } else {
        format!("My Drive/{}", c.remote_folder)
    };
    let mut lines = vec![
        format!("Local directory : {}", ws.root.display()),
        format!("Remote folder   : {remote} (id {})", c.remote_folder_id),
        format!(
            "Depth           : {}",
            if c.depth < 0 {
                "unlimited".to_string()
            } else {
                c.depth.to_string()
            }
        ),
    ];
    let mut event = serde_json::json!({
        "event": "status",
        "root": ws.root.to_string_lossy(),
        "remote_folder": c.remote_folder,
        "remote_folder_id": c.remote_folder_id,
        "remote_display": remote,
        "depth": (c.depth >= 0).then_some(c.depth),
    });
    let cache_path = ws.gd("cache.db");
    match Cache::open(&cache_path).and_then(|c| Ok((c.count()?, c.updated_at()?))) {
        Ok((n, Some(updated))) => {
            lines.push(format!(
                "Cache           : {} ({n} entries, updated {updated}, incremental)",
                cache_path.display()
            ));
            event["cache"] = serde_json::json!({ "path": cache_path.to_string_lossy(), "entries": n, "updated_at": updated });
        }
        Ok((_, None)) => {
            lines.push(format!(
                "Cache           : {} (empty; run update-cache, push, pull or diff)",
                cache_path.display()
            ));
            event["cache"] = serde_json::json!({ "path": cache_path.to_string_lossy(), "entries": 0, "updated_at": null });
        }
        Err(e) => {
            lines.push(format!(
                "Cache           : {} (unreadable: {e:#})",
                cache_path.display()
            ));
            event["cache"] = serde_json::json!({ "path": cache_path.to_string_lossy(), "error": format!("{e:#}") });
        }
    }
    let ignore = ws.ignore_file();
    let rules = sync::load_ignore(&ws.root).map(|_| std::fs::read_to_string(&ignore));
    match rules {
        Err(e) => {
            lines.push(format!(
                "Ignore file     : {} (unusable: {})",
                ignore.display(),
                sync::display(&format!("{e:#}"))
            ));
            event["ignore_file"] = serde_json::json!({ "path": ignore.to_string_lossy(), "patterns": null, "error": format!("{e:#}") });
        }
        Ok(Ok(text)) => {
            let n = text
                .lines()
                .map(str::trim)
                .filter(|l| !l.is_empty() && !l.starts_with('#'))
                .count();
            lines.push(format!(
                "Ignore file     : {} ({n} pattern(s))",
                ignore.display()
            ));
            event["ignore_file"] =
                serde_json::json!({ "path": ignore.to_string_lossy(), "patterns": n });
        }
        Ok(Err(_)) => {
            lines.push(format!("Ignore file     : {} (absent)", ignore.display()));
            event["ignore_file"] =
                serde_json::json!({ "path": ignore.to_string_lossy(), "patterns": null });
        }
    }
    let folds = case_insensitive_fs(&ws);
    lines.push(format!(
        "Filesystem      : case-{}",
        if folds {
            "insensitive (name collisions are reported as conflicts)"
        } else {
            "sensitive"
        }
    ));
    event["case_insensitive"] = serde_json::json!(folds);
    match load_json::<Credentials>(&ws.gd("credentials.json")) {
        Ok(creds) => {
            let left = creds.expires_at - auth::now();
            lines.push(format!(
                "Access token    : {}",
                if left > 0 {
                    format!("valid for {} min (auto-refreshes)", left / 60)
                } else {
                    "expired (will refresh on next use)".into()
                }
            ));
            event["token"] = serde_json::json!({ "expires_in_secs": left.max(0) });
        }
        Err(_) => {
            lines.push("Access token    : none (run `dsync init`)".to_string());
            event["token"] = serde_json::Value::Null;
        }
    }
    if output::json_mode() {
        output::emit(event);
    } else {
        for line in lines {
            println!("{line}");
        }
    }
    if let Some(drive) = drive {
        // One authenticated round trip: refreshes the token if needed (hence the lock), proves
        // the remote folder is still a live folder, and names the account.
        let mut lock = lock(&ws)?;
        let _guard = lock.write()?;
        drive.check_folder(&ws.config.remote_folder_id)?;
        let about = drive.about()?;
        output::out(
            serde_json::json!({
                "event": "account",
                "email": about.email,
                "name": about.name,
                "storage_usage": about.storage_usage,
                "storage_limit": about.storage_limit,
                "remote_folder_ok": true,
            }),
            || {
                format!(
                    "Account         : {}{}\nStorage         : {} used{}\nRemote folder   : reachable",
                    about.email,
                    about
                        .name
                        .as_deref()
                        .map(|n| format!(" ({n})"))
                        .unwrap_or_default(),
                    sync::fmt_size(about.storage_usage),
                    about
                        .storage_limit
                        .map(|l| format!(" of {}", sync::fmt_size(Some(l))))
                        .unwrap_or_default()
                )
            },
        );
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn real_path_resolves_prefix_and_keeps_missing_tail() {
        let dir = std::env::temp_dir().join(format!("dsync_real_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(dir.join("Case Dir")).unwrap();
        std::fs::write(dir.join("Case Dir/x.txt"), b"x").unwrap();
        let canon = dunce::canonicalize(&dir).unwrap();
        // An existing path comes back in canonical form (symlinked prefixes such as /tmp resolved).
        assert_eq!(
            real_path(&dir.join("Case Dir/x.txt")),
            canon.join("Case Dir/x.txt")
        );
        // Components that do not exist yet are appended as typed.
        assert_eq!(
            real_path(&dir.join("Case Dir/new/deeper.txt")),
            canon.join("Case Dir/new/deeper.txt")
        );
        // On a case-insensitive filesystem the stored spelling wins over the typed one.
        if dir.join("CASE DIR").exists() {
            assert_eq!(
                real_path(&dir.join("CASE DIR/X.TXT")),
                canon.join("Case Dir/x.txt")
            );
            assert_eq!(
                real_path(&dir.join("CASE DIR/new")),
                canon.join("Case Dir/new")
            );
        }
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
