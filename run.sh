#!/bin/sh
set -e

usage() {
  printf '%s\n' 'Usage: ./run.sh [--clean]' \
    '  --clean  Build the verification app and reset its disposable practice.'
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

bundle_id=dev.slotit.SlotIt
build_dir=.build/mac
if [ "${1-}" = --clean ]; then
  bundle_id=dev.slotit.KeyboardVerification
  build_dir=.build/mac-verification
fi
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

xcodebuild -project SlotIt.xcodeproj -scheme SlotIt -destination 'platform=macOS' \
  -derivedDataPath "$build_dir" "PRODUCT_BUNDLE_IDENTIFIER=$bundle_id" build

app_bundle="$PWD/$build_dir/Build/Products/Debug/SlotIt.app"
if [ "${1-}" = --clean ]; then
  built_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app_bundle/Contents/Info.plist")
  if [ "$built_id" != dev.slotit.KeyboardVerification ]; then
    printf '%s\n' 'The build did not produce the verification app.' >&2
    exit 1
  fi
  verification_dir=/private/tmp/slotit-keyboard-verification
  mkdir -p "$verification_dir"
  ditto "$app_bundle" "$verification_dir/SlotIt.app"
  app_bundle="$verification_dir/SlotIt.app"
  rm -rf "${HOME:?}/Library/Containers/dev.slotit.KeyboardVerification/Data/Library/Application Support/SlotIt"
fi
# Tell Launch Services to reread the bundle after an in-place Xcode build.
touch -cm "$app_bundle"
open "$app_bundle"
