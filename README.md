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

Choose **Scan My Mac** or enter a file search on the welcome screen. Diskey reads names and file sizes on the startup disk in the background. The progress screen shows the current path and item count. **Cancel** ends the scan. The index stays in memory while the scan screen is open.

- Type `delete YouTube` or `find YouTube` to search filenames, folder names and installed app names. Compare the paths and sizes, choose **Review…**, then confirm the specific item. Personal files and eligible installed apps can be moved to Trash. System locations, hidden data, and the user Library are available for inspection. Recognized Library caches have a dedicated cleanup review.
- Open **Scan limits** to see unreadable and skipped locations. Symbolic links, other mounted volumes and alternate system mounts are excluded from totals. Disk-wide totals may differ from macOS Storage Settings.

Diskey performs these actions directly on the Mac. The review shows the paths it will move, and the result reports success or failure for each one. After a move, Diskey scans again to refresh the results.

## Other scans

Type `clean up my mac`, choose **Find Cleanup Candidates** on the welcome screen, or choose **Review Cleanup** from whole-Mac search. Diskey goes directly to recognized cleanup paths and measures the contents of matching folders. **Delete All…** reviews every eligible folder. Choose **Move to Trash** or **Delete Permanently…** and confirm the irreversible action. Diskey checks the same cleanup locations again to refresh the results.

Click **Scan System Data** to see cleanup candidates alongside measured storage for Simulator, app updaters, Spotify, and other known locations. Select **Scan other Library storage** to also check general caches, logs, app support, developer folders, and containers. The total in macOS Storage Settings can differ.

Use **Delete…** on an app storage row to review that folder and move it to Trash or permanently delete it. Diskey uses Xcode’s Simulator service to remove the shared cache. A removed item disappears from the results after Diskey verifies removal. macOS manages virtual memory. **Delete All…** applies to the recognized cleanup candidates.

Cleanup covers Xcode DerivedData, Chrome and Brave profile web caches, VS Code’s cached extension installers and web and JavaScript caches, Spotify’s web and JavaScript caches, Homebrew downloads, npm downloads, pip’s HTTP and wheel caches, CocoaPods downloads, and the Swift Package Manager repository cache. Click **Review…** on a row or choose **Review Selected** for multiple folders. Diskey asks running apps to quit normally, then checks each selected folder again before removing it. Apps may ask you to save your work.

To explore another folder, click **Choose Folder to Scan** and select **Downloads** in the folder picker. Select a result to see its explanation and full path. Use the arrow on a folder row to open it, **Back** to return, and **Show in Finder** to reveal the selection. With the list focused, use the arrow keys to select a row and Return to open a selected folder.

Diskey adds up file lengths. An incomplete total includes only the data Diskey could measure. Symbolic links are skipped. Compression, clones, and other shared storage can make the amount you could recover differ from the displayed size.

## Permanently delete items from Trash

Open **Review Trash** from the welcome screen or cleanup results. Find the item in your home Trash, choose **Delete Permanently…**, then check the path and confirm. This action can’t be undone. If macOS blocks access to Trash, the cleanup review can still permanently delete eligible caches directly from their original locations.

## Run scanner tests

```sh
swift test --disable-sandbox --jobs 2
```

`Sources/DiskeyCore` contains the scanner and recognition rules. `Sources/Diskey` contains the SwiftUI interface and the macOS folder picker and Finder integration.
