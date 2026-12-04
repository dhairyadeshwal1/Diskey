use std::fs;
use std::io;
use std::path::PathBuf;

use diskey_engine::*;

struct Provider(NativeSnapshot);
impl NativeProvider for Provider {
    fn collect(&self, _: &NativeRequest, _: &Cancellation) -> io::Result<NativeSnapshot> {
        Ok(self.0.clone())
    }
}

struct Fixture {
    _temp: tempfile::TempDir,
    options: ScanOptions,
}
impl Fixture {
    fn new() -> Self {
        let temp = tempfile::tempdir().unwrap();
        let home = temp.path().join("home");
        let apps = temp.path().join("apps");
        fs::create_dir_all(&home).unwrap();
        fs::create_dir(&apps).unwrap();
        let mut options = ScanOptions::new(home, vec![apps]);
        options.now_unix_seconds = 2_000_000_000;
        Self {
            _temp: temp,
            options,
        }
    }
    fn write(&self, path: &str, bytes: &[u8]) {
        let path = self.options.home.join(path);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, bytes).unwrap();
    }
    fn scan(&self, snapshot: NativeSnapshot) -> ScanReport {
        DiskeyEngine::new()
            .unwrap()
            .scan_with_native(&self.options, Cancellation::default(), &Provider(snapshot))
            .unwrap()
    }
}

fn claim() -> NativeClaim {
    NativeClaim {
        path: PathBuf::from("/Volumes/Work/Editor.app"),
        bundle_id: Some("com.vendor.editor".into()),
        team_id: Some("TEAM123".into()),
        groups: vec!["group.com.vendor.shared".into()],
        source: "registered_application".into(),
        volume_id: Some("volume-a".into()),
    }
}
fn observed() -> NativeSnapshot {
    NativeSnapshot {
        schema_version: 1,
        observed_at: 100_000,
        claims: vec![claim()],
        signatures_complete: true,
        processes_complete: true,
        ..Default::default()
    }
}
fn absent(time: i64, volume: Option<&str>) -> NativeSnapshot {
    NativeSnapshot {
        schema_version: 1,
        observed_at: time,
        registration_checked: ["com.vendor.editor".into()].into_iter().collect(),
        path_observations: vec![NativePathObservation {
            path: claim().path,
            exists: false,
            absence_verified: true,
            volume_id: volume.map(str::to_owned),
        }],
        ..Default::default()
    }
}

#[test]
fn registered_external_apps_and_signing_groups_protect_their_storage() {
    let f = Fixture::new();
    f.write(
        "Library/Application Support/com.vendor.editor/document",
        b"keep",
    );
    let report = f.scan(observed());
    assert!(report.candidates.is_empty());
    assert_eq!(
        report.inventory.ownership("com.vendor.editor"),
        Ownership::Present
    );
    assert_eq!(
        report.inventory.group_ownership("group.com.vendor.shared"),
        Ownership::Present
    );
    assert_eq!(
        report.inventory.group_ownership("TEAM123.other-product"),
        Ownership::Present
    );
    assert_eq!(
        report.inventory.group_ownership("TEAM999.other-product"),
        Ownership::Unknown
    );
    assert!(!report.inventory.covers_all_install_locations);
    assert!(!report.inventory.covers_shared_groups);
}

#[test]
fn offline_and_replaced_volumes_preserve_historical_ownership() {
    let mut f = Fixture::new();
    f.options.remember_ownership = true;
    f.write(
        "Library/Application Support/com.vendor.editor/document",
        b"keep",
    );
    f.scan(observed());
    for volume in [None, Some("system-volume"), Some("replacement-volume")] {
        let report = f.scan(absent(500_000, volume));
        assert_eq!(
            report.inventory.ownership("com.vendor.editor"),
            Ownership::Unknown
        );
        assert!(report.candidates.is_empty());
    }
}

#[test]
fn confirmed_absence_requires_two_observations_on_same_volume_separated_by_a_day() {
    let mut f = Fixture::new();
    f.options.remember_ownership = true;
    f.write(
        "Library/Application Support/com.vendor.editor/document",
        b"keep",
    );
    f.scan(observed());
    assert!(
        f.scan(absent(200_000, Some("volume-a")))
            .candidates
            .is_empty()
    );
    assert!(
        f.scan(absent(200_010, Some("volume-a")))
            .candidates
            .is_empty()
    );
    let report = f.scan(absent(286_401, Some("volume-a")));
    assert!(
        report
            .inventory
            .historically_missing
            .contains("com.vendor.editor")
    );
    assert_eq!(report.candidates.len(), 1);
    assert_eq!(
        report.candidates[0].kind,
        CandidateKind::PossibleAppLeftover
    );
    assert!(!report.candidates[0].selected_by_default);
    assert!(f.scan(observed()).candidates.is_empty());
}

#[test]
fn native_failure_does_not_turn_absence_of_evidence_into_leftovers() {
    struct Broken;
    impl NativeProvider for Broken {
        fn collect(&self, _: &NativeRequest, _: &Cancellation) -> io::Result<NativeSnapshot> {
            Err(io::Error::other("unavailable"))
        }
    }
    let f = Fixture::new();
    f.write(
        "Library/Application Support/com.vendor.editor/document",
        b"keep",
    );
    let report = DiskeyEngine::new()
        .unwrap()
        .scan_with_native(&f.options, Cancellation::default(), &Broken)
        .unwrap();
    assert!(report.candidates.is_empty());
    assert!(!report.inventory.readable);
    assert!(!report.issues.is_empty());
}

#[test]
fn chromium_discovery_requires_layout_markers_and_preserves_offline_content() {
    let f = Fixture::new();
    f.write(
        "Library/Application Support/ElectronTool/Local State",
        b"{}",
    );
    f.write(
        "Library/Application Support/ElectronTool/Cache/Cache_Data/blob",
        b"cache",
    );
    f.write(
        "Library/Application Support/ElectronTool/Service Worker/CacheStorage/offline",
        b"important",
    );
    f.write(
        "Library/Application Support/ElectronTool/IndexedDB/document",
        b"important",
    );
    f.write(
        "Library/Application Support/Unmarked/Cache/Cache_Data/blob",
        b"unknown",
    );
    f.write(
        "Library/Application Support/ElectronTool/Profile 1/Cache/personal",
        b"unknown layout",
    );
    let report = f.scan(observed());
    assert_eq!(report.candidates.len(), 1);
    assert!(report.candidates[0].path.ends_with("ElectronTool/Cache"));
    assert_eq!(report.candidates[0].activity, Activity::Unknown);
}

#[test]
fn cloud_roots_are_excluded_even_when_they_resemble_browser_data() {
    let f = Fixture::new();
    for root in ["CloudDocs", "FileProvider", "MobileSync", "DiskeyEngine"] {
        f.write(
            &format!("Library/Application Support/{root}/Local State"),
            b"{}",
        );
        f.write(
            &format!("Library/Application Support/{root}/Cache/Cache_Data/blob"),
            b"keep",
        );
    }
    assert!(f.scan(observed()).candidates.is_empty());
}

#[test]
fn firefox_requires_both_index_and_entries() {
    let f = Fixture::new();
    f.write("Library/Caches/Firefox/Profiles/one/cache2/index", b"index");
    f.write(
        "Library/Caches/Firefox/Profiles/one/cache2/entries/blob",
        b"cache",
    );
    f.write(
        "Library/Caches/Firefox/Profiles/two/cache2/entries/blob",
        b"unknown",
    );
    f.write(
        "Library/Caches/Firefox/Profiles/one/storage/permanent/blob",
        b"keep",
    );
    let report = f.scan(observed());
    assert_eq!(report.candidates.len(), 1);
    assert_eq!(report.candidates[0].rule_id, "firefox.http-cache");
}

#[test]
fn corrupt_history_fails_closed_for_leftover_inference() {
    let mut f = Fixture::new();
    f.options.remember_ownership = true;
    f.write(
        "Library/Application Support/com.vendor.editor/document",
        b"keep",
    );
    f.scan(observed());
    f.write(
        "Library/Application Support/DiskeyEngine/Ownership/ownership.data",
        b"invalid",
    );
    let report = f.scan(absent(500_000, Some("volume-a")));
    assert!(!report.inventory.readable);
    assert!(report.candidates.is_empty());
}

#[test]
fn versioned_python_processes_block_pip_cache_cleanup() {
    let f = Fixture::new();
    f.write("Library/Caches/pip/http-v2/blob", b"cache");
    let mut snapshot = observed();
    snapshot.process_names.insert("python3.14".into());
    let report = f.scan(snapshot);
    assert_eq!(report.candidates[0].activity, Activity::Running);
}

#[test]
fn protected_names_are_case_insensitive_on_macos() {
    let f = Fixture::new();
    f.write(
        "Library/Application Support/fIlEpRoViDeR/Local State",
        b"{}",
    );
    f.write(
        "Library/Application Support/fIlEpRoViDeR/Cache/Cache_Data/blob",
        b"keep",
    );
    assert!(f.scan(observed()).candidates.is_empty());
}
