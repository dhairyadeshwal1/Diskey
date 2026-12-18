use std::{fs, time::Instant};

use diskey_engine::{Cancellation, DiskeyEngine, ScanOptions};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let count: u64 = std::env::args()
        .nth(1)
        .unwrap_or_else(|| "10000".into())
        .parse()?;
    if !(1..=100_000).contains(&count) {
        return Err("Choose between 1 and 100000 files".into());
    }
    let fixture = tempfile::tempdir()?;
    let home = fixture.path().join("home");
    let apps = fixture.path().join("Applications");
    fs::create_dir(&apps)?;
    for bucket in 0..20 {
        fs::create_dir_all(home.join(format!(".npm/_cacache/{bucket}")))?;
    }
    for index in 0..count {
        fs::write(
            home.join(format!(".npm/_cacache/{}/{}", index % 20, index)),
            [42; 128],
        )?;
    }
    let engine = DiskeyEngine::new()?;
    let options = ScanOptions::new(home, vec![apps]);
    for run in 1..=3 {
        let start = Instant::now();
        let report = engine.scan(&options, Cancellation::default())?;
        let elapsed = start.elapsed();
        let candidate = report.candidates.first().ok_or("Missing cache result")?;
        if !report.issues.is_empty()
            || !candidate.measurement.complete
            || candidate.measurement.unique_files != count
            || candidate.measurement.logical_bytes != count * 128
        {
            return Err("Baseline failed its correctness checks".into());
        }
        println!(
            "run={run} files={count} logical_bytes={} scan_ms={:.2} visited={}",
            candidate.measurement.logical_bytes,
            elapsed.as_secs_f64() * 1000.0,
            report.visited_entries
        );
    }
    Ok(())
}
