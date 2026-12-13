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
# Stage the bundle outside iCloud Drive, in a stable folder: System Settings does not keep
# privacy grants such as Full Disk Access for apps inside the temporary directory.
app="${DISKEY_APP_DIR:-$HOME/Applications}/Diskey.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp -X "$binary_dir/Diskey" "$app/Contents/MacOS/Diskey"
cp -X "$binary_dir/DiskeyNativeBridge" "$app/Contents/MacOS/DiskeyNativeBridge"
cp -X target/release/diskey-engine "$app/Contents/MacOS/diskey-engine"
cp -X Diskey-Info.plist "$app/Contents/Info.plist"
cp -X Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
# macOS ties privacy permissions to the signing identity; ad hoc signatures change with every build.
identity="${DISKEY_SIGN_IDENTITY:-}"
if [ -z "$identity" ]; then
    identity=$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Apple Development: [^"]*\)".*/\1/p' | head -n 1)
fi
if [ -z "$identity" ]; then
    identity=-
    echo 'No signing certificate found; using an ad hoc signature. Privacy permissions will reset on each build.' >&2
fi
codesign --force --sign "$identity" "$app/Contents/MacOS/DiskeyNativeBridge"
codesign --force --sign "$identity" "$app/Contents/MacOS/diskey-engine"
codesign --force --sign "$identity" "$app"
open "$app"
