# Sync prototype findings

Use these results to plan [signed product verification](Phase-B-design.md#signed-mac-and-iphone-cases).
The prototype used fake clients and its own development container.

## Archive

Git tag `archive/slotit-sync-poc` points to commit `50ff044`, which
preserves the prototype code, Mac and iPhone projects, tests, and build
instructions. To rebuild it, open that revision in a separate worktree and
follow its build guide.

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

The archived prototype keeps a separate database, export directory and engine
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

The November signed builds used a fixed data zone. A fresh-zone reinstall
and a restore retest with an unsent create passed. In the retest the
phone relaunched, adopted the snapshot, and quarantined the unsent create. The first attempt had replayed that
work.

The revised prototype uses a stable control zone and a fresh data zone
for each restore attempt. Before publication it verifies the operation
count and a SHA-256 digest covering the original immutable payloads.
Version 2 prototype snapshots include these payloads. Earlier prototype
exports that contain only an ID digest cannot verify their contents.

In local multi-device tests, a second Mac completed cutover after the
initiator disappeared, both before and after the old zone was retired.
A phone returning with unsent work quarantined obsolete edits. Competing
restore attempts could publish only one binding. Aborting during staging
preserved the prior generation and its outstanding edits. An interrupted
or damaged replacement kept the previous local copy of SlotIt available for
inspection. A user purge or encryption-key reset requires confirmation
from the affected account, including after relaunch. A previously bound
dataset with a missing head stays available for local export and pauses
cloud writes. Previewing a restore pauses edits when the verified head shows
staging, cutover or a new active generation. If a confirmed initial claim
then disappears, preview and retry both preserve the local work and journal.
A first setup interrupted before its claim reached the cloud can retry.
After a verified initial abort, the device remembers the observed SlotIt data
ID and highest generation. A missing or older head then pauses edits across
relaunch. An upload that discovers staging during its final head check also
pauses editing until the device verifies the outcome.

Discard removes edits still waiting for a cloud write. A 110-edit test lost
the acknowledgement for the first 100. After relaunch, Discard removed the
other ten, and a fresh peer received exactly the original 100. A separate
252-operation test preserved a submitted correction and its prerequisites.
Older account-bound fixed-zone outboxes lack a per-edit submission marker.
Upgrade preserves those ambiguous edits when the owner discards unsent work. [Restore protocol](ADR-001-shared-engine-persistence-and-sync.md#approved-production-restore-2026-11-24)

The product needs signed verification with a running peer and a
relaunched peer, including unsent moves and attendance, lost-initiator
recovery, and adoption without a deletion event.

Real sign-out with a second Apple ID, mixed signed versions, and
independent schedule and ledger resolution still need device checks.
