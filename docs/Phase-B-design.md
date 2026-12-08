# SlotIt product design

This document holds workflow contracts, provisional choices, and acceptance
cases. Check [status](status.md) for scope and approvals before using a design
as an implementation brief. [ADR-001](ADR-001-shared-engine-persistence-and-sync.md)
governs architecture.

## 1. Workflows

| Workflow | Mac | iPhone |
| --- | --- | --- |
| Set up SlotIt | Start with an empty local copy of SlotIt or recover an existing backup. Set calendar time zone and hours, add clients and standing slots, and review iCloud state. For a first connection, check for an existing copy in iCloud before sending local data. | Create a local copy of SlotIt or open the data synced with the same Apple Account. An empty Mac can open data uploaded from iPhone. Browse and edit using the local copy. |
| Plan the day or week | Open to Today in the day timeline. Navigate by date and switch to week view. See standing proposals, scheduled and confirmed bookings, availability, conditions requiring attention, and cancellation history. From a client profile, add or retire multiple standing slots independently. | Open to Today in a day list, with a date picker and visible gaps, proposals, blocks, and holds. Tap for client name, available contact actions, appointment history for that booking, and balance. A desktop-only link is a labelled row. |
| Handle an absence | Enter inclusive whole dates or a dated partial-day interval. Preview newly vacant proposals and affected bookings. For a professional block, review every affected booking. Move or cancel the bookings explicitly. Withdraw the exception from the same view. | See absences and booking conflicts in the day list. Make individual dated changes. |
| Book, confirm, move, or cancel | Use the calendar or an appointment detail form. Dragging opens the same validation and save path as the keyboard-accessible date/time form. Review affected dates before committing a selection. Record confirmation after agreement by phone, in person, or through another channel. | Use Add or tap a row for Choose time, Confirm, or Cancel. Show old and proposed times, duration, confirmation impact, and any charge consequence before save. Use a date/time picker for every move. |
| Reconcile attendance | Open Unrecorded for a selected day. Review a preselected list of eligible past bookings and explicitly apply attendance. Change individual outcomes, enter actual time if needed, and correct prior entries from history. Enter purchases, refunds, and adjustments in the client ledger. | Record and correct attendance with the charge preview. Show the updated balance and sync state. Carry over supported purchase and payment edits and let the owner settle supported ledger disputes. |
| Resolve and recover | Review schedule and ledger conflicts separately, with both intents and their effects. Export a snapshot, inspect its summary, and run Replace when needed. | Review supported conflicts through the same rules as the Mac. Export a verified backup through Files. Open the restored data after a Mac-led replacement and keep unsent work available for recovery. |

The client profile provides a basic date-range attendance and ledger history on the Mac. It answers date lookup, counts, actual duration, purchases, and available units. The dedicated report, mail composition, and template workflows follow the initial vertical slices. Mac booked and confirmed cards show **Files** and **URLs** when the client has those references. Each button opens a single reference directly or lists multiple references by their profile names. The profile editor shows **Name** beside the filename or URL. Sync URL and labelled desktop-only reference metadata. Keep device-specific file access grants local. After moving to another Mac, relink missing files against the stable reference ID. The iPhone may open web URLs with the system browser.

With the current local Mac store, opening the workspace at startup brings up
**Settings** once per launch when SlotIt has no clients and no saved
pricing. Closing Settings leaves the calendar available. It opens again on
the next launch if both conditions still hold. The first-connection iCloud
lookup in the setup workflow applies when product sync is added.

## 2. Scheduling and commitment

### Standing schedule and exceptions

Weekly visits appear as scheduled appointments in Calendar. Move one with
drag or **Edit Appointment…**, skip one with **Skip This Visit…**, or
record attendance from 15 minutes before it starts. Group visits also offer **Planned
Attendees…**. **Lock Time** is optional and protects just the selected
date. **Unlock Time** makes it movable again.

Viewing a weekly occurrence or opening an editor leaves the schedule and
ledger unchanged. A saved move, lock, or attendance outcome can create
the dated booking. An attendance save commits the dated booking and
outcome together. Skipping writes a cancellation for that occurrence.
Other dates follow the repeating schedule.

**Book This Visit** commits an occurrence from its standing schedule. A
move keeps the original occurrence ID. An overlapping dated booking takes
precedence over an unbooked occurrence.

**Save Repeating Appointment** saves the series and its selected first
date as a dated booking in one transaction. That date must pass normal
booking checks for the save to succeed. If the first visit has ended, find
it in the Session Log’s **Needs Attention** and choose **Record
Attendance…**. Later dates follow the series until booked. Undo and Redo
apply to the series and first booking together while the edit remains valid.

Use **Edit Appointment…** and **This and Future Repeats** to revise a series
from a selected visit. Change its repeat pattern, date, time, or duration.
Review the new pattern and any booked dates and time locks affected by the
change. Earlier visits keep their times. Each edited repeat retains its
occurrence identity. A booked, moved, or skipped occurrence uses its place
in the series. [Series editing](#mac-calendar-sessions-and-purchase-follow-up)

Use **Edit Appointment…** on Mac or **Edit Visit…** in iPhone Day to
change **Repeats** before a visit starts. For a repeat, the editor opens on
**This Visit**. Starting repeats keeps the existing dated booking, along with its
time lock, note, and visit-specific attendees. The rule projects later dates
on the chosen cadence. To keep a single visit from a series, choose **This
and Future Repeats**, then **Never**. Keep the selected visit, booking it if
it was still projected, and preserve earlier occurrences. The review shows
which later bookings will be cancelled without charge, including moved and
locked bookings and any saved notes or attendee changes. Retain notes with
cancelled bookings in History. Check the preview again on save and commit
it with the updated schedule and pending sync intents. An interrupted save
leaves the series and dated bookings as they were.

Use Calendar or the [person’s Session Log](#personal-session-log) for dated
visit actions. Restore a skipped occurrence with its original identity.
Restore a cancelled booking at its last booked time after checking
availability. Check the booking, roster, attendance outcome, and applicable
conflicts again before committing a change.

- A standing slot has a client, weekday, exact local start, duration, and effective dates. Give each slot its own stable identity. Record hard availability windows separately from preferred windows. Fixed slots are ineligible for suggestions. Preferred and flexible slots are eligible within known availability. If availability is unknown, use a manual dated move. Start with explicit time ranges for preferences and availability. Named periods can follow when their meanings are agreed.
- Expand proposals only for the requested date range. A candidate must fit the client's constraints for its whole duration. Treat existing bookings, holds, blocks, and valid standing proposals as occupied when offering space to another client. A collision between standing candidates is shown as unplaced until the owner fixes it. Keep tentative capacity visibly distinct from committed capacity.
- A client absence removes intersecting uncommitted future proposals for that client. A new exception or working-hours change flags affected upcoming dated bookings for review while keeping their slots occupied. Withdrawing an exception restores eligible proposals and clears flags that depended on it. A committed cancellation or move persists. See [Mac blackouts](#mac-blackouts) for practice-wide blocks.
- Standing changes take effect from a selected date and apply to uncommitted occurrences only. Keep prior versions for history. A weekday change previews the last old and first new occurrence. If a weekday change leaves both the old booked visit and a new proposal in the transition week, show both and require explicit acceptance before committing the additional visit. Apply the same review when a cross-date move leaves a separate standing visit for that client on the destination day, even if the times do not overlap. Retiring a slot or deactivating a client stops new proposals from the effective date. Future dated bookings stay visible for review. Completed and cancelled bookings keep their client and occurrence identity.
- Use the calendar’s IANA time zone and civil date/time even when a device travels. Use elapsed minutes for duration and half-open intervals for collision checks. Reject a nonexistent spring-forward start and show an unplaced proposal. Use the earlier instant in a repeated fall-back hour. Show the calendar time zone when it differs from the device zone. Keep the calendar time zone fixed after setup in the initial release. A later zone migration needs a rule for future patterns and historical bookings.

### Dated lifecycle

| User action | Result |
| --- | --- |
| View a date | Compute proposals locally. Opening, refreshing, or revisiting a date writes zero operations. Browsing and manual one-offs have no rolling horizon. |
| Commit selected proposals | Default to a day or week selection, up to seven consecutive dates per action. Preview blocked or conflicting rows and require an explicit valid selection. Revalidate on save and commit the selected rows locally in one transaction. The owner can prepare multiple weeks in successive actions. |
| Add or edit a proposal | Saving Add commits a manual booking. Saving a proposed occurrence at another time commits it under its original occurrence ID. Selecting Confirm or Cancel on a proposal materializes the booking and the chosen action together. Use that path for changes the owner intends to communicate or has already communicated outside SlotIt. |
| Confirm | Record agreement about the current saved schedule effect. A saved booking without that agreement is Scheduled and occupies time. Record agreement independently from any communication status and outcome. |
| Unconfirm | Withdraw the known confirmations for the current saved visit. The visit stays booked at its current time and becomes eligible for a move, subject to the usual checks. Record the withdrawal in history. |
| Move or change duration | Keep the same appointment ID and original occurrence date, even across days. Validate the destination and record both times and an optional reason. Recheck working time, client availability, proposals, and holds. Allow an explicit owner override of a client's *availability window* for a manual booking after agreement. Overlaps with a booked or held interval and a professional block require clearing the conflict first. A changed date, time, or duration requires fresh confirmation. The previous confirmation remains in history. |
| Cancel | Save a dated cancellation and cause, freeing the slot when the cancel is settled. Show the proposed financial outcome and allow the owner to record it explicitly in the same local transaction. Keep the dated identity and suppress regeneration for the original occurrence. A concurrent move can keep the slot held. Rebooking a cancelled occurrence is an explicit audited reinstatement of that identity after validation. Reinstatement or resolution can make a booking active again with an existing cancellation outcome. Flag that combination for the separate ledger workflow in §3. |

In the selected date range, consider eligible preferred or flexible appointments for a same-day move into a known vacancy. Check the whole interval, preserve other standing reservations, skip unresolved conflicts, and exclude confirmed visits from automatic suggestions. Rank first by an improvement in preferred-time fit, then by earlier end to the working day, then by earlier target start and stable IDs. Show both times and the reason. Accept specific dates after revalidation. Dismissal writes nothing. In the four-Wednesday absence example, each accepted noon move is a dated change for Stefan. His following Wednesday stays at 15:00. If the absent client returns early, keep the accepted move booked and show the returning client’s colliding proposal as unplaced. A known valid standing proposal blocks a new manual save to its time until the owner explicitly changes or cancels that occurrence. A dated booking takes precedence if a standing proposal reappears after the booking was saved.

When booking or moving a visit across midnight in the calendar time zone, check each
participant’s saved availability window for the part of the visit on each
weekday. A weekday without a saved window imposes no restriction. A visit
ending exactly at midnight needs availability only through the end of the
preceding day.

The vacancy engine checks the full destination against the vacated
interval, saved availability, and existing claims. Client
availability accepts one hard window per weekday and an optional preferred
window. With only a hard window, an earlier finish can qualify. Unknown
availability yields no suggestion. Preview and acceptance share eligibility
checks. Revalidate selected moves inside one transaction, roll back a stale
batch, and reuse an unchanged accepted booking on retry.

A whole-day absence uses inclusive civil dates. A partial-day absence or
trainer block uses one calendar-local date with an exclusive end, which can
be midnight. Overlap suppresses unbooked occurrences and flags dated
bookings for review. An interval that touches only an endpoint remains
eligible. Booked visits keep their time occupied. Withdrawing the last
overlapping exception clears its flag and preserves explicit moves and
cancellations. Exception edits save with their pending sync operations.

The client profile backend stores contact details, an optional date-only
birthday, notes, labelled web and
desktop file references, and optional active and inactive dates. Visits can
start on or after the active date and before the inactive date. Standing
proposals and vacancy suggestions use those dates and archive periods.
Existing bookings keep their identities and times, and affected bookings
appear in the activity review list. The desktop file locator is local to the
installation and keyed by the stable reference ID. The Mac saves read-only
security-scoped bookmarks for files selected through the picker in the same
transaction as the profile revision and pending operation.

The Mac Clients view uses the same form for adding and editing profiles.
Choose, edit, or clear **Birthday** in the date pop-up before **Notes**.
First and last names are stored separately from the display name. A greeting
uses the nickname when supplied and the first name otherwise. For older
profiles the editor proposes a name split for review and puts the legacy
address text in Line 1. The Active and Archived lists share a fixed-width
sidebar and each filter by name or nickname as the owner types. The add
button is available in Active. Archive takes effect on the calendar-local date.
Restore reopens scheduling from the restoration date. Dates spent archived
stay excluded from standing proposals. Archived clients remain accessible
with their profile, [Session Log](#personal-session-log), and **Purchases**.
Workspace navigation stays at the top of both views, including when empty.

Practice Hours default to 08:00–22:00 every day in the calendar time zone.
Edit a weekday in Settings on either device. A weekday can have split hours
or no preferred hours. Mac Day uses the outer bounds and expands to include
visits and timed blackouts. iPhone Day shows available spans within the hours
and keeps all scheduled visits and blackouts visible. If a weekday has no
preferred hours, Mac shows the full day and iPhone omits available spans.
Visits can be booked and moved any time the ordinary scheduling rules allow.
Profile and hours edits append a revision and a pending sync entry together.
The additive migration takes a self-contained SQLite snapshot before
upgrading existing stores.

Cap batch booking at seven consecutive calendar-local dates. Exclude
confirmed visits from automatic move suggestions. The vacancy workflow can propose
moves for unbooked occurrences or scheduled standing bookings still at their
usual time. Acceptance rechecks confirmation and occupancy in the write
transaction. Moving preserves the original occurrence and its confirmation
history. Cancellation requires a reason and retains the dated history.
Cancelling a proposal creates a dated cancellation that releases its
reservation. Reinstatement rechecks the destination.

Local booking operations and their outbox entries commit together. SQLite
replay stages a change until its predecessors arrive. Identical standing
commits coalesce, competing schedule effects hold their times, and distinct
overlapping bookings remain visible. Resolution names every current
competing change and the chosen intent. Confirmation on the winning branch
still applies to that schedule effect.

## 3. Attendance and prepaid sessions

### Work without payments

During first setup, choose **Use Without Payments** or **Track Payments**.
Change the workspace's **Track payments** setting in Mac Settings or
iPhone **Settings → Account**. Existing workspaces track payments until
the owner turns them off. The setting follows the workspace through iCloud
sync and backup. It can be changed while working offline. If devices
disagree about the switch, new attendance is free until the owner resolves
the billing setting. An attendance record carries its saved payment terms,
so syncing a setting never changes an outcome already saved elsewhere.

With tracking off, create clients and groups without opening Pricing.
Enter a group's default visit length on the group itself. The group's
roster is independent of pricing capacity. Book and repeat visits, mark
attendance, and add named drop-ins and unnamed guests. Attended, no-show,
and cancellation outcomes use zero credit and create no payment issue.
Calendar, History, and Overview keep scheduling, attendance, and hours.
**Needs Attention** keeps missing attendance and scheduling conflicts.

The switch applies to newly recorded outcomes, including already booked
dates. Corrections keep any billing already recorded for the visit.
Correcting an uncharged no-show while tracking is off saves free
attendance. On a visit recorded with tracking off, corrections can add
attendees and guests without a charge after tracking is turned back on.
Prior receipts and balances remain in **Purchase History**. In client
**History**, turn on
**Billing history** to inspect charges and review existing payment issues.
Turning tracking back on resumes the saved pricing and client settings.

Verify on Mac and iPhone by creating clients and a group in a fresh
workspace, saving a one-time and a standing visit, and recording attendance
with a named and an unnamed guest. Verify the visit and guest count in
History, zero credit use, and the absence of payment prompts in Overview
and **Needs Attention**. Also check switching with paid and unpaid history,
out-of-order offline delivery, and restore.

Keep schedule, confirmation, and outcome visible as distinct facts. A past appointment is Unrecorded until the owner chooses an outcome. Default eligible bulk reconciliation to dated, uncancelled, conflict-free bookings whose scheduled end has passed. A past proposal can be booked and reconciled in one explicit action. Store actual start/duration when supplied, along with the scheduled time known when attendance was recorded. Preserve that context across a later schedule resolution.

In Mac and iPhone Calendar, individual **Attended** opens 15 minutes before
the scheduled start for solo and group visits, including standing occurrences.
**No-show** opens at the scheduled start. Saving a group with nobody marked
present follows the no-show cutoff. **Needs Attention** flags missing attendance
after the scheduled end. Use the saved outcome timestamp when validating synced
attendance so the same visit is accepted regardless of when a peer receives it.

| Outcome or ledger action | Recommended result |
| --- | --- |
| Attended | Use the recorded payer’s eligible session package by duration and billed headcount. Save **Needs Payment** when package credit is missing. No-charge attendees use zero credit. See [payer and package selection](#group-ownership-and-client-cards). |
| On-time client cancellation or professional cancellation | Record the reason and zero debit. |
| Late client cancellation or no-show | Classify explicitly. Default to zero debit. An account setting can allow a one-session charge for either reason, and the trainer selects the charge on the individual visit. Capture the reported cancellation time when known. |
| Purchase or refund | Record the payment date, session count, actual amount, and optional listed rate and note. Use recorded currency and amounts in minor units. Preview the refund amount and remaining balance. Cap refunds at the original purchase's available amounts and the client's available prepaid sessions, and route incompatible concurrent refunds to review. |
| Undo or correction | Append a linked correction that reverses the prior applied effect and, where needed, substitutes the correct outcome and charge. Show what changed, why, and the net balance effect. Never edit a historical entry or the balance field. |

An outcome and its charge intent commit together locally, including zero-charge outcomes. A schedule cancellation alone never debits the ledger. Where the owner records a cancellation outcome during the same save, it is an explicit ledger decision with the observed appointment context. Use a single outcome operation carrying its charge intent so a remote device never applies half of that decision. Within the ledger stream, use the ADR debit key `appt:<id>:reason:<reason>` for initial debits. Identical concurrent decisions apply once. Incompatible reasons, including an attended/uncharged no-show pair, or differing quantities for the same key apply zero appointment debit until reviewed. Corrections and resolutions are causal successors with explicit links to the entries they settle, so reinstating a charge after a reversal does not reuse the original effect as a second debit. Store the policy version and quantity chosen at the time. A later policy revision applies prospectively. Genuine purchases have independent IDs, even when their values match. Attendance count and balance derive from settled outcomes and applied entries respectively.

Daily value uses the applicable visit rate. The default rate starts at zero
until entered. A client rate overrides it. The unit-based ledger path
resolves guest price and extra usage from visit, client, and account terms
in that order. Extra usage can be zero, a quarter, a half, or one session.
A charged missed visit uses the regular visit rate. Attendance keeps its observed schedule, actual time when
provided, and the price and usage applied at recording. Daily value assigns
attendance to its actual date when known. Discounted payments and refunds
affect cash collected on their transaction dates. The local read APIs expose
projected value, recorded value, and cash collected separately.

The backend provides read-only previews for an outcome, a correction, and a
refund. Reconciliation commits explicit selections in one transaction.
Scheduling a cancellation alone writes no outcome or debit. Choosing an
outcome during cancellation writes both local operations and their outbox
entries together.

Use **Record Attendance…** for finished visits and correct a saved outcome
from the visit’s actions. The preview shows credit used or returned. The
store rechecks booking, attendance, and the displayed effect before
appending a linked correction. Clearing an outcome makes the visit eligible
for a new outcome after validation.

### When a booking returns after a cancellation outcome

If a concurrent move wins against a cancellation, or the owner reinstates a cancelled booking, keep the booking active and its slot occupied. Display the prior outcome and any applied charge beside it, with **Review cancellation outcome**. Schedule resolution and reinstatement leave those ledger facts intact. Apply this rule to charged and zero-charge cancellations.

On either device the owner can explicitly clear the cancellation outcome and
see the net session change before committing. That correction supersedes
the cancellation in the outcome projection, keeps its audit history, and
returns any units exactly once. Attendance becomes eligible after the
correction settles and the active booking passes normal attendance checks.
Until then, keep individual attendance entry and bulk reconciliation blocked.

Group corrections by the outcome decision they supersede, including any equivalent duplicate records. Identical concurrent corrections apply once. Incompatible corrections leave the previously settled outcome and its balance contribution in effect, with neither new correction applied until an explicit ledger resolution covers all competing heads. A subsequent attendance is a new causal outcome and consumes only its own authorized charge. A correction dispute continues to block new attendance entry until settled.

### When attendance and a move compete

When one device records attendance or a no-show and the other moves the
same booking offline, show the moved time and the outcome with the schedule
observed when it was recorded. The new slot stays occupied. Keep the recorded
outcome and any applied charge visible until the owner reviews both changes
on either device. Hold another attendance entry while the review is open.
Keeping the outcome settles the reviewed changes. Clearing it follows the
ordinary correction and reversal rules, after which the moved visit can
record attendance when eligible. A new relevant edit requires review again.
For a recorded group outcome, keeping attendance retains the booked roster,
the original billed duration and each payer’s exact receipt. A later
presence correction with the same payment terms uses that original charge.
Clearing the outcome returns the sessions charged for it. A move authored
after an exact Clear keeps attendance cleared. A move that missed it reopens
the comparison so the owner can confirm the cleared outcome at the new time.
An already collected upgrade payment stays in the payment history.

## 4. Proposed production data model

Use ADR-001's native SwiftUI apps, shared pure Swift domain, local GRDB/SQLite under Application Support, and private CloudKit operation sync through `CKSyncEngine`. The launch floors remain macOS 14 and iOS 17. Use one SlotIt dataset per Apple Account, with separate local account bindings and a dedicated production container. The approved restore design in §6 uses a stable private control zone and one active data generation at a time. Each restore attempt stages a fresh data zone. The PoC schema, container, harness, and adapter are disposable. [ADR-001 architecture and owner decisions](ADR-001-shared-engine-persistence-and-sync.md)

All synced business facts use an immutable record envelope with op UUID as record name, subject ID, kind, schema version, origin generation, authoring instant for display, causal predecessor IDs where applicable, and typed payload. Domain identifiers are opaque. Preserve unknown optional payload fields through import, migration, and export. Hold unsupported operations out of projection and expose a needs-update state if their semantics are required to interpret the subject. A receiver stages an op with missing dependencies until they arrive. A retry inserts by op ID. A same-ID payload mismatch goes to quarantine. Apply the log, outbox, and derived views in a single local transaction.

| Fact or local projection | Identity and proposed fields |
| --- | --- |
| Account settings revision | SlotIt data UUID, name, zone, shared locale display preferences, weekly working intervals, currency, default rate, balance warning and charging policy. Causal revision; unresolved competing settings suspend commands that depend on disputed settings. Installation view preferences stay local. |
| Client revision and reference | Client UUID, display/contact fields, notes, start and inactive dates. References have a UUID, kind, label and URL or desktop-only locator metadata. Client deactivation is an effective-dated revision. The client links to zero or more patterns, appointments, and ledger entries. |
| Pattern revision | Pattern UUID, client ID, effective range, weekday, civil start, zone, duration, flexibility, preferred windows and hard availability. Each revision carries the effective timeline for that slot, including retirement. |
| Exception operation | Exception UUID, calendar-wide or client scope, civil start/end, zone, reason, action (set or withdraw), predecessors. Editing is a new set. Competing live intervals or withdraw-versus-edit show a conflict and conservatively block the union of applicable set intervals until resolved. |
| Appointment operation | Appointment UUID, kind (create, move, cancel, reinstate, resolve), slot/cause, origin (manual or pattern ID and original civil date), optional exception reference and explanation. Manual UUIDv4. Generated UUIDv5 uses the standing series and its stable occurrence key. See [ADR-001’s domain boundary](ADR-001-shared-engine-persistence-and-sync.md#domain-boundary-needed-for-sync). |
| Confirmation operation | Appointment ID, confirmed schedule effect (date, start, zone, duration and its op provenance), authoring time and optional channel. Identical concurrent confirmations coalesce for display. An unconfirm operation withdraws the confirmation operations it observed. A separately recorded agreement remains active when it was outside that set. A newly settled slot after a move or time dispute requires explicit confirmation of the current version unless that version was confirmed on the winning causal branch. Returning to a previously used slot does not revive an older confirmation. |
| Outcome and ledger operations | Appointment and client IDs for attendance, classification, actual and observed scheduled time, charge reason, units and policy version. Purchase/refund/adjustment entries carry effective date, signed units, money in minor units where applicable, currency, reason and correction refs. A clear-outcome correction names the settled outcome decision it supersedes and has zero replacement debit. Resolves reference every current competing entry. |
| Local only | Rebuilt appointment, confirmation, outcome, client balance and conflict projections. Outbox, account/zone binding, CloudKit system fields and serialized engine state, restore journal, accepted account and generation binding, acknowledged baseline metadata, quarantine, file-access grants, and redacted recent errors. Local derived balances can be discarded and rebuilt. |

Store sensitive payload fields, including personal information, scheduling details, ledger data and reference targets, with `CKRecord.encryptedValues` from the first production schema. Leave the routing envelope minimal. Use additive schema changes and new local migration steps. Take a consistent pre-migration SQLite backup, including committed WAL contents, before migration. Protect the store and companions with device protection as set out in the ADR. Explain unlocked-device access, Apple recovery keys under standard protection, and the scope of Advanced Data Protection for encrypted CloudKit fields. The export is readable JSON and inherits protection from the owner's storage destination. Linked file contents stay outside the SlotIt dataset. [ADR-001 privacy and migration design](ADR-001-shared-engine-persistence-and-sync.md)

## 5. Offline conflicts and sync visibility

One owner switches between one Mac and one iPhone on the same Apple ID.
An offline edit can remain on the first device while the owner continues
on the other. Merge independent edits automatically. Make every supported
conflict reviewable and resolvable on either device after reconnecting.

- Commands use the local projection and save offline. Write the causal predecessors the authoring device has seen. Both devices reduce the same facts to the same result, independent of wall-clock timestamps and arrival order. Concurrent incompatible moves and move-versus-cancel produce one appointment with holds on both candidate intervals, including the interval the cancelling device observed. Identical schedule effects coalesce. Distinct appointment IDs that overlap remain visible and blocked for further booking. A hold occupies time while displaying the underlying intent instead of two confirmed appointments.
- Show side-by-side changes with the prior slot, each device's intent, and related confirmation and outcome history. Pick a schedule intent or first settle it and then move to another free slot. Resolve against all known maximal predecessors. Recheck validation and surface a newly arrived competing intent. Schedule resolution never writes the ledger. Ledger resolution never clears a schedule conflict. For pattern and profile changes, keep compatible fields and ask about competing fields. Pause affected expansion when an unresolved choice changes its result. Preserve booked rows and history.
- Display **Saved on this device** as soon as the transaction commits. Show pending count until server acknowledgement, last successful fetch, and conflict count. Distinguish Offline, Sync off, Unavailable (with reason), iCloud storage full, Sync stopped, and Restoring. An up-to-date indicator describes this device's last successful exchange. Offer Sync Now via the ADR adapter on each device. Recommend a foreground catch-up trigger on activation when sync is enabled. Test it separately from passive delivery. Coalesce fetches and let the engine schedule transient retries.
- On Mac, show **Review Sync Issues** with a red dot beside **Overview** when a conflict or iCloud recovery needs attention. Keep the **Clients** dot driven by the Session Log. Show routine sync status, pending edits, and **Sync Now** in **Settings > iCloud**. Use **File > Restore Backup…** to start a restore.
- On an ordinary offline launch or reconnect, an existing account-bound copy of SlotIt stays editable using its last accepted generation. Put new changes in that generation’s local outbox. Block transmission until the adapter verifies the bound account and active generation. A timeout, missing network, or incomplete ordinary fetch keeps sends paused and local edits available.
- Enter **Restoring** and mark the old projection stale only with positive restore evidence, such as a head that names an in-progress restore or a newer generation. Keep the write pause across a relaunch until the head verifies either a completed abort back to the same active generation or a completed replacement that the device can adopt. A reported deletion or `zoneNotFound` triggers a head check and stops sends. An unexplained missing zone or encryption-key reset enters its own recovery state with local work retained. Record the trigger in diagnostics. [ADR-001 offline and recovery states](ADR-001-shared-engine-persistence-and-sync.md#offline-behavior-and-sync-states)
- Sign-out hides the account-bound copy of SlotIt. Retain unsent edits in a protected account-bound store until explicit Export or Discard. The phone recovery prompt exposes the pending count. Require the original account to be reverified before opening or exporting its readable recovery snapshot. Label it as containing local pending work, let the owner choose the destination, and verify success before offering to discard the local copy. A different Apple Account opens a separate local store, either empty or downloaded from iCloud. It cannot send the prior account's operations. An unbound local copy of SlotIt can be uploaded after explicit choice and an empty-zone check. If the account already has SlotIt data, offer to export the local one and open the cloud copy, or use explicit Replace on the Mac.

### Complete SlotIt sync coverage

Every saved SlotIt SlotIt record and every operation that changes it must
go through the same sync mechanism on Mac and iPhone. This includes every
client and group field, account settings and pricing, standing schedules
and exceptions, dated bookings and confirmations, blackouts, rosters and
drop-ins, attendance, notes, follow-up, and accounting. Purchases, credits,
transfers, refunds, corrections, and conflict decisions are included. This
applies to SlotIt records created by a workflow on either platform.

- Commit each saved change and its pending operation together. Use the
  shared path for outbound delivery, receipt, replay, acknowledgement,
  conflict review, and verified backup and restore. Apply the shared domain
  rules regardless of which device authored the change.
- Compare concurrent edits against the state each author had seen. Merge
  compatible changes to different fields or independent records. Apply a
  matching effect once. When two edits give the same field different values,
  ask which value to keep and preserve the other changes. Treat a field as a
  meaningful editable value, such as a date and time with its time zone or
  an attendee identified by a stable ID. Use the same review flow when a
  combined result breaks a domain rule, including two bookings claiming one
  time or two visits using the last session.
- Both apps show the item, disputed field or effect, and supported choices.
  Saving a choice rechecks the reviewed changes, preserves independent edits
  and other disputes, and syncs the decision. Skipping keeps the dispute and
  any hold. A later save builds on the merged changes it has seen.
- Track completion against the full inventory of app write paths and stored
  records. Record derived views and device-private state separately. Resolve
  any ambiguity about SlotIt data with the owner before excluding it.
  A trial, one-way stream, backup-only stream, or subset of fields does not
  complete a record family. The name-and-phone slice is the first verified
  implementation of this contract. Full coverage includes the prepaid
  transfer on one device, spending it on the other, and verifying both
  balances after a restore.

### Client profile sync review

- On either app, edit the name on one device and the phone on the other
  from the same saved profile. Once both devices catch up, both cards show
  both edits without a review. An ordinary edit from the merged card keeps
  both changes. An explicit phone clear and equivalent edits also sync.
- When the devices save different values for a field, open **Review Profile
  Conflict** on either client card. Check the field label and the available
  values. **Skip for Now** leaves the review open. **Save Choice** saves
  the selected value and opens the next unresolved field. Check the
  exact values and remaining choices on both devices. A newly arrived
  alternative refreshes the review before a choice can be saved.
- While a review is open, the client card still shows settled details
  and opens History. Existing restrictions on profile edits, scheduling and
  payments apply. After the last choice syncs, make another profile edit
  and verify that it reaches the other device.
- Export and restore a merged profile and a profile with an open review
  using the same build. The restored values, choices and supporting
  revisions match the source. Resolve any remaining choice, then save and
  sync another edit from the restored profile.

## 6. Backup and restore

**Export on Mac.** Write a consistent, versioned `slotit-snapshot` JSON file with SlotIt data identity, export time, source generation, app schema version, canonical operation hash and count, and original op IDs. Include committed local work still pending in the outbox and identify that count in the summary. Verify the written export by reading and hashing it. Show date, client and booking counts, ledger summary, and reference inventory. Record the date of last verified export. Import verifies format, hash, supported semantics, and operation dependencies, then dry-runs the projection before changing the local data. Local-only replacement can complete offline.

### First local Mac recovery trial

**File > Back Up SlotIt Data…** saves the current SlotIt data. **File > Restore Backup…** previews the file and restores it into an empty local copy of SlotIt.
Any saved business record, including pricing or hours alone, makes the
destination occupied. Check again in the transaction that installs the
reviewed records. Cancel, a failed check, or an interrupted transaction
leaves the current SlotIt data available. A verified snapshot with no saved
records is valid.

Local format version 1 uses generation zero for an unbound store.
`content.tables` maps each record stream to named columns and rows. IDs
are UUID strings, JSON payload columns carry their original UTF-8 text,
and pending rows retain their stream and operation ID. Preserve local
sequence where it affects the projected view. The file includes the
calendar time zone and an inventory of linked documents. Device file-access
bookmarks stay on the source Mac.

`operationCount` counts operation records across streams. `operationHash`
is a SHA-256 digest over the named business streams and their supporting
relations. Each stream contains sorted SHA-256 hashes of its rows, keyed
by column name, with JSON object keys sorted and local sequence omitted.
`contentHash` covers the export time and all snapshot content, including
local ordering and pending edits. Both use compact, sorted-key UTF-8 JSON.
Verify the file before recording the last successful export.

### Approved design for cloud-bound Replace

Follow [the rotating-zone protocol in ADR-001](ADR-001-shared-engine-persistence-and-sync.md#approved-production-restore-2026-11-24).
On Mac, preview the snapshot, balance and pending local changes before
Replace. Offer a verified pre-restore export. Show the prior projection
as stale until the app verifies an abort to the same generation or
adopts the replacement. An export can recover pending local changes.

When a fresh Mac finds an existing shared workspace, it asks whether to
sync, restore a backup, or start over before downloading the data.
With the shared workspace open, choose **File > Start Over…** on Mac or
**Settings > Account > Start Over…** on iPhone. Both require a verified
online connection and explicit confirmation before publishing an empty
replacement for all devices and discarding old unsent work. The initiating
device shows **Starting over…** after confirmation and keeps it visible
until the empty workspace opens or the app returns to recovery. After
opening the empty workspace, the device that started the erase opens
**Settings** on Mac or **Pricing Settings** on iPhone. You can close the
editor and set up pricing later. An iPhone opening a replacement from
another device shows **Updating SlotIt from iCloud…**.
On the iPhone that started the erase, **Review Interrupted Erase…** can
continue the same attempt or cancel it while the protocol still allows
cancellation.

The restored data opens on each device without a review of individual
changes. Edits made after the backup that already synced are rolled back by
the replacement. The owner needs one action to discard all unsent edits
from the replaced data on the other device. That action must leave
edits made in the restored data alone. Confirm the permanent discard
and explain that a backup made on the Mac cannot contain edits that never
left the iPhone.

## 7. Owner decisions

Settle these choices when their slices come up.

| When | Decision |
| --- | --- |
| Mac daily-use acceptance | The owner confirmed the Mac meets their daily-use needs and approved the iPhone development plan. |
| Sign-out and replacement recovery | Confirm which backup versions to support and how the owner recovers unsent work. |
| Sync acceptance | Decide what background and cellular freshness the practice needs. Compare against signed measurements and the foreground catch-up path. |
| Distribution | Choose the iPhone distribution channel before submission. See [ADR-001](ADR-001-shared-engine-persistence-and-sync.md#distribution-decisions). |

## 8. Milestones and acceptance

Check each approved slice through its normal entry point and the relevant
failure cases. Use the [representative data harness](building.md#representative-data-verification)
when a change affects performance with a representative volume of records or store recovery.

The owner’s daily-use acceptance cleared the iPhone development gate.
Use physical devices, fake clients, and the dedicated development
environment for signed checks. Complete signed account isolation and
recovery before advancing the signed sync milestone.

Release 1 is the local Mac app for real client and booking records. Verify the
distributed package on a clean Mac and check that replacing the app
preserves the saved data. Use device protection and verified exports for
local recovery. When the owner declares Release 1, retain a populated
Release 1 database and a verified export made with fake clients. Use both
to check future upgrades and recovery. Append a migration when a change
affects a shipped database.

Before enabling iCloud sync with real client data, finish the signed cases
below. Include first sync from a Release 1 copy of SlotIt with saved records. The Mac
publishes the existing data with its original IDs, and the iPhone
shows the same bookings and balances. Check account isolation, recovery,
immutable operation transport, adoption without a deletion event, and
independent schedule and ledger resolution. Compare background and
cellular delivery with the owner’s freshness criteria. Use separate owner
authorization for production schema promotion, then smoke-test the
promoted environment with fake clients.

### Automated domain and local-store cases

Use fixed clocks and test both operation arrival orders for concurrent cases. Numbers in parentheses map to the [brief's acceptance scenarios](../SlotIt.md#18-acceptance-scenarios-for-planning-and-testing) and its [platform additions](../SlotIt.md#additional-acceptance-cases).

| ID | Exercise and expected result |
| --- | --- |
| A1 | **Standing stability and commitment (1, 5, 21).** View four weeks of Mon/Wed/Fri twice on both projections. Expect the same slots and occurrence IDs and an unchanged log. Explicitly commit one week. Change the client's preference and the standing start from next week. The confirmed dated visit retains its time and ID. Each later eligible uncommitted occurrence follows the effective standing revision. Changing weekday midweek previews both visits and requires explicit acceptance before committing the extra visit. Commit the same proposal offline on two stores. One logical booking. Different committed times for that same occurrence produce one held conflict. |
| A2 | **Absence and blackout (2, 6).** Enter a four-Wednesday noon absence for client A. The eligible noon proposals vanish only for those dates, and a committed noon appointment keeps its hold. Add a partial-day practice blackout cutting into a 90-minute visit. It pauses the whole visit, including a confirmed one-off, and rejects a new overlapping save. Check that paused visits create no expected usage or attendance reminder. Shorten and remove the blackout. Eligible visits resume with their original time locks when the last overlapping block is gone. Explicit moves, skips, cancellations, and ledger history survive. Repeat the block, skip one date, and edit from an earlier repeat. Verify the remaining covered visits stay paused. |
| A3 | **Move, confirm, cancel and reinstate (5, 16).** Confirm Stefan's Wednesday at 15:00, move it to Thursday at noon, and verify the old confirmation is historical and Wednesday does not regenerate. Reconfirm, then cancel. The slot is free and the record stays in history. Reinstate after checking collisions. A 90-minute slot touching another interval at its endpoint is allowed. A slot overlapping by one minute is refused. A cross-date move that leaves a separate standing visit on the destination day requires explicit acceptance even when the visits do not overlap. |
| A4 | **Outcome and balance (7, 8, 9, 13).** Seed a ten-session purchase. Advance the clock past a visit and verify zero charge. Record a 90-minute attendance and expect 9. Record an on-time cancellation, professional cancellation and default no-show and expect 9. Correct the attendance to an uncharged outcome and expect 10, with both entries visible. Enable the proposed charge policy for a later no-show and expect 9 without any retroactive debit. Refund two eligible units and expect 7. Verify exact-date lookup uses actual time if supplied, with scheduled context retained. Repeat with no eligible prepaid package and expect attendance, **Needs Payment**, and zero debit until an eligible session is applied. |
| A5 | **Causal convergence and correction (8, 17, 21).** Apply concurrent move/move, move/cancel, two distinct bookings claiming one slot, client active/inactive edits, and concurrent pattern revisions in both orders. Expect the specified holds, visible conflicts, suspended expansion and preserved histories. A resolve omitting a maximal competing op is refused. Deliver duplicate attended, conflicting units for the same reason, attended vs. uncharged no-show, and incompatible refunds/corrections. Verify one debit for duplicates and unresolved inconsistent effects held for review. Resolve schedule and ledger in both sequences and verify each affects its own projection. |
| A6 | **Civil time (15).** Expand Wednesday 15:00 before and after DST in Europe/Amsterdam and see 15:00 locally in both weeks despite differing UTC offsets. Reject 02:30 in the spring-forward gap. Resolve 2026-11-01 01:30 in America/New_York to the earlier occurrence (UTC−04:00). A device zone change does not alter the intended appointment. |
| A7 | **Durability and format (12, 14, 19, 21).** Interrupt a local write and retry, verifying that the ledger intent and outbox are atomic. Migrate an older database with an unknown optional field and round-trip it. Export pending work and restore original IDs on an empty install. Reject unsupported formats and corrupted hashes without altering the open database. Run restore with an intentionally empty verified baseline and reject an unmarked empty fetch. Verify post-restore edits do not invalidate the baseline. Reject changed payloads with the same IDs and verify an identical digest across arrival orders and unknown optional-field round trips. |
| A8 | **Active booking with cancellation history (7, 8, 17).** Start with ten visits. Charge one for a late cancel while a peer moves the booking. Resolve to the move and expect an active booking, review flag, and balance 9. Exclude it from attendance and bulk reconciliation. Clear the outcome on Mac and expect 10, then record eligible attendance and expect 9. Repeat with explicit reinstatement and zero-charge cancellation. Deliver duplicate clears and differing corrections in both orders. Verify the reversal applies once after settlement. |
| A9 | **Offline startup and restore state (13, 18, 19).** Launch a verified local copy of SlotIt offline and commit an edit. Simulate an ordinary head-check timeout. Keep edits available, outbox durable, and sends paused. Reconnect to the same generation and send once. Separately, observe an in-progress restore or newer-generation head. Verify stale read-only state across relaunch and quarantine old pending work on adoption. An unexplained missing head retains local work and pauses sends. |
| A10 | **Restore coordination (12, 14, 19).** Race two attempts against one head and require a single winning transition. Lose acknowledgements after staging, Cutover, retirement, or publication. Resume the matching attempt without changing IDs. Verify first-install behavior during initialization and after publication. Delay an old-zone request across cutover and verify it retains its full original record ID and cannot be retargeted. |
| A11 | **Lost restore initiator (12, 14, 19).** Lose the initiator, journal and snapshot with a partial target and an intact old zone. Verify abort restores the prior binding and pending edits, and a delayed staging worker cannot retire that zone. Repeat for first setup and expect Uninitialized. Race abort and Cutover in both orders, including a lost acknowledgement, and verify only the winning transition takes effect. Losing the initiator after Cutover must allow a second Mac to finish from the verified staged baseline, both before and after old-zone retirement. A missing old zone before abort, or a missing or invalid target after Cutover, stays paused until authorized recovery. Verify a fresh attempt uses a new generation and zone ID. |

### Signed Mac and iPhone cases

Use a dedicated test workspace with fake clients and signed builds. Record versions, entitlement/environment, process continuity, network state, outbox acknowledgements, receiving fetch and apply events, and resulting op IDs. For real-offline cases isolate each device at the network level. On iPhone verify both Wi-Fi and cellular are disabled or blocked. Confirm pending outboxes and absence on the other device before reconnection. A log fixture complements a device result when a CloudKit event cannot be forced reliably.

| ID | Exercise and expected result |
| --- | --- |
| D1 | **No-relaunch workflow (16, 18).** Reproduce the [prototype delivery conditions](PoC-findings.md#two-device-live-sync-test-2026-11-24) using a saved dated move from iPhone to Mac, then a Mac edit to iPhone. Foreground the open Mac and restore iPhone Wi-Fi as in the recorded conditions. Expect the receiving device to show the same ID and intended slot, no extra booking, and unchanged standing rule. Save and sync a phone edit with the Mac off, then confirm the Mac fetches it when back. Verify in the development zone that each move appends an operation, the create remains unchanged, and projections have no upload mapping. Check that a sender acknowledgement does not claim remote delivery. |
| D2 | **Passive and cellular delivery (18).** With Mac awake, app open and window backgrounded, send from iPhone and observe receiver logs for ten minutes without activating the Mac, making an explicit fetch, or relaunching. Record delivery time or time-out, then foreground and verify catch-up in the same process. Repeat in the other direction with iPhone Wi-Fi disabled, cellular data allowed, and the app in the foreground on a working cellular connection. Keep activation and manual refresh out of the observation window. Ten minutes is a test observation bound. Decide release implications against the owner's freshness requirement. |
| D3 | **Real-offline conflicts and ledger (8, 17).** On disconnected devices move a 12:00 visit to 16:00 on Mac and cancel it on iPhone. Reconnect and expect a single unresolved appointment with holds at 12:00 and 16:00. Try to book a second person in either hold. Save must fail after both holds are visible. Test an unseen remote race separately and verify both bookings remain visible with an overlap flag. Resolve against both intents and verify convergence. Repeat separate runs with duplicate attended and attended vs. no-show. Verify one charge and no charge pending review respectively. Create both a schedule and ledger conflict on one booking and resolve each independently on real devices. Check the charged-cancellation case from A8 in the Mac ledger and iPhone day view. In a separate run, settle two offline attendance claims on the final prepaid session. Verify that one uses the session, both keep their attendance, and the other appears in payment review on both devices. |
| D4 | **Availability, interruption, account, and mixed versions (13, 18).** Disconnect during a send, restart, and get one op and one dated row. Exercise an ordinary offline cold start, iCloud disabled or unavailable, and full quota. Use fault fixtures for errors that cannot be staged on hardware. Verify local saves survive relaunch and pending work catches up on the same generation once available. Reinstall after acknowledgement and recover the booking. Exercise real sign-out with an empty outbox, pending-work Export and Discard, and a second test Apple ID. Verify that only the original account can reopen or export its protected SlotIt data, cancelled or failed export preserves pending work, and no prior-account records appear on or upload to the other account. Exercise old and new signed builds exchanging an added optional field in both directions, preserving it through export. |
| D5 | **Restore across a reset (12, 14, 19).** Export S0, then sync a move and charge. Keep iPhone offline with an additional unsent move and an unsent attendance on a different booking that has no settled outcome. Restore S0 on Mac. Test an iPhone returning during the incomplete upload and a separate run reconnecting after completion without relying on a deletion event. Test both a running phone and a relaunch. Check that the previous projection is labelled stale until verified, obsolete sends are fenced, discarded work is quarantined, and schedule, IDs and balances match S0. Interrupt the initiator before manifest acknowledgement and after old-zone retirement. Resume the same attempt, verify IDs and balances, then apply a later edit and verify the baseline remains valid. In the development container delay a request bound to the old zone until after cutover. Verify the old zone stays retired and no write lands in the replacement zone. Exercise zone-not-found variants and competing head updates with fixtures. |
| D6 | **Practical companion and desktop workflows (9, 13, 16).** With a local copy and no network, navigate to any date, inspect contacts, add and move a dated appointment using the picker, confirm, cancel and record an outcome. On Mac, do the same through the keyboard-accessible form and reconcile a day with an excluded no-show. Verify the charge previews, history and sync labels. Verify the client history view answers whether a person attended on a particular date. |
| D7 | **Lost-initiator restore recovery (14, 19).** In the signed development environment, make the initiating Mac’s journal and source snapshot unavailable and recover using a clean Mac session on the same account. Before Cutover, abort a partially staged attempt with the old zone intact. Verify the iPhone resumes editing, sends pending work to the same generation once, and retains its schedule and balance. Resume a delayed staging worker and verify it cannot retire the active zone. In separate runs lose the initiator immediately after confirming Cutover and after retirement. Attempt abort and verify refusal, then finish from the cloud baseline alone. Verify the restored operation IDs and ledger balance on Mac and iPhone, and that obsolete pending work never reaches the target. |

### Additional feature cases

- **Suggestions (3, 4).** Given four noon gaps and an otherwise fixed week, show Stefan's eligible same-day moves in repeatable order. Declining writes no ops. Accept two specific dates and verify only those appointments move and the normal recurrence remains.
- **Reports and links (9, 11, 20).** A built-in date-range report agrees with settled attendance and ledger projections. On Mac open the single reference or choose among several, with a relink action for a missing file. On iPhone a desktop-only reference is labelled and a valid web link opens through the system browser.
- **Communication if selected (10).** Review affected recipients and remove one before creating drafts. Check old/new details and distinguish an update from a request for agreement. Opening a system mail draft records Prepared. A separate explicit action records owner-reported sending, and confirmation requires evidence of agreement.

## 9. Roadmap workflows

### Mac Overview

Open **Overview** or press **⌥3**. Start in **Week** with today selected.
**Day**, **Week**, **Month**, and **Year** share the selected date in Overview.
The picker, **Today**, arrows, and **⌥←** / **⌥→** use the calendar clock and
the same Sunday-first weeks as Calendar.

- **Hours worked** uses recorded attendance and its actual time if supplied.
  **Hours to work** counts eligible dated visits and available standing repeats
  ahead, including the remaining minutes of a session in progress. Skips,
  blackouts, and bookings needing a new time or a resolution contribute zero
  forecast hours. When two proposed repeats overlap, both need a new time.
  A dated booking keeps its slot when a repeat overlaps it. Day and Session
  Log flag each unplaced repeat, and it contributes zero hours and expected
  revenue. Show elapsed minutes in an in-progress session separately.
  **Total hours** adds worked and remaining minutes.
- **Earned** sums settled session charges before sales tax. Divide the
  discounted, pre-tax receipt value across its sessions and round each use to
  the currency's minor unit. Transferred credits carry the weighted value of
  their source purchases. Include settled upgrades and recorded missed-visit
  charges. Attribute a group visit's charges to the group, including charges
  to self-paying attendees. Count the group's work time once.
- **Expected total** adds the estimated amount for upcoming and in-progress
  visits at the payers' current price-plan rates before sales tax. For a
  booked group visit, price the group-billed attendees at the current
  owner’s rate, even when that owner joined after booking. Use the saved
  roster and the visit’s attendee plan for the headcount.
  An in-progress visit contributes its full estimate. Keep currencies
  distinct. Clip hours to the period and assign the entire visit value to the
  date it started, using actual attendance time when supplied.
- **Day** lists individual visits. In longer periods, click a client or
  group row to show that period’s sessions in time order beneath its
  subtotal. Each session shows its date, time, status, **Earned**, and
  **Expected total**. A row stays open while changing periods if its client
  or group appears in the selected period. Flag visits awaiting attendance,
  payment, a configured rate, or a resolution. Browsing and clock updates
  are read-only.
- Click a session in **Day** or in an expanded row to open its scheduled day
  and select its card in the Day calendar. If the card is unavailable, open
  the day. **Back** returns to the same Overview period and puts the session
  back in view when it is still in the report. Expanded rows stay open.

### Mac Calendar, Sessions, and purchase follow-up

- The Day view header groups the previous-day arrow, compact macOS date
  picker, and next-day arrow on the left, followed by the weekday and date
  heading and **Today**. A date selection updates Day view immediately.
  Click outside the native calendar to close it. Each arrow moves one day
  in the calendar time zone, and **Today** returns to its current date.
- When **Today** is pressed in Day, or Day opens on today's date with
  **⌥1**, **⌘1**, or the **Day** tab, place the current calendar time about
  a third of the way down the timeline as its bounds allow. Today includes
  the full calendar day so the marker works outside scheduled hours.
  Day shows a red dot and dotted rule at the current time. Week puts the
  same marker between the entries that have started and those still to come
  in today's column. Week, Month, and Year circle today's date in red.
  The markers update each minute without following the clock with scrolling.
- **Day**, **Week**, **Month**, and **Year** beside Calendar and Clients
  share the selected date. Day is the default. Week shows Sunday through
  Saturday in the calendar time zone. Month shows every date in its month
  in a Sunday-first grid. Picking a date highlights it in Week and Month.
  The arrows and **⌥←** / **⌥→** page one visible period at a time.
  In Week or Month, double-click a date or focus it and press Return to open
  it in Day. The same gestures on an appointment open Day with that visit
  selected and in view. After a date or appointment jump, **⌘[** restores the
  source view and its selected date. **⌘]** opens the destination again and
  reveals the visit when opening an appointment.
  Session Log's **Show in Calendar** and Overview's visit links select and
  reveal the same card. If a card is unavailable, open its date.
- Year shows January through December as compact Sunday-first calendars in a
  scrollable grid. The date picker and **Today** stay above the grid. Year
  highlights today and the selected date. Paging keeps the month and day
  when possible and selects February 28 when February 29 is unavailable.
  One click moves the selection immediately. With Year focused, Left and
  Right move one day and Up and Down move one week. The grid brings the
  chosen month into view when the selection crosses a month or year boundary.
  Double-click a date or press Return to open Month at that date. VoiceOver
  exposes each date with its selection and Today status and an **Open in
  Month view** action.
  Use **⌘[** and **⌘]** to retrace Year → Month → Day.
- Week lists dated appointments, standing visits, and timed blackouts in
  start-time order. Timed blackouts show their start and end times with the
  same slate colors as Day and stay visible under a client filter. The
  seven columns scroll together when a day extends below the window, with
  the dates and blackout indicators at the top. In Day, Week, and Month,
  one-time appointments are blue. Repeating appointments are purple with a
  repeat symbol, including saved and moved visits. The Day card’s side stripe
  still signals low session credit.
- Month shows as many appointment rows as fit. When rows overflow, the
  clock shows the total matching appointment count. Other dates fill from
  the earliest appointment. On an overflowing Today cell, only visits in
  progress or still to come appear, in start-time order. The rows update as
  visits end. When all rows fit, Today shows the full schedule. The separate
  blackout symbol stays visible while filtering. **Filter by client**, beside
  **Today**, keeps its query across Week and Month and matches the client
  name, nickname, group name, and saved group members. Browsing and filtering
  leave booking, attendance, and charge records untouched.
- Opening Clients keeps keyboard search available with the focus outline
  around the search field. Use the card’s [Session Log](#personal-session-log)
  for visits and **Purchases** for the person’s account history.
- **Buy Sessions…** keeps the unit price and quote visible while editing
  quantity. An empty or invalid count displays zero totals and disables
  **Record Purchase**. The unit price and discount start with the configured
  terms. The money and percentage fields edit the same discount. The last
  edit determines the charge, and a money entry keeps its exact currency
  amount. The saved purchase retains the final terms and calculated tax.
- Day view cards show **Time locked** or **Needs a new time** when applicable.
  They also show recorded attendance or planned drop-ins when available.
- Right-click empty Calendar space for **New Appointment…** and **Clients**.
  In Day view, **New Appointment…** starts at the clicked time rounded to the
  nearest 15 minutes on the displayed date. The start time is editable.
  Visit actions put attendance and planned attendees before time lock,
  **Edit Appointment…**, and **Delete…**, when applicable. Add an actual
  drop-in inside **Record Attendance…**. Use **Planned Attendees…** for an
  expected attendee.
- **Delete…** can remove one visit or end a repeating schedule from the
  displayed calendar date. Ending the series reviews saved bookings from
  that date, including locked bookings, before cancelling them. Recorded
  attendance and past visits remain available. Earlier upcoming repeats keep
  their schedule.
- **Edit Appointment…** offers **This Visit** and **This and Future Repeats**
  for a repeating visit. **This and Future Repeats** offers the repeating
  presets from **New Appointment…**. A change to the repeat pattern can
  be saved on its own. **Review Changes** shows the current and new
  patterns, the new first date, each booked visit's old and
  new time, and any time locks that saving will clear. **Save Changes** applies
  the new rule and the reviewed booking moves together. An elapsed visit can
  anchor a revised schedule and retains its historical booking. Preserve booking
  identities, saved rosters, and prior revisions. If the new pattern has no date
  for a booked visit, or the review becomes stale or has a conflict, save no
  part of the batch.
- A group member can keep and add personal repeating visits. **New
  Appointment…** in the Session Log opens the shared booking editor.
  **View** on a named planned attendee opens their profile. The group name
  opens its member list. Back restores the same planned-attendee draft.
- **New Appointment…** offers **Never**, **Daily**, **Weekdays**, **Weekends**,
  **Weekly**, **Biweekly**, **Monthly**, **Every 3 Months**, **Every 6 Months**,
  **Yearly**, and **Custom…**. Under **Monthly**, choose the date or the
  ordinal weekday of the first visit. That visit anchors the series in the
  calendar time zone.
  The first date for **Weekdays** must fall Monday through Friday. The first
  date for **Weekends** must fall Saturday or Sunday. Repeats every three
  or six months use the same day of the month. **Yearly** uses the same
  month and day. Skip periods that have no matching date or ordinal weekday,
  including non-leap years for February 29. Preserve existing weekly
  occurrence IDs and give each matching day its own identity. Count recurring
  drop-ins against the series' actual cadence.
- **Custom…** repeats on one or more selected days every chosen number of
  weeks. The first date must fall on a selected day and anchors the rule to
  the Sunday-first week shown in Calendar. The rule starts on that first
  date, and all selected days in later active weeks use the same start time
  and duration. A skip affects one date. Changing future repeats from the
  middle of an active week preserves earlier visits in that week. Hourly
  repeats are outside the scheduling scope.
- Use a bounded app-session history for checked Undo and Redo of saved edits.
  Text undo retains its normal behavior. Reversals append operations and check
  current revisions and dependent bookings or session uses before writing.

These workflows add detail to the [product brief](../SlotIt.md) and the
milestones above. Ordering, screen design, and inclusion in the first
daily-use release are open. Use the examples to agree on slices and their
checks with the owner.

### Mac keyboard driving and Undo / Redo

1. **Keyboard driving in Calendar, Clients, and Overview.** Use **⌥1** for
   Calendar, **⌥2** for Clients and its search field, and **⌥3** for Overview.
   Use **⌘F** to return to client search. In **Navigate**, **⌘1**, **⌘2**,
   **⌘3**, and **⌘4** select **Day**, **Week**, **Month**, and **Year**.
   In Overview they change the report period in place. From other screens
   they open Calendar in the chosen view. Calendar and Overview each keep
   their own selected date when switching periods. In the main workspace,
   **⌥1–⌥3** run before text entry. With **Search clients** focused, **⌥2**
   selects the current query for replacement. Verify all seven bindings in
   the isolated Mac app, including **⌥1–⌥3** and **⌘2** from focused client
   search and Back returning to Clients. An appointment sheet keeps its own
   text input.
   In Calendar, use **⌥←** for **Previous Day** and **⌥→** for **Next Day**.
   Both commands appear in **Navigate**. Preserve word movement in text fields.
   Typed searches filter the sidebar by client name or nickname. Keep macOS
   word completion and inline prediction off in **Search clients**.
   If a query is present, focusing search by shortcut selects it so typing
   replaces it. Use Down or Up to outline a match and Return to select it.
   Return with no outline selects the first match.
   Use **⌘E** to edit the selected active client, **⇧⌘A** to switch between
   Active and Archived, and **⌘N** to add a client from Active. Calendar
   keeps its own **⌘N** booking action and **⇧⌘N** for Create Client.
   The profile editor opens at First name. Use Tab and Shift-Tab to move
   through fields, including Notes, and **⌘S** to save. The profile editor
   and the new-client card scroll focused fields into view. Return adds lines in Notes.
   See the File, Navigate, and Clients menus for the commands.
   In the isolated Mac app, go from the
   Calendar to finding, editing, and saving an existing fake client,
   then browse Archived, add a client, and return to Calendar without a
   mouse. Check multiple matches, no matches, disabled actions, and
   **⌘[** and **⌘]** history.
2. **Saved Undo and Redo.** The Edit menu names the available action.
   Use **⌘Z** and **⇧⌘Z**. Text editing has its own undo history. The app
   keeps up to 100 saved edits per launch, including profile edits, archive
   and restore, edits to existing groups, pricing, bookings and series,
   planned attendees, and purchases and purchase edits. A new saved edit clears Redo. Reversal appends
   checked revisions and outbox entries. Profile reversal restores affected
   device-local file links in the same transaction. Invalidate stale
   history when a later edit prevents reversal. A failed write can be
   retried. Attendance corrections and refunds have their own workflows.
   Check labels and availability, successive edits, a new edit after Undo,
   text-field undo, a stale revision, and a failed outbox write. Reopen
   the store and verify the last successful change and its outbox entry.

### Mac calendar selection and deletion

A click selects one calendar card and outlines it. Double-click or Return
opens **Edit Appointment** for an editable booking. Right-click offers
**Edit Appointment…** where available and keeps the existing visit actions.
Dragging an editable booking still moves it through the existing review.

Press Delete on a selected card or choose **Delete…** from its menu. The
confirmation shows who, when, and whether ending the series is available.
Return and Escape dismiss with **Cancel**. **Delete This Visit** skips a
proposal or cancels a dated booking, releasing that time. Resolve or clear
recorded attendance before deleting its visit. **End Series From This
Date…** reviews affected bookings, including locked bookings. Ending or
skipping preserves recorded attendance and payment.

Check the selection outline and all three editing gestures, both ways to
open the confirmation, both ways to keep the visit, and disappearance
after deletion and relaunch. For solo and group proposals, check that a
skipped date leaves the following repeat available. When ending a series,
check that later proposals disappear and the chosen bookings are cancelled.
Check a booked visit with recorded attendance.

### Mac profile draft safeguards

A pencil shows beside a client with an open profile editor,
including when another client is selected. Saving or cancelling clears
its pencil. Escape and **Cancel** close the current editor immediately
when its draft is unchanged. For a changed draft they show **Keep Editing**
and **Discard Changes**. Escape and Return both keep the draft and
return focus to the editor.
Quitting or closing with changed profile, group, or new-client drafts shows **Review Changes**
and **Leave Without Saving**. Escape dismisses either warning in place
and keeps every draft. Review clears the search if needed and opens
the first changed draft. An open editor with no changes needs no warning.

Quit also checks the open session note and Pricing Settings, including a
duration typed before choosing **Add Duration**. **Review Changes** brings
the editor forward with its draft intact, including after a failed save.
**Leave Without Saving** quits and keeps the last saved values.

**Create Client** opens a blank card in the right pane. The client list and
search remain available. Return in search opens a client while the new card
remains under **New Client Drafts**. Only **Save Client** creates the client
record.

With two fake clients, edit one profile and switch to the other. Verify
the pencil remains, the warning includes the hidden draft, and reviewing
returns to it. Save or cancel each draft and verify the pencil and warning
clear. Check that neither quit nor close silently discards changed drafts.

### Purchase quote acceptance

Verify a discounted purchase in fake data. At $100 each with 12% off,
20 sessions total $1,760. Cancelling the quote makes no ledger change.
Saving records the terms and adds the sessions once. With 12% tax included,
an $810.00 charge shows $723.21 before tax and $86.79 in tax. Changing the
pricing plan or tax later leaves recorded amounts intact. [Pricing and packages](#revised-group-and-package-direction)

### Personal Session Log

[Slice status](status.md#mac-client-card-and-session-log)

**History** on the client card opens the Session Log with **History:**
followed by the client’s name. Put the filter selector and search field
on the left and **New Appointment** on the right. A fresh opening selects
**Needs Attention** if the client has an awake issue, or **History** otherwise.
Back and Forward restore the search and selected filter. Resolving the
last issue while viewing **Needs Attention** shows **No sessions need attention**.

| Filter | Visits and order | Actions |
| --- | --- | --- |
| **History** | Visits the person attended, including named drop-ins, newest first. | Edit attendance or review payment where applicable. |
| **Scheduled** | Upcoming and in-progress visits, earliest first, starting with today. Mark repeating visits. | View planned attendees, edit the date and time, and use applicable booking actions. |
| **Needs Attention** | Visits with an unresolved issue that is awake, newest first. Show the reason, such as missing attendance, payment due, or a booking conflict. Include saved bookings that finished earlier today. | Open the applicable attendance, payment, or booking review, or choose **Sleep Until…**. |
| **Skipped and Cancelled** | Skipped and cancelled visits, newest first. | Restore where available. |

Each row shows start date, start time, duration, the group name when
applicable, the charge column, and an **Actions** menu. Use the actual time
and duration when recorded and the saved group name for historical visits.
Keep one row per visit in a result. An attended visit with an open issue
can appear in both **History** and **Needs Attention**.
Append **+N** to the saved group name for recorded drop-ins who attended.
Count named drop-ins and unnamed guests, including those who attended at
no charge. Read the count aloud as attended drop-ins.

On Mac, drag a divider between column headings to resize a column.
Double-click it to fit the heading and the widest entry in the current
filter and search results, including rows outside the viewport. Hover
over clipped cell text to read the full value. Under **Needs Attention**,
the **Status** column gives the specific reason directly.

Search the person’s visits by date, attendee, group, status, or repeating
versus one-off. A selected filter limits the search. **All Sessions** clears
that limit. Finished visits come from saved records across all dates.
Generate standing occurrences while they are upcoming or in progress. A
full date search or **Show Later Repeats** can reach future occurrences
beyond the initial range. Recorded no-shows appear in **Skipped and
Cancelled** as **No-show**.

**Charged** shows **Yes** if the person’s balance was debited for the visit
and **No** if it was untouched, including a no-charge visit or one someone
else covered. Hover over **Yes** for the number of sessions deducted and
the package used. VoiceOver reads the same detail. If payment is still due
and there was no debit, show **No** and flag **Needs Payment** on the row
in **Needs Attention**.
**Scheduled** uses **Expected Charge** and forecasts Yes or No from the
planned attendees and payer.

Show missing attendance in the logs of people attached to the saved booking.
Recording it from any of those rows updates the same visit and refreshes
the affected logs. Show payment and overage issues in the recorded payer’s
**Needs Attention**, even if they were absent or group ownership changed.
Build the list from the existing booking, recurrence, attendance, attendee
plan, and ledger records. Opening, filtering, and searching are read-only.

Show a small red dot on **Clients** in the Calendar toolbar when a client
needs attention. Mark that client’s list row and the **History** button on
their card. The dots use the same issues as the Session Log, across saved
visits and the default range of upcoming repeats. Expose **Needs Attention**
as an accessibility value.

On Mac and iPhone, the **Needs Attention** toggle beside client search
shows the number of clients with awake issues in the current **Active** or
**Archived** list. Turning it on restricts that list and its search to
those clients. Keep the toggle visible when no clients match so it can be
turned off from the empty list.

Choose **Sleep Until…** from the row’s **Actions** menu and select tomorrow
or a later date. If there are several issues, choose which one to sleep.
Shared issues such as unrecorded group attendance sleep for everyone on
the visit. Payment and overage issues sleep for the affected account.
Other awake issues still contribute to the dots and the filter. **All
Sessions** shows the sleeping issue and wake date and offers **Wake Now**.
If the issue is still open at the start of the selected date in the
calendar time zone, it returns to **Needs Attention**. Save Sleep and
Wake Now with their pending sync intent. These actions leave the booking,
attendance, and ledger intact.

The Mac walkthrough uses fake solo and group visits. Check the four
filters, search inside and across them, and a booked visit moving from
**Scheduled** through **Needs Attention** to **History**. Verify that an
elapsed, unbooked repeat has no row. Verify owner-paid, self-paid,
no-charge, and unpaid rows, hover details, VoiceOver, and payer review after
an ownership change. Narrow and widen **Status** and another column by
dragging their dividers. Double-click a divider to grow or shrink a column
to fit, using a longest entry that starts offscreen. Narrow the search
and fit again to check that the width follows the current results. Check
that clipped text shows its full value on hover and that **Needs Attention**
shows the reason directly. Follow the group name to a member’s card and back.
Follow all three dots to a finished visit. Put it to sleep, confirm it
stays out of **Needs Attention** after relaunch, and wake it from **All
Sessions**. Check a new issue while the first sleeps and the return of
an unresolved issue on its wake date.

On both apps, check that the client toggle counts awake issues by client,
works with name search, and restores the list when cleared. Verify the
initial filter for clients with awake, sleeping, and resolved issues,
and return from Calendar to the filter chosen in that History entry.

### Session notes

Save one plain-text note per dated visit from the Day calendar card or the
Session Log’s **Actions** menu. A group visit has one shared note. The editor
shows the client or group and visit date. Return adds a line, long notes
scroll, and saving an empty note clears it. **Book Visit & Save Note** on a
standing proposal commits the dated visit and note together. Opening the
editor and previewing either note leave the schedule alone. Note edits keep
attendance and balances intact. Moving a visit keeps its note.

The Session Log shows a note icon beside **Status** when that visit has a
note. The Day card shows that icon for **This Session’s Note** and a clock
icon for **Previous Session’s Note**. Hover to read. Click or use the
keyboard to open the note. The previous note includes the source date.
Display a finished visit’s note on the next visit for the same solo client
or group. Skip cancellations and recorded no-shows. An intervening visit
without a note, including an available standing repeat, stops the preview.
An older note remains on its original visit.

Save each local note revision and pending sync intent together. Store edits
and clears as revisions of the note for the visit ID. Check the opened note
revision before saving and keep the draft visible if a newer save wins.
Use the encrypted payload for note text when product sync is implemented.

### Revised group and package direction

- Keep separate client profiles and individual attendance logs. A client can
  belong to several groups and can also book solo visits. Each group has a
  schedule, a default duration, and an owner. Use the group’s optional name
  or the name derived from its members. Group quotes use the owner’s plan.
  Purchases and prepaid balances belong to people.
  [Group ownership and client cards](#group-ownership-and-client-cards)
- Configure offered durations, named pricing plans, the maximum people per
  session, and a total session price for each plan, duration, and headcount.
  A blank price leaves that combination unavailable for purchase. An explicit
  zero sets a free session price. Quantity discounts use consecutive bands
  with an open-ended final band. Example tiers are 0–9 at 0%, 10–19 at 10%, 20–29 at 12%, and 30 or more at 15%. The trainer enters
  their own prices and discounts in **Settings**.
- A purchase adds sessions for a specific duration and headcount and keeps
  the plan and quoted price, discount, charge, and tax breakdown. On a client
  card, the form starts with that person’s plan and default session length.
  Choose the package size and any one-off plan or duration for the purchase.
- Schedule the group and let the trainer change the duration of an individual
  visit. Record everyone together or select the people who attended. Debit
  one session at the visit's duration, using the actual headcount when
  covered or the next higher headcount with available sessions. Add an
  attendance entry only to each attendee's personal log.
- Settle which packages to use after a plan change or when several purchases
  qualify, what happens when no package covers the visit, and how one-off
  attendees pay and count toward the recorded payer’s debit. See the Mac slices
  below for decisions on package selection, uncovered visits, and membership
  changes.

#### Group setup and membership

From an active client's card, create a group by selecting other ungrouped
clients within the practice's capacity. Use the [group section](#group-ownership-and-client-cards)
to find the members or edit the group. Add group repeats through **New
Appointment…**. Keep each booked date and its roster stable.

Choose the **Default price plan** in **Settings > Pricing Plans**. **New
Client** preselects that plan by name in **Price plan**, above **No Charge**.
Saving assigns the default pricing plan at that moment or the plan chosen in
the form. Changing the default pricing plan applies to new assignments. Change
an existing assignment in **Edit Profile**. Existing clients who followed
the default pricing plan receive their current plan as a saved assignment.
Clients created before pricing is set receive a plan when the first default
is saved. If a saved plan is removed from pricing, the profile shows
**Unavailable** until a plan is chosen.
Set the default session length on a solo client’s profile to prefill
**Buy Sessions…** and solo weekly appointments. **Create Group…** starts
with the founding client’s default length and lets the trainer choose a
length for the group. With no saved length, the purchase and group forms
start with the first configured length and the solo weekly form starts at
60 minutes. If a saved option is removed from pricing, choose an available
option when creating a group or buying sessions. The saved duration can
still prefill a weekly appointment.

Clients without solo standing slots can create a group and keep their
individual dated bookings. Inline **Create Group…** and **Edit Group…**
use the searchable sidebar as the member source. Add from the highlighted result
with **⌘Return**, or drag a client into **Members**. Plain Return opens a
profile and keeps the named destination visible. In **Create Group**, compare
the members in the draft. The client whose card opened the editor needs no
short ID. Other members get a short ID only if their name and displayed
details match another member’s. Keep staged changes until Save or Cancel
and include changed group drafts in the shared Quit warning. New members share the
group’s weekly schedule. A new weekly appointment starts with the group's
default session length if the owner's unused prepaid credit covers the
current roster at that length. Otherwise use the nearest eligible prepaid
length, choosing the shorter one on a tie. With no eligible credit, start
with the group default. The duration stays editable. The group’s default
session length also applies to purchase quotes. Booked dates keep their
saved time, duration, and roster.

Choose **Use this weekly schedule** in **Create Group…** on the solo
client's card to bring its schedule into the group. The draft shows the weekly times, durations, and
the start date. Create the group and transfer the schedule together. Before
the next day in the calendar time zone, proposals remain solo. Starting that day,
unbooked occurrences use the group roster at their original times and
durations. Existing booked visits stay solo with their confirmation and
attendance history. Moved visits and skipped dates keep their occurrence
identity.

Stage a member’s removal in **Edit Group…**.
Keep at least one existing member. A saved removal preserves booked
rosters, attendance history, and confirmation. The group retains the weekly
schedule and each person retains their prepaid sessions. Unbooked visits
use the current roster and attendance uses the group owner’s credit.

#### Person-owned session purchases

Open **Buy** on the buyer’s card. Select **People per session** for the
package size. The buyer’s plan preselects the price, and the **Pricing plan**
picker applies to this purchase. A person keeps their unused sessions when
membership ends and can use eligible credit for later visits. The group
owner is the default payer for new group attendance.

**Purchases** shows one line per account entry, with alternating row
backgrounds like **History** and no row separators. Its columns are
**Activity**, **Sessions**, **Duration**, **People**, **Amount**, and **Date**.
Double-click a purchase marked with a chevron, or click the chevron, to open
its saved pricing plan and price, discount, charge, and tax breakdown. Show
the saved count as **Sessions** between **Price per Session** and **Subtotal**.

Choose **Edit Purchase…** in **Purchase Details** to correct the date,
pricing plan, duration, people, count, price per session, or discount and
review the new total. Start with the saved terms and calculate the total in
the purchase’s recorded currency and tax setting. Apply the correction to
the same purchase and keep enough matching sessions for recorded charges
and transfers. Record the correction as a new ledger operation. Compatible
edits merge. **Review Purchase Conflict** shows the competing saved values.
If a fixed discount exceeds the subtotal after combining corrections,
the choices keep the exact quoted package or the exact discount. Keep an
independent receipt date in both choices and when the review opens.
When both date and purchase terms are disputed, choose either one first.
An incompatible subtotal stays with the purchase terms choice, and the
other choice remains open. If a deletion competes with an edit, keep the prior
receipt and its credit until the owner chooses. A receipt that supports an
applied charge or transfer can only be corrected within those uses.

A solo package use records how many places attendance required, including
a guest with no separate fee. A receipt correction must still cover that
duration and headcount. A two-person receipt used by a client attending
alone can be corrected to one person. For older attendance, use the saved
guest history at the time of recording. If it cannot establish the count,
require review for a reduction in coverage.

After a standalone purchase, **Edit > Undo Purchase** removes its row,
cash total, and credit while its sessions are available. **Redo Purchase**
restores it during the same app session. Reopening SlotIt keeps the last
saved state. Undo and Redo of a purchase edit restore the earlier and later
terms respectively. **Buy & Apply** immediately uses a session on the visit.

To remove a saved package purchase later, select its row in **Purchases**
and press **Delete** (Backspace), or choose **Delete Purchase…** in
**Purchase Details**. Both open the same confirmation with the purchase
date, amount, and session count. Confirm to remove the purchase and its
credit while all its sessions are available. Show an explanation if a
session was used or transferred. **Undo Delete Purchase** restores the
purchase and its credit during the same app session.

Check a purchase recorded with 19% off, Undo and Redo, and edit it to 10%.
Check the same purchase row and the corrected balance and total after
reopening. Use and transfer sessions, then verify that changes which would
remove that credit are refused and pricing corrections still save.
Check both delete controls, cancel and confirm, and verify that Undo and
Redo restore and remove the row and balance. Try deleting a used purchase
and pressing Delete on a transfer row.

In the Mac walkthrough, create two clients on the default pricing plan and
reassign one in **Edit Profile**. Change the default pricing plan and create a
third client. Check all three assignments. Add another client on the
original plan and raise its rate by 20%. Check the new quotes for both
clients on that plan and the original amount on an earlier receipt.
Choose a two-person package and a one-off plan with a different price.
Check the receipt in **Purchases**, then reopen **Buy** and check the
buyer’s assigned plan. Change the owner’s plan and transfer ownership to a
member with another plan. Check the next group payment quote at each step
and check that the saved visit keeps its recorded payer.

**Settings > Currency** starts at CAD. The localized list supports typing
a name or code prefix, with a pause longer than 0.6 seconds starting a
new prefix. **⌘S** saves the Settings draft. Changing currency keeps the
entered price numbers. Edit a price that exceeds the new currency’s
precision before saving. New quotes use the saved currency and its minor
units. Purchases retain their recorded currency and amounts. Daily payment
totals keep currencies separate. The quote and receipt show the configured
tax breakdown.

Use **Transfer Sessions…** from a personal package balance to move unused
sessions to another active client. The sheet reserves one line for the
recipient preview so typing or clearing the quantity keeps its height stable.
The sender sees **Transfer to** with the recipient’s name, and the recipient
sees **Transfer from** with the sender’s name. Both rows show the duration
and headcount and an em dash in **Amount**.
Check both clients’ **Purchases** after moving a session.

Each move records one immutable ledger entry and its outbox entry in the
same transaction. Recheck the balance before saving. Replayed movements
retain the facts of competing requests and show an unapplied move as
needing review. A move competing for a session already claimed by
settled attendance cannot allocate that credit to its recipient.

If two offline attendance records claim the same final prepaid session, let
the owner choose which visit keeps it. This applies to two visits using one
purchase directly and to visits using competing transfers from that purchase.
Keep both attendance records and send the other visit to payment review.

#### Group ownership and client cards

The client card opens with the **Sessions** heading. **History** opens the
client’s [Session Log](#personal-session-log). **Purchases** opens the
person’s account view.
**Buy** uses the client as buyer. **Transfer** moves unused personal credit.
**Available Sessions** lists that client’s usable balances by duration and
headcount, as in **4 × 60 min · 2 people**. The count is right-aligned in a
column that fits at least three digits, so the × signs line up.
Each **Group** section has **Disband** and **Edit** in its header, followed
by the linked group name and **Owner**.
The group name opens a member list. A member’s name opens their client
card. Show group visits in the relevant people’s Session Logs. The profile
and its edit action follow the groups.

From a Day calendar visit, **Open Client** opens the solo client’s card
or the group owner’s card. Use the same ownership as the Day card’s
available sessions. Show the action on a group visit when the group has
an owner. **Back** returns to the visit.

Creating a group makes the client who opened **Create Group** its first owner.
Use **Transfer** beside **Owner** to select another active member. Transfer
before removing or archiving an active owner, or disband the group. A group
created before ownership requires confirmation before its first new group
charge. **Choose Owner** suggests the active founder when available.
An optional custom name is part of the group edit. An empty name uses the
member-based label. Booked visits and attendance history use the saved roster
and label. Each group has its own owner selection. Each prepaid balance
belongs to the person who owns the sessions, across all their memberships.

If an offline archive and ownership transfer make the same client ineligible
to own a group, let either device review the two changes. **Keep Transfer**
reverses only the disputed archive from its effective date. **Keep Archive**
requires an eligible owner for each affected group. When Undo or Redo
reopens an archive dispute, the ownership decision observes the revision
that reopened the archive. Hold a new default-payer charge for an affected
visit until eligibility is settled. Booked rosters, recorded payers,
purchases and debits retain their existing history.

The booking form and Day view card show how many of the group owner’s
unused sessions match the appointment length and cover the roster size.
The count includes packages for larger groups. Booked cards use the saved
roster, and the booking form updates the count when the duration changes.

At first attendance, the current owner covers the attendees and guests billed
to the group, including a visit the owner missed. **Charge Self** bills the
named attendee’s own account. **No Charge** continues to take precedence.
Use credit at the visit length for the exact billed headcount, then the next
higher eligible headcount and oldest purchase. With no eligible credit, save
**Needs Payment** against the selected payer. The preview gives the payer’s
name. A smaller same-duration package can be chosen explicitly as an overage.
Weekly duration suggestions use the default payer’s available credit.

New group payment and drop-in quotes use the current owner’s card plan.
The attendance record saves the payer even when payment is due. Ownership
changes apply to visits whose payer has yet to be recorded. Corrections,
payment application, and overage settlement use the recorded payer. From
**Review Payment**, **Change Payer** moves an unpaid group charge to an active
member for that visit. **Apply Prepaid Session** is a separate confirmation.
Recheck attendance and payment at save, preserve competing ledger edits for
review, and apply each successful debit once.
[Slice status](status.md#mac-client-card-and-session-log)

#### Disband a group

Open **Disband Group…** from a member’s card. The review lists the repeating
schedules to end and booked visits to cancel, including locked visits.
Resolve a flagged visit in Calendar before continuing.

Disbanding cancels group bookings that have yet to start and ends future
group repeats. Earlier visits and visits in progress stay on Calendar.
Each former member keeps their personal schedules, balances, and history.
Shared repeats that began as a personal schedule and were handed over to
the group end with the group. They can be booked again as a new personal
schedule from the former member’s card.

Save the cancellations, schedule cutoffs, and final membership revision
in one transaction, with a fresh review if any of those details changes.
Keep the group open for review when a purchase, credit correction,
competing assignment, or returned debit leaves group sessions to assign.
Show the balance in **Review Group Conflict**. Assignments save on their own.
Save **Keep Disband** explicitly once the balance reaches zero. **Keep Group**
keeps the roster and its unassigned sessions, along with the unaffected
bookings, payment history, and any separate disputes.

When two offline assignments spend the same last group session, either
device can choose which assignment supplies the session. The other visit
stays attended with payment due. Retain both visits and their original
payment records. Show the visits that will need payment before saving.
An onward transfer funded entirely by the set-aside assignment loses
that funding and keeps its original record. A newly received use of the
set-aside assignment reopens review when the saved choice did not see it.
If an onward transfer combined one disputed session with one unrelated
session and paid for two visits, choose which visit keeps the unrelated
session. The other visit stays attended with payment due. Keep the full
original transfer and both original charges in payment history.
If a separate visit also spent the unrelated unit, choose which visit
keeps it in review. When the separate visit keeps that unit and the
transfer still has the original assigned group session, choose which
of the two transfer-funded visits keeps the group session. Visits
whose payments are set aside stay attended with payment due. Retain
all three visits and their original charges in history.
If three or more assignments claim more sessions than one receipt holds,
choose the exact assignments to keep within the available balance.
Apply the same payment-due rule when distinct recipients have each
spent a disputed unit on a solo visit. The other assignment and charge
records stay in history. Any unassigned remainder stays with the group.
When two later requests compete for the same last remainder, review
those requests and keep the earlier settled assignments and their debits.

#### Mac solo package purchases and sales tax

Use the same form and quote rules as group purchases, with one person as
the initial headcount. For a solo client, start from the first configured
plan and duration and allow a different offered plan or package for the
purchase. Keep earlier purchases, refunds, and debits at their original
terms. Show the earlier balance on the profile and show both kinds of
purchase in **Purchases**.

Solo visits draw from packages at the booked duration using the same
eligibility order as group visits. Earlier credit remains usable if no
package covers the visit. With solo package pricing set, an uncovered visit
can be marked **Needs Payment** and a later eligible purchase can be applied
to its attendance. Solo packages are personal credit and stay visible on
the profile if the client joins a group.

**Included in price** under **Settings > Sales Tax** defaults to checked. Apply the quantity discount,
then either extract the included tax or add tax to the discounted amount.
Snapshot the tax setting and amounts for each newly recorded purchase.
Verify both modes with a discounted quote, recheck a stale quote after a
tax edit, and verify that reopening preserves old and new purchases and
their balances.

#### Group attendance

From a finished group booking, open **Record Attendance…** using the booked
roster with everyone checked. Uncheck anyone who missed the visit. Preview
the debit from the exact booked duration and actual headcount. If the exact
headcount has no sessions left, use the smallest higher headcount with a
session left at that duration. Within that combination, use the oldest
eligible purchase. Show which package will be used before saving.

Record the attendee list and one group debit together when a package
covers the visit. Only attendees get individual history entries.
Corrections and clearing update the history and balance together. With
everyone unchecked, save **No Show** without a debit. Save attendance as
**Needs Payment** when no eligible package exists and leave balances alone.

From an unpaid visit, open [Review Payment](#review-payment) to preview
and apply a qualifying session using the recorded attendees.

#### One-off drop-ins and group overage

From a finished group booking, **Add Drop-in…** opens attendance
with a searchable client list and **Add Guest**. The trainer can also add
drop-ins from **Record Attendance…** or **Edit Attendance…**. A named
drop-in gets a Session Log entry. Guests count toward attendance and appear
on the visit. The attendance and debit belong to that date. A saved
group charge draws from the visit’s recorded payer.

Use the exact booked length and actual headcount, then the closest larger
package as before. When neither can cover the visit, **Needs Payment** is
the default. The trainer can explicitly use the largest available smaller
package of the same length, taking the oldest credit at that size. Show
the actual, covered, and extra headcounts. Calendar marks the visit
**Overage**. Open [Review Payment](#review-payment) from the affected
visit in the payer’s **Needs Attention** to apply qualifying credit or
waive the overage. Recheck attendance and credit on save. Keep the visit’s
attendance and booking identity and commit the payment change with its
pending sync operation.

#### Scheduled drop-ins

Open **Planned Attendees…** from a repeating visit in Calendar or the
Session Log. Choose **Add Recurring Attendee**, pick
a client or **Guest**, and set a visit count or inclusive end date. The
selected visit sets the start. For a moved booking, use its original repeat
date and show the moved date in the preview. Review the dates before saving.
The schedule follows the series. Skips and cancelled bookings
do not count. A moved booking keeps its drop-in, even when its current
calendar date falls outside the original range. A changed set of dates
requires a fresh review before saving.

Calendar shows planned drop-ins on proposals and bookings. In **Record
Attendance**, planned drop-ins start unchecked. Check who attended to
calculate the group’s charge using the actual headcount. Leave an absent
drop-in unchecked. The occurrence still counts toward a visit-count plan
and the planned dates stay as scheduled. Previously saved drop-in
exceptions retain their effect on existing plans. Saving the plan does
not create bookings, record attendance, or change package balances.
**Recurring Attendees…** in **Planned Attendees** lists upcoming plans,
including those that start after the selected visit. **End Plan…** removes
planned visits from today onward. Earlier dates and recorded attendance
retain their history. In an editable visit, ending is part of the same
draft as other changes. After attendance is recorded on a repeating visit,
**Planned Attendees…** opens the recurring plans directly. Ending a plan
still rechecks the schedule and commits with its local outbox entry.

#### Planned attendees

Open **Planned Attendees…** from Calendar or the person’s Session Log.
Use **Record Attendance…** to enter who came starting 15 minutes before a
solo or group visit. Repeating visits still offer access to attendee plans.
The date and time appear on their own line below the client or group name.
**Group members**
lists the regular roster with an **Attending** checkbox for each person.
The roster and **Other attendees** each show up to four rows and scroll
independently. The searchable picker stays open under **Other attendees**,
with **Guest** at the top. Selecting someone adds them at the bottom of
the list, scrolls them into view, and readies search for the next add.
For a repeating visit, **Add Recurring Attendee** uses the same picker and
opens the schedule editor after selection. Choose a number of visits or
an end date.

Choose **Edit Schedule…** beside a recurring attendee to change the plan
from the selected occurrence onward. Earlier dates retain the same plan
and guest identity. Remove an attendee from **Other attendees** to remove
them from just this visit. The remaining recurring dates stay in place.
**Save Planned Attendees** applies the attendee list, recurring changes,
plan endings, and their outbox operations together. **Cancel** discards
the draft. Calendar names
planned drop-ins and group members marked away. The plan follows the dated
occurrence through booking, time locks, and moves.

Solo and group visits use the same drop-in controls, including **Add
Drop-in…** when someone arrives for a finished visit. Attendance uses the
same searchable person and **Guest** picker as planning. The original booked
host stays in place. The host's own package covers the host-paid attendees,
including guests, using the existing duration, headcount, and overage
rules. Named attendees with **Use Own Sessions** use their own packages or
carry their own shortfall. Existing solo attendance stays in its original
history. Clear it before recording the visit again with drop-ins.

The change saves the planned attendees and pending sync operation
together. A stale review must be reopened. **Record Attendance** starts all
planned drop-ins and regular members marked away unchecked. The trainer
can check anyone who came. Package charges use the saved attendance.

#### Personal sessions and no-charge clients

Choose **Charge Self** on a named one-time attendee or in their
recurring schedule. Show the forecast shortfall using current personal
package credit at each visit's duration. Attendance checks the credit
again and records a personal debit or **Needs Payment** for that attendee.
The group package covers only the group-paid attendees. Apply a later
personal purchase from **Review Payment…**. Group members can also buy
personal sessions from their own client cards.

**No Charge** in the client profile takes precedence for solo visits,
regular group members, and named drop-ins. Count the person as attended
and give them a Session Log entry. The saved outcome records zero usage
for them. Changes to the profile apply to newly recorded attendance.
Corrections keep existing payment terms for attendees who remain on the
saved visit and return credit for an attendee removed from attendance.
The group and personal debits commit with attendance and the pending sync
operation. Competing claims are preserved for review.

#### Review Payment

Open **Review Payment…** from a finished Calendar visit or from the recorded
payer’s **Needs Attention** when a payment or overage remains open. Review
the booked length, billed headcount for each balance, the session already
used, and any credit available to apply.

**Record Purchase…** opens the usual purchase form with the visit’s length
and the number of people billed to that account. The purchase adds credit
to the recorded payer’s balance. A later group membership change leaves
that account attached to the original visit.
Choose **Apply Prepaid Session** to use credit on the visit after reviewing
the result. Each balance can be settled separately.

For an overage, applying credit returns the smaller session and uses one
session that covers the full billed headcount. **Waive Overage…** keeps the
session already used. Applying credit preserves booked times, recorded
attendance, and earlier charges on the other balances. Review again if the visit or
available credit changes before saving. Retrying a save debits once.

For an unpaid group visit or an open group overage with group-billed
drop-ins, offer **Buy & Apply** for the visit’s length and billed
headcount. Record the purchase and use one of its sessions in the same
save. Keep any other purchased sessions available and return the smaller
session if one was already used.

When a smaller session covers the regular group, offer **Upgrade** and
**No Charge for Drop-in**. Both use that session or keep it if already
used. Quote the upgrade from the difference between the current rates for
the two session sizes at the same length on the group’s current pricing
plan. Show the total with the configured tax treatment. Record that payment
on the visit and in the payer’s purchase history without adding a session
to the balance. For **No Charge for Drop-in**, record the selected named
drop-ins and number of guests at no charge for this visit. Keep all
attendance and any separate personal charges.

When two devices record different payment actions against the same paid
overage, offer both recorded choices in attendance review. Keep the original
prepaid debits during review and hold one session from each full-size receipt
that an application would use. Keep every **Buy & Apply** receipt and its
collected payment, including when both devices bought a package.

Keeping either application uses one session from its exact receipt and
returns the original smaller session. Keeping **Waive Overage**, **Upgrade**
or **No Charge for Drop-in** keeps the smaller session in use. Release any
held session the chosen action leaves unused. Keeping **Upgrade** records
its saved price difference once. **Waive Overage** preserves billed headcount,
and **No Charge for Drop-in** records the selected complimentary places and
closes the overage. Separate personal charges stay in place. If the devices
make opposite choices on the same review, offer both recorded choices again.

When both devices saved an Upgrade with different collected amounts on the
same visit, preserve both payments and count both in collected totals.
Offer the two exact upgrades and amounts. Applying the selected upgrade
uses one session for the visit. Keep both original records in history.

The same review covers **Buy & Apply**, **Upgrade**, and **No Charge for
Drop-in** when offered against the same initially unpaid visit. Keep the group
payment open and any separate prepaid attendee’s debit in place during review.
Hold one session from each referenced receipt, including the older receipt used
by an upgrade or complimentary decision. Hold that session once when both
choices reference the same receipt. Use one session from the chosen receipt and
release any other held session. Keep all recorded purchases and their payments.

In the native acceptance case, open the same unpaid visit from Calendar
and the recorded payer’s Session Log. Cancel a purchase and check that
both shortfalls remain.
Record credit, apply it to each balance separately, and relaunch to check
attendance and package history.
For each of the three drop-in choices, check a visit starting in **Needs
Payment** and one starting in **Overage**. Verify the payer, attendance,
drop-in count, cash and session balances, and a retry after interruption.

### First-pass scheduling and manual changes

- Choose **New Appointment…** in Calendar or press **⌘N**. The form starts on
  the calendar date. Search for a client or an existing group, then choose a
  one-time or repeating appointment. Group members can have one-time appointments on
  their own. Choose their group explicitly for a shared weekly appointment.
  The Session Log opens the same editor with its client already selected.
  **Start time** accepts an hour with optional minutes and an optional `a`,
  `am`, `p`, or `pm`. An hour on its own starts at the top of the hour.
  For a single-digit hour from `1` through `9` without a suffix, with or
  without minutes, check the Practice Hours for the selected date in the
  calendar time zone. Use the earliest candidate that starts in a window.
  A window includes its opening minute and excludes its closing minute.
  Ask for AM or PM if neither candidate fits, including on a day with no
  hours. An explicit suffix or 24-hour time such as `07:30` or `19` can
  specify a time outside those windows. `0` means midnight and `12` means noon.
  In the Mac editor, set a weekday to 07:00–20:00. Check that Tab resolves
  `6` to `18:00`, `7` to `07:00`, and `7:30` to `07:30`. Switch the date
  after Tab to a weekday with 19:00–20:00 as its only matching window and
  check that Return saves `19:30`. Check that a gap in split hours or a day
  with no hours asks for AM or PM when neither candidate fits and that
  `13 am` shows a correction without saving.
  In Day view, right-click near 10:00 and choose **New Appointment…**.
  Check that the form opens at 10:00.
  Repeat on a quarter-hour after scrolling and check that **⌘N** still starts
  the form at 09:00.
  Start with the chosen client’s session length, the group's default for a
  one-time booking, or the eligible package length for a weekly group.
  Preserve a start time or duration entered explicitly when changing the
  person, group, or repeat choice.
- For a two-person group, give its owner unused packages for two and three
  people at the appointment length, plus a solo package and a package at
  another length. Check the form and saved card show the sum of the two
  eligible packages. Change the duration to one with no eligible credit
  and check the form shows zero.
- A one-time group appointment checks the current group revision and each
  member’s availability, then saves the group ID and roster with the dated
  booking and pending sync operation. Future roster changes leave that
  booked roster in place. Use **Planned Attendees…** on the visit to add
  guests.
- Define how the first pass places flexible visits using weekday preferences,
  availability, durations, and standing reservations. Try a
  day with fixed visits, several flexible windows, and a trainer blackout.
  Show the proposed placements and flag each visit that cannot fit. Verify
  that viewing the draft writes zero bookings and that confirmed visits
  keep their times. The [vacancy workflow](#2-scheduling-and-commitment)
  covers targeted moves into known openings.
- Let the trainer add a visit and manually change its time or duration on a
  selected date. In the Mac day timeline, drag a booked visit in 15-minute
  steps or open it to enter an exact date and time. While dragging, holding
  near either edge of the visible timeline scrolls it in that direction.
  The preview and drop use the scrolled time. A cancelled gesture clears
  the preview, and releasing outside the timeline preserves the booking
  so it can be picked up again. When a same-day move
  keeps the visit's duration, put the selected visit at the requested time
  and shift overlapping unconfirmed bookings forward in their original order
  to the end of the previous visit. Stop at the first gap that fits without
  shifting another booking. Review every affected time and save all changes
  together. A confirmed visit stays fixed, and the whole insert is refused if
  it would displace one. Holds, recorded outcomes, trainer blocks, standing
  reservations, and client availability are checked before
  any change is saved. Cross-date moves and duration edits use the single-visit
  rules. When the new date has another standing visit for a participant,
  show the proposed move and the other visit’s date and time, including a
  repeat already booked. **Move and Keep Both Visits** accepts that review.
  Recheck both visits when saving. A changed review requires fresh acceptance.
- The Mac day timeline has a right-click menu with **Lock Time** or
  **Unlock Time** for a visit. The iPhone tap menu and drag
  resizing remain future slices.
### Mac blackouts

Choose **Block Time…** from the toolbar or right-click an empty time to
fill in its start. Set an optional title, a timed interval or **All Day**,
and a repeat pattern. **Never** covers a single date or a consecutive range
of all-day dates. Blackouts use the same presets, weekly Custom repeats,
and start-date rules as appointments. Set an optional inclusive last date. Show
timed blocks as slate bands and all-day blocks above the timeline. Label
each **Blocked** and show its title when supplied. Reserve horizontal room
for a timed block label alongside appointments that overlap it. A visit
outside the block uses the full timeline width when no other visit shares
that time.

Blackouts belong to the practice's schedule. Any overlap blocks the whole
visit. New bookings, moves, and vacancy suggestions must fit outside all
blackouts. A visit ending at the block's start or starting at its end still
fits. Expand in civil time in the calendar time zone. Full-day boundaries follow the
local day through daylight-saving changes.

Show affected dated bookings and the next 90 days of unbooked standing
visits before saving. Recompute the review in the save transaction. The
blackout pauses eligible overlapping visits, including confirmed one-offs.
Keep them visible at their recorded or usual times, marked **Paused by
blackout**. Dated bookings retain their holds and time locks. Paused visits
contribute no expected charges and create no blackout or attendance
reminders. Completed visits keep their recorded outcomes and charges.

Open a blackout to see affected visits. **Move Visit…** keeps the visit's
identity, checks the new time, and clears an old time lock on a dated
booking. **Cancel Without Charge…** saves a cancellation and preserves the
prepaid balance. **Skip This Visit…** skips an unbooked occurrence. Use the
series editor to change the underlying standing schedule. Find paused
visits in the blackout details and in each client's **All Sessions**.

Edit or remove a one-time blackout. For repeating blackouts, offer **Skip
This Blackout**, **Edit This and Future Repeats**, and **End This and Future
Repeats**. An edit from a selected date preserves earlier occurrences.
Shortening or removing a block resumes eligible visits if no other block
still applies. Resume dated bookings with their original confirmation and
restore eligible standing proposals. Explicitly moved, skipped, and
cancelled visits keep those changes. Save blackout operations and
their pending sync intent together.

### Schedule and renewal follow-up

- A future combined review can show client absences and calendar blackouts
  with their affected visits and the existing dated resolution actions.
- Give the trainer a way to find visits that need a new time and clients
  below a configurable default renewal threshold. In an example with
  a threshold of five, a client with four sessions remaining needs follow-up.
- For a schedule disruption, let the trainer review affected clients and
  prepare drafts using the relevant appointment details. For a renewal,
  use each client's contact preference and support an email draft for clients
  who prefer email. Editable templates can insert fields such as nickname,
  remaining sessions, and appointment time. Hand the draft to the system mail
  app for review, editing, and trainer-controlled sending, with copyable
  text as a fallback. Verify that preparing a draft records preparation only.

### Calendar, lists, and visibility on each device

- Carry calendar and list views into design. Decide which views, details, and
  editing actions belong on each device. Use the shared offline data and
  planned signed product sync checks for selected companion workflows.
- Make web links usable from either device and make direct desktop file
  opening available when the Mac can access the file. Use the planned
  relink action when a desktop file is unavailable.
- Consider optional daily figures for visit value and hours of appointments.
  For example, 4 hours 30 minutes counts appointment time and excludes gaps.
  Keep money hidden until the trainer chooses to reveal it. Decide which
  figures are available in each view and how the trainer chooses to see them.
