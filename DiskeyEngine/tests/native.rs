use diskey_engine::*;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::time::{Duration, Instant};

fn fixture(script: &str) -> (tempfile::TempDir, NativeBridge, NativeRequest) {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("native-helper");
    fs::write(&path, format!("#!/bin/sh\n{script}\n")).unwrap();
    fs::set_permissions(&path, fs::Permissions::from_mode(0o700)).unwrap();
    let request = NativeRequest {
        paths: vec![],
        identifiers: vec![],
        home: temp.path().to_owned(),
        known_paths: vec![],
        activity_only: false,
    };
    (temp, NativeBridge::new(path), request)
}

#[test]
fn a_helper_timeout_does_not_wait_for_inherited_pipes() {
    let (_temp, mut bridge, request) = fixture("cat >/dev/null\nsleep 2");
    bridge.timeout = Duration::from_millis(50);
    let before = Instant::now();
    assert!(bridge.collect(&request, &Cancellation::default()).is_err());
    assert!(before.elapsed() < Duration::from_secs(1));
}

#[test]
fn malformed_and_failed_native_responses_are_rejected() {
    for script in ["cat >/dev/null\nprintf invalid", "cat >/dev/null\nexit 1"] {
        let (_temp, bridge, request) = fixture(script);
        assert!(bridge.collect(&request, &Cancellation::default()).is_err());
    }
}

#[test]
fn valid_native_evidence_is_normalized() {
    let value = serde_json::to_string(&NativeSnapshot {
        schema_version: 1,
        running_bundle_ids: ["com.Vendor.Editor".into()].into_iter().collect(),
        process_names: ["Code Helper".into()].into_iter().collect(),
        ..Default::default()
    })
    .unwrap();
    let (_temp, bridge, request) = fixture(&format!("cat >/dev/null\nprintf '%s' '{value}'"));
    let result = bridge.collect(&request, &Cancellation::default()).unwrap();
    assert!(result.running_bundle_ids.contains("com.vendor.editor"));
    assert!(result.process_names.contains("code helper"));
}
