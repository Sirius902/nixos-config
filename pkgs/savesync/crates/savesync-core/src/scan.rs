use std::collections::{BTreeMap, HashSet};
use std::fmt;
use std::fs::{self, OpenOptions};
use std::io::{self, Read};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::time::UNIX_EPOCH;

use globset::{GlobBuilder, GlobSet, GlobSetBuilder};
use sha2::{Digest, Sha256};

use crate::manifest::{
    FileEntry, MANIFEST_VERSION, MAX_MANIFEST_FILES, Manifest, RootRules, TMP_FILE_PREFIX,
    ValidationError, hex_encode, is_nfc, validate_manifest_path, validate_root_name,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PathScope {
    Included,
    Excluded,
    OutOfScope,
}

#[derive(Debug, Clone)]
pub struct RootSpec {
    pub name: String,
    pub path: PathBuf,
    pub include: Vec<String>,
    pub exclude: Vec<String>,
}

/// Lightweight compiled include/exclude matcher without directory-prefix
/// expansion, safe to compile from untrusted manifest `rules` metadata.
#[derive(Debug, Clone)]
pub struct CompiledRules {
    include: GlobSet,
    exclude: GlobSet,
}

impl CompiledRules {
    pub fn compile(root_name: &str, rules: &RootRules) -> Result<Self, ScanError> {
        validate_root_name(root_name).map_err(ScanError::Validation)?;
        let include = build_globset(root_name, &rules.include, false)?;
        let exclude = build_globset(root_name, &rules.exclude, true)?;
        Ok(Self { include, exclude })
    }

    pub fn classify_rel(&self, rel_posix: &str) -> PathScope {
        if rel_posix
            .split('/')
            .any(|seg| seg.starts_with(TMP_FILE_PREFIX))
        {
            return PathScope::OutOfScope;
        }
        if !self.include.is_match(rel_posix) {
            return PathScope::OutOfScope;
        }
        if self.exclude.is_match(rel_posix) {
            return PathScope::Excluded;
        }
        PathScope::Included
    }

    pub fn matches_rel(&self, rel_posix: &str) -> bool {
        self.classify_rel(rel_posix) == PathScope::Included
    }
}

#[derive(Debug, Clone)]
pub struct CompiledRoot {
    pub name: String,
    pub path: PathBuf,
    rules: CompiledRules,
    raw_rules: RootRules,
    include_dir_prefixes: GlobSet,
    exclude_dirs: GlobSet,
}

#[derive(Debug)]
pub enum ScanError {
    MissingRoot {
        root: String,
        path: PathBuf,
    },
    RootIsSymlink {
        root: String,
        path: PathBuf,
    },
    InvalidGlob {
        root: String,
        pattern: String,
        source: globset::Error,
    },
    Validation(ValidationError),
    Io {
        path: PathBuf,
        source: io::Error,
    },
}

impl fmt::Display for ScanError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::MissingRoot { root, path } => {
                write!(
                    f,
                    "save root '{root}' is missing or unmounted: {}",
                    path.display()
                )
            }
            Self::RootIsSymlink { root, path } => {
                write!(f, "save root '{root}' is a symlink: {}", path.display())
            }
            Self::InvalidGlob {
                root,
                pattern,
                source,
            } => {
                write!(f, "invalid glob {pattern:?} in root '{root}': {source}")
            }
            Self::Validation(e) => write!(f, "{e}"),
            Self::Io { path, source } => write!(f, "I/O error at {}: {source}", path.display()),
        }
    }
}

impl std::error::Error for ScanError {}

impl CompiledRoot {
    pub fn compile(spec: &RootSpec) -> Result<Self, ScanError> {
        validate_root_name(&spec.name).map_err(ScanError::Validation)?;
        let raw_rules = RootRules {
            include: spec.include.clone(),
            exclude: spec.exclude.clone(),
        }
        .normalized();
        let rules = CompiledRules::compile(&spec.name, &raw_rules)?;
        let include_dir_prefixes = build_dir_prefix_globset(&spec.name, &raw_rules.include)?;
        let exclude_dirs = build_exclude_dir_globset(&spec.name, &raw_rules.exclude)?;
        Ok(Self {
            name: spec.name.clone(),
            path: spec.path.clone(),
            rules,
            raw_rules,
            include_dir_prefixes,
            exclude_dirs,
        })
    }

    pub fn rules(&self) -> &RootRules {
        &self.raw_rules
    }

    pub fn classify_rel(&self, rel_posix: &str) -> PathScope {
        self.rules.classify_rel(rel_posix)
    }

    pub fn matches_rel(&self, rel_posix: &str) -> bool {
        self.rules.matches_rel(rel_posix)
    }

    pub fn may_descend_dir(&self, rel_dir: &str) -> bool {
        if rel_dir
            .split('/')
            .any(|seg| seg.starts_with(TMP_FILE_PREFIX))
        {
            return false;
        }
        self.include_dir_prefixes.is_match(rel_dir) && !self.exclude_dirs.is_match(rel_dir)
    }
}

/// Verifies that `manifest.rules` (when present) compiles cleanly and matches
/// every path listed in `manifest.files`.
pub fn validate_manifest_rules_consistency(manifest: &Manifest) -> Result<(), String> {
    manifest.validate().map_err(|e| e.to_string())?;
    let Some(ref rules_map) = manifest.rules else {
        return Ok(());
    };
    let mut compiled: BTreeMap<&str, CompiledRules> = BTreeMap::new();
    for (root_name, root_rules) in rules_map {
        let cr = CompiledRules::compile(root_name, root_rules).map_err(|e| e.to_string())?;
        compiled.insert(root_name.as_str(), cr);
    }
    for path in manifest.files.keys() {
        let (root_name, rel) = validate_manifest_path(path).map_err(|e| e.to_string())?;
        let Some(cr) = compiled.get(root_name) else {
            return Err(format!(
                "manifest path {path:?} references root '{root_name}' absent from manifest rules"
            ));
        };
        if !cr.matches_rel(rel) {
            return Err(format!(
                "manifest path {path:?} does not match manifest rules for root '{root_name}'"
            ));
        }
    }
    Ok(())
}

fn build_globset(
    root: &str,
    patterns: &[String],
    expand_basenames: bool,
) -> Result<GlobSet, ScanError> {
    let mut builder = GlobSetBuilder::new();
    for pat in patterns {
        let glob = GlobBuilder::new(pat)
            .literal_separator(true)
            .build()
            .map_err(|source| ScanError::InvalidGlob {
                root: root.to_owned(),
                pattern: pat.clone(),
                source,
            })?;
        builder.add(glob);
        // For exclude patterns like "*.bak", also match at any depth; keep
        // bare include filenames (e.g. "achievements.json") anchored to root.
        if expand_basenames && !pat.contains('/') && !pat.starts_with("**") {
            let nested = format!("**/{pat}");
            if let Ok(g) = GlobBuilder::new(&nested).literal_separator(true).build() {
                builder.add(g);
            }
        }
    }
    builder.build().map_err(|source| ScanError::InvalidGlob {
        root: root.to_owned(),
        pattern: "<globset>".to_owned(),
        source,
    })
}

/// Builds a GlobSet matching any directory `rel_dir` that could contain a file
/// matching at least one pattern in `patterns`, avoiding walking huge unrelated
/// sibling trees (such as `texture_replacements/`).
fn build_dir_prefix_globset(root: &str, patterns: &[String]) -> Result<GlobSet, ScanError> {
    let mut builder = GlobSetBuilder::new();
    let mut add = |pat: String| -> Result<(), ScanError> {
        let g = GlobBuilder::new(&pat)
            .literal_separator(true)
            .build()
            .map_err(|source| ScanError::InvalidGlob {
                root: root.to_owned(),
                pattern: pat,
                source,
            })?;
        builder.add(g);
        Ok(())
    };

    for pat in patterns {
        let segs: Vec<&str> = pat.split('/').collect();
        if let Some(j) = segs.iter().position(|s| s.contains("**")) {
            for len in 1..=j {
                add(segs[..len].join("/"))?;
            }
            if j == 0 {
                add("**".to_owned())?;
            } else {
                add(format!("{}/**", segs[..j].join("/")))?;
            }
        } else if segs.len() > 1 {
            for len in 1..segs.len() {
                add(segs[..len].join("/"))?;
            }
        }
    }

    builder.build().map_err(|source| ScanError::InvalidGlob {
        root: root.to_owned(),
        pattern: "<dir-prefix-globset>".to_owned(),
        source,
    })
}

/// Builds a GlobSet for exclude patterns that eliminate an entire directory
/// subtree (patterns ending in `/**` or `/**/*`).
fn build_exclude_dir_globset(root: &str, patterns: &[String]) -> Result<GlobSet, ScanError> {
    let mut builder = GlobSetBuilder::new();
    for pat in patterns {
        let dir_pat = pat
            .strip_suffix("/**/*")
            .or_else(|| pat.strip_suffix("/**"));
        if let Some(dp) = dir_pat
            && !dp.is_empty()
        {
            let g = GlobBuilder::new(dp)
                .literal_separator(true)
                .build()
                .map_err(|source| ScanError::InvalidGlob {
                    root: root.to_owned(),
                    pattern: dp.to_owned(),
                    source,
                })?;
            builder.add(g);
        }
    }
    builder.build().map_err(|source| ScanError::InvalidGlob {
        root: root.to_owned(),
        pattern: "<exclude-dir-globset>".to_owned(),
        source,
    })
}

/// Returns the set of logical root names that currently own at least one file
/// in `manifest`, used for per-root missing-directory guards.
pub fn required_roots_from_manifest(manifest: &Manifest) -> HashSet<String> {
    let mut out = HashSet::new();
    for path in manifest.files.keys() {
        if let Ok((root_name, _)) = validate_manifest_path(path) {
            out.insert(root_name.to_owned());
        }
    }
    out
}

/// Scans all configured roots into a validated v2 `Manifest` tagged with
/// `rules_version` and normalized `rules` metadata.
///
/// Any root named in `required_roots` (roots that previously held tracked files)
/// must exist on disk so an unmounted drive fails with `ScanError::MissingRoot`,
/// while newly-added roots absent on disk scan cleanly as empty.
pub fn scan_roots(
    roots: &[CompiledRoot],
    rules_version: u32,
    required_roots: &HashSet<String>,
) -> Result<Manifest, ScanError> {
    let mut files: BTreeMap<String, FileEntry> = BTreeMap::new();
    let mut rules_map: BTreeMap<String, RootRules> = BTreeMap::new();

    for root in roots {
        rules_map.insert(root.name.clone(), root.raw_rules.clone());
        match fs::symlink_metadata(&root.path) {
            Ok(meta) => {
                if meta.file_type().is_symlink() {
                    return Err(ScanError::RootIsSymlink {
                        root: root.name.clone(),
                        path: root.path.clone(),
                    });
                }
                if !meta.is_dir() {
                    return Err(ScanError::MissingRoot {
                        root: root.name.clone(),
                        path: root.path.clone(),
                    });
                }
            }
            Err(e) if e.kind() == io::ErrorKind::NotFound => {
                if !required_roots.contains(&root.name) {
                    continue;
                }
                return Err(ScanError::MissingRoot {
                    root: root.name.clone(),
                    path: root.path.clone(),
                });
            }
            Err(source) => {
                return Err(ScanError::Io {
                    path: root.path.clone(),
                    source,
                });
            }
        }

        walk_dir(root, &root.path, String::new(), &mut files)?;
    }

    let manifest = Manifest {
        version: MANIFEST_VERSION,
        rules_version,
        rules: Some(rules_map),
        files,
    };
    manifest.validate().map_err(ScanError::Validation)?;
    Ok(manifest)
}

fn walk_dir(
    root: &CompiledRoot,
    dir: &Path,
    rel_prefix: String,
    out: &mut BTreeMap<String, FileEntry>,
) -> Result<(), ScanError> {
    let mut entries: Vec<fs::DirEntry> = fs::read_dir(dir)
        .map_err(|source| ScanError::Io {
            path: dir.to_path_buf(),
            source,
        })?
        .collect::<Result<Vec<_>, _>>()
        .map_err(|source| ScanError::Io {
            path: dir.to_path_buf(),
            source,
        })?;
    entries.sort_by_key(|e| e.file_name());

    for entry in entries {
        let name_os = entry.file_name();
        let path = entry.path();
        let meta = fs::symlink_metadata(&path).map_err(|source| ScanError::Io {
            path: path.clone(),
            source,
        })?;
        // Never follow or sync symlinks (e.g. Home Manager mod symlinks).
        if meta.file_type().is_symlink() {
            continue;
        }

        let Some(name) = name_os.to_str() else {
            // Only fail on non-UTF-8 entries that would actually fall inside
            // matched include patterns rather than unrelated sibling dirs/files.
            let lossy = name_os.to_string_lossy();
            let rel_lossy = if rel_prefix.is_empty() {
                lossy.into_owned()
            } else {
                format!("{rel_prefix}/{lossy}")
            };
            let relevant = (meta.is_dir() && root.may_descend_dir(&rel_lossy))
                || (meta.is_file() && root.matches_rel(&rel_lossy));
            if relevant {
                return Err(ScanError::Validation(ValidationError::InvalidPath {
                    path: path.display().to_string(),
                    reason: "non-UTF-8 filename",
                }));
            }
            continue;
        };
        if name.starts_with(TMP_FILE_PREFIX) {
            continue;
        }

        let rel = if rel_prefix.is_empty() {
            name.to_owned()
        } else {
            format!("{rel_prefix}/{name}")
        };

        if meta.is_dir() {
            if root.may_descend_dir(&rel) {
                walk_dir(root, &path, rel, out)?;
            }
            continue;
        }
        if !meta.is_file() {
            continue;
        }
        if !root.matches_rel(&rel) {
            continue;
        }
        if !is_nfc(&rel) {
            return Err(ScanError::Validation(ValidationError::InvalidPath {
                path: format!("{}/{rel}", root.name),
                reason: "filename is not Unicode NFC normalized",
            }));
        }
        if out.len() >= MAX_MANIFEST_FILES {
            return Err(ScanError::Validation(ValidationError::TooManyFiles(
                out.len() + 1,
            )));
        }

        let (sha256, size) = hash_file(&path)?;
        let mtime_ns = meta
            .modified()
            .ok()
            .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
            .map(|d| i64::try_from(d.as_nanos()).unwrap_or(i64::MAX))
            .unwrap_or(0);

        let logical = format!("{}/{rel}", root.name);
        out.insert(
            logical,
            FileEntry {
                sha256,
                size,
                mtime_ns,
            },
        );
    }

    Ok(())
}

pub fn hash_file(path: &Path) -> Result<(String, u64), ScanError> {
    let mut file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW)
        .open(path)
        .map_err(|source| ScanError::Io {
            path: path.to_path_buf(),
            source,
        })?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 64 * 1024];
    let mut total = 0u64;
    loop {
        let n = file.read(&mut buf).map_err(|source| ScanError::Io {
            path: path.to_path_buf(),
            source,
        })?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
        total += n as u64;
    }
    Ok((hex_encode(&hasher.finalize()), total))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;

    #[test]
    fn scans_globs_skips_symlinks_and_tmp_files() {
        let dir = tempfile::tempdir().unwrap();
        let saves = dir.path().join("Saves");
        fs::create_dir_all(&saves).unwrap();
        fs::write(saves.join("Save 1.ess"), b"ess-data").unwrap();
        fs::write(saves.join("Save 1.obse"), b"obse-data").unwrap();
        fs::write(saves.join("Save 1.bak"), b"ignored").unwrap();
        fs::write(saves.join(".savesync.tmp.abc"), b"tmp").unwrap();
        symlink(saves.join("Save 1.ess"), saves.join("linked.ess")).unwrap();

        let root = CompiledRoot::compile(&RootSpec {
            name: "saves".into(),
            path: saves,
            include: vec!["**/*".into()],
            exclude: vec!["*.bak".into()],
        })
        .unwrap();

        let required: HashSet<String> = ["saves".to_owned()].into_iter().collect();
        let manifest = scan_roots(&[root], 1, &required).unwrap();
        assert_eq!(manifest.version, MANIFEST_VERSION);
        assert_eq!(manifest.rules_version, 1);
        assert!(manifest.rules.is_some());
        assert_eq!(manifest.files.len(), 2);
        assert!(manifest.files.contains_key("saves/Save 1.ess"));
        assert!(manifest.files.contains_key("saves/Save 1.obse"));
    }

    #[test]
    fn missing_root_errors_when_not_allowed() {
        let dir = tempfile::tempdir().unwrap();
        let existing = dir.path().join("existing");
        fs::create_dir_all(&existing).unwrap();
        fs::write(existing.join("slot.sav"), b"data").unwrap();

        let root_existing = CompiledRoot::compile(&RootSpec {
            name: "saves".into(),
            path: existing,
            include: vec!["**/*".into()],
            exclude: vec![],
        })
        .unwrap();
        let root_missing = CompiledRoot::compile(&RootSpec {
            name: "extra".into(),
            path: dir.path().join("nonexistent"),
            include: vec!["**/*".into()],
            exclude: vec![],
        })
        .unwrap();

        let req_extra: HashSet<String> = ["extra".to_owned()].into_iter().collect();
        assert!(matches!(
            scan_roots(std::slice::from_ref(&root_missing), 1, &req_extra),
            Err(ScanError::MissingRoot { .. })
        ));
        // Newly added root absent from required_roots scans cleanly alongside existing root.
        let req_saves: HashSet<String> = ["saves".to_owned()].into_iter().collect();
        let m = scan_roots(&[root_existing, root_missing], 2, &req_saves).unwrap();
        assert_eq!(m.files.len(), 1);
        assert!(m.files.contains_key("saves/slot.sav"));
    }

    #[test]
    fn prunes_unrelated_dirs_and_anchors_bare_includes() {
        use std::ffi::OsStr;
        use std::os::unix::ffi::OsStrExt;
        use std::os::unix::fs::PermissionsExt;

        struct ModeGuard(PathBuf);
        impl Drop for ModeGuard {
            fn drop(&mut self) {
                let _ = fs::set_permissions(&self.0, fs::Permissions::from_mode(0o755));
            }
        }

        let dir = tempfile::tempdir().unwrap();
        let data = dir.path().join("DusklightArchipelago");
        fs::create_dir_all(data.join("USA")).unwrap();
        fs::create_dir_all(data.join("randomizer/archipelago/AP_1")).unwrap();
        fs::create_dir_all(data.join("texture_replacements/deep")).unwrap();

        fs::write(data.join("achievements.json"), b"{}").unwrap();
        fs::write(data.join("USA/achievements.json"), b"nested-not-root").unwrap();
        fs::write(data.join("USA/save.dat"), b"save").unwrap();
        fs::write(data.join("randomizer/archipelago/AP_1/seed.dat"), b"seed").unwrap();
        fs::write(data.join("randomizer/ap_uuid.dat"), b"device-uuid").unwrap();
        fs::write(data.join("texture_replacements/deep/tex.dds"), b"tex").unwrap();
        // APFS and UTF-8-only filesystems reject raw non-UTF-8 filenames with EILSEQ.
        let non_utf8 = OsStr::from_bytes(b"bad-\xff-texture.dds");
        if let Err(e) = fs::write(
            data.join("texture_replacements/deep").join(non_utf8),
            b"tex",
        ) {
            assert_eq!(
                e.raw_os_error(),
                Some(libc::EILSEQ),
                "unexpected error creating non-UTF-8 test file: {e}"
            );
        }
        let tex_dir = data.join("texture_replacements");
        fs::set_permissions(&tex_dir, fs::Permissions::from_mode(0o000)).unwrap();
        let _restore_tex_dir = ModeGuard(tex_dir);

        let root = CompiledRoot::compile(&RootSpec {
            name: "data".into(),
            path: data,
            include: vec![
                "USA/**/*".into(),
                "randomizer/**/*".into(),
                "achievements.json".into(),
            ],
            exclude: vec!["*.bak".into(), "randomizer/ap_uuid.dat".into()],
        })
        .unwrap();

        assert!(!root.may_descend_dir("texture_replacements"));
        assert!(root.may_descend_dir("USA"));
        assert!(root.may_descend_dir("randomizer/archipelago/AP_1"));

        let req_data: HashSet<String> = ["data".to_owned()].into_iter().collect();
        let manifest = scan_roots(&[root], 1, &req_data).unwrap();
        assert!(manifest.files.contains_key("data/achievements.json"));
        assert!(manifest.files.contains_key("data/USA/save.dat"));
        assert!(manifest.files.contains_key("data/USA/achievements.json"));
        assert!(
            manifest
                .files
                .contains_key("data/randomizer/archipelago/AP_1/seed.dat")
        );
        assert!(!manifest.files.contains_key("data/randomizer/ap_uuid.dat"));
        assert!(
            !manifest
                .files
                .contains_key("data/texture_replacements/deep/tex.dds")
        );

        // Bare root include without `USA/**/*` must not match nested subdirs.
        let bare = CompiledRoot::compile(&RootSpec {
            name: "data".into(),
            path: dir.path().join("DusklightArchipelago"),
            include: vec!["achievements.json".into()],
            exclude: vec![],
        })
        .unwrap();
        assert!(!bare.may_descend_dir("USA"));
        let bare_m = scan_roots(&[bare], 1, &req_data).unwrap();
        assert_eq!(bare_m.files.len(), 1);
        assert!(bare_m.files.contains_key("data/achievements.json"));
    }

    #[test]
    fn classifies_oblivion_excludes_ds2_co2_and_validates_consistency() {
        let dir = tempfile::tempdir().unwrap();
        let saves = dir.path().join("OblivionSaves");
        fs::create_dir_all(saves.join("Bash/sub")).unwrap();
        fs::write(saves.join("Save 1.ess"), b"ess").unwrap();
        fs::write(saves.join("Bash/Table.dat"), b"table").unwrap();
        fs::write(saves.join("Bash/sub/nested.dat"), b"nested").unwrap();
        fs::write(saves.join("steam_autocloud.vdf"), b"vdf").unwrap();

        let ob = CompiledRoot::compile(&RootSpec {
            name: "saves".into(),
            path: saves,
            include: vec!["**/*".into()],
            exclude: vec![
                "*.bak".into(),
                "*.tmp".into(),
                "Bash/**".into(),
                "steam_autocloud.vdf".into(),
            ],
        })
        .unwrap();

        assert!(!ob.may_descend_dir("Bash"));
        assert_eq!(ob.classify_rel("Save 1.ess"), PathScope::Included);
        assert_eq!(ob.classify_rel("Bash/Table.dat"), PathScope::Excluded);
        assert_eq!(ob.classify_rel("Bash/sub/nested.dat"), PathScope::Excluded);
        assert_eq!(ob.classify_rel("steam_autocloud.vdf"), PathScope::Excluded);
        assert_eq!(ob.classify_rel(".savesync.tmp.1"), PathScope::OutOfScope);

        let ob_m = scan_roots(&[ob], 2, &HashSet::new()).unwrap();
        assert_eq!(ob_m.files.len(), 1);
        assert!(ob_m.files.contains_key("saves/Save 1.ess"));
        assert!(validate_manifest_rules_consistency(&ob_m).is_ok());

        // Injecting an excluded file into a v2 manifest fails consistency check.
        let mut tampered = ob_m;
        tampered.files.insert(
            "saves/Bash/Table.dat".into(),
            FileEntry {
                sha256: "a".repeat(64),
                size: 5,
                mtime_ns: 0,
            },
        );
        assert!(validate_manifest_rules_consistency(&tampered).is_err());

        // DS2 Seamless Co-op `.co2` matching excludes timestamped `.co2.bak` backups.
        let ds2 = CompiledRules::compile(
            "saves",
            &RootRules {
                include: vec!["*/DS2SOFS*.sl2".into(), "*/DS2SOFS*.co2".into()],
                exclude: vec![],
            },
        )
        .unwrap();
        assert_eq!(
            ds2.classify_rel("01100001056769b1/DS2SOFS0000.sl2"),
            PathScope::Included
        );
        assert_eq!(
            ds2.classify_rel("01100001056769b1/DS2SOFS0000.co2"),
            PathScope::Included
        );
        assert_eq!(
            ds2.classify_rel("01100001056769b1/231126_213012_DS2SOFS0000.co2.bak"),
            PathScope::OutOfScope
        );
        assert_eq!(
            ds2.classify_rel("GraphicsConfig_SOFS.xml"),
            PathScope::OutOfScope
        );
    }
}
