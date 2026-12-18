use diskey_engine::{Cancellation, LargeOptions, find_large};
use std::fs;
use std::path::Path;
use std::time::{Duration, SystemTime};

const NOW: i64 = 2_000_000_000;

fn write(home: &Path, relative: &str, megabytes: usize, age_days: u64) {
    let path = home.join(relative);
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    let file = fs::File::create(&path).unwrap();
    file.set_len((megabytes * 1024 * 1024) as u64).unwrap();
    file.set_modified(SystemTime::UNIX_EPOCH + Duration::from_secs(NOW as u64 - age_days * 86_400))
        .unwrap();
}

#[test]
fn finds_old_installers_models_and_managed_stores_without_offering_recent_or_small_ones() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let (home, apps, simulators) = (base.join("home"), base.join("apps"), base.join("sims"));
    write(&home, "Downloads/Old.dmg", 3, 30);
    write(&home, "Downloads/Fresh.dmg", 3, 1);
    write(&home, "Downloads/movie.mp4.crdownload", 3, 30);
    write(&home, "Downloads/Report.pdf", 3, 30);
    write(&home, "Downloads/Folder/Nested.dmg", 3, 30);
    write(&home, ".ollama/models/blobs/sha256-a", 60, 30);
    write(
        &home,
        ".cache/huggingface/hub/models--org--big/blob",
        60,
        30,
    );
    write(
        &home,
        ".cache/huggingface/hub/models--org--tiny/blob",
        1,
        30,
    );
    write(
        &home,
        "Library/Application Support/MobileSync/Backup/0000-AAAA/Manifest.db",
        60,
        30,
    );
    write(&home, "Parallels/Windows.pvm/disk.hdd", 60, 30);
    write(
        &apps,
        "Install macOS Tahoe.app/Contents/SharedSupport/SharedSupport.dmg",
        60,
        30,
    );
    write(&apps, "Other.app/Contents/blob", 60, 30);
    write(&simulators, "Volumes/iOS_23A/runtime", 60, 30);
    fs::create_dir_all(home.join("Movies")).unwrap();
    std::os::unix::fs::symlink(home.join("Movies"), home.join("Downloads/Link.dmg")).unwrap();

    let report = find_large(
        &LargeOptions {
            home: home.clone(),
            application_roots: vec![apps.clone()],
            system_simulators: simulators.clone(),
            now_unix_seconds: NOW,
            progress: None,
        },
        Cancellation::default(),
    )
    .unwrap();
    let mut found: Vec<_> = report
        .items
        .iter()
        .map(|item| {
            let path = item.path.strip_prefix(&base).unwrap().to_str().unwrap();
            (path, item.kind, item.removable)
        })
        .collect();
    found.sort();
    assert_eq!(
        found,
        [
            ("apps/Install macOS Tahoe.app", "installer", false),
            (
                "home/.cache/huggingface/hub/models--org--big",
                "ai_model",
                true
            ),
            ("home/.ollama/models", "ai_model", true),
            ("home/Downloads/Old.dmg", "installer", true),
            (
                "home/Downloads/movie.mp4.crdownload",
                "unfinished_download",
                true
            ),
            (
                "home/Library/Application Support/MobileSync/Backup/0000-AAAA",
                "device_backup",
                false
            ),
            ("home/Parallels/Windows.pvm", "virtual_machine", false),
            ("sims/Volumes", "simulator", false),
        ]
    );
    let model = report.items.iter().find(|i| i.title == "org/big").unwrap();
    assert_eq!(model.measurement.logical_bytes, 60 * 1024 * 1024);
    assert!(report.read_only);
}
