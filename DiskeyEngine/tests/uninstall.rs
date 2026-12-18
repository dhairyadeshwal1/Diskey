use diskey_engine::*;
use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};
use std::{fs, io};

#[derive(Default)]
struct Native {
    running: bool,
    incomplete: bool,
    stale: bool,
    groups: Vec<String>,
    other: Option<PathBuf>,
}
impl NativeProvider for Native {
    fn collect(&self, request: &NativeRequest, _: &Cancellation) -> io::Result<NativeSnapshot> {
        let mut claims: Vec<_> = request
            .paths
            .iter()
            .filter(|p| p.file_name().is_some_and(|n| n == "Example.app"))
            .map(|p| NativeClaim {
                path: p.clone(),
                bundle_id: Some("org.diskey.fixture".into()),
                team_id: None,
                groups: self.groups.clone(),
                source: "installed_code".into(),
                volume_id: None,
            })
            .collect();
        if let Some(path) = &self.other {
            claims.push(NativeClaim {
                path: path.clone(),
                bundle_id: Some("org.diskey.fixture".into()),
                team_id: None,
                groups: vec![],
                source: "registered_application".into(),
                volume_id: None,
            });
        }
        Ok(NativeSnapshot {
            schema_version: 1,
            observed_at: if self.stale {
                0
            } else {
                SystemTime::now()
                    .duration_since(UNIX_EPOCH)
                    .unwrap()
                    .as_secs() as i64
            },
            processes_complete: !self.incomplete,
            signatures_complete: true,
            claims,
            registration_checked: request.identifiers.iter().cloned().collect(),
            running_bundle_ids: if self.running {
                ["org.diskey.fixture".into()].into()
            } else {
                Default::default()
            },
            ..Default::default()
        })
    }
}
struct Fixture {
    _temp: tempfile::TempDir,
    options: ScanOptions,
    app: PathBuf,
}
impl Fixture {
    fn new() -> Self {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let home = base.join("home");
        let apps = base.join("apps");
        fs::create_dir_all(&home).unwrap();
        fs::create_dir_all(&apps).unwrap();
        let app = apps.join("Example.app");
        make_app(&app, "org.diskey.fixture");
        let f = Self {
            options: ScanOptions::new(home, vec![apps]),
            app,
            _temp: temp,
        };
        f.file("Library/Caches/org.diskey.fixture/blob", "cache");
        f.file("Library/Preferences/org.diskey.fixture.plist", "settings");
        f.file(
            "Library/Application Support/org.diskey.fixture/document",
            "precious data",
        );
        f.file("Library/Application Support/Example/work", "unverified");
        f.file(
            "Library/Caches/org.diskey.fixture-neighbor/blob",
            "unrelated",
        );
        f
    }
    fn file(&self, relative: &str, text: &str) {
        let path = self.options.home.join(relative);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, text).unwrap();
    }
    fn session(&self, native: &Native) -> UninstallSession {
        let mut s = UninstallSession::new(&self.options, Cancellation::default()).unwrap();
        s.inspect(&self.app, native, Cancellation::default())
            .unwrap();
        s
    }
    fn plan(&self) -> UninstallPlan {
        let native = Native::default();
        let s = self.session(&native);
        let indices = s
            .report
            .as_ref()
            .unwrap()
            .candidates
            .iter()
            .enumerate()
            .filter(|(_, c)| c.recommended)
            .map(|(i, _)| i)
            .collect::<Vec<_>>();
        s.prepare(&indices, &native, Cancellation::default())
            .unwrap()
    }
}
fn make_app(path: &Path, id: &str) {
    fs::create_dir_all(path.join("Contents/MacOS")).unwrap();
    fs::write(path.join("Contents/Info.plist"), format!(r#"<?xml version="1.0"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>{id}</string><key>CFBundleName</key><string>Example</string></dict></plist>"#)).unwrap();
    fs::write(path.join("Contents/MacOS/example"), b"fixture executable").unwrap();
}
#[test]
fn exact_ownership_and_data_defaults() {
    let f = Fixture::new();
    let s = f.session(&Native::default());
    let r = s.report.unwrap();
    assert_eq!(r.candidates.len(), 5);
    assert!(r.candidates[0].recommended);
    let cache = r.candidates.iter().find(|c| c.category == "cache").unwrap();
    assert!(cache.recommended);
    let settings = r
        .candidates
        .iter()
        .find(|c| c.category == "settings")
        .unwrap();
    assert!(settings.eligible && !settings.recommended);
    let data = r
        .candidates
        .iter()
        .find(|c| c.path.ends_with("org.diskey.fixture") && c.category == "app_data")
        .unwrap();
    assert!(data.eligible && !data.recommended);
    let unverified = r
        .candidates
        .iter()
        .find(|c| c.path.ends_with("Example"))
        .unwrap();
    assert!(!unverified.eligible);
    assert!(
        !r.candidates
            .iter()
            .any(|c| c.path.to_string_lossy().contains("neighbor"))
    );
}
#[test]
fn uninstall_and_restore_app_cache_and_regular_preferences() {
    let f = Fixture::new();
    let native = Native::default();
    let s = f.session(&native);
    let indices = s
        .report
        .as_ref()
        .unwrap()
        .candidates
        .iter()
        .enumerate()
        .filter(|(_, c)| c.eligible && c.category != "app_data")
        .map(|(i, _)| i)
        .collect::<Vec<_>>();
    let receipt = s
        .prepare(&indices, &native, Cancellation::default())
        .unwrap()
        .execute(&native, Cancellation::default())
        .unwrap();
    assert!(!receipt.interrupted, "{receipt:?}");
    assert_eq!(receipt.records.len(), 3);
    assert!(
        receipt
            .preserved
            .iter()
            .any(|c| c.path.ends_with("Example"))
    );
    assert!(!f.app.exists());
    assert!(
        !f.options
            .home
            .join("Library/Preferences/org.diskey.fixture.plist")
            .exists()
    );
    assert_eq!(
        fs::read_to_string(
            f.options
                .home
                .join("Library/Application Support/org.diskey.fixture/document")
        )
        .unwrap(),
        "precious data"
    );
    for record in receipt.records.iter().rev() {
        assert_eq!(
            UninstallSession::restore(&f.options, &record.id)
                .unwrap()
                .state,
            "restored"
        );
    }
    assert!(f.app.exists());
    assert_eq!(
        fs::read_to_string(
            f.options
                .home
                .join("Library/Preferences/org.diskey.fixture.plist")
        )
        .unwrap(),
        "settings"
    );
}
#[test]
fn duplicate_installation_preserves_data() {
    let f = Fixture::new();
    make_app(
        &f.options.application_roots[0].join("Second.app"),
        "org.diskey.fixture",
    );
    let report = f.session(&Native::default()).report.unwrap();
    assert!(report.candidates[0].eligible);
    assert!(report.candidates.iter().skip(1).all(|c| !c.eligible));
}
#[test]
fn registered_copy_outside_inventory_preserves_data() {
    let f = Fixture::new();
    let report = f
        .session(&Native {
            other: Some(PathBuf::from("/Volumes/Other/Example.app")),
            ..Default::default()
        })
        .report
        .unwrap();
    assert!(report.candidates.iter().skip(1).all(|c| !c.eligible));
}
#[test]
fn group_containers_are_never_default_removal_targets() {
    let f = Fixture::new();
    f.file("Library/Group Containers/TEAM.shared/database", "shared");
    let report = f
        .session(&Native {
            groups: vec!["TEAM.shared".into()],
            ..Default::default()
        })
        .report
        .unwrap();
    assert!(
        report
            .candidates
            .iter()
            .any(|c| c.category == "shared_data" && !c.eligible)
    );
}
#[test]
fn running_unknown_and_stale_activity_block_removal() {
    let f = Fixture::new();
    for n in [
        Native {
            running: true,
            ..Default::default()
        },
        Native {
            incomplete: true,
            ..Default::default()
        },
        Native {
            stale: true,
            ..Default::default()
        },
    ] {
        let s = f.session(&n);
        assert!(
            s.report
                .as_ref()
                .unwrap()
                .candidates
                .iter()
                .all(|c| !c.eligible)
        );
        assert!(s.prepare(&[0], &n, Cancellation::default()).is_err());
    }
    assert!(
        f.plan()
            .execute(
                &Native {
                    running: true,
                    ..Default::default()
                },
                Cancellation::default()
            )
            .is_err()
    );
    assert!(f.app.exists());
}
#[test]
fn changed_files_and_new_owners_invalidate_plan() {
    let f = Fixture::new();
    let plan = f.plan();
    f.file("Library/Caches/org.diskey.fixture/blob", "changed content");
    assert!(
        plan.execute(&Native::default(), Cancellation::default())
            .is_err()
    );
    assert!(f.app.exists());
    let plan = f.plan();
    make_app(
        &f.options.application_roots[0].join("Second.app"),
        "org.diskey.fixture",
    );
    assert!(
        plan.execute(&Native::default(), Cancellation::default())
            .is_err()
    );
    assert!(f.app.exists());
}
#[test]
fn app_internal_symlinks_are_preserved_without_touching_targets() {
    let f = Fixture::new();
    f.file("Documents/precious", "untouched");
    let target = f.options.home.join("Documents/precious");
    symlink(&target, f.app.join("Contents/external-link")).unwrap();
    let receipt = f
        .plan()
        .execute(&Native::default(), Cancellation::default())
        .unwrap();
    assert!(!receipt.interrupted);
    assert_eq!(fs::read_to_string(&target).unwrap(), "untouched");
    UninstallSession::restore(&f.options, &receipt.records[0].id).unwrap();
    assert_eq!(
        fs::read_link(f.app.join("Contents/external-link")).unwrap(),
        target
    );
}
#[test]
fn symlink_candidate_is_protected() {
    let f = Fixture::new();
    fs::remove_file(
        f.options
            .home
            .join("Library/Preferences/org.diskey.fixture.plist"),
    )
    .unwrap();
    symlink(
        f.options
            .home
            .join("Library/Application Support/org.diskey.fixture/document"),
        f.options
            .home
            .join("Library/Preferences/org.diskey.fixture.plist"),
    )
    .unwrap();
    assert!(
        !f.session(&Native::default())
            .report
            .unwrap()
            .candidates
            .iter()
            .find(|c| c.category == "settings")
            .unwrap()
            .eligible
    );
}
#[test]
fn restore_does_not_overwrite_a_new_installation() {
    let f = Fixture::new();
    let receipt = f
        .plan()
        .execute(&Native::default(), Cancellation::default())
        .unwrap();
    make_app(&f.app, "org.diskey.new");
    assert!(UninstallSession::restore(&f.options, &receipt.records[0].id).is_err());
    assert!(
        fs::read_to_string(f.app.join("Contents/Info.plist"))
            .unwrap()
            .contains("org.diskey.new")
    );
    assert_eq!(
        UninstallSession::recovery(&f.options)
            .unwrap()
            .iter()
            .find(|r| r.id == receipt.records[0].id)
            .unwrap()
            .state,
        "removed"
    );
}
#[test]
fn protected_apps_and_managed_components_cannot_be_removed() {
    let f = Fixture::new();
    fs::create_dir_all(f.app.join("Contents/Library/SystemExtensions")).unwrap();
    let report = f.session(&Native::default()).report.unwrap();
    assert!(report.route.is_some());
    assert!(report.candidates.iter().all(|c| !c.eligible));
    let f = Fixture::new();
    make_app(&f.app, "com.apple.fixture");
    let report = f.session(&Native::default()).report.unwrap();
    assert!(report.app.protected);
    assert!(!report.candidates[0].eligible);
}
#[test]
fn no_data_only_or_duplicate_selection_plan() {
    let f = Fixture::new();
    let s = f.session(&Native::default());
    assert!(
        s.prepare(&[1], &Native::default(), Cancellation::default())
            .is_err()
    );
    assert!(
        s.prepare(&[0, 0], &Native::default(), Cancellation::default())
            .is_err()
    );
}
#[test]
fn parent_replacement_blocks_restore_and_journal_tampering_is_rejected() {
    let f = Fixture::new();
    let receipt = f
        .plan()
        .execute(&Native::default(), Cancellation::default())
        .unwrap();
    let cache = receipt
        .records
        .iter()
        .find(|r| !r.original.ends_with("Example.app"))
        .unwrap();
    fs::rename(
        f.options.home.join("Library/Caches"),
        f.options.home.join("Library/OldCaches"),
    )
    .unwrap();
    fs::create_dir(f.options.home.join("Library/Caches")).unwrap();
    assert!(UninstallSession::restore(&f.options, &cache.id).is_err());
    let journal = f
        .options
        .home
        .join("Library/Application Support/DiskeyEngine/UninstallRecovery")
        .join(format!("{}.json", cache.id));
    let mut value: serde_json::Value =
        serde_json::from_slice(&fs::read(&journal).unwrap()).unwrap();
    value["original"] = serde_json::json!("/etc/passwd");
    fs::write(journal, serde_json::to_vec(&value).unwrap()).unwrap();
    assert!(UninstallSession::recovery(&f.options).is_err());
}
#[test]
fn interrupted_journal_reconciles_a_completed_move() {
    let f = Fixture::new();
    let receipt = f
        .plan()
        .execute(&Native::default(), Cancellation::default())
        .unwrap();
    let item = &receipt.records[0];
    let journal = f
        .options
        .home
        .join("Library/Application Support/DiskeyEngine/UninstallRecovery")
        .join(format!("{}.json", item.id));
    let mut value: serde_json::Value =
        serde_json::from_slice(&fs::read(&journal).unwrap()).unwrap();
    value["state"] = serde_json::json!("prepared");
    fs::write(journal, serde_json::to_vec(&value).unwrap()).unwrap();
    assert_eq!(
        UninstallSession::recovery(&f.options)
            .unwrap()
            .iter()
            .find(|r| r.id == item.id)
            .unwrap()
            .state,
        "removed"
    );
}

struct FixtureTrash {
    lose_reply: bool,
}
impl TrashProvider for FixtureTrash {
    fn trash(
        &self,
        home: &Path,
        path: &Path,
        _: &FileIdentity,
        _: &Cancellation,
    ) -> io::Result<PathBuf> {
        let trash = home.join(".Trash");
        fs::create_dir_all(&trash)?;
        let destination = trash.join(path.file_name().unwrap());
        fs::rename(path, &destination)?;
        if self.lose_reply {
            Err(io::Error::other("Simulated lost reply"))
        } else {
            Ok(destination)
        }
    }
}
#[test]
fn recovery_can_trash_and_restore_regular_files_and_app_bundles() {
    let f = Fixture::new();
    let native = Native::default();
    let s = f.session(&native);
    let indices = s
        .report
        .as_ref()
        .unwrap()
        .candidates
        .iter()
        .enumerate()
        .filter(|(_, c)| c.eligible)
        .map(|(i, _)| i)
        .collect::<Vec<_>>();
    let receipt = s
        .prepare(&indices, &native, Cancellation::default())
        .unwrap()
        .execute(&native, Cancellation::default())
        .unwrap();
    assert!(!receipt.interrupted);
    for item in &receipt.records {
        assert_eq!(
            UninstallSession::trash(
                &f.options,
                &item.id,
                &FixtureTrash { lose_reply: false },
                Cancellation::default()
            )
            .unwrap()
            .state,
            "trashed"
        );
        assert_eq!(
            UninstallSession::restore(&f.options, &item.id)
                .unwrap()
                .state,
            "restored"
        );
    }
    assert!(f.app.exists());
    assert!(
        f.options
            .home
            .join("Library/Preferences/org.diskey.fixture.plist")
            .exists()
    );
}
#[test]
fn lost_trash_reply_is_reconciled_and_changed_recovery_is_protected() {
    let f = Fixture::new();
    let receipt = f
        .plan()
        .execute(&Native::default(), Cancellation::default())
        .unwrap();
    let app = &receipt.records[0];
    assert!(
        UninstallSession::trash(
            &f.options,
            &app.id,
            &FixtureTrash { lose_reply: true },
            Cancellation::default()
        )
        .is_err()
    );
    assert_eq!(
        UninstallSession::recovery(&f.options)
            .unwrap()
            .iter()
            .find(|r| r.id == app.id)
            .unwrap()
            .state,
        "trashed"
    );
    UninstallSession::restore(&f.options, &app.id).unwrap();
    let cache = &receipt.records[1];
    fs::write(
        f.options.home.join(&cache.stored).join("blob"),
        b"changed data",
    )
    .unwrap();
    assert!(
        UninstallSession::trash(
            &f.options,
            &cache.id,
            &FixtureTrash { lose_reply: false },
            Cancellation::default()
        )
        .is_err()
    );
    assert!(UninstallSession::restore(&f.options, &cache.id).is_err());
    assert!(f.options.home.join(&cache.stored).exists());
}
struct StartDuringExecution(std::sync::atomic::AtomicUsize);
impl NativeProvider for StartDuringExecution {
    fn collect(
        &self,
        request: &NativeRequest,
        cancellation: &Cancellation,
    ) -> io::Result<NativeSnapshot> {
        let calls = self.0.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        Native {
            running: calls > 0,
            ..Default::default()
        }
        .collect(request, cancellation)
    }
}
#[test]
fn activity_starting_after_preflight_keeps_app_and_all_data() {
    let f = Fixture::new();
    let receipt = f
        .plan()
        .execute(
            &StartDuringExecution(std::sync::atomic::AtomicUsize::new(0)),
            Cancellation::default(),
        )
        .unwrap();
    assert!(receipt.interrupted);
    assert!(receipt.records.iter().all(|r| r.state == "kept"));
    assert!(f.app.exists());
    assert!(
        f.options
            .home
            .join("Library/Caches/org.diskey.fixture/blob")
            .exists()
    );
}
#[test]
fn embedded_helper_identifiers_still_match_after_app_is_staged() {
    let f = Fixture::new();
    make_app(
        &f.app.join("Contents/Library/LoginItems/Helper.app"),
        "org.diskey.embedded-helper",
    );
    f.file(
        "Library/Caches/org.diskey.embedded-helper/blob",
        "helper cache",
    );
    let receipt = f
        .plan()
        .execute(&Native::default(), Cancellation::default())
        .unwrap();
    assert!(!receipt.interrupted, "{receipt:?}");
    assert_eq!(receipt.records.len(), 3);
}
#[test]
fn uuid_container_metadata_and_byhost_preferences_match_exact_identifiers() {
    let f = Fixture::new();
    f.file("Library/Containers/UUID/.com.apple.containermanagerd.metadata.plist",r#"<plist version="1.0"><dict><key>MCMMetadataIdentifier</key><string>org.diskey.fixture</string></dict></plist>"#);
    f.file(
        "Library/Preferences/ByHost/org.diskey.fixture.12345678-1234-1234-1234-123456789abc.plist",
        "host settings",
    );
    f.file(
        "Library/Preferences/org.diskey.fixture.other.plist",
        "neighbor",
    );
    let report = f.session(&Native::default()).report.unwrap();
    assert!(
        report
            .candidates
            .iter()
            .any(|c| c.path.ends_with("UUID") && c.eligible && !c.recommended)
    );
    assert!(
        report
            .candidates
            .iter()
            .any(|c| c.path.to_string_lossy().contains("ByHost") && c.eligible)
    );
    assert!(
        !report
            .candidates
            .iter()
            .any(|c| c.path.ends_with("org.diskey.fixture.other.plist"))
    );
}
#[test]
fn user_launch_agent_points_to_vendor_uninstall_instead_of_stranding_service() {
    let f = Fixture::new();
    f.file("Library/LaunchAgents/org.diskey.fixture.plist",r#"<plist version="1.0"><dict><key>Label</key><string>org.diskey.fixture</string><key>Program</key><string>/fixture/outside/helper</string></dict></plist>"#);
    let report = f.session(&Native::default()).report.unwrap();
    assert!(report.route.is_some());
    assert!(report.candidates.iter().all(|c| !c.eligible));
}

struct NativeMetadata {
    id: Option<String>,
}
impl NativeProvider for NativeMetadata {
    fn collect(
        &self,
        request: &NativeRequest,
        cancellation: &Cancellation,
    ) -> io::Result<NativeSnapshot> {
        let mut result = Native::default().collect(request, cancellation)?;
        for path in &request.paths {
            if path.extension().is_some_and(|e| e == "framework") {
                result.claims.push(NativeClaim {
                    path: path.clone(),
                    bundle_id: self.id.clone(),
                    team_id: None,
                    groups: vec![],
                    source: "installed_code".into(),
                    volume_id: None,
                });
            }
        }
        Ok(result)
    }
}
#[test]
fn native_metadata_resolves_nonstandard_framework_ids_but_unknown_or_conflicting_owners_keep_data()
{
    let f = Fixture::new();
    let framework = f.options.application_roots[0].join("Vendor.framework");
    fs::create_dir_all(framework.join("Resources")).unwrap();
    fs::write(framework.join("Resources/Info.plist"),r#"<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>-</string></dict></plist>"#).unwrap();
    for (id, eligible) in [
        (Some("-".into()), true),
        (None, false),
        (Some("org.diskey.fixture".into()), false),
    ] {
        let native = NativeMetadata { id };
        let mut session = UninstallSession::new(&f.options, Cancellation::default()).unwrap();
        let report = session
            .inspect(&f.app, &native, Cancellation::default())
            .unwrap();
        assert_eq!(
            report
                .candidates
                .iter()
                .find(|c| c.category == "cache")
                .unwrap()
                .eligible,
            eligible
        );
    }
}
#[test]
fn cancelled_execution_preserves_all_files() {
    let f = Fixture::new();
    let plan = f.plan();
    let cancellation = Cancellation::default();
    cancellation.cancel();
    assert!(plan.execute(&Native::default(), cancellation).is_err());
    assert!(f.app.exists());
    assert!(
        f.options
            .home
            .join("Library/Caches/org.diskey.fixture/blob")
            .exists()
    );
}

#[test]
fn developer_folders_crash_reports_and_update_downloads_belong_to_the_app() {
    let f = Fixture::new();
    f.file("Library/Application Support/Diskey/Example/work", "data");
    f.file("Library/Application Support/Diskey/Other/work", "sibling");
    f.file("Library/Caches/Diskey/Fixture/blob", "cache");
    f.file("Library/Caches/example-updater/pending/update.zip", "zip");
    f.file(
        "Library/Logs/DiagnosticReports/Example-2026-01-01-120000.ips",
        "crash",
    );
    f.file(
        "Library/Logs/DiagnosticReports/Example Helper-2026-01-01-120000.ips",
        "other process",
    );
    let report = f.session(&Native::default()).report.unwrap();
    let find = |suffix: &str| report.candidates.iter().find(|c| c.path.ends_with(suffix));
    let data = find("Application Support/Diskey/Example").unwrap();
    assert!(data.eligible && !data.recommended);
    assert!(find("Caches/Diskey/Fixture").unwrap().recommended);
    assert!(find("Caches/example-updater").unwrap().recommended);
    assert!(find("Example-2026-01-01-120000.ips").unwrap().recommended);
    assert!(find("Diskey/Other").is_none());
    assert!(find("Example Helper-2026-01-01-120000.ips").is_none());
    assert!(find("Application Support/Diskey").is_none());
}
