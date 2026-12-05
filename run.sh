#!/bin/sh
set -e

usage() {
  printf '%s\n' 'Usage: ./run.sh' \
    '  Build and open the customer app for your private iCloud practice.' \
    '  To reset a practice with fake data, use ./run-test.sh --clean.'
}

if [ "$#" -ne 0 ]; then
  if [ "$#" -eq 1 ] && [ "$1" = --help ]; then
    usage
    exit 0
  fi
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

bundle_id=dev.slotit.SlotIt
build_dir=.build/customer-mac-signed
xcodebuild -project SlotIt.xcodeproj -scheme SlotIt -configuration Release -destination 'platform=macOS' \
  -derivedDataPath "$build_dir" -xcconfig Apps/SlotItCustomer/CustomerSync.xcconfig \
  "DEVELOPMENT_TEAM=$development_team" -allowProvisioningUpdates build

build_app="$PWD/$build_dir/Build/Products/Release/SlotIt.app"
built_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$build_app/Contents/Info.plist")
if [ "$built_id" != "$bundle_id" ]; then
  printf '%s\n' 'The build did not produce the customer app.' >&2
  exit 1
fi
codesign --verify --deep --strict "$build_app"
# Xcode uses development push signing for direct installs even with production CloudKit.
if ! codesign -d --entitlements :- "$build_app" 2>/dev/null | python3 -c '
import plistlib
import sys

try:
    entitlements = plistlib.loads(sys.stdin.buffer.read())
except plistlib.InvalidFileException:
    sys.exit(1)
sys.exit(not (
    entitlements.get("com.apple.developer.icloud-container-identifiers") == ["iCloud.dev.slotit.SlotIt"]
    and entitlements.get("com.apple.developer.icloud-container-environment") == "Production"
    and entitlements.get("com.apple.developer.aps-environment") in ("development", "production")
))
'; then
  printf '%s\n' 'SlotIt needs a profile signed for its production iCloud container.' >&2
  exit 1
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

launch_dir="$PWD/.build/customer-mac-launch"
mkdir -p "$launch_dir"
app_bundle="$launch_dir/SlotIt.app"
ditto "$build_app" "$app_bundle"
codesign --verify --strict "$app_bundle"
# Tell Launch Services to reread the bundle after an in-place build.
touch -cm "$app_bundle"
open "$app_bundle"
