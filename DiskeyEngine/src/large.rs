//! Read-only search for large things only the user can judge: installers, AI models, backups,
//! virtual machines. Nothing here is a cache, so nothing is ever selected on the user's behalf.

use std::io;
use std::path::{Path, PathBuf};

use serde::Serialize;

use rustix::fs::FileType;

use crate::filesystem::{Cancellation, ProgressObserver, Root, ScanContext, ScanLimits};
use crate::{FileIdentity, Measurement};

const MINIMUM_BYTES: u64 = 50 * 1024 * 1024;
const INSTALLER_MINIMUM_BYTES: u64 = 1024 * 1024;
const SETTLED_SECONDS: i64 = 7 * 86_400;

#[derive(Clone, Debug, Serialize)]
pub struct LargeItem {
    pub path: PathBuf,
    pub kind: &'static str,
    pub title: String,
    pub measurement: Measurement,
    pub identity: FileIdentity,
    /// False when another app manages the item and moving it by hand would break that app's records.
    pub removable: bool,
}

#[derive(Clone, Debug, Serialize)]
pub struct LargeReport {
    pub schema_version: u32,
    pub read_only: bool,
    pub items: Vec<LargeItem>,
    pub local_snapshots: Vec<String>,
    pub issues: Vec<String>,
    pub cancelled: bool,
}

pub struct LargeOptions {
    pub home: PathBuf,
    pub application_roots: Vec<PathBuf>,
    pub system_simulators: PathBuf,
    pub now_unix_seconds: i64,
    pub progress: Option<ProgressObserver>,
}

struct Search<'a> {
    root: &'a Root,
    context: ScanContext,
    now: i64,
    items: Vec<LargeItem>,
    issues: Vec<String>,
}

impl Search<'_> {
    fn children(&mut self, relative: &str) -> Vec<PathBuf> {
        match self.root.children(Path::new(relative), &mut self.context) {
            Ok(children) => children,
            Err(error) if error.kind() == io::ErrorKind::NotFound => vec![],
            Err(error) => {
                self.issues.push(format!("{relative}: {error}"));
                vec![]
            }
        }
    }

    fn add(&mut self, relative: &Path, kind: &'static str, title: String, removable: bool) {
        self.add_over(relative, kind, title, removable, MINIMUM_BYTES);
    }

    fn add_over(
        &mut self,
        relative: &Path,
        kind: &'static str,
        title: String,
        removable: bool,
        minimum: u64,
    ) -> bool {
        // Protected folders may be shown for information, never offered for removal.
        if self.context.stopped() || (removable && crate::discovery::protected(relative)) {
            return false;
        }
        match self.root.measure_entry(relative, &mut self.context) {
            Ok((measurement, identity)) if measurement.logical_bytes >= minimum => {
                self.items.push(LargeItem {
                    path: self.root.path.join(relative),
                    kind,
                    title,
                    measurement,
                    identity,
                    removable,
                });
                true
            }
            Ok(_) => false,
            Err(error) if error.kind() == io::ErrorKind::NotFound => false,
            Err(error) => {
                self.issues.push(format!("{}: {error}", relative.display()));
                false
            }
        }
    }

    /// Files a download or an installer leaves behind once it has done its job.
    fn downloads(&mut self, folder: &str) {
        for path in self.children(folder) {
            let name = file_name(&path);
            let lower = name.to_lowercase();
            let extension = lower.rsplit('.').next().unwrap_or_default();
            let kind = match extension {
                "dmg" | "pkg" | "mpkg" | "xip" | "iso" | "ipsw" => "installer",
                "crdownload" | "part" | "download" => "unfinished_download",
                _ => continue,
            };
            if lower.starts_with('.') {
                continue;
            }
            let before = self.items.len();
            if self.add_over(&path, kind, name, true, INSTALLER_MINIMUM_BYTES) {
                let recent = self.items[before]
                    .measurement
                    .newest_modified_unix_seconds
                    .is_none_or(|time| time > self.now - SETTLED_SECONDS);
                if recent {
                    self.items.truncate(before);
                }
            }
        }
    }

    fn each(&mut self, folder: &str, kind: &'static str, removable: bool, suffix: Option<&str>) {
        for path in self.children(folder) {
            let name = file_name(&path);
            if name.starts_with('.') || suffix.is_some_and(|suffix| !name.ends_with(suffix)) {
                continue;
            }
            let title = suffix
                .and_then(|suffix| name.strip_suffix(suffix))
                .unwrap_or(&name)
                .to_owned();
            self.add(&path, kind, title, removable);
        }
    }
}

/// Names of Time Machine snapshots kept on the startup disk. Empty when the list can't be read.
fn local_snapshots() -> Vec<String> {
    std::process::Command::new("/usr/bin/tmutil")
        .args(["listlocalsnapshots", "/"])
        .stdin(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .output()
        .ok()
        .filter(|output| output.status.success())
        .map(|output| {
            String::from_utf8_lossy(&output.stdout)
                .lines()
                .filter(|line| line.starts_with("com.apple."))
                .map(str::to_owned)
                .collect()
        })
        .unwrap_or_default()
}

fn file_name(path: &Path) -> String {
    path.file_name()
        .unwrap_or_default()
        .to_string_lossy()
        .into_owned()
}

pub fn find_large(options: &LargeOptions, cancellation: Cancellation) -> io::Result<LargeReport> {
    let root = Root::open(&options.home)?;
    let limits = ScanLimits {
        max_entries: 20_000_000,
        ..ScanLimits::default()
    };
    let mut context = ScanContext::new(limits.clone(), cancellation.clone());
    context.progress = options.progress.clone();
    context.phase("large_items");
    let mut search = Search {
        root: &root,
        context,
        now: options.now_unix_seconds,
        items: Vec::new(),
        issues: Vec::new(),
    };

    search.downloads("Downloads");
    search.downloads("Desktop");
    for device in ["iPhone", "iPad", "iPod"] {
        search.each(
            &format!("Library/iTunes/{device} Software Updates"),
            "installer",
            true,
            Some(".ipsw"),
        );
    }

    search.add(
        Path::new(".ollama/models"),
        "ai_model",
        "Ollama models".into(),
        true,
    );
    for path in search.children(".cache/huggingface/hub") {
        let name = file_name(&path);
        if let Some(model) = name
            .strip_prefix("models--")
            .or_else(|| name.strip_prefix("datasets--"))
        {
            search.add(&path, "ai_model", model.replace("--", "/"), true);
        }
    }
    for store in [".lmstudio/models", ".cache/lm-studio/models"] {
        for publisher in search.children(store) {
            if search.root.entry_type(&publisher).ok() != Some(FileType::Directory) {
                continue;
            }
            let publisher_name = file_name(&publisher);
            for model in search.children(&publisher.to_string_lossy()) {
                let title = format!("{publisher_name}/{}", file_name(&model));
                search.add(&model, "ai_model", title, true);
            }
        }
    }
    for (path, title) in [
        (".cache/torch/hub", "PyTorch Hub models"),
        (".cache/whisper", "Whisper models"),
        (
            "Library/Application Support/nomic.ai/GPT4All",
            "GPT4All models",
        ),
        (
            "Library/Application Support/DiffusionBee",
            "DiffusionBee models",
        ),
    ] {
        search.add(Path::new(path), "ai_model", title.into(), true);
    }

    for day in search.children("Library/Developer/Xcode/Archives") {
        search.each(
            &day.to_string_lossy(),
            "xcode_archive",
            true,
            Some(".xcarchive"),
        );
    }
    search.add(
        Path::new("Library/Developer/CoreSimulator/Devices"),
        "simulator",
        "Simulator devices".into(),
        false,
    );
    search.each(
        "Library/Application Support/MobileSync/Backup",
        "device_backup",
        false,
        None,
    );
    search.each("Parallels", "virtual_machine", false, Some(".pvm"));
    search.each(
        "Virtual Machines.localized",
        "virtual_machine",
        false,
        Some(".vmwarevm"),
    );
    search.each(
        "Library/Containers/com.utmapp.UTM/Data/Documents",
        "virtual_machine",
        false,
        Some(".utm"),
    );
    for (path, title) in [
        (
            "Library/Containers/com.docker.docker/Data/vms",
            "Docker Desktop disk",
        ),
        (
            "Library/Group Containers/HUAQ24HBR6.dev.orbstack/data",
            "OrbStack disk",
        ),
        (".colima", "Colima virtual machines"),
        (".lima", "Lima virtual machines"),
    ] {
        search.add(Path::new(path), "virtual_machine", title.into(), false);
    }

    let Search {
        context,
        mut items,
        mut issues,
        ..
    } = search;
    let mut cancelled = context.stopped() && cancellation.is_cancelled();

    let mut outside = |directory: &Path,
                       kind: &'static str,
                       wanted: &dyn Fn(&str) -> bool,
                       title: &dyn Fn(&str) -> String| {
        let Ok(root) = Root::open(directory) else {
            return;
        };
        let mut context = ScanContext::new(limits.clone(), cancellation.clone());
        context.progress = options.progress.clone();
        let Ok(children) = root.children(Path::new(""), &mut context) else {
            return;
        };
        for child in children {
            let name = file_name(&child);
            if !wanted(&name) {
                continue;
            }
            match root.measure_entry(&child, &mut context) {
                Ok((measurement, identity)) if measurement.logical_bytes >= MINIMUM_BYTES => {
                    items.push(LargeItem {
                        path: root.path.join(&child),
                        kind,
                        title: title(&name),
                        measurement,
                        identity,
                        removable: false,
                    });
                }
                Ok(_) => {}
                Err(error) => issues.push(format!("{}: {error}", root.path.join(&child).display())),
            }
        }
        cancelled |= cancellation.is_cancelled();
    };
    for applications in &options.application_roots {
        outside(
            applications,
            "installer",
            &|name| name.starts_with("Install macOS") && name.ends_with(".app"),
            &|name| name.trim_end_matches(".app").to_owned(),
        );
    }
    outside(
        &options.system_simulators,
        "simulator",
        &|name| matches!(name, "Volumes" | "Images" | "Cryptex"),
        &|name| match name {
            "Images" => "Simulator system downloads".into(),
            _ => "Installed simulator systems".into(),
        },
    );

    items.sort_by(|a, b| {
        b.measurement
            .logical_bytes
            .cmp(&a.measurement.logical_bytes)
            .then_with(|| a.path.cmp(&b.path))
    });
    Ok(LargeReport {
        schema_version: 1,
        read_only: true,
        items,
        local_snapshots: local_snapshots(),
        issues,
        cancelled,
    })
}
