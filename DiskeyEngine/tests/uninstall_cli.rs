use diskey_engine::NativeSnapshot;
use serde_json::{Value, json};
use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::os::unix::fs::PermissionsExt;
use std::process::{Command, Stdio};
use std::time::{SystemTime, UNIX_EPOCH};

#[test]
fn uninstall_cli_only_executes_a_current_reviewed_selection() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let home = root.join("home");
    let apps = root.join("apps");
    let app = apps.join("Fixture.app");
    fs::create_dir_all(&home).unwrap();
    fs::create_dir_all(app.join("Contents")).unwrap();
    fs::write(app.join("Contents/Info.plist"),r#"<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>org.diskey.fixture</string></dict></plist>"#).unwrap();
    let snapshot = serde_json::to_string(&NativeSnapshot {
        schema_version: 1,
        observed_at: SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_secs() as i64,
        processes_complete: true,
        registration_checked: ["org.diskey.fixture".into()].into(),
        ..Default::default()
    })
    .unwrap();
    let helper = root.join("native");
    fs::write(
        &helper,
        format!("#!/bin/sh\ncat >/dev/null\nprintf '%s' '{snapshot}'\n"),
    )
    .unwrap();
    fs::set_permissions(&helper, fs::Permissions::from_mode(0o700)).unwrap();
    let mut process = Command::new(env!("CARGO_BIN_EXE_diskey-engine"))
        .arg("uninstall")
        .arg("--home")
        .arg(&home)
        .arg("--apps")
        .arg(&apps)
        .arg("--native-bridge")
        .arg(&helper)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let mut input = process.stdin.take().unwrap();
    let mut output = BufReader::new(process.stdout.take().unwrap());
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
    assert_eq!(read(&mut output)["event"], "applications");
    let mut request = |value: Value| -> Value {
        writeln!(input, "{value}").unwrap();
        input.flush().unwrap();
        read(&mut output)
    };
    assert_eq!(request(json!({"op":"uninstall"}))["event"], "error");
    assert_eq!(
        request(json!({"op":"inspect","path":app}))["event"],
        "application"
    );
    assert_eq!(
        request(json!({"op":"prepare","indices":[0],"path":"/etc"}))["event"],
        "error"
    );
    assert_eq!(
        request(json!({"op":"prepare","indices":[0]}))["event"],
        "plan"
    );
    assert_eq!(request(json!({"op":"cancel_plan"}))["event"], "cancelled");
    assert_eq!(request(json!({"op":"uninstall"}))["event"], "error");
    assert!(app.exists());
    assert_eq!(
        request(json!({"op":"prepare","indices":[0]}))["event"],
        "plan"
    );
    let result = request(json!({"op":"uninstall"}));
    assert_eq!(result["event"], "uninstalled");
    assert!(!app.exists());
    assert_eq!(request(json!({"op":"uninstall"}))["event"], "error");
    let id = &result["uninstall_receipt"]["records"][0]["id"];
    assert_eq!(
        request(json!({"op":"restore","id":id}))["event"],
        "restored"
    );
    assert!(app.exists());
    assert_eq!(request(json!({"op":"quit"}))["event"], "quit");
    assert!(process.wait().unwrap().success());
}
