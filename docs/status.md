# Project status

Updated 2026-11-29.

SlotIt is Apple-only. The Mac calendar supports dated and repeating
appointments. The iPhone sync proof of concept remains separate.

## Next Mac slices

### Mac same-day attendance

**Needs Attendance** includes visits that ended earlier today. Finished
one-off visits offer **Record Attendance…** in Calendar and Sessions.
Upcoming visits and repeating visits retain access to attendee planning.
Each booked group visit that needs attendance appears in the Log of the
clients on its saved roster.

On November 29, the isolated Mac walkthrough used fake solo and group
bookings in `dev.slotit.KeyboardVerification`. Both finished bookings
appeared under **Needs Attendance** and opened **Record Attendance…**.
Their Calendar and Sessions menus omitted **Planned Attendees…**. An
upcoming solo booking stayed out of the queue and offered planning in
Calendar. Recording the finished solo booking moved it into the Session Log.
The first group check used Group Sessions. A follow-up booked a 9 a.m.
group visit and opened **Log → Needs Attendance** from both members’ cards.
Both showed the group name and **Record Attendance…**. Saving from one
member’s Log cleared the queue entry and added the attendance to both logs.
An unrelated client’s Log excluded the visit.

The Mac verification build and 141 product and 42 prototype tests passed.
VoiceOver speech remains unverified.
[Sessions contract](Phase-B-design.md#mac-calendar-sessions-and-purchase-follow-up) · [Attendee planning](Phase-B-design.md#planned-attendees)

### Mac client cards and group owners

Client cards show **Log**, **History**, **Buy**, **Transfer**, and the
client’s available sessions. A client can appear in several groups.
Each group has an owner and can have a custom name. **Charge Self** uses
the attendee’s own balance. Transfer group ownership to set the default
payer for visits that still need one. Use **Change Payer** in **Review
Payment** to move a recorded unpaid visit to another member.

On November 29, the isolated Mac walkthrough used fake records in
`dev.slotit.KeyboardVerification`. It confirmed the suggested founding
owner for an existing group and created a second, named group on the same
card. Calendar search found the custom name. The attendance preview showed
the Charge Self shortfall. A saved unpaid visit kept its original payer
after the group transferred. Review Payment moved it to the new owner,
recorded fake prepaid credit, and applied a single debit. The charge appeared
in the new payer’s History, and Edit Attendance kept the debit after relaunch.
The client’s Buy form let the same buyer use the group’s pricing.

The Mac verification build, 141 product tests, and 42 prototype tests passed.
The store checks covered the membership migration, a stale payer preview,
rollback and retry, competing claims across groups, and recorded names
after a rename. VoiceOver speech and signed sync remain unverified.
[Behavior contract](Phase-B-design.md#group-ownership-and-client-cards)

### Mac Disband Group

Open **Disband Group…** from a member or group card. Review the repeating
schedules to end and bookings to cancel, including locked visits. Assign
remaining group-owned sessions from the review before confirming. Past
visits, visits in progress, and personal sessions stay with each person.
**Past Groups** opens earlier receipts and any legacy credit returned
by a later attendance correction.

On November 29, the isolated Mac walkthrough used fake clients and
`dev.slotit.KeyboardVerification`. The review listed five repeats and a
locked booking. Disband stayed disabled until eight legacy sessions were
assigned. Confirming cleared the future visits from Calendar and kept a
past attended visit. Both people’s personal balances, the attendance
history, and access to the original group receipts survived relaunch.

The Mac verification build and 139 product and 42 prototype tests passed.
The store test exercised a stale review, rollback on an interrupted
outbox write, retry, preservation of an in-progress visit and a separate
solo booking, and assignment of credit recovered from a past visit.
Signed sync and VoiceOver speech remain unverified.
[Behavior contract](Phase-B-design.md#disband-a-group)

### Mac person-owned session purchases

Choose **Purchased by** when recording a purchase for a group. The buyer
owns the sessions and sees the receipt in their Purchase History. Group
attendance shows which person’s eligible package will be used. Assign
unused legacy group sessions by package in **Group Packages**. Transfer
unused sessions from a person’s packages. Both participants see the
transfer in Purchase History with its original duration and headcount.

On November 29, the isolated Mac walkthrough used fake records and
`dev.slotit.KeyboardVerification`. It recorded four two-person sessions
under the selected buyer, assigned three legacy sessions, and transferred
two to the other member. It verified the purchase, assignment, and both
sides of the transfer. Recording group attendance named the buyer and
used one session. The buyer left the group with four sessions. After
relaunch, both balances and purchase histories persisted, and the legacy
receipt remained available.

The Mac verification build and 138 product and 42 prototype tests passed.
Package tests also checked a stale balance, interrupted outbox writes,
retry, replay of a competing attendance claim, and using retained credit
with a new group. Signed sync of credit moves remains unverified.
[Behavior contract](Phase-B-design.md#person-owned-session-purchases)

### Mac personal Session Log

Open **Sessions** or **Personal Sessions** from a client’s profile. The
**Session Log** shows the visits they attended, with **Solo** or the group
name saved with the visit. **Group Sessions** shows the shared schedule.
Group attendance can be recorded and corrected from Calendar.

On November 29, the isolated Mac walkthrough used
`dev.slotit.KeyboardVerification` and fake clients. Two attendees saw the
same group visit in their own logs. A later visit appeared only for the
person who attended it. A solo visit showed **Solo**. After removing a
member from another group and relaunching, their prior visits still showed
the original group name and offered attendance actions.

The Mac verification build passed. The Swift suite passed 136 product and
42 prototype tests, including attendance corrections and a former member’s
history after reopening the store. VoiceOver speech and signed sync were
outside this walkthrough.
[Behavior contract](Phase-B-design.md#personal-session-log)

### Mac Calendar without Book a Week

The Calendar toolbar opens new appointments directly. Repeating visits
appear on their dates and support moving, skipping, locking, and recording
attendance from Calendar. Bookings saved through the former **Book a Week**
action use the same dated visit controls.

On November 29, an isolated Mac walkthrough used fake clients and
`dev.slotit.KeyboardVerification`. The prior build saved a solo visit and
a group visit through **Book a Week**. In the updated build, the toolbar
action was gone. The solo booking moved to 10 a.m., locked, and accepted
attendance. **Delete This Visit** cancelled the group booking and the next
week still appeared. Separate repeating visits without advance bookings
accepted a move, a skip, a time lock, and attendance directly from Calendar.
The changes survived relaunch.

The Mac verification build passed. The Swift package suite passed 136
product and 42 prototype tests. VoiceOver speech and signed sync were not
checked in this walkthrough.
[Behavior contract](Phase-B-design.md#standing-schedule-and-exceptions)

### Mac Calendar, Sessions, and purchase follow-up

The November 27 Mac follow-up is ready for the owner to try. Calendar has
one date-and-time editor and one Delete entry for a repeating visit. Review
moves or cancellations of booked dates before committing the series change.
Personal and group Sessions have their own schedules.
Group members can book repeats of their own. The available cadences include
weekly, every two weeks, and monthly by date or weekday occurrence. Back from
a person or group opened in Planned Attendees restores the existing draft.
Group Purchase History opens in the workspace. Buy Sessions keeps its quote
visible through quantity edits and accepts a one-purchase price or discount.

Undo and Redo retain up to 100 saved edits while the app is running. This
covers profile edits and archive or restore, changes to an existing group,
pricing, bookings and repeating schedules, and planned attendees. Attendance
and purchases use their correction and refund actions. Creation of a client
or group continues through its own workflow.

The isolated Mac run used `dev.slotit.KeyboardVerification` and fake clients.
It checked the first Clients click and search focus, group Purchase History
and Back, a blank quantity with zero charge, and the exact money discount and
tax preview. It opened personal and group Sessions, followed a planned
attendee to a card and returned to the unsaved draft, and added a personal
two-week repeat for a group member. Calendar showed the blank-space shortcuts
and the reordered visit menu. The review moved a locked booking and explained
that its new time would unlock. After fixing the earlier cutoff constraint,
the revised series ended from the selected date, and keyboard Undo and Redo
restored and removed its dated booking. Record Attendance kept Add Drop-in.
From Group Sessions, ending a series on December 31 displayed **Last visit
Dec 24, 2026** and kept earlier visits. A single skipped visit could be
restored from **Skipped and Cancelled**. The Attendance Log retained its
**Edit Attendance…** action.

The Mac verification build passed. The full suite passed 136 product and 42
prototype tests, including price override precision, recurrence persistence,
bulk booking rollback and stale previews, and checked Undo and Redo of
bookings, series, group edits, and attendee plans. The first-open view and
focus were checked after the click. The short flash was not captured frame
by frame. VoiceOver speech and signed sync are still unverified.
[Behavior contract](Phase-B-design.md#mac-calendar-sessions-and-purchase-follow-up)

The Mac day calendar, per-visit attendance and corrections, and the Clients
view with archive, search, and both logs are ready for the owner to try.
Continue with Mac workflows.

Groups have a shared schedule. Attendance and new prepaid purchases
are recorded per person. The [revised group and package direction](Phase-B-design.md#revised-group-and-package-direction)
captures the new model and open choices. The owner accepted Mac pricing
settings on November 26 and reported that [group setup and standing bookings](#mac-client-groups-and-standing-visits)
look good. [Group package purchases](#mac-group-package-purchases),
[solo purchases and sales tax](#mac-solo-package-purchases-and-sales-tax),
and the [inline new-client card](#mac-create-client) are ready for the owner to try.
[Group attendance](#mac-group-attendance) is ready for the owner to try.
[One-off drop-ins and overage review](#mac-drop-ins-and-overage) and
[scheduled drop-ins](#mac-scheduled-drop-ins) are ready for the owner to try.
[Planned attendees](#mac-planned-attendees) are ready for the owner to try.
[Delete Weekly Appointment](#mac-delete-weekly-appointment) is ready for
the owner to try.
The Mac [New Appointment](#mac-new-appointment) form now handles one-time
and weekly bookings for a client or existing group.
[Review Payment](#mac-visit-payment-review) handles unpaid balances and
overages from a finished visit.

The owner approved [keyboard driving and Undo / Redo](Phase-B-design.md#mac-keyboard-driving-and-undo--redo)
in that order. Both are available in the Mac Debug build and passed
the native walkthroughs with fake clients.

The Mac draft indicator and warning before losing unsaved profile changes
passed an isolated walkthrough. [Draft safeguards](#mac-profile-draft-safeguards)

All iPhone app work, including companion design and signed Mac–iPhone
verification, is deferred until the owner has tried the Mac app and says it
meets the practice's needs.

The [roadmap workflows](Phase-B-design.md#9-roadmap-workflows) capture the
open work on flexible visits, renewal follow-up, and calendar views. The
planned Mac review for client absences and trainer blocks uses the same
dated visit actions as Calendar and Clients.
[Schedule follow-up design](Phase-B-design.md#schedule-and-renewal-follow-up)

## Mac Clients and Settings follow-up

The owner approved the seven Mac follow-ups on November 26.
[Behavior contract](Phase-B-design.md#first-mac-package-purchase-slice)

Client cards show the optional **Birthday** before **Notes**. Open its date
pop-up to choose, type, or clear the date. **⌘S** saves Settings, where
**Currency** controls the prices and currency of new package purchases.
The picker uses Apple's offline names and symbols. A pause longer than
0.6 seconds starts a new prefix. Older purchases retain their original
currency and amount. Session price fields and group purchase detail buttons
leave room for their keyboard focus rings. Workspace navigation stays at
the top on empty logs. **New Appointment…** with **Weekly** starts with the group’s
default when covered by prepaid credit, the nearest eligible length when
one is available, or the default when none are covered.

The November 26 native walkthrough used fake records in
`dev.slotit.KeyboardVerification`. The birthday survived relaunch before
being cleared and saved. A quick **US** selected US Dollar and an **S**
typed after a pause longer than 0.6 seconds selected the first S match.
**⌘S** saved Settings with a price field focused. The price focus ring was
fully visible, and Space opened a purchase detail row with the focus ring
clear of the text. The empty Purchase Log kept navigation at the top.
A group with a 60-minute default opened at 60 before any purchase and at
90 after buying a 90-minute package for two. The purchase still showed
US$106.40 after relaunch and after changing Settings back to CAD.

The Mac verification build succeeded. The Swift suite passed 82 product
and 42 prototype tests. The product checks cover birthday persistence and
clearing, currency changes during an open quote, retry, historical terms,
payment totals by currency, and duration selection with insufficient or
exhausted credit. VoiceOver speech and signed sync remain unverified.

## Mac pricing settings

SlotIt automatically opens **Settings** at startup when the local practice
has no clients and no saved pricing. Closing Settings leaves the Calendar
available. If both conditions still hold, Settings opens at the next launch.

On November 26, the native walkthrough in `dev.slotit.KeyboardVerification`
showed Settings in front of the Calendar on a fresh launch and again after
quitting without saving. Separate practices with saved pricing only and a
fake client only opened to the Calendar. **⌘,** still opened Settings. The
Mac verification build and full Swift suite passed.

Open **SlotIt > Settings…** or press **⌘,** to add session durations and
pricing plans, set the maximum number of people in a session, and enter
session prices in the practice currency by plan, duration, and headcount. An empty price leaves
the combination unavailable for future purchases. Enter zero for a free
session. Under **Package Discounts**, each finite band supplies its last
quantity. The next band starts one higher and the final band has no limit.
Choose **Save Pricing** to keep the changes.

Both Mac Debug builds succeeded. The November 25 isolated Mac walkthrough
opened Settings by keyboard, saved 60- and 90-minute rates with capacity
four, and checked blank and zero prices after relaunch. Switching between
two fake plans showed their separate prices. The four discount bands
survived relaunch. Overlapping limits were refused and Revert Changes
recovered the saved bands. The Swift suite passed 64 product and 42 prototype tests,
including discount lookups at 29 and 30, rollback after an interrupted
outbox write, retry, stale-editor protection, and local replay. VoiceOver
speech and signed sync remain unverified. The group purchase form uses
these prices and discounts.

## Mac client groups and standing visits

From an eligible active client card, choose **Create Group…** or **Edit
Group…** to open the editor in place. Drag a client into **Members**, or use
**⌘F**, highlight a search result with the arrows, and press **⌘Return**.
Search keeps the right-hand card open. Opening another client’s card shows
the named destination above it, with an action to add the viewed client.
Same-name clients show distinguishing details in search and on the card.
Save the draft to apply its members, pricing plan, and purchase length. New
members share the schedule and packages. Booked visits keep their rosters.
Under **Weekly Appointments**, choose **New Appointment…**
and enter the first date, time, and duration. The group’s weekly visits
appear on the Calendar with their current roster. A solo client can bring
their existing weekly schedule when creating a group.

On November 26, the isolated Mac walkthrough created a two-person group,
added a Thursday 9 a.m. series, booked and confirmed one date, and changed
the default duration from the other member's card. After relaunch, the
confirmed booking was still 9–10 a.m. and the next Thursday remained a
proposal. Both cards showed the saved 90-minute default and shared series.

In the follow-up walkthrough, a third fake member gained the shared schedule
and package balances. The purchase form defaulted to 90 minutes and three
people. A new weekly appointment saved at 1:30 p.m. for 45 minutes. After
relaunch, the existing confirmed booking still showed two people and the
unbooked proposals showed three. Both Mac Debug builds succeeded. The Swift
suite passed 70 product and 42 prototype tests, including capacity, stale
edits, interrupted membership saves, retry, and replay of an earlier roster.
VoiceOver speech and signed sync remain unverified.

The inline-editor walkthrough used a practice with 300 added fake clients,
including two Pam Chows with different nicknames and phone endings. Search
hid the destination client. **⌘Return** staged the highlighted Pam, and
plain Return opened the other Pam while the named destination stayed
visible. Dragging into **Members** staged the second Pam, and saving showed
both in the group. Quit detected a group draft from Calendar and offered to
review it. The Swift suite passed 70 product and 42 prototype tests.

### Mac solo and group defaults

Set a solo client's **Pricing plan** and **Default session length** in
**Edit Profile** or when adding a client. Both defaults appear directly
below the name fields and above contact details. **Buy Sessions…** and **Add
Weekly Appointment…** start with the relevant solo defaults. **Create
Group…** starts with the values from the card where you open it. Once
saved, all members' cards show the group values. A member who leaves sees
their saved solo defaults again.

The November 26 native walkthrough in `dev.slotit.KeyboardVerification`
checked blank defaults, purchase and weekly form prefills, and both group
creation cases with fake clients. A member with different solo defaults
showed only the group's values in the saved card and had no solo pickers in
**Edit Profile**. The group values survived relaunch. After removal and
another relaunch, the member's original solo values returned. A member who
joined with blank defaults returned to blank. The walkthrough also checked
saving an edited picker value with **⌘S**. In Calendar, selecting a solo
client filled their 90-minute default, and changing clients preserved an
explicitly entered 75 minutes.

A follow-up Mac walkthrough confirmed that both defaults appear below
the names and above contact details in New Client, Edit Profile, and the
saved solo card. The owner accepted the field order in the regular Mac
build on November 26.

The Mac verification build and full Swift suite passed. The store checks
covered both group creation cases, persistence after leaving, earlier
bookings and purchases, and interrupted profile outbox writes. VoiceOver
speech and signed sync remain unverified.

### Remove a group member

In **Edit Group…**, choose **Remove** beside one member. Review the effect
and choose **Save Group**. **Keep** undoes the staged removal and **Cancel**
closes the draft. At least one existing member stays in the group.

Booked visits retain their rosters, even for members who leave. The remaining
members keep the weekly schedule and unused prepaid sessions at their
purchased duration and headcount. Unbooked visits use the remaining roster.

On November 26, the native walkthrough in `dev.slotit.KeyboardVerification`
used three fake group members. **Cancel** preserved all three. Two separate
saves brought the group to one member. After relaunch, the confirmed
two-person visit and a separate three-person booking kept their original
rosters and times. The three weekly proposals on December 3 kept their
times and showed only the remaining member. That member's card still showed
the three weekly appointments and the same four package balances, including
30 unused 90-minute doubles. The departing members kept their Session Log
entries.

The Mac verification build succeeded. The Swift suite passed 75 product
and 42 prototype tests. The removal test checked an existing database
upgrade, outbox rollback and retry, stale edits, historical attendance
after removal, and package use by the group of one. VoiceOver speech and
signed sync remain unverified.

### Hand over a solo weekly schedule

Open **Create Group…** from the solo client's card. Add eligible members,
select **Use this weekly schedule**, and review the weekly times, durations,
and start date before choosing **Create Group**. Starting the next day in
the practice's time zone, future unbooked occurrences use the group roster.
Today's proposals stay solo. Existing bookings keep their original
participants, time, duration, and confirmation. Moved and skipped dates
retain their original occurrence identity.

On November 26, a native walkthrough in `dev.slotit.KeyboardVerification`
handed a fake client's Thursday 5–6 p.m. schedule to a two-person group
starting November 27. After relaunch, November 26 still showed a solo
proposal. The December 3 booking stayed confirmed and solo at 5 p.m.
December 10 showed only the moved solo booking at 6:30 p.m. December 17
stayed skipped. December 24 and 31 each showed one 5–6 p.m. proposal with
both members. Both clients' cards showed the shared weekly appointment.

The Mac verification build succeeded. The Swift suite passed 76 product
and 42 prototype tests. The handover test checked stale previews, rollback
and retry, original occurrence IDs, and resolution of a replayed solo
booking competing with a group booking. VoiceOver speech and signed sync
remain unverified.

## Mac Book a Week

Historical walkthrough for the toolbar action removed on November 29.

In Calendar, choose the first date and click **Book a Week…** in the toolbar.
Review seven consecutive dates in the practice’s time zone. Available
standing visits start checked. Uncheck any visit to leave it as a proposal.
Unavailable visits show a reason. **Book N Visits** saves the checked
visits together. If a checked visit changes before save, the list refreshes
and keeps the unchanged selections checked. Check an updated visit again
to include it.

On November 26, a native walkthrough in `dev.slotit.KeyboardVerification`
checked the date range, a disabled trainer-blocked visit, keyboard selection,
and cancel and reopen. A handover from a second connection during review
rejected the whole save. The solo visit stayed checked and the updated group
visit required a new check. After saving and relaunching, both visits were
booked with the reviewed rosters and an unchecked visit was still a proposal.

The Mac verification build succeeded. The Swift suite passed 77 product
and 42 prototype tests. Store checks covered read-only previews, the
seven-date limit, stale blocks and rosters, rollback on an interrupted
outbox write, and duplicate-free retries. VoiceOver speech and signed sync
remain unverified.

## Mac group package purchases

Historical walkthrough for the original group-owned balance. New
purchases use the [person-owned flow](#mac-person-owned-session-purchases).

Choose **Buy Sessions…** in **Packages** on either member's card. The form
uses the group's pricing plan, default duration, and headcount. Change the
date, duration, people per session, or quantity for this purchase. The quote
shows the quantity discount, total **Charge**, tax, and **Before Tax**.
Set the practice-wide rate and **Included in price** under **SlotIt >
Settings… > Sales Tax**. The rate starts at zero and the box starts checked. **Record Purchase**
adds sessions to the shared balance for that duration and headcount and
keeps the quoted amounts in **Group Purchase History**.

On November 26, a Mac walkthrough configured 12% included tax and recorded
30 doubles from one fake member's card and 10 singles from the other. The
30-session quote showed a $2,422.50 charge, $259.55 included tax, and
$2,162.95 before tax. An unpriced combination blocked recording. Cancel
left the balances at 30 and 10. Both member cards showed the same balances
after relaunch, and history kept the original amounts. Both Mac Debug builds
succeeded. The Swift suite passed 69 product and 42 prototype tests, including
changed-price review, rollback and retry, and historical terms after pricing
changes. VoiceOver speech and signed sync remain unverified.

## Mac solo package purchases and sales tax

On a solo client's card, choose **Packages > Buy Sessions…**. The purchase
starts with one person, the first offered duration, and the first pricing
plan. Choose the plan and package for this purchase, then review the quote
and choose **Record Purchase**. **Purchase Log** shows the earlier purchases
and the new itemized purchases. **Earlier Sessions** shows the balance from
the old purchase form.

When marking a solo visit attended, SlotIt uses a matching package first
and can still use earlier credit. Once solo package pricing is set, an
attended visit without enough eligible credit shows **Needs Payment**.
Choose **Review Payment…** to record or apply a qualifying purchase.

Under **Settings > Sales Tax**, check **Included in price** to extract tax
from the discounted price. Clear the box to add tax to the discounted price.
The setting applies to new solo and group package purchases. Recorded
purchases keep their saved rate, calculation, and amounts.

On November 26, the isolated Mac walkthrough opened a fake solo profile.
The form defaulted to one person. At 12%, the checked option quoted a
$60.00 charge with $6.43 included tax. Unchecking it quoted $67.20 with
$7.20 sales tax. After relaunch, the setting was still unchecked, both
sessions remained, and both original charges and tax breakdowns appeared
in Purchase Log. The Mac verification build succeeded. The Swift suite
passed 80 product and 42 prototype tests. The solo cases checked unchanged
earlier balances, purchases and refunds, stale tax quotes, outbox rollback
and retry, applying later credit, and competing claims on a last session.
VoiceOver speech and signed sync remain unverified.

## Mac group attendance

Right-click a finished group booking and choose **Record Attendance…**.
The booked roster starts checked. Uncheck anyone who missed the visit and
review the package before saving. The app uses the oldest available
purchase for the exact booked length and actual headcount. If that
headcount is out of sessions, it uses the smallest higher headcount with
credit for the same length. If there is no eligible package, the app saves
attendance, shows **Needs Payment**, and leaves all prepaid balances alone.

Only attendees get a personal Session Log entry. With everyone unchecked,
the visit is recorded as **No Show**. **Edit Attendance…** can correct or
clear the saved outcome and updates the shared balance and personal logs
together.

Both Mac Debug builds succeeded. The Swift suite passed 73 product and
42 prototype tests. The group tests covered package selection, uncovered
visits, corrections, reload, stale previews, interrupted saves, retries,
and competing claims on the last session.

On November 26, the native Mac walkthrough used fake clients in
`dev.slotit.KeyboardVerification`. From the calendar menu, recording both
attendees on a confirmed 60-minute visit used one doubles session, bringing
that balance from one to zero. Both attendees' Session Logs showed the
visit. A separate 90-minute visit with three attendees saved as **Needs
Payment** and kept the package balances at 10 singles and zero doubles for
60 minutes and 30 doubles for 90 minutes. The Session Log showed the visit
as **Attended** for the clients checked.

**Edit Attendance…** changed the covered visit to one attendee. The preview
showed the return of one doubles session and the use of one singles session.
After saving, both profiles showed nine singles and one doubles session for
60 minutes and 30 doubles for 90 minutes. The corrected visit stayed in the
remaining attendee's Session Log and disappeared from the other client's log.
The separate unpaid visit stayed in both logs. VoiceOver speech and signed
sync remain unverified.

### Apply Prepaid Session

This November 26 walkthrough uses the earlier visit menu.
The current route opens [Review Payment](#mac-visit-payment-review).

On November 26, the Mac verification build succeeded and the native
walkthrough reopened the three-person unpaid visit from the earlier check.
The action was disabled before purchase. After buying two 90-minute
triples, cancelling the preview kept **Needs Payment** on the card.
Applying the preview changed the card to **Attended** and removed the
action from its menu. Each profile showed one triples session left and
each attendee's Session Log kept the same visit.

The Swift suite passed 74 product and 42 prototype tests. The new store
test checked that a changed purchase requires a fresh review and a retry
after reopening keeps a single debit and a single outbox operation. It
also checked that a second request against the stale unpaid outcome is
rejected and that each attendee keeps the same log row and visit date.

## Mac visit payment review

Open **Review Payment…** from a finished Calendar visit or a dated visit
under **Visits…**. The review shows the length, billed headcount, and
separate balances for the host and personal-session attendees. An overage
shows the smaller session already used. **Record Purchase…** opens the
purchase form with the account, length, and headcount filled in. After
recording the purchase, choose **Apply Prepaid Session** to use it on this
visit. **Waive Overage…** keeps the original session.
[Behavior contract](Phase-B-design.md#review-payment)

The November 27 isolated Mac build succeeded. The full Swift suite
passed 116 product and 42 prototype tests. Store checks covered a group
purchase after roster changes, a separate personal shortfall on the same
visit, stale overage review after a personal payment, repeated settlement,
and applying or waiving a solo host overage. A legacy solo payment kept
the recorded actual time and used the client’s own credit after the client
joined a group.

The November 27 walkthrough used the Mac app model with a checked copy
of the fake practice. Buying 15-minute credit kept the solo host and
personal shortfalls open until each was applied. Both payments preserved
the three-person attendance. Settling the group overage returned one
singles session and used one doubles session. The earlier solo visit
used personal credit after the client joined a group. Repeating the
purchase and shared settlement requests kept one of each, and all three
visits reopened as **Attended** at their original times.

The November 27 native walkthrough in `dev.slotit.KeyboardVerification`
opened the same unpaid visit from Calendar and **Visits…**. Cancelling
the host purchase left both shortfalls open. The purchase forms opened
on the host's 15-minute doubles and the attendee's 15-minute singles.
Recording credit left the visit unpaid until it was applied. Applying the
host's credit left the personal shortfall open. After both were applied,
all three attendees were still checked and the named attendee's Session
Log showed one personal session used.

On a group visit, applying a 15-minute doubles session returned the
singles session. A second visit used that singles session, and waiving
the overage kept the charge. Both adjustments appeared in **Overage
History** after relaunch. An earlier solo visit opened its client's
personal purchase form after the client joined a group. The group's
packages stayed empty. After relaunch, all four visits were **Attended**
at their original times. VoiceOver speech and signed sync remain unverified.

## Mac drop-ins and overage

Right-click a finished group visit and choose **Add Drop-in…**. Search for
a client or choose **Add Guest**, check who attended, and save. If only a
smaller package is available at the booked length, choose whether to use a
session from it and record the overage. The calendar and Session Log show
the overage, and either group member's **Packages** section shows the
number of open visits.

After buying a qualifying package, open **Review Overage…** in Packages.
Choose which visits to settle and review the credits returned and used.
The trainer can also **Waive Overage** and keep the original charges.
The Session Log and **Overage History** record the adjustments and visit
dates. [Behavior contract](Phase-B-design.md#one-off-drop-ins-and-group-overage)

On November 26, the Mac walkthrough in `dev.slotit.KeyboardVerification`
searched for a fake named drop-in, checked that two attendees used the
two-person rate in the preview, then saved three attendees with one
overage. A guest counted as the third attendee on another visit. Waiving
that visit closed its overage and kept the two-person charge. Recording
a ten-pack for three people and settling the other three overages brought
the group's two-person balance from one to four and the three-person
balance from ten to seven. The Session Log showed the three adjustments
and the separate waiver. After relaunch, the group still showed four
two-person sessions and seven three-person sessions. The named drop-in's
Session Log kept all four attended visits and the three adjustments.

The Mac verification build succeeded. The Swift suite passed 93 product
and 42 prototype tests. The drop-in scenario also checked an exact package,
insufficient and changed credit, a rollback during the second outbox write,
retry after reopening, and replay without duplicate adjustments. VoiceOver
speech and signed sync remain unverified.

## Mac scheduled drop-ins

Open **Planned Attendees…** on a weekly Calendar visit or from **Visits…**
on a client card. Choose **Add Recurring Attendee**, pick a client or
**Guest**, and choose **Number of visits** or **End date**. The selected
occurrence supplies the start. Review the affected dates before saving.
A skipped or cancelled week leaves the visit count available. A moved
booking carries the drop-in to its new date.

**Recurring Attendees…** lists upcoming plans even if they start after the
selected visit. Choose **End Plan…** to remove the remaining dates from
today onward. The ending saves with the rest of the draft. On a weekly
visit with recorded attendance, **Planned Attendees…** opens the recurring
list directly, where ending a plan applies on confirmation.
[Behavior contract](Phase-B-design.md#scheduled-drop-ins)

The November 27 Mac verification build and full Swift suite passed with
115 product and 42 prototype tests. The store checks covered ending a plan
that starts after the selected visit, a concurrently changed plan, rollback
of plan endings when the attendee outbox write failed, and retry after
reopening. A finished visit kept its planned attendee and recorded outcome.

In the November 27 native walkthrough, a November 27 visit’s **Planned
Attendees** showed a Guest plan starting December 11. Cancel preserved
both dates after an ending was staged. Saving the ending cleared the plan.
The same editor added a named attendee for two visits and a Guest for one.
**Record Attendance** opened the same Guest-first picker. After recording
an earlier visit, Calendar and Clients both opened that visit’s upcoming
plans. VoiceOver speech and signed sync remain unverified.

The following walkthrough used the earlier standalone Calendar commands.

On November 26, the isolated Mac walkthrough opened **Plan Recurring
Drop-in…** from a weekly proposal’s Calendar menu. The form started on
the selected date and previewed two dates for a fake client. After booking,
moving, and relaunching, the first visit showed the drop-in at its new time,
and the next proposal showed only the recurring drop-in. **Manage Recurring
Drop-ins…** opened from the booked visit and ended the plan. The one-time
additions stayed on that booking. The client card’s weekly menu had no
drop-in scheduling commands.

### Record a drop-in absence

On November 26, the owner approved removing **Skip This Drop-in** from
Calendar. Leave an absent drop-in unchecked in **Record Attendance**.
SlotIt charges for the people who attended. The original planned dates
and ending stay as scheduled. Any drop-in exceptions saved before the
change keep their effect on existing plans.

The November 26 walkthrough left the named drop-in unchecked in
`dev.slotit.KeyboardVerification` and used one two-person session.
After relaunch, both planned dates and the three-person credit were
still present. A visual check of the next booking’s context menu
confirmed the action was gone.

The Mac verification build succeeded. The Swift suite passed 100 product
and 42 prototype tests. Store checks verified that both visit-count and
end-date plans keep their dates after an absent drop-in, that only the
two-person credit is used in the example, and that earlier exceptions
survive reopening.

### Scheduled drop-in walkthrough

On November 26, the native walkthrough in `dev.slotit.KeyboardVerification`
scheduled a fake client for two visits. The preview showed November 26
and the December 10 booking moved to November 27. The skipped December 3
week did not count. A Guest plan ending November 26 showed one visit.
Calendar showed the named drop-in on the moved booking. Both drop-ins
started unchecked at the first visit. Checking only the named drop-in
used one three-person session and preserved one two-person session.
The trainer ended a separate upcoming guest plan from the group card.
Reopening kept the named plan, the early stop, and the attendee’s
Session Log entry.

The Mac verification build succeeded. The Swift suite passed 98 product
and 42 prototype tests. Store checks covered both ending modes, stale
date previews, an interrupted outbox write, retry, skipped and cancelled
weeks, a booking moved beyond the plan’s end date, and attendance and
earlier visits after ending a plan. VoiceOver speech and signed sync
remain unverified.

## Mac planned attendees

Choose **Planned Attendees…** on a solo or group Calendar visit or from
**Visits…** on a weekly client-card row. The scheduled roster and **Other attendees** each show up
to four rows and scroll independently. The searchable picker stays open
with **Guest** first. Each add scrolls the new row into view and readies
search for the next person. Recurring rows show their schedule and offer
**Edit Schedule** to change it from this visit onward. The remove button
applies to the selected date. **Recurring Attendees…** is where to end the
remaining plan. Choose **Save Planned Attendees** to apply the draft.
The charge uses actual attendance, where **Add Drop-in…** opens the
same person and guest picker.

The November 26 native Mac walkthrough checked the two boxes, the
separate accessible add buttons, and keyboard search with Guest first.
It added a named attendee for one date and another for two dates, then
edited the recurring plan to three. Cancel kept the two-date plan until
the edit was saved. Removing the recurring attendee from the second
date left the third date in place. The schedule editor also offered an
end date. The edited schedule survived relaunch. The Mac verification
build and 107 product and 42 prototype
tests passed. The store test checked an interrupted save, retry, stale
edits, a moved occurrence, stable guest identity, and reopening SQLite.
VoiceOver speech and signed sync remain unverified.
The follow-up Mac verification build passed. With fake data, the native
walkthrough added named attendees and a Guest in succession, added a
sole search match with Return, and removed an attendee with minus. The
picker held its position from the empty list through the fifth addition,
and the fifth attendee scrolled into view. The walkthrough also opened
the add and edit schedule sheets from the same dialog. The owner accepted
the updated layout after trying the regular Mac build.

A follow-up in the isolated Mac build used a booked group visit with 30
fake members. Scrolling the roster to members 27–30 left the drop-in list
in place. Scrolling the drop-in list back to the top left the roster on
members 27–30. Adding eight named drop-ins and a Guest by click and
search kept the picker in place with search focused and scrolled each
new drop-in into view. The long group name truncated the visit date and
time in the dialog subtitle. The November 27 Mac verification build
put the date and time on their own line. The native walkthrough with
the same group showed the full date and time before and after adding a
Guest, with focus returning to search. Both walkthroughs used the
verification database and discarded their drop-in drafts.
[Behavior contract](Phase-B-design.md#planned-attendees)

The November 26 Calendar follow-up added a fake client and a guest to one
weekly proposal. Both stayed on the first visit through booking, a move,
and relaunch. **Record Attendance** listed those additions and the
recurring drop-in with all three unchecked. The Mac verification build and
104 product and 42 prototype tests passed. Store checks covered stale
edits, interrupted outbox writes, retry, removal, and the package charge
and session log after recording actual attendance. VoiceOver speech and
signed sync remain unverified.

On November 26 in `dev.slotit.KeyboardVerification`, a confirmed
fake group booking showed the regular members, named drop-in, and guest
in the same list. Calendar showed Karen away, removed the note after
checking her again, and then visibly showed Karen and the guest away.
On another confirmed date, Karen started unchecked and the preview
showed a one-person charge. Checking her switched the preview to two
people. Saving recorded her attendance and used the two-person credit.
After relaunch, the planned absences, both drop-in dates, the saved
attendance, and the remaining one-person credit were still present.

The Mac verification build succeeded. The Swift suite passed 102 product
and 42 prototype tests. The store checks covered stale planning and
attendance, retry, outbox rollback, and preserving an away choice when
a proposal is booked and moved. Other drop-in dates stayed scheduled.
VoiceOver speech and signed sync remain unverified.

## Mac personal sessions and no-charge clients

Turn on **Use Own Sessions** for a named one-time attendee in **Planned
Attendees…** or for a recurring attendee in the schedule editor. A short
balance shows a warning beside their name. When they attend, their personal
package covers the visit or their Session Log shows **Needs Payment**.
**Review Payment…** can apply a later purchase.
**No Charge** in **Edit Profile** records attendance without using prepaid
sessions or adding the attendee to the group's billed headcount.

The November 26 native Mac walkthrough in `dev.slotit.KeyboardVerification`
showed one-visit and three-visit shortfalls for fake drop-ins. A group visit
recorded one group-paid attendee, one no-charge member, and two attendees
who needed personal payment. One personal purchase settled one shortfall,
and the attendance preview retained the group’s one-person session and
the other shortfall after relaunch. Correcting attendance returned the
personal credit and kept the group session used. The regular member’s
client card displayed No Charge.

The Mac verification build and Swift suite passed with 110 product and 42
prototype tests. Store checks covered solo and group no-charge attendance,
later purchases, corrections, rollback and retry, stale credit, competing
solo and group claims after ledger replay, and reopening SQLite. VoiceOver
speech and signed sync remain unverified.

## Mac solo and group drop-ins

Solo and group Calendar visits offer **Planned Attendees…** and **Add
Drop-in…**, including solo appointments already on the Calendar. Weekly
solo visits also offer recurring drop-in planning. The host's package
covers guests. A named attendee who uses their own sessions keeps their
own payment status. The original appointment and weekly schedule keep
their identities.

The November 26 isolated Mac build reopened an existing fake practice and
showed the planning and drop-in controls on a previously scheduled solo
visit. The attendance editor saved a guest and a named attendee who used
their own sessions. The Mac walkthrough tool timed out before the host's
later package could be applied in the UI. Store tests verified the matching
two-person debit on the solo host, the named attendee’s separate shortfall,
returning the host credit on correction, and recurring guests through a move
and overage settlement. The Mac build and 112 product and 42 prototype
tests passed. VoiceOver speech and signed sync remain unverified.

## Mac calendar selection and deletion

Weekly visits appear directly as appointments. Use **Edit Date & Time…**
or drag to move the selected visit. **Skip This Visit…** cancels one date.
Use **Planned Attendees…** for group visits. After a visit ends, record
attendance from its Calendar card. **Lock Time** pins a visit’s time and
**Unlock Time** makes it movable. The Calendar toolbar has no weekly
booking step. Visits previously saved with **Book a Week** stay in Calendar
and use the dated visit actions.

The November 26 walkthrough in `dev.slotit.KeyboardVerification` planned
a guest, recorded solo and group attendance directly, moved a visit by
drag and another by exact time, and toggled the time lock. It skipped one
group date and checked that the following week still appeared. The guest
plan, exact-time move, and attendance outcomes survived relaunch. The Mac
verification build and full Swift suite passed with 106 product and 42
prototype tests. Store tests also checked that an interrupted attendance
write rolls back the dated visit, retry saves one outcome, and a locked
visit prevents an overlapping move. VoiceOver speech and signed sync
remain unverified.

The earlier Calendar selection walkthrough below refers to the former
booking labels.

Click a calendar card to select it. Double-click, Return, or **Edit Date &
Time…** in the right-click menu opens the editor for an editable booking.
Drag still moves editable bookings. Press Delete on a selected card or
choose **Delete Appointment…** to open a confirmation with the client, date,
and time. Return chooses **Keep Appointment** and Escape dismisses the
dialog. A deletion removes one dated booking or standing proposal and
keeps its cancellation in booking history. Clear recorded attendance
before deleting. Deletion itself leaves the session balance alone.

For a gray solo or group card, **Skip This Visit** removes just that date.
**End Weekly Appointments From This Date** removes that proposal and
subsequent unbooked visits. Earlier dates and any saved bookings are kept.
The group’s **Weekly Appointments** shows the cutoff date.

On November 26, both Mac Debug builds succeeded. The native walkthrough
skipped the November 26 proposals for a fake solo client and a fake group.
Both returned on December 3. Ending each series on December 3 removed
both that day’s and December 17’s proposals. After relaunch, both December 10
visits remained confirmed at their original times and the group card showed
the December 3 cutoff. The Swift suite passed 83 product and 42 prototype
tests. Store checks covered rollback on an interrupted outbox write, retries,
stale proposals, **Book a Week** exclusion, and preservation of concurrently
booked visits and replayed bookings. VoiceOver speech and signed sync
remain unverified.

On November 25, the isolated Mac walkthrough verified the selection
outline, all three editor entry points, drag, the menu, both Delete keys,
and both dismissal keys. A recorded visit stayed on the calendar until
its attendance was cleared. A confirmed booking and a standing proposal
stayed gone on relaunch while the following week's proposal remained. After
deleting a moved standing booking, its original proposal stayed hidden.
The Mac Debug builds and all 62 product and 42 prototype tests passed.
The store tests checked a booking confirmed after the dialog opened,
concurrent attendance, a proposal booked elsewhere, an interrupted
outbox write and retry, and preservation of the ledger. VoiceOver speech
remains unverified.

## Mac edit weekly visits

Right-click a gray solo or group proposal and choose **Edit This and
Future Weekly Visits…**. Choose the new first date and start time, select
**Review Changes**, then **Save Weekly Schedule**. A weekday change can
start earlier in the selected Monday–Sunday week. Earlier weeks and dated
bookings keep their original schedules. A week with a booking or skip
on this series has no extra proposal.

On November 26, the native walkthrough used fake clients. It changed a solo
Thursday slot from 4 p.m. to 3 p.m. and moved a group slot from Thursday
at 8 p.m. to Friday at 10 a.m. The November 26 proposals kept the old
times. After relaunch, both December 10 bookings were still confirmed at
4 p.m. and 8 p.m., and December 11 showed no duplicate group proposal.
December 17 and 18 showed the new weekly times.

Both Mac Debug builds succeeded. The Swift suite passed 84 product and
42 prototype tests. The store checks covered saved-visit review and
revalidation, interrupted saves and retries, the previous week's proposal,
**Book a Week**, skipped weeks, repeated edits, ending an edited schedule,
and a booking conflict replayed across schedule revisions. The saved-visit
list in the review was checked at the store level. VoiceOver speech and
signed sync remain unverified.

## Mac delete weekly appointment

On a solo or group client’s card, choose **Visits…** beside a time in
**Weekly Appointments**. In **Weekly Schedule**, choose **Remove Schedule
and Cancel Future Bookings…**.
Review the bookings before deleting. The series disappears from the
client card, and today’s and future bookings are cancelled, including
confirmed bookings. Past visits and today’s recorded attendance are
kept. The action is also available for already-ended rows.
[Behavior contract](Phase-B-design.md#standing-schedule-and-exceptions)

On November 26, the native walkthrough in `dev.slotit.KeyboardVerification`
deleted an already-ended Friday row and an active Thursday row for a
fake client. Escape kept the Thursday row on the first review. The review
identified the attended November 26 visit to keep, the other November 26
booking to cancel, and the confirmed December 3 booking to cancel.
Calendar kept the attended visit and removed the two cancelled bookings.
After relaunch, the client card had no weekly rows and Calendar still
showed the November 19 visit. The reopened store kept the November 26
Session Log entry and both booking cancellations.

The Mac verification build succeeded. The Swift suite passed 96 product
and 42 prototype tests. The store checks covered solo and group series,
revised schedules, visits moved across the cutoff, stale reviews,
retries, rollback on an interrupted outbox write, and booking conflicts.
VoiceOver speech and signed sync remain unverified.

## Mac New Appointment

From Calendar, choose **New Appointment…** or press **⌘N** to start on
the date you are viewing. Search by a client’s name or a group member’s
name. Choose **Once** or **Weekly**, then enter the date, 24-hour start
time, and length. A group member can be booked individually with **Once**.
Choose the group to use its shared weekly schedule. From a client card,
**New Appointment…** under **Weekly Appointments** opens the same form
with the card’s client or group and **Weekly** selected. Changing the
selection keeps an explicitly entered time or length.

A one-time group appointment keeps its group and booked roster when the
group changes later. **Planned Attendees…** adds people to the visit.
The November 27 Mac verification build and the full Swift suite passed
with 114 product and 42 prototype tests. Store checks covered a group
member’s absence, a stale roster, an interrupted outbox write, retry,
and reopening a booking after its group membership changed.

In the November 27 native walkthrough, **⌘N** kept the displayed date.
The search offered both a fake member and their group for **Once**.
Arrow keys and Return chose the group, and the dated booking showed both
members on Calendar. The same form opened from the member’s card with
the group and **Weekly** selected. It retained an entered 14:10 start
and 20-minute length when the selection changed. Saving the group again
added the Monday weekly row. VoiceOver speech and signed sync remain
unverified.
[Behavior contract](Phase-B-design.md#first-pass-scheduling-and-manual-changes)

## Mac weekly schedules on client cards

In **Weekly Appointments** on a solo card or a group member’s card,
choose **Visits…** and select the week. The visit shows the actual date and
time, its status, and available actions. Moved visits show their original
date as well. Use **Restore Visit** for a skipped proposal and **Restore
Booking** to reinstate a cancelled booking at its last time. **Weekly
Schedule** contains the series actions. Ending repeats preserves booked
dates. Removing the schedule reviews bookings to cancel from today onward.

Calendar and Clients now share the same attendance controls. A finished solo
visit with a planned guest opens **Record Attendance…** and shows its roster.
If the plan changes after the shortcut appears, the store requires roster
review before booking or charging. The November 27 Mac verification build
and the full Swift suite passed with 113 product and 42 prototype tests.
Store checks covered moved bookings, skipped and cancelled weeks, an ended
revision with a retained booking, and a second connection adding a one-time
or recurring guest before a quick attendance save. The stale save changed
neither the booking history nor the package balances.

The November 27 native walkthrough in `dev.slotit.KeyboardVerification`
restored a skipped solo visit and a cancelled group booking from **Visits…**.
The moved group visit showed December 6 at 10 a.m. and its original
December 4 date. The finished solo visit opened the same roster from
Calendar and Clients, with the named drop-in and Guest unchecked. Both
attendance previews were dismissed. VoiceOver speech and signed sync
remain unverified.
[Behavior contract](Phase-B-design.md#standing-schedule-and-exceptions)

The following walkthroughs use the earlier weekly menu and labels.

On November 26, the native walkthrough edited a fake solo schedule and
a fake group schedule from the week of the booked December 5 visits. Each
review showed its confirmed booking. It ended both revised schedules from
the week of the booked December 12 visits, using the other member’s card
to end the group schedule. After relaunch, all four visits remained
confirmed on their original Saturdays at 8 a.m. and 9 a.m. The November 28
proposals kept their original times, and neither schedule proposed later
visits on December 19 or 20.

Both Mac Debug builds succeeded. The Swift suite passed 85 product and
42 prototype tests. The store regression checks cover selecting a booked
week from a client’s standing schedule, saved-visit review, changing
weekday, ending from a booked week, and persistence. VoiceOver speech and
signed sync remain unverified.

In the solo add walkthrough, the form opened with the fake client from the
card, 9 a.m., and 60 minutes. Saving Wednesday at 8:15 a.m. from December 2
updated the card and showed proposals on December 2 and 9. The card and
December 9 proposal survived relaunch. The group form still opened for the
group. Both Mac Debug builds and the 85 product and 42 prototype tests
passed.

In the skip walkthrough, a fake solo client and group each skipped the
Sunday, December 6 proposal by choosing Wednesday of that week. Both
pickers disabled skipping for the confirmed December 13 visits. The other
member’s card showed the group visit was already skipped. On relaunch,
both December 6 proposals stayed gone, December 13 stayed confirmed at the
original times, and the November 29 and December 20 proposals remained.
Both Mac Debug builds passed, along with 86 product and 42 prototype
tests. The store checks covered one-date skips and a booking saved by
another connection before skip confirmation.

In the restore walkthrough, the fake solo and group December 6 skips
returned as gray proposals with **Book this visit** at 8 and 9 a.m.
The picker disabled restoration for an unskipped week and a confirmed
booking. Both proposals survived relaunch. The December 13 bookings
stayed confirmed and the December 20 proposals kept their times. Both
Mac Debug builds and all 87 product and 42 prototype tests passed. Store
checks covered cancelled bookings, an occupied slot, retry and rollback,
a second skip of the same week, and replay arriving before the skip.

In the single-week booking walkthrough, the solo card showed a skipped
week and the group card showed a trainer block. Both pickers showed their
confirmed December 13 visits as already booked. From the cards, reviewing
the date and time and booking December 6 saved one solo visit at 10 a.m.
and one group visit at 11 a.m. The other member’s card showed the group
visit as booked. After relaunch, the December 6 visits were booked,
December 13 stayed confirmed, and December 20 still had gray proposals.
Both Mac Debug builds and 88 product and 42 prototype tests passed.
Store checks covered read-only review, booked and skipped dates,
rejection when a block was added during review, and preservation of
other weeks.

In the booked-visit cancellation walkthrough, the fake December 6 solo
and group bookings had moved to December 7 at 8 and 9 a.m. Choosing their
original week from the cards showed those actual dates and times. A
separate attended visit displayed the attendance safeguard and disabled
cancellation. After cancelling the two moved visits and relaunching,
both were gone from December 7 and their December 6 proposals stayed
hidden. December 13 remained confirmed and December 20 remained gray.
Both Mac Debug builds and all 89 product and 42 prototype tests passed.
Store checks covered attendance saved during review, a competing move
and confirmation, preservation of the ledger, and a retained booking
after a weekly schedule ended.

In the cancelled-booking restore walkthrough, both fake December 6
occurrences showed their last booked times on December 7. The solo card
named the appointment occupying 8 a.m. and disabled restoration until
the time was freed. The group booking restored at 9 a.m. from the
other member’s card. After relaunch, both showed **Booked** on December 7,
December 6 stayed hidden, December 13 stayed confirmed, and December 20
kept its gray proposals. The Mac Debug builds and 90 product and 42
prototype tests passed. Store checks covered a competing booking saved
after review, interrupted outbox writes and retry, preservation of ledger
history, and the distinction between a skip and a cancelled booking.

In the booked-visit move walkthrough, the cards found two fake bookings
from the original December 6 week at their December 7 times. A confirmed
December 13 visit offered no move, and an occupied destination named its
booking. After choosing free times, the solo and group bookings moved to
December 8 at 9 and 10 a.m. The blocking booking kept its 8 a.m. slot.
After relaunch, December 6 and 7 showed neither moved visit, December 13
stayed confirmed, and December 20 kept its proposals. Both Mac Debug
builds and 91 product and 42 prototype tests passed. Store checks
covered a confirmation or attendance saved during review, a destination
with another standing visit, retries, and preservation of ledger history.

The owner approved finishing the remaining weekly visit actions together.
The Mac walkthrough confirmed and unconfirmed moved solo and group
bookings from their cards. After relaunch, the solo visit remained
**Booked** at 9 a.m. on December 8 and the group visit remained
**Confirmed** at 10 a.m. Both December 13 bookings kept their
confirmation and December 20 kept its proposals.

From the cards, the walkthrough cleared, marked No Show, and corrected
solo attendance, then applied an eligible prepaid session. It also
applied a prepaid session to a finished group booking, recorded
attendance for another week, and cleared it from the other member’s
card. Clearing returned the session. After relaunch, the prepaid
solo and group visits showed **Attended** and the cleared visit
offered **Record Attendance…**. A future moved visit offered no
attendance action. Both Mac Debug builds and 92 product and 42 prototype
tests passed. The store regression checked stale confirmation revisions
and preservation of other dates.

## Mac keyboard driving

Use **⌘1** for Calendar and **⌘2** for Clients. Opening Clients focuses
search. Use **⌘F** to return to search, Up or Down to highlight a matching
client, and Return to open the match. Use **⌘E** to edit the selected
active client's profile, **⌘S** to save it, and **⇧⌘A** to switch lists.
**⌘N** adds a client in Active and opens the booking editor in Calendar.
Find these actions in the File, Navigate, and Clients menus.

On November 25, the isolated Mac walkthrough used **⌘1**, **⌘2**, and
**⌘F**, selected a search match with arrows and Return, and checked that
an unmatched query could not open an unrelated profile by shortcut.
**⌘E** focused First name, Tab and Shift-Tab crossed Notes, and Return
kept two lines in Notes when saved with **⌘S**. The walkthrough checked
an existing client in Archived, disabled Add and Edit there, adding
clients with **⌘N** and **⌘S**, Calendar's booking shortcut, and **⌘[**
and **⌘]** history. VoiceOver speech remains open.

A follow-up check reproduced Tab moving focus below the visible profile.
The updated isolated build scrolled to Postal code / ZIP, Notes, and a
URL field, and scrolled back up on Shift-Tab. In Add Client, tabbing to
Notes also kept the caret visible. The same run selected Terry Walkthrough Example,
the second **Ter** match, with two Down presses and Return.

## Mac Create Client

Choose **Create Client** in Clients with **⌘N**, or from Calendar with
**⇧⌘N**. The blank card opens on the right, with the cursor in First name.
The sidebar stays available. **⌘F** moves to search, and typing or using
the arrows leaves the new card open. Return opens the highlighted client.
Use **New Client Drafts** in the sidebar to return to a draft. **Save
Client** or **⌘S** saves it and opens the saved profile. Cancel asks before
discarding a changed card.

On November 26, the isolated Mac walkthrough opened the blank card from
Calendar and opened a second from Clients. Search and opening another card
preserved the first draft. Quit from Calendar counted one changed group
and two new clients in one warning. Review kept both drafts and returned
to the first new card when only those drafts were changed. **⌘S** saved
the first draft and kept the second available. After leaving without saving
and relaunching, only the saved client appeared in search. The sidebar plus
opened with the existing query, Escape kept a changed draft at the discard
prompt, and Discard Draft returned to the same search. Both Mac Debug builds
and all 112 Swift tests passed. VoiceOver speech remains unverified.

In a follow-up fake-data walkthrough, Tab scrolled from Notes to **Add File**
and **Add URL** above the fixed footer. A new URL's name, address, and remove
control came into view when focused. Shift-Tab also revealed the remove
control when returning from the URL address.

## Mac profile draft safeguards

A pencil marks each client with an open profile editor. Saving or
cancelling removes that client's pencil. Quit and Close warn about
changed profiles, groups, and new-client drafts, including drafts on other
clients and those hidden by search. **Review Changes** opens the first
changed draft and keeps the others. **Leave Without Saving** allows departure.
Escape dismisses either warning and leaves the workspace and drafts
as they were.

The inline group walkthrough triggered one Quit warning for a changed
profile and a changed group. Review kept the typed nickname and the staged
member. A group-only Quit from Calendar offered to return to the group draft.

On November 25, the isolated Mac walkthrough used two fake clients and
the existing `dev.slotit.KeyboardVerification` bundle ID. Both pencils
showed while editing. **⌘Q** caught a change on the other client, and
**⌘W** counted both drafts with one hidden by search. Review preserved
the typed text. **⌘S** and **Cancel** cleared their respective pencils.
Closing an untouched editor raised no warning. Leave Without Saving
discarded the changed draft on Close and on Quit. After relaunch, the
saved change remained and discarded changes stayed out of both profiles.

In a follow-up with the same bundle ID, Escape closed an untouched
profile editor and cleared its pencil. Escape from a changed nickname
or Notes opened the discard warning. Return chose **Keep Editing** and
preserved the draft. **Discard Changes** closed the editor and kept the
saved profile. The **Cancel** button showed the same warning.
The same verification bundle confirmed that Escape and Return dismiss
the warning and return to the previously focused field with its draft
text intact. The warning starts on **Keep Editing**. **Discard Changes**
and Escape on an untouched profile still close the editor.

In the same verification bundle, Escape on the **⌘Q** and **⌘W**
warnings kept the workspace open and preserved the current field and
typed text. The Close check also preserved a second draft hidden by
search. Return still reviewed the changes, and **Leave Without Saving**
still quit the verification app.
VoiceOver speech remains open.

## Mac saved profile Undo and Redo

The Edit menu offers **Undo Edit Profile** with **⌘Z** and **Redo Edit
Profile** with **⇧⌘Z** for saved edits to existing client profiles in the
current workspace. Typing uses text undo and redo. Finish or cancel the
visible profile draft to use saved history. Saving a new profile edit
clears Redo. Archiving or restoring a client clears that client's history.

On November 25, the Mac Debug build and all 60 product and 42 prototype
tests passed. Temporary stores verified linked revisions and outbox
entries, bookmark recovery, reopen, rollback on an interrupted write and
retry, and rejection of stale profiles and local file links. An in-process
AppKit and model check verified menu titles, shortcut modifiers and
action dispatch, repeated undo and redo across two clients, a new edit
after undo, text undo precedence, and refresh on a stale edit. In the
isolated Mac walkthrough the Edit menu showed the named Undo and Redo
actions. The menu and shortcuts reversed and reapplied two saved edits,
ordinary typing had its own Undo and Redo, and a new save cleared Redo.
Relaunch kept the saved profile and cleared the menu history.
VoiceOver speech remains open.

## Mac appointment files and URLs

Booked and confirmed cards offer **Files** and **URLs** when the client has
those references. A single item opens directly. With several items, the
button opens a menu using the names from the client profile. The profile
editor shows **Name** with the filename or URL.

On November 25, the Mac Debug build and all 57 product and 42 prototype
tests passed. In the isolated Mac build, a single file and a single URL
opened in their default apps. After adding a second of each, the appointment
menus listed the saved names and opened the selected items. The menus
remained available on confirmation and after relaunch. The booked card
still opened its time editor. VoiceOver speech remains unverified.

## Mac client profiles, archive, and purchases

The Mac **Clients** view can add clients with **+**, filter the selected
**Active** or **Archived** list by name or nickname, and clear the search.
Profiles have separate first and last names, an editable nickname that
defaults to the first name, four address fields, and growing multiline
notes. The profile scrolls and can hold multiple file links and URLs.

**Archive…** asks for confirmation. It stops new standing proposals from
the practice-local date and keeps dated bookings and ledger history.
**Restore** moves the client back to **Active** and resumes proposals from
that date. Both lists offer **Session Log** and **Purchase Log**. The latter
shows the date, sessions bought, and amount paid for each purchase.

On November 25, the Mac Debug build and all 57 product and 42 prototype
tests passed. The store tests verified structured fields across reopen,
atomic file-link and outbox writes, archive and restore, retained bookings,
attendance and purchases, and rejection of a stale restore. In the isolated
Mac app, `Ter` found Terry Example and Terrance Example. The walkthrough
checked both lists, clear search, archive cancellation and confirmation,
restore, and both logs for a recorded eight-session purchase. Enter kept
five lines in Notes, and the saved profile and links reopened after relaunch.
The test file and URL launched their default apps. VoiceOver speech remains
open.

The updated Debug build kept the sidebar at the same left edge and width
when switching from Active to an empty Archived list. The native check
also verified that **+** was enabled in Active and disabled in Archived.

## Mac Clients and Session Log

**Clients** opens in the main window with the client list on the left and
the selected profile and balance on the right. **Edit Profile** lets the
trainer update the name, nickname, address, phone, email, and notes in
place. **Session Log** opens a separate view of purchases, applied refunds,
and recorded visit outcomes. **⌘[** goes back and **⌘]** goes forward
through the calendar, selected profiles, and session logs.

The November 25 build used **Add Sessions…** to record a manually entered
charge. The current [solo purchase form](#mac-solo-package-purchases-and-sales-tax)
uses configured pricing and sales tax.

On November 25, the Mac Debug build and all 55 product and 42 prototype
tests passed. The native fake-practice walkthrough used both shortcuts to
return from the Session Log through two selected profiles to the calendar,
then reopen the same log. A nickname draft survived leaving and returning
to the profile, and reopening SQLite found the saved nickname. Adding two
sessions for CAD 120 raised the remaining balance from nine to eleven.
The store checks covered applied refunds, corrected visits, and isolation
between client logs. VoiceOver speech remains unverified.

## Mac prepaid purchases and balances

The initial Clients sheet showed sessions bought, used, and remaining.
**Record Purchase** saved the practice-local purchase date, session count,
and amount paid in CAD. Those purchases remain available in the
[solo client's Purchase Log](#mac-solo-package-purchases-and-sales-tax).

Booked visits for clients with a purchase show the current sessions left.
The booking editor shows the same count. The card starts blending from the
accent color toward red below five sessions, reaching red at one session
left and staying red as the balance drops further. Purchases, attendance,
and corrections update the count and tint.

On November 25, the Mac Debug build and all 55 product and 42 prototype
tests passed. In a native test window with fake clients, recording 10
sessions for CAD 750.50 showed 10 bought, zero used, and 10 remaining.
Choosing Attended showed 9 left on the card, and changing to No Show put
it back to 10. The booking editor showed the same count. Cards with four,
two, and one session left showed progressively warmer tints. Reopening
SQLite preserved the purchase and balance. The store test also verified
rollback on an interrupted outbox write and a single credit on retry.
VoiceOver speech remains unverified.

## Mac attendance corrections

Right-click an **Attended** visit and choose **Clear attendance** to return
its session charge, including any guest fraction. The label shows the
amount, such as **Clear attendance (return 1 session)**. A recorded
**No Show** can be changed to **Attended** or cleared. An action with no
charge difference shows **no session change**. Clearing a finished visit
makes **Attended** and **No Show** available again.

On November 25, the Mac Debug build passed and the native menu on an
attended fake visit showed one attendance action, **Clear attendance
(return 1 session)**. Selecting it restored the balance from nine to ten.

Before the menu was simplified, all 54 product and 42 prototype tests
passed. A fake-practice run through the calendar model returned 1.25
sessions when switching to No Show, used 1.25 when switching back, and
returned 1.25 when clearing. Reopening preserved the balance, confirmation,
and linked history. An interrupted outbox write rolled back, retry applied
the change once, and a stale menu choice was refused. The native menu check
exercised both switches and clear on a confirmed card and checked the
return, use, and no-session-change labels. VoiceOver speech remains open.

## Mac visit attendance

Right-click a booked or confirmed visit after it ends and choose **Attended**
or **No Show**. The choice saves immediately. An attended visit uses one
session plus any guest usage already set for that visit. **No Show** uses
zero sessions. The card shows the outcome alongside its booking status.

On November 25, the Mac Debug build and all 53 product and 42 prototype tests
passed. The calendar model recorded both choices against a fake practice.
An elapsed visit stayed unrecorded until an outcome was chosen, a future
visit was refused, and retrying either action wrote one outcome in total.
Attended used one session and No Show used zero. Reopening SQLite preserved
the outcomes, balances, and confirmation. The native menu click-through and
VoiceOver speech remain unverified.

## Mac visit confirmation menu

Right-click a visit and choose **Lock Time** to protect the selected date
from moves. **Unlock Time** makes it eligible to move again. The card
shows a lock and **Time locked**.

In the isolated Mac Debug build, confirming Robin Example at 11 a.m. blocked
the drop of Jamie Example at 11 a.m. Both times stayed in place. Unconfirming
Robin kept the 11 a.m. booking and let the same drop open a review proposing
Jamie at 11 a.m. and Robin at 12:30 p.m. Cancelling the review preserved both
times. The Mac build and all 52 product and 42 prototype tests passed. The
tests covered outbox rollback and retry, reopening, a stale move after
reconfirmation, and confirmation replay out of order. Signed product sync
and VoiceOver speech remain unverified.

## Mac day timeline and visit insertion

The day timeline shows weekly visits and dated bookings as scheduled
appointments. Drag a card to
move it in 15-minute steps. Hold the pointer near the top or bottom of the
visible timeline to scroll while dragging. The drop follows the preview
as the timeline moves. Releasing outside the timeline cancels the move
and leaves the card ready to pick up again. Focus the card and press Return to enter an exact
date and start time. If a same-day move overlaps an unconfirmed booking,
SlotIt proposes moving it forward and shows each affected visit before
**Save moves**. A confirmed visit stops the insert. Cross-date moves and
duration edits use the existing destination checks for one visit.

On November 26, the isolated Mac walkthrough dragged a fake appointment
to the bottom edge and dropped it at 12:15 p.m. After scrolling the
timeline down, dragging to the top edge scrolled up and dropped it at
11 a.m., using the scrolled time. Releasing outside the timeline left
the appointment and its time intact. The next drag picked up and moved
the same card without reopening the view. The Mac verification build
succeeded and 80 product and 42 prototype tests passed. A sustained hold
at the edge and cancelling a held drag on a physical trackpad remain
unverified.

On November 24, the isolated Mac Debug build booked Jamie Example's 3 p.m.
proposal and dragged it to 11 a.m. The review showed Robin Example moving to
12:30 p.m. Cancel preserved both original times. Saving applied both moves.
Return opened the exact-time editor, which moved Jamie to November 25 at
2:07 p.m. The next Tuesday still showed Jamie's 3 p.m. standing proposal.
Relaunch preserved both saved times. With Robin confirmed in the fake
practice, a conflicting drop showed an error and preserved both bookings.

The Mac scheme built, and 51 product tests and 42 prototype tests passed.
The new store checks covered a three-visit chain, a stale preview after a
trainer block or confirmation, an interrupted outbox write, and retry. An
insert and its outbox writes commit together. Physical trackpad and VoiceOver
speech checks remain open.

## Representative practice verification

On November 24, the run used 30 fake clients, 36 standing slots, and 576
visits over 16 weeks. Visits lasted 60–90 minutes. The fixture included
purchases, client rates, a guest, attendance, cancellations, and no-shows.
The recovered SQLite file was 768 KiB and contained 597 booking operations
and 618 ledger operations. Its appointment and ledger outboxes contained
596 and 617 entries respectively.

The vacancy check offered four Wednesday moves from 3:30 p.m. to 11 a.m.
and accepted November 25 and December 9. December 2 and 16 kept their
3:30 p.m. proposals. On December 23, both clients returned to their usual
proposals. The ledger checks preserved the guest visit's 1.25-session
debit and $110 value until an explicit correction. The test also verified
the separate cash total and a two-session, $140 refund.

The first Debug run found that a week booking preview rebuilt the schedule
for each proposed visit. Preview and batch booking now reuse one database
snapshot per transaction. Batch saves check earlier selections before
writing the next visit. Week reads share one standing schedule, and
appointment reads fetch client records together. In Debug, median week
preview fell from 1,037 ms to 52 ms, and the week schedule read fell from
240 ms to 57 ms. The 16-week booking setup fell from 16.9 seconds to
0.67 seconds.

| Local read | Release median | Release p95 |
| --- | ---: | ---: |
| Calendar day | 25.07 ms | 25.60 ms |
| Calendar week | 25.97 ms | 26.38 ms |
| Week booking preview | 25.66 ms | 26.24 ms |
| Four vacancy suggestions | 19.49 ms | 20.60 ms |
| Historical daily value | 24.69 ms | 25.12 ms |
| Client balance | 13.87 ms | 14.18 ms |

Timings are warm reads from the Swift store on arm64 macOS 27.2.1
(26B131), Swift 6.4.2, using temporary local SQLite databases. Each row used
30 measured repetitions after one warm-up, with 12 for the week booking
preview. Read checks wrote zero booking or ledger operations. The run
measures backend calls. Mac UI rendering and signed device delivery remain
separate checks.

An injected outbox failure interrupted the second vacancy booking. A separate
failure interrupted the refund. Reopening preserved the prior state and
outboxes in both cases, and retries saved each change once. Two independently
edited SQLite copies converged after replaying a move versus cancellation
and two incompatible attendance corrections. Both candidate times stayed
held until schedule resolution. Resolving the schedule and ledger in either
order preserved the other stream's dispute until its own resolution.

The upgrade preserved all 30 client IDs, 576 visit IDs, and the pending
booking work. The migration backup passed an integrity check from a
standalone file, including the committed name change. A fresh store
recovered the mature schedule, ledger, balances, daily value, and pending
work from a checked SQLite copy. Migration now checks that its backup is out
of WAL mode and passes SQLite's quick integrity check before upgrading the
source. Product export and Replace, account isolation, and signed
rotating-zone restore remain pending.

The full package suite passed 49 product tests and 42 prototype tests. The
representative scenario also passed in Release, and the Mac sources passed
Swift 6 type checking for the macOS 14 target. See the
[verification command](building.md#representative-practice-verification).

## Attendance, prepaid sessions, and daily value

On November 24, the full Swift package run passed 48 product tests and 42
prototype tests. The Mac sources passed Swift 6 type checking for macOS 14.

One attended visit uses one prepaid session, with optional guest usage in
quarter-session units. Missed visits default to zero. The practice can allow
an explicit one-session charge on a late cancellation or no-show. The
backend uses CAD and an initial visit rate of zero until a rate is entered.
Discounted payments affect cash collected. Daily visit value uses the
applicable practice, client, and guest rates and retains them with each
recorded outcome.

In a fake practice, a day estimated at $180 dropped to $100 after an
uncharged no-show. A discounted $750 payment stayed in the separate cash
total. A guest visit applied the client usage override and the visit price
override. Its actual date drove attendance history and recorded daily value.
Advancing the clock alone created no charge.

SQLite tests checked a migration backup, eligibility, atomic reconciliation,
rollback during a combined cancellation and charge, preview revalidation,
and repeat saves. Duplicate attendance charged once. Competing initial
outcomes withheld their debit, incompatible corrections kept the prior
settled charge, and over-limit competing refunds preserved the prior refund.
Reinstated and moved bookings kept their cancellation outcomes pending
explicit correction. Replay checked both delivery orders with separate fake
SQLite stores. Mac ledger controls and signed CloudKit delivery remain
future checks.

## Booking lifecycle and schedule conflicts

On November 24, the full Swift package run passed 38 product tests and 42
prototype tests. The Mac sources passed Swift 6 type checking for macOS 14.

A weekly preview wrote zero operations. A seven-date selection could commit
its selected standing visits together, and an eighth date was refused.
A second connection's trainer block and an interrupted outbox write each
left the whole selection unsaved. Retrying a successful selection wrote no
duplicates. Reopening SQLite preserved a visit's identity and original
standing date through confirmation, a move, cancellation, and reinstatement.
A confirmation from a second connection invalidated a pending automatic
move and rolled back the rest of that selection.

In two copies of the same fake practice, one edit moved Jamie Example from
noon to 4 p.m. while the other cancelled noon. Both replay orders produced
the same two holds. An incomplete resolution was refused, and an interrupted
resolution left both holds in place. Choosing the confirmed move freed noon
and kept 4 p.m. occupied. Choosing the cancellation on the alternate replay
freed both. Additional cases checked divergent moves, overlapping independent
bookings, identical standing commits, missing predecessors, and duplicate
delivery. The migration kept prior booked times, occurrence identity, and
pending operations.

The existing Mac booking and move controls use the updated validation. Mac
controls for the new lifecycle and conflict actions and signed CloudKit
delivery remain future work.

## Temporary vacancy backend

Robin Example normally comes at noon on Wednesdays. During Robin's absence,
the preview offered four 90-minute noon moves for Jamie Example, who normally
comes at 3 p.m. Two moves were accepted.

| Wednesday | Jamie before acceptance | Jamie after reopening SQLite | Robin during the scenario |
| --- | --- | --- | --- |
| November 25 | 3 p.m. standing visit | Noon booking | Away |
| December 2 | 3 p.m. standing visit | 3 p.m. standing visit | Away |
| December 9 | 3 p.m. standing visit | Noon booking | Away |
| December 16 | 3 p.m. standing visit | 3 p.m. standing visit | Away |
| December 23 | 3 p.m. standing visit | 3 p.m. standing visit | Noon standing visit |

On November 24, the full Swift package run passed 11 product tests and 42
prototype tests. The five new cases used a fixed clock and temporary SQLite
databases. They verified repeatable previews with zero writes, full-duration
availability and overlap checks, stable occurrence IDs and retry without
duplicate writes, rollback when a second connection takes a slot after
preview, rollback on an outbox failure, and migration of prior appointment
history. Withdrawing the absence input also left the accepted booking in
place and prevented an overlapping standing booking.

This first run supplied the absence and time windows directly to the backend.

## Saved client absences and weekly availability

On November 24, the full Swift package run passed 16 product tests and 42
prototype tests. After closing and reopening SQLite, Robin Example's saved
absence from November 25 through December 16 and Jamie Example's Wednesday
availability reproduced the four noon suggestions above. Accepting two
preserved both occurrence IDs. Repeated previews wrote zero operations.

An 89-minute availability window excluded the 90-minute move. Changing
availability or withdrawing the absence from a second connection after
preview prevented a stale save. Withdrawing the absence restored eligible
standing visits and cleared its review flags while retaining committed
booking times. The tests also checked the 23-hour spring-forward day in
Vancouver, migration of prior clients and bookings, and rollback and retry
after a scheduling outbox write failed.

This backend supports one hard availability window per weekday with an
optional preferred window. Mac controls and signed sync of the new operations
remain future work.

## Partial-day client absences

On November 24, the full Swift package run passed 19 product tests and 42
prototype tests. After reopening SQLite, Robin Example's 1–2:30 p.m. absence
vacated the noon standing visit and left the 2:30 p.m. visit and the
following Wednesday available. Withdrawal from a second connection restored
the noon visit and invalidated Jamie Example's stale noon suggestion.

A separate case kept a committed noon booking occupied and flagged only it
for review. Withdrawal cleared the flag. The tests also checked retry with
the same absence ID, zero writes from preview, the atomic local outbox path,
and practice-time handling of spring gaps, repeated hours, and midnight.
Mac controls and signed sync remain future work.

## Partial-day trainer blocks

On November 24, the full Swift package run passed 23 product tests and 42
prototype tests. A saved 1–2 p.m. trainer block flagged two existing
bookings after SQLite reopened. Both kept their original times and occupancy.
Moving one booking out of the interval cleared its review flag, and
withdrawing the block cleared the remaining flag.

Separate cases rejected overlapping manual bookings, standing commits, dated
moves, and stale vacancy suggestions. Visits touching a block endpoint could
still be booked. Blocked standing visits appeared in the list of visits
needing a new time. A stale selection saved no bookings, and an injected
outbox failure rolled back both block creation and withdrawal. Retrying each
edit produced one local operation and one outbox entry. The Mac app sources
also passed Swift 6 type checking for the macOS 14 target.

This backend supports blocks on one practice-local date. Mac controls and
signed sync remain future work.

## Client records and practice hours

On November 24, the full Swift package run passed 30 product tests and 42
prototype tests. The Mac app sources passed Swift 6 type checking for the
macOS 14 target.

Reopening SQLite preserved contacts, notes, active dates, and stable
labelled web and desktop file references. The desktop file location stayed
in the local locator table. An edit from a second connection rejected a
stale profile revision. Deactivating a client suppressed new standing
proposals and kept committed appointments visible and available in review.

Practice hours defaulted to 08:00–22:00. The tests covered split hours, closed
days, touching boundaries, overnight visits, and the spring clock change.
New saves outside hours were refused, and existing bookings kept occupying
their times when hours changed. A second connection's hours or active-date
edit invalidated an outstanding vacancy suggestion.

An upgrade of a temporary legacy database preserved client IDs, standing
slots, availability, and booked times. The pre-migration SQLite copy passed
an integrity check, opened read-only, and contained a committed WAL record.
Profile and hours edits rolled back when outbox writes were interrupted.

Mac controls for editing profiles and hours, opening desktop references, and
signed sync of the new records remain future work.

## First Mac slice

The calendar opens to today. Add a client, book a dated appointment, and move
it with the date and time fields. The practice keeps its original time zone
and stores dates and times locally in SQLite. An overlap is refused without
changing the prior booking. **Help > SlotIt Help** includes the first calendar
topic.

On November 24, the package tests passed. An isolated Mac app run used the
same app model to add Jamie Example, book at 9 a.m., and move the booking to
11 a.m. A second process reopened the practice and found the same client and
moved booking. The native Help menu opened the window and the bundled
contents link resolved to the topic. The owner subsequently reported testing
the first Mac slice.

## Standing weekly appointments

**Add standing appointment** uses the first date to set the weekday and start
of the series. Opening a matching day shows the unbooked visit. **Book this
visit** saves that date once. A move keeps the original occurrence ID, so the
old slot does not return as an unbooked visit. A booked appointment takes
precedence over an overlapping unbooked visit.

On November 24, the Mac build and package tests passed. An isolated app run
opened the first slice's database and retained its existing dated booking.
Through the app model it booked a Wednesday standing visit at 3 p.m., moved
it to noon, and found the following Wednesday still unbooked at 3 p.m.
Both results survived relaunch. The run exercised the model behind the
controls.

A separate November 24 walkthrough used the Mac controls in an isolated
Debug build with a fake client. After quitting and relaunching, Wednesday,
November 25 showed only the moved noon booking. Wednesday, December 2 still
offered **Book this visit** at 3 p.m. The forms displayed the intended start
times, but their macOS accessibility values reported times eight hours
earlier in this run. VoiceOver speech remains unverified.

## What is settled

- The owner confirmed on November 25 that current development records are
  disposable. Until the owner declares SlotIt released, schema changes can
  reset development data instead of migrating it. Release and real-client
  checks remain in effect.
- ADR-001 was approved on 2026-11-08. The approach is native Apple apps, a
  shared Swift domain, device-local GRDB storage, and immutable operation
  sync through `CKSyncEngine`. The first release supports one practice per
  Apple ID and uses device protection without an app passphrase. [ADR-001](ADR-001-shared-engine-persistence-and-sync.md#key-decisions)
- The signed November 24 proof of concept delivered changes both ways without
  relaunch. The open Mac fetched on foregrounding, and the open iPhone fetched
  when Wi-Fi returned. The verdict was **Fit to harden later**. Use the chosen
  stack for product slices. Passive delivery to a background Mac and
  cellular-only iPhone delivery remain unverified. [Device evidence](PoC-findings.md#two-device-live-sync-test-2026-11-24)
- The owner approved rotating CloudKit data zones for production restore on
  November 24. The protocol supports verified abort before cutover and
  forward recovery after it. It still needs signed validation. [Restore decision](ADR-001-shared-engine-persistence-and-sync.md#approved-production-restore-2026-11-24)

## What comes up as the app grows

- Carry scheduling exceptions into Mac design alongside attendance and
  ledger workflows. Use working Mac slices to settle the
  daily-use scope with the owner. [Open choices and suggested defaults](Phase-B-design.md#7-owner-decisions)
- After the owner accepts the Mac app, settle the detailed iPhone workflows
  and run signed Mac–iPhone checks in the dedicated development environment.
  Include account isolation, retries, conflicts, rotating-zone restore,
  background delivery, and cellular delivery. [Product acceptance](Phase-B-design.md#8-milestones-and-acceptance)
- Complete the applicable signed checks and recovery drill before real-client
  use. Production schema promotion requires separate owner authorization.
  Licensing and distribution are still open. [Release and real-data checks](Phase-B-design.md#8-milestones-and-acceptance)
