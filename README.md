# Diskey

Diskey finds storage used by apps and development tools on your Mac and lets you review recognized cleanup candidates. All scanning takes place on your Mac.

## Run on your Mac

Use macOS 13 or newer and Swift 5.9 or newer from Xcode or the Xcode Command Line Tools. If you need the Command Line Tools, run `xcode-select --install` in Terminal and finish the installation.

Open Terminal and run these commands if Diskey is in the iCloud Drive folder from this workspace:

```sh
cd "$HOME/Library/Mobile Documents/com~apple~CloudDocs/Documents/Diskey"
sh ./run-diskey.sh
```

If you copied the project elsewhere, change to that folder before running `sh ./run-diskey.sh`. The script builds Diskey and opens it from your Mac’s temporary folder.

## Search your Mac

Choose **Scan My Mac**, or enter a command on the welcome screen. Diskey reads names and file sizes on the startup disk in the background. The progress screen shows the current path and item count. **Cancel** ends the scan. The index stays in memory while the scan screen is open.

- Type `delete YouTube` or `find YouTube` to search filenames, folder names and installed app names. Compare the paths and sizes, choose **Review…**, then confirm the specific item. Personal files and eligible installed apps can be moved to Trash. System locations, hidden data, and the user Library are available for inspection. Recognized Library caches have a dedicated cleanup review.
- Type `clean up my mac` to see recognized cleanup folders from this scan, with sizes and explanations. Review one folder or use **Delete All…** to confirm the list.
- Open **Scan limits** to see unreadable and skipped locations. Symbolic links, other mounted volumes and alternate system mounts are excluded from totals. Disk-wide totals may differ from macOS Storage Settings.

Diskey performs these actions directly on the Mac. The review shows the paths it will move, and the result reports success or failure for each one. After a move, Diskey scans again to refresh the results.

## Other scans

Choose **Find Cleanup Candidates** on the welcome screen for a quick scan of recognized cleanup folders. The results show the exact combined file length in bytes. **Delete All…** reviews every eligible folder, and **Move to Trash** confirms the move. The same **Delete All…** action is visible on the whole-Mac results, including the overview and file search.

Click **Scan System Data** to check caches, logs, app support, and developer folders in your Library and the shared Library, plus containers in your Library. This covers common contributors to the System Data category. The total in macOS Storage Settings can differ.

Review the size and consequences for Xcode DerivedData, Chrome and Brave profile web caches, Homebrew downloads, npm’s package cache, and pip’s HTTP and wheel caches. The **Show only items available for cleanup** checkbox starts checked. Clear it to inspect other measured storage. Choose **Delete All** to review every cleanup folder in the filtered list, or tick individual folders and choose **Review Selected**. Check the paths and sizes, then confirm **Move to Trash**. Diskey checks each selection again and reports any failures.

To explore another folder, click **Choose Folder to Scan** and select **Downloads** in the folder picker. Select a result to see its explanation and full path. Use the arrow on a folder row to open it, **Back** to return, and **Show in Finder** to reveal the selection. With the list focused, use the arrow keys to select a row and Return to open a selected folder.

Diskey adds up file lengths. An incomplete total includes only the data Diskey could measure. Symbolic links are skipped. Compression, clones, and other shared storage can make the amount you could recover differ from the displayed size.

## Permanently delete items from Trash

Open **Review Trash** from the welcome screen or cleanup results. Find the item in your home Trash, choose **Delete Permanently…**, then check the path and confirm. This action can’t be undone. If macOS blocks access to Trash, you can open it in Finder and choose **Delete Immediately** on the item.

## Run scanner tests

```sh
swift test --disable-sandbox --jobs 2
```

`Sources/DiskeyCore` contains the scanner and recognition rules. `Sources/Diskey` contains the SwiftUI interface and the macOS folder picker and Finder integration.
