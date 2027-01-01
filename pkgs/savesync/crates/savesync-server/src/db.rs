use std::collections::HashSet;
use std::fs::{self, File, OpenOptions};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use fs2::FileExt;
use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};
use savesync_core::api::{GameStateResponse, LeaseInfo, RevisionDetail, RevisionSummary};
use savesync_core::manifest::{Manifest, normalize_rules_map, validate_game_id, validate_message};
use savesync_core::scan::validate_manifest_rules_consistency;
use uuid::Uuid;

use crate::blobs::{
    TempFileGuard, blob_path, blobs_dir, cleanup_expired_tmp, ensure_blob_dirs, fsync_dir,
};
use crate::config::RetentionConfig;

pub const SCHEMA_VERSION: u32 = 1;

pub struct Store {
    data_dir: PathBuf,
    db_path: PathBuf,
    lock_path: PathBuf,
}

#[derive(Debug)]
pub struct CommitConflict {
    pub current_head_rev: Option<String>,
    pub current_head: Option<RevisionSummary>,
    pub current_manifest: Option<Manifest>,
}

#[derive(Debug)]
pub enum CommitOutcome {
    Committed { rev_id: String, repo_id: String },
    Conflict(Box<CommitConflict>),
    MissingBlobs(Vec<String>),
    RulesMismatch(String),
    LimitExceeded(String),
}

#[derive(Debug, Clone, Copy)]
pub struct ConflictLimits {
    pub max_games: usize,
    pub max_per_game_device: usize,
}

#[derive(Debug)]
pub enum ConflictUploadOutcome {
    Stored { rev_id: String, deduplicated: bool },
    MissingBlobs(Vec<String>),
    RulesMismatch(String),
    LimitExceeded(String),
}

#[derive(Debug)]
pub enum AcquireLeaseOutcome {
    Acquired {
        lease: LeaseInfo,
        previous_lease: Option<LeaseInfo>,
    },
    Conflict(LeaseInfo),
}

#[derive(Debug, Default)]
pub struct GcStats {
    pub pruned_main_revisions: usize,
    pub pruned_conflict_revisions: usize,
    pub removed_blobs: usize,
    pub removed_tmp_files: usize,
}

impl Store {
    pub fn open(data_dir: &Path) -> Result<Self, String> {
        fs::create_dir_all(data_dir)
            .map_err(|e| format!("failed to create data_dir {}: {e}", data_dir.display()))?;
        ensure_blob_dirs(data_dir).map_err(|e| format!("failed to create blobs dirs: {e}"))?;

        let db_path = data_dir.join("db.sqlite");
        let lock_path = data_dir.join(".gc.lock");
        let store = Self {
            data_dir: data_dir.to_path_buf(),
            db_path,
            lock_path,
        };
        store.init_schema()?;
        Ok(store)
    }

    pub fn data_dir(&self) -> &Path {
        &self.data_dir
    }

    fn connect(&self) -> Result<Connection, String> {
        let conn = Connection::open(&self.db_path)
            .map_err(|e| format!("failed to open sqlite {}: {e}", self.db_path.display()))?;
        conn.execute_batch(
            "PRAGMA busy_timeout = 30000;
             PRAGMA trusted_schema = OFF;
             PRAGMA foreign_keys = ON;
             PRAGMA journal_mode = WAL;
             PRAGMA synchronous = FULL;",
        )
        .map_err(|e| format!("sqlite pragma setup failed: {e}"))?;
        Ok(conn)
    }

    pub fn lock_shared(&self) -> Result<File, String> {
        let f = OpenOptions::new()
            .create(true)
            .read(true)
            .write(true)
            .truncate(false)
            .open(&self.lock_path)
            .map_err(|e| format!("failed to open {}: {e}", self.lock_path.display()))?;
        f.lock_shared()
            .map_err(|e| format!("failed to acquire shared gc lock: {e}"))?;
        Ok(f)
    }

    pub fn lock_exclusive(&self) -> Result<File, String> {
        let f = OpenOptions::new()
            .create(true)
            .read(true)
            .write(true)
            .truncate(false)
            .open(&self.lock_path)
            .map_err(|e| format!("failed to open {}: {e}", self.lock_path.display()))?;
        f.lock_exclusive()
            .map_err(|e| format!("failed to acquire exclusive gc lock: {e}"))?;
        Ok(f)
    }

    fn init_schema(&self) -> Result<(), String> {
        let mut conn = self.connect()?;
        let tx = conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(|e| format!("sqlite init tx failed: {e}"))?;
        tx.execute_batch(
            "CREATE TABLE IF NOT EXISTS meta (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS games (
                game_id TEXT PRIMARY KEY,
                head_rev TEXT,
                updated_at INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS revisions (
                rev_id TEXT PRIMARY KEY,
                game_id TEXT NOT NULL,
                parent_rev TEXT,
                kind TEXT NOT NULL CHECK(kind IN ('main', 'conflict')),
                device TEXT NOT NULL,
                created_at INTEGER NOT NULL,
                message TEXT,
                manifest_json TEXT NOT NULL,
                total_bytes INTEGER NOT NULL,
                file_count INTEGER NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_revisions_game_kind_created
                ON revisions(game_id, kind, created_at DESC);
            CREATE TABLE IF NOT EXISTS revision_blobs (
                rev_id TEXT NOT NULL REFERENCES revisions(rev_id) ON DELETE CASCADE,
                sha256 TEXT NOT NULL,
                PRIMARY KEY (rev_id, sha256)
            );
            CREATE INDEX IF NOT EXISTS idx_revision_blobs_sha256
                ON revision_blobs(sha256);
            CREATE TABLE IF NOT EXISTS leases (
                game_id TEXT PRIMARY KEY,
                device TEXT NOT NULL,
                lease_id TEXT NOT NULL,
                started_at INTEGER NOT NULL,
                refreshed_at INTEGER NOT NULL
            );",
        )
        .map_err(|e| format!("sqlite schema creation failed: {e}"))?;

        tx.execute(
            "INSERT OR IGNORE INTO meta(key, value) VALUES ('schema_version', ?1)",
            params![SCHEMA_VERSION.to_string()],
        )
        .map_err(|e| format!("failed to initialize schema_version: {e}"))?;

        let repo_id = Uuid::new_v4().to_string();
        tx.execute(
            "INSERT OR IGNORE INTO meta(key, value) VALUES ('repo_id', ?1)",
            params![repo_id],
        )
        .map_err(|e| format!("failed to initialize repo_id: {e}"))?;

        tx.commit()
            .map_err(|e| format!("sqlite schema commit failed: {e}"))?;
        Ok(())
    }

    pub fn repo_id(&self) -> Result<String, String> {
        let conn = self.connect()?;
        get_repo_id(&conn)
    }

    pub fn get_game_state(
        &self,
        game_id: &str,
        lease_ttl_secs: i64,
        your_device: &str,
    ) -> Result<GameStateResponse, String> {
        validate_game_id(game_id).map_err(|e| e.to_string())?;
        let conn = self.connect()?;
        let repo_id = get_repo_id(&conn)?;
        let head_rev: Option<String> = conn
            .query_row(
                "SELECT head_rev FROM games WHERE game_id = ?1",
                params![game_id],
                |r| r.get(0),
            )
            .optional()
            .map_err(|e| format!("failed to query game head: {e}"))?
            .flatten();

        let (head, manifest) = match head_rev.as_deref() {
            Some(rev) => {
                let detail = load_revision_detail(&conn, game_id, rev)?
                    .ok_or_else(|| format!("dangling head_rev {rev} for {game_id}"))?;
                (Some(detail.summary), Some(detail.manifest))
            }
            None => (None, None),
        };

        let now = unix_now();
        let lease = load_active_lease(&conn, game_id, now, lease_ttl_secs)?;

        Ok(GameStateResponse {
            repo_id,
            head_rev,
            head,
            manifest,
            lease,
            your_device: Some(your_device.to_owned()),
        })
    }

    pub fn acquire_lease(
        &self,
        game_id: &str,
        device: &str,
        lease_ttl_secs: i64,
        force: bool,
    ) -> Result<AcquireLeaseOutcome, String> {
        validate_game_id(game_id).map_err(|e| e.to_string())?;
        let mut conn = self.connect()?;
        let tx = conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(|e| format!("lease tx failed: {e}"))?;
        let now = unix_now();
        let previous = load_active_lease(&tx, game_id, now, lease_ttl_secs)?;
        if !force
            && let Some(ref prev) = previous
            && prev.device != device
        {
            return Ok(AcquireLeaseOutcome::Conflict(prev.clone()));
        }
        let lease_id = Uuid::new_v4().to_string();
        tx.execute(
            "INSERT INTO leases(game_id, device, lease_id, started_at, refreshed_at)
             VALUES (?1, ?2, ?3, ?4, ?4)
             ON CONFLICT(game_id) DO UPDATE SET
               device = excluded.device,
               lease_id = excluded.lease_id,
               started_at = excluded.started_at,
               refreshed_at = excluded.refreshed_at",
            params![game_id, device, lease_id, now],
        )
        .map_err(|e| format!("failed to upsert lease: {e}"))?;
        tx.commit()
            .map_err(|e| format!("lease commit failed: {e}"))?;

        let lease = LeaseInfo {
            game_id: game_id.to_owned(),
            device: device.to_owned(),
            lease_id,
            started_at: now,
            refreshed_at: now,
        };
        Ok(AcquireLeaseOutcome::Acquired {
            lease,
            previous_lease: previous,
        })
    }

    pub fn refresh_lease(
        &self,
        game_id: &str,
        lease_id: &str,
        device: &str,
    ) -> Result<bool, String> {
        validate_game_id(game_id).map_err(|e| e.to_string())?;
        let conn = self.connect()?;
        let now = unix_now();
        let updated = conn
            .execute(
                "UPDATE leases SET refreshed_at = ?1
                 WHERE game_id = ?2 AND lease_id = ?3 AND device = ?4",
                params![now, game_id, lease_id, device],
            )
            .map_err(|e| format!("failed to refresh lease: {e}"))?;
        Ok(updated > 0)
    }

    pub fn release_lease(
        &self,
        game_id: &str,
        lease_id: &str,
        device: &str,
    ) -> Result<bool, String> {
        validate_game_id(game_id).map_err(|e| e.to_string())?;
        let conn = self.connect()?;
        let deleted = conn
            .execute(
                "DELETE FROM leases WHERE game_id = ?1 AND lease_id = ?2 AND device = ?3",
                params![game_id, lease_id, device],
            )
            .map_err(|e| format!("failed to release lease: {e}"))?;
        Ok(deleted > 0)
    }

    pub fn commit_revision(
        &self,
        game_id: &str,
        device: &str,
        expected_parent_rev: Option<&str>,
        manifest: &Manifest,
        message: Option<&str>,
        max_games: usize,
    ) -> Result<CommitOutcome, String> {
        validate_game_id(game_id).map_err(|e| e.to_string())?;
        validate_manifest_rules_consistency(manifest)?;
        validate_message(message).map_err(|e| e.to_string())?;

        let _lock = self.lock_shared()?;

        let missing = self.verify_manifest_blobs(manifest)?;
        if !missing.is_empty() {
            return Ok(CommitOutcome::MissingBlobs(missing));
        }

        let mut conn = self.connect()?;
        let tx = conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(|e| format!("commit tx failed: {e}"))?;
        let repo_id = get_repo_id(&tx)?;

        // Strictly SELECT before INSERT so two concurrent first-time enrollments
        // (`expected_parent_rev = None`) return 409 Conflict to the loser.
        let existing_game: Option<Option<String>> = tx
            .query_row(
                "SELECT head_rev FROM games WHERE game_id = ?1",
                params![game_id],
                |r| r.get(0),
            )
            .optional()
            .map_err(|e| format!("failed to read head_rev: {e}"))?;

        let current_head_rev = existing_game.as_ref().and_then(|opt| opt.as_deref());
        let head_detail = match current_head_rev {
            Some(rev) => Some(
                load_revision_detail(&tx, game_id, rev)?
                    .ok_or_else(|| format!("dangling head_rev {rev} for '{game_id}'"))?,
            ),
            None => None,
        };

        // Enforce rules monotonicity before parent conflict checks so outdated
        // clients never enter a conflict resolution loop or override head.
        if let Some(ref detail) = head_detail
            && let Err(msg) = check_rules_transition(game_id, &detail.manifest, manifest)
        {
            return Ok(CommitOutcome::RulesMismatch(msg));
        }

        if current_head_rev != expected_parent_rev {
            let current_head_rev_owned = current_head_rev.map(str::to_owned);
            let (current_head, current_manifest) = match head_detail {
                Some(d) => (Some(d.summary), Some(d.manifest)),
                None => (None, None),
            };
            return Ok(CommitOutcome::Conflict(Box::new(CommitConflict {
                current_head_rev: current_head_rev_owned,
                current_head,
                current_manifest,
            })));
        }

        if existing_game.is_none() {
            let game_count: i64 = tx
                .query_row("SELECT COUNT(*) FROM games", [], |r| r.get(0))
                .map_err(|e| format!("failed to count games: {e}"))?;
            if game_count as usize >= max_games {
                return Ok(CommitOutcome::LimitExceeded(format!(
                    "server max_games limit ({max_games}) reached"
                )));
            }
        }

        let rev_id = Uuid::now_v7().to_string();
        let now = unix_now();
        let canonical = manifest.with_normalized_rules();
        let manifest_json = serde_json::to_string(&canonical)
            .map_err(|e| format!("manifest encode failed: {e}"))?;
        let total_bytes = manifest.total_bytes() as i64;
        let file_count = manifest.files.len() as i64;

        tx.execute(
            "INSERT INTO revisions(rev_id, game_id, parent_rev, kind, device, created_at, message, manifest_json, total_bytes, file_count)
             VALUES (?1, ?2, ?3, 'main', ?4, ?5, ?6, ?7, ?8, ?9)",
            params![
                rev_id,
                game_id,
                expected_parent_rev,
                device,
                now,
                message,
                manifest_json,
                total_bytes,
                file_count
            ],
        )
        .map_err(|e| format!("failed to insert revision: {e}"))?;

        insert_revision_blobs(&tx, &rev_id, manifest)?;

        if existing_game.is_none() {
            tx.execute(
                "INSERT INTO games(game_id, head_rev, updated_at) VALUES (?1, ?2, ?3)",
                params![game_id, rev_id, now],
            )
            .map_err(|e| format!("failed to insert game: {e}"))?;
        } else {
            tx.execute(
                "UPDATE games SET head_rev = ?1, updated_at = ?2 WHERE game_id = ?3",
                params![rev_id, now, game_id],
            )
            .map_err(|e| format!("failed to update game head: {e}"))?;
        }

        tx.commit().map_err(|e| format!("commit failed: {e}"))?;
        Ok(CommitOutcome::Committed { rev_id, repo_id })
    }

    pub fn upload_conflict(
        &self,
        game_id: &str,
        device: &str,
        base_rev: Option<&str>,
        manifest: &Manifest,
        message: Option<&str>,
        limits: ConflictLimits,
    ) -> Result<ConflictUploadOutcome, String> {
        validate_game_id(game_id).map_err(|e| e.to_string())?;
        validate_manifest_rules_consistency(manifest)?;
        validate_message(message).map_err(|e| e.to_string())?;

        let _lock = self.lock_shared()?;

        let missing = self.verify_manifest_blobs(manifest)?;
        if !missing.is_empty() {
            return Ok(ConflictUploadOutcome::MissingBlobs(missing));
        }

        let mut conn = self.connect()?;
        let tx = conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(|e| format!("conflict tx failed: {e}"))?;

        let existing_head: Option<Option<String>> = tx
            .query_row(
                "SELECT head_rev FROM games WHERE game_id = ?1",
                params![game_id],
                |r| r.get(0),
            )
            .optional()
            .map_err(|e| format!("failed to read head_rev: {e}"))?;
        if let Some(Some(rev)) = existing_head {
            let head_detail = load_revision_detail(&tx, game_id, &rev)?
                .ok_or_else(|| format!("dangling head_rev {rev} for '{game_id}'"))?;
            if let Err(msg) = check_rules_transition(game_id, &head_detail.manifest, manifest) {
                return Ok(ConflictUploadOutcome::RulesMismatch(msg));
            }
        }

        let known_game: bool = tx
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM games WHERE game_id = ?1)
                 OR EXISTS(SELECT 1 FROM revisions WHERE game_id = ?1)",
                params![game_id],
                |r| r.get(0),
            )
            .map_err(|e| format!("failed to check game membership: {e}"))?;
        if !known_game {
            let distinct_games: i64 = tx
                .query_row(
                    "SELECT COUNT(*) FROM (
                        SELECT game_id FROM games
                        UNION
                        SELECT DISTINCT game_id FROM revisions
                     )",
                    [],
                    |r| r.get(0),
                )
                .map_err(|e| format!("failed to count games: {e}"))?;
            if distinct_games as usize >= limits.max_games {
                return Ok(ConflictUploadOutcome::LimitExceeded(format!(
                    "server max_games limit ({}) reached",
                    limits.max_games
                )));
            }
        }

        // Deduplicate consecutive identical conflict manifests per (game_id, device).
        let latest: Option<(String, String)> = tx
            .query_row(
                "SELECT rev_id, manifest_json FROM revisions
                 WHERE game_id = ?1 AND device = ?2 AND kind = 'conflict'
                 ORDER BY created_at DESC, rev_id DESC
                 LIMIT 1",
                params![game_id, device],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()
            .map_err(|e| format!("failed to query latest conflict: {e}"))?;

        if let Some((existing_rev, existing_json)) = latest
            && let Ok(existing_manifest) = serde_json::from_str::<Manifest>(&existing_json)
            && existing_manifest.content_eq(manifest)
            && existing_manifest.rules_eq(manifest)
        {
            return Ok(ConflictUploadOutcome::Stored {
                rev_id: existing_rev,
                deduplicated: true,
            });
        }

        let rev_id = Uuid::now_v7().to_string();
        let now = unix_now();
        let canonical = manifest.with_normalized_rules();
        let manifest_json = serde_json::to_string(&canonical)
            .map_err(|e| format!("manifest encode failed: {e}"))?;
        let total_bytes = manifest.total_bytes() as i64;
        let file_count = manifest.files.len() as i64;

        tx.execute(
            "INSERT INTO revisions(rev_id, game_id, parent_rev, kind, device, created_at, message, manifest_json, total_bytes, file_count)
             VALUES (?1, ?2, ?3, 'conflict', ?4, ?5, ?6, ?7, ?8, ?9)",
            params![
                rev_id,
                game_id,
                base_rev,
                device,
                now,
                message,
                manifest_json,
                total_bytes,
                file_count
            ],
        )
        .map_err(|e| format!("failed to insert conflict revision: {e}"))?;

        insert_revision_blobs(&tx, &rev_id, manifest)?;

        // Cap conflict rows per (game_id, device) to bound DB growth.
        if limits.max_per_game_device > 0 {
            tx.execute(
                "DELETE FROM revisions
                 WHERE rev_id IN (
                   SELECT rev_id FROM revisions
                   WHERE game_id = ?1 AND device = ?2 AND kind = 'conflict'
                   ORDER BY created_at DESC, rev_id DESC
                   LIMIT -1 OFFSET ?3
                 )",
                params![game_id, device, limits.max_per_game_device as i64],
            )
            .map_err(|e| format!("failed to cap conflict revisions: {e}"))?;
        }

        tx.commit()
            .map_err(|e| format!("conflict commit failed: {e}"))?;
        Ok(ConflictUploadOutcome::Stored {
            rev_id,
            deduplicated: false,
        })
    }

    pub fn list_revisions(
        &self,
        game_id: &str,
        limit: usize,
    ) -> Result<Vec<RevisionSummary>, String> {
        validate_game_id(game_id).map_err(|e| e.to_string())?;
        let conn = self.connect()?;
        let clamped = limit.clamp(1, 500) as i64;
        let mut stmt = conn
            .prepare(
                "SELECT rev_id, game_id, parent_rev, kind, device, created_at, message, total_bytes, file_count
                 FROM revisions
                 WHERE game_id = ?1
                 ORDER BY created_at DESC, rev_id DESC
                 LIMIT ?2",
            )
            .map_err(|e| format!("failed to prepare list_revisions: {e}"))?;
        let rows = stmt
            .query_map(params![game_id, clamped], row_to_summary)
            .map_err(|e| format!("failed to query revisions: {e}"))?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row.map_err(|e| format!("failed to decode revision row: {e}"))?);
        }
        Ok(out)
    }

    pub fn get_revision(
        &self,
        game_id: &str,
        rev_id: &str,
    ) -> Result<Option<RevisionDetail>, String> {
        validate_game_id(game_id).map_err(|e| e.to_string())?;
        let conn = self.connect()?;
        load_revision_detail(&conn, game_id, rev_id)
    }

    pub fn backup_db(&self, dest: &Path) -> Result<(), String> {
        let parent = match dest.parent() {
            Some(p) if !p.as_os_str().is_empty() => {
                fs::create_dir_all(p)
                    .map_err(|e| format!("failed to create backup dir {}: {e}", p.display()))?;
                p.to_path_buf()
            }
            _ => PathBuf::from("."),
        };
        let fname = dest
            .file_name()
            .and_then(|n| n.to_str())
            .ok_or_else(|| "backup destination missing valid UTF-8 filename".to_owned())?;
        let tmp_path = parent.join(format!(".{fname}.{}.tmp", Uuid::new_v4()));
        let mut guard = TempFileGuard::new(tmp_path.clone());
        let tmp_str = tmp_path
            .to_str()
            .ok_or_else(|| "backup temp path is not valid UTF-8".to_owned())?;

        let conn = self.connect()?;
        conn.execute("VACUUM INTO ?1", params![tmp_str])
            .map_err(|e| format!("VACUUM INTO failed: {e}"))?;
        drop(conn);

        File::open(&tmp_path)
            .and_then(|f| f.sync_all())
            .map_err(|e| format!("failed to fsync backup {}: {e}", tmp_path.display()))?;
        fs::rename(&tmp_path, dest)
            .map_err(|e| format!("failed to atomically replace {}: {e}", dest.display()))?;
        guard.disarm();
        let _ = fsync_dir(&parent);
        Ok(())
    }

    pub fn checkpoint_truncate(&self) -> Result<(), String> {
        let conn = self.connect()?;
        conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);")
            .map_err(|e| format!("wal_checkpoint(TRUNCATE) failed: {e}"))
    }

    pub fn run_gc(&self, retention: &RetentionConfig, dry_run: bool) -> Result<GcStats, String> {
        let _lock = self.lock_exclusive()?;
        let mut conn = self.connect()?;
        let now = unix_now();
        let main_cutoff = now.saturating_sub(retention.keep_days.max(0).saturating_mul(86_400));
        let conflict_cutoff =
            now.saturating_sub(retention.keep_conflict_days.max(0).saturating_mul(86_400));

        let mut stats = GcStats::default();

        let tx = conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(|e| format!("gc tx failed: {e}"))?;

        let games: Vec<(String, Option<String>)> = {
            let mut stmt = tx
                .prepare("SELECT game_id, head_rev FROM games")
                .map_err(|e| format!("gc select games failed: {e}"))?;
            let rows = stmt
                .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
                .map_err(|e| format!("gc iterate games failed: {e}"))?;
            rows.collect::<Result<Vec<_>, _>>()
                .map_err(|e| format!("gc decode games failed: {e}"))?
        };

        let mut main_to_delete: Vec<String> = Vec::new();
        for (game_id, head_rev) in &games {
            let mut stmt = tx
                .prepare(
                    "SELECT rev_id, created_at FROM revisions
                     WHERE game_id = ?1 AND kind = 'main'
                     ORDER BY created_at DESC, rev_id DESC",
                )
                .map_err(|e| format!("gc select main revs failed: {e}"))?;
            let rows: Vec<(String, i64)> = stmt
                .query_map(params![game_id], |r| Ok((r.get(0)?, r.get(1)?)))
                .map_err(|e| format!("gc iterate main revs failed: {e}"))?
                .collect::<Result<Vec<_>, _>>()
                .map_err(|e| format!("gc decode main revs failed: {e}"))?;

            for (idx, (rev_id, created_at)) in rows.into_iter().enumerate() {
                // Never prune the current head_rev, the newest keep_revisions,
                // or revisions newer than keep_days.
                if head_rev.as_deref() == Some(rev_id.as_str()) {
                    continue;
                }
                if idx < retention.keep_revisions || created_at >= main_cutoff {
                    continue;
                }
                main_to_delete.push(rev_id);
            }
        }

        let conflicts_to_delete: Vec<String> = {
            let mut stmt = tx
                .prepare("SELECT rev_id FROM revisions WHERE kind = 'conflict' AND created_at < ?1")
                .map_err(|e| format!("gc select conflict revs failed: {e}"))?;
            let rows = stmt
                .query_map(params![conflict_cutoff], |r| r.get(0))
                .map_err(|e| format!("gc iterate conflict revs failed: {e}"))?;
            rows.collect::<Result<Vec<_>, _>>()
                .map_err(|e| format!("gc decode conflict revs failed: {e}"))?
        };

        stats.pruned_main_revisions = main_to_delete.len();
        stats.pruned_conflict_revisions = conflicts_to_delete.len();

        // Execute DELETE inside the transaction even on dry_run so CASCADE
        // updates revision_blobs and removed_blobs reflects newly orphaned
        // blobs; dropping tx rolls the changes back without mutating db.sqlite.
        for rev_id in main_to_delete.iter().chain(conflicts_to_delete.iter()) {
            tx.execute("DELETE FROM revisions WHERE rev_id = ?1", params![rev_id])
                .map_err(|e| format!("gc delete revision failed: {e}"))?;
        }

        let mut referenced: HashSet<String> = HashSet::new();
        {
            let mut stmt = tx
                .prepare("SELECT DISTINCT sha256 FROM revision_blobs")
                .map_err(|e| format!("gc select referenced blobs failed: {e}"))?;
            let rows = stmt
                .query_map([], |r| r.get::<_, String>(0))
                .map_err(|e| format!("gc iterate referenced blobs failed: {e}"))?;
            for r in rows {
                referenced.insert(r.map_err(|e| format!("gc decode sha256 failed: {e}"))?);
            }
        }

        if dry_run {
            drop(tx);
        } else {
            tx.commit().map_err(|e| format!("gc commit failed: {e}"))?;
        }

        let blob_grace = retention.blob_grace_secs.max(0) as u64;
        let blob_cutoff = SystemTime::now()
            .checked_sub(std::time::Duration::from_secs(blob_grace))
            .unwrap_or(UNIX_EPOCH);
        // Active streaming uploads touch blobs/.tmp/ at least once per chunk
        // timeout (60s); floor the .tmp expiry to 300s even when blob_grace_secs
        // is 0 so GC never unlinks an in-flight upload.
        let tmp_cutoff = SystemTime::now()
            .checked_sub(std::time::Duration::from_secs(blob_grace.max(300)))
            .unwrap_or(UNIX_EPOCH);

        let root = blobs_dir(&self.data_dir);
        if let Ok(shards) = fs::read_dir(&root) {
            for shard in shards.flatten() {
                let name = shard.file_name();
                if name == ".tmp" {
                    continue;
                }
                let shard_path = shard.path();
                if !shard_path.is_dir() {
                    continue;
                }
                if let Ok(files) = fs::read_dir(&shard_path) {
                    for entry in files.flatten() {
                        let path = entry.path();
                        let Some(fname) = entry.file_name().to_str().map(str::to_owned) else {
                            continue;
                        };
                        if referenced.contains(&fname) {
                            continue;
                        }
                        let Ok(meta) = fs::symlink_metadata(&path) else {
                            continue;
                        };
                        if !meta.is_file() {
                            continue;
                        }
                        let mtime = meta.modified().unwrap_or(SystemTime::now());
                        if mtime > blob_cutoff {
                            continue;
                        }
                        stats.removed_blobs += 1;
                        if !dry_run {
                            let _ = fs::remove_file(&path);
                        }
                    }
                }
            }
        }

        stats.removed_tmp_files =
            cleanup_expired_tmp(&self.data_dir, tmp_cutoff, dry_run).unwrap_or(0);

        Ok(stats)
    }

    fn verify_manifest_blobs(&self, manifest: &Manifest) -> Result<Vec<String>, String> {
        let mut missing = Vec::new();
        let mut seen = HashSet::new();
        for entry in manifest.files.values() {
            let p = blob_path(&self.data_dir, &entry.sha256)?;
            let ok = match fs::symlink_metadata(&p) {
                Ok(meta) => meta.is_file() && meta.len() == entry.size,
                Err(_) => false,
            };
            if !ok && seen.insert(entry.sha256.clone()) {
                missing.push(entry.sha256.clone());
            }
        }
        Ok(missing)
    }
}

fn check_rules_transition(
    game_id: &str,
    head: &Manifest,
    incoming: &Manifest,
) -> Result<(), String> {
    if incoming.rules_version < head.rules_version {
        return Err(format!(
            "client rules_version ({}) is older than server head ({}) for '{game_id}'; deploy updated savesync config",
            incoming.rules_version, head.rules_version
        ));
    }
    if head.rules.is_some() && incoming.rules.is_none() {
        return Err(format!(
            "client manifest missing rules metadata required by server head for '{game_id}'; upgrade savesync"
        ));
    }
    if incoming.rules_version == head.rules_version
        && let (Some(head_rules), Some(inc_rules)) = (&head.rules, &incoming.rules)
        && normalize_rules_map(head_rules) != normalize_rules_map(inc_rules)
    {
        return Err(format!(
            "rules changed for '{game_id}' without incrementing rules_version (still v{}); bump rulesVersion to {}",
            incoming.rules_version,
            incoming.rules_version.saturating_add(1)
        ));
    }
    Ok(())
}

fn get_repo_id(conn: &Connection) -> Result<String, String> {
    conn.query_row("SELECT value FROM meta WHERE key = 'repo_id'", [], |r| {
        r.get(0)
    })
    .map_err(|e| format!("failed to read repo_id: {e}"))
}

fn insert_revision_blobs(
    conn: &Connection,
    rev_id: &str,
    manifest: &Manifest,
) -> Result<(), String> {
    let mut stmt = conn
        .prepare("INSERT OR IGNORE INTO revision_blobs(rev_id, sha256) VALUES (?1, ?2)")
        .map_err(|e| format!("failed to prepare revision_blobs insert: {e}"))?;
    for hash in manifest.unique_hashes() {
        stmt.execute(params![rev_id, hash])
            .map_err(|e| format!("failed to insert revision_blob: {e}"))?;
    }
    Ok(())
}

fn load_active_lease(
    conn: &Connection,
    game_id: &str,
    now: i64,
    ttl_secs: i64,
) -> Result<Option<LeaseInfo>, String> {
    let cutoff = now.saturating_sub(ttl_secs.max(1));
    conn.query_row(
        "SELECT game_id, device, lease_id, started_at, refreshed_at
         FROM leases
         WHERE game_id = ?1 AND refreshed_at >= ?2",
        params![game_id, cutoff],
        |r| {
            Ok(LeaseInfo {
                game_id: r.get(0)?,
                device: r.get(1)?,
                lease_id: r.get(2)?,
                started_at: r.get(3)?,
                refreshed_at: r.get(4)?,
            })
        },
    )
    .optional()
    .map_err(|e| format!("failed to query lease: {e}"))
}

fn load_revision_detail(
    conn: &Connection,
    game_id: &str,
    rev_id: &str,
) -> Result<Option<RevisionDetail>, String> {
    let row: Option<(RevisionSummary, String)> = conn
        .query_row(
            "SELECT rev_id, game_id, parent_rev, kind, device, created_at, message, total_bytes, file_count, manifest_json
             FROM revisions
             WHERE game_id = ?1 AND rev_id = ?2",
            params![game_id, rev_id],
            |r| Ok((row_to_summary(r)?, r.get(9)?)),
        )
        .optional()
        .map_err(|e| format!("failed to load revision {rev_id}: {e}"))?;

    match row {
        None => Ok(None),
        Some((summary, json)) => {
            let manifest: Manifest = serde_json::from_str(&json)
                .map_err(|e| format!("corrupt manifest_json for {rev_id}: {e}"))?;
            Ok(Some(RevisionDetail { summary, manifest }))
        }
    }
}

fn row_to_summary(r: &rusqlite::Row<'_>) -> rusqlite::Result<RevisionSummary> {
    Ok(RevisionSummary {
        rev_id: r.get(0)?,
        game_id: r.get(1)?,
        parent_rev: r.get(2)?,
        kind: r.get(3)?,
        device: r.get(4)?,
        created_at: r.get(5)?,
        message: r.get(6)?,
        total_bytes: r.get::<_, i64>(7)? as u64,
        file_count: r.get::<_, i64>(8)? as usize,
    })
}

pub fn unix_now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;
    use savesync_core::manifest::{FileEntry, sha256_hex};

    fn write_blob(store: &Store, data: &[u8]) -> FileEntry {
        let sha = sha256_hex(data);
        let p = blob_path(store.data_dir(), &sha).unwrap();
        fs::create_dir_all(p.parent().unwrap()).unwrap();
        fs::write(&p, data).unwrap();
        FileEntry {
            sha256: sha,
            size: data.len() as u64,
            mtime_ns: 1_700_000_000_000_000_000,
        }
    }

    #[test]
    fn enforces_max_games_on_conflicts_and_lease_force_and_gc_dry_run() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();

        let mut m1 = Manifest::default();
        m1.files
            .insert("saves/a.sav".into(), write_blob(&store, b"v1"));
        let CommitOutcome::Committed { rev_id: r1, .. } = store
            .commit_revision("game1", "dev-a", None, &m1, None, 1)
            .unwrap()
        else {
            panic!("expected commit");
        };

        // upload_conflict for a second game when max_games == 1 must fail.
        let mut m2 = Manifest::default();
        m2.files
            .insert("saves/b.sav".into(), write_blob(&store, b"v2"));
        assert!(matches!(
            store
                .upload_conflict(
                    "game2",
                    "dev-a",
                    None,
                    &m2,
                    None,
                    ConflictLimits {
                        max_games: 1,
                        max_per_game_device: 10,
                    },
                )
                .unwrap(),
            ConflictUploadOutcome::LimitExceeded(_)
        ));

        // Commit v2 on game1 and backdate r1 by 10s so r1 is strictly older than
        // main_cutoff (keep_days = 0) and eligible for GC.
        assert!(matches!(
            store
                .commit_revision("game1", "dev-a", Some(&r1), &m2, None, 1)
                .unwrap(),
            CommitOutcome::Committed { .. }
        ));
        store
            .connect()
            .unwrap()
            .execute(
                "UPDATE revisions SET created_at = created_at - 10 WHERE rev_id = ?1",
                params![r1],
            )
            .unwrap();

        // Put a fresh active upload in blobs/.tmp; GC must NOT unlink it.
        let active_tmp = crate::blobs::tmp_dir(store.data_dir()).join("inflight");
        fs::write(&active_tmp, b"uploading").unwrap();

        let ret = RetentionConfig {
            keep_revisions: 1,
            keep_days: 0,
            keep_conflict_days: 0,
            blob_grace_secs: 0,
        };
        let dry = store.run_gc(&ret, true).unwrap();
        assert_eq!(dry.pruned_main_revisions, 1);
        assert_eq!(
            dry.removed_blobs, 1,
            "dry-run must count blobs orphaned by pruned revs"
        );
        assert_eq!(dry.removed_tmp_files, 0);
        assert!(active_tmp.exists());

        let real = store.run_gc(&ret, false).unwrap();
        assert_eq!(real.pruned_main_revisions, 1);
        assert_eq!(real.removed_blobs, 1);
        assert!(active_tmp.exists(), "active .tmp file must survive GC");

        // Lease force=false must reject when held by another device.
        assert!(matches!(
            store.acquire_lease("game1", "dev-a", 300, false).unwrap(),
            AcquireLeaseOutcome::Acquired { .. }
        ));
        assert!(matches!(
            store.acquire_lease("game1", "dev-b", 300, false).unwrap(),
            AcquireLeaseOutcome::Conflict(_)
        ));
        assert!(matches!(
            store.acquire_lease("game1", "dev-b", 300, true).unwrap(),
            AcquireLeaseOutcome::Acquired { .. }
        ));

        // backup_db atomically replaces an existing backup file.
        let bak = dir.path().join("backup.sqlite");
        fs::write(&bak, b"old-backup").unwrap();
        store.backup_db(&bak).unwrap();
        assert!(bak.metadata().unwrap().len() > 100);
    }

    #[test]
    fn enforces_rules_version_monotonicity_on_commit_and_conflicts() {
        use savesync_core::manifest::{MANIFEST_VERSION, RootRules};
        use std::collections::BTreeMap;

        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();

        let blob_a = write_blob(&store, b"save-a");
        let blob_bash = write_blob(&store, b"bash-table");

        // Legacy v1 initial commit (rules: None, rules_version: 1).
        let mut legacy_v1 = Manifest::default();
        legacy_v1.files.insert("saves/a.ess".into(), blob_a.clone());
        legacy_v1
            .files
            .insert("saves/Bash/Table.dat".into(), blob_bash.clone());
        let CommitOutcome::Committed { rev_id: r1, .. } = store
            .commit_revision("oblivion", "sirius-lee", None, &legacy_v1, None, 10)
            .unwrap()
        else {
            panic!("expected v1 commit");
        };

        // Upgrade legacy v1 -> v2 (rv=1, rules=R1) succeeds.
        let mk_v2 = |rv: u32, exclude: Vec<&str>, files: Vec<(&str, FileEntry)>| {
            let mut rules = BTreeMap::new();
            rules.insert(
                "saves".into(),
                RootRules {
                    include: vec!["**/*".into()],
                    exclude: exclude.into_iter().map(str::to_owned).collect(),
                },
            );
            Manifest {
                version: MANIFEST_VERSION,
                rules_version: rv,
                rules: Some(rules),
                files: files.into_iter().map(|(k, v)| (k.to_owned(), v)).collect(),
            }
        };

        let v2_rv1 = mk_v2(
            1,
            vec!["*.bak"],
            vec![
                ("saves/a.ess", blob_a.clone()),
                ("saves/Bash/Table.dat", blob_bash.clone()),
            ],
        );
        let CommitOutcome::Committed { rev_id: r2, .. } = store
            .commit_revision("oblivion", "sirius-lee", Some(&r1), &v2_rv1, None, 10)
            .unwrap()
        else {
            panic!("expected v2 rv=1 commit");
        };

        let limits = ConflictLimits {
            max_games: 10,
            max_per_game_device: 10,
        };

        // Old v1 client (rules: None) is now rejected on BOTH commit and upload_conflict.
        assert!(matches!(
            store
                .commit_revision("oblivion", "old-bin", Some(&r2), &legacy_v1, None, 10)
                .unwrap(),
            CommitOutcome::RulesMismatch(_)
        ));
        assert!(matches!(
            store
                .upload_conflict("oblivion", "old-bin", Some(&r1), &legacy_v1, None, limits)
                .unwrap(),
            ConflictUploadOutcome::RulesMismatch(_)
        ));

        // Forgotten bump (rv=1 with changed exclude) is rejected on commit and conflict.
        let forgot_bump = mk_v2(
            1,
            vec!["*.bak", "Bash/**"],
            vec![("saves/a.ess", blob_a.clone())],
        );
        assert!(matches!(
            store
                .commit_revision("oblivion", "sirius-lee", Some(&r2), &forgot_bump, None, 10)
                .unwrap(),
            CommitOutcome::RulesMismatch(msg) if msg.contains("bump rulesVersion to 2")
        ));
        assert!(matches!(
            store
                .upload_conflict(
                    "oblivion",
                    "sirius-lee",
                    Some(&r2),
                    &forgot_bump,
                    None,
                    limits
                )
                .unwrap(),
            ConflictUploadOutcome::RulesMismatch(_)
        ));

        // Forward upgrade rv=2 succeeds.
        let v2_rv2 = mk_v2(
            2,
            vec!["*.bak", "Bash/**"],
            vec![("saves/a.ess", blob_a.clone())],
        );
        let CommitOutcome::Committed { rev_id: r3, .. } = store
            .commit_revision("oblivion", "sirius-lee", Some(&r2), &v2_rv2, None, 10)
            .unwrap()
        else {
            panic!("expected v2 rv=2 commit");
        };

        // Outdated rv=1 client with stale parent gets RulesMismatch (NOT Conflict!).
        assert!(matches!(
            store
                .commit_revision("oblivion", "steamdeck", Some(&r1), &v2_rv1, None, 10)
                .unwrap(),
            CommitOutcome::RulesMismatch(_)
        ));
        assert!(matches!(
            store
                .upload_conflict("oblivion", "steamdeck", Some(&r1), &v2_rv1, None, limits)
                .unwrap(),
            ConflictUploadOutcome::RulesMismatch(_)
        ));

        // Conflict dedup distinguishes identical files with different rules_version.
        let ConflictUploadOutcome::Stored {
            deduplicated: d1, ..
        } = store
            .upload_conflict("oblivion", "sirius-lee", Some(&r3), &v2_rv2, None, limits)
            .unwrap()
        else {
            panic!("expected conflict stored");
        };
        assert!(!d1);
        let ConflictUploadOutcome::Stored {
            deduplicated: d2, ..
        } = store
            .upload_conflict("oblivion", "sirius-lee", Some(&r3), &v2_rv2, None, limits)
            .unwrap()
        else {
            panic!("expected conflict dedup");
        };
        assert!(d2);
        let v2_rv3 = mk_v2(
            3,
            vec!["*.bak", "Bash/**", "*.tmp"],
            vec![("saves/a.ess", blob_a)],
        );
        let ConflictUploadOutcome::Stored {
            deduplicated: d3, ..
        } = store
            .upload_conflict("oblivion", "sirius-lee", Some(&r3), &v2_rv3, None, limits)
            .unwrap()
        else {
            panic!("expected new conflict at rv=3");
        };
        assert!(!d3);
    }
}
