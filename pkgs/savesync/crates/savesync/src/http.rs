use std::fs::{File, OpenOptions};
use std::io::{self, Read, Write};
use std::net::IpAddr;
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;
use std::time::Duration;

use reqwest::blocking::{Body, Client};
use reqwest::header::{AUTHORIZATION, CONNECTION, CONTENT_TYPE, HeaderMap, HeaderValue};
use reqwest::redirect::Policy as RedirectPolicy;
use reqwest::{Proxy, StatusCode};
use savesync_core::api::{
    AcquireLeaseRequest, AcquireLeaseResponse, CLIENT_HEADER_NAME, CLIENT_HEADER_VALUE,
    CommitRequest, CommitResponse, ConflictErrorResponse, ConflictUploadRequest,
    ConflictUploadResponse, GameStateResponse, MissingBlobsErrorResponse, MissingBlobsRequest,
    MissingBlobsResponse, RevisionDetail, RevisionsListResponse, WhoamiResponse,
};
use savesync_core::manifest::{
    MAX_MISSING_BLOBS_BATCH, Manifest, hex_encode, validate_game_id, validate_rev_id,
    validate_sha256,
};
use sha2::{Digest, Sha256};
use url::Url;

const CONNECT_TIMEOUT: Duration = Duration::from_secs(5);
const METADATA_TIMEOUT: Duration = Duration::from_secs(15);
const BLOB_TRANSFER_TIMEOUT: Duration = Duration::from_secs(300);
const TCP_KEEPALIVE: Duration = Duration::from_secs(15);
// Keep client idle pooling well below the server's header_read_timeout (15s)
// so idle sockets close cleanly with FIN instead of timing out server-side.
const POOL_IDLE_TIMEOUT: Duration = Duration::from_secs(5);
const LEASE_HEARTBEAT_TIMEOUT: Duration = Duration::from_secs(3);
const LEASE_RELEASE_TIMEOUT: Duration = Duration::from_secs(3);

#[derive(Clone)]
pub struct HttpClient {
    base_url: String,
    client: Client,
}

#[derive(Debug)]
pub enum ApiError {
    Unreachable(String),
    Unauthorized(String),
    Conflict(Box<ConflictErrorResponse>),
    MissingBlobs(Vec<String>),
    Status { status: u16, message: String },
    Other(String),
}

impl std::fmt::Display for ApiError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Unreachable(m) => write!(f, "server unreachable: {m}"),
            Self::Unauthorized(m) => write!(f, "authentication failed: {m}"),
            Self::Conflict(c) => write!(f, "conflict: {}", c.error),
            Self::MissingBlobs(h) => write!(f, "server missing {} blob(s)", h.len()),
            Self::Status { status, message } => write!(f, "HTTP {status}: {message}"),
            Self::Other(m) => write!(f, "{m}"),
        }
    }
}

impl std::error::Error for ApiError {}

impl HttpClient {
    pub fn new(
        base_url: String,
        proxy: Option<&str>,
        token: Option<&str>,
        allow_insecure_http: bool,
    ) -> Result<Self, String> {
        let parsed =
            Url::parse(&base_url).map_err(|e| format!("invalid server_url {base_url:?}: {e}"))?;

        if token.is_some()
            && parsed.scheme() == "http"
            && !allow_insecure_http
            && !is_safe_http_bearer_target(&parsed, proxy)
        {
            return Err(format!(
                "refusing to send Bearer token over plaintext http:// to {} (use Tailscale, loopback, local socks5h:// proxy, https://, or set allow_insecure_http = true)",
                parsed.host_str().unwrap_or("<unknown>")
            ));
        }

        let mut default_headers = HeaderMap::new();
        default_headers.insert(
            CLIENT_HEADER_NAME,
            HeaderValue::from_static(CLIENT_HEADER_VALUE),
        );
        if let Some(tok) = token {
            let val = HeaderValue::from_str(&format!("Bearer {tok}"))
                .map_err(|_| "token contains invalid header characters".to_owned())?;
            default_headers.insert(AUTHORIZATION, val);
        }

        let mut builder = Client::builder()
            .default_headers(default_headers)
            .redirect(RedirectPolicy::none())
            .connect_timeout(CONNECT_TIMEOUT)
            .pool_idle_timeout(POOL_IDLE_TIMEOUT)
            .tcp_keepalive(Some(TCP_KEEPALIVE));

        if let Some(p) = proxy {
            let proxy_cfg = Proxy::all(p).map_err(|e| format!("invalid proxy {p:?}: {e}"))?;
            builder = builder.proxy(proxy_cfg);
        } else {
            builder = builder.no_proxy();
        }

        let client = builder
            .build()
            .map_err(|e| format!("failed to build HTTP client: {e}"))?;

        Ok(Self {
            base_url: base_url.trim_end_matches('/').to_owned(),
            client,
        })
    }

    pub fn whoami(&self) -> Result<WhoamiResponse, ApiError> {
        let resp = self
            .client
            .get(format!("{}/api/v1/whoami", self.base_url))
            .timeout(METADATA_TIMEOUT)
            .send()
            .map_err(map_reqwest_err)?;
        parse_json_response(resp)
    }

    pub fn get_game_state(&self, game_id: &str) -> Result<GameStateResponse, ApiError> {
        validate_game_id(game_id).map_err(|e| ApiError::Other(e.to_string()))?;
        let resp = self
            .client
            .get(format!("{}/api/v1/games/{game_id}/state", self.base_url))
            .timeout(METADATA_TIMEOUT)
            .send()
            .map_err(map_reqwest_err)?;
        parse_json_response(resp)
    }

    pub fn acquire_lease(
        &self,
        game_id: &str,
        force: bool,
    ) -> Result<AcquireLeaseResponse, ApiError> {
        validate_game_id(game_id).map_err(|e| ApiError::Other(e.to_string()))?;
        // Gameplay starts right after acquiring the lease; close the socket
        // immediately rather than leaving it idle during the session.
        let resp = self
            .client
            .post(format!("{}/api/v1/games/{game_id}/lease", self.base_url))
            .header(CONTENT_TYPE, "application/json")
            .header(CONNECTION, "close")
            .json(&AcquireLeaseRequest { force })
            .timeout(METADATA_TIMEOUT)
            .send()
            .map_err(map_reqwest_err)?;
        parse_json_response(resp)
    }

    pub fn refresh_lease(&self, game_id: &str, lease_id: &str) -> Result<(), ApiError> {
        validate_game_id(game_id).map_err(|e| ApiError::Other(e.to_string()))?;
        validate_rev_id(lease_id).map_err(|e| ApiError::Other(e.to_string()))?;
        // Heartbeats fire every 60s; close immediately rather than holding an
        // idle keep-alive socket across the server's header_read_timeout.
        let resp = self
            .client
            .put(format!(
                "{}/api/v1/games/{game_id}/lease/{lease_id}",
                self.base_url
            ))
            .header(CONNECTION, "close")
            .timeout(LEASE_HEARTBEAT_TIMEOUT)
            .send()
            .map_err(map_reqwest_err)?;
        check_empty_ok(resp)
    }

    pub fn release_lease(&self, game_id: &str, lease_id: &str) -> Result<(), ApiError> {
        validate_game_id(game_id).map_err(|e| ApiError::Other(e.to_string()))?;
        validate_rev_id(lease_id).map_err(|e| ApiError::Other(e.to_string()))?;
        let resp = self
            .client
            .delete(format!(
                "{}/api/v1/games/{game_id}/lease/{lease_id}",
                self.base_url
            ))
            .timeout(LEASE_RELEASE_TIMEOUT)
            .send()
            .map_err(map_reqwest_err)?;
        check_empty_ok(resp)
    }

    pub fn missing_blobs(&self, hashes: &[String]) -> Result<Vec<String>, ApiError> {
        let mut missing = Vec::new();
        for chunk in hashes.chunks(MAX_MISSING_BLOBS_BATCH) {
            let resp = self
                .client
                .post(format!("{}/api/v1/blobs/missing", self.base_url))
                .header(CONTENT_TYPE, "application/json")
                .json(&MissingBlobsRequest {
                    hashes: chunk.to_vec(),
                })
                .timeout(METADATA_TIMEOUT)
                .send()
                .map_err(map_reqwest_err)?;
            let batch: MissingBlobsResponse = parse_json_response(resp)?;
            missing.extend(batch.missing);
        }
        Ok(missing)
    }

    pub fn upload_blob(
        &self,
        sha256: &str,
        file_path: &Path,
        on_bytes: impl FnMut(u64) + Send + 'static,
    ) -> Result<(), ApiError> {
        validate_sha256(sha256).map_err(|e| ApiError::Other(e.to_string()))?;
        let file = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW)
            .open(file_path)
            .map_err(|e| ApiError::Other(format!("open {}: {e}", file_path.display())))?;
        let len = file
            .metadata()
            .map_err(|e| ApiError::Other(format!("stat {}: {e}", file_path.display())))?
            .len();

        let reader = ProgressReader {
            inner: file,
            on_bytes: Box::new(on_bytes),
        };
        let resp = self
            .client
            .put(format!("{}/api/v1/blobs/{sha256}", self.base_url))
            .header(CONTENT_TYPE, "application/octet-stream")
            .timeout(BLOB_TRANSFER_TIMEOUT)
            .body(Body::sized(reader, len))
            .send()
            .map_err(map_reqwest_err)?;
        check_empty_ok(resp)
    }

    pub fn download_blob(
        &self,
        sha256: &str,
        dest_path: &Path,
        mut on_bytes: impl FnMut(u64),
    ) -> Result<u64, ApiError> {
        validate_sha256(sha256).map_err(|e| ApiError::Other(e.to_string()))?;
        let mut resp = self
            .client
            .get(format!("{}/api/v1/blobs/{sha256}", self.base_url))
            .timeout(BLOB_TRANSFER_TIMEOUT)
            .send()
            .map_err(map_reqwest_err)?;
        if !resp.status().is_success() {
            return Err(extract_error(resp));
        }

        let mut out = File::create(dest_path)
            .map_err(|e| ApiError::Other(format!("create {}: {e}", dest_path.display())))?;
        let mut hasher = Sha256::new();
        let mut buf = [0u8; 64 * 1024];
        let mut total = 0u64;
        loop {
            let n = resp
                .read(&mut buf)
                .map_err(|e| ApiError::Unreachable(format!("blob download stream failed: {e}")))?;
            if n == 0 {
                break;
            }
            hasher.update(&buf[..n]);
            out.write_all(&buf[..n])
                .map_err(|e| ApiError::Other(format!("write {}: {e}", dest_path.display())))?;
            total += n as u64;
            on_bytes(n as u64);
        }
        out.sync_all()
            .map_err(|e| ApiError::Other(format!("fsync {}: {e}", dest_path.display())))?;

        let computed = hex_encode(&hasher.finalize());
        if computed != sha256 {
            let _ = std::fs::remove_file(dest_path);
            return Err(ApiError::Other(format!(
                "corrupted blob download: expected {sha256}, got {computed}"
            )));
        }
        Ok(total)
    }

    pub fn commit(
        &self,
        game_id: &str,
        expected_parent_rev: Option<String>,
        manifest: Manifest,
        message: Option<String>,
    ) -> Result<CommitResponse, ApiError> {
        validate_game_id(game_id).map_err(|e| ApiError::Other(e.to_string()))?;
        let resp = self
            .client
            .post(format!("{}/api/v1/games/{game_id}/commit", self.base_url))
            .header(CONTENT_TYPE, "application/json")
            .json(&CommitRequest {
                expected_parent_rev,
                manifest,
                message,
            })
            .timeout(METADATA_TIMEOUT)
            .send()
            .map_err(map_reqwest_err)?;

        match resp.status() {
            StatusCode::OK => resp
                .json::<CommitResponse>()
                .map_err(|e| ApiError::Other(format!("invalid commit response JSON: {e}"))),
            StatusCode::CONFLICT => {
                let conflict: ConflictErrorResponse = resp
                    .json()
                    .map_err(|e| ApiError::Other(format!("invalid conflict JSON: {e}")))?;
                Err(ApiError::Conflict(Box::new(conflict)))
            }
            StatusCode::UNPROCESSABLE_ENTITY => {
                let missing: MissingBlobsErrorResponse = resp
                    .json()
                    .map_err(|e| ApiError::Other(format!("invalid missing_blobs JSON: {e}")))?;
                Err(ApiError::MissingBlobs(missing.missing_blobs))
            }
            _ => Err(extract_error(resp)),
        }
    }

    pub fn upload_conflict(
        &self,
        game_id: &str,
        base_rev: Option<String>,
        manifest: Manifest,
        message: Option<String>,
    ) -> Result<ConflictUploadResponse, ApiError> {
        validate_game_id(game_id).map_err(|e| ApiError::Other(e.to_string()))?;
        let resp = self
            .client
            .post(format!(
                "{}/api/v1/games/{game_id}/conflicts",
                self.base_url
            ))
            .header(CONTENT_TYPE, "application/json")
            .json(&ConflictUploadRequest {
                base_rev,
                manifest,
                message,
            })
            .timeout(METADATA_TIMEOUT)
            .send()
            .map_err(map_reqwest_err)?;

        if resp.status() == StatusCode::UNPROCESSABLE_ENTITY {
            let missing: MissingBlobsErrorResponse = resp
                .json()
                .map_err(|e| ApiError::Other(format!("invalid missing_blobs JSON: {e}")))?;
            return Err(ApiError::MissingBlobs(missing.missing_blobs));
        }
        parse_json_response(resp)
    }

    pub fn list_revisions(
        &self,
        game_id: &str,
        limit: usize,
    ) -> Result<RevisionsListResponse, ApiError> {
        validate_game_id(game_id).map_err(|e| ApiError::Other(e.to_string()))?;
        let resp = self
            .client
            .get(format!(
                "{}/api/v1/games/{game_id}/revisions?limit={limit}",
                self.base_url
            ))
            .timeout(METADATA_TIMEOUT)
            .send()
            .map_err(map_reqwest_err)?;
        parse_json_response(resp)
    }

    pub fn get_revision(&self, game_id: &str, rev_id: &str) -> Result<RevisionDetail, ApiError> {
        validate_game_id(game_id).map_err(|e| ApiError::Other(e.to_string()))?;
        validate_rev_id(rev_id).map_err(|e| ApiError::Other(e.to_string()))?;
        let resp = self
            .client
            .get(format!(
                "{}/api/v1/games/{game_id}/revisions/{rev_id}",
                self.base_url
            ))
            .timeout(METADATA_TIMEOUT)
            .send()
            .map_err(map_reqwest_err)?;
        parse_json_response(resp)
    }
}

struct ProgressReader {
    inner: File,
    on_bytes: Box<dyn FnMut(u64) + Send>,
}

impl Read for ProgressReader {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let n = self.inner.read(buf)?;
        if n > 0 {
            (self.on_bytes)(n as u64);
        }
        Ok(n)
    }
}

fn is_safe_http_bearer_target(url: &Url, proxy: Option<&str>) -> bool {
    let local_socks5h = proxy.is_some_and(|p| {
        Url::parse(p).is_ok_and(|purl| {
            purl.scheme() == "socks5h"
                && matches!(
                    purl.host_str(),
                    Some("127.0.0.1") | Some("::1") | Some("[::1]") | Some("localhost")
                )
        })
    });

    let Some(host) = url.host_str() else {
        return false;
    };
    let lower = host.trim_matches(['[', ']']).to_ascii_lowercase();
    if lower == "localhost" || lower.ends_with(".ts.net") {
        return true;
    }
    // Allow bare MagicDNS host labels (e.g. "nixypi") when routed through a local
    // Tailscale SOCKS5 proxy, while still blocking public DNS names like example.com.
    if local_socks5h && !lower.is_empty() && !lower.contains('.') && !lower.contains(':') {
        return true;
    }
    if let Ok(ip) = lower.parse::<IpAddr>() {
        if ip.is_loopback() {
            return true;
        }
        match ip {
            IpAddr::V4(v4) => {
                let [a, b, _, _] = v4.octets();
                return a == 100 && (b & 0b1100_0000) == 64;
            }
            IpAddr::V6(v6) => {
                let s = v6.segments();
                return s[0] == 0xfd7a && s[1] == 0x115c && s[2] == 0xa1e0;
            }
        }
    }
    false
}

fn map_reqwest_err(e: reqwest::Error) -> ApiError {
    if e.is_connect() || e.is_timeout() || e.is_request() {
        ApiError::Unreachable(e.to_string())
    } else {
        ApiError::Other(e.to_string())
    }
}

fn extract_error(resp: reqwest::blocking::Response) -> ApiError {
    let status = resp.status();
    let body = resp.text().unwrap_or_default();
    let message = serde_json::from_str::<savesync_core::api::ErrorResponse>(&body)
        .map(|e| e.error)
        .unwrap_or_else(|_| body.trim().to_owned());
    match status {
        StatusCode::UNAUTHORIZED | StatusCode::FORBIDDEN => ApiError::Unauthorized(message),
        StatusCode::BAD_GATEWAY | StatusCode::SERVICE_UNAVAILABLE | StatusCode::GATEWAY_TIMEOUT => {
            ApiError::Unreachable(format!("HTTP {}: {message}", status.as_u16()))
        }
        _ => ApiError::Status {
            status: status.as_u16(),
            message,
        },
    }
}

fn parse_json_response<T: serde::de::DeserializeOwned>(
    resp: reqwest::blocking::Response,
) -> Result<T, ApiError> {
    if !resp.status().is_success() {
        return Err(extract_error(resp));
    }
    resp.json::<T>()
        .map_err(|e| ApiError::Other(format!("invalid JSON response: {e}")))
}

fn check_empty_ok(resp: reqwest::blocking::Response) -> Result<(), ApiError> {
    if resp.status().is_success() {
        Ok(())
    } else {
        Err(extract_error(resp))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cleartext_bearer_guard_blocks_untrusted_http() {
        assert!(
            HttpClient::new(
                "http://example.com:8420".into(),
                None,
                Some("secret"),
                false
            )
            .is_err()
        );
        assert!(
            HttpClient::new("http://127.0.0.1:8420".into(), None, Some("secret"), false).is_ok()
        );
        assert!(
            HttpClient::new(
                "http://100.65.4.86:8420".into(),
                None,
                Some("secret"),
                false
            )
            .is_ok()
        );
        assert!(
            HttpClient::new(
                "http://nixypi.tail1234.ts.net:8420".into(),
                None,
                Some("secret"),
                false
            )
            .is_ok()
        );
        assert!(
            HttpClient::new(
                "http://nixypi:8420".into(),
                Some("socks5h://127.0.0.1:1055"),
                Some("secret"),
                false
            )
            .is_ok()
        );
        // Public internet hosts must still be rejected even via local socks5h proxy.
        assert!(
            HttpClient::new(
                "http://example.com:8420".into(),
                Some("socks5h://127.0.0.1:1055"),
                Some("secret"),
                false
            )
            .is_err()
        );
    }
}
