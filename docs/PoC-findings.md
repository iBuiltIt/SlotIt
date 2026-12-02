# Sync prototype findings

Use these results to plan [signed product verification](Phase-B-design.md#signed-mac-and-iphone-cases).
The prototype uses fake clients and its own development container.

## Two-device live sync test (2026-11-24)

Signed Mac and iPhone builds ran with automatic sync and development push
entitlements. Both sides received the other device’s saved operation in
the same process.

| Direction | What triggered receipt | Still open |
| --- | --- | --- |
| iPhone → Mac | After the phone reconnected, the open Mac fetched when its window came to the foreground. | Passive delivery while the Mac stays in the background. |
| Mac → iPhone | The open iPhone received the change when Wi-Fi returned. A brief 5G interval did not deliver it. | Delivery on cellular alone after a controlled offline test. |

For a controlled offline run, disable both Wi-Fi and cellular on the
phone and verify its edit is still in the outbox before reconnecting.
Earlier conflict and charge exercises left Wi-Fi enabled during intended
offline steps, so rerun these cases with verified network isolation.

## Recovery and transport limits

The current prototype keeps a separate database, export directory and engine
state per verified CloudKit account. Signing out closes the old handle,
including access to unsent operations. Fake-account tests cover an A → B → A
switch, relaunch, failed account opening, and late callbacks. A cold offline
launch can reopen a cached binding only when the device's current iCloud
identity token matches the token observed with the verified account. Network
sending requires fresh verification. Older, unbound prototype stores remain
in their original location.

New prototype operation records store their business fields together in
an encrypted CloudKit value. Local codec checks inspected appointments
and ledger operations, including re-encoding a legacy record with saved
system fields. Signed devices and the deployed development schema still
need a fresh transport check.

A fresh-zone reinstall and a fixed-zone restore retest with an unsent
create passed. In the retest the phone relaunched, adopted the snapshot,
and quarantined the unsent create. The first attempt had replayed that
work. Product restore uses the [rotating-zone protocol](ADR-001-shared-engine-persistence-and-sync.md#approved-production-restore-2026-11-24).
The product needs signed verification with a running peer and a
relaunched peer, including unsent moves and attendance, lost-initiator
recovery, and adoption without a deletion event.

Real sign-out with a second Apple ID, mixed signed versions, and
independent schedule and ledger resolution still need device checks.
