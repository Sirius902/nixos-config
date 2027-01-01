mod auth;
mod blobs;
mod config;
mod db;
mod logging;

use std::net::{IpAddr, SocketAddr};
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

use axum::body::Body;
use axum::extract::{ConnectInfo, DefaultBodyLimit, Path as AxumPath, Query, State};
use axum::http::{HeaderMap, StatusCode, header};
use axum::response::{IntoResponse, Response};
use axum::routing::{delete, get, post, put};
use axum::{Json, Router};
use clap::{Parser, Subcommand};
use futures_util::StreamExt;
use hyper::server::conn::http1;
use hyper_util::rt::TokioIo;
use hyper_util::service::TowerToHyperService;
use savesync_core::api::{
    AcquireLeaseRequest, AcquireLeaseResponse, CommitRequest, CommitResponse,
    ConflictErrorResponse, ConflictUploadRequest, ConflictUploadResponse, ErrorResponse,
    HealthResponse, MissingBlobsErrorResponse, MissingBlobsRequest, MissingBlobsResponse,
    RevisionsListResponse, WhoamiResponse,
};
use savesync_core::manifest::{
    MAX_MISSING_BLOBS_BATCH, hex_encode, validate_game_id, validate_message, validate_sha256,
};
use savesync_core::scan::validate_manifest_rules_consistency;
use serde::Deserialize;
use sha2::{Digest, Sha256};
use tokio::fs::File;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;
use tokio::sync::{Semaphore, watch};
use tokio::task::JoinSet;
use tower::ServiceExt;
use tower::limit::ConcurrencyLimitLayer;
use tracing::{debug, error, info, warn};
use uuid::Uuid;

use crate::auth::{AuthDevice, Authenticator};
use crate::blobs::{
    TempFileGuard, blob_path, check_free_space, cleanup_stale_tmp, fsync_dir, tmp_dir,
    touch_blob_mtime,
};
use crate::config::{ServerConfig, load_tokens_file};
use crate::db::{
    AcquireLeaseOutcome, CommitConflict, CommitOutcome, ConflictLimits, ConflictUploadOutcome,
    SCHEMA_VERSION, Store,
};
use crate::logging::LIMITED_TARGET;

const JSON_BODY_LIMIT: usize = 4 * 1024 * 1024;
const HEADER_READ_TIMEOUT: Duration = Duration::from_secs(15);
const UPLOAD_CHUNK_TIMEOUT: Duration = Duration::from_secs(60);
const SPACE_RECHECK_INTERVAL_BYTES: u64 = 4 * 1024 * 1024;
const SHUTDOWN_DRAIN_TIMEOUT: Duration = Duration::from_secs(15);

#[derive(Parser)]
#[command(
    name = "savesync-server",
    about = "Content-addressed game save sync server"
)]
struct Cli {
    #[arg(long, global = true)]
    log_level: Option<String>,

    #[command(subcommand)]
    command: Commands,
}

#[derive(Subcommand)]
enum Commands {
    Serve {
        #[arg(long)]
        config: PathBuf,
    },
    Gc {
        #[arg(long)]
        config: PathBuf,
        #[arg(long)]
        dry_run: bool,
    },
    BackupDb {
        #[arg(long)]
        config: PathBuf,
        #[arg(long)]
        dest: PathBuf,
    },
}

struct AppState {
    cfg: ServerConfig,
    store: Store,
    auth: Authenticator,
    upload_sem: Semaphore,
    reserved_upload_bytes: AtomicU64,
}

struct UploadReservation {
    state: Arc<AppState>,
    remaining: u64,
}

impl UploadReservation {
    fn new(state: Arc<AppState>, bytes: u64) -> Self {
        if bytes > 0 {
            state
                .reserved_upload_bytes
                .fetch_add(bytes, Ordering::Relaxed);
        }
        Self {
            state,
            remaining: bytes,
        }
    }

    fn consume(&mut self, written_chunk: u64) {
        let dec = self.remaining.min(written_chunk);
        if dec > 0 {
            self.remaining -= dec;
            self.state
                .reserved_upload_bytes
                .fetch_sub(dec, Ordering::Relaxed);
        }
    }
}

impl Drop for UploadReservation {
    fn drop(&mut self) {
        if self.remaining > 0 {
            self.state
                .reserved_upload_bytes
                .fetch_sub(self.remaining, Ordering::Relaxed);
            self.remaining = 0;
        }
    }
}

#[derive(Deserialize)]
struct RevisionsQuery {
    #[serde(default = "default_rev_limit")]
    limit: usize,
}

fn default_rev_limit() -> usize {
    50
}

#[tokio::main]
async fn main() {
    if let Err(e) = run().await {
        eprintln!("savesync-server: {e}");
        std::process::exit(1);
    }
}

async fn run() -> Result<(), String> {
    let cli = Cli::parse();
    match cli.command {
        Commands::Gc { config, dry_run } => {
            let cfg = ServerConfig::load(&config)?;
            let level = logging::resolve_level(cli.log_level.as_deref(), &cfg.log_level)?;
            logging::init(level);
            let started = Instant::now();
            let store = Store::open(&cfg.data_dir)?;
            let stats = store.run_gc(&cfg.retention, dry_run)?;
            info!(
                dry_run,
                pruned_main = stats.pruned_main_revisions,
                pruned_conflicts = stats.pruned_conflict_revisions,
                removed_blobs = stats.removed_blobs,
                removed_tmp = stats.removed_tmp_files,
                ms = started.elapsed().as_millis() as u64,
                "gc complete"
            );
            Ok(())
        }
        Commands::BackupDb { config, dest } => {
            let cfg = ServerConfig::load(&config)?;
            let level = logging::resolve_level(cli.log_level.as_deref(), &cfg.log_level)?;
            logging::init(level);
            let started = Instant::now();
            let store = Store::open(&cfg.data_dir)?;
            store.backup_db(&dest)?;
            let bytes = std::fs::metadata(&dest).map(|m| m.len()).unwrap_or(0);
            info!(
                dest = %dest.display(),
                bytes,
                ms = started.elapsed().as_millis() as u64,
                "backup-db complete"
            );
            Ok(())
        }
        Commands::Serve { config } => {
            let cfg = ServerConfig::load(&config)?;
            let level = logging::resolve_level(cli.log_level.as_deref(), &cfg.log_level)?;
            logging::init(level);
            cfg.validate_for_serve()?;
            let tokens = match cfg.auth.tokens_file.as_deref() {
                Some(path) => load_tokens_file(path)?,
                None => Vec::new(),
            };
            let token_count = tokens.len();
            let store = Store::open(&cfg.data_dir)?;
            let repo_id = store.repo_id()?;
            let cleaned = cleanup_stale_tmp(&cfg.data_dir).unwrap_or(0);
            if cleaned > 0 {
                info!(removed = cleaned, "cleaned stale temp blobs on startup");
            }

            let listen_addr: SocketAddr = cfg
                .listen_addr
                .parse()
                .map_err(|e| format!("invalid listen_addr {:?}: {e}", cfg.listen_addr))?;

            let listener = TcpListener::bind(listen_addr)
                .await
                .map_err(|e| format!("failed to bind {listen_addr}: {e}"))?;
            let local = listener.local_addr().map_err(|e| e.to_string())?;

            let mut effective_cfg = cfg.clone();
            if effective_cfg.port == 0 {
                effective_cfg.port = local.port();
                for h in &mut effective_cfg.allowed_hosts {
                    if let Some(prefix) = h.strip_suffix(":0") {
                        *h = format!("{prefix}:{}", local.port());
                    }
                }
            }

            let auth = Authenticator::new(&effective_cfg, tokens);
            let upload_sem = Semaphore::new(effective_cfg.max_concurrent_uploads.max(1));

            let state = Arc::new(AppState {
                cfg: effective_cfg.clone(),
                store,
                auth,
                upload_sem,
                reserved_upload_bytes: AtomicU64::new(0),
            });

            let router = build_router(state.clone());
            // Emit `listening on {local}` as its own exact line so test harnesses
            // parsing stderr work identically across runs.
            info!("listening on {local}");
            info!(
                data_dir = %effective_cfg.data_dir.display(),
                repo_id = %repo_id,
                tailscale_auth = effective_cfg.auth.tailscale.enable,
                token_count,
                log_level = %level.as_str().to_ascii_lowercase(),
                "server configured"
            );

            let (shutdown_tx, shutdown_rx) = watch::channel(false);
            let mut conns: JoinSet<()> = JoinSet::new();
            let mut shutdown = std::pin::pin!(shutdown_signal());
            loop {
                while conns.try_join_next().is_some() {}
                tokio::select! {
                    _ = &mut shutdown => {
                        info!("shutting down gracefully");
                        break;
                    }
                    accepted = listener.accept() => {
                        let (stream, peer_addr) = match accepted {
                            Ok(pair) => pair,
                            Err(e) => {
                                warn!(target: LIMITED_TARGET, reason = %e, "accept failed");
                                continue;
                            }
                        };
                        let app = router.clone();
                        let mut rx = shutdown_rx.clone();
                        let peer_ip = peer_addr.ip().to_canonical();
                        conns.spawn(async move {
                            let io = TokioIo::new(stream);
                            let svc = TowerToHyperService::new(app.map_request(
                                move |mut req: axum::http::Request<hyper::body::Incoming>| {
                                    req.extensions_mut().insert(ConnectInfo(peer_addr));
                                    req.map(Body::new)
                                },
                            ));
                            let mut builder = http1::Builder::new();
                            builder
                                .timer(hyper_util::rt::TokioTimer::new())
                                .header_read_timeout(HEADER_READ_TIMEOUT);
                            let mut conn = std::pin::pin!(builder.serve_connection(io, svc));
                            tokio::select! {
                                res = &mut conn => {
                                    if let Err(e) = res {
                                        warn!(target: LIMITED_TARGET, ip = %peer_ip, reason = %e, "connection error");
                                    }
                                }
                                _ = rx.changed() => {
                                    conn.as_mut().graceful_shutdown();
                                    if let Err(e) = conn.await {
                                        warn!(target: LIMITED_TARGET, ip = %peer_ip, reason = %e, "connection error during drain");
                                    }
                                }
                            }
                        });
                    }
                }
            }

            drop(listener);
            let _ = shutdown_tx.send(true);
            if !conns.is_empty() {
                let drained = tokio::time::timeout(SHUTDOWN_DRAIN_TIMEOUT, async {
                    while conns.join_next().await.is_some() {}
                })
                .await;
                if drained.is_err() {
                    warn!(active = conns.len(), "shutdown drain timed out");
                    conns.abort_all();
                    while conns.join_next().await.is_some() {}
                }
            }

            if let Err(e) = state.store.checkpoint_truncate() {
                warn!(reason = %e, "wal_checkpoint failed");
            }
            Ok(())
        }
    }
}

async fn shutdown_signal() {
    let ctrl_c = async {
        let _ = tokio::signal::ctrl_c().await;
    };
    #[cfg(unix)]
    let terminate = async {
        if let Ok(mut sig) =
            tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
        {
            sig.recv().await;
        }
    };
    #[cfg(not(unix))]
    let terminate = std::future::pending::<()>();

    tokio::select! {
        _ = ctrl_c => {}
        _ = terminate => {}
    }
}

fn build_router(state: Arc<AppState>) -> Router {
    let upload_route = Router::new()
        .route("/api/v1/blobs/{sha256}", put(put_blob))
        .layer(DefaultBodyLimit::disable());

    let api_routes = Router::new()
        .route("/healthz", get(healthz))
        .route("/api/v1/whoami", get(whoami))
        .route("/api/v1/games/{game_id}/state", get(get_game_state))
        .route("/api/v1/games/{game_id}/lease", post(acquire_lease))
        .route(
            "/api/v1/games/{game_id}/lease/{lease_id}",
            put(refresh_lease),
        )
        .route(
            "/api/v1/games/{game_id}/lease/{lease_id}",
            delete(release_lease),
        )
        .route("/api/v1/games/{game_id}/commit", post(commit_revision))
        .route("/api/v1/games/{game_id}/conflicts", post(upload_conflict))
        .route("/api/v1/games/{game_id}/revisions", get(list_revisions))
        .route(
            "/api/v1/games/{game_id}/revisions/{rev_id}",
            get(get_revision),
        )
        .route("/api/v1/blobs/missing", post(missing_blobs))
        .route("/api/v1/blobs/{sha256}", get(get_blob))
        .layer(DefaultBodyLimit::max(JSON_BODY_LIMIT));

    api_routes
        .merge(upload_route)
        .layer(ConcurrencyLimitLayer::new(
            state.cfg.max_concurrent_requests.max(1),
        ))
        .with_state(state)
}

fn short_prefix(s: &str, max_chars: usize) -> String {
    s.chars().take(max_chars).collect()
}

fn json_error(status: StatusCode, msg: impl Into<String>) -> Response {
    (status, Json(ErrorResponse { error: msg.into() })).into_response()
}

fn log_bad_request(ip: IpAddr, endpoint: &'static str, msg: impl Into<String>) -> Response {
    let msg = msg.into();
    warn!(
        target: LIMITED_TARGET,
        ip = %ip,
        endpoint,
        status = 400u16,
        reason = %msg,
        "bad request"
    );
    json_error(StatusCode::BAD_REQUEST, msg)
}

fn require_json_content_type(
    headers: &HeaderMap,
    ip: IpAddr,
    endpoint: &'static str,
) -> Result<(), Response> {
    let ct = headers
        .get(header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    let media_type = ct.split(';').next().unwrap_or("").trim();
    if !media_type.eq_ignore_ascii_case("application/json") {
        let msg = "Content-Type must be application/json";
        warn!(
            target: LIMITED_TARGET,
            ip = %ip,
            endpoint,
            status = 415u16,
            reason = msg,
            "bad request"
        );
        return Err(json_error(StatusCode::UNSUPPORTED_MEDIA_TYPE, msg));
    }
    Ok(())
}

async fn authenticate_api(
    state: &Arc<AppState>,
    peer: SocketAddr,
    headers: &HeaderMap,
    endpoint: &'static str,
) -> Result<AuthDevice, Response> {
    let ip = peer.ip().to_canonical();
    let state = Arc::clone(state);
    let headers = headers.clone();
    let res = tokio::task::spawn_blocking(move || {
        state
            .auth
            .check_host_and_browser_headers(&headers, true)
            .map_err(|(s, m)| (s, m.to_owned()))?;
        state.auth.authenticate(peer, &headers)
    })
    .await;

    match res {
        Ok(Ok(auth)) => Ok(auth),
        Ok(Err((status, msg))) => {
            if status.is_server_error() {
                error!(
                    ip = %ip,
                    endpoint,
                    status = status.as_u16(),
                    reason = %msg,
                    "auth backend error"
                );
            } else {
                warn!(
                    target: LIMITED_TARGET,
                    ip = %ip,
                    endpoint,
                    status = status.as_u16(),
                    reason = %msg,
                    "auth rejected"
                );
            }
            Err(json_error(status, msg))
        }
        Err(e) => {
            let msg = e.to_string();
            error!(ip = %ip, endpoint, status = 500u16, reason = %msg, "auth task failed");
            Err(json_error(StatusCode::INTERNAL_SERVER_ERROR, msg))
        }
    }
}

async fn healthz(
    State(state): State<Arc<AppState>>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
) -> Response {
    let ip = peer.ip().to_canonical();
    let res = tokio::task::spawn_blocking(move || {
        state.auth.check_host_and_browser_headers(&headers, false)
    })
    .await;
    match res {
        Ok(Ok(())) => {
            debug!(ip = %ip, "healthz ok");
            Json(HealthResponse {
                status: "ok".into(),
            })
            .into_response()
        }
        Ok(Err((s, m))) => {
            warn!(
                target: LIMITED_TARGET,
                ip = %ip,
                endpoint = "/healthz",
                status = s.as_u16(),
                reason = m,
                "auth rejected"
            );
            json_error(s, m)
        }
        Err(e) => {
            let msg = e.to_string();
            error!(ip = %ip, endpoint = "/healthz", reason = %msg, "healthz failed");
            json_error(StatusCode::INTERNAL_SERVER_ERROR, msg)
        }
    }
}

async fn whoami(
    State(state): State<Arc<AppState>>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
) -> Response {
    const EP: &str = "/api/v1/whoami";
    let ip = peer.ip().to_canonical();
    let auth = match authenticate_api(&state, peer, &headers, EP).await {
        Ok(a) => a,
        Err(r) => return r,
    };
    let st = Arc::clone(&state);
    match tokio::task::spawn_blocking(move || st.store.repo_id()).await {
        Ok(Ok(repo_id)) => {
            info!(device = %auth.device, ip = %ip, "whoami");
            Json(WhoamiResponse {
                device: auth.device,
                repo_id,
                schema_version: SCHEMA_VERSION,
            })
            .into_response()
        }
        Ok(Err(e)) => {
            error!(device = %auth.device, endpoint = EP, reason = %e, "whoami failed");
            json_error(StatusCode::INTERNAL_SERVER_ERROR, e)
        }
        Err(e) => {
            let msg = e.to_string();
            error!(device = %auth.device, endpoint = EP, reason = %msg, "whoami task failed");
            json_error(StatusCode::INTERNAL_SERVER_ERROR, msg)
        }
    }
}

async fn get_game_state(
    State(state): State<Arc<AppState>>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    AxumPath(game_id): AxumPath<String>,
) -> Response {
    const EP: &str = "/api/v1/games/{game_id}/state";
    let ip = peer.ip().to_canonical();
    let auth = match authenticate_api(&state, peer, &headers, EP).await {
        Ok(a) => a,
        Err(r) => return r,
    };
    if let Err(e) = validate_game_id(&game_id) {
        return log_bad_request(ip, EP, e.to_string());
    }
    let device = auth.device.clone();
    let gid = game_id.clone();
    let st = Arc::clone(&state);
    match tokio::task::spawn_blocking(move || {
        st.store
            .get_game_state(&gid, st.cfg.lease_ttl_secs, &auth.device)
    })
    .await
    {
        Ok(Ok(resp)) => {
            let head = resp
                .head_rev
                .as_deref()
                .map(|r| short_prefix(r, 8))
                .unwrap_or_else(|| "none".to_owned());
            if let Some(ref lease) = resp.lease {
                info!(
                    game = %game_id,
                    device = %device,
                    head = %head,
                    lease = %lease.device,
                    "checkin"
                );
            } else {
                info!(game = %game_id, device = %device, head = %head, "checkin");
            }
            Json(resp).into_response()
        }
        Ok(Err(e)) => {
            error!(game = %game_id, device = %device, reason = %e, "checkin failed");
            json_error(StatusCode::INTERNAL_SERVER_ERROR, e)
        }
        Err(e) => {
            let msg = e.to_string();
            error!(game = %game_id, device = %device, reason = %msg, "checkin task failed");
            json_error(StatusCode::INTERNAL_SERVER_ERROR, msg)
        }
    }
}

async fn acquire_lease(
    State(state): State<Arc<AppState>>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    AxumPath(game_id): AxumPath<String>,
    body: axum::body::Bytes,
) -> Response {
    const EP: &str = "/api/v1/games/{game_id}/lease";
    let ip = peer.ip().to_canonical();
    let auth = match authenticate_api(&state, peer, &headers, EP).await {
        Ok(a) => a,
        Err(r) => return r,
    };
    if let Err(r) = require_json_content_type(&headers, ip, EP) {
        return r;
    }
    if let Err(e) = validate_game_id(&game_id) {
        return log_bad_request(ip, EP, e.to_string());
    }
    let req: AcquireLeaseRequest = match serde_json::from_slice(&body) {
        Ok(v) => v,
        Err(e) => return log_bad_request(ip, EP, format!("invalid JSON: {e}")),
    };
    let device = auth.device.clone();
    let gid = game_id.clone();
    let st = Arc::clone(&state);
    match tokio::task::spawn_blocking(move || {
        st.store
            .acquire_lease(&gid, &auth.device, st.cfg.lease_ttl_secs, req.force)
    })
    .await
    {
        Ok(Ok(AcquireLeaseOutcome::Acquired {
            lease,
            previous_lease,
        })) => {
            if let Some(ref prev) = previous_lease
                && prev.device != device
            {
                warn!(
                    game = %game_id,
                    device = %device,
                    replaced = %prev.device,
                    "lease override"
                );
            } else {
                info!(game = %game_id, device = %device, "lease acquired");
            }
            Json(AcquireLeaseResponse {
                lease,
                previous_lease,
            })
            .into_response()
        }
        Ok(Ok(AcquireLeaseOutcome::Conflict(active))) => {
            warn!(
                game = %game_id,
                device = %device,
                held_by = %active.device,
                "lease conflict"
            );
            json_error(
                StatusCode::CONFLICT,
                format!("lease held by another device ({})", active.device),
            )
        }
        Ok(Err(e)) => {
            error!(game = %game_id, device = %device, reason = %e, "lease acquire failed");
            json_error(StatusCode::INTERNAL_SERVER_ERROR, e)
        }
        Err(e) => {
            let msg = e.to_string();
            error!(game = %game_id, device = %device, reason = %msg, "lease acquire task failed");
            json_error(StatusCode::INTERNAL_SERVER_ERROR, msg)
        }
    }
}

async fn refresh_lease(
    State(state): State<Arc<AppState>>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    AxumPath((game_id, lease_id)): AxumPath<(String, String)>,
) -> Response {
    const EP: &str = "/api/v1/games/{game_id}/lease/{lease_id}";
    let ip = peer.ip().to_canonical();
    let auth = match authenticate_api(&state, peer, &headers, EP).await {
        Ok(a) => a,
        Err(r) => return r,
    };
    if let Err(e) = validate_game_id(&game_id) {
        return log_bad_request(ip, EP, e.to_string());
    }
    let device = auth.device.clone();
    let gid = game_id.clone();
    let st = Arc::clone(&state);
    match tokio::task::spawn_blocking(move || st.store.refresh_lease(&gid, &lease_id, &auth.device))
        .await
    {
        Ok(Ok(true)) => {
            debug!(game = %game_id, device = %device, "lease refreshed");
            StatusCode::NO_CONTENT.into_response()
        }
        Ok(Ok(false)) => {
            warn!(game = %game_id, device = %device, "lease refresh rejected");
            json_error(StatusCode::NOT_FOUND, "lease not found or not owned")
        }
        Ok(Err(e)) => {
            error!(game = %game_id, device = %device, reason = %e, "lease refresh failed");
            json_error(StatusCode::INTERNAL_SERVER_ERROR, e)
        }
        Err(e) => {
            let msg = e.to_string();
            error!(game = %game_id, device = %device, reason = %msg, "lease refresh task failed");
            json_error(StatusCode::INTERNAL_SERVER_ERROR, msg)
        }
    }
}

async fn release_lease(
    State(state): State<Arc<AppState>>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    AxumPath((game_id, lease_id)): AxumPath<(String, String)>,
) -> Response {
    const EP: &str = "/api/v1/games/{game_id}/lease/{lease_id}";
    let ip = peer.ip().to_canonical();
    let auth = match authenticate_api(&state, peer, &headers, EP).await {
        Ok(a) => a,
        Err(r) => return r,
    };
    if let Err(e) = validate_game_id(&game_id) {
        return log_bad_request(ip, EP, e.to_string());
    }
    let device = auth.device.clone();
    let gid = game_id.clone();
    let st = Arc::clone(&state);
    match tokio::task::spawn_blocking(move || st.store.release_lease(&gid, &lease_id, &auth.device))
        .await
    {
        Ok(Ok(deleted)) => {
            if deleted {
                info!(game = %game_id, device = %device, "lease released");
            } else {
                debug!(game = %game_id, device = %device, "lease already absent");
            }
            StatusCode::NO_CONTENT.into_response()
        }
        Ok(Err(e)) => {
            error!(game = %game_id, device = %device, reason = %e, "lease release failed");
            json_error(StatusCode::INTERNAL_SERVER_ERROR, e)
        }
        Err(e) => {
            let msg = e.to_string();
            error!(game = %game_id, device = %device, reason = %msg, "lease release task failed");
            json_error(StatusCode::INTERNAL_SERVER_ERROR, msg)
        }
    }
}

async fn missing_blobs(
    State(state): State<Arc<AppState>>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    body: axum::body::Bytes,
) -> Response {
    const EP: &str = "/api/v1/blobs/missing";
    let ip = peer.ip().to_canonical();
    let auth = match authenticate_api(&state, peer, &headers, EP).await {
        Ok(a) => a,
        Err(r) => return r,
    };
    if let Err(r) = require_json_content_type(&headers, ip, EP) {
        return r;
    }
    let req: MissingBlobsRequest = match serde_json::from_slice(&body) {
        Ok(v) => v,
        Err(e) => return log_bad_request(ip, EP, format!("invalid JSON: {e}")),
    };
    if req.hashes.len() > MAX_MISSING_BLOBS_BATCH {
        return log_bad_request(
            ip,
            EP,
            format!("batch exceeds limit of {MAX_MISSING_BLOBS_BATCH} hashes"),
        );
    }
    for h in &req.hashes {
        if let Err(e) = validate_sha256(h) {
            return log_bad_request(ip, EP, e.to_string());
        }
    }

    let checked = req.hashes.len();
    let st = Arc::clone(&state);
    match tokio::task::spawn_blocking(move || -> Result<Vec<String>, String> {
        let _lock = st.store.lock_shared()?;
        let mut missing = Vec::new();
        for hash in req.hashes {
            let p = blob_path(st.store.data_dir(), &hash)?;
            if p.is_file() {
                // Touch mtime so GC cannot collect reused blobs before commit.
                let _ = touch_blob_mtime(&p);
            } else {
                missing.push(hash);
            }
        }
        Ok(missing)
    })
    .await
    {
        Ok(Ok(missing)) => {
            if !missing.is_empty() {
                info!(
                    device = %auth.device,
                    checked,
                    missing = missing.len(),
                    "blobs check"
                );
            } else {
                debug!(device = %auth.device, checked, missing = 0usize, "blobs check");
            }
            Json(MissingBlobsResponse { missing }).into_response()
        }
        Ok(Err(e)) => {
            error!(device = %auth.device, reason = %e, "blobs check failed");
            json_error(StatusCode::INTERNAL_SERVER_ERROR, e)
        }
        Err(e) => {
            let msg = e.to_string();
            error!(device = %auth.device, reason = %msg, "blobs check task failed");
            json_error(StatusCode::INTERNAL_SERVER_ERROR, msg)
        }
    }
}

async fn put_blob(
    State(state): State<Arc<AppState>>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    AxumPath(sha256): AxumPath<String>,
    body: Body,
) -> Response {
    const EP: &str = "/api/v1/blobs/{sha256}";
    let ip = peer.ip().to_canonical();
    let auth = match authenticate_api(&state, peer, &headers, EP).await {
        Ok(a) => a,
        Err(r) => return r,
    };
    if let Err(e) = validate_sha256(&sha256) {
        return log_bad_request(ip, EP, e.to_string());
    }
    let short_sha = short_prefix(&sha256, 12);

    let content_length = headers
        .get(header::CONTENT_LENGTH)
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.trim().parse::<u64>().ok());
    if let Some(cl) = content_length
        && cl > state.cfg.max_blob_bytes
    {
        let msg = format!(
            "blob exceeds max size of {} bytes",
            state.cfg.max_blob_bytes
        );
        warn!(
            device = %auth.device,
            sha = %short_sha,
            status = 413u16,
            reason = %msg,
            "blob upload rejected"
        );
        return json_error(StatusCode::PAYLOAD_TOO_LARGE, msg);
    }

    let Ok(_permit) = state.upload_sem.acquire().await else {
        error!(
            device = %auth.device,
            sha = %short_sha,
            status = 503u16,
            reason = "upload limiter closed",
            "blob upload failed"
        );
        return json_error(StatusCode::SERVICE_UNAVAILABLE, "upload limiter closed");
    };

    let final_path = match blob_path(state.store.data_dir(), &sha256) {
        Ok(p) => p,
        Err(e) => return log_bad_request(ip, EP, e),
    };

    // Hold shared GC lock during fast-path existence check + mtime touch so
    // concurrent GC cannot unlink the blob right before we return 200 OK.
    let st_fast = Arc::clone(&state);
    let p_fast = final_path.clone();
    match tokio::task::spawn_blocking(move || -> Result<bool, String> {
        let _lock = st_fast.store.lock_shared()?;
        if std::fs::symlink_metadata(&p_fast).is_ok_and(|m| m.is_file()) {
            let _ = touch_blob_mtime(&p_fast);
            return Ok(true);
        }
        Ok(false)
    })
    .await
    {
        Ok(Ok(true)) => {
            debug!(
                device = %auth.device,
                sha = %short_sha,
                existed = true,
                "blob stored"
            );
            return StatusCode::OK.into_response();
        }
        Ok(Ok(false)) => {}
        Ok(Err(e)) => {
            error!(device = %auth.device, sha = %short_sha, status = 500u16, reason = %e, "blob upload failed");
            return json_error(StatusCode::INTERNAL_SERVER_ERROR, e);
        }
        Err(e) => {
            let msg = e.to_string();
            error!(device = %auth.device, sha = %short_sha, status = 500u16, reason = %msg, "blob upload failed");
            return json_error(StatusCode::INTERNAL_SERVER_ERROR, msg);
        }
    }

    let mut reservation = UploadReservation::new(Arc::clone(&state), content_length.unwrap_or(0));

    let min_free = state.cfg.min_free_bytes;
    if min_free > 0 {
        let data_dir = state.store.data_dir().to_path_buf();
        let needed = min_free.saturating_add(state.reserved_upload_bytes.load(Ordering::Relaxed));
        let space_ok =
            tokio::task::spawn_blocking(move || check_free_space(&data_dir, needed)).await;
        match space_ok {
            Ok(Ok(())) => {}
            Ok(Err(e)) => {
                error!(device = %auth.device, sha = %short_sha, status = 507u16, reason = %e, "blob upload failed");
                return json_error(StatusCode::INSUFFICIENT_STORAGE, e);
            }
            Err(e) => {
                let msg = e.to_string();
                error!(device = %auth.device, sha = %short_sha, status = 500u16, reason = %msg, "blob upload failed");
                return json_error(StatusCode::INTERNAL_SERVER_ERROR, msg);
            }
        }
    }

    let tmp_path = tmp_dir(state.store.data_dir()).join(Uuid::new_v4().to_string());
    let mut guard = TempFileGuard::new(tmp_path.clone());
    let mut file = match File::create(&tmp_path).await {
        Ok(f) => f,
        Err(e) => {
            let msg = format!("tmp create: {e}");
            error!(device = %auth.device, sha = %short_sha, status = 500u16, reason = %msg, "blob upload failed");
            return json_error(StatusCode::INTERNAL_SERVER_ERROR, msg);
        }
    };

    let mut hasher = Sha256::new();
    let mut written: u64 = 0;
    let mut next_space_check: u64 = SPACE_RECHECK_INTERVAL_BYTES;
    let mut stream = body.into_data_stream();

    while let Some(chunk_res) =
        match tokio::time::timeout(UPLOAD_CHUNK_TIMEOUT, stream.next()).await {
            Ok(opt) => opt,
            Err(_) => {
                warn!(
                    device = %auth.device,
                    sha = %short_sha,
                    status = 408u16,
                    reason = "upload stream stalled",
                    "blob upload rejected"
                );
                return json_error(StatusCode::REQUEST_TIMEOUT, "upload stream stalled");
            }
        }
    {
        let chunk = match chunk_res {
            Ok(c) => c,
            Err(e) => {
                let msg = format!("body stream error: {e}");
                warn!(
                    device = %auth.device,
                    sha = %short_sha,
                    status = 400u16,
                    reason = %msg,
                    "blob upload rejected"
                );
                return json_error(StatusCode::BAD_REQUEST, msg);
            }
        };
        let chunk_len = chunk.len() as u64;
        written = written.saturating_add(chunk_len);
        if written > state.cfg.max_blob_bytes {
            let msg = format!(
                "blob exceeds max size of {} bytes",
                state.cfg.max_blob_bytes
            );
            warn!(
                device = %auth.device,
                sha = %short_sha,
                status = 413u16,
                reason = %msg,
                "blob upload rejected"
            );
            return json_error(StatusCode::PAYLOAD_TOO_LARGE, msg);
        }
        hasher.update(&chunk);
        if let Err(e) = file.write_all(&chunk).await {
            let msg = format!("write failed: {e}");
            error!(device = %auth.device, sha = %short_sha, status = 500u16, reason = %msg, "blob upload failed");
            return json_error(StatusCode::INTERNAL_SERVER_ERROR, msg);
        }
        reservation.consume(chunk_len);

        if min_free > 0 && written >= next_space_check {
            next_space_check = written.saturating_add(SPACE_RECHECK_INTERVAL_BYTES);
            let data_dir = state.store.data_dir().to_path_buf();
            let needed =
                min_free.saturating_add(state.reserved_upload_bytes.load(Ordering::Relaxed));
            match tokio::task::spawn_blocking(move || check_free_space(&data_dir, needed)).await {
                Ok(Ok(())) => {}
                Ok(Err(e)) => {
                    error!(device = %auth.device, sha = %short_sha, status = 507u16, reason = %e, "blob upload failed");
                    return json_error(StatusCode::INSUFFICIENT_STORAGE, e);
                }
                Err(e) => {
                    let msg = e.to_string();
                    error!(device = %auth.device, sha = %short_sha, status = 500u16, reason = %msg, "blob upload failed");
                    return json_error(StatusCode::INTERNAL_SERVER_ERROR, msg);
                }
            }
        }
    }

    if let Err(e) = file.sync_all().await {
        let msg = format!("fsync failed: {e}");
        error!(device = %auth.device, sha = %short_sha, status = 500u16, reason = %msg, "blob upload failed");
        return json_error(StatusCode::INTERNAL_SERVER_ERROR, msg);
    }
    drop(file);

    let computed = hex_encode(&hasher.finalize());
    if computed != sha256 {
        let msg = format!("sha256 mismatch: expected {sha256}, got {computed}");
        warn!(
            device = %auth.device,
            sha = %short_sha,
            status = 400u16,
            reason = %msg,
            "blob upload rejected"
        );
        return json_error(StatusCode::BAD_REQUEST, msg);
    }

    let st_rename = Arc::clone(&state);
    let tmp_for_rename = tmp_path.clone();
    let dst = final_path.clone();
    let rename_res = tokio::task::spawn_blocking(move || -> Result<(), String> {
        // Hold shared GC lock across final publish so GC cannot scan a half-published blob.
        let _lock = st_rename.store.lock_shared()?;
        let parent = dst.parent().ok_or("blob path missing shard dir")?;
        std::fs::create_dir_all(parent).map_err(|e| format!("mkdir shard: {e}"))?;
        std::fs::rename(&tmp_for_rename, &dst).map_err(|e| format!("rename blob: {e}"))?;
        fsync_dir(parent).map_err(|e| format!("fsync shard: {e}"))?;
        Ok(())
    })
    .await;

    match rename_res {
        Ok(Ok(())) => {
            guard.disarm();
            debug!(
                device = %auth.device,
                sha = %short_sha,
                bytes = written,
                existed = false,
                "blob stored"
            );
            StatusCode::OK.into_response()
        }
        Ok(Err(e)) => {
            error!(device = %auth.device, sha = %short_sha, status = 500u16, reason = %e, "blob upload failed");
            json_error(StatusCode::INTERNAL_SERVER_ERROR, e)
        }
        Err(e) => {
            let msg = e.to_string();
            error!(device = %auth.device, sha = %short_sha, status = 500u16, reason = %msg, "blob upload failed");
            json_error(StatusCode::INTERNAL_SERVER_ERROR, msg)
        }
    }
}

async fn get_blob(
    State(state): State<Arc<AppState>>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    AxumPath(sha256): AxumPath<String>,
) -> Response {
    const EP: &str = "/api/v1/blobs/{sha256}";
    let ip = peer.ip().to_canonical();
    let auth = match authenticate_api(&state, peer, &headers, EP).await {
        Ok(a) => a,
        Err(r) => return r,
    };
    let path = match blob_path(state.store.data_dir(), &sha256) {
        Ok(p) => p,
        Err(e) => return log_bad_request(ip, EP, e),
    };
    let short_sha = short_prefix(&sha256, 12);
    let file = match File::open(&path).await {
        Ok(f) => f,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            warn!(
                device = %auth.device,
                sha = %short_sha,
                status = 404u16,
                reason = "blob not found",
                "blob download rejected"
            );
            return json_error(StatusCode::NOT_FOUND, "blob not found");
        }
        Err(e) => {
            let msg = e.to_string();
            error!(device = %auth.device, sha = %short_sha, status = 500u16, reason = %msg, "blob open failed");
            return json_error(StatusCode::INTERNAL_SERVER_ERROR, msg);
        }
    };
    let meta = match file.metadata().await {
        Ok(m) => m,
        Err(e) => {
            let msg = e.to_string();
            error!(device = %auth.device, sha = %short_sha, status = 500u16, reason = %msg, "blob stat failed");
            return json_error(StatusCode::INTERNAL_SERVER_ERROR, msg);
        }
    };

    debug!(
        device = %auth.device,
        sha = %short_sha,
        bytes = meta.len(),
        "blob served"
    );

    let dev_stream = auth.device;
    let sha_stream = short_sha;
    let stream = futures_util::stream::try_unfold(
        (file, dev_stream, sha_stream),
        |(mut f, dev, sha)| async move {
            let mut buf = vec![0u8; 64 * 1024];
            match f.read(&mut buf).await {
                Ok(0) => Ok::<_, std::io::Error>(None),
                Ok(n) => {
                    buf.truncate(n);
                    Ok(Some((bytes::Bytes::from(buf), (f, dev, sha))))
                }
                Err(e) => {
                    error!(device = %dev, sha = %sha, reason = %e, "blob stream read failed");
                    Err(e)
                }
            }
        },
    );

    Response::builder()
        .status(StatusCode::OK)
        .header(header::CONTENT_TYPE, "application/octet-stream")
        .header(header::CONTENT_LENGTH, meta.len())
        .header(header::ETAG, format!("\"{sha256}\""))
        .body(Body::from_stream(stream))
        .unwrap_or_else(|_| StatusCode::INTERNAL_SERVER_ERROR.into_response())
}

async fn commit_revision(
    State(state): State<Arc<AppState>>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    AxumPath(game_id): AxumPath<String>,
    body: axum::body::Bytes,
) -> Response {
    const EP: &str = "/api/v1/games/{game_id}/commit";
    let ip = peer.ip().to_canonical();
    let auth = match authenticate_api(&state, peer, &headers, EP).await {
        Ok(a) => a,
        Err(r) => return r,
    };
    if let Err(r) = require_json_content_type(&headers, ip, EP) {
        return r;
    }
    if let Err(e) = validate_game_id(&game_id) {
        return log_bad_request(ip, EP, e.to_string());
    }
    let req: CommitRequest = match serde_json::from_slice(&body) {
        Ok(v) => v,
        Err(e) => return log_bad_request(ip, EP, format!("invalid JSON: {e}")),
    };
    if let Err(e) = validate_manifest_rules_consistency(&req.manifest) {
        return log_bad_request(ip, EP, e);
    }
    if let Err(e) = validate_message(req.message.as_deref()) {
        return log_bad_request(ip, EP, e.to_string());
    }

    let device = auth.device.clone();
    let gid = game_id.clone();
    let files = req.manifest.files.len();
    let bytes = req.manifest.total_bytes();
    let msg_for_log = req.message.clone().unwrap_or_default();
    let expected_for_log = req
        .expected_parent_rev
        .as_deref()
        .map(|r| short_prefix(r, 8))
        .unwrap_or_else(|| "none".to_owned());

    let st = Arc::clone(&state);
    match tokio::task::spawn_blocking(move || {
        st.store.commit_revision(
            &gid,
            &auth.device,
            req.expected_parent_rev.as_deref(),
            &req.manifest,
            req.message.as_deref(),
            st.cfg.max_games,
        )
    })
    .await
    {
        Ok(Ok(CommitOutcome::Committed { rev_id, repo_id })) => {
            if msg_for_log.is_empty() {
                info!(
                    game = %game_id,
                    device = %device,
                    rev = %rev_id,
                    files,
                    bytes,
                    "commit"
                );
            } else {
                info!(
                    game = %game_id,
                    device = %device,
                    rev = %rev_id,
                    files,
                    bytes,
                    msg = %msg_for_log,
                    "commit"
                );
            }
            Json(CommitResponse { rev_id, repo_id }).into_response()
        }
        Ok(Ok(CommitOutcome::Conflict(conflict))) => {
            let CommitConflict {
                current_head_rev,
                current_head,
                current_manifest,
            } = *conflict;
            let head = current_head_rev
                .as_deref()
                .map(|r| short_prefix(r, 8))
                .unwrap_or_else(|| "none".to_owned());
            warn!(
                game = %game_id,
                device = %device,
                expected = %expected_for_log,
                head = %head,
                "commit conflict"
            );
            (
                StatusCode::CONFLICT,
                Json(ConflictErrorResponse {
                    error: "conflict: server head advanced".into(),
                    current_head_rev,
                    current_head,
                    current_manifest,
                }),
            )
                .into_response()
        }
        Ok(Ok(CommitOutcome::MissingBlobs(missing_blobs))) => {
            warn!(
                game = %game_id,
                device = %device,
                missing = missing_blobs.len(),
                "commit missing blobs"
            );
            (
                StatusCode::UNPROCESSABLE_ENTITY,
                Json(MissingBlobsErrorResponse {
                    error: "missing blobs on server".into(),
                    missing_blobs,
                }),
            )
                .into_response()
        }
        Ok(Ok(CommitOutcome::RulesMismatch(msg))) => {
            warn!(
                game = %game_id,
                device = %device,
                status = 412u16,
                reason = %msg,
                "commit rules mismatch"
            );
            json_error(StatusCode::PRECONDITION_FAILED, msg)
        }
        Ok(Ok(CommitOutcome::LimitExceeded(msg))) => {
            warn!(
                game = %game_id,
                device = %device,
                reason = %msg,
                "commit limit exceeded"
            );
            json_error(StatusCode::FORBIDDEN, msg)
        }
        Ok(Err(e)) => {
            error!(game = %game_id, device = %device, reason = %e, "commit failed");
            json_error(StatusCode::INTERNAL_SERVER_ERROR, e)
        }
        Err(e) => {
            let msg = e.to_string();
            error!(game = %game_id, device = %device, reason = %msg, "commit task failed");
            json_error(StatusCode::INTERNAL_SERVER_ERROR, msg)
        }
    }
}

async fn upload_conflict(
    State(state): State<Arc<AppState>>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    AxumPath(game_id): AxumPath<String>,
    body: axum::body::Bytes,
) -> Response {
    const EP: &str = "/api/v1/games/{game_id}/conflicts";
    let ip = peer.ip().to_canonical();
    let auth = match authenticate_api(&state, peer, &headers, EP).await {
        Ok(a) => a,
        Err(r) => return r,
    };
    if let Err(r) = require_json_content_type(&headers, ip, EP) {
        return r;
    }
    if let Err(e) = validate_game_id(&game_id) {
        return log_bad_request(ip, EP, e.to_string());
    }
    let req: ConflictUploadRequest = match serde_json::from_slice(&body) {
        Ok(v) => v,
        Err(e) => return log_bad_request(ip, EP, format!("invalid JSON: {e}")),
    };
    if let Err(e) = validate_manifest_rules_consistency(&req.manifest) {
        return log_bad_request(ip, EP, e);
    }
    if let Err(e) = validate_message(req.message.as_deref()) {
        return log_bad_request(ip, EP, e.to_string());
    }

    let device = auth.device.clone();
    let gid = game_id.clone();
    let files = req.manifest.files.len();
    let bytes = req.manifest.total_bytes();
    let msg_for_log = req.message.clone().unwrap_or_default();

    let st = Arc::clone(&state);
    match tokio::task::spawn_blocking(move || {
        st.store.upload_conflict(
            &gid,
            &auth.device,
            req.base_rev.as_deref(),
            &req.manifest,
            req.message.as_deref(),
            ConflictLimits {
                max_games: st.cfg.max_games,
                max_per_game_device: st.cfg.max_conflicts_per_game_device,
            },
        )
    })
    .await
    {
        Ok(Ok(ConflictUploadOutcome::Stored {
            rev_id,
            deduplicated,
        })) => {
            if deduplicated {
                debug!(
                    game = %game_id,
                    device = %device,
                    rev = %rev_id,
                    deduplicated = true,
                    "conflict deduplicated"
                );
            } else if msg_for_log.is_empty() {
                warn!(
                    game = %game_id,
                    device = %device,
                    rev = %rev_id,
                    files,
                    bytes,
                    "conflict"
                );
            } else {
                warn!(
                    game = %game_id,
                    device = %device,
                    rev = %rev_id,
                    files,
                    bytes,
                    msg = %msg_for_log,
                    "conflict"
                );
            }
            Json(ConflictUploadResponse {
                rev_id,
                deduplicated,
            })
            .into_response()
        }
        Ok(Ok(ConflictUploadOutcome::MissingBlobs(missing_blobs))) => {
            warn!(
                game = %game_id,
                device = %device,
                missing = missing_blobs.len(),
                "conflict missing blobs"
            );
            (
                StatusCode::UNPROCESSABLE_ENTITY,
                Json(MissingBlobsErrorResponse {
                    error: "missing blobs on server".into(),
                    missing_blobs,
                }),
            )
                .into_response()
        }
        Ok(Ok(ConflictUploadOutcome::RulesMismatch(msg))) => {
            warn!(
                game = %game_id,
                device = %device,
                status = 412u16,
                reason = %msg,
                "conflict rules mismatch"
            );
            json_error(StatusCode::PRECONDITION_FAILED, msg)
        }
        Ok(Ok(ConflictUploadOutcome::LimitExceeded(msg))) => {
            warn!(
                game = %game_id,
                device = %device,
                reason = %msg,
                "conflict limit exceeded"
            );
            json_error(StatusCode::FORBIDDEN, msg)
        }
        Ok(Err(e)) => {
            error!(game = %game_id, device = %device, reason = %e, "conflict upload failed");
            json_error(StatusCode::INTERNAL_SERVER_ERROR, e)
        }
        Err(e) => {
            let msg = e.to_string();
            error!(game = %game_id, device = %device, reason = %msg, "conflict upload task failed");
            json_error(StatusCode::INTERNAL_SERVER_ERROR, msg)
        }
    }
}

async fn list_revisions(
    State(state): State<Arc<AppState>>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    AxumPath(game_id): AxumPath<String>,
    Query(query): Query<RevisionsQuery>,
) -> Response {
    const EP: &str = "/api/v1/games/{game_id}/revisions";
    let ip = peer.ip().to_canonical();
    let auth = match authenticate_api(&state, peer, &headers, EP).await {
        Ok(a) => a,
        Err(r) => return r,
    };
    if let Err(e) = validate_game_id(&game_id) {
        return log_bad_request(ip, EP, e.to_string());
    }
    let gid = game_id.clone();
    let st = Arc::clone(&state);
    match tokio::task::spawn_blocking(move || st.store.list_revisions(&gid, query.limit)).await {
        Ok(Ok(revisions)) => {
            debug!(
                game = %game_id,
                device = %auth.device,
                count = revisions.len(),
                "revisions listed"
            );
            Json(RevisionsListResponse { revisions }).into_response()
        }
        Ok(Err(e)) => {
            error!(game = %game_id, device = %auth.device, reason = %e, "list revisions failed");
            json_error(StatusCode::INTERNAL_SERVER_ERROR, e)
        }
        Err(e) => {
            let msg = e.to_string();
            error!(game = %game_id, device = %auth.device, reason = %msg, "list revisions task failed");
            json_error(StatusCode::INTERNAL_SERVER_ERROR, msg)
        }
    }
}

async fn get_revision(
    State(state): State<Arc<AppState>>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    AxumPath((game_id, rev_id)): AxumPath<(String, String)>,
) -> Response {
    const EP: &str = "/api/v1/games/{game_id}/revisions/{rev_id}";
    let ip = peer.ip().to_canonical();
    let auth = match authenticate_api(&state, peer, &headers, EP).await {
        Ok(a) => a,
        Err(r) => return r,
    };
    if let Err(e) = validate_game_id(&game_id) {
        return log_bad_request(ip, EP, e.to_string());
    }
    let gid = game_id.clone();
    let rid = rev_id.clone();
    let st = Arc::clone(&state);
    match tokio::task::spawn_blocking(move || st.store.get_revision(&gid, &rid)).await {
        Ok(Ok(Some(detail))) => {
            info!(
                game = %game_id,
                device = %auth.device,
                rev = %rev_id,
                "revision fetched"
            );
            Json(detail).into_response()
        }
        Ok(Ok(None)) => {
            warn!(
                game = %game_id,
                device = %auth.device,
                rev = %rev_id,
                "revision not found"
            );
            json_error(StatusCode::NOT_FOUND, "revision not found")
        }
        Ok(Err(e)) => {
            error!(game = %game_id, device = %auth.device, rev = %rev_id, reason = %e, "get revision failed");
            json_error(StatusCode::INTERNAL_SERVER_ERROR, e)
        }
        Err(e) => {
            let msg = e.to_string();
            error!(game = %game_id, device = %auth.device, rev = %rev_id, reason = %msg, "get revision task failed");
            json_error(StatusCode::INTERNAL_SERVER_ERROR, msg)
        }
    }
}
