use diskey_engine::*;
use std::fs;
use std::os::unix::fs::symlink;

#[test]
fn duplicates_are_content_verified_and_hardlinks_are_not_extra_copies() {
    let temp = tempfile::tempdir().unwrap();
    fs::write(temp.path().join("one"), b"identical").unwrap();
    fs::write(temp.path().join("two"), b"identical").unwrap();
    fs::write(temp.path().join("different"), b"different").unwrap();
    fs::hard_link(temp.path().join("one"), temp.path().join("alias")).unwrap();
    let mut options = ExplorerOptions::new(temp.path().to_owned());
    options.detect_duplicates = true;
    options.minimum_large_file_bytes = 1;
    let report = DiskeyEngine::new()
        .unwrap()
        .explore(&options, Cancellation::default())
        .unwrap();
    assert_eq!(report.duplicates.len(), 1);
    assert_eq!(report.duplicates[0].files.len(), 2);
    assert_eq!(report.hard_link_aliases, 1);
    assert_eq!(report.large_files.len(), 3);
    assert!(report.read_only && !report.incomplete);
    assert!(temp.path().join("one").exists());
}

#[test]
fn same_prefix_and_size_do_not_imply_duplicate_content() {
    let temp = tempfile::tempdir().unwrap();
    let mut a = vec![0; 10_000];
    let mut b = a.clone();
    a[9000] = 1;
    b[9000] = 2;
    fs::write(temp.path().join("a"), a).unwrap();
    fs::write(temp.path().join("b"), b).unwrap();
    let mut options = ExplorerOptions::new(temp.path().to_owned());
    options.detect_duplicates = true;
    let report = DiskeyEngine::new()
        .unwrap()
        .explore(&options, Cancellation::default())
        .unwrap();
    assert!(report.duplicates.is_empty());
    assert!(report.content_bytes_read > 8192);
}

#[test]
fn content_budget_is_explicit_and_does_not_claim_unverified_duplicates() {
    let temp = tempfile::tempdir().unwrap();
    for name in ["a", "b"] {
        fs::write(temp.path().join(name), [0; 8192]).unwrap();
    }
    let mut options = ExplorerOptions::new(temp.path().to_owned());
    options.detect_duplicates = true;
    options.max_content_bytes = 100;
    let report = DiskeyEngine::new()
        .unwrap()
        .explore(&options, Cancellation::default())
        .unwrap();
    assert!(report.incomplete && report.duplicates.is_empty());
    assert!(report.content_bytes_read <= 100);
}

#[test]
fn project_artifacts_require_manifests_and_never_authorize_removal() {
    let temp = tempfile::tempdir().unwrap();
    fs::create_dir_all(temp.path().join("project/node_modules/pkg")).unwrap();
    fs::create_dir_all(temp.path().join("project/.git")).unwrap();
    fs::write(temp.path().join("project/package.json"), b"{}").unwrap();
    fs::write(
        temp.path().join("project/node_modules/pkg/index.js"),
        b"locally modified",
    )
    .unwrap();
    fs::write(temp.path().join("project/.git/index.lock"), b"lock").unwrap();
    fs::create_dir_all(temp.path().join("ordinary/target")).unwrap();
    fs::write(temp.path().join("ordinary/target/document"), b"keep").unwrap();
    let options = ExplorerOptions::new(temp.path().to_owned());
    let report = DiskeyEngine::new()
        .unwrap()
        .explore(&options, Cancellation::default())
        .unwrap();
    assert_eq!(report.project_artifacts.len(), 1);
    assert!(report.project_artifacts[0].review_required);
    assert_eq!(report.project_artifacts[0].activity, Activity::Running);
    assert!(temp.path().join("ordinary/target/document").exists());
}

#[test]
fn links_cloud_locations_and_photo_libraries_are_not_hashed() {
    let temp = tempfile::tempdir().unwrap();
    fs::create_dir_all(temp.path().join("CloudStorage/provider")).unwrap();
    fs::create_dir_all(temp.path().join("Photos.photoslibrary")).unwrap();
    fs::write(temp.path().join("CloudStorage/provider/a"), b"photo").unwrap();
    fs::write(temp.path().join("Photos.photoslibrary/b"), b"photo").unwrap();
    symlink("CloudStorage/provider", temp.path().join("alias")).unwrap();
    let mut options = ExplorerOptions::new(temp.path().to_owned());
    options.detect_duplicates = true;
    options.minimum_large_file_bytes = 1;
    let report = DiskeyEngine::new()
        .unwrap()
        .explore(&options, Cancellation::default())
        .unwrap();
    assert!(report.large_files.is_empty() && report.duplicates.is_empty());
    assert_eq!(report.content_bytes_read, 0);
    assert!(
        report
            .issues
            .iter()
            .any(|issue| issue.kind == IssueKind::SymbolicLink)
    );
}

#[test]
fn exclusions_inside_project_artifacts_are_honored() {
    let temp = tempfile::tempdir().unwrap();
    fs::create_dir_all(temp.path().join("node_modules/keep")).unwrap();
    fs::write(temp.path().join("package.json"), b"{}").unwrap();
    fs::write(temp.path().join("node_modules/keep/blob"), [0; 1024]).unwrap();
    let mut options = ExplorerOptions::new(temp.path().to_owned());
    options.exclusions.push("node_modules/keep".into());
    options.minimum_large_file_bytes = 100;
    let report = DiskeyEngine::new()
        .unwrap()
        .explore(&options, Cancellation::default())
        .unwrap();
    assert!(report.project_artifacts.is_empty() && report.large_files.is_empty());
}

#[test]
fn exploration_cancellation_and_entry_budgets_are_reported() {
    let temp = tempfile::tempdir().unwrap();
    fs::write(temp.path().join("a"), b"data").unwrap();
    let mut options = ExplorerOptions::new(temp.path().to_owned());
    options.limits.max_entries = 0;
    let report = DiskeyEngine::new()
        .unwrap()
        .explore(&options, Cancellation::default())
        .unwrap();
    assert!(report.incomplete);
    let token = Cancellation::default();
    token.cancel();
    let report = DiskeyEngine::new()
        .unwrap()
        .explore(&options, token)
        .unwrap();
    assert!(report.incomplete && report.cancelled);
}
