use std::ffi::CString;
use std::fs::{self, File, OpenOptions};
use std::io;
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

use savesync_core::manifest::validate_sha256;

pub fn blobs_dir(data_dir: &Path) -> PathBuf {
    data_dir.join("blobs")
}

pub fn tmp_dir(data_dir: &Path) -> PathBuf {
    blobs_dir(data_dir).join(".tmp")
}

pub fn blob_path(data_dir: &Path, sha256: &str) -> Result<PathBuf, String> {
    validate_sha256(sha256).map_err(|e| e.to_string())?;
    Ok(blobs_dir(data_dir).join(&sha256[..2]).join(sha256))
}

pub fn ensure_blob_dirs(data_dir: &Path) -> io::Result<()> {
    fs::create_dir_all(tmp_dir(data_dir))
}

pub fn cleanup_stale_tmp(data_dir: &Path) -> io::Result<usize> {
    let dir = tmp_dir(data_dir);
    let mut removed = 0;
    let Ok(entries) = fs::read_dir(&dir) else {
        return Ok(0);
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if fs::symlink_metadata(&path).is_ok_and(|m| m.is_file()) && fs::remove_file(&path).is_ok()
        {
            removed += 1;
        }
    }
    Ok(removed)
}

/// Prunes temp files older than `cutoff` so concurrent uploads are not unlinked.
pub fn cleanup_expired_tmp(
    data_dir: &Path,
    cutoff: SystemTime,
    dry_run: bool,
) -> io::Result<usize> {
    let dir = tmp_dir(data_dir);
    let mut removed = 0;
    let Ok(entries) = fs::read_dir(&dir) else {
        return Ok(0);
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let Ok(meta) = fs::symlink_metadata(&path) else {
            continue;
        };
        if !meta.is_file() {
            continue;
        }
        let mtime = meta.modified().unwrap_or(SystemTime::now());
        if mtime > cutoff {
            continue;
        }
        if dry_run || fs::remove_file(&path).is_ok() {
            removed += 1;
        }
    }
    Ok(removed)
}

pub fn touch_blob_mtime(path: &Path) -> io::Result<()> {
    let f = OpenOptions::new().write(true).open(path)?;
    f.set_modified(SystemTime::now())
}

pub fn fsync_dir(dir: &Path) -> io::Result<()> {
    let f = File::open(dir)?;
    f.sync_all()
}

pub fn check_free_space(path: &Path, min_free_bytes: u64) -> Result<(), String> {
    if min_free_bytes == 0 {
        return Ok(());
    }
    let cpath = CString::new(path.as_os_str().as_bytes())
        .map_err(|_| "invalid NUL byte in data_dir path".to_owned())?;
    let mut stat: libc::statvfs = unsafe { std::mem::zeroed() };
    let rc = unsafe { libc::statvfs(cpath.as_ptr(), &mut stat) };
    if rc != 0 {
        return Err(format!("statvfs failed: {}", io::Error::last_os_error()));
    }
    let avail = (stat.f_bavail as u128) * (stat.f_frsize as u128);
    if avail < (min_free_bytes as u128) {
        return Err(format!(
            "insufficient free space ({avail} bytes available, need at least {min_free_bytes})"
        ));
    }
    Ok(())
}

/// RAII cleanup guard for staging files in `blobs/.tmp/`.
pub struct TempFileGuard {
    path: Option<PathBuf>,
}

impl TempFileGuard {
    pub fn new(path: PathBuf) -> Self {
        Self { path: Some(path) }
    }

    pub fn disarm(&mut self) {
        self.path = None;
    }
}

impl Drop for TempFileGuard {
    fn drop(&mut self) {
        if let Some(ref p) = self.path {
            let _ = fs::remove_file(p);
        }
    }
}
