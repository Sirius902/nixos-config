use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

use savesync_core::manifest::decode_sha256_hex;
use serde::Deserialize;

#[derive(Debug, Clone, Deserialize)]
pub struct ServerConfig {
    pub data_dir: PathBuf,
    #[serde(default = "default_listen_addr")]
    pub listen_addr: String,
    #[serde(default = "default_port")]
    pub port: u16,
    #[serde(default)]
    pub allowed_host_labels: Vec<String>,
    #[serde(default)]
    pub allowed_hosts: Vec<String>,
    #[serde(default = "default_max_blob_bytes")]
    pub max_blob_bytes: u64,
    #[serde(default = "default_min_free_bytes")]
    pub min_free_bytes: u64,
    #[serde(default = "default_max_concurrent_requests")]
    pub max_concurrent_requests: usize,
    #[serde(default = "default_max_concurrent_uploads")]
    pub max_concurrent_uploads: usize,
    #[serde(default = "default_max_games")]
    pub max_games: usize,
    #[serde(default = "default_max_conflicts_per_game_device")]
    pub max_conflicts_per_game_device: usize,
    #[serde(default = "default_lease_ttl_secs")]
    pub lease_ttl_secs: i64,
    #[serde(default = "default_log_level")]
    pub log_level: String,
    #[serde(default)]
    pub auth: AuthConfig,
    #[serde(default)]
    pub retention: RetentionConfig,
}

#[derive(Debug, Clone, Default, Deserialize)]
pub struct AuthConfig {
    #[serde(default)]
    pub tailscale: TailscaleAuthConfig,
    #[serde(default)]
    pub tokens_file: Option<PathBuf>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct TailscaleAuthConfig {
    #[serde(default)]
    pub enable: bool,
    #[serde(default = "default_tailscale_socket")]
    pub socket_path: PathBuf,
    #[serde(default)]
    pub allowed_users: Vec<String>,
    #[serde(default)]
    pub allowed_nodes: Vec<String>,
    #[serde(default)]
    pub allow_all_user_nodes: bool,
    #[serde(default)]
    pub allow_tagged: bool,
}

impl Default for TailscaleAuthConfig {
    fn default() -> Self {
        Self {
            enable: false,
            socket_path: default_tailscale_socket(),
            allowed_users: Vec::new(),
            allowed_nodes: Vec::new(),
            allow_all_user_nodes: false,
            allow_tagged: false,
        }
    }
}

#[derive(Debug, Clone, Deserialize)]
pub struct RetentionConfig {
    #[serde(default = "default_keep_revisions")]
    pub keep_revisions: usize,
    #[serde(default = "default_keep_days")]
    pub keep_days: i64,
    #[serde(default = "default_keep_conflict_days")]
    pub keep_conflict_days: i64,
    #[serde(default = "default_blob_grace_secs")]
    pub blob_grace_secs: i64,
}

impl Default for RetentionConfig {
    fn default() -> Self {
        Self {
            keep_revisions: default_keep_revisions(),
            keep_days: default_keep_days(),
            keep_conflict_days: default_keep_conflict_days(),
            blob_grace_secs: default_blob_grace_secs(),
        }
    }
}

fn default_listen_addr() -> String {
    "[::]:8420".to_owned()
}
fn default_port() -> u16 {
    8420
}
fn default_max_blob_bytes() -> u64 {
    512 * 1024 * 1024
}
fn default_min_free_bytes() -> u64 {
    1024 * 1024 * 1024
}
fn default_max_concurrent_requests() -> usize {
    64
}
fn default_max_concurrent_uploads() -> usize {
    4
}
fn default_max_games() -> usize {
    256
}
fn default_max_conflicts_per_game_device() -> usize {
    50
}
fn default_lease_ttl_secs() -> i64 {
    300
}
fn default_log_level() -> String {
    "info".to_owned()
}
fn default_tailscale_socket() -> PathBuf {
    PathBuf::from("/run/tailscale/tailscaled.sock")
}
fn default_keep_revisions() -> usize {
    50
}
fn default_keep_days() -> i64 {
    30
}
fn default_keep_conflict_days() -> i64 {
    90
}
fn default_blob_grace_secs() -> i64 {
    3600
}

impl ServerConfig {
    pub fn load(path: &Path) -> Result<Self, String> {
        let raw = fs::read_to_string(path)
            .map_err(|e| format!("failed to read config {}: {e}", path.display()))?;
        let cfg: Self = toml::from_str(&raw)
            .map_err(|e| format!("failed to parse config {}: {e}", path.display()))?;
        Ok(cfg)
    }

    pub fn validate_for_serve(&self) -> Result<(), String> {
        if self.allowed_hosts.is_empty() && self.allowed_host_labels.is_empty() {
            return Err(
                "at least one of allowed_hosts or allowed_host_labels must be non-empty".to_owned(),
            );
        }
        if !self.auth.tailscale.enable && self.auth.tokens_file.is_none() {
            return Err(
                "at least one authentication method (auth.tailscale.enable or auth.tokens_file) must be configured"
                    .to_owned(),
            );
        }
        if self.auth.tailscale.enable {
            if self.auth.tailscale.allowed_users.is_empty() {
                return Err("auth.tailscale.allowed_users must not be empty".to_owned());
            }
            if self.auth.tailscale.allowed_nodes.is_empty()
                && !self.auth.tailscale.allow_all_user_nodes
            {
                return Err(
                    "auth.tailscale.allowed_nodes must not be empty unless allow_all_user_nodes = true"
                        .to_owned(),
                );
            }
        }
        Ok(())
    }
}

/// Loads device -> sha256(token) mappings from JSON or TOML, failing closed on
/// malformed digests. Only invoked in `serve` so `gc`/`backup-db` never touch
/// secret credentials.
pub fn load_tokens_file(path: &Path) -> Result<Vec<(String, [u8; 32])>, String> {
    let raw = fs::read_to_string(path)
        .map_err(|e| format!("failed to read tokens_file {}: {e}", path.display()))?;
    let parsed: BTreeMap<String, String> = if raw.trim_start().starts_with('{') {
        serde_json::from_str(&raw)
            .map_err(|e| format!("invalid JSON tokens_file {}: {e}", path.display()))?
    } else {
        toml::from_str(&raw)
            .map_err(|e| format!("invalid TOML tokens_file {}: {e}", path.display()))?
    };

    let mut out = Vec::with_capacity(parsed.len());
    for (device, hex_digest) in parsed {
        if device.is_empty() || device.len() > 128 {
            return Err(format!("invalid device name in tokens_file: {device:?}"));
        }
        let digest = decode_sha256_hex(hex_digest.trim()).ok_or_else(|| {
            format!("invalid sha256 hex digest for device {device:?} in tokens_file")
        })?;
        out.push((device, digest));
    }
    Ok(out)
}
