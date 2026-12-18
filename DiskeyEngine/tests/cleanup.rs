use std::fs;
use std::io;
use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use diskey_engine::*;

struct Native {
    running: bool,
    stale: bool,
}
impl NativeProvider for Native {
    fn collect(&self, _: &NativeRequest, _: &Cancellation) -> io::Result<NativeSnapshot> {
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
            processes_complete: true,
            process_names: if self.running {
                ["code helper (renderer)".into()].into_iter().collect()
            } else {
                Default::default()
            },
            ..Default::default()
        })
    }
}
const IDLE: Native = Native {
    running: false,
    stale: false,
};

struct Fixture {
    _temp: tempfile::TempDir,
    home: PathBuf,
    options: ScanOptions,
}
impl Fixture {
    fn new() -> Self {
        let temp = tempfile::tempdir().unwrap();
        let home = temp.path().join("home");
        let apps = temp.path().join("apps");
        fs::create_dir_all(home.join("Library/Application Support/Code/Cache/nested")).unwrap();
        fs::create_dir(&apps).unwrap();
        fs::write(
            home.join("Library/Application Support/Code/Cache/nested/blob"),
            b"cache",
        )
        .unwrap();
        fs::create_dir_all(home.join("Library/Application Support/Code/User")).unwrap();
        fs::write(
            home.join("Library/Application Support/Code/User/document"),
            b"precious",
        )
        .unwrap();
        Self {
            options: ScanOptions::new(home.clone(), vec![apps]),
            home,
            _temp: temp,
        }
    }
    fn cache(&self) -> PathBuf {
        self.home.join("Library/Application Support/Code/Cache")
    }
    fn plan(&self) -> CleanupPlan {
        let session = DiskeyEngine::new()
            .unwrap()
            .session(&self.options, &IDLE, Cancellation::default())
            .unwrap();
        session
            .prepare(&[0], &IDLE, Cancellation::default())
            .unwrap()
    }
}

#[test]
fn quarantine_is_reversible_and_preserves_neighboring_documents() {
    let f = Fixture::new();
    let receipt = f.plan().quarantine(&IDLE, Cancellation::default()).unwrap();
    assert_eq!(receipt.items[0].state, "quarantined");
    assert!(!f.cache().exists());
    assert_eq!(
        fs::read(f.home.join(&receipt.items[0].stored).join("nested/blob")).unwrap(),
        b"cache"
    );
    assert_eq!(
        fs::read(
            f.home
                .join("Library/Application Support/Code/User/document")
        )
        .unwrap(),
        b"precious"
    );
    let restored = DiskeyEngine::restore(&f.home, &receipt.items[0].id).unwrap();
    assert_eq!(restored.state, "restored");
    assert_eq!(fs::read(f.cache().join("nested/blob")).unwrap(), b"cache");
    assert_eq!(
        DiskeyEngine::recovery_items(&f.home).unwrap()[0].state,
        "restored"
    );
}

#[test]
fn same_size_nested_edit_after_review_prevents_move() {
    let f = Fixture::new();
    let plan = f.plan();
    fs::write(f.cache().join("nested/blob"), b"newer").unwrap();
    let receipt = plan.quarantine(&IDLE, Cancellation::default()).unwrap();
    assert_eq!(receipt.items[0].state, "skipped");
    assert!(receipt.items[0].detail.contains("Contents changed"));
    assert_eq!(fs::read(f.cache().join("nested/blob")).unwrap(), b"newer");
}

#[test]
fn activity_is_rechecked_at_execution() {
    let f = Fixture::new();
    let receipt = f
        .plan()
        .quarantine(
            &Native {
                running: true,
                stale: false,
            },
            Cancellation::default(),
        )
        .unwrap();
    assert_eq!(receipt.items[0].state, "skipped");
    assert!(f.cache().exists());
}

#[test]
fn restore_never_overwrites_a_recreated_cache() {
    let f = Fixture::new();
    let receipt = f.plan().quarantine(&IDLE, Cancellation::default()).unwrap();
    fs::create_dir(f.cache()).unwrap();
    fs::write(f.cache().join("new"), b"new cache").unwrap();
    assert!(DiskeyEngine::restore(&f.home, &receipt.items[0].id).is_err());
    assert_eq!(fs::read(f.cache().join("new")).unwrap(), b"new cache");
    assert!(f.home.join(&receipt.items[0].stored).exists());
}

#[test]
fn replaced_parent_and_symlink_are_rejected() {
    let f = Fixture::new();
    let plan = f.plan();
    let parent = f.cache().parent().unwrap().to_owned();
    let renamed = parent.with_file_name("OldCode");
    fs::rename(&parent, &renamed).unwrap();
    symlink(&renamed, &parent).unwrap();
    let receipt = plan.quarantine(&IDLE, Cancellation::default()).unwrap();
    assert_eq!(receipt.items[0].state, "skipped");
    assert!(renamed.join("Cache/nested/blob").exists());
}

#[test]
fn stale_evidence_and_duplicate_selections_cannot_create_plans() {
    let f = Fixture::new();
    let session = DiskeyEngine::new()
        .unwrap()
        .session(&f.options, &IDLE, Cancellation::default())
        .unwrap();
    assert!(
        session
            .prepare(&[0, 0], &IDLE, Cancellation::default())
            .is_err()
    );
    assert!(
        session
            .prepare(&[999], &IDLE, Cancellation::default())
            .is_err()
    );
    assert!(
        session
            .prepare(
                &[0],
                &Native {
                    running: false,
                    stale: true
                },
                Cancellation::default()
            )
            .is_err()
    );
}

#[test]
fn a_custom_catalog_is_never_a_cleanup_capability() {
    let f = Fixture::new();
    let engine = DiskeyEngine::with_catalog(Catalog::bundled().unwrap()).unwrap();
    let session = engine
        .session(&f.options, &IDLE, Cancellation::default())
        .unwrap();
    assert!(
        session
            .prepare(&[0], &IDLE, Cancellation::default())
            .is_err()
    );
}

#[test]
fn cancellation_preserves_every_source() {
    let f = Fixture::new();
    let plan = f.plan();
    let cancellation = Cancellation::default();
    cancellation.cancel();
    let receipt = plan.quarantine(&IDLE, cancellation).unwrap();
    assert!(receipt.items.is_empty() && receipt.interrupted);
    assert!(f.cache().exists());
}

#[test]
fn recovery_directory_cannot_be_a_symlink() {
    let f = Fixture::new();
    let plan = f.plan();
    let state = f.home.join("Library/Application Support/DiskeyEngine");
    fs::create_dir(&state).unwrap();
    symlink(
        f.home.join("Library/Application Support/Code"),
        state.join("Recovery"),
    )
    .unwrap();
    assert!(plan.quarantine(&IDLE, Cancellation::default()).is_err());
    assert!(f.cache().exists());
}

struct FakeTrash {
    lose_reply: bool,
}
impl TrashProvider for FakeTrash {
    fn trash(
        &self,
        home: &Path,
        path: &Path,
        _: &FileIdentity,
        _: &Cancellation,
    ) -> io::Result<PathBuf> {
        fs::create_dir_all(home.join(".Trash"))?;
        let destination = home.join(".Trash").join(path.file_name().unwrap());
        fs::rename(path, &destination)?;
        if self.lose_reply {
            Err(io::Error::other("simulated lost reply"))
        } else {
            Ok(destination)
        }
    }
}

#[test]
fn native_trash_receipt_can_be_restored() {
    let f = Fixture::new();
    let receipt = f.plan().quarantine(&IDLE, Cancellation::default()).unwrap();
    let id = &receipt.items[0].id;
    let trashed = DiskeyEngine::trash_recovery(
        &f.home,
        id,
        &FakeTrash { lose_reply: false },
        Cancellation::default(),
    )
    .unwrap();
    assert_eq!(trashed.state, "trashed");
    assert!(f.home.join(&trashed.stored).exists());
    DiskeyEngine::restore(&f.home, id).unwrap();
    assert!(f.cache().join("nested/blob").exists());
}

#[test]
fn changed_quarantine_contents_are_preserved_instead_of_sent_to_trash() {
    let f = Fixture::new();
    let receipt = f.plan().quarantine(&IDLE, Cancellation::default()).unwrap();
    let item = &receipt.items[0];
    fs::write(f.home.join(&item.stored).join("new-document"), b"new work").unwrap();
    assert!(
        DiskeyEngine::trash_recovery(
            &f.home,
            &item.id,
            &FakeTrash { lose_reply: false },
            Cancellation::default()
        )
        .is_err()
    );
    assert_eq!(
        DiskeyEngine::recovery_items(&f.home).unwrap()[0].state,
        "recovery_required"
    );
    DiskeyEngine::restore(&f.home, &item.id).unwrap();
    assert_eq!(
        fs::read(f.cache().join("new-document")).unwrap(),
        b"new work"
    );
}

#[test]
fn lost_native_reply_is_reconciled_by_identity_after_restart() {
    let f = Fixture::new();
    let receipt = f.plan().quarantine(&IDLE, Cancellation::default()).unwrap();
    let id = &receipt.items[0].id;
    assert!(
        DiskeyEngine::trash_recovery(
            &f.home,
            id,
            &FakeTrash { lose_reply: true },
            Cancellation::default()
        )
        .is_err()
    );
    assert_eq!(
        DiskeyEngine::recovery_items(&f.home).unwrap()[0].state,
        "trashed"
    );
    DiskeyEngine::restore(&f.home, id).unwrap();
    assert!(f.cache().exists());
}

#[test]
fn prepared_journal_recovers_move_before_completion_was_recorded() {
    let f = Fixture::new();
    let receipt = f.plan().quarantine(&IDLE, Cancellation::default()).unwrap();
    let mut record = receipt.items[0].clone();
    record.state = "prepared".into();
    let journal = f
        .home
        .join("Library/Application Support/DiskeyEngine/Recovery")
        .join(format!("{}.json", record.id));
    fs::write(journal, serde_json::to_vec(&record).unwrap()).unwrap();
    assert_eq!(
        DiskeyEngine::recovery_items(&f.home).unwrap()[0].state,
        "recovery_required"
    );
    DiskeyEngine::restore(&f.home, &record.id).unwrap();
    assert!(f.cache().exists());
}

#[test]
fn tampered_recovery_paths_cannot_escape_home() {
    let f = Fixture::new();
    let receipt = f.plan().quarantine(&IDLE, Cancellation::default()).unwrap();
    let mut record = receipt.items[0].clone();
    record.original = PathBuf::from("../outside");
    let journal = f
        .home
        .join("Library/Application Support/DiskeyEngine/Recovery")
        .join(format!("{}.json", record.id));
    fs::write(journal, serde_json::to_vec(&record).unwrap()).unwrap();
    assert!(DiskeyEngine::restore(&f.home, &record.id).is_err());
}
