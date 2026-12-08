# SlotIt for iPhone: scope and open issues

Planning baseline, December 2, 2026. The owner considers the Mac app
substantially feature-complete, with feedback from people running practices
still to come. The working assumption for iPhone is **workflow parity with
the current Mac app**, including occasional tasks such as editing prices and
recovering SlotIt data. Each workflow should preserve the Mac app’s results and
safeguards and have a route suited to a phone. The
[development plan](ios-development-plan.md) gives the build order and owner
tryouts. The owner confirmed the Mac meets their daily-use needs and
approved development across all stages. The Mac Release 1 declaration
remains a separate decision.
[Acceptance contract](Phase-B-design.md#8-milestones-and-acceptance)

There are no client records on the Mac to carry forward. The owner confirmed
that the current development database can be wiped. Start with clean stores
and fake data. Retaining or migrating today’s database is outside the
iPhone work. Backup, recovery, and compatibility checks for future SlotIt
records still apply when those records are supported.

## Repository and existing code

Build the iPhone app in this repository in `Apps/SlotItiOS/`,
with the **SlotIt iPhone** application target and shared scheme in
[`SlotIt.xcodeproj`](../SlotIt.xcodeproj/project.pbxproj). The Mac keeps its
existing application target and bundle identifiers.
[`Package.swift`](../Package.swift) already declares iOS 17 and macOS 14 as
the current platform floors.

- Reuse [`SlotItDomain`](../Packages/SlotItDomain) for recurrence, bookings,
  attendance, prices, ledger rules, and reporting. Reuse
  [`SlotItStore`](../Packages/SlotItStore) and its background reader for local
  GRDB transactions, snapshots, and projections. Local edits and their
  pending sync intent commit together. The existing
  [store tests](../Packages/SlotItStoreTests) are the starting point for
  checking both apps against the same rules.
- Build a native SwiftUI phone workspace. Mac navigation, draft guards,
  gesture handling, and parts of Calendar, Clients, Help, and backup depend on
  AppKit. [`CalendarPractice`](../Apps/SlotItMac/SlotItApp.swift) also owns Mac
  startup, view refreshes, command coordination, and Undo. Share portable
  coordination where it preserves the same behavior, especially save reviews,
  stale-edit checks, parsing, and refresh after a committed change.
- The Mac’s default workspace is local. Both app targets share a sync
  adapter for signed fake-practice trials in the dedicated development
  container. The archived iPhone project and adapter record the earlier
  prototype data model and container.
  [Prototype archive and findings](PoC-findings.md)

The native app runs with the shared `SlotItStore`, `SlotItDomain`, and
GRDB. See [status](status.md#current-focus) for current Simulator and
signed device evidence.

The workspace menu stays at the upper left and shares the toolbar row with
**Today** in Calendar and Overview. It opens **Calendar**, **Clients**,
**Overview**, and **Settings**. **Back** and **Forward** share one compact
control at the bottom left. Both appear when either direction is available.
An unavailable direction is disabled. A new destination clears Forward.
Back and Forward retrace workspace destinations, client screens, and
Calendar drill-downs. Returning from a Calendar jump restores the source
History filter or expanded Overview subtotal. Forward reopens the visited
date and selection. Closing a sheet returns to the workspace’s current
screen.

The menu button has a red dot whenever either **Clients** or
**Review Sync Issues** does. **Clients** uses the same awake issues as the client rows and Session
Log. **Review Sync Issues** appears when a conflict or iCloud recovery needs
attention. It opens the existing review for the affected item. Normal sync
progress and offline queued edits are visible under **Settings > iCloud**,
where **Sync Now** is also available.

## Mac workflows to carry over

| Area | iPhone coverage to plan |
| --- | --- |
| Calendar and navigation | Day, Week, Month, and Year. Keep Today, a date picker, period paging, the calendar clock, current-time cues, visit and blackout visibility, Week and Month client filtering, and Month overflow that exposes all visits. Jump from Year to Month to Day, and from a visit in Week, Month, History, or Overview to its selected Day card. Returning restores the relevant date, filter, expanded row, and reading position. Calendar and Overview retain separate dates. [Calendar contract](Phase-B-design.md#mac-calendar-sessions-and-purchase-follow-up) |
| Dated bookings and moves | Book a solo or group visit from Calendar or a client, prefill the date and a chosen empty time, and make start and duration quick to edit. Preserve shorthand if the phone offers free-text time entry. Commit a projected repeat, move or cancel a booking, and restore it after checking the time again. **Lock Time** and **Unlock Time** record or withdraw confirmation for the dated slot on Mac. Preserve the review for displaced bookings and a second standing visit on the destination date. Use the calendar time zone and the store’s overlap, availability, midnight, and daylight-saving rules. [Calendar Help](../manual/ios/day-calendar.md) |
| Repeats and blackouts | Create standing appointments with the existing presets and custom weekdays and interval. Save the series and first booking together. **Edit Visit…** opens on **This Visit** for a repeat. Choose **This and Future Repeats** to revise the series. Change **Repeats** before the visit starts to add repeats or keep one visit. Review later bookings before confirming cancellation. Skip or restore a single occurrence, or end a series from a date. Create, edit, skip, or end one-time, multi-day, and recurring calendar blackouts. Preview overlapping booked and standing visits, pause them while covered, and resume them when clear. Keep the edit, cancel without charge, and skip actions for paused visits. [Repeats and blackouts](../manual/ios/day-calendar.md#change-the-repeating-schedule) |
| Clients and references | Search Active and Archived, distinguish people with the same name, create and edit profiles, and archive or restore while keeping history. Carry over contact and address details, nickname, birthday, start date, notes, No Charge, default duration, and price-plan assignment. Keep available sessions, Purchases, History, group links, and labelled file and web references accessible from their existing contexts. Link and open web URLs. Phone handling of Mac file references needs a decision below. [Client Help](../manual/ios/client-history.md) |
| Groups and planned attendees | Create groups, set name and default duration, add and remove members, transfer eligible personal repeats, transfer ownership, and disband after reviewing booking and credit effects. Keep past groups and booked rosters, and assign any unallocated legacy group sessions. Plan a regular’s absence or named or unnamed drop-in for one visit or several repeats, choose the payer, review dates, and edit or stop the plan. Show a stale or disputed roster and the last successfully read data when available. [Group Help](../manual/ios/groups.md) |
| Attendance and notes | Record, correct, and clear solo, group, and drop-in attendance, including No Show and any prepaid, unpaid, or overage result. Preview whose session will be used, kept, or returned. Preserve payer, package eligibility, and recorded history. Add, edit, or clear the visit’s note, including booking a repeat with its note in one save. Show the current note and the previous eligible visit’s note and date. [Attendance and notes](../manual/ios/attendance.md) |
| History and follow-up | Show the searchable Session Log with History, Scheduled, Needs Attention, Skipped and Cancelled, and All Sessions. Preserve dated history, projected upcoming visits, participant-level charged and expected amounts, notes, and group context. Keep attention indicators, Sleep Until and Wake Now, and access to scheduling and payment actions. Review Payment can apply an eligible session, buy and apply, change the recorded payer where eligible, settle an overage, upgrade drop-in coverage, or include a drop-in without charge. [Session Log contract](Phase-B-design.md#personal-session-log) · [Payment review](Phase-B-design.md#review-payment) |
| Purchases and pricing | Record purchases with the buyer’s plan or a one-off override. Show receipt terms, payments, available sessions by duration and headcount, and transfer history for both people. Correct or remove eligible receipts, transfer unused sessions, and preserve the effects of already-used or transferred credit. Include the Mac pricing settings for currency, durations, prices by headcount, plans and default, tax, and quantity discounts. Preserve saved receipt terms and handle locale-specific number entry. [Purchases](../manual/ios/purchases.md) · [Pricing setup](../manual/ios/practice-setup.md) |
| Overview | Show Day sessions and Week, Month, and Year totals by client and group, with expandable visits, worked and upcoming hours, actual and expected amounts, currencies, and missing-data or review states. Keep the visit jump and return path. Use the same forecast, exact credit values, and per-visit rounding. [Overview contract](Phase-B-design.md#mac-overview) |
| Undo, drafts, and safe saves | Provide a discoverable route to the edits covered by Mac Undo and Redo. Preserve text editing, stale-edit and dependency checks, and explicit approval of destructive or multi-visit changes. Keep draft recovery, save failures, and refresh retry visible during navigation and across phone lifecycle events. [Undo contract](Phase-B-design.md#mac-keyboard-driving-and-undo--redo) · [Draft safeguards](Phase-B-design.md#mac-profile-draft-safeguards) |
| Local recovery, Help, and About | Carry over the outcomes of verified export and restore into an empty copy of SlotIt, with preview, pending-edit count, verification, and clear failure or retry states. Provide offline Help with iPhone steps and images, searchable topics, links, and enlargeable pictures. Include version/build copying, terms, the full Unlicense, dependency notices, and the SlotIt icon. [Recovery](Phase-B-design.md#first-local-mac-recovery-trial) · [Help contract](help.md) · [About](status.md#about-slotit) · [App icon](status.md#mac-app-icons) |

Use the Mac profile editor as the field-order baseline on both platforms.
Show name, session defaults, contact, address, dates, notes, and references
in that order on the editor and saved card. Show the solo session length
for clients who belong to groups. Put **Start date** next to **Birthday**
and use the practice time zone for the shared start date. Verify that the
date keeps the same calendar day across devices and that existing bookings
survive a date change.

With the keyboard open after typing a last name, scroll to
**Default session length** and open it. The form should stay
at the picker. Choose a length and verify that the name and length save
without contact details. When turning **Birthday** or **Start date** on,
keep the toggle in view and show the date control below it. In **New Client**,
**Price plan** shows the name of the configured default until the user
selects a different plan.

Pulling down in the **Clients** list or **History** runs the same iCloud
action as **Sync Now** before reloading the local list. A connected workspace
reopens an unfinished profile after relaunch, where the user can finish or
discard it before opening another draft.

In **Clients**, show a short ID only when profiles with the same name and
identity details share the same **Active** or **Archived** list. Archive one
of two indistinguishable namesakes and verify that neither profile needs an
ID in its own list.

Use the Mac calendar’s blue one-off, purple repeating, and muted blackout
styling on iPhone. A routine scheduled visit shows the name and time without
a **Booked** caption. Use the repeat and lock symbols for those states and
make their meaning available to VoiceOver. Keep blackout and review
messages visible on affected visits.

## Open issues and decisions

### First connection and recovery roles

The owner approved creating a local copy of SlotIt on iPhone and later publishing
it so an empty Mac can open it. The first signed trial starts on Mac. First
connection checks for an existing copy in iCloud and preserves both copies
when they differ. The owner can choose to open the copy in iCloud or continue
locally. Mac can replace the shared data with a backup. Either platform can
start over with an empty shared workspace and adopts verified replacements.
The owner approved resolving every supported conflict on either device.
[Earlier phone boundary](ADR-001-shared-engine-persistence-and-sync.md#ios-companion-boundary)
· [Production restore contract](ADR-001-shared-engine-persistence-and-sync.md#approved-production-restore-2026-11-24)

### Fit the work to touch and interruptions

Week and Year grids, the Day timeline, wide Session Log and Purchases tables,
price matrices, and multi-visit reviews need layouts that hold up at narrow
widths and large text sizes. Agree on what a date cell, visit row, and payment
review must reveal before opening detail. Give every hover, menu, keyboard,
and drag workflow a visible touch route, including the reason behind a charge
or warning. Keep explicit time editing alongside any drag gesture. Exercise
VoiceOver, Dynamic Type, the software keyboard, and accessible alternatives
to color for Calendar and attention indicators. A phone can be suspended or
terminated without a Mac-style Quit prompt. Resume unfinished profiles and
visit notes in the same local copy of SlotIt after termination. Revalidate the saved
revision before applying a resumed draft. Test interactive dismissal, double taps on Save, an
interruption during a save, and returning to a visit from History or Overview.
[Mac controls and shortcuts](../manual/mac/quick-reference.md)

### Make the full product data set sync safely

Use the [complete SlotIt sync contract](Phase-B-design.md#complete-slotit-sync-coverage)
for every saved SlotIt record, including records a workflow authors on
only one platform. Cross-check the normal write paths, the store’s
[backup stream inventory](../Packages/SlotItStore/PracticeStore+Backup.swift),
and the outboxes. Track dependencies, stable IDs, duplicate handling,
conflict resolution on both apps, and recovery for each operation.
The signed development trial shares one unnamed recurring guest for an
unchanged solo series with one acknowledged linked booking. It also verified
that an older iPhone kept an unsent booking while it waited for an update.
Verify linked moves, roster overrides, and recorded attendance before opening
delivery for those cases. Competing initial stop dates have a shared replay
and choice rule, and their signed trial remains open. Exercise interrupted
writes, retries, shuffled and repeated deliveries, and reception while a
review is open. A saved move keeps the booking ID. Browsing and time passing
leave the booking and ledger logs alone. [Operation and conflict contract](Phase-B-design.md#5-offline-conflicts-and-sync-visibility)

### Make conflicts actionable before relying on live sync

An individually valid offline edit can disagree with work on the other
device. Both apps need to show the competing effects and respect holds as
soon as they are known. Keep schedule and ledger decisions independent and
show when a newer edit has invalidated a review. Some cases already have
store-level replay or resolution. Check which booking, profile, attendee-plan,
recurrence, attendance, refund, and other ledger
conflicts have an actionable path on either device. Include duplicate
attendance, a move against a cancellation, and independent bookings claiming
the same time. A visible hold blocks another booking, and repeated attendance
consumes at most one eligible charge. [Local findings](code-review-20261201.md#completed-work)
· [Reducer checks](Phase-B-design.md#automated-domain-and-local-store-cases)

### Decide what freshness the owner needs

The signed product builds delivered a note to the open background Mac and
uploaded an iPhone booking over cellular with Wi-Fi off. A separate
radio-off booking survived relaunch, synced after reconnection, and reached
the Mac when it reopened. Booking delivery in the background remains variable.
The Mac checks for changes on activation, and both apps offer **Sync Now**.
Agree on how much delay is usable before accepting sync with real client data.
Measure passive delivery separately from activation or manual catch-up.
Simulate quota and transport failures that are hard to reproduce on demand.
[Current trial results](status.md#current-focus) · [Prototype evidence](PoC-findings.md#two-device-live-sync-test-2026-11-24)
· [Signed checks D1–D4](Phase-B-design.md#signed-mac-and-iphone-cases)

### Protect SlotIt data through account changes and recovery

Use an account-bound local store and iOS Data Protection for the database and
sidecars. A verified local copy of SlotIt can open and save offline, with
transmission paused until the account and generation are verified again.
Positive restore evidence is different from a network failure. It makes the
old projection stale and pauses writes while the phone verifies the active
generation. The owner deferred the signed account-switch check. The release
check covers real sign-out and a second Apple ID, including pending-work
Export or Discard, re-verification of the original account, and waiting for
an acknowledgement that may have been lost. Verify cloud recovery against a
running and a relaunched phone, including an unsent move and attendance,
adoption without a deletion event, and loss of the initiating Mac. Verify
local export and empty restore through the iOS document picker using fake
data, including cancellation, unavailable destinations, and a destination
copy of SlotIt that has gained a record since preview. Local Mac snapshots and the
archived prototype snapshots have different formats. Define the interchange
contract for supported product builds before asking owners to rely on it.
[Recovery contract](ADR-001-shared-engine-persistence-and-sync.md#backup-restore-export-and-import)
· [Signed checks D4–D5 and D7](Phase-B-design.md#signed-mac-and-iphone-cases)

### Client files on iPhone

Device file grants and bookmarks stay local. iPhone shows a labelled Mac file
reference, opens HTTPS links, and shows the address of an existing HTTP link.
Opening or relinking the same document on iPhone needs a separate decision.
Backups inventory references. Linked document contents need their own backup.
[File boundary](ADR-001-shared-engine-persistence-and-sync.md#ios-companion-boundary)

### Choose supported builds and validate on hardware

Decide the iPhone distribution channel and supported device range. Use the
approved development identity, bundle IDs, and CloudKit container for signed
development builds. Confirm sensitive fields land in encrypted
values in the deployed development schema. Check that normal launch, search,
calendar jumps, attendance, and Year Overview remain responsive on a supported
phone at a representative data size. Use the existing fake-practice
harness and test both the oldest supported iOS version and a current one.
Once a populated Mac release exists, exercise first sync from that release
with a workspace with fake data and compare IDs, bookings, attendance, and balances.
Production schema promotion has its own owner approval. [Distribution and rollout](ADR-001-shared-engine-persistence-and-sync.md#distribution-decisions)
· [Representative data verification](building.md#representative-data-verification)

## Product work beyond this baseline

Email templates for reminders, contracts, and other owner messages are
future work per the owner. The broader brief also describes formal invoice
generation, a report builder, renewal reminders, and a combined absence and
vacancy review. The existing Overview, contact data, attendance, and receipt
history are part of parity. The store has logic for client
availability and absences, vacancy suggestions, refunds, actual attendance
time, and bulk attendance. Adding editors for these store capabilities would
be new product scope. Decide explicitly if any of that work should become a
product workflow on either device.
[Current Mac Help](../manual/mac/index.md) · [Product brief](../SlotIt.md)
