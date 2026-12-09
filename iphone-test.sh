#!/bin/sh
set -e

usage() {
  printf '%s\n' 'Usage: ./iphone-test.sh [--test-workspace UUID]' \
    'Build, install, and open SlotIt Test on the iPhone saved in private/iphone-test-device.' \
    '  --test-workspace UUID  Open a disposable workspace in a separate iCloud zone.'
}

if [ "$#" -eq 1 ] && [ "$1" = --help ]; then
  usage
  exit 0
fi

if [ "$#" -ne 0 ] && { [ "$#" -ne 2 ] || [ "$1" != --test-workspace ]; }; then
  usage >&2
  exit 2
fi
if [ "$#" -eq 2 ] && { [ "${#2}" -ne 36 ] || ! printf '%s\n' "$2" | grep -Eq '^[[:xdigit:]]{8}(-[[:xdigit:]]{4}){3}-[[:xdigit:]]{12}$'; }; then
  printf '%s\n' 'Pass a workspace UUID from uuidgen.' >&2
  exit 2
fi

cd "$(dirname "$0")"

if [ ! -s private/iphone-test-device ]; then
  printf '%s\n' 'Save your test iPhone’s UDID from xcrun devicectl list devices in private/iphone-test-device.' >&2
  exit 1
fi
device_id=$(cat private/iphone-test-device)

development_team=${SLOTIT_DEVELOPMENT_TEAM:-}
if [ -z "$development_team" ] && [ -r private/apple-development-team ]; then
  development_team=$(cat private/apple-development-team)
fi
if [ -z "$development_team" ]; then
  printf '%s\n' 'Set your Apple Developer Team ID in private/apple-development-team or SLOTIT_DEVELOPMENT_TEAM.' >&2
  exit 1
fi

bundle_id=dev.slotit.SlotIt.iOS.Test
scratch_dir=$(mktemp -d)
trap 'rm -rf "$scratch_dir"' EXIT
trap 'exit 1' HUP INT TERM

find_installed_app() {
  if ! xcrun devicectl device info apps --device "$device_id" --bundle-id "$bundle_id" \
    --timeout 15 --quiet --json-output "$scratch_dir/apps.json"; then
    printf '%s\n' 'Could not reach the saved test iPhone. Connect and unlock it, then try again.' >&2
    return 1
  fi
}
find_installed_app

build_app="$scratch_dir/SlotIt.app"
python3 tools/build-cache.py xcode --stage-test-app "$build_app" iphone-test -- \
  -project SlotIt.xcodeproj -scheme 'SlotIt iPhone' -configuration Debug -destination "platform=iOS,id=$device_id" \
  -xcconfig Apps/SlotItDevelopment/OwnerPractice.xcconfig \
  "DEVELOPMENT_TEAM=$development_team" -allowProvisioningUpdates build

built_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$build_app/Info.plist")
if [ "$built_id" != "$bundle_id" ]; then
  printf '%s\n' 'The build did not produce SlotIt Test.' >&2
  exit 1
fi
codesign --verify --strict "$build_app"

# SlotIt Test and TestFlight both run an executable named SlotIt. Match the
# exact executable URL from the installed test bundle before signaling a PID.
test_app_processes() {
  xcrun devicectl device info processes --device "$device_id" --search "$test_app_executable" \
    --timeout 15 --quiet --json-output "$scratch_dir/processes.json" || return 1
  process_count=$(/usr/bin/plutil -extract result.runningProcesses raw -expect array "$scratch_dir/processes.json") || return 1
  index=0
  while [ "$index" -lt "$process_count" ]; do
    process_key="result.runningProcesses.$index"
    executable=$(/usr/bin/plutil -extract "$process_key.executable" raw -expect string "$scratch_dir/processes.json") || return 1
    if [ "$executable" = "$test_app_executable" ]; then
      /usr/bin/plutil -extract "$process_key.processIdentifier" raw -expect integer "$scratch_dir/processes.json" || return 1
    fi
    index=$((index + 1))
  done
}

find_installed_app
installed_count=$(/usr/bin/plutil -extract result.apps raw -expect array "$scratch_dir/apps.json")
if [ "$installed_count" -ne 0 ]; then
  installed_url=$(/usr/bin/plutil -extract result.apps.0.url raw -expect string "$scratch_dir/apps.json")
  test_app_executable="${installed_url%/}/SlotIt"
  process_ids=$(test_app_processes)
  if [ -n "$process_ids" ]; then
    for pid in $process_ids; do
      xcrun devicectl device process signal --device "$device_id" --pid "$pid" --signal SIGKILL --timeout 15
    done
    for attempt in 1 2 3 4 5; do
      process_ids=$(test_app_processes)
      [ -n "$process_ids" ] || break
      sleep 1
    done
    if [ -n "$process_ids" ]; then
      printf '%s\n' 'SlotIt Test did not stop on the iPhone.' >&2
      exit 1
    fi
  fi
fi

xcrun devicectl device install app --device "$device_id" --timeout 60 "$build_app"
if ! xcrun devicectl device process launch --device "$device_id" --timeout 15 --terminate-existing -- "$bundle_id" "$@"; then
  printf '%s\n' 'SlotIt Test was installed. Unlock the iPhone and rerun the script to open it.' >&2
  exit 1
fi
