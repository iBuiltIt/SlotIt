# SlotIt for iPhone development plan

Approved for development December 2, 2026. The
[scope and open issues](ios-scope-and-risks.md)
set the baseline for Mac workflow parity. Build the native iPhone target in
this repository using the shared domain and store. The Mac has no client
records to migrate. Start with clean stores and workspaces with fake data. Email
templates and other features outside the scope baseline stay deferred.

## Decide before starting

The owner confirmed that the Mac meets their daily-use needs and gave
standing **Go** for all stages, including signed checks with fake data.
The Mac Release 1 declaration and distribution checks remain separate.
Use the simulator for iteration and the approved iPhone and Apple ID for
routine signed checks. Ask before using a different device or Apple ID.
[Mac acceptance contract](Phase-B-design.md#8-milestones-and-acceptance)

Each stage below describes a trial. Deliver verified slices and continue
independent work while the owner tries them. Ask when a material product
decision or irreversible action needs the owner's input. Production
CloudKit schema promotion and public release require separate approval.
Record current results and scope in [status](status.md) and approved
product decisions in the product design and ADR.
[Earlier iPhone boundary](ADR-001-shared-engine-persistence-and-sync.md#ios-companion-boundary)

## 1. Book a visit on the iPhone

**Try.** Open SlotIt to Today in a workspace with fake data. Tap an available time, book
a solo client from the sample list, and reopen the app offline to find the
same booking. Try another booking that overlaps it and see how to choose a
different time.

**Decide first.** Start with a chronological Day list, a visible Add action,
and an explicit date and time editor. Use this first tryout to judge whether
the owner can see available time and reach the editor quickly enough.

**Check.** Launch the normal iPhone target with the shared GRDB store. Check
calendar-local dates, keyboard and VoiceOver access to Save, and relaunch
after a save. Browsing writes nothing. A completed save keeps one booking and
one pending sync operation, including after an interrupted write or repeated
tap. Compare the booking and overlap results with the Mac and shared tests.
[Local cases A3, A6, and A7](Phase-B-design.md#automated-domain-and-local-store-cases)

## 2. Try the same SlotIt data on both devices

**Try.** Connect a disposable Mac workspace with fake data, open it on a signed iPhone,
and move one dated booking offline. Reconnect with the Mac off, then open the
Mac and check the new time. Make a second edit on Mac and see it arrive on the
open phone. Compare what each app says about saving locally, pending work,
and catching up.

**Decide first.** Choose the development signing identity, iPhone bundle ID,
and test Apple IDs. Use Mac-first setup for this trial. Decide what wait is
usable when switching devices, including whether foreground catch-up or
**Sync Now** is enough when passive or cellular delivery lags. Check that
expectation against signed results before release.

**Check.** Build the shared product transport around the approved account
binding, data head, and generation from the first upload. Start with the
records needed for this trial and map the remaining operation streams for
later stages. The owner can try initial download before the two-way edit.
Check the account and existing copy in iCloud before first publication.
Apply iOS Data Protection to the local database and sidecars, use encrypted
fields for sensitive CloudKit payloads from first use, and verify interrupted
publish and retry in development. Use the same booking ID on both devices
and preserve its standing rule. Verify offline saves with Wi-Fi and cellular
off, then measure foreground, passive background-Mac, and cellular-only
iPhone delivery separately. On ordinary offline relaunch, keep local edits
available and verify identity and generation before sending again. Signed
sync acceptance follows the full account and restore checks in Stage 8.
[Signed cases D1, D2, and transport portions of D4](Phase-B-design.md#signed-mac-and-iphone-cases)
· [Prototype findings](PoC-findings.md)

## 3. Run a working day with solo clients

**Try.** Find a client by name, edit the profile, and move or cancel a visit.
From a finished booking, record attendance using seeded credit, see the new
balance in History, and correct the outcome. Add a note and find it on the
next eligible visit. Open Needs Attention, defer an issue, and wake it again.

**Decision.** The owner chose to reopen an unfinished profile or note in the
same local copy of SlotIt after termination. Save submits it and checks the saved
revision. A labelled Mac-only reference stays visible. The phone opens
HTTPS links and shows the address of an existing HTTP link. Opening or
relinking the same document on iPhone would need its own decision.
[Client file choices](ios-scope-and-risks.md#decide-how-client-files-work-on-iphone)

**Check.** Cover Active and Archived search, same-name clients, full profile
editing, labelled references, solo booking and restore, time lock, note
history, Session Log filters, and a return from History to the selected Day
visit. Check what happens when a draft is dismissed, a save fails, or the app
is interrupted. Let a visit end and verify that attendance and balance change
only on explicit save. Compare No Show, cleared attendance, and prepaid and
unpaid outcomes with Mac. [Local cases A3–A4](Phase-B-design.md#automated-domain-and-local-store-cases)
· [Signed daily workflow D6](Phase-B-design.md#signed-mac-and-iphone-cases)

## 4. Manage the standing schedule

**Try.** Find a visit from Week, Month, and Year, then return to where you
started. Create a repeating appointment, move one occurrence, and change
future repeats after reviewing booked dates and locks. Add a blackout, review
the affected visits, and move or cancel one.

**Decide first.** Confirm editing standing schedules and calendar blackouts
on iPhone. Agree on what the owner needs to see in a compact Week or Month
cell, and what can open in a list. Keep an explicit time editor reachable by
touch and VoiceOver. Treat dragging as a layout choice the owner can judge
after trying the editor.

**Check.** Cover all four periods, date navigation, current-time and blackout
cues, Week and Month filters, overflow, and returning to the same position.
Check repeat presets, custom days and intervals, skip and restore, ending a
series, blackout variations, and Undo and Redo for the edits the Mac covers.
Verify that projections create no bookings by themselves and a series edit
preserves committed visits unless the owner explicitly approves their moves.
Test blocked and adjacent slots, a second standing visit on the destination
date, travel across time zones, and the daylight-saving boundary.
[Local cases A1–A3 and A6](Phase-B-design.md#automated-domain-and-local-store-cases)

## 5. Run a group visit

**Try.** Set up a regular pair. Mark a member away and add a named drop-in or
guest, first for one date and then for several repeats. Check who is expected,
record who came and who pays, and see the result in each person’s history.
Transfer ownership and compare an already booked visit with a future one.

**Decide first.** Choose how the phone shows regulars, guests, and payer
choices during planning and attendance. Confirm where an owner should settle
a disputed roster before allowing an affected visit to be charged.

**Check.** Cover membership changes, handover of personal repeats, ownership,
disband with review, past groups, and assignment of any unallocated group
credit in a supported workspace. Check moved and skipped dates, ending a guest
plan, and corrections to group attendance. Preserve booked rosters and
recorded charges. Define and replay competing initial stop dates for the same
attendee plan before importing those edits from another device. Keep a stale
or disputed roster visible and guard attendance while it needs review.
[Group workflows](../manual/ios/groups.md) · [Planned attendee contract](Phase-B-design.md#planned-attendees)

## 6. Handle purchases, payment follow-up, and Overview

**Try.** Set a price, record a package purchase, correct the receipt, and
transfer unused sessions. Review an unpaid or group-overage visit and apply
the right credit or payment. Then open Overview, expand a subtotal, jump to
the visit, and return to the expanded report. The purchase and payment trial
can go to the owner before the Overview trial.

**Decide first.** Confirm that iPhone can make the same supported purchase,
payment, and pricing edits as Mac, and show the built-in Overview. Choose
which figures appear in a compact row and which are revealed in its detail.
Refund authoring and a general report builder would be new product scope.

**Check.** Match saved receipts, balances, and both sides of a transfer on
both devices. Cover price plans and overrides, currency, tax, discount and
locale entry, eligible receipt correction or removal, and payment review
including payer change, upgrade, buy and apply, and no-charge choices. Recheck
an open quote after prices or available credit change, and reject a repeated
or stale save. Compare worked and expected hours and amounts for all four
Overview periods, including separate currencies and per-visit rounding.
[Purchase and pricing Help](../manual/ios/purchases.md) · [Payment review](Phase-B-design.md#review-payment)
· [Overview contract](Phase-B-design.md#mac-overview)

## 7. Settle competing edits

**Try.** Move a booking on the offline iPhone and put it aside. On the Mac,
cancel that booking from the last synced copy. Reconnect the iPhone, see
both choices and the time holds, and settle the schedule on the iPhone.
Repeat with the Mac as the final device. In a separate run, record different
attendance on each device and follow the ledger review while keeping the
booked time. Check that a separate edit syncs without review.

**Decision.** The [complete SlotIt sync contract](Phase-B-design.md#complete-slotit-sync-coverage)
applies to every saved SlotIt record and its write paths. Both apps must
deliver edits through the shared sync mechanism and resolve conflicts.

**Check.** Finish read and write transport for the full SlotIt record inventory.
As each stream is added, replay out-of-order deliveries,
duplicates, and stale resolutions before opening it to two-device trials.
Check the update-required path for an unsupported operation and preservation
of unknown optional fields. Check independent schedule and ledger resolution,
competing bookings, duplicate attendance, and incompatible edits to profile,
pattern, or roster. A new booking in a time hold must fail as soon as that
device knows about the hold. Repeat attendance must apply at most one debit.
Compare IDs, balances, and open issues on both apps after convergence.
[Local cases A5 and A8](Phase-B-design.md#automated-domain-and-local-store-cases)
· [Signed case D3](Phase-B-design.md#signed-mac-and-iphone-cases)

### Next task for shared conflict resolution

Complete the migration for every saved SlotIt record in the
[complete SlotIt sync contract](Phase-B-design.md#complete-slotit-sync-coverage).
The [verified name-and-phone slice](status.md#signed-name-and-phone-walkthrough)
is the starting implementation. Track each normal app command, operation and editable field in the
[acceptance matrix](sync-acceptance-matrix.md). Keep the migration open until
the whole inventory meets the contract.

- **Make the inventory an acceptance matrix.** Cross-check both apps'
  normal commands, the store schema and write methods, the backup
  inventory, and every pending queue. Give each save, Undo, and Redo
  command an entry. Account for every operation and every
  `LedgerEntry.Fact` variant individually, including those still waiting
  for live delivery. Include solo and group booking
  variants, Lock Time and Unlock Time, series and occurrence changes,
  planned and recurring attendees, hours and availability, absences and
  all blackout variants, payment review, and group disband. List actual
  editable values for each entry. Replace the profile's `other` bucket
  with the real profile fields, including archive periods and references.
  List pricing fields and individual weekday windows as well. Track each
  entry from normal save through send, acknowledgement, application,
  review where applicable, and recovery. A product outbox row or baseline
  record alone leaves that entry open. Inventory all saved SlotIt data.
  Record derived views, unfinished local editor drafts, and device file
  grants as their own categories. Reference labels and web URLs are saved
  SlotIt data and belong in the matrix.
- **Use one sync path.** Route the full inventory through the shared
  save-and-queue, send, receive, replay, acknowledgement, and recovery
  paths. Consolidate existing alternate pending and apply routes, including
  weekly schedules and personal transfers, into the shared lifecycle. A
  new operation supplies a typed payload, its fields, dependencies, and
  domain validation. It uses the existing shared pending and receive entry
  points, exact acknowledgement path, and sync outbox. Normal operation
  coverage must work with trial arguments absent and without per-operation
  enablement parameters or development-environment gates. Use the isolated
  development container for verification. A missing prerequisite waits and
  resumes through the shared path.
- **Use one conflict review flow on both apps.** Compare each edit with
  what its author observed. Automatically keep compatible edits. Show the
  item, disputed field or effect, and choices when different values collide
  or their combination violates a domain constraint. Save only the decision
  being reviewed, preserve independent work and other disputes, and sync
  the result. **Skip for now** keeps the review and any hold in place.
- **Batch compatible edits.** Use the acceptance matrix to drive the normal
  save methods that the Mac and iPhone screens call. Exercise two account-
  and generation-bound stores through the app adapter with fake CloudKit
  transport and normal sync settings. Assert that each save emits the exact
  expected operation envelope or linked set for a compound save. Exchange
  edits in both orders. Verify exact values, history, and IDs, including
  independent edits to the same record such as a move plus a drop-in.
  After exact acknowledgement, assert that both business pending rows and
  sync envelopes for the tested operations are cleared wherever both
  still exist. Inspect all tracked pending work so a filtered queue can't
  hide a gap. Cover equal edits, explicit clears, late prerequisites,
  lost acknowledgement, duplicate delivery, and a further save after a
  merge. Reuse parameterized cases across equivalent fields.
- **Batch conflicts and resolutions.** Use the matrix and product rules to
  define expected subjects, fields or effects, options, holds, and counts
  independently of the current comparison code. Assert the exact list on
  both peers. Resolve from either peer. In separate runs, save the value
  authored on the other peer from each device and verify that both peers
  converge on that choice. Verify preserved independent values and
  unresolved fields. Include one visit with both a schedule and
  a prepaid dispute. Settle each first in separate runs, verify that the
  other stays open, and reject a new booking into a visible hold. Check
  exact histories, balances, and queues after convergence. Cover a third
  edit, equal and unequal concurrent decisions, stale Save, and Skip.
- **Check recovery in both batches.** Round-trip every matrix entry in a
  same-build backup, including an operation saved locally and still
  pending acknowledgement. Verify the restored IDs, effects, pending
  intent, and any open or settled review. Exchange a further edit with the
  other peer through the supported recovery and connection path. Include an
  automated personal transfer on one peer, spending it on the other, and
  restoring and comparing both balances, the transfer, and one debit.
- **Finish on matching development builds with isolated workspaces with fake data.**
  Use representative signed Mac–iPhone walkthroughs through the normal
  screens for changed behavior. Reuse existing signed evidence for the
  exact operations and normal paths it covers. A gated subset trial is
  partial evidence. Run one signed transfer walkthrough that spends the
  credit on the other device and verifies both balances and one debit
  after restore.
  The competing claim for the last session also needs a shared review that
  can be settled on either device. Defer older backups, mixed-version sync,
  and legacy migration to release compatibility work.

Completion requires evidence that every inventory entry uses the shared
mechanism, that all editable fields and cross-record constraints follow
the conflict contract, and that both apps can settle every actionable
dispute. Keep unresolved entries visible in project status.

## 8. Recover SlotIt data and change Apple Accounts

**Try.** Save a verified backup through Files and restore it into an empty
workspace with fake data. Then leave one unsent move and one unsent attendance on the
phone while restoring an earlier snapshot from Mac. Reconnect the phone and
check that it shows the restored data, with the old pending changes kept
apart for recovery. Sign out, switch to a second test Apple ID, and return to
the original account to try the pending-work recovery choices.

**Decision.** The owner approved setting up SlotIt on iPhone and later
publishing it so an empty Mac can open the same data. Keep the first
two-device trial Mac-led. If a different copy in iCloud exists, preserve
both copies and ask which to open. Use the Mac-led cloud Replace protocol
with phone adoption. Confirm the supported backup exchange versions and
pending-work recovery choices when those checks run.

**Check.** Test local backup and restore across the agreed builds, including
a cancelled or failed export, damaged data, and a destination that gained
records after preview. Check real sign-out, a second Apple ID, lost
acknowledgements, reinstall, and mixed signed versions. Keep the previous
local data private after sign-out and check that its work can be sent or
exported only after the prescribed re-verification. If both devices can start
locally, check the first-connection choice when a copy in iCloud already
exists. Test positive restore evidence and a returning phone both with and
without relaunch or deletion events. A normal offline launch stays editable.
Restore evidence pauses edits, and verified adoption fences obsolete writes
and quarantines old pending work. Exercise interrupted initialization, abort
before cutover, and recovery after losing the device that started the erase
or restore. Complete these signed account and recovery checks before
accepting product sync.
[Local cases A7 and A9–A11](Phase-B-design.md#automated-domain-and-local-store-cases)
· [Signed cases D4, D5, and D7](Phase-B-design.md#signed-mac-and-iphone-cases)

## 9. Try the release candidate as a practice owner

**Try.** Install a clean build through the chosen distribution route. Open a
workspace with fake data from Mac, take the phone offline for a working day, and check
what caught up when you reconnect. Find an answer in offline Help, open an
illustration, and return to the task. Update the installed build and check
that the data is still there. Use fake records for any pre-release trial
with another practice owner.

**Decide first.** Choose the distribution channel and supported phone and iOS
range. Confirm which workflows must pass the owner’s trial and whether the
measured background and cellular delivery meets the agreed freshness needs.
Approve the Help pass with platform-specific steps and pictures. Ask for
production schema promotion separately after the signed checks pass.

**Check.** Exercise the agreed parity workflows and failure paths on a real
phone with representative SlotIt data, including responsiveness, VoiceOver,
Dynamic Type, and upgrading an existing SlotIt database. Confirm that Help
opens in the release app. Verify About, copyable version/build, notices,
and icon. Once a populated Mac Release 1 fixture exists, verify first sync
from it using fake records and compare IDs, bookings, attendance, and balances.
Before enabling iCloud for
real client data, finish the signed release checks and smoke-test the promoted
environment with fake records after approval. [Representative data check](building.md#representative-data-verification)
· [Generate bundled Help](help.md#generate-help) · [Release acceptance](Phase-B-design.md#8-milestones-and-acceptance)

## Checks to carry through the stages

- Use a workspace with fake data through the normal app entry point. Reuse the shared
  Swift tests, and run the Mac regression for shared behavior touched by the
  slice. Use `dev.slotit.KeyboardVerification` for Mac verification builds.
  Record which workflows passed on a simulator and which passed on signed
  hardware. [Build and test guide](building.md)
- When adding an editable workflow, exercise Save, cancellation, retry, and
  any Undo or Redo that the Mac provides. Verify the shared rule that gives
  the feature its result and the user-visible path when a save or refresh
  fails. Once the workflow syncs, try receiving a change while its draft or
  review is open.
- Record Help work as screens change, naming affected pictures and what to
  capture. Use the one shared manual source when the Help pass is approved.
  [Manual update backlog](manual-update-backlog.md)
