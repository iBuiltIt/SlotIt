# SlotIt Phase B design

**Workflow proposals and acceptance reference · 2026-11-24**

Product defaults are provisional unless identified as approved. Discuss each
decision with the owner before implementing the behavior that relies on it.
The [working agreement](../AGENTS.md#discuss-get-go-build-iterate) governs
when to start a slice. The [approved restore amendment](ADR-001-shared-engine-persistence-and-sync.md#approved-production-restore-2026-11-24)
is a production architecture decision with signed validation pending.

**Approved sequencing · 2026-11-25.** Work on the Mac first. Defer all iPhone
app work, including design and signed Mac–iPhone verification, until the
owner has tried the Mac app and says it meets the practice's needs.

SlotIt gives one professional a stable weekly calendar, a record of dated changes and attendance, and an auditable prepaid balance. The Mac is the administration workspace. The iPhone is the day-to-day companion and can save changes while offline or while the Mac is off.

Phase A's verdict was **Fit to harden later**. Automatic sync was active on both signed development builds. In the November 24 run, the iPhone edit reached the open Mac process when its window came forward, and the Mac edit reached the open iPhone when Wi-Fi returned after a brief interval on 5G. Both directions passed without relaunch. Passive delivery to an awake, background Mac and delivery over cellular alone remain unverified. Earlier conflict and duplicate-charge device runs had a Wi-Fi isolation caveat. Fresh-zone reinstall and the restore retest with an unsent create passed in their tested configurations. Use those results as evidence for the design and the outstanding cases below as future validation work. [November 24 results and gate history](PoC-findings.md)

## 1. Workflows

| Workflow | Mac | iPhone |
| --- | --- | --- |
| Set up the practice | Start with an empty local practice or recover an existing practice. Set practice zone and hours, add clients and standing slots, and review iCloud state. For a first connection, check for an existing remote practice before sending local data. | Open the same practice through the same Apple ID. After the initial download, browse and edit using the local copy. An empty installation shows that setup or download is needed if it has neither a local practice nor access to iCloud. |
| Plan the day or week | Open to Today in the day timeline. Navigate by date and switch to week view. See standing proposals, scheduled and confirmed bookings, availability, conditions requiring attention, and cancellation history. From a client profile, add or retire multiple standing slots independently. | Open to Today in a day list, with a date picker and visible gaps, proposals, blocks, and holds. Tap for client name, available contact actions, appointment history for that booking, and balance. A desktop-only link is a labelled row. |
| Handle an absence | Enter inclusive whole dates or a dated partial-day interval. Preview newly vacant proposals and affected bookings. For a professional block, review every affected booking. Move or cancel the bookings explicitly. Withdraw the exception from the same view. | See absences and booking conflicts in the day list. Make individual dated changes. Manage standing rules, absences, and working hours on the Mac. |
| Book, confirm, move, or cancel | Use the calendar or an appointment detail form. Dragging opens the same validation and save path as the keyboard-accessible date/time form. Review affected dates before committing a selection. Record confirmation after agreement by phone, in person, or through another channel. | Use Add or tap a row for Choose time, Confirm, or Cancel. Show old and proposed times, duration, confirmation impact, and any charge consequence before save. Use a date/time picker for every move. |
| Reconcile attendance | Open Unrecorded for a selected day. Review a preselected list of eligible past bookings and explicitly apply attendance. Change individual outcomes, enter actual time if needed, and correct prior entries from history. Enter purchases, refunds, and adjustments in the client ledger. | Mark an individual booking's outcome and see the charge before saving. Show the updated balance and local/cloud state. Send ledger disputes and corrections to the Mac. |
| Resolve and recover | Review schedule and ledger conflicts separately, with both intents and their effects. Export a snapshot, inspect its summary, and run Replace when needed. | See and inspect conflicts, held times, and sync details. Resolve dated schedule conflicts through the same validations as the Mac, provisionally. Recover the restored view through sync. Limit phone export to owner-authorized recovery of unsent work at sign-out. |

The client profile provides a basic date-range attendance and ledger history on the Mac. It answers date lookup, counts, actual duration, purchases, and available units. The dedicated report, mail composition, and template workflows follow the initial vertical slices. Mac booked and confirmed cards show **Files** and **URLs** when the client has those references. Each button opens a single reference directly or lists multiple references by their profile names. The profile editor shows **Name** beside the filename or URL. Sync URL and labelled desktop-only reference metadata. Keep device-specific file access grants local. After moving to another Mac, relink missing files against the stable reference ID. The iPhone may open web URLs with the system browser.

With the current local Mac store, opening the workspace at startup brings up
**Settings** once per launch when the practice has no clients and no saved
pricing. Closing Settings leaves the calendar available. It opens again on
the next launch if both conditions still hold. The first-connection iCloud
lookup in the setup workflow applies when product sync is added.

## 2. Scheduling and commitment

### Standing schedule and exceptions

Weekly visits appear as scheduled appointments in Calendar. Move one with
drag or **Edit Date & Time…**, skip one with **Skip This Visit…**, or
record attendance after it ends. Group visits also offer **Planned
Attendees…**. **Lock Time** is optional and protects just the selected
date. **Unlock Time** makes it movable again.

Viewing a weekly occurrence or opening an editor leaves the schedule and
ledger unchanged. A saved move, lock, or attendance outcome can create
the dated booking. An attendance save commits the dated booking and
outcome together. Skipping writes a cancellation for that occurrence.
Other dates follow the repeating schedule. The Calendar toolbar has no
weekly booking step. Visits previously saved with **Book a Week** stay
on the calendar and use the same dated visit actions.

The first Mac standing slice below describes the earlier Calendar flow.

The first Mac standing slice uses a first date and local start time to show
one weekly slot from that date onward. **Book this visit** commits one
occurrence. A dated move retains the original occurrence identity, including
across days. An overlapping dated booking takes precedence and blocks
booking the standing visit at that time. The longer-term behavior below
covers effective-dated changes, exceptions, and additional selection actions.
The Mac UI walkthrough verified the noon move and the following week's
unbooked 3 p.m. visit after relaunch. The start-time fields' macOS
accessibility values differed from their visible times during the run.
[Verification](status.md#standing-weekly-appointments)

On the Mac, right-click a gray solo or group card and choose **Edit This
and Future Weekly Visits…**. Choose a first date in the selected
Monday–Sunday week or later, and set the new start time. The review shows
the last earlier weekly slot when available, the selected slot, the new
weekly time, and relevant booked visits in the new first week. Saving
replaces the schedule from the selected week and keeps any scheduled end.
Each week retains its occurrence identity as the weekday or time changes.
Earlier weeks keep their original times. Booked visits keep their saved
dates, times, rosters, and confirmations. A booked, moved, or skipped
occurrence uses up its place in that week, leaving no extra proposal.
The change applies to Calendar.
[Verification](status.md#mac-edit-weekly-visits)

On a solo client’s card or either member’s group card, **Weekly
Appointments** shows each weekly time, its duration, start date, and any
cutoff. **New Appointment…** starts with the client or group from
that card and selects **Weekly**. **Visits…** opens next to a weekly time. Pick any date in the
Monday–Sunday week or step through adjacent weeks. The review shows the
visit’s date, time, status, and available actions. It makes no changes
when you open it or switch weeks.

- A moved booking appears in its original week with the actual booked date
  and time. **Edit Date & Time…**, **Lock Time**, **Unlock Time**, and
  **Cancel This Visit…** apply to that booking only. The store rechecks
  the booking and any recorded attendance when saving. A locked or
  attended visit keeps its time.
- **Book This Visit** saves one eligible occurrence with its roster.
  **Skip This Visit…** frees the time for one unbooked date. **Restore
  Visit** brings back a skipped proposal with its original identity.
  **Restore Booking** reinstates a cancelled booking at the last booked
  time after checking availability. A blocked time shows its reason.
- A finished visit offers the same attendance actions as Calendar for its
  roster and saved outcome. **Record Attendance…** opens the roster when a
  solo visit has a planned attendee or absence. The save checks the plans
  again so a stale shortcut cannot bypass the roster or debit a package.
- Under **Weekly Schedule**, **Edit This and Future Weekly Visits…** and
  **End Weekly Repeats…** start from the selected week. Both keep existing
  bookings. **Remove Schedule and Cancel Future Bookings…** reviews and
  removes the whole series, including earlier revisions and already-ended
  schedules. It cancels booked visits from today onward, including
  confirmed visits, and preserves past visits and today’s recorded
  attendance. The review uses the bookings’ current dates in the practice
  time zone and rechecks conflicts before saving.
[Verification](status.md#mac-weekly-schedules-on-client-cards)

- A standing slot has a client, weekday, exact local start, duration, and effective dates. Give each slot its own stable identity. Record hard availability windows separately from preferred windows. Fixed slots are ineligible for suggestions. Preferred and flexible slots are eligible within known availability. If availability is unknown, use a manual dated move. Start with explicit time ranges for preferences and availability. Named periods can follow when their meanings are agreed.
- Working hours default to 08:00–22:00 on all seven days. Expand proposals only for the requested date range. A candidate must fit inside working hours and the client's constraints for its whole duration. Treat existing bookings, holds, blocks, and valid standing proposals as occupied when offering space to another client. A collision between standing candidates is shown as unplaced until the owner fixes it. Keep tentative capacity visibly distinct from committed capacity.
- A client absence removes intersecting uncommitted future proposals for that client. A professional block makes intersecting proposals unavailable and lists them as needing a new time. A new exception or working-hours change flags affected upcoming dated bookings for review while keeping their slots occupied. On the Mac, present the impacts before save and offer explicit dated cancellation or move actions. Withdrawing an exception restores eligible proposals and clears flags that depended on it. A committed cancellation or move persists. Sparse exceptions cover date ranges and individual intervals initially. Repeating professional blocks are an owner scope decision.
- Standing changes take effect from a selected date and apply to uncommitted occurrences only. Keep prior versions for history. A weekday change previews the last old and first new occurrence. If a weekday change leaves both the old booked visit and a new proposal in the transition week, show both and require explicit acceptance before committing the additional visit. Apply the same review when a cross-date move leaves a separate standing visit for that client on the destination day, even if the times do not overlap. Retiring a slot or deactivating a client stops new proposals from the effective date. Future dated bookings stay visible for review. Completed and cancelled bookings keep their client and occurrence identity.
- Use the practice's IANA zone and civil date/time even when a device travels. Use elapsed minutes for duration and half-open intervals for collision checks. Reject a nonexistent spring-forward start and show an unplaced proposal. Use the earlier instant in a repeated fall-back hour. Show the practice zone when it differs from the device zone. Keep the practice zone fixed after setup in the initial release. A later zone migration needs a rule for future patterns and historical bookings.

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

The first vacancy backend takes one absence and one moving standing slot with
explicit availability and preference windows. Each suggestion identifies the
vacated standing visit and fits the moving visit inside the vacant interval,
availability, preference, and default working hours. Preview and acceptance
share the same eligibility checks. Acceptance rechecks the chosen dates in a
single transaction and writes each new appointment operation with its local
outbox entry. A stale selection rolls back the batch. A retry for an unchanged
accepted booking reuses the booking. See the
[first-slice evidence and remaining checks](status.md#temporary-vacancy-backend).

The saved-input backend accepts an inclusive whole-day client absence in the
practice time zone and one hard window per client and weekday, with a separate
optional preference. With a hard window alone, a selected standing slot can
be suggested for an earlier finish. Unknown availability yields no suggestion.
Acceptance rereads the saved inputs inside the booking transaction. Absence
review is derived from the current dates and bookings, so withdrawing the
absence clears its review flags while preserving the dated bookings.
Scheduling record edits append a local operation and an outbox entry in one
transaction. [Verification](status.md#saved-client-absences-and-weekly-availability)

The saved-input backend also accepts a partial-day absence on one civil
date. The end is exclusive and may be midnight at the end of that date.
An overlap suppresses the entire unbooked visit or flags the entire dated
booking for review. Visits that only touch an endpoint stay eligible.
Partial-day records share the existing withdrawal and local outbox path.
[Verification](status.md#partial-day-client-absences)

A partial-day trainer block uses the same one-date, exclusive-end interval
for the whole practice. Manual bookings, standing commits, dated moves, and
vacancy acceptance check the full destination interval inside the write
transaction. A blocked standing visit appears as needing a new time.
Already booked visits stay occupied and appear in the trainer block review
list. Moving a booking out of blocked time or withdrawing the last overlapping
block clears the review. Block creation and withdrawal each save a local
operation and its outbox entry atomically.
[Verification](status.md#partial-day-trainer-blocks)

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
button is available in Active. Archive takes effect on the practice-local date.
Restore reopens scheduling from the restoration date. Dates spent archived
stay excluded from standing proposals. Archived clients remain accessible
with their profile, Session Log, and Purchase Log. The workspace navigation
stays at the top while viewing either log, including when it is empty. The Purchase Log shows
purchase entries newest first, using the same ledger as the Session Log.

Practice hours default to 08:00–22:00 every day. A saved weekday can have
split hours or be closed. The entire visit must fit the applicable hours,
including across midnight. Standing proposals outside hours need a new time.
Bookings affected by changed hours keep occupying their times and appear in
the practice hours review list. Profile and hours edits append a revision
and a pending sync entry together. The additive migration takes a
self-contained SQLite snapshot before upgrading existing stores.
[Verification](status.md#client-records-and-practice-hours)

The November 24 owner decision sets the selected standing booking limit at
seven consecutive practice-local dates per action and excludes confirmed
visits from automatic move suggestions. The vacancy workflow can propose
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
still applies to that schedule effect. Mac lifecycle controls and signed
CloudKit validation are future milestones.
[Verification](status.md#booking-lifecycle-and-schedule-conflicts)

## 3. Attendance and prepaid sessions

The [billing and daily-value slice](backend-development-plan.md#3-record-attendance-and-calculate-charges-and-daily-value)
covers client rates, guest overrides, and how recorded outcomes change the
day's estimated value.

Keep schedule, confirmation, and outcome visible as distinct facts. A past appointment is Unrecorded until the owner chooses an outcome. Default eligible bulk reconciliation to dated, uncancelled, conflict-free bookings whose scheduled end has passed. A past proposal can be booked and reconciled in one explicit action. Store actual start/duration when supplied, along with the scheduled time known when attendance was recorded. Preserve that context across a later schedule resolution.

| Outcome or ledger action | Recommended result |
| --- | --- |
| Attended | Debit one session per visit regardless of duration. Balance warnings appear at one session or less remaining and at zero or below. Allow a negative balance so attendance can be recorded before payment. |
| On-time client cancellation or professional cancellation | Record the reason and zero debit. |
| Late client cancellation or no-show | Classify explicitly. Default to zero debit. A practice setting can allow a one-session charge for either reason, and the trainer selects the charge on the individual visit. Capture the reported cancellation time when known. |
| Purchase or refund | Record the payment date, session count, actual amount, and optional listed rate and note. This slice uses CAD in integer cents. Preview the refund amount and remaining balance. Cap refunds at the original purchase's available amounts and the client's available prepaid sessions, and route incompatible concurrent refunds to review. Defer instalments, tax accounting, invoices, expiry, and package allocation. |
| Undo or correction | Append a linked correction that reverses the prior applied effect and, where needed, substitutes the correct outcome and charge. Show what changed, why, and the net balance effect. Never edit a historical entry or the balance field. |

An outcome and its charge intent commit together locally, including zero-charge outcomes. A schedule cancellation alone never debits the ledger. Where the owner records a cancellation outcome during the same save, it is an explicit ledger decision with the observed appointment context. Use a single outcome operation carrying its charge intent so a remote device never applies half of that decision. Within the ledger stream, use the ADR debit key `appt:<id>:reason:<reason>` for initial debits. Identical concurrent decisions apply once. Incompatible reasons, including an attended/uncharged no-show pair, or differing quantities for the same key apply zero appointment debit until reviewed. Corrections and resolutions are causal successors with explicit links to the entries they settle, so reinstating a charge after a reversal does not reuse the original effect as a second debit. Store the policy version and quantity chosen at the time. A later policy revision applies prospectively. Genuine purchases have independent IDs, even when their values match. Attendance count and balance derive from settled outcomes and applied entries respectively.

The November 24 backend batch uses the applicable visit rate for daily value.
The practice rate starts at zero until entered. A client rate overrides the
practice rate. For a visit with a guest, price and extra usage each resolve
from visit, client, and practice terms in that order. Extra usage can be
zero, a quarter, a half, or one session. A charged missed visit uses the
regular visit rate. Attendance keeps its observed schedule, actual time when
provided, and the price and usage applied at recording. Daily value assigns
attendance to its actual date when known. Discounted payments and refunds
affect cash collected on their transaction dates. The local read APIs expose
projected value, recorded value, and cash collected separately.

The backend provides read-only previews for an outcome, a correction, and a
refund. Reconciliation commits explicit selections in one transaction.
Scheduling a cancellation alone writes no outcome or debit. Choosing an
outcome during cancellation writes both local operations and their outbox
entries together.

[SQLite and replay verification](status.md#attendance-prepaid-sessions-and-daily-value)

After a booked or confirmed visit ends, its Mac calendar card has
**Attended** and **No Show** in the right-click menu. Either choice saves
immediately after the store validates the booking. **Attended** debits the
applicable session usage and **No Show** debits zero. The card shows the
outcome alongside its booking status. If the menu grows, revisit grouping
the choices in an **Attendance** submenu. [Mac verification](status.md#mac-visit-attendance)

On a Mac visit with a settled **Attended** outcome, **Clear attendance**
returns the charged sessions. A recorded **No Show** can be changed to
**Attended** or cleared. The label shows the net session change, including
recorded guest usage. The selected action saves immediately. The store
checks the booking, the current outcome, and the displayed impact before
appending a linked correction with an audit note. Clearing lets the
trainer choose a new outcome.
[Mac verification](status.md#mac-attendance-corrections)

### When a booking returns after a cancellation outcome

If a concurrent move wins against a cancellation, or the owner reinstates a cancelled booking, keep the booking active and its slot occupied. Display the prior outcome and any applied charge beside it, with **Review cancellation outcome**. Schedule resolution and reinstatement leave those ledger facts intact. Apply this rule to charged and zero-charge cancellations.

On the Mac, the owner explicitly chooses **Clear outcome and reverse charge** and sees the net change before committing. That correction supersedes the cancellation in the outcome projection, keeps its audit history, and returns any units exactly once. Attendance becomes eligible after the correction settles and the active booking meets normal attendance validation. Until then, exclude it from individual attendance entry and bulk reconciliation on both devices. On iPhone show the existing charge and that correction is available on Mac.

Group corrections by the outcome decision they supersede, including any equivalent duplicate records. Identical concurrent corrections apply once. Incompatible corrections leave the previously settled outcome and its balance contribution in effect, with neither new correction applied until an explicit ledger resolution covers all competing heads. A subsequent attendance is a new causal outcome and consumes only its own authorized charge. A correction dispute continues to block new attendance entry until settled.

## 4. Proposed production data model

Use ADR-001's native SwiftUI apps, shared pure Swift domain, local GRDB/SQLite under Application Support, and private CloudKit operation sync through `CKSyncEngine`. The launch floors remain macOS 14 and iOS 17. Use one practice per Apple ID, with separate local account bindings and a dedicated production container. The approved restore design in §6 uses a stable private control zone and one active data generation at a time. Each restore attempt stages a fresh data zone. The PoC schema, container, harness, and adapter are disposable. [ADR-001 architecture and owner decisions](ADR-001-shared-engine-persistence-and-sync.md)

All synced business facts use an immutable record envelope with op UUID as record name, subject ID, kind, schema version, origin generation, authoring instant for display, causal predecessor IDs where applicable, and typed payload. Domain identifiers are opaque. Preserve unknown optional payload fields through import, migration, and export. Hold unsupported operations out of projection and expose a needs-update state if their semantics are required to interpret the subject. A receiver stages an op with missing dependencies until they arrive. A retry inserts by op ID. A same-ID payload mismatch goes to quarantine. Apply the log, outbox, and derived views in a single local transaction.

| Fact or local projection | Identity and proposed fields |
| --- | --- |
| Practice/settings revision | Practice UUID, name, zone, locale display preferences shared by the practice, weekly working intervals, currency, default rate, balance warning and charging policy. Causal revision; unresolved competing settings suspend commands that depend on disputed settings. Installation view preferences stay local. |
| Client revision and reference | Client UUID, display/contact fields, notes, start and inactive dates. References have a UUID, kind, label and URL or desktop-only locator metadata. Client deactivation is an effective-dated revision. The client links to zero or more patterns, appointments, and ledger entries. |
| Pattern revision | Pattern UUID, client ID, effective range, weekday, civil start, zone, duration, flexibility, preferred windows and hard availability. Each revision carries the effective timeline for that slot, including retirement. |
| Exception operation | Exception UUID, practice or client scope, civil start/end, zone, reason, action (set or withdraw), predecessors. Editing is a new set. Competing live intervals or withdraw-versus-edit show a conflict and conservatively block the union of applicable set intervals until resolved. |
| Appointment operation | Appointment UUID, kind (create, move, cancel, reinstate, resolve), slot/cause, origin (manual or pattern ID and original civil date), optional exception reference and explanation. Manual UUIDv4. Generated UUIDv5 uses the ADR namespace and `pattern:<PatternID>:date:<YYYY-MM-DD>` even after a move. |
| Confirmation operation | Appointment ID, confirmed schedule effect (date, start, zone, duration and its op provenance), authoring time and optional channel. Identical concurrent confirmations coalesce for display. An unconfirm operation withdraws the confirmation operations it observed. A separately recorded agreement remains active when it was outside that set. A newly settled slot after a move or time dispute requires explicit confirmation of the current version unless that version was confirmed on the winning causal branch. Returning to a previously used slot does not revive an older confirmation. |
| Outcome and ledger operations | Appointment and client IDs for attendance, classification, actual and observed scheduled time, charge reason, units and policy version. Purchase/refund/adjustment entries carry effective date, signed units, money in minor units where applicable, currency, reason and correction refs. A clear-outcome correction names the settled outcome decision it supersedes and has zero replacement debit. Resolves reference every current competing entry. |
| Local only | Rebuilt appointment, confirmation, outcome, client balance and conflict projections. Outbox, account/zone binding, CloudKit system fields and serialized engine state, restore journal, accepted account and generation binding, acknowledged baseline metadata, quarantine, file-access grants, and redacted recent errors. Local derived balances can be discarded and rebuilt. |

Store sensitive payload fields, including personal information, scheduling details, ledger data and reference targets, with `CKRecord.encryptedValues` from the first production schema. Leave the routing envelope minimal. Use additive schema changes and new local migration steps. Take a consistent pre-migration SQLite backup, including committed WAL contents, before migration. Protect the store and companions with device protection as set out in the ADR. Explain unlocked-device access, Apple recovery keys under standard protection, and the scope of Advanced Data Protection for encrypted CloudKit fields. The export is readable JSON and inherits protection from the owner's storage destination. Linked file contents stay outside the practice. [ADR-001 privacy and migration design](ADR-001-shared-engine-persistence-and-sync.md)

## 5. Offline conflicts and sync visibility

- Commands use the local projection and save offline. Write the causal predecessors the authoring device has seen. Both devices reduce the same facts to the same result, independent of wall-clock timestamps and arrival order. Concurrent incompatible moves and move-versus-cancel produce one appointment with holds on both candidate intervals, including the interval the cancelling device observed. Identical schedule effects coalesce. Distinct appointment IDs that overlap remain visible and blocked for further booking. A hold occupies time while displaying the underlying intent instead of two confirmed appointments.
- Show side-by-side changes with the prior slot, each device's intent, and related confirmation and outcome history. Pick a schedule intent or first settle it and then move to another free slot. Resolve against all known maximal predecessors. Recheck validation and surface a newly arrived competing intent. Schedule resolution never writes the ledger. Ledger resolution never clears a schedule conflict. Concurrent different client or pattern revisions require a whole-revision choice and suspend affected expansion. Preserve booked rows and history.
- Display **Saved on this device** as soon as the transaction commits. Show pending count until server acknowledgement, last successful fetch, and conflict count. Distinguish Offline, Sync off, Unavailable (with reason), iCloud storage full, Sync stopped, and Restoring. An up-to-date indicator describes this device's last successful exchange. Offer Sync Now via the ADR adapter on each device. Recommend a foreground catch-up trigger on activation when sync is enabled. Test it separately from passive delivery. Coalesce fetches and let the engine schedule transient retries.
- On an ordinary offline launch or reconnect, an existing account-bound practice stays editable using its last accepted generation. Put new changes in that generation’s local outbox. Block transmission until the adapter verifies the bound account and active generation. A timeout, missing network, or incomplete ordinary fetch keeps sends paused and local edits available.
- Enter **Restoring** and mark the old projection stale only with positive restore evidence, such as a head that names an in-progress restore or a newer generation. Keep the write pause across a relaunch until the head verifies either a completed abort back to the same active generation or a completed replacement that the device can adopt. A reported deletion or `zoneNotFound` triggers a head check and stops sends. An unexplained missing zone or encryption-key reset enters its own recovery state with local work retained. Record the trigger in diagnostics. [ADR-001 offline and recovery states](ADR-001-shared-engine-persistence-and-sync.md#offline-behavior-and-sync-states)
- Sign-out hides the account-bound practice. Retain unsent edits in a protected account-bound store until explicit Export or Discard. The phone recovery prompt exposes the pending count. Require the original account to be reverified before opening or exporting its readable recovery snapshot. Label it as containing local pending work, let the owner choose the destination, and verify success before offering to discard the local copy. A different Apple ID opens a separate empty or downloaded practice and cannot send the prior account's ops. An unbound local practice can be uploaded after explicit choice and an empty-zone check. If the account already has a practice, offer to export the local one and open the cloud copy, or use explicit Replace on the Mac.

## 6. Backup and restore

**Export on Mac.** Write a consistent, versioned `slotit-snapshot` JSON file with practice identity, export time, source generation, app schema version, canonical operation hash and count, and original op IDs. Include committed local work still pending in the outbox and identify that count in the summary. Verify the written export by reading and hashing it. Show date, client and booking counts, ledger summary, and reference inventory. Record the date of last verified export. Import verifies format, hash, supported semantics, and operation dependencies, then dry-runs the projection before changing the practice. Local-only replacement can complete offline.

### Approved design for cloud-bound Replace

Use a **new, never-reused CloudKit data-zone ID for each generation**. Keep a single `PracticeHead` record in a stable private control zone. The head contains practice ID, phase, generation number, data-zone ID, and the expected baseline digest/count. In Staging and Cutover it also records the attempt ID and the full prior Active binding, if any. The prior binding includes zone ID, generation, and baseline digest/count. Keep the most recent attempt disposition and the highest allocated generation on the head. Every transition compares the server change tag and checks the expected phase, attempt and bindings. Allocate a fresh generation and zone ID for each new attempt, including after an abort. The head coordinates recovery and routing. Business facts remain immutable and sync through `CKSyncEngine`.

A queued upload is bound to its original account, generation, and full record ID, including zone ID. Retries retain that destination. The adapter drops old pending sends on adoption and never recreates a retired zone. An in-flight request can reach the old zone before retirement, or fail after retirement. Its record ID cannot address the replacement zone. This is the transport fence. Head verification remains necessary for routing, with the distinct data-zone IDs protecting the gap between verification and send. [CloudKit record IDs](https://developer.apple.com/documentation/cloudkit/ckrecord/id/init(recordname:zoneid:)) · [CloudKit conditional saves](https://developer.apple.com/documentation/cloudkit/ckmodifyrecordsoperation/recordsavepolicy/ifserverrecordunchanged)

The baseline is exactly the snapshot operations uploaded with a baseline marker for the target generation. Preserve each source operation ID and immutable payload. Normal edits in that generation carry its upload generation and no baseline marker. Compute SHA-256 over the RFC 8785 canonical UTF-8 JSON array of immutable operation envelopes ordered by lowercase UUID. Include unknown optional payload fields and exclude transport metadata such as baseline markers and system fields. Count distinct op IDs. Verify only baseline-marked records against the manifest, then validate and apply later operations from that generation separately. A zero-operation baseline is valid with an explicit manifest matching the count and digest of the empty array. [JSON Canonicalization Scheme](https://www.rfc-editor.org/rfc/rfc8785)

1. **Claim Staging.** A fresh install reads the bound account’s head. An Active head directs it to the verified generation. A Staging or Cutover head directs it to wait for recovery or publication. A successful lookup with no head on an unbound install, or a verified Uninitialized head, allows the owner to explicitly start setup or import. A previously bound installation that loses its head keeps its local practice and outbox and pauses sends for recovery. For Replace, preview the verified snapshot, balance and pending local changes. Offer a verified pre-restore export. Persist the exact snapshot and journal before conditionally claiming Staging under the bound account. Store the attempt, target, expected baseline and previous binding in the server head so another Mac can recover without the journal.
2. **Prepare the target.** Pause ordinary sends on the initiating Mac. Upload the baseline with the original operation IDs, save the immutable `PracticeGeneration` manifest after the operations are acknowledged, and verify the complete staged baseline against the head. A Mac signed in to the original account can explicitly resume the attempt with the exact verified snapshot or with the complete staged baseline already on the server. If only the manifest is missing, verify the complete staged operation set against the head’s expected hash and count before writing the manifest. Staging never grants authority to retire the prior zone.
3. **Abort safely before cutover.** If the source Mac or snapshot is lost and staging cannot finish, an owner-authorized Mac can verify that the prior zone still exists and its saved binding and baseline are intact. Conditionally change that exact Staging head back to the prior Active binding and record the aborted attempt. For first setup with no prior zone, conditionally return to Uninitialized instead. A missing or unverifiable prior zone blocks reactivation. A failed or ambiguous conditional write requires rereading the head before acting. After a verified abort to the same generation, peers resume their existing practice and outbox without quarantining same-generation work. Ignore the abandoned target and clean it up separately. Its zone ID stays retired from allocation.
4. **Commit cutover before retiring anything.** After verifying the staged baseline and manifest, conditionally transition the exact Staging head to **Cutover**, preserving the attempt and both bindings. The server-committed Cutover head is the point of no return. Send the old-zone deletion only after confirming the server holds Cutover for that attempt and its exact prior zone. Before this transition, even an already-running staging worker has no retirement authority. If abort wins the change-tag race, the worker must stop. If Cutover wins, abort is rejected even if deletion has yet to start. A lost acknowledgement requires rereading the server head. Process-local intent or a cached Staging head grants no delete authority.
5. **Recover forward from Cutover.** An authorized Mac on the original account can resume from the head and verified staged baseline without the initiator’s journal or snapshot. Confirm the exact attempt and target before retrying. Retire only the zone named by the prior binding. Confirm retirement in the bound account before conditionally publishing Active for the verified target. For initialization there is no old zone to retire. A matching Active head after an ambiguous publish means publication already succeeded. If the staged baseline is missing or fails verification, keep the practice paused and retain local copies. Require an explicit recovery from a verified snapshot under a new conditional attempt with a fresh generation and zone ID. Carry forward the prohibition on reactivating the old zone. Recovery from a different backup requires its own preview and confirmation. Keep a recovering Mac’s available snapshot and journal until local adoption succeeds.
6. **Adopt atomically.** A peer with verified evidence of restore shows its previous projection as stale and pauses local edits. It reads the head on launch and reconnect, so adoption does not depend on receiving a deletion event. After replacement, verify the Active binding, manifest and complete baseline. Recheck the head before atomically adopting the new projection, quarantining prior operations absent from the verified new log, and clearing their pending sends. Never retarget or replay quarantine automatically. A regular reinstall downloads acknowledged cloud work. An export can recover unsent work.

The approved production design supersedes the fixed-zone Phase A procedure. Signed CloudKit validation remains pending. Run A7, A9–A11 and signed D5/D7 as part of the approved sync and recovery work in the dedicated development environment. The signed restore checks gate advancement of the signed sync milestone and schema promotion. Distinguish deliberate purge, unexpected missing zone, and encryption-key reset. Keep local data and require explicit authorization for recovery uploads to a fresh generation. [Approved ADR-001 restore protocol](ADR-001-shared-engine-persistence-and-sync.md#approved-production-restore-2026-11-24)

## 7. Owner decisions

Confirm or change a provisional default when its slice comes up.

| Priority | Decision | Recommended default and tradeoff |
| --- | --- | --- |
| Before standing rule changes | How should a weekday revision with an extra visit in the transition week be reviewed? | Preview both visits and require explicit acceptance before committing the additional visit. The backend already applies this review when a dated move leaves a separate standing proposal on the destination day. The owner approved the seven-date batch limit and exclusion of confirmed visits from automatic suggestions on November 24. |
| Before standing schedule and exceptions | Which constraints should the first calendar enforce? | One practice zone, real availability ranges, inclusive dated absences, and review of existing bookings when exceptions change. Use dated blocks first. Add weekly repeating professional blocks in the initial usable target only if the trainer needs them regularly. |
| Before the affected iPhone work | Which actions belong on the phone? | Add, move, cancel, confirm, show contacts and balance, record outcomes, and resolve dated schedule conflicts. A Mac-only conflict resolution option reduces phone UI work but can leave the trainer unable to release a held slot while away from the Mac. Keep policy, purchases, refunds, and ledger dispute resolution on Mac. Limit phone export to pending-work recovery at sign-out, with verification of the original account. |
| Before release criteria | How fresh must the schedule be while either app is in the background? | Require no-relaunch delivery after foregrounding or Wi-Fi return under the tested conditions and provide Sync Now. Measure background Mac and cellular-only iPhone separately. Accept best-effort passive delivery with honest status unless the workflow requires a background freshness guarantee. A hard requirement would reopen the sync design if device results miss it. |
| Before Mac acceptance | Which Mac workflows meet the trainer's daily needs? | Use working Mac slices to review manual workflow parity, dated history, ledger, and recovery. Decide whether suggestions, dedicated reports, linked references, or mail drafts are needed. The owner explicitly decides when the Mac app meets the practice's needs. |
| Before production release | What evidence is required for real-client use? | Complete the applicable account, recovery, and signed sync checks. Keep formal invoices, taxes, template language, and automatic sending for a later design. |

Existing ADR decisions remain in force for the first release, including one practice per Apple ID, phone attendance that can charge, the minimum OS versions, device protection without an app passphrase, protected retention of pending work on sign-out, and the deferred license/distribution choice.

**Remaining scope decisions.** Confirm iPhone conflict resolution and sign-out export scope when those slices come up. Keep schedule and ledger reducers independent, sync business facts as immutable operations, and require separate authorization for schema promotion. The brief proposes suggestions, dedicated reports, and reference opening in the MVP. Review the [roadmap workflows](#9-roadmap-workflows) when choosing slices. The first daily-use scope remains an owner decision.

## 8. Milestones and acceptance

The [backend development plan](backend-development-plan.md) sets the order
through the Mac UI design handoff. Build and check each agreed slice after Go.
The [current status](status.md) records the working slice and next steps.
A failure in a data integrity check blocks relying on that behavior until it
is fixed and verified.

| Working increment | Evidence required |
| --- | --- |
| Existing local Mac calendar | See the dated booking, standing appointment, and bundled Help results in [project status](status.md). |
| Client and scheduling backend | Check stable occurrence identity, civil time, commitment, absence handling, vacancy suggestions, and booked history with the relevant domain and local-store cases below. |
| Attendance, ledger, and daily value backend | Check confirmation, explicit outcomes, client and guest charging, corrections, and daily value through the Swift packages. The November 24 representative run verified these workflows and measured the main reads at 30 clients. [Evidence](status.md#representative-practice-verification) |
| Mac UI design and implementation | Start with the owner's design handoff and use the [roadmap workflows](#9-roadmap-workflows) to choose slices. Verify the approved workflows through the app, including accessible date/time entry and attendance and charge review. |
| Owner acceptance of the Mac app | The owner tries the agreed Mac workflows and confirms the app meets the practice's needs. This is the gate for starting iPhone work. |
| iPhone companion and signed two-device sync | After owner acceptance of the Mac app, use fake clients and a separate development environment. Verify a dated edit, accurate status, immutable operations, account isolation, real-offline conflicts, and generation fencing. The signed account and restore cases below are required before advancing this milestone. |
| Recovery and real-client readiness | Run a verified backup and restore drill through the app and check account controls, privacy copy, and owner-selected daily-use cases. |
| Further product increments | Check reference opening, dedicated reports, or communication against the relevant cases when included in a slice. |

**Schema promotion.** Close ADR gates 1–9 on the production-shaped design in
the dedicated development environment. Use signed physical devices for device
checks. Record the D2 background and cellular results against the owner's
freshness criteria. Obtain separate authorization to promote. Before putting
real client data into the promoted environment, run a smoke test there with
fake clients.

### ADR gate evidence and closure

The [PoC gate results](PoC-findings.md#gates) distinguish fixture, partial device, and signed device evidence. Each planned case below blocks promotion. Gates 4, 6, 7, and 8 also block advancement of the signed sync milestone.

| ADR gate | Evidence so far | Required closure |
| --- | --- | --- |
| 1. Pure reducers and stable occurrence identity | Pure PoC fixtures passed. | A1 and A5 with the production domain package. |
| 2. Schedule conflict and held-slot refusal | Move/cancel converged on devices with a Wi-Fi isolation caveat. Held-slot refusal was unverified. | D3 with isolated devices. Preserve both holds and reject a new local save once they are visible. |
| 3. Idempotent debit | Device outcomes matched with the same isolation caveat. | D3 with both outboxes pending before reconnect. Apply a duplicate charge once and withhold conflicting charges until resolved. |
| 4. Restore without replay | Restore retest with one unsent create passed after iPhone relaunch. | A7, A10, A11, D5 and D7. Verify incomplete restore, interruption, old-zone isolation, lost-initiator recovery and no replay. Exercise zone-not-found recovery in fixtures. |
| 5. Additive compatibility | Local migration passed. No mixed-build device run. | D4 on old/new signed builds. Exchange and preserve an optional field in both directions. |
| 6. Account isolation | Local checks only. | D4 with real sign-out and two test Apple IDs. Verify no cross-account uploads or display of the previous practice. |
| 7. Immutable operation transport | PoC code rule passed. CloudKit evidence was incomplete. | Inspect D1 CloudKit records at the signed sync milestone and verify again in D3. A move appends an op while the create stays intact. Appointment and balance projections have no upload mapping. |
| 8. Adoption without a deletion event | Device coverage was an unsent create after relaunch. Fixtures covered unsent move and attendance. | A9 and D5 with unsent move and attendance and no reliance on a deletion event, for a running peer and a relaunch. Obsolete operations stay out of the replacement zone. |
| 9. Independent schedule and ledger resolution | PoC fixtures passed. Signed device test remained open. | A5, A8 and D3. Resolve in both orders and verify each resolution leaves the other projection intact. |

### Automated domain and local-store cases

Use fixed clocks and test both operation arrival orders for concurrent cases. Numbers in parentheses map to the [brief's acceptance scenarios](../SlotIt.md#18-acceptance-scenarios-for-planning-and-testing) and its [platform additions](../SlotIt.md#additional-acceptance-cases).

| ID | Exercise and expected result |
| --- | --- |
| A1 | **Standing stability and commitment (1, 5, 21).** View four weeks of Mon/Wed/Fri twice on both projections. Expect the same slots and occurrence IDs and an unchanged log. Explicitly commit one week. Change the client's preference and the standing start from next week. The confirmed dated visit retains its time and ID. Each later eligible uncommitted occurrence follows the effective standing revision. Changing weekday midweek previews both visits and requires explicit acceptance before committing the extra visit. Commit the same proposal offline on two stores. One logical booking. Different committed times for that same occurrence produce one held conflict. |
| A2 | **Absence and withdrawal (2, 6).** Enter a four-Wednesday noon absence for client A. The eligible noon proposals vanish only for those dates. A committed noon appointment remains visible and occupied until moved or cancelled. Add a partial-day professional block cutting into the middle of a 90-minute visit. It creates review needs for the entire affected booking and rejects a new overlapping save. Withdraw the block and absence. Eligible projections return and prior explicit moves/cancellations remain. |
| A3 | **Move, confirm, cancel and reinstate (5, 16).** Confirm Stefan's Wednesday at 15:00, move it to Thursday at noon, and verify the old confirmation is historical and Wednesday does not regenerate. Reconfirm, then cancel. The slot is free and the record stays in history. Reinstate after checking collisions. A 90-minute slot touching another interval at its endpoint is allowed. A slot overlapping by one minute is refused. A cross-date move that leaves a separate standing visit on the destination day requires explicit acceptance even when the visits do not overlap. |
| A4 | **Outcome and balance (7, 8, 9, 13).** Seed a ten-session purchase. Advance the clock past a visit and verify zero charge. Record a 90-minute attendance and expect 9. Record an on-time cancellation, professional cancellation and default no-show and expect 9. Correct the attendance to an uncharged outcome and expect 10, with both entries visible. Enable the proposed charge policy for a later no-show and expect 9 without any retroactive debit. Refund two eligible units and expect 7. Verify exact-date lookup uses actual time if supplied, with scheduled context retained. Repeat on an empty balance and expect attendance and an explicit −1. |
| A5 | **Causal convergence and correction (8, 17, 21).** Apply concurrent move/move, move/cancel, two distinct bookings claiming one slot, client active/inactive edits, and concurrent pattern revisions in both orders. Expect the specified holds, visible conflicts, suspended expansion and preserved histories. A resolve omitting a maximal competing op is refused. Deliver duplicate attended, conflicting units for the same reason, attended vs. uncharged no-show, and incompatible refunds/corrections. Verify one debit for duplicates and unresolved inconsistent effects held for review. Resolve schedule and ledger in both sequences and verify each affects its own projection. |
| A6 | **Civil time (15).** Expand Wednesday 15:00 before and after DST in Europe/Amsterdam and see 15:00 locally in both weeks despite differing UTC offsets. Reject 02:30 in the spring-forward gap. Resolve 2026-11-01 01:30 in America/New_York to the earlier occurrence (UTC−04:00). A device zone change does not alter the intended appointment. |
| A7 | **Durability and format (12, 14, 19, 21).** Interrupt a local write and retry, verifying that the ledger intent and outbox are atomic. Migrate an older database with an unknown optional field and round-trip it. Export pending work and restore original IDs on an empty install. Reject unsupported formats and corrupted hashes without altering the open practice. Run restore with an intentionally empty verified baseline and reject an unmarked empty fetch. Verify post-restore edits do not invalidate the baseline. Reject changed payloads with the same IDs and verify an identical digest across arrival orders and unknown optional-field round trips. |
| A8 | **Active booking with cancellation history (7, 8, 17).** Start with ten visits. Charge one for a late cancel while a peer moves the booking. Resolve to the move and expect an active booking, review flag, and balance 9. Exclude it from attendance and bulk reconciliation. Clear the outcome on Mac and expect 10, then record eligible attendance and expect 9. Repeat with explicit reinstatement and zero-charge cancellation. Deliver duplicate clears and differing corrections in both orders. Verify the reversal applies once after settlement. |
| A9 | **Offline startup and restore state (13, 18, 19).** Launch an accepted practice offline and commit an edit. Simulate an ordinary head-check timeout. Keep edits available, outbox durable, and sends paused. Reconnect to the same generation and send once. Separately, observe an in-progress restore or newer-generation head. Verify stale read-only state across relaunch and quarantine old pending work on adoption. An unexplained missing head retains local work and pauses sends. |
| A10 | **Restore coordination (12, 14, 19).** Race two attempts against one head and require a single winning transition. Lose acknowledgements after staging, Cutover, retirement, or publication. Resume the matching attempt without changing IDs. Verify first-install behavior during initialization and after publication. Delay an old-zone request across cutover and verify it retains its full original record ID and cannot be retargeted. |
| A11 | **Lost restore initiator (12, 14, 19).** Lose the initiator, journal and snapshot with a partial target and an intact old zone. Verify abort restores the prior binding and pending edits, and a delayed staging worker cannot retire that zone. Repeat for first setup and expect Uninitialized. Race abort and Cutover in both orders, including a lost acknowledgement, and verify only the winning transition takes effect. Losing the initiator after Cutover must allow a second Mac to finish from the verified staged baseline, both before and after old-zone retirement. A missing old zone before abort, or a missing or invalid target after Cutover, stays paused until authorized recovery. Verify a fresh attempt uses a new generation and zone ID. |

### Signed Mac and iPhone cases

Use a dedicated test practice with fake clients and signed builds. Record versions, entitlement/environment, process continuity, network state, outbox acknowledgements, receiving fetch and apply events, and resulting op IDs. For real-offline cases isolate each device at the network level. On iPhone verify both Wi-Fi and cellular are disabled or blocked. Confirm pending outboxes and absence on the other device before reconnection. A log fixture complements a device result when a CloudKit event cannot be forced reliably.

| ID | Exercise and expected result |
| --- | --- |
| D1 | **No-relaunch workflow (16, 18).** Reproduce the November 24 delivery conditions using a saved dated move from iPhone to Mac, then a Mac edit to iPhone. Foreground the open Mac and restore iPhone Wi-Fi as in the recorded conditions. Expect the receiving device to show the same ID and intended slot, no extra booking, and unchanged standing rule. Save and sync a phone edit with the Mac off, then confirm the Mac fetches it when back. Check that a sender acknowledgement does not claim remote delivery. |
| D2 | **Passive and cellular delivery (18).** With Mac awake, app open and window backgrounded, send from iPhone and observe receiver logs for ten minutes without activating the Mac, making an explicit fetch, or relaunching. Record delivery time or time-out, then foreground and verify catch-up in the same process. Repeat in the other direction with iPhone Wi-Fi disabled, cellular data allowed, and the app in the foreground on a working cellular connection. Keep activation and manual refresh out of the observation window. Ten minutes is a test observation bound. Decide release implications against the owner's freshness requirement. |
| D3 | **Real-offline conflicts and ledger (8, 17).** On disconnected devices move a 12:00 visit to 16:00 on Mac and cancel it on iPhone. Reconnect and expect a single unresolved appointment with holds at 12:00 and 16:00. Try to book a second person in either hold. Save must fail after both holds are visible. Test an unseen remote race separately and verify both bookings remain visible with an overlap flag. Resolve against both intents and verify convergence. Repeat separate runs with duplicate attended and attended vs. no-show. Verify one charge and no charge pending review respectively. Create both a schedule and ledger conflict on one booking and resolve each independently on real devices. Check the charged-cancellation case from A8 in the Mac ledger and iPhone day view. |
| D4 | **Availability, interruption, account, and mixed versions (13, 18).** Disconnect during a send, restart, and get one op and one dated row. Exercise an ordinary offline cold start, iCloud disabled or unavailable, and full quota. Use fault fixtures for errors that cannot be staged on hardware. Verify local saves survive relaunch and pending work catches up on the same generation once available. Reinstall after acknowledgement and recover the booking. Exercise real sign-out with an empty outbox, pending-work Export and Discard, and a second test Apple ID. Verify that only the original account can reopen or export its protected practice, cancelled or failed export preserves pending work, and no prior-account records appear on or upload to the other account. Exercise old and new signed builds exchanging an added optional field in both directions, preserving it through export. |
| D5 | **Restore across a reset (12, 14, 19).** Export S0, then sync a move and charge. Keep iPhone offline with an additional unsent move and an unsent attendance on a different booking that has no settled outcome. Restore S0 on Mac. Test an iPhone returning during the incomplete upload and a separate run reconnecting after completion without relying on a deletion event. Test both a running phone and a relaunch. Check that the previous projection is labelled stale until verified, obsolete sends are fenced, discarded work is quarantined, and schedule, IDs and balances match S0. Interrupt the initiator before manifest acknowledgement and after old-zone retirement. Resume the same attempt, verify IDs and balances, then apply a later edit and verify the baseline remains valid. In the development container delay a request bound to the old zone until after cutover. Verify the old zone stays retired and no write lands in the replacement zone. Exercise zone-not-found variants and competing head updates with fixtures. |
| D6 | **Practical companion and desktop workflows (9, 13, 16).** With a local copy and no network, navigate to any date, inspect contacts, add and move a dated appointment using the picker, confirm, cancel and record an outcome. On Mac, do the same through the keyboard-accessible form and reconcile a day with an excluded no-show. Verify the charge previews, history and sync labels. Verify the client history view answers whether a person attended on a particular date. |
| D7 | **Lost-initiator restore recovery (14, 19).** In the signed development environment, make the initiating Mac’s journal and source snapshot unavailable and recover using a clean Mac session on the same account. Before Cutover, abort a partially staged attempt with the old zone intact. Verify the iPhone resumes editing, sends pending work to the same generation once, and retains its schedule and balance. Resume a delayed staging worker and verify it cannot retire the active zone. In separate runs lose the initiator immediately after confirming Cutover and after retirement. Attempt abort and verify refusal, then finish from the cloud baseline alone. Verify the restored operation IDs and ledger balance on Mac and iPhone, and that obsolete pending work never reaches the target. |

### Additional feature cases

- **Suggestions (3, 4).** Given four noon gaps and an otherwise fixed week, show Stefan's eligible same-day moves in repeatable order. Declining writes no ops. Accept two specific dates and verify only those appointments move and the normal recurrence remains.
- **Reports and links (9, 11, 20).** A built-in date-range report agrees with settled attendance and ledger projections. On Mac open the single reference or choose among several, with a relink action for a missing file. On iPhone a desktop-only reference is labelled and a valid web link opens through the system browser.
- **Communication if selected (10).** Review affected recipients and remove one before creating drafts. Check old/new details and distinguish an update from a request for agreement. Opening a system mail draft records Prepared. A separate explicit action records owner-reported sending, and confirmation requires evidence of agreement.

## 9. Roadmap workflows

### Mac Calendar, Sessions, and purchase follow-up

The owner approved this batch on November 27. The earlier Mac walkthroughs
below use the controls and behavior available in their builds.

- Opening Clients keeps keyboard search available with the focus outline
  around the search field. **Purchase History** includes purchases and their
  refunds. **Group Purchase History** opens in the workspace and uses Back.
  The [personal Session Log](#personal-session-log) shows attended visits
  and attendance adjustments.
- **Buy Sessions…** keeps the unit price and quote visible while editing
  quantity. An empty or invalid count displays zero totals and disables
  **Record Purchase**. The unit price and discount start with the configured
  terms. The money and percentage fields edit the same discount. The last
  edit determines the charge, and a money entry keeps its exact currency
  amount. The saved purchase retains the final terms and calculated tax.
- Right-click empty Calendar space for **New Appointment…** and **Clients**.
  Visit actions put attendance and planned attendees before time lock,
  **Edit Date & Time…**, and **Delete…**, when applicable. Add an actual
  drop-in inside **Record Attendance…**. Use **Planned Attendees…** for an
  expected attendee.
- **Delete…** can remove one visit or end a repeating schedule from the
  displayed calendar date. Ending the series reviews saved bookings from
  that date, including locked bookings, before cancelling them. Recorded
  attendance and past visits remain available. Earlier upcoming repeats keep
  their schedule and the Sessions view shows its last remaining visit.
- **Edit Date & Time…** offers **This Visit** and **This and Future Repeats**
  for a repeating visit. The second choice revises the rule and reschedules
  its selected and future bookings together. An elapsed visit can anchor a
  revised schedule and retains its historical booking. Review dated moves and
  any affected time locks. A changed locked time needs to be locked again
  after agreement on the new time. Preserve booking identities, saved rosters,
  and prior revisions. A stale or conflicting review saves no part of the batch.
- A group member can keep and add their own repeating visits. Personal and
  group **Sessions** show the corresponding schedules and can both open
  **New Appointment…**. Use **Needs Attendance** to review finished visits
  with no recorded outcome, including visits that ended earlier today,
  and **Skipped and Cancelled** for recovery where available. On a client’s
  **Log**, **Needs Attendance** also shows booked group visits with that
  client in the saved roster. Session Log rows retain attendance and payment
  actions. The former **Visits…** sheet is
  retired. **View** on a named planned attendee opens their profile. The
  group name opens its card. Back restores the same planned-attendee draft.
- **New Appointment…** supports **Once**, **Every Week**, **Every 2 Weeks**,
  and monthly repeats by date or weekday occurrence. The first visit sets the
  anchor in the practice time zone. A month without that date or ordinal weekday
  has no occurrence. Preserve existing weekly occurrence IDs, and count recurring
  drop-ins against the series' actual cadence.
- Use a bounded app-session history for checked Undo and Redo of saved edits.
  Text undo retains its normal behavior. Attendance and purchases use their
  own correction and refund workflows. Reversals append operations and check
  current revisions and dependent bookings before writing.

These workflows add detail to the [product brief](../SlotIt.md) and the
milestones above. Ordering, screen design, and inclusion in the first
daily-use release are open. Use the examples to agree on slices and their
checks with the owner.

### Mac keyboard driving and Undo / Redo

1. **Keyboard driving in Calendar and Clients.** Use **⌘1** for Calendar,
   **⌘2** for Clients and its search field, and **⌘F** to return to search.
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
   **⌘[** and **⌘]** history. [Verification status](status.md#mac-keyboard-driving)
2. **Edit menu and saved profile Undo / Redo.** The Edit menu shows
   **Undo Edit Profile** and **Redo Edit Profile** when available, with
   **⌘Z** and **⇧⌘Z**. History covers saved edits to existing profiles in
   the current Mac workspace. Text editing keeps ordinary text undo and
   redo. Finish the visible profile draft before using saved history.
   Changes to profile data append checked revisions and outbox entries.
   The same transaction restores affected device-local file links.
   If a newer edit prevents a reversal, leave it in place, explain the
   conflict, and clear history for that client. An interrupted write
   preserves the history entry so it can retry.
   A changed profile save clears Redo. Archiving or restoring a client
   clears that client's history. Booking and ledger changes keep profile
   history available. Client creation, archive and restore, bookings,
   attendance, and purchases are outside saved Undo / Redo in this slice.
   Attendance and payment changes follow the linked correction and refund
   rules.
   Check labels and availability, successive edits, a new edit after Undo,
   text-field undo, a stale revision, and a failed outbox write. Reopen
   the store and verify the last successful change and its outbox entry.
   [Verification status](status.md#mac-saved-profile-undo-and-redo)

### Mac calendar selection and deletion

A click selects one calendar card and outlines it. Double-click or Return
opens the date and time editor for an editable booking. Right-click offers
**Edit Date & Time…** where available and keeps the existing visit actions.
Dragging an editable booking still moves it through the existing review.

Press Delete on a selected card or choose **Delete Appointment…** from
its menu. The confirmation shows the client or group, date, and time.
Return chooses **Keep Appointment**, and Escape closes the dialog. For a
booked visit, **Delete Appointment** removes that date from the calendar
and frees its time. Visits with recorded attendance or a pending attendance
review must be cleared or resolved first.

For a gray solo or group proposal, **Skip This Visit** removes only that
date. A dated cancellation and its reason stay in booking history.
**End Weekly Appointments From This Date** stops unbooked proposals
from the selected practice-local date onward.
Earlier dates and all saved bookings keep their history. The group’s
**Weekly Appointments** displays the cutoff. Ending a series and skipping
a visit leave session balances alone.

Check the selection outline and all three editing gestures, both ways to
open the confirmation, both ways to keep the visit, and disappearance
after deletion and relaunch. For solo and group proposals, check that a
skipped date leaves the following week available, then end the series and
check that later proposals disappear while saved visits remain confirmed.
Check a booked visit with recorded attendance.
[Verification status](status.md#mac-calendar-selection-and-deletion)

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

**Create Client** opens a blank card in the right pane. The client list and
search remain available. Return in search opens a client while the new card
remains under **New Client Drafts**. Only **Save Client** creates the client
record. The owner approved this arrangement on November 26.
[Mac verification](status.md#mac-create-client)

With two fake clients, edit one profile and switch to the other. Verify
the pencil remains, the warning includes the hidden draft, and reviewing
returns to it. Save or cancel each draft and verify the pencil and warning
clear. Check that neither quit nor close silently discards changed drafts.
[Verification status](status.md#mac-profile-draft-safeguards)

### Session pricing, purchases, and client history

The Mac app and earlier pricing proposal below describe the client-based
model. The owner clarified the direction for future work on November 25.
See [revised group and package direction](#revised-group-and-package-direction).

- **Clients** opens in the main Mac window with a client list and the
  selected profile and session balance. Edit name, nickname, address,
  phone, email, and notes in place. **Session Log** opens purchases, applied
  refunds, and recorded visit outcomes in a separate view. **⌘[** and
  **⌘]** traverse the calendar, profiles, and log in visited order.
  **Add Sessions…** opens a purchase dialog for the selected client. The
  booking editor and booked card show the current remaining balance once
  the client has a purchase. The card tint blends from the accent color at
  five or more sessions toward red at one or fewer.
  [Mac verification](status.md#mac-clients-and-session-log)

- Let the trainer add, edit, and remove named session types with a duration
  and price. A catalog can include 60- and 90-minute singles and doubles
  at regular or grandfathered rates. Copy a session type into a client
  profile and allow client-specific terms, including a zero price. Define
  how a client can pick up later catalog changes. Preserve the terms
  recorded on past purchases and visits.
- Configure purchase discounts by quantity. For example, 10–19 sessions get
  10% off and 20 or more get 12% off. Quote 20 sessions at $100 each for
  $1,760. Cancel the quote and verify zero ledger changes. Save the paid
  purchase and verify the amount, applied rate and discount, and 20 added
  sessions exactly once.
- For the planned purchase pricing dialog, **Charge** is the total the
  client pays, including tax. Use the practice's configured sales-tax rate
  to show the amount before tax and the included tax. An $810.00 charge
  with 12% included tax shows $723.21 before tax and $86.79 in tax. Preserve
  the rate and breakdown recorded with the purchase. Gym fees are outside
  this scope.
- Carry full name and nickname, address, email, multiple phone numbers,
  and a preferred contact method (email, call, or text) into the client
  profile. Show bought, used, and remaining sessions from the ledger.
  Include actual date, time, and duration, optional visit notes, and a
  one-visit charge adjustment in the attendance history. Keep client file
  and web references available from the relevant work views.

### Personal Session Log

In **Clients**, open **Log** under **Sessions** to find the client’s
**Session Log**.
It shows visits they attended, including named drop-ins. A visit booked
for one person is labeled **Solo**, including when a guest joins. A group
visit shows the name saved with its booked roster. Membership changes
leave that label and the original attendance intact. Correcting attendance
updates the log for each person whose attendance changed.

**Group Sessions** shows the shared schedule and its visit actions.
Record or correct a group outcome from the visit in Calendar. A recorded
no-show has no entry in the personal Session Log.
[Mac verification](status.md#mac-personal-session-log)

### Revised group and package direction

- Keep separate client profiles and individual attendance logs. A client can
  belong to several groups and can also book solo visits. Each group has a
  schedule, a pricing plan, a default duration, and an owner. Use the group’s
  optional name or the name derived from its members. A person owns each new
  purchase. [Group ownership and client cards](#group-ownership-and-client-cards)
- Configure offered durations, named pricing plans, the maximum people per
  session, and a total session price for each plan, duration, and headcount.
  A blank price leaves that combination unavailable for purchase. An explicit
  zero sets a free session price. Quantity discounts use consecutive bands
  with an open-ended final band. The owner confirmed the example of 0–9 at
  0%, 10–19 at 10%, 20–29 at 12%, and 30 or more at 15%. The trainer enters
  their own prices and discounts in [Mac pricing settings](status.md#mac-pricing-settings),
  which the owner tried and accepted on November 26.
- A purchase adds sessions for a specific duration and headcount and keeps
  the plan and quoted price, discount, charge, and tax breakdown. The form
  defaults to the group's plan, duration, and current headcount. The trainer
  can choose another offered duration or headcount for the purchase.
- Schedule the group and let the trainer change the duration of an individual
  visit. Record everyone together or select the people who attended. Debit
  one session at the visit's duration, using the actual headcount when
  covered or the next higher headcount with available sessions. Add an
  attendance entry only to each attendee's personal log.
- Settle which packages to use after a plan change or when several purchases
  qualify, what happens when no package covers the visit, and how one-off
  attendees pay and count toward the host group's debit. See the Mac slices
  below for decisions on package selection, uncovered visits, and membership
  changes.

#### First Mac group slice

From an active client's card, create a group by selecting other ungrouped
clients within the practice's capacity. Show the group members, pricing
plan, default session length for purchases, and weekly schedule from each card.
Edit the defaults and add members from any member's card. Add the group's weekly
appointments and book one occurrence from the day calendar under the
members' names. Keep each booked date and its roster stable.

On a solo client card, set or clear the pricing plan and default session
length independently in **Edit Profile** or **New Client**. Both fields
follow the name fields and come before contact details. Use those values to prefill **Buy
Sessions…** and the length to prefill new solo weekly appointments from
the client card or Calendar. **Create
Group…** starts with the founding client's defaults and lets the trainer
review them before saving. With no saved value, purchase and group forms
start with the first configured option and the solo weekly form starts at
60 minutes. If a saved option is removed from pricing, choose an available
option when creating a group or buying sessions. The saved duration can
still prefill a weekly appointment.

Every member's card shows the group's pricing plan. The group editor shows
its default session length. Personal defaults stay saved and apply to
personal purchase quotes and solo appointments.
[Mac verification](status.md#mac-solo-and-group-defaults)

The owner approved creation from clients without solo standing slots on
November 26. The existing individual dated bookings stay on the calendar.
The owner approved inline **Create Group…** and **Edit Group…** with the
searchable sidebar as the member source. Add from the highlighted result
with **⌘Return**, or drag a client into **Members**. Plain Return opens a
profile and keeps the named destination visible. Show distinguishing details
for same-name clients. Keep staged changes until Save or Cancel and include
changed group drafts in the shared Quit warning. New members share the
group’s weekly schedule. A new weekly appointment starts with the group's
default session length if the owner's unused prepaid credit covers the
current roster at that length. Otherwise use the nearest eligible prepaid
length, choosing the shorter one on a tie. With no eligible credit, start
with the group default. The duration stays editable. The group’s default
session length also applies to purchase quotes. Booked dates keep their
saved time, duration, and roster.
[Mac verification](status.md#mac-client-groups-and-standing-visits)

The owner approved **Use this weekly schedule** in **Create Group…** on
the solo client's card. The draft shows the weekly times, durations, and
the start date. Create the group and transfer the schedule together. Before
the next practice-local day, proposals remain solo. Starting that day,
unbooked occurrences use the group roster at their original times and
durations. Existing booked visits stay solo with their confirmation and
attendance history. Moved visits and skipped dates keep their occurrence
identity. [Mac verification](status.md#hand-over-a-solo-weekly-schedule)

The owner approved staging one member's removal in **Edit Group…**.
Keep at least one existing member. A saved removal preserves booked
rosters, attendance history, and confirmation. The group retains the weekly
schedule and each person retains their prepaid sessions. Unbooked visits
use the current roster and attendance uses the group owner’s credit.
[Mac verification](status.md#remove-a-group-member)

#### First Mac package purchase slice

Open **Buy Sessions…** from either member's card. Show the shared group and
its plan. Prefill today, the group's default duration, the current member
count, and one session. Let the trainer change the date, quantity, duration,
and people covered by each session for this purchase. Calculate the quote
from the plan's total price for that combination and the quantity discount.
An empty price blocks recording that combination. An explicit zero is valid.

**Settings > Currency** starts at CAD. The pop-up uses the Mac's
localized currency names and symbols offline. Typing highlights the first
name or code with the given prefix. A pause longer than 0.6 seconds
starts a new prefix. **⌘S** saves the Settings draft. Changing currency
keeps the entered price numbers. If a price has more precision than the
chosen currency supports, edit it before saving. New quotes use the saved
currency and its minor units. Recorded amounts and currency stay with each
purchase. Earlier entries without a currency are CAD. Daily payment totals
keep different currencies separate.

The first purchase slice describes legacy group-owned receipts. Current
cards use the [person-owned flow](#person-owned-session-purchases).

**Record Purchase** saved the group, date, plan and quoted terms, and added
whole sessions to the balance for that duration and headcount. Show the same
package balances and purchase history from both cards. Recheck the quote on
save and show any changed price before recording. Verify that cancelling
writes nothing, retry adds the purchase once, and later pricing changes keep
the original purchase amounts. Each **Group Purchase History** row has its
own button to show or hide purchase details. On November 26 the owner approved including
the practice-wide tax rate. The rate starts at zero. **Charge** includes tax,
and the quote and saved purchase show **Included Tax** and **Before Tax**.
[Mac verification](status.md#mac-group-package-purchases)

#### Person-owned session purchases

Open **Buy** on a client card and use their personal pricing or one of their
groups’ pricing plans. The client owns each purchase and sees the receipt
in **History**. A person keeps their unused sessions when membership ends
and can use eligible credit for later visits. The group owner is the default
payer for new group attendance.

Use **Assign Existing Group Sessions…** in Group Packages to choose a
package and assign unused sessions to a client. The old receipt and
past charges stay in the original group history and the recipient sees
the assignment in their Purchase History. Use **Transfer Sessions…**
from a personal package balance to move unused sessions to another
active client. The sender and recipient see the same movement as
**Transfer Out** and **Transfer In**. Both operations preserve duration
and headcount. They move session credit with zero cash collected.

Each move records one immutable ledger entry and its outbox entry in the
same transaction. Recheck the balance before saving. Replayed movements
retain the facts of competing requests and show an unapplied move as
needing review. A move competing for a session already claimed by
settled attendance cannot allocate that credit to its recipient.
[Mac verification](status.md#mac-person-owned-session-purchases)

#### Group ownership and client cards

The client card opens with **Sessions**. **Log** opens the client’s schedules
and attendance log. **History** shows purchases, transfers, and visit
charges on their account, including visits they paid for while absent.
**Buy** uses the client as buyer. **Transfer** moves unused personal credit.
**Available Sessions** lists that client’s usable balances by duration and
headcount. Each **Group** section opens its schedule from the group name and
shows its owner, pricing plan, and members. **Disband** and **Edit** act on
that group. The profile and its edit action follow the groups.

Creating a group makes the client who opened **Create Group** its first owner.
Use **Transfer** beside **Owner** to select another active member. Transfer
before removing or archiving an active owner, or disband the group. A group
created before ownership requires confirmation before its first new group
charge. **Choose Owner** suggests the active founder when available.
An optional custom name is part of the group edit. An empty name uses the
member-based label. Booked visits and attendance history use the saved roster
and label. Owners and package balances belong to their respective group and
client IDs, so memberships may overlap.

At first attendance, the current owner covers the attendees and guests billed
to the group, including a visit the owner missed. **Charge Self** bills the
named attendee’s own account. **No Charge** continues to take precedence.
Use credit at the visit length for the exact billed headcount, then the next
higher eligible headcount and oldest purchase. With no eligible credit, save
**Needs Payment** against the selected payer. The preview gives the payer’s
name. A smaller same-duration package can be chosen explicitly as an overage.
Weekly duration suggestions use the default payer’s available credit.

The attendance record saves the payer even when payment is due. Ownership
changes apply to visits whose payer has yet to be recorded. Corrections,
payment application, and overage settlement use the recorded payer. From
**Review Payment**, **Change Payer** moves an unpaid group charge to an active
member for that visit. **Apply Prepaid Session** is a separate confirmation.
Recheck attendance and payment at save, preserve competing ledger edits for
review, and apply each successful debit once. Legacy group-owned purchases
and their charges remain available for historical review and assignment.
[Mac verification](status.md#mac-client-cards-and-group-owners)

#### Disband a group

Open **Disband Group…** from a member’s card or the group card. The review
lists the repeating schedules to end and booked visits to cancel, including
locked visits. Resolve a flagged visit in Calendar before continuing. Assign
remaining legacy sessions by package from the review. Each assignment saves
when confirmed and appears in the recipient’s Purchase History.

Disbanding cancels group bookings that have yet to start and ends future
group repeats. Earlier visits and visits in progress stay on Calendar.
Each former member keeps their personal schedules, balances, and history.
Shared repeats that began as a personal schedule and were handed over to
the group end with the group. They can be booked again as a new personal
schedule from the former member’s card.

Save the cancellations, schedule cutoffs, and final membership revision
in one transaction, with a fresh review if any of those details or the
unassigned balance changes. **Past Groups** opens the disbanded group’s
purchase history. If a later attendance correction returns a legacy
session to that group, assign the recovered credit there.
[Mac verification](status.md#mac-disband-group)

#### Mac solo package purchases and sales tax

The owner approved using **Buy Sessions…** on solo profiles on November 26.
Use the same form and quote rules as group purchases, with one person as
the initial headcount. For a solo client, start from the first configured
plan and duration and allow a different offered plan or package for the
purchase. Keep earlier purchases, refunds, and debits at their original
terms. Show the earlier balance on the profile and show both kinds of
purchase in **Purchase Log**.

Solo visits draw from packages at the booked duration using the same
eligibility order as group visits. Earlier credit remains usable if no
package covers the visit. With solo package pricing set, an uncovered visit
can be marked **Needs Payment** and a later eligible purchase can be applied
to its attendance. Solo packages are personal credit and stay visible on
the profile if the client joins a group.

The owner also approved **Included in price** in **Settings > Sales Tax**.
Current and earlier settings start checked. Apply the quantity discount,
then either extract the included tax or add tax to the discounted amount.
Snapshot the tax setting and amounts for each newly recorded purchase.
Verify both modes with a discounted quote, recheck a stale quote after a
tax edit, and verify that reopening preserves old and new purchases and
their balances. [Mac verification](status.md#mac-solo-package-purchases-and-sales-tax)

#### First Mac group attendance slice

From a finished group booking, open **Record Attendance…** using the booked
roster with everyone checked. Uncheck anyone who missed the visit. Preview
the debit from the exact booked duration and actual headcount. If the exact
headcount has no sessions left, use the smallest higher headcount with a
session left at that duration. Within that combination, use the oldest
eligible purchase. Show which package will be used before saving.

Record the attendee list and one group debit together when a package
covers the visit. Only attendees get individual history entries.
Corrections and clearing update the history and balance together. With
everyone unchecked, save **No Show** without a debit. On November 26, the
owner approved saving attendance as **Needs Payment** when no eligible
package exists and leaving prepaid balances alone.
The native Mac walkthrough passed the covered visit, **Needs Payment**, and
attendance correction cases. [Mac verification](status.md#mac-group-attendance)

From an unpaid visit, open [Review Payment](#review-payment) to preview
and apply a qualifying session using the recorded attendees.

#### One-off drop-ins and group overage

The owner approved one-off drop-ins and clearing overages from Packages on
November 26. From a finished group booking, **Add Drop-in…** opens attendance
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
**Overage**, and Packages shows the number of visits still open.

**Review Overage…** starts with the available visits selected and applies
eligible credit in chronological order. Preview the return and replacement
for each visit and show the resulting balances. Visits without matching
credit stay open. **Waive Overage** closes selected visits and keeps their
existing charges. The save appends the adjustments and pending sync
operations in one local transaction. Review a fresh preview when attendance
or available credit changes. The Session Log and the group's **Overage
History** show the visit and adjustment dates. Attendance and booking
identity are preserved when settling or waiving.

[Mac verification](status.md#mac-drop-ins-and-overage)

#### Scheduled drop-ins

Open **Planned Attendees…** from a weekly Calendar visit or the weekly
**Visits…** review on a client card. Choose **Add Recurring Attendee**, pick
a client or **Guest**, and set a visit count or inclusive end date. The
selected visit sets the start. For a moved booking, use its original weekly
date and show the moved date in the preview. Review the dates before saving.
The schedule follows the weekly series. Skips and cancelled bookings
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
draft as other changes. After attendance is recorded on a weekly visit,
**Planned Attendees…** opens the recurring plans directly. Ending a plan
still rechecks the schedule and commits with its local outbox entry.
[Mac verification](status.md#mac-scheduled-drop-ins)

#### Planned attendees

Open **Planned Attendees…** from Calendar or the corresponding Sessions
list. Once a one-off solo or group visit ends, use **Record Attendance…**
to enter who came. Repeating visits still offer access to attendee plans.
The date and time appear on their own line below the client or group name.
**Group members**
lists the regular roster with an **Attending** checkbox for each person.
The roster and **Other attendees** each show up to four rows and scroll
independently. The searchable picker stays open under **Other attendees**,
with **Guest** at the top. Selecting someone adds them at the bottom of
the list, scrolls them into view, and readies search for the next add.
For a weekly visit, **Add Recurring Attendee** uses the same picker and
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
[Mac verification](status.md#mac-planned-attendees)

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

Open **Review Payment…** from a finished Calendar visit or from a dated
visit in **Visits…** when a host package, personal session, or overage
still needs attention. Review the booked length, billed headcount for each
balance, the session already used, and any credit available to apply.

**Record Purchase…** opens the usual purchase form with the visit’s length
and the number of people billed to that account. The purchase adds credit
to the recorded payer’s balance. A later group membership change leaves
that account attached to the original visit.
Choose **Apply Prepaid Session** to use credit on the visit after reviewing
the result. Each balance can be settled separately.

For an overage, applying credit returns the smaller session and uses one
session that covers the full billed headcount. **Waive Overage…** keeps the
session already used. Packages continues to offer batch group overage
review. Applying credit preserves booked times, recorded attendance,
and earlier charges on the other balances. Review again if the visit or
available credit changes before saving. Retrying a save debits once.

In the native acceptance case, open the same unpaid visit from Calendar
and Clients. Cancel a purchase and check that both shortfalls remain.
Record credit, apply it to each balance separately, and relaunch to check
attendance and package history.
[Mac walkthrough and store verification](status.md#mac-visit-payment-review)

### First-pass scheduling and manual changes

- Choose **New Appointment…** in Calendar or press **⌘N**. The form starts on
  the calendar date. Search for a client or an existing group, then choose
  **Once** or **Weekly**. Group members can have one-time appointments on
  their own. Choose their group explicitly for a shared weekly appointment.
  A client card opens the same editor with its client or group already chosen
  and **Weekly** selected. Both ways in use a typed 24-hour start time.
  Start with the chosen client’s session length, the group's default for a
  one-time booking, or the eligible package length for a weekly group.
  Preserve a start time or duration entered explicitly when changing the
  person, group, or repeat choice.
- A one-time group appointment checks the current group revision and each
  member’s availability, then saves the group ID and roster with the dated
  booking and pending sync operation. Future roster changes leave that
  booked roster in place. Use **Planned Attendees…** on the visit to add
  guests. [Mac verification](status.md#mac-new-appointment)
- Define how the first pass places flexible visits using weekday preferences,
  availability, durations, standing reservations, and working hours. Try a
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
  reservations, practice hours, and client availability are checked before
  any change is saved. Cross-date moves and duration edits use the single-visit
  rules. [Mac verification](status.md#mac-day-timeline-and-visit-insertion)
- The Mac day timeline has a right-click menu with **Lock Time** or
  **Unlock Time** for a visit. The iPhone tap menu and drag
  resizing remain future slices. [Mac verification](status.md#mac-visit-confirmation-menu)
- Carry forward easy entry and review of trainer blackouts for part of a
  day, a full day, or a range of dates. Show affected visits so the trainer
  can review and move or cancel them.

### Schedule and renewal follow-up

- Show affected visits in one review for client absences and trainer
  blocks. Show who is unavailable, the dates and times, and why each
  visit needs attention. A client absence can open a standing slot for
  another client. A trainer block makes overlapping time unavailable.
  Open the selected visit with the same dated actions used in Calendar
  and Clients. Keep booked visits visible and occupied until the trainer
  moves or cancels them. Save each explicit visit change separately from
  the exception so withdrawing it clears the review flags and preserves
  the trainer’s changes. Mac exception entry and review are future work.
- Give the trainer a way to find visits that need a new time and clients
  below a configurable practice-wide renewal threshold. In an example with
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
  existing signed product sync checks for selected companion workflows.
- Make web links usable from either device and make direct desktop file
  opening available when the Mac can access the file. Use the planned
  relink action when a desktop file is unavailable.
- Consider optional daily figures for visit value and hours of appointments.
  For example, 4 hours 30 minutes counts appointment time and excludes gaps.
  Keep money hidden until the trainer chooses to reveal it. Decide which
  figures are available in each view and how the trainer chooses to see them.
