#!/bin/sh
set -e

usage() {
  printf '%s\n' 'Usage: ./run-test.sh [--clean]' \
    '  --clean  Delete the local test copy and open the first-launch choices.'
}

if [ "$#" -gt 1 ]; then
  usage >&2
  exit 2
fi

case "${1-}" in
  ''|--clean) ;;
  --help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac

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
if ! swift -e '
import AppKit
import Darwin

let bundleID = CommandLine.arguments[1]
for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleID) {
    if kill(app.processIdentifier, SIGKILL) != 0 && errno != ESRCH { exit(1) }
}
for _ in 0..<100 {
    if NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty { exit(0) }
    usleep(50_000)
}
exit(1)
' "$bundle_id"; then
  printf '%s\n' 'Could not stop SlotIt.' >&2
  exit 1
fi

xcodebuild -project SlotIt.xcodeproj -scheme SlotIt -configuration Debug -destination 'platform=macOS' \
  -derivedDataPath "$build_dir" -xcconfig Apps/SlotItDevelopment/OwnerPractice.xcconfig \
  "DEVELOPMENT_TEAM=$development_team" build

build_app="$PWD/$build_dir/Build/Products/Debug/SlotIt.app"
built_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$build_app/Contents/Info.plist")
if [ "$built_id" != "$bundle_id" ]; then
  printf '%s\n' 'The build did not produce the signed verification app.' >&2
  exit 1
fi
verification_dir=/private/tmp/slotit-keyboard-verification
mkdir -p "$verification_dir"
app_bundle="$verification_dir/SlotIt.app"
ditto "$build_app" "$app_bundle"
codesign --verify --strict "$app_bundle"
# Tell Launch Services to reread the bundle after an in-place Xcode build.
touch -cm "$app_bundle"
if [ "${1-}" = --clean ]; then
  open "$app_bundle" --args --reset-owner-practice
else
  open "$app_bundle"
fi
