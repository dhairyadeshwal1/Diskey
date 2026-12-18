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

#[test]
fn duplicate_search_compares_largest_groups_first_and_skips_small_files() {
    let temp = tempfile::tempdir().unwrap();
    for name in ["big-a", "big-b"] {
        fs::write(temp.path().join(name), vec![7; 64 * 1024]).unwrap();
    }
    for name in ["small-a", "small-b"] {
        fs::write(temp.path().join(name), vec![3; 1024]).unwrap();
    }
    let mut options = ExplorerOptions::new(temp.path().to_owned());
    options.detect_duplicates = true;
    options.minimum_large_file_bytes = u64::MAX;
    // Enough to verify the large pair but not the small pair afterwards.
    options.max_content_bytes = 64 * 1024 * 4 + 8192 * 2 + 100;
    let report = DiskeyEngine::new()
        .unwrap()
        .explore(&options, Cancellation::default())
        .unwrap();
    assert_eq!(report.duplicates.len(), 1);
    assert_eq!(report.duplicates[0].bytes_per_file, 64 * 1024);
    assert!(report.incomplete);

    options.max_content_bytes = u64::MAX;
    options.minimum_duplicate_bytes = 2048;
    let report = DiskeyEngine::new()
        .unwrap()
        .explore(&options, Cancellation::default())
        .unwrap();
    assert_eq!(report.duplicates.len(), 1);
    assert_eq!(report.duplicates[0].bytes_per_file, 64 * 1024);
    assert!(!report.incomplete);
}

#[test]
fn same_head_and_size_but_different_tail_are_not_duplicates() {
    let temp = tempfile::tempdir().unwrap();
    let mut a = vec![0; 100_000];
    let b = a.clone();
    a[99_999] = 1;
    fs::write(temp.path().join("a"), a).unwrap();
    fs::write(temp.path().join("b"), b).unwrap();
    let mut options = ExplorerOptions::new(temp.path().to_owned());
    options.detect_duplicates = true;
    let report = DiskeyEngine::new()
        .unwrap()
        .explore(&options, Cancellation::default())
        .unwrap();
    assert!(report.duplicates.is_empty());
    // The tail sample rejects the pair without reading whole files.
    assert!(report.content_bytes_read <= 4 * 4096);
}

#[test]
fn duplicates_command_streams_progress_and_a_report() {
    let temp = tempfile::tempdir().unwrap();
    for name in ["one", "two"] {
        fs::write(temp.path().join(name), vec![9; 4096]).unwrap();
    }
    fs::create_dir(temp.path().join("skip")).unwrap();
    fs::write(temp.path().join("skip/three"), vec![9; 4096]).unwrap();
    let output = std::process::Command::new(env!("CARGO_BIN_EXE_diskey-engine"))
        .args([
            "duplicates",
            "--min-bytes",
            "1024",
            "--exclude",
            "skip",
            "--root",
        ])
        .arg(temp.path())
        .output()
        .unwrap();
    assert!(output.status.success());
    let lines = String::from_utf8(output.stdout).unwrap();
    let last: serde_json::Value = serde_json::from_str(lines.lines().last().unwrap()).unwrap();
    assert_eq!(last["event"], "duplicates");
    let groups = last["exploration"]["duplicates"].as_array().unwrap();
    assert_eq!(groups.len(), 1);
    assert_eq!(groups[0]["files"].as_array().unwrap().len(), 2);
    assert!(lines.lines().any(|line| line.contains("\"comparing\"")));

    let failed = std::process::Command::new(env!("CARGO_BIN_EXE_diskey-engine"))
        .args(["duplicates", "--root", "relative/missing"])
        .output()
        .unwrap();
    assert!(!failed.status.success());
    assert!(String::from_utf8_lossy(&failed.stdout).contains("\"error\""));
}

#[test]
fn hidden_folders_can_be_skipped_and_reports_are_capped() {
    let temp = tempfile::tempdir().unwrap();
    fs::create_dir(temp.path().join(".tool")).unwrap();
    for name in ["a", "b", ".tool/c"] {
        fs::write(temp.path().join(name), vec![5; 2048]).unwrap();
    }
    for name in ["x", "y"] {
        fs::write(temp.path().join(name), vec![6; 1024]).unwrap();
    }
    let mut options = ExplorerOptions::new(temp.path().to_owned());
    options.detect_duplicates = true;
    options.skip_hidden = true;
    let engine = DiskeyEngine::new().unwrap();
    let report = engine.explore(&options, Cancellation::default()).unwrap();
    assert_eq!(report.duplicates.len(), 2);
    assert_eq!(report.duplicates[0].files.len(), 2);

    options.skip_hidden = false;
    options.max_duplicate_files = 3;
    let report = engine.explore(&options, Cancellation::default()).unwrap();
    assert_eq!(report.duplicates.len(), 1);
    assert_eq!(report.duplicates[0].files.len(), 3);
    assert_eq!(report.omitted_duplicate_groups, 1);
}

#[test]
fn build_folder_search_finds_known_kinds_and_stays_out_of_hidden_tool_folders() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let file = |relative: &str| {
        let path = root.join(relative);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, vec![7; 2048]).unwrap();
    };
    file("web/package.json");
    file("web/node_modules/left-pad/index.js");
    file("web/node_modules/left-pad/node_modules/nested/index.js");
    file("web/.next/cache/page");
    file("app/Package.swift");
    file("app/.build/debug/app");
    file("ios/Podfile");
    file("ios/Pods/Lib/lib.a");
    file("py/requirements.txt");
    file("py/venv/pyvenv.cfg");
    file("py/venv/lib/site.py");
    file("notes/venv/lib/site.py");
    file("notes/requirements.txt");
    file("loose/node_modules/thing/index.js");
    file("loose/target/output");
    file(".editor/extensions/plugin/package.json");
    file(".editor/extensions/plugin/node_modules/dep/index.js");

    let mut options = ExplorerOptions::new(root.clone());
    options.artifacts_only = true;
    let report = DiskeyEngine::new()
        .unwrap()
        .explore(&options, Cancellation::default())
        .unwrap();
    let mut found: Vec<_> = report
        .project_artifacts
        .iter()
        .map(|a| {
            (
                a.path.strip_prefix(&root).unwrap().to_str().unwrap(),
                a.kind.as_str(),
            )
        })
        .collect();
    found.sort();
    assert_eq!(
        found,
        [
            ("app/.build", "swift_build"),
            ("ios/Pods", "cocoapods"),
            ("py/venv", "python_environment"),
            ("web/.next", "next_build"),
            ("web/node_modules", "node_dependencies"),
        ]
    );
    assert!(report.large_files.is_empty() && report.duplicates.is_empty());
    let modules = report
        .project_artifacts
        .iter()
        .find(|a| a.kind == "node_dependencies")
        .unwrap();
    assert_eq!(modules.measurement.logical_bytes, 4096);
    assert_ne!(modules.identity.inode, 0);
}
