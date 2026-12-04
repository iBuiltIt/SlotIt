# Build and test

## SlotIt for Mac

Open `SlotIt.xcodeproj` in Xcode and run the **SlotIt** scheme, or run the
following from the workspace root on a Mac with Xcode selected:

```sh
xcodebuild -project SlotIt.xcodeproj -scheme SlotIt -destination 'platform=macOS' -derivedDataPath .build/mac build
touch -cm .build/mac/Build/Products/Debug/SlotIt.app
open .build/mac/Build/Products/Debug/SlotIt.app
```

Run `./run.sh` to build and launch the regular Mac app with its current
data. The launcher updates the bundle timestamp so macOS rereads the icon
after an in-place build. Run `./run.sh --clean` to build and launch the
verification app with an empty practice. After the verification build
succeeds and is copied into place, the launcher permanently deletes that
app’s disposable practice and its migration backups.

The app targets macOS 14 and uses an ad-hoc signature for local development.
The SlotIt target compiles `Apps/SlotItMac/AppIcon.icon` into the app bundle.
The Icon Composer document uses the supplied 1024-pixel light and dark PNGs.
Its crop keeps the original outer border out of the system mask, and its
white backing fills transparent areas of the calendar and lettering. Xcode
generates the light icon fallback for older macOS versions.

**Help > SlotIt Help** opens the bundled manual. Xcode runs
`python3 tools/validate_manual.py` before bundling the source. Run it from
the workspace root to check manual edits on their own.

Run `swift test` for the shared domain and store tests. The tests use
temporary SQLite stores and fake clients. The Mac app uses a separate
local container.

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
practice. If Computer Use asks for approval while the owner is away,
continue independent implementation and automated checks and record
the native walkthrough as pending.

## SlotIt for iPhone

Open the workspace project in Xcode and select the shared **SlotIt iPhone**
scheme and an iPhone simulator. Enable **--fake-practice** in the scheme’s
Run arguments for the sample practice. On the first launch, Debug creates
three fake client profiles and 9 a.m. to 6 p.m. practice hours. The sample
practice keeps its bookings when you reopen the app. Its database is separate
from the normal local practice.

Run the booking test on an installed iPhone Simulator destination. Substitute
its identifier from `xcrun simctl list devices available`.

```sh
xcodebuild -project SlotIt.xcodeproj -scheme 'SlotIt iPhone' \
  -destination 'platform=iOS Simulator,id=SIMULATOR_ID' \
  -derivedDataPath .build/ios -parallel-testing-enabled NO test
```

The UI test selects a fresh verification database and a fixed practice date
on each run. It relaunches with the same database to check the saved visit.
The product iPhone bundle identifier is `dev.slotit.SlotIt.iOS`. A physical
device build needs an authorized Apple Development team and a profile for
that identifier. Follow the [development plan](ios-development-plan.md)
for signed iCloud checks using fake practices.

### Signed iCloud trial

Use the approved Apple Development team and the dedicated
`iCloud.dev.slotit.SlotItDevelopment` container. Pass
`-xcconfig Apps/SlotItDevelopment/DevelopmentSync.xcconfig` to both Debug
builds. For Mac use the **SlotIt** scheme and a `platform=macOS` destination.
The configuration keeps the isolated Mac identifier
`dev.slotit.KeyboardVerification`. For iPhone use **SlotIt iPhone** and
`platform=iOS,id=DEVICE_ID`. Verify the signed app's CloudKit entitlement,
Development environment and push entitlement on both platforms.

Launch the isolated Mac build with `--development-sync`. In the bottom bar
choose **Publish Sample Practice** after creating the Mac sample, then
wait for **Sync Now** to appear. Launch the signed iPhone build with
`--development-sync` and choose **Open iCloud Sample**. The phone keeps the
trial mode after relaunch.
Launch with `--fake-practice` to return to the independent phone sample.
Both samples stay in their own local directories.

To try iPhone-first setup, launch the signed iPhone development build with
`--development-setup-workspace WORKSPACE_UUID` and a fresh UUID. Choose
**Create Practice** and add fake records. Opening the same development
build again returns to this workspace. Launch with `--development-sync`
to return to the separate signed sample.
In **Settings**, choose **Connect to iCloud**. First publication requires
a development account with no existing cloud practice. If iCloud already
contains a practice, check that choosing to keep the iPhone practice leaves
its records intact. If you open the cloud practice, verify that both copies
remain available. An empty isolated Mac can use **Check iCloud Again** to
find a published practice.

For a foreground transfer check, book a dated solo visit on the Mac and
choose **Sync Now**. Open the same date on iPhone, use **Sync Now** if needed,
and check the visit. Edit that visit on iPhone, then verify its new time on
the Mac. Check offline, passive background, and cellular delivery separately.

For the radio-off check, install and launch the signed iPhone build while
the iPhone is online. Ask the owner to turn on Airplane Mode and turn off
Wi-Fi in Settings. Keep the iPhone attached by USB. Use Device Hub to view
and operate the iPhone while offline. Move a fake dated booking, restart
the app, and check that the same booking reopens with one queued change.
Ask the owner to reconnect. Confirm the exact iPhone change clears its
queue and appears on Mac, recording whether either device needed **Sync Now**.

For the client profile trial, launch both builds with
`--development-sync --sync-development-client-profiles`. Create or change a
fake profile in **Clients** on either device and check the same profile on the
other device. This trial sends profile revisions and dated solo bookings.

For the [name-and-phone walkthrough](ios-development-plan.md#next-task-for-shared-conflict-resolution),
use matching signed builds and a fresh fake practice with its own
development CloudKit control zone and local workspaces. Enable
`--sync-development-pricing` on both builds as well. After both devices
receive the original profile, relaunch the iPhone with
`--simulate-development-sync-offline` to save a local edit from the same
starting profile as the Mac. Relaunch without that flag to exchange the
edits. Check the merged card on both devices and save a follow-up edit.
Repeat with different changes to the phone and a name change on just one
device. Open **Review Profile Conflict**, save the phone choice and check
the exact name and phone on both cards.

For the one-time blackout trial, launch the Mac verification build with
`--development-sync --sync-development-blackouts`. Use **Block Time** to
save a one-time blackout over a future fake booking. Verify the booking
stays on the calendar and the iPhone receives the same blackout. Remove it
on the Mac and check that the phone receives the withdrawal. The iPhone
can receive both changes in the ordinary signed development sample.

For the attendance reminder trial, launch the Mac verification build with
`--development-sync --sync-development-attention`. Use the Session Log for
a completed fake dated solo visit that already synced and has no saved
outcome. Choose **Sleep Until** from **Needs Attention**, then **Wake Now**
from **All Sessions**. Verify both records reach the signed iPhone and the
visit stays in the same attendance state.

For the solo attendance conflict trial, launch both development builds with
`--development-sync --sync-development-solo-attendance`. Use a **No Charge**
fake client and a finished standalone booking that reached both devices after
publication. Open its Day actions. On iPhone choose **Attendance…** and record
**Attended (No Charge)**. On Mac record **No-show** from the visit’s context
menu. Make each edit before its device receives the other edit. Reconnect and
open **Review Attendance Conflict…** from either visit. Save one version and
check that both devices keep the booked time and the prepaid balance. Repeat
with the other device saving the final choice. Keep **Lock Time** unused for
this trial.

For the standalone No-show correction, add `--sync-development-clear-no-show`
to both signed builds’ solo attendance flags. Record **No-show** for a synced,
unchanged fake solo booking. After it syncs, use **Clear Attendance…** on
the other device. Verify that the booking time and session balance stay the
same and that the correction reaches the first device.

For the recurring-guest and upgrade trial, use a disposable fake practice
with one solo standing series and an unchanged original client profile.
Assign the price plan as part of creating that profile if the trial needs
prepaid credit. Launch the current builds with
`--development-sync --sync-development-recurring-guest`. On Mac, use
**History > Scheduled > Actions > Book This Visit** to book one original
occurrence and wait for it to sync.
Add one recurring **Guest** in **Planned Attendees** on the Mac booking.
To check an upgrade, first open the same practice in an older signed iPhone
build and queue a separate fake booking with `--simulate-development-sync-offline`.
After the guest syncs from Mac, reconnect the older app. Check that it asks
for an update and keeps the queued booking. Install the updated build and
verify that both bookings sync and **1 planned guest** appears on the linked
booking. [Signed result](status.md#current-focus)

For the paid attendance trial, add `--sync-development-paid-attendance` to
both signed builds’ solo attendance flags. Verify that both devices opened
the same fake practice and received the same finished standalone booking.
Once both devices have caught up, record a standalone personal purchase
on Mac. Wait for its acknowledgment and verify the available sessions on
iPhone before recording **Attended**. Check the same booking and session
count on both devices after sync. [Current trial status](status.md#paid-attendance-trial)

If the iPhone reports a sync failure before the purchase, add
`--capture-development-sync-failure` for the retry. The signed development
build can leave the latest failing step and numeric error codes in
`Library/Caches/SlotItDevelopmentSyncFailure.txt` in the phone app container.
The file holds no practice or account details and is cleared on each launch
with that flag. Copy it before relaunching.

For the signed pricing handoff, add `--sync-development-pricing` to both
development builds before sharing a rate. Open the same fake practice on
both devices. On the isolated Mac, **Share Pricing Settings** sends the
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

For the pricing conflict trial, open the existing fake practice with both
builds online first. Relaunch the signed iPhone with
`--simulate-development-sync-offline` in addition to the usual development
flags to hold only SlotIt's CloudKit connection. The app must already know
this account and practice. Save a fake rate on the iPhone and a different
rate on the Mac, then relaunch the iPhone without that flag. Open **Review
Pricing Conflict** in iPhone Settings or the Mac sync bar. Keep one complete
version and verify that both devices show it, preserve the original receipt
and attendance, and can make a verified backup. This simulates an app
connection failure without changing the iPhone's radio or iCloud settings.
Repeat with the same pricing change on both devices. The review should say
the settings match. Keep either version, make an ordinary pricing change,
and verify that the Mac's backup restores the exact choice and latest rate.

To check the Mac replacement preview, save the fake practice through
**File > Back Up Practice**. Choose **Review Restore Backup** in the bottom
bar and open the selected file. Verify the backup date, client and booking
counts, and the consequence shown for work missing from the backup. A live
development replacement retires the previous iCloud data zone and requires
the owner's explicit approval.

## Representative practice verification

Run the opt-in end-to-end SQLite scenario in Release for performance
measurements. It creates temporary fake practice stores and removes them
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
signed practice without the timing flag after the check.
