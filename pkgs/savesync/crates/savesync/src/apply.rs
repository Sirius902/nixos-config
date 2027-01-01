use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs::{self, File, FileTimes, OpenOptions};
use std::io::{self, Write};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use savesync_core::manifest::{
    Manifest, RootRules, TMP_FILE_PREFIX, normalize_rules_map, validate_manifest_path,
};
use savesync_core::scan::{
    CompiledRoot, CompiledRules, PathScope, validate_manifest_rules_consistency,
};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::config::ensure_private_dir;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LocalState {
    pub repo_id: String,
    pub base_rev: Option<String>,
    pub base_manifest: Manifest,
    #[serde(default)]
    pub pending_offline: bool,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum PersistedDeletionScope {
    #[default]
    AllTracked,
    OnlyInRules {
        rules: BTreeMap<String, RootRules>,
    },
    OnlyInSet {
        paths: Vec<String>,
    },
}

pub enum DeletionScope {
    AllTracked,
    OnlyInRules(BTreeMap<String, CompiledRules>),
    OnlyInSet(HashSet<String>),
}

impl DeletionScope {
    pub fn compile(
        persisted: &PersistedDeletionScope,
        local_roots: &[CompiledRoot],
    ) -> Result<Self, String> {
        match persisted {
            PersistedDeletionScope::AllTracked => Ok(Self::AllTracked),
            PersistedDeletionScope::OnlyInRules { rules } => {
                let local_names: HashSet<&str> =
                    local_roots.iter().map(|r| r.name.as_str()).collect();
                let mut compiled = BTreeMap::new();
                for (name, rr) in rules {
                    if !local_names.contains(name.as_str()) {
                        continue;
                    }
                    let cr = CompiledRules::compile(name, rr).map_err(|e| e.to_string())?;
                    compiled.insert(name.clone(), cr);
                }
                Ok(Self::OnlyInRules(compiled))
            }
            PersistedDeletionScope::OnlyInSet { paths } => {
                Ok(Self::OnlyInSet(paths.iter().cloned().collect()))
            }
        }
    }

    pub fn allows(&self, logical: &str) -> bool {
        match self {
            Self::AllTracked => true,
            Self::OnlyInRules(compiled) => {
                let Ok((root_name, rel)) = validate_manifest_path(logical) else {
                    return false;
                };
                compiled
                    .get(root_name)
                    .is_some_and(|cr| cr.matches_rel(rel))
            }
            Self::OnlyInSet(set) => set.contains(logical),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum PreApplyState {
    Absent,
    Present { state: LocalState },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ApplyingJournal {
    pub repo_id: String,
    pub target_rev: String,
    pub target_manifest: Manifest,
    pub backup_dir: PathBuf,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pre_state: Option<PreApplyState>,
    #[serde(default)]
    pub post_state: Option<LocalState>,
    #[serde(default)]
    pub deletion_scope: PersistedDeletionScope,
}

pub fn state_file_path(state_dir: &Path, game_id: &str) -> PathBuf {
    state_dir.join("state").join(format!("{game_id}.json"))
}

pub fn applying_journal_path(state_dir: &Path, game_id: &str) -> PathBuf {
    state_dir
        .join("state")
        .join(format!("{game_id}.applying.json"))
}

pub fn backups_game_dir(state_dir: &Path, game_id: &str) -> PathBuf {
    state_dir.join("backups").join(game_id)
}

pub fn load_local_state(state_dir: &Path, game_id: &str) -> Result<Option<LocalState>, String> {
    let path = state_file_path(state_dir, game_id);
    if !path.exists() {
        return Ok(None);
    }
    let raw = fs::read_to_string(&path)
        .map_err(|e| format!("failed to read state {}: {e}", path.display()))?;
    let state: LocalState =
        serde_json::from_str(&raw).map_err(|e| format!("corrupt state {}: {e}", path.display()))?;
    Ok(Some(state))
}

pub fn save_local_state(state_dir: &Path, game_id: &str, state: &LocalState) -> Result<(), String> {
    let dir = state_dir.join("state");
    ensure_private_dir(&dir)?;
    let json =
        serde_json::to_vec_pretty(state).map_err(|e| format!("serialize state failed: {e}"))?;
    write_atomic_file(&state_file_path(state_dir, game_id), &json)
}

pub fn clear_local_state(state_dir: &Path, game_id: &str) -> Result<(), String> {
    let path = state_file_path(state_dir, game_id);
    if path.exists() {
        fs::remove_file(&path)
            .map_err(|e| format!("failed to remove state {}: {e}", path.display()))?;
        if let Some(parent) = path.parent() {
            let _ = fsync_dir(parent);
        }
    }
    Ok(())
}

pub fn load_applying_journal(
    state_dir: &Path,
    game_id: &str,
) -> Result<Option<ApplyingJournal>, String> {
    let path = applying_journal_path(state_dir, game_id);
    if !path.exists() {
        return Ok(None);
    }
    let raw = fs::read_to_string(&path)
        .map_err(|e| format!("failed to read apply journal {}: {e}", path.display()))?;
    let journal: ApplyingJournal = serde_json::from_str(&raw)
        .map_err(|e| format!("corrupt apply journal {}: {e}", path.display()))?;
    Ok(Some(journal))
}

fn write_applying_journal(
    state_dir: &Path,
    game_id: &str,
    journal: &ApplyingJournal,
) -> Result<(), String> {
    let dir = state_dir.join("state");
    ensure_private_dir(&dir)?;
    let json = serde_json::to_vec_pretty(journal)
        .map_err(|e| format!("serialize apply journal failed: {e}"))?;
    write_atomic_file(&applying_journal_path(state_dir, game_id), &json)
}

pub fn clear_applying_journal(state_dir: &Path, game_id: &str) -> Result<(), String> {
    let path = applying_journal_path(state_dir, game_id);
    if path.exists() {
        fs::remove_file(&path)
            .map_err(|e| format!("failed to remove apply journal {}: {e}", path.display()))?;
        if let Some(parent) = path.parent() {
            let _ = fsync_dir(parent);
        }
    }
    Ok(())
}

pub struct FilteredManifest {
    pub manifest: Manifest,
    pub skipped: Vec<String>,
}

/// Validates every path in `manifest` stays strictly within declared roots and
/// matches that root's configured `include`/`exclude` globs.
pub fn validate_manifest_scope(manifest: &Manifest, roots: &[CompiledRoot]) -> Result<(), String> {
    manifest.validate().map_err(|e| e.to_string())?;
    let root_map: HashMap<&str, &CompiledRoot> =
        roots.iter().map(|r| (r.name.as_str(), r)).collect();

    for path in manifest.files.keys() {
        let (root_name, rel) = validate_manifest_path(path).map_err(|e| e.to_string())?;
        let Some(root) = root_map.get(root_name) else {
            return Err(format!(
                "server manifest references undeclared root '{root_name}' in path {path:?}"
            ));
        };
        if !root.matches_rel(rel) {
            return Err(format!(
                "server manifest path {path:?} violates configured include/exclude globs for root '{root_name}'"
            ));
        }
    }
    Ok(())
}

/// Validates `manifest` and filters it for applying on a client running
/// `local_rules_version`. Older-rules snapshots (`manifest.rules_version <
/// local_rules_version`) skip paths not `Included` under current local rules;
/// same-version snapshots require every path to be strictly `Included`.
pub fn filter_manifest_for_apply(
    manifest: &Manifest,
    roots: &[CompiledRoot],
    local_rules_version: u32,
) -> Result<FilteredManifest, String> {
    validate_manifest_rules_consistency(manifest)?;
    if manifest.rules_version > local_rules_version {
        return Err(format!(
            "manifest rules_version ({}) is newer than local config ({local_rules_version}); deploy updated savesync config",
            manifest.rules_version
        ));
    }

    let root_map: HashMap<&str, &CompiledRoot> =
        roots.iter().map(|r| (r.name.as_str(), r)).collect();
    let strict = manifest.rules_version == local_rules_version;

    let mut kept = BTreeMap::new();
    let mut skipped = Vec::new();
    for (path, entry) in &manifest.files {
        let (root_name, rel) = validate_manifest_path(path).map_err(|e| e.to_string())?;
        match root_map.get(root_name).map(|r| r.classify_rel(rel)) {
            Some(PathScope::Included) => {
                kept.insert(path.clone(), entry.clone());
            }
            Some(PathScope::Excluded | PathScope::OutOfScope) => {
                if strict {
                    return Err(format!(
                        "server manifest path {path:?} violates configured include/exclude globs for root '{root_name}'"
                    ));
                }
                skipped.push(path.clone());
            }
            None => {
                if strict {
                    return Err(format!(
                        "server manifest references undeclared root '{root_name}' in path {path:?}"
                    ));
                }
                skipped.push(path.clone());
            }
        }
    }

    Ok(FilteredManifest {
        manifest: Manifest {
            version: manifest.version,
            rules_version: manifest.rules_version,
            rules: manifest.rules.clone(),
            files: kept,
        },
        skipped,
    })
}

/// Filters an older-rules manifest (`manifest.rules_version < local_rules_version`)
/// down to entries `Included` under current `roots` for dirty/diff comparisons.
pub fn filter_cached_base_manifest(
    manifest: &Manifest,
    roots: &[CompiledRoot],
    local_rules_version: u32,
) -> Manifest {
    if manifest.rules_version >= local_rules_version {
        return manifest.clone();
    }
    let root_map: HashMap<&str, &CompiledRoot> =
        roots.iter().map(|r| (r.name.as_str(), r)).collect();
    let files = manifest
        .files
        .iter()
        .filter(|(path, _)| {
            validate_manifest_path(path).ok().is_some_and(|(rn, rel)| {
                root_map
                    .get(rn)
                    .is_some_and(|r| r.classify_rel(rel) == PathScope::Included)
            })
        })
        .map(|(k, v)| (k.clone(), v.clone()))
        .collect();
    Manifest {
        version: manifest.version,
        rules_version: manifest.rules_version,
        rules: manifest.rules.clone(),
        files,
    }
}

/// Creates a rolling local safety backup of `current_manifest`'s tracked files
/// before overwriting or deleting anything on disk.
pub fn create_rolling_backup(
    state_dir: &Path,
    game_id: &str,
    roots: &[CompiledRoot],
    current_manifest: &Manifest,
    max_backups: usize,
) -> Result<PathBuf, String> {
    let game_backups = backups_game_dir(state_dir, game_id);
    ensure_private_dir(&game_backups)?;

    let ts = format_utc_stamp();
    let short_id = &Uuid::new_v4().simple().to_string()[..8];
    let final_dir = game_backups.join(format!("{ts}-{short_id}"));
    let tmp_dir = game_backups.join(format!(".tmp-{ts}-{short_id}"));
    ensure_private_dir(&tmp_dir)?;

    let root_map: HashMap<&str, &CompiledRoot> =
        roots.iter().map(|r| (r.name.as_str(), r)).collect();

    let copy_res: Result<(), String> = (|| {
        for (logical, entry) in &current_manifest.files {
            let (root_name, rel) = validate_manifest_path(logical).map_err(|e| e.to_string())?;
            let Some(root) = root_map.get(root_name) else {
                continue;
            };
            let src = check_no_symlinks_under(&root.path, rel)?;
            if !src.exists() {
                continue;
            }
            let dst = tmp_dir.join(root_name).join(rel);
            if let Some(parent) = dst.parent() {
                fs::create_dir_all(parent)
                    .map_err(|e| format!("backup mkdir {}: {e}", parent.display()))?;
            }
            let mut src_f = open_nofollow_read(&src)?;
            let mut dst_f = OpenOptions::new()
                .create_new(true)
                .write(true)
                .mode(0o600)
                .open(&dst)
                .map_err(|e| format!("backup create {}: {e}", dst.display()))?;
            io::copy(&mut src_f, &mut dst_f)
                .map_err(|e| format!("backup copy {}: {e}", src.display()))?;
            set_fd_mtime(&dst_f, entry.mtime_ns)?;
            dst_f
                .sync_all()
                .map_err(|e| format!("backup fsync {}: {e}", dst.display()))?;
        }

        let manifest_bytes = serde_json::to_vec_pretty(current_manifest)
            .map_err(|e| format!("backup manifest serialize: {e}"))?;
        write_atomic_file(&tmp_dir.join(".manifest.json"), &manifest_bytes)?;

        fs::rename(&tmp_dir, &final_dir)
            .map_err(|e| format!("backup rename {}: {e}", final_dir.display()))?;
        Ok(())
    })();
    if let Err(e) = copy_res {
        let _ = fs::remove_dir_all(&tmp_dir);
        return Err(e);
    }
    let _ = fsync_dir(&game_backups);

    prune_old_backups(&game_backups, max_backups);
    Ok(final_dir)
}

fn prune_old_backups(game_backups: &Path, max_backups: usize) {
    let Ok(entries) = fs::read_dir(game_backups) else {
        return;
    };
    let mut dirs: Vec<PathBuf> = entries
        .flatten()
        .map(|e| e.path())
        .filter(|p| {
            p.is_dir()
                && !p
                    .file_name()
                    .and_then(|n| n.to_str())
                    .unwrap_or("")
                    .starts_with('.')
        })
        .collect();
    dirs.sort();
    while dirs.len() > max_backups {
        let oldest = dirs.remove(0);
        let _ = fs::remove_dir_all(&oldest);
    }
}

/// Restores a previously written rolling backup (used when recovering from an
/// interrupted apply while offline), deriving deletion scope from the backup
/// manifest itself rather than the aborted target apply.
pub fn restore_from_backup(
    backup_dir: &Path,
    roots: &[CompiledRoot],
    current_tracked_on_disk: &Manifest,
    local_rules_version: u32,
    local_rules: &BTreeMap<String, RootRules>,
) -> Result<Manifest, String> {
    let manifest_path = backup_dir.join(".manifest.json");
    let raw = fs::read_to_string(&manifest_path).map_err(|e| {
        format!(
            "cannot read backup manifest {}: {e}",
            manifest_path.display()
        )
    })?;
    let backup_manifest: Manifest = serde_json::from_str(&raw)
        .map_err(|e| format!("corrupt backup manifest {}: {e}", manifest_path.display()))?;
    if backup_manifest.rules_version > local_rules_version {
        return Err(format!(
            "backup manifest rules_version ({}) is newer than local config ({local_rules_version}); deploy updated savesync config",
            backup_manifest.rules_version
        ));
    }
    if backup_manifest.rules_version == local_rules_version
        && let Some(ref br) = backup_manifest.rules
        && normalize_rules_map(br) != *local_rules
    {
        return Err(format!(
            "backup manifest rules differ from local config at rules_version v{local_rules_version}; bump rulesVersion to {} and redeploy",
            local_rules_version.saturating_add(1)
        ));
    }

    let filtered = filter_manifest_for_apply(&backup_manifest, roots, local_rules_version)?;

    let backup_scope = if backup_manifest.rules_version == local_rules_version {
        PersistedDeletionScope::AllTracked
    } else if let Some(ref rules) = backup_manifest.rules {
        PersistedDeletionScope::OnlyInRules {
            rules: normalize_rules_map(rules),
        }
    } else {
        PersistedDeletionScope::OnlyInSet { paths: Vec::new() }
    };
    let compiled_scope = DeletionScope::compile(&backup_scope, roots)?;

    let mut staged_by_logical = BTreeMap::new();
    for logical in filtered.manifest.files.keys() {
        let (root_name, rel) = validate_manifest_path(logical).map_err(|e| e.to_string())?;
        staged_by_logical.insert(logical.clone(), backup_dir.join(root_name).join(rel));
    }

    apply_staged_files(
        roots,
        current_tracked_on_disk,
        &filtered.manifest,
        &compiled_scope,
        &|logical, _sha| {
            staged_by_logical
                .get(logical)
                .cloned()
                .ok_or_else(|| format!("missing backup file for {logical}"))
        },
    )?;

    Ok(filtered.manifest)
}

/// Full crash-journaled apply of `target_manifest` using verified staged blobs
/// stored at `<staging_dir>/<sha256>`.
#[allow(clippy::too_many_arguments)]
pub fn apply_manifest_transactionally(
    state_dir: &Path,
    game_id: &str,
    repo_id: &str,
    target_rev: &str,
    roots: &[CompiledRoot],
    current_local: &Manifest,
    target_manifest: &Manifest,
    staging_dir: &Path,
    max_backups: usize,
    existing_backup: Option<PathBuf>,
    post_state: Option<LocalState>,
    deletion_scope: PersistedDeletionScope,
) -> Result<PathBuf, String> {
    validate_manifest_scope(target_manifest, roots)?;
    let compiled_scope = DeletionScope::compile(&deletion_scope, roots)?;

    let backup_dir = match existing_backup {
        Some(dir) => dir,
        None => create_rolling_backup(state_dir, game_id, roots, current_local, max_backups)?,
    };

    // Persist the crash-recovery journal before mutating any live save file.
    let pre_state = match load_local_state(state_dir, game_id)? {
        Some(state) => PreApplyState::Present { state },
        None => PreApplyState::Absent,
    };
    let journal = ApplyingJournal {
        repo_id: repo_id.to_owned(),
        target_rev: target_rev.to_owned(),
        target_manifest: target_manifest.clone(),
        backup_dir: backup_dir.clone(),
        pre_state: Some(pre_state),
        post_state: post_state.clone(),
        deletion_scope,
    };
    write_applying_journal(state_dir, game_id, &journal)?;

    apply_staged_files(
        roots,
        current_local,
        target_manifest,
        &compiled_scope,
        &|_logical, sha| Ok(staging_dir.join(sha)),
    )?;

    let final_state = post_state.unwrap_or_else(|| LocalState {
        repo_id: repo_id.to_owned(),
        base_rev: Some(target_rev.to_owned()),
        base_manifest: target_manifest.clone(),
        pending_offline: false,
    });
    save_local_state(state_dir, game_id, &final_state)?;
    clear_applying_journal(state_dir, game_id)?;

    Ok(backup_dir)
}

pub fn apply_staged_files(
    roots: &[CompiledRoot],
    current_local: &Manifest,
    target_manifest: &Manifest,
    deletion_scope: &DeletionScope,
    source_for: &dyn Fn(&str, &str) -> Result<PathBuf, String>,
) -> Result<(), String> {
    let root_map: HashMap<&str, &CompiledRoot> =
        roots.iter().map(|r| (r.name.as_str(), r)).collect();

    // Ensure target root directories exist and purge any stale `.savesync.tmp.*`.
    for root in roots {
        if let Ok(meta) = fs::symlink_metadata(&root.path) {
            if meta.file_type().is_symlink() {
                return Err(format!("save root {} is a symlink", root.path.display()));
            }
        } else {
            fs::create_dir_all(&root.path)
                .map_err(|e| format!("failed to create save root {}: {e}", root.path.display()))?;
        }
        purge_stale_tmp_files(root, &root.path, "");
    }

    // Build case-folded lookup of target paths and directory prefixes.
    let target_folded: HashMap<String, &str> = target_manifest
        .files
        .keys()
        .map(|k| (k.to_lowercase(), k.as_str()))
        .collect();

    let mut target_dir_prefixes: HashSet<String> = HashSet::new();
    let mut target_dirs: BTreeMap<(usize, String, String), String> = BTreeMap::new();
    for logical in target_manifest.files.keys() {
        let mut search = logical.as_str();
        while let Some((parent, _)) = search.rsplit_once('/') {
            target_dir_prefixes.insert(parent.to_lowercase());
            search = parent;
        }
        let (root_name, rel) = validate_manifest_path(logical).map_err(|e| e.to_string())?;
        let mut cur = String::new();
        let segs: Vec<&str> = rel.split('/').collect();
        for (idx, seg) in segs.iter().take(segs.len().saturating_sub(1)).enumerate() {
            if !cur.is_empty() {
                cur.push('/');
            }
            cur.push_str(seg);
            target_dirs.insert(
                (idx + 1, root_name.to_owned(), cur.to_lowercase()),
                cur.clone(),
            );
        }
    }

    // Pre-delete only tracked files that collide as a file <-> directory replacement
    // with `target_manifest` (e.g. `saves/foo` <-> `saves/foo/bar`); keep non-colliding
    // deletions post-write to preserve crash resilience.
    let mut pre_deleted: HashSet<&str> = HashSet::new();
    for old_logical in current_local.files.keys() {
        if !deletion_scope.allows(old_logical) {
            continue;
        }
        let old_lower = old_logical.to_lowercase();
        if target_folded.contains_key(&old_lower) {
            continue;
        }
        let file_becomes_dir = target_dir_prefixes.contains(&old_lower);
        let mut dir_becomes_file = false;
        let mut search = old_lower.as_str();
        while let Some((parent, _)) = search.rsplit_once('/') {
            if target_folded.contains_key(parent) {
                dir_becomes_file = true;
                break;
            }
            search = parent;
        }
        if !file_becomes_dir && !dir_becomes_file {
            continue;
        }

        let (root_name, rel) = validate_manifest_path(old_logical).map_err(|e| e.to_string())?;
        let Some(root) = root_map.get(root_name) else {
            continue;
        };
        let path = check_no_symlinks_under(&root.path, rel)?;
        if let Ok(meta) = fs::symlink_metadata(&path) {
            if meta.file_type().is_symlink() {
                return Err(format!("refusing to delete symlink at {}", path.display()));
            }
            if meta.is_file() {
                fs::remove_file(&path)
                    .map_err(|e| format!("delete colliding file {}: {e}", path.display()))?;
                if let Some(parent) = path.parent() {
                    let _ = fsync_dir(parent);
                    prune_empty_dirs_up_to(parent, &root.path);
                }
            }
        }
        pre_deleted.insert(old_logical.as_str());
    }

    let mut dirs_to_prune: HashSet<PathBuf> = HashSet::new();

    // Handle case-only directory renames (`SubDir/Foo.sav` -> `subdir/Foo.sav`).
    // On case-insensitive filesystems (macOS APFS), 2-step rename the directory in place;
    // on case-sensitive Linux, schedule the old directory for empty-dir pruning.
    let mut old_dirs: BTreeMap<(usize, String, String), String> = BTreeMap::new();
    for old_logical in current_local.files.keys() {
        let (root_name, rel) = validate_manifest_path(old_logical).map_err(|e| e.to_string())?;
        let mut cur = String::new();
        let segs: Vec<&str> = rel.split('/').collect();
        for (idx, seg) in segs.iter().take(segs.len().saturating_sub(1)).enumerate() {
            if !cur.is_empty() {
                cur.push('/');
            }
            cur.push_str(seg);
            old_dirs.insert(
                (idx + 1, root_name.to_owned(), cur.to_lowercase()),
                cur.clone(),
            );
        }
    }
    for ((depth, root_name, lower_dir), old_rel_dir) in old_dirs {
        let Some(new_rel_dir) = target_dirs.get(&(depth, root_name.clone(), lower_dir)) else {
            continue;
        };
        if new_rel_dir == &old_rel_dir {
            continue;
        }
        let Some(root) = root_map.get(root_name.as_str()) else {
            continue;
        };
        let old_dir_path = check_no_symlinks_under(&root.path, &old_rel_dir)?;
        let new_dir_path = check_no_symlinks_under(&root.path, new_rel_dir)?;
        if let (Ok(om), Ok(nm)) = (
            fs::symlink_metadata(&old_dir_path),
            fs::symlink_metadata(&new_dir_path),
        ) && om.is_dir()
            && nm.is_dir()
            && om.dev() == nm.dev()
            && om.ino() == nm.ino()
            && let Some(parent) = old_dir_path.parent()
        {
            let intermediate = parent.join(format!("{TMP_FILE_PREFIX}{}", Uuid::new_v4().simple()));
            fs::rename(&old_dir_path, &intermediate)
                .map_err(|e| format!("dir case-rename step 1 {}: {e}", old_dir_path.display()))?;
            fs::rename(&intermediate, &new_dir_path)
                .map_err(|e| format!("dir case-rename step 2 {}: {e}", new_dir_path.display()))?;
            let _ = fsync_dir(parent);
        } else if old_dir_path.is_dir() {
            dirs_to_prune.insert(old_dir_path);
        }
    }

    // Handle case-only file renames (`Foo.sav` -> `foo.sav`) via 2-step temp rename
    // so case-insensitive filesystems (macOS APFS) update on-disk casing cleanly.
    for old_logical in current_local.files.keys() {
        if target_manifest.files.contains_key(old_logical) {
            continue;
        }
        let lower = old_logical.to_lowercase();
        if let Some(&new_logical) = target_folded.get(&lower)
            && new_logical != old_logical
        {
            let (old_root, old_rel) =
                validate_manifest_path(old_logical).map_err(|e| e.to_string())?;
            let (new_root, new_rel) =
                validate_manifest_path(new_logical).map_err(|e| e.to_string())?;
            if old_root == new_root
                && let Some(root) = root_map.get(old_root)
            {
                let old_path = check_no_symlinks_under(&root.path, old_rel)?;
                let new_path = check_no_symlinks_under(&root.path, new_rel)?;
                let already_same_leaf_on_ci = match (
                    fs::symlink_metadata(&old_path),
                    fs::symlink_metadata(&new_path),
                ) {
                    (Ok(om), Ok(nm)) => {
                        om.dev() == nm.dev()
                            && om.ino() == nm.ino()
                            && old_path.file_name() == new_path.file_name()
                    }
                    _ => false,
                };
                if already_same_leaf_on_ci {
                    continue;
                }
                if old_path.exists()
                    && let Some(parent) = old_path.parent()
                {
                    dirs_to_prune.insert(parent.to_path_buf());
                    ensure_dirs_no_symlinks(&root.path, new_rel)?;
                    let intermediate =
                        parent.join(format!("{TMP_FILE_PREFIX}{}", Uuid::new_v4().simple()));
                    fs::rename(&old_path, &intermediate)
                        .map_err(|e| format!("case-rename step 1 {}: {e}", old_path.display()))?;
                    if let Some(new_parent) = new_path.parent() {
                        let _ = fsync_dir(new_parent);
                    }
                    fs::rename(&intermediate, &new_path)
                        .map_err(|e| format!("case-rename step 2 {}: {e}", new_path.display()))?;
                }
            }
        }
    }

    // Write added & modified files via same-directory temp file + futimens + fsync + rename.
    for (logical, entry) in &target_manifest.files {
        let unchanged = current_local
            .files
            .get(logical)
            .is_some_and(|cur| cur.sha256 == entry.sha256 && cur.size == entry.size);
        let (root_name, rel) = validate_manifest_path(logical).map_err(|e| e.to_string())?;
        let root = root_map
            .get(root_name)
            .ok_or_else(|| format!("undeclared root '{root_name}'"))?;
        let dst = check_no_symlinks_under(&root.path, rel)?;

        if unchanged && dst.is_file() {
            // Ensure mtime still matches target manifest.
            if let Ok(f) = OpenOptions::new()
                .write(true)
                .custom_flags(libc::O_NOFOLLOW)
                .open(&dst)
            {
                let _ = set_fd_mtime(&f, entry.mtime_ns);
            }
            continue;
        }

        ensure_dirs_no_symlinks(&root.path, rel)?;

        // File <-> directory collision check: never remove_dir_all untracked files!
        if let Ok(meta) = fs::symlink_metadata(&dst) {
            if meta.file_type().is_symlink() {
                return Err(format!(
                    "refusing to overwrite symlink at {}",
                    dst.display()
                ));
            }
            if meta.is_dir() {
                fs::remove_dir(&dst).map_err(|e| {
                    format!(
                        "target path {} is a non-empty directory containing untracked files: {e}",
                        dst.display()
                    )
                })?;
            }
        }

        let src_blob = source_for(logical, &entry.sha256)?;
        let parent = dst.parent().ok_or("target path missing parent")?;
        let tmp_path = parent.join(format!("{TMP_FILE_PREFIX}{}", Uuid::new_v4().simple()));

        let mut src_f = File::open(&src_blob)
            .map_err(|e| format!("open staged blob {}: {e}", src_blob.display()))?;
        let mut tmp_f = OpenOptions::new()
            .create_new(true)
            .write(true)
            .custom_flags(libc::O_NOFOLLOW)
            .open(&tmp_path)
            .map_err(|e| format!("create temp file {}: {e}", tmp_path.display()))?;

        if let Err(e) = io::copy(&mut src_f, &mut tmp_f) {
            let _ = fs::remove_file(&tmp_path);
            return Err(format!("copy to {}: {e}", tmp_path.display()));
        }
        // Set exact mtime on the open fd BEFORE fsync + rename (zero symlink TOCTOU).
        if let Err(e) = set_fd_mtime(&tmp_f, entry.mtime_ns) {
            let _ = fs::remove_file(&tmp_path);
            return Err(e);
        }
        if let Err(e) = tmp_f.sync_all() {
            let _ = fs::remove_file(&tmp_path);
            return Err(format!("fsync {}: {e}", tmp_path.display()));
        }
        drop(tmp_f);

        fs::rename(&tmp_path, &dst).map_err(|e| {
            let _ = fs::remove_file(&tmp_path);
            format!("atomic rename to {}: {e}", dst.display())
        })?;
        fsync_dir(parent).map_err(|e| format!("fsync dir {}: {e}", parent.display()))?;
    }

    // Delete tracked files removed in target manifest ONLY after all writes succeeded,
    // never unlinking a case-only rename target on case-insensitive filesystems (APFS)
    // and never deleting files outside `deletion_scope`.
    for old_logical in current_local.files.keys() {
        if pre_deleted.contains(old_logical.as_str()) {
            continue;
        }
        if !deletion_scope.allows(old_logical) {
            continue;
        }
        let lower = old_logical.to_lowercase();
        if target_folded.contains_key(&lower) {
            continue;
        }
        let (root_name, rel) = validate_manifest_path(old_logical).map_err(|e| e.to_string())?;
        let Some(root) = root_map.get(root_name) else {
            continue;
        };
        let path = check_no_symlinks_under(&root.path, rel)?;
        if let Ok(meta) = fs::symlink_metadata(&path) {
            if meta.file_type().is_symlink() {
                return Err(format!("refusing to delete symlink at {}", path.display()));
            }
            if meta.is_file() {
                fs::remove_file(&path)
                    .map_err(|e| format!("delete removed file {}: {e}", path.display()))?;
                if let Some(parent) = path.parent() {
                    let _ = fsync_dir(parent);
                    dirs_to_prune.insert(parent.to_path_buf());
                }
            }
        }
    }

    // Prune empty directories left behind by deletions, stopping strictly at the save root.
    for dir in dirs_to_prune {
        for root in roots {
            if dir.starts_with(&root.path) {
                prune_empty_dirs_up_to(&dir, &root.path);
                break;
            }
        }
    }

    Ok(())
}

/// Checks every existing path component from `root` down through `rel` for symlinks.
fn check_no_symlinks_under(root: &Path, rel: &str) -> Result<PathBuf, String> {
    if let Ok(meta) = fs::symlink_metadata(root)
        && meta.file_type().is_symlink()
    {
        return Err(format!("save root {} is a symlink", root.display()));
    }
    let mut cur = root.to_path_buf();
    for seg in rel.split('/') {
        cur.push(seg);
        match fs::symlink_metadata(&cur) {
            Ok(meta) if meta.file_type().is_symlink() => {
                return Err(format!(
                    "refusing to traverse symlink inside save directory: {}",
                    cur.display()
                ));
            }
            Ok(_) => {}
            Err(e) if e.kind() == io::ErrorKind::NotFound => {
                // Remaining components don't exist yet; push them without re-statting.
                let mut full = root.to_path_buf();
                for s in rel.split('/') {
                    full.push(s);
                }
                return Ok(full);
            }
            Err(e) => return Err(format!("stat {}: {e}", cur.display())),
        }
    }
    Ok(cur)
}

fn ensure_dirs_no_symlinks(root: &Path, rel: &str) -> Result<(), String> {
    let segs: Vec<&str> = rel.split('/').collect();
    if segs.len() <= 1 {
        return Ok(());
    }
    let mut cur = root.to_path_buf();
    for &seg in &segs[..segs.len() - 1] {
        cur.push(seg);
        match fs::symlink_metadata(&cur) {
            Ok(meta) => {
                if meta.file_type().is_symlink() {
                    return Err(format!(
                        "refusing to traverse symlink directory {}",
                        cur.display()
                    ));
                }
                if meta.is_file() {
                    return Err(format!(
                        "cannot create directory {}: regular file exists there",
                        cur.display()
                    ));
                }
            }
            Err(e) if e.kind() == io::ErrorKind::NotFound => {
                fs::create_dir(&cur).map_err(|e| format!("mkdir {}: {e}", cur.display()))?;
            }
            Err(e) => return Err(format!("stat {}: {e}", cur.display())),
        }
    }
    Ok(())
}

fn open_nofollow_read(path: &Path) -> Result<File, String> {
    OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW)
        .open(path)
        .map_err(|e| format!("open {} (O_NOFOLLOW): {e}", path.display()))
}

fn set_fd_mtime(file: &File, mtime_ns: i64) -> Result<(), String> {
    let time = if mtime_ns >= 0 {
        UNIX_EPOCH + Duration::from_nanos(mtime_ns as u64)
    } else {
        UNIX_EPOCH
            .checked_sub(Duration::from_nanos(mtime_ns.unsigned_abs()))
            .unwrap_or(UNIX_EPOCH)
    };
    let times = FileTimes::new().set_modified(time);
    file.set_times(times)
        .map_err(|e| format!("failed to set file mtime: {e}"))
}

fn purge_stale_tmp_files(root: &CompiledRoot, dir: &Path, rel_prefix: &str) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let Ok(meta) = fs::symlink_metadata(&path) else {
            continue;
        };
        if meta.file_type().is_symlink() {
            continue;
        }
        let Some(name) = entry.file_name().to_str().map(str::to_owned) else {
            continue;
        };
        if meta.is_dir() {
            let rel = if rel_prefix.is_empty() {
                name
            } else {
                format!("{rel_prefix}/{name}")
            };
            if root.may_descend_dir(&rel) {
                purge_stale_tmp_files(root, &path, &rel);
            }
        } else if meta.is_file() && name.starts_with(TMP_FILE_PREFIX) {
            let _ = fs::remove_file(&path);
        }
    }
}

fn prune_empty_dirs_up_to(start: &Path, stop_root: &Path) {
    let mut cur = start.to_path_buf();
    while cur != stop_root && cur.starts_with(stop_root) {
        if fs::remove_dir(&cur).is_err() {
            break;
        }
        let Some(parent) = cur.parent() else {
            break;
        };
        cur = parent.to_path_buf();
    }
}

fn write_atomic_file(path: &Path, bytes: &[u8]) -> Result<(), String> {
    let parent = path.parent().ok_or("atomic write missing parent dir")?;
    ensure_private_dir(parent)?;
    let tmp = parent.join(format!("{TMP_FILE_PREFIX}{}", Uuid::new_v4().simple()));
    let mut f = OpenOptions::new()
        .create_new(true)
        .write(true)
        .mode(0o600)
        .open(&tmp)
        .map_err(|e| format!("create {}: {e}", tmp.display()))?;
    if let Err(e) = f.write_all(bytes) {
        drop(f);
        let _ = fs::remove_file(&tmp);
        return Err(format!("write {}: {e}", tmp.display()));
    }
    if let Err(e) = f.sync_all() {
        drop(f);
        let _ = fs::remove_file(&tmp);
        return Err(format!("fsync {}: {e}", tmp.display()));
    }
    drop(f);
    fs::rename(&tmp, path).map_err(|e| {
        let _ = fs::remove_file(&tmp);
        format!("rename to {}: {e}", path.display())
    })?;
    let _ = fsync_dir(parent);
    Ok(())
}

fn fsync_dir(dir: &Path) -> io::Result<()> {
    File::open(dir)?.sync_all()
}

fn format_utc_stamp() -> String {
    let secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    // Compact sortable UTC timestamp without pulling in chrono.
    let days = secs / 86_400;
    let rem = secs % 86_400;
    let hour = rem / 3_600;
    let min = (rem % 3_600) / 60;
    let sec = rem % 60;
    let (year, month, day) = civil_from_days(days as i64);
    format!("{year:04}{month:02}{day:02}T{hour:02}{min:02}{sec:02}Z")
}

/// Howard Hinnant's civil-from-days algorithm (UTC).
pub fn civil_from_days(z: i64) -> (i64, u32, u32) {
    let z = z + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = y + i64::from(m <= 2);
    (year, m as u32, d as u32)
}

#[cfg(test)]
mod tests {
    use super::*;
    use savesync_core::manifest::{FileEntry, sha256_hex};
    use savesync_core::scan::RootSpec;
    use std::os::unix::fs::symlink;

    #[test]
    fn refuses_symlink_inside_save_dir() {
        let dir = tempfile::tempdir().unwrap();
        let saves = dir.path().join("Saves");
        fs::create_dir_all(&saves).unwrap();
        let outside = dir.path().join("victim.txt");
        fs::write(&outside, b"important").unwrap();
        symlink(&outside, saves.join("evil.ess")).unwrap();

        let root = CompiledRoot::compile(&RootSpec {
            name: "saves".into(),
            path: saves,
            include: vec!["**/*".into()],
            exclude: vec![],
        })
        .unwrap();

        let staging = dir.path().join("staging");
        fs::create_dir_all(&staging).unwrap();
        let data = b"overwrite";
        let hash = sha256_hex(data);
        fs::write(staging.join(&hash), data).unwrap();

        let mut target = Manifest::default();
        target.files.insert(
            "saves/evil.ess".into(),
            FileEntry {
                sha256: hash,
                size: data.len() as u64,
                mtime_ns: 1_700_000_000_000_000_000,
            },
        );

        let res = apply_manifest_transactionally(
            &dir.path().join("state"),
            "oblivion",
            "repo-1",
            "rev-1",
            &[root],
            &Manifest::default(),
            &target,
            &staging,
            5,
            None,
            None,
            PersistedDeletionScope::AllTracked,
        );
        assert!(res.is_err());
        assert_eq!(fs::read(&outside).unwrap(), b"important");
    }

    #[test]
    fn rejects_out_of_scope_manifest_paths() {
        let dir = tempfile::tempdir().unwrap();
        let root = CompiledRoot::compile(&RootSpec {
            name: "saves".into(),
            path: dir.path().join("DarkSoulsII"),
            include: vec!["*/DS2SOFS*.sl2".into()],
            exclude: vec![],
        })
        .unwrap();

        let mut m = Manifest::default();
        m.files.insert(
            "saves/evil.dll".into(),
            FileEntry {
                sha256: sha256_hex(b"x"),
                size: 1,
                mtime_ns: 0,
            },
        );
        assert!(validate_manifest_scope(&m, &[root]).is_err());
    }

    #[test]
    fn handles_file_dir_replacement_and_case_only_dir_rename() {
        let dir = tempfile::tempdir().unwrap();
        let saves = dir.path().join("Saves");
        fs::create_dir_all(&saves).unwrap();
        let staging = dir.path().join("staging");
        fs::create_dir_all(&staging).unwrap();

        let root = CompiledRoot::compile(&RootSpec {
            name: "saves".into(),
            path: saves.clone(),
            include: vec!["**/*".into()],
            exclude: vec![],
        })
        .unwrap();

        let stage = |bytes: &[u8]| -> FileEntry {
            let hash = sha256_hex(bytes);
            fs::write(staging.join(&hash), bytes).unwrap();
            FileEntry {
                sha256: hash,
                size: bytes.len() as u64,
                mtime_ns: 1_700_000_000_000_000_000,
            }
        };

        // 1. Start with tracked file `saves/foo`.
        fs::write(saves.join("foo"), b"file-v1").unwrap();
        let mut m1 = Manifest::default();
        m1.files.insert("saves/foo".into(), stage(b"file-v1"));

        // 2. Replace `saves/foo` with directory file `saves/foo/bar`.
        let mut m2 = Manifest::default();
        m2.files.insert("saves/foo/bar".into(), stage(b"dir-v2"));
        apply_staged_files(
            std::slice::from_ref(&root),
            &m1,
            &m2,
            &DeletionScope::AllTracked,
            &|_, sha| Ok(staging.join(sha)),
        )
        .unwrap();
        assert_eq!(fs::read(saves.join("foo/bar")).unwrap(), b"dir-v2");

        // 3. Replace `saves/foo/bar` back with regular file `saves/foo`.
        let mut m3 = Manifest::default();
        m3.files.insert("saves/foo".into(), stage(b"file-v3"));
        apply_staged_files(
            std::slice::from_ref(&root),
            &m2,
            &m3,
            &DeletionScope::AllTracked,
            &|_, sha| Ok(staging.join(sha)),
        )
        .unwrap();
        assert_eq!(fs::read(saves.join("foo")).unwrap(), b"file-v3");

        // 4. Case-only directory rename (`SubDir/Slot.sav` -> `subdir/Slot.sav`)
        // must not leave an empty `SubDir/` behind.
        fs::create_dir_all(saves.join("SubDir")).unwrap();
        fs::write(saves.join("SubDir/Slot.sav"), b"slot").unwrap();
        let mut m4 = m3.clone();
        m4.files
            .insert("saves/SubDir/Slot.sav".into(), stage(b"slot"));
        let mut m5 = m3.clone();
        m5.files
            .insert("saves/subdir/Slot.sav".into(), stage(b"slot"));
        apply_staged_files(
            std::slice::from_ref(&root),
            &m4,
            &m5,
            &DeletionScope::AllTracked,
            &|_, sha| Ok(staging.join(sha)),
        )
        .unwrap();
        assert_eq!(fs::read(saves.join("subdir/Slot.sav")).unwrap(), b"slot");
        let entries: Vec<_> = fs::read_dir(&saves)
            .unwrap()
            .map(|e| e.unwrap().file_name())
            .collect();
        assert!(
            entries.iter().any(|name| name == "subdir"),
            "expected 'subdir' entry in {entries:?}"
        );
        assert!(
            !entries.iter().any(|name| name == "SubDir"),
            "unexpected stale 'SubDir' entry in {entries:?}"
        );
    }

    #[test]
    fn filters_older_rules_and_preserves_newly_included_files_on_apply() {
        use savesync_core::manifest::MANIFEST_VERSION;

        // Legacy v1 JSON without rules_version/rules deserializes cleanly.
        let legacy: Manifest = serde_json::from_str(r#"{"version":1,"files":{}}"#).unwrap();
        assert_eq!(legacy.version, 1);
        assert_eq!(legacy.rules_version, 1);
        assert!(legacy.rules.is_none());
        assert!(legacy.validate().is_ok());

        let dir = tempfile::tempdir().unwrap();
        let saves = dir.path().join("DarkSoulsII");
        fs::create_dir_all(saves.join("01100001")).unwrap();
        let staging = dir.path().join("staging");
        fs::create_dir_all(&staging).unwrap();

        let stage = |bytes: &[u8]| -> FileEntry {
            let hash = sha256_hex(bytes);
            fs::write(staging.join(&hash), bytes).unwrap();
            FileEntry {
                sha256: hash,
                size: bytes.len() as u64,
                mtime_ns: 1_700_000_000_000_000_000,
            }
        };

        // Older v1 rules only tracked `.sl2` (plus an extra `.old` file later dropped).
        let mut r1 = BTreeMap::new();
        r1.insert(
            "saves".into(),
            RootRules {
                include: vec!["*/DS2SOFS*.sl2".into(), "*/DS2SOFS*.old".into()],
                exclude: vec![],
            },
        );
        let mut target_v1 = Manifest {
            version: MANIFEST_VERSION,
            rules_version: 1,
            rules: Some(r1.clone()),
            files: BTreeMap::new(),
        };
        target_v1
            .files
            .insert("saves/01100001/DS2SOFS0000.sl2".into(), stage(b"sl2-new"));
        target_v1.files.insert(
            "saves/01100001/DS2SOFS0000.old".into(),
            stage(b"old-dropped"),
        );

        // Local v2 client adds `.co2` and drops `.old`.
        let root_v2 = CompiledRoot::compile(&RootSpec {
            name: "saves".into(),
            path: saves.clone(),
            include: vec!["*/DS2SOFS*.sl2".into(), "*/DS2SOFS*.co2".into()],
            exclude: vec![],
        })
        .unwrap();

        // Strict same-version check rejects `.old`; older-version filter skips `.old`.
        assert!(filter_manifest_for_apply(&target_v1, std::slice::from_ref(&root_v2), 1).is_err());
        let filtered =
            filter_manifest_for_apply(&target_v1, std::slice::from_ref(&root_v2), 2).unwrap();
        assert_eq!(filtered.skipped, vec!["saves/01100001/DS2SOFS0000.old"]);
        assert_eq!(filtered.manifest.files.len(), 1);

        // Local disk has old `.sl2` AND newly-included `.co2` (never in v1 rules).
        fs::write(saves.join("01100001/DS2SOFS0000.sl2"), b"sl2-old").unwrap();
        fs::write(saves.join("01100001/DS2SOFS0000.co2"), b"co2-local").unwrap();
        let mut cur_local = Manifest::default();
        cur_local
            .files
            .insert("saves/01100001/DS2SOFS0000.sl2".into(), stage(b"sl2-old"));
        cur_local
            .files
            .insert("saves/01100001/DS2SOFS0000.co2".into(), stage(b"co2-local"));

        let scope = DeletionScope::compile(
            &PersistedDeletionScope::OnlyInRules { rules: r1 },
            std::slice::from_ref(&root_v2),
        )
        .unwrap();
        apply_staged_files(
            std::slice::from_ref(&root_v2),
            &cur_local,
            &filtered.manifest,
            &scope,
            &|_, sha| Ok(staging.join(sha)),
        )
        .unwrap();

        assert_eq!(
            fs::read(saves.join("01100001/DS2SOFS0000.sl2")).unwrap(),
            b"sl2-new"
        );
        assert_eq!(
            fs::read(saves.join("01100001/DS2SOFS0000.co2")).unwrap(),
            b"co2-local",
            "newly-included .co2 must survive applying an older v1 snapshot"
        );
        assert!(!saves.join("01100001/DS2SOFS0000.old").exists());
    }

    #[test]
    fn file_dir_collision_does_not_predelete_outside_deletion_scope() {
        let dir = tempfile::tempdir().unwrap();
        let saves = dir.path().join("Saves");
        fs::create_dir_all(saves.join("sub")).unwrap();
        let staging = dir.path().join("staging");
        fs::create_dir_all(&staging).unwrap();

        let stage = |bytes: &[u8]| -> FileEntry {
            let hash = sha256_hex(bytes);
            fs::write(staging.join(&hash), bytes).unwrap();
            FileEntry {
                sha256: hash,
                size: bytes.len() as u64,
                mtime_ns: 1_700_000_000_000_000_000,
            }
        };

        let root_v2 = CompiledRoot::compile(&RootSpec {
            name: "saves".into(),
            path: saves.clone(),
            include: vec!["**/*".into()],
            exclude: vec![],
        })
        .unwrap();

        // Scope only allows deleting `.sl2` paths (representing older v1 rules).
        let mut old_rules = BTreeMap::new();
        old_rules.insert(
            "saves".into(),
            RootRules {
                include: vec!["**/*.sl2".into(), "sub".into()],
                exclude: vec![],
            },
        );
        let scope = DeletionScope::compile(
            &PersistedDeletionScope::OnlyInRules { rules: old_rules },
            std::slice::from_ref(&root_v2),
        )
        .unwrap();

        // Case 1 (file -> dir): newly-included local file `saves/foo.co2` must
        // not be pre-deleted when target wants `saves/foo.co2/bar.sl2`.
        fs::write(saves.join("foo.co2"), b"precious-coop").unwrap();
        let mut cur1 = Manifest::default();
        cur1.files
            .insert("saves/foo.co2".into(), stage(b"precious-coop"));
        let mut tgt1 = Manifest::default();
        tgt1.files
            .insert("saves/foo.co2/bar.sl2".into(), stage(b"target"));
        let res1 = apply_staged_files(
            std::slice::from_ref(&root_v2),
            &cur1,
            &tgt1,
            &scope,
            &|_, sha| Ok(staging.join(sha)),
        );
        assert!(res1.is_err());
        assert_eq!(
            fs::read(saves.join("foo.co2")).unwrap(),
            b"precious-coop",
            "pre-delete must not remove a colliding file outside deletion_scope"
        );

        // Case 2 (dir -> file): newly-included local `saves/sub/extra.co2` must
        // not be pre-deleted when target wants regular file `saves/sub`.
        fs::write(saves.join("sub/extra.co2"), b"precious-nested").unwrap();
        let mut cur2 = Manifest::default();
        cur2.files
            .insert("saves/sub/extra.co2".into(), stage(b"precious-nested"));
        let mut tgt2 = Manifest::default();
        tgt2.files.insert("saves/sub".into(), stage(b"file-target"));
        let res2 = apply_staged_files(
            std::slice::from_ref(&root_v2),
            &cur2,
            &tgt2,
            &scope,
            &|_, sha| Ok(staging.join(sha)),
        );
        assert!(res2.is_err());
        assert_eq!(
            fs::read(saves.join("sub/extra.co2")).unwrap(),
            b"precious-nested",
            "pre-delete must not remove a colliding nested file outside deletion_scope"
        );
    }
}
