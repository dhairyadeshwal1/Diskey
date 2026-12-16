use std::fs;
use std::os::unix::fs::{PermissionsExt, symlink};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Arc, Mutex};

use diskey_engine::*;

struct Fixture {
    temp: tempfile::TempDir,
    options: StorageOptions,
}

impl Fixture {
    fn new() -> Self {
        let temp = tempfile::tempdir().unwrap();
        let mut options = StorageOptions::new(temp.path().join("home"));
        options.shared_library = Some(temp.path().join("shared"));
        options.virtual_memory = Some(temp.path().join("VM"));
        for root in [
            &options.home,
            options.shared_library.as_ref().unwrap(),
            options.virtual_memory.as_ref().unwrap(),
        ] {
            fs::create_dir(root).unwrap();
        }
        Self { temp, options }
    }
    fn write(&self, path: &str, bytes: &[u8]) -> PathBuf {
        write(&self.options.home, path, bytes)
    }
    fn scan(&self) -> StorageReport {
        DiskeyEngine::new()
            .unwrap()
            .inspect_storage(&self.options, Cancellation::default())
            .unwrap()
    }
}

fn write(root: &Path, path: &str, bytes: &[u8]) -> PathBuf {
    let path = root.join(path);
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(&path, bytes).unwrap();
    path
}

#[test]
fn inspection_keeps_personal_and_system_storage_separate_from_cleanup() {
    let f = Fixture::new();
    let cache = f.write(
        "Library/Application Support/Code/CachedExtensionVSIXs/archive",
        b"cache",
    );
    let settings = f.write(
        "Library/Application Support/Code/User/settings",
        b"settings",
    );
    let worlds = f.write(
        "Library/Application Support/minecraft/saves/world",
        b"precious world",
    );
    let backup = f.write(
        "Library/Application Support/MobileSync/Backup/device",
        b"backup",
    );
    f.write("Library/Developer/CoreSimulator/Devices/device", b"device");
    f.write(
        "Library/Caches/com.microsoft.VSCode.ShipIt/update",
        b"update",
    );
    write(
        f.options.shared_library.as_ref().unwrap(),
        "Developer/CoreSimulator/Caches/dyld/dyld_sim_shared_cache_arm64",
        b"simulator",
    );
    write(
        f.options.virtual_memory.as_ref().unwrap(),
        "swapfile0",
        b"swap",
    );
    let report = f.scan();
    assert!(report.read_only);
    assert_eq!(report.caches.len(), 1);
    assert_eq!(report.caches[0].rule_id, "vscode.extension-installers");
    assert_eq!(report.storage_details.len(), 6);
    assert!(
        report
            .storage_details
            .iter()
            .all(|item| item.measurement.complete)
    );
    assert!(report.findings.is_empty());
    assert_eq!(fs::read(worlds).unwrap(), b"precious world");
    assert_eq!(fs::read(backup).unwrap(), b"backup");
    assert_eq!(fs::read(cache).unwrap(), b"cache");
    assert_eq!(fs::read(settings).unwrap(), b"settings");
    assert!(
        !f.options
            .home
            .join("Library/Application Support/DiskeyEngine")
            .exists()
    );
    assert!(
        !serde_json::to_value(&report).unwrap()["storage_details"][0]
            .as_object()
            .unwrap()
            .contains_key("removal")
    );
}

#[test]
fn optional_library_inspection_includes_files_and_unknown_folders() {
    let mut f = Fixture::new();
    f.write("Library/Logs/report.log", b"log file");
    f.write("Library/Caches/Unknown/data", b"unknown");
    let shared = write(
        f.options.shared_library.as_ref().unwrap(),
        "Application Support/Tool/document",
        b"shared work",
    );
    assert!(f.scan().findings.is_empty());
    f.options.include_other_storage = true;
    let report = f.scan();
    let log = report
        .findings
        .iter()
        .find(|item| item.name == "report.log")
        .unwrap();
    assert_eq!(log.measurement.logical_bytes, 8);
    assert!(log.measurement.complete);
    assert!(report.findings.iter().any(|item| item.name == "Unknown"));
    assert!(report.findings.iter().any(|item| item.name == "Tool"));
    assert!(report.caches.is_empty());
    assert_eq!(fs::read(shared).unwrap(), b"shared work");
}

#[test]
fn linked_storage_ancestors_cannot_redirect_inspection() {
    let mut f = Fixture::new();
    let outside = f.temp.path().join("outside");
    write(&outside, "CoreSimulator/Devices/private", b"do not inspect");
    fs::create_dir_all(f.options.home.join("Library")).unwrap();
    symlink(&outside, f.options.home.join("Library/Developer")).unwrap();
    f.options.include_other_storage = true;
    let report = f.scan();
    assert!(!report.issues.is_empty());
    assert!(
        report
            .storage_details
            .iter()
            .all(|item| item.measurement.logical_bytes == 0)
    );
    assert!(
        report
            .findings
            .iter()
            .all(|item| item.measurement.logical_bytes == 0)
    );
    assert_eq!(
        fs::read(outside.join("CoreSimulator/Devices/private")).unwrap(),
        b"do not inspect"
    );
}

#[test]
fn unreadable_storage_is_reported_as_incomplete_not_empty() {
    let f = Fixture::new();
    let file = f.write("Library/Application Support/minecraft/world", b"world");
    let directory = file.parent().unwrap();
    fs::set_permissions(directory, fs::Permissions::from_mode(0o0)).unwrap();
    let inaccessible = fs::read_dir(directory).is_err();
    let report = f.scan();
    fs::set_permissions(directory, fs::Permissions::from_mode(0o700)).unwrap();
    if !inaccessible {
        return;
    }
    let item = report
        .storage_details
        .iter()
        .find(|item| item.name == "Minecraft data")
        .unwrap();
    assert!(!item.measurement.complete);
    assert!(!report.issues.is_empty());
}

#[test]
fn storage_and_cache_inspection_share_one_entry_budget_and_progress_counter() {
    let mut f = Fixture::new();
    for i in 0..100 {
        f.write(
            &format!("Library/Developer/CoreSimulator/Devices/{i}"),
            b"device",
        );
    }
    f.options.limits.max_entries = 20;
    f.options.include_other_storage = true;
    let observations = Arc::new(Mutex::new(Vec::new()));
    let sink = observations.clone();
    f.options.progress = Some(ProgressObserver(Arc::new(move |progress| {
        sink.lock().unwrap().push(progress.visited_entries)
    })));
    let report = f.scan();
    assert!(report.budget_exhausted);
    assert!(report.visited_entries <= 20);
    assert!(
        report
            .storage_details
            .iter()
            .any(|item| !item.measurement.complete)
    );
    assert!(
        observations
            .lock()
            .unwrap()
            .windows(2)
            .all(|pair| pair[0] <= pair[1])
    );
}

#[test]
fn cancellation_and_missing_optional_roots_are_handled_without_writes() {
    let mut f = Fixture::new();
    f.options.shared_library = Some(f.temp.path().join("missing-shared"));
    f.options.virtual_memory = Some(f.temp.path().join("missing-vm"));
    assert!(f.scan().issues.is_empty());
    let token = Cancellation::default();
    token.cancel();
    let report = DiskeyEngine::new()
        .unwrap()
        .inspect_storage(&f.options, token)
        .unwrap();
    assert!(report.cancelled);
    assert!(report.caches.is_empty() && report.storage_details.is_empty());
    assert!(!f.options.shared_library.unwrap().exists());
}

#[test]
fn storage_cli_emits_progress_and_a_read_only_report_without_native_helpers() {
    let f = Fixture::new();
    f.write("Library/Logs/test.log", b"log");
    let output = Command::new(env!("CARGO_BIN_EXE_diskey-engine"))
        .arg("storage")
        .arg("--home")
        .arg(&f.options.home)
        .arg("--include-other-storage")
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let messages = String::from_utf8(output.stdout)
        .unwrap()
        .lines()
        .map(|line| serde_json::from_str::<serde_json::Value>(line).unwrap())
        .collect::<Vec<_>>();
    assert_eq!(messages[0]["event"], "progress");
    let last = messages.last().unwrap();
    assert_eq!(last["event"], "storage");
    assert_eq!(last["storage"]["read_only"], true);
    assert_eq!(last["storage"]["findings"][0]["name"], "test.log");
}

#[test]
fn breakdown_groups_do_not_overlap_and_cover_places_outside_home() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let write = |relative: &str, bytes: usize| {
        let path = base.join(relative);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, vec![7u8; bytes]).unwrap();
    };
    write("home/Library/Caches/app/blob", 40_000);
    write("cache/clang/module", 20_000);
    write("home/Library/Application Support/App/data", 80_000);
    write(
        "home/Library/Application Support/MobileSync/Backup/a/db",
        160_000,
    );
    write("home/Library/Containers/com.apple.mail/Data/mail", 320_000);
    write("home/Library/Containers/org.app/Data/file", 16_000);
    write("system/private/var/log/system.log", 640_000);
    write("temp/scratch", 8_000);
    let mut options = StorageOptions::new(base.join("home"));
    options.user_cache = Some(base.join("cache"));
    options.user_temp = Some(base.join("temp"));
    options.system_root = Some(base.join("system"));
    let report = DiskeyEngine::new()
        .unwrap()
        .inspect_storage(&options, Cancellation::default())
        .unwrap();
    let size = |id: &str| {
        report
            .breakdown
            .iter()
            .find(|group| group.id == id)
            .map_or(0, |group| group.allocated_bytes)
    };
    let blocks = |bytes: u64| bytes.div_ceil(4096) * 4096;
    assert_eq!(size("app_caches"), blocks(40_000) + blocks(20_000));
    assert_eq!(size("app_data"), blocks(80_000) + blocks(16_000));
    assert_eq!(size("device_backups"), blocks(160_000));
    assert_eq!(size("mail_messages"), blocks(320_000));
    assert_eq!(size("logs"), blocks(640_000));
    assert_eq!(size("temporary"), blocks(8_000));
    assert_eq!(size("memory"), 0);
    assert!(report.breakdown.iter().all(|group| group.complete));
    assert!(
        report
            .breakdown
            .windows(2)
            .all(|pair| pair[0].allocated_bytes >= pair[1].allocated_bytes)
    );
}
