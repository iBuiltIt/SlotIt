# Build and test

Open `SlotIt.xcodeproj` for either platform. Use **SlotIt** for Mac and
**SlotIt iPhone** for iPhone. Use Xcode for local checks, **SlotIt Test** for
signed checks with fake data, and TestFlight for owner updates.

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

The local Debug build targets macOS 14. For Mac verification, always use
`dev.slotit.KeyboardVerification`. Stop any running app with that bundle
identifier before replacing or relaunching it. This keeps local walkthroughs
in the verification container and preserves its Computer Use identity.

### Isolated Mac walkthroughs

In Xcode, override `PRODUCT_BUNDLE_IDENTIFIER` for the local Debug build or
build from the command line:

```sh
python3 tools/build-cache.py xcode mac-verification -- \
  -project SlotIt.xcodeproj -scheme SlotIt -configuration Debug -destination 'platform=macOS' \
  PRODUCT_BUNDLE_IDENTIFIER=dev.slotit.KeyboardVerification build
```

Open `.build/cache/mac-verification/Build/Products/Debug/SlotIt.app` after
stopping the current verification instance.
For a fresh local store, pass `--local-verification-workspace <UUID>` to
the Debug app. Use the same UUID to reopen it. Use the signed launcher
below for iCloud verification.

**Help > SlotIt Help** opens the bundled edition from `manual/mac/`.

## SlotIt for iPhone

Use the **SlotIt iPhone** scheme and an iPhone Simulator. Enable
`--fake-practice` in the scheme’s Run arguments to open the local sample
with three fake clients. Its database keeps bookings between launches.

Run the booking test on a simulator from `xcrun simctl list devices available`:

```sh
python3 tools/build-cache.py xcode iphone-simulator -- \
  -project SlotIt.xcodeproj -scheme 'SlotIt iPhone' \
  -destination 'platform=iOS Simulator,id=SIMULATOR_ID' -parallel-testing-enabled NO test
```

The app targets iOS 17. **Menu > Settings > Help** opens the bundled
edition from `manual/ios/`. For manual-only work, follow the
[Help generation guide](help.md#generate-help).

## Try the shared test workspace

Use the same Apple Account on both devices and fake clients. `./run-test.sh`
builds, verifies and opens the Mac app at the established verification
path. **SlotIt Test** on iPhone uses `dev.slotit.SlotIt.iOS.Test` and can
sit beside the TestFlight app. Both test builds use the Development
environment of `iCloud.dev.slotit.SlotItDevelopment`. Your TestFlight apps
open the customer workspace in the production container. Xcode signs the
test builds using the Apple Developer Team ID from the Git-ignored
`private/apple-development-team` or the `SLOTIT_DEVELOPMENT_TEAM` override.

Use the approved iPhone’s ID from `xcrun devicectl list devices`. Stop any
running **SlotIt Test** before installing the build. From the repository root:

```sh
python3 tools/build-cache.py xcode iphone-test -- -project SlotIt.xcodeproj -scheme 'SlotIt iPhone' \
  -configuration Debug -destination 'platform=iOS,id=DEVICE_ID' \
  -xcconfig Apps/SlotItDevelopment/OwnerPractice.xcconfig \
  "DEVELOPMENT_TEAM=${SLOTIT_DEVELOPMENT_TEAM:-$(cat private/apple-development-team)}" \
  -allowProvisioningUpdates build
xcrun devicectl device install app --device DEVICE_ID \
  .build/cache/iphone-test/Build/Products/Debug-iphoneos/SlotIt.app
```

Launch **SlotIt Test** on the phone. Use **Set Up SlotIt** on either
device to create the shared workspace. A fresh Mac offers **Sync Existing
SlotIt Data**. A fresh iPhone opens the existing test workspace. For
destructive verification, generate a fresh UUID and pass the same one
to both builds for a separate local workspace and development iCloud zone:

```sh
workspace_id=$(uuidgen)
./run-test.sh --test-workspace "$workspace_id"
xcrun devicectl device process launch --device DEVICE_ID --terminate-existing \
  -- dev.slotit.SlotIt.iOS.Test --test-workspace "$workspace_id"
```

- To check iPhone-first setup from local data, add `--local-first` to the
  scoped iPhone command. Create a local copy and a fake booking. In
  **Settings > Connect to iCloud**, check for data, upload your copy, and
  open it on the Mac. If the Mac already published a different copy, open
  that copy and use **Open This iPhone’s Data** to check that the original
  local data survived. Use the same arguments to reopen that local copy.
- For delivery, create a fake visit on one device and change its note,
  time or outcome on the other. Check foreground and passive delivery
  separately. Add `--simulate-development-sync-offline` to the iPhone
  launch to hold SlotIt’s iCloud transport. Reopen the same copy, confirm
  its pending edit, and relaunch without that argument to check delivery.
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
  unsent work, also check the discard choice and **Review Sync Issues >
  Preserved Work…** on iPhone. Use **Start Over…** only in the disposable
  workspace when checking erase and recovery.
- To simulate a fresh Mac, use `./run-test.sh --clean --test-workspace UUID`
  with the same UUID. After verifying the new build, this removes the
  selected local copy and unsent edits. Running `./run-test.sh` without
  arguments returns to the usual test workspace.

## TestFlight updates

Archive both apps with **Release** and
`Apps/SlotItCustomer/CustomerSync.xcconfig`. Use a new build number and
the existing App Store Connect records. For command-line archives, use the
`mac-release` or `iphone-release` cache and save archives under
`.build/testflight-mac` or `.build/testflight`, respectively. Export for
App Store Connect with `testFlightInternalTestingOnly = true` and
`iCloudContainerEnvironment = Production`. Check the distribution signing
log for production push and `iCloud.dev.slotit.SlotIt`. Both customer
archives declare `ITSAppUsesNonExemptEncryption = false`. Revisit that
answer if encryption changes.

Use `PATH=/usr/bin:/bin:/usr/sbin:/sbin` for `xcodebuild -exportArchive`
if a Homebrew rsync on the path causes packaging to fail.

### Internal TestFlight for Mac

Archive **SlotIt** for arm64 and x86_64 and upload to **SlotIt for Mac**
(`dev.slotit.SlotIt`). Verify a portable backup before replacing an existing
Mac app. Update through TestFlight and reopen the same workspace. If
TestFlight downloaded a second app, verify the beta’s version, receipt and
signature, stop the running copy and use the verified app at the established
location.

### Internal TestFlight for iPhone

Archive **SlotIt iPhone** for `dev.slotit.SlotIt.iOS`. Assign builds
manually to **Owner Verification** on both platforms. Update with
TestFlight and check that an existing fake visit kept its date, time and
note. Verify an edit reaches the other platform.

## Notarize a Mac distribution build

Use **Developer ID Application** signing and the hardened runtime for
the approved direct distribution package.

```sh
xcrun notarytool submit SlotIt.dmg --keychain-profile "${APPLE_NOTARY_PROFILE:-machines-notary}" --wait
xcrun stapler staple SlotIt.dmg
xcrun stapler validate SlotIt.dmg
```

Check the exact stapled image with Gatekeeper. Test first launch and a
replacement with fake data.

## Release readiness

- Release 1 is the local Mac app for real client records. The owner
  declares Release 1 after the Developer ID-signed, notarized package
  passes clean-install and replacement checks. Verify device protection
  and that an exported backup can be stored and restored. Retain a
  populated Release 1 database and verified export with fake records for
  future migration, backup, and first-sync checks. Add upgrade migrations
  for shipped databases.
- Before Release 1, finish the signed account isolation, delivery timing,
  mixed-build compatibility, and restore recovery checks, plus the
  iPhone readiness checks below.
- Before enabling iCloud for real records, complete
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
