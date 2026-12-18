use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::os::unix::fs::PermissionsExt;
use std::process::{Command, Stdio};
use std::time::{SystemTime, UNIX_EPOCH};

use diskey_engine::NativeSnapshot;
use serde_json::{Value, json};

#[test]
fn session_protocol_requires_review_and_consumes_plans_once() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().join("home");
    let apps = temp.path().join("apps");
    let cache = home.join(".npm/_cacache");
    fs::create_dir_all(&cache).unwrap();
    fs::create_dir(&apps).unwrap();
    fs::write(cache.join("blob"), b"cache").unwrap();
    let snapshot = serde_json::to_string(&NativeSnapshot {
        schema_version: 1,
        observed_at: SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_secs() as i64,
        processes_complete: true,
        ..Default::default()
    })
    .unwrap();
    let helper = temp.path().join("helper");
    fs::write(
        &helper,
        format!("#!/bin/sh\ncat >/dev/null\nprintf '%s' '{snapshot}'\n"),
    )
    .unwrap();
    fs::set_permissions(&helper, fs::Permissions::from_mode(0o700)).unwrap();
    let mut child = Command::new(env!("CARGO_BIN_EXE_diskey-engine"))
        .args(["serve", "--home"])
        .arg(&home)
        .arg("--apps")
        .arg(&apps)
        .arg("--native-bridge")
        .arg(&helper)
        .arg("--remember-ownership")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let mut input = child.stdin.take().unwrap();
    let mut output = BufReader::new(child.stdout.take().unwrap());
    let read = |output: &mut BufReader<std::process::ChildStdout>| -> Value {
        loop {
            let mut line = String::new();
            assert!(output.read_line(&mut line).unwrap() > 0);
            let value: Value = serde_json::from_str(&line).unwrap();
            if value["event"] != "progress" {
                return value;
            }
        }
    };
    assert_eq!(read(&mut output)["event"], "scan");
    let mut request = |value: Value| -> Value {
        writeln!(input, "{value}").unwrap();
        input.flush().unwrap();
        read(&mut output)
    };
    assert_eq!(request(json!({"op":"quarantine"}))["event"], "error");
    assert!(cache.exists());
    assert_eq!(
        request(json!({"op":"prepare","indices":[0]}))["event"],
        "plan"
    );
    let result = request(json!({"op":"quarantine"}));
    assert_eq!(result["receipt"]["items"][0]["state"], "quarantined");
    assert!(!cache.exists());
    assert_eq!(request(json!({"op":"quarantine"}))["event"], "error");
    let id = result["receipt"]["items"][0]["id"].as_str().unwrap();
    assert_eq!(
        request(json!({"op":"restore","id":id}))["event"],
        "restored"
    );
    assert_eq!(fs::read(cache.join("blob")).unwrap(), b"cache");
    assert_eq!(
        request(json!({"op":"prepare","indices":[0],"path":"/tmp/forged"}))["event"],
        "error"
    );
    assert_eq!(request(json!({"op":"quit"}))["event"], "quit");
    assert!(child.wait().unwrap().success());
}
