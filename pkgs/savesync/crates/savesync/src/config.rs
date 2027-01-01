use std::collections::BTreeMap;
use std::env;
use std::fs;
use std::os::unix::fs::{DirBuilderExt, MetadataExt};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::Duration;

use savesync_core::manifest::{MAX_RULES_VERSION, RootRules, validate_game_id, validate_root_name};
use savesync_core::scan::{CompiledRoot, RootSpec};
use savesync_core::unix_http::unix_http_get;
use serde::Deserialize;

use crate::steam::resolve_steam_compatdata;

#[derive(Debug, Clone, Deserialize)]
pub struct ClientConfig {
    #[serde(default)]
    pub server_url: Option<String>,
    #[serde(default = "default_server_host")]
    pub server_host: String,
    #[serde(default = "default_server_port")]
    pub server_port: u16,
    #[serde(default = "default_true")]
    pub tailscale_fqdn: bool,
    #[serde(default)]
    pub tailscale_socket: Option<PathBuf>,
    #[serde(default)]
    pub proxy: Option<String>,
    #[serde(default)]
    pub token_file: Option<PathBuf>,
    #[serde(default)]
    pub allow_insecure_http: bool,
    #[serde(default = "default_ui")]
    pub ui: String,
    #[serde(default = "default_max_backups")]
    pub max_backups: usize,
    #[serde(default)]
    pub games: BTreeMap<String, GameConfig>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct GameConfig {
    #[serde(default = "default_rules_version")]
    pub rules_version: u32,
    pub roots: BTreeMap<String, RootEntry>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct RootEntry {
    #[serde(default)]
    pub path: Option<String>,
    #[serde(default)]
    pub steam_app_id: Option<u32>,
    #[serde(default)]
    pub subpath: Option<String>,
    #[serde(default = "default_include")]
    pub include: Vec<String>,
    #[serde(default)]
    pub exclude: Vec<String>,
}

fn default_server_host() -> String {
    "hee-ho".to_owned()
}
fn default_server_port() -> u16 {
    8420
}
fn default_true() -> bool {
    true
}
fn default_ui() -> String {
    "auto".to_owned()
}
fn default_max_backups() -> usize {
    10
}
fn default_include() -> Vec<String> {
    vec!["**/*".to_owned()]
}
fn default_rules_version() -> u32 {
    1
}

pub fn home_dir() -> Result<PathBuf, String> {
    env::var_os("HOME")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .ok_or_else(|| "HOME environment variable is not set".to_owned())
}

/// Explicit XDG config path on both Linux and macOS (never `dirs::config_dir`,
/// which diverges from Home Manager's `~/.config` on Darwin Finder launches).
pub fn default_config_path() -> Result<PathBuf, String> {
    if let Some(p) = env::var_os("SAVESYNC_CONFIG").filter(|v| !v.is_empty()) {
        return Ok(PathBuf::from(p));
    }
    let base = env::var_os("XDG_CONFIG_HOME")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .unwrap_or(home_dir()?.join(".config"));
    Ok(base.join("savesync").join("config.toml"))
}

pub fn default_state_dir() -> Result<PathBuf, String> {
    if let Some(p) = env::var_os("SAVESYNC_STATE_DIR").filter(|v| !v.is_empty()) {
        return Ok(PathBuf::from(p));
    }
    let base = env::var_os("XDG_STATE_HOME")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .unwrap_or(home_dir()?.join(".local").join("state"));
    Ok(base.join("savesync"))
}

pub fn ensure_private_dir(path: &Path) -> Result<(), String> {
    if path.exists() {
        return Ok(());
    }
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(path)
        .map_err(|e| format!("failed to create directory {}: {e}", path.display()))
}

impl ClientConfig {
    pub fn load(override_path: Option<&Path>) -> Result<Self, String> {
        let path = match override_path {
            Some(p) => p.to_path_buf(),
            None => default_config_path()?,
        };
        let raw = fs::read_to_string(&path)
            .map_err(|e| format!("failed to read config {}: {e}", path.display()))?;
        let mut cfg: Self = toml::from_str(&raw)
            .map_err(|e| format!("failed to parse config {}: {e}", path.display()))?;

        if let Ok(url) = env::var("SAVESYNC_SERVER_URL")
            && !url.trim().is_empty()
        {
            cfg.server_url = Some(url.trim().to_owned());
        }
        if let Ok(proxy) = env::var("SAVESYNC_PROXY")
            && !proxy.trim().is_empty()
        {
            cfg.proxy = Some(proxy.trim().to_owned());
        }
        if let Ok(ui) = env::var("SAVESYNC_UI")
            && !ui.trim().is_empty()
        {
            cfg.ui = ui.trim().to_owned();
        }

        for (game_id, game) in &cfg.games {
            validate_game_id(game_id).map_err(|e| e.to_string())?;
            if game.rules_version == 0 || game.rules_version > MAX_RULES_VERSION {
                return Err(format!(
                    "game '{game_id}' has invalid rules_version {} (expected 1..={MAX_RULES_VERSION})",
                    game.rules_version
                ));
            }
            if game.roots.is_empty() {
                return Err(format!("game '{game_id}' must declare at least one root"));
            }
            for root_name in game.roots.keys() {
                validate_root_name(root_name).map_err(|e| e.to_string())?;
            }
        }
        Ok(cfg)
    }

    pub fn resolve_server_url(&self) -> Result<String, String> {
        if let Some(ref explicit) = self.server_url {
            return Ok(explicit.trim_end_matches('/').to_owned());
        }
        let host = if self.tailscale_fqdn && !self.server_host.contains('.') {
            let suffix = resolve_tailscale_magic_dns_suffix(self.tailscale_socket.as_deref())?;
            format!("{}.{suffix}", self.server_host)
        } else {
            self.server_host.clone()
        };
        Ok(format!("http://{host}:{}", self.server_port))
    }

    pub fn read_token(&self) -> Result<Option<String>, String> {
        let Some(ref raw_path) = self.token_file else {
            return Ok(None);
        };
        let expanded = expand_path(&raw_path.to_string_lossy())?;
        let meta = fs::symlink_metadata(&expanded)
            .map_err(|e| format!("failed to stat token_file {}: {e}", expanded.display()))?;
        if meta.file_type().is_symlink() || !meta.is_file() {
            return Err(format!(
                "token_file {} must be a regular file",
                expanded.display()
            ));
        }
        if (meta.mode() & 0o077) != 0 {
            return Err(format!(
                "token_file {} has overly permissive mode {:04o}; expected 0600 or stricter",
                expanded.display(),
                meta.mode() & 0o7777
            ));
        }
        let token = fs::read_to_string(&expanded)
            .map_err(|e| format!("failed to read token_file {}: {e}", expanded.display()))?;
        let trimmed = token.trim().to_owned();
        if trimmed.is_empty() {
            return Err(format!("token_file {} is empty", expanded.display()));
        }
        Ok(Some(trimmed))
    }

    pub fn compile_game_rules(
        &self,
        game_id: &str,
    ) -> Result<(u32, BTreeMap<String, RootRules>), String> {
        let game = self
            .games
            .get(game_id)
            .ok_or_else(|| format!("unknown game '{game_id}' in config"))?;
        let rules = game
            .roots
            .iter()
            .map(|(name, entry)| {
                (
                    name.clone(),
                    RootRules {
                        include: entry.include.clone(),
                        exclude: entry.exclude.clone(),
                    }
                    .normalized(),
                )
            })
            .collect();
        Ok((game.rules_version, rules))
    }

    pub fn compile_game_roots(&self, game_id: &str) -> Result<Vec<CompiledRoot>, String> {
        let game = self
            .games
            .get(game_id)
            .ok_or_else(|| format!("unknown game '{game_id}' in config"))?;
        let mut roots = Vec::with_capacity(game.roots.len());
        for (name, entry) in &game.roots {
            let path = resolve_root_path(entry)?;
            let spec = RootSpec {
                name: name.clone(),
                path,
                include: entry.include.clone(),
                exclude: entry.exclude.clone(),
            };
            roots.push(CompiledRoot::compile(&spec).map_err(|e| e.to_string())?);
        }
        Ok(roots)
    }
}

fn resolve_root_path(entry: &RootEntry) -> Result<PathBuf, String> {
    if let Some(app_id) = entry.steam_app_id {
        let base = resolve_steam_compatdata(app_id)?;
        return Ok(match entry.subpath.as_deref() {
            Some(sub) if !sub.is_empty() => base.join(sub),
            _ => base,
        });
    }
    let raw = entry
        .path
        .as_deref()
        .ok_or_else(|| "root entry requires either 'path' or 'steam_app_id'".to_owned())?;
    let mut path = expand_path(raw)?;
    if let Some(sub) = entry.subpath.as_deref()
        && !sub.is_empty()
    {
        path = path.join(sub);
    }
    Ok(path)
}

pub fn expand_path(raw: &str) -> Result<PathBuf, String> {
    let home = home_dir()?;
    let xdg_data = env::var_os("XDG_DATA_HOME")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| home.join(".local/share"));
    let xdg_config = env::var_os("XDG_CONFIG_HOME")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| home.join(".config"));

    let mut s = raw.to_owned();
    if let Some(rest) = s.strip_prefix("~/") {
        s = format!("{}/{rest}", home.display());
    } else if s == "~" {
        s = home.display().to_string();
    }
    s = s
        .replace("${HOME}", &home.to_string_lossy())
        .replace("${XDG_DATA_HOME}", &xdg_data.to_string_lossy())
        .replace("${XDG_CONFIG_HOME}", &xdg_config.to_string_lossy());
    Ok(PathBuf::from(s))
}

#[derive(Deserialize)]
struct TsStatusSnippet {
    #[serde(rename = "BackendState", default)]
    backend_state: String,
    #[serde(rename = "MagicDNSSuffix", default)]
    magic_dns_suffix: String,
    #[serde(rename = "CurrentTailnet", default)]
    current_tailnet: Option<TsTailnetSnippet>,
    #[serde(rename = "Self", default)]
    self_node: Option<TsSelfSnippet>,
}

#[derive(Deserialize)]
struct TsTailnetSnippet {
    #[serde(rename = "MagicDNSSuffix", default)]
    magic_dns_suffix: String,
}

#[derive(Deserialize)]
struct TsSelfSnippet {
    #[serde(rename = "DNSName", default)]
    dns_name: String,
}

fn extract_suffix(raw: &[u8]) -> Result<String, String> {
    let st: TsStatusSnippet =
        serde_json::from_slice(raw).map_err(|e| format!("invalid tailscale status JSON: {e}"))?;
    if st.backend_state != "Running" {
        return Err(format!(
            "tailscale is not running (state: {})",
            st.backend_state
        ));
    }
    let suffix = st
        .current_tailnet
        .as_ref()
        .map(|t| t.magic_dns_suffix.as_str())
        .filter(|s| !s.trim().is_empty())
        .or_else(|| {
            (!st.magic_dns_suffix.trim().is_empty()).then_some(st.magic_dns_suffix.as_str())
        })
        .or_else(|| {
            st.self_node.as_ref().and_then(|s| {
                s.dns_name
                    .trim_end_matches('.')
                    .split_once('.')
                    .map(|(_, rest)| rest)
            })
        })
        .map(|s| s.trim().trim_matches('.').to_ascii_lowercase())
        .filter(|s| !s.is_empty())
        .ok_or_else(|| "tailscale MagicDNSSuffix is empty".to_owned())?;
    Ok(suffix)
}

pub fn resolve_tailscale_magic_dns_suffix(
    configured_socket: Option<&Path>,
) -> Result<String, String> {
    let mut candidates: Vec<PathBuf> = Vec::new();
    if let Some(p) = configured_socket {
        candidates.push(p.to_path_buf());
    }
    if let Some(runtime_dir) = env::var_os("XDG_RUNTIME_DIR").filter(|v| !v.is_empty()) {
        candidates.push(PathBuf::from(runtime_dir).join("tailscale/tailscaled.sock"));
    }
    candidates.push(PathBuf::from("/run/tailscale/tailscaled.sock"));

    let mut last_err = None;
    for sock in candidates {
        if sock.exists() {
            match unix_http_get(
                &sock,
                "local-tailscaled.sock",
                "/localapi/v0/status",
                Duration::from_secs(2),
            ) {
                Ok(resp) if resp.status == 200 => return extract_suffix(&resp.body),
                Ok(resp) => {
                    last_err = Some(format!("{} returned HTTP {}", sock.display(), resp.status));
                }
                Err(e) => {
                    last_err = Some(format!("{}: {e}", sock.display()));
                }
            }
        }
    }

    // Fallback for macOS GUI/App Store Tailscale where LocalAPI runs over XPC
    // and Finder/Spotlight launches apps with a minimal PATH.
    const CLI_CANDIDATES: &[&str] = &[
        "tailscale",
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
        "/run/current-system/sw/bin/tailscale",
        "/opt/homebrew/bin/tailscale",
        "/usr/local/bin/tailscale",
    ];
    let mut cli_err = String::from("tailscale binary not found");
    for &bin in CLI_CANDIDATES {
        let p = Path::new(bin);
        if p.is_absolute() && !p.is_file() {
            continue;
        }
        match Command::new(bin).args(["status", "--json"]).output() {
            Ok(out) if out.status.success() => return extract_suffix(&out.stdout),
            Ok(out) => {
                cli_err = format!("{bin} status exited {}", out.status);
            }
            Err(e) => {
                cli_err = format!("{bin}: {e}");
            }
        }
    }

    Err(format!(
        "unable to determine Tailscale MagicDNSSuffix ({}; {cli_err})",
        last_err.unwrap_or_else(|| "no local socket".into())
    ))
}
