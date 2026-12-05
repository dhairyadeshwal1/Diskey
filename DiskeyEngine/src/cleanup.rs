use std::collections::BTreeSet;
use std::fs::File;
use std::io::{self, Write};
use std::os::fd::OwnedFd;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use rustix::fs::{self, FileType, FlockOperation, Mode, OFlags, RenameFlags};
use serde::{Deserialize, Serialize};

use crate::filesystem::{Root, identity, valid_relative};
use crate::snapshot::{TreeSnapshot, capture};
use crate::*;

const RECOVERY: &str = "Library/Application Support/DiskeyEngine/Recovery";
static SEQUENCE: AtomicU64 = AtomicU64::new(0);

pub struct ScanSession {
    report: ScanReport,
    options: ScanOptions,
    home_identity: FileIdentity,
    permits_cleanup: bool,
}

pub struct CleanupPlan {
    items: Vec<PlannedItem>,
    options: ScanOptions,
    home_identity: FileIdentity,
    created: Instant,
}

struct PlannedItem {
    candidate: Candidate,
    relative: PathBuf,
    snapshot: TreeSnapshot,
    parents: Vec<FileIdentity>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RecoveryItem {
    pub id: String,
    pub original: PathBuf,
    pub stored: PathBuf,
    pub state: String,
    pub created_at: u64,
    pub identity: FileIdentity,
    pub tree_digest: Vec<u8>,
    pub home_identity: FileIdentity,
    pub parent_identities: Vec<FileIdentity>,
    pub detail: String,
}

#[derive(Debug, Serialize)]
pub struct CleanupReceipt {
    pub items: Vec<RecoveryItem>,
    pub interrupted: bool,
}

impl DiskeyEngine {
    pub fn session(
        &self,
        options: &ScanOptions,
        provider: &dyn NativeProvider,
        cancellation: Cancellation,
    ) -> io::Result<ScanSession> {
        let root = Root::open(&options.home)?;
        let home_identity = identity(&fs::fstat(&root.fd)?);
        let mut options = options.clone();
        options.home = root.path;
        let report = self.scan_with_native(&options, cancellation, provider)?;
        Ok(ScanSession {
            report,
            options,
            home_identity,
            permits_cleanup: self.permits_cleanup,
        })
    }

    pub fn recovery_items(home: &Path) -> io::Result<Vec<RecoveryItem>> {
        let root = Root::open(home)?;
        let store = Store::open(&root)?;
        store.list(&root)
    }

    pub fn restore(home: &Path, id: &str) -> io::Result<RecoveryItem> {
        validate_id(id)?;
        let root = Root::open(home)?;
        let store = Store::open(&root)?;
        let mut item = store.read(&root, id)?;
        validate_record(&root, &item)?;
        if item.state == "restored" {
            return Err(io::Error::other("Item is already restored"));
        }
        let parent = open_parent(&root, &item.original)?;
        if let Some(expected) = item.parent_identities.last()
            && !same_file(&identity(&fs::fstat(&parent)?), expected)
        {
            return Err(io::Error::other(
                "Original parent was replaced; recovery was preserved",
            ));
        }
        if !same_parents(&ancestors(&root, &item.original)?, &item.parent_identities) {
            return Err(io::Error::other(
                "Original parent changed; recovery was preserved",
            ));
        }
        let staged = root.open_dir(&item.stored)?;
        if !same_file(&identity(&fs::fstat(&staged)?), &item.identity) {
            return Err(io::Error::other("Recovery item identity changed"));
        }
        let staged_parent = open_parent(&root, &item.stored)?;
        item.state = "restoring".into();
        store.write(&item)?;
        fs::renameat_with(
            &staged_parent,
            item.stored.file_name().unwrap(),
            &parent,
            item.original.file_name().unwrap(),
            RenameFlags::NOREPLACE,
        )?;
        fs::fsync(&parent)?;
        fs::fsync(&staged_parent)?;
        item.state = "restored".into();
        item.detail = "Restored without replacing an existing item".into();
        store.write(&item)?;
        Ok(item)
    }

    pub fn trash_recovery(
        home: &Path,
        id: &str,
        provider: &dyn TrashProvider,
        cancellation: Cancellation,
    ) -> io::Result<RecoveryItem> {
        let root = Root::open(home)?;
        let store = Store::open(&root)?;
        let mut item = store.read(&root, id)?;
        if item.state != "quarantined" {
            return Err(io::Error::other(
                "Only verified quarantined items can move to Trash",
            ));
        }
        let staged = root.open_dir(&item.stored)?;
        if !same_file(&identity(&fs::fstat(&staged)?), &item.identity) {
            return Err(io::Error::other("Recovery item changed"));
        }
        let current = capture(&root, &item.stored, &ScanLimits::default(), &cancellation)?;
        if current.digest != item.tree_digest {
            item.state = "recovery_required".into();
            item.detail =
                "Contents changed in recovery storage; preserved for inspection or restore".into();
            store.write(&item)?;
            return Err(io::Error::other(item.detail));
        }
        if cancellation.is_cancelled() {
            return Err(io::Error::other("Trash cancelled"));
        }
        item.state = "trashing".into();
        store.write(&item)?;
        match provider.trash(
            &root.path,
            &root.path.join(&item.stored),
            &item.identity,
            &cancellation,
        ) {
            Ok(path) => {
                let relative = path.strip_prefix(&root.path).map_err(io::Error::other)?;
                if !valid_trash_path(relative, id) {
                    return Err(io::Error::other(
                        "Unexpected native Trash location; recovery journal retained",
                    ));
                }
                let moved = root.open_dir(relative)?;
                if !same_file(&identity(&fs::fstat(&moved)?), &item.identity) {
                    return Err(io::Error::other(
                        "Native Trash identity mismatch; recovery journal retained",
                    ));
                }
                item.stored = relative.to_owned();
                item.state = "trashed".into();
                item.detail = "Moved to macOS Trash. Space is reclaimed only after Trash is emptied; DiskeyEngine does not empty it.".into();
                store.write(&item)?;
                Ok(item)
            }
            Err(error) => Err(io::Error::other(format!(
                "Native Trash did not confirm completion: {error}. Refresh recovery to reconcile the journal."
            ))),
        }
    }
}

impl ScanSession {
    pub fn report(&self) -> &ScanReport {
        &self.report
    }

    pub fn prepare(
        &self,
        indices: &[usize],
        provider: &dyn NativeProvider,
        cancellation: Cancellation,
    ) -> io::Result<CleanupPlan> {
        if !self.permits_cleanup {
            return Err(io::Error::other("Custom catalogs cannot authorize cleanup"));
        }
        if indices.is_empty()
            || indices.len() > 200
            || indices.iter().collect::<BTreeSet<_>>().len() != indices.len()
        {
            return Err(io::Error::other("Select 1–200 distinct candidates"));
        }
        let root = Root::open(&self.options.home)?;
        if !same_file(&identity(&fs::fstat(&root.fd)?), &self.home_identity) {
            return Err(io::Error::other("Home directory was replaced"));
        }
        let fresh =
            DiskeyEngine::new()?.scan_with_native(&self.options, cancellation.clone(), provider)?;
        validate_report(&fresh)?;
        let mut items = Vec::new();
        for index in indices {
            let selected = self
                .report
                .candidates
                .get(*index)
                .ok_or_else(|| io::Error::other("Unknown selection"))?;
            let candidate = fresh
                .candidates
                .iter()
                .find(|c| c.path == selected.path && c.rule_id == selected.rule_id)
                .ok_or_else(|| io::Error::other("Candidate no longer matches; scan again"))?;
            eligible(candidate)?;
            if !same_file(&candidate.identity, &selected.identity) {
                return Err(io::Error::other(
                    "Selected directory was replaced; scan again",
                ));
            }
            let relative = candidate
                .path
                .strip_prefix(&root.path)
                .map_err(io::Error::other)?
                .to_owned();
            if !valid_relative(&relative) || crate::discovery::protected(&relative) {
                return Err(io::Error::other("Protected cleanup path"));
            }
            let snapshot = capture(&root, &relative, &self.options.limits, &cancellation)?;
            if snapshot.identity != candidate.identity {
                return Err(io::Error::other("Candidate changed while preparing"));
            }
            let parents = ancestors(&root, &relative)?;
            let mut candidate = candidate.clone();
            candidate.measurement = snapshot.measurement.clone();
            items.push(PlannedItem {
                candidate,
                relative,
                snapshot,
                parents,
            });
        }
        Ok(CleanupPlan {
            items,
            options: self.options.clone(),
            home_identity: self.home_identity.clone(),
            created: Instant::now(),
        })
    }
}

impl CleanupPlan {
    pub fn candidates(&self) -> impl Iterator<Item = &Candidate> {
        self.items.iter().map(|item| &item.candidate)
    }

    pub fn quarantine(
        self,
        provider: &dyn NativeProvider,
        cancellation: Cancellation,
    ) -> io::Result<CleanupReceipt> {
        if self.created.elapsed() > Duration::from_secs(600) {
            return Err(io::Error::other("Plan expired; review a fresh plan"));
        }
        let root = Root::open(&self.options.home)?;
        if !same_file(&identity(&fs::fstat(&root.fd)?), &self.home_identity) {
            return Err(io::Error::other("Home directory was replaced"));
        }
        let store = Store::open(&root)?;
        let mut receipt = CleanupReceipt {
            items: Vec::new(),
            interrupted: false,
        };
        for item in self.items {
            if cancellation.is_cancelled() {
                receipt.interrupted = true;
                break;
            }
            let id = new_id();
            let mut record = RecoveryItem {
                id: id.clone(),
                original: item.relative.clone(),
                stored: Path::new(RECOVERY).join(format!("{id}.item")),
                state: "prepared".into(),
                created_at: now(),
                identity: item.snapshot.identity.clone(),
                tree_digest: item.snapshot.digest.clone(),
                home_identity: self.home_identity.clone(),
                parent_identities: item.parents.clone(),
                detail: String::new(),
            };
            let result = (|| -> io::Result<()> {
                let request = NativeRequest {
                    paths: Vec::new(),
                    identifiers: item.candidate.owner_bundle_id.iter().cloned().collect(),
                    home: root.path.clone(),
                    known_paths: Vec::new(),
                    activity_only: true,
                };
                let fresh = provider.collect(&request, &cancellation)?;
                if fresh.schema_version != 1
                    || !fresh.processes_complete
                    || (now() as i64).abs_diff(fresh.observed_at) > 30
                    || crate::discovery::activity_with(
                        item.candidate.owner_bundle_id.as_deref(),
                        &item.candidate.activity_process_names,
                        &fresh,
                    ) != Activity::Idle
                {
                    return Err(io::Error::other(
                        "Application activity changed or could not be verified",
                    ));
                }
                if !same_parents(&ancestors(&root, &item.relative)?, &item.parents) {
                    return Err(io::Error::other("Candidate parent was replaced"));
                }
                let parent = open_parent(&root, &item.relative)?;
                if let Some(expected) = item.parents.last()
                    && !same_file(&identity(&fs::fstat(&parent)?), expected)
                {
                    return Err(io::Error::other("Candidate parent changed before opening"));
                }
                let current = capture(&root, &item.relative, &self.options.limits, &cancellation)?;
                if current.identity != item.snapshot.identity
                    || current.digest != item.snapshot.digest
                {
                    return Err(io::Error::other(
                        "Contents changed after review; nothing was moved",
                    ));
                }
                store.write(&record)?;
                if cancellation.is_cancelled() {
                    return Err(io::Error::other("Cleanup cancelled before move"));
                }
                fs::renameat_with(
                    &parent,
                    item.relative.file_name().unwrap(),
                    &store.fd,
                    record.stored.file_name().unwrap(),
                    RenameFlags::NOREPLACE,
                )?;
                record.state = "recovery_required".into();
                fs::fsync(&parent)?;
                fs::fsync(&store.fd)?;
                let moved = capture(&root, &record.stored, &self.options.limits, &cancellation)?;
                if !same_file(&moved.identity, &item.snapshot.identity)
                    || moved.digest != item.snapshot.digest
                {
                    return Err(io::Error::other(
                        "Contents changed during move; preserved for recovery",
                    ));
                }
                record.state = "quarantined".into();
                record.detail = "Moved into recovery storage. Disk space is not reclaimed until the item is removed from recovery storage or Trash.".into();
                store.write(&record)?;
                Ok(())
            })();
            if let Err(error) = result {
                if record.state == "prepared" {
                    record.state = "skipped".into();
                }
                record.detail = error.to_string();
                // A failed receipt write must stop the batch; the pre-move journal remains recoverable.
                store.write(&record)?;
            }
            let stop = record.state == "recovery_required";
            receipt.items.push(record);
            if stop {
                receipt.interrupted = true;
                break;
            }
        }
        Ok(receipt)
    }
}

fn validate_report(report: &ScanReport) -> io::Result<()> {
    if report.cancelled || report.budget_exhausted {
        return Err(io::Error::other("Incomplete scan cannot authorize cleanup"));
    }
    let native = report
        .inventory
        .native
        .as_ref()
        .ok_or_else(|| io::Error::other("Native activity check required"))?;
    if !native.processes_complete || (now() as i64).abs_diff(native.observed_at) > 30 {
        return Err(io::Error::other(
            "Native activity evidence is incomplete or stale",
        ));
    }
    Ok(())
}

fn eligible(candidate: &Candidate) -> io::Result<()> {
    if candidate.kind != CandidateKind::RecognizedCache
        || candidate.risk != Risk::Rebuildable
        || !candidate.measurement.complete
        || candidate.activity != Activity::Idle
    {
        return Err(io::Error::other(
            "Only complete, recognized caches with an idle owner can be quarantined",
        ));
    }
    Ok(())
}

pub(crate) struct Store {
    pub(crate) fd: OwnedFd,
    _lock: OwnedFd,
}

impl Store {
    fn open(root: &Root) -> io::Result<Self> {
        Self::open_at(root, Path::new(RECOVERY))
    }

    pub(crate) fn open_at(root: &Root, path: &Path) -> io::Result<Self> {
        let mut fd = fs::openat(&root.fd, ".", directory_flags(), Mode::empty())?;
        let home = fs::fstat(&fd)?;
        for component in path.components() {
            let name = component.as_os_str();
            match fs::mkdirat(&fd, name, Mode::from_raw_mode(0o700)) {
                Ok(()) => fs::fsync(&fd)?,
                Err(rustix::io::Errno::EXIST) => {}
                Err(error) => return Err(error.into()),
            }
            fd = fs::openat(&fd, name, directory_flags(), Mode::empty())?;
            let stat = fs::fstat(&fd)?;
            if stat.st_dev != home.st_dev || stat.st_uid != home.st_uid || stat.st_mode & 0o022 != 0
            {
                return Err(io::Error::other(
                    "Recovery parents must be owned by the home owner and not writable by others",
                ));
            }
        }
        if fs::fstat(&fd)?.st_mode & 0o077 != 0 {
            return Err(io::Error::other(
                "Recovery directory must be private (0700)",
            ));
        }
        let lock = fs::openat(
            &fd,
            "lock",
            OFlags::RDWR | OFlags::CREATE | OFlags::NOFOLLOW | OFlags::CLOEXEC | OFlags::NONBLOCK,
            Mode::from_raw_mode(0o600),
        )?;
        let stat = fs::fstat(&lock)?;
        if FileType::from_raw_mode(stat.st_mode) != FileType::RegularFile
            || stat.st_nlink != 1
            || stat.st_uid != home.st_uid
            || stat.st_mode & 0o077 != 0
        {
            return Err(io::Error::other("Unsafe recovery lock"));
        }
        fs::flock(&lock, FlockOperation::NonBlockingLockExclusive)?;
        Ok(Self { fd, _lock: lock })
    }

    fn write(&self, item: &RecoveryItem) -> io::Result<()> {
        validate_id(&item.id)?;
        let temporary = format!("{}.tmp", new_id());
        let fd = fs::openat(
            &self.fd,
            &temporary,
            OFlags::WRONLY | OFlags::CREATE | OFlags::EXCL | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::from_raw_mode(0o600),
        )?;
        let mut file = File::from(fd);
        file.write_all(&serde_json::to_vec(item)?)?;
        file.sync_all()?;
        fs::renameat(&self.fd, &temporary, &self.fd, format!("{}.json", item.id))?;
        fs::fsync(&self.fd)?;
        Ok(())
    }

    fn read(&self, root: &Root, id: &str) -> io::Result<RecoveryItem> {
        validate_id(id)?;
        let bytes = root.read_file(&Path::new(RECOVERY).join(format!("{id}.json")), 1024 * 1024)?;
        let mut item: RecoveryItem = serde_json::from_slice(&bytes)?;
        if item.id != id {
            return Err(io::Error::other("Journal identifier mismatch"));
        }
        validate_record(root, &item)?;
        if item.state == "trashing" {
            let mut context = crate::filesystem::ScanContext::new(
                ScanLimits {
                    max_entries: 10_000,
                    ..Default::default()
                },
                Cancellation::default(),
            );
            for path in crate::discovery::children(root, Path::new(".Trash"), &mut context) {
                if valid_trash_path(&path, id)
                    && root
                        .open_dir(&path)
                        .ok()
                        .and_then(|fd| fs::fstat(&fd).ok())
                        .is_some_and(|s| same_file(&identity(&s), &item.identity))
                {
                    item.stored = path;
                    item.state = "trashed".into();
                    self.write(&item)?;
                    break;
                }
            }
        }
        let staged = root
            .open_dir(&item.stored)
            .ok()
            .and_then(|fd| fs::fstat(&fd).ok())
            .map(|s| identity(&s));
        let original = root
            .open_dir(&item.original)
            .ok()
            .and_then(|fd| fs::fstat(&fd).ok())
            .map(|s| identity(&s));
        if staged
            .as_ref()
            .is_some_and(|stamp| same_file(stamp, &item.identity))
        {
            if !matches!(item.state.as_str(), "quarantined" | "trashed") {
                item.state = "recovery_required".into();
            }
        } else if original
            .as_ref()
            .is_some_and(|stamp| same_file(stamp, &item.identity))
            && item.state == "restoring"
        {
            item.state = "restored".into();
        } else if !matches!(item.state.as_str(), "skipped" | "restored") {
            item.state = "unresolved".into();
            item.detail =
                "Recorded recovery item is missing or replaced; no action was taken".into();
        }
        Ok(item)
    }

    fn list(&self, root: &Root) -> io::Result<Vec<RecoveryItem>> {
        let mut context = crate::filesystem::ScanContext::new(
            ScanLimits {
                max_entries: 10_000,
                ..Default::default()
            },
            Cancellation::default(),
        );
        let mut items = Vec::new();
        for file in root.children(Path::new(RECOVERY), &mut context)? {
            if file.extension().is_some_and(|ext| ext == "json") {
                let id = file
                    .file_stem()
                    .and_then(|s| s.to_str())
                    .ok_or_else(|| io::Error::other("Invalid journal name"))?;
                items.push(self.read(root, id)?);
            }
        }
        if context.stopped() {
            return Err(io::Error::other("Recovery listing exceeds limits"));
        }
        items.sort_by(|a, b| {
            b.created_at
                .cmp(&a.created_at)
                .then_with(|| a.id.cmp(&b.id))
        });
        Ok(items)
    }
}

fn validate_record(root: &Root, item: &RecoveryItem) -> io::Result<()> {
    validate_id(&item.id)?;
    if !valid_relative(&item.original)
        || item.tree_digest.len() != 32
        || crate::discovery::protected(&item.original)
        || (item.stored != Path::new(RECOVERY).join(format!("{}.item", item.id))
            && !valid_trash_path(&item.stored, &item.id))
        || !same_file(&identity(&fs::fstat(&root.fd)?), &item.home_identity)
        || item.parent_identities.len() != item.original.components().count() - 1
    {
        return Err(io::Error::other("Invalid recovery record"));
    }
    Ok(())
}

fn open_parent(root: &Root, path: &Path) -> io::Result<OwnedFd> {
    match path.parent().filter(|p| !p.as_os_str().is_empty()) {
        Some(parent) => root.open_dir(parent),
        None => Ok(fs::openat(&root.fd, ".", directory_flags(), Mode::empty())?),
    }
}

fn ancestors(root: &Root, path: &Path) -> io::Result<Vec<FileIdentity>> {
    let mut result = Vec::new();
    let mut relative = PathBuf::new();
    for component in path.parent().unwrap_or(Path::new("")).components() {
        relative.push(component);
        result.push(identity(&fs::fstat(root.open_dir(&relative)?)?));
    }
    Ok(result)
}

fn same_parents(a: &[FileIdentity], b: &[FileIdentity]) -> bool {
    a.len() == b.len() && a.iter().zip(b).all(|(a, b)| same_file(a, b))
}
fn same_file(a: &FileIdentity, b: &FileIdentity) -> bool {
    a.device == b.device && a.inode == b.inode
}
fn directory_flags() -> OFlags {
    OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC
}
fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}
pub(crate) fn new_id() -> String {
    format!(
        "diskey-{:x}-{:x}-{:x}",
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos(),
        std::process::id(),
        SEQUENCE.fetch_add(1, Ordering::Relaxed)
    )
}
fn validate_id(id: &str) -> io::Result<()> {
    if !id.starts_with("diskey-")
        || id.len() > 120
        || !id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
    {
        return Err(io::Error::other("Invalid recovery identifier"));
    }
    Ok(())
}

fn valid_trash_path(path: &Path, id: &str) -> bool {
    valid_relative(path)
        && path.parent() == Some(Path::new(".Trash"))
        && path
            .file_name()
            .and_then(|s| s.to_str())
            .is_some_and(|name| {
                name == format!("{id}.item")
                    || name.starts_with(&format!("{id} "))
                    || name.starts_with(&format!("{id}.item "))
            })
}
