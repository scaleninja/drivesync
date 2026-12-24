//! HTTP regression fixtures for interrupted transfers and incremental refresh. All credentials
//! and payloads are synthetic; each test binds its own loopback port and workspace.
use super::*;
use serde_json::{json, Value};
use std::collections::{BTreeMap, BTreeSet};
use std::io::{Read, Write};
use std::net::TcpListener;
use std::path::{Path, PathBuf};
use std::sync::{
    atomic::{AtomicBool, AtomicUsize, Ordering},
    Arc, Mutex,
};
use std::time::Duration;

struct Request {
    method: String,
    path: String,
    query: String,
    headers: String,
    body: Vec<u8>,
}
impl Request {
    fn query(&self, key: &str) -> Option<String> {
        reqwest::Url::parse(&format!("http://fixture/?{}", self.query))
            .unwrap()
            .query_pairs()
            .find(|(k, _)| k == key)
            .map(|(_, v)| v.into_owned())
    }
}
struct Reply {
    status: u16,
    headers: String,
    body: String,
}
impl Reply {
    fn json(value: Value) -> Self {
        Self {
            status: 200,
            headers: String::new(),
            body: value.to_string(),
        }
    }
    fn status(status: u16) -> Self {
        Self {
            status,
            headers: String::new(),
            body: String::new(),
        }
    }
    fn header(mut self, name: &str, value: &str) -> Self {
        self.headers.push_str(&format!("{name}: {value}\r\n"));
        self
    }
}

struct Server {
    base: String,
    requests: Arc<Mutex<Vec<Request>>>,
    stop: Arc<AtomicBool>,
    thread: Option<std::thread::JoinHandle<()>>,
}
impl Server {
    fn start(handler: impl Fn(&Request, &str) -> Reply + Send + 'static) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let requests = Arc::new(Mutex::new(Vec::new()));
        let stop = Arc::new(AtomicBool::new(false));
        let (log, done, origin) = (requests.clone(), stop.clone(), base.clone());
        let thread = std::thread::spawn(move || {
            while !done.load(Ordering::SeqCst) {
                let (mut socket, _) = match listener.accept() {
                    Ok(pair) => pair,
                    Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                        std::thread::sleep(Duration::from_millis(2));
                        continue;
                    }
                    Err(e) => panic!("fixture accept: {e}"),
                };
                socket.set_nonblocking(false).unwrap();
                socket
                    .set_read_timeout(Some(Duration::from_secs(5)))
                    .unwrap();
                let mut data = Vec::new();
                let mut buf = [0; 8192];
                let end = loop {
                    let n = socket.read(&mut buf).unwrap();
                    assert!(n > 0);
                    data.extend_from_slice(&buf[..n]);
                    if let Some(i) = data.windows(4).position(|w| w == b"\r\n\r\n") {
                        break i + 4;
                    }
                };
                let headers = String::from_utf8_lossy(&data[..end]).to_string();
                let size: usize = headers
                    .lines()
                    .find_map(|l| {
                        l.to_ascii_lowercase()
                            .strip_prefix("content-length:")
                            .map(|n| n.trim().parse().unwrap())
                    })
                    .unwrap_or(0);
                while data.len() < end + size {
                    let n = socket.read(&mut buf).unwrap();
                    assert!(n > 0);
                    data.extend_from_slice(&buf[..n]);
                }
                let mut line = headers.lines().next().unwrap().split_whitespace();
                let method = line.next().unwrap().to_string();
                let target = line.next().unwrap();
                let (path, query) = target.split_once('?').unwrap_or((target, ""));
                let req = Request {
                    method,
                    path: path.into(),
                    query: query.into(),
                    headers,
                    body: data[end..].to_vec(),
                };
                let reply = handler(&req, &origin);
                log.lock().unwrap().push(req);
                let _ = write!(socket, "HTTP/1.1 {} Fixture\r\nContent-Type: application/json\r\nContent-Length: {}\r\n{}Connection: close\r\n\r\n{}", reply.status, reply.body.len(), reply.headers, reply.body);
            }
        });
        Self {
            base,
            requests,
            stop,
            thread: Some(thread),
        }
    }
    fn drive(&self) -> Drive {
        let http = reqwest::blocking::Client::builder()
            .no_proxy()
            .timeout(Duration::from_secs(5))
            .build()
            .unwrap();
        Drive::new(
            http.clone(),
            auth::Auth::new(
                http,
                config(),
                config::Credentials {
                    access_token: "synthetic".into(),
                    refresh_token: "synthetic".into(),
                    expires_at: auth::now() + 3600,
                },
                PathBuf::from("unused-synthetic-credentials"),
            ),
        )
        .with_test_server(&self.base)
    }
}
impl Drop for Server {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        if let Some(thread) = self.thread.take() {
            let result = thread.join();
            if !std::thread::panicking() {
                result.unwrap();
            }
        }
    }
}
struct Dir(PathBuf);
impl Dir {
    fn new() -> Self {
        static NEXT: AtomicUsize = AtomicUsize::new(0);
        let path = std::env::temp_dir().join(format!(
            "dsync_regression_{}_{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::SeqCst)
        ));
        std::fs::create_dir_all(&path).unwrap();
        Self(path)
    }
}
impl Drop for Dir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}
fn config() -> Config {
    Config {
        client_id: "synthetic".into(),
        client_secret: "synthetic".into(),
        remote_folder: "".into(),
        remote_folder_id: "ROOT".into(),
        depth: -1,
    }
}
fn file(id: &str, name: &str, parent: &str, folder: bool) -> Value {
    json!({"id":id,"name":name,"parents":[parent],"mimeType":if folder {drive::FOLDER_MIME} else {"application/octet-stream"},"modifiedTime":"2026-09-08T00:00:00Z","size":"6291456","md5Checksum":"old"})
}
fn entry(value: Value) -> sync::Entry {
    serde_json::from_value::<drive::File>(value)
        .unwrap()
        .to_entry()
}

fn upload_case(stale_identity: bool, stale_hash: bool, wrong_response: bool) {
    let dir = Dir::new();
    let local = dir.0.join("f.bin");
    std::fs::write(&local, vec![b'x'; 6 * 1024 * 1024]).unwrap();
    let hash = sync::file_md5(&local).unwrap();
    let meta = std::fs::metadata(&local).unwrap();
    let mtime = meta
        .modified()
        .unwrap()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis() as i64;
    let remote = entry(file("NEW", "f.bin", "ROOT", false));
    let ex = sync::Existing {
        id: "NEW".into(),
        mtime_ms: remote.mtime_ms,
        md5: remote.md5.clone(),
    };
    let mut completed = file(
        if wrong_response { "WRONG" } else { "NEW" },
        "f.bin",
        "ROOT",
        false,
    );
    completed["md5Checksum"] = json!(hash);
    let server = Server::start(move |r, base| match (r.method.as_str(), r.path.as_str()) {
        ("GET", "/files/NEW") => Reply::json(file("NEW", "f.bin", "ROOT", false)),
        ("PATCH", "/upload/NEW") => {
            Reply::json(json!({})).header("Location", &format!("{base}/fresh"))
        }
        ("PUT", "/saved") if r.body.is_empty() => {
            Reply::status(308).header("Range", "bytes=0-262143")
        }
        ("PUT", "/saved" | "/fresh") => Reply::json(completed.clone()),
        _ => Reply::status(404),
    });
    let cache = Cache::open(&dir.0.join("cache.db")).unwrap();
    let session = drive::UploadSession {
        uri: Some(format!("{}/saved", server.base)),
        file_id: if stale_identity { "OLD" } else { "NEW" }.into(),
        parent_id: "ROOT".into(),
        name: "f.bin".into(),
        existing: Some(if stale_identity {
            sync::Existing {
                id: "OLD".into(),
                ..ex.clone()
            }
        } else {
            ex.clone()
        }),
        md5: if stale_hash {
            "stale".into()
        } else {
            hash.clone()
        },
    };
    cache
        .set_upload_session(
            "f.bin",
            meta.len(),
            mtime,
            &serde_json::to_string(&session).unwrap(),
        )
        .unwrap();
    cache.upsert("f.bin", &remote).unwrap();
    // A stale stat-keyed hash must not cause the old session to be reused either.
    cache
        .set_local_hash("f.bin", meta.len(), mtime, "stale")
        .unwrap();
    let failures = sync::exec_push(
        &server.drive(),
        &cache,
        &dir.0,
        "ROOT",
        "",
        "ROOT",
        vec![sync::Action::Upload {
            path: "f.bin".into(),
            existing: Some(ex),
            mtime_ms: mtime,
        }],
        1,
    )
    .unwrap();
    assert_eq!(failures, usize::from(wrong_response));
    assert_eq!(
        cache.entry("f.bin").unwrap().unwrap().id.as_deref(),
        Some("NEW")
    );
    assert!(cache
        .upload_session("f.bin", meta.len(), mtime)
        .unwrap()
        .is_none());
    let requests = server.requests.lock().unwrap();
    if stale_identity || stale_hash {
        assert!(!requests.iter().any(|r| r.path == "/saved"));
        assert!(requests
            .iter()
            .any(|r| r.path == "/fresh" && r.body.len() == 6 * 1024 * 1024));
    } else {
        assert!(!requests.iter().any(|r| r.method == "PATCH"));
        assert!(requests.iter().any(|r| r.path == "/saved"
            && r.body.len() == 6 * 1024 * 1024 - 262144
            && r.headers.contains("bytes 262144-")));
    }
}
#[test]
fn changed_remote_identity_discards_saved_session() {
    upload_case(true, false, false);
}
#[test]
fn same_stat_content_change_discards_saved_session() {
    upload_case(false, true, false);
}
#[test]
fn matching_session_resumes_from_recorded_offset() {
    upload_case(false, false, false);
}
#[test]
fn unexpected_completion_identity_is_not_cached() {
    upload_case(false, false, true);
}

#[test]
fn scoped_create_validates_all_existing_ancestors_first() {
    let server = Server::start(|r, _| match r.path.as_str() {
        "/files/ROOT" => Reply::json(file("ROOT", "root", "", true)),
        "/files/A" => Reply::json(file("A", "a", "OUTSIDE", true)),
        _ => Reply::status(404),
    });
    let cache = Cache::open(Path::new(":memory:")).unwrap();
    cache
        .upsert("a", &entry(file("A", "a", "ROOT", true)))
        .unwrap();
    let ws = Workspace {
        root: PathBuf::from("unused"),
        config: config(),
    };
    let err = ensure_remote_folder(&server.drive(), &cache, &ws, "a/new/deeper").unwrap_err();
    assert!(err.to_string().contains("moved"));
    assert!(server
        .requests
        .lock()
        .unwrap()
        .iter()
        .all(|r| r.method == "GET"));
    assert!(cache.entry("a/new").unwrap().is_none());
}

#[test]
fn queued_scan_uses_current_path_and_depth_after_restart() {
    let server = Server::start(|r, _| match r.path.as_str() {
        "/files/ROOT" => Reply::json(file("ROOT", "root", "", true)),
        "/changes" => Reply::json(json!({"changes":[],"newStartPageToken":"next"})),
        "/files" => {
            assert!(r.query("q").unwrap().contains("'B' in parents"));
            Reply::json(json!({"files":[file("F","f.txt","B",false)]}))
        }
        _ => Reply::status(404),
    });
    let dir = Dir::new();
    let path = dir.0.join("cache.db");
    {
        let c = Cache::open(&path).unwrap();
        c.upsert("z", &entry(file("A", "z", "ROOT", true))).unwrap();
        c.upsert("z/b", &entry(file("B", "b", "A", true))).unwrap();
        c.set_meta("start_page_token", "before").unwrap();
        c.set_meta("depth", "3").unwrap();
        // Old-version task has both an obsolete path and an obsolete depth.
        c.add_pending("B", "a/b", 0).unwrap();
    }
    let c = Cache::open(&path).unwrap();
    cache::refresh(&server.drive(), &c, "ROOT", 3, false).unwrap();
    assert!(c.entry("z/b/f.txt").unwrap().is_some());
    assert!(c.load("a").unwrap().is_empty());
    assert!(c.pending_walks().unwrap().is_empty());
    assert_eq!(c.meta("start_page_token").unwrap().as_deref(), Some("next"));
}

#[test]
fn duplicate_removal_rediscovers_survivor_and_its_children() {
    let server = Server::start(|r, _| match r.path.as_str() {
        "/files/ROOT" => Reply::json(file("ROOT", "root", "", true)),
        "/changes" => Reply::json(
            json!({"changes":[{"fileId":"OLD","removed":true}],"newStartPageToken":"next"}),
        ),
        "/files" if r.query("q").unwrap().contains("'ROOT' in parents") => {
            Reply::json(json!({"files":[file("OTHER","d","ROOT",true)]}))
        }
        "/files" => Reply::json(json!({"files":[file("F","f.txt","OTHER",false)]})),
        _ => Reply::status(404),
    });
    let c = Cache::open(Path::new(":memory:")).unwrap();
    c.upsert("d", &entry(file("OLD", "d", "ROOT", true)))
        .unwrap();
    c.upsert("d/obsolete", &entry(file("X", "obsolete", "OLD", false)))
        .unwrap();
    c.set_meta("start_page_token", "before").unwrap();
    c.set_meta("depth", "-1").unwrap();
    cache::refresh(&server.drive(), &c, "ROOT", -1, false).unwrap();
    assert_eq!(c.entry("d").unwrap().unwrap().id.as_deref(), Some("OTHER"));
    assert!(c.entry("d/obsolete").unwrap().is_none());
    assert!(c.entry("d/f.txt").unwrap().is_some());
    assert!(c.pending_walks().unwrap().is_empty());
}

#[test]
fn interrupted_create_keeps_generated_id_when_session_expires_or_was_not_saved() {
    for expired in [false, true] {
        let dir = Dir::new();
        let local = dir.0.join("f.bin");
        std::fs::write(&local, vec![b'x'; 6 * 1024 * 1024]).unwrap();
        let hash = sync::file_md5(&local).unwrap();
        let meta = std::fs::metadata(&local).unwrap();
        let mtime = meta
            .modified()
            .unwrap()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_millis() as i64;
        let mut completed = file("RESERVED", "f.bin", "ROOT", false);
        completed["md5Checksum"] = json!(hash);
        let server = Server::start(move |r, base| match (r.method.as_str(), r.path.as_str()) {
            ("GET", "/files") => Reply::json(json!({"files":[]})),
            ("PUT", "/expired") => Reply::status(404),
            ("POST", "/upload") => {
                let metadata: Value = serde_json::from_slice(&r.body).unwrap();
                assert_eq!(metadata["id"], "RESERVED");
                Reply::json(json!({})).header("Location", &format!("{base}/fresh"))
            }
            ("PUT", "/fresh") => Reply::json(completed.clone()),
            _ => Reply::status(404),
        });
        let cache = Cache::open(&dir.0.join("cache.db")).unwrap();
        let saved = drive::UploadSession {
            uri: expired.then(|| format!("{}/expired", server.base)),
            file_id: "RESERVED".into(),
            parent_id: "ROOT".into(),
            name: "f.bin".into(),
            existing: None,
            md5: hash.clone(),
        };
        cache
            .set_upload_session(
                "f.bin",
                meta.len(),
                mtime,
                &serde_json::to_string(&saved).unwrap(),
            )
            .unwrap();
        let failures = sync::exec_push(
            &server.drive(),
            &cache,
            &dir.0,
            "ROOT",
            "",
            "ROOT",
            vec![sync::Action::Upload {
                path: "f.bin".into(),
                existing: None,
                mtime_ms: mtime,
            }],
            1,
        )
        .unwrap();
        assert_eq!(failures, 0);
        assert_eq!(
            cache.entry("f.bin").unwrap().unwrap().id.as_deref(),
            Some("RESERVED")
        );
        assert!(!server
            .requests
            .lock()
            .unwrap()
            .iter()
            .any(|r| r.path.contains("generateIds")));
    }
}

#[test]
fn batched_ancestor_rename_reconciles_child_at_its_current_path() {
    let server = Server::start(|r, _| match r.path.as_str() {
        "/files/ROOT" => Reply::json(file("ROOT", "root", "", true)),
        "/changes" => Reply::json(json!({"changes":[
            {"fileId":"B","file":file("B","b","A",true)},
            {"fileId":"A","file":file("A","z","ROOT",true)}
        ],"newStartPageToken":"next"})),
        "/files" => {
            let q = r.query("q").unwrap();
            let child = if q.contains("'ROOT' in parents") {
                file("A", "z", "ROOT", true)
            } else if q.contains("'A' in parents") {
                file("B", "b", "A", true)
            } else {
                file("F", "f.txt", "B", false)
            };
            Reply::json(json!({"files":[child]}))
        }
        _ => Reply::status(404),
    });
    let c = Cache::open(Path::new(":memory:")).unwrap();
    c.upsert("a", &entry(file("A", "a", "ROOT", true))).unwrap();
    c.set_meta("start_page_token", "before").unwrap();
    c.set_meta("depth", "-1").unwrap();
    cache::refresh(&server.drive(), &c, "ROOT", -1, false).unwrap();
    assert_eq!(
        c.load("")
            .unwrap()
            .keys()
            .map(String::as_str)
            .collect::<Vec<_>>(),
        vec!["z", "z/b", "z/b/f.txt"]
    );
    assert!(c.pending_walks().unwrap().is_empty());
    assert_eq!(c.meta("start_page_token").unwrap().as_deref(), Some("next"));
}

#[test]
fn remote_deletions_are_verified_before_trashing() {
    // ROOT holds: OLD (as planned), CHANGED (content differs from the plan), FULL (a folder that
    // still has a child), EMPTY (an empty folder), GONE (already deleted on Drive) and LOCAL
    // (reappeared on disk since the plan was made).
    let patched = Arc::new(Mutex::new(Vec::new()));
    let seen = patched.clone();
    let server = Server::start(move |r, _| match (r.method.as_str(), r.path.as_str()) {
        ("GET", "/files/OLD") => Reply::json(file("OLD", "old.txt", "ROOT", false)),
        ("GET", "/files/CHANGED") => {
            let mut f = file("CHANGED", "changed.txt", "ROOT", false);
            f["md5Checksum"] = json!("new");
            Reply::json(f)
        }
        ("GET", "/files/FULL") => Reply::json(file("FULL", "full", "ROOT", true)),
        ("GET", "/files/EMPTY") => Reply::json(file("EMPTY", "empty", "ROOT", true)),
        ("GET", "/files/GONE") => Reply::status(404),
        ("GET", "/files/LOCAL") => Reply::json(file("LOCAL", "local.txt", "ROOT", false)),
        ("GET", "/files") => {
            let q = r.query("q").unwrap_or_default();
            let files = if q.contains("'FULL'") {
                vec![file("CHILD", "child", "FULL", false)]
            } else {
                vec![]
            };
            Reply::json(json!({ "files": files }))
        }
        ("PATCH", path) => {
            let body: Value = serde_json::from_slice(&r.body).unwrap();
            assert_eq!(body, json!({ "trashed": true }));
            seen.lock().unwrap().push(path.to_string());
            Reply::json(json!({ "id": path.rsplit('/').next().unwrap(), "trashed": true }))
        }
        _ => Reply::status(404),
    });
    let cache = Cache::open(Path::new(":memory:")).unwrap();
    let root = Dir::new();
    std::fs::write(root.0.join("local.txt"), b"back").unwrap();
    let mut deletions = Vec::new();
    for (id, name, folder) in [
        ("OLD", "old.txt", false),
        ("CHANGED", "changed.txt", false),
        ("FULL", "full", true),
        ("EMPTY", "empty", true),
        ("GONE", "gone.txt", false),
        ("LOCAL", "local.txt", false),
    ] {
        let e = entry(file(id, name, "ROOT", folder));
        cache.upsert(name, &e).unwrap();
        deletions.push(sync::Delete::Remote {
            path: name.into(),
            id: id.into(),
            is_dir: folder,
            mtime_ms: e.mtime_ms,
            md5: e.md5.clone(),
        });
    }
    cache
        .upsert("full/child", &entry(file("CHILD", "child", "FULL", false)))
        .unwrap();

    let done =
        sync::exec_delete_remote(&server.drive(), &cache, &root.0, "ROOT", deletions, 4).unwrap();
    assert_eq!(done.failed, 1, "only the file whose content changed fails");
    assert_eq!(
        done.skipped, 3,
        "the non-empty folder, the already-gone file, the local one"
    );
    let mut trashed = patched.lock().unwrap().clone();
    trashed.sort();
    assert_eq!(trashed, ["/files/EMPTY", "/files/OLD"]);
    // The index forgets what is gone from Drive and keeps what was left alone.
    assert!(cache.entry("old.txt").unwrap().is_none());
    assert!(cache.entry("empty").unwrap().is_none());
    assert!(cache.entry("gone.txt").unwrap().is_none());
    assert!(cache.entry("changed.txt").unwrap().is_some());
    assert!(cache.entry("full").unwrap().is_some());
    assert!(cache.entry("full/child").unwrap().is_some());
    assert!(cache.entry("local.txt").unwrap().is_some());
    assert!(root.0.join("local.txt").exists());
    // A vacated path may hide a same-named duplicate: the parent is queued for a shallow listing.
    let pending = cache.pending_walks().unwrap();
    assert!(
        pending
            .iter()
            .any(|(id, path, _)| id == "ROOT" && path.is_empty()),
        "{pending:?}"
    );
}

#[test]
fn remote_deletions_below_a_moved_folder_are_not_trashed() {
    // "sub" is indexed under ROOT but Drive now says it lives elsewhere: sub/x.txt is no longer
    // part of the sync tree and must not be touched, while a top-level file still is.
    let patched = Arc::new(Mutex::new(Vec::new()));
    let seen = patched.clone();
    let server = Server::start(move |r, _| match (r.method.as_str(), r.path.as_str()) {
        ("GET", "/files/SUB") => Reply::json(file("SUB", "sub", "ELSEWHERE", true)),
        ("GET", "/files/TOP") => Reply::json(file("TOP", "top.txt", "ROOT", false)),
        ("PATCH", path) => {
            seen.lock().unwrap().push(path.to_string());
            Reply::json(json!({ "id": "x", "trashed": true }))
        }
        _ => Reply::status(404),
    });
    let cache = Cache::open(Path::new(":memory:")).unwrap();
    let root = Dir::new();
    cache
        .upsert("sub", &entry(file("SUB", "sub", "ROOT", true)))
        .unwrap();
    let x = entry(file("X", "x.txt", "SUB", false));
    cache.upsert("sub/x.txt", &x).unwrap();
    let top = entry(file("TOP", "top.txt", "ROOT", false));
    cache.upsert("top.txt", &top).unwrap();
    let deletions = vec![
        sync::Delete::Remote {
            path: "sub/x.txt".into(),
            id: "X".into(),
            is_dir: false,
            mtime_ms: x.mtime_ms,
            md5: x.md5.clone(),
        },
        sync::Delete::Remote {
            path: "top.txt".into(),
            id: "TOP".into(),
            is_dir: false,
            mtime_ms: top.mtime_ms,
            md5: top.md5.clone(),
        },
    ];
    let done =
        sync::exec_delete_remote(&server.drive(), &cache, &root.0, "ROOT", deletions, 2).unwrap();
    assert_eq!(
        done.failed, 1,
        "the entry under the moved folder is reported, not trashed"
    );
    assert_eq!(*patched.lock().unwrap(), vec!["/files/TOP".to_string()]);
    assert!(!server
        .requests
        .lock()
        .unwrap()
        .iter()
        .any(|r| r.path == "/files/X"));
    assert!(cache.entry("sub/x.txt").unwrap().is_some());
    assert!(cache.entry("top.txt").unwrap().is_none());
}

#[test]
fn about_reports_account_and_storage() {
    let server = Server::start(|r, _| match (r.method.as_str(), r.path.as_str()) {
        ("GET", "/about") => {
            assert!(r.query("fields").unwrap().contains("emailAddress"));
            Reply::json(json!({
                "user": { "emailAddress": "me@example.com", "displayName": "Me" },
                "storageQuota": { "limit": "16106127360", "usage": "1234" }
            }))
        }
        _ => Reply::status(404),
    });
    let about = server.drive().about().unwrap();
    assert_eq!(
        about,
        drive::About {
            email: "me@example.com".into(),
            name: Some("Me".into()),
            storage_limit: Some(16_106_127_360),
            storage_usage: Some(1234),
        }
    );
}

/// Pull the given ROOT listing through the real walk -> filter -> plan -> execute path into a
/// fresh workspace whose `.gd/` already holds state, and return the workspace.
fn pull_listing(children: Vec<Value>, nested: Vec<(&'static str, Vec<Value>)>) -> Dir {
    let server = Server::start(move |r, _| match (r.method.as_str(), r.path.as_str()) {
        ("GET", "/files") => {
            let q = r.query("q").unwrap_or_default();
            let files = nested
                .iter()
                .find(|(id, _)| q.contains(&format!("'{id}'")))
                .map(|(_, f)| f.clone())
                .unwrap_or_else(|| {
                    if q.contains("'ROOT'") {
                        children.clone()
                    } else {
                        vec![]
                    }
                });
            Reply::json(json!({ "files": files }))
        }
        ("GET", _) if r.query("alt").as_deref() == Some("media") => Reply {
            status: 200,
            headers: String::new(),
            body: "pwned".into(),
        },
        _ => Reply::status(404),
    });
    let root = Dir::new();
    std::fs::create_dir_all(root.0.join(".gd")).unwrap();
    std::fs::write(root.0.join(".gd/config.json"), b"{}").unwrap();
    let drive = server.drive();
    let mut remote = BTreeMap::new();
    drive.walk("ROOT", "", -1, &mut remote).unwrap();
    let ignore = sync::load_ignore(&root.0).unwrap();
    sync::filter_remote(&ignore, &mut remote);
    let local = sync::local_walk(&root.0, &root.0, -1, &ignore).unwrap();
    let plan = sync::plan_pull(&local, &remote, false, &BTreeSet::new());
    let cache = Cache::open(Path::new(":memory:")).unwrap();
    let _ = sync::exec_pull(&drive, &cache, &root.0, plan.actions, 2);
    root
}

fn media(id: &str, name: &str, parent: &str) -> Value {
    let mut f = file(id, name, parent, false);
    f["size"] = json!("5");
    f["md5Checksum"] = json!(format!("{:x}", md5::compute("pwned")));
    f
}

#[test]
fn pull_never_writes_into_state_dir_under_another_spelling() {
    // On a case-insensitive filesystem (macOS, Windows) `.GD` is the workspace's `.gd`; on
    // Windows `.gd.` and `.gd ` are too, since Win32 strips trailing dots and spaces.
    for (n, name) in [".GD", ".Gd", ".gd.", ".gd "].into_iter().enumerate() {
        let dir_id: &'static str = Box::leak(format!("G{n}").into_boxed_str());
        let root = pull_listing(
            vec![file(dir_id, name, "ROOT", true)],
            vec![(dir_id, vec![media("P", "planted.json", dir_id)])],
        );
        assert!(
            !root.0.join(".gd/planted.json").exists(),
            "{name:?}/planted.json landed in .gd/"
        );
    }
}

#[test]
fn pull_never_writes_outside_workspace_via_name() {
    let marker = format!("dsync_escape_{}.txt", std::process::id());
    let outside = std::env::temp_dir().join(&marker);
    let _ = std::fs::remove_file(&outside);
    let names = [
        format!("..\\..\\{marker}"),
        format!("..\\{marker}"),
        format!("{}", outside.display()).replace('/', "\\"),
        format!("C:\\{marker}"),
        format!("C:{marker}"),
        format!("\\\\?\\C:\\{marker}"),
        format!("\\\\server\\share\\{marker}"),
    ];
    for name in &names {
        let root = pull_listing(vec![media("E", name, "ROOT")], vec![]);
        assert!(!outside.exists(), "{name:?} escaped the workspace");
        let parent_hit = root.0.parent().unwrap().join(&marker);
        assert!(!parent_hit.exists(), "{name:?} escaped the workspace");
    }
}

#[test]
fn a_scoped_run_sees_what_its_own_path_collides_with() {
    // Drive has `docs` and a decomposed `Cafe\u{301}`; the same folders are `Docs` and composed
    // `Caf\u{e9}` here. `push .` reported collisions, but `push Docs` created a second folder.
    let server = Server::start(|r, _| match (r.method.as_str(), r.path.as_str()) {
        ("GET", "/changes/startPageToken") => Reply::json(json!({ "startPageToken": "T" })),
        ("GET", "/files/ROOT") => Reply::json(file("ROOT", "root", "", true)),
        ("GET", "/files") => {
            let mut files = vec![
                file("D", "docs", "ROOT", true),
                file("S", "sub", "D", true),
                file("C", "Cafe\u{301}", "ROOT", true),
                file("P", "plain", "ROOT", true),
            ];
            let q = r.query("q").unwrap_or_default();
            if q != "trashed = false" {
                files.retain(|f| q.contains(f["parents"][0].as_str().unwrap()));
            }
            Reply::json(json!({ "files": files }))
        }
        _ => Reply::status(404),
    });
    let dir = Dir::new();
    let root = dunce::canonicalize(&dir.0).unwrap();
    for d in [".gd", "Docs/sub", "Caf\u{e9}", "plain"] {
        std::fs::create_dir_all(root.join(d)).unwrap();
    }
    std::fs::write(root.join(".gd/config.json"), b"{}").unwrap();
    for f in [
        "Docs/a.txt",
        "Docs/sub/b.txt",
        "Caf\u{e9}/c.txt",
        "plain/d.txt",
    ] {
        std::fs::write(root.join(f), b"x").unwrap();
    }
    let ws = Workspace {
        root,
        config: config(),
    };
    if !case_insensitive_fs(&ws) {
        return; // these are different folders on such a filesystem
    }
    let drive = server.drive();
    let cache = Cache::open(Path::new(":memory:")).unwrap();
    let opts = SyncOpts {
        path: ".".into(),
        force: false,
        no_prompt: true,
        threads: 1,
        refresh: true,
        fast: false,
        verify: false,
        delete: false,
        dry_run: false,
        skip_conflicts: false,
    };
    let plan = |rel: &str| {
        let snap = snapshot(&ws, &drive, &cache, &ws.root.join(rel), rel, &opts).unwrap();
        sync::plan_push(&snap.local, &snap.remote, false, &snap.collisions)
    };
    for rel in ["Docs", "Docs/sub", "Docs/a.txt", "Caf\u{e9}"] {
        let plan = plan(rel);
        assert!(plan.actions.is_empty(), "{rel}: {:?}", plan.actions);
        assert!(!plan.conflicts.is_empty(), "{rel}");
        assert!(plan
            .conflicts
            .iter()
            .all(|c| c.reason == sync::Reason::CaseCollision));
    }
    let plain = plan("plain");
    assert!(plain.conflicts.is_empty());
    assert!(
        matches!(&plain.actions[..], [sync::Action::Upload { path, .. }] if path == "plain/d.txt")
    );
}
