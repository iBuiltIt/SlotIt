# Project status

Updated 2026-12-18.

## Current focus

- The owner wants to run the whole practice from either device and approved
  the changes to attendance, payments, notes, recovery, calendar visits,
  group finances and client files. The owner also approved the performance
  improvements, shared payment descriptions and pricing validation, a limit
  of 100 people per session in pricing settings, removal of unused code
  and retirement of **Share Pricing Settings**.
- The owner requires [iCloud and one Apple Account per device](product.md#apple-account-and-icloud).
  Use the same account on both devices. Setup and recovery require an
  online connection. A verified practice should reopen offline. Sign-out
  or an account change must preserve the practice and lock access until
  the original account returns. The [shared sign-in path](../Apps/SlotItDevelopment/DevelopmentSyncHost.swift)
  saves the first verified account before offering setup on either device.
  A single build 6 selection keeps its location without a Drive token.
  Multiple saved iPhone account selections block opening and setup.
  Signed development checks on Mac and iPhone 13 rejected a simulated
  different owner. On Mac, the mismatch blocked setup even on retry.
  The original account resumed interrupted setup, synced and reopened
  the practice after relaunch.
  All 18 focused settings, identity and connectivity tests passed.
  Actual sign-out and switching Apple Accounts still need separate
  owner approval.
- The full Swift suite passed after the reconnection and iPhone account
  changes, before the Mac account fix.
  The separate 576-visit check and both peer acceptance batches
  (107 compatible and 176 conflict tests) passed before reconnection work.
  Use fake records and development iCloud for device checks.
- Both apps allow **Sync Now** after an offline launch and retry while
  active. If iCloud Drive supplies no identity token, open online once
  with the updated build to save the verified account. Offline reopening
  then requires CloudKit to return the same user ID.
- Signed iPhone 13 and Mac checks each reopened a fake booking and
  attendance offline with two pending changes. Both sent the edits
  automatically after reconnecting.
- The Mac now locks on account notifications and separately reverifies
  an interrupted practice. Both apps verify outstanding receipts after
  automatic sends and retry sendable changes while active. Signed Mac checks
  recovered after two successive account notifications, stayed locked
  while proof was unavailable and recovered a withheld receipt.
- The signed Mac stayed open through a measured 138 seconds with no
  IPv4 or IPv6 route. It remained editable and saved a fake booking
  and charge while the iPhone 13 still showed the original balance.
  With SlotIt Test in the background after reconnection, the Mac
  reached zero pending within 28 seconds. Before the iPhone fallback,
  the open iPhone received the same booking ID about 9 minutes
  10 seconds after reconnection.
  Both showed one of two sessions left and zero pending without
  **Sync Now**, reactivation or relaunch. This disconnect did not
  trigger another account lock.
- An open, verified iPhone practice now checks its two zones for missed
  changes about once a minute while idle. CloudKit still schedules
  automatic delivery. The earlier trace could not distinguish a delayed
  notification from a delayed fetch. On the signed iPhone 13 with
  automatic scheduling temporarily disabled, the fallback applied a
  matching Mac booking 55 seconds after the Mac cleared its outbox.
  With scheduling enabled, two bookings arrived 13 and 3 seconds after
  the Mac saves. An empty check left the last verified fetch time and
  calendar revision unchanged. All 38 focused tests and both unsigned
  customer Release builds passed, including Apple silicon and Intel on
  Mac. The interval is a working default. Delivery timing still needs
  release checks.
- **Save Pricing** queues changes automatically. The signed Mac saved a
  $84.25 rate in a disposable development iCloud workspace. After automatic
  sync, a fresh Mac copy downloaded that rate and **Sync Now** completed.
  Both apps built in local and connected development configurations.
  All 52 focused tests passed, including initial pricing, interrupted saves,
  Undo, Redo, retries and profiles waiting for pricing. Two-device delivery
  used fake transport in this check.
- iPhone History opens **Attendees** directly. The unused attendance route
  and ledger helpers are gone. Three simulator tests passed, including
  a payer change, cancelling **Apply Prepaid Session**, keeping then
  deleting a visit and recording a no-show. All 24 focused Swift tests
  passed. Both apps built in local and connected development configurations.
  The connected builds were compile checks only.
- Mac and iPhone share the pricing draft and number parser. Both apps
  built. The Mac verification build and iPhone simulator rejected 500000
  and warned before removing prices. Mac accepted 100 and kept paid,
  blank and free rates distinct after relaunch. Three simulator checks
  passed, including saving a reduction and editing at the largest text
  size. All 54 focused Swift tests passed, including localized input,
  stale saves, replay and Undo of a reduction from 101 to 100.
- Mac and iPhone share the seven History issue labels and payment
  descriptions. **Review Payment** shows the original charged length when
  a moved visit keeps a different session. The iPhone confirmation describes
  the action separately from the credit available in the review. Both
  apps built and 26 focused shared tests passed. Mac showed the available
  credit in the local review. The iPhone simulator confirmed that cancelling
  **Apply Prepaid Session** leaves **Needs Payment** in History.
- The owner approved the payment follow-up. Both apps recheck the visit
  when recording a purchase and distinguish a saved receipt from a failed
  application. The ordinary direct prepaid conflict test settled the
  released visit with a new session and preserved both charges after
  replay and restore. In the Mac verification app the transferred session
  stayed with the selected client and a new purchase settled the other visit.
  All 48 focused Swift tests passed, including interrupted saves, exact
  retries and a stale purchase form. Both apps built. The iPhone simulator
  settled a group payment and cancelled a separate application. Sync
  checks used fake transport, with no new signed device evidence.
- **Protected prepaid history.** The trial typed direct conflict still
  leaves the released visit unpaid. The Mac and iPhone simulator showed
  the hold in **Review Payment** without offering a purchase or application.
  Supporting payment here
  requires replay and backup support for a successor to the exact
  [typed choice](../Packages/SlotItStore/Sync/PracticeDirectPrepaidChoiceWireEvidence.swift).
  Check Purchase History for any earlier receipt before buying again.
- Mac and iPhone show progress while preparing a backup, verifying the
  saved copy and checking a file for restore. In a Mac release benchmark
  with 576 bookings, the longest gap between main-thread updates during
  those operations fell from 1,155 to 21 ms. Mac verified local round
  trips with 576 and 1,800 bookings. The iPhone simulator cancelled in
  Files, retried, saved with **Keep Both**, verified the copy and cancelled
  its preview in a fresh workspace. All 157 focused shared tests passed,
  including cancellation after file verification, changed destinations,
  damaged files and interrupted restore. The connected Mac sheet compiled.
  The new progress indicators still need a signed device walkthrough.
- iPhone Day, Week and Month read the standing schedule once per load,
  including paused repeats and repeat markers for bookings. In a release
  benchmark on Mac with 30 fake clients, 36 standing slots and 576 past
  visits, Month fell from 346 queries to 18 and from 196 to 33 ms
  (median of nine warm reads). Week also used 18 queries and Day used 21.
  The calendar rows matched. Physical iPhone timings remain unmeasured.
  Both apps built and 73 focused shared tests passed, including a check
  that a month of repeats uses the same number of database statements as
  a day. Three simulator tests covered clock changes, overnight visits,
  repeat markers, removal and Undo.
- iPhone Day reads attendance, planned attendees, payment tracking
  and balances together. Four simulator tests covered a solo charge
  and correction, tracking off, a group using its last session and
  a drop-in paying separately. A temporary simulator check made the
  ledger and then the attendee plan unreadable in a fake practice with
  a note and a blackout. The visit stayed visible without a balance or
  attendance circle. **Try Again** restored both with one session left.
  All 25 focused shared tests passed.
- Mac Day and History no longer request bulk attendance correction
  previews. In the local Mac verification build, Day applied a prepaid
  session and resolved a separate attendance conflict as a no-show.
  Clearing another visit in Day, then recording and clearing it again
  in History, left one charge and three of four sessions available.
  Both app builds and both focused shared test runs passed.
- On iPhone, use **Edit Profile → Add File…** or **Locate File…** on the
  client card. Tap a label to preview the document. The simulator picked
  a file in **On My iPhone** for an existing link and a new one, recovered
  the draft after termination, saved and previewed both after relaunch.
  It also checked cancellation, an unreadable bookmark, renaming a link
  and removing another without losing access to the first. In a temporary
  signed development iCloud check, Mac and iPhone 13 each received the
  other’s reference without its permission. Both links on iPhone still
  opened the phone’s local test document after a Mac label change.
  Choosing an iCloud Drive document in Files on hardware remains unverified.
  All 14 focused shared tests passed, including local relink, undo,
  interrupted saves, backup restore and two-way profile delivery.
  The normal SlotIt Test builds launched on Mac and iPhone 13.
- On iPhone, open a member’s **Groups** or **Past Groups** to find
  **Group Purchase History** and **Review Overage…** or **Overage History…**.
  With tracking off, the simulator rejected reducing a fully assigned
  receipt, saved a new price on retry, settled one visit and waived
  another, then showed both adjustments for the disbanded group.
  **Edit Purchase** keeps **Cancel** and **Save** above the scrolling
  form while the keypad is open. The personal correction and transfer
  simulator check also passed. A temporary signed check used the store
  actions in an isolated development iCloud workspace.
  Mac received the iPhone 13 date correction and iPhone received the Mac
  price correction on the same receipt. All three sessions stayed assigned.
  All 27 focused shared tests passed, including a disputed and settled
  receipt together after disbanding, a paid upgrade and interrupted saves.
- Mac and iPhone show overnight repeats on both dates, offer a move or
  skip for **Needs a new time** and use the booked time in Attendees.
  The Mac walkthrough and two iPhone simulator tests covered Day, Week,
  Month, a month boundary, the spring clock change, Skip, Undo and
  differing device and practice zones. Mac also saved a replacement time.
  All 45 focused shared tests passed, including replay, conflict holds
  and backup restore. Matching SlotIt Test builds launched on Mac and
  iPhone 13 for the owner's walkthrough. Update both devices before
  skipping a missing clock time. In development iCloud a signed Mac
  built from the build 6 sources reported an unreadable change for the
  iPhone’s `skipMissingTime`. Updating the Mac recovered the skip and
  matched both IDs and all four credits without resetting the practice.
- iPhone Day offers **Book This Visit** and **Lock Time** in the **…**
  menu for eligible unbooked repeats. Two simulator tests checked both
  actions on the second solo and group visits, Undo, Redo and the next
  unbooked repeat. All 12 focused shared tests passed, including keeping
  bookings after a schedule edit and rejecting a changed or blocked repeat.
- Both devices offer **Review Sync Issues → Preserved Work…** after
  replacement. The list requires online Apple Account verification.
  In separate signed development workspaces, both identified a move,
  attendance and a two-line draft. The Mac exported the text, reopened
  the list after relaunch, kept it on cancellation and cleared it on
  confirmed discard. A temporary iPhone 13 check verified the export
  contents and discarded the reviewed work. A newer client remained
  pending and then synced. All 44 focused tests passed, including
  changed archive contents, multiple moves and interrupted discard.
  Check the Files picker and confirmation UI directly on iPhone.
  Some other edits show only their type and ID.
- Fresh Mac and iPhone setup can recover an interrupted replacement on
  the original Apple Account. Signed development checks used four isolated
  workspaces with no local copy or initiating journal on the recovering
  device. Mac cancelled an incomplete upload and iPhone cancelled a
  complete staged upload. Each reopened generation 1 with one booking
  and six sessions. After Cutover each finished generation 2 with one
  booking and four sessions. A new client left no pending edit in each
  case and survived iPhone relaunch after Cutover. Mac checks used the
  setup controls. Temporary iPhone checks called the screen’s actions
  directly. Check the iPhone confirmation UI and repeat after prior-zone
  retirement on signed hardware. All 63 focused tests passed.
- On signed iPhone 13, **Settings → Backup & Restore** verified a
  backup saved in **On My iPhone** after cancelling and retrying the
  export. The preview opened with discard off. Cancelling confirmation
  kept the preview. **Restore on All Devices** then completed. Relaunch
  showed the original booking ID and no pending changes. A separate
  signed check rejected a damaged file and restored after a later client
  synced. Interrupted Staging and changed pending work have also been
  checked in disposable development iCloud workspaces.
- Mac Day loads notes for the whole day. In the local verification build,
  clearing the client filter and switching clients in both directions
  showed the correct current and previous notes. **Edit Note…** opened
  the saved text. An unbooked repeat showed its previous note and stayed
  unbooked after cancelling the editor. Seven focused store tests passed.
- In a signed development workspace, Mac Day and History each edited the
  same dated note and booked a separate repeat with **Book Visit & Save
  Note**. Day showed one visit per occurrence and both the current and
  previous note. A simulated account-change notification closed each
  editor and required verification. The unbooked repeat and saved note
  stayed unchanged. A real account mismatch remains a release check. All
  32 focused store and sync tests passed, including rejected saves under
  another account or generation and rollback after an interrupted write.
- iPhone reopens unfinished visit notes after workspace verification.
  **Book & Save Note** commits an unchanged repeat and its note together.
  A moved booking keeps its draft. For a changed visit or newer saved
  note, use **Copy Draft** and **Discard Draft**. **Done** keeps the text
  available through **Review Draft**. On development iCloud, the signed
  iPhone 13 recovered a future repeat after force-quit, booked it once
  with its note, then recovered another draft after Mac moved a separate
  booking from 9 am to 2 pm. Mac showed both notes at the correct times.
  A new client saved on iPhone afterward. Three simulator relaunch checks
  and 34 focused store and sync tests passed, including a peer cancellation,
  a newer saved note, a failed save and retry. For a cancelled visit the
  simulator showed the text and both actions, then **Review Draft** after
  **Done**. Clipboard contents and discard confirmation remain unchecked
  in the UI.
- Day offers overlap, roster and payment reviews in visit menus, accessibility
  actions and expanded iPhone details. On development iCloud, signed Mac
  and iPhone 13 each resolved a roster, chose a payer, and cleared then
  cancelled one paid overlap. Both showed four and five credits left on the
  two packages. Mac History confirmed one charge per retained visit,
  including an ordinary payment settled from Day. The Mac accessibility
  actions were exercised directly. Spoken VoiceOver remains unchecked.
  The 64 focused store and domain tests and 19 sync tests passed. The
  iPhone simulator opened an early payment from Day details and the menu,
  settled it and verified one session charged in History.
- iPhone History and the client profile share **Available Sessions**.
  On the signed iPhone 13, History, Day and the profile agreed on five
  remaining two-person sessions after one charge against six. Simulator
  checks passed for exhausted credit after payment and returning a solo
  session without changing two-person credit. The shared display’s loader
  kept earlier credit separate from three package types. All 17 focused
  store tests passed.
- Day offers **Review Moved Visit…** for solo and group bookings from the
  Mac visit menu and accessibility actions, and the iPhone visit menu and
  expanded details. Ordinary attendance edits wait for review. Signed
  SlotIt Test on iPhone 13 recorded attendance with sync paused while Mac
  moved four group visits. After reconnecting to development iCloud and
  using **Sync Now**, each device kept one outcome and cleared another.
  Both showed the new times and four of six credits left. Mac History
  showed two charges. Clearing a paid solo visit on Mac kept the moved
  time and returned one credit on both devices. When a later move caused
  an overlap, both apps offered both reviews. All 29 focused store and
  sync tests passed.
- Day and History share the attendance draft and payer choices. A plain solo
  visit or full regular group still takes one click or tap. A drop-in, guest,
  planned absence or saved mark opens **Attendees** on Mac or the iPhone
  Day panel. A failed save leaves the draft open for correction or retry.
  In the Mac verification build, changing a drop-in to pay separately in
  History returned the two-person credit and changed the host’s charge to
  a solo session. Cancelling a repeat review left the balance unchanged.
  On iPhone Simulator, Day blocked an early no-show. History kept a guest
  unchecked and saved a switch from separate payment to the visit payer.
  A disposable Day model check forced a failed save and retried the
  retained draft. The 29 focused store checks passed, including credit
  returns, payment tracking off, no-charge attendees and repeat bookings.
- A stale attendance save or clear keeps the draft for **Review Changes**.
  Choosing a version returns to editing and the next save checks again.
  Store checks covered a second editor and repeated peer replay. Simulated
  local changes while editing were checked in Day and History on Mac and
  iPhone Simulator. Delivery while editing still needs a signed two-device
  check.
- The owner approved including named drop-ins in **Filter by client** on
  Mac and iPhone. Day, Week, Month, and Overview include planned drop-ins
  and people added at attendance, whoever pays. The selection follows you
  between Calendar and Overview for the session. Year keeps its date grid.
  The Mac verification build showed just the planned visit in all four
  views, then both visits in Day, Week, and Month after the same client
  was marked present on a second visit. Five shared checks passed, including
  counting a visit once when both the host and drop-in are selected.
  The iPhone simulator kept the planned visit and hid another visit for
  the same host in Day, Week, and Month. The owner’s walkthrough is pending.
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
- For a correction, open **Attendees** from the visit menu in Day or
  History. Turning **Attendance recorded** off and saving clears the
  outcome and returns the session. A different roster applies only to
  that date.
- History uses **…** for **Attendees**, **Review Payment**, conflict reviews,
  schedule actions, notes, and reminders when available. Click or tap **$**
  for a recorded charge or scheduled forecast. **$!** marks payment due.
  Mac still has the **Yes** hover and opens Day on double-click. iPhone
  opens Day on tap.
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
- Both unsigned Release builds passed after the Mac account fix,
  including Apple silicon and Intel on Mac. Their bundled Help matches
  the generated editions. Both explain the first Apple Account check.
  iPhone Help also covers missed changes while the practice is open.

## Approved work

- The owner approved Day attendance and the compact Day and Client History
  layouts on Mac and iPhone. Prior verification covered early attendance,
  no-show correction, partial groups, drop-in payer choices, the charge
  forecast, and returning from Calendar. Owner feedback on the compact
  layout is pending.
- The Mac meets the owner's daily-use needs. Continue approved iPhone
  parity work within the [product scope](product.md). Release 1 still
  requires owner declaration. Development data is disposable.
- TestFlight 0.1 (7) is in testing on Mac and iPhone with **Owner
  Verification** as the only group. Both builds are internal only,
  signed for production iCloud and push. The Mac build includes
  Apple silicon and Intel. **External Testers** remain on build 6.
  Before updating, verify a portable backup. Update both devices and
  check the existing practice, a saved visit and note, balances and
  delivery in both directions. Use fake records in this private trial.
  Public release and further production schema promotion each need
  separate approval.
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
  both ways, Mac-led restore, and Start Over
  cancellation and interrupted erase recovery. Earlier signed workflows
  include profile field review, competing bookings, a transfer spent
  on the peer, and a new edit after restore. **Sync Now** worked on Mac.
  Repeat passive delivery timing in both directions on release builds.
- **Track payments** and early attendance have app and shared checks.
  Verify delivery on the matching signed installs before relying on them.
- The local Mac walkthrough, iPhone simulator, and shared tests cover
  settling a group visit before its scheduled end. Verify this workflow on
  matching current TestFlight installs. The iPhone purchase Undo check
  from History remains open. Its test still looks for **Attendance…**
  in Day and expects a matching purchase in **Review Payment** to remain
  unapplied. Use the attendance circle and a purchase that leaves the
  visit unpaid when revisiting that test.
- Signed Mac and iPhone 13 verification showed a one-off note on the first
  repeat before the one-off started or attendance was saved. Two edits to
  that note appeared in **Review Sync Issues** on both devices after the
  iPhone reconnected from simulated offline. The choice saved on iPhone
  cleared the issue on both, and Mac showed the chosen text after **Sync Now**.
- Protection after sign-out or account mismatch, mixed builds, passive
  and cellular timing, a peer returning during restore, and recovery
  after prior-zone retirement still need signed release evidence. See the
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
  different ID. Decide which earlier backup versions to support.
- Agree on acceptable sync delay and the supported iPhone hardware range
  when reviewing release results.
