use std::collections::BTreeSet;
use std::io::{self, Cursor};
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::filesystem::{Root, ScanContext};
use crate::{IssueKind, NativeSnapshot};

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Ownership {
    Present,
    NotObservedInScannedRoots,
    Unknown,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct InstalledCode {
    pub path: PathBuf,
    pub bundle_id: String,
    pub display_name: String,
    pub parent_app: Option<PathBuf>,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct AppInventory {
    pub scanned_roots: Vec<PathBuf>,
    pub bundle_ids: BTreeSet<String>,
    pub readable: bool,
    pub covers_all_install_locations: bool,
    pub covers_shared_groups: bool,
    pub code: Vec<InstalledCode>,
    pub native: Option<NativeSnapshot>,
    #[serde(default)]
    pub historical_owners: BTreeSet<String>,
    #[serde(default)]
    pub historically_missing: BTreeSet<String>,
    #[serde(default)]
    pub skipped_bundle_aliases: u64,
}

impl AppInventory {
    pub fn ownership(&self, bundle_id: &str) -> Ownership {
        let wanted = bundle_id.to_ascii_lowercase();
        if self.bundle_ids.iter().any(|id| {
            let id = id.to_ascii_lowercase();
            id == wanted
                || wanted.starts_with(&format!("{id}."))
                || id.starts_with(&format!("{wanted}."))
        }) {
            Ownership::Present
        } else if self.historical_owners.iter().any(|id| {
            id == &wanted
                || wanted.starts_with(&format!("{id}."))
                || id.starts_with(&format!("{wanted}."))
        }) {
            Ownership::Unknown
        } else if self.readable && !self.scanned_roots.is_empty() {
            Ownership::NotObservedInScannedRoots
        } else {
            Ownership::Unknown
        }
    }

    pub fn group_ownership(&self, group: &str) -> Ownership {
        let Some(native) = &self.native else {
            return Ownership::Unknown;
        };
        let group = group.to_ascii_lowercase();
        if native.claims.iter().any(|claim| {
            claim.groups.iter().any(|g| g.eq_ignore_ascii_case(&group))
                || claim.team_id.as_ref().is_some_and(|team| {
                    group.starts_with(&format!("{}.", team.to_ascii_lowercase()))
                })
        }) {
            Ownership::Present
        } else {
            Ownership::Unknown
        }
    }

    pub(crate) fn merge_native(&mut self, native: NativeSnapshot) {
        for claim in &native.claims {
            if let Some(id) = &claim.bundle_id {
                self.bundle_ids.insert(id.to_ascii_lowercase());
            }
        }
        self.bundle_ids.extend(
            native
                .running_bundle_ids
                .iter()
                .map(|id| id.to_ascii_lowercase()),
        );
        self.covers_shared_groups = self.covers_all_install_locations
            && native.signatures_complete
            && native.failures.is_empty()
            && self.readable;
        self.native = Some(native);
    }

    pub(crate) fn scan(roots: &[PathBuf], context: &mut ScanContext) -> Self {
        let initial_issues = context.issue_count;
        let mut inventory = Self::default();
        for path in roots {
            if context.stopped() {
                break;
            }
            match Root::open(path) {
                Ok(root) => {
                    inventory.scanned_roots.push(root.path.clone());
                    inventory.visit(&root, Path::new(""), 0, None, context);
                }
                Err(error) => context.io_issue(path, error),
            }
        }
        inventory.readable =
            context.issue_count == initial_issues && !context.stopped() && !roots.is_empty();
        inventory
    }

    fn visit(
        &mut self,
        root: &Root,
        path: &Path,
        depth: usize,
        parent_app: Option<&Path>,
        context: &mut ScanContext,
    ) {
        if context.stopped() {
            return;
        }
        if depth > 24 {
            context.issue(
                &root.path.join(path),
                IssueKind::LimitReached,
                "Application nesting limit reached",
            );
            return;
        }
        let children = match root.children(path, context) {
            Ok(children) => children,
            Err(error) => {
                context.io_issue(&root.path.join(path), error);
                return;
            }
        };
        for child in children {
            if context.stopped() {
                break;
            }
            let extension = child
                .extension()
                .and_then(|s| s.to_str())
                .unwrap_or("")
                .to_ascii_lowercase();
            let is_bundle = matches!(
                extension.as_str(),
                "app" | "xpc" | "appex" | "bundle" | "framework"
            );
            match root.entry_type(&child) {
                Ok(rustix::fs::FileType::Directory) => {}
                Ok(rustix::fs::FileType::Symlink) => {
                    if let Some(framework) = child
                        .ancestors()
                        .skip(1)
                        .find(|parent| parent.extension().is_some_and(|ext| ext == "framework"))
                        && match root.resolve_bundle_alias(&child, framework) {
                            Ok(_) => true,
                            // A dangling alias that stayed inside the framework points at
                            // nothing, so it cannot hide installed code.
                            Err(error) => error.kind() == io::ErrorKind::NotFound,
                        }
                    {
                        self.skipped_bundle_aliases += 1;
                        continue;
                    }
                    context.issue(
                        &root.path.join(child),
                        IssueKind::SymbolicLink,
                        "Application inventory does not follow symbolic links",
                    );
                    continue;
                }
                Ok(_) => continue,
                Err(error) => {
                    context.io_issue(&root.path.join(child), error);
                    continue;
                }
            }
            if is_bundle {
                let plist_path = child.join(if extension == "framework" {
                    "Resources/Info.plist"
                } else {
                    "Contents/Info.plist"
                });
                let resolved = if extension == "framework" {
                    root.resolve_bundle_alias(&plist_path, &child)
                } else {
                    Ok(plist_path.clone())
                };
                let result = resolved
                    .and_then(|path| root.read_file(&path, 1024 * 1024))
                    .and_then(|bytes| {
                        let plist = plist::Value::from_reader(Cursor::new(bytes))
                            .map_err(io::Error::other)?;
                        let id = plist
                            .as_dictionary()
                            .and_then(|d| d.get("CFBundleIdentifier"))
                            .and_then(plist::Value::as_string)
                            .filter(|id| valid_code_identifier(id))
                            .ok_or_else(|| {
                                io::Error::other("Missing or invalid CFBundleIdentifier")
                            })?;
                        let name = plist
                            .as_dictionary()
                            .and_then(|d| {
                                d.get("CFBundleDisplayName")
                                    .or_else(|| d.get("CFBundleName"))
                            })
                            .and_then(plist::Value::as_string)
                            .map(str::to_owned)
                            .unwrap_or_else(|| {
                                child
                                    .file_stem()
                                    .unwrap_or_default()
                                    .to_string_lossy()
                                    .into_owned()
                            });
                        Ok((id.to_ascii_lowercase(), name))
                    });
                match result {
                    Ok((id, name)) => {
                        self.bundle_ids.insert(id.clone());
                        self.code.push(InstalledCode {
                            path: root.path.join(&child),
                            bundle_id: id,
                            display_name: name,
                            parent_app: parent_app.map(Path::to_owned),
                        });
                    }
                    Err(error) => context.issue(
                        &root.path.join(&plist_path),
                        IssueKind::InvalidMetadata,
                        error,
                    ),
                }
                if extension == "framework" {
                    self.visit(root, &child, depth + 1, parent_app, context);
                    continue;
                }
                for code_dir in [
                    "Contents/Frameworks",
                    "Contents/PlugIns",
                    "Contents/XPCServices",
                    "Contents/Helpers",
                    "Contents/Library/LoginItems",
                    "Contents/Library/LaunchServices",
                ] {
                    let nested = child.join(code_dir);
                    let outer = parent_app
                        .map(Path::to_owned)
                        .unwrap_or_else(|| root.path.join(&child));
                    match root.open_dir(&nested) {
                        Ok(_) => self.visit(root, &nested, depth + 1, Some(&outer), context),
                        Err(error) if error.kind() == io::ErrorKind::NotFound => {}
                        Err(error) => context.io_issue(&root.path.join(&nested), error),
                    }
                }
            } else {
                self.visit(root, &child, depth + 1, parent_app, context);
            }
        }
    }
}

pub(crate) fn valid_bundle_id(id: &str) -> bool {
    let parts: Vec<_> = id.split('.').collect();
    parts.len() >= 3
        && parts.iter().all(|part| {
            !part.is_empty() && part.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'-')
        })
        && parts[0].bytes().all(|c| c.is_ascii_alphabetic())
}

pub(crate) fn valid_code_identifier(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 255
        && id.bytes().any(|c| c.is_ascii_alphabetic())
        && id
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'.' | b'-' | b'_'))
}

pub(crate) fn protected_bundle_id(id: &str) -> bool {
    let id = id.to_ascii_lowercase();
    id == "com.apple"
        || id.starts_with("com.apple.")
        || id == "app.diskey.mac"
        || id.starts_with("app.diskey.")
}
