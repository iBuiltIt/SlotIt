# PoC findings

This is the Phase A evidence record for the disposable prototype. For the next slice, approved restore amendment, and outstanding checks, see [current project status](status.md).

## Two-device live sync test (2026-11-24)

**Fit to harden later.** Both directions passed the handoff's no-relaunch check. The Mac fetched after its window came to the foreground. The iPhone fetched when Wi-Fi returned.

The owner authorized the device test and the provisioning update. Xcode initially rejected both builds because the existing profiles lacked Push Notifications. Xcode refreshed both development profiles. Both builds then signed and installed, and both embedded profiles and app signatures contain the platform-specific development push entitlement.

Both apps started with one 15:00 test appointment visible or present in the local store. The Mac CloudKit runtime logged that automatic syncing was enabled and identified the container environment as Sandbox. The iPhone startup log showed `engine knowsZone=true`, which enables automatic sync in this build.

| Check | Result |
| --- | --- |
| Automatic sync active on both signed builds | Verified at startup |
| iPhone → Mac after reconnect | Passed without relaunch. The Mac fetched when its window came to the foreground. |
| Mac → iPhone after reconnect | Passed without relaunch. The third row appeared when the iPhone rejoined Wi-Fi. |

For the first leg, the offline iPhone added operation `37510320-5183-4586-9CCB-DD493643211F` while the Mac stayed at one row. After reconnect the iPhone outbox cleared. The Mac still showed one row at the first check, then showed two in the same process after the user brought the window forward. The CloudKit log shows a foreground notification immediately before the fetch. This run confirms delivery to an open process after foregrounding. It leaves passive delivery to a background Mac unverified.

For the second leg, the offline iPhone stayed at two rows while the Mac added a third. The iPhone still showed two rows during a brief interval on 5G. The user reported that the third row appeared as soon as Wi-Fi was turned on, within the ten-minute window. The iPhone's engine log and SQLite store contain the Mac's operation `697ABAB4-DE6D-4325-BFE9-78B2D7164922`. The log shows the fetch without another startup, and the Mac process ID stayed the same throughout the test.

This run completed the Phase A handoff. The later rotating-zone production restore design has separate [signed validation planned](Phase-B-design.md#8-milestones-and-acceptance).

## Earlier verdict (2026-11-08)

The owner approved ADR-001 on November 8 and deferred Phase B at that point. The [prototype handoff](PoC-handoff-2026-11-08.md#path-to-a-build-decision) later recorded the authorized no-relaunch test, completed on November 24.

The fresh-zone reinstall passed. The first restore failed: a phone relaunch uploaded unsent op `5D53267C`. The launch-time zone read now applies a generation record before it sends. On the retest the Mac restored generation 1 with only op `CFDDCB26-34CE-44BF-B2E2-C67A5B698C3A`. The phone, offline, held unsent create `7C3B5757-A91C-4697-8641-E1BCA33428DA`. After Wi-Fi returned, a relaunch logged `direct page 2` and `direct applied phase=caughtUp`. The phone kept `CFDDCB26`, quarantined `7C3B5757` as `obsolete-after-restore`, and did not upload it. The Mac store still has only `CFDDCB26` and `practice-generation`.

## 2026-11-08 reset

The development zone `SlotItPoC` was deleted on purpose. The old Mac store is set aside at `~/Library/Containers/dev.slotit.SlotItPoC/Data/Library/Application Support/SlotItPoC-backup-2026-11-08/`. Do not copy it back.

A fresh zone then held one create: appointment `315A425C-8CA7-4044-91AA-A698A8F61D9E`, op `6D63B915-3F05-41A5-9DF9-47E6219877BC`. Two Mac relaunches each logged `direct page 1` and `direct missing []`. The phone app had been deleted. A new install logged `direct page 1`, imported that same op id, and stored one row, balance 0, empty outbox. The earlier reinstall failure was the old zone, which no longer held the Mac-only operations. That failure is not this zone.

Restore then ran while the phone was unreachable. The phone held an unsent create, op `5D53267C-2600-4EBB-8238-19B155BB03F2`, appointment `B784ED64-0623-40A6-9556-7E01865395B1`. The Mac deleted the zone and uploaded generation 2 with only `6D63B915`. While that phone process stayed open it showed "Waiting for a complete cloud copy. Nothing was sent." and did not upload. Relaunching the phone fetched the zone as an ordinary change, returned `sendUnsent`, and uploaded `5D53267C`. The outbox is empty, that op has CloudKit system fields, and it was not quarantined. At the doc check the Mac store still had generation 2 and only `6D63B915`. The phone store had both creates, `accepted_generation` null, and no quarantine row.

Launch arguments `--wipe-development-zone`, `--create-stefan`, and `--start-restore` exist for this exit only. A normal launch does not pass them.

Earlier on 2026-11-08, before that reset, the phone was actually unreachable for one Mac create and one phone create. Those device discoveries are in `docs/PoC-handoff-2026-11-08.md`. A fresh phone install, after the sign-in crash fix, read the zone from the start and stored the eight records CloudKit returned. The Mac still had eleven older operations locally. The zone lost them between two Mac launches: a full read of 9 records, then a full read of 1 record. That zone was then deleted on purpose. Those eleven operations are only in the backup named above.

## Earlier recommendation and test scope

The fixed-zone restore retest passed for the tested unsent-create case. The prototype modules are disposable, and all device runs used the development container.

The automated checks support the conflict rule, the ledger rule, and the restore-adoption rule. A signed Mac app and Stefan’s iPhone then ran device script steps 1–5 against the development container. Those steps are written up in `docs/PoC-handoff-2026-11-07.md`. They do not accept the stack. Steps 6–13 were not run. Airplane mode left Wi-Fi on, so the phone could still reach iCloud during the steps that were meant to be offline. `CKSyncEngine` skipped records that a direct zone read then found.

The prototype used the fake label `Stefan`.

## What was built

The ADR pull-request sequence is in this working tree. This folder is not a git repository. Nothing was committed.

- PR 1. Domain reducers, civil time, occurrence ids, adoption, `zoneNotFound`. `Packages/SlotItPoCDomain/Domain.swift` imports CryptoKit and Foundation only.
- PR 2. GRDB log, outbox, materialized views. GRDB 7.12.0, MIT, copyright 2015–2025 Gwendal Roué.
- PR 3. Local migration v2: optional `note`, `has_fetched_zone`, unknown JSON keys kept. Pre-migration copy under `PreMigration/v2/`.
- PR 4. `CKSyncEngine` adapter and Mac harness. Development container constant only.
- PR 5. iOS harness source. Compiled for the iOS simulator SDK. Not launched.
- PR 6–9. Device script steps 1–5 were run later on 2026-11-07. The in-process stand-ins are not those device results. Steps 6–13 were not run. See `docs/PoC-handoff-2026-11-07.md`.
- PR 10. This note.
- PR 11–18. Not started.

Container id in code: `iCloud.dev.slotit.SlotItPoC`. Zone: `SlotItPoC`. Entitlements: `Apps/SlotItPoC.entitlements` and `Apps/SlotItPoCMac.entitlements`, both set to the CloudKit development environment. Swift Package Manager does not embed those files. The signed Xcode apps do. The development container was created and written during the device run. No schema was promoted.

## What ran

Toolchain: Swift 6.4.2, Xcode 27.2 (build 27B52), Mac arm64.

`swift test` on 2026-11-07 at 15:29. 38 XCTest cases, 0 failures.

- Domain: 17. Fixtures F1, F1b, F2, F2b, F3, F4, F5, F6, F7, F8, F9, F10, F11, plus zone-not-found, a resolve that omits a side, touching intervals, and same key with different units.
- Store: 9, including one package-link placeholder.
- Sync: 12, including one package-link placeholder and the unsigned-entitlement check.
- Swift Testing reported 0 tests.

iOS compile: `xcodebuild -scheme SlotItPoCIOS -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO`. Build succeeded. Product is a universal simulator binary (arm64 and x86_64) under `/tmp/slotit-ios-build`. It was not launched. CoreSimulator on this Mac is 1051.55.0. Xcode 27.2 wants 1174.21.0, so simulator devices were not loaded. That plugin warning is an environment mismatch, not a SlotIt test failure.

Mac launch: an unsigned SwiftPM binary has no iCloud entitlement. Creating `CKContainer` then traps the process (`EXC_BREAKPOINT` inside `CKContainer` init) and prints nothing. The harness now checks `CloudKitEntitlement.containerIsEntitled()` before it builds the adapter. On this Mac that check is false, the phase becomes unavailable, and the last event is "This build has no iCloud entitlement. Edits stay on this device." After that guard the process stayed up. The window was not clicked. Harness buttons were exercised through `HarnessModel` in `testHarnessButtonsKeepAttendanceWhenTheAppointmentIsResolved`.

`CKSyncEngine` compiled against the Xcode 27.2 SDK. Later the same day the signed Mac and iPhone apps did start it. That run is in the handoff, not in the 15:29 test log.

On iOS, `containerIsEntitled()` returns true because `SecTaskCreateFromSelf` is not in the iOS SDK. An unsigned iOS binary can still trap if it is launched. The signed iPhone build has the entitlement and did open the container.

## Gates

Pass/fail labels below follow ADR-001. A simulation result is not a device pass.

1. **Passed.** F1, F1b, F2, and F8 run as pure functions. No CloudKit import. A causal chain ends at 16:00. Concurrent moves stay in conflict. One generated occurrence stays one appointment id.
2. **Device result, with a caveat.** Script step 3: the 16:00 move and the cancel do not name each other. Both devices showed "Stefan conflict 12:00 and 16:00", then the Mac resolve left both at 16:00 confirmed with an empty conflict list. Airplane mode did not disable Wi-Fi, so the phone was not proven to be offline. The in-process exchange still does not show a second person being refused a held slot.
3. **Device result, with a caveat.** Script step 4: two attended ops for appointment B, same idempotency key, balance stayed −1. The suppressed op id is in the database and is not drawn in the harness. Script step 5: attended and no-show for appointment C, balance contribution 0 for C, and the phone shows `Ledger 439D7804-3170-417F-A36E-17A413491B77 needs a choice`. Same Wi-Fi caveat. The contradictory pair stays unresolved until a ledger resolve.
4. **Passed on a device for this run.** The Mac deleted the zone and uploaded generation 1. A phone relaunch adopted that snapshot. Its unsent create was quarantined and was not uploaded. The script's `zoneNotFound` test double was not run on a device. In-process checks still hold: the generation record is last; `zoneNotFound` does not wipe the log or recreate a zone from quarantine; a deletion plus an incomplete fetch waits and sends nothing.
5. **Not run on a device.** Script step 10 was not run. No older device build fetched a note. The local half passed: a v1 database migrates, and an unknown JSON key (`futureField`) survives a read and write.
6. **Not run.** No second Apple ID. No real sign-out. Local checks: sign-out with an unsent op stays on `needsDiscardOrExport`; an empty outbox may hide the practice; an account switch copies the sqlite file and wipes the open database.
7. **Passed as a code rule, not against CloudKit.** Synced records are operations. `serverRecordChanged` quarantines the local op, drops that pending save, and does not copy server fields onto it. The test keeps the label Stefan. No mutable appointment record was uploaded, because nothing was uploaded.
8. **Passed on a device for an unsent create.** F11 still quarantines an unsent move and an unsent attendance in process. On the device, the phone relaunch applied generation 1, quarantined unsent create `7C3B5757`, and did not upload it. The first attempt, before that launch-time read, uploaded `5D53267C`.
9. **Fixtures passed. Device half not run.** F9 and F10, the store, the two-store simulation, and the harness-button test: resolving an appointment conflict leaves attendance and the balance alone; resolving a ledger conflict leaves the schedule conflict. Device step 13 was not run.

The maintainability section is not a tenth gate.

## Maintainability

Line counts from `wc -l` at the end of 2026-11-07, after the device fixes:

- Custom sync: `CloudKitAdapter.swift` 418, `RecordCodec.swift` 200, `SyncApply.swift` 499. Together 1117 lines.
- Domain rules: `Domain.swift` 830. No CloudKit, no GRDB, no SwiftUI.
- Local store: `LocalStore.swift` 680.
- Harness: `HarnessModel.swift` 330, `HarnessView.swift` 71, each `main.swift` 13.

The line count is small enough for one person. The risk is the number of states that have not met iCloud: restore, quarantine, `zoneNotFound`, account switch, quota, and a missing entitlement. The unsigned Mac build dying inside `CKContainer` with an empty console is the kind of failure this surface still has.

Diagnostics that exist today:

- One phase line. The caught-up text says the other device may still be catching up. It does not claim the edit has arrived.
- A last-event string.
- A quarantine list with reasons.
- The outbox.
- `boot-log.txt` beside the sqlite, written by the device builds. It records launch and which records the direct zone read imported.
- The sqlite file in Application Support `SlotItPoC/practice.sqlite`.

Ideas for the production app:

- The reducers, civil-time helper, occurrence UUID, adoption decision, and `zoneNotFound` decision. They are already free of CloudKit and GRDB.
- The store shape: append-only ops, outbox, quarantine, generation row, views rebuilt in the same transaction.
- GRDB as the local database. The MIT notice has to ship with a binary.

What must not be reused by renaming:

- The prototype schema, the `Stefan` label, the harness buttons, and the adapter. Production starts new types. The adapter has now talked to the development container. A direct zone read inserts ops this device lacks. It leaves local ops in place when the server no longer returns them, and an empty outbox is not uploaded again. That is the part most likely to change.

Solo maintainer: the architecture stays appropriate while there is one append-only log and one reducer, and while a schedule resolve cannot write the ledger. It stops being appropriate if a second merge policy appears beside the reducer. 1117 lines of sync code is not the reason to change stacks. A CloudKit path that needs a second full-zone read on every launch is.

## Limits

- `TwoStoreSimulation` copies unsent records between two local stores and acknowledges them. It is not CloudKit and not two devices.
- ADR device steps 6–13 were not run as written. The 2026-11-08 device results, the live appointment ids, and the diverged stores are in `docs/PoC-handoff-2026-11-08.md`. The 2026-11-07 handoff is the earlier record. Its screen order is stale.
- The Mac window cannot be captured from this agent. Screen recording and Accessibility are denied. The phone was captured with `devicectl`.
- No schema was promoted.
- No production application code was written.
