# Handoff — SlotIt proof of concept

**Historical Phase A handoff.** The screen order, commands, and proposed next steps describe the November 7 prototype session. The later [November 8 handoff](PoC-handoff-2026-11-08.md) and [Phase A findings](PoC-findings.md) record what followed. For active work, see [current project status](status.md).

Date: 2026-11-07, end of the device session. Disposable prototype only.

This session used fake label Stefan and development container `iCloud.dev.slotit.SlotItPoC`, zone `SlotItPoC`.

The Mac stays online. Stefan uses this Mac for other work, and this chat dies when the Mac loses its network. To cut the phone off, turn Wi-Fi off. Airplane mode left Wi-Fi connected, so the phone could still reach iCloud during every "offline" step below.

## State at the end of the November 7 session

Both apps were left running with the selection change installed.

- Mac app: `~/Applications/SlotItPoCMac.app`. It was relaunched at about 17:21. Process 79122 was that build. Quit and replace that copy after the next Mac build. Launching the signed app from `/tmp` can trap.
- Phone: Stefan’s iPhone, iPhone 13, iOS 27.0.1, UDID `00008110-00022C690E22401E`. Last install was `SlotItPoCIOS.app` at container `4008DC4E-CB4A-47A1-BDD5-35860873FC93`. Bundle id `dev.slotit.SlotItPoC` on both devices. Team `G9HR7CMPD5`. Signing identity Apple Development: Stefan Wessels (DAK9Y45YVH).
- Live Mac store: `~/Library/Containers/dev.slotit.SlotItPoC/Data/Library/Application Support/SlotItPoC/practice.sqlite`. The old `dev.slotit.SlotItPoC.mac` container is not the live practice.
- Phone store: app data container `dev.slotit.SlotItPoC`, same relative path. Copy it with `devicectl device copy from`.
- A `boot-log.txt` beside that sqlite records launch, engine fetch counts, and records the direct zone read imported. It is a prototype diagnostic, not a product log.
- Derived data: `/tmp/slotit-mac-device` and `/tmp/slotit-ios-device`.
- Xcode 27.2. `swift test` at 15:29 was 38 cases, 0 failures. One later test, `testDefaultZoneEngineStateDoesNotCountAsTheCustomZone`, passed alone. The full suite was not run again after the launch-fetch workaround or the selection mark.

Tomorrow, before any new edit: look at both screens. Expect balance −1, three rows, and the ledger conflict line below. If the phone is missing a row, relaunch it. The launch path reads the whole zone and imports records the engine skipped.

## Screen order

Rows sort by appointment id. Top to bottom:

1. `439D7804-3170-417F-A36E-17A413491B77` — appointment C, 15:00 for 90 minutes. New. Mac marked attended (`1D8EE658-2B4C-419A-B3DE-46E1D410A6A4`). Phone marked no-show (`67A3B3F5-1F07-482A-B178-049E6D417EB1`). Ledger conflict. This appointment adds 0 to the balance.
2. `5E4CBDB5-F201-4AAB-8DCB-A998B326F971` — appointment A, now 16:00 confirmed. Create `EB7DE39E-2B22-45EF-AE2C-F466C0359E7F` at 15:00, move to 12:00 `77131C6C-23F8-415A-93A4-65F6957F4544`, move to 16:00 `DD9265AB-9C6C-49B6-B334-BFF5F70FDE28`, cancel `53A58C34-EEF1-4373-8601-E1A8FEEA8127`, resolve `472BC040-B5ED-4585-9DB6-CC9956611F18`. The resolve names the cancel and the 16:00 move and chooses the move.
3. `CFC6B023-06D3-48A9-83E3-DC5E1A6636CF` — appointment B, 15:00 for 90 minutes. Create `88D8C54C-5B22-4C27-AF60-9E2A10AEBD8F`. Two attended marks with the same key `appt:CFC6B023-06D3-48A9-83E3-DC5E1A6636CF:reason:attended`. Kept `837BAB22-CDB4-4D37-BFC7-A0DEB8FD5872`. Suppressed `6D6F3D93-EB06-4FF4-94E0-0552C6BEB79E`. Contribution −1.

"Overlap" on every row is because each appointment lasts 90 minutes, so 15:00 runs into 16:00. Balance on both screens was −1 after the last sync. The phone showed:

`Ledger 439D7804-3170-417F-A36E-17A413491B77 needs a choice`

The Mac store has the same two marks for C. Its window should show that line. It was not re-read after the last phone screenshot.

A tapped row stays blue and starts with `Selected —`. On a fresh launch the first row is selected when nothing else is. The 16:00 row was selected on the phone at one point because it had been tapped. Do not assume the blue row is the new appointment.

## Device script

| Step | Result |
| --- | --- |
| 1. Mac creates A, phone shows it | Passed. The phone first fetched only `_defaultZone_` and showed nothing. After the zone was registered before automatic sync, the phone showed Stefan 15:00 confirmed. |
| 2. Phone moves A to 12:00, Mac shows it | Passed. Same appointment id, predecessors are only the create, no conflict. |
| 3. Concurrent 16:00 move and cancel, then resolve | The saved ops do not name each other. Both devices reached "Stefan conflict 12:00 and 16:00", then "Stefan 16:00 confirmed", empty conflict list, balance 0 at that time. Airplane mode did not cut Wi-Fi, so this was not a proven offline run. The predecessor lists still show each edit was saved before that device had the other edit. |
| 4. Both mark B attended | Both devices hold both attended ops. Balance stayed −1. One op is suppressed in the reducer. The harness does not show the suppressed id. Same Wi-Fi caveat. |
| 5. Mac attended, phone no-show, on C | Both marks are on both devices. C adds 0. The phone shows the ledger conflict line. Same Wi-Fi caveat. |
| 6. Kill during send | Not run. |
| 7. Delete and reinstall the phone app | Not run. |
| 8. Real iCloud sign-out | Not run. Do not sign the daily phone out of iCloud. |
| 9. Sign-out with a pending op | Not run. The harness Sign out button only hides the local practice. |
| 10. Optional note field across old and new builds | Not run on devices. The local migration test already passed. |
| 11. Restore | Not run on devices. |
| 12. Reconnect after restore without a zone-deletion event | Not run on devices. The fixture passed in simulation. |
| 13. Appointment conflict and attendance together | Not run as its own device step. F9 and F10 passed in tests. |

## What failed on the devices, and what the code does now

The phone’s first fetches learned `_defaultZone_` only. `hasFetchedZone` stayed true, so the phone never saved `SlotItPoC`, and `CKSyncEngine` will not download a custom zone it has not saved. `CloudKitAdapter.start()` now keeps automatic sync off until the stored engine state contains `SlotItPoC`, adds a pending `saveZone`, sends, then fetches.

After that, a normal fetch still skipped records that were on the server. The zone change token on the phone moved forward to match the Mac, and the record was absent from `fetchedRecordZoneChanges`. A direct `recordZoneChanges` from the start of the zone found them. `importRecordsTheEngineMissed()` runs at the end of every launch, skips a restore that is waiting, and inserts ops this device does not have. That is why a relaunch made the phone catch up. It reads the whole zone every launch. Fine for this handful of records. It is not a production sync design.

There is no push entitlement. Leaving an app open does not pull. Relaunch it.

The bold status "Saved on this device. Not sent yet." is the idle phase. A launch that only fetches does not change it. "Fetched records." is the last event. When the phase text and the last event are the same sentence, the screen shows that sentence twice.

`Create Stefan 15:00` always makes a new manual appointment at 15:00 for 90 minutes. It does not change an existing row. Two of those rows look the same except by screen position.

## Builds and commands

Mac:

```
xcodebuild -project SlotItPoCMac.xcodeproj -scheme SlotItPoCMac \
  -destination 'platform=macOS,arch=arm64' -allowProvisioningUpdates \
  -derivedDataPath /tmp/slotit-mac-device DEVELOPMENT_TEAM=G9HR7CMPD5 build
```

Quit the running app, copy the product to `~/Applications/SlotItPoCMac.app`, then `open` that copy.

Phone:

```
xcodebuild -project SlotItPoCIOS.xcodeproj -scheme SlotItPoCIOS \
  -destination 'platform=iOS,id=00008110-00022C690E22401E' \
  -allowProvisioningUpdates -derivedDataPath /tmp/slotit-ios-device \
  DEVELOPMENT_TEAM=G9HR7CMPD5 build
xcrun devicectl device install app --device 00008110-00022C690E22401E \
  /tmp/slotit-ios-device/Build/Products/Debug-iphoneos/SlotItPoCIOS.app
xcrun devicectl device process launch --device 00008110-00022C690E22401E \
  --terminate-existing dev.slotit.SlotItPoC
```

Screenshot: `xcrun devicectl device capture screenshot`. The Mac window cannot be read from this agent. Screen recording and Accessibility are denied.

## Next step proposed at the time

Script step 6. Create appointment D on the Mac with **Create Stefan 15:00**. Kill that Mac app while the send is in progress, relaunch, and confirm exactly one new row and one new record name. Do not cut the Mac network to do it. Do not mark attendance on D.

After that, steps 7–13 are still open. Step 8 stays skipped on this phone. Step 7 deletes the phone app and reinstalls it. Ask before deleting it.

## Source touched for the device run

- `Packages/SlotItPoCSync/CloudKitAdapter.swift` — zone registration, manual fetch on launch, direct import of missed records, `boot-log.txt`.
- `Packages/SlotItPoCSync/SyncApply.swift` — `noteSendFinished` so a finished send leaves the syncing phase. A failed phase stays failed.
- `Packages/SlotItPoCHarness/HarnessView.swift` — buttons wrap on the phone. The selected row stays blue and says `Selected —`.
- `Packages/SlotItPoCHarness/HarnessModel.swift` — writes the same boot log when sync starts.
- `Packages/SlotItPoCSyncTests/SyncTests.swift` — send-finished test and the engine-state zone test.
- `Apps/SlotItPoC.entitlements` and `Apps/SlotItPoCMac.entitlements` — CloudKit development environment. Mac bundle id is `dev.slotit.SlotItPoC`, not `dev.slotit.SlotItPoC.mac`.
- `SlotItPoCMac.xcodeproj`, `SlotItPoCIOS.xcodeproj` — signed device builds. `-parse-as-library`.

Line counts at the end of this session: `CloudKitAdapter.swift` 418, `RecordCodec.swift` 200, `SyncApply.swift` 499, together 1117. `Domain.swift` 830. `LocalStore.swift` 680. `HarnessModel.swift` 330. `HarnessView.swift` 71.

See the [Phase A findings](PoC-findings.md) for subsequent test results.
