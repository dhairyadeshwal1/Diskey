use super::*;
use std::collections::BTreeMap;

const RECENT_SECONDS: i64 = 7 * 86_400;
const RECENT_SECONDS_SEEN_INSTALLED: i64 = 86_400;
const MAX_ENTRIES: usize = 4_000;

#[derive(Clone, Debug, Serialize)]
pub struct LeftoverGroup {
    pub bundle_id: String,
    pub name: String,
    pub seen_installed: bool,
    pub candidates: Vec<UninstallCandidate>,
}

#[derive(Clone, Debug, Serialize)]
pub struct LeftoverReport {
    pub groups: Vec<LeftoverGroup>,
    pub issues: Vec<String>,
    pub scanned_at: u64,
}

pub struct LeftoverPlan {
    pub(super) options: ScanOptions,
    pub(super) groups: Vec<PlannedGroup>,
    created: Instant,
}

pub(super) struct PlannedGroup {
    pub(super) name: String,
    pub(super) identifiers: Vec<String>,
    pub(super) items: Vec<UninstallItem>,
}

struct Found {
    relative: PathBuf,
    id: String,
    category: &'static str,
    disposable: bool,
}

impl UninstallSession {
    pub fn find_leftovers(
        &mut self,
        provider: &dyn NativeProvider,
        cancellation: Cancellation,
    ) -> io::Result<&LeftoverReport> {
        self.leftovers = None;
        let report = find(&self.options, &self.inventory, provider, &cancellation)?;
        self.leftovers = Some(report);
        Ok(self.leftovers.as_ref().unwrap())
    }

    pub fn prepare_leftovers(
        &self,
        paths: &[PathBuf],
        provider: &dyn NativeProvider,
        cancellation: Cancellation,
    ) -> io::Result<LeftoverPlan> {
        let old = self
            .leftovers
            .as_ref()
            .ok_or_else(|| io::Error::other("Look for leftovers first"))?;
        if paths.is_empty()
            || paths.len() > 500
            || paths.iter().collect::<BTreeSet<_>>().len() != paths.len()
        {
            return Err(io::Error::other("Select 1–500 distinct items"));
        }
        let refreshed = Self::new(&self.options, cancellation.clone())?;
        let fresh = find(&self.options, &refreshed.inventory, provider, &cancellation)?;
        let mut groups: Vec<PlannedGroup> = Vec::new();
        for path in paths {
            let (_, before) =
                locate(old, path).ok_or_else(|| io::Error::other("Unknown leftover selection"))?;
            let (group, candidate) = locate(&fresh, path)
                .ok_or_else(|| io::Error::other("Selected item disappeared; scan again"))?;
            if !before.eligible || !candidate.eligible || before.identity != candidate.identity {
                return Err(io::Error::other(
                    "Ownership or file identity changed; scan again",
                ));
            }
            let (root, relative) = allowed_root(&self.options, &candidate.path)?;
            let snapshot = capture_removal(&root, &relative, &self.options.limits, &cancellation)?;
            if Some(&snapshot.identity) != candidate.identity.as_ref() {
                return Err(io::Error::other("Item changed during review"));
            }
            let item = UninstallItem {
                candidate: candidate.clone(),
                root: root.path.clone(),
                relative: relative.clone(),
                root_identity: identity(&fs::fstat(&root.fd)?),
                parents: recovery::ancestors(&root, &relative)?,
                snapshot,
            };
            match groups
                .iter_mut()
                .find(|planned| planned.identifiers[0] == group.bundle_id)
            {
                Some(planned) => planned.items.push(item),
                None => groups.push(PlannedGroup {
                    name: group.name.clone(),
                    identifiers: identifiers(group),
                    items: vec![item],
                }),
            }
        }
        let all: Vec<_> = groups.iter().flat_map(|g| &g.items).collect();
        for (i, item) in all.iter().enumerate() {
            if all.iter().skip(i + 1).any(|other| {
                other.candidate.path.starts_with(&item.candidate.path)
                    || item.candidate.path.starts_with(&other.candidate.path)
            }) {
                return Err(io::Error::other("Overlapping leftover selections"));
            }
        }
        Ok(LeftoverPlan {
            options: self.options.clone(),
            groups,
            created: Instant::now(),
        })
    }
}

impl LeftoverPlan {
    pub fn candidates(&self) -> Vec<&UninstallCandidate> {
        self.groups
            .iter()
            .flat_map(|g| g.items.iter().map(|i| &i.candidate))
            .collect()
    }

    pub fn execute(
        self,
        provider: &dyn NativeProvider,
        cancellation: Cancellation,
    ) -> io::Result<UninstallReceipt> {
        if self.created.elapsed() > Duration::from_secs(600) {
            return Err(io::Error::other("Leftover plan expired"));
        }
        let refreshed = UninstallSession::new(&self.options, cancellation.clone())?;
        let fresh = find(&self.options, &refreshed.inventory, provider, &cancellation)?;
        for item in self.groups.iter().flat_map(|g| &g.items) {
            if !locate(&fresh, &item.candidate.path)
                .is_some_and(|(_, c)| c.eligible && c.identity == item.candidate.identity)
            {
                return Err(io::Error::other("Leftover ownership changed; scan again"));
            }
            verify_item(item, &self.options.limits, &cancellation)?;
        }
        recovery::execute_leftovers(self, provider, cancellation)
    }
}

/// True when nothing registered, installed, or running claims any of the identifiers.
pub(super) fn unclaimed(identifiers: &[String], native: &NativeSnapshot) -> bool {
    native.schema_version == 1
        && native.processes_complete
        && (recovery::now() as i64).abs_diff(native.observed_at) <= 30
        && identifiers
            .iter()
            .all(|id| native.registration_checked.contains(id))
        && !identifiers.iter().any(|id| {
            native
                .running_bundle_ids
                .iter()
                .any(|running| related(&running.to_lowercase(), id))
                || native.claims.iter().any(|claim| {
                    claim
                        .bundle_id
                        .as_ref()
                        .is_some_and(|claimed| related(&claimed.to_lowercase(), id))
                })
        })
}

fn identifiers(group: &LeftoverGroup) -> Vec<String> {
    let mut ids = vec![group.bundle_id.clone()];
    for candidate in &group.candidates {
        if let Some(id) = candidate
            .path
            .file_name()
            .and_then(|n| n.to_str())
            .and_then(|n| identifier(&n.to_lowercase(), true))
            .filter(|id| !ids.contains(id) && related(id, &group.bundle_id))
        {
            ids.push(id);
        }
    }
    ids
}

fn locate<'a>(
    report: &'a LeftoverReport,
    path: &Path,
) -> Option<(&'a LeftoverGroup, &'a UninstallCandidate)> {
    report.groups.iter().find_map(|group| {
        group
            .candidates
            .iter()
            .find(|c| c.path == path)
            .map(|c| (group, c))
    })
}

fn related(a: &str, b: &str) -> bool {
    a == b || a.starts_with(&format!("{b}.")) || b.starts_with(&format!("{a}."))
}

/// App-group and system identifiers name storage shared between apps, never one removed app.
fn shared_identifier(id: &str) -> bool {
    id.starts_with("group.") || id.starts_with("systemgroup.") || id.contains(".com.apple.")
}

/// Apps often store updater and helper data under identifiers unrelated to their own.
fn resembles(id: &str, names: &BTreeSet<String>) -> bool {
    id.split('.').any(|part| {
        let part: String = part.chars().filter(char::is_ascii_alphanumeric).collect();
        names
            .iter()
            .any(|name| part == *name || (name.len() >= 5 && part.contains(name.as_str())))
    })
}

fn vendor(id: &str) -> String {
    id.split('.').take(2).collect::<Vec<_>>().join(".")
}

fn identifier(name: &str, by_host: bool) -> Option<String> {
    let mut stem = name;
    for suffix in [".plist", ".savedstate", ".binarycookies"] {
        if let Some(stripped) = name.strip_suffix(suffix) {
            stem = stripped;
            if by_host
                && suffix == ".plist"
                && let Some((head, uuid)) = stripped.rsplit_once('.')
                && uuid.len() == 36
                && uuid.chars().all(|c| c.is_ascii_hexdigit() || c == '-')
            {
                stem = head;
            }
            break;
        }
    }
    crate::inventory::valid_bundle_id(stem).then(|| stem.to_owned())
}

fn display_name(id: &str) -> String {
    let parts: Vec<_> = id.split('.').collect();
    let generic = [
        "app",
        "application",
        "client",
        "desktop",
        "mac",
        "macos",
        "osx",
        "helper",
        "agent",
        "ios",
    ];
    let part = parts
        .iter()
        .skip(1)
        .rev()
        .find(|part| !generic.contains(part))
        .or(parts.last())
        .copied()
        .unwrap_or(id);
    let mut letters = part.chars();
    letters
        .next()
        .map(|first| first.to_uppercase().chain(letters).collect())
        .unwrap_or_default()
}

fn find(
    options: &ScanOptions,
    inventory: &UninstallInventory,
    provider: &dyn NativeProvider,
    cancellation: &Cancellation,
) -> io::Result<LeftoverReport> {
    let root = Root::open(&options.home)?;
    let mut context = ScanContext::new(options.limits.clone(), cancellation.clone());
    context.progress = options.progress.clone();
    context.phase("leftovers");
    let mut issues = Vec::new();
    let mut found = Vec::new();
    for (location, category, disposable) in LOCATIONS {
        if *category == "shared_data" {
            continue;
        }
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
                return Err(io::Error::other("Leftover search cancelled"));
            }
            let name = relative
                .file_name()
                .unwrap_or_default()
                .to_string_lossy()
                .to_lowercase();
            let declared = location
                .ends_with("/Containers")
                .then(|| {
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
                })
                .flatten()
                .filter(|id| crate::inventory::valid_bundle_id(id));
            let Some(id) = declared.or_else(|| identifier(&name, location.ends_with("ByHost")))
            else {
                continue;
            };
            if crate::inventory::protected_bundle_id(&id)
                || shared_identifier(&id)
                || crate::discovery::protected(&relative)
            {
                continue;
            }
            found.push(Found {
                relative,
                id,
                category,
                disposable: *disposable,
            });
        }
    }
    let scanned_at = recovery::now();
    if found.len() > MAX_ENTRIES {
        issues.push("Too many items to check at once; some were skipped".into());
        found.truncate(MAX_ENTRIES);
    }
    let ids: BTreeSet<String> = found.iter().map(|f| f.id.clone()).collect();
    if ids.is_empty() {
        return Ok(LeftoverReport {
            groups: vec![],
            issues,
            scanned_at,
        });
    }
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
    issues.extend(native.failures.iter().cloned());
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
    // Without a complete picture of installed apps, an owned folder would look abandoned.
    if !(inventory.readable || inventory_resolved)
        || native.schema_version != 1
        || !native.processes_complete
        || (scanned_at as i64).abs_diff(native.observed_at) > 30
    {
        issues.push(
            "Diskey couldn’t read every installed app, so it can’t tell which files are leftovers."
                .into(),
        );
        return Ok(LeftoverReport {
            groups: vec![],
            issues,
            scanned_at,
        });
    }
    let installed: BTreeSet<String> = inventory
        .bundle_ids
        .iter()
        .chain(native.running_bundle_ids.iter())
        .chain(native.claims.iter().filter_map(|c| c.bundle_id.as_ref()))
        .map(|id| id.to_lowercase())
        .collect();
    let vendors: BTreeSet<String> = installed.iter().map(|id| vendor(id)).collect();
    let known = crate::history::known_apps(&root);
    let names: BTreeSet<String> = inventory
        .code
        .iter()
        .map(|code| {
            code.display_name
                .to_lowercase()
                .chars()
                .filter(char::is_ascii_alphanumeric)
                .collect::<String>()
        })
        .filter(|name| name.len() >= 4)
        .collect();

    let mut keys: Vec<String> = Vec::new();
    let mut members: BTreeMap<String, Vec<Found>> = BTreeMap::new();
    found.sort_by(|a, b| a.id.cmp(&b.id).then(a.relative.cmp(&b.relative)));
    for entry in found {
        let key = match keys
            .iter()
            .find(|key| entry.id.starts_with(&format!("{key}.")))
        {
            Some(key) => key.clone(),
            None => {
                keys.push(entry.id.clone());
                entry.id.clone()
            }
        };
        members.entry(key).or_default().push(entry);
    }

    let mut groups = Vec::new();
    for (key, entries) in members {
        if entries
            .iter()
            .any(|entry| installed.iter().any(|have| related(have, &entry.id)))
        {
            continue;
        }
        let seen_installed = known.removed.contains(&key);
        let name = known
            .names
            .get(&key)
            .cloned()
            .unwrap_or_else(|| display_name(&key));
        let checked = entries
            .iter()
            .all(|entry| native.registration_checked.contains(&entry.id));
        let process = native.process_names.contains(&name.to_lowercase());
        let sibling = !seen_installed && vendors.contains(&vendor(&key));
        let lookalike = !seen_installed && entries.iter().any(|entry| resembles(&entry.id, &names));
        let group_reason = if !checked {
            Some("Couldn’t check whether an app still uses this")
        } else if process {
            Some("Something with this name is running")
        } else if sibling {
            Some("Another app from the same developer is installed and may share these files")
        } else if lookalike {
            Some("An installed app with a similar name may still use this")
        } else {
            None
        };
        let evidence = if seen_installed {
            "Diskey saw this app installed earlier, and it is no longer on this Mac"
        } else {
            "No app with this identifier is installed or registered on this Mac"
        };
        let mut candidates: Vec<UninstallCandidate> = entries
            .iter()
            .map(|entry| {
                let reason = if entry.category == "service" {
                    Some("Background item: remove it in System Settings → General → Login Items")
                } else {
                    group_reason
                };
                measure_candidate(
                    options,
                    root.path.join(&entry.relative),
                    entry.category,
                    evidence,
                    reason,
                    entry.disposable,
                    cancellation,
                )
            })
            .collect();
        if cancellation.is_cancelled() {
            return Err(io::Error::other("Leftover search cancelled"));
        }
        let window = if seen_installed {
            RECENT_SECONDS_SEEN_INSTALLED
        } else {
            RECENT_SECONDS
        };
        let recent = candidates.iter().any(|c| {
            c.measurement
                .newest_modified_unix_seconds
                .is_some_and(|time| time > scanned_at as i64 - window)
        });
        for candidate in &mut candidates {
            if recent && candidate.eligible {
                candidate.eligible = false;
                candidate.kept_reason =
                    Some("Changed recently, so something may still be using it".into());
            }
            candidate.recommended = candidate.eligible;
        }
        groups.push(LeftoverGroup {
            bundle_id: key,
            name,
            seen_installed,
            candidates,
        });
    }
    groups.sort_by(|a, b| {
        let size = |g: &LeftoverGroup| -> u64 {
            g.candidates
                .iter()
                .map(|c| c.measurement.logical_bytes)
                .sum()
        };
        size(b)
            .cmp(&size(a))
            .then_with(|| a.bundle_id.cmp(&b.bundle_id))
    });
    issues.extend(
        context
            .issues
            .iter()
            .map(|i| format!("{}: {}", i.path.display(), i.detail)),
    );
    if context.stopped() {
        issues.push("The search reached its limit; some locations were not checked".into());
    }
    Ok(LeftoverReport {
        groups,
        issues,
        scanned_at,
    })
}
