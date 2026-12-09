# Project status

Updated 2026-12-09.

## Current focus

- The owner approved the Mac Day follow-up. The panel has one **Attendees**
  action and uses its checkboxes and the circle for attendance corrections.
  Visit details open even when attendance is unavailable. Avery’s affected
  toy visit reopened as its saved no-show after the fix. The Mac walkthrough
  checked a self-paying drop-in, a partial correction, a no-show, planning
  tomorrow’s roster, and opening notes on a paused visit. Six shared tests
  passed, including recovery after clearing drop-in attendance and keeping
  review for a competing later outcome. Opening Avery’s card at the bottom
  of Day scrolled the card and panel into view, including when the
  **Attendees** picker expanded. The Mac verification app is ready for
  owner feedback.

## Approved work

- The owner approved Day attendance on Mac and iPhone. The circle records
  the expected attendees directly for a straightforward visit. Open the
  visit to change who came or who pays, then use the same circle to save.
  The saved check reopens attendance for correction. On Mac with fake data,
  one click recorded a solo visit, the panel corrected it to a no-show, and
  the next card stayed aligned with its original time. A named drop-in’s
  self-pay choice survived reopening the visit and relaunching the app.
  Six focused shared tests passed for payer choices, cutoffs, stale
  previews, and duplicate charges. Four iPhone simulator checks covered
  one-tap solo attendance, no-show correction, a partial group and saved
  drop-in payer, attendance cutoffs, and drag with an occupied drop.
  The signed SlotIt Test build opened the compact sample calendar on the
  iPhone 13. Device Hub showed the attendance circle beside the visit
  menu. Tapping the group card opened the inline roster, and tapping a
  name enabled the save circle. The walkthrough left attendance untouched.
- The owner approved the compact Day and Client History pass on Mac and
  iPhone. History keeps the timing and shows repeat and lock icons by the
  date. **Charge Details** in the ellipsis menu holds forecasts and actual
  charge breakdowns. iPhone History shows actual session use inline and
  opens the full note from its icon. Day shows the payment-due icon beside
  the visit name, and iPhone Day shows open times on one line. The Mac
  verification build and signed iPhone 13 build opened the charge breakdown,
  full note, and early-attendance **Review Payment…** with fake data. The
  noon opening saved at its displayed time on both devices. At the same
  window or text size, Mac Scheduled fit 21 full rows instead of 19, iPhone
  Scheduled fit six instead of three, and iPhone Day fit seven visits and
  two openings instead of six visits and one opening. Mac Day fit five visits
  at the same timeline scale. Five focused shared tests and four iPhone UI
  tests passed, including the forecast sheet, return from Calendar, and
  early group payment. Day rows and the History forecast were readable at
  the largest simulator text size. Owner feedback on the compact layout is
  pending.
- The Mac meets the owner's daily-use needs. Continue approved iPhone
  parity work within the [product scope](product.md). Release 1 still
  requires owner declaration. Development data is disposable.
- TestFlight is the owner's update path on both platforms. The Mac and
  iPhone 0.1 (5) builds include the updated Help and are available to
  **Owner Verification**. The owner tried 0.1 (5) on both devices and
  confirmed the updated Help looks good. Production iCloud is approved
  for a private trial with fake records. External testing, public release,
  and further production schema promotion each need separate approval.
  [TestFlight procedure](building.md#testflight-updates)
- Use [SlotIt Test](building.md#try-the-shared-test-workspace) for signed
  checks with fake records. The existing signing team, Apple Account,
  and connected iPhone 13 are approved for routine verification. Ask
  before using a different account or device. `./iphone-test.sh` installs
  and opens SlotIt Test on the locally configured iPhone 13. Signed
  launches were checked with the usual and a disposable workspace.
- The owner tried **Web Links**, **Open Client**, and the **Menu → Clients**
  list shortcut in **SlotIt Test** on iPhone 13 and confirmed they look
  good.
- The owner confirmed same-day press-and-drag works well in **SlotIt Test**
  on iPhone 13. The gesture moves one occurrence at a time for unlocked
  visits without recorded attendance.
- The owner approved keeping one practice clock and showing a time-zone note
  only on Calendar when the device uses a different zone. Both apps use
  **Times in …** in the calendar header. Both bundled Help editions cover
  the note and show the current attendance and prepaid-session reviews.

## Verification that affects current work

- On the iPhone 13, **Needs Attention** wraps at the largest accessibility
  text size. Switching to **Scheduled** and back worked at that size, and
  the History picker stayed on one line at the phone's original text size.
- Routine command-line builds use the [managed build cache](building.md#build-storage).
  Its 20 GiB budget covers rebuildable output and excludes release archives,
  debug symbols, and backup exports.
- Signed peers have verified booking and note delivery, repeat conversion
  both ways, local-first iPhone setup, Mac-led restore, and Start Over
  cancellation and interrupted erase recovery. Earlier signed workflows
  include profile field review, competing bookings, a transfer spent
  on the peer, and a new edit after restore. **Sync Now** worked on Mac.
  Passive delivery timing still needs a dedicated check.
- **Track payments** and early attendance have app and shared checks.
  Verify delivery on the matching signed installs before relying on them.
- **Review Payment** is available once attendance is saved and payment is due.
  The local Mac walkthrough, iPhone simulator, and shared tests cover
  settling a group visit before its scheduled end. Verify this workflow on
  matching current TestFlight installs. The earlier purchase Undo walkthrough
  stopped at menu navigation after opening payment review.
- Signed Mac and iPhone 13 verification showed a one-off note on the first
  repeat before the one-off started or attendance was saved. Two edits to
  that note appeared in **Review Sync Issues** on both devices after the
  iPhone reconnected from simulated offline. The choice saved on iPhone
  cleared the issue on both, and Mac showed the chosen text after **Sync Now**.
- The signed Mac stopped at account verification on cold launch with its
  iCloud transport simulated offline. Account switching, mixed builds,
  passive and cellular timing, a peer returning during restore, and
  lost-initiator recovery still need signed release evidence. See the
  [signed checks](sync.md#signed-release-checks) and
  [release checklist](building.md#release-readiness).
- The iPhone simulator checked **Menu → Clients** from a card, History,
  and Calendar, **Open Client** from solo and group visits with Back to
  the visit, and a saved link opening in the browser from Day. The shared
  profile test delivered a web reference in both directions. Delivery of
  a Mac-saved link through iCloud to iPhone Day remains unverified.
- The simulator checked a quick swipe, an occupied drop, a same-day move
  and Undo, and moving a projected repeat without moving the next week's
  occurrence. **Edit Visit…**, Undo and Redo, and Day actions at the
  largest text size also passed. Shared checks passed for overlap
  protection, occurrence identity, and Undo.
- With fake data and simulated device zones, the Mac calendar showed the
  note only when the clocks differed. **Today** and an 8 a.m. booking kept
  the practice date and time. New Appointment and Block Time used plain
  time labels. On iPhone Simulator, the calendar note passed in all four
  calendar views, stayed out of the visit editor, and disappeared when the
  clocks matched. Booking time and no-show eligibility checks passed.
  The signed **SlotIt Test** build showed the note in Day on iPhone 13
  with a disposable Eastern Time practice.

## Open decisions

- Connected restore currently requires the same SlotIt data ID. Decide
  whether to allow an explicit replacement from a verified backup with a
  different ID. Decide which earlier backup versions to support and the
  export format for work preserved after replacement.
- Agree on acceptable sync delay and the supported iPhone hardware range
  when reviewing release results.
