use super::*;
use crate::TrashProvider;
use crate::cleanup::{Store, new_id};
use rustix::fs::{AtFlags, Mode, OFlags, RenameFlags};
use std::fs::File;
use std::io::Write;
use std::os::fd::OwnedFd;
use std::time::{SystemTime, UNIX_EPOCH};

const RECOVERY: &str = "Library/Application Support/DiskeyEngine/UninstallRecovery";

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct UninstallRecord {
    pub id: String,
    pub batch: String,
    pub app_name: String,
    pub original: PathBuf,
    pub stored: PathBuf,
    pub state: String,
    pub detail: String,
    pub created_at: u64,
    root: PathBuf,
    relative: PathBuf,
    home_identity: FileIdentity,
    root_identity: FileIdentity,
    parents: Vec<FileIdentity>,
    identity: FileIdentity,
    digest: Vec<u8>,
}

#[derive(Debug, Serialize)]
pub struct UninstallReceipt {
    pub records: Vec<UninstallRecord>,
    pub preserved: Vec<UninstallCandidate>,
    pub interrupted: bool,
}

impl UninstallSession {
    pub fn recovery(options: &ScanOptions) -> io::Result<Vec<UninstallRecord>> {
        let home = Root::open(&options.home)?;
        let store = Store::open_at(&home, Path::new(RECOVERY))?;
        let mut context = ScanContext::new(ScanLimits::default(), Cancellation::default());
        let mut records = Vec::new();
        for path in home.children(Path::new(RECOVERY), &mut context)? {
            if path.extension().is_some_and(|e| e == "json") {
                let id = path
                    .file_stem()
                    .and_then(|s| s.to_str())
                    .ok_or_else(|| io::Error::other("Invalid recovery filename"))?;
                records.push(read(&home, &store, options, id)?);
            }
        }
        if context.stopped() {
            return Err(io::Error::other("Recovery listing exceeded its limits"));
        }
        records.sort_by(|a, b| b.created_at.cmp(&a.created_at).then(a.id.cmp(&b.id)));
        Ok(records)
    }

    pub fn restore(options: &ScanOptions, id: &str) -> io::Result<UninstallRecord> {
        let home = Root::open(&options.home)?;
        let store = Store::open_at(&home, Path::new(RECOVERY))?;
        let mut record = read(&home, &store, options, id)?;
        if !matches!(record.state.as_str(), "removed" | "trashed") {
            return Err(io::Error::other(
                "This item is not available in uninstall recovery",
            ));
        }
        let (root, relative) = allowed_root(options, &record.original)?;
        if root.path != record.root
            || relative != record.relative
            || !same_file(&identity(&fs::fstat(&root.fd)?), &record.root_identity)
            || !same_parents(&ancestors(&root, &relative)?, &record.parents)
        {
            return Err(io::Error::other(
                "Original parent changed; restore was not performed",
            ));
        }
        verify_stored(&home, &record, &options.limits)?;
        let parent = open_parent(&root, &relative)?;
        let stored_parent = open_parent(&home, &record.stored)?;
        let previous_state = record.state.clone();
        record.state = "restoring".into();
        write(&store, &record)?;
        let result = fs::renameat_with(
            &home.fd,
            &record.stored,
            &parent,
            relative.file_name().unwrap(),
            RenameFlags::NOREPLACE,
        );
        if let Err(error) = result {
            record.state = previous_state;
            record.detail = format!("Restore stopped without overwriting anything: {error}");
            write(&store, &record)?;
            return Err(error.into());
        }
        fs::fsync(&parent)?;
        fs::fsync(&stored_parent)?;
        record.state = "restored".into();
        record.detail = "Restored to the original location".into();
        write(&store, &record)?;
        Ok(record)
    }

    pub fn trash(
        options: &ScanOptions,
        id: &str,
        provider: &dyn TrashProvider,
        cancellation: Cancellation,
    ) -> io::Result<UninstallRecord> {
        let home = Root::open(&options.home)?;
        let store = Store::open_at(&home, Path::new(RECOVERY))?;
        let mut record = read(&home, &store, options, id)?;
        if record.state != "removed" {
            return Err(io::Error::other(
                "This item is not available in uninstall recovery",
            ));
        }
        verify_stored(&home, &record, &options.limits)?;
        record.state = "trashing".into();
        write(&store, &record)?;
        let destination = provider.trash(
            &home.path,
            &home.path.join(&record.stored),
            &record.identity,
            &cancellation,
        )?;
        let relative = destination
            .strip_prefix(&home.path)
            .map_err(io::Error::other)?;
        if relative.parent() != Some(Path::new(".Trash"))
            || !crate::filesystem::valid_relative(relative)
        {
            return Err(io::Error::other(
                "Trash returned an unexpected location; review Recovery",
            ));
        }
        record.stored = relative.into();
        verify_stored(&home, &record, &options.limits)?;
        record.state = "trashed".into();
        record.detail = "Moved to macOS Trash. Restore remains available until these files are removed from Trash.".into();
        write(&store, &record)?;
        Ok(record)
    }
}

pub(super) fn execute(
    plan: UninstallPlan,
    provider: &dyn NativeProvider,
    cancellation: Cancellation,
) -> io::Result<UninstallReceipt> {
    let home = Root::open(&plan.options.home)?;
    let store = Store::open_at(&home, Path::new(RECOVERY))?;
    let home_identity = identity(&fs::fstat(&home.fd)?);
    if plan
        .items
        .iter()
        .any(|i| i.snapshot.identity.device != home_identity.device)
    {
        return Err(io::Error::other(
            "The app and its files must be on the same volume as your home for recoverable removal",
        ));
    }
    let batch = new_id();
    let mut receipt = UninstallReceipt {
        records: Vec::new(),
        preserved: plan.preserved.clone(),
        interrupted: false,
    };
    for item in &plan.items {
        let id = new_id();
        let mut record = UninstallRecord {
            stored: Path::new(RECOVERY).join(format!("{id}.item")),
            id,
            batch: batch.clone(),
            app_name: plan.app.name.clone(),
            original: item.candidate.path.clone(),
            state: "prepared".into(),
            detail: String::new(),
            created_at: now(),
            root: item.root.clone(),
            relative: item.relative.clone(),
            home_identity: home_identity.clone(),
            root_identity: item.root_identity.clone(),
            parents: item.parents.clone(),
            identity: item.snapshot.identity.clone(),
            digest: item.snapshot.digest.clone(),
        };
        let result = (|| -> io::Result<()> {
            if cancellation.is_cancelled() {
                return Err(io::Error::other("Uninstall cancelled"));
            }
            if receipt.interrupted {
                return Err(io::Error::other(
                    "Kept because an earlier item could not be removed",
                ));
            }
            if !receipt.records.is_empty() {
                if std::fs::symlink_metadata(&plan.app.path).is_ok() {
                    return Err(io::Error::other(
                        "The application reappeared; remaining data was kept",
                    ));
                }
                verify_stored(&home, &receipt.records[0], &plan.options.limits)?;
                let refreshed = UninstallSession::new(&plan.options, cancellation.clone())?;
                let remaining = inspect(
                    &plan.options,
                    &refreshed.inventory,
                    plan.app.clone(),
                    provider,
                    &cancellation,
                    &plan.identifiers,
                    Some(&home.path.join(&receipt.records[0].stored)),
                )?;
                if remaining.running
                    || !remaining.candidates.iter().any(|c| {
                        c.path == item.candidate.path
                            && c.eligible
                            && c.identity == item.candidate.identity
                    })
                {
                    return Err(io::Error::other(
                        "Activity or ownership changed; remaining data was kept",
                    ));
                }
            }
            verify_item(item, &plan.options.limits, &cancellation)?;
            let activity = provider.collect(
                &NativeRequest {
                    paths: Vec::new(),
                    identifiers: plan.identifiers.clone(),
                    home: home.path.clone(),
                    known_paths: Vec::new(),
                    activity_only: false,
                },
                &cancellation,
            )?;
            let ids = plan.identifiers.iter().cloned().collect();
            if active(&plan.app, &ids, &activity) {
                return Err(io::Error::other(
                    "App activity changed immediately before removal",
                ));
            }
            if !receipt.records.is_empty() {
                let staged = home.path.join(&receipt.records[0].stored);
                if activity.claims.iter().any(|claim| {
                    !claim.path.starts_with(&staged)
                        && claim
                            .bundle_id
                            .as_ref()
                            .is_some_and(|id| ids.contains(&id.to_lowercase()))
                }) {
                    return Err(io::Error::other(
                        "A registered app now claims this data; remaining files were kept",
                    ));
                }
                if activity.process_names.iter().any(|name| {
                    name.starts_with(&format!("{}/", staged.to_string_lossy().to_lowercase()))
                }) {
                    return Err(io::Error::other(
                        "The staged app is running; remaining files were kept",
                    ));
                }
            }
            stage(&home, &store, item, &mut record, &plan.options.limits)
        })();
        if let Err(error) = result {
            receipt.interrupted = true;
            if record.state == "recovery_required" {
                record.detail = format!(
                    "Source changed during removal. Files were preserved in recovery and need manual review: {error}"
                );
            } else if home.entry_type(&record.stored).is_ok() {
                record.state = "removed".into();
                record.detail = format!("Move completed, but further work stopped: {error}");
            } else {
                record.state = "kept".into();
                record.detail = error.to_string();
            }
            write(&store, &record)?;
        }
        receipt.records.push(record);
    }
    Ok(receipt)
}

fn stage(
    home: &Root,
    store: &Store,
    item: &UninstallItem,
    record: &mut UninstallRecord,
    limits: &ScanLimits,
) -> io::Result<()> {
    let source = Root::open(&item.root)?;
    let parent = open_parent(&source, &item.relative)?;
    let current = fs::statat(
        &parent,
        item.relative.file_name().unwrap(),
        AtFlags::SYMLINK_NOFOLLOW,
    )?;
    if identity(&current) != item.snapshot.identity {
        return Err(io::Error::other("Item changed immediately before removal"));
    }
    write(store, record)?;
    fs::renameat_with(
        &parent,
        item.relative.file_name().unwrap(),
        &store.fd,
        record.stored.file_name().unwrap(),
        RenameFlags::NOREPLACE,
    )?;
    fs::fsync(&parent)?;
    fs::fsync(&store.fd)?;
    if let Err(error) = verify_stored(home, record, limits) {
        let rollback = fs::renameat_with(
            &store.fd,
            record.stored.file_name().unwrap(),
            &parent,
            item.relative.file_name().unwrap(),
            RenameFlags::NOREPLACE,
        );
        fs::fsync(&parent)?;
        fs::fsync(&store.fd)?;
        if rollback.is_err() {
            record.state = "recovery_required".into();
        }
        return Err(error);
    }
    record.state = "removed".into();
    record.detail = "Kept in Diskey Recovery; disk space has not yet been freed".into();
    write(store, record)?;
    Ok(())
}

pub(super) fn execute_leftovers(
    plan: LeftoverPlan,
    provider: &dyn NativeProvider,
    cancellation: Cancellation,
) -> io::Result<UninstallReceipt> {
    let home = Root::open(&plan.options.home)?;
    let store = Store::open_at(&home, Path::new(RECOVERY))?;
    let home_identity = identity(&fs::fstat(&home.fd)?);
    if plan
        .groups
        .iter()
        .flat_map(|g| &g.items)
        .any(|i| i.snapshot.identity.device != home_identity.device)
    {
        return Err(io::Error::other(
            "Leftovers must be on the same volume as your home for recoverable removal",
        ));
    }
    let mut receipt = UninstallReceipt {
        records: Vec::new(),
        preserved: Vec::new(),
        interrupted: false,
    };
    for group in &plan.groups {
        let batch = new_id();
        let mut checked = false;
        for item in &group.items {
            let id = new_id();
            let mut record = UninstallRecord {
                stored: Path::new(RECOVERY).join(format!("{id}.item")),
                id,
                batch: batch.clone(),
                app_name: group.name.clone(),
                original: item.candidate.path.clone(),
                state: "prepared".into(),
                detail: String::new(),
                created_at: now(),
                root: item.root.clone(),
                relative: item.relative.clone(),
                home_identity: home_identity.clone(),
                root_identity: item.root_identity.clone(),
                parents: item.parents.clone(),
                identity: item.snapshot.identity.clone(),
                digest: item.snapshot.digest.clone(),
            };
            let result = (|| -> io::Result<()> {
                if cancellation.is_cancelled() {
                    return Err(io::Error::other("Removal cancelled"));
                }
                if receipt.interrupted {
                    return Err(io::Error::other(
                        "Kept because an earlier item needs manual review",
                    ));
                }
                if !checked {
                    let activity = provider.collect(
                        &NativeRequest {
                            paths: Vec::new(),
                            identifiers: group.identifiers.clone(),
                            home: home.path.clone(),
                            known_paths: Vec::new(),
                            activity_only: false,
                        },
                        &cancellation,
                    )?;
                    if !leftovers::unclaimed(&group.identifiers, &activity) {
                        return Err(io::Error::other(
                            "An app now claims these files or could not be checked; they were kept",
                        ));
                    }
                    checked = true;
                }
                verify_item(item, &plan.options.limits, &cancellation)?;
                stage(&home, &store, item, &mut record, &plan.options.limits)
            })();
            if let Err(error) = result {
                if record.state == "recovery_required" {
                    receipt.interrupted = true;
                    record.detail = format!(
                        "Source changed during removal. Files were preserved in recovery and need manual review: {error}"
                    );
                } else if home.entry_type(&record.stored).is_ok() {
                    receipt.interrupted = true;
                    record.state = "removed".into();
                    record.detail = format!("Move completed, but further work stopped: {error}");
                } else {
                    record.state = "kept".into();
                    record.detail = error.to_string();
                }
                write(&store, &record)?;
            }
            receipt.records.push(record);
        }
    }
    receipt.interrupted |= cancellation.is_cancelled();
    Ok(receipt)
}

fn validate_id(id: &str) -> io::Result<()> {
    if !id.starts_with("diskey-")
        || id.len() > 100
        || !id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
    {
        return Err(io::Error::other("Invalid recovery identifier"));
    }
    Ok(())
}

fn write(store: &Store, record: &UninstallRecord) -> io::Result<()> {
    validate_id(&record.id)?;
    let temporary = format!("{}.tmp", new_id());
    let fd = fs::openat(
        &store.fd,
        &temporary,
        OFlags::WRONLY | OFlags::CREATE | OFlags::EXCL | OFlags::NOFOLLOW | OFlags::CLOEXEC,
        Mode::from_raw_mode(0o600),
    )?;
    let mut file = File::from(fd);
    file.write_all(&serde_json::to_vec(record)?)?;
    file.sync_all()?;
    fs::renameat(
        &store.fd,
        &temporary,
        &store.fd,
        format!("{}.json", record.id),
    )?;
    fs::fsync(&store.fd)?;
    Ok(())
}

fn read(
    home: &Root,
    store: &Store,
    options: &ScanOptions,
    id: &str,
) -> io::Result<UninstallRecord> {
    validate_id(id)?;
    let mut record: UninstallRecord = serde_json::from_slice(
        &home.read_file(&Path::new(RECOVERY).join(format!("{id}.json")), 1_048_576)?,
    )?;
    let expected = Path::new(RECOVERY).join(format!("{id}.item"));
    let trash = record.stored.parent() == Some(Path::new(".Trash"))
        && record
            .stored
            .file_name()
            .is_some_and(|n| n.to_string_lossy().starts_with(id));
    let (root, relative) = allowed_root(options, &record.original)?;
    if record.id != id
        || !crate::filesystem::valid_relative(&record.stored)
        || (record.stored != expected && !trash)
        || root.path != record.root
        || relative != record.relative
        || !same_file(&identity(&fs::fstat(&home.fd)?), &record.home_identity)
    {
        return Err(io::Error::other("Invalid uninstall recovery record"));
    }
    if matches!(record.state.as_str(), "prepared" | "restoring" | "trashing") {
        if verify_stored(home, &record, &options.limits).is_ok() {
            record.state = if trash { "trashed" } else { "removed" }.into();
            record.detail = "Recovered an interrupted operation".into();
        } else if capture_removal(&root, &relative, &options.limits, &Cancellation::default())
            .is_ok_and(|s| same_file(&s.identity, &record.identity) && s.digest == record.digest)
        {
            record.state = if record.state == "restoring" {
                "restored"
            } else {
                "kept"
            }
            .into();
            record.detail = "Item is at its original location".into();
        } else if record.state == "trashing" {
            let mut context = ScanContext::new(ScanLimits::default(), Cancellation::default());
            for path in home.children(Path::new(".Trash"), &mut context)? {
                if !path
                    .file_name()
                    .is_some_and(|n| n.to_string_lossy().starts_with(id))
                {
                    continue;
                }
                let mut found = record.clone();
                found.stored = path;
                if verify_stored(home, &found, &options.limits).is_ok() {
                    record = found;
                    record.state = "trashed".into();
                    record.detail = "Recovered an interrupted move to Trash".into();
                    break;
                }
            }
            if record.state == "trashing" {
                record.detail =
                    "Could not locate the interrupted Trash move. Check Finder’s Trash.".into();
            }
        } else {
            record.detail =
                "Interrupted operation requires manual review; no matching file was moved".into();
        }
        write(store, &record)?;
    }
    Ok(record)
}

fn verify_stored(home: &Root, record: &UninstallRecord, limits: &ScanLimits) -> io::Result<()> {
    let snapshot = capture_removal(home, &record.stored, limits, &Cancellation::default())?;
    if !same_file(&snapshot.identity, &record.identity) || snapshot.digest != record.digest {
        return Err(io::Error::other(
            "Recovery contents changed; no files were moved",
        ));
    }
    Ok(())
}

pub(super) fn ancestors(root: &Root, path: &Path) -> io::Result<Vec<FileIdentity>> {
    let mut result = Vec::new();
    let mut relative = PathBuf::new();
    for component in path.parent().unwrap_or(Path::new("")).components() {
        relative.push(component);
        result.push(identity(&fs::fstat(root.open_dir(&relative)?)?));
    }
    Ok(result)
}
fn open_parent(root: &Root, path: &Path) -> io::Result<OwnedFd> {
    match path.parent().filter(|p| !p.as_os_str().is_empty()) {
        Some(parent) => root.open_dir(parent),
        None => Ok(fs::openat(
            &root.fd,
            ".",
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::empty(),
        )?),
    }
}
pub(super) fn same_parents(a: &[FileIdentity], b: &[FileIdentity]) -> bool {
    a.len() == b.len() && a.iter().zip(b).all(|(a, b)| same_file(a, b))
}
pub(super) fn same_file(a: &FileIdentity, b: &FileIdentity) -> bool {
    a.device == b.device && a.inode == b.inode
}
pub(super) fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}
