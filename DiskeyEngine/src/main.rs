use std::env;
use std::io::{self, BufRead, Read, Write};
use std::path::PathBuf;

use diskey_engine::{Cancellation, CleanupPlan, DiskeyEngine, NativeBridge, ScanOptions};
use serde::Deserialize;

fn main() {
    if let Err(error) = run() {
        eprintln!("DiskeyEngine: {error}");
        std::process::exit(1);
    }
}

fn run() -> Result<(), Box<dyn std::error::Error>> {
    let mut arguments = env::args_os().skip(1);
    let command = arguments.next();
    let uninstall = command.as_deref().is_some_and(|c| c == "uninstall");
    let serve = match command.as_deref().and_then(|s| s.to_str()) {
        Some("scan") => false,
        Some("serve" | "uninstall") => true,
        Some("explore") => return explore(arguments).map_err(Into::into),
        Some("storage") => return storage(arguments).map_err(Into::into),
        Some("duplicates") => return duplicates(arguments).map_err(Into::into),
        Some("projects") => return projects(arguments).map_err(Into::into),
        Some("large") => return large(arguments).map_err(Into::into),
        Some("--help" | "-h") | None => {
            println!(
                "DiskeyEngine — macOS storage analysis and reversible cleanup\n\nUsage: diskey-engine scan --home PATH --apps PATH [--apps PATH ...]\n       [--native-bridge ABSOLUTE_PATH] [--exclude HOME_RELATIVE_PATH]\n       [--no-leftovers] [--max-entries N] [--remember-ownership]\n\n       diskey-engine explore --root PATH [--duplicates]\n       [--max-content-bytes N] [--max-entries N] [--large-min-bytes N]\n       [--exclude SCOPE_RELATIVE_PATH]\n\n       diskey-engine duplicates --root PATH [--exclude SCOPE_RELATIVE_PATH]\n       [--min-bytes N] [--max-entries N] [--include-hidden]\n\n       diskey-engine storage --home PATH [--shared-library PATH]\n       [--virtual-memory PATH] [--user-cache PATH] [--user-temp PATH]\n       [--system-root PATH] [--include-other-storage] [--max-entries N]\n\nscan is read-only unless ownership history is explicitly enabled. serve uses the same arguments, requires a native bridge,\nand accepts JSON-lines commands for the app's live review session.\nSaved reports cannot authorize cleanup. No permanent deletion is implemented.\nOn Linux, use macOS-shaped fixtures only."
            );
            return Ok(());
        }
        _ => {
            return Err(
                "Expected 'scan', 'serve', 'uninstall', 'explore', 'storage', 'duplicates', 'projects', 'large', or '--help'".into(),
            );
        }
    };
    let mut home = None;
    let mut roots = vec![];
    let mut exclusions = vec![];
    let mut leftovers = true;
    let mut max_entries = None;
    let mut native = None;
    let mut remember = false;
    while let Some(argument) = arguments.next() {
        match argument.to_str() {
            Some("--home") => {
                home = Some(PathBuf::from(
                    arguments.next().ok_or("--home needs a path")?,
                ))
            }
            Some("--apps") => roots.push(PathBuf::from(
                arguments.next().ok_or("--apps needs a path")?,
            )),
            Some("--exclude") => exclusions.push(PathBuf::from(
                arguments.next().ok_or("--exclude needs a relative path")?,
            )),
            Some("--no-leftovers") => leftovers = false,
            Some("--remember-ownership") => remember = true,
            Some("--native-bridge") => {
                native = Some(NativeBridge::new(PathBuf::from(
                    arguments.next().ok_or("--native-bridge needs a path")?,
                )))
            }
            Some("--max-entries") => {
                max_entries = Some(
                    arguments
                        .next()
                        .ok_or("--max-entries needs a number")?
                        .to_str()
                        .ok_or("Invalid number")?
                        .parse::<u64>()?,
                )
            }
            _ => return Err(format!("Unknown argument: {}", argument.to_string_lossy()).into()),
        }
    }
    if roots.is_empty() {
        return Err("Supply at least one --apps directory; an incomplete inventory must not imply absent apps".into());
    }
    let mut options = ScanOptions::new(home.ok_or("Supply --home explicitly")?, roots);
    options.exclusions = exclusions;
    options.include_possible_leftovers = leftovers;
    options.remember_ownership = remember;
    if let Some(limit) = max_entries {
        options.limits.max_entries = limit;
    }
    if uninstall {
        return uninstall_session(options, native.ok_or("uninstall requires --native-bridge")?)
            .map_err(Into::into);
    }
    if serve {
        return run_session(options, native.ok_or("serve requires --native-bridge")?)
            .map_err(Into::into);
    }
    let engine = DiskeyEngine::new()?;
    let report = match native {
        Some(native) => engine.scan_with_native(&options, Cancellation::default(), &native)?,
        None => engine.scan(&options, Cancellation::default())?,
    };
    let mut output = io::stdout().lock();
    serde_json::to_writer_pretty(&mut output, &report)?;
    writeln!(output)?;
    Ok(())
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
enum Request {
    Prepare { indices: Vec<usize> },
    Quarantine,
    CancelPlan,
    Recovery,
    Restore { id: String },
    Trash { id: String },
    Rescan,
    Quit,
}

fn run_session(mut options: ScanOptions, native: NativeBridge) -> io::Result<()> {
    options.progress = Some(diskey_engine::ProgressObserver(std::sync::Arc::new(
        |progress| {
            let _ = emit(serde_json::json!({ "event": "progress", "progress": progress }));
        },
    )));
    let engine = DiskeyEngine::new()?;
    let mut session = engine.session(&options, &native, Cancellation::default())?;
    emit(serde_json::json!({ "event": "scan", "report": session.report() }))?;
    let mut plan: Option<CleanupPlan> = None;
    let mut input = io::stdin().lock();
    loop {
        let mut line = Vec::new();
        let count = Read::by_ref(&mut input)
            .take(1024 * 1024 + 1)
            .read_until(b'\n', &mut line)?;
        if count == 0 {
            return Ok(());
        }
        if count > 1024 * 1024 {
            return Err(io::Error::other("Session request exceeds limit"));
        }
        let response = (|| -> io::Result<serde_json::Value> {
            let request: Request = serde_json::from_slice(&line)?;
            match request {
                Request::Quit => Ok(serde_json::json!({ "event": "quit" })),
                Request::Prepare { indices } => {
                    plan = None;
                    let prepared = session.prepare(&indices, &native, Cancellation::default())?;
                    let response = serde_json::json!({ "event": "plan", "candidates": prepared.candidates().collect::<Vec<_>>() });
                    plan = Some(prepared);
                    Ok(response)
                }
                Request::Quarantine => {
                    let prepared = plan
                        .take()
                        .ok_or_else(|| io::Error::other("Review a plan in this session first"))?;
                    Ok(
                        serde_json::json!({ "event": "receipt", "receipt": prepared.quarantine(&native, Cancellation::default())? }),
                    )
                }
                Request::CancelPlan => {
                    plan = None;
                    Ok(serde_json::json!({ "event": "cancelled" }))
                }
                Request::Recovery => Ok(
                    serde_json::json!({ "event": "recovery", "items": DiskeyEngine::recovery_items(&options.home)? }),
                ),
                Request::Restore { id } => Ok(
                    serde_json::json!({ "event": "restored", "item": DiskeyEngine::restore(&options.home, &id)? }),
                ),
                Request::Trash { id } => Ok(
                    serde_json::json!({ "event": "trashed", "item": DiskeyEngine::trash_recovery(&options.home, &id, &native, Cancellation::default())? }),
                ),
                Request::Rescan => {
                    plan = None;
                    session = engine.session(&options, &native, Cancellation::default())?;
                    Ok(serde_json::json!({ "event": "scan", "report": session.report() }))
                }
            }
        })();
        match response {
            Ok(value) => {
                let quit = value["event"] == "quit";
                emit(value)?;
                if quit {
                    return Ok(());
                }
            }
            Err(error) => {
                emit(serde_json::json!({ "event": "error", "message": error.to_string() }))?
            }
        }
    }
}

fn emit(value: serde_json::Value) -> io::Result<()> {
    let mut output = io::stdout().lock();
    serde_json::to_writer(&mut output, &value)?;
    writeln!(output)?;
    output.flush()
}

fn explore(mut arguments: impl Iterator<Item = std::ffi::OsString>) -> io::Result<()> {
    let mut root = None;
    let mut exclusions = Vec::new();
    let mut duplicates = false;
    let mut content_budget = None;
    let mut entries = None;
    let mut large_minimum = None;
    while let Some(argument) = arguments.next() {
        let mut value = || {
            arguments
                .next()
                .ok_or_else(|| io::Error::other("Missing explore argument value"))
        };
        match argument.to_str() {
            Some("--root") => root = Some(PathBuf::from(value()?)),
            Some("--exclude") => exclusions.push(PathBuf::from(value()?)),
            Some("--duplicates") => duplicates = true,
            Some("--max-content-bytes") => {
                content_budget = Some(
                    value()?
                        .to_string_lossy()
                        .parse::<u64>()
                        .map_err(io::Error::other)?,
                )
            }
            Some("--max-entries") => {
                entries = Some(
                    value()?
                        .to_string_lossy()
                        .parse::<u64>()
                        .map_err(io::Error::other)?,
                )
            }
            Some("--large-min-bytes") => {
                large_minimum = Some(
                    value()?
                        .to_string_lossy()
                        .parse::<u64>()
                        .map_err(io::Error::other)?,
                )
            }
            _ => return Err(io::Error::other("Unknown explore argument")),
        }
    }
    let mut options = diskey_engine::ExplorerOptions::new(
        root.ok_or_else(|| io::Error::other("explore requires --root"))?,
    );
    options.exclusions = exclusions;
    options.detect_duplicates = duplicates;
    if let Some(limit) = content_budget {
        options.max_content_bytes = limit;
    }
    if let Some(limit) = entries {
        options.limits.max_entries = limit;
    }
    if let Some(limit) = large_minimum {
        options.minimum_large_file_bytes = limit;
    }
    let report = DiskeyEngine::new()?.explore(&options, Cancellation::default())?;
    emit(serde_json::to_value(report)?)
}

/// Read-only search for installers, AI models, backups and virtual machines. One `large` event.
fn large(mut arguments: impl Iterator<Item = std::ffi::OsString>) -> io::Result<()> {
    let result = (|| -> io::Result<diskey_engine::LargeReport> {
        let mut home = None;
        let mut application_roots = Vec::new();
        while let Some(argument) = arguments.next() {
            let mut value = || {
                arguments
                    .next()
                    .ok_or_else(|| io::Error::other("Missing large argument value"))
            };
            match argument.to_str() {
                Some("--home") => home = Some(PathBuf::from(value()?)),
                Some("--apps") => application_roots.push(PathBuf::from(value()?)),
                _ => return Err(io::Error::other("Unknown large argument")),
            }
        }
        let options = diskey_engine::LargeOptions {
            home: home.ok_or_else(|| io::Error::other("large requires --home"))?,
            application_roots,
            system_simulators: PathBuf::from("/Library/Developer/CoreSimulator"),
            now_unix_seconds: std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map_or(0, |elapsed| elapsed.as_secs() as i64),
            progress: Some(diskey_engine::ProgressObserver(std::sync::Arc::new(
                |progress| {
                    let _ = emit(serde_json::json!({ "event": "progress", "progress": progress }));
                },
            ))),
        };
        diskey_engine::find_large(&options, Cancellation::default())
    })();
    match result {
        Ok(report) => emit(serde_json::json!({ "event": "large", "large": report })),
        Err(error) => {
            emit(serde_json::json!({ "event": "error", "message": error.to_string() }))?;
            Err(error)
        }
    }
}

/// Read-only search for project build folders. Streams progress, then one `projects` event.
fn projects(mut arguments: impl Iterator<Item = std::ffi::OsString>) -> io::Result<()> {
    let result = (|| -> io::Result<diskey_engine::ExplorationReport> {
        let mut root = None;
        let mut exclusions = Vec::new();
        while let Some(argument) = arguments.next() {
            let mut value = || {
                arguments
                    .next()
                    .ok_or_else(|| io::Error::other("Missing projects argument value"))
            };
            match argument.to_str() {
                Some("--root") => root = Some(PathBuf::from(value()?)),
                Some("--exclude") => exclusions.push(PathBuf::from(value()?)),
                _ => return Err(io::Error::other("Unknown projects argument")),
            }
        }
        let mut options = diskey_engine::ExplorerOptions::new(
            root.ok_or_else(|| io::Error::other("projects requires --root"))?,
        );
        options.exclusions = exclusions;
        options.artifacts_only = true;
        options.limits.max_entries = 20_000_000;
        options.progress = Some(diskey_engine::ProgressObserver(std::sync::Arc::new(
            |progress| {
                let _ = emit(serde_json::json!({ "event": "progress", "progress": progress }));
            },
        )));
        DiskeyEngine::new()?.explore(&options, Cancellation::default())
    })();
    match result {
        Ok(report) => emit(serde_json::json!({ "event": "projects", "exploration": report })),
        Err(error) => {
            emit(serde_json::json!({ "event": "error", "message": error.to_string() }))?;
            Err(error)
        }
    }
}

/// Read-only duplicate search for the app. Streams progress, then one `duplicates` event.
fn duplicates(mut arguments: impl Iterator<Item = std::ffi::OsString>) -> io::Result<()> {
    let result = (|| -> io::Result<diskey_engine::ExplorationReport> {
        let mut root = None;
        let mut exclusions = Vec::new();
        let mut minimum = 1024 * 1024;
        let mut entries = 20_000_000;
        let mut hidden = false;
        while let Some(argument) = arguments.next() {
            let mut value = || {
                arguments
                    .next()
                    .ok_or_else(|| io::Error::other("Missing duplicates argument value"))
            };
            let mut number = || -> io::Result<u64> {
                value()?
                    .to_string_lossy()
                    .parse::<u64>()
                    .map_err(io::Error::other)
            };
            match argument.to_str() {
                Some("--root") => root = Some(PathBuf::from(value()?)),
                Some("--exclude") => exclusions.push(PathBuf::from(value()?)),
                Some("--min-bytes") => minimum = number()?,
                Some("--max-entries") => entries = number()?,
                Some("--include-hidden") => hidden = true,
                _ => return Err(io::Error::other("Unknown duplicates argument")),
            }
        }
        let mut options = diskey_engine::ExplorerOptions::new(
            root.ok_or_else(|| io::Error::other("duplicates requires --root"))?,
        );
        options.exclusions = exclusions;
        options.detect_duplicates = true;
        options.minimum_duplicate_bytes = minimum.max(1);
        options.skip_hidden = !hidden;
        // Keeps the response well under the app's 32 MiB message limit.
        options.max_duplicate_files = 50_000;
        // Only duplicates are wanted; cancellation, not a read budget, bounds the work.
        options.minimum_large_file_bytes = u64::MAX;
        options.max_content_bytes = u64::MAX;
        options.limits.max_entries = entries;
        options.progress = Some(diskey_engine::ProgressObserver(std::sync::Arc::new(
            |progress| {
                let _ = emit(serde_json::json!({ "event": "progress", "progress": progress }));
            },
        )));
        DiskeyEngine::new()?.explore(&options, Cancellation::default())
    })();
    match result {
        Ok(report) => emit(serde_json::json!({ "event": "duplicates", "exploration": report })),
        Err(error) => {
            emit(serde_json::json!({ "event": "error", "message": error.to_string() }))?;
            Err(error)
        }
    }
}

fn storage(mut arguments: impl Iterator<Item = std::ffi::OsString>) -> io::Result<()> {
    let mut home = None;
    let mut shared = None;
    let mut vm = None;
    let (mut user_cache, mut user_temp, mut system_root) = (None, None, None);
    let mut include_other = false;
    let mut max_entries = None;
    while let Some(argument) = arguments.next() {
        let mut value = || {
            arguments
                .next()
                .ok_or_else(|| io::Error::other("Missing storage argument value"))
        };
        match argument.to_str() {
            Some("--home") => home = Some(PathBuf::from(value()?)),
            Some("--shared-library") => shared = Some(PathBuf::from(value()?)),
            Some("--virtual-memory") => vm = Some(PathBuf::from(value()?)),
            Some("--user-cache") => user_cache = Some(PathBuf::from(value()?)),
            Some("--user-temp") => user_temp = Some(PathBuf::from(value()?)),
            Some("--system-root") => system_root = Some(PathBuf::from(value()?)),
            Some("--include-other-storage") => include_other = true,
            Some("--max-entries") => {
                max_entries = Some(
                    value()?
                        .to_string_lossy()
                        .parse::<u64>()
                        .map_err(io::Error::other)?,
                )
            }
            _ => return Err(io::Error::other("Unknown storage argument")),
        }
    }
    let mut options = diskey_engine::StorageOptions::new(
        home.ok_or_else(|| io::Error::other("storage requires --home"))?,
    );
    options.shared_library = shared;
    options.virtual_memory = vm;
    options.user_cache = user_cache;
    options.user_temp = user_temp;
    options.system_root = system_root;
    options.include_other_storage = include_other;
    // The breakdown walks whole Library folders, which hold far more files than the cache rules.
    options.limits.max_entries = max_entries.unwrap_or(10_000_000);
    options.progress = Some(diskey_engine::ProgressObserver(std::sync::Arc::new(
        |progress| {
            let _ = emit(serde_json::json!({ "event": "progress", "progress": progress }));
        },
    )));
    match DiskeyEngine::new()?.inspect_storage(&options, Cancellation::default()) {
        Ok(report) => emit(serde_json::json!({ "event": "storage", "storage": report })),
        Err(error) => {
            emit(serde_json::json!({ "event": "error", "message": error.to_string() }))?;
            Err(error)
        }
    }
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
enum UninstallRequest {
    Inspect { path: PathBuf },
    Prepare { indices: Vec<usize> },
    Uninstall,
    CancelPlan,
    Recovery,
    Restore { id: String },
    Trash { id: String },
    Rescan,
    Leftovers,
    PrepareLeftovers { paths: Vec<PathBuf> },
    RemoveLeftovers,
    Quit,
}

fn uninstall_session(mut options: ScanOptions, native: NativeBridge) -> io::Result<()> {
    use diskey_engine::{UninstallPlan, UninstallSession};
    options.progress = Some(diskey_engine::ProgressObserver(std::sync::Arc::new(
        |progress| {
            let _ = emit(serde_json::json!({"event": "progress", "progress": progress}));
        },
    )));
    let mut session = UninstallSession::new(&options, Cancellation::default())?;
    emit(serde_json::json!({"event": "applications", "applications": session.list}))?;
    let mut plan: Option<UninstallPlan> = None;
    let mut leftover_plan: Option<diskey_engine::LeftoverPlan> = None;
    let mut input = io::stdin().lock();
    loop {
        let mut line = Vec::new();
        let count = Read::by_ref(&mut input)
            .take(1024 * 1024 + 1)
            .read_until(b'\n', &mut line)?;
        if count == 0 {
            return Ok(());
        }
        if count > 1024 * 1024 {
            return Err(io::Error::other("Request exceeds limit"));
        }
        let response = (|| -> io::Result<serde_json::Value> {
            match serde_json::from_slice::<UninstallRequest>(&line)? {
                UninstallRequest::Quit => Ok(serde_json::json!({"event": "quit"})),
                UninstallRequest::Inspect { path } => {
                    plan = None;
                    Ok(
                        serde_json::json!({"event": "application", "uninstall_report": session.inspect(&path, &native, Cancellation::default())?}),
                    )
                }
                UninstallRequest::Prepare { indices } => {
                    plan = None;
                    let prepared = session.prepare(&indices, &native, Cancellation::default())?;
                    let response = serde_json::json!({"event": "plan", "uninstall_candidates": prepared.candidates()});
                    plan = Some(prepared);
                    Ok(response)
                }
                UninstallRequest::Uninstall => {
                    let prepared = plan
                        .take()
                        .ok_or_else(|| io::Error::other("Review a removal plan first"))?;
                    let receipt = prepared.execute(&native, Cancellation::default())?;
                    session.report = None;
                    Ok(serde_json::json!({"event": "uninstalled", "uninstall_receipt": receipt}))
                }
                UninstallRequest::CancelPlan => {
                    plan = None;
                    leftover_plan = None;
                    Ok(serde_json::json!({"event": "cancelled"}))
                }
                UninstallRequest::Rescan => {
                    plan = None;
                    session = UninstallSession::new(&options, Cancellation::default())?;
                    Ok(serde_json::json!({"event": "applications", "applications": session.list}))
                }
                UninstallRequest::Leftovers => {
                    leftover_plan = None;
                    session = UninstallSession::new(&options, Cancellation::default())?;
                    Ok(
                        serde_json::json!({"event": "leftovers", "leftover_report": session.find_leftovers(&native, Cancellation::default())?}),
                    )
                }
                UninstallRequest::PrepareLeftovers { paths } => {
                    leftover_plan = None;
                    let prepared =
                        session.prepare_leftovers(&paths, &native, Cancellation::default())?;
                    let response = serde_json::json!({"event": "plan", "uninstall_candidates": prepared.candidates()});
                    leftover_plan = Some(prepared);
                    Ok(response)
                }
                UninstallRequest::RemoveLeftovers => {
                    let prepared = leftover_plan
                        .take()
                        .ok_or_else(|| io::Error::other("Review a removal plan first"))?;
                    let receipt = prepared.execute(&native, Cancellation::default())?;
                    session.leftovers = None;
                    Ok(serde_json::json!({"event": "uninstalled", "uninstall_receipt": receipt}))
                }
                UninstallRequest::Recovery => Ok(
                    serde_json::json!({"event": "recovery", "uninstall_records": UninstallSession::recovery(&options)?}),
                ),
                UninstallRequest::Restore { id } => {
                    plan = None;
                    Ok(
                        serde_json::json!({"event": "restored", "uninstall_record": UninstallSession::restore(&options, &id)?}),
                    )
                }
                UninstallRequest::Trash { id } => {
                    plan = None;
                    Ok(
                        serde_json::json!({"event": "trashed", "uninstall_record": UninstallSession::trash(&options, &id, &native, Cancellation::default())?}),
                    )
                }
            }
        })();
        match response {
            Ok(value) => {
                let quit = value["event"] == "quit";
                emit(value)?;
                if quit {
                    return Ok(());
                }
            }
            Err(error) => {
                plan = None;
                leftover_plan = None;
                emit(serde_json::json!({"event": "error", "message": error.to_string()}))?;
            }
        }
    }
}
