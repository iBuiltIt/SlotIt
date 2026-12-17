# Product and workflow contracts

SlotIt is a free scheduler for one independent professional with standing
visits and optional prepaid sessions. The code uses the [Unlicense](../LICENSE).
The Mac is the complete workspace. The iPhone uses native touch workflows
and shares the Mac's results and safeguards for Calendar, clients, groups,
attendance, purchases, pricing, Overview, and recovery. Use the app and bundled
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

## Apple Account and iCloud

- SlotIt requires iCloud, including when the owner uses only one device.
  Each device uses one Apple Account for SlotIt. Use the same Apple Account
  on Mac and iPhone to open the same practice.
- Either device can set up or recover the practice online. Check iCloud
  for an existing practice before creating one. Customer builds offer no
  separate local setup or later connection to iCloud.
- Each device keeps a local copy. Once verified, it can reopen and save
  edits offline while SlotIt can confirm the same Apple Account. Sync
  resumes when the connection returns.
- On sign-out or a change of Apple Account, lock the practice and preserve
  saved data, unsent edits and drafts. Require the original account before
  resuming. Do not offer another practice on that device. See
  [account isolation and offline work](sync.md#account-isolation-and-offline-work).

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
- In iPhone Day, the **…** menu on an unbooked solo or group repeat offers
  **Book This Visit** to save just that date at its scheduled time and
  **Lock Time** to book and confirm it in one step. Hide both actions for
  a paused visit or one that needs a new time. Recheck the visit when
  saving. Undo returns it to the standing schedule and Redo restores the
  booking and its lock status. Other dates keep their own status.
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
- In Day, Week and Month, include a repeat on every date it overlaps,
  including the morning of a new month. Show each day's portion under
  the same visit ID. A visit ending at midnight stops on the first date.
  History counts the visit once. Attendees shows the original start date
  and time in the appointment's time zone.
- When the clocks jump past a repeating start, keep the occurrence on
  that date with **Needs a new time**. In Day, **Edit Appointment…** can
  set a valid time and **Skip This Visit…** can omit the date. Neither
  changes later repeats. The missing time occupies no interval, including
  during a conflict with a move. Restoring the skip brings back the
  unresolved occurrence.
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
- Add a file to a client profile on either device. Sync the reference ID
  and label. Each device keeps its own file location and permission.
  **Locate File…** on iPhone and **Relink…** on Mac connect the same
  reference to a file the owner chooses on that device. Cancelling or
  failing to open a file preserves the existing link. Renaming the link
  preserves both permissions. Removing the link leaves the document intact.
  SlotIt neither syncs nor backs up the document. Keep a separate backup.
- Sync web links. On iPhone, open HTTPS links through the system browser
  and show the address for saved HTTP links.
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
- On both devices, keep **Group Purchase History** available from active
  and disbanded groups, including after all sessions are assigned and with
  **Track payments** off. Show group-owned receipts and paid upgrades.
  Allow corrections and conflict review. A purchase owned by a person
  stays in that person's history even when it pays for a group visit.
  **Review Overage** lets the owner apply matching sessions or waive
  overages for selected visits. Keep past adjustments available in
  **Overage History** after the last open visit is settled.

## Attendance and payments

- Day allows **Attended** 15 minutes before the start. **No-show**, including
  saving a group with nobody present, becomes available at the start.
  The Day circle records an eligible solo visit or a full regular group
  in one step. Check the current roster even if the card is out of date.
  For a named drop-in, guest or planned absence, open **Attendees** on Mac
  or the inline panel on iPhone. Opening or cancelling creates no booking,
  attendance or charge. A saved mark opens corrections.
  Day and History start with expected regulars, named drop-ins and guests
  checked and anyone planned away unchecked. Start with the planned payer
  choices. Once recorded, use the saved people, guest count and payers.
  On an eligible row, choose `$!` to charge that person separately or
  `$` to use the visit payer. Save the roster and payer choices together
  with **Save** in the sheet or the circle in the iPhone panel. A failed
  save keeps the draft and shows the error.
  Show matching available credit beside the payer symbol. In both editors,
  use the selected roster, payer, and booked duration, including credit
  already assigned to this visit. Show the number of people covered after
  the count, as in `7×1` for seven sessions that cover one person. Zero
  matching sessions leaves attendance available. The iPhone card shows
  available credit for the scheduled visit. Read planned attendees,
  attendance, payment tracking and balances together. Hide the count
  if the plan is disputed, stale or unavailable. If attendance or
  planned attendees fail to load, keep the schedule visible and offer
  **Try Again**. Withhold the count and attendance controls until the
  required details are available. A confirmed zero balance still shows
  **0 left** when tracking applies.
  In the iPhone Day panel, **Attendees** adds people to the attendance draft
  or opens the roster for a future visit. Search or choose a client
  or **Guest** under **Other Attendees**, then save the roster. Keep **Cancel**
  and **Save** visible above the roster while it scrolls or the keyboard is
  open. Put the payer symbol beside an added client’s name. Uncheck anyone
  who did not come and use the circle again to save the correction.
  The iPhone card opens its details even when attendance needs review. Offer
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
- In pricing settings, accept whole numbers from 1 through 100 for the
  maximum number of people per session. Accept localized digits and the
  local decimal separator. A blank price makes that combination unavailable.
  Zero makes it free. Show no price fields and disable saving for an invalid
  maximum, including an older saved value over 100. Keep the original
  value and rates until the owner changes the maximum and saves. Warn
  before saving removes rates for larger groups across all plans.
  Older pricing revisions remain readable for replay, restore and Undo.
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
  before the scheduled end. On both devices show the billed headcount and,
  when it differs from the booked length, the duration charged. A retained
  session shows its original length. Distinguish available credit from a
  session already used. In Day, the payment-due icon sits beside the visit
  name and the visit’s actions offer **Review Payment…**. Applying a full-size
  session to an overage returns the smaller session. **Buy & Apply** records
  and spends from the same receipt atomically. Waiving an overage, taking a
  paid upgrade, or marking a drop-in as complimentary keeps the smaller
  session. An upgrade records the collected difference without issuing
  credit. Each choice preserves the visit and separate personal debits.
- In **Review Payment**, offer **Record Purchase** only if the visit can
  accept payment and no eligible session is ready to apply. Recheck the
  booking, attendance, payer and credit in the purchase transaction.
  **Record Purchase** saves the receipt first, then tries to apply a
  session. If that step fails, confirm the purchase and keep the visit
  open for review. Retry the application without buying again. If the
  attendance record prevents payment, explain why the actions are absent
  and keep **Needs Payment** visible.
- In Day, offer the same reviews in each visit’s menu and accessibility
  actions, and in expanded details on iPhone. **Review Attendance Conflict…**
  opens the recorded group choices. **Review Payment…** opens competing
  payment choices before ordinary settlement. Hide ordinary attendance
  edits while a choice is pending.
- When bookings overlap, keep **Review Booking Conflict…** available.
  For settled group or drop-in attendance, **Resolve Overlapping Attendance…**
  shows the effect of clearing that visit. Only **Clear Attendance** commits
  the correction. Return its credit once and preserve the other visit’s
  charge. Moving or cancelling the cleared visit is a separate choice.
  Resolve any moved-visit review first.
- Use linked corrections to clear or replace a saved outcome and return
  credit once. Revalidate the preview before committing. If a move wins
  against a cancellation, or reinstatement returns a cancelled visit,
  keep the prior cancellation outcome and any charge for explicit review
  before allowing another attendance record. When a move and attendance
  compete, retain the observed outcome and exact original payer, receipt,
  roster, and billed duration until review. Keeping the outcome preserves
  those terms. Clearing returns its credit. Collected payments remain in
  payment history.
  For solo and group bookings, Day shows **Moved visit needs review**.
  Offer **Review Moved Visit…** in the Mac visit menu and accessibility
  actions, and in the iPhone visit menu and expanded details. Hide ordinary
  attendance actions until the review is settled. Both choices keep the
  new booked time. If a later move missed an earlier clear, offer **Keep
  Attendance Cleared** without returning credit again.
  A settled clear of shared attendance allows a later solo outcome. Keep
  review for shared attendance with a competing active outcome or missing
  evidence.
- In **Attendees** and the iPhone Day panel, check the booking, solo and shared
  attendance revisions (including clears), and attendee plan reviewed
  when editing began. Check again within the write before recording,
  replacing or clearing attendance. A stale edit changes neither the
  ledger nor pending sync work. Keep the draft open. **Review Changes**
  compares the current attendance and charges with the proposed result.
  **Use Saved Version** reloads the roster. **Keep My Changes** keeps the
  draft against that reviewed version. Neither saves. Check the next
  **Save** again, including the quoted charge for the reviewed selection.
  A moved or unavailable booking or an unresolved conflict must still
  pass the usual eligibility and review checks.

## History, attention, and safe editing

- On iPhone, show **Available Sessions** below **Show sessions** in History
  whenever billing is visible. Match the client profile’s current balances
  regardless of the visit filter or search. List positive package balances
  by duration and number of people, then any **Earlier sessions**. Show
  **No available sessions** only after a successful read. If balances fail
  to load, offer **Try Again** and flag any displayed balances as stale.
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
  change is still valid and preserve unrelated peer edits.
- On Mac, Day and History offer the same note editor for a dated booking
  or an eligible unbooked repeat. Opening or cancelling creates no booking.
  **Book Visit & Save Note** commits one visit with its note or saves neither.
  In a connected workspace, check the original account and workspace again
  when opening and saving. Losing access hides the editor and prevents the
  pending edit from being applied under another account or after a restore.
- On iPhone, resume interrupted profile and visit note drafts in their
  source workspace after any required Apple Account verification. A note
  draft follows the same editable booking to a new time. For an unbooked
  repeat, check the occurrence, time and duration again. Only **Book & Save
  Note** creates the booking and saves the note together. Keep the original
  draft and note revision through retries. If the visit no longer qualifies
  or the saved note changed, let the owner copy the draft and explicitly
  discard it. Closing this review keeps the draft accessible. Check that a
  subsequent profile edit saves after saving or discarding the note.
- Give drag, hover, and keyboard-only actions a visible touch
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
