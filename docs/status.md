# Project status

Updated 2026-12-08.

## Current focus

- TestFlight is the owner's update path for Mac and iPhone. Internal build
  0.1 (3) updated both apps in place and opened the existing test booking.
  Both App Store Connect records use manual delivery in **Owner Verification**.
  Production iCloud is configured for the approved private trial with fake data.
  External testing, public release, and further production schema promotion
  require separate approval. [Build and distribution guide](building.md)
- The owner approved [SlotIt Test](building.md#try-the-shared-test-workspace)
  for signed hardware checks with fake records. The Mac verification and
  iPhone test identifiers stay fixed. The existing signing team, Apple
  Account, and plugged-in iPhone 13 are approved for routine checks. A new
  account or device needs owner approval. The old signed iCloud sample and
  direct customer launcher are retired. In disposable SlotIt Test workspaces,
  a physical iPhone 13 published a locally booked visit and the Mac opened it.
  A Mac note appeared on iPhone. The phone reopened the visit with its iCloud
  transport simulated offline. A verified Mac backup removed the newer note
  on both devices after the phone reconnected. In a separate Mac-created
  workspace, iPhone opened the cloud copy and recovered its independent local
  client through **Open This iPhone’s Data**. The final signed builds reopened
  the restored visit, and the iPhone’s time lock reached the Mac after **Sync Now**.
- The owner confirmed that Mac meets their daily-use needs and approved the
  iPhone development stages. Keep iPhone workflow parity where the
  [scope](ios-scope-and-risks.md) calls for it. Email templates are deferred.
- Both apps have **Track payments**, early attendance, and visit repeat
  conversion. Signed repeat conversion verified both directions. Payment
  tracking and early attendance passed isolated app and shared checks.
  Verify their delivery on matching signed devices. Update both connected
  apps before relying on either behavior. [Product contracts](Phase-B-design.md)
- **Start Over…** passed signed cancellation, replacement, and recovery
  checks with fake data. The Mac returned to regular Settings with
  **Track payments** checked. iPhone continued an interrupted erase after
  relaunch. Mac could cancel one through **Review Sync Issues**.
- Generated Mac and iPhone Help include working with payments off, early
  attendance, and **Start Over…**. The [Help backlog](manual-update-backlog.md)
  has no open items.

## Verification and release

- The consolidated signed test builds reopened both the restored fake visit
  and the usual test workspace. Both customer Release configurations
  compiled locally with signing and optimization disabled. The installed
  TestFlight apps are both on 0.1 (3).
- Use the [sync acceptance matrix](sync-acceptance-matrix.md) for operation
  coverage and pending signed workflows. The normal-save adapter batches
  cover compatible edits, conflicts, duplicate delivery, and pending recovery.
  The cleanup run passed 107 compatible-edit checks and 9 focused shared tests.
  Signed checks have covered profile field merging and resolution, competing
  bookings, transfer and spend, attendance and credit review, replacement
  adoption, and a further edit after restore.
- Before Release 1, verify signed account isolation including real sign-out
  and a second account, delivery timing and passive delivery, mixed-build
  compatibility, and recovery cases in the release contract. The signed Mac
  still stopped at account verification on a cold launch with its iCloud
  transport simulated offline. Verify a returning editor during a real
  restore pause and recovery after losing the initiator. Verify iPhone data
  protection before the first unlock, supported iOS hardware, representative
  screen responsiveness, and remaining spoken VoiceOver checks.
  [Release acceptance](Phase-B-design.md#8-milestones-and-acceptance)
- Release 1 requires owner declaration and the Developer ID-signed,
  notarized Mac package with clean-install and replacement checks. Verify
  device protection and backup storage before using real records. Retain
  a populated Release 1 database and a verified export with fake records
  when declared, for upgrades, restores, and first sync from Release 1.
  Development data is disposable. [Distribution decision](ADR-001-shared-engine-persistence-and-sync.md#distribution-decisions)
- Connected restore requires a matching SlotIt data ID. Decide whether to
  allow an explicit replacement from a verified backup with a different ID
  before changing that guard. The export format for work preserved after a
  replacement remains open.
- For repeatable performance checks, use the [representative data
  procedure](building.md#representative-data-verification). Compare the same
  workload and build configuration before relying on a timing change.
