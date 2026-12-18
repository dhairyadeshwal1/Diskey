use std::io;
use std::path::{Path, PathBuf};

use rustix::fs::{self, FileType};
use serde::Serialize;

use crate::filesystem::{Root, ScanContext};
use crate::*;

#[derive(Clone, Debug)]
pub struct StorageOptions {
    pub home: PathBuf,
    pub shared_library: Option<PathBuf>,
    pub virtual_memory: Option<PathBuf>,
    /// Per-user cache and temporary folders macOS keeps outside the home folder.
    pub user_cache: Option<PathBuf>,
    pub user_temp: Option<PathBuf>,
    /// Folder that stands in for "/" when measuring logs and updates; none skips them.
    pub system_root: Option<PathBuf>,
    pub include_other_storage: bool,
    pub limits: ScanLimits,
    pub progress: Option<ProgressObserver>,
}

impl StorageOptions {
    pub fn new(home: PathBuf) -> Self {
        Self {
            home,
            shared_library: None,
            virtual_memory: None,
            user_cache: None,
            user_temp: None,
            system_root: None,
            include_other_storage: false,
            limits: ScanLimits::default(),
            progress: None,
        }
    }
}

#[derive(Debug, Serialize)]
pub struct StorageItem {
    pub path: PathBuf,
    pub name: String,
    pub description: String,
    pub measurement: Measurement,
}

/// One kind of storage macOS files under System Data, summed over every place it lives.
#[derive(Debug, Serialize)]
pub struct StorageGroup {
    pub id: &'static str,
    pub allocated_bytes: u64,
    pub complete: bool,
}

#[derive(Debug, Serialize)]
pub struct StorageReport {
    pub schema_version: u32,
    pub read_only: bool,
    pub caches: Vec<Candidate>,
    pub storage_details: Vec<StorageItem>,
    pub findings: Vec<StorageItem>,
    pub breakdown: Vec<StorageGroup>,
    pub issues: Vec<ScanIssue>,
    pub omitted_issue_count: u64,
    pub visited_entries: u64,
    pub cancelled: bool,
    pub budget_exhausted: bool,
    pub sizing_note: String,
}

impl DiskeyEngine {
    pub fn inspect_storage(
        &self,
        options: &StorageOptions,
        cancellation: Cancellation,
    ) -> io::Result<StorageReport> {
        let mut scan_options = ScanOptions::new(options.home.clone(), Vec::new());
        scan_options.include_possible_leftovers = false;
        scan_options.limits = options.limits.clone();
        scan_options.progress = options.progress.clone();
        let caches = self.scan(&scan_options, cancellation.clone())?;
        let home = Root::open(&caches.home)?;
        let mut context = ScanContext::new(options.limits.clone(), cancellation);
        context.visited = caches.visited_entries;
        context.exhausted = caches.budget_exhausted;
        context.issue_count = caches.issues.len() as u64 + caches.omitted_issue_count;
        context.issues = caches.issues;
        context.progress = options.progress.clone();
        context.phase("storage_locations");
        let mut details = Vec::new();
        for (path, name, description) in [
            (
                "Library/Developer/CoreSimulator/Devices",
                "Simulator devices",
                "Simulated devices, installed apps, and their data.",
            ),
            (
                "Library/Developer/Xcode/Archives",
                "Xcode archives",
                "Archived builds and debugging symbols.",
            ),
            (
                "Library/Caches/com.microsoft.VSCode.ShipIt",
                "VS Code updater files",
                "Downloaded or pending application updates.",
            ),
            (
                "Library/Caches/com.brave.Browser/org.sparkle-project.Sparkle",
                "Brave updater files",
                "Downloaded or pending application updates.",
            ),
            (
                "Library/Caches/com.spotify.client",
                "Spotify cache directory",
                "Includes web caches and managed media; some content may be available offline.",
            ),
            (
                "Library/Caches/com.openai.codex",
                "Codex app cache directory",
                "Application-managed cache storage.",
            ),
            (
                ".cache/codex-runtimes",
                "Codex runtime downloads",
                "Runtime files used by Codex tasks.",
            ),
            (
                "Library/Application Support/minecraft",
                "Minecraft data",
                "Local worlds, mods, and settings. This can include irreplaceable user data.",
            ),
            (
                "Library/Application Support/MobileSync/Backup",
                "iPhone and iPad backups",
                "Local device backups; these are not classified as disposable caches.",
            ),
        ] {
            if context.stopped() {
                break;
            }
            if let Some(item) = inspect(&home, Path::new(path), name, description, &mut context) {
                details.push(item);
            }
        }
        let shared = optional_root(options.shared_library.as_deref(), &mut context);
        if let Some(shared) = &shared
            && let Some(item) = inspect(
                shared,
                Path::new("Developer/CoreSimulator/Caches/dyld"),
                "Simulator shared cache",
                "Shared cache managed by CoreSimulator. Inspection does not invoke Simulator services or remove files.",
                &mut context,
            )
        {
            details.push(item);
        }
        if let Some(vm) = optional_root(options.virtual_memory.as_deref(), &mut context) {
            let measured = vm.measure_scope(&mut context);
            if let Some(item) = measured_item(
                vm.path,
                "macOS virtual memory",
                "macOS manages active swap files. This is storage information, not a cleanup candidate.",
                measured,
                &mut context,
            ) {
                details.push(item);
            }
        }
        let mut findings = Vec::new();
        if options.include_other_storage && !context.stopped() {
            context.phase("library_storage");
            inspect_children(
                &home,
                &[
                    "Library/Caches",
                    "Library/Logs",
                    "Library/Application Support",
                    "Library/Developer",
                    "Library/Containers",
                    "Library/Group Containers",
                ],
                &mut findings,
                &mut context,
            );
            if let Some(shared) = &shared {
                inspect_children(
                    shared,
                    &["Caches", "Logs", "Application Support", "Developer"],
                    &mut findings,
                    &mut context,
                );
            }
        }
        let breakdown = breakdown(&home, shared.as_ref(), options, &mut context);
        details.sort_by(|a, b| {
            b.measurement
                .allocated_bytes
                .cmp(&a.measurement.allocated_bytes)
                .then_with(|| a.path.cmp(&b.path))
        });
        findings.sort_by(|a, b| {
            b.measurement
                .allocated_bytes
                .cmp(&a.measurement.allocated_bytes)
                .then_with(|| a.path.cmp(&b.path))
        });
        context.phase("complete");
        Ok(StorageReport { schema_version: 1, read_only: true, caches: caches.candidates, storage_details: details, findings, breakdown,
            omitted_issue_count: context.issue_count.saturating_sub(context.issues.len() as u64), issues: context.issues, visited_entries: context.visited,
            cancelled: context.cancellation.is_cancelled(), budget_exhausted: context.exhausted,
            sizing_note: "Rows can overlap and must not be added together. File lengths and allocated blocks are observations, not guaranteed reclaimable space. Storage inspection never authorizes removal.".into() })
    }
}

/// Sizes each kind of storage once. Groups never overlap, so their sizes can be added.
fn breakdown(
    home: &Root,
    shared: Option<&Root>,
    options: &StorageOptions,
    context: &mut ScanContext,
) -> Vec<StorageGroup> {
    context.phase("storage_breakdown");
    let mut groups = Vec::new();
    let mut add = |id: &'static str, parts: Vec<Option<Measurement>>| {
        let parts: Vec<Measurement> = parts.into_iter().flatten().collect();
        let allocated_bytes = parts.iter().map(|m| m.allocated_bytes).sum();
        if allocated_bytes > 0 {
            groups.push(StorageGroup {
                id,
                allocated_bytes,
                complete: parts.iter().all(|m| m.complete),
            });
        }
    };
    let outside = |path: Option<PathBuf>, context: &mut ScanContext| -> Option<Measurement> {
        let root = optional_root(path.as_deref(), context)?;
        root.measure_scope(context).ok()
    };
    let system = |relative: &str| options.system_root.as_ref().map(|root| root.join(relative));
    let within = |root: &Root, path: &str, skip: &[&str], context: &mut ScanContext| {
        let mut total = Measurement {
            complete: true,
            ..Measurement::default()
        };
        for child in crate::discovery::children(root, Path::new(path), context) {
            if child
                .file_name()
                .and_then(|name| name.to_str())
                .is_some_and(|name| skip.contains(&name))
            {
                continue;
            }
            match measure_entry(root, &child, context) {
                Ok(measured) => {
                    total.allocated_bytes += measured.allocated_bytes;
                    total.logical_bytes += measured.logical_bytes;
                    total.complete &= measured.complete;
                }
                Err(error) if error.kind() == io::ErrorKind::NotFound => {}
                Err(_) => total.complete = false,
            }
        }
        Some(total)
    };
    let whole =
        |root: &Root, path: &str, context: &mut ScanContext| within(root, path, &[], context);

    let caches = vec![
        whole(home, "Library/Caches", context),
        outside(options.user_cache.clone(), context),
        shared.and_then(|shared| whole(shared, "Caches", context)),
    ];
    add("app_caches", caches);
    let data = vec![
        within(
            home,
            "Library/Application Support",
            &["MobileSync", "DiskeyEngine"],
            context,
        ),
        within(home, "Library/Containers", &["com.apple.mail"], context),
        whole(home, "Library/Group Containers", context),
        shared.and_then(|shared| whole(shared, "Application Support", context)),
    ];
    add("app_data", data);
    let developer = vec![
        whole(home, "Library/Developer", context),
        shared.and_then(|shared| whole(shared, "Developer", context)),
    ];
    add("developer", developer);
    let backups = vec![whole(
        home,
        "Library/Application Support/MobileSync",
        context,
    )];
    add("device_backups", backups);
    let mail = vec![
        whole(home, "Library/Mail", context),
        whole(home, "Library/Messages", context),
        whole(home, "Library/Containers/com.apple.mail", context),
    ];
    add("mail_messages", mail);
    let logs = vec![
        whole(home, "Library/Logs", context),
        shared.and_then(|shared| whole(shared, "Logs", context)),
        outside(system("private/var/log"), context),
        outside(system("private/var/db/diagnostics"), context),
        outside(system("private/var/db/uuidtext"), context),
    ];
    add("logs", logs);
    let temporary = vec![outside(options.user_temp.clone(), context)];
    add("temporary", temporary);
    let memory = vec![outside(options.virtual_memory.clone(), context)];
    add("memory", memory);
    let updates = vec![
        shared.and_then(|shared| whole(shared, "Updates", context)),
        outside(system("System/Volumes/Data/macOS Install Data"), context),
    ];
    add("system_updates", updates);
    let recovery = vec![whole(
        home,
        "Library/Application Support/DiskeyEngine",
        context,
    )];
    add("diskey_recovery", recovery);
    let trash = vec![whole(home, ".Trash", context)];
    add("trash", trash);
    groups.sort_by_key(|group| std::cmp::Reverse(group.allocated_bytes));
    groups
}

fn optional_root(path: Option<&Path>, context: &mut ScanContext) -> Option<Root> {
    let path = path?;
    if context.stopped() {
        return None;
    }
    match Root::open(path) {
        Ok(root) => Some(root),
        Err(error) if error.kind() == io::ErrorKind::NotFound => None,
        Err(error) => {
            context.io_issue(path, error);
            None
        }
    }
}

fn inspect_children(
    root: &Root,
    locations: &[&str],
    items: &mut Vec<StorageItem>,
    context: &mut ScanContext,
) {
    for location in locations {
        for child in crate::discovery::children(root, Path::new(location), context) {
            if context.stopped() {
                return;
            }
            if child.starts_with("Library/Application Support/DiskeyEngine") {
                continue;
            }
            let name = child.file_name().unwrap_or_default().to_string_lossy();
            if let Some(item) = inspect(
                root,
                &child,
                &name,
                "Storage measurement only; contents may include user data.",
                context,
            ) {
                items.push(item);
            }
        }
    }
}

fn inspect(
    root: &Root,
    path: &Path,
    name: &str,
    description: &str,
    context: &mut ScanContext,
) -> Option<StorageItem> {
    if context.stopped() {
        return None;
    }
    let result = measure_entry(root, path, context);
    measured_item(root.path.join(path), name, description, result, context)
}

fn measured_item(
    path: PathBuf,
    name: &str,
    description: &str,
    result: io::Result<Measurement>,
    context: &mut ScanContext,
) -> Option<StorageItem> {
    let measurement = match result {
        Ok(measurement) => measurement,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return None,
        Err(error) => {
            context.io_issue(&path, error);
            Measurement::default()
        }
    };
    if measurement.complete && measurement.logical_bytes == 0 && measurement.allocated_bytes == 0 {
        return None;
    }
    Some(StorageItem {
        path,
        name: name.into(),
        description: description.into(),
        measurement,
    })
}

#[allow(clippy::unnecessary_cast)]
fn measure_entry(root: &Root, path: &Path, context: &mut ScanContext) -> io::Result<Measurement> {
    match root.entry_type(path)? {
        FileType::Directory => root
            .measure(path, context)
            .map(|(measurement, _)| measurement),
        FileType::RegularFile => {
            if !context.visit(&root.path.join(path), 0) {
                return Err(io::Error::other("Storage scan budget reached"));
            }
            let file = root.open_regular(path)?;
            let stat = fs::fstat(&file)?;
            Ok(Measurement {
                logical_bytes: stat.st_size.max(0) as u64,
                allocated_bytes: (stat.st_blocks.max(0) as u64).saturating_mul(512),
                unique_files: 1,
                hard_link_aliases: 0,
                newest_modified_unix_seconds: Some(stat.st_mtime as i64),
                complete: true,
            })
        }
        FileType::Symlink => Err(io::Error::other(
            "Symbolic link excluded from storage inspection",
        )),
        _ => Err(io::Error::other(
            "Special file excluded from storage inspection",
        )),
    }
}
