#!/bin/zsh
set -euo pipefail
cd "${0:A:h}"
mkdir -p build
touch build/.metadata_never_index
cargo build --manifest-path rust/Cargo.toml --locked --release
app="$PWD/build/SnipCue.app"
work=$(mktemp -d "$PWD/build/.compile.XXXXXX")
trap 'rm -rf "$work"' EXIT
swiftc -swift-version 5 -O -parse-as-library -target arm64-apple-macosx15.0 \
  -I include Sources/*.swift Sources/Portable/*.swift rust/target/release/libsnipcue_core.a \
  -framework AppKit -framework SwiftUI -framework ScreenCaptureKit -framework AVKit \
  -framework AVFoundation -framework Vision -framework ServiceManagement \
  -framework Carbon -framework CoreText -framework Accelerate -framework UserNotifications \
  -framework VideoToolbox -o "$work/SnipCue"
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
if [[ -d "$app" ]]; then "$lsregister" -u "$app" || true; rm -rf "$app"; fi
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
mv "$work/SnipCue" "$app/Contents/MacOS/"
cp Info.plist "$app/Contents/"
cp Resources/AppIcon.icns "$app/Contents/Resources/"
codesign --force --sign "${CODE_SIGN_IDENTITY:--}" --timestamp=none "$app"
codesign --verify --strict --verbose=2 "$app"
"$lsregister" -u "$app" || true
echo "Built $app"
