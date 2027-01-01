use std::net::{IpAddr, SocketAddr};
use std::sync::Mutex;
use std::time::{Duration, Instant};

use axum::http::{HeaderMap, StatusCode};
use savesync_core::api::CLIENT_HEADER_NAME;
use savesync_core::api::CLIENT_HEADER_VALUE;
use savesync_core::unix_http::unix_http_get;
use serde::Deserialize;
use sha2::{Digest, Sha256};
use subtle::ConstantTimeEq;

use crate::config::{ServerConfig, TailscaleAuthConfig};

const TAILSCALE_LOCAL_HOST: &str = "local-tailscaled.sock";
const STATUS_CACHE_TTL: Duration = Duration::from_secs(60);

#[derive(Debug, Clone)]
pub struct AuthDevice {
    pub device: String,
}

#[derive(Debug, Clone, Deserialize)]
pub struct TailscaleStatus {
    #[serde(rename = "BackendState", default)]
    pub backend_state: String,
    #[serde(rename = "MagicDNSSuffix", default)]
    pub magic_dns_suffix: String,
    #[serde(rename = "CurrentTailnet", default)]
    pub current_tailnet: Option<CurrentTailnet>,
    #[serde(rename = "TailscaleIPs", default)]
    pub tailscale_ips: Vec<String>,
    #[serde(rename = "Self")]
    pub self_node: TailscaleSelf,
}

#[derive(Debug, Clone, Deserialize)]
pub struct CurrentTailnet {
    #[serde(rename = "MagicDNSSuffix", default)]
    pub magic_dns_suffix: String,
}

#[derive(Debug, Clone, Deserialize)]
pub struct TailscaleSelf {
    #[serde(rename = "ID", default)]
    pub id: String,
    #[serde(rename = "NodeID", default)]
    pub node_id: Option<i64>,
    #[serde(rename = "DNSName", default)]
    pub dns_name: String,
}

#[derive(Debug, Clone, Deserialize)]
pub struct WhoisResponse {
    #[serde(rename = "Node")]
    pub node: WhoisNode,
    #[serde(rename = "UserProfile")]
    pub user_profile: WhoisUserProfile,
}

#[derive(Debug, Clone, Deserialize)]
pub struct WhoisNode {
    #[serde(rename = "ID")]
    pub id: i64,
    #[serde(rename = "StableID", default)]
    pub stable_id: String,
    #[serde(rename = "Name", default)]
    pub name: String,
    #[serde(rename = "ComputedName", default)]
    pub computed_name: String,
    #[serde(rename = "Tags", default)]
    pub tags: Option<Vec<String>>,
    #[serde(rename = "ShareeNode", default)]
    pub sharee_node: Option<bool>,
    #[serde(rename = "Expired", default)]
    pub expired: Option<bool>,
    #[serde(rename = "UnsignedPeerAPIOnly", default)]
    pub unsigned_peer_api_only: Option<bool>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct WhoisUserProfile {
    #[serde(rename = "LoginName", default)]
    pub login_name: String,
}

impl TailscaleStatus {
    pub fn resolved_suffix(&self) -> Option<String> {
        let raw = self
            .current_tailnet
            .as_ref()
            .map(|t| t.magic_dns_suffix.as_str())
            .filter(|s| !s.trim().is_empty())
            .or_else(|| {
                let s = self.magic_dns_suffix.as_str();
                (!s.trim().is_empty()).then_some(s)
            })
            .or_else(|| {
                let trimmed = self.self_node.dns_name.trim_end_matches('.');
                trimmed.split_once('.').map(|(_, rest)| rest)
            })?;
        let cleaned = raw.trim().trim_matches('.').to_ascii_lowercase();
        (!cleaned.is_empty()).then_some(cleaned)
    }
}

pub struct Authenticator {
    port: u16,
    allowed_host_labels: Vec<String>,
    allowed_hosts: Vec<String>,
    tailscale: TailscaleAuthConfig,
    tokens: Vec<(String, [u8; 32])>,
    cached_status: Mutex<Option<(Instant, TailscaleStatus)>>,
}

impl Authenticator {
    pub fn new(cfg: &ServerConfig, tokens: Vec<(String, [u8; 32])>) -> Self {
        Self {
            port: cfg.port,
            allowed_host_labels: cfg
                .allowed_host_labels
                .iter()
                .map(|s| s.trim().to_ascii_lowercase())
                .filter(|s| !s.is_empty())
                .collect(),
            allowed_hosts: cfg
                .allowed_hosts
                .iter()
                .map(|s| s.trim().to_ascii_lowercase())
                .filter(|s| !s.is_empty())
                .collect(),
            tailscale: cfg.auth.tailscale.clone(),
            tokens,
            cached_status: Mutex::new(None),
        }
    }

    pub fn get_tailscale_status(&self) -> Result<TailscaleStatus, String> {
        if let Ok(guard) = self.cached_status.lock()
            && let Some((ts, ref status)) = *guard
            && ts.elapsed() < STATUS_CACHE_TTL
            && status.backend_state == "Running"
            && status.resolved_suffix().is_some()
        {
            return Ok(status.clone());
        }

        let resp = unix_http_get(
            &self.tailscale.socket_path,
            TAILSCALE_LOCAL_HOST,
            "/localapi/v0/status",
            Duration::from_secs(3),
        )
        .map_err(|e| format!("tailscaled status query failed: {e}"))?;

        if resp.status != 200 {
            return Err(format!("tailscaled status returned HTTP {}", resp.status));
        }
        let status: TailscaleStatus = serde_json::from_slice(&resp.body)
            .map_err(|e| format!("invalid tailscaled status JSON: {e}"))?;

        if let Ok(mut guard) = self.cached_status.lock() {
            *guard = Some((Instant::now(), status.clone()));
        }
        Ok(status)
    }

    /// Blocks DNS rebinding and browser CSRF before running authentication.
    pub fn check_host_and_browser_headers(
        &self,
        headers: &HeaderMap,
        require_client_header: bool,
    ) -> Result<(), (StatusCode, &'static str)> {
        for (name, _) in headers {
            let lower = name.as_str().to_ascii_lowercase();
            if lower == "origin" || lower == "referer" || lower.starts_with("sec-fetch-") {
                return Err((StatusCode::FORBIDDEN, "browser headers are not permitted"));
            }
        }

        if require_client_header {
            let val = headers
                .get(CLIENT_HEADER_NAME)
                .and_then(|v| v.to_str().ok());
            if val != Some(CLIENT_HEADER_VALUE) {
                return Err((StatusCode::FORBIDDEN, "missing required client header"));
            }
        }

        let host = headers
            .get("host")
            .and_then(|v| v.to_str().ok())
            .map(|s| s.trim().to_ascii_lowercase())
            .filter(|s| !s.is_empty())
            .ok_or((StatusCode::MISDIRECTED_REQUEST, "missing Host header"))?;

        if !self.is_host_allowed(&host)? {
            return Err((StatusCode::MISDIRECTED_REQUEST, "Host header not allowed"));
        }

        Ok(())
    }

    pub fn is_host_allowed(&self, host_lower: &str) -> Result<bool, (StatusCode, &'static str)> {
        if self.allowed_hosts.iter().any(|h| h == host_lower) {
            return Ok(true);
        }

        for label in &self.allowed_host_labels {
            if host_lower == format!("{label}:{}", self.port)
                || (self.port == 80 && host_lower == *label)
            {
                return Ok(true);
            }
        }

        if !self.tailscale.enable {
            return Ok(false);
        }

        let status = self.get_tailscale_status().map_err(|_| {
            (
                StatusCode::SERVICE_UNAVAILABLE,
                "tailscale auth unavailable",
            )
        })?;
        if status.backend_state != "Running" {
            return Err((
                StatusCode::SERVICE_UNAVAILABLE,
                "tailscale auth unavailable",
            ));
        }

        if let Some(ref sfx) = status.resolved_suffix() {
            for label in &self.allowed_host_labels {
                let fqdn = format!("{label}.{sfx}");
                if host_lower == format!("{fqdn}:{}", self.port)
                    || (self.port == 80 && host_lower == fqdn)
                {
                    return Ok(true);
                }
            }
        }

        for ip_str in &status.tailscale_ips {
            if let Ok(ip) = ip_str.parse::<IpAddr>() {
                let bare = match ip {
                    IpAddr::V4(v4) => format!("{v4}"),
                    IpAddr::V6(v6) => format!("[{v6}]"),
                };
                let expected = format!("{bare}:{}", self.port);
                if host_lower == expected.to_ascii_lowercase()
                    || (self.port == 80 && host_lower == bare.to_ascii_lowercase())
                {
                    return Ok(true);
                }
            }
        }

        Ok(false)
    }

    pub fn authenticate(
        &self,
        peer: SocketAddr,
        headers: &HeaderMap,
    ) -> Result<AuthDevice, (StatusCode, String)> {
        // Strict Authorization precedence: if an Authorization header is
        // present, validate it strictly and never fall back to Whois.
        if let Some(auth_val) = headers.get("authorization") {
            let auth_str = auth_val.to_str().map_err(|_| {
                (
                    StatusCode::UNAUTHORIZED,
                    "malformed Authorization header".into(),
                )
            })?;
            let token = auth_str
                .strip_prefix("Bearer ")
                .filter(|t| !t.is_empty())
                .ok_or_else(|| {
                    (
                        StatusCode::UNAUTHORIZED,
                        "Authorization header must use Bearer scheme".into(),
                    )
                })?;

            return match verify_bearer_token(token, &self.tokens) {
                Some(device) => Ok(AuthDevice { device }),
                None => Err((StatusCode::UNAUTHORIZED, "invalid bearer token".into())),
            };
        }

        let canonical_ip = peer.ip().to_canonical();
        if self.tailscale.enable && is_tailscale_ip(canonical_ip) {
            let status = self.get_tailscale_status().map_err(|e| {
                (
                    StatusCode::SERVICE_UNAVAILABLE,
                    format!("tailscale auth unavailable: {e}"),
                )
            })?;
            let addr_param = format_whois_addr(canonical_ip, peer.port());
            let path = format!("/localapi/v0/whois?addr={addr_param}");
            let resp = unix_http_get(
                &self.tailscale.socket_path,
                TAILSCALE_LOCAL_HOST,
                &path,
                Duration::from_secs(3),
            )
            .map_err(|e| {
                (
                    StatusCode::SERVICE_UNAVAILABLE,
                    format!("tailscale whois query failed: {e}"),
                )
            })?;

            if resp.status != 200 {
                return Err((
                    StatusCode::FORBIDDEN,
                    format!("tailscale whois rejected peer (HTTP {})", resp.status),
                ));
            }
            let whois: WhoisResponse = serde_json::from_slice(&resp.body).map_err(|e| {
                (
                    StatusCode::INTERNAL_SERVER_ERROR,
                    format!("malformed whois JSON: {e}"),
                )
            })?;

            let device = evaluate_whois(&status, &whois, &self.tailscale)
                .map_err(|reason| (StatusCode::FORBIDDEN, reason))?;
            return Ok(AuthDevice { device });
        }

        Err((StatusCode::UNAUTHORIZED, "authentication required".into()))
    }
}

/// Full constant-time scan over every configured token digest without early exit.
pub fn verify_bearer_token(token: &str, tokens: &[(String, [u8; 32])]) -> Option<String> {
    if tokens.is_empty() {
        return None;
    }
    let digest: [u8; 32] = Sha256::digest(token.as_bytes()).into();
    let mut matched_idx: Option<usize> = None;
    for (idx, (_, expected)) in tokens.iter().enumerate() {
        let eq: bool = digest.ct_eq(expected).into();
        if eq {
            matched_idx = Some(idx);
        }
    }
    matched_idx.map(|i| tokens[i].0.clone())
}

pub fn is_tailscale_ip(ip: IpAddr) -> bool {
    match ip.to_canonical() {
        IpAddr::V4(v4) => {
            // 100.64.0.0/10 (CGNAT used by Tailscale)
            let [a, b, _, _] = v4.octets();
            a == 100 && (b & 0b1100_0000) == 64
        }
        IpAddr::V6(v6) => {
            // fd7a:115c:a1e0::/48 (Tailscale ULA prefix)
            let segs = v6.segments();
            segs[0] == 0xfd7a && segs[1] == 0x115c && segs[2] == 0xa1e0
        }
    }
}

pub fn format_whois_addr(ip: IpAddr, port: u16) -> String {
    match ip.to_canonical() {
        IpAddr::V4(v4) => format!("{v4}:{port}"),
        IpAddr::V6(v6) => format!("%5B{v6}%5D:{port}"),
    }
}

pub fn evaluate_whois(
    status: &TailscaleStatus,
    whois: &WhoisResponse,
    cfg: &TailscaleAuthConfig,
) -> Result<String, String> {
    if status.backend_state != "Running" {
        return Err(format!(
            "tailscaled is not running (state: {})",
            status.backend_state
        ));
    }

    let suffix = status
        .resolved_suffix()
        .ok_or_else(|| "tailscale MagicDNSSuffix is empty".to_owned())?;

    let self_node_id = status
        .self_node
        .node_id
        .ok_or_else(|| "tailscale Self.NodeID is missing".to_owned())?;
    if self_node_id == whois.node.id {
        return Err("local SelfNode cannot authenticate via Whois".to_owned());
    }
    let self_stable_id = status.self_node.id.trim();
    let peer_stable_id = whois.node.stable_id.trim();
    if !self_stable_id.is_empty() && !peer_stable_id.is_empty() && self_stable_id == peer_stable_id
    {
        return Err("local SelfNode StableID cannot authenticate via Whois".to_owned());
    }
    let self_dns = status.self_node.dns_name.trim();
    if !self_dns.is_empty() && self_dns.eq_ignore_ascii_case(whois.node.name.trim()) {
        return Err("local SelfNode DNSName cannot authenticate via Whois".to_owned());
    }
    if whois.node.expired == Some(true) {
        return Err("tailscale node key is expired".to_owned());
    }
    if whois.node.unsigned_peer_api_only == Some(true) {
        return Err("unsigned peer-API-only node is not permitted".to_owned());
    }
    if whois.node.sharee_node == Some(true) {
        return Err("shared-in node is not permitted".to_owned());
    }

    let has_tags = whois.node.tags.as_ref().is_some_and(|t| !t.is_empty());
    if has_tags && !cfg.allow_tagged {
        return Err("tagged node is not permitted".to_owned());
    }

    let computed = whois.node.computed_name.trim();
    if computed.is_empty() || computed.contains('.') {
        return Err(format!("invalid ComputedName: {computed:?}"));
    }
    let computed_lower = computed.to_ascii_lowercase();
    let expected_dns = format!("{computed_lower}.{suffix}.");
    if whois.node.name.trim().to_ascii_lowercase() != expected_dns {
        return Err(format!(
            "node {} does not belong to this tailnet ({suffix})",
            whois.node.name
        ));
    }

    let login = whois.user_profile.login_name.trim();
    if !cfg.allowed_users.iter().any(|u| u == login) {
        return Err(format!("tailscale user {login:?} is not allowlisted"));
    }

    if !cfg.allow_all_user_nodes
        && !cfg
            .allowed_nodes
            .iter()
            .any(|n| n.trim().to_ascii_lowercase() == computed_lower)
    {
        return Err(format!(
            "tailscale node {computed_lower:?} is not in allowed_nodes"
        ));
    }

    Ok(computed_lower)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_status() -> TailscaleStatus {
        TailscaleStatus {
            backend_state: "Running".into(),
            magic_dns_suffix: "tail1234.ts.net".into(),
            current_tailnet: Some(CurrentTailnet {
                magic_dns_suffix: "tail1234.ts.net".into(),
            }),
            tailscale_ips: vec!["100.65.4.86".into(), "fd7a:115c:a1e0::1".into()],
            self_node: TailscaleSelf {
                id: "nSELF001".into(),
                node_id: Some(100),
                dns_name: "nixypi.tail1234.ts.net.".into(),
            },
        }
    }

    fn sample_whois(id: i64, computed: &str, name: &str, login: &str) -> WhoisResponse {
        WhoisResponse {
            node: WhoisNode {
                id,
                stable_id: format!("nPEER{id}"),
                name: name.into(),
                computed_name: computed.into(),
                tags: None,
                sharee_node: None,
                expired: None,
                unsigned_peer_api_only: None,
            },
            user_profile: WhoisUserProfile {
                login_name: login.into(),
            },
        }
    }

    fn sample_cfg() -> TailscaleAuthConfig {
        TailscaleAuthConfig {
            enable: true,
            socket_path: "/run/tailscale/tailscaled.sock".into(),
            allowed_users: vec!["Sirius902@github".into()],
            allowed_nodes: vec![
                "sirius-lee".into(),
                "nixtower".into(),
                "steamdeck".into(),
                "Tralsebook-V2".into(),
            ],
            allow_all_user_nodes: false,
            allow_tagged: false,
        }
    }

    #[test]
    fn tailscale_ip_and_ipv6_encoding() {
        assert!(is_tailscale_ip("100.78.174.16".parse().unwrap()));
        assert!(is_tailscale_ip("::ffff:100.78.174.16".parse().unwrap()));
        assert!(is_tailscale_ip(
            "fd7a:115c:a1e0::b601:ae1a".parse().unwrap()
        ));
        assert!(!is_tailscale_ip("127.0.0.1".parse().unwrap()));
        assert!(!is_tailscale_ip("10.0.0.5".parse().unwrap()));
        assert_eq!(
            format_whois_addr("fd7a:115c:a1e0::1".parse().unwrap(), 54321),
            "%5Bfd7a:115c:a1e0::1%5D:54321"
        );
    }

    #[test]
    fn whois_enforces_all_security_checks() {
        let st = sample_status();
        let cfg = sample_cfg();

        // Valid case-insensitive node match
        let ok = sample_whois(
            200,
            "tralsebook-v2",
            "tralsebook-v2.tail1234.ts.net.",
            "Sirius902@github",
        );
        assert_eq!(evaluate_whois(&st, &ok, &cfg).unwrap(), "tralsebook-v2");

        // SelfNode rejected (by NodeID, StableID, DNSName, or missing Self.NodeID)
        let self_w = sample_whois(
            100,
            "sirius-lee",
            "sirius-lee.tail1234.ts.net.",
            "Sirius902@github",
        );
        assert!(evaluate_whois(&st, &self_w, &cfg).is_err());

        let mut self_stable = ok.clone();
        self_stable.node.stable_id = "nSELF001".into();
        assert!(evaluate_whois(&st, &self_stable, &cfg).is_err());

        let mut st_no_node_id = st.clone();
        st_no_node_id.self_node.node_id = None;
        assert!(evaluate_whois(&st_no_node_id, &ok, &cfg).is_err());

        let mut st_same_dns = st.clone();
        st_same_dns.self_node.dns_name = "tralsebook-v2.tail1234.ts.net.".into();
        assert!(evaluate_whois(&st_same_dns, &ok, &cfg).is_err());

        // Foreign tailnet shared-in node rejected even with same ComputedName
        let foreign = sample_whois(
            201,
            "sirius-lee",
            "sirius-lee.tail9999.ts.net.",
            "Sirius902@github",
        );
        assert!(evaluate_whois(&st, &foreign, &cfg).is_err());

        // Other user rejected
        let other_user = sample_whois(
            202,
            "sirius-lee",
            "sirius-lee.tail1234.ts.net.",
            "friend@github",
        );
        assert!(evaluate_whois(&st, &other_user, &cfg).is_err());

        // Unlisted owned device rejected
        let unlisted = sample_whois(
            203,
            "iphone-15-pro",
            "iphone-15-pro.tail1234.ts.net.",
            "Sirius902@github",
        );
        assert!(evaluate_whois(&st, &unlisted, &cfg).is_err());

        // ShareeNode, Expired, UnsignedPeerAPIOnly, Tagged rejected
        let mut sharee = ok.clone();
        sharee.node.sharee_node = Some(true);
        assert!(evaluate_whois(&st, &sharee, &cfg).is_err());

        let mut expired = ok.clone();
        expired.node.expired = Some(true);
        assert!(evaluate_whois(&st, &expired, &cfg).is_err());

        let mut unsigned = ok.clone();
        unsigned.node.unsigned_peer_api_only = Some(true);
        assert!(evaluate_whois(&st, &unsigned, &cfg).is_err());

        let mut tagged = ok.clone();
        tagged.node.tags = Some(vec!["tag:server".into()]);
        assert!(evaluate_whois(&st, &tagged, &cfg).is_err());

        // Empty MagicDNSSuffix fails closed
        let mut empty_st = st.clone();
        empty_st.magic_dns_suffix.clear();
        empty_st.current_tailnet = None;
        empty_st.self_node.dns_name.clear();
        assert!(evaluate_whois(&empty_st, &ok, &cfg).is_err());
    }

    #[test]
    fn host_and_browser_csrf_defenses() {
        let cfg = ServerConfig {
            data_dir: "/tmp".into(),
            listen_addr: "127.0.0.1:8420".into(),
            port: 8420,
            allowed_host_labels: vec!["nixypi".into()],
            allowed_hosts: vec!["127.0.0.1:8420".into()],
            max_blob_bytes: 1024,
            min_free_bytes: 0,
            max_concurrent_requests: 8,
            max_concurrent_uploads: 2,
            max_games: 16,
            max_conflicts_per_game_device: 10,
            lease_ttl_secs: 300,
            log_level: "info".into(),
            auth: crate::config::AuthConfig::default(),
            retention: crate::config::RetentionConfig::default(),
        };
        let auth = Authenticator::new(&cfg, vec![]);

        let mut h = HeaderMap::new();
        h.insert("host", "127.0.0.1:8420".parse().unwrap());
        h.insert("x-savesync-client", "1".parse().unwrap());
        assert!(auth.check_host_and_browser_headers(&h, true).is_ok());

        // DNS rebinding Host rejected
        let mut bad_host = h.clone();
        bad_host.insert("host", "evil.com:8420".parse().unwrap());
        assert_eq!(
            auth.check_host_and_browser_headers(&bad_host, true)
                .unwrap_err()
                .0,
            StatusCode::MISDIRECTED_REQUEST
        );

        // Browser Origin/Sec-Fetch rejected
        let mut csrf = h.clone();
        csrf.insert("origin", "http://evil.com".parse().unwrap());
        assert_eq!(
            auth.check_host_and_browser_headers(&csrf, true)
                .unwrap_err()
                .0,
            StatusCode::FORBIDDEN
        );

        // Missing X-Savesync-Client rejected
        let mut no_hdr = HeaderMap::new();
        no_hdr.insert("host", "127.0.0.1:8420".parse().unwrap());
        assert_eq!(
            auth.check_host_and_browser_headers(&no_hdr, true)
                .unwrap_err()
                .0,
            StatusCode::FORBIDDEN
        );

        // Tailscaled outage returns 503 (not 421) for dynamic Tailscale Host values.
        let mut ts_cfg = cfg;
        ts_cfg.auth.tailscale.enable = true;
        ts_cfg.auth.tailscale.socket_path = "/nonexistent/tailscaled.sock".into();
        let ts_auth = Authenticator::new(&ts_cfg, vec![]);
        let mut fqdn_h = HeaderMap::new();
        fqdn_h.insert("host", "hee-ho.tail1234.ts.net:8420".parse().unwrap());
        fqdn_h.insert("x-savesync-client", "1".parse().unwrap());
        assert_eq!(
            ts_auth
                .check_host_and_browser_headers(&fqdn_h, true)
                .unwrap_err()
                .0,
            StatusCode::SERVICE_UNAVAILABLE
        );
    }
}
