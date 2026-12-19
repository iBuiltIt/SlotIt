# Storage, sync, and recovery

## Local data and CloudKit

- [SlotItDomain](../Packages/SlotItDomain) defines shared rules independently
  of SwiftUI, SQLite, and CloudKit. [SlotItStore](../Packages/SlotItStore)
  owns GRDB transactions, projections, outboxes, and snapshots.
  [SlotItSync](../Packages/SlotItSync) handles CloudKit transport, account
  verification, and recovery. Both apps work from their own local SQLite
  copy. Keep the database and sidecars outside iCloud Drive.
- Commit a local edit and its pending sync intent in one transaction.
  CloudKit's private database and `CKSyncEngine` deliver immutable
  business operations asynchronously. Reuse operation IDs and the full
  account-, generation-, and zone-bound record identity through retries.
  Verify a fetched record against the original immutable payload after an
  ambiguous acknowledgement. Identical delivery is idempotent. A different
  payload under the same ID is an integrity error. Deletion, withdrawal,
  correction, Undo, and Redo are new operations during normal use.
- The shared path covers every saved business record and all fields,
  including settings, client and group revisions, recurrence and
  exceptions, dated booking and confirmation, rosters and drop-ins,
  attendance, notes, attention, and all ledger facts and decisions.
  Proposals, balances, and summaries are projections. Drafts, native undo
  controls, presentation state, and device file grants stay local. Compare
  [backup streams](../Packages/SlotItStore/PracticeStore+Backup.swift) and
  normal app saves when adding or changing an operation.
- Stage dependent operations until their exact prerequisites are available.
  Preserve unknown optional fields through replay and export. An unsupported
  operation that affects correctness must surface an update-required state
  and retain pending work. Keep backup and wire format versions explicit.
- Report local save, CloudKit acknowledgement, successful fetch, and open
  conflicts separately. Acknowledgement says iCloud accepted the edit.
  A receiving device still needs to fetch and apply it.
- Keep CloudKit's scheduled delivery enabled. While a verified practice
  is open on the active iPhone, periodically check for missed changes
  in its control and data zones. Skip busy, offline, pending, recovery
  and blocked sessions. An empty check must not replay the practice,
  send changes or advance the verified data-zone fetch time.

## Replay and conflict rules

- Determine concurrency from observed predecessors. Wall-clock dates are
  for display and audit. Merge compatible independent changes and
  coalesce equal effects while retaining their immutable receipts.
  Competing effects on the same value, or edits whose combination breaks a
  domain rule, require a choice on either app. Show both effects. Save a
  choice against every current alternative it settles and keep unrelated
  changes and disputes. New evidence can reopen a choice.
- Keep standing occurrence IDs stable through series edits and moves.
  [StandingVisit](../Packages/SlotItDomain/Schedule.swift) derives a UUID v5
  from the series and occurrence key. Weekly-rooted series keep their
  original civil-date key and other cadences use cycle index. Validate
  received identities. Two equivalent bookings for one occurrence project
  once. Competing moves or a move and cancellation hold the affected
  intervals, including the interval the cancelling device saw. Independent
  one-offs remain distinct even when they overlap. Reject new saves into
  known holds. Preserve already saved overlapping bookings for review.
- A standing occurrence with no valid start can be skipped using the
  booking operation `skipMissingTime`. Its existing time fields carry
  the occurrence date, practice zone, noon and the series duration.
  Noon is a storage convention only. Validate against the original slot,
  show the date without a time and hold only real alternatives during
  a conflict. A move creates a dated visit at the chosen valid time.
  Check replay, Undo, restore and backup with matching builds. Older
  builds do not recognize this operation.
- A first debit applies at most once per appointment and reason.
  Identical outcomes coalesce. Incompatible first outcomes, including
  attended against uncharged no-show, leave the debit pending review.
  Incompatible corrections keep the settled contribution until chosen.
  Schedule and ledger reviews settle independently. If two visits claim
  the same last session, retain both outcomes and both funding histories.
  The losing claim becomes payment due. Preserve unrelated allocations.
  For an ordinary choice, check a replacement receipt on the unpaid visit,
  duplicate delivery and restore. The visit that kept the original charge
  must still use it exactly once. The trial typed direct prepaid choice
  preserves the two claims, choice and release as an exact set. Until
  replay and backup support a later payment on that release, hold that
  application in the original and restored workspaces.
- Competing overage and drop-in payment actions preserve all collected
  amounts and exact receipts. Keep the original smaller debit on an
  already paid visit while holding one session from each eligible receipt
  in review, counting a shared receipt once. Apply the chosen receipt or
  keep the original debit as appropriate, then release unused holds.
- Merge profile fields independently, including explicit clears. Keep date
  pairs together when the combined active interval would be invalid.
  Removing an edited reference needs a choice. An assigned plan proved by
  history can be retired and shown as unavailable. An unknown plan ID
  waits for its pricing receipt. Group metadata merges independently of
  the roster. Roster edits merge only when the combined roster satisfies
  the observed capacity and ownership constraints. Booked rosters and
  recorded payers stay intact.
- Include any existing pricing in the initial upload. Check
  that a new device opens the same pricing revision and neither device
  has a duplicate upload pending. In a connected practice, queue each
  pricing revision in the same transaction as Save, Undo or Redo.
- Pricing rates belong to a plan, currency, session length, and headcount.
  Review dependent rates with disputed dimensions or currency, and plan
  membership with a dependent default. Preserve unrelated tax, names,
  plans, and rates. Review overlapping discount-band ranges together and
  preserve separate ranges. Use the same dependency rule for practice
  hours. Merge independently matched windows when the result fits.
  Unmatchable or overlapping window changes need review.
- Keep compound actions atomic, including a repeat and its first booking,
  roster changes with their linked recurrence edits, and a disband with
  its exact repeat cutoffs and cancellations. Disband waits for the
  assignment decisions and receipts it names. Keep the group open if a
  new purchase, correction, or returned debit leaves group-owned credit
  unassigned. A funding choice preserves both claim histories and can
  reopen when a later dependent use arrives.

## Account isolation and offline work

SlotIt uses one Apple Account per device and one practice per account.
Initial setup requires online iCloud verification. On both devices, save
the first verified Apple Account before offering setup or opening a practice.
If setup stops before a practice is selected, require that same account
to continue after relaunch. Recovery also requires online verification
of the original account. Either device can create the practice. Check for
an existing practice or interrupted replacement first. If verification or
saving the owner fails, keep setup pending. Never create an independent
local practice as a fallback.
If a local copy and the iCloud practice have different identities, preserve
both. Never merge or replace them automatically.

A previously verified local copy should stay editable during ordinary
network loss or quota failure.
Offline reopening requires the accepted local binding and proof of the
same Apple Account. Match the saved iCloud Drive token when one was
present. If Drive provided no token at either launch, a network failure
may fall back to CloudKit's current user ID matching the previously
verified account. A saved account alone cannot unlock the practice.
Keep edits local until account and generation verification succeeds.
Retry while the app is active and allow **Sync Now** after an offline
launch. Follow up on sendable changes left after reconnection, including
attendance released by a booking acknowledgement. Verify missing receipts
against iCloud before clearing local work. See [status](status.md) for
device evidence.

On sign-out or account mismatch, stop sync and lock access. Preserve the
original binding, local copy, pending work and drafts. Do not create or
select a workspace for another account. Keep stores, pending work and
checkpoints isolated by account and generation. Reject late callbacks for
a different account or generation. Require the original account to reverify
before reopening the practice or exporting protected work.
Failed or cancelled export preserves the work.
Discard requires explicit confirmation. If a send may already have
reached iCloud, preserve the submission and dependencies until its fate
can be verified.

On `zoneNotFound` or deletion, pause sends for that binding and verify the
account and `PracticeHead`. Ordinary retries keep their original zone.
An unexplained missing head or zone preserves the local copy. A user
purge or encryption-key reset requires explicit authorization to upload
to a fresh generation. Treat positive evidence of Staging, Cutover, or a
new generation as a write fence. Keep the prior projection visible and
marked stale until verified abort or adoption. Preserve drafts
and outbox entries across relaunch.

Sensitive CloudKit values use `CKRecord.encryptedValues` in the private
database. Device protection is FileVault on Mac and iOS Data Protection
through first unlock for the store, sidecars, and journals. SlotIt has no
application passphrase. Device protection covers data at rest, and
CloudKit under standard protection must not be described as end-to-end
encrypted. Protect exported copies separately. Use fake records for
development and avoid logging contact details, notes, ledger amounts, or
record payloads.

## Verified backups

Use the versioned `slotit-snapshot` export for point-in-time recovery.
See [export](../Packages/SlotItStore/PracticeBackupExport.swift) and the
[store stream inventory](../Packages/SlotItStore/PracticeStore+Backup.swift)
for format and digest definitions. Preserve identities, dependency
history, pending operation IDs, and any open reviews. Include reference
inventory while leaving file contents and bookmarks on their source
device. Read back and verify exports before reporting success. Verify
format, digests, dependencies, and projection before installing a backup.
In development builds, an empty local restore checks again that the
destination is empty at commit, including pricing and hours. Cancellation,
damage, and interruption must leave the existing data available.

Use explicit Replace for occupied connected workspaces. Connected
restore currently requires a matching SlotIt data ID. Keep synced edits
made after the backup out of the restored projection and keep obsolete
unsent work separate for review. Discard of old work leaves new work
alone. A backup includes only the exporting device's saved copy and
peer edits it has received.

On either device, **Review Sync Issues → Preserved Work…** opens a
read-only list of that device’s earlier unsent edits and drafts. Reverify
the original Apple Account online and the selected local copy before
review, export or discard. Show the original and requested times for
a move when available, the visit and attendance choice, and the draft
text. Count an edit saved in multiple delivery formats once. Keep
unrecognized edits identifiable by their record ID.

**Export as Text…** saves the reviewed list as UTF-8 for manual reference.
Keep the archive after export, failure or cancellation. Never replay it.
**Discard Preserved Work…** requires confirmation. Reject a changed
selection or archive and remove only the exact reviewed rows in one
transaction. Keep received evidence, file locations, history, current
drafts and pending edits intact. Check interruption partway through
discard, relaunch, and a subsequent sync of a newer edit.

On iPhone, **Settings → Backup & Restore → Choose Backup to Restore**
opens Files. Show the verified file's date and totals separately from
the current iPhone's unsent edits and unfinished drafts. Offer **Back Up
Current Data** and keep unsent work by default. Require confirmation of
**Restore on All Devices** and recheck the account, workspace, generation
and pending work before starting. An interrupted restore on the initiating
iPhone offers **Review Interrupted Restore…** in Settings. Continue the
reviewed attempt or cancel while the previous generation is still safe
to reopen. Keep this separate from **Start Over…**.

Before upgrading an existing Mac database, verify a self-contained
SQLite copy of its committed state, including WAL contents. Reuse a copy
on retry when its digest matches. Retain the three most recent distinct
verified pre-migration states per store and verify new copies before
pruning. User exports have their own retention.

## Connected replacement protocol

Use one stable control zone and a fresh generation and data-zone ID for
each attempt. `PracticeHead` carries the workspace identity, phase,
binding, expected baseline count and digest, highest allocated
generation, and latest attempt disposition. Staging and Cutover also
identify the attempt and prior Active binding. Compare the server change
tag and check account, phase, attempt, and bindings for every transition.
After an ambiguous acknowledgement, reread the head before retrying.

The immutable `PracticeGeneration` manifest verifies the distinct
original operation IDs and SHA-256 of the
[canonical baseline envelopes](../Packages/SlotItStore/Sync/PracticeSyncBaseline.swift),
ordered by lowercase operation UUID. Hash the original wire payload as a
string, with RFC 8785 envelope ordering and escaping. Keep unknown optional
payload fields in the digest and exclude transport metadata. Only
baseline-marked envelopes contribute. Verify later operations independently.
An empty baseline needs an explicit valid zero-count manifest.

1. **Stage.** Verify and preview the backup on the initiating Mac or iPhone. Offer
   a pre-restore export and persist the exact snapshot and journal through
   adoption. Pause ordinary sends. Claim Staging conditionally, write
   the original operations to the new zone, and verify the manifest.
   Either app on the same account can rebuild a missing manifest from
   the complete staged baseline after verifying it against the head.
   First setup can claim a verified Uninitialized head or an absent
   head on an unbound install.
2. **Abort before Cutover.** Verify the prior zone and baseline, then
   conditionally restore the prior Active binding. First setup returns
   to Uninitialized. Leave recovery paused when verification fails.
   Ignore the abandoned zone and keep pending work for the same
   generation. A delayed staging worker has no authority to retire it.
3. **Cut over.** Confirm the full staged baseline and manifest, then
   conditionally advance the same attempt. Abort and Cutover compete on
   one change tag. After server-confirmed Cutover, recover forward.
4. **Retire and publish.** On the original account, either app can finish
   Cutover from the verified cloud baseline even after losing the
   initiator, journal, or source snapshot. Retire only the prior zone
   named in the head and confirm retirement before publishing the target
   as Active. First setup skips retirement. If the staged baseline is
   invalid or missing, keep local copies and require an authorized
   recovery with a verified backup and a fresh conditional attempt.
5. **Adopt.** Verify account, head, manifest, and the complete baseline.
   Recheck the binding and atomically install the replacement, quarantine
   obsolete pending work, and remove its pending sends. Adoption works
   without a deletion notification. Never retarget an old request to the
   new zone or replay quarantined work automatically.

On a fresh Mac or iPhone with no local selection or source, show
**Recover Your SlotIt Data** for an interrupted replacement. A first
publication has no prior generation and stays in setup. Offer **Keep
Current Data…** only during Staging with a verified prior copy. Offer
**Finish Replacement…** only with a complete verified target. After
Cutover, require the target manifest in iCloud. Confirm the choice and
explain its effect on unsent work. Recheck the account, exact reviewed
head and required copy before acting. If the head changes, check iCloud
again. Open only the resulting verified Active binding. Keep this
device’s recovery evidence separate from an initiator’s journal.

**Start Over…** uses the same protocol with a verified empty baseline.
Either bound app can start the erase after online verification and explicit
confirmation. A resumed erase uses the same attempt. Its iPhone journal
uses the workspace's file protection. Cancellation is available during
verified Staging. The initiating Mac opens regular Settings after
adopting the empty workspace, with **Track payments** on.

## Acceptance

Use fixed clocks and both delivery orders for races. Exercise the normal
save through the same adapter as the apps. Check exact operation IDs,
payloads, parents, projections, histories, pending queues, and the
acknowledged result. Check interrupted save, repeated or shuffled delivery,
stale review, both peers making a choice, open and pending backup/restore,
and another edit after recovery. For operation coverage, use the
[compatible and conflict batches](building.md#shared-tests),
[store tests](../Packages/SlotItStoreTests), and
[sync tests](../Packages/SlotItSyncTests).

### Signed release checks

Use matching signed [SlotIt Test builds](building.md#try-the-shared-test-workspace)
and fake records. Record app builds, environment, network and process state,
outbox acknowledgement, receiving fetch/apply, and resulting IDs. For real
offline cases, verify both Wi-Fi and cellular are off or blocked and the edit
is pending and absent on the other device before reconnection.

| Check | Evidence needed before relying on it |
| --- | --- |
| Delivery and freshness | A dated edit reaches the open peer both ways with the same ID. Verify fetch when the Mac was off and foreground catch-up without relaunch. Measure passive delivery with no activation, refresh, or relaunch in a ten-minute observation window. Test active cellular with Wi-Fi off. Agree the acceptable delay with the owner. |
| Conflicts and charges | Race a move against cancellation, separate overlapping bookings, duplicate attendance, attended against no-show, and competing claims on the last session. Known holds block new bookings. Check schedule and ledger choices independently on both apps, including a charged cancellation returned to active and a transfer spent on the peer. |
| Moved visits | Race attendance against a move for both a solo visit and a group booking. Open the review from Day on each device. Try keeping and clearing on separate visits. Verify the same booking IDs and new times on both devices and one charge or one credit return per payer, including after retry. |
| Offline work | Cold-launch offline, book a visit, record attendance and reopen the pending edits offline. Reconnect with the app active. Check automatic delivery before using **Sync Now**. Interrupt a send and verify retries and lost acknowledgements leave one booking, one charge and one copy of each operation. Exercise quota and unavailable iCloud, using fault fixtures where needed. |
| Apple Account protection | Verify first setup and recovery wait for iCloud. With separate owner approval, check sign-out and a different Apple Account with and without pending work. Neither may expose the practice, start another workspace or send queued edits. Return to the original account and verify the saved copy, pending work and protected export and discard actions. |
| Compatibility | Reinstall after acknowledgement. Exercise supported older backups, retained profile history, mixed signed builds preserving unknown optional fields, and trial typed prepaid, zero-charge, and settlement envelopes with current corrections and credit reviews. |
| Restore and lost initiator | Restore with an unsent move and attendance on a peer. Test a running peer and relaunch, a peer returning during Staging, and adoption without a deletion event. Interrupt the initiator before manifest acknowledgement and after retirement. Lose it before and after Cutover and recover on the original account. Verify the old binding on abort, old-zone fencing, preserved or discarded pending work, equal restored IDs and balances, and a later edit. |
| Clean setup and protection | Open an existing practice on a fresh device with the same account. Verify iPhone backup and shared restore through Files, including cancel, failure, damaged data, and the destination changing after preview. Check iOS protection before first unlock, the deployed encrypted fields, and a fresh download of the fake Release 1 fixture with original IDs, bookings, outcomes, and balances. |

### Outstanding signed workflows

- Deliver **Track payments** and early attendance between matching signed
  builds. Confirm preserved billing history and a correctly accepted
  early outcome after delayed delivery.
- Clear an uncharged no-show on iPhone and verify the booking and balance.
- Keep a recurring guest on a booked repeat after iPhone sync and check
  **1 planned guest**. Check linked moves, roster overrides, recorded
  attendance, and competing initial stop dates on signed peers.
- Save the phone-number choice with large text on iPhone and verify both
  peers keep the settled name.
