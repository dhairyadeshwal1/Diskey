# Diskey

Diskey is a read-only macOS app that shows what takes up space in a folder and explains what removing a recognized item could do. All scanning takes place on your Mac.

## Run on your Mac

Use macOS 13 or newer and Swift 5.9 or newer from Xcode or the Xcode Command Line Tools. If you need the Command Line Tools, run `xcode-select --install` in Terminal and finish the installation.

Open Terminal and run these commands if Diskey is in the iCloud Drive folder from this workspace:

```sh
cd "$HOME/Library/Mobile Documents/com~apple~CloudDocs/Documents/Diskey"
sh ./run-diskey.sh
```

If you copied the project elsewhere, change to that folder before running `sh ./run-diskey.sh`. The script builds Diskey and opens it from your Mac’s temporary folder.

Choose **Choose Folder to Scan** and select **Downloads** in the folder picker. Select a result to see its explanation and full path. Use the arrow on a folder row to open it, **Back** to return, and **Show in Finder** to reveal the selection. With the list focused, use the arrow keys to select a row and Return to open a selected folder.

Diskey adds up file lengths. An incomplete total includes only the data Diskey could measure. Symbolic links are skipped. Compression, clones, and other shared storage can make the amount you could recover differ from the displayed size.

## Run scanner tests

```sh
swift test --disable-sandbox --jobs 2
```

`Sources/DiskeyCore` contains the scanner and recognition rules. `Sources/Diskey` contains the SwiftUI interface and the macOS folder picker and Finder integration.
