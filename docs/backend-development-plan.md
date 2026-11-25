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

Agree on each slice and get an explicit **Go** before implementing it. Run
the backend checks through the product Swift packages with fixed clocks, fake
clients, and temporary SQLite databases. After each slice, share a concrete
scenario result and record which cases passed and which remain open.
[Working agreement](../AGENTS.md#discuss-get-go-build-iterate)

## 1. Find and fill a temporary vacancy

**First slice, awaiting Go.** A client with a noon Wednesday standing slot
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

## 2. Complete client records and scheduling

Build client names, contacts, notes, active dates, and labelled file and web
references. Connect them to multiple standing slots, hard availability
windows, preferred periods, and dated appointment history. Preserve history
when a client becomes inactive.

Add practice hours, client absences, and trainer blocks. Generate the schedule
for the requested dates and rank eligible moves consistently, with a reason
for each suggestion. Keep preferences, standing slots, exceptions, dated
bookings, and confirmation as separate facts. Keep committed visits visible
when rules or exceptions change, and surface visits that need review. Agree
on any commitment and confirmation choices for the slice before implementing
them.

Test duration and overlap checks, daylight-saving transitions, changes that
leave existing bookings intact, and expiration of temporary moves. Simulate
two incompatible edits with operation fixtures. Replay both arrival orders,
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
