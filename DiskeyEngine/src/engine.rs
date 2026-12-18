use std::io;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::catalog::chromium_profile;
use crate::filesystem::{Root, ScanContext, valid_relative};
use crate::inventory::{protected_bundle_id, valid_bundle_id};
use crate::*;

#[derive(Clone, Debug)]
pub struct ScanOptions {
    pub home: PathBuf,
    pub application_roots: Vec<PathBuf>,
    pub exclusions: Vec<PathBuf>,
    pub include_possible_leftovers: bool,
    pub leftover_min_age_days: u32,
    pub now_unix_seconds: i64,
    pub limits: ScanLimits,
    pub remember_ownership: bool,
    pub progress: Option<ProgressObserver>,
}

impl ScanOptions {
    pub fn new(home: PathBuf, application_roots: Vec<PathBuf>) -> Self {
        Self {
            home,
            application_roots,
            exclusions: vec![],
            include_possible_leftovers: true,
            leftover_min_age_days: 30,
            now_unix_seconds: SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap_or_default()
                .as_secs()
                .min(i64::MAX as u64) as i64,
            limits: ScanLimits::default(),
            remember_ownership: false,
            progress: None,
        }
    }
}

pub struct DiskeyEngine {
    catalog: Catalog,
    pub(crate) permits_cleanup: bool,
}

impl DiskeyEngine {
    pub fn new() -> io::Result<Self> {
        let mut engine = Self::with_catalog(Catalog::bundled()?)?;
        engine.permits_cleanup = true;
        Ok(engine)
    }

    pub fn with_catalog(catalog: Catalog) -> io::Result<Self> {
        catalog.validate()?;
        Ok(Self {
            catalog,
            permits_cleanup: false,
        })
    }

    pub fn scan(
        &self,
        options: &ScanOptions,
        cancellation: Cancellation,
    ) -> io::Result<ScanReport> {
        self.scan_internal(options, cancellation, None)
    }

    pub fn scan_with_native(
        &self,
        options: &ScanOptions,
        cancellation: Cancellation,
        provider: &dyn NativeProvider,
    ) -> io::Result<ScanReport> {
        self.scan_internal(options, cancellation, Some(provider))
    }

    fn scan_internal(
        &self,
        options: &ScanOptions,
        cancellation: Cancellation,
        provider: Option<&dyn NativeProvider>,
    ) -> io::Result<ScanReport> {
        if options.exclusions.iter().any(|p| !valid_relative(p)) {
            return Err(io::Error::other(
                "Exclusions must be home-relative paths without traversal",
            ));
        }
        let root = Root::open(&options.home)?;
        let mut context = ScanContext::new(options.limits.clone(), cancellation);
        context.progress = options.progress.clone();
        context.phase("applications");
        let mut inventory = AppInventory::scan(&options.application_roots, &mut context);
        if let Some(provider) = provider {
            context.phase("native_ownership");
            let mut history = if options.remember_ownership {
                match crate::history::History::open(&root) {
                    Ok(history) => Some(history),
                    Err(error) => {
                        inventory.readable = false;
                        context.io_issue(&root.path, error);
                        None
                    }
                }
            } else {
                None
            };
            let mut request = native_request(&root, &inventory, &mut context);
            if let Some(history) = &history {
                history.extend_request(&mut request);
                history.apply(&mut inventory);
            }
            if !context.stopped() {
                match provider.collect(&request, &context.cancellation) {
                    Ok(snapshot) => {
                        if let Some(history) = &mut history {
                            inventory.historical_owners.clear();
                            inventory.historically_missing.clear();
                            if let Err(error) = history.update(&snapshot, &mut inventory) {
                                inventory.readable = false;
                                context.io_issue(&root.path, error);
                            }
                        }
                        inventory.merge_native(snapshot);
                    }
                    Err(error) => {
                        inventory.readable = false;
                        context.issue(
                            &root.path,
                            IssueKind::Unreadable,
                            format!("Native ownership unavailable: {error}"),
                        );
                    }
                }
            }
        }
        let mut report = ScanReport {
            schema_version: 1, engine: "DiskeyEngine".into(), engine_version: env!("CARGO_PKG_VERSION").into(),
            read_only: true, home: root.path.clone(), inventory, candidates: vec![], issues: vec![],
            omitted_issue_count: 0, visited_entries: 0, cancelled: false, budget_exhausted: false,
            sizing_note: "Sizes are observations, not promised recoverable space. Hard links are counted once within each candidate; different candidates may share inodes or APFS extents. Snapshots, compression, clones, open files, and Trash can change actual space recovery. No aggregate recovery total is inferred.".into(),
        };
        let mut targets = Vec::new();
        context.phase("caches");
        for rule in &self.catalog.rules {
            if context.stopped() {
                break;
            }
            match &rule.selector {
                Selector::Exact { path } => targets.push((PathBuf::from(path), rule.clone())),
                Selector::ChromiumProfiles {
                    root: relative,
                    suffix,
                } => match root.children(Path::new(relative), &mut context) {
                    Ok(profiles) => {
                        for profile in profiles {
                            if profile
                                .file_name()
                                .and_then(|s| s.to_str())
                                .is_some_and(chromium_profile)
                            {
                                targets.push((profile.join(suffix), rule.clone()));
                            }
                        }
                    }
                    Err(error) => optional_error(&root.path.join(relative), error, &mut context),
                },
            }
        }
        targets.extend(crate::discovery::discover(
            &root,
            &report.inventory,
            &mut context,
        ));
        targets.sort_by(|a, b| {
            b.0.components()
                .count()
                .cmp(&a.0.components().count())
                .then_with(|| a.0.cmp(&b.0))
        });
        for (relative, rule) in targets {
            if context.stopped() {
                break;
            }
            if crate::discovery::protected(&relative)
                || excluded(&relative, options)
                || overlaps(&root.path.join(&relative), &report.candidates)
            {
                continue;
            }
            match root.measure(&relative, &mut context) {
                // Small app caches aren't worth a row.
                Ok((measurement, _))
                    if rule.id.starts_with("app-cache.")
                        && measurement.complete
                        && measurement.logical_bytes < 1_048_576 => {}
                Ok((measurement, identity))
                    if measurement.logical_bytes > 0 || !measurement.complete =>
                {
                    let ownership = rule
                        .owner_bundle_id
                        .as_ref()
                        .map_or(Ownership::Unknown, |id| report.inventory.ownership(id));
                    report.candidates.push(Candidate {
                        path: root.path.join(relative),
                        rule_id: rule.id.clone(),
                        kind: CandidateKind::RecognizedCache,
                        owner_bundle_id: rule.owner_bundle_id.clone(),
                        ownership,
                        explanation: rule.explanation.clone(),
                        consequences: rule.consequences.clone(),
                        measurement,
                        identity,
                        review_required: true,
                        selected_by_default: false,
                        activity_check_required: true,
                        activity: crate::discovery::activity(&rule, &report.inventory),
                        activity_process_names: rule.process_names.clone(),
                        risk: Risk::Rebuildable,
                        evidence: vec![Evidence {
                            source: "rule".into(),
                            detail: rule.id.clone(),
                        }],
                    });
                }
                Ok(_) => {}
                Err(error) => optional_error(&root.path.join(relative), error, &mut context),
            }
        }
        if options.include_possible_leftovers && !context.stopped() {
            context.phase("possible_leftovers");
            self.leftovers(&root, options, &mut report, &mut context);
        }
        report.candidates.sort_by(|a, b| {
            b.measurement
                .logical_bytes
                .cmp(&a.measurement.logical_bytes)
                .then_with(|| a.path.cmp(&b.path))
        });
        report.visited_entries = context.visited;
        context.phase("complete");
        report.cancelled = context.cancellation.is_cancelled();
        report.budget_exhausted = context.exhausted;
        report.omitted_issue_count = context
            .issue_count
            .saturating_sub(context.issues.len() as u64);
        report.issues = context.issues;
        Ok(report)
    }

    fn leftovers(
        &self,
        root: &Root,
        options: &ScanOptions,
        report: &mut ScanReport,
        context: &mut ScanContext,
    ) {
        for location in [
            "Library/Caches",
            "Library/Application Support",
            "Library/Containers",
        ] {
            if context.stopped() {
                break;
            }
            let entries = match root.children(Path::new(location), context) {
                Ok(entries) => entries,
                Err(error) => {
                    optional_error(&root.path.join(location), error, context);
                    continue;
                }
            };
            for relative in entries {
                if context.stopped() {
                    break;
                }
                let Some(id) = relative.file_name().and_then(|s| s.to_str()) else {
                    continue;
                };
                if !valid_bundle_id(id)
                    || protected_bundle_id(id)
                    || crate::discovery::protected(&relative)
                    || excluded(&relative, options)
                {
                    continue;
                }
                let ownership = report.inventory.ownership(id);
                if ownership != Ownership::NotObservedInScannedRoots {
                    continue;
                }
                let path = root.path.join(&relative);
                if overlaps(&path, &report.candidates) {
                    continue;
                }
                match root.measure(&relative, context) {
                    Ok((measurement, identity)) => {
                        let cutoff = options
                            .now_unix_seconds
                            .saturating_sub(i64::from(options.leftover_min_age_days) * 86400);
                        if !measurement.complete
                            || measurement.logical_bytes == 0
                            || !measurement
                                .newest_modified_unix_seconds
                                .is_some_and(|time| time <= cutoff)
                        {
                            continue;
                        }
                        report.candidates.push(Candidate {
                            path, rule_id: "macos.possible-leftover".into(), kind: CandidateKind::PossibleAppLeftover,
                            owner_bundle_id: Some(id.to_owned()), ownership,
                            explanation: format!("The directory name resembles bundle ID {id}. That ID was not observed in the scanned application roots; no measured entry was modified within {} days. This does not prove the app was uninstalled.", options.leftover_min_age_days),
                            consequences: "May contain preferences, offline content, or user work. An app outside the scanned roots, an unmounted drive, a background service, or shared code may still own it. Verify ownership and contents before considering removal.".into(),
                            measurement, identity, review_required: true, selected_by_default: false, activity_check_required: true,
                            activity: Activity::Unknown, activity_process_names: Vec::new(), risk: Risk::PersonalData,
                            evidence: vec![Evidence { source: "directory_name".into(), detail: id.into() }],
                        });
                    }
                    Err(error) => optional_error(&path, error, context),
                }
            }
        }
    }
}

fn native_request(
    root: &Root,
    inventory: &AppInventory,
    context: &mut ScanContext,
) -> NativeRequest {
    let mut identifiers = inventory.bundle_ids.clone();
    for directory in [
        "Library/Caches",
        "Library/Containers",
        "Library/Application Support",
        "Library/HTTPStorages",
    ] {
        if let Ok(entries) = root.children(Path::new(directory), context) {
            for entry in entries {
                if let Some(name) = entry
                    .file_name()
                    .and_then(|n| n.to_str())
                    .filter(|n| valid_bundle_id(n))
                {
                    identifiers.insert(name.to_owned());
                }
            }
        }
    }
    NativeRequest {
        paths: inventory.code.iter().map(|c| c.path.clone()).collect(),
        identifiers: identifiers.into_iter().collect(),
        home: root.path.clone(),
        known_paths: Vec::new(),
        activity_only: false,
    }
}

fn optional_error(path: &Path, error: io::Error, context: &mut ScanContext) {
    if error.kind() != io::ErrorKind::NotFound {
        context.io_issue(path, error);
    }
}

fn excluded(path: &Path, options: &ScanOptions) -> bool {
    options
        .exclusions
        .iter()
        .any(|excluded| path.starts_with(excluded) || excluded.starts_with(path))
}

fn overlaps(path: &Path, candidates: &[Candidate]) -> bool {
    candidates
        .iter()
        .any(|candidate| path.starts_with(&candidate.path) || candidate.path.starts_with(path))
}
