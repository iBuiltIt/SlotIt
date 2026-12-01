#!/bin/sh
set -e

usage() {
  printf '%s\n' 'Usage: ./run.sh [--clean]' \
    '  --clean  Permanently delete the regular Mac build’s local data before building.'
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

if [ "${1-}" = --clean ]; then
  rm -rf "${HOME:?}/Library/Containers/$bundle_id/Data/Library/Application Support/SlotIt"
fi

xcodebuild -project SlotIt.xcodeproj -scheme SlotIt \
  -destination 'platform=macOS' -derivedDataPath .build/mac build

app_bundle="$PWD/.build/mac/Build/Products/Debug/SlotIt.app"
# Tell Launch Services to reread the bundle after an in-place Xcode build.
touch -cm "$app_bundle"
open "$app_bundle"
