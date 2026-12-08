# Manual update backlog

Use this list for work still needed in bundled Help. Add an item under
**Open items** when a user-visible change affects a chapter. For an outdated
screenshot, name the chapter and the file in `manual/images/`, and describe
what the replacement should show. Remove the item once the revised steps
and pictures have been checked in bundled Help. Follow the
[manual build and check process](help.md#build-and-check).

## Open items

- In [Clients and History](../manual/client-history.md) and
  [Follow up on a visit](../manual/follow-up.md), show how to turn the
  **Needs Attention** client filter on and off. Explain when **History**
  opens with **Needs Attention** selected and how to choose **History**
  for attended visits. Add `mac-clients-needs-attention.png` and
  `ios-clients-needs-attention.png` to Clients and History showing the
  toggle on and a fake client with an awake issue. The existing
  Session Log pictures still depict selectable filters and follow-up actions.

- In [Follow up on a visit](../manual/follow-up.md), add **Needs Attention →
  Actions → Review Prepaid Session…** when two visits claim the same prepaid
  session. Explain that both visits stay attended and the other visit needs
  payment.

- In [Groups](../manual/groups.md), clarify that the client whose card
  opened the Mac **Create Group** form appears without a short ID.

- In [Add a client and book a visit](../manual/add-client-book-visit.md),
  retake `ios-new-client.png` with the **Name** heading and **Sessions**
  above **Contact** visible together.

- In [Clients and History](../manual/client-history.md), capture
  `mac-client-profile-dates.png` showing **Birthday** and **Start date**,
  and `ios-client-profile.png` with **Sessions** before **Contact**.

- In [Set up SlotIt](../manual/practice-setup.md), capture
  `mac-practice-sync-settings.png` showing **Settings → iCloud** and
  **Sync Now**. In [Day Calendar](../manual/day-calendar.md), capture
  `mac-sync-issues.png` with the red dots on **Clients** and
  **Review Sync Issues** and a fake conflict.

- In [Day Calendar](../manual/day-calendar.md), expand the fake
  `ios-calendar-periods.png` example with a purple repeat and a blue
  one-time booking. Show the lock and blackout cues in
  `ios-day-calendar-sample.png`. Include a large-text Day example with
  the weekday, date, and arrows visible. When the time zone differs from
  the phone, show it above Today’s schedule.
- In [Day Calendar](../manual/day-calendar.md), add `ios-move-visit.png`
  showing the iPhone time editor. Refresh `ios-schedule-actions.png` to
  add Undo or Redo alongside **Skipped Repeats**. Capture
  `ios-repeating-schedule-review.png` with the full heading, both actions,
  and the booked-visit preservation message.
- In [Day Calendar](../manual/day-calendar.md), expand the blackout
  preview examples in `blackout-review.png` and `ios-blackout-review.png`
  to show a standing repeat alongside the booked visit. Show **Paused by
  blackout** on both calendars and the original time lock after removing
  the block. Add `mac-skipped-blackout.png` and
  `ios-skipped-blackout.png` showing the
  **Restore Blackout** confirmation. Use a fake booked visit to show that
  the restored time block pauses the visit again.
- In [Attendance and notes](../manual/attendance.md), capture
  `ios-visit-actions.png` with the phone’s visit menu, a phone version of
  the editor pictured in `attendance-note.png`, and `ios-resumed-note.png`
  with an unfinished fake note reopened.
- In [Attendance and notes](../manual/attendance.md), verify the connected
  iPhone clear-no-show path when available in the product build.
  Capture `ios-clear-no-show.png` with the confirmation showing that the
  visit stays booked and the session balance stays the same.
- In [Record a missed visit](../manual/attendance.md#record-a-missed-visit),
  capture `ios-connected-no-show-charge.png` with **Charge for the missed
  visit**, the one-session effect and Save visible. Include the return of
  that session when clearing the charged outcome.
- In [Attendance and notes](../manual/attendance.md), capture
  `mac-moved-visit-review.png` with the new time, original time,
  outcome and charge, and `ios-moved-visit-review.png` with scrollable details
  and the actions visible at large text. Include the confirmation for
  **Clear Attendance**, which returns the paid session and keeps the moved visit.
- In [Attendance and notes](../manual/attendance.md), capture
  `mac-note-comparison.png` and `ios-note-comparison.png`
  with a fake edit, a cleared note and the combined-note action. For a large
  text example, capture a combined draft with **Done** and **Save** visible.
- In [Groups](../manual/groups.md) and [Purchases](../manual/purchases.md),
  capture `ios-client-groups.png` with both the group and purchase
  actions. Add a large-text [Overview](../manual/overview.md) example
  with the full range and totals visible. Capture
  `ios-planned-attendees-large-text.png` with the complete heading for a
  dated pair and Cancel and Save visible.
- In [Attendance and notes](../manual/attendance.md) and
  [Groups](../manual/groups.md), capture `mac-group-attendance-conflict.png` and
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
  capture `ios-buy-and-apply-large-text.png` for a group-billed drop-in
  with the full heading and both actions visible.
- In [Purchases](../manual/purchases.md), verify the iPhone
  **Needs Attention** route to undoing a standalone **Review Payment**
  purchase. Capture `ios-undo-payment-purchase.png` with **Undo Purchase**
  in the Day schedule actions and a fake receipt.
- In [Purchases](../manual/purchases.md), add the route from iPhone group
  details to the conflict review for a group-owned receipt. Capture
  `mac-purchase-conflict.png` with the date and price choices, and
  `ios-purchase-conflict.png` with a deletion choice and the retained receipt.
  Capture `mac-purchase-shape-discount-conflict.png` with a smaller package
  and a fixed discount that exceeds its subtotal. Show the two valid totals.
- In [Set up SlotIt](../manual/practice-setup.md), capture
  `ios-pricing-reload.png` with the stale-draft message and Save disabled.
  Capture `ios-pricing-conflict.png` with two fake prices,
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
- In [Groups](../manual/groups.md), illustrate the roster review when
  concurrent additions exceed capacity. Capture `mac-group-roster-conflict.png` and
  `ios-group-roster-conflict.png` with both member lists and **Save Choice**.
  Capture `mac-group-name-conflict.png` and `ios-group-length-conflict.png`
  with fake choices and both **Save Choice** and **Skip for Now** visible.
  Capture `mac-group-disband-conflict.png` and `ios-group-disband-conflict.png`
  for a disband competing with an ownership transfer or member addition.
  Show both choices, the cutoff and an affected cancellation.
  Capture `mac-disband-unassigned-review.png` and `ios-disband-unassigned-review.png`
  with a remaining package and Save Choice disabled for Keep Disband.
  Capture `mac-disband-cutoff-conflict.png` with the two exact cutoff dates,
  the affected booked visit, and the choice blocked because the visit began.
- In [Groups](../manual/groups.md), explain when a disputed session assignment
  holds credit and blocks disbanding. Capture `mac-group-assignment-conflict.png`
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
- In [Groups](../manual/groups.md), capture `ios-recurring-end-date-review.png`
  with two fake dates and the Save action.
- In [Groups](../manual/groups.md), show recurring drop-in choices under
  **Review Calendar Changes** with different effective dates. Capture
  `mac-recurring-drop-in-cutoff-conflict.png` and
  `ios-recurring-drop-in-cutoff-conflict.png` with both dates and **Save Choice**.
- In [Attendance and notes](../manual/attendance.md), capture
  `mac-clear-cancellation-outcome.png` with the calendar menu and net
  session change, and `ios-review-cancellation-outcome.png` with the
  cancellation and exact session return in the review.
- In [Attendance and notes](../manual/attendance.md), capture
  `mac-clear-recorded-group-overlap.png` and
  `ios-clear-recorded-group-overlap.png`. Show the original session
  returning before the schedule review can move or cancel that visit.
- In [Purchases](../manual/purchases.md), show **Review Competing Credit
  Use** when two later visits used the same session returned by Clear.
  Capture `mac-reused-session-review.png` and `ios-reused-session-review.png`
  with both visits and the keep action. The settled assignment stays in place.
- In [Attendance and notes](../manual/attendance.md), capture
  `mac-keep-attendance-cleared.png` and `ios-keep-attendance-cleared.png`
  with the compared times and the choice visible.
- In [Attendance and notes](../manual/attendance.md), illustrate **Review
  Payment** for competing Buy & Apply, Upgrade, and No Charge decisions.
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
- When connected recurring guests enter the product build, illustrate the
  booked iPhone Day guest label in [Groups](../manual/groups.md). Capture
  `ios-synced-recurring-guest.png`
  with a fake solo booking and its planned guest.
- In [Groups](../manual/groups.md), capture `mac-attendee-field-conflict.png`
  and `ios-attendee-field-conflict.png` showing one disputed drop-in choice
  saved with another choice still open.
  Show how **Review Calendar Changes** handles competing recurring drop-in
  lengths. Capture `mac-recurring-attendee-length-review.png` and
  `ios-recurring-attendee-length-review.png` with both lengths and the payer.
- In [Set up SlotIt](../manual/practice-setup.md), capture
  `mac-billing-settings-review.png` and `ios-billing-settings-review.png`
  showing account defaults, a fake client and a booked visit as separate
  subjects. Include one disputed guest price with **Save Choice** visible.
- In [Backup](../manual/backup.md), capture
  `ios-files-restore-preview.png` showing the selected backup’s contents
  before restoring it to an empty copy of SlotIt.
- In [Set up SlotIt](../manual/practice-setup.md), capture `ios-connect-practice.png`
  showing the choice when both copies already exist.
- In [Backup](../manual/backup.md), capture
  `mac-shared-restore-preview.png` with the backup date, totals and bulk
  discard option. Capture `ios-restored-practice.png` showing the restored
  Calendar and top-left menu after the iPhone reconnects.
- In [Set up SlotIt](../manual/practice-setup.md), capture
  `ios-attendance-sync-hold.png` under **Settings → iCloud** with a pending
  change and a held move. Capture `ios-workspace-menu-large-text.png` for the
  workspace menu at large text.
- In [Backup](../manual/backup.md), capture
  `mac-icloud-replacement-preview.png` with a fake selected backup
  and `ios-preserved-work.png` with the recovery counts after replacement.
- In [Day Calendar](../manual/day-calendar.md), capture `mac-booking-conflict.png` and
  `ios-booking-conflict.png` to show where held times are reviewed. Include
  the complete iPhone title and both actions in the large-text capture.
  In [Clients and History](../manual/client-history.md), capture
  `mac-profile-conflict.png` and `ios-profile-conflict.png` with two distinct
  fake phone values under **Review Profile Conflict**. Show **Save Choice**
  and **Skip for Now**, and check that the saved name stays on the card
  after the phone settles. Capture `ios-profile-conflict-large-text.png`
  with the full heading, both options and both actions at the largest text size.
  Capture `mac-profile-reference-conflict.png` with a fake reference removed on one
  device and edited on the other, and `ios-profile-active-dates-conflict.png`
  with two sets of dates that cannot be combined.
  In [Attendance and notes](../manual/attendance.md), capture
  `mac-solo-attendance-conflict.png` and `ios-solo-attendance-conflict.png`
  with conflicting fake attended and no-show results for the same visit.
  Show the unchanged booking time and whether the selected outcome uses a
  prepaid session. Capture `ios-solo-attendance-conflict-large-text.png`
  with the full heading and both
  sheet controls.
- In [Attendance and notes](../manual/attendance.md), illustrate a fake
  comparison between **Linked receipt** and a transfer with its source and date.
  Capture `mac-attendance-funding-conflict.png` and `ios-attendance-funding-conflict.png`.
- In [Attendance and notes](../manual/attendance.md) and
  [Follow up on a visit](../manual/follow-up.md), capture
  `mac-drop-in-payment-conflict.png` and
  `ios-drop-in-payment-conflict.png` with **Keep Upgrade** showing the price
  difference and **Keep No Charge** as the other choice.
- In [Purchases](../manual/purchases.md), capture `mac-refund-conflict.png`
  and `ios-refund-conflict.png` showing **Review Refund Conflict** with
  fake receipts and prior refunds visible.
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
- In [Day Calendar](../manual/day-calendar.md), capture
  `mac-schedule-conflict.png` and `ios-schedule-conflict.png` showing the
  disputed choices and **Skip for Now** in **Review Calendar Changes**.

- In [Groups](../manual/groups.md), capture `mac-group-metadata-conflict.png`
  and `ios-group-metadata-conflict.png` showing a disputed name or duration
  and the return to the group editor.
- In [Groups](../manual/groups.md), capture `mac-group-ownership-conflict.png`
  and `ios-group-ownership-conflict.png` showing the transfer’s effective
  date and owner choices for the affected groups.

- In [Attendance and notes](../manual/attendance.md), capture
  `mac-billing-policy-conflict.png` and `ios-billing-policy-conflict.png`
  with fake alternatives and a second issue still open.

- In [Set up SlotIt](../manual/practice-setup.md), capture
  `ios-sync-issues.png` with both attention dots visible
  in the menu and one fake conflict ready to open. In
  [Clients and History](../manual/client-history.md), capture
  `ios-client-attention.png` showing the affected client’s dot. In
  [Set up SlotIt](../manual/practice-setup.md) and [Backup](../manual/backup.md),
  refresh `ios-practice-settings.png` to show **Backup & Restore** and
  **iCloud > Sync Now**. Frame the top-left menu in the connected Day and
  calendar periods pictures for [Day Calendar](../manual/day-calendar.md)
  and in `ios-overview.png` for [Overview](../manual/overview.md).
  In [Clients and History](../manual/client-history.md), add
  `ios-client-profile-navigation.png` with Menu at the upper left and the
  bottom pair visible on a client profile.
