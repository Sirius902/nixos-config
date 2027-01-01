use std::env;
use std::io::{self, IsTerminal, Write};
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::mpsc;
use std::thread;
use std::time::Duration;

use savesync_core::manifest::{sanitize_display, sanitize_multiline};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OfflineChoice {
    PlayOffline,
    Retry,
    Cancel,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OutdatedChoice {
    PlayOffline,
    Cancel,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ConflictChoice {
    KeepLocal,
    UseServer,
    PlayOffline,
    Abort,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LeaseChoice {
    Continue,
    Cancel,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ConfirmChoice {
    Proceed,
    Cancel,
}

pub struct ProgressHandle {
    tx: Option<mpsc::Sender<ProgressMsg>>,
    handle: Option<thread::JoinHandle<()>>,
}

enum ProgressMsg {
    Text(String),
    Done,
}

impl ProgressHandle {
    pub fn noop() -> Self {
        Self {
            tx: None,
            handle: None,
        }
    }

    pub fn update(&self, msg: impl Into<String>) {
        if let Some(ref tx) = self.tx {
            let _ = tx.send(ProgressMsg::Text(msg.into()));
        }
    }

    pub fn finish(mut self) {
        if let Some(tx) = self.tx.take() {
            let _ = tx.send(ProgressMsg::Done);
        }
        if let Some(h) = self.handle.take() {
            let _ = h.join();
        }
    }
}

impl Drop for ProgressHandle {
    fn drop(&mut self) {
        if let Some(tx) = self.tx.take() {
            let _ = tx.send(ProgressMsg::Done);
        }
        if let Some(h) = self.handle.take() {
            let _ = h.join();
        }
    }
}

pub trait Ui: Send + Sync {
    fn start_progress(&self, title: &str, message: &str) -> ProgressHandle;
    fn prompt_offline(&self, game: &str, reason: &str) -> OfflineChoice;
    fn prompt_outdated_config(&self, game: &str, local_rv: u32, server_rv: u32) -> OutdatedChoice;
    fn prompt_lease_warning(
        &self,
        game: &str,
        other_device: &str,
        started_ago: &str,
    ) -> LeaseChoice;
    fn prompt_conflict(
        &self,
        game: &str,
        local_summary: &str,
        server_summary: &str,
        allow_play_offline: bool,
        server_backed_up: bool,
    ) -> ConflictChoice;
    fn prompt_mass_delete(&self, game: &str, prev_count: usize) -> ConfirmChoice;
    fn prompt_repo_mismatch(
        &self,
        game: &str,
        expected_repo: &str,
        actual_repo: &str,
    ) -> ConfirmChoice;
    fn notify_info(&self, title: &str, message: &str);
    fn notify_error(&self, title: &str, message: &str);
}

pub fn build_ui(mode: &str, non_interactive: bool) -> Box<dyn Ui> {
    if non_interactive || mode == "none" {
        return Box::new(NoneUi);
    }
    match mode {
        "tty" => Box::new(TtyUi),
        "zenity" => Box::new(ZenityUi::new()),
        "osascript" => Box::new(OsascriptUi),
        _ => auto_select_ui(),
    }
}

fn auto_select_ui() -> Box<dyn Ui> {
    #[cfg(target_os = "macos")]
    {
        if is_macos_aqua_session() {
            return Box::new(OsascriptUi);
        }
    }
    #[cfg(target_os = "linux")]
    {
        let has_gui = env::var_os("DISPLAY").is_some_and(|v| !v.is_empty())
            || env::var_os("WAYLAND_DISPLAY").is_some_and(|v| !v.is_empty());
        if has_gui {
            let z = ZenityUi::new();
            if z.is_available() {
                return Box::new(z);
            }
        }
    }
    if io::stdin().is_terminal() && io::stderr().is_terminal() {
        Box::new(TtyUi)
    } else {
        Box::new(NoneUi)
    }
}

#[cfg(target_os = "macos")]
fn is_macos_aqua_session() -> bool {
    if env::var_os("SSH_CONNECTION").is_some() || env::var_os("SSH_TTY").is_some() {
        return false;
    }
    Command::new("launchctl")
        .arg("managername")
        .output()
        .ok()
        .is_some_and(|o| o.status.success() && String::from_utf8_lossy(&o.stdout).trim() == "Aqua")
}

/// Deterministic non-interactive backend (used by `flush --non-interactive` and tests).
pub struct NoneUi;

impl Ui for NoneUi {
    fn start_progress(&self, _title: &str, _message: &str) -> ProgressHandle {
        ProgressHandle::noop()
    }

    fn prompt_offline(&self, game: &str, reason: &str) -> OfflineChoice {
        eprintln!("savesync: [{game}] offline ({reason})");
        match env::var("SAVESYNC_TEST_OFFLINE").as_deref() {
            Ok("play_offline") => OfflineChoice::PlayOffline,
            Ok("retry") => OfflineChoice::Retry,
            _ => OfflineChoice::Cancel,
        }
    }

    fn prompt_outdated_config(&self, game: &str, local_rv: u32, server_rv: u32) -> OutdatedChoice {
        eprintln!(
            "savesync: [{game}] config outdated (local rules v{local_rv} < server v{server_rv}); deploy updated config"
        );
        match env::var("SAVESYNC_TEST_OUTDATED").as_deref() {
            Ok("play_offline") => OutdatedChoice::PlayOffline,
            _ => OutdatedChoice::Cancel,
        }
    }

    fn prompt_lease_warning(
        &self,
        game: &str,
        other_device: &str,
        started_ago: &str,
    ) -> LeaseChoice {
        eprintln!(
            "savesync: [{game}] active lease held by {} ({})",
            sanitize_display(other_device),
            sanitize_display(started_ago)
        );
        match env::var("SAVESYNC_TEST_LEASE").as_deref() {
            Ok("continue") => LeaseChoice::Continue,
            _ => LeaseChoice::Cancel,
        }
    }

    fn prompt_conflict(
        &self,
        game: &str,
        local_summary: &str,
        server_summary: &str,
        allow_play_offline: bool,
        _server_backed_up: bool,
    ) -> ConflictChoice {
        eprintln!(
            "savesync: [{game}] conflict\n  Local:  {}\n  Server: {}",
            sanitize_display(local_summary),
            sanitize_display(server_summary)
        );
        match env::var("SAVESYNC_TEST_CONFLICT").as_deref() {
            Ok("keep_local") => ConflictChoice::KeepLocal,
            Ok("use_server") => ConflictChoice::UseServer,
            Ok("play_offline") if allow_play_offline => ConflictChoice::PlayOffline,
            _ => ConflictChoice::Abort,
        }
    }

    fn prompt_mass_delete(&self, game: &str, prev_count: usize) -> ConfirmChoice {
        eprintln!(
            "savesync: [{game}] refusing mass deletion ({prev_count} -> 0 files) in non-interactive mode"
        );
        match env::var("SAVESYNC_TEST_MASS_DELETE").as_deref() {
            Ok("proceed") => ConfirmChoice::Proceed,
            _ => ConfirmChoice::Cancel,
        }
    }

    fn prompt_repo_mismatch(
        &self,
        game: &str,
        expected_repo: &str,
        actual_repo: &str,
    ) -> ConfirmChoice {
        eprintln!(
            "savesync: [{game}] server repo_id mismatch (expected {expected_repo}, got {actual_repo})"
        );
        match env::var("SAVESYNC_TEST_REPO_MISMATCH").as_deref() {
            Ok("proceed") => ConfirmChoice::Proceed,
            _ => ConfirmChoice::Cancel,
        }
    }

    fn notify_info(&self, title: &str, message: &str) {
        eprintln!(
            "savesync: {}: {}",
            sanitize_display(title),
            sanitize_display(message)
        );
    }

    fn notify_error(&self, title: &str, message: &str) {
        eprintln!(
            "savesync: ERROR: {}: {}",
            sanitize_display(title),
            sanitize_display(message)
        );
    }
}

/// Interactive terminal backend.
pub struct TtyUi;

impl TtyUi {
    fn prompt_line(&self, prompt: &str) -> String {
        let mut stderr = io::stderr();
        let _ = write!(stderr, "{prompt}");
        let _ = stderr.flush();
        let mut line = String::new();
        let _ = io::stdin().read_line(&mut line);
        line.trim().to_ascii_lowercase()
    }
}

impl Ui for TtyUi {
    fn start_progress(&self, title: &str, message: &str) -> ProgressHandle {
        eprintln!(
            "savesync: {} — {}",
            sanitize_display(title),
            sanitize_display(message)
        );
        ProgressHandle::noop()
    }

    fn prompt_offline(&self, game: &str, reason: &str) -> OfflineChoice {
        eprintln!(
            "\n[savesync] Cannot reach save server for '{}': {}",
            sanitize_display(game),
            sanitize_display(reason)
        );
        match self
            .prompt_line("Choose: [o] Play offline, [r] Retry, [c] Cancel (default c): ")
            .as_str()
        {
            "o" | "offline" => OfflineChoice::PlayOffline,
            "r" | "retry" => OfflineChoice::Retry,
            _ => OfflineChoice::Cancel,
        }
    }

    fn prompt_outdated_config(&self, game: &str, local_rv: u32, server_rv: u32) -> OutdatedChoice {
        eprintln!(
            "\n[savesync] Local config for '{}' is outdated (rules v{local_rv} < server v{server_rv}). Deploy your updated config before syncing.",
            sanitize_display(game)
        );
        match self
            .prompt_line("Choose: [o] Play offline, [c] Cancel (default c): ")
            .as_str()
        {
            "o" | "offline" => OutdatedChoice::PlayOffline,
            _ => OutdatedChoice::Cancel,
        }
    }

    fn prompt_lease_warning(
        &self,
        game: &str,
        other_device: &str,
        started_ago: &str,
    ) -> LeaseChoice {
        eprintln!(
            "\n[savesync] WARNING: '{}' was launched on '{}' ({}) and has not synced on exit yet (may still be running or suspended).",
            sanitize_display(game),
            sanitize_display(other_device),
            sanitize_display(started_ago)
        );
        match self
            .prompt_line("Choose: [c] Continue anyway, [a] Abort (default a): ")
            .as_str()
        {
            "c" | "continue" => LeaseChoice::Continue,
            _ => LeaseChoice::Cancel,
        }
    }

    fn prompt_conflict(
        &self,
        game: &str,
        local_summary: &str,
        server_summary: &str,
        allow_play_offline: bool,
        server_backed_up: bool,
    ) -> ConflictChoice {
        let backup_note = if server_backed_up {
            "Both states are backed up locally and on the server."
        } else {
            "Local files are backed up locally (server conflict upload failed)."
        };
        eprintln!(
            "\n[savesync] Save conflict detected for '{}':\n  Local:  {}\n  Server: {}\n  ({backup_note})",
            sanitize_display(game),
            sanitize_display(local_summary),
            sanitize_display(server_summary)
        );
        let prompt = if allow_play_offline {
            "Choose: [l] Keep Local, [s] Use Server, [o] Play Offline, [a] Abort (default a): "
        } else {
            "Choose: [l] Keep Local, [s] Use Server, [a] Abort / Do Nothing (default a): "
        };
        match self.prompt_line(prompt).as_str() {
            "l" | "local" => ConflictChoice::KeepLocal,
            "s" | "server" => ConflictChoice::UseServer,
            "o" | "offline" if allow_play_offline => ConflictChoice::PlayOffline,
            _ => ConflictChoice::Abort,
        }
    }

    fn prompt_mass_delete(&self, game: &str, prev_count: usize) -> ConfirmChoice {
        eprintln!(
            "\n[savesync] WARNING: All {prev_count} tracked save file(s) for '{}' are missing locally.",
            sanitize_display(game)
        );
        match self
            .prompt_line("Upload empty save set and delete saves on server? [y/N]: ")
            .as_str()
        {
            "y" | "yes" => ConfirmChoice::Proceed,
            _ => ConfirmChoice::Cancel,
        }
    }

    fn prompt_repo_mismatch(
        &self,
        game: &str,
        expected_repo: &str,
        actual_repo: &str,
    ) -> ConfirmChoice {
        eprintln!(
            "\n[savesync] WARNING: Server repository ID changed for '{}' (expected {}, got {}).",
            sanitize_display(game),
            sanitize_display(expected_repo),
            sanitize_display(actual_repo)
        );
        match self
            .prompt_line("Continue syncing against the new repository? [y/N]: ")
            .as_str()
        {
            "y" | "yes" => ConfirmChoice::Proceed,
            _ => ConfirmChoice::Cancel,
        }
    }

    fn notify_info(&self, title: &str, message: &str) {
        eprintln!(
            "savesync: {}: {}",
            sanitize_display(title),
            sanitize_display(message)
        );
    }

    fn notify_error(&self, title: &str, message: &str) {
        eprintln!(
            "savesync: ERROR: {}: {}",
            sanitize_display(title),
            sanitize_display(message)
        );
    }
}

const ZENITY_DIALOG_WIDTH: &str = "--width=500";

fn filter_zenity_stderr(code: i32, stderr: &str) -> Option<String> {
    if code == 0 {
        return None;
    }
    let kept: Vec<&str> = stderr
        .lines()
        .map(str::trim)
        .filter(|line| {
            if line.is_empty() {
                return false;
            }
            // GTK4 zenity emits harmless size-measurement warnings to stderr even
            // on a normal Cancel click (exit 1); still surface real failures such
            // as "Failed to open display".
            if code == 1 && line.contains("Gtk-WARNING") && line.contains("Widget reports min ") {
                return false;
            }
            true
        })
        .collect();
    if kept.is_empty() {
        None
    } else {
        Some(kept.join("\n"))
    }
}

/// Linux GTK4 Zenity UI backend (invokes clean Nix `zenity-helper` wrapper).
pub struct ZenityUi {
    bin: PathBuf,
}

impl ZenityUi {
    pub fn new() -> Self {
        let bin = env::var_os("SAVESYNC_ZENITY_BIN")
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
            .or_else(|| {
                // Locate sibling `zenity-helper` in `$out/libexec/savesync/`.
                env::current_exe()
                    .ok()
                    .and_then(|p| p.parent().map(|d| d.join("zenity-helper")))
                    .filter(|p| p.is_file())
            })
            .unwrap_or_else(|| PathBuf::from("zenity"));
        Self { bin }
    }

    #[cfg(target_os = "linux")]
    pub fn is_available(&self) -> bool {
        if self.bin.is_absolute() {
            return self.bin.is_file();
        }
        Command::new(&self.bin)
            .arg("--version")
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .is_ok_and(|s| s.success())
    }

    fn run_dialog(&self, args: &[String]) -> Option<(i32, String)> {
        let out = match Command::new(&self.bin).args(args).output() {
            Ok(o) => o,
            Err(e) => {
                eprintln!("savesync: failed to execute {}: {e}", self.bin.display());
                return None;
            }
        };
        let code = out.status.code().unwrap_or(1);
        let stdout = String::from_utf8_lossy(&out.stdout).trim().to_owned();
        if code != 0 && stdout.is_empty() {
            let stderr = String::from_utf8_lossy(&out.stderr);
            if let Some(msg) = filter_zenity_stderr(code, &stderr) {
                eprintln!("savesync: zenity (exit {code}): {msg}");
            }
        }
        Some((code, stdout))
    }
}

impl Ui for ZenityUi {
    fn start_progress(&self, title: &str, message: &str) -> ProgressHandle {
        let bin = self.bin.clone();
        let title = sanitize_display(title);
        let initial_msg = sanitize_display(message);
        let (tx, rx) = mpsc::channel::<ProgressMsg>();

        // Delay opening the progress window by 400ms so fast no-op checks never flicker.
        let handle = thread::spawn(move || {
            let mut latest_msg = initial_msg;
            let delay = Duration::from_millis(400);
            let deadline = std::time::Instant::now() + delay;
            loop {
                let remaining = deadline.saturating_duration_since(std::time::Instant::now());
                if remaining.is_zero() {
                    break;
                }
                match rx.recv_timeout(remaining) {
                    Ok(ProgressMsg::Done) | Err(mpsc::RecvTimeoutError::Disconnected) => return,
                    Ok(ProgressMsg::Text(t)) => latest_msg = sanitize_display(&t),
                    Err(mpsc::RecvTimeoutError::Timeout) => break,
                }
            }

            let mut child: Child = match Command::new(&bin)
                .args([
                    "--progress",
                    "--pulsate",
                    "--no-cancel",
                    "--auto-close",
                    ZENITY_DIALOG_WIDTH,
                    &format!("--title={title}"),
                    &format!("--text={latest_msg}"),
                ])
                .stdin(Stdio::piped())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
            {
                Ok(c) => c,
                Err(_) => return,
            };

            let mut stdin = child.stdin.take();
            while let Ok(msg) = rx.recv() {
                match msg {
                    ProgressMsg::Text(t) => {
                        if let Some(ref mut s) = stdin {
                            let _ = writeln!(s, "# {}", sanitize_display(&t));
                            let _ = s.flush();
                        }
                    }
                    ProgressMsg::Done => {
                        if let Some(ref mut s) = stdin {
                            let _ = writeln!(s, "100");
                            let _ = s.flush();
                        }
                        break;
                    }
                }
            }
            drop(stdin);
            let _ = child.wait();
        });

        ProgressHandle {
            tx: Some(tx),
            handle: Some(handle),
        }
    }

    fn prompt_offline(&self, game: &str, reason: &str) -> OfflineChoice {
        let title = format!("savesync — {}", sanitize_display(game));
        let text = format!(
            "Cannot reach save server for '{}':\n\n{}\n\nHow would you like to proceed?",
            sanitize_display(game),
            sanitize_display(reason)
        );
        let args = vec![
            "--question".into(),
            "--no-markup".into(),
            "--default-cancel".into(),
            ZENITY_DIALOG_WIDTH.into(),
            format!("--title={title}"),
            format!("--text={text}"),
            "--ok-label=Play Offline".into(),
            "--cancel-label=Cancel".into(),
            "--extra-button=Retry".into(),
        ];
        match self.run_dialog(&args) {
            Some((0, _)) => OfflineChoice::PlayOffline,
            Some((_, out)) if out == "Retry" => OfflineChoice::Retry,
            _ => OfflineChoice::Cancel,
        }
    }

    fn prompt_outdated_config(&self, game: &str, local_rv: u32, server_rv: u32) -> OutdatedChoice {
        let title = format!("savesync — Config Outdated ({})", sanitize_display(game));
        let text = format!(
            "Local savesync rules for '{}' (v{local_rv}) are older than the server head (v{server_rv}).\n\nDeploy your updated savesync config before syncing, or play offline for now.",
            sanitize_display(game)
        );
        let args = vec![
            "--question".into(),
            "--no-markup".into(),
            "--default-cancel".into(),
            ZENITY_DIALOG_WIDTH.into(),
            format!("--title={title}"),
            format!("--text={text}"),
            "--ok-label=Play Offline".into(),
            "--cancel-label=Cancel".into(),
        ];
        match self.run_dialog(&args) {
            Some((0, _)) => OutdatedChoice::PlayOffline,
            _ => OutdatedChoice::Cancel,
        }
    }

    fn prompt_lease_warning(
        &self,
        game: &str,
        other_device: &str,
        started_ago: &str,
    ) -> LeaseChoice {
        let title = format!(
            "savesync — Active Session Warning ({})",
            sanitize_display(game)
        );
        let text = format!(
            "'{}' was started on '{}' ({}) and has not synced on exit yet.\n\nIt may still be running or suspended. Playing here now could cause an unmergeable save conflict.",
            sanitize_display(game),
            sanitize_display(other_device),
            sanitize_display(started_ago)
        );
        let args = vec![
            "--question".into(),
            "--no-markup".into(),
            "--default-cancel".into(),
            ZENITY_DIALOG_WIDTH.into(),
            format!("--title={title}"),
            format!("--text={text}"),
            "--ok-label=Launch Anyway".into(),
            "--cancel-label=Cancel".into(),
        ];
        match self.run_dialog(&args) {
            Some((0, _)) => LeaseChoice::Continue,
            _ => LeaseChoice::Cancel,
        }
    }

    fn prompt_conflict(
        &self,
        game: &str,
        local_summary: &str,
        server_summary: &str,
        allow_play_offline: bool,
        server_backed_up: bool,
    ) -> ConflictChoice {
        let title = format!("savesync — Save Conflict ({})", sanitize_display(game));
        let backup_note = if server_backed_up {
            "Both versions are backed up locally and on the server."
        } else {
            "Local files are backed up locally (server conflict upload failed)."
        };
        let text = format!(
            "Conflicting saves detected for '{}'.\n{backup_note}\n\nLocal:  {}\nServer: {}",
            sanitize_display(game),
            sanitize_display(local_summary),
            sanitize_display(server_summary)
        );
        let mut args = vec![
            "--question".into(),
            "--no-markup".into(),
            "--default-cancel".into(),
            ZENITY_DIALOG_WIDTH.into(),
            format!("--title={title}"),
            format!("--text={text}"),
            "--ok-label=Keep Local".into(),
            "--cancel-label=Abort / Do Nothing".into(),
            "--extra-button=Use Server".into(),
        ];
        if allow_play_offline {
            args.push("--extra-button=Play Offline".into());
        }
        match self.run_dialog(&args) {
            Some((0, _)) => ConflictChoice::KeepLocal,
            Some((_, out)) if out == "Use Server" => ConflictChoice::UseServer,
            Some((_, out)) if out == "Play Offline" && allow_play_offline => {
                ConflictChoice::PlayOffline
            }
            _ => ConflictChoice::Abort,
        }
    }

    fn prompt_mass_delete(&self, game: &str, prev_count: usize) -> ConfirmChoice {
        let title = format!(
            "savesync — Mass Deletion Guard ({})",
            sanitize_display(game)
        );
        let text = format!(
            "All {prev_count} previously synced save file(s) for '{}' are missing locally.\n\nDo you really want to upload an empty save set and delete saves on the server?",
            sanitize_display(game)
        );
        let args = vec![
            "--question".into(),
            "--no-markup".into(),
            "--default-cancel".into(),
            ZENITY_DIALOG_WIDTH.into(),
            format!("--title={title}"),
            format!("--text={text}"),
            "--ok-label=Delete Server Saves".into(),
            "--cancel-label=Cancel".into(),
        ];
        match self.run_dialog(&args) {
            Some((0, _)) => ConfirmChoice::Proceed,
            _ => ConfirmChoice::Cancel,
        }
    }

    fn prompt_repo_mismatch(
        &self,
        game: &str,
        expected_repo: &str,
        actual_repo: &str,
    ) -> ConfirmChoice {
        let title = format!(
            "savesync — Server Repository Changed ({})",
            sanitize_display(game)
        );
        let text = format!(
            "The server reported a different repository ID for '{}'.\n\nExpected: {}\nServer:   {}\n\nContinue syncing against this repository?",
            sanitize_display(game),
            sanitize_display(expected_repo),
            sanitize_display(actual_repo)
        );
        let args = vec![
            "--question".into(),
            "--no-markup".into(),
            "--default-cancel".into(),
            ZENITY_DIALOG_WIDTH.into(),
            format!("--title={title}"),
            format!("--text={text}"),
            "--ok-label=Continue".into(),
            "--cancel-label=Abort".into(),
        ];
        match self.run_dialog(&args) {
            Some((0, _)) => ConfirmChoice::Proceed,
            _ => ConfirmChoice::Cancel,
        }
    }

    fn notify_info(&self, title: &str, message: &str) {
        let args = vec![
            "--info".into(),
            "--no-markup".into(),
            ZENITY_DIALOG_WIDTH.into(),
            format!("--title={}", sanitize_display(title)),
            format!("--text={}", sanitize_multiline(message)),
        ];
        let _ = self.run_dialog(&args);
    }

    fn notify_error(&self, title: &str, message: &str) {
        let args = vec![
            "--error".into(),
            "--no-markup".into(),
            ZENITY_DIALOG_WIDTH.into(),
            format!("--title={}", sanitize_display(title)),
            format!("--text={}", sanitize_multiline(message)),
        ];
        let _ = self.run_dialog(&args);
    }
}

/// macOS native AppleScript UI backend (passes all dynamic strings via `on run argv`
/// — zero AppleScript source interpolation, no System Events TCC prompts).
pub struct OsascriptUi;

impl OsascriptUi {
    fn display_dialog_3(
        &self,
        title: &str,
        body: &str,
        b1: &str,
        b2: &str,
        b3: Option<&str>,
    ) -> Option<String> {
        let script = if b3.is_some() {
            "on run argv\n\
             set dlgTitle to item 1 of argv\n\
             set dlgBody to item 2 of argv\n\
             set btn1 to item 3 of argv\n\
             set btn2 to item 4 of argv\n\
             set btn3 to item 5 of argv\n\
             set r to display dialog dlgBody with title dlgTitle buttons {btn1, btn2, btn3} default button btn1 cancel button btn1 giving up after 300\n\
             return button returned of r\n\
             end run"
        } else {
            "on run argv\n\
             set dlgTitle to item 1 of argv\n\
             set dlgBody to item 2 of argv\n\
             set btn1 to item 3 of argv\n\
             set btn2 to item 4 of argv\n\
             set r to display dialog dlgBody with title dlgTitle buttons {btn1, btn2} default button btn1 cancel button btn1 giving up after 300\n\
             return button returned of r\n\
             end run"
        };
        let mut cmd = Command::new("osascript");
        cmd.args([
            "-e",
            script,
            "--",
            &sanitize_display(title),
            &sanitize_multiline(body),
            b1,
            b2,
        ]);
        if let Some(third) = b3 {
            cmd.arg(third);
        }
        let out = cmd.output().ok()?;
        if !out.status.success() {
            return None;
        }
        Some(String::from_utf8_lossy(&out.stdout).trim().to_owned())
    }

    fn display_dialog_ok(&self, title: &str, body: &str) {
        let script = "on run argv\n\
            set dlgTitle to item 1 of argv\n\
            set dlgBody to item 2 of argv\n\
            display dialog dlgBody with title dlgTitle buttons {\"OK\"} default button \"OK\" giving up after 300\n\
            end run";
        let _ = Command::new("osascript")
            .args([
                "-e",
                script,
                "--",
                &sanitize_display(title),
                &sanitize_multiline(body),
            ])
            .output();
    }

    fn choose_from_list(&self, title: &str, prompt: &str, choices: &[&str]) -> Option<String> {
        let script = "on run argv\n\
            set dlgTitle to item 1 of argv\n\
            set dlgPrompt to item 2 of argv\n\
            set opts to items 3 thru -1 of argv\n\
            set picked to choose from list opts with title dlgTitle with prompt dlgPrompt default items {item 1 of opts}\n\
            if picked is false then return \"\"\n\
            return item 1 of picked\n\
            end run";
        let mut cmd = Command::new("osascript");
        cmd.args([
            "-e",
            script,
            "--",
            &sanitize_display(title),
            &sanitize_multiline(prompt),
        ]);
        for c in choices {
            cmd.arg(c);
        }
        let out = cmd.output().ok()?;
        if !out.status.success() {
            return None;
        }
        let s = String::from_utf8_lossy(&out.stdout).trim().to_owned();
        (!s.is_empty()).then_some(s)
    }
}

impl Ui for OsascriptUi {
    fn start_progress(&self, _title: &str, _message: &str) -> ProgressHandle {
        ProgressHandle::noop()
    }

    fn prompt_offline(&self, game: &str, reason: &str) -> OfflineChoice {
        let body = format!(
            "Cannot reach save server for '{}':\n\n{}",
            sanitize_display(game),
            sanitize_display(reason)
        );
        match self
            .display_dialog_3("savesync", &body, "Cancel", "Retry", Some("Play Offline"))
            .as_deref()
        {
            Some("Play Offline") => OfflineChoice::PlayOffline,
            Some("Retry") => OfflineChoice::Retry,
            _ => OfflineChoice::Cancel,
        }
    }

    fn prompt_outdated_config(&self, game: &str, local_rv: u32, server_rv: u32) -> OutdatedChoice {
        let body = format!(
            "Local savesync rules for '{}' (v{local_rv}) are older than the server head (v{server_rv}). Deploy your updated config before syncing, or play offline.",
            sanitize_display(game)
        );
        match self
            .display_dialog_3("savesync", &body, "Cancel", "Play Offline", None)
            .as_deref()
        {
            Some("Play Offline") => OutdatedChoice::PlayOffline,
            _ => OutdatedChoice::Cancel,
        }
    }

    fn prompt_lease_warning(
        &self,
        game: &str,
        other_device: &str,
        started_ago: &str,
    ) -> LeaseChoice {
        let body = format!(
            "'{}' was started on '{}' ({}) and has not synced on exit yet. Launch anyway?",
            sanitize_display(game),
            sanitize_display(other_device),
            sanitize_display(started_ago)
        );
        match self
            .display_dialog_3("savesync", &body, "Cancel", "Launch Anyway", None)
            .as_deref()
        {
            Some("Launch Anyway") => LeaseChoice::Continue,
            _ => LeaseChoice::Cancel,
        }
    }

    fn prompt_conflict(
        &self,
        game: &str,
        local_summary: &str,
        server_summary: &str,
        allow_play_offline: bool,
        server_backed_up: bool,
    ) -> ConflictChoice {
        let backup_note = if server_backed_up {
            "Both backed up locally and on server."
        } else {
            "Backed up locally (server upload failed)."
        };
        let prompt = format!(
            "Conflicting saves for '{}' ({backup_note})\nLocal: {}\nServer: {}",
            sanitize_display(game),
            sanitize_display(local_summary),
            sanitize_display(server_summary)
        );
        let choices: Vec<&str> = if allow_play_offline {
            vec![
                "Abort / Do Nothing",
                "Keep Local",
                "Use Server",
                "Play Offline",
            ]
        } else {
            vec!["Abort / Do Nothing", "Keep Local", "Use Server"]
        };
        match self
            .choose_from_list("savesync — Conflict", &prompt, &choices)
            .as_deref()
        {
            Some("Keep Local") => ConflictChoice::KeepLocal,
            Some("Use Server") => ConflictChoice::UseServer,
            Some("Play Offline") if allow_play_offline => ConflictChoice::PlayOffline,
            _ => ConflictChoice::Abort,
        }
    }

    fn prompt_mass_delete(&self, game: &str, prev_count: usize) -> ConfirmChoice {
        let body = format!(
            "All {prev_count} tracked save file(s) for '{}' are missing locally. Delete saves on server?",
            sanitize_display(game)
        );
        match self
            .display_dialog_3("savesync", &body, "Cancel", "Delete Server Saves", None)
            .as_deref()
        {
            Some("Delete Server Saves") => ConfirmChoice::Proceed,
            _ => ConfirmChoice::Cancel,
        }
    }

    fn prompt_repo_mismatch(
        &self,
        game: &str,
        expected_repo: &str,
        actual_repo: &str,
    ) -> ConfirmChoice {
        let body = format!(
            "Server repository ID changed for '{}' (expected {}, got {}). Continue?",
            sanitize_display(game),
            sanitize_display(expected_repo),
            sanitize_display(actual_repo)
        );
        match self
            .display_dialog_3("savesync", &body, "Abort", "Continue", None)
            .as_deref()
        {
            Some("Continue") => ConfirmChoice::Proceed,
            _ => ConfirmChoice::Cancel,
        }
    }

    fn notify_info(&self, title: &str, message: &str) {
        self.display_dialog_ok(title, message);
    }

    fn notify_error(&self, title: &str, message: &str) {
        self.display_dialog_ok(title, message);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn zenity_stderr_filter_hides_layout_noise_but_keeps_display_errors() {
        let layout_noise = "\
(zenity:1): Gtk-WARNING **: 18:38:41.250: Widget reports min height of 21 for width of 257, but overall min height of 24
(zenity:1): Gtk-WARNING **: 18:38:41.251: Widget reports min width of 148 for height of 80, but min height of 192 for width of 412";
        assert_eq!(filter_zenity_stderr(1, layout_noise), None);
        assert_eq!(filter_zenity_stderr(0, "anything"), None);

        let display_err = "(zenity:1): Gtk-WARNING **: 18:39:53.256: Failed to open display";
        assert_eq!(
            filter_zenity_stderr(1, display_err).as_deref(),
            Some(display_err)
        );
        assert_eq!(
            filter_zenity_stderr(255, layout_noise).as_deref(),
            Some(layout_noise)
        );
    }
}
