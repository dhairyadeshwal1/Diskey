# Diskey

Diskey finds storage used by apps and development tools on your Mac and lets you review recognized cleanup candidates. All scanning takes place on your Mac.

The Rust engine lives in [DiskeyEngine](DiskeyEngine/README.md). It powers Cleanup Review, including ownership checks, recoverable cache moves, and native Trash. DiskeyCore still provides storage exploration and file search.

## Run on your Mac

Use macOS 13 or newer, a current stable Rust toolchain, and Swift 5.9 or newer from Xcode or the Xcode Command Line Tools. If you need the Command Line Tools, run `xcode-select --install` in Terminal and finish the installation.

Open Terminal and run these commands if Diskey is in the iCloud Drive folder from this workspace:

```sh
cd "$HOME/Library/Mobile Documents/com~apple~CloudDocs/Documents/Diskey"
sh ./run-diskey.sh
```

If you copied the project elsewhere, change to that folder before running `sh ./run-diskey.sh`. The script builds Diskey and opens it from your Mac’s temporary folder.

## Search your Mac

Choose **Scan My Mac** or enter a file search on the welcome screen. Diskey reads names and file sizes on the startup disk in the background. The progress screen shows the current path and item count. **Cancel** ends the scan. The index stays in memory while the scan screen is open.

- Type `delete YouTube` or `find YouTube` to search filenames, folder names and installed app names. Compare the paths and sizes, choose **Review…**, then confirm the specific item. Personal files and eligible installed apps can be moved to Trash. System locations, hidden data, and the user Library are available for inspection. Recognized Library caches have a dedicated cleanup review.
- Open **Scan limits** to see unreadable and skipped locations. Symbolic links, other mounted volumes and alternate system mounts are excluded from totals. Disk-wide totals may differ from macOS Storage Settings.

Diskey performs these actions directly on the Mac. The review shows the paths it will move, and the result reports success or failure for each one. After a move, Diskey scans again to refresh the results.

## Other scans

Type `clean up my mac`, choose **Find Cleanup Candidates**, or choose **Review Cleanup** from storage exploration. The engine checks installed and registered applications, running apps and processes, cache layouts, and previous ownership observations. Scanning shows progress and reports inaccessible or incomplete locations. Possible leftovers and unknown activity remain review-only.

Select recognized caches, choose **Review Selected**, and review the refreshed paths, sizes, and consequences. **Move to Recovery** rechecks activity and file identities, writes a recovery journal, and moves each eligible cache into private recovery storage. Open **Recovery** to restore an item or move it to macOS Trash. Restore never replaces an existing item. Recovery and Trash still occupy disk space; the engine does not permanently delete files.

**Scan System Data** provides storage inspection, with **Review Cleanup** opening the engine's cleanup review. **Scan other Library storage** includes general caches, logs, app support, developer folders, and containers. These measurements can differ from macOS Storage Settings.

To explore another folder, click **Choose Folder to Scan** and select **Downloads** in the folder picker. Select a result to see its explanation and full path. Use the arrow on a folder row to open it, **Back** to return, and **Show in Finder** to reveal the selection. With the list focused, use the arrow keys to select a row and Return to open a selected folder.

Diskey adds up file lengths. An incomplete total includes only the data Diskey could measure. Symbolic links are skipped. Compression, clones, and other shared storage can make the amount you could recover differ from the displayed size.

## Find duplicate files

Open **Duplicate Files** from the sidebar or the welcome screen and choose **Find Duplicates**. Diskey searches every folder you can open on the startup disk, except macOS system folders (`/System`, `/Library`, `/private`, `/usr` and similar) and each user's `~/Library`, where copies belong to apps. Hidden folders are skipped unless you turn on **Include hidden folders**; they mostly hold app and developer-tool files. Files in iCloud that aren't downloaded are skipped so the search never downloads them. Apps, packages, and photo libraries are treated as single items and not searched inside.

Files are grouped by size, then compared by a sample of their start and end, a SHA-256 hash, and finally byte by byte. Only files at least as large as the **Minimum size** (1 MB by default) are compared. The largest groups are listed first.

Tick the copies you don't need, or choose **Select Extra Copies** to keep the oldest copy in each group, then **Move to Trash…**. Diskey never lets you select every copy in a group. Before moving anything, it confirms that the copy you're keeping and each selected copy are unchanged since the scan. Sizes are file lengths; copies that share storage as APFS clones can free less space than shown.

The engine command is `diskey-engine duplicates --root / [--exclude PATH] [--min-bytes N] [--include-hidden]`.

## Permanently delete items from Trash

Open **Review Trash** from the welcome screen or cleanup results. Find the item in your home Trash, choose **Delete Permanently…**, then check the path and confirm. This action can’t be undone.

## Run scanner tests

```sh
cargo test --workspace --locked
swift test --disable-sandbox --jobs 2
```

`DiskeyEngine` contains the Rust cleanup engine. `Sources/DiskeyNativeBridge` supplies macOS app, signing, process, and Trash APIs. `Sources/DiskeyCore` contains storage exploration and the engine session client. `Sources/Diskey` contains the SwiftUI interface and the macOS folder picker and Finder integration.
