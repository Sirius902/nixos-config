use std::collections::{BTreeMap, HashSet};
use std::fmt;
use unicode_normalization::UnicodeNormalization;

use serde::{Deserialize, Serialize};

pub const MIN_MANIFEST_VERSION: u32 = 1;
pub const MANIFEST_VERSION: u32 = 2;
pub const MAX_RULES_VERSION: u32 = 1_000_000;
pub const MAX_RULE_ROOTS: usize = 32;
pub const MAX_PATTERNS_PER_ROOT: usize = 64;
pub const MAX_PATTERN_BYTES: usize = 256;
pub const MAX_MANIFEST_FILES: usize = 10_000;
pub const MAX_MESSAGE_BYTES: usize = 1024;
pub const MAX_MISSING_BLOBS_BATCH: usize = 2_000;
pub const TMP_FILE_PREFIX: &str = ".savesync.tmp.";

fn default_rules_version() -> u32 {
    1
}

#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct RootRules {
    pub include: Vec<String>,
    pub exclude: Vec<String>,
}

impl RootRules {
    pub fn normalized(&self) -> Self {
        let mut include = self.include.clone();
        include.sort();
        include.dedup();
        let mut exclude = self.exclude.clone();
        exclude.sort();
        exclude.dedup();
        Self { include, exclude }
    }
}

pub fn normalize_rules_map(rules: &BTreeMap<String, RootRules>) -> BTreeMap<String, RootRules> {
    rules
        .iter()
        .map(|(name, rr)| (name.clone(), rr.normalized()))
        .collect()
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FileEntry {
    pub sha256: String,
    pub size: u64,
    pub mtime_ns: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Manifest {
    pub version: u32,
    #[serde(default = "default_rules_version")]
    pub rules_version: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rules: Option<BTreeMap<String, RootRules>>,
    pub files: BTreeMap<String, FileEntry>,
}

impl Default for Manifest {
    fn default() -> Self {
        Self {
            version: MIN_MANIFEST_VERSION,
            rules_version: 1,
            rules: None,
            files: BTreeMap::new(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ValidationError {
    InvalidGameId(String),
    InvalidRevId(String),
    InvalidRootName(String),
    InvalidSha256(String),
    InvalidVersion(u32),
    InvalidRulesVersion(u32),
    InvalidRules(String),
    TooManyFiles(usize),
    InvalidPath { path: String, reason: &'static str },
    CaseCollision { a: String, b: String },
    FileDirCollision { prefix: String, descendant: String },
    MessageTooLong(usize),
}

impl fmt::Display for ValidationError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidGameId(id) => write!(f, "invalid game id: {id:?}"),
            Self::InvalidRevId(id) => write!(f, "invalid revision id: {id:?}"),
            Self::InvalidRootName(name) => write!(f, "invalid root name: {name:?}"),
            Self::InvalidSha256(h) => write!(f, "invalid sha256 digest: {h:?}"),
            Self::InvalidVersion(v) => write!(f, "unsupported manifest version: {v}"),
            Self::InvalidRulesVersion(v) => write!(f, "invalid rules_version: {v}"),
            Self::InvalidRules(reason) => write!(f, "invalid manifest rules: {reason}"),
            Self::TooManyFiles(n) => {
                write!(f, "manifest has {n} files (max {MAX_MANIFEST_FILES})")
            }
            Self::InvalidPath { path, reason } => write!(f, "invalid path {path:?}: {reason}"),
            Self::CaseCollision { a, b } => write!(f, "case collision between {a:?} and {b:?}"),
            Self::FileDirCollision { prefix, descendant } => {
                write!(
                    f,
                    "file/directory collision between {prefix:?} and {descendant:?}"
                )
            }
            Self::MessageTooLong(n) => {
                write!(f, "message length {n} exceeds limit {MAX_MESSAGE_BYTES}")
            }
        }
    }
}

impl std::error::Error for ValidationError {}

pub fn validate_identifier(s: &str) -> bool {
    let bytes = s.as_bytes();
    if bytes.is_empty() || bytes.len() > 64 {
        return false;
    }
    if !(bytes[0].is_ascii_lowercase() || bytes[0].is_ascii_digit()) {
        return false;
    }
    bytes
        .iter()
        .all(|&b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_' || b == b'-')
}

pub fn validate_game_id(id: &str) -> Result<(), ValidationError> {
    if validate_identifier(id) {
        Ok(())
    } else {
        Err(ValidationError::InvalidGameId(id.to_owned()))
    }
}

pub fn validate_rev_id(id: &str) -> Result<(), ValidationError> {
    let bytes = id.as_bytes();
    if !bytes.is_empty()
        && bytes.len() <= 128
        && bytes
            .iter()
            .all(|&b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    {
        Ok(())
    } else {
        Err(ValidationError::InvalidRevId(id.to_owned()))
    }
}

pub fn validate_root_name(name: &str) -> Result<(), ValidationError> {
    if validate_identifier(name) {
        Ok(())
    } else {
        Err(ValidationError::InvalidRootName(name.to_owned()))
    }
}

pub fn validate_sha256(hash: &str) -> Result<(), ValidationError> {
    if hash.len() == 64
        && hash
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    {
        Ok(())
    } else {
        Err(ValidationError::InvalidSha256(hash.to_owned()))
    }
}

pub fn validate_message(msg: Option<&str>) -> Result<(), ValidationError> {
    if let Some(m) = msg
        && m.len() > MAX_MESSAGE_BYTES
    {
        return Err(ValidationError::MessageTooLong(m.len()));
    }
    Ok(())
}

/// Validates a logical manifest path (`<root>/<relpath>`).
pub fn validate_manifest_path(path: &str) -> Result<(&str, &str), ValidationError> {
    let err = |reason: &'static str| ValidationError::InvalidPath {
        path: path.to_owned(),
        reason,
    };

    if path.is_empty() {
        return Err(err("empty path"));
    }
    if path.starts_with('/') || path.ends_with('/') {
        return Err(err("leading or trailing slash"));
    }
    if path.contains('\\') {
        return Err(err("contains backslash"));
    }
    if path
        .chars()
        .any(|c| (c as u32) <= 0x1f || (c as u32) == 0x7f)
    {
        return Err(err("contains control character"));
    }
    if !is_nfc(path) {
        return Err(err("path is not Unicode NFC normalized"));
    }

    let Some((root, rest)) = path.split_once('/') else {
        return Err(err("missing logical root prefix"));
    };
    if !validate_identifier(root) {
        return Err(err("invalid logical root name"));
    }
    if rest.is_empty() {
        return Err(err("missing relative path after root"));
    }

    for (idx, seg) in rest.split('/').enumerate() {
        if seg.is_empty() {
            return Err(err("empty path segment"));
        }
        if seg == "." || seg == ".." {
            return Err(err("dot traversal segment"));
        }
        if seg.starts_with(TMP_FILE_PREFIX) {
            return Err(err("reserved temporary file prefix"));
        }
        if idx == 0
            && seg.len() >= 2
            && seg.as_bytes()[0].is_ascii_alphabetic()
            && seg.as_bytes()[1] == b':'
        {
            return Err(err("Windows drive prefix"));
        }
    }

    Ok((root, rest))
}

pub fn is_nfc(s: &str) -> bool {
    s.nfc().eq(s.chars())
}

impl Manifest {
    pub fn validate(&self) -> Result<(), ValidationError> {
        if !(MIN_MANIFEST_VERSION..=MANIFEST_VERSION).contains(&self.version) {
            return Err(ValidationError::InvalidVersion(self.version));
        }
        if self.rules_version == 0 || self.rules_version > MAX_RULES_VERSION {
            return Err(ValidationError::InvalidRulesVersion(self.rules_version));
        }
        if self.version == 1 {
            if self.rules_version != 1 {
                return Err(ValidationError::InvalidRulesVersion(self.rules_version));
            }
            if self.rules.is_some() {
                return Err(ValidationError::InvalidRules(
                    "v1 manifest cannot carry rules metadata".to_owned(),
                ));
            }
        } else {
            let Some(ref rules) = self.rules else {
                return Err(ValidationError::InvalidRules(
                    "v2 manifest requires rules metadata".to_owned(),
                ));
            };
            if rules.is_empty() {
                return Err(ValidationError::InvalidRules(
                    "v2 manifest rules must declare at least one root".to_owned(),
                ));
            }
        }
        if let Some(ref rules) = self.rules {
            if rules.len() > MAX_RULE_ROOTS {
                return Err(ValidationError::InvalidRules(format!(
                    "manifest rules declare {} roots (max {MAX_RULE_ROOTS})",
                    rules.len()
                )));
            }
            for (root_name, root_rules) in rules {
                validate_root_name(root_name)?;
                if root_rules.include.len() > MAX_PATTERNS_PER_ROOT {
                    return Err(ValidationError::InvalidRules(format!(
                        "root '{root_name}' has {} include patterns (max {MAX_PATTERNS_PER_ROOT})",
                        root_rules.include.len()
                    )));
                }
                if root_rules.exclude.len() > MAX_PATTERNS_PER_ROOT {
                    return Err(ValidationError::InvalidRules(format!(
                        "root '{root_name}' has {} exclude patterns (max {MAX_PATTERNS_PER_ROOT})",
                        root_rules.exclude.len()
                    )));
                }
                for pat in root_rules.include.iter().chain(root_rules.exclude.iter()) {
                    if pat.is_empty() {
                        return Err(ValidationError::InvalidRules(format!(
                            "root '{root_name}' contains empty glob pattern"
                        )));
                    }
                    if pat.len() > MAX_PATTERN_BYTES {
                        return Err(ValidationError::InvalidRules(format!(
                            "root '{root_name}' glob pattern exceeds {MAX_PATTERN_BYTES} bytes"
                        )));
                    }
                    if pat
                        .chars()
                        .any(|c| (c as u32) <= 0x1f || (c as u32) == 0x7f)
                    {
                        return Err(ValidationError::InvalidRules(format!(
                            "root '{root_name}' glob pattern contains control character"
                        )));
                    }
                }
            }
        }
        if self.files.len() > MAX_MANIFEST_FILES {
            return Err(ValidationError::TooManyFiles(self.files.len()));
        }

        let mut folded: BTreeMap<String, &str> = BTreeMap::new();
        let mut dir_prefixes: HashSet<String> = HashSet::new();

        for (path, entry) in &self.files {
            let (root_name, _) = validate_manifest_path(path)?;
            if let Some(ref rules) = self.rules
                && !rules.contains_key(root_name)
            {
                return Err(ValidationError::InvalidRules(format!(
                    "manifest path {path:?} references undeclared root '{root_name}'"
                )));
            }
            validate_sha256(&entry.sha256)?;

            let lower = path.to_lowercase();
            if let Some(&existing) = folded.get(&lower) {
                return Err(ValidationError::CaseCollision {
                    a: existing.to_owned(),
                    b: path.clone(),
                });
            }
            folded.insert(lower, path.as_str());

            let mut search = path.as_str();
            while let Some((parent, _)) = search.rsplit_once('/') {
                dir_prefixes.insert(parent.to_lowercase());
                search = parent;
            }
        }

        for path in self.files.keys() {
            let lower = path.to_lowercase();
            if dir_prefixes.contains(&lower) {
                let descendant = self
                    .files
                    .keys()
                    .find(|p| p.to_lowercase().starts_with(&format!("{lower}/")))
                    .cloned()
                    .unwrap_or_default();
                return Err(ValidationError::FileDirCollision {
                    prefix: path.clone(),
                    descendant,
                });
            }
        }

        Ok(())
    }

    /// Strict content equality comparing only `(path, sha256)`, ignoring `mtime_ns`.
    pub fn content_eq(&self, other: &Self) -> bool {
        if self.files.len() != other.files.len() {
            return false;
        }
        self.files
            .iter()
            .zip(other.files.iter())
            .all(|((ka, va), (kb, vb))| ka == kb && va.sha256 == vb.sha256 && va.size == vb.size)
    }

    /// Compares `rules_version` and normalized `rules` metadata.
    pub fn rules_eq(&self, other: &Self) -> bool {
        self.rules_version == other.rules_version
            && match (&self.rules, &other.rules) {
                (Some(a), Some(b)) => normalize_rules_map(a) == normalize_rules_map(b),
                (None, None) => true,
                _ => false,
            }
    }

    /// Returns a clone with normalized `rules` for canonical persistence.
    pub fn with_normalized_rules(&self) -> Self {
        Self {
            version: self.version,
            rules_version: self.rules_version,
            rules: self.rules.as_ref().map(normalize_rules_map),
            files: self.files.clone(),
        }
    }

    pub fn total_bytes(&self) -> u64 {
        self.files
            .values()
            .fold(0u64, |acc, e| acc.saturating_add(e.size))
    }

    pub fn unique_hashes(&self) -> Vec<String> {
        let mut seen = HashSet::with_capacity(self.files.len());
        let mut out = Vec::with_capacity(self.files.len());
        for entry in self.files.values() {
            if seen.insert(entry.sha256.as_str()) {
                out.push(entry.sha256.clone());
            }
        }
        out
    }

    pub fn newest_file(&self) -> Option<(&str, &FileEntry)> {
        self.files
            .iter()
            .max_by_key(|(_, e)| e.mtime_ns)
            .map(|(k, v)| (k.as_str(), v))
    }
}

#[derive(Debug, Clone, Default)]
pub struct ManifestDiff {
    pub added: Vec<String>,
    pub modified: Vec<String>,
    pub deleted: Vec<String>,
}

impl ManifestDiff {
    pub fn compute(old: &Manifest, new: &Manifest) -> Self {
        let mut diff = Self::default();
        for (path, new_entry) in &new.files {
            match old.files.get(path) {
                None => diff.added.push(path.clone()),
                Some(old_entry)
                    if old_entry.sha256 != new_entry.sha256 || old_entry.size != new_entry.size =>
                {
                    diff.modified.push(path.clone());
                }
                Some(_) => {}
            }
        }
        for path in old.files.keys() {
            if !new.files.contains_key(path) {
                diff.deleted.push(path.clone());
            }
        }
        diff
    }

    pub fn is_empty(&self) -> bool {
        self.added.is_empty() && self.modified.is_empty() && self.deleted.is_empty()
    }

    pub fn changed_count(&self) -> usize {
        self.added.len() + self.modified.len() + self.deleted.len()
    }

    pub fn format_summary(&self, max_examples: usize) -> String {
        let mut parts = Vec::new();
        if !self.added.is_empty() {
            parts.push(format!("+{} added", self.added.len()));
        }
        if !self.modified.is_empty() {
            parts.push(format!("~{} modified", self.modified.len()));
        }
        if !self.deleted.is_empty() {
            parts.push(format!("-{} deleted", self.deleted.len()));
        }
        if parts.is_empty() {
            return "no changes".to_owned();
        }
        let mut examples: Vec<String> = Vec::new();
        for p in self
            .modified
            .iter()
            .chain(self.added.iter())
            .chain(self.deleted.iter())
            .take(max_examples)
        {
            let name = p.rsplit('/').next().unwrap_or(p);
            examples.push(sanitize_display(name));
        }
        if examples.is_empty() {
            parts.join(", ")
        } else {
            format!("{} ({})", parts.join(", "), examples.join(", "))
        }
    }
}

/// Strips ANSI escape sequences, control characters, and Unicode BiDi controls
/// from untrusted strings before rendering in TTY, Zenity, or AppleScript UIs.
pub fn sanitize_display(input: &str) -> String {
    sanitize_impl(input, false)
}

/// Same as `sanitize_display`, but preserves ASCII newlines (`\n`) for
/// multi-line dialog bodies.
pub fn sanitize_multiline(input: &str) -> String {
    sanitize_impl(input, true)
}

fn sanitize_impl(input: &str, allow_newlines: bool) -> String {
    let mut out = String::with_capacity(input.len());
    let mut chars = input.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '\x1b' {
            match chars.peek().copied() {
                Some('[') => {
                    chars.next();
                    for next in chars.by_ref() {
                        if ('@'..='~').contains(&next) {
                            break;
                        }
                    }
                }
                Some(']') => {
                    chars.next();
                    while let Some(next) = chars.next() {
                        if next == '\x07' {
                            break;
                        }
                        if next == '\x1b' && chars.peek() == Some(&'\\') {
                            chars.next();
                            break;
                        }
                    }
                }
                Some(_) => {
                    chars.next();
                }
                None => {}
            }
            continue;
        }
        let code = c as u32;
        if allow_newlines && c == '\n' {
            out.push('\n');
            continue;
        }
        if code <= 0x1f
            || (0x7f..=0x9f).contains(&code)
            || matches!(
                code,
                0x061c | 0x200e | 0x200f | 0x2028 | 0x2029 | 0x202a..=0x202e | 0x2066..=0x2069
            )
        {
            if c == '\t' {
                out.push(' ');
            }
            continue;
        }
        out.push(c);
    }
    out
}

pub fn sha256_hex(bytes: &[u8]) -> String {
    use sha2::{Digest, Sha256};
    let digest = Sha256::digest(bytes);
    hex_encode(&digest)
}

pub fn hex_encode(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0x0f) as usize] as char);
    }
    out
}

pub fn decode_sha256_hex(hex: &str) -> Option<[u8; 32]> {
    if hex.len() != 64 {
        return None;
    }
    let bytes = hex.as_bytes();
    let mut out = [0u8; 32];
    for i in 0..32 {
        let hi = hex_nibble(bytes[i * 2])?;
        let lo = hex_nibble(bytes[i * 2 + 1])?;
        out[i] = (hi << 4) | lo;
    }
    Some(out)
}

fn hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn entry(hash_char: char, size: u64, mtime_ns: i64) -> FileEntry {
        FileEntry {
            sha256: std::iter::repeat_n(hash_char, 64).collect(),
            size,
            mtime_ns,
        }
    }

    #[test]
    fn validates_paths_and_collisions() {
        assert!(validate_manifest_path("saves/Save 1.ess").is_ok());
        assert!(validate_manifest_path("/saves/a").is_err());
        assert!(validate_manifest_path("saves/../evil").is_err());
        assert!(validate_manifest_path("saves/./a").is_err());
        assert!(validate_manifest_path("saves/C:/evil").is_err());
        assert!(validate_manifest_path("saves/a\\b").is_err());
        assert!(validate_manifest_path("saves/.savesync.tmp.123").is_err());
        assert!(validate_manifest_path("saves/bad\x01name").is_err());
        // NFD "e\u{0301}" should be rejected.
        assert!(validate_manifest_path("saves/cafe\u{0301}.sav").is_err());
        // NFC "\u{00e9}" should be accepted.
        assert!(validate_manifest_path("saves/caf\u{00e9}.sav").is_ok());

        let mut m = Manifest::default();
        m.files.insert("saves/Foo.sav".into(), entry('a', 10, 1));
        m.files.insert("saves/foo.sav".into(), entry('b', 10, 2));
        assert!(matches!(
            m.validate(),
            Err(ValidationError::CaseCollision { .. })
        ));

        let mut m2 = Manifest::default();
        m2.files.insert("saves/dir".into(), entry('a', 10, 1));
        m2.files.insert("saves/dir/file".into(), entry('b', 10, 2));
        assert!(matches!(
            m2.validate(),
            Err(ValidationError::FileDirCollision { .. })
        ));
    }

    #[test]
    fn content_eq_ignores_mtime() {
        let mut a = Manifest::default();
        a.files.insert("saves/a.ess".into(), entry('a', 100, 1000));
        let mut b = Manifest::default();
        b.files.insert("saves/a.ess".into(), entry('a', 100, 9999));
        assert!(a.content_eq(&b));
    }

    #[test]
    fn sanitizes_ansi_and_bidi() {
        let dirty = "\x1b[31mRed\x1b[0m \u{202e}evil\x07\x1b]0;title\x07\u{2028}\u{2029}ok";
        assert_eq!(sanitize_display(dirty), "Red evilok");
        assert_eq!(
            sanitize_multiline("line1\n\x1b[31mline2\x07\nline3"),
            "line1\nline2\nline3"
        );
        assert_eq!(sanitize_display("line1\nline2"), "line1line2");
    }

    #[test]
    fn validates_rev_id_and_saturates_total_bytes() {
        assert!(validate_rev_id("01900000-0000-7000-8000-000000000001").is_ok());
        assert!(validate_rev_id("").is_err());
        assert!(validate_rev_id("../other").is_err());
        assert!(validate_rev_id("a/b").is_err());
        assert!(validate_rev_id("rev?x=1").is_err());
        assert!(validate_rev_id("rev#frag").is_err());

        let mut m = Manifest::default();
        m.files
            .insert("saves/a".into(), entry('a', u64::MAX - 5, 1));
        m.files.insert("saves/b".into(), entry('b', 100, 2));
        assert_eq!(m.total_bytes(), u64::MAX);
    }

    #[test]
    fn validates_v1_legacy_and_v2_rules_metadata() {
        let legacy = Manifest::default();
        assert_eq!(legacy.version, 1);
        assert_eq!(legacy.rules_version, 1);
        assert!(legacy.rules.is_none());
        assert!(legacy.validate().is_ok());

        // v1 cannot carry rules_version != 1 or rules metadata.
        let mut bad_v1 = legacy.clone();
        bad_v1.rules_version = 2;
        assert!(matches!(
            bad_v1.validate(),
            Err(ValidationError::InvalidRulesVersion(2))
        ));

        // v2 requires non-empty rules metadata and respects bounds.
        let mut v2 = Manifest {
            version: MANIFEST_VERSION,
            rules_version: 2,
            rules: None,
            files: BTreeMap::new(),
        };
        assert!(matches!(
            v2.validate(),
            Err(ValidationError::InvalidRules(_))
        ));

        let mut rules_a = BTreeMap::new();
        rules_a.insert(
            "saves".into(),
            RootRules {
                include: vec!["**/*".into()],
                exclude: vec!["*.tmp".into(), "*.bak".into(), "*.bak".into()],
            },
        );
        v2.rules = Some(rules_a);
        assert!(v2.validate().is_ok());

        // rules_eq normalizes ordering and duplicates.
        let mut rules_b = BTreeMap::new();
        rules_b.insert(
            "saves".into(),
            RootRules {
                include: vec!["**/*".into()],
                exclude: vec!["*.bak".into(), "*.tmp".into()],
            },
        );
        let v2_b = Manifest {
            version: MANIFEST_VERSION,
            rules_version: 2,
            rules: Some(rules_b),
            files: BTreeMap::new(),
        };
        assert!(v2.rules_eq(&v2_b));

        // Overflowing rules_version or control-char patterns are rejected.
        let mut bad_rv = v2_b.clone();
        bad_rv.rules_version = MAX_RULES_VERSION + 1;
        assert!(matches!(
            bad_rv.validate(),
            Err(ValidationError::InvalidRulesVersion(_))
        ));

        let mut bad_pat = v2_b;
        bad_pat
            .rules
            .as_mut()
            .unwrap()
            .get_mut("saves")
            .unwrap()
            .exclude
            .push("bad\x01glob".into());
        assert!(matches!(
            bad_pat.validate(),
            Err(ValidationError::InvalidRules(_))
        ));
    }
}
