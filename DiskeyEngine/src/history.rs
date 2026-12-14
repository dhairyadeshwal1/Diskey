use std::collections::BTreeMap;
use std::fs::File;
use std::io::{self, Write};
use std::path::{Path, PathBuf};

use rustix::fs::{self, Mode, OFlags};
use serde::{Deserialize, Serialize};

use crate::cleanup::{Store, new_id};
use crate::filesystem::Root;
use crate::{AppInventory, NativeClaim, NativeRequest, NativeSnapshot};

const DIRECTORY: &str = "Library/Application Support/DiskeyEngine/Ownership";

#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Entry {
    claim: NativeClaim,
    last_seen: i64,
    absent_since: Option<i64>,
    confirmed_missing: bool,
}

#[derive(Default, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Ledger {
    entries: Vec<Entry>,
}

#[derive(Default)]
pub(crate) struct KnownApps {
    pub names: BTreeMap<String, String>,
    pub removed: std::collections::BTreeSet<String>,
}

/// Reads the ledger without taking the store lock, so it never blocks a running scan.
pub(crate) fn known_apps(root: &Root) -> KnownApps {
    let mut known = KnownApps::default();
    let Some(ledger) = root
        .read_file(
            &Path::new(DIRECTORY).join("ownership.data"),
            8 * 1024 * 1024,
        )
        .ok()
        .and_then(|bytes| serde_json::from_slice::<Ledger>(&bytes).ok())
    else {
        return known;
    };
    let mut present = std::collections::BTreeSet::new();
    for entry in &ledger.entries {
        let Some(id) = entry.claim.bundle_id.as_ref().map(|id| id.to_lowercase()) else {
            continue;
        };
        if entry.claim.path.extension().is_some_and(|e| e == "app")
            && let Some(name) = entry.claim.path.file_stem().and_then(|n| n.to_str())
        {
            known.names.insert(id.clone(), name.to_owned());
        }
        if entry.confirmed_missing {
            known.removed.insert(id);
        } else {
            present.insert(id);
        }
    }
    known.removed.retain(|id| !present.contains(id));
    known
}

pub(crate) struct History {
    store: Store,
    ledger: Ledger,
}

impl History {
    pub fn open(root: &Root) -> io::Result<Self> {
        let store = Store::open_at(root, Path::new(DIRECTORY))?;
        let ledger = match root.read_file(
            &Path::new(DIRECTORY).join("ownership.data"),
            8 * 1024 * 1024,
        ) {
            Ok(bytes) => serde_json::from_slice(&bytes)?,
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ledger::default(),
            Err(error) => return Err(error),
        };
        if ledger.entries.len() > 20_000 {
            return Err(io::Error::other("Ownership history exceeds limits"));
        }
        Ok(Self { store, ledger })
    }

    pub fn extend_request(&self, request: &mut NativeRequest) {
        request.known_paths = self
            .ledger
            .entries
            .iter()
            .map(|entry| entry.claim.path.clone())
            .collect();
        request.identifiers.extend(
            self.ledger
                .entries
                .iter()
                .filter_map(|entry| entry.claim.bundle_id.clone()),
        );
        request.identifiers.sort();
        request.identifiers.dedup();
    }

    pub fn update(
        &mut self,
        snapshot: &NativeSnapshot,
        inventory: &mut AppInventory,
    ) -> io::Result<()> {
        if snapshot.schema_version != 1 || snapshot.observed_at < 0 {
            return Err(io::Error::other("Invalid history observation"));
        }
        let mut entries: BTreeMap<(PathBuf, String), Entry> = self
            .ledger
            .entries
            .drain(..)
            .filter_map(|entry| {
                entry
                    .claim
                    .bundle_id
                    .clone()
                    .map(|id| ((entry.claim.path.clone(), id.to_ascii_lowercase()), entry))
            })
            .collect();
        for entry in entries.values_mut() {
            let id = entry
                .claim
                .bundle_id
                .as_deref()
                .unwrap_or_default()
                .to_ascii_lowercase();
            let absent = snapshot.path_observations.iter().any(|observation| {
                observation.path == entry.claim.path
                    && !observation.exists
                    && observation.absence_verified
                    && observation.volume_id.is_some()
                    && observation.volume_id == entry.claim.volume_id
            }) && snapshot.registration_checked.contains(&id)
                && !snapshot.claims.iter().any(|claim| {
                    claim
                        .bundle_id
                        .as_ref()
                        .is_some_and(|present| present.eq_ignore_ascii_case(&id))
                })
                && !snapshot.running_bundle_ids.contains(&id);
            if absent && snapshot.observed_at >= entry.last_seen {
                let since = *entry.absent_since.get_or_insert(snapshot.observed_at);
                entry.confirmed_missing = snapshot.observed_at.saturating_sub(since) >= 86_400;
            } else {
                entry.absent_since = None;
                entry.confirmed_missing = false;
            }
        }
        for claim in &snapshot.claims {
            let Some(id) = claim
                .bundle_id
                .as_ref()
                .filter(|id| crate::inventory::valid_code_identifier(id))
            else {
                continue;
            };
            if !claim.path.is_absolute() {
                continue;
            }
            entries.insert(
                (claim.path.clone(), id.to_ascii_lowercase()),
                Entry {
                    claim: claim.clone(),
                    last_seen: snapshot.observed_at,
                    absent_since: None,
                    confirmed_missing: false,
                },
            );
        }
        if entries.len() > 20_000 {
            return Err(io::Error::other("Ownership history exceeds limits"));
        }
        self.ledger.entries = entries.into_values().collect();
        self.apply(inventory);
        let data = serde_json::to_vec(&self.ledger)?;
        if data.len() > 8 * 1024 * 1024 {
            return Err(io::Error::other("Ownership history exceeds storage limit"));
        }
        let name = format!("{}.tmp", new_id());
        let fd = fs::openat(
            &self.store.fd,
            &name,
            OFlags::WRONLY | OFlags::CREATE | OFlags::EXCL | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::from_raw_mode(0o600),
        )?;
        let mut file = File::from(fd);
        file.write_all(&data)?;
        file.sync_all()?;
        fs::renameat(&self.store.fd, name, &self.store.fd, "ownership.data")?;
        fs::fsync(&self.store.fd)?;
        Ok(())
    }

    pub fn apply(&self, inventory: &mut AppInventory) {
        for entry in &self.ledger.entries {
            if let Some(id) = &entry.claim.bundle_id {
                if entry.confirmed_missing {
                    inventory
                        .historically_missing
                        .insert(id.to_ascii_lowercase());
                } else {
                    inventory.historical_owners.insert(id.to_ascii_lowercase());
                }
            }
        }
        inventory
            .historically_missing
            .retain(|id| !inventory.historical_owners.contains(id));
    }
}
