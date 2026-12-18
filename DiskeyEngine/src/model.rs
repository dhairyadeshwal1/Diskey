use std::path::PathBuf;

use serde::{Deserialize, Serialize};

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum IssueKind {
    Unreadable,
    SymbolicLink,
    OtherVolume,
    UnsupportedFile,
    ChangedDuringScan,
    LimitReached,
    InvalidMetadata,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ScanIssue {
    pub path: PathBuf,
    pub kind: IssueKind,
    pub detail: String,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct Measurement {
    pub logical_bytes: u64,
    pub allocated_bytes: u64,
    pub unique_files: u64,
    pub hard_link_aliases: u64,
    pub newest_modified_unix_seconds: Option<i64>,
    pub complete: bool,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct FileIdentity {
    pub device: u64,
    pub inode: u64,
    pub modified_seconds: i64,
    pub modified_nanoseconds: i64,
    pub changed_seconds: i64,
    pub changed_nanoseconds: i64,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum CandidateKind {
    RecognizedCache,
    PossibleAppLeftover,
    AppStorage,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Risk {
    Rebuildable,
    ReviewRequired,
    PersonalData,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Activity {
    Idle,
    Running,
    Unknown,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Evidence {
    pub source: String,
    pub detail: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Candidate {
    pub path: PathBuf,
    pub rule_id: String,
    pub kind: CandidateKind,
    pub owner_bundle_id: Option<String>,
    pub ownership: crate::Ownership,
    pub explanation: String,
    pub consequences: String,
    pub measurement: Measurement,
    pub identity: FileIdentity,
    pub review_required: bool,
    pub selected_by_default: bool,
    pub activity_check_required: bool,
    pub activity: Activity,
    pub activity_process_names: Vec<String>,
    pub risk: Risk,
    pub evidence: Vec<Evidence>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ScanReport {
    pub schema_version: u32,
    pub engine: String,
    pub engine_version: String,
    pub read_only: bool,
    pub home: PathBuf,
    pub inventory: crate::AppInventory,
    pub candidates: Vec<Candidate>,
    pub issues: Vec<ScanIssue>,
    pub omitted_issue_count: u64,
    pub visited_entries: u64,
    pub cancelled: bool,
    pub budget_exhausted: bool,
    pub sizing_note: String,
}
