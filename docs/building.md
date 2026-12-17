# Build and test

Build from the repository root on a Mac with Xcode and Python 3. The
local build commands below were checked with Xcode 27.2.
Open `SlotIt.xcodeproj` and let Xcode resolve the Swift package dependencies.
The first dependency download needs internet access. The project builds
**SlotIt** for macOS 14 or later and **SlotIt iPhone** for iOS 17 or later.
Both builds bundle their own Help.

Start with a [local Mac build](#isolated-mac-walkthroughs) or the
[iPhone Simulator](#slotit-for-iphone). Use
[signed test builds](#try-the-shared-test-workspace) with fake records for
device and iCloud checks. Use [TestFlight](#testflight-updates) for private
owner updates. Signed builds require access to the Apple Developer team
and provisioning for the SlotIt bundle IDs and iCloud containers.
Customer builds require iCloud for setup and recovery. Local builds and
`--local-first` are development tools. Use the signed apps with the same
Apple Account for [offline and recovery checks](sync.md#signed-release-checks).

## Build storage

Use `python3 tools/build-cache.py` for command-line builds and tests. The
commands below reuse a directory under `.build/cache` for each build
configuration, with a shared Xcode dependency checkout. SwiftPM tests also
reuse their scratch directory.

After each managed build, the tool trims the oldest inactive caches toward
a 20 GiB budget. It keeps the latest build's output available for testing.
Archives, debug symbols, and backup exports are excluded from the budget.
The tool looks only at the caches it manages. For a manual cleanup, run
`python3 tools/build-cache.py prune`. Cleanup skips an active managed build.
Run `python3 -m unittest discover -s tools -p test_build_cache.py` to check
the cache tooling with disposable fixtures.

For a one-off build that needs its own directory, use
`python3 tools/build-cache.py scratch -- COMMAND`. The command receives
`SLOTIT_BUILD_SCRATCH` and can use it for its temporary build paths. The
tool removes the disposable output when the command exits and preserves
any archives, symbols, and backup exports there.

## SlotIt for Mac

For Mac verification, always use `dev.slotit.KeyboardVerification`. Stop
any running app with that bundle identifier before replacing or relaunching
it. This keeps local walkthroughs in the verification container and
preserves its Computer Use identity.

### Isolated Mac walkthroughs

In Xcode, set the Mac target’s Debug bundle identifier to
`dev.slotit.KeyboardVerification` before running. To build without changing
the project settings, run the following command.

```sh
python3 tools/build-cache.py xcode mac-verification -- \
  -project SlotIt.xcodeproj -scheme SlotIt -configuration Debug -destination 'platform=macOS' \
  PRODUCT_BUNDLE_IDENTIFIER=dev.slotit.KeyboardVerification build
```

Open `.build/cache/mac-verification/Build/Products/Debug/SlotIt.app` after
stopping the current verification instance. This build uses local storage
and needs no developer signing account. For a fresh local store, pass
`--local-verification-workspace <UUID>` to the Debug app. Use the same UUID
to reopen it. Use the signed launcher below for iCloud verification.

**Help > SlotIt Help** opens the bundled edition from `manual/mac/`.

## SlotIt for iPhone

In Xcode, select the **SlotIt iPhone** scheme and an iPhone Simulator, then
choose **Product → Run**. Enable `--fake-practice` under **Edit Scheme → Run
→ Arguments** to open the local sample with three fake clients. Its
database keeps bookings between launches. To compile without launching a
simulator, use the generic Simulator destination.

```sh
python3 tools/build-cache.py xcode iphone-simulator -- \
  -project SlotIt.xcodeproj -scheme 'SlotIt iPhone' -configuration Debug \
  -destination 'generic/platform=iOS Simulator' build
```

To run the booking test, replace `SIMULATOR_ID` with a device ID from
`xcrun simctl list devices available`.

```sh
python3 tools/build-cache.py xcode iphone-simulator -- \
  -project SlotIt.xcodeproj -scheme 'SlotIt iPhone' \
  -destination 'platform=iOS Simulator,id=SIMULATOR_ID' -parallel-testing-enabled NO test
```

**Menu > Settings > Help** opens the bundled edition from `manual/ios/`.
For manual-only work, follow the [Help generation guide](help.md#generate-help).

## Try the shared test workspace

Use the same Apple Account on both devices and fake clients. Connect and
unlock the approved iPhone. For one-time setup, use
`xcrun devicectl list devices` and save the iPhone’s UDID on a single line
in the Git-ignored `private/iphone-test-device`. Put the Apple Developer
Team ID in `private/apple-development-team` or set
`SLOTIT_DEVELOPMENT_TEAM`.

Run `./mac-test.sh` to build, verify, and open
`/private/tmp/slotit-keyboard-verification/SlotIt.app`. Run `./iphone-test.sh`
to build, install, and open **SlotIt Test** on the approved iPhone.

**SlotIt Test** uses `dev.slotit.SlotIt.iOS.Test` and can sit beside the
TestFlight app. Both test builds use the Development environment of
`iCloud.dev.slotit.SlotItDevelopment`. The TestFlight apps open the customer
workspace in the production container.

Use **Set Up SlotIt** on either device to create the shared workspace. A
fresh Mac offers **Sync Existing SlotIt Data**. A fresh iPhone opens the
existing test workspace. For destructive verification, use the same fresh
UUID on both devices to open a separate local workspace and development
iCloud zone.

```sh
workspace_id=$(uuidgen)
./mac-test.sh --test-workspace "$workspace_id"
./iphone-test.sh --test-workspace "$workspace_id"
```

To pass additional verification arguments, launch the installed test app
with `devicectl`.

```sh
xcrun devicectl device process launch --device "$(cat private/iphone-test-device)" --terminate-existing \
  -- dev.slotit.SlotIt.iOS.Test --test-workspace "$workspace_id"
```

- To test publishing local data in development, add `--local-first` to
  the scoped iPhone command. Create a local copy and a fake booking. In
  **Settings > Connect to iCloud**, check for data, upload your copy, and
  open it on the Mac. If the Mac already published a different copy, open
  that copy and use **Open This iPhone’s Data** to check that the original
  local data survived. Use the same arguments to reopen that local copy.
- For delivery, create a fake visit on one device and change its note,
  time or outcome on the other. Check foreground and passive delivery
  separately. Open online once, then add `--simulate-development-sync-offline`
  to the signed test app launch to hold SlotIt’s iCloud transport. The
  separate CloudKit identity lookup can still run. Reopen the same copy,
  confirm its pending edit, and relaunch without that argument to check
  delivery. With real network loss, restore connectivity while the app
  stays active and check automatic retry and **Sync Now**.
  For a real radio-off or cellular check, coordinate the phone’s network
  settings with the owner.
- For conflict checks, begin with both apps on the same saved revision.
  Hold one device offline, edit on both, then reconnect. Check the exact
  competing values, the booking hold or charge as applicable, and
  resolution on either device. See the [signed checks](sync.md#signed-release-checks)
  and [outstanding workflows](sync.md#outstanding-signed-workflows).
- For recovery, use **File > Back Up SlotIt Data…** on Mac and verify the
  backup. Make and sync a later change. Use **File > Restore Backup…** and
  **Restore on All Devices** in the disposable workspace. Reconnect the
  phone and check that both devices opened the backup. When testing
  unsent work, open **Review Sync Issues > Preserved Work…** on each
  device with earlier edits. Verify the exported text against the move,
  attendance and draft. Save a new edit, discard the listed work, and
  confirm the new edit survives. Use **Start Over…** only in the disposable
  workspace when checking erase and recovery.
- To simulate a fresh Mac, use `./mac-test.sh --clean --test-workspace UUID`
  with the same UUID. After verifying the new build, this removes the
  selected local copy and unsent edits. Running `./mac-test.sh` without
  arguments returns to the usual test workspace.

## TestFlight updates

Use the existing App Store Connect records and an account with upload
access. Set `build_number` to a new build number and
`SLOTIT_DEVELOPMENT_TEAM` to the team ID. These commands archive both apps
with **Release** and the customer iCloud configuration.

```sh
mkdir -p .build/testflight-mac .build/testflight

python3 tools/build-cache.py xcode mac-release -- \
  -project SlotIt.xcodeproj -scheme SlotIt -configuration Release \
  -destination 'generic/platform=macOS' \
  -xcconfig Apps/SlotItCustomer/CustomerSync.xcconfig \
  -archivePath ".build/testflight-mac/SlotIt-Mac-${build_number}.xcarchive" \
  "DEVELOPMENT_TEAM=$SLOTIT_DEVELOPMENT_TEAM" "CURRENT_PROJECT_VERSION=$build_number" \
  'ARCHS=arm64 x86_64' ONLY_ACTIVE_ARCH=NO -allowProvisioningUpdates archive

python3 tools/build-cache.py xcode iphone-release -- \
  -project SlotIt.xcodeproj -scheme 'SlotIt iPhone' -configuration Release \
  -destination 'generic/platform=iOS' \
  -xcconfig Apps/SlotItCustomer/CustomerSync.xcconfig \
  -archivePath ".build/testflight/SlotIt-${build_number}.xcarchive" \
  "DEVELOPMENT_TEAM=$SLOTIT_DEVELOPMENT_TEAM" "CURRENT_PROJECT_VERSION=$build_number" \
  -allowProvisioningUpdates archive
```

For the command-line upload, make an export options plist with the following
settings. They keep the build number you chose.

| Key | Value |
| --- | --- |
| `method` | `app-store-connect` |
| `destination` | `upload` |
| `testFlightInternalTestingOnly` | `true` for internal-only builds, `false` when approved for external testing (Boolean) |
| `iCloudContainerEnvironment` | `Production` |
| `manageAppVersionAndBuildNumber` | `false` (Boolean) |

Set `archive_path` to the `.xcarchive` and `export_options_plist` to the
plist. Run once per platform.

```sh
xcodebuild -exportArchive -archivePath "$archive_path" \
  -exportOptionsPlist "$export_options_plist" -allowProvisioningUpdates
```

Check the distribution signing log for production push and
`iCloud.dev.slotit.SlotIt`. Both customer archives declare
`ITSAppUsesNonExemptEncryption = false`. Revisit that answer if encryption
changes.

Use `PATH=/usr/bin:/bin:/usr/sbin:/sbin` for `xcodebuild -exportArchive`
if a Homebrew rsync on the path causes packaging to fail.

### Internal TestFlight for Mac

Upload the universal Mac archive to **SlotIt for Mac** (`dev.slotit.SlotIt`).
Verify a portable backup and stop the running copy before updating through
TestFlight. Reopen the same workspace. If TestFlight downloaded a second
app, verify the beta’s version, receipt, and signature before using it at
the established location.

### Internal TestFlight for iPhone

Upload the iPhone archive for `dev.slotit.SlotIt.iOS`. Assign both builds
manually to **Owner Verification** in App Store Connect. Update with
TestFlight and check that an existing fake visit kept its date, time, and
note. Verify an edit reaches the other platform.

### Private external TestFlight

Use the **External Testers** group on each app record for approved testers.
Add their addresses in App Store Connect. Fill in **Test Information** and
**What to Test**, then submit the external build to TestFlight App Review.
Use **Automatically notify testers** to send the invitations when Apple
approves the build. Ask testers to use fake records during the trial.
[Apple’s external testing guide](https://developer.apple.com/help/app-store-connect/test-a-beta-version/invite-external-testers/)

## Notarize a Mac distribution build

For direct distribution, archive **SlotIt** with **Release** and the
[customer iCloud configuration](../Apps/SlotItCustomer/CustomerSync.xcconfig).
Export from Xcode Organizer with **Developer ID Application** signing and
the hardened runtime. Verify the exported app retains its production
iCloud entitlements before packaging it in `SlotIt.dmg`. Submit the image
for notarization and staple the ticket.

```sh
xcrun notarytool submit SlotIt.dmg --keychain-profile "${APPLE_NOTARY_PROFILE:-machines-notary}" --wait
xcrun stapler staple SlotIt.dmg
xcrun stapler validate SlotIt.dmg
```

Check the exact stapled image with Gatekeeper. Test first launch and a
replacement with fake data.

## Release readiness

- Release 1 requires iCloud even for a Mac used alone. The owner declares
  Release 1 after the Developer ID-signed, notarized package passes
  clean-install, iCloud setup, offline reopening and replacement checks.
  Verify device protection and that an exported backup can be stored
  and restored. Retain a
  populated Release 1 database and verified export with fake records for
  future migration, backup, and sync checks. Add upgrade migrations
  for shipped databases.
- Before Release 1, finish the signed account isolation, delivery timing,
  mixed-build compatibility, and restore recovery checks, plus the
  iPhone readiness checks below.
- Before using real records, complete
  [signed sync and recovery acceptance](sync.md#signed-release-checks)
  and agree on delivery freshness and supported hardware with the owner.
  Schema promotion, external testing, and public release each require
  separate approval. Smoke-test the approved production environment
  with fake data.
- Verify iPhone workflows on supported hardware at the oldest supported
  iOS version and a current one. Check launch, search, Calendar, History,
  attendance, and Overview with [representative data](#representative-data-verification).
  Exercise spoken VoiceOver, Dynamic Type, touch equivalents, and
  returning from Help to an active workflow. Check About, version and
  build, notices, and icon in the release apps.

## Shared tests

Run `python3 tools/build-cache.py swift` for shared Swift checks. The two
peer acceptance batches use temporary stores and fake CloudKit transport.

```sh
bash tools/test-sync-acceptance.sh compatible
bash tools/test-sync-acceptance.sh conflicts
```

## Representative data verification

Use disposable SQLite stores and compare measurements from the same
configuration and workload.

```sh
SLOTIT_VERIFY_PRACTICE=1 python3 tools/build-cache.py swift -- -c release --filter verifyRepresentativePractice
```

For signed iPhone screen-load timing, attach the device console to a
**SlotIt Test** launch with `--local-verification-workspace UUID` and
`--measure-verification-loads`. Open Day, Clients, History and Year
Overview in a populated fake workspace. The console reports the time
from the start of the load until the view receives its data. Relaunch
without those arguments to return to the usual test workspace.
