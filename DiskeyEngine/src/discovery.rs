use std::io;
use std::path::{Path, PathBuf};

use rustix::fs::FileType;

use crate::catalog::chromium_profile;
use crate::filesystem::{Root, ScanContext};
use crate::inventory::protected_bundle_id;
use crate::{Activity, AppInventory, Rule, Selector};

pub(crate) fn protected(path: &Path) -> bool {
    let normalized = PathBuf::from(path.to_string_lossy().to_ascii_lowercase());
    let path = normalized.as_path();
    [
        ".ssh",
        ".gnupg",
        ".Trash",
        "Library/Keychains",
        "Library/Mail",
        "Library/Messages",
        "Library/Mobile Documents",
        "Library/CloudStorage",
        "Library/Daemon Containers",
        "Library/Application Support/DiskeyEngine",
        "Library/Application Support/FileProvider",
        "Library/Application Support/CloudDocs",
        "Library/Application Support/MobileSync",
        "Library/Caches/CloudKit",
        "Library/Caches/com.apple.bird",
        "Library/Caches/com.apple.cloudd",
        "Library/Caches/com.apple.FileProvider",
    ]
    .iter()
    .any(|prefix| {
        let prefix = prefix.to_ascii_lowercase();
        path.starts_with(&prefix) || Path::new(&prefix).starts_with(path)
    }) || path
        .components()
        .any(|part| part.as_os_str().to_string_lossy().contains("com~apple~"))
}

pub(crate) fn activity(rule: &Rule, inventory: &AppInventory) -> Activity {
    let Some(snapshot) = &inventory.native else {
        return Activity::Unknown;
    };
    activity_with(
        rule.owner_bundle_id.as_deref(),
        &rule.process_names,
        snapshot,
    )
}

pub(crate) fn activity_with(
    owner: Option<&str>,
    process_names: &[String],
    snapshot: &crate::NativeSnapshot,
) -> Activity {
    if !snapshot.processes_complete {
        return Activity::Unknown;
    }
    let owner = owner.map(|s| s.to_ascii_lowercase());
    if owner.as_ref().is_some_and(|id| {
        snapshot
            .running_bundle_ids
            .iter()
            .any(|running| running == id || running.starts_with(&format!("{id}.")))
    }) || process_names.iter().any(|name| {
        snapshot.process_names.iter().any(|running| {
            running.eq_ignore_ascii_case(name)
                || running
                    .to_ascii_lowercase()
                    .starts_with(&format!("{} (", name.to_ascii_lowercase()))
                || (matches!(
                    name.to_ascii_lowercase().as_str(),
                    "python" | "python3" | "pip" | "pip3" | "ruby"
                ) && running
                    .to_ascii_lowercase()
                    .strip_prefix(&name.to_ascii_lowercase())
                    .is_some_and(|suffix| {
                        !suffix.is_empty()
                            && suffix.bytes().any(|c| c.is_ascii_digit())
                            && suffix.bytes().all(|c| c.is_ascii_digit() || c == b'.')
                    }))
        })
    }) {
        return Activity::Running;
    }
    if process_names.is_empty() {
        return Activity::Unknown;
    }
    Activity::Idle
}

pub(crate) fn discover(
    root: &Root,
    inventory: &AppInventory,
    context: &mut ScanContext,
) -> Vec<(PathBuf, Rule)> {
    let mut targets = Vec::new();
    let support = Path::new("Library/Application Support");
    for app in children(root, support, context) {
        if context.stopped() {
            break;
        }
        if protected(&app) || root.open_dir(&app).is_err() {
            continue;
        }
        let marked = ["Local State", "Network Persistent State"]
            .iter()
            .any(|file| root.entry_type(&app.join(file)).ok() == Some(FileType::RegularFile));
        if !marked {
            continue;
        }
        let owner = owner_for(&app, inventory);
        let mut profiles = vec![app.clone()];
        profiles.extend(children(root, &app, context).into_iter().filter(|p| {
            p.file_name()
                .and_then(|n| n.to_str())
                .is_some_and(chromium_profile)
        }));
        for profile in profiles {
            for cache in [
                "Cache",
                "Code Cache",
                "GPUCache",
                "ShaderCache",
                "GrShaderCache",
                "DawnCache",
            ] {
                let path = profile.join(cache);
                if root.open_dir(&path).is_err() {
                    continue;
                }
                if cache == "Cache"
                    && root.open_dir(&path.join("Cache_Data")).is_err()
                    && !["index", "data_0"].iter().all(|name| {
                        root.entry_type(&path.join(name)).ok() == Some(FileType::RegularFile)
                    })
                {
                    continue;
                }
                targets.push((path.clone(), Rule {
                    id: format!("chromium.layout.{}", cache.replace(' ', "-").to_ascii_lowercase()),
                    selector: Selector::Exact { path: path.to_string_lossy().into_owned() },
                    owner_bundle_id: owner.clone(),
                    explanation: format!(
                        "{} {}. Found in the app’s browser-style data folder.",
                        app_title(&app),
                        match cache {
                            "Cache" => "web cache",
                            "Code Cache" => "code cache",
                            _ => "graphics cache",
                        }
                    ),
                    consequences: "Close the owning application and its helpers. Resources or generated code may need downloading or rebuilding. Offline service-worker storage, cookies, and local databases are excluded.".into(),
                    process_names: owner
                        .iter()
                        .filter_map(|_| app.file_name()?.to_str().map(str::to_owned))
                        .collect(),
                }));
            }
        }
    }
    for profile in children(root, Path::new("Library/Caches/Firefox/Profiles"), context) {
        let cache = profile.join("cache2");
        if root.open_dir(&cache.join("entries")).is_ok()
            && root.entry_type(&cache.join("index")).ok() == Some(FileType::RegularFile)
        {
            targets.push((cache.clone(), Rule {
                id: "firefox.http-cache".into(), selector: Selector::Exact { path: cache.to_string_lossy().into_owned() }, owner_bundle_id: Some("org.mozilla.firefox".into()),
                explanation: "Firefox cache2 directory identified by its index and entries layout.".into(), consequences: "Close Firefox first. Cached pages may need downloading again; profile settings and sessions are excluded.".into(), process_names: vec!["firefox".into()],
            }));
        }
    }
    targets.extend(app_caches(root, inventory, context));
    targets
}

/// Developer tools that keep a cache in `~/Library/Caches` under a plain name.
const TOOL_CACHES: &[(&str, &str, &[&str])] = &[
    ("electron", "Electron download", &["electron", "node"]),
    (
        "electron-builder",
        "electron-builder",
        &["electron-builder", "node"],
    ),
    ("node-gyp", "node-gyp", &["node-gyp", "node"]),
    ("typescript", "TypeScript", &["tsserver", "node"]),
    ("Yarn", "Yarn", &["yarn", "node"]),
    ("pnpm", "pnpm", &["pnpm", "node"]),
    ("deno", "Deno", &["deno"]),
    (
        "ms-playwright",
        "Playwright browser",
        &["playwright", "node"],
    ),
    ("uv", "uv package", &["uv", "python", "python3"]),
    ("go-build", "Go build", &["go"]),
    ("composer", "Composer", &["composer", "php"]),
    (
        "org.carthage.CarthageKit",
        "Carthage",
        &["carthage", "xcodebuild"],
    ),
    ("Zed", "Zed", &["zed", "Zed"]),
];

/// Folders that hold sign-in state, security software data, or user data despite living in Caches.
const KEPT_CACHE_WORDS: &[&str] = &[
    "account",
    "icloud",
    "appleid",
    "auth",
    "keychain",
    "passkit",
    "password",
    "bitwarden",
    "lastpass",
    "dashlane",
    "keepass",
    "yubi",
    "crowdstrike",
    "sentinel",
    "jamf",
    "eset",
    "vpn",
    "docker",
    "jetbrains",
    "huggingface",
    "pypoetry",
    "ollama",
];

fn app_title(folder: &Path) -> String {
    let name = folder.file_name().unwrap_or_default().to_string_lossy();
    let mut letters = name.chars();
    letters
        .next()
        .map(|first| first.to_uppercase().chain(letters).collect())
        .unwrap_or_default()
}

fn normalized(name: &str) -> String {
    name.chars()
        .filter(char::is_ascii_alphanumeric)
        .collect::<String>()
        .to_ascii_lowercase()
}

/// One item per cache folder that a known tool or an installed third-party app owns.
fn app_caches(
    root: &Root,
    inventory: &AppInventory,
    context: &mut ScanContext,
) -> Vec<(PathBuf, Rule)> {
    let apps: Vec<_> = inventory
        .code
        .iter()
        .filter(|code| code.parent_app.is_none() && !protected_bundle_id(&code.bundle_id))
        .collect();
    let mut found: Vec<(PathBuf, String, Option<String>, Vec<String>)> = Vec::new();
    for path in children(root, Path::new("Library/Caches"), context) {
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        if let Some((_, title, processes)) = TOOL_CACHES.iter().find(|(tool, _, _)| *tool == name) {
            let processes = processes.iter().map(|p| (*p).to_owned()).collect();
            found.push((path.clone(), (*title).to_owned(), None, processes));
            continue;
        }
        // Updater downloads are named after their app: "termius-updater", "com.vendor.App.ShipIt".
        let base = ["-updater", ".ShipIt", ".shipit"]
            .iter()
            .find_map(|suffix| name.strip_suffix(suffix))
            .unwrap_or(name);
        let owners: Vec<_> = apps
            .iter()
            .filter(|code| {
                code.bundle_id.eq_ignore_ascii_case(base)
                    || (normalized(base).len() >= 3
                        && normalized(&code.display_name) == normalized(base))
            })
            .collect();
        if let [owner] = owners[..] {
            found.push((
                path.clone(),
                owner.display_name.clone(),
                Some(owner.bundle_id.clone()),
                vec![owner.display_name.clone(), base.to_owned()],
            ));
        }
    }
    for container in children(root, Path::new("Library/Containers"), context) {
        let Some(owner) = container
            .file_name()
            .and_then(|n| n.to_str())
            .and_then(|id| {
                apps.iter()
                    .find(|code| code.bundle_id.eq_ignore_ascii_case(id))
            })
        else {
            continue;
        };
        found.push((
            container.join("Data/Library/Caches"),
            owner.display_name.clone(),
            Some(owner.bundle_id.clone()),
            vec![owner.display_name.clone()],
        ));
    }
    found
        .into_iter()
        .filter(|(path, _, _, _)| {
            let lower = path.to_string_lossy().to_ascii_lowercase();
            !KEPT_CACHE_WORDS.iter().any(|word| lower.contains(word))
                && root.entry_type(path).ok() == Some(FileType::Directory)
        })
        .map(|(path, name, owner, process_names)| {
            let rule = Rule {
                id: format!("app-cache.{}", path.to_string_lossy()),
                selector: Selector::Exact { path: path.to_string_lossy().into_owned() },
                owner_bundle_id: owner,
                explanation: format!("{name} cache. Files it saved to work faster, kept in a standard cache folder."),
                consequences: format!("Quit {name} first. It may start more slowly or download things again the next time you use it."),
                process_names,
            };
            (path, rule)
        })
        .collect()
}

fn owner_for(path: &Path, inventory: &AppInventory) -> Option<String> {
    let name = path.file_name()?.to_str()?;
    let mut owners = inventory
        .code
        .iter()
        .filter(|code| {
            code.parent_app.is_none()
                && (code.bundle_id.eq_ignore_ascii_case(name)
                    || code.display_name.eq_ignore_ascii_case(name))
        })
        .map(|code| code.bundle_id.clone())
        .collect::<Vec<_>>();
    owners.sort();
    owners.dedup();
    if owners.len() == 1 && !protected_bundle_id(&owners[0]) {
        owners.pop()
    } else {
        None
    }
}

pub(crate) fn children(root: &Root, path: &Path, context: &mut ScanContext) -> Vec<PathBuf> {
    if context.stopped() {
        return vec![];
    }
    match root.children(path, context) {
        Ok(children) => children,
        Err(error) if error.kind() == io::ErrorKind::NotFound => vec![],
        Err(error) => {
            context.io_issue(&root.path.join(path), error);
            vec![]
        }
    }
}
