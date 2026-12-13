#!/bin/sh
set -eu

cd "$(dirname "$0")"
# Keep build products local and cap the compiler jobs for Macs with 8 GB of RAM.
mkdir -p .build/module-cache
export CLANG_MODULE_CACHE_PATH="$PWD/.build/module-cache"
if [ -n "${DISKEY_SWIFT_SDK:-}" ]; then
    set -- --sdk "$DISKEY_SWIFT_SDK"
else
    set --
    diskey_probe='import SwiftUI; struct Probe: View { @State var value = false; var body: some View { Text("Probe") } }'
    if ! printf '%s\n' "$diskey_probe" | xcrun swiftc -typecheck - >/dev/null 2>&1; then
        diskey_sdk_root="$(dirname "$(xcrun --show-sdk-path)")"
        diskey_sdk=""
        for diskey_candidate in "$diskey_sdk_root"/MacOSX*.sdk; do
            if printf '%s\n' "$diskey_probe" | xcrun swiftc -sdk "$diskey_candidate" -typecheck - >/dev/null 2>&1; then
                diskey_sdk="$diskey_candidate"
            fi
        done
        if [ -z "$diskey_sdk" ]; then
            echo 'No installed SDK can compile SwiftUI. Select a complete Xcode toolchain or set DISKEY_SWIFT_SDK.' >&2
            exit 1
        fi
        echo "Using compatible SwiftUI SDK: $diskey_sdk"
        set -- --sdk "$diskey_sdk"
    fi
fi
swift build --disable-sandbox --jobs 2 "$@"
CARGO_HOME="${CARGO_HOME:-$PWD/.cargo-cache}" cargo build --release --locked --bin diskey-engine
binary_dir="$(swift build --disable-sandbox --show-bin-path "$@")"
# Stage the launchable bundle outside iCloud Drive so it stays locally signed.
app="$(getconf DARWIN_USER_TEMP_DIR)Diskey-local/Diskey.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp -X "$binary_dir/Diskey" "$app/Contents/MacOS/Diskey"
cp -X "$binary_dir/DiskeyNativeBridge" "$app/Contents/MacOS/DiskeyNativeBridge"
cp -X target/release/diskey-engine "$app/Contents/MacOS/diskey-engine"
cp -X Diskey-Info.plist "$app/Contents/Info.plist"
cp -X Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$app/Contents/MacOS/DiskeyNativeBridge"
codesign --force --sign - "$app/Contents/MacOS/diskey-engine"
codesign --force --sign - "$app"
open "$app"
