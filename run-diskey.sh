#!/bin/sh
set -eu

cd "$(dirname "$0")"
# Keep build products local and cap the compiler jobs for Macs with 8 GB of RAM.
mkdir -p .build/module-cache
export CLANG_MODULE_CACHE_PATH="$PWD/.build/module-cache"
swift build --disable-sandbox --jobs 2
binary_dir="$(swift build --disable-sandbox --show-bin-path)"
# Stage the launchable bundle outside iCloud Drive so it stays locally signed.
app="$(getconf DARWIN_USER_TEMP_DIR)Diskey-local/Diskey.app"
mkdir -p "$app/Contents/MacOS"
cp -X "$binary_dir/Diskey" "$app/Contents/MacOS/Diskey"
cp -X Diskey-Info.plist "$app/Contents/Info.plist"
codesign --force --sign - "$app"
open "$app"
