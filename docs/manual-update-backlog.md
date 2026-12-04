# Manual update backlog

Use this list for work still needed in bundled Help. Add an item under
**Open items** when a user-visible change affects a chapter. For an outdated
screenshot, name the chapter and the file in `manual/images/`, and describe
what the replacement should show. Remove the item once the revised steps
and pictures have been checked in bundled Help. Follow the
[manual build and check process](help.md#build-and-check).

## Open items

- Add iPhone steps to [Day Calendar](../manual/day-calendar.md) for booking
  a visit from **Available** or **Add**, choosing a client, and changing
  the date, start time, or duration after an overlap. Add
  `ios-day-calendar-sample.png` showing Day with a booked visit and available
  time, and `ios-new-visit.png` showing the visit editor. Show the
  Day, Week, Month, and Year selector. Add `ios-calendar-periods.png`
  showing the Month day preview with its route to Day. Include a repeating
  visit with its status icon on the right and its name and time aligned on
  the left. Use fake clients.
  Show the date and arrows on separate rows in a large-text example. Use a
  date other than Today to show the practice time zone above the schedule
  when it differs from the phone. The Mac pictures still show the Mac workflow.
- Add iPhone steps to [Day Calendar](../manual/day-calendar.md) for a
  repeating visit, its time lock, and the Day schedule actions. Show how
  to skip and restore the same occurrence. Add `ios-move-visit.png` and
  `ios-schedule-actions.png` showing the time editor, Undo/Redo, and
  **Skipped Repeats** in the schedule menu. Capture
  `ios-repeating-schedule-review.png` with the full heading, both actions,
  and the booked-visit preservation message.
- Add the iPhone blackout steps to [Day Calendar](../manual/day-calendar.md).
  Capture `ios-blackout-review.png` with an affected fake booking and
  `ios-blackout-cancel.png` with **Cancel Without Charge?**, the client,
  and both actions. Keep `blackout-review.png` for the Mac workflow.
- Add iPhone steps to [Clients and History](../manual/client-history.md) for
  searching Active and Archived, distinguishing people with the same name,
  saving or discarding a draft, and opening a dated visit from History.
  Add `ios-clients-history.png` showing the filter and a visit that opens Day.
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
- When moved-visit review enters the product build, show how to open
  **Review Moved Visit** from Day in [Attendance and notes](../manual/attendance.md).
  Capture `mac-moved-visit-review.png` with the new time, original time,
  outcome and charge, and `ios-moved-visit-review.png` with scrollable details
  and the actions visible at large text.
- When note comparison enters the product build, add the **Compare Note
  Versions** route to [Attendance and notes](../manual/attendance.md).
  Show how to save a reviewed version or clear. Capture
  `ios-note-comparison.png` with a fake edit and a cleared note. For a large
  text example, capture the scrolled choices with **Done** and **Save** visible.
- Add iPhone steps to [Groups](../manual/groups.md), [Purchases](../manual/purchases.md),
  and [Overview](../manual/overview.md). Capture `ios-client-groups.png`
  for the group and purchase actions, `ios-group-attendance.png` for
  reviewing payer and credit, and `ios-overview-visit.png` for opening a
  visit from the selected subtotal and returning to it. Include a large-text
  Overview example with the full range and totals visible. Capture
  `ios-planned-attendees-large-text.png` with the complete heading for a
  dated pair and Cancel and Save visible.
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
- When connected pricing enters the product build, add the iPhone
  **Settings > Pricing** save and undo steps to [Purchases](../manual/purchases.md).
  Capture `ios-pricing-reload.png` with the stale-draft message and Save disabled.
  Show how to compare and keep one complete version when both devices have
  saved different pricing. Capture `ios-pricing-conflict.png` with a fake
  price difference and the Keep action.
- When recurring end-date review enters the product build, add its route to
  [Groups](../manual/groups.md). Capture `ios-recurring-end-date-review.png`
  with two fake dates and the Save action. Explain that planned visits from
  the chosen date onward omit the attendee.
- When connected recurring guests enter the product build, add the Mac
  **Planned Attendees** route and the booked iPhone Day guest label to
  [Groups](../manual/groups.md). Capture `ios-synced-recurring-guest.png`
  with a fake solo booking and its planned guest.
- Add iPhone steps to [Practice setup](../manual/practice-setup.md) and
  [Backup](../manual/backup.md). Capture `ios-practice-setup.png` for
  creating a local practice and `ios-files-restore-preview.png` for choosing
  a backup and reviewing it before restoring to the empty practice. Capture
  `ios-practice-settings.png` with the iPhone Settings entry to Practice Backup.
- When iPhone-first iCloud setup enters the product build, add the **Connect
  to iCloud** route and how an empty Mac finds the practice to
  [Practice setup](../manual/practice-setup.md). Capture `ios-connect-practice.png`
  showing the choice when both copies already exist.
- Explain the update required sync message in [Practice setup](../manual/practice-setup.md)
  when iCloud sync enters the product build. Show how to resume syncing
  after updating while previously saved edits remain on the device.
- In the same iCloud Help pass, explain the footer when a saved move waits
  for its attendance record. Show a fake Day with an ordinary pending
  change alongside one held move in `ios-attendance-sync-hold.png`.
  At large text, capture `ios-calendar-sync-footer.png` with the last
  Month row and the sync controls both visible.
- When iCloud replacement enters the product build, add the Mac review
  and verified current-practice export steps to [Backup](../manual/backup.md).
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
  both options and both actions at the largest text size.
  Capture `mac-solo-attendance-conflict.png` and
  `ios-solo-attendance-conflict.png` with conflicting fake attended and
  no-show results for the same visit. Show how the owner opens the review
  from Day and keeps one outcome while the booked time stays the same.
  Show whether the selected outcome uses a prepaid session. Capture both
  `ios-solo-attendance-conflict.png` and
  `ios-solo-attendance-conflict-large-text.png` with the full heading and both
  sheet controls.
- Add **Review Refund Conflict** to [Purchases](../manual/purchases.md).
  Show how to keep a recorded refund within the available sessions and find
  refunds already applied. Capture `mac-refund-conflict.png` and
  `ios-refund-conflict.png` showing the review with fake receipts.
- When the shared prepaid-session review enters the product build, show
  **Review Prepaid Session…** from either visit and how to open payment
  review for the released visit in [Purchases](../manual/purchases.md).
  Capture `mac-prepaid-session-review.png` and
  `ios-prepaid-session-review.png` with both fake visits and the payment
  outcome for each. Include the distinct recorded visit time.
- In [Quick reference](../manual/quick-reference.md#get-to-the-right-place),
  add **SlotIt > About SlotIt** as the route to copying version information
  and reading the terms, full Unlicense, and third-party notices. The existing
  Navigate menu picture still matches its menu.
