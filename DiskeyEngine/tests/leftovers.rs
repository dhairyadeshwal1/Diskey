use diskey_engine::*;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use std::{fs, io};

#[derive(Default)]
struct Native {
    running: Vec<String>,
    registered: Vec<String>,
    incomplete: bool,
}
impl NativeProvider for Native {
    fn collect(&self, request: &NativeRequest, _: &Cancellation) -> io::Result<NativeSnapshot> {
        Ok(NativeSnapshot {
            schema_version: 1,
            observed_at: SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_secs() as i64,
            processes_complete: !self.incomplete,
            signatures_complete: true,
            claims: self
                .registered
                .iter()
                .map(|id| NativeClaim {
                    path: PathBuf::from("/Volumes/Other/Elsewhere.app"),
                    bundle_id: Some(id.clone()),
                    team_id: None,
                    groups: vec![],
                    source: "registered_application".into(),
                    volume_id: None,
                })
                .collect(),
            registration_checked: request.identifiers.iter().cloned().collect(),
            running_bundle_ids: self.running.iter().cloned().collect(),
            ..Default::default()
        })
    }
}

struct Fixture {
    _temp: tempfile::TempDir,
    options: ScanOptions,
}
impl Fixture {
    fn new() -> Self {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let home = base.join("home");
        let apps = base.join("apps");
        fs::create_dir_all(&home).unwrap();
        let contents = apps.join("Kept.app/Contents");
        fs::create_dir_all(contents.join("MacOS")).unwrap();
        fs::write(
            contents.join("Info.plist"),
            r#"<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>org.vendor.kept</string><key>CFBundleName</key><string>Kept</string><key>CFBundleExecutable</key><string>Kept</string></dict></plist>"#,
        )
        .unwrap();
        fs::write(contents.join("MacOS/Kept"), "binary").unwrap();
        let f = Self {
            options: ScanOptions::new(home, vec![apps]),
            _temp: temp,
        };
        f.file("Library/Caches/net.gone.player/blob", "cache");
        f.file("Library/Preferences/net.gone.player.plist", "settings");
        f.file(
            "Library/Preferences/ByHost/net.gone.player.01234567-89AB-CDEF-0123-456789ABCDEF.plist",
            "host settings",
        );
        f.file(
            "Library/Application Support/net.gone.player/library.db",
            "data",
        );
        f.file(
            "Library/Saved Application State/net.gone.player.savedState/windows.plist",
            "state",
        );
        f.file("Library/Caches/net.gone.player.helper/blob", "helper cache");
        f.file("Library/Caches/org.vendor.kept/blob", "in use");
        f.file("Library/Caches/org.vendor.kept.helper/blob", "in use");
        f.file("Library/Caches/org.vendor.retired/blob", "same developer");
        f.file("Library/Caches/com.apple.Safari/blob", "system");
        f.file(
            "Library/Caches/io.updater.kept.ShipIt/blob",
            "updater of an installed app",
        );
        f.file(
            "Library/Preferences/group.net.gone.player.plist",
            "shared group",
        );
        f.file(
            "Library/Preferences/systemgroup.com.apple.something.shared.plist",
            "system group",
        );
        f.file(
            "Library/Application Support/Plain Folder/file",
            "not an identifier",
        );
        f.age("Library");
        f
    }
    fn file(&self, relative: &str, text: &str) {
        let path = self.options.home.join(relative);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, text).unwrap();
    }
    fn age(&self, relative: &str) {
        fn visit(path: &Path, time: SystemTime) {
            if path.is_dir() {
                for entry in fs::read_dir(path).unwrap() {
                    visit(&entry.unwrap().path(), time);
                }
            }
            fs::File::open(path).unwrap().set_modified(time).unwrap();
        }
        visit(
            &self.options.home.join(relative),
            SystemTime::now() - Duration::from_secs(90 * 86_400),
        );
    }
    fn find(&self, native: &Native) -> (UninstallSession, LeftoverReport) {
        let mut session = UninstallSession::new(&self.options, Cancellation::default()).unwrap();
        let report = session
            .find_leftovers(native, Cancellation::default())
            .unwrap()
            .clone();
        (session, report)
    }
    fn path(&self, relative: &str) -> PathBuf {
        self.options.home.join(relative)
    }
}

fn group<'a>(report: &'a LeftoverReport, id: &str) -> Option<&'a LeftoverGroup> {
    report.groups.iter().find(|g| g.bundle_id == id)
}

fn eligible_paths(group: &LeftoverGroup) -> Vec<PathBuf> {
    group
        .candidates
        .iter()
        .filter(|c| c.eligible)
        .map(|c| c.path.clone())
        .collect()
}

#[test]
fn groups_files_of_a_missing_app_and_ignores_installed_and_system_ones() {
    let f = Fixture::new();
    let (_, report) = f.find(&Native::default());
    let gone = group(&report, "net.gone.player").expect("missing app is reported");
    assert_eq!(gone.name, "Player");
    assert!(!gone.seen_installed);
    assert_eq!(gone.candidates.len(), 6, "{:#?}", gone.candidates);
    assert!(gone.candidates.iter().all(|c| c.eligible && c.recommended));
    assert!(
        gone.candidates
            .iter()
            .any(|c| c.path == f.path("Library/Caches/net.gone.player.helper"))
    );
    assert!(group(&report, "org.vendor.kept").is_none());
    assert!(group(&report, "org.vendor.kept.helper").is_none());
    assert!(group(&report, "com.apple.safari").is_none());
    assert!(
        report
            .groups
            .iter()
            .all(|g| !g.bundle_id.contains("group."))
    );
    let updater = group(&report, "io.updater.kept.shipit").unwrap();
    assert!(updater.candidates.iter().all(|c| !c.eligible));
    assert!(
        updater.candidates[0]
            .kept_reason
            .as_deref()
            .unwrap()
            .contains("similar name")
    );
    assert_eq!(report.groups.len(), 3);
}

#[test]
fn keeps_files_that_may_belong_to_the_same_developer_unless_the_app_was_seen_removed() {
    let f = Fixture::new();
    let (_, report) = f.find(&Native::default());
    let retired = group(&report, "org.vendor.retired").unwrap();
    assert!(retired.candidates.iter().all(|c| !c.eligible));
    assert!(
        retired.candidates[0]
            .kept_reason
            .as_deref()
            .unwrap()
            .contains("same developer")
    );

    let ledger = serde_json::json!({"entries": [{
        "claim": {"path": "/Applications/Retired Thing.app", "bundle_id": "org.vendor.retired", "team_id": null, "groups": [], "source": "installed_code", "volume_id": "v"},
        "last_seen": 1, "absent_since": 2, "confirmed_missing": true
    }]});
    f.file(
        "Library/Application Support/DiskeyEngine/Ownership/ownership.data",
        &ledger.to_string(),
    );
    let (_, report) = f.find(&Native::default());
    let retired = group(&report, "org.vendor.retired").unwrap();
    assert!(retired.seen_installed);
    assert_eq!(retired.name, "Retired Thing");
    assert!(retired.candidates.iter().all(|c| c.eligible));
}

#[test]
fn running_registered_or_recently_changed_files_are_not_offered() {
    let f = Fixture::new();
    let running = Native {
        running: vec!["net.gone.player".into()],
        ..Default::default()
    };
    assert!(group(&f.find(&running).1, "net.gone.player").is_none());
    let registered = Native {
        registered: vec!["net.gone.player".into()],
        ..Default::default()
    };
    assert!(group(&f.find(&registered).1, "net.gone.player").is_none());
    let incomplete = Native {
        incomplete: true,
        ..Default::default()
    };
    let report = f.find(&incomplete).1;
    assert!(report.groups.is_empty());
    assert!(!report.issues.is_empty());

    f.file("Library/Caches/net.gone.player/fresh", "written just now");
    let report = f.find(&Native::default()).1;
    let gone = group(&report, "net.gone.player").unwrap();
    assert!(
        gone.candidates
            .iter()
            .all(|c| !c.eligible && !c.recommended)
    );
    assert!(
        gone.candidates[0]
            .kept_reason
            .as_deref()
            .unwrap()
            .contains("Changed recently")
    );
}

#[test]
fn removes_into_recovery_and_restores_every_item() {
    let f = Fixture::new();
    let native = Native::default();
    let (session, report) = f.find(&native);
    let paths = eligible_paths(group(&report, "net.gone.player").unwrap());
    let plan = session
        .prepare_leftovers(&paths, &native, Cancellation::default())
        .unwrap();
    assert_eq!(plan.candidates().len(), paths.len());
    let receipt = plan.execute(&native, Cancellation::default()).unwrap();
    assert!(!receipt.interrupted);
    assert_eq!(receipt.records.len(), paths.len());
    assert!(receipt.records.iter().all(|r| r.state == "removed"));
    assert!(receipt.records.iter().all(|r| r.app_name == "Player"));
    assert!(paths.iter().all(|p| !p.exists()));
    assert!(f.path("Library/Caches/org.vendor.kept/blob").exists());
    assert!(group(&f.find(&native).1, "net.gone.player").is_none());

    for record in UninstallSession::recovery(&f.options).unwrap() {
        let restored = UninstallSession::restore(&f.options, &record.id).unwrap();
        assert_eq!(restored.state, "restored");
    }
    assert!(paths.iter().all(|p| p.exists()));
    assert_eq!(
        fs::read_to_string(f.path("Library/Application Support/net.gone.player/library.db"))
            .unwrap(),
        "data"
    );
}

#[test]
fn rejects_unknown_ineligible_and_changed_selections() {
    let f = Fixture::new();
    let native = Native::default();
    let (session, report) = f.find(&native);
    let prepare = |paths: &[PathBuf]| {
        session
            .prepare_leftovers(paths, &native, Cancellation::default())
            .is_err()
    };
    assert!(prepare(&[]));
    assert!(prepare(&[f.path("Library/Caches/org.vendor.kept")]));
    assert!(prepare(&[f.path("Library/Caches/org.vendor.retired")]));
    assert!(prepare(&[f.path("Library")]));

    let cache = f.path("Library/Caches/net.gone.player");
    fs::rename(&cache, f.path("Library/Caches/moved-aside")).unwrap();
    fs::create_dir(&cache).unwrap();
    f.age("Library/Caches/net.gone.player");
    assert!(prepare(&[cache]));
    assert!(group(&report, "net.gone.player").is_some());
}

#[test]
fn nothing_moves_when_an_app_claims_the_files_after_review() {
    let f = Fixture::new();
    let native = Native::default();
    let (session, report) = f.find(&native);
    let paths = eligible_paths(group(&report, "net.gone.player").unwrap());
    let plan = session
        .prepare_leftovers(&paths, &native, Cancellation::default())
        .unwrap();
    let reinstalled = Native {
        registered: vec!["net.gone.player".into()],
        ..Default::default()
    };
    assert!(plan.execute(&reinstalled, Cancellation::default()).is_err());
    assert!(paths.iter().all(|p| p.exists()));

    let plan = session
        .prepare_leftovers(&paths, &native, Cancellation::default())
        .unwrap();
    f.file(
        "Library/Caches/net.gone.player/new-file",
        "changed after review",
    );
    assert!(plan.execute(&native, Cancellation::default()).is_err());
    assert!(paths.iter().all(|p| p.exists()));
}

#[test]
fn folders_named_after_a_removed_app_join_its_group_only_with_matching_identifier_files() {
    let f = Fixture::new();
    f.file("Library/Preferences/net.gone.soundboard.plist", "settings");
    f.file("Library/Application Support/Soundboard/presets.db", "data");
    f.file("Library/Application Support/Kept Extras/file", "installed");
    f.file("Library/Application Support/Kept/file", "installed");
    f.file(
        "Library/Preferences/net.gone.kept.plist",
        "same name as installed",
    );
    f.file("Library/Preferences/net.one.twin.plist", "first");
    f.file("Library/Preferences/org.two.twin.plist", "second");
    f.file("Library/Application Support/Twin/file", "ambiguous");
    f.age("Library");
    let (_, report) = f.find(&Native::default());
    let gone = group(&report, "net.gone.soundboard").unwrap();
    assert!(
        eligible_paths(gone).contains(&f.path("Library/Application Support/Soundboard")),
        "{:#?}",
        gone.candidates
    );
    let all: Vec<_> = report
        .groups
        .iter()
        .flat_map(|g| g.candidates.iter().map(|c| c.path.clone()))
        .collect();
    assert!(!all.contains(&f.path("Library/Application Support/Kept")));
    assert!(!all.contains(&f.path("Library/Application Support/Kept Extras")));
    assert!(!all.contains(&f.path("Library/Application Support/Twin")));
    assert!(!all.contains(&f.path("Library/Application Support/Plain Folder")));
}

#[test]
fn background_items_are_removable_only_when_their_program_is_gone() {
    let f = Fixture::new();
    let job = |program: &str| {
        format!(
            r#"<?xml version="1.0"?><plist version="1.0"><dict><key>Label</key><string>x</string><key>ProgramArguments</key><array><string>{program}</string></array></dict></plist>"#
        )
    };
    f.file(
        "Library/LaunchAgents/net.gone.player.agent.plist",
        &job("/Applications/Gone Player.app/Contents/MacOS/agent"),
    );
    f.file(
        "Library/LaunchAgents/net.gone.player.live.plist",
        &job("/bin/sh"),
    );
    f.file(
        "Library/LaunchAgents/net.gone.player.drive.plist",
        &job("/Volumes/External/agent"),
    );
    f.age("Library");
    let (_, report) = f.find(&Native::default());
    let gone = group(&report, "net.gone.player").unwrap();
    let eligible = eligible_paths(gone);
    assert!(eligible.contains(&f.path("Library/LaunchAgents/net.gone.player.agent.plist")));
    assert!(!eligible.contains(&f.path("Library/LaunchAgents/net.gone.player.live.plist")));
    assert!(!eligible.contains(&f.path("Library/LaunchAgents/net.gone.player.drive.plist")));
}
