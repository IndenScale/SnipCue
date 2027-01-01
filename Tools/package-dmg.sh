#!/bin/zsh
set -eu
cd "${0:A:h}/.."

build_requested=false
if [[ "${1:-}" == "--build" ]]; then
  build_requested=true
  shift
fi
if (( $# > 1 )); then
  echo "Usage: Tools/package-dmg.sh [--build] [output.dmg]" >&2
  exit 2
fi
if $build_requested; then
  source_version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Info.plist)
  planned_output=${1:-build/release/SnipCue-${source_version}-macos-arm64.dmg}
  if [[ -e "$planned_output" ]]; then
    echo "Already exists: $planned_output" >&2
    exit 1
  fi
  ./build.sh
fi

app=build/SnipCue.app
if [[ ! -d "$app" ]]; then
  echo "Missing $app; run ./build.sh first." >&2
  exit 1
fi

plist="$app/Contents/Info.plist"
bundle_id=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$plist")
executable=$(/usr/libexec/PlistBuddy -c 'Print CFBundleExecutable' "$plist")
version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$plist")
if [[ "$bundle_id" != "com.indenscale.SnipCue" || "$executable" != "SnipCue" ]]; then
  echo "Unexpected app identity: $bundle_id / $executable" >&2
  exit 1
fi
if [[ $(lipo -archs "$app/Contents/MacOS/$executable") != "arm64" ]]; then
  echo "Expected an Apple silicon app." >&2
  exit 1
fi
codesign --verify --deep --strict "$app"

output=${1:-build/release/SnipCue-${version}-macos-arm64.dmg}
if [[ -e "$output" ]]; then
  echo "Already exists: $output" >&2
  exit 1
fi
mkdir -p "${output:h}"

stage=$(mktemp -d /tmp/snipcue-dmg.XXXXXX)
cleanup() { [[ ! -d "$stage" ]] || /bin/rm -r -- "$stage"; }
trap cleanup EXIT
chmod 755 "$stage"
ditto "$app" "$stage/SnipCue.app"
ln -s /Applications "$stage/Applications"
hdiutil create -quiet -volname SnipCue -srcfolder "$stage" -format UDZO "$output"
hdiutil verify "$output" >/dev/null
shasum -a 256 "$output"
