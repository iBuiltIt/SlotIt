# SlotIt

**Product brief**  
**Working name** SlotIt  
**Provisional tagline** Who's coming, and when?

## Current project status

See [project status](docs/status.md) for the next slice, open choices, and
verification evidence. Follow the [working agreement](AGENTS.md) before
implementing a change.

## 1. What is SlotIt?

SlotIt is a **free, open-source, Apple-only, offline-capable scheduling application with a full macOS desktop app and a focused iOS companion** for independent professionals who see clients by appointment, particularly those with **regular, recurring appointments** and **prepaid session packages**.

The initial user is a personal trainer working with roughly 30 clients. Most clients have standing weekly appointments; some attend once a week, others twice or three times, and appointment durations vary. Some clients are flexible and can move into temporarily vacant slots. The trainer may also have his own scheduling exceptions, such as classes, tests, holidays, or other commitments.

SlotIt should make this small, relationship-driven business easier to run **without imposing the overhead of an enterprise practice-management system**.

It is not intended to be a subscription product, a cloud platform, a marketplace, or a generalized business-management suite. **No SlotIt-operated accounts, no SlotIt-hosted subscription service, and no recurring charges.** An Apple/iCloud account may be required for cross-device synchronization; define useful behavior without an iCloud connection.

The Mac is the complete workspace. The owner confirmed that it meets their daily-use needs and approved development of the iPhone companion. The companion will use iCloud synchronization with the Mac. Source code will be published under the [Unlicense](LICENSE). The first Mac binary will be signed and notarized for direct distribution.

### Product philosophy

- Answer concrete questions before adding features.
- Prefer a small, understandable application over a large, complicated platform.
- Support real-world flexibility without destabilizing standing appointments.
- Make everyday operations fast, with few clicks and little duplicate data entry.
- Keep data under the owner's control and make backup and portability straightforward.
- Distinguish **what usually happens**, **what is scheduled**, and **what actually happened**.
- Preserve meaningful history: changes should not silently rewrite the past.
- Build first for the personal trainer, but use neutral domain language and an extensible model so other professionals can benefit.

---

## 2. The questions SlotIt must answer

### For the professional

- Who is coming today? Tomorrow? This week?
- At what time, and for how long?
- Which appointments are confirmed, tentative, cancelled, or completed?
- Who normally occupies a time slot?
- Who is away, and for how long?
- What slots have temporarily become available?
- Which flexible clients could move into those openings?
- What happens to the schedule when I am unavailable?
- Which clients have run out of prepaid sessions or are about to run out?
- Has a client been informed about a changed appointment?
- When did a client last come, and how many sessions have they attended?
- What has the client paid, and how many prepaid sessions remain?
- Where is the client's related document or link?

### For the client (answered by the professional using SlotIt)

- How many sessions have I had?
- How many sessions have I paid for, and how many remain?
- How long have I been coming?
- How much have I spent on sessions?
- Did I attend on a specific date, e.g., September 18?
- Which dates and times did I attend during a given period?

The client does **not** need a SlotIt account or a portal in the initial product.

---

## 3. Primary workflow and real-world example

Most clients have recurring, approximately fixed appointments. The trainer knows the regular pattern and does not want SlotIt to reconstruct or shuffle the whole calendar every morning.

Example:

- Stefan usually trains Monday, Wednesday, and Friday, for 90 minutes each.
- Wednesday's usual time is 3:00 p.m., but noon is preferable when available.
- Another client normally has Wednesday at noon, but travels overseas for a month several times a year.
- During that client's absence, Stefan can move to noon, allowing the trainer to finish earlier.
- When the client returns, Stefan ordinarily returns to 3:00 p.m.
- The trainer's own commitments may also require occasional changes.
- In practice, the trainer and client confirm the next appointment regularly (for the motivating case, Sunday/Tuesday/Thursday). A confirmation is not the same as attendance.

**Essential insight:** SlotIt does **not** primarily need a global optimizer that repeatedly rebuilds the schedule. It needs a **stable recurring calendar plus exceptional changes and intelligent suggestions** that fill gaps while minimizing disruption.

---

## 4. Core scheduling model

Model three distinct layers:

1. **Recurring pattern** — a client's usual day, start time or preference, and duration. This is the baseline or standing reservation and rarely changes.
2. **Exceptions and changes** — client absences, professional absences, holidays, one-off cancellations, substitutions, shifts, and temporary arrangements spanning several dates.
3. **Dated appointments and history** — the actual appointment for a particular date, its confirmation, changes, outcome, and eventual attendance record.

### Critical domain distinctions

These must not be conflated:

- **Preference:** "Stefan prefers Wednesday at noon, but can usually do 3 p.m."
- **Recurring appointment/standing slot:** "Stefan ordinarily has Wednesday at 3 p.m."
- **Dated appointment:** "Stefan is scheduled for Wednesday, November 18 at noon."
- **Confirmation:** "Stefan and the trainer agreed on that appointment."
- **Attendance:** "Stefan actually attended that appointment."
- **Payment/session transaction:** "One prepaid session was consumed for the visit."

Changing a preference must never silently rewrite a confirmed appointment. Moving an appointment must not fabricate attendance. Recording attendance must not depend on whether that appointment originated from the recurring scheduler.

### Scheduling principles

- **Default to stability:** Preserve standing appointments and do not displace inflexible clients without explicit human action.
- **Fixed, preferred, and flexible:** Distinguish clients who can only attend at a specific time, clients with preferred times/ranges, and clients available across broader periods.
- **Set default calendar hours:** Practice Hours default to 8:00 a.m. to 10:00 p.m. every day. The owner can change them in Settings and book visits at other times.
- **Respect absences and blocked time:** Both clients and professionals can be away for a date range, a date, or a portion of a day.
- **Respect duration:** A 90-minute appointment requires 90 available minutes, not just a vacant start time.
- **Avoid overlaps:** The first release may assume a single professional and one appointment at a time; future resource/staff scheduling is outside the initial scope.
- **Suggest, don't surprise:** Identify vacancies and eligible flexible clients, including potential moves that reduce gaps or let the professional finish earlier. The user decides whether to accept changes.
- **Temporary changes expire:** A shift made because someone is away for four weeks should ordinarily end when that absence ends; the original recurring pattern remains intact.
- **Determinism:** For identical inputs and rules, suggestions should be repeatable and explainable.
- **Conflicts are visible:** Show unplaced or conflicting appointments rather than silently dropping clients.

### Proposed versus committed schedules

The application may produce **proposals** for dates without creating permanent appointments immediately. But any arrangement that has been communicated, confirmed, manually adjusted, or otherwise committed must have durable, identifiable records. A schedule cannot change under people's feet merely because preferences or availability changed after it was shown.

Settle a clear commitment policy before building the standing-schedule workflow. Viewing a date alone does not book or confirm an appointment.

### Illustrative rescheduling case

1. Client A marks four Wednesdays as absent, vacating the noon standing slot.
2. SlotIt identifies Stefan as eligible for noon on those Wednesdays.
3. SlotIt suggests moving Stefan's four dated Wednesday appointments from 3 p.m. to noon.
4. Trainer accepts all, some, or none of those suggestions.
5. The original recurring Wednesday 3 p.m. appointment remains the baseline.
6. The accepted changes are stored and can be notified to Stefan.
7. At the end of the absence, subsequent Wednesdays revert to the normal recurring pattern unless deliberately changed.

---

## 5. Client profiles

A client profile holds:

- First and last names, with an editable nickname that defaults to the first name for greetings. Address line 1, address line 2, city, postal code or ZIP, email, phone, and multiline notes.
- Start date and archive history. The Mac Clients view has searchable Active and Archived lists. Archiving stops new standing proposals and keeps dated bookings, attendance, and payment history. Restoring makes the client active again.
- One or more recurring appointment rules, with the ability to add/remove a row (`[+]`).
- **Purchases** opens the person’s account history. Each person owns their purchases and prepaid balance. Transfers appear in both people’s account histories.
- **History** opens one searchable [Session Log](docs/Phase-B-design.md#personal-session-log) for the person. It includes attended visits, upcoming appointments, visits that need attention, and skipped or cancelled visits. The charge column shows whether that person’s balance was charged.
- A client can join several groups. Each group has an optional name and an owner who is the default payer for group-billed attendance. The group name opens the member list. Ownership changes apply to visits whose payer has yet to be saved. **Review Payment** can move an existing unpaid charge to another member. [Group ownership and client cards](docs/Phase-B-design.md#group-ownership-and-client-cards)
- Files and external URL references (zero to many), with optional descriptive labels.
- Possibly client-level reminder/notification preferences in a later version.

### Recurring appointment rules: example

| Client | Day | Duration | Preferred time | Flexibility | Usual standing time |
| --- | --- | --- | --- | --- | --- |
| Stefan | Monday | 90 min | Around noon | Preferred | To be set |
| Stefan | Wednesday | 90 min | Noon | Preferred | 3:00 p.m. |
| Stefan | Friday | 90 min | Afternoon | Flexible | To be set |
| Cindy | Monday | 90 min | 12:00 p.m. | Fixed | 12:00 p.m. |
| Cindy | Friday | 60 min | Afternoon | Preferred | To be set |

The example is illustrative, not a complete statement of real clients' standing times.

Explore controls for exact times, time ranges, and broad periods (morning/afternoon/evening). Avoid confusing **preferred time** with **standing appointment**. Flexibility could initially be represented as `Fixed / Preferred / Any time`, provided the model can encode hard availability constraints as needed.

---

## 6. Calendar and appointment UI

### Navigation

- Day, Week, Month, and Year views. **Day** is the default.
- Select a date with an inline calendar/date picker.
- The month header opens a month picker (January–December).
- The year header opens a scrollable/grid year picker.
- The previous and next controls move one period in the active view.

### Day view

- Use Practice Hours for the default Day range. Keep visits outside that range visible.
- Appointments display client names, start times, durations, and useful status indicators.
- Clear visual distinction between provisional, confirmed, completed, cancelled, and conflict/unplaced states (exact statuses to be designed).
- Allow editing the appointment: drag to another available slot, change duration, cancel, or otherwise adjust. Provide keyboard-accessible alternatives to drag-and-drop.
- Booked appointment cards show **Files** and **URLs** when the client has those references. Each button opens a single item directly or offers a named picker for multiple items of its type.
- Standard OS file associations should open external file paths; URLs should open in the default browser.
- Show warnings or simple indicators for clients with low/zero prepaid-session balances.

### Week view

- Narrow day columns with visible names or abbreviated entries.
- Show all seven days, including days with no default Practice Hours.
- Share the same underlying appointments, statuses, and editing rules as the day view.

### Month view

- Compact weekly/monthly overview, emphasizing booking density/occupied days through visual intensity or other accessible indicators.
- Navigate to a selected day or week; it need not display every client name.

### Working time and exceptions

- Configurable normal working days and start/end times.
- One-off and repeating blocks, such as holidays, professional unavailability, and client absences.
- A client absence spanning a date range must be easy to enter and easy to undo.

---

## 7. Appointment status, confirmation, and attendance

For a workplace that does not charge clients, turn off **Track payments**.
The same calendar, groups, attendance, and session history work without
setting up prices or prepaid sessions.

**Do not equate "the appointment time has passed" with "the client attended."** Missed appointments happen.

Consider a simple, explicit lifecycle with at least:

- Proposed / scheduled / confirmed (exact distinctions to refine).
- Completed / attended.
- Cancelled in time.
- Late cancellation.
- No-show.
- Cancelled by professional.

A status transition and its timing should be recorded where relevant. Appointment confirmation is independent from eventual attendance. A trainer might confirm appointments through conversation, email, or another method and record the confirmation in SlotIt.

### Fast end-of-day reconciliation

For convenience, the application may offer a bulk action like "Mark yesterday's appointments completed," with clear exception editing. Defaulting to completion can be a *suggestion to confirm*, not an irreversible automatic debit after the clock passes an appointment's end.

Attendance history should support querying specific dates, ranges, counts, durations, and the actual time if different from scheduled time.

### Session charging rules

- Completed appointments generally debit the recorded payer’s purchased balance. The group owner is the default payer for group-billed attendees, and a self-paying attendee uses their own balance.
- On-time cancellation generally does not.
- Late cancellation and no-show charging must be configurable or explicitly decided before implementation.
- Undoing/correcting an attendance decision must preserve accounting consistency and a traceable correction.
- Clarify how packages of 60-minute sessions relate to a 90-minute appointment; models worth considering include **session units** versus **prepaid time/credits**. Do not silently choose a charging model that will misstate balances.

---

## 8. Prepaid sessions, purchases, invoices and receipts

Use a **transaction ledger**, not an editable bare balance. The balance should be calculated from purchases, debits, refunds, corrections, and any permitted adjustments.

Each purchase should retain its own details:

- Client, purchase date, number of sessions or purchased units, amount paid, rate/discount, currency, and optional description.
- A configurable default asking price/rate in dataset settings, which can be overridden for individual transactions.
- Remaining units derived from the transaction history.

A client profile should show the number purchased, consumed, and remaining, along with historical purchases and attended sessions.

The owner should eventually be able to produce an invoice or receipt from a profile, using customizable templates and optionally opening the result in the default mail application. Decide invoice numbering, tax handling, and relevant financial/legal requirements according to supported jurisdictions before committing to a formal invoice format. SlotIt is **not** a full accounting system.

---

## 9. Notifications and reminders

A professional can select an appointment, a date, or a set of changed appointments and choose **Inform**.

The application then:

1. Determines which clients are affected by relevant scheduling changes.
2. Shows a **reviewable recipient list**; the owner can remove recipients.
3. Generates a message for each recipient using an editable template.
4. Includes the specific old/new appointment details where appropriate.
5. Initiates sending only through an explicitly chosen mechanism and with clear user intent.
6. Records what was prepared, sent (when verifiable), and when. Merely opening a mail draft must not be logged as definitely sent.

Illustrative template:

```text
Dear <client.name>,

There has been a change to your appointment.
Could you please come at <appointment.new_time>
on <appointment.date> instead?

Please let me know if that does not work for you.

Regards,
<owner.name>
```

Distinguish a **notification** ("Your appointment is at noon") from a **request for confirmation** ("Would noon work?").

Additional reminders may identify clients running low on prepaid sessions. Reminders should be opt-in/configurable and never send automatically without an explicit design decision. To avoid an unnecessary online dependency, a first integration may compose messages in the existing system mail application; direct delivery (SMTP/OAuth, failures, retries, etc.) can come later.

The intended initial application should not require clients to log into SlotIt or provide a communication channel other than their existing email/phone.

---

## 10. Files and URLs

A client profile may contain multiple:

- External file paths, such as a `.docx` training plan.
- Web URLs, such as a Google Docs document.

Provide `Files [+]` and `URLs [+]` controls in the profile. Show the editable **Name** alongside the file or URL. Use the filename or URL as the default name. Store **references, not file contents** by default, so SlotIt remains a scheduler rather than a document-management service.

In the calendar, show a discreet file/link action when references are present:

- One reference: open directly.
- More than one: present a small picker.
- Launch file paths using OS-registered application associations; open URLs in the default browser.

Warn gracefully when a file is missing or a link is invalid. Discuss the tradeoffs of absolute vs relative file paths, and what happens when the dataset moves between computers.

**Privacy note:** Depending on profession, these references may lead to sensitive records. Do not copy, index, email, or expose file contents without an explicit feature and security review.

---

## 11. Reports

Reports should answer the questions in Section 2 without exposing or ingesting the contents of linked files/URLs.

A report builder would eventually let the owner choose:

- A report template.
- One, multiple, or all clients.
- A date range.
- Detail or summary grouping (per appointment, per day, per week, etc.).

Potential fields:

- Client name and contact details.
- Client start date and time as a client.
- Purchases, money spent, session counts, balances.
- Individual attended appointment date/time/duration.
- Number of attended sessions in a period.
- Preferred times/recurring slots if requested.
- Optional file/link names or targets (not document contents).

Support reusable templates with token substitution, for example:

```text
<owner.name>                           <owner.logo.2>
<owner.address>

Client: <client.full_name>
Since: <client.start_date>
Attended: <client.sessions.attended>
Remaining: <client.sessions.remaining>

<session.date>  <session.start_time>  <session.duration>
```

Repeated values such as session history require an explicit template iteration mechanism. A safe, constrained template format is preferable to a general scripting language. Report layout, rendering, exporting, and whether rich formatting/PDF generation are needed belong in the development plan.

Summary modes must have understandable semantics. For example, a weekly report can either aggregate three appointments into one weekly total or list the three appointments grouped under the week; the chosen report mode should make that clear.

A small set of built-in reports is sufficient for the first useful version; a generalized report designer may follow later.

---

## 12. Settings, branding, and templates

Distinguish **application preferences** (per installation) from **account settings** (travel with the SlotIt data).

### Application preferences

- UI preferences, such as view and other machine-specific settings.

### Account settings

- Business or owner name, address, email, telephone, and related contact information.
- Default Practice Hours for each weekday (8 a.m.–10 p.m.).
- Default session price(s), relevant currency, and eventually charge/cancellation policies.
- Business logos/assets: potentially numbered or named logos, enabling different logos in reports and emails.
- Templates for email, notifications, invoices, receipts, and reports.
- Locale, date/time format, and time zone (important for dated schedules and communication).

Suggested template fields use explicit names such as:

```text
<owner.name>
<owner.address>
<owner.logo.1>
<client.name>
<client.start_date>
<client.sessions.remaining>
<client.amount_spent>
<appointment.date>
<appointment.start_time>
<appointment.duration>
```

The exact token syntax is not mandatory yet. Define and document the supported fields, escaping, missing-value behavior, and repeat/conditional constructs before implementing templates.

---

## 13. SlotIt data, backup, and privacy

Release 1 keeps the owner’s SlotIt data in the Mac’s local SQLite store in Application
Support. The Mac can export a verified, versioned snapshot for backup or
restore. Linked documents remain separate from the snapshot. With iCloud
sync, each device will keep a local copy of the data tied to the
owner’s Apple Account and exchange business operations through CloudKit.

Core scheduling, clients, attendance, and ledger workflows work offline.
Opening web links and sending email depend on external services. Protect
client information with device protection and account isolation. SlotIt has
no app passphrase. Use fictitious clients in development and keep
operational logs clear of private details. The approved storage, protection,
and recovery details are in [ADR-001](docs/ADR-001-shared-engine-persistence-and-sync.md).

---

## 14. Schedule change history

Keep a useful audit history for changes to committed appointments:

- Original and new date/time/duration.
- Which client and appointment were affected.
- Change date/time and optional reason.
- Whether the change arose from a suggested schedule adjustment or was entered manually.
- Notification state and, if known, notification date.

Example:

```text
Wednesday, November 18
Stefan: 15:00 -> 12:00
Reason: Noon client away (Nov 9 - Dec 4)
Changed: November 6
Notification: Not yet sent
```

Preserve enough information for useful troubleshooting and reporting without building an unnecessarily elaborate enterprise audit system.

---

## 15. Broader applicability and boundaries

The first use case is a personal trainer, but the core product could serve independent professionals such as:

- Tutors and music teachers.
- Coaches and consultants.
- Physiotherapists and massage therapists.
- Other professionals with recurring client visits.

Some professions, including hairdressers and psychologists, have different booking models or heightened data/privacy requirements. Do not distort the initial design to serve every possible market. Avoid hardcoded fitness-only concepts (e.g., "workout" instead of "appointment"), but prioritize the initial recurring-appointment scenario.

### Explicitly out of scope initially

- Payroll, inventory, tax accounting, and full business bookkeeping.
- Multiple employees, rooms, equipment, or shared-resource optimization.
- Customer self-service booking portals and customer accounts.
- Payment gateways/credit-card processing.
- SlotIt-operated hosted accounts, SaaS billing, or subscriptions. CloudKit/iCloud synchronization between macOS and iOS is in scope and architecturally foundational.
- Complex CRM/marketing automation.
- Storage, editing, and interpretation of clinical records or linked documents.
- A complete email client.

These are potential future directions **only if real needs justify them**.

---

## 16. First usable release (proposed MVP)

Aim for a dependable Mac application for one trainer. Build toward it in small slices the owner can try.

**Core MVP capabilities:**

1. Set up a local copy of SlotIt with reliable backup and restore.
2. Create/edit/deactivate client profiles and contact data.
3. Set recurring standing appointments, preferred times, flexibility, and durations.
4. Define professional working hours, client absences, and professional unavailability.
5. Display Day, Week, and Month views, seeded from recurring rules and exceptions.
6. Suggest safe temporary use of newly available slots, especially by flexible clients.
7. Commit and manually edit dated appointments without unpredictable reshuffling.
8. Record confirmed/cancelled/attended outcomes with easy daily reconciliation.
9. Track purchased, consumed, and remaining sessions using a proper ledger.
10. Open external client file/URL references.
11. Provide straightforward client session-history and balance reports.
12. Protect client data with the approved device controls and verify local recovery. Verify account isolation and recovery before enabling iCloud sync with real client data.

**Companion work.** The [iPhone development plan](docs/ios-development-plan.md) covers the day calendar, offline dated edits, and signed Mac–iPhone synchronization and conflict checks.

**Likely post-MVP:** richer month view; customizable report builder; polished invoice/receipt generation; email notifications and confirmation requests; configurable low-balance reminders; more sophisticated pricing/credits; broader profession-specific variants.

These are proposed daily-use capabilities. The owner can adjust what needs to ship after trying working slices. The [roadmap workflows](docs/Phase-B-design.md#9-roadmap-workflows) give more detail on session pricing and purchase quotes, first-pass scheduling, follow-up, and calendar views. Screen design and the first Mac daily-use scope are open.

---

## 17. Important unresolved decisions

Discuss the relevant choices with the owner as each workflow comes up. See the [open choices and suggested defaults](docs/Phase-B-design.md#7-owner-decisions).

1. **Charging unit:** Does one appointment always consume one session, regardless of duration? Or are purchases duration-specific, minute-based, or credit-based?
2. **Confirmation:** How exactly do scheduled, confirmed, and attended states interact? Can confirmation be optional for individual clients or across the account?
3. **Schedule commitment:** When should generated appointments be stored? How far ahead should a user confirm in one action?
4. **Time semantics:** How do morning/afternoon/evening map to actual configurable hours, and can preferred time differ from hard availability?
5. **Standing-slot priorities:** May a flexible client occupy a vacancy without altering their underlying recurring rule, and how are later conflicts resolved?
6. **Cancellation policy:** When do late cancellations/no-shows consume prepaid units?
7. **Payments:** Are partial payments, packages, refunds, credits, taxes, and multiple currencies needed early?
8. **Notifications:** What is the first supported send mechanism, and what counts as confirmed delivery?
9. **Report templates:** How much formatting/control is actually necessary for useful first reports?
10. **File paths:** What should happen to externally linked files when the dataset moves between machines?
11. **Distribution:** Choose the iPhone distribution channel.
12. **Locale:** Time zones, first day of week, 12/24-hour clock, localization, and daylight saving transitions.

---

## 18. Acceptance scenarios for planning and testing

Use these cases to check the relevant slices:

1. **Recurring stability:** A month of normal Mondays/Wednesdays/Fridays retains the same appointments and time slots when viewed repeatedly.
2. **Temporary vacation:** A client's four-week absence vacates only the affected appointments; original standing reservations resume afterward.
3. **Flexible substitution:** A flexible client can be suggested for an available earlier slot without moving unrelated fixed clients.
4. **Decline suggestion:** Refusing a suggested move leaves the existing schedule unchanged.
5. **Confirmed appointment preservation:** Changing a client's preferred time does not silently alter an existing confirmed appointment.
6. **Professional blocked time:** An absence/blocked period creates an explicit conflict or rescheduling need and never creates overlapping appointments.
7. **Attendance integrity:** An appointment in the past is not automatically counted as attended simply because time passed.
8. **Ledger accuracy:** Purchases, consumption, cancellation policy, and corrections produce the correct remaining balance without double deductions.
9. **Date lookup:** A report can answer whether a client attended on a specific historical date.
10. **Notification review:** Only selected recipients are included; opening a draft does not falsely mark a message sent.
11. **External links:** One attached reference opens directly; multiple references provide a selection list; missing references fail gracefully.
12. **Portability:** Export, import, and recovery use a documented, versioned format.
13. **Offline use:** The primary calendar, attendance, client profiles, and ledger work without internet access.
14. **Recovery:** Backups can actually be restored and give a consistent schedule and account balance.
15. **DST/time zones:** Dated appointments retain their intended local wall-clock time across daylight-saving changes.

---

## 19. How we build

Discuss one usable change at a time, get an explicit **Go**, then build,
verify, and try it. Keep [status](docs/status.md) current and record durable
decisions in the relevant contracts. Keep Help work in the backlog as
user-facing behavior changes. [Working agreement](AGENTS.md)

---

## 20. Guiding principle

> **SlotIt answers: Who's coming, when, what changed, what actually happened, and what has been paid for?**
>
> It should make a friendly, mostly recurring appointment schedule easier to run, not turn it into bureaucracy.

---

## 21. Platform, architecture, and synchronization

- **Mac** is the full workspace for the calendar, clients, payments, reports,
  linked documents, and recovery. **iPhone** is the native companion for
  working with dated appointments, essential client details, confirmation,
  and attendance. Purchases, refunds, and reports stay on the Mac.
- Both apps use the shared Swift domain. The iPhone can keep working from its
  own local store while offline or while the Mac is off. Apple's iCloud
  account connects the devices without a SlotIt account.
- Use device-local GRDB stores and record-level CloudKit sync through
  `CKSyncEngine`. Keep the live SQLite files out of iCloud Drive. Distinguish
  a local save from confirmed delivery and surface conflicts without losing either edit.
- On iPhone, make any day easy to find and give every move a date and time
  picker. Show desktop-only references as available on the Mac. Open
  appropriate web links in the system browser.
- [ADR-001](docs/ADR-001-shared-engine-persistence-and-sync.md) records the
  approved architecture and restore design. [Status](docs/status.md) records
  the sync evidence and which checks still need to run.

### Additional acceptance cases

16. **iPhone changes schedule:** Move a dated appointment on iPhone and see a correct eventual result on macOS; standing recurrence remains untouched.
17. **Both devices offline:** Make incompatible edits offline on Mac and phone; reconciliation never silently drops an appointment, creates double occupancy, or debits twice.
18. **iCloud unavailable:** The app explicitly reports sync limitations, retains local edits safely and eventually reconciles when connectivity is restored.
19. **Sync is not backup:** Recover from a verified backup using a documented procedure without accidental duplicate records or unexpected re-merging of discarded cloud state.
20. **Desktop-only file:** A local external file path linked on Mac does not appear as a falsely usable local iPhone document.
21. **Engine independence:** Business rules have automated tests runnable without presenting either UI.
