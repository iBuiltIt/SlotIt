# Manual update backlog

Use this list for work still needed in bundled Help. Add an item under
**Open items** when a user-visible change affects a chapter. For an outdated
screenshot, name the chapter and the file in `manual/images/`, and describe
what the replacement should show. Remove the item once the revised steps
and pictures have been checked in bundled Help. Follow the
[manual build and check process](help.md#build-and-check).

## Open items

- In [Set up SlotIt](../manual/practice-setup.md), show how to open **Practice
  Hours** in Settings on Mac and iPhone, edit a weekday, and use the default
  8 a.m. to 10 p.m. Explain that visits can be booked outside these hours.
  Capture `mac-practice-hours.png` and `ios-practice-hours.png` showing the
  edited weekday. Retake `pricing-setup.png` with **Practice Hours…** visible
  above the pricing sections. The calendar time zone picture still matches.

- In [Set up SlotIt](../manual/practice-setup.md), show the bottom pair in
  iPhone Pricing. Capture `ios-pricing-plan-navigation.png` in a plan editor
  with Back enabled and Forward dimmed. The Mac `pricing-setup.png` does
  not show these iPhone controls.

- In [Day Calendar](../manual/day-calendar.md), show how to right-click a
  visit and choose **Open Client** to open the solo client or group owner.
  Mention that **Back** returns to the visit. The existing Day pictures show
  calendar cards with their menus closed and still match.

- In [Follow up on a visit](../manual/follow-up.md), show how to use
  **Record Attendance…**, **Add Note…** or **Edit Note…**, and **Delete Visit…**
  from the iPhone’s **Needs Attention** menu. Capture `ios-needs-attention-actions.png`
  on an unfinished fake visit with those actions visible. The current
  `review-payment.png` shows payment review and still matches.

- In [Follow up on a visit](../manual/follow-up.md), add **Needs Attention →
  Actions → Review Prepaid Session…** when two visits claim the same prepaid
  session. Explain that both visits stay attended and the other visit needs
  payment. The existing payment review picture shows a separate drop-in case
  and still matches that workflow.

- In [Groups](../manual/groups.md), explain that **Create Group** shows a short
  ID beside an added member only when the draft contains an indistinguishable
  namesake. The client whose card opened the form needs no short ID.

- Add iPhone steps to [Add a client and book a visit](../manual/add-client-book-visit.md)
  for opening **New Client** from **Clients**, entering a name, and setting
  **Default session length** under **Sessions** before saving. Explain that
  **Price plan** shows the name of the configured default. Show **Name**
  and **Sessions** above **Contact** with a fake client in `ios-new-client.png`.

- In [Clients and History](../manual/client-history.md), show how to set or
  clear **Start date** beside **Birthday** on Mac and iPhone. Explain that
  the date controls when new visits can be booked and that existing bookings
  stay in place. Capture `mac-client-profile-dates.png` with the Mac date
  controls and `ios-client-profile.png` with Sessions before Contact.

- In [Set up SlotIt](../manual/practice-setup.md), show **Settings > iCloud**
  for sync status and **Sync Now** on Mac. Capture `mac-practice-sync-settings.png`.
  In [Day Calendar](../manual/day-calendar.md), capture `mac-sync-issues.png`
  with the red dots on **Clients** and **Review Sync Issues** and a fake
  conflict. The existing Day, Week, Year and Overview pictures match
  a workspace without a sync issue. In [Backup](../manual/backup.md), show
  **File > Restore Backup…** for starting a connected restore and
  **Review Sync Issues** for resuming an interrupted replacement.

- Add iPhone steps to [Day Calendar](../manual/day-calendar.md) for booking
  a visit from **Available** or **Add**, choosing a client or group, and changing
  the date, start time, or duration after an overlap. Add
  `ios-day-calendar-sample.png` showing Day with a booked visit and available
  time, and `ios-new-visit.png` showing the visit editor. Explain that **Search**
  finds part of a client's name or nickname or a group's name, and **None**
  clears the selection. Capture `ios-new-visit-picker.png` with the search
  field and **None** visible above fake names. Show the
  Day, Week, Month, and Year selector. Add `ios-calendar-periods.png`
  showing the Month day preview with its route to Day. Include a repeating
  visit with its purple repeat icon and an ordinary blue visit with its name
  and time. Show the lock and blackout cues in `ios-day-calendar-sample.png`.
  Use fake clients. Show the abbreviated weekday beside the date. In a
  large-text example, keep the weekday and date together and show the arrows
  on their own row if space requires it. Show Today with the schedule below
  the date and the calendar time zone above the schedule when it differs from
  the phone.
  The Mac pictures still show the Mac workflow.
- Add iPhone steps to [Day Calendar](../manual/day-calendar.md) for a
  repeating visit, its time lock, and the Day schedule actions. Show how
  to skip and restore the same occurrence. Add `ios-move-visit.png` and
  `ios-schedule-actions.png` showing the time editor, Undo/Redo, and
  **Skipped Repeats** in the schedule menu. Capture
  `ios-repeating-schedule-review.png` with the full heading, both actions,
  and the booked-visit preservation message.
- Add the iPhone blackout steps to [Day Calendar](../manual/day-calendar.md).
  Explain that a blackout pauses overlapping visits, including confirmed
  one-offs, and that shortening or removing it resumes eligible visits.
  Retake `blackout-review.png` to show the new Mac review wording with a
  booked visit and a standing repeat. Capture `ios-blackout-review.png`
  with the same cases and `ios-blackout-cancel.png` with **Cancel Without
  Charge?**, the client, and both actions. Show **Paused by blackout** on
  both calendars and the original time lock after removing the block.
  In [Follow-Up](../manual/follow-up.md), explain where to find paused
  visits now that blackouts no longer create **Needs Attention** entries.
  Show how to open **Skipped Blackouts** for the selected day on both apps.
  Add `mac-skipped-blackout.png` and `ios-skipped-blackout.png` showing the
  **Restore Blackout** confirmation. Use a fake booked visit to show that
  the restored time block pauses the visit again.
- Add iPhone steps to [Clients and History](../manual/client-history.md) for
  searching Active and Archived, distinguishing people with the same name,
  saving or discarding a draft, and opening a dated visit from History.
  On both platforms, explain that short IDs appear when two profiles in the
  same list share a name and the same identifying details.
  Explain that pulling down in Clients or History syncs SlotIt data through
  iCloud, and that received changes appear while History stays open. Show
  how to finish or discard a profile draft after reopening SlotIt.
  Explain that the bottom-left **Back** returns from Day to the same History
  filter, that another Back returns to the client profile, and that **Forward**
  retraces those steps. Show Search under the title in Clients and History.
  Capture `ios-clients-history.png` with **Needs
  Attention**, Menu at the upper left, and both bottom arrows after returning
  from Day.
- Add iPhone steps to [Attendance and notes](../manual/attendance.md) for
  opening a visit’s actions, recording or correcting solo attendance,
  reading the previous eligible visit note, and resuming an unfinished
  note after relaunch. In “Keep a note for next time,” show the iPhone
  actions and add a phone version of the editor pictured in
  `attendance-note.png`. Add `ios-visit-actions.png` and
  `ios-resumed-note.png` with fake data.
- When connected No-show correction enters the product build, add
  **Clear Attendance** in Day to [Attendance and notes](../manual/attendance.md).
  Capture `ios-clear-no-show.png` with the confirmation showing that the
  visit stays booked and the session balance stays the same.
- In [Record a missed visit](../manual/attendance.md#record-a-missed-visit),
  show the connected iPhone **Charge for the missed visit** toggle when
  the policy permits it. Capture `ios-connected-no-show-charge.png` with
  the switch, the one-session effect and Save visible. Include the return
  of that session when clearing the charged outcome.
- When moved-visit review enters the product build, show how to open
  **Review Moved Visit** from Day in [Attendance and notes](../manual/attendance.md).
  Capture `mac-moved-visit-review.png` with the new time, original time,
  outcome and charge, and `ios-moved-visit-review.png` with scrollable details
  and the actions visible at large text. Include the confirmation for
  **Clear Attendance**, which returns the paid session and keeps the moved visit.
- When note comparison enters the product build, add the **Compare Note
  Versions** route to [Attendance and notes](../manual/attendance.md).
  Show how to save a reviewed version, keep a clear, or use **Write a
  Combined Note**. Capture `mac-note-comparison.png` and `ios-note-comparison.png`
  with a fake edit, a cleared note and the combined-note action. For a large
  text example, capture a combined draft with **Done** and **Save** visible.
- Add iPhone steps to [Groups](../manual/groups.md), [Purchases](../manual/purchases.md),
  and [Overview](../manual/overview.md). Capture `ios-client-groups.png`
  for the group and purchase actions, `ios-group-attendance.png` for
  reviewing payer and credit, and `ios-overview-visit.png` for opening a
  visit from the selected subtotal and returning with **Back**. Show the
  restored subtotal with both bottom arrows and Menu at the upper left. Include a large-text
  Overview example with the full range and totals visible. Capture
  `ios-planned-attendees-large-text.png` with the complete heading for a
  dated pair and Cancel and Save visible.
- In [Record attendance and add a note](../manual/attendance.md#correct-attendance)
  and [Book a group or include a guest](../manual/groups.md#record-who-came-and-who-pays),
  show how to keep a recorded group correction or clear attendance when two
  devices disagree. Capture `mac-group-attendance-conflict.png` and
  `ios-group-attendance-conflict.png` with the attendee choices visible and
  the clear option showing that it returns the prepaid session.
  Capture `mac-moved-group-attendance-review.png` and
  `ios-moved-group-attendance-review.png` with the recorded and new times,
  the prepaid charge, and **Keep Outcome** and **Clear Attendance**.
- In [Purchases](../manual/purchases.md), capture `ios-buy-sessions.png`
  with the session count, price and discount labels visible beside their
  values, and `ios-record-payment-purchase.png` with the labels above their
  fields at the largest text size. Include the complete **Record Purchase**
  heading and both actions in a capture from the top. Use a second
  large-text view, `ios-purchase-pricing-plan.png`, to show the complete
  name of the selected pricing plan and its picker.
- In [Follow up on a visit](../manual/follow-up.md#cover-an-extra-person),
  show the iPhone **Buy & Apply** action for a group-billed drop-in.
  Capture `ios-buy-and-apply-large-text.png` with the full heading and
  both actions visible. The existing `review-payment.png` shows the Mac
  review before this action opens the purchase form.
- In [Purchases](../manual/purchases.md), show how to undo a standalone
  purchase recorded from **Review Payment** in iPhone History or Needs
  Attention. Capture `ios-undo-payment-purchase.png` with **Undo Purchase**
  in the Day schedule actions and a fake receipt.
- In [Purchases](../manual/purchases.md), show **Review Purchase Conflict**
  from personal or group purchase history and from the iPhone’s group details
  for receipts owned by the group. Capture
  `mac-purchase-conflict.png` with the date and price choices, and
  `ios-purchase-conflict.png` with a deletion choice and the retained receipt.
  Capture `mac-purchase-shape-discount-conflict.png` with a smaller package
  and a fixed discount that exceeds its subtotal. Show the two valid totals.
- When connected pricing enters the product build, add the iPhone
  **Settings > Pricing** save and undo steps to [Purchases](../manual/purchases.md).
  Capture `ios-pricing-reload.png` with the stale-draft message and Save disabled.
  Explain how independent pricing edits merge in [Set up SlotIt](../manual/practice-setup.md).
  Show how to review a disputed price and how a separate choice remains
  open after saving. Capture `ios-pricing-conflict.png` with two fake prices,
  **Save Choice** and **Skip for Now**. Capture `mac-pricing-currency-conflict.png`
  with the complete rate terms offered when a currency change competes with
  a price in the prior currency. Include a priced plan that appears on one side
  of the currency choice and show what happens to its default assignment.
  Capture `mac-pricing-default-plan-conflict.png` and
  `ios-pricing-default-plan-conflict.png` with a removed plan competing
  with an assignment as default. Show each choice’s **Default price plan**
  and the **Save Choice** action.
  Capture `mac-pricing-session-length-conflict.png` and
  `ios-pricing-maximum-people-conflict.png` with a removed session length or
  smaller maximum competing with an edit to an affected rate. Show the
  rates included in each choice and the **Save Choice** action.
  Capture `mac-pricing-linked-dimensions-conflict.png` showing a choice that
  includes a removed session length, a smaller maximum and their affected rates.
  Capture `mac-pricing-discount-band-conflict.png` and
  `ios-pricing-discount-band-conflict.png` with a threshold change competing
  with an edit to the same band’s rate. Show the thresholds, rates and
  **Save Choice** action.
  Capture `mac-pricing-discount-split-conflict.png` with two different
  splits of the final band. Show the new threshold and the remaining rate
  in each choice.
  Capture `ios-pricing-discount-removal-conflict.png` with a band removal
  competing with a rate edit. Show the affected ranges for both choices.
  Capture `mac-pricing-discount-ranges-conflict.png` with two contested
  ranges available separately and one range selected for comparison.
- In [Groups](../manual/groups.md), add **Review Group Conflict** and explain
  that independent group name and default session length changes merge.
  Show how to compare saved member lists when concurrent additions exceed
  the group’s capacity. Explain that previously booked visits retain their
  saved lists. Capture `mac-group-roster-conflict.png` and
  `ios-group-roster-conflict.png` with both member lists and **Save Choice**.
  Capture `mac-group-name-conflict.png` and `ios-group-length-conflict.png`
  with fake choices and both **Save Choice** and **Skip for Now** visible.
  Show the review when a group disband competes with a transfer of ownership
  or a member addition. Explain which booked visits and repeats the disband
  affects and what the past group keeps. Capture `mac-group-disband-conflict.png`
  and `ios-group-disband-conflict.png` with both choices visible and a cutoff
  and cancellation in the comparison.
  Show **Assign Existing Group Sessions** when credit blocks Keep Disband.
  Capture `mac-disband-unassigned-review.png` and `ios-disband-unassigned-review.png`
  with a remaining package and Save Choice disabled for Keep Disband.
  Capture `mac-disband-cutoff-conflict.png` with the two exact cutoff dates,
  the affected booked visit, and the choice blocked because the visit began.
- In [Groups](../manual/groups.md), show **Review Session Assignments** from
  the Mac sync controls and **Menu > Review Sync Issues** on iPhone. Explain when a disputed assignment holds
  sessions and blocks disbanding. Capture `mac-group-assignment-conflict.png`
  and `ios-group-assignment-conflict.png` with competing fake recipients and
  **Save Choice** visible. Refresh the disband pictures with the assignment
  review message when that is the outstanding step. Show the affected visit
  and **Will Need Payment** when both assignments have already been used.
  In [Purchases](../manual/purchases.md), show the original charge labeled
  **Released session charge** beside the current **Needs Payment** entry.
  Capture `mac-released-assignment-charge.png` and
  `ios-released-assignment-charge.png`. The visit still appears in History.
  Show **Keep Payment for This Visit** when a mixed onward transfer has one
  remaining session and two paid visits. Capture
  `mac-mixed-assignment-payment-choice.png` and
  `ios-mixed-assignment-payment-choice.png` with both visits and saving enabled
  after one visit is selected.
  When a separate visit also used that session, show the three visits
  and the original assignment choice. Capture
  `mac-competing-mixed-assignment-payments.png` and
  `ios-competing-mixed-assignment-payments.png` with the separate visit
  selected and the choice for which visit uses the group session visible.
  Show the session total and the selected assignments when three unspent
  requests compete for two sessions. Capture
  `mac-multiple-group-assignments.png` and `ios-multiple-group-assignments.png`.
  Capture `mac-multiple-paid-group-assignments.png` and
  `ios-multiple-paid-group-assignments.png` with the selected assignments
  and the excluded visit in **Will Need Payment**.
  Show the onward funding consequence on an excluded assignment that paid
  for a visit. Capture `mac-multiple-paid-onward-assignment.png` and
  `ios-multiple-paid-onward-assignment.png`.
- When recurring end-date review enters the product build, add its route to
  [Groups](../manual/groups.md). Capture `ios-recurring-end-date-review.png`
  with two fake dates and the Save action. Explain that planned visits from
  the chosen date onward omit the attendee.
- In [Groups](../manual/groups.md), show recurring drop-in choices under
  **Review Calendar Changes** with different effective dates. Capture
  `mac-recurring-drop-in-cutoff-conflict.png` and
  `ios-recurring-drop-in-cutoff-conflict.png` with both dates and **Save Choice**.
- In [Attendance and notes](../manual/attendance.md), show how to clear a
  recorded cancellation after a competing move wins. Capture
  `mac-clear-cancellation-outcome.png` with the calendar menu and net
  session change, and `ios-review-cancellation-outcome.png` with the
  cancellation and exact session return in the review.
- In [Attendance and notes](../manual/attendance.md), show **Clear
  Attendance** on a recorded group visit that overlaps another booking.
  Capture `mac-clear-recorded-group-overlap.png` and
  `ios-clear-recorded-group-overlap.png`. Show the original session
  returning before the schedule review can move or cancel that visit.
- In [Purchases](../manual/purchases.md), show **Review Competing Credit
  Use** when two later visits used the same session returned by Clear.
  Capture `mac-reused-session-review.png` and `ios-reused-session-review.png`
  with both visits and the keep action. The settled assignment stays in place.
- In [Attendance and notes](../manual/attendance.md), show **Keep Attendance
  Cleared** when a later offline move missed the earlier Clear. Capture
  `mac-keep-attendance-cleared.png` and `ios-keep-attendance-cleared.png`
  with the compared times and the choice visible.
- In [Attendance and notes](../manual/attendance.md), show the **Review
  Payment** choices when Buy & Apply competes with Upgrade or No Charge,
  and how to compare two purchases or keep an applied session or waiver.
  Show two applications with separate receipts, and two distinct paid
  upgrades where both amounts remain collected. Capture
  `mac-distinct-upgrade-payments.png` and `ios-distinct-upgrade-payments.png`
  with both amounts visible.
  Capture `mac-group-payment-choice.png` and `ios-group-payment-choice.png`
  with the purchased quantity, amount, date and exact choice visible.
  Capture `mac-group-payer-choice.png` and `ios-group-payer-choice.png`
  with both named payers, and `mac-complimentary-place-choice.png` and
  `ios-complimentary-place-choice.png` with a named drop-in and an
  anonymous guest as the competing choices.
- When connected recurring guests enter the product build, add the Mac
  **Planned Attendees** route and the booked iPhone Day guest label to
  [Groups](../manual/groups.md). Capture `ios-synced-recurring-guest.png`
  with a fake solo booking and its planned guest.
- In [Groups](../manual/groups.md), show how **Review Attendee Plans** keeps
  one disputed drop-in and leaves another choice open. Capture
  `mac-attendee-field-conflict.png` and `ios-attendee-field-conflict.png`.
  Show how **Review Calendar Changes** handles competing recurring drop-in
  lengths. Capture `mac-recurring-attendee-length-review.png` and
  `ios-recurring-attendee-length-review.png` with both lengths and the payer.
- In [Set up SlotIt](../manual/practice-setup.md), show how to open **Review
  Billing Settings** from the sync menu before opening a visit. Capture
  `mac-billing-settings-review.png` and `ios-billing-settings-review.png`
  showing account defaults, a fake client and a booked visit as separate
  subjects. Include one disputed guest price with **Save Choice** visible.
- Add first-launch iPhone steps to [Set up SlotIt](../manual/practice-setup.md)
  and local restore steps to [Backup](../manual/backup.md). Capture `ios-practice-setup.png` for
  creating a local copy of SlotIt and `ios-files-restore-preview.png` for choosing
  a backup and reviewing it before restoring to the empty copy of SlotIt. Capture
  `ios-practice-settings.png` with **Account > Backup & Restore**.
- When iPhone-first iCloud setup enters the product build, add the **Connect
  to iCloud** route and how an empty Mac finds the uploaded data to
  [Set up SlotIt](../manual/practice-setup.md). Capture `ios-connect-practice.png`
  showing the choice when both copies already exist.
- When connected restore enters the product build, add **Restore on All
  Devices** to [Backup](../manual/backup.md). Capture
  `mac-shared-restore-preview.png` with the backup date, totals and bulk
  discard option. Capture `ios-restored-practice.png` showing the restored
  Calendar and top-left menu after the iPhone reconnects. Explain what happens to unsent edits
  with the option on or off. The local restore pictures still apply to a
  local-only copy of SlotIt.
- Explain the update required sync message in [Set up SlotIt](../manual/practice-setup.md)
  when iCloud sync enters the product build. Show how to resume syncing
  after updating while previously saved edits remain on the device.
- In [Set up SlotIt](../manual/practice-setup.md), explain the status in
  **Settings > iCloud** when a move waits for its attendance record.
  Capture `ios-attendance-sync-hold.png` on that screen with a pending
  change and a held move. Use `ios-workspace-menu-large-text.png` for the
  workspace menu at large text.
- When iCloud replacement enters the product build, add the Mac review
  and verified export of the current data steps to [Backup](../manual/backup.md).
  Capture `mac-icloud-replacement-preview.png` with a fake selected backup
  and `ios-preserved-work.png` with the recovery counts after replacement.
- Add the booking, profile, attendee-plan, and solo attendance review
  routes to [Day Calendar](../manual/day-calendar.md),
  [Clients and History](../manual/client-history.md),
  [Groups](../manual/groups.md), and [Attendance and notes](../manual/attendance.md).
  Keep `calendar-move.png`, `client-history.png`, and `planned-attendees.png`
  with their settled examples. Capture `mac-booking-conflict.png` and
  `ios-booking-conflict.png` to show where held times are reviewed. Include
  the complete iPhone title and both actions in the large-text capture.
  In [Clients and History](../manual/client-history.md), explain automatic
  merging of independent name and phone edits. Capture
  `mac-profile-conflict.png` and `ios-profile-conflict.png` with two distinct
  fake phone values under **Review Profile Conflict**. Show **Save Choice**
  and **Skip for Now**, and check that the saved name stays on the card
  after the phone settles. Explain that the next disputed field opens after
  saving. Capture `ios-profile-conflict-large-text.png` with the full heading,
  both options and both actions at the largest text size. Explain that the
  same review applies to other profile fields and web references. Capture
  `mac-profile-reference-conflict.png` with a fake reference removed on one
  device and edited on the other, and `ios-profile-active-dates-conflict.png`
  with two sets of dates that cannot be combined.
  Capture `mac-solo-attendance-conflict.png` and
  `ios-solo-attendance-conflict.png` with conflicting fake attended and
  no-show results for the same visit. Show how the owner opens the review
  from Day and keeps one outcome while the booked time stays the same.
  Show whether the selected outcome uses a prepaid session. Capture both
  `ios-solo-attendance-conflict.png` and
  `ios-solo-attendance-conflict-large-text.png` with the full heading and both
  sheet controls.
- In [Attendance and notes](../manual/attendance.md), add a fake comparison
  between **Linked receipt** and a transfer showing its source and date.
  Capture `mac-attendance-funding-conflict.png` and `ios-attendance-funding-conflict.png`.
- In [Attendance and notes](../manual/attendance.md) and
  [Follow up after a visit](../manual/follow-up.md), show how to resume an
  overage decision from **Edit Attendance…** when devices saved different
  payments. Capture `mac-drop-in-payment-conflict.png` and
  `ios-drop-in-payment-conflict.png` with **Keep Upgrade** showing the price
  difference and **Keep No Charge** as the other choice.
- Add **Review Refund Conflict** to [Purchases](../manual/purchases.md).
  Show how to keep a recorded refund within the available sessions and find
  refunds already applied. Capture `mac-refund-conflict.png` and
  `ios-refund-conflict.png` showing the review with fake receipts.
- When the shared prepaid-session review enters the product build, show
  **Review Prepaid Session…** from either visit and how to open payment
  review for the released visit in [Purchases](../manual/purchases.md).
  Capture `mac-prepaid-session-review.png` and
  `ios-prepaid-session-review.png` with both fake visits and the payment
  outcome for each. The Mac picture should show **Which visit should this
  payment cover?** and the sentence explaining how both visits used the
  same session. Include distinct recorded visit times and the line
  showing whether the choice keeps or releases the transfer. Capture
  `mac-purchase-transfer-history.png` and `ios-purchase-transfer-history.png`
  with a **Released** transfer in the original purchase’s history. For a visit
  with two open reviews, show the Mac hold row and the iPhone held visit’s
  **More actions** menu in `mac-held-prepaid-visit.png` and `ios-held-prepaid-visit.png`.
- In [Quick reference](../manual/quick-reference.md#get-to-the-right-place),
  add **SlotIt > About SlotIt** as the route to copying version information
  and reading the terms, full Unlicense, and third-party notices. The existing
  Navigate menu picture still matches its menu.

- Explain **Review Calendar Changes** on Mac and iPhone in the next Help
  pass. Cover choosing a disputed day’s hours, availability, preferred time,
  blackout, repeating appointment or reminder. Include **Skip for Now**.
  Capture `mac-schedule-conflict.png` and `ios-schedule-conflict.png` for
  [Day Calendar](../manual/day-calendar.md).
  The existing `blackout-review.png` still shows the separate review of visits
  affected by a blackout.

- Add **Review Group Changes** to [Groups](../manual/groups.md). Show how to
  compare a saved name or duration from either device and return to the group
  editor. Capture `mac-group-metadata-conflict.png` and `ios-group-metadata-conflict.png`.
- Add **Review Group Ownership** to [Groups](../manual/groups.md). Explain
  the effective date shown by **Keep Ownership Transfer** and how to choose
  eligible owners for the affected groups with **Keep Client Archived**.
  Capture `mac-group-ownership-conflict.png` and `ios-group-ownership-conflict.png`.

- Add **Review Billing Conflict…** to [Attendance and notes](../manual/attendance.md)
  for a disputed rate or charging policy that holds the attendance save.
  Capture `mac-billing-policy-conflict.png` and `ios-billing-policy-conflict.png`
  with fake alternatives and a second issue still open.

- Show the iPhone menu beside **Today** in [Set up SlotIt](../manual/practice-setup.md).
  Capture `ios-workspace-menu.png` with Calendar, Clients, Overview and
  Settings. Capture `ios-sync-issues.png` with both attention dots visible
  in the menu and one fake conflict ready to open. In
  [Clients and History](../manual/client-history.md), capture
  `ios-client-attention.png` showing the affected client’s dot. In
  [Set up SlotIt](../manual/practice-setup.md) and [Backup](../manual/backup.md),
  capture `ios-practice-settings.png` showing **Backup & Restore** and
  **iCloud > Sync Now**. Frame the top-left menu in the connected Day and
  calendar periods pictures for [Day Calendar](../manual/day-calendar.md)
  and in `ios-overview.png` for [Overview](../manual/overview.md). Explain
  that the bottom-left arrows appear together when either direction is
  available. In Day Calendar’s `ios-calendar-periods.png`, show **Back**
  enabled and **Forward** dimmed after opening Month from Year. In
  [Clients and History](../manual/client-history.md), add
  `ios-client-profile-navigation.png` with Menu at the upper left and the
  bottom pair visible on a client profile.
