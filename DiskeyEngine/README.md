# DiskeyEngine

DiskeyEngine is Diskey's Rust storage analysis library. It powers the Swift cleanup review through a live JSON-lines session. Scan reports are read-only; reviewed plans can move recognized idle caches into recovery storage, then optionally into native macOS Trash. The engine has no permanent-deletion operation.

## Build and test

Run from the repository root with a current stable Rust toolchain:

```sh
cargo build --release --locked
cargo test --workspace --locked
cargo fmt --all -- --check
cargo clippy --workspace --all-targets --locked -- -D warnings
```

## Scan

Supply the home directory and application directories explicitly:

```sh
cargo run --release --locked --bin diskey-engine -- scan \
  --home "$HOME" \
  --apps /Applications \
  --apps /System/Applications
```

Build `DiskeyNativeBridge` with Swift and pass its absolute path using `--native-bridge` to add native ownership and activity evidence. `--remember-ownership` enables private local ownership history; an ordinary `scan` does not write history by default. Add `--apps` for other application directories that exist. Use `--exclude 'Library/Caches/pip'` to exclude a home-relative path, `--no-leftovers` to scan only recognized caches, or `--max-entries 100000` to limit traversal.

Reports are written to stdout. Possible leftovers require manual review; an app missing from the scanned directories is not necessarily uninstalled. Incomplete measurements are marked explicitly. Reported sizes are not guaranteed recoverable space.

The current rules target macOS. Windows and Linux cleanup are not supported.

## Synthetic benchmark

```sh
cargo run --release --locked --example scan_baseline -- 10000
```

This creates temporary fixtures and measures three scans. It does not scan personal files or represent real-disk performance.

The app uses `serve` with the same scope arguments and a required native bridge. Plans stay in that process and expire after ten minutes. Recovery journals survive process restarts. Custom catalogs and saved reports cannot authorize cleanup. The launcher accepts `DISKEY_SWIFT_SDK` when an alternate installed SDK is needed.
