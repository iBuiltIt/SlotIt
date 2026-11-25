# Backend development plan

Build the SlotIt practice backend first. Use the shared Swift domain and the
GRDB store to exercise the trainer's work with fake clients, from finding a
vacancy through reconciling the day's visits. The resulting backend and test
evidence will inform the Mac interface design.

The Mac is the full practice workspace. The future iPhone companion will use
the same rules and its own local store, syncing practice operations through
iCloud. Keep stable identifiers and atomic local edits with their pending sync
intent as the product store grows. Companion development and signed two-device
verification follow the Mac work. [Architecture decision](ADR-001-shared-engine-persistence-and-sync.md)

Agree on the scope of a backend batch and get one explicit **Go** for it. Run
its implementation steps, fixes, and checks together. Use the product Swift
packages with fixed clocks, fake clients, and temporary SQLite databases.
Update the checklist and report after the batch passes its checks, or sooner
if work needs a product decision, the agreed scope changes materially, or
progress depends on the owner.
[Working agreement](../AGENTS.md#discuss-get-go-build-iterate)

## Progress checklist

- [x] **Vacancy workflow.** Preview four moves, accept two, and verify the
  bookings after reopening SQLite. [Evidence](status.md#temporary-vacancy-backend)
- [x] **Stored scheduling inputs.** Weekly availability, whole-day and
  partial-day client absences, and partial-day trainer blocks.
  [Evidence](status.md#saved-client-absences-and-weekly-availability)
- [x] **Client records and practice hours.** Contacts, notes, active dates,
  labelled references, and saved weekly hours with the 08:00–22:00 default.
  Verified schedule reads, booking checks, migration, and history preservation.
  [Evidence](status.md#client-records-and-practice-hours)
- [ ] **Next batch: booking lifecycle and schedule conflicts.** Complete explicit
  commitment, confirmation, and cancellation. Replay competing edits and
  verify holds and resolution. Settle the commitment and confirmation rules
  that affect this batch together.
- [ ] **Attendance, prepaid sessions, and daily value.** Settle what a
  prepaid unit buys, when missed visits charge, and how discounts affect
  daily value. Build and test the agreed workflow as a batch.
- [ ] **Representative practice verification.** Run the scenarios with
  roughly 30 fake clients. Measure reads and suggestions, exercise recovery,
  and fix findings within the agreed backend scope.
- [ ] **Mac design handoff.** Use the verified workflows and measurements to
  design the Mac interface with the owner.

## 1. Find and fill a temporary vacancy

**First slice.** A client with a noon Wednesday standing slot
is away for four weeks. A second client usually comes at 3 p.m. and prefers
noon when available. Give the engine that absence and the second client's
availability. Have it propose the four eligible noon moves. Accept two dates.
After reopening the database, those two visits are booked at noon, the other
two still project at 3 p.m., and the normal standing schedule resumes when
the absence ends.

Test that a repeated preview returns the same suggestions and writes zero
operations. Check that each suggested time fits the entire visit and respects
existing bookings. Before saving, recheck availability and refuse a suggestion
if a later booking has taken the slot. Check that the accepted moves preserve
their original occurrence IDs. Deliver the before-and-after schedule and the
test results.
[Scheduling rules and acceptance cases](Phase-B-design.md#2-scheduling-and-commitment)

The first slice supplied the absence and the moving client's local-time
windows as inputs to the backend. SQLite stores the accepted dated bookings
and their pending appointment operations. Slice 2 adds stored inputs.
[Scenario evidence](status.md#temporary-vacancy-backend)

## 2. Complete client records and scheduling

This part stores whole-day and partial-day client absences and one weekly
hard availability window per client and weekday, with an optional preferred
window. The vacancy backend uses these records for preview and revalidation.
Absences suppress intersecting unbooked visits and flag upcoming dated
bookings for review. Withdraw an absence to restore eligible projections.
[Whole-day verification](status.md#saved-client-absences-and-weekly-availability) ·
[Partial-day verification](status.md#partial-day-client-absences)

The backend also stores dated partial-day trainer blocks. A block prevents
overlapping booking saves and vacancy moves, identifies unbooked visits that
need a new time, and flags overlapping bookings for review.
[Trainer block verification](status.md#partial-day-trainer-blocks)

Client profiles store names, contacts, notes, active dates, and labelled file
and web references. Standing slots, availability, preferences, and dated
appointments link to the stable client ID. Deactivation preserves booked
history.

Practice hours filter standing proposals and vacancy destinations and are
enforced when saving bookings. The scheduling backend provides review lists
for visits affected by changed hours or active dates.
[Client and hours verification](status.md#client-records-and-practice-hours)

Generate the schedule for the requested dates and rank eligible moves
consistently, with a reason for each suggestion. Keep preferences, standing
slots, exceptions, dated bookings, and confirmation as separate facts. Keep committed visits visible
when rules or exceptions change, and surface visits that need review. Agree
on any commitment and confirmation choices for the slice before implementing
them.

Simulate two incompatible edits with operation fixtures. Replay both arrival orders,
preserve both intents, and verify that occupied or held times cannot be
double-booked once the conflict is visible. Verify that a resolution clears
the correct holds and leaves an auditable result.
[Automated acceptance cases](Phase-B-design.md#automated-domain-and-local-store-cases)

## 3. Record attendance and calculate charges and daily value

Record attended visits, cancellations, and no-shows as explicit outcomes.
Keep the outcome and any resulting charge together in a local transaction.
Derive purchased, used, and remaining sessions from an auditable ledger.
Record corrections as linked entries and retain historical rates and charges.
Verify that advancing the clock by itself adds no attendance or charge.

Support a practice rate and client-specific rates. For a guest, support a
practice-wide default with client and visit overrides for price and extra
usage. The extra usage can be zero, a quarter, a half, or one session, applied
to the attending client's account. Before this slice, agree on what a
purchased session covers, when a missed visit is charged, and how discounted
prepaid packages contribute to daily value.

Provide a daily estimate that updates as outcomes come in. For example, a
day with visits valued at $80 and $100 drops from $180 to $100 when the
$80 visit is recorded as an uncharged no-show. Keep recorded visit value and
payments collected separately available. At the Mac design handoff, carry
forward the requirement to keep money figures hidden until the trainer
deliberately reveals them.

Check fractional usage, override precedence, different client rates, balance
and daily-value changes, and correction of attendance and charges. Verify
that retries and duplicate deliveries apply each charge once. Verify that
resolving a schedule conflict leaves the ledger intact and vice versa.
[Attendance and ledger contract](Phase-B-design.md#3-attendance-and-prepaid-sessions)

## 4. Verify the backend with a representative practice

Run the main schedule, booking, attendance, balance, and daily-value scenarios
on a fake practice of roughly 30 clients with representative history.
Measure day and week reads and vacancy suggestion runs. Report the data size,
environment, and timings. Exercise interrupted saves, reopening the store,
retrying edits, and replaying competing edits. Verify that a failed save
rolls back both the change and its pending sync intent. Check that migrating
an existing calendar preserves its clients and bookings.

Bring the scenario outputs, test results, and timings to the owner. Fix
failed checks and address slow paths that would impede daily use. Rerun the
affected checks before recording the Mac design handoff in
[project status](status.md#next-slice).

## Mac UI design handoff

When the backend reaches this handoff and the owner asks “what's next?”,
give the following response exactly as written.

> You need to specify what the ui looks like

Use the verified scenarios to discuss what data the trainer needs to see,
what decisions and actions the interface must support, and what stays hidden
while sharing the calendar. Design the Mac UI together from those needs.
Agree on the first UI slice and get **Go** before building it.
