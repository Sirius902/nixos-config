use std::fs;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpStream;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, UNIX_EPOCH};

use savesync_core::manifest::{FileEntry, Manifest, sha256_hex};

fn client_bin() -> PathBuf {
    if let Ok(p) = std::env::var("SAVESYNC_CLIENT_BIN") {
        return PathBuf::from(p);
    }
    PathBuf::from(env!("CARGO_BIN_EXE_savesync"))
}

fn server_bin() -> PathBuf {
    if let Ok(p) = std::env::var("SAVESYNC_SERVER_BIN") {
        return PathBuf::from(p);
    }
    let client = client_bin();
    client
        .parent()
        .expect("client bin has parent dir")
        .join("savesync-server")
}

struct TestServer {
    child: Child,
    port: u16,
    config_path: PathBuf,
    logs: Arc<Mutex<String>>,
    log_thread: Option<JoinHandle<()>>,
}

impl TestServer {
    fn start(dir: &Path, data_dir: PathBuf, tokens_path: &Path) -> Self {
        let config_path = dir.join("server.toml");
        fs::write(
            &config_path,
            format!(
                r#"
data_dir = {data:?}
listen_addr = "127.0.0.1:0"
port = 0
allowed_hosts = ["127.0.0.1:0"]
min_free_bytes = 0

[auth]
tokens_file = {tokens:?}

[retention]
keep_revisions = 1
keep_days = 0
keep_conflict_days = 0
blob_grace_secs = 0
"#,
                data = data_dir,
                tokens = tokens_path,
            ),
        )
        .unwrap();

        let mut child = Command::new(server_bin())
            .args(["serve", "--config"])
            .arg(&config_path)
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .expect("spawn savesync-server");

        let stderr = child.stderr.take().unwrap();
        let mut reader = BufReader::new(stderr);
        let mut line = String::new();
        let port = loop {
            line.clear();
            let n = reader.read_line(&mut line).unwrap();
            assert!(n > 0, "savesync-server exited before listening");
            if let Some(rest) = line.trim().strip_prefix("savesync-server: listening on ") {
                let addr: std::net::SocketAddr = rest.parse().unwrap();
                break addr.port();
            }
        };

        // Capture and forward remaining stderr in background for assertions/debugging.
        let logs = Arc::new(Mutex::new(String::new()));
        let logs_bg = Arc::clone(&logs);
        let log_thread = std::thread::spawn(move || {
            let mut sink = String::new();
            while reader.read_line(&mut sink).unwrap_or(0) > 0 {
                if let Ok(mut buf) = logs_bg.lock() {
                    buf.push_str(&sink);
                }
                eprint!("[srv] {sink}");
                sink.clear();
            }
        });

        Self {
            child,
            port,
            config_path,
            logs,
            log_thread: Some(log_thread),
        }
    }

    fn url(&self) -> String {
        format!("http://127.0.0.1:{}", self.port)
    }

    fn stop(mut self) -> String {
        unsafe {
            libc::kill(self.child.id() as libc::pid_t, libc::SIGTERM);
        }
        let _ = self.child.wait();
        if let Some(h) = self.log_thread.take() {
            let _ = h.join();
        }
        self.logs.lock().map(|g| g.clone()).unwrap_or_default()
    }
}

impl Drop for TestServer {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        if let Some(h) = self.log_thread.take() {
            let _ = h.join();
        }
    }
}

fn write_token_file(path: &Path, token: &str) {
    fs::write(path, format!("{token}\n")).unwrap();
    fs::set_permissions(path, fs::Permissions::from_mode(0o600)).unwrap();
}

fn write_client_config(cfg_path: &Path, server_url: &str, token_path: &Path, game_dir: &Path) {
    fs::write(
        cfg_path,
        format!(
            r#"
server_url = {url:?}
token_file = {tok:?}
ui = "none"

[games.oblivion.roots.saves]
path = {dir:?}
include = ["**/*"]
exclude = ["*.bak", "*.tmp"]
"#,
            url = server_url,
            tok = token_path,
            dir = game_dir,
        ),
    )
    .unwrap();
}

fn run_client(
    cfg: &Path,
    state: &Path,
    args: &[&str],
    envs: &[(&str, &str)],
) -> std::process::Output {
    let mut cmd = Command::new(client_bin());
    cmd.arg("--config").arg(cfg).arg("--state-dir").arg(state);
    cmd.args(args);
    for (k, v) in envs {
        cmd.env(k, v);
    }
    cmd.output().expect("execute savesync")
}

fn raw_http(port: u16, req: &str) -> String {
    let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
    stream
        .set_read_timeout(Some(Duration::from_secs(5)))
        .unwrap();
    stream.write_all(req.as_bytes()).unwrap();
    let mut out = String::new();
    let _ = stream.read_to_string(&mut out);
    out
}

#[test]
fn end_to_end_sync_conflict_recovery_migration_gc_and_security() {
    let root = tempfile::tempdir().unwrap();
    let data_a = root.path().join("srv-a-data");
    let tokens_file = root.path().join("tokens.json");
    let tok_a = "device-a-secret-token";
    let tok_b = "device-b-secret-token";
    fs::write(
        &tokens_file,
        serde_json::json!({
            "sirius-lee": sha256_hex(tok_a.as_bytes()),
            "steamdeck": sha256_hex(tok_b.as_bytes()),
        })
        .to_string(),
    )
    .unwrap();

    let srv_a_dir = root.path().join("srv-a");
    fs::create_dir_all(&srv_a_dir).unwrap();
    let srv_a = TestServer::start(&srv_a_dir, data_a.clone(), &tokens_file);

    // 1. Security middleware checks (DNS rebinding, CSRF, missing client header, auth, /healthz).
    let rebind = raw_http(
        srv_a.port,
        "GET /api/v1/whoami HTTP/1.1\r\nHost: evil.com:8420\r\nX-Savesync-Client: 1\r\nConnection: close\r\n\r\n",
    );
    assert!(rebind.starts_with("HTTP/1.1 421 "), "unexpected: {rebind}");

    let csrf = raw_http(
        srv_a.port,
        &format!(
            "GET /api/v1/whoami HTTP/1.1\r\nHost: 127.0.0.1:{}\r\nOrigin: http://evil.com\r\nX-Savesync-Client: 1\r\nAuthorization: Bearer {tok_a}\r\nConnection: close\r\n\r\n",
            srv_a.port
        ),
    );
    assert!(csrf.starts_with("HTTP/1.1 403 "), "unexpected: {csrf}");

    let no_client_hdr = raw_http(
        srv_a.port,
        &format!(
            "GET /api/v1/whoami HTTP/1.1\r\nHost: 127.0.0.1:{}\r\nAuthorization: Bearer {tok_a}\r\nConnection: close\r\n\r\n",
            srv_a.port
        ),
    );
    assert!(
        no_client_hdr.starts_with("HTTP/1.1 403 "),
        "unexpected: {no_client_hdr}"
    );

    let bad_tok = raw_http(
        srv_a.port,
        &format!(
            "GET /api/v1/whoami HTTP/1.1\r\nHost: 127.0.0.1:{}\r\nX-Savesync-Client: 1\r\nAuthorization: Bearer wrong\r\nConnection: close\r\n\r\n",
            srv_a.port
        ),
    );
    assert!(
        bad_tok.starts_with("HTTP/1.1 401 "),
        "unexpected: {bad_tok}"
    );

    let bad_ct = raw_http(
        srv_a.port,
        &format!(
            "POST /api/v1/blobs/missing HTTP/1.1\r\nHost: 127.0.0.1:{}\r\nX-Savesync-Client: 1\r\nAuthorization: Bearer {tok_a}\r\nContent-Type: text/plain\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{{}}",
            srv_a.port
        ),
    );
    assert!(bad_ct.starts_with("HTTP/1.1 415 "), "unexpected: {bad_ct}");

    let health = raw_http(
        srv_a.port,
        &format!(
            "GET /healthz HTTP/1.1\r\nHost: 127.0.0.1:{}\r\nConnection: close\r\n\r\n",
            srv_a.port
        ),
    );
    assert!(
        health.starts_with("HTTP/1.1 200 ")
            && health.contains("\"ok\"")
            && !health.contains("repo_id")
    );

    // Set up Device A & Device B.
    let tok_a_path = root.path().join("tok-a");
    let tok_b_path = root.path().join("tok-b");
    write_token_file(&tok_a_path, tok_a);
    write_token_file(&tok_b_path, tok_b);

    let saves_a = root.path().join("dev-a/Saves");
    let saves_b = root.path().join("dev-b/Saves");
    fs::create_dir_all(&saves_a).unwrap();
    fs::create_dir_all(&saves_b).unwrap();

    let state_a = root.path().join("state-a");
    let state_b = root.path().join("state-b");
    let cfg_a = root.path().join("cfg-a.toml");
    let cfg_b = root.path().join("cfg-b.toml");
    write_client_config(&cfg_a, &srv_a.url(), &tok_a_path, &saves_a);
    write_client_config(&cfg_b, &srv_a.url(), &tok_b_path, &saves_b);

    // 2. Device A creates saves with explicit mtime + excluded .bak, runs game, pushes.
    let ess_a = saves_a.join("Save 1.ess");
    let obse_a = saves_a.join("Save 1.obse");
    fs::write(&ess_a, b"oblivion-ess-v1").unwrap();
    fs::write(&obse_a, b"oblivion-obse-v1").unwrap();
    fs::write(saves_a.join("Save 1.bak"), b"ignored-bak").unwrap();
    let pinned_mtime = UNIX_EPOCH + Duration::from_secs(1_700_000_123);
    fs::OpenOptions::new()
        .write(true)
        .open(&ess_a)
        .unwrap()
        .set_modified(pinned_mtime)
        .unwrap();
    fs::OpenOptions::new()
        .write(true)
        .open(&obse_a)
        .unwrap()
        .set_modified(pinned_mtime)
        .unwrap();

    let out = run_client(&cfg_a, &state_a, &["run", "oblivion", "--", "true"], &[]);
    assert!(out.status.success(), "dev-a run failed: {:?}", out);
    assert!(
        out.stdout.is_empty(),
        "savesync run must keep stdout quiet: {:?}",
        String::from_utf8_lossy(&out.stdout)
    );

    // 3. Device B pulls cleanly, verifies exact bytes + exact mtime + no .bak + pull summary.
    let out = run_client(&cfg_b, &state_b, &["pull", "oblivion"], &[]);
    assert!(out.status.success(), "dev-b pull failed: {:?}", out);
    let pull_stdout = String::from_utf8_lossy(&out.stdout);
    assert!(
        pull_stdout.contains("oblivion: pulled ")
            && pull_stdout.contains("saves/Save 1.ess")
            && pull_stdout.contains("2 files changed, 2 added (2 total)"),
        "unexpected pull summary: {pull_stdout}"
    );
    let noop_pull = run_client(&cfg_b, &state_b, &["pull", "oblivion"], &[]);
    assert!(noop_pull.status.success());
    assert!(
        String::from_utf8_lossy(&noop_pull.stdout).contains("oblivion: already up to date ("),
        "unexpected noop pull summary: {}",
        String::from_utf8_lossy(&noop_pull.stdout)
    );
    assert_eq!(
        fs::read(saves_b.join("Save 1.ess")).unwrap(),
        b"oblivion-ess-v1"
    );
    assert_eq!(
        fs::read(saves_b.join("Save 1.obse")).unwrap(),
        b"oblivion-obse-v1"
    );
    assert!(!saves_b.join("Save 1.bak").exists());
    let mtime_b = fs::metadata(saves_b.join("Save 1.ess"))
        .unwrap()
        .modified()
        .unwrap()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_secs();
    assert_eq!(mtime_b, 1_700_000_123);

    // 4. Case-only rename + subdir deletion + empty dir pruning.
    let sub_a = saves_a.join("slotdir");
    fs::create_dir_all(&sub_a).unwrap();
    fs::write(sub_a.join("Foo.ess"), b"case-test").unwrap();
    assert!(
        run_client(&cfg_a, &state_a, &["push", "oblivion"], &[])
            .status
            .success()
    );
    assert!(
        run_client(&cfg_b, &state_b, &["pull", "oblivion"], &[])
            .status
            .success()
    );
    assert!(saves_b.join("slotdir/Foo.ess").is_file());

    fs::rename(sub_a.join("Foo.ess"), sub_a.join("foo.ess")).unwrap();
    assert!(
        run_client(&cfg_a, &state_a, &["push", "oblivion"], &[])
            .status
            .success()
    );
    assert!(
        run_client(&cfg_b, &state_b, &["pull", "oblivion"], &[])
            .status
            .success()
    );
    assert_eq!(
        fs::read(saves_b.join("slotdir/foo.ess")).unwrap(),
        b"case-test"
    );

    fs::remove_file(sub_a.join("foo.ess")).unwrap();
    assert!(
        run_client(&cfg_a, &state_a, &["push", "oblivion"], &[])
            .status
            .success()
    );
    assert!(
        run_client(&cfg_b, &state_b, &["pull", "oblivion"], &[])
            .status
            .success()
    );
    assert!(
        !saves_b.join("slotdir").exists(),
        "empty subdir should be pruned"
    );

    // 5. Concurrent conflict: both A and B edit without syncing; A pushes, B conflicts -> Keep Local.
    fs::write(&ess_a, b"from-device-a").unwrap();
    fs::write(saves_b.join("Save 1.ess"), b"from-device-b").unwrap();
    let push_a_out = run_client(&cfg_a, &state_a, &["push", "oblivion"], &[]);
    assert!(push_a_out.status.success());
    let push_a_str = String::from_utf8_lossy(&push_a_out.stdout);
    assert!(
        push_a_str.contains("oblivion: pushed ")
            && push_a_str.contains("  ~ ")
            && push_a_str.contains("saves/Save 1.ess")
            && push_a_str.contains("1 file changed, 1 modified (2 total)"),
        "unexpected push summary: {push_a_str}"
    );
    let noop_push = run_client(&cfg_a, &state_a, &["push", "oblivion"], &[]);
    assert!(noop_push.status.success());
    assert!(
        String::from_utf8_lossy(&noop_push.stdout).contains("oblivion: already up to date ("),
        "unexpected noop push summary: {}",
        String::from_utf8_lossy(&noop_push.stdout)
    );
    let out = run_client(
        &cfg_b,
        &state_b,
        &["push", "oblivion"],
        &[("SAVESYNC_TEST_CONFLICT", "keep_local")],
    );
    assert!(
        out.status.success(),
        "conflict keep_local failed: {:?}",
        out
    );
    assert!(
        String::from_utf8_lossy(&out.stdout).contains("oblivion: pushed "),
        "keep_local should print pushed summary: {}",
        String::from_utf8_lossy(&out.stdout)
    );
    assert!(
        run_client(&cfg_a, &state_a, &["pull", "oblivion"], &[])
            .status
            .success()
    );
    assert_eq!(fs::read(&ess_a).unwrap(), b"from-device-b");

    // Verify conflict revision was durably recorded in log AND can be restored.
    let log = run_client(&cfg_a, &state_a, &["log", "oblivion"], &[]);
    let log_str = String::from_utf8_lossy(&log.stdout);
    assert!(
        log_str.contains("[conflict]"),
        "expected conflict entry in log: {log_str}"
    );
    assert!(log_str.contains("[main]"));

    // Restore an older main revision (before Device B won) and confirm Device A got "from-device-a".
    let prev_main_rev = log_str
        .lines()
        .find(|l| l.contains("[main]") && l.contains("sirius-lee"))
        .unwrap()
        .split_whitespace()
        .next()
        .unwrap()
        .to_owned();
    let res = run_client(
        &cfg_a,
        &state_a,
        &["restore", "oblivion", &prev_main_rev],
        &[],
    );
    assert!(res.status.success(), "restore failed: {:?}", res);
    assert_eq!(fs::read(&ess_a).unwrap(), b"from-device-a");

    // Restoring marks local dirty relative to server head; pushing commits the restored save.
    let status_out = run_client(&cfg_a, &state_a, &["status", "oblivion"], &[]);
    assert!(String::from_utf8_lossy(&status_out.stdout).contains("[DIRTY]"));

    // Conflict with Use Server: Device B pushes a newer save while A holds the restored save.
    fs::write(saves_b.join("Save 1.ess"), b"from-device-b-v2").unwrap();
    assert!(
        run_client(&cfg_b, &state_b, &["push", "oblivion"], &[])
            .status
            .success()
    );
    let res = run_client(
        &cfg_a,
        &state_a,
        &["pull", "oblivion"],
        &[("SAVESYNC_TEST_CONFLICT", "use_server")],
    );
    assert!(
        res.status.success(),
        "conflict use_server failed: {:?}",
        res
    );
    assert!(
        String::from_utf8_lossy(&res.stdout).contains("oblivion: pulled "),
        "use_server should print pulled summary: {}",
        String::from_utf8_lossy(&res.stdout)
    );
    assert_eq!(fs::read(&ess_a).unwrap(), b"from-device-b-v2");

    // 5b. Advisory lease warning when Device A is still running.
    let mut running_a = Command::new(client_bin())
        .arg("--config")
        .arg(&cfg_a)
        .arg("--state-dir")
        .arg(&state_a)
        .args(["run", "oblivion", "--", "sleep", "30"])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    // Poll until lease appears in `status`.
    let mut lease_seen = false;
    for _ in 0..50 {
        let st = run_client(&cfg_b, &state_b, &["status", "oblivion"], &[]);
        if String::from_utf8_lossy(&st.stdout).contains("ACTIVE LEASE") {
            lease_seen = true;
            break;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    assert!(lease_seen, "expected ACTIVE LEASE in status output");
    let blocked = run_client(&cfg_b, &state_b, &["run", "oblivion", "--", "true"], &[]);
    assert!(
        !blocked.status.success(),
        "lease warning should default to cancel"
    );
    let override_lease = run_client(
        &cfg_b,
        &state_b,
        &["run", "oblivion", "--", "true"],
        &[("SAVESYNC_TEST_LEASE", "continue")],
    );
    assert!(override_lease.status.success());
    let _ = running_a.kill();
    let _ = running_a.wait();

    // 6. Mass-deletion guard refuses non-interactive wipe of all saves.
    fs::remove_file(&ess_a).unwrap();
    fs::remove_file(&obse_a).unwrap();
    let flush_out = run_client(&cfg_a, &state_a, &["--non-interactive", "flush"], &[]);
    assert!(flush_out.status.success());
    // Server must STILL have the saves intact!
    let b_pull = run_client(&cfg_b, &state_b, &["pull", "oblivion"], &[]);
    assert!(b_pull.status.success());
    assert_eq!(
        fs::read(saves_b.join("Save 1.ess")).unwrap(),
        b"from-device-b-v2"
    );
    // Restore A's local files cleanly.
    fs::write(&ess_a, b"from-device-b-v2").unwrap();
    fs::write(&obse_a, b"oblivion-obse-v1").unwrap();

    // 7. Offline gameplay -> flush --non-interactive pushes cleanly!
    fs::write(&ess_a, b"offline-session-save").unwrap();
    let flush_ok = run_client(&cfg_a, &state_a, &["--non-interactive", "flush"], &[]);
    assert!(flush_ok.status.success(), "flush failed: {:?}", flush_ok);
    let flush_str = String::from_utf8_lossy(&flush_ok.stdout);
    assert!(
        flush_str.contains("oblivion: pushed ") && flush_str.contains("saves/Save 1.ess"),
        "unexpected flush summary: {flush_str}"
    );
    let noop_flush = run_client(&cfg_a, &state_a, &["flush"], &[]);
    assert!(noop_flush.status.success());
    assert_eq!(
        String::from_utf8_lossy(&noop_flush.stdout).trim(),
        "Nothing to flush."
    );
    assert!(
        run_client(&cfg_b, &state_b, &["pull", "oblivion"], &[])
            .status
            .success()
    );
    assert_eq!(
        fs::read(saves_b.join("Save 1.ess")).unwrap(),
        b"offline-session-save"
    );

    // 8. Crash recovery: simulate interrupted apply with torn local .ess/.obse + .applying.json.
    fs::write(&ess_a, b"TORN-HALF-WRITTEN").unwrap();
    let backup_dir = root.path().join("fake-backup");
    fs::create_dir_all(backup_dir.join("saves")).unwrap();
    fs::write(backup_dir.join("saves/Save 1.ess"), b"offline-session-save").unwrap();
    fs::write(backup_dir.join("saves/Save 1.obse"), b"oblivion-obse-v1").unwrap();
    let mut target_m = Manifest::default();
    target_m.files.insert(
        "saves/Save 1.ess".into(),
        FileEntry {
            sha256: sha256_hex(b"offline-session-save"),
            size: b"offline-session-save".len() as u64,
            mtime_ns: 1_700_000_200_000_000_000,
        },
    );
    target_m.files.insert(
        "saves/Save 1.obse".into(),
        FileEntry {
            sha256: sha256_hex(b"oblivion-obse-v1"),
            size: b"oblivion-obse-v1".len() as u64,
            mtime_ns: 1_700_000_200_000_000_000,
        },
    );
    let st_json: serde_json::Value =
        serde_json::from_str(&fs::read_to_string(state_a.join("state/oblivion.json")).unwrap())
            .unwrap();
    let journal = serde_json::json!({
        "repo_id": st_json["repo_id"],
        "target_rev": st_json["base_rev"],
        "target_manifest": target_m,
        "backup_dir": backup_dir,
    });
    fs::write(
        state_a.join("state/oblivion.applying.json"),
        serde_json::to_vec(&journal).unwrap(),
    )
    .unwrap();
    let rec = run_client(&cfg_a, &state_a, &["pull", "oblivion"], &[]);
    assert!(rec.status.success(), "crash recovery failed: {:?}", rec);
    assert_eq!(fs::read(&ess_a).unwrap(), b"offline-session-save");
    assert!(!state_a.join("state/oblivion.applying.json").exists());

    // 9. Server GC (never prunes head_rev, reclaims old unreferenced blobs).
    let gc_out = Command::new(server_bin())
        .args(["gc", "--config"])
        .arg(&srv_a.config_path)
        .output()
        .unwrap();
    assert!(gc_out.status.success(), "gc failed: {:?}", gc_out);
    let gc_stderr = String::from_utf8_lossy(&gc_out.stderr);
    assert!(
        gc_stderr.contains("gc complete"),
        "expected structured gc log: {gc_stderr}"
    );

    // 10. Server migration: backup-db + copy blobs to fresh server instance B -> seamless sync!
    let data_b = root.path().join("srv-b-data");
    fs::create_dir_all(&data_b).unwrap();
    let bak_out = Command::new(server_bin())
        .args(["backup-db", "--config"])
        .arg(&srv_a.config_path)
        .arg("--dest")
        .arg(data_b.join("db.sqlite"))
        .output()
        .unwrap();
    assert!(bak_out.status.success(), "backup-db failed: {:?}", bak_out);
    let bak_stderr = String::from_utf8_lossy(&bak_out.stderr);
    assert!(
        bak_stderr.contains("backup-db complete"),
        "expected structured backup-db log: {bak_stderr}"
    );
    copy_dir_recursive(&data_a.join("blobs"), &data_b.join("blobs"));
    let srv_a_logs = srv_a.stop();
    for needle in [
        "server configured",
        "auth rejected",
        "checkin game=oblivion",
        "lease acquired game=oblivion",
        "lease override game=oblivion",
        "lease released game=oblivion",
        "blobs check device=",
        "commit game=oblivion",
        "conflict game=oblivion",
        "revision fetched game=oblivion",
        "shutting down gracefully",
    ] {
        assert!(
            srv_a_logs.contains(needle),
            "missing expected server log {needle:?} in:\n{srv_a_logs}"
        );
    }
    assert!(
        !srv_a_logs.contains(tok_a) && !srv_a_logs.contains(tok_b),
        "bearer tokens must never appear in server logs"
    );

    let srv_b_dir = root.path().join("srv-b");
    fs::create_dir_all(&srv_b_dir).unwrap();
    let srv_b = TestServer::start(&srv_b_dir, data_b, &tokens_file);

    write_client_config(&cfg_a, &srv_b.url(), &tok_a_path, &saves_a);
    write_client_config(&cfg_b, &srv_b.url(), &tok_b_path, &saves_b);

    fs::write(&ess_a, b"after-migration-to-hee-ho").unwrap();
    let post_mig = run_client(&cfg_a, &state_a, &["push", "oblivion"], &[]);
    assert!(
        post_mig.status.success(),
        "post-migration push failed: {:?}",
        post_mig
    );
    let post_mig_b = run_client(&cfg_b, &state_b, &["pull", "oblivion"], &[]);
    assert!(post_mig_b.status.success());
    assert_eq!(
        fs::read(saves_b.join("Save 1.ess")).unwrap(),
        b"after-migration-to-hee-ho"
    );
    srv_b.stop();

    // 11. Mismatched repo_id refusal on a brand-new wiped server, then Proceed reset on pull & push.
    let data_c = root.path().join("srv-c-data");
    let srv_c_dir = root.path().join("srv-c");
    fs::create_dir_all(&srv_c_dir).unwrap();
    let srv_c = TestServer::start(&srv_c_dir, data_c, &tokens_file);
    write_client_config(&cfg_a, &srv_c.url(), &tok_a_path, &saves_a);
    let mismatch = run_client(&cfg_a, &state_a, &["pull", "oblivion"], &[]);
    assert!(!mismatch.status.success(), "repo_id mismatch must abort!");

    // Accepting repo_id mismatch on `push` resets local_state and enrolls cleanly on fresh server.
    let mismatch_push = run_client(
        &cfg_a,
        &state_a,
        &["push", "oblivion"],
        &[("SAVESYNC_TEST_REPO_MISMATCH", "proceed")],
    );
    assert!(
        mismatch_push.status.success(),
        "repo_id mismatch proceed on push failed: {:?}",
        mismatch_push
    );

    // 12. Push mass-deletion guard refuses wiping server non-interactively,
    //     and conflict Abort exits non-zero.
    fs::remove_file(&ess_a).unwrap();
    fs::remove_file(&obse_a).unwrap();
    let wipe_push = run_client(
        &cfg_a,
        &state_a,
        &["--non-interactive", "push", "oblivion"],
        &[],
    );
    assert!(
        !wipe_push.status.success(),
        "push must refuse mass-deletion without confirmation"
    );
    // Restore A's files via pull -> conflict abort on B must exit non-zero.
    write_client_config(&cfg_b, &srv_c.url(), &tok_b_path, &saves_b);
    fs::write(&ess_a, b"srv-c-v1").unwrap();
    fs::write(&obse_a, b"oblivion-obse-v1").unwrap();
    assert!(
        run_client(&cfg_a, &state_a, &["push", "oblivion"], &[])
            .status
            .success()
    );
    fs::write(saves_b.join("Save 1.ess"), b"diverged-b").unwrap();
    let abort_push = run_client(
        &cfg_b,
        &state_b,
        &["--non-interactive", "push", "oblivion"],
        &[("SAVESYNC_TEST_REPO_MISMATCH", "proceed")],
    );
    assert!(
        !abort_push.status.success(),
        "aborted conflict on push must exit non-zero"
    );

    // 13. Fresh device `restore` to older rev stays [DIRTY] and does not silently clobber on pull.
    fs::write(&ess_a, b"srv-c-v2").unwrap();
    assert!(
        run_client(&cfg_a, &state_a, &["push", "oblivion"], &[])
            .status
            .success()
    );
    let log_c = run_client(&cfg_a, &state_a, &["log", "oblivion"], &[]);
    let log_c_str = String::from_utf8_lossy(&log_c.stdout);
    let revs: Vec<&str> = log_c_str
        .lines()
        .filter(|l| l.contains("[main]"))
        .filter_map(|l| l.split_whitespace().next())
        .collect();
    assert!(
        revs.len() >= 2,
        "expected at least 2 main revs: {log_c_str}"
    );
    let older_rev = revs[1];

    let saves_c = root.path().join("dev-c/Saves");
    let state_c = root.path().join("state-c");
    let cfg_c = root.path().join("cfg-c.toml");
    fs::create_dir_all(&saves_c).unwrap();
    write_client_config(&cfg_c, &srv_c.url(), &tok_a_path, &saves_c);
    let fresh_restore = run_client(&cfg_c, &state_c, &["restore", "oblivion", older_rev], &[]);
    assert!(
        fresh_restore.status.success(),
        "fresh device restore failed: {:?}",
        fresh_restore
    );
    assert_eq!(fs::read(saves_c.join("Save 1.ess")).unwrap(), b"srv-c-v1");
    let st_c = run_client(&cfg_c, &state_c, &["status", "oblivion"], &[]);
    assert!(
        String::from_utf8_lossy(&st_c.stdout).contains("[DIRTY]"),
        "fresh restore must remain dirty relative to head: {}",
        String::from_utf8_lossy(&st_c.stdout)
    );

    // 14. Offline crash recovery leaves state/<game>.json untouched when legacy journal omits pre_state.
    fs::write(saves_c.join("Save 1.ess"), b"TORN-OFFLINE").unwrap();
    let off_backup = root.path().join("offline-backup");
    fs::create_dir_all(off_backup.join("saves")).unwrap();
    fs::write(off_backup.join("saves/Save 1.ess"), b"srv-c-v1").unwrap();
    fs::write(off_backup.join("saves/Save 1.obse"), b"oblivion-obse-v1").unwrap();
    let mut bak_m = Manifest::default();
    bak_m.files.insert(
        "saves/Save 1.ess".into(),
        FileEntry {
            sha256: sha256_hex(b"srv-c-v1"),
            size: b"srv-c-v1".len() as u64,
            mtime_ns: 1_700_000_200_000_000_000,
        },
    );
    bak_m.files.insert(
        "saves/Save 1.obse".into(),
        FileEntry {
            sha256: sha256_hex(b"oblivion-obse-v1"),
            size: b"oblivion-obse-v1".len() as u64,
            mtime_ns: 1_700_000_200_000_000_000,
        },
    );
    fs::write(
        off_backup.join(".manifest.json"),
        serde_json::to_vec(&bak_m).unwrap(),
    )
    .unwrap();
    let st_c_before = fs::read_to_string(state_c.join("state/oblivion.json")).unwrap();
    let st_c_val: serde_json::Value = serde_json::from_str(&st_c_before).unwrap();
    let off_journal = serde_json::json!({
        "repo_id": st_c_val["repo_id"],
        "target_rev": revs[0],
        "target_manifest": bak_m,
        "backup_dir": off_backup,
    });
    fs::write(
        state_c.join("state/oblivion.applying.json"),
        serde_json::to_vec(&off_journal).unwrap(),
    )
    .unwrap();
    // Point cfg_c at an unreachable port so recovery takes the offline rollback path.
    let cfg_c_off = root.path().join("cfg-c-off.toml");
    write_client_config(&cfg_c_off, "http://127.0.0.1:1", &tok_a_path, &saves_c);
    let _ = run_client(
        &cfg_c_off,
        &state_c,
        &["run", "oblivion", "--", "true"],
        &[("SAVESYNC_TEST_OFFLINE", "play_offline")],
    );
    assert_eq!(fs::read(saves_c.join("Save 1.ess")).unwrap(), b"srv-c-v1");
    assert!(!state_c.join("state/oblivion.applying.json").exists());
    // base_manifest must still be head (srv-c-v2), NOT overwritten with restored srv-c-v1!
    let st_c_after = run_client(&cfg_c, &state_c, &["status", "oblivion"], &[]);
    assert!(
        String::from_utf8_lossy(&st_c_after.stdout).contains("[DIRTY]"),
        "offline rollback corrupted base_manifest: {}",
        String::from_utf8_lossy(&st_c_after.stdout)
    );

    // 14b. Crash between save_local_state and clear_applying_journal completes forward offline
    //      without reverting disk to the old pre-apply backup.
    fs::write(saves_c.join("Save 1.ess"), b"srv-c-v2").unwrap();
    let mut target_v2 = Manifest::default();
    target_v2.files.insert(
        "saves/Save 1.ess".into(),
        FileEntry {
            sha256: sha256_hex(b"srv-c-v2"),
            size: b"srv-c-v2".len() as u64,
            mtime_ns: 1_700_000_300_000_000_000,
        },
    );
    target_v2.files.insert(
        "saves/Save 1.obse".into(),
        FileEntry {
            sha256: sha256_hex(b"oblivion-obse-v1"),
            size: b"oblivion-obse-v1".len() as u64,
            mtime_ns: 1_700_000_300_000_000_000,
        },
    );
    let post_state_v2 = serde_json::json!({
        "repo_id": st_c_val["repo_id"],
        "base_rev": revs[0],
        "base_manifest": target_v2,
        "pending_offline": false,
    });
    fs::write(
        state_c.join("state/oblivion.json"),
        serde_json::to_vec(&post_state_v2).unwrap(),
    )
    .unwrap();
    let fwd_journal = serde_json::json!({
        "repo_id": st_c_val["repo_id"],
        "target_rev": revs[0],
        "target_manifest": target_v2,
        "backup_dir": off_backup,
        "pre_state": { "kind": "present", "state": st_c_val },
        "post_state": post_state_v2,
    });
    fs::write(
        state_c.join("state/oblivion.applying.json"),
        serde_json::to_vec(&fwd_journal).unwrap(),
    )
    .unwrap();
    let fwd_res = run_client(
        &cfg_c_off,
        &state_c,
        &["run", "oblivion", "--", "true"],
        &[("SAVESYNC_TEST_OFFLINE", "play_offline")],
    );
    assert!(
        fwd_res.status.success(),
        "offline forward crash recovery failed: {:?}",
        fwd_res
    );
    assert_eq!(
        fs::read(saves_c.join("Save 1.ess")).unwrap(),
        b"srv-c-v2",
        "offline recovery must keep completed target instead of regressing to old backup"
    );
    assert!(!state_c.join("state/oblivion.applying.json").exists());

    // 14c. Offline rollback with recorded pre_state restores state/<game>.json to match backup_dir.
    fs::write(saves_c.join("Save 1.ess"), b"TORN-WITH-PRESTATE").unwrap();
    fs::write(
        state_c.join("state/oblivion.applying.json"),
        serde_json::to_vec(&fwd_journal).unwrap(),
    )
    .unwrap();
    let rb_res = run_client(
        &cfg_c_off,
        &state_c,
        &["run", "oblivion", "--", "true"],
        &[("SAVESYNC_TEST_OFFLINE", "play_offline")],
    );
    assert!(
        rb_res.status.success(),
        "offline pre_state rollback failed: {:?}",
        rb_res
    );
    assert_eq!(fs::read(saves_c.join("Save 1.ess")).unwrap(), b"srv-c-v1");
    assert!(!state_c.join("state/oblivion.applying.json").exists());
    let st_c_restored: serde_json::Value =
        serde_json::from_str(&fs::read_to_string(state_c.join("state/oblivion.json")).unwrap())
            .unwrap();
    assert_eq!(
        st_c_restored["pending_offline"], st_c_val["pending_offline"],
        "offline rollback must restore recorded pre_state"
    );

    // 15. SAVESYNC_DISABLE=1 bypasses config loading even if config is missing.
    let disabled = Command::new(client_bin())
        .args([
            "--config",
            "/nonexistent/savesync-config.toml",
            "run",
            "oblivion",
            "--",
            "true",
        ])
        .env("SAVESYNC_DISABLE", "1")
        .output()
        .unwrap();
    assert!(
        disabled.status.success(),
        "SAVESYNC_DISABLE=1 must succeed even without config.toml: {:?}",
        disabled
    );

    srv_c.stop();
}

struct GameRules<'a> {
    version: u32,
    include: &'a [&'a str],
    exclude: &'a [&'a str],
}

fn write_game_config(
    cfg_path: &Path,
    server_url: &str,
    token_path: &Path,
    game_id: &str,
    game_dir: &Path,
    rules: &GameRules<'_>,
) {
    let inc_toml: Vec<String> = rules.include.iter().map(|s| format!("{s:?}")).collect();
    let exc_toml: Vec<String> = rules.exclude.iter().map(|s| format!("{s:?}")).collect();
    fs::write(
        cfg_path,
        format!(
            r#"
server_url = {url:?}
token_file = {tok:?}
ui = "none"

[games.{game}]
rules_version = {rv}

[games.{game}.roots.saves]
path = {dir:?}
include = [{inc}]
exclude = [{exc}]
"#,
            url = server_url,
            tok = token_path,
            game = game_id,
            rv = rules.version,
            dir = game_dir,
            inc = inc_toml.join(", "),
            exc = exc_toml.join(", "),
        ),
    )
    .unwrap();
}

#[test]
fn rules_version_shrink_grow_restore_crash_and_skew_guards() {
    let root = tempfile::tempdir().unwrap();
    let data = root.path().join("srv-data");
    let tokens_file = root.path().join("tokens.json");
    let tok_a = "rules-dev-a-token";
    let tok_b = "rules-dev-b-token";
    let tok_c = "rules-dev-c-token";
    fs::write(
        &tokens_file,
        serde_json::json!({
            "sirius-lee": sha256_hex(tok_a.as_bytes()),
            "steamdeck": sha256_hex(tok_b.as_bytes()),
            "nixtower": sha256_hex(tok_c.as_bytes()),
        })
        .to_string(),
    )
    .unwrap();

    let srv_dir = root.path().join("srv");
    fs::create_dir_all(&srv_dir).unwrap();
    let srv = TestServer::start(&srv_dir, data, &tokens_file);

    let tok_a_path = root.path().join("tok-a");
    let tok_b_path = root.path().join("tok-b");
    let tok_c_path = root.path().join("tok-c");
    write_token_file(&tok_a_path, tok_a);
    write_token_file(&tok_b_path, tok_b);
    write_token_file(&tok_c_path, tok_c);

    // === Part A: Shrink (add Bash/** and steam_autocloud.vdf to exclude, bump rv 1 -> 2) ===
    let saves_a = root.path().join("ob-a/Saves");
    let saves_b = root.path().join("ob-b/Saves");
    let saves_c = root.path().join("ob-c/Saves");
    fs::create_dir_all(saves_a.join("Bash")).unwrap();
    fs::create_dir_all(&saves_b).unwrap();
    fs::create_dir_all(&saves_c).unwrap();

    let state_a = root.path().join("state-a");
    let state_b = root.path().join("state-b");
    let state_c = root.path().join("state-c");
    let cfg_a = root.path().join("ob-a.toml");
    let cfg_b = root.path().join("ob-b.toml");
    let cfg_c = root.path().join("ob-c.toml");

    let ob_v1 = GameRules {
        version: 1,
        include: &["**/*"],
        exclude: &["*.bak", "*.tmp"],
    };
    write_game_config(
        &cfg_a,
        &srv.url(),
        &tok_a_path,
        "oblivion",
        &saves_a,
        &ob_v1,
    );
    write_game_config(
        &cfg_b,
        &srv.url(),
        &tok_b_path,
        "oblivion",
        &saves_b,
        &ob_v1,
    );
    write_game_config(
        &cfg_c,
        &srv.url(),
        &tok_c_path,
        "oblivion",
        &saves_c,
        &ob_v1,
    );

    fs::write(saves_a.join("Save 1.ess"), b"ess-v1").unwrap();
    fs::write(saves_a.join("Bash/Table.dat"), b"sirius-bash-path").unwrap();
    fs::write(saves_a.join("steam_autocloud.vdf"), b"vdf-v1").unwrap();
    assert!(
        run_client(&cfg_a, &state_a, &["push", "oblivion"], &[])
            .status
            .success()
    );
    assert!(
        run_client(&cfg_b, &state_b, &["pull", "oblivion"], &[])
            .status
            .success()
    );
    assert!(
        run_client(&cfg_c, &state_c, &["pull", "oblivion"], &[])
            .status
            .success()
    );

    let log_v1 = run_client(&cfg_a, &state_a, &["log", "oblivion"], &[]);
    let rev_v1 = String::from_utf8_lossy(&log_v1.stdout)
        .lines()
        .next()
        .unwrap()
        .split_whitespace()
        .next()
        .unwrap()
        .to_owned();

    // Upgrade A and B to rv=2 (excluding Bash/** and steam_autocloud.vdf); keep C at rv=1.
    let ob_v2 = GameRules {
        version: 2,
        include: &["**/*"],
        exclude: &["*.bak", "*.tmp", "Bash/**", "steam_autocloud.vdf"],
    };
    write_game_config(
        &cfg_a,
        &srv.url(),
        &tok_a_path,
        "oblivion",
        &saves_a,
        &ob_v2,
    );
    write_game_config(
        &cfg_b,
        &srv.url(),
        &tok_b_path,
        "oblivion",
        &saves_b,
        &ob_v2,
    );
    fs::write(saves_b.join("Bash/Table.dat"), b"deck-bash-path").unwrap();

    // Status on A is clean (not [DIRTY]) and announces rules v1 -> v2.
    let st_a = run_client(&cfg_a, &state_a, &["status", "oblivion"], &[]);
    let st_a_str = String::from_utf8_lossy(&st_a.stdout);
    assert!(
        !st_a_str.contains("[DIRTY]") && st_a_str.contains("[rules v1 -> v2]"),
        "unexpected status on A: {st_a_str}"
    );

    // Non-interactive flush does not auto-push solely because of the new exclude rule.
    assert!(
        run_client(&cfg_a, &state_a, &["--non-interactive", "flush"], &[])
            .status
            .success()
    );
    let log_after_flush = run_client(&cfg_a, &state_a, &["log", "oblivion"], &[]);
    assert_eq!(
        String::from_utf8_lossy(&log_after_flush.stdout)
            .lines()
            .count(),
        1,
        "flush must not auto-commit a rules-only change"
    );

    // B pulling or restoring the v1 revision skips Bash/Table.dat and keeps deck-bash-path.
    fs::write(saves_b.join("Save 1.ess"), b"temp-b").unwrap();
    let res_b_v1 = run_client(&cfg_b, &state_b, &["restore", "oblivion", &rev_v1], &[]);
    assert!(
        res_b_v1.status.success(),
        "restore v1 on v2 client failed: {:?}",
        res_b_v1
    );
    assert_eq!(fs::read(saves_b.join("Save 1.ess")).unwrap(), b"ess-v1");
    assert_eq!(
        fs::read(saves_b.join("Bash/Table.dat")).unwrap(),
        b"deck-bash-path",
        "excluded local Bash/Table.dat must never be overwritten on restore"
    );

    // A pushes -> commits new immutable v2 snapshot (1 file, local Bash/Table.dat untouched).
    let push_v2 = run_client(&cfg_a, &state_a, &["push", "oblivion"], &[]);
    assert!(push_v2.status.success(), "v2 push failed: {:?}", push_v2);
    let push_v2_str = String::from_utf8_lossy(&push_v2.stdout);
    assert!(
        push_v2_str.contains("(rules v1 -> v2)")
            && push_v2_str.contains("  - ")
            && push_v2_str.contains("saves/Bash/Table.dat")
            && push_v2_str.contains("saves/steam_autocloud.vdf")
            && push_v2_str.contains("2 files changed, 2 deleted (1 total)"),
        "v2 shrink push summary should show dropped files and rules upgrade: {push_v2_str}"
    );
    assert_eq!(
        fs::read(saves_a.join("Bash/Table.dat")).unwrap(),
        b"sirius-bash-path"
    );
    let st_a_v2 = run_client(&cfg_a, &state_a, &["status", "oblivion"], &[]);
    let st_a_v2_str = String::from_utf8_lossy(&st_a_v2.stdout);
    assert!(
        st_a_v2_str.contains("(1 files)") && !st_a_v2_str.contains("rules v"),
        "expected clean v2 head with 1 file: {st_a_v2_str}"
    );

    // B pulls v2 cleanly without false conflict and keeps deck-bash-path intact.
    let pull_b_v2 = run_client(&cfg_b, &state_b, &["pull", "oblivion"], &[]);
    assert!(
        pull_b_v2.status.success(),
        "B pull v2 failed: {:?}",
        pull_b_v2
    );
    assert_eq!(
        fs::read(saves_b.join("Bash/Table.dat")).unwrap(),
        b"deck-bash-path"
    );

    // Outdated Device C (rv=1) fails closed everywhere; run offers Play Offline.
    let st_c = run_client(&cfg_c, &state_c, &["status", "oblivion"], &[]);
    assert!(
        String::from_utf8_lossy(&st_c.stdout).contains("[OUTDATED: local v1 < server v2]"),
        "expected outdated status: {}",
        String::from_utf8_lossy(&st_c.stdout)
    );
    assert!(
        !run_client(&cfg_c, &state_c, &["pull", "oblivion"], &[])
            .status
            .success()
    );
    fs::write(saves_c.join("Save 1.ess"), b"old-c-edit").unwrap();
    assert!(
        !run_client(&cfg_c, &state_c, &["push", "oblivion"], &[])
            .status
            .success()
    );
    assert!(
        !run_client(&cfg_c, &state_c, &["run", "oblivion", "--", "true"], &[])
            .status
            .success()
    );
    assert!(
        run_client(
            &cfg_c,
            &state_c,
            &["run", "oblivion", "--", "true"],
            &[("SAVESYNC_TEST_OUTDATED", "play_offline")],
        )
        .status
        .success()
    );
    // Outdated flush skips cleanly without writing a conflict revision.
    let rev_count_before =
        String::from_utf8_lossy(&run_client(&cfg_a, &state_a, &["log", "oblivion"], &[]).stdout)
            .lines()
            .count();
    assert!(
        run_client(&cfg_c, &state_c, &["--non-interactive", "flush"], &[])
            .status
            .success()
    );
    let rev_count_after =
        String::from_utf8_lossy(&run_client(&cfg_a, &state_a, &["log", "oblivion"], &[]).stdout)
            .lines()
            .count();
    assert_eq!(rev_count_before, rev_count_after);

    // Raw HTTP commit & conflict from a legacy v1 binary (rules: None) both get HTTP 412.
    let legacy_body = serde_json::json!({
        "expected_parent_rev": rev_v1,
        "manifest": {
            "version": 1,
            "files": {
                "saves/Save 1.ess": {
                    "sha256": sha256_hex(b"ess-v1"),
                    "size": 6,
                    "mtime_ns": 1_700_000_000_000_000_000i64
                }
            }
        }
    })
    .to_string();
    let legacy_commit = raw_http(
        srv.port,
        &format!(
            "POST /api/v1/games/oblivion/commit HTTP/1.1\r\nHost: 127.0.0.1:{}\r\nX-Savesync-Client: 1\r\nAuthorization: Bearer {tok_c}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{legacy_body}",
            srv.port,
            legacy_body.len()
        ),
    );
    assert!(
        legacy_commit.starts_with("HTTP/1.1 412 "),
        "expected 412 for legacy commit, got: {legacy_commit}"
    );
    let legacy_conflict_body = serde_json::json!({
        "base_rev": rev_v1,
        "manifest": {
            "version": 1,
            "files": {
                "saves/Save 1.ess": {
                    "sha256": sha256_hex(b"ess-v1"),
                    "size": 6,
                    "mtime_ns": 1_700_000_000_000_000_000i64
                }
            }
        }
    })
    .to_string();
    let legacy_conflict = raw_http(
        srv.port,
        &format!(
            "POST /api/v1/games/oblivion/conflicts HTTP/1.1\r\nHost: 127.0.0.1:{}\r\nX-Savesync-Client: 1\r\nAuthorization: Bearer {tok_c}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{legacy_conflict_body}",
            srv.port,
            legacy_conflict_body.len()
        ),
    );
    assert!(
        legacy_conflict.starts_with("HTTP/1.1 412 "),
        "expected 412 for legacy conflict upload, got: {legacy_conflict}"
    );

    // === Part B: Forgotten bump (rules changed at rv=2) ===
    let cfg_forgot = root.path().join("ob-forgot.toml");
    write_game_config(
        &cfg_forgot,
        &srv.url(),
        &tok_a_path,
        "oblivion",
        &saves_a,
        &GameRules {
            version: 2,
            include: &["**/*"],
            exclude: &["*.bak", "*.tmp", "Bash/**", "steam_autocloud.vdf", "*.log"],
        },
    );
    let st_forgot = run_client(&cfg_forgot, &state_a, &["status", "oblivion"], &[]);
    assert!(
        String::from_utf8_lossy(&st_forgot.stdout).contains("[RULES DIVERGED at v2]"),
        "expected RULES DIVERGED: {}",
        String::from_utf8_lossy(&st_forgot.stdout)
    );
    let push_forgot = run_client(&cfg_forgot, &state_a, &["push", "oblivion"], &[]);
    assert!(!push_forgot.status.success());
    assert!(
        String::from_utf8_lossy(&push_forgot.stderr).contains("bump rulesVersion to 3"),
        "expected bump hint: {}",
        String::from_utf8_lossy(&push_forgot.stderr)
    );

    // === Part C: Grow (add DS2 Seamless Co-op .co2, bump rv 1 -> 2) ===
    let ds2_a = root.path().join("ds2-a/DarkSoulsII");
    let ds2_b = root.path().join("ds2-b/DarkSoulsII");
    fs::create_dir_all(ds2_a.join("01100001")).unwrap();
    fs::create_dir_all(ds2_b.join("01100001")).unwrap();
    let ds2_cfg_a = root.path().join("ds2-a.toml");
    let ds2_cfg_b = root.path().join("ds2-b.toml");
    let ds2_state_a = root.path().join("ds2-state-a");
    let ds2_state_b = root.path().join("ds2-state-b");

    let ds2_v1 = GameRules {
        version: 1,
        include: &["*/DS2SOFS*.sl2"],
        exclude: &[],
    };
    write_game_config(
        &ds2_cfg_a,
        &srv.url(),
        &tok_a_path,
        "dark-souls-2-sotfs",
        &ds2_a,
        &ds2_v1,
    );
    write_game_config(
        &ds2_cfg_b,
        &srv.url(),
        &tok_b_path,
        "dark-souls-2-sotfs",
        &ds2_b,
        &ds2_v1,
    );
    fs::write(ds2_a.join("01100001/DS2SOFS0000.sl2"), b"sl2-v1").unwrap();
    assert!(
        run_client(
            &ds2_cfg_a,
            &ds2_state_a,
            &["push", "dark-souls-2-sotfs"],
            &[]
        )
        .status
        .success()
    );
    assert!(
        run_client(
            &ds2_cfg_b,
            &ds2_state_b,
            &["pull", "dark-souls-2-sotfs"],
            &[]
        )
        .status
        .success()
    );

    // B (still at rv=1) advances .sl2; A upgrades to rv=2 with local .co2.
    fs::write(ds2_b.join("01100001/DS2SOFS0000.sl2"), b"sl2-from-b").unwrap();
    assert!(
        run_client(
            &ds2_cfg_b,
            &ds2_state_b,
            &["push", "dark-souls-2-sotfs"],
            &[]
        )
        .status
        .success()
    );
    let ds2_log = run_client(
        &ds2_cfg_b,
        &ds2_state_b,
        &["log", "dark-souls-2-sotfs"],
        &[],
    );
    let rev_ds2_v1 = String::from_utf8_lossy(&ds2_log.stdout)
        .lines()
        .next()
        .unwrap()
        .split_whitespace()
        .next()
        .unwrap()
        .to_owned();

    fs::write(ds2_a.join("01100001/DS2SOFS0000.co2"), b"coop-save-a").unwrap();
    let ds2_v2 = GameRules {
        version: 2,
        include: &["*/DS2SOFS*.sl2", "*/DS2SOFS*.co2"],
        exclude: &[],
    };
    write_game_config(
        &ds2_cfg_a,
        &srv.url(),
        &tok_a_path,
        "dark-souls-2-sotfs",
        &ds2_a,
        &ds2_v2,
    );

    // A pulls B's v1 head (picking use_server on conflict): .sl2 updates AND .co2 survives!
    let pull_grow = run_client(
        &ds2_cfg_a,
        &ds2_state_a,
        &["pull", "dark-souls-2-sotfs"],
        &[("SAVESYNC_TEST_CONFLICT", "use_server")],
    );
    assert!(
        pull_grow.status.success(),
        "grow pull failed: {:?}",
        pull_grow
    );
    let pull_grow_str = String::from_utf8_lossy(&pull_grow.stdout);
    assert!(
        pull_grow_str.contains("dark-souls-2-sotfs: pulled ")
            && pull_grow_str.contains("  ~ ")
            && pull_grow_str.contains("DS2SOFS0000.sl2")
            && !pull_grow_str.contains("DS2SOFS0000.co2")
            && pull_grow_str.contains("1 file changed, 1 modified (2 total)"),
        "grow pull summary must not report preserved .co2 as deleted: {pull_grow_str}"
    );
    assert_eq!(
        fs::read(ds2_a.join("01100001/DS2SOFS0000.sl2")).unwrap(),
        b"sl2-from-b"
    );
    assert_eq!(
        fs::read(ds2_a.join("01100001/DS2SOFS0000.co2")).unwrap(),
        b"coop-save-a",
        "newly-included .co2 must not be deleted when pulling an older v1 snapshot"
    );

    // A pushes rv=2 head containing both .sl2 and .co2.
    let push_grow = run_client(
        &ds2_cfg_a,
        &ds2_state_a,
        &["push", "dark-souls-2-sotfs"],
        &[],
    );
    assert!(
        push_grow.status.success(),
        "grow push failed: {:?}",
        push_grow
    );

    // Outdated B (rv=1) trying Keep Local cannot wipe .co2 off the server!
    fs::write(ds2_b.join("01100001/DS2SOFS0000.sl2"), b"stale-b").unwrap();
    let old_b_push = run_client(
        &ds2_cfg_b,
        &ds2_state_b,
        &["push", "dark-souls-2-sotfs"],
        &[("SAVESYNC_TEST_CONFLICT", "keep_local")],
    );
    assert!(
        !old_b_push.status.success(),
        "outdated rv=1 client must not overwrite rv=2 head"
    );

    // Upgrading B to rv=2 and pulling the v2 head announces `(rules v1 -> v2)` and `+ .co2`.
    fs::write(ds2_b.join("01100001/DS2SOFS0000.sl2"), b"sl2-from-b").unwrap();
    write_game_config(
        &ds2_cfg_b,
        &srv.url(),
        &tok_b_path,
        "dark-souls-2-sotfs",
        &ds2_b,
        &ds2_v2,
    );
    let pull_b_grow = run_client(
        &ds2_cfg_b,
        &ds2_state_b,
        &["pull", "dark-souls-2-sotfs"],
        &[],
    );
    assert!(
        pull_b_grow.status.success(),
        "B v2 pull failed: {:?}",
        pull_b_grow
    );
    let pull_b_grow_str = String::from_utf8_lossy(&pull_b_grow.stdout);
    assert!(
        pull_b_grow_str.contains("dark-souls-2-sotfs: pulled ")
            && pull_b_grow_str.contains("(rules v1 -> v2)")
            && pull_b_grow_str.contains("  + ")
            && pull_b_grow_str.contains("DS2SOFS0000.co2")
            && pull_b_grow_str.contains("1 file changed, 1 added (2 total)"),
        "expected rules upgrade and + .co2 in B's v2 pull summary: {pull_b_grow_str}"
    );

    // A restoring older v1 revision preserves local .co2!
    let restore_ds2_v1 = run_client(
        &ds2_cfg_a,
        &ds2_state_a,
        &["restore", "dark-souls-2-sotfs", &rev_ds2_v1],
        &[],
    );
    assert!(
        restore_ds2_v1.status.success(),
        "restore ds2 v1 failed: {:?}",
        restore_ds2_v1
    );
    assert_eq!(
        fs::read(ds2_a.join("01100001/DS2SOFS0000.co2")).unwrap(),
        b"coop-save-a"
    );

    // Crash recovery with persisted OnlyInRules deletion_scope also preserves .co2.
    fs::write(ds2_a.join("01100001/DS2SOFS0000.sl2"), b"TORN-SL2").unwrap();
    let ds2_st_json: serde_json::Value = serde_json::from_str(
        &fs::read_to_string(ds2_state_a.join("state/dark-souls-2-sotfs.json")).unwrap(),
    )
    .unwrap();
    let crash_journal = serde_json::json!({
        "repo_id": ds2_st_json["repo_id"],
        "target_rev": rev_ds2_v1,
        "target_manifest": {
            "version": 2,
            "rules_version": 1,
            "rules": {
                "saves": {
                    "include": ["*/DS2SOFS*.sl2"],
                    "exclude": []
                }
            },
            "files": {
                "saves/01100001/DS2SOFS0000.sl2": {
                    "sha256": sha256_hex(b"sl2-from-b"),
                    "size": b"sl2-from-b".len(),
                    "mtime_ns": 1_700_000_000_000_000_000i64
                }
            }
        },
        "backup_dir": root.path().join("unused-backup"),
        "deletion_scope": {
            "kind": "only_in_rules",
            "rules": {
                "saves": {
                    "include": ["*/DS2SOFS*.sl2"],
                    "exclude": []
                }
            }
        }
    });
    fs::write(
        ds2_state_a.join("state/dark-souls-2-sotfs.applying.json"),
        serde_json::to_vec(&crash_journal).unwrap(),
    )
    .unwrap();
    let crash_rec = run_client(
        &ds2_cfg_a,
        &ds2_state_a,
        &["pull", "dark-souls-2-sotfs"],
        &[],
    );
    assert!(
        crash_rec.status.success(),
        "crash recovery failed: {:?}",
        crash_rec
    );
    assert_eq!(
        fs::read(ds2_a.join("01100001/DS2SOFS0000.sl2")).unwrap(),
        b"sl2-from-b"
    );
    assert_eq!(
        fs::read(ds2_a.join("01100001/DS2SOFS0000.co2")).unwrap(),
        b"coop-save-a",
        "crash recovery must preserve .co2 via persisted OnlyInRules deletion_scope"
    );

    srv.stop();
}

fn upload_raw_blob(port: u16, token: &str, bytes: &[u8]) -> String {
    let sha = sha256_hex(bytes);
    let header = format!(
        "PUT /api/v1/blobs/{sha} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Savesync-Client: 1\r\nAuthorization: Bearer {token}\r\nContent-Type: application/octet-stream\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        bytes.len()
    );
    let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
    stream
        .set_read_timeout(Some(Duration::from_secs(5)))
        .unwrap();
    stream.write_all(header.as_bytes()).unwrap();
    stream.write_all(bytes).unwrap();
    let mut out = String::new();
    let _ = stream.read_to_string(&mut out);
    assert!(
        out.starts_with("HTTP/1.1 200 ") || out.starts_with("HTTP/1.1 201 "),
        "blob upload failed: {out}"
    );
    sha
}

fn commit_legacy_v1(
    port: u16,
    token: &str,
    game_id: &str,
    parent: Option<&str>,
    files: &[(&str, &[u8])],
) -> String {
    let mut file_map = serde_json::Map::new();
    for (path, data) in files {
        let sha = upload_raw_blob(port, token, data);
        file_map.insert(
            (*path).to_owned(),
            serde_json::json!({
                "sha256": sha,
                "size": data.len(),
                "mtime_ns": 1_700_000_000_000_000_000i64,
            }),
        );
    }
    let body = serde_json::json!({
        "expected_parent_rev": parent,
        "manifest": {
            "version": 1,
            "files": file_map,
        },
        "message": "legacy v1 seed",
    })
    .to_string();
    let resp = raw_http(
        port,
        &format!(
            "POST /api/v1/games/{game_id}/commit HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Savesync-Client: 1\r\nAuthorization: Bearer {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len()
        ),
    );
    assert!(
        resp.starts_with("HTTP/1.1 200 ") || resp.starts_with("HTTP/1.1 201 "),
        "legacy v1 commit failed: {resp}"
    );
    let json_body = resp.split("\r\n\r\n").nth(1).unwrap();
    let parsed: serde_json::Value = serde_json::from_str(json_body).unwrap();
    parsed["rev_id"].as_str().unwrap().to_owned()
}

#[test]
fn rules_version_legacy_v1_offline_recovery_and_conflict_filtering() {
    let root = tempfile::tempdir().unwrap();
    let data = root.path().join("srv-data");
    let tokens_file = root.path().join("tokens.json");
    let tok_a = "legacy-dev-a-token";
    let tok_b = "legacy-dev-b-token";
    fs::write(
        &tokens_file,
        serde_json::json!({
            "sirius-lee": sha256_hex(tok_a.as_bytes()),
            "steamdeck": sha256_hex(tok_b.as_bytes()),
        })
        .to_string(),
    )
    .unwrap();

    let srv_dir = root.path().join("srv");
    fs::create_dir_all(&srv_dir).unwrap();
    let srv = TestServer::start(&srv_dir, data, &tokens_file);

    let tok_a_path = root.path().join("tok-a");
    let tok_b_path = root.path().join("tok-b");
    write_token_file(&tok_a_path, tok_a);
    write_token_file(&tok_b_path, tok_b);

    // 1. Seed a true legacy v1 snapshot (version=1, rules=None) via raw HTTP.
    let legacy_rev1 = commit_legacy_v1(
        srv.port,
        tok_a,
        "legacygame",
        None,
        &[
            ("saves/Save 1.ess", b"legacy-ess-1"),
            ("saves/Bash/Table.dat", b"legacy-bash-1"),
        ],
    );

    let saves_a = root.path().join("leg-a/Saves");
    let saves_b = root.path().join("leg-b/Saves");
    fs::create_dir_all(&saves_a).unwrap();
    fs::create_dir_all(&saves_b).unwrap();
    let state_a = root.path().join("leg-state-a");
    let state_b = root.path().join("leg-state-b");
    let cfg_a = root.path().join("leg-a.toml");
    let cfg_b = root.path().join("leg-b.toml");

    let leg_v1 = GameRules {
        version: 1,
        include: &["**/*"],
        exclude: &[],
    };
    write_game_config(
        &cfg_a,
        &srv.url(),
        &tok_a_path,
        "legacygame",
        &saves_a,
        &leg_v1,
    );
    write_game_config(
        &cfg_b,
        &srv.url(),
        &tok_b_path,
        "legacygame",
        &saves_b,
        &leg_v1,
    );
    assert!(
        run_client(&cfg_a, &state_a, &["pull", "legacygame"], &[])
            .status
            .success()
    );
    assert!(
        run_client(&cfg_b, &state_b, &["pull", "legacygame"], &[])
            .status
            .success()
    );

    // 2. Forgotten-bump shrink at rv=1 against legacy v1 head must fail in push, pull, and flush.
    write_game_config(
        &cfg_a,
        &srv.url(),
        &tok_a_path,
        "legacygame",
        &saves_a,
        &GameRules {
            version: 1,
            include: &["**/*"],
            exclude: &["Bash/**"],
        },
    );
    fs::write(saves_a.join("Save 1.ess"), b"edited-without-bump").unwrap();
    assert!(
        !run_client(&cfg_a, &state_a, &["push", "legacygame"], &[])
            .status
            .success(),
        "push must reject forgotten-bump shrink against legacy v1 head"
    );
    assert!(
        !run_client(&cfg_a, &state_a, &["pull", "legacygame"], &[])
            .status
            .success(),
        "pull must reject forgotten-bump shrink against legacy v1 head"
    );
    assert!(
        run_client(&cfg_a, &state_a, &["--non-interactive", "flush"], &[])
            .status
            .success()
    );
    let rev_count =
        String::from_utf8_lossy(&run_client(&cfg_b, &state_b, &["log", "legacygame"], &[]).stdout)
            .lines()
            .count();
    assert_eq!(
        rev_count, 1,
        "flush must not commit a forgotten-bump shrink against legacy v1 head"
    );

    // 3. Proper bump to rv=2: no-op `run` creates no commit and keeps pending_offline=false.
    fs::write(saves_a.join("Save 1.ess"), b"legacy-ess-1").unwrap();
    write_game_config(
        &cfg_a,
        &srv.url(),
        &tok_a_path,
        "legacygame",
        &saves_a,
        &GameRules {
            version: 2,
            include: &["**/*"],
            exclude: &["Bash/**"],
        },
    );
    let noop_run = run_client(&cfg_a, &state_a, &["run", "legacygame", "--", "true"], &[]);
    assert!(noop_run.status.success(), "noop run failed: {:?}", noop_run);
    let rev_count_after_noop =
        String::from_utf8_lossy(&run_client(&cfg_a, &state_a, &["log", "legacygame"], &[]).stdout)
            .lines()
            .count();
    assert_eq!(rev_count_after_noop, 1, "noop run must not commit");
    let st_a_json: serde_json::Value =
        serde_json::from_str(&fs::read_to_string(state_a.join("state/legacygame.json")).unwrap())
            .unwrap();
    assert_eq!(
        st_a_json["pending_offline"], false,
        "noop run after shrink must keep pending_offline=false"
    );

    // 4. Conflict summary filtering against a legacy v1 server head hides excluded paths.
    let _legacy_rev2 = commit_legacy_v1(
        srv.port,
        tok_b,
        "legacygame",
        Some(&legacy_rev1),
        &[
            ("saves/Save 1.ess", b"legacy-ess-from-b"),
            ("saves/Bash/Table.dat", b"legacy-bash-from-b"),
        ],
    );
    fs::write(saves_a.join("Save 1.ess"), b"local-v2-edit").unwrap();
    let conflict_out = run_client(&cfg_a, &state_a, &["pull", "legacygame"], &[]);
    assert!(!conflict_out.status.success());
    let conflict_stderr = String::from_utf8_lossy(&conflict_out.stderr);
    assert!(
        conflict_stderr.contains("1 files") && !conflict_stderr.contains("Table.dat"),
        "conflict summary leaked excluded legacy path or wrong file count: {conflict_stderr}"
    );

    // 5. Device A resolves via Keep Local, upgrading server head from legacy v1 to v2.
    let keep_out = run_client(
        &cfg_a,
        &state_a,
        &["pull", "legacygame"],
        &[("SAVESYNC_TEST_CONFLICT", "keep_local")],
    );
    assert!(
        keep_out.status.success(),
        "keep_local upgrade failed: {:?}",
        keep_out
    );

    // 6. Outdated Device B (rv=1) is rejected when trying `restore` against the v2 head.
    let outdated_restore = run_client(
        &cfg_b,
        &state_b,
        &["restore", "legacygame", &legacy_rev1],
        &[],
    );
    assert!(
        !outdated_restore.status.success(),
        "outdated rv=1 client must not restore against rv=2 server head"
    );

    // 7. Device A (rv=2) restoring legacy v1 skips Bash/Table.dat AND preserves local Save 2.ess.
    fs::write(saves_a.join("Bash/Table.dat"), b"keep-my-local-bash").unwrap();
    fs::write(saves_a.join("Save 2.ess"), b"new-local-save-2").unwrap();
    let restore_legacy = run_client(
        &cfg_a,
        &state_a,
        &["restore", "legacygame", &legacy_rev1],
        &[],
    );
    assert!(
        restore_legacy.status.success(),
        "restore legacy v1 failed: {:?}",
        restore_legacy
    );
    assert_eq!(
        fs::read(saves_a.join("Save 1.ess")).unwrap(),
        b"legacy-ess-1"
    );
    assert_eq!(
        fs::read(saves_a.join("Bash/Table.dat")).unwrap(),
        b"keep-my-local-bash",
        "excluded Bash/Table.dat must not be overwritten by legacy v1 restore"
    );
    assert_eq!(
        fs::read(saves_a.join("Save 2.ess")).unwrap(),
        b"new-local-save-2",
        "local file absent from legacy v1 snapshot must be preserved"
    );
    assert!(
        String::from_utf8_lossy(&restore_legacy.stderr)
            .contains("preserving local files absent from legacy v1 revision"),
        "expected legacy preservation notice on stderr: {}",
        String::from_utf8_lossy(&restore_legacy.stderr)
    );

    // 8. Offline crash recovery across a rulesVersion grow derives scope from backup manifest.
    let ds2_dir = root.path().join("ds2-off/DarkSoulsII");
    fs::create_dir_all(ds2_dir.join("01100001")).unwrap();
    fs::write(ds2_dir.join("01100001/DS2SOFS0000.sl2"), b"TORN-SL2").unwrap();
    fs::write(ds2_dir.join("01100001/DS2SOFS0001.sl2"), b"TORN-EXTRA-V1").unwrap();
    fs::write(ds2_dir.join("01100001/DS2SOFS0000.co2"), b"precious-coop").unwrap();

    let off_backup = root.path().join("ds2-off-backup");
    fs::create_dir_all(off_backup.join("saves/01100001")).unwrap();
    fs::write(
        off_backup.join("saves/01100001/DS2SOFS0000.sl2"),
        b"sl2-clean",
    )
    .unwrap();
    let v1_backup_manifest = serde_json::json!({
        "version": 2,
        "rules_version": 1,
        "rules": {
            "saves": {
                "include": ["*/DS2SOFS*.sl2"],
                "exclude": []
            }
        },
        "files": {
            "saves/01100001/DS2SOFS0000.sl2": {
                "sha256": sha256_hex(b"sl2-clean"),
                "size": b"sl2-clean".len(),
                "mtime_ns": 1_700_000_000_000_000_000i64
            }
        }
    });
    fs::write(
        off_backup.join(".manifest.json"),
        serde_json::to_vec(&v1_backup_manifest).unwrap(),
    )
    .unwrap();

    let ds2_off_state = root.path().join("ds2-off-state");
    fs::create_dir_all(ds2_off_state.join("state")).unwrap();
    let off_journal = serde_json::json!({
        "repo_id": "repo-offline-test",
        "target_rev": "01900000-0000-7000-8000-000000000001",
        "target_manifest": v1_backup_manifest,
        "backup_dir": off_backup,
        "deletion_scope": { "kind": "all_tracked" }
    });
    fs::write(
        ds2_off_state.join("state/ds2off.applying.json"),
        serde_json::to_vec(&off_journal).unwrap(),
    )
    .unwrap();

    let ds2_off_cfg = root.path().join("ds2-off.toml");
    write_game_config(
        &ds2_off_cfg,
        "http://127.0.0.1:1",
        &tok_a_path,
        "ds2off",
        &ds2_dir,
        &GameRules {
            version: 2,
            include: &["*/DS2SOFS*.sl2", "*/DS2SOFS*.co2"],
            exclude: &[],
        },
    );
    let off_run = run_client(
        &ds2_off_cfg,
        &ds2_off_state,
        &["run", "ds2off", "--", "true"],
        &[("SAVESYNC_TEST_OFFLINE", "play_offline")],
    );
    assert!(
        off_run.status.success(),
        "offline crash recovery failed: {:?}",
        off_run
    );
    assert_eq!(
        fs::read(ds2_dir.join("01100001/DS2SOFS0000.sl2")).unwrap(),
        b"sl2-clean"
    );
    assert!(
        !ds2_dir.join("01100001/DS2SOFS0001.sl2").exists(),
        "torn extra file inside v1 backup rules should be removed on rollback"
    );
    assert_eq!(
        fs::read(ds2_dir.join("01100001/DS2SOFS0000.co2")).unwrap(),
        b"precious-coop",
        "newly-included .co2 outside v1 backup rules must survive offline rollback"
    );
    assert!(!ds2_off_state.join("state/ds2off.applying.json").exists());

    // 9. `run` handles repo_id mismatch before failing on stale local_state rulesVersion.
    let srv_fresh_dir = root.path().join("srv-fresh");
    fs::create_dir_all(&srv_fresh_dir).unwrap();
    let srv_fresh = TestServer::start(
        &srv_fresh_dir,
        root.path().join("srv-fresh-data"),
        &tokens_file,
    );
    let cfg_reset = root.path().join("leg-reset.toml");
    write_game_config(
        &cfg_reset,
        &srv_fresh.url(),
        &tok_a_path,
        "legacygame",
        &saves_a,
        &leg_v1,
    );
    // state_a still holds repo_id from `srv` with rv=2 base_manifest; proceeding on
    // repo_id mismatch must reset local_state and succeed on the fresh rv=1 server.
    let reset_run = run_client(
        &cfg_reset,
        &state_a,
        &["run", "legacygame", "--", "true"],
        &[("SAVESYNC_TEST_REPO_MISMATCH", "proceed")],
    );
    assert!(
        reset_run.status.success(),
        "run must allow repo_id mismatch reset before local_state rules check: {:?}",
        reset_run
    );

    srv_fresh.stop();
    srv.stop();
}

fn copy_dir_recursive(src: &Path, dst: &Path) {
    fs::create_dir_all(dst).unwrap();
    for entry in fs::read_dir(src).unwrap().flatten() {
        let from = entry.path();
        let to = dst.join(entry.file_name());
        if entry.file_name() == ".tmp" {
            continue;
        }
        if from.is_dir() {
            copy_dir_recursive(&from, &to);
        } else if from.is_file() {
            fs::copy(&from, &to).unwrap();
        }
    }
}
