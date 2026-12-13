# Project status

Updated 2026-12-12.

## Current focus

- The owner approved restoring **Open Client** on unbooked solo repeats
  in Mac Day. With zero sessions left and a named drop-in, the Mac
  verification build opened the scheduled client’s card from the right-click
  menu and reached **Buy Sessions**. A group repeat opened its owner’s card.
  **Back** returned to each visit. The accessibility action also opened
  the right client for a booked visit. The signed Mac SlotIt Test was
  launched for the owner’s walkthrough.
- The owner approved using the client’s default session length in iPhone
  **New Visit** and **New Standing Appointment**. Choosing a client sets
  **Duration** to the saved length or 60 minutes if unset. The simulator
  checked switching clients, saving a 90-minute visit, and replacing the
  same 90-minute default with 45 minutes for a standing appointment.
  The updated SlotIt Test is installed on iPhone 13. The owner’s
  walkthrough is pending.
- The owner approved the iPhone plan editor. **Session Prices** shows
  one editable total for each group size under each duration. Plans with
  more than 12 price fields open the first duration only. Tap a duration
  to show or hide its prices when there are several. The simulator saved
  and reopened two durations with paid, free, and blank prices. It also
  replaced a solo price at the largest text size. The updated SlotIt Test
  is installed on iPhone 13. The owner’s walkthrough is pending.
  The [Help backlog](help.md#open-help-work) covers the new layout.
- The owner approved selecting the full value on focus in iPhone number and
  decimal keypad fields. This covers visit and default session lengths,
  recurring attendee counts, prepaid session quantities, and pricing.
  The simulator used the number keypad to replace a 60-minute visit with
  45 minutes, then checked Save, Undo, and Redo. The purchase correction
  and transfer check passed. Buy Sessions replaced the quantity and price,
  then recalculated the subtotal at standard and largest text sizes.
  Record Purchase accepted a price and discount at standard text size.
  Its end-to-end simulator checks still stop at the attendance or purchase
  controls.
- Day, Week, and Month use purple for repeating visits and blue for one-time
  visits on Mac and iPhone. Coloured repeats show their arrows when
  **Differentiate Without Color** is on. The Mac verification build showed
  the same room for the client name on both types of visit in a narrow Week.
  Mac accessibility labels and two iPhone simulator tests covered recurrence
  in Day, Week, and Month. On the iPhone simulator, turning on the setting
  brought the arrows back in Day and Month while the recurrence label stayed
  available. The owner’s walkthrough is pending.
- Mac Day sizes **Booking conflicts** to the visible rows and scrolls when
  the list exceeds its height limit. The Mac verification build showed a
  compact single conflict, opened the last of eight after scrolling, and
  shrank the banner again when the client filter left one match.
- The owner approved the Mac profile date controls. Empty **Birthday** and
  **Start date** show **Choose Date…**. A set field shows its date and
  **Clear**. The date button opens the native calendar in a borderless
  window. The local Mac walkthrough checked mouse and keyboard selection,
  moving by year, dismissal without a change, and saving and reopening
  both set and cleared dates. The owner’s walkthrough is pending.
- Day and Week name an active client’s birthday on that date whenever the
  date is open, including people who also have a visit. The visit shows a
  gift as well. Month shows the gift on the date, and opening the day shows
  the names. The Clients list shows the gift only on the birthday, beside
  any red attention dot. February 29 is observed on March 1 when the year
  has no February 29. The mark follows the calendar’s client filter and who
  is active on that date. It is not a Needs Attention issue. The shared
  check covers the date match, the leap-day rule, active clients, the
  filter, and a visit versus no visit. The owner has not tried the revised
  calendar on a device yet.
- Mac and iPhone calendars no longer name a time zone. A visit stays at the
  clock time it was booked when the device zone changes. Both Help editions
  explain that a meeting stays at the booked time when you travel. The
  refreshed calendar pictures show the current header.
- A saved Day visit keeps the names of people who were marked present and are
  not already in the visit name. Mac shows **Drop-in:** and the same **+N**
  count. iPhone shows **Other attendees:**. A planned person who was marked
  absent stays off that line. An unnamed guest stays **Guest**. A drop-in
  who still needs to pay for their own session keeps **$!**. The attendance
  circle and its count are unchanged. The shared check covers a saved extra
  person, a planned person who did not come, and a covered or complimentary
  drop-in.
- The Mac group card keeps the owner and the group’s saved session length on
  one row: semibold **Owner:**, the name, **Transfer** or **Choose Owner**,
  then **Default session length:** and the minutes. A disbanded group uses
  the same row. A new appointment still uses that saved length.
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
- **Attendees** stays available after attendance is saved on both platforms.
  On Mac, the current Day circle records the expected roster from a closed
  card. Right-click a booked visit for the **Attendees** sheet. On iPhone,
  open the Day card for inline attendance, payer choice, and matching session
  counts. Tap the saved mark to reopen that panel. Both History menus open
  **Attendees**. Turning **Attendance recorded** off and saving clears the
  outcome and returns the session. Saving a different roster applies only
  to that date. The store test covered a changed roster, returned credit,
  payment due, and clearing attendance.
- History uses **…** for **Attendees**, **Review Payment**, conflict reviews,
  schedule actions, notes, and reminders when available. Click or tap **$**
  for a recorded charge or scheduled forecast. **$!** marks payment due.
  Mac still has the **Yes** hover and opens Day on double-click. iPhone
  opens Day on tap. The manual pass captured Mac All Sessions with charged
  and unpaid rows and iPhone Needs Attention after returning from Day.
- Calendar and Overview share one client filter on Mac and iPhone. The
  filter button lists active clients. Selected names turn blue, and search
  narrows that list by name or nickname. Closing the list limits Day, Week,
  Month, and Overview to those clients. The choice lasts while moving among
  Day, Week, Month, Year, and Overview in the same session. Clear removes
  it at once. A group visit stays when any selected client is in the group
  and counts once. Blackouts stay visible. Year has no visit names, so the
  grid is unchanged. On iPhone the clear button sits to the left of the
  filter so the filter stays put. On Mac the clear button stays to the
  right. Three shared tests passed. The manual pass captured a filtered
  Mac Week and iPhone Overview using fake data. The broader screen
  walkthrough is still open.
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
- Previously signed Day checks covered headcount and payer choice, the iPhone
  **View** link returning to the selected visit, and returning to the same
  scroll position in iPhone History. On iPhone 13 some longer time ranges
  still wrap when the balance is shown. Shared checks covered recovery after
  clearing drop-in attendance and review for competing outcomes.
- Both Help editions explain the appointment colours and
  **Differentiate Without Color**. The moved visit caption and twelve
  illustrations show the current cards with fake appointments.

## Approved work

- The owner approved Day attendance and the compact Day and Client History
  layouts on Mac and iPhone. Prior verification covered early attendance,
  no-show correction, partial groups, drop-in payer choices, the charge
  forecast, and returning from Calendar. Owner feedback on the compact
  layout is pending.
- The Mac meets the owner's daily-use needs. Continue approved iPhone
  parity work within the [product scope](product.md). Release 1 still
  requires owner declaration. Development data is disposable.
- TestFlight 0.1 (6) is available to **Owner Verification** on Mac and
  iPhone. Both archives include the updated Help and were signed for
  production iCloud. The Mac archive includes Apple silicon and Intel.
  The walkthrough on the matching TestFlight installs is pending. Both
  builds are waiting for TestFlight App Review for the two approved
  **External Testers**, with automatic invitations on approval. Use fake
  records in this private trial. Public release and further production
  schema promotion each need separate approval.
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
- The owner decided SlotIt does not name a time zone. Mac and iPhone no
  longer show **Times in …**. A visit stays at the clock time it was booked
  when the device zone changes, including while traveling.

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
- On iPhone Simulator, Day, Week, Month, Year, and the visit editor showed
  no time-zone label. A booked visit kept the same label after relaunch in
  another device zone. The Mac verification build compiled with the
  calendar note removed.

## Open decisions

- Connected restore currently requires the same SlotIt data ID. Decide
  whether to allow an explicit replacement from a verified backup with a
  different ID. Decide which earlier backup versions to support and the
  export format for work preserved after replacement.
- Agree on acceptable sync delay and the supported iPhone hardware range
  when reviewing release results.
