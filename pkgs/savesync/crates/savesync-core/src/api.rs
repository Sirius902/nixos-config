use serde::{Deserialize, Serialize};

use crate::manifest::Manifest;

pub const CLIENT_HEADER_NAME: &str = "x-savesync-client";
pub const CLIENT_HEADER_VALUE: &str = "1";

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HealthResponse {
    pub status: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WhoamiResponse {
    pub device: String,
    pub repo_id: String,
    pub schema_version: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RevisionSummary {
    pub rev_id: String,
    pub game_id: String,
    pub parent_rev: Option<String>,
    pub kind: String,
    pub device: String,
    pub created_at: i64,
    pub message: Option<String>,
    pub total_bytes: u64,
    pub file_count: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RevisionDetail {
    pub summary: RevisionSummary,
    pub manifest: Manifest,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LeaseInfo {
    pub game_id: String,
    pub device: String,
    pub lease_id: String,
    pub started_at: i64,
    pub refreshed_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GameStateResponse {
    pub repo_id: String,
    pub head_rev: Option<String>,
    pub head: Option<RevisionSummary>,
    pub manifest: Option<Manifest>,
    pub lease: Option<LeaseInfo>,
    #[serde(default)]
    pub your_device: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AcquireLeaseRequest {
    #[serde(default)]
    pub force: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AcquireLeaseResponse {
    pub lease: LeaseInfo,
    pub previous_lease: Option<LeaseInfo>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MissingBlobsRequest {
    pub hashes: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MissingBlobsResponse {
    pub missing: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CommitRequest {
    pub expected_parent_rev: Option<String>,
    pub manifest: Manifest,
    pub message: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CommitResponse {
    pub rev_id: String,
    pub repo_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ConflictErrorResponse {
    pub error: String,
    pub current_head_rev: Option<String>,
    pub current_head: Option<RevisionSummary>,
    pub current_manifest: Option<Manifest>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MissingBlobsErrorResponse {
    pub error: String,
    pub missing_blobs: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ConflictUploadRequest {
    pub base_rev: Option<String>,
    pub manifest: Manifest,
    pub message: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ConflictUploadResponse {
    pub rev_id: String,
    pub deduplicated: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RevisionsListResponse {
    pub revisions: Vec<RevisionSummary>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ErrorResponse {
    pub error: String,
}
