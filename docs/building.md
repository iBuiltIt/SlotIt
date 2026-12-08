# Build and test

## SlotIt for Mac

Open `SlotIt.xcodeproj` in Xcode and run the **SlotIt** scheme, or run the
following from the workspace root on a Mac with Xcode selected:

```sh
xcodebuild -project SlotIt.xcodeproj -scheme SlotIt -destination 'platform=macOS' -derivedDataPath .build/mac build
touch -cm .build/mac/Build/Products/Debug/SlotIt.app
open .build/mac/Build/Products/Debug/SlotIt.app
```

The commands above open the regular local Mac app. `./run.sh` builds and
opens the [customer app](#customer-icloud-builds). Use `./run-test.sh` for
the signed fake-data workspace. Both launchers read the Apple Developer
Team ID from `private/apple-development-team`, a Git-ignored file containing
only the ID. Set `SLOTIT_DEVELOPMENT_TEAM` to override that selection.

The app targets macOS 14 and uses an ad-hoc signature for local development.
The SlotIt target compiles `Apps/SlotItMac/AppIcon.icon` into the app bundle.
The Icon Composer document uses the 1024-pixel light and dark artwork at
its prepared scale. The artwork fills the square canvas so macOS can
apply its icon shape. Xcode generates the light icon fallback for older
macOS versions. The customer Mac and iPhone targets use the same
purple artwork and larger wordmark. The owner-practice configuration
selects the separate purple **SlotIt Test** icon.

**Help > SlotIt Help** opens the bundled Mac manual from `manual/mac/`.
Xcode packages it during the **SlotIt** scheme. For manual-only work,
[generate Mac Help](help.md#generate-help) directly from the source.

Run `swift test` for the shared domain and store tests. The tests use
temporary SQLite stores and fake clients. The Mac app uses a separate
local container.

### Notarize a Mac distribution build

Sign the app with **Developer ID Application** and the hardened runtime.
This Mac stores Apple notarization credentials under the `machines-notary`
keychain profile, also used by SpentIt. On another Mac, set
`APPLE_NOTARY_PROFILE` to the local profile name.

```sh
xcrun notarytool submit SlotIt.dmg --keychain-profile "${APPLE_NOTARY_PROFILE:-machines-notary}" --wait
xcrun stapler staple SlotIt.dmg
xcrun stapler validate SlotIt.dmg
```

Check the exact stapled image with Gatekeeper, then install the app from it
and check first launch with a clean workspace and fake data.

### Isolated Mac walkthroughs

Keep the regular Mac app at `dev.slotit.SlotIt` and always build the
verification app with `dev.slotit.KeyboardVerification`. These bundle
identifiers stay fixed across features and rebuilds. The verification
sandbox keeps fake client data separate and the fixed identifier preserves
the app identity for Computer Use approvals.

Before replacing or relaunching SlotIt, terminate any running instance
with the same bundle identifier without warning or confirmation. Open the
rebuilt verification copy from the established test path so Launch
Services can resolve the same app on each run.

```sh
mkdir -p /private/tmp/slotit-keyboard-verification &&
  xcodebuild -project SlotIt.xcodeproj -scheme SlotIt -destination 'platform=macOS' \
    -derivedDataPath .build/mac-verification PRODUCT_BUNDLE_IDENTIFIER=dev.slotit.KeyboardVerification build &&
  ditto .build/mac-verification/Build/Products/Debug/SlotIt.app /private/tmp/slotit-keyboard-verification/SlotIt.app &&
  open /private/tmp/slotit-keyboard-verification/SlotIt.app
```

Use temporary fake stores for automated scenarios that need a fresh
workspace. Launch the Debug verification app with
`--local-verification-workspace <UUID>` to use a fresh store without
changing the usual verification workspace. Use the same UUID to reopen it.
If Computer Use asks for approval while the owner is away,
continue independent implementation and automated checks and record
the native walkthrough as pending.

## SlotIt for iPhone

Open the workspace project in Xcode and select the shared **SlotIt iPhone**
scheme and an iPhone simulator. Enable **--fake-practice** in the scheme’s
Run arguments for the sample workspace. On the first launch, Debug creates
three fake client profiles and 9 a.m. to 6 p.m. working hours. The sample
workspace keeps its bookings when you reopen the app. Its database is separate
from the normal local copy of SlotIt.

**Menu > Settings > Help** opens the bundled iPhone manual from `manual/ios/`.
Xcode packages it during the **SlotIt iPhone** scheme. For manual-only work,
[generate iPhone Help](help.md#generate-help) directly from the source.

Run the booking test on an installed iPhone Simulator destination. Substitute
its identifier from `xcrun simctl list devices available`.

```sh
xcodebuild -project SlotIt.xcodeproj -scheme 'SlotIt iPhone' \
  -destination 'platform=iOS Simulator,id=SIMULATOR_ID' \
  -derivedDataPath .build/ios -parallel-testing-enabled NO test
```

The UI test selects a fresh verification database and a fixed calendar date
on each run. It relaunches with the same database to check the saved visit.
The product iPhone bundle identifier is `dev.slotit.SlotIt.iOS`. A physical
device build needs an authorized Apple Development team and a profile for
that identifier. Follow the [development plan](ios-development-plan.md)
for signed iCloud checks using workspaces with fake data.

### Customer iCloud builds

Use `Apps/SlotItCustomer/CustomerSync.xcconfig` with the **Release**
configuration for customer builds and archives of both targets. The
customer bundle identifiers remain `dev.slotit.SlotIt` and
`dev.slotit.SlotIt.iOS`. Both need profiles that authorize the production
`iCloud.dev.slotit.SlotIt` container. Xcode signs direct installs with the
development push entitlement. Distribution archives need the production
push entitlement. `./run.sh` builds the Mac app and checks its signed
container, CloudKit environment, and push entitlement before launch. It
keeps the existing Mac SlotIt data files. The customer launcher has no clean
mode.

Before installing a matching customer build on a phone, check its signed
profile for the same container and Production environment. Install it in
place if SlotIt is already installed. SlotIt Test can share the phone with
the customer app. Use a simulator or a separate device for the generic
development build, which uses the customer iPhone app identifier. Production
schema deployment requires separate owner approval.

### Internal TestFlight for iPhone

Archive **SlotIt iPhone** with the customer Release configuration and a
new build number. Use the App Store Connect record for `dev.slotit.SlotIt.iOS`.
For an internal-only upload, set `testFlightInternalTestingOnly` to `true`
and `iCloudContainerEnvironment` to `Production` in the App Store Connect
export options. Verify production push and the customer iCloud container in
the distribution signing log. Run `xcodebuild -exportArchive` with
`PATH=/usr/bin:/bin:/usr/sbin:/sbin` if Homebrew rsync is on the path.
Its child process can reject the system rsync extended-attributes option
while Xcode packages the archive.

Customer archives carry `ITSAppUsesNonExemptEncryption = false` for both
platforms. Revisit the export declaration if SlotIt or a dependency changes
how it uses encryption.

For a data-retention check, assign builds manually. Save a fake visit on
the first TestFlight build and verify it reaches the customer Mac app before
assigning the second build. Update through TestFlight without removing
SlotIt. Reopen the visit and check that the date and time match.

### Internal TestFlight for Mac

Archive **SlotIt** with the customer Release configuration for arm64 and
x86_64. Upload to the separate **SlotIt for Mac** record for
`dev.slotit.SlotIt`, using the same internal-only export options as iPhone.
Install through Apple's Mac TestFlight app. The Mac and iPhone records share
the production CloudKit container through their signed entitlements.

Before replacing a directly installed Mac copy, verify a portable backup and
open the fake visit in the existing workspace. TestFlight may download a
second bundle to Applications. Verify the downloaded version, receipt and
signature, then stop the running app, keep the earlier bundle separately,
and put the verified beta at the original app path. Reopen the visit, save a
fake note on Mac, and compare the note and visit time on iPhone.

### Try the shared test workspace

Use fake clients and the same Apple Account on both devices. `./run-test.sh`
opens the test workspace on Mac. The launcher verifies a fresh app bundle
before replacing the copy at the verification path. The matching **SlotIt Test**
iPhone app has its own app identifier, `dev.slotit.SlotIt.iOS.Test`, and a
purple calendar icon.
Its profile authorizes `iCloud.dev.slotit.SlotItDevelopment` in the Development
environment. It can be installed alongside the live **SlotIt** app.

Choose **Set Up SlotIt** on the first device if there is no shared test
workspace. SlotIt Test finds and opens an existing shared test workspace on
iPhone. A fresh Mac asks how to use it.

Use the connected iPhone’s ID from `xcrun devicectl list devices`. The build
uses the same local signing configuration as the Mac launchers. From the
workspace root:

```sh
xcodebuild -project SlotIt.xcodeproj -scheme 'SlotIt iPhone' \
  -configuration Debug -destination 'platform=iOS,id=DEVICE_ID' \
  -derivedDataPath .build/stefan-iphone -xcconfig Apps/SlotItDevelopment/OwnerPractice.xcconfig \
  "DEVELOPMENT_TEAM=${SLOTIT_DEVELOPMENT_TEAM:-$(cat private/apple-development-team)}" \
  -allowProvisioningUpdates build
xcrun devicectl device install app --device DEVICE_ID \
  .build/stefan-iphone/Build/Products/Debug-iphoneos/SlotIt.app
```

To simulate replacing the iPhone, delete **SlotIt Test**, repeat the install
command, and tap **SlotIt Test**. To simulate replacing the Mac,
run `./run-test.sh --clean`. After a successful build it deletes the local Mac
copy of the shared workspace, including any unsent local edits. At the setup
screen, choose **Sync Existing SlotIt Data** to reopen the same bookings, or
**Restore Backup…** to review a backup before syncing. **Start Over…**
warns that the current shared workspace will be erased. **Erase SlotIt Data on
All Devices** replaces it with an empty copy of SlotIt and discards old unsent
work when the other device next syncs.

Use **File > Back Up SlotIt Data…** on Mac, sync a subsequent change, and
leave another edit pending on the offline iPhone. On Mac choose
**File > Restore Backup…**, preview the backup, and
select **Discard unsent changes and drafts from before this restore** if
you want both devices to discard that work. Choose **Restore on All Devices**.
Reconnect the iPhone. It opens the restored data before sending any
more edits. With the discard option off, use **Menu > Review Sync Issues >
Preserved Work…** on iPhone to see the edits and drafts it kept separately.

### Signed iCloud trial

Use the approved Apple Development team and the dedicated
`iCloud.dev.slotit.SlotItDevelopment` container. Pass
`-xcconfig Apps/SlotItDevelopment/DevelopmentSync.xcconfig` to both Debug
builds. For Mac use the **SlotIt** scheme and a `platform=macOS` destination.
The configuration keeps the isolated Mac identifier
`dev.slotit.KeyboardVerification`. For iPhone use **SlotIt iPhone** and
`platform=iOS,id=DEVICE_ID`. Verify the signed app's CloudKit entitlement,
Development environment and push entitlement on both platforms.
Use `--development-sync` for the normal connected workspace. Per-record
arguments in earlier signed trial evidence are specific to those trials.

Launch the isolated Mac build with `--development-sync`. After creating
the Mac sample, choose **File > Connect to iCloud…** and confirm
**Publish Sample Data**. In **Settings > iCloud**, wait for sync to finish. Launch the signed iPhone build with
`--development-sync` and choose **Open iCloud Sample**. The phone keeps the
trial mode after relaunch.
Launch with `--fake-practice` to return to the independent phone sample.
Both samples stay in their own local directories.

To try iPhone-first setup, launch the signed iPhone development build with
`--development-setup-workspace WORKSPACE_UUID` and a fresh UUID. Choose
**Set Up SlotIt** and add fake records. Opening the same development
build again returns to this workspace. Launch with `--development-sync`
to return to the separate signed sample.
In **Settings**, choose **Connect to iCloud**. First publication requires
a development account with no existing copy in iCloud. If iCloud already
already holds SlotIt data, check that keeping the iPhone’s data leaves
its records intact. If you open the copy in iCloud, verify that both copies
remain available. An empty isolated Mac can use **Check iCloud Again** to
find the uploaded data.

For a foreground transfer check, book a dated solo visit on the Mac and
choose **Settings > iCloud > Sync Now**. Open the same date on iPhone and check the visit.
If needed, use **Menu > Settings > iCloud > Sync Now**. Edit that visit on
iPhone, then verify its new time on the Mac. Check offline, passive background, and cellular delivery separately.

For the radio-off check, install and launch the signed iPhone build while
the iPhone is online. Ask the owner to turn on Airplane Mode and turn off
Wi-Fi in Settings. Keep the iPhone attached by USB. Use Device Hub to view
and operate the iPhone while offline. Move a fake dated booking, restart
the app, and check that the same booking reopens with one queued change.
Ask the owner to reconnect. Confirm the exact iPhone change clears its
queue and appears on Mac, recording whether either device needed **Sync Now**.

For the client profile trial, create or change a fake profile in **Clients**
on either device and check the same profile on the other device.

For the [name-and-phone walkthrough](ios-development-plan.md#next-task-for-shared-conflict-resolution),
use matching signed builds and a fresh test workspace with its own
development CloudKit control zone and local workspaces. After both devices
receive the original profile, relaunch the iPhone with
`--simulate-development-sync-offline` to save a local edit from the same
starting profile as the Mac. Relaunch without that flag to exchange the
edits. Check the merged card on both devices and save a follow-up edit.
Repeat with different changes to the phone and a name change on just one
device. On iPhone, open **Menu > Review Sync Issues**. On Mac, select
**Review Sync Issues** beside **Overview**. Select the client’s profile changes. Save the phone choice in **Review Profile Conflict** and
compare the name and phone on both cards.

For the one-time blackout trial, use **Block Time** on the Mac to save
a one-time blackout over a future fake booking. Verify the booking
stays on the calendar and the iPhone receives the same blackout. Remove it
on the Mac and check that the phone receives the withdrawal. The iPhone
can receive both changes in the ordinary signed development sample.

For the attendance reminder trial, use the Session Log for a completed
fake dated solo visit that already synced and has no saved
outcome. Choose **Sleep Until** from **Needs Attention**, then **Wake Now**
from **All Sessions**. Verify both records reach the signed iPhone and the
visit stays in the same attendance state.

For the solo attendance conflict trial, use a **No Charge** fake client
and a finished standalone booking that reached both devices after
publication. Open its Day actions. On iPhone choose **Attendance…** and record
**Attended (No Charge)**. On Mac record **No-show** from the visit’s context
menu. Make each edit before its device receives the other edit. Reconnect and
open **Review Attendance Conflict…** from either visit. Save one version and
check that both devices keep the booked time and the prepaid balance. Repeat
with the other device saving the final choice. Keep **Lock Time** unused for
this trial.

For the standalone No-show correction, record **No-show** for a synced,
unchanged fake solo booking. After it syncs, use **Clear Attendance…** on
the other device. Verify that the booking time and session balance stay the
same and that the correction reaches the first device.

For the recurring-guest and upgrade trial, use a disposable workspace with fake data
with one solo standing series and an unchanged original client profile.
Assign the price plan as part of creating that profile if the trial needs
prepaid credit. On Mac, use
**History > Scheduled > Actions > Book This Visit** to book one original
occurrence and wait for it to sync.
Add one recurring **Guest** in **Planned Attendees** on the Mac booking.
To check an upgrade, first open the same workspace in an older signed iPhone
build and queue a separate fake booking with `--simulate-development-sync-offline`.
After the guest syncs from Mac, reconnect the older app. Check that it asks
for an update and keeps the queued booking. Install the updated build and
verify that both bookings sync and **1 planned guest** appears on the linked
booking. [Signed result](status.md#current-focus)

For the paid attendance trial, verify that both devices opened
the same workspace with fake data and received the same finished standalone booking.
Once both devices have caught up, record a standalone personal purchase
on Mac. Wait for its acknowledgment and verify the available sessions on
iPhone before recording **Attended**. Check the same booking and session
count on both devices after sync. [Current trial status](status.md#paid-attendance-trial)

If the iPhone reports a sync failure before the purchase, add
`--capture-development-sync-failure` for the retry. The signed development
build can leave the latest failing step and numeric error codes in
`Library/Caches/SlotItDevelopmentSyncFailure.txt` in the phone app container.
The file holds no SlotIt data or Apple Account details and is cleared on each launch
with that flag. Copy it before relaunching.

For the signed pricing handoff, open the same workspace with fake data on both devices.
On the isolated Mac, **Share Pricing Settings** sends the
exact current pending price after verifying the active generation. On iPhone,
check that the saved client profile changes and booking remain intact, and
that the pricing wait clears after the setting arrives.
After sharing the previously saved rate, use **Save Pricing** in Mac Settings
for a later rate change. **Undo Edit Pricing** sends a new revision that
restores the earlier rate. Check both arrivals on the iPhone.
On the iPhone, use **Settings > Pricing** to save a fake change, then return
to Settings to undo it. Verify each change on the Mac. Open an unsaved iPhone
draft and send a later Mac price. Verify that the phone keeps its draft and
disables Save until the owner chooses to reload.

For the pricing conflict trial, open the existing test workspace on both
builds online first. Relaunch the signed iPhone with
`--simulate-development-sync-offline` to hold SlotIt's CloudKit connection.
The app must already know
this Apple Account and its SlotIt data. Save a fake rate on the iPhone and a different
rate on the Mac, then relaunch the iPhone without that flag. Open **Review
Pricing Conflict** from **Review Sync Issues** on either device. Keep one
complete version and verify that both devices show it, preserve the original receipt
and attendance, and can make a verified backup. This simulates an app
connection failure without changing the iPhone's radio or iCloud settings.
Repeat with the same pricing change on both devices. The review should say
the settings match. Keep either version, make an ordinary pricing change,
and verify that the Mac's backup restores the exact choice and latest rate.

To check the Mac replacement preview, save the workspace with fake data through
**File > Back Up SlotIt Data**. Choose **Review Restore Backup** in the bottom
bar and open the selected file. Verify the backup date, client and booking
counts, and the consequence shown for work missing from the backup. A live
development replacement retires the previous iCloud data zone and requires
the owner's explicit approval.

## Representative data verification

Run the opt-in end-to-end SQLite scenario in Release for performance
measurements. It creates temporary stores with fake data and removes them
after the run.

```sh
SLOTIT_VERIFY_PRACTICE=1 swift test -c release --filter verifyRepresentativePractice
```

Run without `--filter` to include the full package suite. Keep Release and
Debug timings separate. The benchmark prints warm read times, record counts,
and the size of the recovered SQLite file.

For signed iPhone screen-load timing, attach the device console to a Debug
launch with `--fake-practice --local-verification-workspace <UUID>
--measure-verification-loads`. Use the populated fake workspace, then open
Day, Clients, a client’s History, and Year Overview. The console logs the
screen name and elapsed time from the start of the load until its data reaches
the view. Use Device Hub to verify the displayed result. Relaunch the regular
signed workspace without the timing flag after the check.
