use std::collections::BTreeSet;
use std::io::{self, Read, Write};
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::mpsc;
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};

use crate::Cancellation;

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct NativeClaim {
    pub path: PathBuf,
    pub bundle_id: Option<String>,
    pub team_id: Option<String>,
    pub groups: Vec<String>,
    pub source: String,
    pub volume_id: Option<String>,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct NativeSnapshot {
    pub schema_version: u32,
    pub observed_at: i64,
    pub claims: Vec<NativeClaim>,
    pub running_bundle_ids: BTreeSet<String>,
    pub process_names: BTreeSet<String>,
    pub signatures_complete: bool,
    pub processes_complete: bool,
    pub registration_checked: BTreeSet<String>,
    pub failures: Vec<String>,
    #[serde(default)]
    pub path_observations: Vec<NativePathObservation>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct NativePathObservation {
    pub path: PathBuf,
    pub exists: bool,
    pub absence_verified: bool,
    pub volume_id: Option<String>,
}

#[derive(Clone, Debug, Serialize)]
pub struct NativeRequest {
    pub paths: Vec<PathBuf>,
    pub identifiers: Vec<String>,
    pub home: PathBuf,
    pub known_paths: Vec<PathBuf>,
    pub activity_only: bool,
}

pub trait NativeProvider {
    fn collect(
        &self,
        request: &NativeRequest,
        cancellation: &Cancellation,
    ) -> io::Result<NativeSnapshot>;
}

pub struct NativeBridge {
    pub executable: PathBuf,
    pub timeout: Duration,
}

impl NativeBridge {
    pub fn new(executable: PathBuf) -> Self {
        Self {
            executable,
            timeout: Duration::from_secs(60),
        }
    }
    fn invoke(&self, input: Vec<u8>, cancellation: &Cancellation) -> io::Result<Vec<u8>> {
        if !self.executable.is_absolute() {
            return Err(io::Error::other("Native bridge path must be absolute"));
        }
        if input.len() > 8 * 1024 * 1024 {
            return Err(io::Error::other("Native request too large"));
        }
        let mut child = Command::new(&self.executable)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()?;
        let mut stdin = child
            .stdin
            .take()
            .ok_or_else(|| io::Error::other("Missing native input"))?;
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| io::Error::other("Missing native output"))?;
        let (sender, receiver) = mpsc::channel();
        let writer = std::thread::spawn(move || stdin.write_all(&input));
        let reader = std::thread::spawn(move || {
            let mut bytes = Vec::new();
            let result = stdout
                .take(16 * 1024 * 1024 + 1)
                .read_to_end(&mut bytes)
                .map(|_| bytes);
            let _ = sender.send(result);
        });
        let start = Instant::now();
        let result = loop {
            if cancellation.is_cancelled() || start.elapsed() > self.timeout {
                break Err(io::Error::other("Native inspection cancelled or timed out"));
            }
            match receiver.recv_timeout(Duration::from_millis(20)) {
                Ok(Ok(bytes)) if bytes.len() <= 16 * 1024 * 1024 => break Ok(bytes),
                Ok(Ok(_)) => break Err(io::Error::other("Native response exceeds limit")),
                Ok(Err(error)) => break Err(error),
                Err(mpsc::RecvTimeoutError::Timeout) => {}
                Err(_) => break Err(io::Error::other("Native inspection disconnected")),
            }
        };
        if result.is_err() {
            let _ = child.kill();
        }
        let mut timed_out = false;
        while child.try_wait()?.is_none() {
            if start.elapsed() > self.timeout || cancellation.is_cancelled() {
                let _ = child.kill();
                timed_out = true;
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        let status = child.wait()?;
        if timed_out {
            return Err(io::Error::other(
                "Native helper did not exit within its time limit",
            ));
        }
        // A timed-out helper may have spawned a process that inherited its pipes.
        let bytes = result?;
        let _ = reader.join();
        let written = writer
            .join()
            .map_err(|_| io::Error::other("Native input failed"))?;
        written?;
        if !status.success() {
            return Err(io::Error::other("Native bridge failed"));
        }
        Ok(bytes)
    }
}

impl NativeProvider for NativeBridge {
    fn collect(
        &self,
        request: &NativeRequest,
        cancellation: &Cancellation,
    ) -> io::Result<NativeSnapshot> {
        let bytes = self.invoke(serde_json::to_vec(request)?, cancellation)?;
        let mut snapshot: NativeSnapshot = serde_json::from_slice(&bytes)?;
        if snapshot.schema_version != 1 {
            return Err(io::Error::other("Unsupported native snapshot"));
        }
        snapshot.running_bundle_ids = snapshot
            .running_bundle_ids
            .into_iter()
            .map(|s| s.to_ascii_lowercase())
            .collect();
        snapshot.process_names = snapshot
            .process_names
            .into_iter()
            .map(|s| s.to_ascii_lowercase())
            .collect();
        Ok(snapshot)
    }
}

pub trait TrashProvider {
    fn trash(
        &self,
        home: &std::path::Path,
        path: &std::path::Path,
        identity: &crate::FileIdentity,
        cancellation: &Cancellation,
    ) -> io::Result<PathBuf>;
}

impl TrashProvider for NativeBridge {
    fn trash(
        &self,
        home: &std::path::Path,
        path: &std::path::Path,
        identity: &crate::FileIdentity,
        cancellation: &Cancellation,
    ) -> io::Result<PathBuf> {
        let input = serde_json::json!({ "operation": "trash", "home": home, "path": path, "device": identity.device, "inode": identity.inode });
        #[derive(Deserialize)]
        struct Reply {
            path: PathBuf,
        }
        let bytes = self.invoke(serde_json::to_vec(&input)?, cancellation)?;
        Ok(serde_json::from_slice::<Reply>(&bytes)?.path)
    }
}
