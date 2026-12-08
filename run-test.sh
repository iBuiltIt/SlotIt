#!/bin/sh
set -e

usage() {
  printf '%s\n' 'Usage: ./run-test.sh [--clean] [--test-workspace UUID]' \
    '  --clean  Delete the local test copy and open the first-launch choices.' \
    '  --test-workspace UUID  Open a disposable workspace in a separate iCloud zone.'
}

if [ "$#" -eq 1 ] && [ "$1" = --help ]; then
  usage
  exit 0
fi

reset=false
if [ "${1-}" = --clean ]; then
  reset=true
  shift
fi

if [ "$#" -ne 0 ] && { [ "$#" -ne 2 ] || [ "$1" != --test-workspace ]; }; then
  usage >&2
  exit 2
fi

cd "$(dirname "$0")"

development_team=${SLOTIT_DEVELOPMENT_TEAM:-}
if [ -z "$development_team" ] && [ -r private/apple-development-team ]; then
  development_team=$(cat private/apple-development-team)
fi
if [ -z "$development_team" ]; then
  printf '%s\n' 'Set your Apple Developer Team ID in private/apple-development-team or SLOTIT_DEVELOPMENT_TEAM.' >&2
  exit 1
fi

bundle_id=dev.slotit.KeyboardVerification
build_dir=.build/stefan-mac
xcodebuild -project SlotIt.xcodeproj -scheme SlotIt -configuration Debug -destination 'platform=macOS' \
  -derivedDataPath "$build_dir" -xcconfig Apps/SlotItDevelopment/OwnerPractice.xcconfig \
  "DEVELOPMENT_TEAM=$development_team" build

build_app="$PWD/$build_dir/Build/Products/Debug/SlotIt.app"
verification_dir=/private/tmp/slotit-keyboard-verification
mkdir -p "$verification_dir"
app_bundle="$verification_dir/SlotIt.app"
staging_dir=$(mktemp -d "$verification_dir/.staging.XXXXXX")
trap 'rm -rf "$staging_dir"' EXIT
trap 'exit 1' HUP INT TERM
staged_app="$staging_dir/SlotIt.app"

ditto "$build_app" "$staged_app"
built_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$staged_app/Contents/Info.plist")
if [ "$built_id" != "$bundle_id" ]; then
  printf '%s\n' 'The build did not produce the signed verification app.' >&2
  exit 1
fi
# Tell Launch Services to reread the bundle at the existing launch path.
touch -cm "$staged_app"
codesign --verify --strict "$staged_app"

swift -e '
import AppKit
import Darwin

let bundleID = CommandLine.arguments[1]
let stagedApp = CommandLine.arguments[2]
let installedApp = CommandLine.arguments[3]
for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleID) {
    if kill(app.processIdentifier, SIGKILL) != 0 && errno != ESRCH {
        perror("Could not stop SlotIt")
        exit(1)
    }
}
for _ in 0..<100 {
    if NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty { break }
    usleep(50_000)
}
guard NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty else {
    FileHandle.standardError.write(Data("SlotIt did not stop.\n".utf8))
    exit(1)
}

// Swap the old bundle into the staging directory for cleanup. On first launch,
// install only if the destination is still absent.
if renamex_np(stagedApp, installedApp, UInt32(RENAME_SWAP)) == 0 { exit(0) }
if errno == ENOENT && renamex_np(stagedApp, installedApp, UInt32(RENAME_EXCL)) == 0 { exit(0) }
perror("Could not replace the staged SlotIt app")
exit(1)
' "$bundle_id" "$staged_app" "$app_bundle"

if [ "$reset" = true ]; then
  set -- --reset-owner-practice "$@"
fi
if [ "$#" -gt 0 ]; then
  open "$app_bundle" --args "$@"
else
  open "$app_bundle"
fi
