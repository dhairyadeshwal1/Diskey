use std::collections::BTreeSet;
use std::io::{self, Cursor};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use rustix::fs;
use serde::{Deserialize, Serialize};

use crate::filesystem::{Root, ScanContext, identity};
use crate::snapshot::{TreeSnapshot, capture_removal};
use crate::{
    AppInventory, Cancellation, FileIdentity, Measurement, NativeProvider, NativeRequest,
    NativeSnapshot, ScanLimits, ScanOptions,
};

mod leftovers;
mod recovery;
pub use leftovers::{LeftoverGroup, LeftoverPlan, LeftoverReport};
pub use recovery::{UninstallReceipt, UninstallRecord};

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct UninstallApp {
    pub path: PathBuf,
    pub name: String,
    pub bundle_id: String,
    pub protected: bool,
}

#[derive(Clone, Debug, Serialize)]
pub struct ApplicationList {
    pub apps: Vec<UninstallApp>,
    pub issues: Vec<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct UninstallCandidate {
    pub path: PathBuf,
    pub category: String,
    pub evidence: String,
    pub consequences: String,
    pub eligible: bool,
    pub recommended: bool,
    pub kept_reason: Option<String>,
    pub measurement: Measurement,
    pub identity: Option<FileIdentity>,
}

#[derive(Clone, Debug, Serialize)]
pub struct UninstallReport {
    pub app: UninstallApp,
    pub candidates: Vec<UninstallCandidate>,
    pub issues: Vec<String>,
    pub running: bool,
    pub route: Option<String>,
    pub scanned_at: u64,
}

pub struct UninstallSession {
    options: ScanOptions,
    inventory: UninstallInventory,
    pub list: ApplicationList,
    pub report: Option<UninstallReport>,
    pub leftovers: Option<LeftoverReport>,
}

struct UninstallInventory {
    base: AppInventory,
    unresolved_code: Vec<PathBuf>,
    blocked: bool,
}
impl std::ops::Deref for UninstallInventory {
    type Target = AppInventory;
    fn deref(&self) -> &Self::Target {
        &self.base
    }
}

pub struct UninstallPlan {
    options: ScanOptions,
    app: UninstallApp,
    items: Vec<UninstallItem>,
    preserved: Vec<UninstallCandidate>,
    created: Instant,
    identifiers: Vec<String>,
}

struct UninstallItem {
    candidate: UninstallCandidate,
    root: PathBuf,
    relative: PathBuf,
    root_identity: FileIdentity,
    parents: Vec<FileIdentity>,
    snapshot: TreeSnapshot,
}

const LOCATIONS: &[(&str, &str, bool)] = &[
    ("Library/Caches", "cache", true),
    ("Library/Logs", "logs", true),
    ("Library/Logs/DiagnosticReports", "logs", true),
    ("Library/Preferences", "settings", false),
    ("Library/Preferences/ByHost", "settings", false),
    ("Library/Application Support", "app_data", false),
    ("Library/Containers", "app_data", false),
    ("Library/Group Containers", "shared_data", false),
    ("Library/Application Scripts", "scripts", false),
    ("Library/Saved Application State", "saved_state", false),
    ("Library/HTTPStorages", "web_data", false),
    ("Library/WebKit", "web_data", false),
    ("Library/Cookies", "web_data", false),
    ("Library/LaunchAgents", "service", false),
];

impl UninstallSession {
    pub fn new(options: &ScanOptions, cancellation: Cancellation) -> io::Result<Self> {
        let mut options = options.clone();
        options.home = Root::open(&options.home)?.path;
        options.application_roots = options
            .application_roots
            .iter()
            .map(|p| Root::open(p).map(|r| r.path))
            .collect::<io::Result<_>>()?;
        let mut context = ScanContext::new(options.limits.clone(), cancellation);
        context.progress = options.progress.clone();
        context.phase("installed_applications");
        let inventory = AppInventory::scan(&options.application_roots, &mut context);
        let mut apps = inventory
            .code
            .iter()
            .filter(|code| {
                code.parent_app.is_none() && code.path.extension().is_some_and(|s| s == "app")
            })
            .map(|code| UninstallApp {
                path: code.path.clone(),
                name: code.display_name.clone(),
                bundle_id: code.bundle_id.clone(),
                protected: code.path.starts_with("/System")
                    || code.bundle_id.starts_with("com.apple.")
                    || code.bundle_id.eq_ignore_ascii_case("app.diskey.mac")
                    || code.display_name.eq_ignore_ascii_case("Diskey"),
            })
            .collect::<Vec<_>>();
        apps.sort_by(|a, b| {
            a.name
                .to_lowercase()
                .cmp(&b.name.to_lowercase())
                .then(a.path.cmp(&b.path))
        });
        let issues = context
            .issues
            .iter()
            .map(|i| format!("{}: {}", i.path.display(), i.detail))
            .collect();
        let mut unresolved_code = Vec::new();
        let mut blocked = context.stopped()
            || context.issue_count > context.issues.len() as u64
            || options.application_roots.is_empty();
        for issue in &context.issues {
            let path = match issue.kind {
                crate::IssueKind::SymbolicLink => Some(issue.path.clone()),
                crate::IssueKind::InvalidMetadata => issue
                    .path
                    .ancestors()
                    .find(|p| {
                        p.extension().is_some_and(|e| {
                            matches!(
                                e.to_str(),
                                Some("app" | "framework" | "xpc" | "appex" | "bundle")
                            )
                        })
                    })
                    .map(Path::to_owned),
                _ => None,
            };
            if let Some(path) = path {
                unresolved_code.push(path);
            } else {
                blocked = true;
            }
        }
        let inventory = UninstallInventory {
            base: inventory,
            unresolved_code,
            blocked,
        };
        Ok(Self {
            options,
            inventory,
            list: ApplicationList { apps, issues },
            report: None,
            leftovers: None,
        })
    }

    pub fn inspect(
        &mut self,
        path: &Path,
        provider: &dyn NativeProvider,
        cancellation: Cancellation,
    ) -> io::Result<&UninstallReport> {
        self.report = None;
        let app = self
            .list
            .apps
            .iter()
            .find(|app| app.path == path)
            .cloned()
            .ok_or_else(|| io::Error::other("Choose an app from the current inventory"))?;
        let report = inspect(
            &self.options,
            &self.inventory,
            app,
            provider,
            &cancellation,
            &[],
            None,
        )?;
        self.report = Some(report);
        Ok(self.report.as_ref().unwrap())
    }

    pub fn prepare(
        &self,
        indices: &[usize],
        provider: &dyn NativeProvider,
        cancellation: Cancellation,
    ) -> io::Result<UninstallPlan> {
        let old = self
            .report
            .as_ref()
            .ok_or_else(|| io::Error::other("Inspect an application first"))?;
        if indices.is_empty()
            || indices.len() > 200
            || indices.iter().collect::<BTreeSet<_>>().len() != indices.len()
        {
            return Err(io::Error::other("Select 1–200 distinct items"));
        }
        let mut refreshed = Self::new(&self.options, cancellation.clone())?;
        let fresh = refreshed.inspect(&old.app.path, provider, cancellation.clone())?;
        if fresh.running || fresh.route.is_some() || fresh.app.protected {
            return Err(io::Error::other(
                "Quit the app or follow its supported uninstaller before proceeding",
            ));
        }
        let mut items = Vec::new();
        for index in indices {
            let before = old
                .candidates
                .get(*index)
                .ok_or_else(|| io::Error::other("Unknown uninstall selection"))?;
            let candidate = fresh
                .candidates
                .iter()
                .find(|c| c.path == before.path && c.category == before.category)
                .ok_or_else(|| io::Error::other("Selected item disappeared; inspect again"))?;
            if !before.eligible || !candidate.eligible || before.identity != candidate.identity {
                return Err(io::Error::other(
                    "Ownership or file identity changed; inspect again",
                ));
            }
            let (root, relative) = allowed_root(&self.options, &candidate.path)?;
            let snapshot = capture_removal(&root, &relative, &self.options.limits, &cancellation)?;
            if Some(&snapshot.identity) != candidate.identity.as_ref() {
                return Err(io::Error::other("Item changed during review"));
            }
            items.push(UninstallItem {
                candidate: candidate.clone(),
                root: root.path.clone(),
                relative: relative.clone(),
                root_identity: identity(&fs::fstat(&root.fd)?),
                parents: recovery::ancestors(&root, &relative)?,
                snapshot,
            });
        }
        if !items.iter().any(|item| item.candidate.path == old.app.path) {
            return Err(io::Error::other(
                "An uninstall must include the application bundle",
            ));
        }
        items.sort_by_key(|i| i.candidate.path != old.app.path);
        for (i, item) in items.iter().enumerate() {
            if items.iter().skip(i + 1).any(|other| {
                other.candidate.path.starts_with(&item.candidate.path)
                    || item.candidate.path.starts_with(&other.candidate.path)
            }) {
                return Err(io::Error::other("Overlapping uninstall selections"));
            }
        }
        let preserved = fresh
            .candidates
            .iter()
            .filter(|candidate| {
                !items
                    .iter()
                    .any(|item| item.candidate.path == candidate.path)
            })
            .cloned()
            .collect();
        Ok(UninstallPlan {
            preserved,
            options: self.options.clone(),
            app: old.app.clone(),
            items,
            created: Instant::now(),
            identifiers: self
                .inventory
                .code
                .iter()
                .filter(|c| c.path == old.app.path || c.parent_app.as_ref() == Some(&old.app.path))
                .map(|c| c.bundle_id.clone())
                .collect(),
        })
    }
}

impl UninstallPlan {
    pub fn candidates(&self) -> Vec<&UninstallCandidate> {
        self.items.iter().map(|i| &i.candidate).collect()
    }
    pub fn execute(
        self,
        provider: &dyn NativeProvider,
        cancellation: Cancellation,
    ) -> io::Result<UninstallReceipt> {
        if self.created.elapsed() > Duration::from_secs(600) {
            return Err(io::Error::other("Uninstall plan expired"));
        }
        let mut refreshed = UninstallSession::new(&self.options, cancellation.clone())?;
        let fresh = refreshed.inspect(&self.app.path, provider, cancellation.clone())?;
        if fresh.running || fresh.route.is_some() || fresh.app.protected {
            return Err(io::Error::other(
                "App activity or uninstall requirements changed",
            ));
        }
        for item in &self.items {
            if !fresh.candidates.iter().any(|c| {
                c.path == item.candidate.path && c.eligible && c.identity == item.candidate.identity
            }) {
                return Err(io::Error::other(
                    "Uninstall ownership changed; inspect again",
                ));
            }
            verify_item(item, &self.options.limits, &cancellation)?;
        }
        recovery::execute(self, provider, cancellation)
    }
}

fn inspect(
    options: &ScanOptions,
    inventory: &UninstallInventory,
    app: UninstallApp,
    provider: &dyn NativeProvider,
    cancellation: &Cancellation,
    extra_ids: &[String],
    removed_path: Option<&Path>,
) -> io::Result<UninstallReport> {
    let mut ids = inventory
        .code
        .iter()
        .filter(|c| c.path == app.path || c.parent_app.as_ref() == Some(&app.path))
        .map(|c| c.bundle_id.clone())
        .collect::<BTreeSet<_>>();
    ids.insert(app.bundle_id.clone());
    ids.extend(extra_ids.iter().cloned());
    let native = provider.collect(
        &NativeRequest {
            paths: inventory
                .code
                .iter()
                .map(|c| c.path.clone())
                .chain(inventory.unresolved_code.iter().cloned())
                .collect(),
            identifiers: ids.iter().cloned().collect(),
            home: options.home.clone(),
            known_paths: vec![],
            activity_only: false,
        },
        cancellation,
    )?;
    let running = active(&app, &ids, &native)
        || removed_path.is_some_and(|p| {
            native
                .process_names
                .iter()
                .any(|n| n.starts_with(&format!("{}/", p.to_string_lossy().to_lowercase())))
        });
    let mut issues = native.failures.clone();
    let mut route = managed_route(&app.path);
    let mut candidates = vec![];
    let group_ids = native
        .claims
        .iter()
        .filter(|c| c.path == app.path || c.path.starts_with(&app.path))
        .flat_map(|c| c.groups.clone())
        .collect::<BTreeSet<_>>();
    let duplicates = inventory.code.iter().any(|c| {
        c.path != app.path && c.parent_app.as_ref() != Some(&app.path) && ids.contains(&c.bundle_id)
    }) || native.claims.iter().any(|c| {
        !c.path.starts_with(&app.path)
            && !removed_path.is_some_and(|p| c.path.starts_with(p))
            && c.bundle_id
                .as_ref()
                .is_some_and(|id| ids.contains(&id.to_lowercase()))
    });
    let inventory_resolved = !inventory.blocked
        && inventory.unresolved_code.iter().all(|path| {
            native.claims.iter().any(|claim| {
                claim.path == *path
                    && claim
                        .bundle_id
                        .as_ref()
                        .is_some_and(|id| !id.is_empty() && id.len() <= 255)
            })
        });
    let data_ownership_known = (inventory.readable || inventory_resolved)
        && ids
            .iter()
            .all(|id| native.registration_checked.contains(id));
    let root = Root::open(&options.home)?;
    let mut context = ScanContext::new(options.limits.clone(), cancellation.clone());
    context.progress = options.progress.clone();
    context.phase("application_files");
    for (location, category, disposable) in LOCATIONS {
        let entries = match root.children(Path::new(location), &mut context) {
            Ok(entries) => entries,
            Err(e) if e.kind() == io::ErrorKind::NotFound => continue,
            Err(e) => {
                issues.push(format!("{location}: {e}"));
                continue;
            }
        };
        for relative in entries {
            if cancellation.is_cancelled() {
                return Err(io::Error::other("Uninstall inspection cancelled"));
            }
            let name = relative.file_name().unwrap_or_default().to_string_lossy();
            let lower = name.to_lowercase();
            let exact = ids
                .iter()
                .any(|id| exact_name(&lower, id, location.ends_with("ByHost")));
            let group = group_ids.contains(name.as_ref());
            let metadata = if location.ends_with("/Containers") {
                root.read_file(
                    &relative.join(".com.apple.containermanagerd.metadata.plist"),
                    1_048_576,
                )
                .ok()
                .and_then(|bytes| plist::Value::from_reader(Cursor::new(bytes)).ok())
                .and_then(|value| {
                    value
                        .as_dictionary()
                        .and_then(|d| d.get("MCMMetadataIdentifier"))
                        .and_then(plist::Value::as_string)
                        .map(str::to_lowercase)
                })
                .is_some_and(|id| ids.contains(&id))
            } else {
                false
            };
            let app_name = app.name.to_lowercase();
            let reports = leftovers::report_location(location);
            let crash_report = reports && crash_report(&lower, &app_name);
            let updater = *category == "cache"
                && !reports
                && (ids.iter().any(|id| lower == format!("{id}.shipit"))
                    || lower == format!("{app_name}-updater"));
            let name_only =
                (*category == "app_data" || *category == "logs") && !reports && lower == app_name;
            if !exact && !group && !metadata && !name_only && !crash_report && !updater {
                continue;
            }
            if *category == "service" && exact {
                route = Some("A background service uses this app’s identifier. Use its supported uninstaller to deactivate the service.".into());
            }
            let shared = *category == "shared_data" || group;
            let reason = if shared {
                Some("Shared container: preserved because exclusive ownership cannot be guaranteed")
            } else if duplicates {
                Some("Another installed app or helper claims this identifier")
            } else if !data_ownership_known {
                Some("Application inventory is incomplete; ownership could not be checked")
            } else if *category == "service" {
                Some("Background service: use the app’s supported uninstaller")
            } else if name_only && !exact && !metadata {
                Some("Name-only match; ownership is unverified")
            } else {
                None
            };
            let evidence = if metadata {
                "Container metadata identifies this app"
            } else if group {
                "Declared app-group entitlement"
            } else if exact {
                "Exact app or embedded helper identifier"
            } else if crash_report {
                "Crash or hang report written for this app"
            } else if updater {
                "Update download folder named after this app"
            } else {
                "Folder name matches the app name"
            };
            candidates.push(measure_candidate(
                options,
                root.path.join(relative),
                category,
                evidence,
                reason,
                *disposable,
                cancellation,
            ));
        }
    }
    // "com.google.Chrome" keeps data in "Application Support/Google/Chrome": the developer and the
    // app name both have to match before a nested folder counts.
    let id_parts: Vec<&str> = app.bundle_id.split('.').collect();
    if let [_, developer, .., product] = id_parts[..] {
        let developer = leftovers::normalized(developer);
        let wanted = [
            leftovers::normalized(&app.name),
            leftovers::normalized(product),
        ];
        for (location, category, disposable) in NESTED_LOCATIONS {
            for folder in root
                .children(Path::new(location), &mut context)
                .unwrap_or_default()
            {
                let folder_name = leftovers::normalized(
                    &folder.file_name().unwrap_or_default().to_string_lossy(),
                );
                if developer.len() < 3 || folder_name != developer || wanted.contains(&folder_name)
                {
                    continue;
                }
                for relative in root.children(&folder, &mut context).unwrap_or_default() {
                    let name = leftovers::normalized(
                        &relative.file_name().unwrap_or_default().to_string_lossy(),
                    );
                    if name.len() < 3 || !wanted.contains(&name) {
                        continue;
                    }
                    let reason = if duplicates {
                        Some("Another installed app or helper claims this identifier")
                    } else if !data_ownership_known {
                        Some("Application inventory is incomplete; ownership could not be checked")
                    } else {
                        None
                    };
                    candidates.push(measure_candidate(
                        options,
                        root.path.join(relative),
                        category,
                        "Inside the developer’s folder and named after this app",
                        reason,
                        *disposable,
                        cancellation,
                    ));
                }
            }
        }
    }
    // Service references are evidence for a vendor-managed removal, never a filename-only deletion rule.
    for directory in [
        options.home.join("Library/LaunchAgents"),
        PathBuf::from("/Library/LaunchAgents"),
        PathBuf::from("/Library/LaunchDaemons"),
    ] {
        let Ok(service_root) = Root::open(&directory) else {
            continue;
        };
        if let Ok(entries) = service_root.children(Path::new(""), &mut context) {
            for entry in entries {
                let Some(job) = service_root
                    .read_file(&entry, 1_048_576)
                    .ok()
                    .and_then(|b| plist::Value::from_reader(Cursor::new(b)).ok())
                else {
                    continue;
                };
                let Some(dict) = job.as_dictionary() else {
                    continue;
                };
                let executable = dict
                    .get("Program")
                    .and_then(plist::Value::as_string)
                    .or_else(|| {
                        dict.get("ProgramArguments")
                            .and_then(plist::Value::as_array)
                            .and_then(|a| a.first())
                            .and_then(plist::Value::as_string)
                    });
                let label = dict
                    .get("Label")
                    .and_then(plist::Value::as_string)
                    .map(str::to_lowercase);
                let associated = dict
                    .get("AssociatedBundleIdentifiers")
                    .map(|value| match value {
                        plist::Value::Array(values) => values
                            .iter()
                            .filter_map(plist::Value::as_string)
                            .any(|id| ids.contains(&id.to_lowercase())),
                        other => other
                            .as_string()
                            .is_some_and(|id| ids.contains(&id.to_lowercase())),
                    })
                    .unwrap_or(false);
                if associated
                    || executable.is_some_and(|p| Path::new(p).starts_with(&app.path))
                    || label.is_some_and(|label| ids.contains(&label))
                {
                    route = Some("This app has a registered background service. Use its supported uninstaller, then inspect any remaining data.".into());
                    let path = directory.join(&entry);
                    if !candidates.iter().any(|c| c.path == path) {
                        candidates.push(UninstallCandidate {
                            path,
                            category: "service".into(),
                            evidence: "Launch job points into this application".into(),
                            consequences: "A loaded service needs proper deactivation".into(),
                            eligible: false,
                            recommended: false,
                            kept_reason: route.clone(),
                            measurement: Measurement::default(),
                            identity: None,
                        });
                    }
                }
            }
        }
    }
    for (directory, category) in [
        ("/Library/Application Support", "app_data"),
        ("/Library/Caches", "cache"),
        ("/Library/Logs", "logs"),
        ("/Library/Preferences", "settings"),
        ("/Library/PrivilegedHelperTools", "service"),
    ] {
        let shared_root = match Root::open(Path::new(directory)) {
            Ok(root) => root,
            Err(error) if error.kind() == io::ErrorKind::NotFound => continue,
            Err(error) => {
                issues.push(format!("{directory}: {error}"));
                continue;
            }
        };
        match shared_root.children(Path::new(""), &mut context) {
            Ok(entries) => {
                for relative in entries {
                    let name = relative
                        .file_name()
                        .unwrap_or_default()
                        .to_string_lossy()
                        .to_lowercase();
                    if !ids.iter().any(|id| exact_name(&name, id, false)) {
                        continue;
                    }
                    if category == "service" {
                        route = Some("A privileged helper uses this app’s identifier. Use the app’s supported uninstaller.".into());
                    }
                    candidates.push(UninstallCandidate {
                    path: shared_root.path.join(relative), category: category.into(), evidence: "System-wide file matches an exact app identifier".into(),
                    consequences: "May be used by other users on this Mac".into(), eligible: false, recommended: false,
                    kept_reason: Some("System-wide resource: use the app’s supported uninstaller or review manually".into()), measurement: Measurement::default(), identity: None,
                });
                }
            }
            Err(error) => issues.push(format!("{directory}: {error}")),
        }
    }
    let bundle_reason = if app.protected {
        Some("Protected application")
    } else {
        route.as_deref()
    };
    candidates.insert(
        0,
        measure_candidate(
            options,
            app.path.clone(),
            "application",
            "Selected application bundle",
            bundle_reason,
            true,
            cancellation,
        ),
    );
    if running || route.is_some() {
        for candidate in &mut candidates {
            candidate.eligible = false;
            candidate.recommended = false;
        }
    }
    issues.extend(
        context
            .issues
            .iter()
            .map(|i| format!("{}: {}", i.path.display(), i.detail)),
    );
    if context.stopped() {
        issues.push("Inspection reached its limit; some locations were not checked".into());
    }
    candidates.sort_by(|a, b| {
        (a.category != "application")
            .cmp(&(b.category != "application"))
            .then(a.path.cmp(&b.path))
    });
    Ok(UninstallReport {
        app,
        candidates,
        issues,
        running,
        route,
        scanned_at: recovery::now(),
    })
}

fn measure_candidate(
    options: &ScanOptions,
    path: PathBuf,
    category: &str,
    evidence: &str,
    reason: Option<&str>,
    disposable: bool,
    cancellation: &Cancellation,
) -> UninstallCandidate {
    let captured = allowed_root(options, &path).and_then(|(root, relative)| {
        capture_removal(&root, &relative, &options.limits, cancellation)
    });
    let (measurement, identity, problem) = match captured {
        Ok(s) => (s.measurement, Some(s.identity), reason.map(str::to_owned)),
        Err(e) => (
            Measurement::default(),
            None,
            Some(reason.map(str::to_owned).unwrap_or_else(|| e.to_string())),
        ),
    };
    let eligible = problem.is_none();
    UninstallCandidate {
        path,
        category: category.into(),
        evidence: evidence.into(),
        consequences: if category == "application" {
            "Removes this installed copy of the app"
        } else if disposable {
            "The app may regenerate these files if reinstalled"
        } else {
            "May remove settings, accounts, databases, offline content, or user work"
        }
        .into(),
        eligible,
        recommended: eligible && disposable,
        kept_reason: problem,
        measurement,
        identity,
    }
}

const NESTED_LOCATIONS: &[(&str, &str, bool)] = &[
    ("Library/Application Support", "app_data", false),
    ("Library/Caches", "cache", true),
    ("Library/Logs", "logs", true),
];

/// macOS names reports "<process>-<date>…" or "<process>_<date>…".
fn crash_report(name: &str, app_name: &str) -> bool {
    [".ips", ".crash", ".diag", ".hang", ".spin"]
        .iter()
        .any(|extension| name.ends_with(extension))
        && name
            .strip_prefix(app_name)
            .and_then(|rest| rest.strip_prefix(['-', '_']))
            .is_some_and(|rest| rest.starts_with(|c: char| c.is_ascii_digit()))
}

fn exact_name(name: &str, id: &str, by_host: bool) -> bool {
    name == id
        || [".plist", ".savedstate", ".binarycookies"]
            .iter()
            .any(|suffix| name == format!("{id}{suffix}"))
        || (by_host
            && name
                .strip_prefix(&format!("{id}."))
                .and_then(|s| s.strip_suffix(".plist"))
                .is_some_and(|uuid| {
                    uuid.len() == 36 && uuid.chars().all(|c| c.is_ascii_hexdigit() || c == '-')
                }))
}

fn active(app: &UninstallApp, ids: &BTreeSet<String>, native: &NativeSnapshot) -> bool {
    !native.processes_complete
        || native.schema_version != 1
        || (recovery::now() as i64).abs_diff(native.observed_at) > 30
        || native.running_bundle_ids.iter().any(|id| ids.contains(id))
        || native
            .claims
            .iter()
            .any(|claim| claim.source == "running_application" && claim.path.starts_with(&app.path))
        || native.process_names.contains(&app.name.to_lowercase())
        || native.process_names.iter().any(|name| {
            name.starts_with(&format!("{}/", app.path.to_string_lossy().to_lowercase()))
        })
}

fn managed_route(path: &Path) -> Option<String> {
    for relative in [
        "Contents/Library/SystemExtensions",
        "Contents/Library/LaunchDaemons",
        "Contents/Library/LaunchAgents",
        "Contents/Library/LaunchServices",
    ] {
        if path.join(relative).exists() {
            return Some("This app includes system or background components. Use its supported uninstaller, then inspect remaining data.".into());
        }
    }
    for base in ["/opt/homebrew/Caskroom", "/usr/local/Caskroom"] {
        let Ok(tokens) = std::fs::read_dir(base) else {
            continue;
        };
        for token in tokens.flatten().take(2000) {
            let Ok(versions) = std::fs::read_dir(token.path()) else {
                continue;
            };
            for version in versions.flatten().take(30) {
                let artifact = version.path().join(path.file_name().unwrap_or_default());
                if artifact.canonicalize().ok().as_deref() == Some(path) {
                    return Some(format!(
                        "Managed by Homebrew ({}). Uninstall it through Homebrew to preserve package-manager records; then review remaining data.",
                        token.file_name().to_string_lossy()
                    ));
                }
            }
        }
    }
    None
}

fn allowed_root(options: &ScanOptions, path: &Path) -> io::Result<(Root, PathBuf)> {
    if path.starts_with("/System") || path == options.home {
        return Err(io::Error::other("Protected uninstall target"));
    }
    for directory in &options.application_roots {
        let root = Root::open(directory)?;
        if let Ok(relative) = path.strip_prefix(&root.path)
            && relative.extension().is_some_and(|e| e == "app")
            && relative.components().count() <= 3
            && crate::filesystem::valid_relative(relative)
        {
            let relative = relative.to_owned();
            return Ok((root, relative));
        }
    }
    let home = Root::open(&options.home)?;
    let relative = path.strip_prefix(&home.path).map_err(io::Error::other)?;
    if LOCATIONS.iter().any(|(location, category, _)| {
        *category != "shared_data"
            && relative.parent() == Some(Path::new(location))
            && (*category != "service" || relative.extension().is_some_and(|e| e == "plist"))
    }) {
        let relative = relative.to_owned();
        return Ok((home, relative));
    }
    if NESTED_LOCATIONS.iter().any(|(location, _, _)| {
        relative.parent().and_then(Path::parent) == Some(Path::new(location))
    }) {
        let relative = relative.to_owned();
        return Ok((home, relative));
    }
    Err(io::Error::other(
        "This location needs a supported external uninstaller or manual review",
    ))
}

fn verify_item(
    item: &UninstallItem,
    limits: &ScanLimits,
    cancellation: &Cancellation,
) -> io::Result<()> {
    let root = Root::open(&item.root)?;
    if !recovery::same_file(&identity(&fs::fstat(&root.fd)?), &item.root_identity)
        || !recovery::same_parents(&recovery::ancestors(&root, &item.relative)?, &item.parents)
    {
        return Err(io::Error::other("An uninstall parent was replaced"));
    }
    let current = capture_removal(&root, &item.relative, limits, cancellation)?;
    if current.identity != item.snapshot.identity || current.digest != item.snapshot.digest {
        return Err(io::Error::other("Files changed after review"));
    }
    Ok(())
}
