# Product and workflow contracts

SlotIt is a free scheduler for one independent professional with standing
visits and optional prepaid sessions. The code uses the [Unlicense](../LICENSE).
It runs locally on Mac and iPhone, with optional sync through the owner's
Apple Account. The Mac is the complete workspace. The iPhone uses native
touch workflows and shares the
Mac's results and safeguards for Calendar, clients, groups, attendance,
purchases, pricing, Overview, and recovery. Use the current app and bundled
[Mac](../manual/mac/index.md) and [iPhone](../manual/ios/index.md) Help for
screen details. Check [status](status.md) before taking on product work.

The owner runs the workspace and talks to clients directly. Keep the
standing schedule stable and make exceptions explicit. Client accounts,
self-service booking, hosted SlotIt accounts, payment processing, multi-staff
scheduling, and document storage are outside the approved scope. Email
templates are deferred. A report builder, formal invoices, reminders, and
new editors for store-only features such as client availability, absences,
vacancy suggestions, classified cancellations, refunds, actual attendance
time, and bulk attendance require separate scope decisions. Maintain existing
data, backend paths, and native conflict reviews for those records.

## Calendar and bookings

- **Filter by client** in Day, Week, Month, and Overview matches scheduled
  clients, named drop-ins on the plan for that date, and clients added when
  recording attendance. Who pays makes no difference. Selecting several
  people on the same visit counts it once. An unnamed guest has no client
  to select. Blackouts stay visible.
- Distinguish availability and preferences, standing rules, exceptions, dated
  commitments, confirmations, attendance, and charges. Viewing any period or
  opening an editor is read-only. Derived repeat dates follow effective rules.
  Saving a new repeat commits the series and its first dated visit together.
  Booking, moving, locking, recording an outcome, or saving a note on a
  projected visit can commit that occurrence. Skipping records a dated
  exception. Time passing only changes eligibility and attention.
- A booked visit keeps its ID and original occurrence when moved, locked,
  cancelled, or restored. A standing or availability edit preserves dated
  commitments except for the dated changes the owner reviews and explicitly
  saves. A confirmation describes the agreed date, time, and duration.
  In Day, a padlock immediately after the visit name marks a locked time.
  Moving or resizing requires fresh agreement and keeps the old confirmation
  in history. Cancellation preserves the dated identity. Reinstatement checks
  current occupancy. A batch commit covers at most seven consecutive dates.
- Day, Week, and Month use blue for one-time visits and purple for repeating
  visits, including repeats moved to a different time. Coloured visits show
  the repeat icon when **Differentiate Without Color** is on. Accessible visit
  labels name recurrence in either setting.
- In Mac Week, right-click an eligible visit and choose **Remove This Visit…**.
  On iPhone, the minus button opens the same confirmation for an eligible
  future visit in Week or Month. Show the full name, date, and time. Remove
  only the confirmed occurrence, with no charge, and keep the calendar view,
  date and filter. Undo restores the occurrence from that view.
- In iPhone Day, holding and dragging an eligible visit previews a same-day
  start in 15-minute steps. Keep its duration and move only that occurrence.
  Locked, paused, held, and recorded visits stay in place. An occupied drop
  or a cancelled gesture changes nothing. Revalidate the move on release,
  show the existing review where needed, and record the saved move for Undo.
  **Edit Visit…** provides the touch and VoiceOver route for editing times.
- An opening in iPhone Day shows its time range and **+**. Tapping anywhere
  on that row opens a new visit with the slot’s start time filled in.
- In iPhone **New Visit** and **New Standing Appointment**, choosing a
  client or switching to another client sets **Duration** to that client’s
  default session length, or 60 minutes if unset. The owner can change the
  duration before saving. Editing an existing visit keeps its booked length.
- Before a visit starts, turning on repeats keeps the booked date, lock,
  note, and attendee changes. Turning repeats to **Never** for **This and
  Future Repeats** keeps the selected visit and earlier occurrences. Review
  later dated visits, including moved or locked ones, for cancellation
  without charge. Keep their notes and history. Recheck the preview inside
  the transaction that saves the change and its sync intent.
- Use the calendar's IANA time zone and civil date and time. Elapsed minutes
  determine duration. Reject a start in a spring-forward gap and use the
  earlier instant in a repeated fall-back hour. Endpoints may touch. For a
  visit crossing midnight, validate each part against that weekday's saved
  availability. A missing window means unrestricted for manual booking.
  Keep the calendar time zone fixed after setup until a zone migration has
  an approved rule for future and historical visits.
- Mac and iPhone do not name a time zone. A visit stays on the calendar at
  the clock time it was booked, including when the device zone changes or
  the user travels.
- Practice Hours default to 08:00–22:00 every day and can be split or empty.
  They guide the display and shorthand time interpretation. Bookings outside
  those hours remain visible and can be saved if the normal rules allow it.
  For vacancy suggestions, consider the whole interval and known availability.
  Preserve fixed slots and confirmed visits. Recheck eligibility and occupancy
  on acceptance, and apply a selected batch atomically.
- Whole-day absences have inclusive dates. Timed exceptions have an
  exclusive end. Client absences suppress affected proposals and flag dated
  visits without freeing their booked time. A practice blackout pauses a
  whole overlapping visit, even a confirmed one-off. Paused visits keep
  their locks and holds and create neither expected charges nor attendance
  reminders. Removing the last overlapping block resumes eligible visits
  and preserves explicit moves, skips, cancellations, and recorded outcomes.

## Clients, groups, and references

- Archive and restore take effect on calendar-local dates. Keep dated
  bookings, ledger entries, and prior archive intervals. Apply activity
  dates and archive intervals to new proposals and vacancy suggestions.
  Show affected dated visits for review. Use a date-only birthday and a
  calendar-local start date across devices. Day and Week name each active
  client’s birthday on that date whenever the date is open. A visit that
  includes the person also shows the gift and their name, including a named
  drop-in. Month shows the gift on the date, and opening the day shows the
  names. February 29 is observed on March 1 when the year has no February 29.
  The Clients list shows the gift on that person’s row only on the birthday,
  beside any attention mark. The calendar mark follows the client filter and
  uses whoever is active on the date being shown. It is not a Needs
  Attention issue.
- In the Mac profile editor, empty **Birthday** and **Start date** fields
  show **Choose Date…**. A set field shows the date and **Clear**. Clicking
  **Choose Date…** or the date opens the macOS picker directly. Dismissing
  the picker without choosing leaves the field as it was. **Clear** empties
  the field in the profile draft.
- Sync stable reference IDs, labels, and web links. Mac file access grants
  stay on the granting device. Relink a missing file against the same ID.
  The iPhone labels Mac-only references, opens HTTPS links through the
  system browser, and shows the address for saved HTTP links. Opening or
  relinking Mac files on iPhone needs a scope decision. Linked file
  contents have their own backup.
- In Mac and iPhone Day, **Open Client** opens the solo client’s profile
  or the group owner’s profile when the group has an owner. This applies
  to booked visits and unbooked repeats, even with drop-ins or no sessions
  left. Back returns to the visit.
- In iPhone Day, **View** beside an attendee opens that person’s profile.
  A jump from History scrolls to the visit without highlighting the card.
  **Web Links** in a solo visit’s actions uses the client’s saved links.
  **Menu → Clients** always opens the client list. Back and Forward still
  revisit profiles and History.
- People keep separate profiles, histories, and personal credit when joining
  or leaving groups. Booked dates keep their roster and display name.
  Group ownership sets the default payer for a new group charge. A saved
  payer remains authoritative after an ownership change. A named drop-in
  can use their own sessions. An unnamed guest adds to attendance count
  without creating a client profile. A recurring attendee follows the
  original occurrence through a move. A dated change applies to that visit.
- Disbanding atomically ends future group repeats and cancels future group
  bookings, including locked ones. Preserve started and past visits and
  each person's own credit. Assign outstanding group-owned credit before
  settling Disband. Recheck cutoffs, bookings, confirmations, and assignments
  on save. An unresolved assignment keeps the group available for review.

## Attendance and payments

- Day allows **Attended** 15 minutes before the start. **No-show**, including
  saving a group with nobody present, becomes available at the start.
  The attendance circle at the right of a visit records the expected
  attendees on an eligible visit with a straightforward roster. If the
  visit has a drop-in or someone planned away, the circle opens the visit
  panel to review the roster first. Opening the panel creates no outcome.
  With the panel open, the circle saves the checked attendees and their
  payment choices together. On an eligible attendee’s row, tap `$!` to
  charge them separately or `$` to use the visit payer. The saved check
  opens the panel for corrections.
  Show matching available credit beside the payer symbol. In the panel,
  use the selected roster, payer, and booked duration, including credit
  already assigned to this visit. Show the number of people covered after
  the count, as in `7×1` for seven sessions that cover one person. Zero
  matching sessions leaves attendance available. The iPhone card shows
  available credit for the scheduled visit.
  In Day, **Attendees** adds people to the attendance draft or opens the
  roster for a future visit. In the iPhone roster, search or choose a client
  or **Guest** under **Other Attendees**, then save the roster. Keep **Cancel**
  and **Save** visible above the roster while it scrolls or the keyboard is
  open. Put the payer symbol beside an added client’s name. Uncheck anyone
  who did not come and use the circle again to save the correction.
  The card opens its details even when attendance needs review. Offer
  available review actions and visit notes there. Scroll just enough to
  reveal the panel as it opens or grows,
  keeping the visit card in view when there is room for both.
  Day shows the actual headcount for multiple attendees, including guests.
  **Needs Attention** shows missing attendance after the end of a dated
  visit. An elapsed unbooked repeat has no finished visit to reconcile.
  Validate early outcomes at their saved action time during replay.
- Save the observed booking time, actual time when supplied, attendance,
  and its selected payment terms together. An ordinary schedule cancellation
  has zero ledger effect. Any charged outcome is an explicit decision.
  A new credit-backed charge uses the booked duration and billed headcount.
  Use the exact headcount when eligible, otherwise the smallest eligible
  higher headcount, then the oldest eligible purchase for that shape.
  Keep attendance and show **Needs Payment** when credit is unavailable.
  A drop-in payer choice made while recording attendance applies to that
  outcome and leaves the attendee plan intact.
- **Track payments** defaults on and follows the workspace through sync and
  backup. With it off, pricing is optional, group roster size is independent
  of pricing capacity, and new outcomes are free. An unresolved switch
  conflict also makes new outcomes free. Preserve saved attendance terms,
  purchase history, balances, and access to prior payment reviews.
  Restoring tracking brings back saved pricing. **No Charge** records the
  person as attending with zero usage.
- Derive balances from the ledger. Snapshot each quoted receipt's amount,
  currency, quantity, package shape, discount and tax treatment. Apply the
  discount before computing included or added tax. Corrections keep the
  purchase ID and must still cover the settled uses and transfers it funds.
  Refunds are bounded by eligible receipt amounts and available credit.
  A transfer retains the session shape and original funding.
- Review payment per recorded payer as soon as attendance is saved, including
  before the scheduled end. In Day, the payment-due icon sits beside the visit
  name and the visit’s actions offer **Review Payment…**. Applying a full-size
  session to an overage returns the smaller session. **Buy & Apply** records
  and spends from the same receipt atomically. Waiving an overage, taking a
  paid upgrade, or marking a drop-in as complimentary keeps the smaller
  session. An upgrade records the collected difference without issuing
  credit. Each choice preserves the visit and separate personal debits.
- Use linked corrections to clear or replace a saved outcome and return
  credit once. Revalidate the preview before committing. If a move wins
  against a cancellation, or reinstatement returns a cancelled visit,
  keep the prior cancellation outcome and any charge for explicit review
  before allowing another attendance record. When a move and attendance
  compete, retain the observed outcome and exact original payer, receipt,
  roster, and billed duration until review. Keeping the outcome preserves
  those terms. Clearing returns its credit. Collected payments remain in
  payment history.
  A settled clear of shared attendance allows a later solo outcome. Keep
  review for shared attendance with a competing active outcome or missing
  evidence.

## History, attention, and safe editing

- In Client History, a repeat icon beside the date marks booked and projected
  repeating visits that are still on the schedule. A padlock there marks a
  locked time. **Charge Details** in the visit’s menu shows forecast session
  use in **Scheduled** and **All Sessions**, and the breakdown of actual charges
  on recorded visits. On iPhone, ordinary rows show the date and then the start
  time, duration, and any recorded session charge. The note icon opens the
  full note. Group names and warnings stay visible when applicable.
- At larger accessibility text sizes, the selected iPhone History filter
  wraps as needed.
- A client's Session Log answers who attended, when, and whose balance was
  charged. Named drop-ins get their own entry. The recorded payer sees
  unpaid and overage reviews even after ownership changes. An active
  **Needs Payment** issue uses a dollar sign with an exclamation mark on
  the dated row. Omit **Charged · No** when that icon is shown. Keep the
  start time and duration visible. Overview keeps
  projected value, earned value before sales tax, and cash collected
  distinct. Attendance summaries use actual dates when available.
- Derive attention from unresolved issues. Sleeping a shared issue applies
  to its visit, while sleeping a payment issue applies to the affected
  account. An unresolved issue wakes on the selected calendar-local date.
  Sleep and wake preserve the visit, outcome, and balance.
- A note belongs to one dated visit and moves with it. Clearing is a saved
  revision. A saved note is immediately available from the next eligible
  visit, even before the visit with the note starts or attendance is saved.
  The clock icon on that Day card opens the note directly. The preview skips
  cancellations and no-shows. An intervening eligible visit without a note
  stops the preview. Offer **Compare Note Versions** in
  **Review Sync Issues** when different saved versions need a choice,
  including an edit competing with a cleared note.
- Revalidate pending edits and review choices against the current revision.
  Cancel discards a draft. Undo and Redo save new edits while the checked
  change is still valid and preserve unrelated peer edits. On iPhone,
  resume interrupted profile and visit note drafts in their source
  workspace. Give drag, hover, and keyboard-only actions a visible touch
  route where applicable. Check VoiceOver, larger text, the software
  keyboard, and interrupted or repeated saves when touching those paths.
- On iPhone, focusing a populated number or decimal keypad field selects the
  whole value. The first digit replaces it, and subsequent digits edit
  normally. Focusing the field alone leaves the value intact.

## Checking a change

Use the normal app entry point and related shared tests. Check the failure
paths that can change the result, including a stale preview, interruption,
retry, and a concurrent edit. Useful starting points are the
[standing appointment](../Packages/SlotItStoreTests/StandingAppointmentsTests.swift),
[attendance and ledger](../Packages/SlotItStoreTests/AttendanceLedgerTests.swift),
[group](../Packages/SlotItStoreTests/ClientGroupTests.swift),
and [iPhone booking](../Apps/SlotItiOSUITests/PhoneBookingTests.swift) tests.
For two-device behavior, use the [sync acceptance contract](sync.md#acceptance).
