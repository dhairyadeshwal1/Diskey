use std::fs::{self, File, FileTimes};
use std::os::unix::fs::{PermissionsExt, symlink};
use std::path::{Path, PathBuf};
use std::time::{Duration, UNIX_EPOCH};

use diskey_engine::{
    Cancellation, CandidateKind, Catalog, DiskeyEngine, IssueKind, Ownership, ScanOptions,
    ScanReport,
};
use tempfile::TempDir;

struct Fixture {
    _directory: TempDir,
    home: PathBuf,
    apps: PathBuf,
}

impl Fixture {
    fn new() -> Self {
        let directory = tempfile::tempdir().unwrap();
        let home = directory.path().join("home");
        let apps = directory.path().join("Applications");
        fs::create_dir_all(&home).unwrap();
        fs::create_dir(&apps).unwrap();
        Self {
            _directory: directory,
            home,
            apps,
        }
    }

    fn write(&self, relative: &str, bytes: &[u8]) -> PathBuf {
        let path = self.home.join(relative);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, bytes).unwrap();
        path
    }

    fn app(&self, relative: &str, id: &str, binary: bool) {
        let path = self.apps.join(relative).join("Contents/Info.plist");
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        let mut dictionary = plist::Dictionary::new();
        dictionary.insert("CFBundleIdentifier".into(), plist::Value::String(id.into()));
        let value = plist::Value::Dictionary(dictionary);
        if binary {
            value.to_file_binary(path).unwrap();
        } else {
            value.to_file_xml(path).unwrap();
        }
    }

    fn options(&self) -> ScanOptions {
        let mut options = ScanOptions::new(self.home.clone(), vec![self.apps.clone()]);
        options.now_unix_seconds = 2_000_000_000;
        options
    }

    fn scan(&self) -> ScanReport {
        DiskeyEngine::new()
            .unwrap()
            .scan(&self.options(), Cancellation::default())
            .unwrap()
    }
}

fn set_modified(path: &Path, seconds: u64) {
    File::open(path)
        .unwrap()
        .set_times(FileTimes::new().set_modified(UNIX_EPOCH + Duration::from_secs(seconds)))
        .unwrap();
}

#[test]
fn versioned_framework_aliases_do_not_hide_helpers_or_make_inventory_incomplete() {
    let fixture = Fixture::new();
    fixture.app("Editor.app", "com.vendor.editor", false);
    let framework = fixture
        .apps
        .join("Editor.app/Contents/Frameworks/Library.framework");
    let resources = framework.join("Versions/A/Resources");
    fs::create_dir_all(&resources).unwrap();
    let mut dictionary = plist::Dictionary::new();
    dictionary.insert(
        "CFBundleIdentifier".into(),
        plist::Value::String("org.vendor.framework".into()),
    );
    plist::Value::Dictionary(dictionary)
        .to_file_xml(resources.join("Info.plist"))
        .unwrap();
    fixture.app(
        "Editor.app/Contents/Frameworks/Library.framework/Versions/A/Helpers/Updater.app",
        "org.updater.service",
        false,
    );
    symlink("A", framework.join("Versions/Current")).unwrap();
    symlink("Versions/Current/Resources", framework.join("Resources")).unwrap();
    symlink("Versions/Current/Helpers", framework.join("Helpers")).unwrap();
    fixture.write("Library/Caches/org.updater.service/blob", b"owned");
    let report = fixture.scan();
    assert!(report.inventory.readable, "{:?}", report.issues);
    assert_eq!(report.inventory.skipped_bundle_aliases, 3);
    assert!(report.inventory.bundle_ids.contains("org.vendor.framework"));
    assert!(report.inventory.bundle_ids.contains("org.updater.service"));
    assert!(report.candidates.is_empty());
}

#[test]
fn dangling_framework_alias_inside_the_bundle_does_not_make_inventory_incomplete() {
    let fixture = Fixture::new();
    fixture.app("Editor.app", "com.vendor.editor", false);
    let framework = fixture
        .apps
        .join("Editor.app/Contents/Frameworks/Library.framework");
    let resources = framework.join("Versions/B/Resources");
    fs::create_dir_all(&resources).unwrap();
    let mut dictionary = plist::Dictionary::new();
    dictionary.insert(
        "CFBundleIdentifier".into(),
        plist::Value::String("org.vendor.framework".into()),
    );
    plist::Value::Dictionary(dictionary)
        .to_file_xml(resources.join("Info.plist"))
        .unwrap();
    symlink("B", framework.join("Versions/Current")).unwrap();
    symlink("Versions/Current/Resources", framework.join("Resources")).unwrap();
    // Shipped by some apps: the alias names a folder the version no longer contains.
    symlink(
        "Versions/Current/XPCServices",
        framework.join("XPCServices"),
    )
    .unwrap();
    let report = fixture.scan();
    assert!(report.inventory.readable, "{:?}", report.issues);
    assert_eq!(report.inventory.skipped_bundle_aliases, 3);
    assert!(report.inventory.bundle_ids.contains("org.vendor.framework"));
}

#[test]
fn framework_aliases_cannot_escape_the_bundle_or_loop() {
    for target in ["../../../../outside", "/tmp/outside", "Resources"] {
        let fixture = Fixture::new();
        fixture.app("Editor.app", "com.vendor.editor", false);
        let framework = fixture
            .apps
            .join("Editor.app/Contents/Frameworks/Library.framework");
        fs::create_dir_all(&framework).unwrap();
        symlink(target, framework.join("Resources")).unwrap();
        let report = fixture.scan();
        assert!(!report.inventory.readable);
        assert_eq!(report.inventory.skipped_bundle_aliases, 0);
        assert!(
            report
                .issues
                .iter()
                .any(|issue| issue.kind == IssueKind::SymbolicLink)
        );
    }
}

#[test]
fn installed_identifiers_accept_real_world_underscores_and_short_ids() {
    let fixture = Fixture::new();
    fixture.app("Capture.app", "com.apple.Image_Capture", false);
    fixture.app("Tool.app", "vendor.Tool", false);
    let report = fixture.scan();
    assert!(report.inventory.readable);
    assert!(
        report
            .inventory
            .bundle_ids
            .contains("com.apple.image_capture")
    );
    assert_eq!(
        report.inventory.ownership("vendor.Tool.helper"),
        Ownership::Present
    );
}

#[test]
fn recognized_rules_preserve_neighboring_user_data_and_explain_consequences() {
    let fixture = Fixture::new();
    fixture.app("Code.app", "com.microsoft.VSCode", false);
    let cache = fixture.write("Library/Application Support/Code/Cache/blob", b"cache");
    let work = fixture.write(
        "Library/Application Support/Code/User/workspaceStorage/work",
        b"unsaved work",
    );
    let backup = fixture.write(
        "Library/Application Support/MobileSync/Backup/precious",
        b"only copy",
    );
    let report = fixture.scan();
    assert_eq!(report.candidates.len(), 1);
    let candidate = &report.candidates[0];
    assert_eq!(candidate.rule_id, "vscode.web-cache");
    assert_eq!(candidate.ownership, Ownership::Present);
    assert!(candidate.measurement.complete);
    assert_eq!(candidate.measurement.logical_bytes, 5);
    assert!(candidate.review_required && candidate.activity_check_required);
    assert!(!candidate.selected_by_default);
    assert!(!candidate.consequences.is_empty());
    assert!(report.read_only);
    assert_eq!(fs::read(cache).unwrap(), b"cache");
    assert_eq!(fs::read(work).unwrap(), b"unsaved work");
    assert_eq!(fs::read(backup).unwrap(), b"only copy");
}

#[test]
fn browser_profiles_are_specific_and_do_not_include_cookies_or_sessions() {
    let fixture = Fixture::new();
    for name in ["Default", "Profile 12", "Profile unexpected"] {
        fixture.write(
            &format!("Library/Caches/Google/Chrome/{name}/Cache/Cache_Data/blob"),
            b"web",
        );
        fixture.write(
            &format!("Library/Caches/Google/Chrome/{name}/Cookies"),
            b"session",
        );
    }
    let report = fixture.scan();
    assert_eq!(report.candidates.len(), 2);
    assert!(
        report
            .candidates
            .iter()
            .all(|c| c.measurement.logical_bytes == 3 && c.path.ends_with("Cache/Cache_Data"))
    );
}

#[test]
fn leftover_is_a_review_hypothesis_not_a_proven_uninstall() {
    let fixture = Fixture::new();
    fixture.write(
        "Library/Application Support/com.vendor.removed/document",
        b"important",
    );
    let report = fixture.scan();
    assert_eq!(report.candidates.len(), 1);
    let candidate = &report.candidates[0];
    assert_eq!(candidate.kind, CandidateKind::PossibleAppLeftover);
    assert_eq!(candidate.ownership, Ownership::NotObservedInScannedRoots);
    assert!(!candidate.selected_by_default);
    assert!(!report.inventory.covers_all_install_locations);
    assert!(!report.inventory.covers_shared_groups);
}

#[test]
fn inventory_reads_binary_plists_and_protects_embedded_helpers_with_unrelated_ids() {
    let fixture = Fixture::new();
    fixture.app("Vendor/Editor.app", "com.vendor.editor", true);
    fixture.app(
        "Vendor/Editor.app/Contents/XPCServices/Updater.xpc",
        "org.updater.service",
        true,
    );
    fixture.write("Library/Caches/org.updater.service/data", b"keep");
    fixture.write("Library/Containers/com.vendor.editor.helper/data", b"keep");
    let report = fixture.scan();
    assert!(report.inventory.readable);
    assert!(report.inventory.bundle_ids.contains("org.updater.service"));
    assert!(report.candidates.is_empty());
}

#[test]
fn identifier_matching_respects_component_boundaries_and_case() {
    let fixture = Fixture::new();
    fixture.app("Editor.app", "com.vendor.Editor", false);
    let report = fixture.scan();
    assert_eq!(
        report.inventory.ownership("COM.VENDOR.EDITOR.helper"),
        Ownership::Present
    );
    assert_eq!(
        report.inventory.ownership("com.vendor.editorial"),
        Ownership::NotObservedInScannedRoots
    );
    assert_eq!(report.inventory.ownership("com.vendor"), Ownership::Present);
}

#[test]
fn shared_groups_apple_data_and_human_named_support_folders_are_not_guessed() {
    let fixture = Fixture::new();
    for path in [
        "Library/Group Containers/TEAM123456.com.vendor.shared/data",
        "Library/Containers/com.apple.mail/data",
        "Library/Application Support/Google/data",
        "Library/Caches/app.diskey.mac/data",
        "Library/Preferences/com.vendor.gone.plist",
    ] {
        fixture.write(path, b"keep");
    }
    assert!(fixture.scan().candidates.is_empty());
}

#[test]
fn malformed_application_metadata_suppresses_leftover_inference() {
    let fixture = Fixture::new();
    let plist = fixture.apps.join("Broken.app/Contents/Info.plist");
    fs::create_dir_all(plist.parent().unwrap()).unwrap();
    fs::write(plist, b"not a plist").unwrap();
    fixture.write("Library/Containers/com.vendor.gone/data", b"keep");
    let report = fixture.scan();
    assert!(!report.inventory.readable);
    assert!(report.candidates.is_empty());
    assert!(
        report
            .issues
            .iter()
            .any(|i| i.kind == IssueKind::InvalidMetadata)
    );
}

#[test]
fn missing_or_symlinked_app_roots_do_not_turn_everything_into_leftovers() {
    let fixture = Fixture::new();
    fixture.write("Library/Containers/com.vendor.gone/data", b"keep");
    let mut options = fixture.options();
    options.application_roots.push(fixture.apps.join("missing"));
    let report = DiskeyEngine::new()
        .unwrap()
        .scan(&options, Cancellation::default())
        .unwrap();
    assert!(!report.inventory.readable);
    assert!(report.candidates.is_empty());
    symlink("/does/not/exist", fixture.apps.join("Alias.app")).unwrap();
    let report = fixture.scan();
    assert!(!report.inventory.readable);
    assert!(report.candidates.is_empty());
}

#[test]
fn unreadable_vendor_directory_invalidates_inventory() {
    let fixture = Fixture::new();
    fixture.app("Vendor/Hidden.app", "com.vendor.hidden", false);
    let vendor = fixture.apps.join("Vendor");
    fs::set_permissions(&vendor, fs::Permissions::from_mode(0o000)).unwrap();
    fixture.write("Library/Caches/com.vendor.hidden/data", b"keep");
    let report = fixture.scan();
    fs::set_permissions(&vendor, fs::Permissions::from_mode(0o700)).unwrap();
    assert!(
        !report.inventory.readable,
        "Run this test as a non-root user"
    );
    assert!(report.candidates.is_empty());
}

#[test]
fn recent_descendant_prevents_old_parent_being_called_a_leftover() {
    let fixture = Fixture::new();
    let file = fixture.write("Library/Caches/com.vendor.gone/nested/data", b"active");
    set_modified(file.parent().unwrap().parent().unwrap(), 1_600_000_000);
    set_modified(&file, 1_999_999_999);
    assert!(fixture.scan().candidates.is_empty());
}

#[test]
fn future_timestamps_do_not_qualify_as_stale() {
    let fixture = Fixture::new();
    let file = fixture.write("Library/Caches/com.vendor.gone/data", b"active");
    set_modified(&file, 2_100_000_000);
    assert!(fixture.scan().candidates.is_empty());
}

#[test]
fn cache_ancestor_symlink_is_never_traversed() {
    let fixture = Fixture::new();
    let outside = tempfile::tempdir().unwrap();
    fs::create_dir_all(outside.path().join("_cacache")).unwrap();
    fs::write(outside.path().join("_cacache/secret"), b"private").unwrap();
    symlink(outside.path(), fixture.home.join(".npm")).unwrap();
    let report = fixture.scan();
    assert!(report.candidates.is_empty());
    assert!(!report.issues.is_empty());
    assert_eq!(
        fs::read(outside.path().join("_cacache/secret")).unwrap(),
        b"private"
    );
}

#[test]
fn child_symlink_is_reported_and_makes_measurement_incomplete() {
    let fixture = Fixture::new();
    fixture.write(".npm/_cacache/blob", b"cache");
    let outside = fixture.write("Documents/important", b"private document");
    symlink(outside, fixture.home.join(".npm/_cacache/link")).unwrap();
    let report = fixture.scan();
    assert_eq!(report.candidates.len(), 1);
    assert_eq!(report.candidates[0].measurement.logical_bytes, 5);
    assert!(!report.candidates[0].measurement.complete);
    assert!(
        report
            .issues
            .iter()
            .any(|i| i.kind == IssueKind::SymbolicLink)
    );
}

#[test]
fn hardlinks_are_counted_once_within_a_candidate() {
    let fixture = Fixture::new();
    let first = fixture.write(".npm/_cacache/a", &[42; 4096]);
    fs::hard_link(first, fixture.home.join(".npm/_cacache/b")).unwrap();
    let report = fixture.scan();
    let measured = &report.candidates[0].measurement;
    assert_eq!(measured.logical_bytes, 4096);
    assert_eq!(measured.unique_files, 1);
    assert_eq!(measured.hard_link_aliases, 1);
}

#[test]
fn sparse_file_reports_logical_and_allocated_sizes_separately() {
    let fixture = Fixture::new();
    let path = fixture.write(".npm/_cacache/sparse", b"");
    File::options()
        .write(true)
        .open(path)
        .unwrap()
        .set_len(16 * 1024 * 1024)
        .unwrap();
    let report = fixture.scan();
    let measurement = &report.candidates[0].measurement;
    assert_eq!(measurement.logical_bytes, 16 * 1024 * 1024);
    assert!(measurement.allocated_bytes < measurement.logical_bytes);
}

#[test]
fn exclusions_protect_descendants_and_do_not_match_similar_siblings() {
    let fixture = Fixture::new();
    fixture.write(".npm/_cacache/keep", b"cache");
    fixture.write("Library/Caches/pip/wheels/blob", b"wheel");
    let mut options = fixture.options();
    options.exclusions = vec![
        ".npm/_cacache/keep".into(),
        "Library/Caches/pip/wheel".into(),
    ];
    let report = DiskeyEngine::new()
        .unwrap()
        .scan(&options, Cancellation::default())
        .unwrap();
    assert_eq!(report.candidates.len(), 1);
    assert_eq!(report.candidates[0].rule_id, "pip.wheels");
}

#[test]
fn no_parent_and_child_candidates_can_both_appear() {
    let fixture = Fixture::new();
    fixture.write(
        "Library/Caches/org.swift.swiftpm/repositories/repo",
        b"repo",
    );
    let report = fixture.scan();
    assert_eq!(report.candidates.len(), 1);
    assert_eq!(report.candidates[0].rule_id, "swiftpm.repositories");
}

#[test]
fn cancellation_and_entry_limits_are_explicit() {
    let fixture = Fixture::new();
    fixture.write(".npm/_cacache/blob", b"cache");
    let cancellation = Cancellation::default();
    cancellation.cancel();
    let report = DiskeyEngine::new()
        .unwrap()
        .scan(&fixture.options(), cancellation)
        .unwrap();
    assert!(report.cancelled);
    assert!(report.candidates.is_empty());
    let mut options = fixture.options();
    options.limits.max_entries = 1;
    let report = DiskeyEngine::new()
        .unwrap()
        .scan(&options, Cancellation::default())
        .unwrap();
    assert!(report.budget_exhausted);
    assert!(report.visited_entries <= 1);
    assert!(report.candidates.iter().all(|c| !c.measurement.complete));
}

#[test]
fn depth_limit_stops_deep_trees_without_claiming_a_complete_size() {
    let fixture = Fixture::new();
    fixture.write(".npm/_cacache/a/b/c/d/data", b"cache");
    let mut options = fixture.options();
    options.limits.max_depth = 1;
    let report = DiskeyEngine::new()
        .unwrap()
        .scan(&options, Cancellation::default())
        .unwrap();
    assert!(report.budget_exhausted);
    assert!(!report.candidates[0].measurement.complete);
}

#[test]
fn bounded_issue_output_does_not_hide_incompleteness() {
    let fixture = Fixture::new();
    fixture.write(".npm/_cacache/blob", b"cache");
    for name in ["one", "two", "three"] {
        symlink("missing", fixture.home.join(".npm/_cacache").join(name)).unwrap();
    }
    let mut options = fixture.options();
    options.limits.max_issues = 1;
    let report = DiskeyEngine::new()
        .unwrap()
        .scan(&options, Cancellation::default())
        .unwrap();
    assert_eq!(report.issues.len(), 1);
    assert_eq!(report.omitted_issue_count, 2);
    assert!(!report.candidates[0].measurement.complete);
}

#[test]
fn rule_catalog_rejects_traversal_absolute_paths_duplicate_ids_and_unknown_fields() {
    let original = serde_json::to_value(Catalog::bundled().unwrap()).unwrap();
    for path in ["../Documents", "/etc", "Library/../../Documents", ""] {
        let mut json = original.clone();
        json["rules"][0]["selector"]["path"] = path.into();
        assert!(Catalog::parse(&json.to_string()).is_err());
    }
    let mut duplicate = original.clone();
    duplicate["rules"][1]["id"] = duplicate["rules"][0]["id"].clone();
    assert!(Catalog::parse(&duplicate.to_string()).is_err());
    let mut unknown = original;
    unknown["rules"][0]["shell_command"] = "rm -rf anything".into();
    assert!(Catalog::parse(&unknown.to_string()).is_err());
}

#[test]
fn invalid_exclusion_is_an_error_instead_of_ignored_protection() {
    let fixture = Fixture::new();
    let mut options = fixture.options();
    options.exclusions.push("../Documents".into());
    assert!(
        DiskeyEngine::new()
            .unwrap()
            .scan(&options, Cancellation::default())
            .is_err()
    );
}

#[test]
fn missing_inventory_and_disabled_leftovers_do_not_infer_ownership() {
    let fixture = Fixture::new();
    fixture.write("Library/Caches/com.vendor.gone/data", b"keep");
    let mut options = fixture.options();
    options.application_roots.clear();
    let report = DiskeyEngine::new()
        .unwrap()
        .scan(&options, Cancellation::default())
        .unwrap();
    assert!(report.candidates.is_empty());
    assert_eq!(
        report.inventory.ownership("com.vendor.gone"),
        Ownership::Unknown
    );
    let mut options = fixture.options();
    options.include_possible_leftovers = false;
    assert!(
        DiskeyEngine::new()
            .unwrap()
            .scan(&options, Cancellation::default())
            .unwrap()
            .candidates
            .is_empty()
    );
}

#[test]
fn json_report_preserves_spaced_unicode_paths_and_has_no_execution_authority() {
    let fixture = Fixture::new();
    fixture.write(".npm/_cacache/space 🐱 file", b"cache");
    let report = fixture.scan();
    let json = serde_json::to_string(&report).unwrap();
    let decoded: ScanReport = serde_json::from_str(&json).unwrap();
    assert_eq!(decoded.schema_version, 1);
    assert_eq!(decoded.engine, "DiskeyEngine");
    assert!(decoded.read_only);
    assert_eq!(decoded.candidates[0].path, report.candidates[0].path);
}

#[test]
fn cli_requires_explicit_scope_and_outputs_valid_json() {
    let fixture = Fixture::new();
    fixture.write(".npm/_cacache/blob", b"cache");
    let output = std::process::Command::new(env!("CARGO_BIN_EXE_diskey-engine"))
        .args(["scan", "--home"])
        .arg(&fixture.home)
        .arg("--apps")
        .arg(&fixture.apps)
        .output()
        .unwrap();
    assert!(output.status.success());
    let report: ScanReport = serde_json::from_slice(&output.stdout).unwrap();
    assert!(report.read_only);
    assert_eq!(report.candidates.len(), 1);
    let output = std::process::Command::new(env!("CARGO_BIN_EXE_diskey-engine"))
        .arg("scan")
        .output()
        .unwrap();
    assert!(!output.status.success());
}

#[test]
fn app_caches_are_offered_only_for_installed_apps_and_known_tools() {
    let fixture = Fixture::new();
    fixture.app("Editor.app", "com.vendor.editor", false);
    let big = vec![1u8; 2 * 1024 * 1024];
    fixture.write("Library/Caches/com.vendor.editor/blob", &big);
    fixture.write("Library/Caches/editor-updater/pending/update.zip", &big);
    fixture.write("Library/Caches/electron/download.zip", &big);
    fixture.write("Library/Caches/node-gyp/headers", b"too small to list");
    fixture.write("Library/Caches/com.vendor.gone/blob", &big);
    fixture.write("Library/Caches/SomeSystemThing/blob", &big);
    fixture.write("Library/Caches/com.apple.Safari/blob", &big);
    fixture.write("Library/Caches/com.vendor.editor.accounts/blob", &big);
    fixture.write(
        "Library/Containers/com.vendor.editor/Data/Library/Caches/blob",
        &big,
    );
    fixture.write(
        "Library/Containers/com.vendor.gone/Data/Library/Caches/blob",
        &big,
    );

    let report = fixture.scan();
    let home = fixture.home.canonicalize().unwrap();
    let mut caches: Vec<_> = report
        .candidates
        .iter()
        .filter(|c| c.rule_id.starts_with("app-cache."))
        .map(|c| c.path.strip_prefix(&home).unwrap().to_str().unwrap())
        .collect();
    caches.sort();
    assert_eq!(
        caches,
        [
            "Library/Caches/com.vendor.editor",
            "Library/Caches/editor-updater",
            "Library/Caches/electron",
            "Library/Containers/com.vendor.editor/Data/Library/Caches",
        ]
    );
    let editor = report
        .candidates
        .iter()
        .find(|c| c.path.ends_with("Library/Caches/com.vendor.editor"))
        .unwrap();
    assert_eq!(editor.kind, CandidateKind::RecognizedCache);
    assert_eq!(editor.owner_bundle_id.as_deref(), Some("com.vendor.editor"));
    assert!(editor.explanation.starts_with("Editor cache"));
    assert!(editor.activity_process_names.contains(&"Editor".to_owned()));
}
