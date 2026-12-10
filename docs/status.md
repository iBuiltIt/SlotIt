# Project status

Updated 2026-12-10.

## Current focus

- **Show Later Repeats** appears on Mac and iPhone **Scheduled** and **All
  Sessions** only when the next 90 days would add a repeating time that is
  not already listed. A client with no continuing schedule, such as one
  cancelled appointment, does not see it. **Needs Attention** does not show
  it. The first 90 days of unbooked repeats still load there. The store
  test checked a weekly schedule, a single booking, and a searched date.
  The simulator hid the button for a one-off visit, then showed it for a
  weekly appointment and added March 4 when tapped.
- iPhone History shows **Restore Visit** for a skipped standing visit and
  **Restore Booking** for an individually cancelled booking, using the same
  rules as the Mac. A History row hides **…** when that menu would be empty.
  The iPhone History chapter names both actions. The simulator restored a
  skipped repeat and a cancelled booking from **Skipped and Cancelled**.
- The Mac title bar keeps **Create client**, **New Appointment**, and **Block Time**
  on every workspace screen. They stay visible on Calendar. On Clients,
  Overview, and the other screens they stay invisible, so the traffic lights,
  **SlotIt**, and **Back** and **Forward** do not move. **Skipped Blackouts**
  still appears only on a Day that has one. The verification build walked
  Overview, Clients, and Calendar with repeated clicks on the same **Back**
  spot, and Calendar, Clients, and Overview with repeated clicks on the same
  **Forward** spot. **Block Time** opened and **Cancel** closed it. That
  window had no clients.
- **Attendees** stays available after attendance is saved, on the Mac and
  the iPhone, in Day and in History. The booked person is a toggle. Turning
  **Attendance recorded** off and saving clears the outcome and returns the
  session. Other Attendees stays hidden until attendance is recorded. Saving
  a different roster changes only that date and applies the session that
  fits. The store test replaced Stefan with Jack, returned the session, and
  left the visit needing payment, then cleared it. `./run-test.sh` and
  `./iphone-test.sh` built and opened the apps. Clicking a visit opens its
  card, and **Attendees** is on that card once the visit can be recorded or
  already has attendance. A screen walkthrough is still open.
- The session list on Mac and iPhone keeps the **…** menu and uses one
  order: **Attendance**, **Review Payment**, conflict reviews, schedule
  actions, **Add Note** or **Edit Note**, then **Sleep Until** or **Wake
  Now**. Items appear only when they apply. **Charge Details** and **Show
  in Calendar** are no longer in the menu. **Attendance** opens a dialog
  titled **Attendance**. A **$** on a charged row, and on a scheduled row
  with an expected charge, opens the charge breakdown. It is separate from
  the **$!** payment-due mark. On Mac, hovering **Yes** under **Charged**
  still shows that breakdown, and double-clicking a row opens the day. On
  iPhone, tapping the row still opens the day. `./run-test.sh` and
  `./iphone-test.sh` built and opened the apps. A screen walkthrough of
  the menu and the **$** is still open.
- Calendar and Overview share one client filter on Mac and iPhone. The
  filter button lists active clients. Selected names turn blue, and search
  narrows that list by name or nickname. Closing the list limits Day, Week,
  Month, and Overview to those clients. The choice lasts while moving among
  Day, Week, Month, Year, and Overview in the same session. Clear removes
  it at once. A group visit stays when any selected client is in the group
  and counts once. Blackouts stay visible. Year has no visit names, so the
  grid is unchanged. On iPhone the clear button sits to the left of the
  filter so the filter stays put. On Mac the clear button stays to the
  right. Three shared tests passed. The Mac verification build succeeded,
  and SlotIt Test was installed on the iPhone 13. A screen walkthrough is
  still open.
- Mac Week has **Remove This Visit…** in the visit’s right-click menu.
  iPhone Week and Month have a minus button on eligible future visits.
  The Mac verification build showed the menu item and confirmed and
  undid Friday’s removal in place through the card’s accessibility action.
  Signed SlotIt Test on iPhone 13 removed and restored Friday’s booking
  in Week and the December 24 repeat in Month. December 31 stayed scheduled.
  The simulator passed removal and Undo for a one-time booking, a booked
  repeat, and an unbooked repeat while staying in the calendar view.
- On iPhone, the Day card’s clock icon opens the previous visit note in
  one tap. **Attendees** has search, **Guest**, and eligible clients under
  **Other Attendees**. Signed SlotIt Test on iPhone 13 opened Avery’s
  previous note directly and added a guest and a named client to the same
  roster draft. The **Attendees** header stays above the scrolling roster.
  On iPhone 13, **Cancel** and **Save** stayed visible from the top to the
  bottom of a longer draft, and **Cancel** worked from the bottom. Added
  guests and named clients use compact rows. On iPhone 13, the payer symbol
  toggled on the named client’s row and a credit shortfall appeared when
  applicable. Simulator verified the note on the first repeat, both header
  buttons with the keyboard open and after scrolling, and saved and reopened
  the guest, named client, and payer choice.
- Day shows matching session counts beside the payer controls. On Mac and
  signed SlotIt Test on iPhone 13, Avery showed `7×1` with Avery checked
  and `0×2` after checking Robin in the same group. On iPhone, **View**
  now opens the chosen client after viewing another profile. The signed
  walkthrough opened Robin, returned to Day, opened Sam from Sam’s visit,
  and went back to that visit. The shared payer correction and iPhone
  Day group UI checks passed with the headcount and profile changes.
  iPhone also shows the scheduled balance on the card and keeps the History
  scroll without highlighting the row. The History UI check passed in
  Simulator, and Sam’s 3 p.m. Needs Attention entry scrolled back to the
  open Day visit without highlighting in the signed build. The card count
  wraps for some longer time ranges on iPhone 13.
- Day on both platforms has one **Attendees** action and uses its checkboxes
  and the circle for corrections. Visit details open when attendance is
  unavailable. The `$!` and `$` payer toggle and the attendance checkbox
  align with the attendee’s name. Both states were checked on Mac and in
  SlotIt Test on iPhone 13. The iPhone group UI test also checked alignment
  and that the payer choice survived saving and reopening.
  The Mac walkthrough checked no-show recovery, notes on a paused visit,
  and scrolling when the panel opens or grows. Six shared tests covered
  recovery after clearing drop-in attendance and review for competing
  outcomes. In signed SlotIt Test on iPhone 13, a visit near the bottom
  scrolled into view, a group panel stayed visible when a drop-in was added,
  and the circle saved the partial roster and payer. **Attendees** on a
  future visit opened its roster without recording attendance.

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
