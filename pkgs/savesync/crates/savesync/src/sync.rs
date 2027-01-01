use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::os::unix::process::ExitStatusExt;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitStatus};
use std::sync::{Arc, Condvar, Mutex};
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use fs2::FileExt;
use savesync_core::api::{GameStateResponse, RevisionSummary};
use savesync_core::manifest::{
    Manifest, ManifestDiff, RootRules, hex_encode, normalize_rules_map, sanitize_display,
    validate_game_id, validate_manifest_path, validate_rev_id,
};
use savesync_core::scan::{CompiledRoot, required_roots_from_manifest, scan_roots};
use sha2::{Digest, Sha256};
use signal_hook::consts::signal::{SIGHUP, SIGINT, SIGTERM};
use signal_hook::iterator::Signals;
use uuid::Uuid;

use crate::apply::{
    DeletionScope, LocalState, PersistedDeletionScope, PreApplyState,
    apply_manifest_transactionally, apply_staged_files, clear_applying_journal, clear_local_state,
    create_rolling_backup, filter_cached_base_manifest, filter_manifest_for_apply,
    load_applying_journal, load_local_state, restore_from_backup, save_local_state,
};
use crate::config::{ClientConfig, ensure_private_dir};
use crate::env::{configure_child_env, is_disabled, is_reentrant_for};
use crate::http::{ApiError, HttpClient};
use crate::ui::{
    ConfirmChoice, ConflictChoice, LeaseChoice, OfflineChoice, OutdatedChoice, ProgressHandle, Ui,
};

const HEARTBEAT_INTERVAL: Duration = Duration::from_secs(60);

pub struct SyncContext<'a> {
    pub cfg: &'a ClientConfig,
    pub state_dir: &'a Path,
    pub ui: &'a dyn Ui,
}

impl<'a> SyncContext<'a> {
    fn connect(&self) -> Result<HttpClient, String> {
        let url = self.cfg.resolve_server_url()?;
        let token = self.cfg.read_token()?;
        HttpClient::new(
            url,
            self.cfg.proxy.as_deref(),
            token.as_deref(),
            self.cfg.allow_insecure_http,
        )
    }

    fn acquire_game_lock(&self, game_id: &str, non_blocking: bool) -> Result<Option<File>, String> {
        let locks_dir = self.state_dir.join("locks");
        ensure_private_dir(&locks_dir)?;
        let lock_path = locks_dir.join(format!("{game_id}.lock"));
        let file = OpenOptions::new()
            .create(true)
            .read(true)
            .write(true)
            .truncate(false)
            .open(&lock_path)
            .map_err(|e| format!("failed to open lock {}: {e}", lock_path.display()))?;
        if non_blocking {
            match file.try_lock_exclusive() {
                Ok(()) => Ok(Some(file)),
                Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => Ok(None),
                Err(e) => Err(format!("lock error on {}: {e}", lock_path.display())),
            }
        } else {
            file.lock_exclusive()
                .map_err(|e| format!("failed to lock {}: {e}", lock_path.display()))?;
            Ok(Some(file))
        }
    }

    /// Runs a game command wrapped in transactional pre-launch and post-exit sync.
    pub fn run_game(&self, game_id: &str, cmd_args: &[String]) -> Result<i32, String> {
        if cmd_args.is_empty() {
            return Err("missing command to execute after '--'".to_owned());
        }

        if is_disabled() || is_reentrant_for(game_id) {
            return spawn_passthrough(cmd_args, None);
        }

        let mut already_notified = false;
        let res = self.run_game_inner(game_id, cmd_args, &mut already_notified);
        if let Err(ref e) = res
            && !already_notified
        {
            self.ui.notify_error(&format!("savesync — {game_id}"), e);
        }
        res
    }

    fn run_game_inner(
        &self,
        game_id: &str,
        cmd_args: &[String],
        already_notified: &mut bool,
    ) -> Result<i32, String> {
        let _lock = self.acquire_game_lock(game_id, false)?;
        let roots = self.cfg.compile_game_roots(game_id)?;
        let (local_rv, local_rules) = self.cfg.compile_game_rules(game_id)?;
        let mut local_state = load_local_state(self.state_dir, game_id)?;

        // Recover any interrupted apply before scanning or touching the server.
        self.recover_interrupted_apply(game_id, &roots, local_rv, &local_rules, &mut local_state)?;

        let mut active_client: Option<HttpClient> = None;
        let mut active_lease_id: Option<String> = None;
        let mut offline_mode = false;

        // Pre-launch check-in loop (supports Retry).
        loop {
            let client = match self.connect() {
                Ok(c) => c,
                Err(e) => match self.ui.prompt_offline(game_id, &e) {
                    OfflineChoice::PlayOffline => {
                        validate_local_state_rules(
                            game_id,
                            local_state.as_ref(),
                            &roots,
                            local_rv,
                            &local_rules,
                        )?;
                        offline_mode = true;
                        break;
                    }
                    OfflineChoice::Retry => continue,
                    OfflineChoice::Cancel => return Ok(1),
                },
            };

            let progress = self.ui.start_progress(
                &format!("savesync — {game_id}"),
                "Checking for newer saves...",
            );
            let state_res = client.get_game_state(game_id);
            progress.finish();

            let remote = match state_res {
                Ok(r) => r,
                Err(ApiError::Unreachable(msg)) => match self.ui.prompt_offline(game_id, &msg) {
                    OfflineChoice::PlayOffline => {
                        validate_local_state_rules(
                            game_id,
                            local_state.as_ref(),
                            &roots,
                            local_rv,
                            &local_rules,
                        )?;
                        offline_mode = true;
                        break;
                    }
                    OfflineChoice::Retry => continue,
                    OfflineChoice::Cancel => return Ok(1),
                },
                Err(e) => {
                    return Err(e.to_string());
                }
            };

            // Verify repo_id continuity (guards against a freshly wiped server).
            if let Some(ref st) = local_state
                && st.repo_id != remote.repo_id
            {
                match self
                    .ui
                    .prompt_repo_mismatch(game_id, &st.repo_id, &remote.repo_id)
                {
                    ConfirmChoice::Proceed => {
                        local_state = None;
                    }
                    ConfirmChoice::Cancel => return Ok(1),
                }
            }

            validate_local_state_rules(
                game_id,
                local_state.as_ref(),
                &roots,
                local_rv,
                &local_rules,
            )?;

            // Enforce rules compatibility before lease prompts or fast-paths.
            if let Some(ref remote_manifest) = remote.manifest {
                match check_rules_compatibility(local_rv, &local_rules, remote_manifest) {
                    Ok(_) => {}
                    Err(RulesError::ClientOutdated {
                        local_rv,
                        server_rv,
                    }) => match self.ui.prompt_outdated_config(game_id, local_rv, server_rv) {
                        OutdatedChoice::PlayOffline => {
                            offline_mode = true;
                            break;
                        }
                        OutdatedChoice::Cancel => return Ok(1),
                    },
                    Err(e @ RulesError::RulesDiverged { .. }) => {
                        return Err(e.format_message(game_id, "server head"));
                    }
                }
            }

            // Advisory active-session lease warning (catches suspended Steam Deck).
            // Skip if the lease belongs to this own device: our local flock already
            // proves any earlier instance here exited or crashed.
            if let Some(ref lease) = remote.lease
                && remote.your_device.as_deref() != Some(lease.device.as_str())
            {
                let ago = format_age(lease.started_at);
                match self.ui.prompt_lease_warning(game_id, &lease.device, &ago) {
                    LeaseChoice::Continue => {}
                    LeaseChoice::Cancel => return Ok(1),
                }
            }

            let required_roots = required_roots_for_state(local_state.as_ref(), &roots, local_rv);
            let local_manifest =
                scan_roots(&roots, local_rv, &required_roots).map_err(|e| e.to_string())?;

            match self.reconcile_pre_launch(
                &client,
                game_id,
                &roots,
                local_rv,
                &local_rules,
                &mut local_state,
                &local_manifest,
                &remote,
            )? {
                PreLaunchOutcome::Ready(_) => {
                    if let Ok(lease_resp) = client.acquire_lease(game_id, true) {
                        active_lease_id = Some(lease_resp.lease.lease_id);
                    }
                    active_client = Some(client);
                    break;
                }
                PreLaunchOutcome::PlayOffline => {
                    offline_mode = true;
                    break;
                }
                PreLaunchOutcome::Abort => return Ok(1),
            }
        }

        // Launch the game with untouched Steam env and Condvar-driven lease heartbeat.
        let stop_hb = Arc::new((Mutex::new(false), Condvar::new()));
        let hb_handle = if let (Some(lease_id), Some(client)) = (&active_lease_id, &active_client) {
            let hb_client = client.clone();
            let gid = game_id.to_owned();
            let lid = lease_id.clone();
            let stop_pair = Arc::clone(&stop_hb);
            Some(thread::spawn(move || {
                let (lock, cvar) = &*stop_pair;
                let mut stopped = lock.lock().unwrap_or_else(|e| e.into_inner());
                while !*stopped {
                    let (guard, timeout) = cvar
                        .wait_timeout(stopped, HEARTBEAT_INTERVAL)
                        .unwrap_or_else(|e| e.into_inner());
                    stopped = guard;
                    if *stopped {
                        return;
                    }
                    if timeout.timed_out() {
                        drop(stopped);
                        let _ = hb_client.refresh_lease(&gid, &lid);
                        stopped = lock.lock().unwrap_or_else(|e| e.into_inner());
                    }
                }
            }))
        } else {
            None
        };

        let child_res = run_child_with_signals(cmd_args, game_id);

        {
            let (lock, cvar) = &*stop_hb;
            if let Ok(mut stopped) = lock.lock() {
                *stopped = true;
                cvar.notify_all();
            }
        }
        if let Some(h) = hb_handle {
            let _ = h.join();
        }

        let exit_code = match child_res {
            Ok(code) => code,
            Err(e) => {
                self.release_lease_best_effort(
                    active_client.as_ref(),
                    game_id,
                    active_lease_id.as_deref(),
                );
                return Err(e);
            }
        };

        // Post-exit scan & upload.
        let post_required = required_roots_for_state(local_state.as_ref(), &roots, local_rv);
        let post_manifest = match scan_roots(&roots, local_rv, &post_required) {
            Ok(m) => m,
            Err(e) => {
                self.release_lease_best_effort(
                    active_client.as_ref(),
                    game_id,
                    active_lease_id.as_deref(),
                );
                *already_notified = true;
                self.ui
                    .notify_error(&format!("savesync — {game_id}"), &e.to_string());
                return Err(e.to_string());
            }
        };

        let changed = match &local_state {
            Some(st) => !filter_cached_base_manifest(&st.base_manifest, &roots, local_rv)
                .content_eq(&post_manifest),
            None => !post_manifest.files.is_empty(),
        };

        if changed {
            if offline_mode {
                if let Some(ref mut st) = local_state {
                    st.pending_offline = true;
                    let _ = save_local_state(self.state_dir, game_id, st);
                }
                self.ui.notify_info(
                    &format!("savesync — {game_id}"),
                    "Offline: local save changes recorded and will sync when the server is reachable.",
                );
            } else {
                let client = match active_client.take() {
                    Some(c) => Some(c),
                    None => self.connect().ok(),
                };
                if let Some(client) = client {
                    let _ = self.post_exit_push(
                        &client,
                        game_id,
                        &roots,
                        local_rv,
                        &local_rules,
                        &mut local_state,
                        &post_manifest,
                    );
                    self.release_lease_best_effort(
                        Some(&client),
                        game_id,
                        active_lease_id.as_deref(),
                    );
                } else if let Some(ref mut st) = local_state {
                    st.pending_offline = true;
                    let _ = save_local_state(self.state_dir, game_id, st);
                }
            }
        } else {
            self.release_lease_best_effort(
                active_client.as_ref(),
                game_id,
                active_lease_id.as_deref(),
            );
        }

        Ok(exit_code)
    }

    pub fn pull_game(&self, game_id: &str) -> Result<(), String> {
        let _lock = self.acquire_game_lock(game_id, false)?;
        let roots = self.cfg.compile_game_roots(game_id)?;
        let (local_rv, local_rules) = self.cfg.compile_game_rules(game_id)?;
        let mut local_state = load_local_state(self.state_dir, game_id)?;
        self.recover_interrupted_apply(game_id, &roots, local_rv, &local_rules, &mut local_state)?;

        let client = self.connect()?;
        let remote = client.get_game_state(game_id).map_err(|e| e.to_string())?;

        if let Some(ref st) = local_state
            && st.repo_id != remote.repo_id
        {
            if self
                .ui
                .prompt_repo_mismatch(game_id, &st.repo_id, &remote.repo_id)
                != ConfirmChoice::Proceed
            {
                return Err("aborted due to repo_id mismatch".to_owned());
            }
            local_state = None;
        }

        validate_local_state_rules(
            game_id,
            local_state.as_ref(),
            &roots,
            local_rv,
            &local_rules,
        )?;
        if let Some(ref rm) = remote.manifest
            && let Err(e) = check_rules_compatibility(local_rv, &local_rules, rm)
        {
            return Err(e.format_message(game_id, "server head"));
        }

        let required_roots = required_roots_for_state(local_state.as_ref(), &roots, local_rv);
        let local_manifest =
            scan_roots(&roots, local_rv, &required_roots).map_err(|e| e.to_string())?;

        match self.reconcile_pre_launch(
            &client,
            game_id,
            &roots,
            local_rv,
            &local_rules,
            &mut local_state,
            &local_manifest,
            &remote,
        )? {
            PreLaunchOutcome::Ready(action) => {
                action.print(game_id);
                Ok(())
            }
            PreLaunchOutcome::PlayOffline | PreLaunchOutcome::Abort => {
                Err("sync aborted by user".to_owned())
            }
        }
    }

    pub fn push_game(&self, game_id: &str, message: Option<&str>) -> Result<(), String> {
        let _lock = self.acquire_game_lock(game_id, false)?;
        let roots = self.cfg.compile_game_roots(game_id)?;
        let (local_rv, local_rules) = self.cfg.compile_game_rules(game_id)?;
        let mut local_state = load_local_state(self.state_dir, game_id)?;
        self.recover_interrupted_apply(game_id, &roots, local_rv, &local_rules, &mut local_state)?;

        let client = self.connect()?;
        let remote = client.get_game_state(game_id).map_err(|e| e.to_string())?;

        if let Some(ref st) = local_state
            && st.repo_id != remote.repo_id
        {
            if self
                .ui
                .prompt_repo_mismatch(game_id, &st.repo_id, &remote.repo_id)
                != ConfirmChoice::Proceed
            {
                return Err("aborted due to repo_id mismatch".to_owned());
            }
            local_state = None;
        }

        validate_local_state_rules(
            game_id,
            local_state.as_ref(),
            &roots,
            local_rv,
            &local_rules,
        )?;
        if let Some(ref rm) = remote.manifest {
            if let Err(e) = check_rules_compatibility(local_rv, &local_rules, rm) {
                return Err(e.format_message(game_id, "server head"));
            }
            filter_manifest_for_apply(rm, &roots, local_rv)?;
        }

        let filtered_base = local_state
            .as_ref()
            .map(|s| filter_cached_base_manifest(&s.base_manifest, &roots, local_rv));
        let filtered_base_count = filtered_base.as_ref().map_or(0, |m| m.files.len());
        let required_roots = filtered_base
            .as_ref()
            .map(required_roots_from_manifest)
            .unwrap_or_default();
        let local_manifest =
            scan_roots(&roots, local_rv, &required_roots).map_err(|e| e.to_string())?;

        if filtered_base_count > 0
            && local_manifest.files.is_empty()
            && self.ui.prompt_mass_delete(game_id, filtered_base_count) != ConfirmChoice::Proceed
        {
            return Err("push aborted: mass-deletion guard".to_owned());
        }

        if let Some(ref remote_manifest) = remote.manifest
            && local_manifest.content_eq(remote_manifest)
            && local_manifest.rules_eq(remote_manifest)
        {
            let head_rev = remote.head_rev.clone();
            let file_count = local_manifest.files.len();
            let st = LocalState {
                repo_id: remote.repo_id,
                base_rev: remote.head_rev,
                base_manifest: local_manifest,
                pending_offline: false,
            };
            save_local_state(self.state_dir, game_id, &st)?;
            SyncAction::UpToDate {
                rev: head_rev,
                files: file_count,
            }
            .print(game_id);
            return Ok(());
        }

        let remote_head = remote.head_rev.as_deref().zip(remote.manifest.as_ref());
        let action = self.push_with_conflict_handling(
            &client,
            game_id,
            &roots,
            local_rv,
            &local_rules,
            &mut local_state,
            &local_manifest,
            remote_head,
            message.unwrap_or("manual push"),
            false,
        )?;
        action.print(game_id);
        Ok(())
    }

    /// Push-only flush of all already-enrolled games with dirty/pending local
    /// changes. In `--non-interactive` mode (`non_interactive = true`), skips
    /// locked games, skips unenrolled games, refuses mass-deletions, and
    /// uploads conflicts via `POST /conflicts` without mutating local files.
    pub fn flush_all(&self, non_interactive: bool) -> Result<(), String> {
        let client = match self.connect() {
            Ok(c) => c,
            Err(e) => {
                if non_interactive {
                    eprintln!("savesync flush: server unavailable ({e}); skipping");
                    return Ok(());
                }
                return Err(e);
            }
        };

        let mut any_output = false;

        for game_id in self.cfg.games.keys() {
            let Some(_lock) = self.acquire_game_lock(game_id, non_interactive)? else {
                continue;
            };
            let Some(mut st) = load_local_state(self.state_dir, game_id)? else {
                // Skip games that have never been enrolled on this machine.
                continue;
            };
            let Ok(roots) = self.cfg.compile_game_roots(game_id) else {
                continue;
            };
            let Ok((local_rv, local_rules)) = self.cfg.compile_game_rules(game_id) else {
                continue;
            };
            if load_applying_journal(self.state_dir, game_id)?.is_some() {
                eprintln!(
                    "savesync flush: skipping '{game_id}': interrupted apply pending recovery"
                );
                any_output = true;
                continue;
            }
            if let Err(e) =
                validate_local_state_rules(game_id, Some(&st), &roots, local_rv, &local_rules)
            {
                eprintln!("savesync flush: skipping '{game_id}': {e}");
                any_output = true;
                continue;
            }
            let filtered_base = filter_cached_base_manifest(&st.base_manifest, &roots, local_rv);
            let required_roots = required_roots_from_manifest(&filtered_base);
            let local_manifest = match scan_roots(&roots, local_rv, &required_roots) {
                Ok(m) => m,
                Err(e) => {
                    eprintln!("savesync flush: skipping '{game_id}': {e}");
                    any_output = true;
                    continue;
                }
            };
            if filtered_base.content_eq(&local_manifest) && !st.pending_offline {
                continue;
            }
            if !filtered_base.files.is_empty() && local_manifest.files.is_empty() {
                eprintln!("savesync flush: skipping '{game_id}': mass-deletion guard triggered");
                any_output = true;
                continue;
            }

            let remote = match client.get_game_state(game_id) {
                Ok(r) => r,
                Err(ApiError::Unreachable(msg)) if non_interactive => {
                    eprintln!("savesync flush: server unreachable ({msg}); stopping");
                    return Ok(());
                }
                Err(e) => {
                    eprintln!("savesync flush: '{game_id}' error: {e}");
                    any_output = true;
                    continue;
                }
            };
            if st.repo_id != remote.repo_id {
                eprintln!("savesync flush: '{game_id}' skipped due to repo_id mismatch");
                any_output = true;
                continue;
            }
            if let Some(ref rm) = remote.manifest
                && let Err(e) = check_rules_compatibility(local_rv, &local_rules, rm)
            {
                eprintln!(
                    "savesync flush: skipping '{game_id}': {}",
                    e.format_message(game_id, "server head")
                );
                any_output = true;
                continue;
            }

            if let Some(ref rm) = remote.manifest {
                match filter_manifest_for_apply(rm, &roots, local_rv) {
                    Ok(filtered_rm) => {
                        if local_manifest.content_eq(&filtered_rm.manifest) {
                            let head_rev = remote.head_rev.clone();
                            let file_count = local_manifest.files.len();
                            st.base_rev = remote.head_rev;
                            st.base_manifest = if local_manifest.rules_eq(rm) {
                                local_manifest
                            } else {
                                filtered_rm.manifest
                            };
                            st.pending_offline = false;
                            save_local_state(self.state_dir, game_id, &st)?;
                            SyncAction::UpToDate {
                                rev: head_rev,
                                files: file_count,
                            }
                            .print(game_id);
                            any_output = true;
                            continue;
                        }
                    }
                    Err(e) => {
                        eprintln!("savesync flush: skipping '{game_id}': {e}");
                        any_output = true;
                        continue;
                    }
                }
            }

            if remote.head_rev == st.base_rev {
                match self.upload_and_commit_raw(
                    &client,
                    game_id,
                    &roots,
                    st.base_rev.clone(),
                    &local_manifest,
                    Some("flush offline changes".into()),
                ) {
                    Ok((rev_id, repo_id)) => {
                        let prev_rev = st.base_rev.clone();
                        let stat = SyncStat::compute(
                            prev_rev,
                            rev_id.clone(),
                            remote.manifest.as_ref(),
                            &local_manifest,
                            None,
                        );
                        st.repo_id = repo_id;
                        st.base_rev = Some(rev_id);
                        st.base_manifest = local_manifest;
                        st.pending_offline = false;
                        if let Err(e) = save_local_state(self.state_dir, game_id, &st) {
                            eprintln!("savesync flush: failed to save state for '{game_id}': {e}");
                        }
                        SyncAction::Pushed(stat).print(game_id);
                        any_output = true;
                    }
                    Err(ApiError::Conflict(_)) => {
                        let _ = self.upload_conflict_snapshot(
                            &client,
                            game_id,
                            &roots,
                            st.base_rev.clone(),
                            &local_manifest,
                            "offline flush conflict backup",
                        );
                        eprintln!(
                            "savesync flush: '{game_id}' raced with another commit (conflict backed up on server; resolve on next launch)"
                        );
                        any_output = true;
                    }
                    Err(e) => {
                        eprintln!("savesync flush: '{game_id}' push failed: {e}");
                        any_output = true;
                    }
                }
            } else {
                // Server advanced: back up local changes as a conflict revision
                // without touching local files; interactive launch resolves later.
                let _ = self.upload_conflict_snapshot(
                    &client,
                    game_id,
                    &roots,
                    st.base_rev.clone(),
                    &local_manifest,
                    "offline flush conflict backup",
                );
                eprintln!(
                    "savesync flush: '{game_id}' has conflict (backed up on server; resolve on next launch)"
                );
                any_output = true;
            }
        }
        if !any_output {
            println!("Nothing to flush.");
        }
        Ok(())
    }

    pub fn status(&self, game_filter: Option<&str>) -> Result<(), String> {
        let client = self.connect().ok();
        let games: Vec<&String> = match game_filter {
            Some(id) => {
                if !self.cfg.games.contains_key(id) {
                    return Err(format!("unknown game '{id}'"));
                }
                vec![self.cfg.games.get_key_value(id).unwrap().0]
            }
            None => self.cfg.games.keys().collect(),
        };

        for game_id in games {
            let st = load_local_state(self.state_dir, game_id)?;
            let roots = self.cfg.compile_game_roots(game_id);
            let game_rules = self.cfg.compile_game_rules(game_id);
            let local_desc = match (&roots, &game_rules) {
                (Ok(r), Ok((local_rv, local_rules))) => {
                    match scan_roots(r, *local_rv, &HashSet::new()) {
                        Ok(m) => {
                            let flag = match st.as_ref() {
                                Some(s) => match check_rules_compatibility(
                                    *local_rv,
                                    local_rules,
                                    &s.base_manifest,
                                ) {
                                    Ok(_) => {
                                        let filtered_base = filter_cached_base_manifest(
                                            &s.base_manifest,
                                            r,
                                            *local_rv,
                                        );
                                        if !filtered_base.content_eq(&m) {
                                            " [DIRTY]"
                                        } else {
                                            ""
                                        }
                                    }
                                    Err(_) => " [BASE RULES MISMATCH]",
                                },
                                None => "",
                            };
                            format!("{} files ({} bytes){flag}", m.files.len(), m.total_bytes())
                        }
                        Err(e) => format!("scan error: {e}"),
                    }
                }
                (Err(e), _) | (_, Err(e)) => format!("path error: {e}"),
            };

            let remote_desc = match &client {
                Some(c) => match c.get_game_state(game_id) {
                    Ok(r) => {
                        let head = r
                            .head
                            .as_ref()
                            .map(|h| {
                                format!(
                                    "{} by {} ({} files)",
                                    short_rev(&h.rev_id),
                                    sanitize_display(&h.device),
                                    h.file_count
                                )
                            })
                            .unwrap_or_else(|| "empty".into());
                        let rules_note = match (&r.manifest, &game_rules) {
                            (Some(rm), Ok((local_rv, local_rules))) => {
                                match check_rules_compatibility(*local_rv, local_rules, rm) {
                                    Ok(RulesCompat::Exact) => String::new(),
                                    Ok(RulesCompat::Upgrade { from_rv, to_rv }) => {
                                        format!(" [rules v{from_rv} -> v{to_rv}]")
                                    }
                                    Err(RulesError::ClientOutdated {
                                        local_rv,
                                        server_rv,
                                    }) => {
                                        format!(
                                            " [OUTDATED: local v{local_rv} < server v{server_rv}]"
                                        )
                                    }
                                    Err(RulesError::RulesDiverged { version }) => {
                                        format!(" [RULES DIVERGED at v{version}]")
                                    }
                                }
                            }
                            _ => String::new(),
                        };
                        let lease = r
                            .lease
                            .as_ref()
                            .map(|l| format!(" [ACTIVE LEASE: {}]", sanitize_display(&l.device)))
                            .unwrap_or_default();
                        format!("{head}{rules_note}{lease}")
                    }
                    Err(e) => format!("error ({e})"),
                },
                None => "offline".into(),
            };

            let base = st
                .as_ref()
                .and_then(|s| s.base_rev.as_deref())
                .map(short_rev)
                .unwrap_or_else(|| "none".into());
            println!("{game_id}: base={base} | local={local_desc} | server={remote_desc}");
        }
        Ok(())
    }

    pub fn log_game(&self, game_id: &str, limit: usize) -> Result<(), String> {
        validate_game_id(game_id).map_err(|e| e.to_string())?;
        let client = self.connect()?;
        let list = client
            .list_revisions(game_id, limit)
            .map_err(|e| e.to_string())?;
        if list.revisions.is_empty() {
            println!("No revisions recorded for '{game_id}'.");
            return Ok(());
        }
        for rev in list.revisions {
            let msg = rev.message.as_deref().unwrap_or("");
            println!(
                "{} [{}] {} ({} files, {} bytes) {} {}",
                rev.rev_id,
                rev.kind,
                sanitize_display(&rev.device),
                rev.file_count,
                rev.total_bytes,
                format_age(rev.created_at),
                sanitize_display(msg)
            );
        }
        Ok(())
    }

    pub fn restore_revision(&self, game_id: &str, rev_id: &str) -> Result<(), String> {
        validate_game_id(game_id).map_err(|e| e.to_string())?;
        validate_rev_id(rev_id).map_err(|e| e.to_string())?;
        let _lock = self.acquire_game_lock(game_id, false)?;
        let roots = self.cfg.compile_game_roots(game_id)?;
        let (local_rv, local_rules) = self.cfg.compile_game_rules(game_id)?;
        let mut local_state = load_local_state(self.state_dir, game_id)?;
        self.recover_interrupted_apply(game_id, &roots, local_rv, &local_rules, &mut local_state)?;
        let current_local =
            scan_roots(&roots, local_rv, &HashSet::new()).map_err(|e| e.to_string())?;

        let client = self.connect()?;
        let remote = client.get_game_state(game_id).map_err(|e| e.to_string())?;
        let detail = client
            .get_revision(game_id, rev_id)
            .map_err(|e| e.to_string())?;

        // Block outdated clients from restoring old revisions against a newer head,
        // and block restoring newer or diverged conflict revisions.
        if let Some(ref rm) = remote.manifest {
            if let Err(e) = check_rules_compatibility(local_rv, &local_rules, rm) {
                return Err(e.format_message(game_id, "server head"));
            }
            filter_manifest_for_apply(rm, &roots, local_rv)?;
        }
        if let Err(e) = check_rules_compatibility(local_rv, &local_rules, &detail.manifest) {
            return Err(e.format_message(game_id, &format!("revision {}", short_rev(rev_id))));
        }

        let filtered = filter_manifest_for_apply(&detail.manifest, &roots, local_rv)?;
        if !filtered.skipped.is_empty() {
            eprintln!(
                "savesync: skipping {} path(s) outside current rules from revision {}",
                filtered.skipped.len(),
                short_rev(&detail.summary.rev_id)
            );
        }

        let prev_base = local_state
            .as_ref()
            .filter(|s| s.repo_id == remote.repo_id)
            .map(|s| &s.base_manifest);
        if let Some(base) = prev_base {
            if let Err(e) = check_rules_compatibility(local_rv, &local_rules, base) {
                return Err(e.format_message(game_id, "local state"));
            }
            filter_manifest_for_apply(base, &roots, local_rv)?;
        }
        let (deletion_scope, legacy_preserved) =
            compute_deletion_scope(&detail.manifest, prev_base, local_rv);
        if legacy_preserved
            && current_local
                .files
                .keys()
                .any(|k| !filtered.manifest.files.contains_key(k))
        {
            eprintln!(
                "savesync: preserving local files absent from legacy v1 revision {}",
                short_rev(&detail.summary.rev_id)
            );
        }

        // Anchor post-restore state to the existing local base (or current server
        // head on a fresh device) so restored files remain dirty relative to head
        // and the next pull/launch does not silently clobber them.
        let desired_post_state = match local_state {
            Some(mut st) if st.repo_id == remote.repo_id => {
                st.pending_offline = true;
                st
            }
            _ => {
                let head_base = match remote.manifest {
                    Some(ref rm) => filter_manifest_for_apply(rm, &roots, local_rv)?.manifest,
                    None => Manifest::default(),
                };
                LocalState {
                    repo_id: remote.repo_id.clone(),
                    base_rev: remote.head_rev.clone(),
                    base_manifest: head_base,
                    pending_offline: true,
                }
            }
        };

        let staging = self.download_manifest_blobs(
            &client,
            game_id,
            &roots,
            &current_local,
            &filtered.manifest,
        )?;
        let backup_res = apply_manifest_transactionally(
            self.state_dir,
            game_id,
            &remote.repo_id,
            &detail.summary.rev_id,
            &roots,
            &current_local,
            &filtered.manifest,
            &staging,
            self.cfg.max_backups,
            None,
            Some(desired_post_state),
            deletion_scope,
        );
        let _ = fs::remove_dir_all(&staging);
        let backup_dir = backup_res?;

        println!(
            "Restored '{game_id}' to revision {} (previous local files backed up at {}).",
            detail.summary.rev_id,
            backup_dir.display()
        );
        Ok(())
    }

    pub fn doctor(&self) -> Result<(), String> {
        println!("State dir:  {}", self.state_dir.display());
        match self.cfg.resolve_server_url() {
            Ok(url) => {
                println!("Server URL: {url}");
                if let Some(ref p) = self.cfg.proxy {
                    println!("Proxy:      {p}");
                }
                match self.connect() {
                    Ok(client) => match client.whoami() {
                        Ok(w) => println!(
                            "Server OK:  authenticated as '{}' (repo_id={}, schema=v{})",
                            sanitize_display(&w.device),
                            w.repo_id,
                            w.schema_version
                        ),
                        Err(e) => println!("Server ERR: {e}"),
                    },
                    Err(e) => println!("Client ERR: {e}"),
                }
            }
            Err(e) => println!("Server URL ERR: {e}"),
        }

        println!("\nConfigured games ({}):", self.cfg.games.len());
        for game_id in self.cfg.games.keys() {
            match self.cfg.compile_game_roots(game_id) {
                Ok(roots) => {
                    println!("  {game_id}:");
                    for r in &roots {
                        let status = match fs::symlink_metadata(&r.path) {
                            Ok(m) if m.file_type().is_symlink() => "symlink (unsupported)",
                            Ok(m) if m.is_dir() => "ok",
                            Ok(_) => "not a directory",
                            Err(_) => "not found",
                        };
                        println!("    {} -> {} [{status}]", r.name, r.path.display());
                    }
                }
                Err(e) => println!("  {game_id}: ERROR ({e})"),
            }
        }
        Ok(())
    }

    fn recover_interrupted_apply(
        &self,
        game_id: &str,
        roots: &[CompiledRoot],
        local_rv: u32,
        local_rules: &BTreeMap<String, RootRules>,
        local_state: &mut Option<LocalState>,
    ) -> Result<(), String> {
        let Some(journal) = load_applying_journal(self.state_dir, game_id)? else {
            return Ok(());
        };
        if let Err(e) = check_rules_compatibility(local_rv, local_rules, &journal.target_manifest) {
            return Err(e.format_message(game_id, "recovery journal"));
        }
        let filtered = filter_manifest_for_apply(&journal.target_manifest, roots, local_rv)?;
        eprintln!(
            "savesync: recovering interrupted apply for '{game_id}' (target {})",
            journal.target_rev
        );

        let torn = scan_roots(roots, local_rv, &HashSet::new()).map_err(|e| e.to_string())?;

        // A config upgrade to a higher rulesVersion before recovery makes a
        // persisted AllTracked scope too broad for newly-included local files.
        let persisted_scope = if journal.target_manifest.rules_version < local_rv
            && matches!(journal.deletion_scope, PersistedDeletionScope::AllTracked)
        {
            let prev_base = local_state
                .as_ref()
                .filter(|s| s.repo_id == journal.repo_id)
                .map(|s| &s.base_manifest);
            compute_deletion_scope(&journal.target_manifest, prev_base, local_rv).0
        } else {
            journal.deletion_scope.clone()
        };
        let compiled_scope = DeletionScope::compile(&persisted_scope, roots)?;

        let target_already_on_disk = filtered
            .manifest
            .files
            .iter()
            .all(|(p, e)| torn.files.get(p).is_some_and(|t| t.sha256 == e.sha256))
            && torn
                .files
                .keys()
                .all(|p| !compiled_scope.allows(p) || filtered.manifest.files.contains_key(p));

        if target_already_on_disk {
            let final_state = journal.post_state.unwrap_or(LocalState {
                repo_id: journal.repo_id,
                base_rev: Some(journal.target_rev),
                base_manifest: filtered.manifest,
                pending_offline: false,
            });
            save_local_state(self.state_dir, game_id, &final_state)?;
            clear_applying_journal(self.state_dir, game_id)?;
            *local_state = Some(final_state);
            return Ok(());
        }

        // Complete the interrupted apply directly without creating a new backup of `torn`
        // (the clean pre-crash backup is already preserved at `journal.backup_dir`).
        if let Ok(client) = self.connect()
            && let Ok(staging) =
                self.download_manifest_blobs(&client, game_id, roots, &torn, &filtered.manifest)
        {
            let apply_res = apply_staged_files(
                roots,
                &torn,
                &filtered.manifest,
                &compiled_scope,
                &|_logical, sha| Ok(staging.join(sha)),
            );
            let _ = fs::remove_dir_all(&staging);
            apply_res?;

            let final_state = journal.post_state.unwrap_or(LocalState {
                repo_id: journal.repo_id,
                base_rev: Some(journal.target_rev),
                base_manifest: filtered.manifest,
                pending_offline: false,
            });
            save_local_state(self.state_dir, game_id, &final_state)?;
            clear_applying_journal(self.state_dir, game_id)?;
            *local_state = Some(final_state);
            return Ok(());
        }

        // Offline rollback: restore the pre-apply backup and pre-apply state (when
        // recorded) so state/<game>.json cannot diverge from disk.
        let _ = restore_from_backup(&journal.backup_dir, roots, &torn, local_rv, local_rules)?;
        if let Some(pre_state) = journal.pre_state {
            match pre_state {
                PreApplyState::Present { state: prev } => {
                    save_local_state(self.state_dir, game_id, &prev)?;
                    *local_state = Some(prev);
                }
                PreApplyState::Absent => {
                    clear_local_state(self.state_dir, game_id)?;
                    *local_state = None;
                }
            }
        }
        clear_applying_journal(self.state_dir, game_id)?;
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    fn reconcile_pre_launch(
        &self,
        client: &HttpClient,
        game_id: &str,
        roots: &[CompiledRoot],
        local_rv: u32,
        local_rules: &BTreeMap<String, RootRules>,
        local_state: &mut Option<LocalState>,
        local_manifest: &Manifest,
        remote: &GameStateResponse,
    ) -> Result<PreLaunchOutcome, String> {
        if let Some(ref remote_manifest) = remote.manifest {
            if let Err(e) = check_rules_compatibility(local_rv, local_rules, remote_manifest) {
                return Err(e.format_message(game_id, "server head"));
            }
            // Fast-path: local disk is already byte-identical to server head
            // (filtered to current rules when upgrading from an older rules_version).
            let filtered_remote = filter_manifest_for_apply(remote_manifest, roots, local_rv)?;
            if local_manifest.content_eq(&filtered_remote.manifest) {
                let base_manifest = if local_manifest.rules_eq(remote_manifest) {
                    local_manifest.clone()
                } else {
                    filtered_remote.manifest
                };
                let st = LocalState {
                    repo_id: remote.repo_id.clone(),
                    base_rev: remote.head_rev.clone(),
                    base_manifest,
                    pending_offline: false,
                };
                save_local_state(self.state_dir, game_id, &st)?;
                *local_state = Some(st);
                return Ok(PreLaunchOutcome::Ready(SyncAction::UpToDate {
                    rev: remote.head_rev.clone(),
                    files: local_manifest.files.len(),
                }));
            }
        }

        // First-time enrollment on this device (`local_state == None`).
        let Some(st) = local_state.as_ref() else {
            return match (&remote.head_rev, &remote.manifest) {
                (None, _) => {
                    if local_manifest.files.is_empty() {
                        let init = LocalState {
                            repo_id: remote.repo_id.clone(),
                            base_rev: None,
                            base_manifest: local_manifest.clone(),
                            pending_offline: false,
                        };
                        save_local_state(self.state_dir, game_id, &init)?;
                        *local_state = Some(init);
                        Ok(PreLaunchOutcome::Ready(SyncAction::UpToDate {
                            rev: None,
                            files: 0,
                        }))
                    } else {
                        // First machine enrolling existing saves onto an empty game on server.
                        match self.upload_and_commit_raw(
                            client,
                            game_id,
                            roots,
                            None,
                            local_manifest,
                            Some("initial enrollment".into()),
                        ) {
                            Ok((rev_id, repo_id)) => {
                                let stat = SyncStat::compute(
                                    None,
                                    rev_id.clone(),
                                    None,
                                    local_manifest,
                                    None,
                                );
                                let init = LocalState {
                                    repo_id,
                                    base_rev: Some(rev_id),
                                    base_manifest: local_manifest.clone(),
                                    pending_offline: false,
                                };
                                save_local_state(self.state_dir, game_id, &init)?;
                                *local_state = Some(init);
                                Ok(PreLaunchOutcome::Ready(SyncAction::Pushed(stat)))
                            }
                            Err(ApiError::Conflict(conflict)) => {
                                let (Some(remote_rev), Some(remote_manifest)) =
                                    (&conflict.current_head_rev, &conflict.current_manifest)
                                else {
                                    return Err(
                                        "conflict response missing server head manifest".to_owned()
                                    );
                                };
                                self.resolve_conflict_interactive(
                                    client,
                                    game_id,
                                    roots,
                                    local_rv,
                                    local_rules,
                                    local_state,
                                    local_manifest,
                                    &remote.repo_id,
                                    conflict.current_head.as_ref(),
                                    remote_rev,
                                    remote_manifest,
                                    true,
                                )
                            }
                            Err(e) => Err(e.to_string()),
                        }
                    }
                }
                (Some(remote_rev), Some(remote_manifest)) => {
                    if local_manifest.files.is_empty() {
                        // Fresh second device with no local saves: pull cleanly.
                        let stat = self.apply_remote(
                            client,
                            game_id,
                            &remote.repo_id,
                            remote_rev,
                            roots,
                            local_rv,
                            local_manifest,
                            remote_manifest,
                            local_state,
                            None,
                        )?;
                        Ok(PreLaunchOutcome::Ready(SyncAction::Pulled(stat)))
                    } else {
                        // Both local and server have saves on first enrollment: prompt conflict!
                        self.resolve_conflict_interactive(
                            client,
                            game_id,
                            roots,
                            local_rv,
                            local_rules,
                            local_state,
                            local_manifest,
                            &remote.repo_id,
                            remote.head.as_ref(),
                            remote_rev,
                            remote_manifest,
                            true,
                        )
                    }
                }
                (Some(_), None) => Err("server returned head_rev without manifest".to_owned()),
            };
        };

        let filtered_base = filter_cached_base_manifest(&st.base_manifest, roots, local_rv);
        let local_dirty = !filtered_base.content_eq(local_manifest);
        let server_ahead = remote.head_rev != st.base_rev;

        match (local_dirty, server_ahead) {
            (false, false) => Ok(PreLaunchOutcome::Ready(SyncAction::UpToDate {
                rev: st.base_rev.clone(),
                files: local_manifest.files.len(),
            })),
            (false, true) => {
                let (Some(remote_rev), Some(remote_manifest)) =
                    (&remote.head_rev, &remote.manifest)
                else {
                    return Err("server advanced to empty state unexpectedly".to_owned());
                };
                let stat = self.apply_remote(
                    client,
                    game_id,
                    &remote.repo_id,
                    remote_rev,
                    roots,
                    local_rv,
                    local_manifest,
                    remote_manifest,
                    local_state,
                    None,
                )?;
                Ok(PreLaunchOutcome::Ready(SyncAction::Pulled(stat)))
            }
            (true, false) => {
                // Offline or out-of-band local edits while server didn't move: fast-forward push.
                if !filtered_base.files.is_empty()
                    && local_manifest.files.is_empty()
                    && self
                        .ui
                        .prompt_mass_delete(game_id, filtered_base.files.len())
                        != ConfirmChoice::Proceed
                {
                    return Ok(PreLaunchOutcome::Abort);
                }
                let prev_rev = st.base_rev.clone();
                match self.upload_and_commit_raw(
                    client,
                    game_id,
                    roots,
                    prev_rev.clone(),
                    local_manifest,
                    Some("pre-launch sync of offline/local edits".into()),
                ) {
                    Ok((rev_id, repo_id)) => {
                        let stat = SyncStat::compute(
                            prev_rev,
                            rev_id.clone(),
                            remote.manifest.as_ref(),
                            local_manifest,
                            None,
                        );
                        let updated = LocalState {
                            repo_id,
                            base_rev: Some(rev_id),
                            base_manifest: local_manifest.clone(),
                            pending_offline: false,
                        };
                        save_local_state(self.state_dir, game_id, &updated)?;
                        *local_state = Some(updated);
                        Ok(PreLaunchOutcome::Ready(SyncAction::Pushed(stat)))
                    }
                    Err(ApiError::Conflict(conflict)) => {
                        let (Some(remote_rev), Some(remote_manifest)) =
                            (&conflict.current_head_rev, &conflict.current_manifest)
                        else {
                            return Err("conflict response missing server head manifest".to_owned());
                        };
                        self.resolve_conflict_interactive(
                            client,
                            game_id,
                            roots,
                            local_rv,
                            local_rules,
                            local_state,
                            local_manifest,
                            &remote.repo_id,
                            conflict.current_head.as_ref(),
                            remote_rev,
                            remote_manifest,
                            true,
                        )
                    }
                    Err(e) => Err(e.to_string()),
                }
            }
            (true, true) => {
                let (Some(remote_rev), Some(remote_manifest)) =
                    (&remote.head_rev, &remote.manifest)
                else {
                    return Err("server conflict without head manifest".to_owned());
                };
                self.resolve_conflict_interactive(
                    client,
                    game_id,
                    roots,
                    local_rv,
                    local_rules,
                    local_state,
                    local_manifest,
                    &remote.repo_id,
                    remote.head.as_ref(),
                    remote_rev,
                    remote_manifest,
                    true,
                )
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn post_exit_push(
        &self,
        client: &HttpClient,
        game_id: &str,
        roots: &[CompiledRoot],
        local_rv: u32,
        local_rules: &BTreeMap<String, RootRules>,
        local_state: &mut Option<LocalState>,
        post_manifest: &Manifest,
    ) -> Result<(), String> {
        let filtered_base_count = local_state.as_ref().map_or(0, |st| {
            filter_cached_base_manifest(&st.base_manifest, roots, local_rv)
                .files
                .len()
        });
        if filtered_base_count > 0
            && post_manifest.files.is_empty()
            && self.ui.prompt_mass_delete(game_id, filtered_base_count) != ConfirmChoice::Proceed
        {
            return Ok(());
        }

        match self.push_with_conflict_handling(
            client,
            game_id,
            roots,
            local_rv,
            local_rules,
            local_state,
            post_manifest,
            None,
            "post-exit sync",
            false,
        ) {
            Ok(_) => Ok(()),
            Err(e) => {
                if let Some(st) = local_state.as_mut() {
                    st.pending_offline = true;
                    let _ = save_local_state(self.state_dir, game_id, st);
                }
                self.ui.notify_error(
                    &format!("savesync — {game_id}"),
                    &format!("Post-exit upload failed (changes preserved locally): {e}"),
                );
                Err(e)
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn push_with_conflict_handling(
        &self,
        client: &HttpClient,
        game_id: &str,
        roots: &[CompiledRoot],
        local_rv: u32,
        local_rules: &BTreeMap<String, RootRules>,
        local_state: &mut Option<LocalState>,
        local_manifest: &Manifest,
        remote_head: Option<(&str, &Manifest)>,
        message: &str,
        allow_play_offline: bool,
    ) -> Result<SyncAction, String> {
        let expected_parent = local_state.as_ref().and_then(|s| s.base_rev.clone());
        let prev_manifest = match (&expected_parent, remote_head) {
            (Some(ep), Some((rh_rev, rh_manifest))) if ep == rh_rev => Some(rh_manifest.clone()),
            _ => local_state.as_ref().map(|s| s.base_manifest.clone()),
        };
        let progress = self
            .ui
            .start_progress(&format!("savesync — {game_id}"), "Uploading saves...");
        let upload_res = self.upload_missing_blobs(client, roots, local_manifest, &progress);
        if let Err(e) = upload_res {
            progress.finish();
            return Err(e);
        }

        let commit_res = self.commit_with_retry(
            client,
            game_id,
            roots,
            expected_parent.clone(),
            local_manifest,
            Some(message.to_owned()),
            &progress,
        );
        progress.finish();

        match commit_res {
            Ok((rev_id, repo_id)) => {
                let stat = SyncStat::compute(
                    expected_parent,
                    rev_id.clone(),
                    prev_manifest.as_ref(),
                    local_manifest,
                    None,
                );
                let updated = LocalState {
                    repo_id,
                    base_rev: Some(rev_id),
                    base_manifest: local_manifest.clone(),
                    pending_offline: false,
                };
                save_local_state(self.state_dir, game_id, &updated)?;
                *local_state = Some(updated);
                Ok(SyncAction::Pushed(stat))
            }
            Err(ApiError::Conflict(conflict)) => {
                let repo_id = client.whoami().map(|w| w.repo_id).unwrap_or_else(|_| {
                    local_state
                        .as_ref()
                        .map(|s| s.repo_id.clone())
                        .unwrap_or_default()
                });
                let (Some(remote_rev), Some(remote_manifest)) =
                    (&conflict.current_head_rev, &conflict.current_manifest)
                else {
                    return Err("conflict response missing server head manifest".to_owned());
                };
                match self.resolve_conflict_interactive(
                    client,
                    game_id,
                    roots,
                    local_rv,
                    local_rules,
                    local_state,
                    local_manifest,
                    &repo_id,
                    conflict.current_head.as_ref(),
                    remote_rev,
                    remote_manifest,
                    allow_play_offline,
                )? {
                    PreLaunchOutcome::Ready(action) => Ok(action),
                    PreLaunchOutcome::PlayOffline | PreLaunchOutcome::Abort => {
                        Err("push aborted due to conflict".to_owned())
                    }
                }
            }
            Err(e) => Err(e.to_string()),
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn resolve_conflict_interactive(
        &self,
        client: &HttpClient,
        game_id: &str,
        roots: &[CompiledRoot],
        local_rv: u32,
        local_rules: &BTreeMap<String, RootRules>,
        local_state: &mut Option<LocalState>,
        local_manifest: &Manifest,
        repo_id: &str,
        remote_head: Option<&RevisionSummary>,
        remote_rev: &str,
        remote_manifest: &Manifest,
        allow_play_offline: bool,
    ) -> Result<PreLaunchOutcome, String> {
        if let Err(e) = check_rules_compatibility(local_rv, local_rules, remote_manifest) {
            return Err(e.format_message(game_id, "server head"));
        }

        // Fail closed if the local safety backup fails before offering UseServer.
        let backup_dir = create_rolling_backup(
            self.state_dir,
            game_id,
            roots,
            local_manifest,
            self.cfg.max_backups,
        )?;
        let base_rev = local_state.as_ref().and_then(|s| s.base_rev.clone());
        let server_backed_up = match self.upload_conflict_snapshot(
            client,
            game_id,
            roots,
            base_rev,
            local_manifest,
            "conflict backup",
        ) {
            Ok(_) => true,
            Err(e) => {
                eprintln!("savesync: warning: failed to upload conflict backup to server: {e}");
                false
            }
        };

        let base_manifest = local_state
            .as_ref()
            .map(|s| filter_cached_base_manifest(&s.base_manifest, roots, local_rv))
            .unwrap_or_default();
        let local_diff = ManifestDiff::compute(&base_manifest, local_manifest);
        let local_newest = local_manifest
            .newest_file()
            .map(|(p, e)| {
                format!(
                    "newest {} ({})",
                    sanitize_display(p.rsplit('/').next().unwrap_or(p)),
                    format_age(e.mtime_ns / 1_000_000_000)
                )
            })
            .unwrap_or_else(|| "empty".into());
        let local_summary = format!(
            "{} files, {} — {}",
            local_manifest.files.len(),
            local_diff.format_summary(3),
            local_newest
        );

        let mut cur_remote_head = remote_head.cloned();
        let mut cur_remote_rev = remote_rev.to_owned();
        let mut cur_remote_manifest = remote_manifest.clone();

        loop {
            let remote_display =
                filter_manifest_for_apply(&cur_remote_manifest, roots, local_rv)?.manifest;
            let server_diff = ManifestDiff::compute(&base_manifest, &remote_display);
            let server_who = cur_remote_head
                .as_ref()
                .map(|h| {
                    format!(
                        "{} ({})",
                        sanitize_display(&h.device),
                        format_age(h.created_at)
                    )
                })
                .unwrap_or_else(|| "server".into());
            let server_summary = format!(
                "{server_who}: {} files, {}",
                remote_display.files.len(),
                server_diff.format_summary(3)
            );

            match self.ui.prompt_conflict(
                game_id,
                &local_summary,
                &server_summary,
                allow_play_offline,
                server_backed_up,
            ) {
                ConflictChoice::KeepLocal => {
                    // Commit local manifest atop server's current head (previous server
                    // head stays preserved in history!). Re-prompt if another device
                    // raced in while the user was deciding.
                    match self.upload_and_commit_raw(
                        client,
                        game_id,
                        roots,
                        Some(cur_remote_rev.clone()),
                        local_manifest,
                        Some("conflict resolved: kept local".into()),
                    ) {
                        Ok((rev_id, committed_repo_id)) => {
                            let stat = SyncStat::compute(
                                Some(cur_remote_rev.clone()),
                                rev_id.clone(),
                                Some(&cur_remote_manifest),
                                local_manifest,
                                None,
                            );
                            let updated = LocalState {
                                repo_id: committed_repo_id,
                                base_rev: Some(rev_id),
                                base_manifest: local_manifest.clone(),
                                pending_offline: false,
                            };
                            save_local_state(self.state_dir, game_id, &updated)?;
                            *local_state = Some(updated);
                            return Ok(PreLaunchOutcome::Ready(SyncAction::Pushed(stat)));
                        }
                        Err(ApiError::Conflict(c)) => {
                            let (Some(next_rev), Some(next_manifest)) =
                                (c.current_head_rev, c.current_manifest)
                            else {
                                return Err(
                                    "conflict response missing server head manifest".to_owned()
                                );
                            };
                            if let Err(e) =
                                check_rules_compatibility(local_rv, local_rules, &next_manifest)
                            {
                                return Err(e.format_message(game_id, "server head"));
                            }
                            cur_remote_head = c.current_head;
                            cur_remote_rev = next_rev;
                            cur_remote_manifest = next_manifest;
                            continue;
                        }
                        Err(e) => return Err(e.to_string()),
                    }
                }
                ConflictChoice::UseServer => {
                    let stat = self.apply_remote(
                        client,
                        game_id,
                        repo_id,
                        &cur_remote_rev,
                        roots,
                        local_rv,
                        local_manifest,
                        &cur_remote_manifest,
                        local_state,
                        Some(backup_dir),
                    )?;
                    return Ok(PreLaunchOutcome::Ready(SyncAction::Pulled(stat)));
                }
                ConflictChoice::PlayOffline if allow_play_offline => {
                    return Ok(PreLaunchOutcome::PlayOffline);
                }
                _ => return Ok(PreLaunchOutcome::Abort),
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn apply_remote(
        &self,
        client: &HttpClient,
        game_id: &str,
        repo_id: &str,
        remote_rev: &str,
        roots: &[CompiledRoot],
        local_rv: u32,
        current_local: &Manifest,
        remote_manifest: &Manifest,
        local_state: &mut Option<LocalState>,
        existing_backup: Option<PathBuf>,
    ) -> Result<SyncStat, String> {
        let filtered = filter_manifest_for_apply(remote_manifest, roots, local_rv)?;
        if !filtered.skipped.is_empty() {
            eprintln!(
                "savesync: skipping {} path(s) outside current rules from server revision {}",
                filtered.skipped.len(),
                short_rev(remote_rev)
            );
        }
        let matching_state = local_state.as_ref().filter(|s| s.repo_id == repo_id);
        let prev_rev = matching_state.and_then(|s| s.base_rev.clone());
        let prev_rv = matching_state.map(|s| s.base_manifest.rules_version);
        let prev_base = matching_state.map(|s| &s.base_manifest);
        let (deletion_scope, legacy_preserved) =
            compute_deletion_scope(remote_manifest, prev_base, local_rv);
        let compiled_scope = DeletionScope::compile(&deletion_scope, roots)?;
        if legacy_preserved
            && current_local
                .files
                .keys()
                .any(|k| !filtered.manifest.files.contains_key(k))
        {
            eprintln!(
                "savesync: preserving local files absent from legacy v1 revision {}",
                short_rev(remote_rev)
            );
        }

        let staging = self.download_manifest_blobs(
            client,
            game_id,
            roots,
            current_local,
            &filtered.manifest,
        )?;
        let res = apply_manifest_transactionally(
            self.state_dir,
            game_id,
            repo_id,
            remote_rev,
            roots,
            current_local,
            &filtered.manifest,
            &staging,
            self.cfg.max_backups,
            existing_backup,
            None,
            deletion_scope,
        );
        let _ = fs::remove_dir_all(&staging);
        res?;
        *local_state = load_local_state(self.state_dir, game_id)?;

        let mut stat = SyncStat::compute(
            prev_rev.clone(),
            remote_rev.to_owned(),
            Some(current_local),
            &filtered.manifest,
            Some(&compiled_scope),
        );
        stat.rules_upgrade = match (prev_rev.as_ref(), prev_rv) {
            (Some(_), Some(old_rv)) if old_rv < filtered.manifest.rules_version => {
                Some((old_rv, filtered.manifest.rules_version))
            }
            _ => None,
        };
        Ok(stat)
    }

    fn download_manifest_blobs(
        &self,
        client: &HttpClient,
        game_id: &str,
        roots: &[CompiledRoot],
        current_local: &Manifest,
        manifest: &Manifest,
    ) -> Result<PathBuf, String> {
        let staging = self
            .state_dir
            .join("staging")
            .join(format!("{game_id}-{}", Uuid::new_v4().simple()));
        ensure_private_dir(&staging)?;

        let root_map: HashMap<&str, &CompiledRoot> =
            roots.iter().map(|r| (r.name.as_str(), r)).collect();

        // Map existing local files by sha256 so unchanged or renamed blobs
        // never trigger redundant network transfers.
        let mut local_path_by_sha: HashMap<&str, PathBuf> = HashMap::new();
        for (logical, entry) in &current_local.files {
            if local_path_by_sha.contains_key(entry.sha256.as_str()) {
                continue;
            }
            if let Ok((rname, rel)) = validate_manifest_path(logical)
                && let Some(root) = root_map.get(rname)
            {
                let p = root.path.join(rel);
                if fs::symlink_metadata(&p).is_ok_and(|m| m.is_file() && m.len() == entry.size) {
                    local_path_by_sha.insert(entry.sha256.as_str(), p);
                }
            }
        }

        // Only blobs referenced by at least one changed/added/renamed target path
        // need to exist in `staging`.
        let mut hashes_needed: Vec<String> = Vec::new();
        let mut seen: HashSet<&str> = HashSet::new();
        for (logical, entry) in &manifest.files {
            let unchanged = current_local
                .files
                .get(logical)
                .is_some_and(|cur| cur.sha256 == entry.sha256 && cur.size == entry.size)
                && validate_manifest_path(logical)
                    .ok()
                    .is_some_and(|(rn, rel)| {
                        root_map.get(rn).is_some_and(|r| {
                            fs::symlink_metadata(r.path.join(rel)).is_ok_and(|m| m.is_file())
                        })
                    });
            if unchanged {
                continue;
            }
            if seen.insert(entry.sha256.as_str()) {
                hashes_needed.push(entry.sha256.clone());
            }
        }

        let mut to_download: Vec<String> = Vec::new();
        for sha in hashes_needed {
            let dest = staging.join(&sha);
            if let Some(local_src) = local_path_by_sha.get(sha.as_str())
                && copy_and_verify_local_blob(local_src, &dest, &sha).is_ok()
            {
                continue;
            }
            to_download.push(sha);
        }

        if to_download.is_empty() {
            return Ok(staging);
        }

        let total = to_download.len();
        let progress = self
            .ui
            .start_progress(&format!("savesync — {game_id}"), "Downloading saves...");

        for (idx, sha) in to_download.iter().enumerate() {
            progress.update(format!("Downloading blob {}/{total}...", idx + 1));
            let dest = staging.join(sha);
            if let Err(e) = client.download_blob(sha, &dest, |_| {}) {
                progress.finish();
                let _ = fs::remove_dir_all(&staging);
                return Err(e.to_string());
            }
        }
        progress.finish();
        Ok(staging)
    }

    fn upload_missing_blobs(
        &self,
        client: &HttpClient,
        roots: &[CompiledRoot],
        manifest: &Manifest,
        progress: &ProgressHandle,
    ) -> Result<(), String> {
        let hashes = manifest.unique_hashes();
        if hashes.is_empty() {
            return Ok(());
        }
        let missing = client.missing_blobs(&hashes).map_err(|e| e.to_string())?;
        self.upload_specific_blobs(client, roots, manifest, &missing, progress)
    }

    fn upload_specific_blobs(
        &self,
        client: &HttpClient,
        roots: &[CompiledRoot],
        manifest: &Manifest,
        hashes: &[String],
        progress: &ProgressHandle,
    ) -> Result<(), String> {
        if hashes.is_empty() {
            return Ok(());
        }
        let root_map: HashMap<&str, &CompiledRoot> =
            roots.iter().map(|r| (r.name.as_str(), r)).collect();
        let mut path_for_hash: HashMap<&str, PathBuf> = HashMap::new();
        for (logical, entry) in &manifest.files {
            if path_for_hash.contains_key(entry.sha256.as_str()) {
                continue;
            }
            let (root_name, rel) = validate_manifest_path(logical).map_err(|e| e.to_string())?;
            if let Some(root) = root_map.get(root_name) {
                path_for_hash.insert(entry.sha256.as_str(), root.path.join(rel));
            }
        }

        let total = hashes.len();
        for (idx, sha) in hashes.iter().enumerate() {
            progress.update(format!("Uploading blob {}/{total}...", idx + 1));
            let file_path = path_for_hash
                .get(sha.as_str())
                .ok_or_else(|| format!("local file for blob {sha} not found"))?;
            client
                .upload_blob(sha, file_path, |_| {})
                .map_err(|e| e.to_string())?;
        }
        Ok(())
    }

    fn upload_and_commit_raw(
        &self,
        client: &HttpClient,
        game_id: &str,
        roots: &[CompiledRoot],
        expected_parent: Option<String>,
        manifest: &Manifest,
        message: Option<String>,
    ) -> Result<(String, String), ApiError> {
        let progress = self
            .ui
            .start_progress(&format!("savesync — {game_id}"), "Uploading saves...");
        if let Err(e) = self.upload_missing_blobs(client, roots, manifest, &progress) {
            progress.finish();
            return Err(ApiError::Other(e));
        }
        let res = self.commit_with_retry(
            client,
            game_id,
            roots,
            expected_parent,
            manifest,
            message,
            &progress,
        );
        progress.finish();
        res
    }

    #[allow(clippy::too_many_arguments)]
    fn commit_with_retry(
        &self,
        client: &HttpClient,
        game_id: &str,
        roots: &[CompiledRoot],
        expected_parent: Option<String>,
        manifest: &Manifest,
        message: Option<String>,
        progress: &ProgressHandle,
    ) -> Result<(String, String), ApiError> {
        match client.commit(
            game_id,
            expected_parent.clone(),
            manifest.clone(),
            message.clone(),
        ) {
            Ok(resp) => Ok((resp.rev_id, resp.repo_id)),
            Err(ApiError::MissingBlobs(missing)) => {
                // Transparently re-upload blobs vanished during concurrent GC and retry once.
                self.upload_specific_blobs(client, roots, manifest, &missing, progress)
                    .map_err(ApiError::Other)?;
                let resp = client.commit(game_id, expected_parent, manifest.clone(), message)?;
                Ok((resp.rev_id, resp.repo_id))
            }
            Err(e) => Err(e),
        }
    }

    fn upload_conflict_snapshot(
        &self,
        client: &HttpClient,
        game_id: &str,
        roots: &[CompiledRoot],
        base_rev: Option<String>,
        manifest: &Manifest,
        message: &str,
    ) -> Result<String, String> {
        let noop = ProgressHandle::noop();
        self.upload_missing_blobs(client, roots, manifest, &noop)?;
        match client.upload_conflict(
            game_id,
            base_rev.clone(),
            manifest.clone(),
            Some(message.to_owned()),
        ) {
            Ok(r) => Ok(r.rev_id),
            Err(ApiError::MissingBlobs(missing)) => {
                self.upload_specific_blobs(client, roots, manifest, &missing, &noop)?;
                let r = client
                    .upload_conflict(
                        game_id,
                        base_rev,
                        manifest.clone(),
                        Some(message.to_owned()),
                    )
                    .map_err(|e| e.to_string())?;
                Ok(r.rev_id)
            }
            Err(e) => Err(e.to_string()),
        }
    }

    fn release_lease_best_effort(
        &self,
        client: Option<&HttpClient>,
        game_id: &str,
        lease_id: Option<&str>,
    ) {
        if let (Some(c), Some(lid)) = (client, lease_id) {
            let _ = c.release_lease(game_id, lid);
        }
    }
}

const MAX_STAT_FILES: usize = 10;

#[derive(Debug, Clone, PartialEq, Eq)]
struct ChangedFile {
    marker: char,
    path: String,
    size: u64,
    mtime_ns: i64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct SyncStat {
    prev_rev: Option<String>,
    new_rev: String,
    rules_upgrade: Option<(u32, u32)>,
    total_files: usize,
    added: usize,
    modified: usize,
    deleted: usize,
    entries: Vec<ChangedFile>,
}

impl SyncStat {
    fn compute(
        prev_rev: Option<String>,
        new_rev: String,
        old: Option<&Manifest>,
        new: &Manifest,
        deletion_scope: Option<&DeletionScope>,
    ) -> Self {
        let empty = Manifest::default();
        let old_m = old.unwrap_or(&empty);
        let rules_upgrade = match (&prev_rev, old) {
            (Some(_), Some(om)) if om.rules_version < new.rules_version => {
                Some((om.rules_version, new.rules_version))
            }
            _ => None,
        };

        let mut entries = Vec::new();
        let mut added = 0usize;
        let mut modified = 0usize;
        let mut deleted = 0usize;
        let mut preserved = 0usize;

        for (path, new_entry) in &new.files {
            match old_m.files.get(path) {
                None => {
                    added += 1;
                    entries.push(ChangedFile {
                        marker: '+',
                        path: path.clone(),
                        size: new_entry.size,
                        mtime_ns: new_entry.mtime_ns,
                    });
                }
                Some(old_entry)
                    if old_entry.sha256 != new_entry.sha256 || old_entry.size != new_entry.size =>
                {
                    modified += 1;
                    entries.push(ChangedFile {
                        marker: '~',
                        path: path.clone(),
                        size: new_entry.size,
                        mtime_ns: new_entry.mtime_ns,
                    });
                }
                Some(_) => {}
            }
        }

        for (path, old_entry) in &old_m.files {
            if new.files.contains_key(path) {
                continue;
            }
            if deletion_scope.is_none_or(|scope| scope.allows(path)) {
                deleted += 1;
                entries.push(ChangedFile {
                    marker: '-',
                    path: path.clone(),
                    size: old_entry.size,
                    mtime_ns: old_entry.mtime_ns,
                });
            } else {
                preserved += 1;
            }
        }

        entries.sort_by(|a, b| {
            b.mtime_ns
                .cmp(&a.mtime_ns)
                .then_with(|| a.path.cmp(&b.path))
        });

        Self {
            prev_rev,
            new_rev,
            rules_upgrade,
            total_files: new.files.len() + preserved,
            added,
            modified,
            deleted,
            entries,
        }
    }

    fn format(&self, game_id: &str, verb: &str) -> String {
        let game = sanitize_display(game_id);
        let new_short = sanitize_display(&short_rev(&self.new_rev));
        let rev_span = match &self.prev_rev {
            Some(prev) => format!("{}..{new_short}", sanitize_display(&short_rev(prev))),
            None => new_short,
        };
        let rules_note = match self.rules_upgrade {
            Some((from, to)) => format!(" (rules v{from} -> v{to})"),
            None => String::new(),
        };

        let mut lines = vec![format!("{game}: {verb} {rev_span}{rules_note}")];
        for entry in self.entries.iter().take(MAX_STAT_FILES) {
            let size = format_bytes(entry.size);
            lines.push(format!(
                "  {} {size:>10}  {}",
                entry.marker,
                sanitize_display(&entry.path)
            ));
        }
        if self.entries.len() > MAX_STAT_FILES {
            let remaining = self.entries.len() - MAX_STAT_FILES;
            let unit = if remaining == 1 { "file" } else { "files" };
            lines.push(format!("  ... and {remaining} more {unit}"));
        }

        let changed = self.added + self.modified + self.deleted;
        let file_word = if changed == 1 { "file" } else { "files" };
        let mut parts = vec![format!("{changed} {file_word} changed")];
        if self.added > 0 {
            parts.push(format!("{} added", self.added));
        }
        if self.modified > 0 {
            parts.push(format!("{} modified", self.modified));
        }
        if self.deleted > 0 {
            parts.push(format!("{} deleted", self.deleted));
        }
        lines.push(format!(
            "  {} ({} total)",
            parts.join(", "),
            self.total_files
        ));
        lines.join("\n")
    }
}

enum SyncAction {
    UpToDate { rev: Option<String>, files: usize },
    Pushed(SyncStat),
    Pulled(SyncStat),
}

impl SyncAction {
    fn format(&self, game_id: &str) -> String {
        let game = sanitize_display(game_id);
        match self {
            Self::UpToDate {
                rev: Some(rev),
                files,
            } => {
                let word = if *files == 1 { "file" } else { "files" };
                format!(
                    "{game}: already up to date ({}, {files} {word})",
                    sanitize_display(&short_rev(rev))
                )
            }
            Self::UpToDate { rev: None, .. } => format!("{game}: already up to date (empty)"),
            Self::Pushed(stat) => stat.format(game_id, "pushed"),
            Self::Pulled(stat) => stat.format(game_id, "pulled"),
        }
    }

    fn print(&self, game_id: &str) {
        println!("{}", self.format(game_id));
    }
}

enum PreLaunchOutcome {
    Ready(SyncAction),
    PlayOffline,
    Abort,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum RulesCompat {
    Exact,
    Upgrade { from_rv: u32, to_rv: u32 },
}

#[derive(Debug, Clone)]
enum RulesError {
    ClientOutdated { local_rv: u32, server_rv: u32 },
    RulesDiverged { version: u32 },
}

impl RulesError {
    fn format_message(&self, game_id: &str, context: &str) -> String {
        match *self {
            Self::ClientOutdated {
                local_rv,
                server_rv,
            } => format!(
                "local config for '{game_id}' is outdated ({context}: local rules v{local_rv} < v{server_rv}); deploy updated savesync config"
            ),
            Self::RulesDiverged { version } => format!(
                "rules for '{game_id}' differ from {context} at rules_version v{version}; bump rulesVersion to {} and redeploy",
                version.saturating_add(1)
            ),
        }
    }
}

fn required_roots_for_state(
    local_state: Option<&LocalState>,
    roots: &[CompiledRoot],
    local_rv: u32,
) -> HashSet<String> {
    local_state.map_or_else(HashSet::new, |s| {
        required_roots_from_manifest(&filter_cached_base_manifest(
            &s.base_manifest,
            roots,
            local_rv,
        ))
    })
}

fn validate_local_state_rules(
    game_id: &str,
    local_state: Option<&LocalState>,
    roots: &[CompiledRoot],
    local_rv: u32,
    local_rules: &BTreeMap<String, RootRules>,
) -> Result<(), String> {
    if let Some(st) = local_state {
        if let Err(e) = check_rules_compatibility(local_rv, local_rules, &st.base_manifest) {
            return Err(e.format_message(game_id, "local state"));
        }
        filter_manifest_for_apply(&st.base_manifest, roots, local_rv)?;
    }
    Ok(())
}

fn check_rules_compatibility(
    local_rv: u32,
    local_rules: &BTreeMap<String, RootRules>,
    target: &Manifest,
) -> Result<RulesCompat, RulesError> {
    if local_rv < target.rules_version {
        return Err(RulesError::ClientOutdated {
            local_rv,
            server_rv: target.rules_version,
        });
    }
    if local_rv > target.rules_version {
        return Ok(RulesCompat::Upgrade {
            from_rv: target.rules_version,
            to_rv: local_rv,
        });
    }
    if let Some(ref target_rules) = target.rules
        && normalize_rules_map(target_rules) != *local_rules
    {
        return Err(RulesError::RulesDiverged { version: local_rv });
    }
    Ok(RulesCompat::Exact)
}

fn compute_deletion_scope(
    target_manifest: &Manifest,
    prev_base_manifest: Option<&Manifest>,
    local_rv: u32,
) -> (PersistedDeletionScope, bool) {
    if target_manifest.rules_version >= local_rv {
        return (PersistedDeletionScope::AllTracked, false);
    }
    if let Some(ref rules) = target_manifest.rules {
        return (
            PersistedDeletionScope::OnlyInRules {
                rules: normalize_rules_map(rules),
            },
            false,
        );
    }
    // Legacy v1 manifests lack embedded rules; only delete paths previously
    // tracked at v1, and preserve local files when restoring v1 from rv >= 2.
    if let Some(base) = prev_base_manifest
        && base.rules_version <= target_manifest.rules_version
    {
        return (
            PersistedDeletionScope::OnlyInSet {
                paths: base.files.keys().cloned().collect(),
            },
            false,
        );
    }
    (
        PersistedDeletionScope::OnlyInSet { paths: Vec::new() },
        true,
    )
}

pub fn spawn_passthrough(cmd_args: &[String], active_game: Option<&str>) -> Result<i32, String> {
    if cmd_args.is_empty() {
        return Err("missing command to execute after '--'".to_owned());
    }
    let mut cmd = Command::new(&cmd_args[0]);
    cmd.args(&cmd_args[1..]);
    configure_child_env(&mut cmd, active_game);
    let status = cmd
        .status()
        .map_err(|e| format!("failed to launch {:?}: {e}", cmd_args[0]))?;
    Ok(status_to_code(status))
}

fn run_child_with_signals(cmd_args: &[String], game_id: &str) -> Result<i32, String> {
    // Register signal handlers before spawning so early signals are queued rather
    // than terminating the wrapper without forwarding.
    let mut signals = Signals::new([SIGTERM, SIGINT, SIGHUP])
        .map_err(|e| format!("failed to register signal handlers: {e}"))?;
    let sig_handle = signals.handle();

    let mut cmd = Command::new(&cmd_args[0]);
    cmd.args(&cmd_args[1..]);
    configure_child_env(&mut cmd, Some(game_id));

    let mut child = cmd
        .spawn()
        .map_err(|e| format!("failed to launch {:?}: {e}", cmd_args[0]))?;
    let child_pid = child.id() as libc::pid_t;

    let fwd_thread = thread::spawn(move || {
        for sig in signals.forever() {
            unsafe {
                libc::kill(child_pid, sig);
            }
        }
    });

    // Wait with WNOWAIT so the child's PID stays reserved (zombie) until the
    // signal-forwarding thread stops; this prevents kill(2) against a reused PID.
    wait_child_without_reaping(child_pid);
    sig_handle.close();
    let _ = fwd_thread.join();

    let status = child
        .wait()
        .map_err(|e| format!("failed waiting for child process: {e}"))?;

    Ok(status_to_code(status))
}

fn wait_child_without_reaping(pid: libc::pid_t) {
    loop {
        let mut info: libc::siginfo_t = unsafe { std::mem::zeroed() };
        let rc = unsafe {
            libc::waitid(
                libc::P_PID,
                pid as libc::id_t,
                &mut info,
                libc::WEXITED | libc::WNOWAIT,
            )
        };
        if rc == 0 {
            return;
        }
        if std::io::Error::last_os_error().raw_os_error() != Some(libc::EINTR) {
            return;
        }
    }
}

fn copy_and_verify_local_blob(src: &Path, dst: &Path, expected_sha: &str) -> Result<(), String> {
    let mut in_f = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW)
        .open(src)
        .map_err(|e| e.to_string())?;
    let mut out_f = OpenOptions::new()
        .create_new(true)
        .write(true)
        .mode(0o600)
        .open(dst)
        .map_err(|e| e.to_string())?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 64 * 1024];
    loop {
        let n = in_f.read(&mut buf).map_err(|e| e.to_string())?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
        if let Err(e) = out_f.write_all(&buf[..n]) {
            let _ = fs::remove_file(dst);
            return Err(e.to_string());
        }
    }
    out_f.sync_all().map_err(|e| {
        let _ = fs::remove_file(dst);
        e.to_string()
    })?;
    let computed = hex_encode(&hasher.finalize());
    if computed != expected_sha {
        let _ = fs::remove_file(dst);
        return Err("local file changed during copy".to_owned());
    }
    Ok(())
}

fn short_rev(rev: &str) -> String {
    rev.chars().take(8).collect()
}

fn status_to_code(status: ExitStatus) -> i32 {
    if let Some(code) = status.code() {
        code
    } else if let Some(sig) = status.signal() {
        128 + sig
    } else {
        1
    }
}

fn format_bytes(bytes: u64) -> String {
    const UNITS: [&str; 5] = ["B", "KiB", "MiB", "GiB", "TiB"];
    if bytes < 1024 {
        return format!("{bytes} B");
    }
    let mut val = bytes as f64 / 1024.0;
    let mut idx = 1usize;
    while idx + 1 < UNITS.len() && (val * 10.0).round() >= 10240.0 {
        val /= 1024.0;
        idx += 1;
    }
    format!("{val:.1} {}", UNITS[idx])
}

fn format_age(unix_secs: i64) -> String {
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);
    let delta = now.saturating_sub(unix_secs).max(0);
    if delta < 60 {
        format!("{delta}s ago")
    } else if delta < 3600 {
        format!("{}m ago", delta / 60)
    } else if delta < 86_400 {
        format!("{}h ago", delta / 3600)
    } else {
        format!("{}d ago", delta / 86_400)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use savesync_core::manifest::{FileEntry, sha256_hex};

    fn entry(bytes: &[u8], mtime_ns: i64) -> FileEntry {
        FileEntry {
            sha256: sha256_hex(bytes),
            size: bytes.len() as u64,
            mtime_ns,
        }
    }

    #[test]
    fn format_bytes_handles_boundaries_and_rounding() {
        assert_eq!(format_bytes(0), "0 B");
        assert_eq!(format_bytes(764), "764 B");
        assert_eq!(format_bytes(1023), "1023 B");
        assert_eq!(format_bytes(1024), "1.0 KiB");
        assert_eq!(format_bytes(1024 * 1024 - 52), "1023.9 KiB");
        assert_eq!(format_bytes(1024 * 1024 - 51), "1.0 MiB");
        assert_eq!(format_bytes(1024 * 1024 - 1), "1.0 MiB");
        assert_eq!(format_bytes(1_954_481), "1.9 MiB");
        assert_eq!(format_bytes(1024 * 1024 * 1024), "1.0 GiB");
    }

    #[test]
    fn sync_stat_sorting_truncation_pluralization_and_sanitization() {
        let mut old = Manifest {
            rules_version: 1,
            ..Manifest::default()
        };
        old.files
            .insert("saves/deleted.ess".into(), entry(b"old-del", 500));
        old.files
            .insert("saves/mod.ess".into(), entry(b"before", 100));

        let mut new = Manifest {
            rules_version: 2,
            ..Manifest::default()
        };
        // Same mtime ties sort deterministically by path ascending.
        new.files
            .insert("saves/mod.ess".into(), entry(b"after-mod", 1_000));
        new.files
            .insert("saves/mod.obse".into(), entry(b"obse", 1_000));
        for i in 0..8 {
            new.files.insert(
                format!("saves/slot-{i:02}.ess"),
                entry(b"slot", 200 + i as i64),
            );
        }

        // 11 changed files -> 10 listed + "... and 1 more file" (singular).
        let stat = SyncStat::compute(
            Some("01a2c819-0000-7000-8000-000000000000".into()),
            "01a2c81d-0000-7000-8000-000000000000".into(),
            Some(&old),
            &new,
            None,
        );
        let out = stat.format("oblivion", "pushed");
        let lines: Vec<&str> = out.lines().collect();
        assert_eq!(
            lines[0],
            "oblivion: pushed 01a2c819..01a2c81d (rules v1 -> v2)"
        );
        assert!(lines[1].ends_with("  saves/mod.ess"));
        assert!(lines[2].ends_with("  saves/mod.obse"));
        assert_eq!(lines[11], "  ... and 1 more file");
        assert_eq!(
            lines[12],
            "  11 files changed, 9 added, 1 modified, 1 deleted (10 total)"
        );

        // 12 changed files -> plural "... and 2 more files".
        new.files
            .insert("saves/slot-08.ess".into(), entry(b"slot", 208));
        let stat_plural = SyncStat::compute(
            Some("01a2c819-0000-7000-8000-000000000000".into()),
            "01a2c81d-0000-7000-8000-000000000000".into(),
            Some(&old),
            &new,
            None,
        );
        assert!(
            stat_plural
                .format("oblivion", "pushed")
                .contains("  ... and 2 more files")
        );

        // Initial push at rules_version=2 (prev_rev=None) must NOT claim rules v1 -> v2.
        let mut init_m = Manifest {
            rules_version: 2,
            ..Manifest::default()
        };
        init_m
            .files
            .insert("saves/\x1b[31mevil.ess".into(), entry(b"x", 10));
        let init_stat = SyncStat::compute(None, "01a2c81d-ffff".into(), None, &init_m, None);
        let init_out = init_stat.format("oblivion", "pushed");
        assert!(init_out.starts_with("oblivion: pushed 01a2c81d\n"));
        assert!(!init_out.contains("rules v"));
        assert!(!init_out.contains('\x1b'));
        assert!(init_out.contains("  1 file changed, 1 added (1 total)"));

        // UpToDate singular/plural/empty variants.
        assert_eq!(
            SyncAction::UpToDate {
                rev: Some("01a2c81d-1234".into()),
                files: 1
            }
            .format("oblivion"),
            "oblivion: already up to date (01a2c81d, 1 file)"
        );
        assert_eq!(
            SyncAction::UpToDate {
                rev: Some("01a2c81d-1234".into()),
                files: 0
            }
            .format("oblivion"),
            "oblivion: already up to date (01a2c81d, 0 files)"
        );
        assert_eq!(
            SyncAction::UpToDate {
                rev: None,
                files: 0
            }
            .format("oblivion"),
            "oblivion: already up to date (empty)"
        );
    }

    #[test]
    fn sync_stat_respects_deletion_scope_and_rules_only_upgrade() {
        let mut local = Manifest {
            rules_version: 2,
            ..Manifest::default()
        };
        local.files.insert(
            "saves/01100001/DS2SOFS0000.sl2".into(),
            entry(b"sl2-old", 10),
        );
        local.files.insert(
            "saves/01100001/DS2SOFS0000.co2".into(),
            entry(b"co2-keep", 20),
        );
        local.files.insert(
            "saves/01100001/DS2SOFS0001.sl2".into(),
            entry(b"sl2-del", 5),
        );

        let mut remote = Manifest {
            rules_version: 1,
            ..Manifest::default()
        };
        remote.files.insert(
            "saves/01100001/DS2SOFS0000.sl2".into(),
            entry(b"sl2-new", 30),
        );

        let mut allowed = HashSet::new();
        allowed.insert("saves/01100001/DS2SOFS0000.sl2".into());
        allowed.insert("saves/01100001/DS2SOFS0001.sl2".into());
        let scope = DeletionScope::OnlyInSet(allowed);

        let pull_stat = SyncStat::compute(
            Some("01a2c810-0000".into()),
            "01a2c811-0000".into(),
            Some(&local),
            &remote,
            Some(&scope),
        );
        let pull_out = pull_stat.format("dark-souls-2-sotfs", "pulled");
        assert!(pull_out.contains("  ~ "));
        assert!(pull_out.contains("DS2SOFS0000.sl2"));
        assert!(pull_out.contains("  - "));
        assert!(pull_out.contains("DS2SOFS0001.sl2"));
        assert!(!pull_out.contains("DS2SOFS0000.co2"));
        assert!(pull_out.contains("  2 files changed, 1 modified, 1 deleted (2 total)"));

        // Rules-only upgrade (0 files changed) formats cleanly.
        let mut old_v1 = Manifest {
            rules_version: 1,
            ..Manifest::default()
        };
        old_v1
            .files
            .insert("saves/Save 1.ess".into(), entry(b"same", 10));
        let mut new_v2 = Manifest {
            rules_version: 2,
            ..Manifest::default()
        };
        new_v2
            .files
            .insert("saves/Save 1.ess".into(), entry(b"same", 10));
        let rules_only = SyncStat::compute(
            Some("01a2c810-0000".into()),
            "01a2c812-0000".into(),
            Some(&old_v1),
            &new_v2,
            None,
        );
        assert_eq!(
            rules_only.format("oblivion", "pushed"),
            "oblivion: pushed 01a2c810..01a2c812 (rules v1 -> v2)\n  0 files changed (1 total)"
        );
    }
}
