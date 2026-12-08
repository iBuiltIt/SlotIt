# Project status

Updated 2026-12-08.

## Current focus

The owner approved a workspace-wide **Track payments** switch for Mac and
iPhone. The Mac checkbox sits above **Currency** in Settings and starts
checked in a new workspace. A fresh workspace opens to Calendar.
With payments off, new clients and groups can be scheduled without Pricing,
including guests and standing visits. New attendance, no-shows, and
cancellations use no prepaid sessions. History and Overview keep attendance
and hours. Earlier payment issues and receipts are available from **Billing history** and
**Purchase History**. Update both connected apps before changing the switch.
The Mac verification build and iPhone Simulator opened an empty Calendar
directly. The Mac check confirmed **Track payments** starts checked just
above **Currency**. The checkbox turned payment tracking off from Settings.
The isolated Mac walkthrough created two fake clients and a 45-minute
group, booked a visit, saved attendance with an unnamed guest, and showed
the guest in History and 45 minutes worked in Overview. It saved a weekly
group booking and recorded its first visit as a no-show. The iPhone
Simulator used Settings to turn off payments, created and booked a group, and
recorded attendance with an unnamed guest without a payment prompt.
The focused shared tests passed for standing visits, guests, correcting
uncharged no-shows with payments off, billing history, duplicate and
out-of-order delivery, and pending backup restore. Both iCloud-enabled
app configurations compiled.
Signed-device delivery remains open.
[Payment tracking contract](Phase-B-design.md#work-without-payments)

The owner approved individual **Attended** from 15 minutes before the
scheduled start and **No-show** from the scheduled start in Mac and iPhone
Calendar. Group attendance uses the same cutoffs, including standing visits.
**Needs Attention** and bulk reconciliation still use the scheduled end.
The isolated Mac walkthrough saved attendance 12 minutes before a fake
visit and blocked saving a no-show at that time. The iPhone Simulator
checked 16 minutes before start, the 15-minute cutoff, and saving a no-show
at the scheduled start. The existing prepaid and clear-attendance walkthrough
passed on iPhone. Fake peers kept one debit for early paid solo and group
attendance after duplicate delivery. Signed-device sync remains to be checked.
Older builds can reject early attendance during replay. Update both apps in a
connected workspace before using early attendance there.
See the [attendance contract](Phase-B-design.md#3-attendance-and-prepaid-sessions)
and [Help backlog](manual-update-backlog.md).

**Start Over…** is in the connected Mac **File** menu and under
**Settings > Account** on iPhone. Both show **Starting over…** during the
erase. The iPhone shows **Updating SlotIt from iCloud…** when opening another
device’s replacement. After a successful erase, the initiating Mac opens
its regular **Settings**. In a signed disposable development workspace,
the Mac erased with **Track payments** off and reopened Settings with
**Track payments** checked directly above **Currency**. The focused
replacement tests passed, including adopting the empty workspace after
turning payments off.
Both signed confirmation cancellations kept the current screen. Changes made
after a completed erase reached the other device. Signed interruption checks
verified that iPhone can continue a staged erase after relaunch and Mac can
cancel it through **Review Sync Issues**. All 29 focused preparation,
adoption, and recovery tests passed, including the check that keeps the
erase intent only in the initiating device’s journal. The regular signed
development builds are installed and reopened their usual workspace.

Build 0.1 (3) is in each internal **Owner Verification** group and installed
over 0.1 (2) on both devices. Both reopened the existing Avery TestFlight
Example booking and showed **Start Over…**.
The owner approved the export-compliance answer on both App Store Connect
records. Both rebuilt customer archives verified
`ITSAppUsesNonExemptEncryption` as Boolean `false` for future uploads.

The owner-approved Mac TestFlight trial passed. **SlotIt for Mac** uses the
existing `dev.slotit.SlotIt` ID on its own App Store Connect record. Its
**Owner Verification** group has one tester and manual build delivery.
The customer Mac verified a backup before replacement. TestFlight downloaded
0.1 (2) alongside the directly installed 0.1 (1). The signed beta ran at
`/Applications/SlotIt.app`, with the previous bundle kept separately. It
reopened the December 8, 8:00–9:00 a.m. Avery TestFlight Example booking.
The Mac added **Mac TestFlight sync check** to that visit, and the iPhone
TestFlight build showed the exact note without **Sync Now**. The installed
Mac beta used Production CloudKit and push. Outside invites and public release
require separate approval. [Mac TestFlight build steps](building.md#internal-testflight-for-mac)

The owner-approved internal TestFlight trial passed on the iPhone 13. The
customer Mac verified a local backup before the first TestFlight install.
TestFlight installed customer 0.1 (1) over the directly installed app and
reopened the existing workspace. A one-time visit for Avery TestFlight Example
saved on iPhone for December 8, 8:00–9:00 a.m. The Mac showed the same visit
after **Sync Now**. TestFlight **Update** installed 0.1 (2) in place. The visit
was visible when the new build opened, and iPhone Settings showed a fresh
sync. Device metadata confirmed the in-place update to build 2. Both builds used
Production CloudKit and push. The **Owner Verification** group has one tester
and manual build delivery. The approval covers internal testing with fake
records. External testing and public release are pending owner approval.
[Internal TestFlight build steps](building.md#internal-testflight-for-iphone)

`run-test.sh` now verifies a freshly staged Mac test bundle before
replacing the launch copy. A disposable copy with an obsolete Help file
was replaced and passed strict signature verification. A failed staging
check preserved the previous signed copy.

The owner approved **Edit Appointment…** on Mac and **Edit Visit…** in
iPhone Day. For an upcoming visit, change **Repeats** to start a series
from the saved booking or keep a selected repeat as a one-off. The
cancellation review calls out later bookings with locks, moves, notes,
and changed attendee plans. Mac is committed as `fe9c69a` and iPhone
as `e4b56f7`.
The isolated Mac walkthrough verified both conversions and that backing
out leaves the later booking intact. The iPhone simulator checked both
conversions, the retained time lock, the later note in the review, backing
out, and the saved result after relaunch. Store and adapter checks covered
solo and group details, stale reviews, interrupted saves, Undo, and
delivery when a conversion arrives ahead of its kept booking.

On December 8, the signed Mac and physical iPhone 13 each authored both
repeat conversions across two fake visits in the shared development workspace. Both
devices kept the selected fake visits locked. The later booked visits
stayed visible until confirmation, then disappeared along with later
projected repeats. Mac History showed both cancelled visits with notes and
**Charged** set to **No**. The Mac used **Sync Now** to receive the iPhone
edits. The iPhone received the Mac edits without a manual refresh.
See the [scheduling contract](Phase-B-design.md#standing-schedule-and-exceptions)
and [Help backlog](manual-update-backlog.md).

The owner-approved [manual pass](help.md#generate-help) added the repeat
editing steps to [Mac Help](../manual/mac/index.md) and
[iPhone Help](../manual/ios/index.md) and prepared 23 pictures with fake data.
Both offline editions generated successfully and match the source pictures
and chapter links. Each Xcode target bundles its own edition on the next
build. The existing signed and notarized Mac tester disk image is **0.1 (1)** and
predates the split.

The Mac blackout check restored the original booking time lock after a
skip and paused the same booked visit again when the blackout was restored.
iPhone Simulator opened a disputed group receipt from Group Details.
Saving the disputed group length returned to Group Details, and reopening
Edit Group showed the saved length. Both routes are in bundled Help.

The signed SlotIt Test iPhone 13 cleared an uncharged fake no-show through
**Attendance… → Outcome → Clear attendance**. The balance stayed the same
and Day kept the booking after **Sync Now**. The same signed app saved a
recurring guest and showed the guest under **Other Attendees** in **Planned
Attendees** after **Sync Now**. The isolated Mac moved-visit review
accepted the clear confirmation. At the largest iPhone text size, the
moved-visit review shows both action labels in full. See the
[pending signed workflow checks](sync-acceptance-matrix.md#pending-signed-workflow-checks).

The owner approved enabling prepaid-session review in the customer Release
apps. Both arm64 customer Release configurations compiled with signing and
optimization disabled for verification. The connected review uses the
accepted binding and the same settlement checks as the development flow.
The local fake launch remains Debug-only. Fake Mac and iPhone walkthroughs
saved the transfer and returned-session choices. Both visits stayed
attended, with one showing payment due. The focused two-peer checks
verified the released transfer, the held booking, and the unchanged
earlier assignment.

The owner approved a **Needs Attention** toggle in Mac and iPhone Clients.
The count follows the current Active or Archived list. A fresh **History**
opens with **Needs Attention** for a client with an awake issue. Back and
Forward keep the chosen session filter. The isolated Mac walkthrough
checked name search with the toggle on, a Calendar round trip with
**All Sessions** selected, and a fresh **History** after putting the
remaining issues to sleep. Switching to Archived showed its own count.
The toggle stayed selected at zero until cleared, then all active fake
clients returned. The iPhone Simulator checked the same zero-count
behavior after recording a no-show, and a fresh **History** then opened
to attended visits. Calendar Back restored **Needs Attention** and
Forward reselected the visit. Payment-review undo and redo passed from
both filters. The iPhone Duo landscape navigation test passed with the
position assertions measured against the visible window. The old test used
the portrait-sized application frame. The signed **SlotIt Test** build
was installed and launched on the iPhone 13. See the
[Session Log contract](Phase-B-design.md#personal-session-log) and
[Help backlog](manual-update-backlog.md).

The owner confirmed that the Mac meets their daily-use needs and gave a
standing Go for all [iPhone development stages](ios-development-plan.md),
including signed development checks with fake data. Use the
[scope and open issues](ios-scope-and-risks.md) as the parity baseline.
The owner made the plugged-in iPhone available for routine signed fake-data
checks without asking again. Ask about material product decisions, new
Apple ID or device access, and irreversible actions. Production CloudKit
schema promotion and public release require separate approval. There are no
Mac client records to carry forward. Email templates are future work.

The owner approved live search in the iPhone **New Visit** picker. It
matches any part of a client's name or nickname or a group's name, ignoring
case. Clearing the search brings back all choices. **None** clears the
selection and disables **Save** until a client or group is chosen. Three
iPhone Simulator tests with fake data passed for partial matches, clearing
the selection, booking a group through search, and reopening a saved solo
visit after relaunch. See the
[Help backlog](manual-update-backlog.md).

The owner approved one iPhone Back and Forward pair in the lower-left corner
and Menu at the upper left. The workspace pair follows Menu destinations,
client details and History, and Calendar drill-downs. Both arrows appear
together, with the unavailable direction disabled. Help articles, About
notices, and Pricing use the same controls inside their sheets. SlotIt keeps
the horizontal toolbar on iPhone Duo so Menu stays in place. Clients,
History, and the currency picker put Search below the title. The Simulator
checked Menu placement, both disabled-arrow states, Search spacing in
Clients and History, and return to the same History filter, Calendar visit,
and expanded Overview subtotal. The owner accepted the navigation in
**SlotIt Test** and approved updating live SlotIt on the iPhone 13. The
signed customer Release was installed in place with the production iCloud
entitlement. Its process was verified running, and all six SQLite database
and journal paths matched the pre-install check. The
[Help backlog](manual-update-backlog.md) tracks the iPhone pictures and steps.

The owner approved iPhone History follow-up actions and Calendar Back and
Forward. Eligible History rows can record missing solo or group attendance,
add or edit a visit note, or confirm deletion of an unrecorded booking.
**Show in Calendar** records a return to the same History or Overview.
Back restores the source and Forward reveals the Calendar visit again.
On the signed iPhone 13, isolated fake visits exercised direct solo and
group attendance, adding and editing a note, and confirmed deletion.
After a Calendar No-show, Back kept **Needs Attention** selected and
showed the other visit. Forward reselected the resolved visit. Back from
Calendar also restored an expanded Overview subtotal. The final build
kept Search visible beside the restored History and offered **Keep Visit**
in the deletion alert. It is installed in the normal shared SlotIt Test
workspace. Five focused simulator checks passed for the History actions,
group attendance, and the History and Overview round trips. Three store
checks passed for stale deletion, rollback on an interrupted delete, and
note draft recovery and account binding. See the [Help backlog](manual-update-backlog.md).

The owner approved **Practice Hours** in Mac and iPhone Settings. The
default is 8 a.m. to 10 p.m. every day. The hours set the initial Day range
and available spans. Visits can be scheduled or moved outside those hours
and remain visible. iPhone Day shows the schedule below the date and any
calendar time zone label. The signed Mac and iPhone 13 test builds synced a
Saturday split in both directions. The Mac added an 11 p.m. to midnight
range, and restoring the default on iPhone returned both to 8 a.m. to 10
p.m. The iPhone simulator updated Day’s available spans from Settings and
saved a visit on a day with no default hours. Package checks verified that
regular and repeating visits stay bookable outside the display range,
existing visits retain their time, and stale settings edits are rejected.
The owner approved the Device Hub tryout. Signed live Release builds from
`b98c95b` were installed in place and verified running on Mac and iPhone 13
with the production iCloud entitlement. iOS reported a different app data
container path after install. The existing workspace database and its
journal files matched their recorded relative paths before and after
reopening the app. See the [Help backlog](manual-update-backlog.md).

The owner approved one **Open Client** action on Mac Day visits. The
verification app opened the Morgan Example card with short ID
`D3956FB5` from the solo visit while both namesakes were listed. A booked
group visit opened Taylor Example after ownership transferred from Morgan.
**Back** selected that same group visit. See the
[Help backlog](manual-update-backlog.md).

On iPhone, **New Client** and **Edit Profile** put **Sessions** between
**Name** and **Contact**. Scrolling the form dismisses the keyboard before
opening **Default session length**. **New Client** shows the configured
price plan’s name. Date pickers expand within their toggle rows.
The owner reported that creating and editing clients failed in the live
iPhone app. A pending profile draft can block another save, and the
iCloud-connected workspace had no way to reopen it. The workspace now
reopens the draft. Pulling down in **Clients** runs the same action as
**Sync Now** before refreshing. The owner had confirmed the manual sync
action received a client created on Mac. SlotIt Test on the signed iPhone 13
reopened an interrupted fake profile draft and saved it. The customer
Release configuration built successfully. The simulator saved the selected
session length and named default price plan without contact details, and
verified that **Start date** stays in place when enabled and saves on edit.
The owner approved an in-place update of live SlotIt on the iPhone 13.
The signed Release build uses the existing production CloudKit schema and
container. The iPhone confirmed the update and launched the live app.
The owner then reported duplicate clients and missing test profiles. A
read-only iPhone check found the same live database path as before the
update, a passing SQLite integrity check, and two separate profile
creations. The second creation already included a start date. Reopening
and saving an unfinished **New Client** draft after the Mac profile synced
fits the evidence. The exact save screen is unverified. Ten other profiles
are in the separate **SlotIt Test** workspace, and one is in an older local
copy. The owner deferred the resumed-draft duplicate check.

The owner reported that an archived namesake still causes a short ID on the
remaining active client. The approved fix scopes client list and profile
labels to Active or Archived on both platforms. Short IDs distinguish
same-name profiles only when their other displayed details match within
that list. Mac and iPhone Simulator checks showed IDs for two matching
profiles in Active, and no ID for either profile after one was archived.
The owner traced the missing iPhone keyboard to Device Hub. The signed
iPhone check typed into both name fields after removal of the contact
AutoFill hints. The owner confirmed that the ID disappeared from the live
Mac Clients list. **Create Group** now compares the draft members.
The client whose card opens the draft needs no short ID. In the isolated
Mac check, adding an indistinguishable namesake showed an ID only for that
added member. The differently named member had no ID, and removing the
namesake cleared the draft’s ID.
See the [Help backlog](manual-update-backlog.md).

The owner approved Mac profile field order on both platforms. Mac now edits
and displays the shared **Start date** beside **Birthday**. Both platforms
show solo session length for group members and order saved fields like the
Mac editor. In the isolated Mac app, setting and clearing **Start date** both
saved. The iPhone simulator profile checks and shared persistence and
booking eligibility tests passed.

The iPhone calendar uses the Mac’s blue one-off and purple repeating
surfaces, repeat and lock symbols, and muted blackout styling. Day, Week,
and Month omit the redundant **Booked** caption. Review and blackout
messages remain visible. Simulator checks passed Day, Week, Month and Year
navigation, skipping and restoring a repeat, and removing a blackout while
keeping the original visit locked. At the largest text size, two visits for
the same client had separately labelled action buttons. The signed iPhone
13 has the updated **SlotIt Test** and live Release build.

The owner approved an abbreviated weekday beside the iPhone Day date.
The simulator check verified the weekday and date on the same line at
standard and largest text sizes. At the largest size the arrows move below
the date row when needed. Both arrows updated the weekday at both sizes.
See the [Help backlog](manual-update-backlog.md).

The owner approved **Account** for shared settings and action labels for
setup and recovery. iPhone uses **Settings > Account > Backup & Restore**.
Mac uses **File > Back Up SlotIt Data…** and **File > Restore Backup…**.
The isolated Mac walkthrough opened both file panels and verified the
revised bundled Help, including the enlarged **Calendar time** picture.
The iPhone Simulator Settings-to-backup test passed.

The owner approved replacing the iPhone tabs and sync footer with a
top-left menu on the same toolbar row as **Today**. Calendar, Clients,
Overview and Settings are always available inside the workspace. Client follow-up badges use the Session Log’s awake
issues. **Review Sync Issues** appears for actionable sync and recovery
issues and opens the existing reviews. **Settings > iCloud** holds status
and **Sync Now**. On the signed SlotIt Test iPhone 13, a fake elapsed visit
appeared on foreground sync and marked the menu, Clients, the client row
and History. Competing fake phone-number edits added the sync badge and
opened the shared field review. Saving the choice removed the sync entry
while the Clients dot stayed. Recording a no-charge No-show cleared the
remaining dot. **Sync Now** advanced the last-synced time from Settings.
The signed menu checks covered **Today** in Calendar and Overview and
the client profile.
See the [iPhone scope](ios-scope-and-risks.md) and
[Help backlog](manual-update-backlog.md).

The owner approved removing the Mac sync footer. The connected workspace
shows **Review Sync Issues** beside **Overview** when a conflict or recovery
needs attention. The Clients dot still follows the Session Log. **Settings >
iCloud** holds sync status and **Sync Now**. **File > Restore Backup…**
starts a restore. In the signed Mac test workspace, an elapsed fake visit
marked **Clients**, then competing phone-number edits added **Review Sync
Issues**. Saving the choice on Mac cleared the sync button while **Clients**
stayed marked. Recording a no-show cleared the Clients dot. **Sync Now**
advanced the last-synced time after one account verification retry.
Quit still offered **Review Changes** for an unsaved Pricing draft, and the
connected File restore preview opened and cancelled. See the
[Help backlog](manual-update-backlog.md).

The owner approved iPhone History pull-to-refresh and live updates. In a
iCloud-connected workspace, pulling down runs the same iCloud action as Settings’
**Sync Now** before reloading History. The open History reloads when the
data syncs. On the signed test iPhone, the test visit
disappeared from **Needs Attention** after recording a no-show on Mac
while History stayed open. The owner pulled down in History on the final
signed test build, and **Last synced** showed 3:20 p.m. after the 3:19 p.m.
launch. The earlier automatic delivery delay for Rowan Toolbar Test
remains unexplained.

The owner approved configuring both existing App IDs and promoting the
CloudKit schema for their private SlotIt data. Both App IDs now authorize
`iCloud.dev.slotit.SlotIt`. CloudKit Console confirmed deployment of the three
SlotIt record types and operation indexes to that container’s Production
environment. Only schema definitions were copied from the development
container. The 41 focused isolation, sync and restore tests passed.
`./run.sh` selects the customer Release configuration. Both Mac launchers
use the signing team from the ignored `private/apple-development-team` file
or the `SLOTIT_DEVELOPMENT_TEAM` override. Both hardware builds
were signed for production CloudKit with Xcode’s development push entitlement.
The iPhone was updated in place and created an empty private workspace. It
showed a successful sync and saved its production sync binding. After
macOS approved the newly signed build, the Mac found the data.
**Sync Existing SlotIt Data** opened it and showed **Last synced**. A second
`./run.sh` reopened the synced calendar. The old local Mac data was left
in place. These checks cover foreground sync on both devices. Public
distribution is outside the approved scope.

The owner approved a [shared test workspace](building.md#try-the-shared-test-workspace)
for trying customer setup, reinstall and restore with fake data. `./run-test.sh`
opens the signed Mac verification app and `./run-test.sh --clean` removes its local
copy. A fresh Mac checks iCloud and offers **Sync Existing SlotIt Data**,
**Restore Backup…**, or **Start Over…**.
Starting over warns that the shared workspace will be erased on all devices
and requires explicit confirmation. Backup preview works before opening the
shared copy, and the connected **File > Restore Backup…** opens the same
shared restore review. **SlotIt Test** opens the same private development
workspace on iPhone. Its dedicated App ID authorizes the development container
only, and it installs alongside live SlotIt. The signed iPhone 13 build
showed a fake client saved through `./run-test.sh`. The live installation
was verified in place using its device metadata. Both test builds offer to
set up SlotIt if there is no SlotIt data in iCloud. The
local Mac app remains available from the Xcode scheme. Its normal bundle
identifier lacks the development container entitlement. The older signed
sample remains separate. An empty Mac could not import one of its records.

The signed Mac clean run showed the startup warning and let the owner’s
fake backup be previewed before sync. Cancelling the erase confirmation
returned to setup. Choosing **Sync Existing SlotIt Data** reopened the existing
booking, and **File > Restore Backup…** opened the shared restore review.
The 36 focused restore checks passed, including a verified empty replacement.

The owner’s earlier December 5 Desktop backup has a different SlotIt data ID
from the shared test workspace. The connected restore currently refuses it.
A backup from the shared test workspace passes the identity check. Decide
whether to offer explicit replacement from a verified backup with a different
SlotIt data ID before changing this guard.

The signed Mac created the shared workspace. A clean iPhone 13 install opened
it without launch arguments and received a fake client. A shared restore removed the
second client and an iPhone booking queued with simulated offline sync.
The iPhone rejoined on launch. A fresh iPhone booking reached the Mac and
returned to the iPhone after another clean reinstall. The 29 focused
restore checks passed, including a device that missed an earlier restore.
The signed owner walkthrough started on Mac. Starting on iPhone was
previously exercised with a separate signed sample. Restore’s discard
choice is carried in the verified replacement generation so a device can
apply it after reconnecting. See the
[cloud restore contract](Phase-B-design.md#approved-design-for-cloud-bound-replace).

The owner confirmed that SlotIt is for one person switching between one Mac
and one iPhone on the same Apple ID. Keep supported conflicts resolvable on
either device. Use a sequential handoff with one offline device for signed
conflict checks.

### Sync coverage

The owner gave Go on December 4 for [one sync mechanism for every saved SlotIt record](Phase-B-design.md#complete-slotit-sync-coverage).
Compatible changes merge automatically. Either device can choose between
competing values or effects. The [acceptance matrix](sync-acceptance-matrix.md)
records commands, evidence and open cases. The [batch procedure](ios-development-plan.md#next-task-for-shared-conflict-resolution)
uses ordinary saves and the app adapter with fake CloudKit in isolated
workspaces. Connected saves run without per-operation launch arguments.

- The December 4 whole-package regression passed 940 tests in 118 suites.
  The final integrated adapter batches passed 104 compatible tests in
  42 suites and 175 conflict tests in 60 suites. The same application
  and Store sources compiled on matching Mac and iPhone development
  targets. This closes implementation acceptance for the ordinary
  workflows in the matrix.
  The transfer coverage includes both directions and different package
  durations and headcounts. When a moved visit also competed for prepaid
  credit, either review could be saved first and the other stayed open.
  The booking hold and exact single debit survived.
- A later 1,009-test package snapshot found one failing test for opposite
  Upgrade and No Charge choices. The shared payment review fix passed
  those cases in the targeted and combined batches. The adapter passed
  every distinct pairing of the five offered actions on a paid overage
  and the three offered actions on initially unpaid attendance. Two
  Buy & Apply receipts survive either choice, with one debit and a later
  visit using the other receipt.
- Both development targets compiled the calendar, attendance, purchase,
  billing, assignment and payment reviews. On the iPhone Simulator,
  purchase Undo and Redo removed and reinstated the same receipt from
  History and Needs Attention. Purchase deletion and spending and returning
  one prepaid session also passed. The correction check preserved the
  receipt ID, showed the transfer in both purchase histories, and rejected
  deletion after a transfer spent part of that receipt.
- The [signed transfer, spend and restore walkthrough](#signed-transfer-spend-and-restore)
  passed on matching development builds. The restored Mac and iPhone each
  showed one session for Avery Example and zero for Robin Example. Robin’s
  visit had one exact debit funded by the transfer, both pending inventories
  were empty, and a further note reached the restored data.

### Current conflict rules and open acceptance

- **Keep Transfer** reverses the disputed archive from its effective date.
  **Keep Client Archived** asks for eligible replacements for affected
  groups. Both choices preserve recorded payers and debits. Group owner
  Undo and Redo, pending recovery and late delivery passed.
- **Keep Disband** requires all unassigned sessions to be assigned first.
  The choice waits for the exact assignment decision and other required
  records. A midday Disband competing with an offline standing change
  keeps its original cancellation and confirmed paid visit. Either peer can
  select the other standing time without reviving an upcoming group proposal.
- Either peer can keep the other’s exact claim to unspent group credit.
  The owner approved keeping both visits and their payment history when
  both peers spent the same last session. The visit whose assignment is
  set aside stays attended with payment due. Focused adapter checks passed
  for direct use and onward transfers funded entirely by the disputed
  assignment, with pending restore, late delivery, opposing choices and
  later payment. Purchases lists the released original charge separately
  from the current payment due. Both development targets compiled the
  updated review and history. Focused adapter checks also passed for a
  separately paying drop-in and an ordinary group host. The owner approved
  an exact visit choice in review when two paid visits compete for the
  one unrelated session in a mixed onward transfer. Both peers can select
  either paid visit with exact pending recovery and late delivery. The
  recipient keeps the unrelated session, and the other visit becomes due
  with its original charge visible in Purchases. The retained session
  funded successive ordinary solo visits after each previous visit was
  cleared, in either delivery order and after restore. Each spend named
  the exact choice and Clear. Competing uses after either Clear reopened
  review without a second debit. Three unspent requests for two sessions
  previously lacked a selectable review. The adapter now verifies selecting
  an exact compatible set from either peer, rejecting a stale choice, and
  preserving the saved set and exact remainder through restore and disband.
  Increasing the settled receipt preserved the chosen set and opened only
  the newly added session for assignment. Either peer could also choose
  between two later one-unit requests against the same last remainder.
  The earlier selected assignment and its exact single debit survived
  open, pending and settled restore and a further synced edit.
- With three distinct one-unit assignments spent directly on solo visits,
  either peer selected two exact charges. The set-aside visit stayed
  attended with payment due, all three original charges remained in
  history, and an independent debit stayed active. Open, pending and
  settled restore and later repayment passed.
- The flags-off payment editor verified exact competing changes to an
  unpaid group payer and competing complimentary choices for a named
  drop-in or an anonymous guest. Either peer kept the other’s effect.
  The payer or named and guest counts appear on the existing review
  choices. Existing prepaid charges, pending recovery, and a later
  ordinary attendance save were preserved.
- A separate visit can spend the unrelated unit that also funded a mixed
  onward transfer. The owner approved explicitly choosing which visit
  keeps that unit. If the original assignment also remains available,
  the review can ask which transfer-funded visit uses it. The adapter
  passed all seven choices from both peers, including a decision delivered
  before the separate charge and opposing choices that reopened review.
  Each retained unit funded one active debit, every set-aside visit
  stayed attended with payment due, and all three original charges
  survived open, pending and settled restore. A further edit synced
  with empty queues. Both matching development targets compiled.
- The owner confirmed that classified cancellations and refunds keep their
  current screens. The existing store saves and conflict reviews are in
  scope. Signed checks are representative. Legacy history, older backups
  and mixed-version sync are release compatibility work.
- The owner approved closing the remaining calendar, attendance and
  ledger cases, including Clear and reuse after a three-visit choice.
  Opposing money-only refund choices now have adapter evidence for open
  and pending restore. Matching choices converged, opposing choices
  offered the same two refunds, and a separate refund stayed applied.
- The [signed ordinary attendance and credit review](#signed-ordinary-attendance-and-credit-review)
  passed on matching Mac and iPhone development builds. A No-show and
  Clear used no credit. An ordinary prepaid credit choice kept exactly
  one debit and both visits, with empty outboxes in the verified backups.
- Competing spends of the same returned unit now have an exact
  visit credit review. Both choices retained the original three-visit
  allocation and its payment audit. Open and pending restore, a later
  Clear and another synced payment passed.
- Either peer can choose between two paid Upgrades for the same visit.
  Both distinct collected amounts remain in Purchases and Daily Value,
  and the selected upgrade controls the visit’s effect and single
  debit. Matching amounts coalesce. An independent refund and a separate
  payer’s debit survived open and pending recovery and another correction.
- Equivalent first attendance from both devices now supplies a common
  basis for comparing later payment actions. Both original records
  survive. The adapter passed either peer’s paid and unpaid choices,
  late initial attendance, pending recovery and another correction.
  Both complete batches and matching development builds passed.

The signed recurring guest and older-build upgrade check passed. Spoken
VoiceOver and the iOS 17 runtime check remain open.

The signed fake recovery drill and first paid handoff passed. In the sample
workspace, Taylor Example's December 3 visit at 3:30 p.m. Pacific shows
**Attended**. The fake five-session purchase has four sessions left on both
devices. Sharing the existing Mac pricing revision also cleared the iPhone's
wait and applied all six held profile changes. The signed iPhone settled a
pricing conflict and the Mac verified a backup with the exact choice. See
the [paid and pricing trial details](#paid-attendance-trial).

The signed development build has launched on the owner’s iPhone 13. In the
independent **Sample data** trial, choose **Available** or **Add**, select a fake
client, and save a dated solo visit. The Simulator walkthrough verified
date navigation, cancelling a draft, repeated Save, and reopening the
same booking. The shared store checks verified overlap rejection, civil
time, and rollback and retry between the booking and outbox writes.
The isolated Mac verification build and signed phone launch passed. The
signed iPhone moved a synced booking and saved a new fake solo visit through
the native editor at the largest text size. VoiceOver still needs a signed
walkthrough.
[iPhone build guide](building.md#slotit-for-iphone)

In the iPhone sample workspace, **Clients** opens Active and Archived
profiles and each client's History. The Simulator followed a History
visit to the same Day booking and returned to the previous History list.
It also terminated SlotIt with an unfinished new profile and an unfinished
visit note, reopened each draft, and saved it. The shared store checked
that an interrupted note save retains its draft and a completed save
consumes it once. The Simulator opened the same dated booking from Year
through Month and Day, then retraced the date drill-down. It also opened
Week and verified moving a dated visit, Undo, and Redo. The shared Week
fixture covers overnight visits, blackouts, filtering and daylight saving.
The Simulator changed a weekly Thursday series to every two weeks from
December 10. The review said booked visits would keep their dates and
times. The locked December 17 visit kept its original ID and 9:00–11:40
time. The January 7 repeat stayed a proposal, and the edit added no ledger
entries. The full review heading now appears below Back and Save Schedule.
The Simulator verified both controls and the full heading at standard and
largest text sizes, including after opening the review from a scrolled form.
The Simulator skipped a projected weekly visit and restored the same
occurrence through **Skipped Repeats** in the Day schedule menu.
Rendered Day captures show the booked ellipsis and Available plus on the
same centerline at standard and large text sizes. The Available time uses
the primary text color. Calendar and Overview date controls stay on one row
when they fit and stack when space is tight. The standard and largest-text
Simulator checks kept both arrows, the full date range and Overview totals
readable. The Day booking menu cleared the tab bar at the largest size.
Week and Month line up visit names, times and state text on the left, with
status icons on the right. Simulator checks kept the repeating label and
verified the Year-to-Day route and skipping and restoring a repeat.
The development sync footer sits below the calendar and tabs. At the
largest text size it stacks the status and actions, with a separate
scroll area for a long message. Simulator checks opened December 31,
switched between Calendar and Clients, and reached **Sync Now** in the
long footer. The signed iPhone 13 scrolled Week and Month above the
footer, switched between Calendar and Clients at both text sizes, and
updated the sync time from **Sync Now** at the largest size. The iPhone
returned to the shared December 4 sample at its regular text size.
Day shows the current-time card only on the current calendar date. On
another date, the schedule moves up and still names the calendar time zone
when it differs from the device. Simulator checks covered both dates and
kept the return from Month to the selected booking working. The signed
iPhone preserved both bookings and the time-zone label when the card was
removed from December 4. Both updated signed apps reopened that workspace.
The iPhone update also kept the exact booking and recurrence history,
notes, ledger and accepted copy in iCloud, with empty booking queues.
The iPhone 13 also showed both arrows and the full Overview range at that
size. Device Hub verified the booking and availability actions on the same
trailing edge, readable client rows, and Help search with the software keyboard.
The Day action menu’s accessibility label includes the visit’s calendar-local
time. A largest-text Simulator check opened both actions for two visits with
the same client and read a different time for each.
The shared overlap review also names each visit's time in its action menu.
A largest-text Simulator check distinguished two visits for Avery at 9 a.m.
and 9:30 a.m. and opened Move Visit and Cancel Visit for the 9:30 visit.
Wrapped Settings labels keep both lines in the same text column. The signed
iPhone kept the Help search controls on one row at the largest size. Next
opened the following match and Results returned to the list.
The Simulator opened a bundled receipt picture at standard and the largest
text size. At the largest size the caption scrolled below the picture.
Close and both zoom controls stayed available. Zoom In and Zoom Out worked
at both sizes, and Close returned to the same illustration in the article.
The Simulator previewed a one-time blackout with an
affected booking, saved the blackout, and kept that booking until the
separate **Cancel Without Charge** confirmation. The full question and
both actions are visible on the confirmation.

The iPhone local workspace has Clients, Calendar, Overview, and Settings.
The Simulator created an empty copy of SlotIt and reopened it after termination.
It created and booked a pair, recorded attendance and found its unpaid
visit in payment review. At Accessibility Medium, the attendance heading
and actions remained readable and the switches shared a trailing edge.
The Simulator also opened **Planned Attendees** for a dated pair at standard
and largest text sizes. The full title now wraps at accessibility sizes
with Cancel and Save still visible above the form.
At the largest text size, the Simulator marked Robin Example away and
added Sam Example as a named self-paying drop-in. It recorded Avery and
Sam present and reopened separate group and personal payer rows in
**Review Payment**. The original booked pair stayed intact and no prepaid
session was used.
From a booked visit, the Simulator returned to its expanded Overview
subtotal. It searched bundled Help, copied version information,
opened and closed the full license, and reached the Files backup actions.
The Simulator and the signed iPhone 13 saved a fake solo purchase, used one
session for attendance, and returned it by clearing attendance. The signed
iPhone reopened the same booking and showed one available session. Its
local ledger held one purchase, one use of that receipt, and one correction
of that exact use. Purchase fields keep their labels when populated and stack
label above value at accessibility sizes. The signed iPhone showed all four
labels at the largest text size. Selectable pricing plans now show the full
name below the label at accessibility sizes. Simulator checks switched to a
longer plan and verified the new quote in **Buy Sessions** and **Record
Purchase** at standard and the largest text size. On the signed iPhone 13,
**Buy Sessions** showed the complete plan name in the form and the picker
at the largest text size. One fake purchase left one available session.
The **Record Purchase** title wraps in the form at accessibility
sizes. The largest-text Simulator check showed **Cancel** and **Record** at
the top, changed the plan, and recorded one fake purchase. The Simulator
saved a purchase at standard size and a payment-review
purchase at the largest size. In Purchase History
the Simulator corrected the
same receipt to three sessions, transferred two, and found the transfer in
both clients’ histories. On the signed iPhone, Avery kept one session and
the original three-session receipt. Robin had two after relaunch. Each
purchase history showed one matching transfer. **Transfer Sessions** keeps
the quantity label when filled. The signed check verified a right-aligned
quantity at standard text. At the largest size the title and selected
package wrapped, the package could still be selected, both actions stayed
visible, and the Sessions label sat above the field.
All 19 tests in the iPhone Simulator workflow suite
passed. The Simulator kept an
unused receipt after Cancel, removed it and its available session after
confirmation, and preserved a second receipt after its sessions were
transferred. A purchase entered from **Review Payment** in History or
Needs Attention goes into the same undo history as a purchase entered
from Day. Both Simulator paths verified that the visit still needed
payment, **Undo Purchase** removed the single receipt, and **Redo Purchase**
restored its original ID. The largest-text Simulator also bought two
three-person sessions for an unpaid group-billed drop-in through **Buy &
Apply**. The full heading wrapped below both actions. One receipt applied
one session to the original visit and left one available after relaunch.
Other payment paths still need native checks. The signed
iPhone 13 saved and verified a fake backup through **On My iPhone** in
Files, then chose it from **Restore Backup** in an empty verification
workspace. After relaunch, the four client operations, three booking
operations, and 14 pending edits matched the source. The restored Day
showed the same fake visits. The iPhone icon uses the shared artwork with
an iOS 17 fallback and a dark rendition.

The first-publish and initial-download foundations have local coverage.
The tests cover account and generation checks, a durable publication
journal, interrupted writes, encrypted CloudKit record encoding, and
import of a verified baseline into an empty store. The import preserves
the booking ID and standing schedule. The owner approved the dedicated
`iCloud.dev.slotit.SlotItDevelopment` container and the iCloud account
already signed in on both devices. Xcode registered the container and
associated it with the iPhone and isolated Mac identifiers. The local delivery
tests cover exact acknowledgments, replay in both orders, retained competing
payloads and time holds, a paused restore, and an initial download carrying
a later move. Verified baselines preserve saved session notes and attention
history, including a snoozed standing proposal. Local checks also verify
group identities, memberships and ownership changes, schedule handovers,
and historical booked rosters in the baseline. Recurring attendee edits
keep their original order, Undo and Redo history, and both parents of a
resolved plan. Drafts and local file locations stay on their device.
Group changes, recurring attendee authoring, and ledger-linked attention
still need ordinary delivery.

A signed iPhone-first trial created an empty workspace through **Set Up SlotIt**, added one fake client and booking, and published it from
**Connect to iCloud**. The empty Mac discovered it and opened it through
**Open iCloud Sample**. Both devices reopened the same booking after a
restart. Their saved copies agreed on the client ID, booking ID, time and
accepted first generation. The trial used a separate control zone in the
approved development container and had ongoing delivery disabled. Both
devices returned to the established shared sample on December 4. This
trial verifies first publication and initial download.

In a separate signed trial, the iPhone opened the existing iCloud sample
from **Connect to iCloud**, then returned through **Open This iPhone’s Data**. Its original local booking was still present after restart.
The saved copies held separate client identities, and only the iCloud
copy had an accepted sync binding. The iPhone returned to the shared sample.

The closed recurring attendee receiver stages initial stops that arrive
before their plan and exposes competing dates without choosing one. A local
choice checks every reviewed date again and keeps its exact pending change.
A later rival leaves the previous cutoff visible. Replay preserves booked
rosters and recorded charges. Verified backups and baselines preserve
supported competing history and hold when a snapshot would omit received
evidence. Backups with competing stop history need the updated reader.
The closed receiver waits for a remote choice’s parents, preserves the
exact payload, and keeps the previous cutoff while another head remains
open. It rejects malformed ancestry without changing the saved cutoff.
New group and solo attendance requires review when the competing dates can
change who attends or whose prepaid session is used. Preview and Save check
the visit, including moved visits and dated overrides. A held solo proposal
leaves no booking or debit. Existing attendance, corrections, cancellations,
ordinary payment review, and exact save retries stay available. The shared
receiver and verified downloads now replay the plan, stop, and choice with
profiles and bookings. Tests preserve exact held records across reopen and
protect the accepted checkpoint. One read under the accepted binding can
list ended, hidden, and incomplete plans that still need review. It keeps
every reviewed head and withholds attendee context when identity is
disputed. The closed send queue requires verified baseline membership or
exact ordinary receipts for the plan and every ancestor. Stale choices stay
held. An exact in-flight receipt can clear the matching intent without
changing the visible date. New baseline acceptance saves typed membership
in the same local transaction. Existing copies and portable restores gain
no inferred proof. Both signed development builds have a **Review End
Dates** opt-in. The Mac reopened its accepted copy after the migration and
showed an empty review. At the largest iPhone text size, a Simulator fixture
showed duplicate dates once, kept the controls visible, and required a new
selection when another head arrived. The development opt-in now connects
eligible choices to the exact-receipt delivery path. New plans and first
stops save exact envelopes with their local pending changes. Reopened copies
keep the same bytes. Older raw pending rows, edits, Undo and Redo do not
create envelopes. The development **Review End Dates** option also sends
eligible first stops with verified plan proof for the accepted generation.
Exact receipts leave the visible cutoff intact. The fake transport lets
competing first stops reach both peers. A different server payload under the
same ID retains both exact records and leaves the local stop pending while
unrelated changes replay. A closed source preview can prove one new unnamed
solo plan against the verified baseline and settled tail of the current
generation. It leaves the data and pending queue unchanged. Checks hold
a missing raw intent, changed standing scope and other unsent work. Verified
initialization, download and replacement now retain device-only proof of
the original solo standing slot and its owner, even with zero recurring
plans. An authenticated same-generation refresh adds proof to an upgraded
copy and preserves an update-required hold and its checkpoint. Plain
portable restore confers no current-generation proof. A read-only receiver
check now verifies the exact slot and owner for an anonymous solo plan. It
holds when the standing rule, owner or a linked booking needs review. It
can inspect the exact held envelope without advancing the checkpoint.
Verified copies can carry the exact received version of an accepted plan.
They require its evidence and reject a mismatched or missing record. The
previous build refused the new backup and baseline before changing its
destination. The updated build restored and re-exported real fixtures
from each of the three earlier backup versions.
A closed receiver now retains the exact scoped plan across restart until
its standing and owner evidence is ready. Once accepted, the plan and
its evidence save together. Verified copies refuse to discard a staged or
quarantined root. Closed replay now gives one unchanged, acknowledged solo
booking the same roster and attendance preview in either arrival order.
The focused checks reopened both copies and compared the original booking,
ledger, and export evidence. A changed booking, roster override, or existing
or staged attendance still holds the plan. The connected development flag
shares one new unnamed recurring Guest for an unchanged solo series. Mac
saves it through **Planned Attendees** as an exact scoped root. iPhone Day
can show the guest on its original booked visit. The store holds competing
roots for the same series, preserves any previously settled roster, and
blocks attendance on affected visits. Thirty-four focused tests passed,
including exact acknowledgment, interrupted saves, the older reader's hold,
retry after upgrade, and the two delivery orders with a linked booking.
The signed guest handoff and upgrade with unsent work passed. The Mac
added one recurring Guest to Parker’s two Friday visits. It kept the
original 2 p.m. booking. The older iPhone saved a separate 8 a.m. booking
with sync paused in the app. On reconnect it asked for an update and
reported that the edit was saved on this iPhone. The queue held the
exact booking while it waited for the update. The updated signed iPhone
cleared the hold, showed **1 planned guest** on the 2 p.m. booking, and
uploaded the saved 8 a.m. booking automatically. The Mac fetched it via
**Sync Now**. Restoring its verified backup reproduced both bookings, the
exact guest plan, the same payer preview, and the single unused session.
The trial required an unchanged original client profile. Syncing further
changes to the guest plan, settling competing guest plans, and a signed
trial of competing stop dates remain open.

Local note sync checks cover explicit clears, receipt retries, and delivery
before a booking or preceding note arrives. Competing edits keep their
exact records and leave the last saved note readable. The store can compare
the latest version on each branch, including an explicit clear and a later
edit still waiting in the inbox. It reports missing or quarantined history
when a choice would be unsafe. Both signed builds include **Compare Note
Versions** in the booked visit’s Day menu for the verified development
workspace. The signed Mac opened the sheet from an existing fake booking.
The Simulator showed an edited note and a clear on the same leading edge.
At Accessibility Medium and the largest accessibility text size, the title
scrolls with the versions and **Done** and **Save** stay visible. Both
walkthroughs selected a long note, scrolled to the cleared version, and
saved and reopened the clear. The accessibility layout still needs a
physical iPhone walkthrough. The standard-text Simulator check passed and
the updated signed iPhone build installed and launched.
The store saves a choice against every reviewed branch and refuses a changed
review. Checks preserve drafts, all parents, and exact source payloads
through backup and restore. A backup with a settled note needs the updated
build. The Simulator chose a clear in the Day menu, saved it, and reopened
the review with no competing versions. Local receive checks wait for a
choice’s full branch history, retain exact received variants, and keep the
current note visible when competing choices or a third edit arrive. The
shared receiver now replays notes alongside profiles and bookings, including
in a verified first download. It keeps the previous checkpoint if a newly
completed branch proves invalid. The closed delivery queue keeps edits,
choices, and later notes in parent order. A missing local parent holds
dependent work, and an exact receipt clears only its matching intent.
Both signed apps have an explicit development trial for notes on existing
bookings. The iPhone Simulator restored a draft after termination, saved it,
and refused a late Save after access was withdrawn. The signed Mac saved a
fake note from Day and cleared its pending change. The signed iPhone received
that note once on the same booking without **Sync Now**. A signed probe then
saved a successor through the iPhone’s normal note-save path while the Mac
was closed. The exact iPhone revision was acknowledged and the Mac showed
its text on the same booking on launch without **Sync Now**. The ordinary
iPhone build was restored. In a separate passive run, the iPhone’s next
fake note was acknowledged and the same revision appeared in the signed Mac
store while SlotIt stayed open and inactive, without **Sync Now**. Both
regular signed development builds were restored. Cellular delivery remains
open.
When two ordinary note edits compete, an exact, already-saved local edit
can now send after the receiver validates the rival. On the previous build,
fetching the first edit could leave the second edit held on one device.
Local checks let both peers see both alternatives and settle from either
device. A previously published choice can also be compared with a late
ordinary edit once its reviewed parents are verified. New edits, stale
choices, and missing or quarantined evidence stay held during review.
In a signed competing-note trial, the apps paused their business sync while
each saved an alternative to the same fake note. The Mac uploaded first.
The iPhone fetched that edit, sent its own clear, and cleared its queue.
After **Sync Now** on Mac, its comparison showed both alternatives. Saving
the Mac text produced one choice that the iPhone received with both parents
and no pending note. Both regular signed development builds were restored.
Choosing on the signed phone and repeating the trial with radios off remain
open.
The shared receiver and verified first download now replay Snooze and Wake
alongside booking changes. Tests preserve the exact edit while it waits for
its booking, attendance, standing occurrence, or prior snooze. Competing
changes stay available for review. An incompatible dependency preserves the
last checkpoint and both pieces of evidence. A closed send queue accepts
only attendance reminders for dated solo bookings with confirmed ordinary
history and no ledger outcome dependency. Its exact acknowledgements leave
baseline-only, standing, and ledger-dependent markers pending locally.
The signed development flag connects that subset to the engine. Sending
stays off by default. In the signed Mac Session Log, **Sleep Until** hid
Robin’s attendance reminder and **Wake Now** brought it back. The signed
iPhone received the exact snooze and its linked wake. The appointment
history and ledger were unchanged.
Weekly availability and working hours save their exact revisions for
local replay. Checks preserve the prior revision, stage missing dependencies,
and hold competing changes for one weekday while applying independent
weekdays. Existing bookings stay intact. These streams still need live
delivery and a supported review route.
Dated client absences and withdrawals save exact pending records. Local
replay waits for the client and the absence named by a withdrawal, keeps
concurrent withdrawals, and leaves affected bookings available for review.
Mixed batches and verified initial downloads replay dated absences with
bookings and profiles. The store holds a reused operation ID before
projecting either new record. The recovery summary counts each pending
absence edit once. The opt-in receipt path clears only exact, eligible
changes. Checks preserved both pending edits after an altered receipt and
cleared them on an exact retry. The development adapter can opt in to the
same queue and acknowledgement path under the verified binding. The apps
leave sending disabled. Signed delivery and a native editor remain open.
Dated calendar blackouts preserve the author’s recorded time during replay
so elapsed booking review stays consistent. The shared receiver and verified
first download replay dated blackouts and withdrawals alongside bookings.
Checks keep affected bookings visible, flag them for review, and retain the
exact withdrawal and target when the target proves incompatible. The store
keeps both withdrawal IDs if two devices remove the same blackout, and
verified backups retain both. A backup with overlapping withdrawals needs
the updated build. The development adapter can opt in to sending standalone
dated edits. It clears only exact receipts and keeps pending work on a
payload mismatch. With the Mac development opt-in, **Block Time** flagged
Robin’s existing visit and kept it booked. The signed iPhone received the
one-time blackout and its later withdrawal. The visit’s booking history and
ledger were unchanged. Both apps keep blackout sending off by default.
Recurring and compound blackout delivery remain open.

Both signed development apps carry the dedicated CloudKit container and
development push entitlements. The Mac resumed first publication after a
CloudKit owner alias caused a failed verification read. The iPhone
downloaded the data with its original booked visit and weekly standing
rule. The Mac later booked Robin Example at 10:15 a.m. on December 3. The
iPhone received that booking and moved the same visit to 11:15 a.m. The
signed Mac displayed the revised time. The iPhone initially retained a
pending upload after the Mac applied the move. After a signed relaunch,
the corrected foreground read verified the exact outgoing record and the
iPhone cleared the pending count. A later note exercise verified passive
Mac delivery. A separate Mac note appeared on the signed iPhone when SlotIt
returned to the foreground, without **Sync Now**. The exact note was absent
while SlotIt stayed in the background for roughly four minutes. Passive
iPhone delivery and spoken VoiceOver checks remain open. A later signed
booking remained absent on the background Mac for ten minutes after the
iPhone saved it. Returning to the Mac window did not fetch it during the
next 30 seconds. **Sync Now** retrieved it within seconds. The Mac now
checks on application activation. In a signed retest the iPhone’s move
was acknowledged while the open Mac still showed the old time. Returning
to SlotIt showed the new time within 20 seconds without **Sync Now** or
relaunching. Background delivery timing remains variable.
With Wi-Fi off in Settings and 5G visible, the signed iPhone booked Casey
on December 4 at 9 a.m. The exact booking was acknowledged and both iPhone
booking queues were empty before Wi-Fi was restored. The Mac then showed
Casey once at 9 a.m. without **Sync Now**. Standing rules and the ledger
were unchanged. The iPhone rejoined its original Wi-Fi.
The signed iPhone 13 opened the same sample with Airplane Mode on and Wi-Fi
off. Through Device Hub, the native **Move Visit** editor moved Casey’s
fake December 10 booking from 10:30 a.m. to noon. A full iPhone app restart
kept the exact move and its one queued change. Reconnecting acknowledged
the move and cleared the queue. The signed Mac app reopened and showed
Casey once at noon and Avery’s 9 a.m. standing appointment. No **Sync Now**
was used. Standing rules and the iPhone ledger matched the original copy.
The ordinary signed iPhone build was restored. While offline, the footer
showed a generic sync error despite the available local calendar. Local
checks now recognize specific connectivity failures after opening an
accepted local copy and keep the pending count visible for unknown sync
errors. Account, recovery, and data review messages take precedence.
Both signed app builds compiled. On the signed iPhone 13, a cold reopen
with Airplane Mode on and Wi-Fi off showed the local calendar and Offline.
Saving Taylor’s fake December 4 booking showed one change waiting to sync.
An offline **Sync Now** retry kept that count visible. Returning to SlotIt
after restoring the original network settings showed the new sync time,
and the exact booking receipt was present with both booking queues empty.

The owner approved iPhone-first SlotIt setup and resolving all supported
conflicts on either device. The first signed sync trial remains Mac-led.
The iPhone development setup can also start an empty copy of SlotIt through the
normal Create screen and later offer to publish it from Settings. If a
different copy in iCloud exists, opening it keeps the local copy in a
separate workspace. Local checks cover retry after interrupted Create,
restoring a backup with the same SlotIt data ID, and reopening a publication
only under the verified owner account. The Simulator created and reopened
an empty copy of SlotIt, including an ordinary relaunch without launch arguments,
then reached its iCloud connection choices from Settings.
The Mac can verify and open a separately stored iCloud sample. An empty Mac
checks again on activation and offers **Check iCloud Again**. The signed
Mac reopened its original accepted local copy after an update.
The shared store can now review connected bookings that overlap after
delivery, recheck every visible hold and the new time before saving, and
move or cancel an eligible booking. A signed handoff staged a fake move
with SlotIt's phone transport paused, closed the iPhone app, then cancelled
the original time on Mac. The iPhone reopened and held both times. Both
apps displayed the same choices. After the iPhone kept the cancellation,
the Mac caught up on launch without a manual sync of the choice. Both
copies had the same exact operation payloads, one resolution naming both
parents, zero pending changes for the visit, and no ledger entry. The Mac
used manual catch-up to show the comparison before settlement. In the
reverse signed handoff, the Mac saved a move with SlotIt transport paused
and closed. The iPhone cancelled the old time. Both apps showed both holds
after the Mac reopened. Saving the cancellation on the Mac now wakes sync
even when the appointment list stays the same. The open iPhone received the
Mac choice without **Sync Now**. The saved records agreed on both parents
and one resolution, with zero pending edits or ledger entries for the visit.
In the signed radio-off trial, the iPhone moved Rowan’s fake December 8
booking from 9 to 11 a.m. with Airplane Mode on and Wi-Fi off. The move
survived reopening offline. The Mac cancelled from its last synced copy.
On reconnect the iPhone showed both holds automatically and refused
Casey’s attempted bookings at 9 and 11. A separate 10 a.m. booking
reached the Mac after **Sync Now** while both holds were still visible.
The iPhone kept the 11 a.m. move. The Mac picked up that choice without
another **Sync Now**. Both copies kept one resolution naming both edits,
Casey’s single booking, and no scoped pending entries or Rowan charges.
The iPhone booking review title now wraps, and both actions stay above the
scrolling list at accessibility sizes. The Simulator used the full title
and saved a choice at standard and largest text.
Profile edits save their exact pending
envelope with the edit. Local mixed-batch replay preserves competing
profiles and unknown optional fields, and keeps a booking pending until
its client profile arrives. These checks passed across relaunch and
interrupted replay. In the opt-in signed profile trial, the Mac created
Casey Example and the open iPhone received the profile without **Sync Now**.
The Mac pending message cleared. The signed iPhone saved Taylor Example,
retained the exact profile receipt, and cleared both profile queues. The
hidden Mac showed no receipt within ten minutes and asked to verify its
account after activation. A signed diagnostic found the exact operation in
iCloud while the Mac SDK fetch completed without visiting its data zone.
On reopening, the signed fix fetched the verified active data and
displayed Taylor without **Sync Now**. Repeating sync kept one profile.
The fallback reads the verified baseline and later operations. Both fetch
paths pause sends and checkpoint writes during replay. A failed apply holds
them until replay is attempted again. The Store retains a malformed ordinary
batch and its earlier staged evidence across relaunch. Checks preserved the
checkpoint and pending edits, required the full accepted retry to clear the
hold, and archived the evidence after a verified replacement. Both apps
distinguish an unreadable change from a record that needs an updated build.
Malformed envelopes rejected before Store replay, representative cloud
timing, and passive delivery still need checks. Focused Store checks
preserved an applied dated booking’s exact unknown optional field through
backup, restore and a new verified baseline without carrying an old receipt
into the new generation. Backups with this evidence require the updated
reader. The mixed-version signed exchange remains open. In a signed sequential
profile trial, the Mac and iPhone saved different nicknames from the same
fake profile. The client card showed the common saved profile with
**Review Profile Conflict**. Both signed apps displayed the two distinct
nicknames. The iPhone saved the choice locally and the Mac showed it
after **Sync Now**. Both databases retained the same resolution, both
exact parent revisions, and no pending profile edits. Store checks cover
both arrival orders, an already-open card, and backup and restore of an
unresolved profile. In a second signed trial the Mac saved the choice, and
the iPhone received it on foreground activation without **Sync Now**. The
Store refused a stale save from the already-open iPhone comparison. Both
copies retained one exact resolution and both original edits, with no pending
profile entries. The open comparison now refreshes after accepted sync. A
Simulator check kept the selection after an unrelated edit, then dismissed
the confirmation and cleared both choices when the peer’s resolution arrived.
The signed iPhone 13 verified the previous whole-profile comparison at the
largest text size. The field-choice layout needs its large-text capture
in the [manual update backlog](manual-update-backlog.md).
The Mac hides the local data when account access changes and tries once per
activation to verify the saved account. A signed check with a simulated
account notification reopened the same workspace with fake data without a manual retry.
The real sign-out and second-account checks remain open.
An unsupported sync record now preserves the rejected record and the last
accepted checkpoint. The development apps ask for an update. Checks cover
pausing sends across relaunch, continuing to check for a restore, and
archiving the rejected record if a verified replacement supersedes its
generation. The signed mixed-build check remains open.
The refund review checks funding across all receipts on the client’s
account and keeps previously applied refunds. The store refuses a changed
selection or funding snapshot before saving the resolution. Purchase History
on iPhone and Mac offers review on the affected legacy purchase receipts.
Both app targets build the shared review, and the fake SQLite walkthrough
verified saving choices across receipts. The native review and delivery of
competing refund operations still need checks.

Local ledger replay tests preserved exact payloads while staging out-of-order
dependencies for solo attendance, legacy purchases, and refunds. Saving these
edits in an iCloud-connected workspace enrolls the exact pending envelope with the
ledger entry. Local checks cover rollback, dependency holds, exact receipts,
and preservation of pending envelopes and raw ledger history after restore.
Replaying attendance kept a single debit. A closed queue checks that a first
no-charge solo attendance or uncharged no-show uses an unchanged dated booking
with an exact receipt in the current generation. The saved outcome must name
that same booking creation. Older or mismatched evidence leaves the pending
entry intact. Paid outcomes, standing and group bookings, disputed changes,
and restore-held work stay local. A new first no-charge attendance on an
unchanged standalone booking now saves a typed envelope with its local ledger
entry. It keeps the original ledger bytes through reopen and clears its
pending entry only on the exact typed receipt. A local backup and restore keeps
the unsent attendance without its previous cloud address. The closed receiver
applies the unchanged booking case once without using a prepaid session.
An eligible new uncharged no-show uses the same typed format. Older pending
entries keep their original format. Closed Store checks gave each device the
same unchanged solo booking. Both copies kept the exact no-charge and no-show
outcomes and could select either through the shared attendance review without
using prepaid credit. Duplicate delivery and a retry after reopen preserved
both receipts. The closed receiver now keeps a choice that arrives ahead of
its original outcomes across reopen, then applies it once both exact
receipts arrive. A third outcome or a conflicting choice in the journal
keeps settlement on hold. The development apps now expose this comparison
from a finished standalone visit’s Day actions. The development receiver
can read these records on an ordinary reopen. The solo attendance trial flag
enables its native actions and sending. An eligible individual save can
enroll the exact receipt locally on an accepted development binding even
with the flag off. Bulk reconciliation uses legacy ledger entries. The
ordinary queue sends the choice after
both exact outcomes are confirmed. If an outcome arrives before the original
booking is acknowledged, the acknowledgment releases the held result in the
same transaction. Store checks covered both chooser devices, first download,
and replacement. A backup waits while admitted evidence still needs replay.
Ordinary corrections wait for their own sync support on visits with this
exact connected ledger history. The signed apps recorded **No-show** on Mac
and **Attended (No Charge)** on iPhone for two fake visits, with Mac transport
paused during the edits. After resuming Mac sync, both choices appeared on
each visit. The Mac chose No-show for December 1, and the iPhone chose
Attended for December 2. The choices reached the other device without
**Sync Now**. Returning to Mac fetched the iPhone choice and dismissed the
open confirmation for the old selection. Both databases retained both
original outcomes and one exact choice per visit. The booked times stayed
at 1 p.m., with zero charges and empty attendance queues. At the largest
text size, the signed iPhone showed the review action first, kept both sheet
controls visible while scrolling, and saved after scrolling the confirmation.
The later signed Mac and iPhone update reopened the same workspace with fake data.
Both showed Jordan’s settled visit in Day. Device Hub showed the booked
ellipsis and availability controls on the same trailing line. The iPhone
store retained the exact bookings and both choices after migration, with
empty booking and ledger queues.

A separate closed receiver for the first zero-charge outcome waits for the
original booking creation and checks its exact bytes, client and time in the
accepted generation. Checks in both arrival orders kept a proven competing
move and the recorded outcome visible together, without a debit. Existing
outcome rivals stay held. Closed tests for one exact Clear and one proven
standalone move now converge in either arrival order. Both copies preserve
the moved booking and exact ledger bytes, show the same terminal review, and
hold new attendance after reopening. The local Clear installer still
requires the unchanged booking. Two exact Clears of the same acknowledged
outcome on an unchanged solo booking now keep both records and have one
cleared result in either order. A Clear that arrives after a new outcome
is already recorded stays staged and holds backup. It still needs an active
attendance hold and review before ordinary delivery. The native terminal
review remains open.
The apps and ordinary sync dispatcher still leave this stream closed. Offline
probes found that an old no-show can block attendance after a concurrent move,
and that a later clear can remain on one peer. A separate local dispatch check
sent a move whose earlier attendance was still local. The peer could project
the move, but its portable backup and new baseline could not verify the
missing attendance. Replaying the original outcome made backup verification
pass without changing the move. The ordinary sender now keeps these moves
and their dependent edits pending while attendance delivery is being built.
Both receive paths keep the exact move in the local journal until its booking
ancestors and matching attendance are present. Independent edits replay
normally. Exact legacy ledger replay releases a held move and its descendants
without resending them. The closed no-charge receiver also releases a move
that already named that outcome. It keeps the move sequential and avoids a
false conflict. Checks verified backups before and after replay.
Previously projected moves with missing evidence still need recovery.
The development footer counts a saved move held for attendance separately
from work ready to sync. It preserves account, update and recovery messages.
An offline Simulator fixture showed one eligible change and one held move
before and after a cold launch. The two exact booking envelopes and saved
attendance bytes remained queued. Both signed development apps built.
The owner chose to review the move and recorded outcome on either device
and keep existing attendance
and charges until that choice. New dated solo moves and outcomes record the
other history they saw. Local replay in both orders shows the moved time and
the original attendance together, holds new attendance, and preserves an
existing charge. Sequential edits and older records without that evidence
retain their behavior. An exact **Keep** survives reopen and verified backup,
and new evidence reopens review. A paused restore prevents saving a new choice.
The optional **Review Moved Visit** screen shows both times, the recorded
outcome, and any recorded charge. The two app targets build the screen.
The fake Mac walkthrough closed it without changing the review, then chose
Keep without changing the booked time or remaining credit. At the largest
iPhone Simulator text size, the details scrolled while both actions stayed
visible. The fake visit kept its exact outcome after a full app restart.
This comparison is limited to the development opt-in while the full
resolution and delivery are being built.
The connected comparison opt-in now admits one exact, uncharged No-show
alongside a direct standalone move that recorded seeing no outcome. Both
receiving orders and reopen preserve the original No-show and moved time.
A paid claim or Clear for the visit keeps the replay held. Canonical
history survives backup and a fresh generation. Optional outer fields stay
in the local receipt and hold export when a backup cannot carry them.
Both signed targets built for the comparison. The same opt-in now saves
**Keep Outcome** after both original changes are acknowledged. The choice
preserves the moved time, No-show, and balance. Version 12 carries the
exact choice and both original changes through backup and replacement.
Forty focused tests passed, including early receipt, cold reopen, an
interrupted save, a later move, and portable restore. In the signed fake
trial, the iPhone moved Parker's 1 p.m. booking to 2 p.m. with sync paused
in the app. The Mac recorded a No-show at the original time. Both apps
offered the same comparison and **Keep Outcome** after reconnect. The
iPhone saved the choice and uploaded it automatically. The Mac fetched
the move and the choice via **Sync Now** after each activation attempt.
The signed Mac verified a version 12 backup. A restore of that file and
the phone's saved records agree on the three booking IDs, the exact
move, No-show, and choice, and zero change to the balance. The earlier
prepaid settlement also survived. This run used manual fetching on Mac.
The later Clear trial verified automatic Mac fetching on application activation.
An internal Clear for one exact zero-effect outcome preserves the reviewed
move and attendance together. A later move that cannot prove it saw the
Clear reopens review and holds new attendance. Local checks cover both
delivery orders, exact retries and paid descendants whose settled debit
must remain. A verified baseline or portable backup must carry the exact
Clear evidence. The previous reader rejects backups with it and keeps
the destination empty. A Clear that races a move still needs a native
comparison and settlement for the reopened review.
A closed receiver can also preserve a zero-effect Clear written before the
competing move was known. It requires the exact first outcome and booking
creation in the accepted generation. A later move that did not see the
Clear reopens review. If that move arrived first, the original outcome
stays recorded and the closed receiver refuses the Clear. A move that names
the Clear stays sequential. A settled paid successor keeps its debit.
Verified copies carry the evidence separately from the unchanged ledger
bytes. The previous reader refuses that format before changing its
destination.
The closed Clear inbox keeps the exact received receipt across restart
and waits for its first outcome and booking. It holds competing variants
for review and preserves already settled charges. A received Clear that
is waiting or quarantined holds portable export and baseline capture so
neither copy silently drops its evidence. The connected development
opt-in admits one exact **Clear Attendance** for an acknowledged,
uncharged No-show on an unchanged standalone visit. The action appears
on both devices after acknowledgment. The booking and balance stay the
same. Further attendance edits after this Clear and competing Clear
variants still need ordinary delivery and review.
In a signed fake-data check, the Mac recorded Parker's 4 p.m. No-show.
It offered **Clear Attendance** after syncing. Cancelling its confirmation
left the No-show intact. The iPhone received it, cleared it, and uploaded
the correction automatically. The Mac still showed No-show while inactive.
Activating SlotIt fetched the correction within three seconds without
**Sync Now**. The appointment stayed at 4 p.m. on both devices. The signed
Mac exported a verified backup. Its restored records matched the phone
on all four booking IDs and times, the exact Clear and original No-show,
the same balance, and the two earlier decisions. Forty-four focused tests
passed for the final Clear and attendance replay, including missing
dependencies, interrupted saves, exact retries, and verified copies.
The Mac now keeps a foreground catch-up request for the selected copy of SlotIt
when a sync is already busy and runs it when that command finishes. The
signed Mac build passed. Returning to a busy Mac still needs a signed check.
Local replay also covers standalone personal package receipts from the
current purchase editor. Checks preserved the buyer, original price and tax,
and exact payload through reordered delivery and retry. Solo attendance used
one session from the replayed receipt. A pending receipt stays local if an
unsent correction, transfer, or group allocation already changes its credit.
Local correction and void replay now require exact evidence of a standalone
receipt and its linked revisions. Two local peers kept competing choices
and refused a stale review. A void preserved settled attendance and both
sides of existing transfers. An unsent receipt can still be corrected on
its own device. The opt-in trial sends eligible standalone receipts. Live
transport and conflict checks remain open for transfers and compound payments.
The Store can assess a proposed personal transfer against its current
ledger. A competing transfer stays held when it would displace a paid
visit or an already-applied onward transfer. Independent credit remains
eligible. The check reads both sides together without changing the ledger.
The closed transfer receiver keeps one exact transfer tied to an
acknowledged unused solo purchase and two verified client roots. It waits
for missing receipts, moves the selected sessions on both balances, and
keeps payments unchanged. When the transfer and an attendance claim for
the same credit are both staged, they wait for review. A late rival keeps
the first applied accounting and retains both receipts. Verified copies
wait for a format that can carry the exact transfer and its dependencies.
Thirty-eight focused transfer and prepaid attendance tests passed.
Ordinary delivery, using received credit, and settling this conflict in the
apps remain open.
The Store can settle two claims funded by competing transfers of one
personal prepaid session. The owner’s choice keeps one visit prepaid, keeps both
attendance records, and sends the other visit to payment review. The save
checks the reviewed booking and ledger records again and writes the choice
and payment change together. Tests cover both choices, retries, stale
reviews, rollback, and backup recovery. Backups containing the settlement
need the updated reader. Either booked visit can find the same local review,
even when its charge is held. The lookup hides stale, settled and restore-held
reviews. In an empty signed Mac verification workspace, the native File
menu restored a settled fake backup. Day showed Morgan’s visit as attended
and prepaid. Robin’s attended visit showed **Needs Payment** and opened the
ordinary payment review. The iPhone Simulator restored the same backup
through the Store and checked both histories and Robin’s payment review.
The Store can now compare and settle against the same accepted iCloud
generation. It refuses a stale choice when a relevant booking or ledger
change is held, and checks account, restore, replay and identity fences.
Tests kept both attendances, charged only one session and reopened
payment for the other visit. The local fake **Review Prepaid Session…**
screen now opens from either Day booking on Mac and iPhone. It shows both
attended visits, their booked times and a distinct actual time. The native
Mac check kept Robin prepaid and opened Morgan's payment review. The
iPhone Simulator chose opposite visits at standard and largest text and
opened payment review for the other visit each time. Signed transport
for the selection and the connected route remain open.

The owner approved the Mac **Needs Attention → Actions → Review Prepaid
Session…** route. In the isolated Mac build, Robin Example’s History opened
the two-visit comparison with Morgan Example. The check left the choice
unsaved. The owner approved a common question, **Which visit should this
payment cover?**, and a short explanation of how both visits used the same
session. The Mac check showed Taylor Example as the original buyer in the
two-transfer example and showed the separate explanation for direct use of
one purchase. The mixed transfer and returned group session cases passed
the focused sync tests. See the [Help backlog](manual-update-backlog.md).

The Store can also compare two visits for one client that claim the same
single-session purchase directly. The comparison checks the unused
purchase from the accepted baseline and both exact booking and attendance
receipts. Focused checks covered reopened peers, wrong owner and generation,
portable restore, an additive upgrade and interrupted publication. This
comparison can now save either choice locally. One visit keeps the session,
both remain attended, and the other opens normal payment review. The
choice and payment change commit together. Reopen, stale review, rollback,
backup, verified baseline, and later booking-move checks passed. Backups
containing the choice need the updated reader. Both apps compile the
direct-claim review in the isolated fake workspace. At standard text the
iPhone Simulator kept the 9 a.m. visit prepaid. At the largest text it
kept the 11 a.m. visit. After each relaunch, both were attended and the
other opened payment review. See the [signed direct-claim trial](#paid-attendance-trial).
### Paid attendance trial

The first paid receipt preserves the original attendance bytes and checks
the exact acknowledged booking and baseline purchase. Focused checks
kept both contender receipts eligible on the same proof and refused
changed booking or purchase evidence. Closed replay waits for those
witnesses, keeps both received claims without choosing one, and applies an
exact duplicate only once. A verified replacement archives old paid receipts
under their original binding. A settled, acknowledged single claim can now
be backed up and restored with its exact booking, purchase and attendance
evidence. The new backup and baseline records carry historical evidence
without the old CloudKit address. A previous reader refused the update
before installing the new record. Pending, quarantined, and disputed claims
still hold export. The focused run passed 116 tests. Ordinary paid delivery
requires the development trial flag.
The same local choice now accepts two exact typed claims. Both choices and
an exact retry passed after reopen. Mixed receipt types, changed payloads,
and missing purchase proof leave the comparison held.
The closed paid authoring path saves the attendance and its exact send
intent together. An exact acknowledgment retires that intent. A competing
claim arriving first keeps the local original eligible to send. Settlement
waits for both acknowledgments. The focused run passed 97 tests, including
an interrupted save, reopen, and one paid handoff between test copies.
An ordinary move that explicitly observed the paid outcome can now follow
that outcome in the closed replay. The original paid receipt stays eligible
while the local move waits. Both delivery orders preserved the moved time
and one debit. The focused run passed 41 tests, including a replay failure
and an unobserved move that remained held for review.
The development adapter can now exchange the exact paid receipt when
explicitly enabled in tests. A normal app launch still keeps this route
closed. Focused checks passed for the default-off behavior, a retry after
reopening, booking acknowledgment, initial download, replacement, and
an obsolete generation. An exact pending transfer funded by the same
purchase blocks a new paid attendance save and holds an existing paid
receipt in its queue. An acknowledgment leaves a held receipt queued.
A transfer from a different purchase leaves the save and delivery eligible.
The focused tests reproduced the older gap and verified the correction.
The development Day editors pass their reviewed booking head and attendance
decision to the paid save when the explicit trial is enabled. Both native
apps compiled, and the targeted test ran
the same preview, Save, and acknowledgment on two copies.
Closed replay now keeps an exact paid Attended and uncharged No-show on
the same visit in either arrival order. Neither choice debits the account
while review is open, and the single prepaid session stays reserved.
Reopen, changed receipts, rollback, and the solo-with-guests editor guard
passed in the focused run. The closed local choice requires both receipts
to be acknowledged. Keeping Attended spends the held session once, and
keeping No-show releases it. The same choice ID survives reopen and an
interrupted save rolls back. Opted-in shared delivery sends the two exact
originals in either order and retires each after acknowledgment. Both
copies held the session for review. The opt-in transport also delivered
either exact choice when it arrived before its originals. The focused
checks covered cold reopen, interruption, and exact acknowledgment.
Two different choices on the same pair remain held. Both signed builds now
compile the shared attendance review for the opted-in paid pair. It shows
both outcomes and unlocks the choice after both original receipts are
confirmed. The targeted test saved both choices through the same Store
entry point.
Both fully acknowledged outcomes of that one-session review now survive
portable export, initial download, and verified replacement. The focused
checks retained the exact original No-show and choice payloads, preserved
the paid receipt, and verified zero or one remaining session as selected.
Missing evidence prevented installation, and unfinished choices still hold
export. Later corrections and reuse of the released credit remain held in
this connected trial.
The first paid handoff also accepts an unused multi-session personal
purchase from the verified baseline. With a five-session receipt, the two
test copies each retained four sessions after a duplicate delivery. Backup
and verified replacement retained the same balance. Two visits saved
before reconnecting, delivered in reverse order with a duplicate, left
three sessions on both test copies. Portable restore and verified
replacement kept the three sessions and both exact historical receipts.
Spending beyond capacity, spending again after replacement of an already
used package, and mixed outcomes for multi-session packages remain held.
The signed trial builds cover the first paid visit.
The same scoped trial also accepts a standalone personal purchase made in
an existing connected copy. The first paid visit waits for the exact
purchase acknowledgment. The targeted adapter test recorded a five-session
receipt, delivered it twice, and left four on each copy after attendance.
The connected iPhone trial now offers **Buy Sessions** and **Available
Sessions** on an active client's profile. The signed iPhone recorded two
60-minute solo sessions for Casey Example at CAD $80 each. The Mac showed
one CAD $160 receipt and the same two available sessions after **Sync Now**.
Connected **Purchase History** opened that exact receipt on the signed
iPhone and showed the saved price, quantity, and tax. Its details are
read-only. Both builds are on Casey's sample client for the owner to try.
The purchase save checks the accepted local copy, buyer, and quote and enrolls
the exact receipt in the same transaction. Focused Store and adapter
checks passed for stale pricing, account and restore holds, interrupted
enrollment, exact retry, and duplicate delivery.
On the signed iPhone, a new Mac pricing plan had not reached the phone.
Six profile revisions referenced it and rejected the whole fetch, which
included Taylor's new booking. The exact fake batch reproduced that failure
on the copied phone store. The ordinary receiver now stages those profiles
with their exact bytes and applies unrelated bookings. The focused run
passed eight tests, covering duplicate delivery, reopening while held,
protection against incomplete backups, and replay when the plan arrives.
The signed phone received Taylor's booking, kept all six profile revisions
staged, and showed the pricing wait in the footer.

In the existing workspace with fake data, the signed Mac recorded five 60-minute
sessions for Taylor Example and sent the purchase with **Sync Now**. The
signed iPhone received it and previewed **Uses 1 session** for Taylor's
December 3 visit at 3:30 p.m. Pacific. The iPhone saved attendance and
acknowledged the exact receipt without a manual push. The copied phone
store had one paid attendance, four remaining sessions, and an empty
ledger outbox. The Mac used **Sync Now**, showed four sessions, and recorded
one session deducted in History.

The signed paid conflict check used a separate test workspace with one
unused prepaid session in its initial copy. With only SlotIt’s connection
held, the iPhone recorded Parker’s December 3 visit at 9 a.m. Pacific as
attended. The Mac recorded No-show. On reconnect, the iPhone compared both
outcomes and kept the uncharged No-show. The Mac received it after **Sync
Now**. Both kept the booking time and one available session. A restored
Mac backup matched the two originals and exact saved choice from the
iPhone, with no pending attendance writes. The existing support boundary
for multi-session paid conflicts still applies.
The iPhone attendance comparison now puts the full title inside the form.
The Simulator showed the heading and both actions at standard and largest
text sizes using the two original fake outcomes.

The opt-in paid trial now opens **Review Prepaid Session…** on either device
when two finished solo visits claim the same last session from an unused
one-session purchase in the verified baseline. Both visits stay attended.
The selected visit uses the session and the other needs payment. The app
waits for both exact original receipts before accepting a choice. Backup
version 11 preserves those receipts, the choice, and its payment release.
Both signed targets built, and 30 focused tests passed, including either
choice, arrival before the originals, exact acknowledgment, rollback,
competing choices held for review, and portable restore. In a separate
signed workspace with fake data, the iPhone app saved the 9 a.m. visit while its
connection was simulated offline and the Mac saved the 11 a.m. visit. Both
showed the comparison after reconnection. The iPhone kept the 9 a.m. visit
prepaid, and **Sync Now** on the Mac showed **Needs Payment** for 11 a.m.
The Mac's verified version 11 backup restored both visit IDs and times,
both attendances, one debit, zero available sessions, and one open payment.
It matched the phone's exact two original receipts and saved choice.
On the updated signed Mac, a new 1 p.m. booking offered **No-show** as
soon as iCloud acknowledged it on the same Day screen. Focused tests
verified one attendance action refresh for the new acknowledgment and
none for its retry.

The opt-in pricing stream passed a signed Mac-to-iPhone check. **Share Pricing
Settings** enrolled the Mac's exact saved rate under the verified active
generation. The iPhone received it automatically and applied all six original
profile revisions. The footer returned to **Last synced**, and Taylor's
attendance and four sessions stayed intact. A portable export and restore of
the copied phone store retained six clients, thirteen bookings, the same
pricing revision, the same attendance head, and four sessions. Ten focused
tests passed, including out-of-order pricing, stale saves, duplicate bytes,
and preservation of competing pricing heads. A later normal Mac Settings
save changed the fake 60-minute rate from $80 to $81 and **Undo Edit Pricing**
returned it to $80. Both changes reached the signed iPhone without **Sync Now**.
The phone retained all three exact pricing receipts and Taylor's four
sessions. Five focused tests covered atomic save and undo, a rollback during
default profile assignment, and replay after opening the opt-in version.

The iPhone trial now offers **Settings > Pricing**. An iPhone pricing save
and **Undo Edit Pricing** reached the signed Mac after **Sync Now**. While an
iPhone draft was open, a Mac rate change arrived automatically. The iPhone
kept the draft, disabled Save, and offered to reload the saved pricing. The
check restored the original $80 rate. The signed phone retained seven exact
pricing receipts and four prepaid sessions, with an empty ledger outbox.
Ten focused tests passed, including a save blocked by held pricing evidence.
Both trial apps now offer **Review Pricing Conflict** for two different saved
pricing revisions. A choice keeps one complete set of pricing settings and
records the exact two revisions it settles. Thirteen focused tests passed,
including delayed originals, stale review, and a second saved choice that
arrives later. The signed check held the iPhone app’s CloudKit connection
without changing the phone’s network settings. It saved a tax-display change
on iPhone and an $81 rate on Mac. After reconnecting, both apps showed the
two versions. The iPhone kept its $80 version, and the Mac received the
choice after **Sync Now**. A later Mac save restored the original $80 and
included-tax display on both devices. Taylor’s attendance and four prepaid
sessions stayed intact.

The reverse signed check saved the choice on Mac. The iPhone showed the
two saved versions, aligned the rates and tax values on the right, and kept
the complete **Pricing Conflict** title visible while scrolling. After
**Sync Now**, the iPhone showed the selected $79 rate and reopened Pricing.
The Mac restored the original $80 and included-tax display after the check.

The signed Mac verified a v9 backup. Restoring that file into an isolated
local store preserved six clients, thirteen bookings, the exact pricing
choice and its two originals, the later price, and Taylor’s four sessions.
Fifteen focused pricing tests passed, including missing and changed evidence
rejected before installing a baseline. Backups without pricing choices
continue to use their existing versions.

The trial review also handles matching edits, competing saved choices, and
an additional revision received while a review is open. Nineteen focused
tests passed, including a stale review, an altered parent receipt, reordered
delivery, the next ordinary pricing edit, and v10 backup validation. Both
signed builds reconciled matching offline pricing edits. The iPhone sent the
choice automatically, the Mac opened the settled rate after **Sync Now**, and
the original $80 rate and included-tax display were restored. A new Mac
backup used v10. Restoring both signed backup files kept the exact choices,
the latest pricing, six clients, thirteen bookings, and Taylor’s four
sessions. Competing saved choices have local replay evidence.

### Signed recovery and release checks

The signed Mac development build did not reopen the cached sample after an
app-only iCloud lookup failure on cold launch. The error occurred before
SlotIt began opening the local copy of SlotIt. A redacted probe found that macOS
provided no local iCloud identity token and the app had no cached identity
proof. The signed iPhone reopened its last accepted local copy under the same
simulated failure. Keep connected Mac cold launch offline open until a
same-account check works with the intended Mac configuration.

The shared backup tests verify the selected export copy before recording
the backup date. Creating a local copy of SlotIt records the choice even if it
stays empty. Restoring a verified backup records that choice in the same
transaction as the restore. The restore planner and mock-tested executor
check the exact account and zone, journal the source and attempt, and
authorize retiring the prior generation only after confirmed cutover.
Tests cover staged abort, lost acknowledgments, and recovery after losing
the initiating Mac. A damaged target after cutover stays paused. Local
preparation verifies the selected portable backup and checks the same
SlotIt data ID and binding before and after building its replacement baseline
in memory. Tests preserved the selected visit, note and recurring attendee
plan. The development sync engine records verified restore evidence in one
SQLite transaction. Both apps hold edits while that evidence is present.
The focused checks rejected malformed or stale control records and verified
that a confirmed abort resumes the same pending work. The development
transport checks the exact confirmed cutover before it can retire a zone.
The local Store adopts a verified replacement in one transaction. The
tests restored an earlier booking while preserving an unsent move, attendance,
an unfinished draft, and earlier history for recovery. Old writers and
receipts could no longer change the replacement. Failed installation kept
the original copy, pending work, and restore pause.
The initiating Mac can hold edits and ordinary delivery before submitting
the approved claim. The local hold survives offline reopening. Tests covered
interrupted authorization, release after the exact abort, and clearing the
hold in the replacement transaction.
The restore executor records a cancellation before releasing an unsubmitted
claim. It retries an interrupted release, retains a remotely aborted
allocation, and checks the attempt the owner reviewed before resuming or
cancelling. Focused tests covered a lost abort receipt and cutover winning
the race against abort.

The iPhone development trial hides the workspace while backgrounded and
while rechecking the account. Its open booking, move, and conflict editors
recheck the restore pause at Save. Focused checks covered busy rechecks and
account loss. The signed iPhone showed a blank app-switcher card for both
Day and an open New Visit draft. Returning to the app kept the cover in
place during account verification, then restored the same unsaved client,
date, time, and duration. A check with an editor open during a real restore
pause is still pending.

The iPhone applies Data Protection after opening the database and during
creation of migration recovery copies. A signed fake-workspace check on the
iPhone 13 confirmed the SlotIt data directory, database, WAL, and SHM used
protection until first user authentication at creation and after reopening.
The migration recovery copy used the same class. The normal signed build
was reinstalled and launched after the check. Access before the first
unlock after a restart remains unverified.

Both development apps can reopen the original SQLite file after an in-place
replacement, even if the app stopped before saving the new selection. The
iPhone keeps the selected copy of SlotIt for each verified account. Fake-account
checks covered switching selections and keeping the previous account's copy.
Both signed apps reopened the existing iCloud sample after the upgrade and
the iPhone retained Casey Example with an empty booking outbox. The owner
deferred the signed account-switch check.
After a replacement, the iPhone can show **Preserved Work** for the verified
copy of SlotIt. Local checks covered move, attendance, draft and other edit counts,
duplicate records and account isolation. An isolated Simulator fixture with
transport disabled resumed a local fake
replacement while its saved selection still named the prior generation.
**Preserved Work** showed one move, one attendance change and one unfinished
draft before and after relaunch. Checks kept both original booking IDs and
times, the exact archived changes and the draft text. The app saved the new
selection and its active queues were empty. The post-replacement export
format remains open.

The isolated Mac development app opens a verified portable backup through
**Review Restore Backup**. The native walkthrough picked the fake backup,
confirmed its three clients and two bookings, and closed the preview. The
sheet can also save a verified copy of the current SlotIt data. Both signed
builds compile the replacement protocol. The Mac review offers Replace and
the paused workspace offers attempt-specific Continue and Cancel. The signed
Mac verified a backup of the current sample with six clients, 12 bookings
and empty queues. With the owner's approval, the signed Mac restored that
backup and verified retirement of the previous development zone before
publishing the replacement. The running signed iPhone used an app-only
transport pause to queue a move and a zero-charge no-show. After the Mac
finished, **Sync Now** on the iPhone opened the restored data without
relaunch. It kept the original six client IDs and twelve booking IDs,
including Casey's original time. The settled ledger and solo prepaid
balances matched the pre-drill copy. The exact queued edits remained in the
iPhone's old-generation inventory. The restored queue was empty and an
old-bound receipt was rejected. The regular signed build reopened the
restored data and showed **Preserved Work** after reinstallation.
The signed drill exposed a duplicate count for the no-show under Other
edits. The Store now counts the typed envelope and its ledger row as one
attendance change. A focused run passed 30 tests, and the corrected Store
reported one move and one attendance change from the captured iPhone copy.
The updated signed iPhone reopened the restored data, synced on launch,
and showed the two correct counts in Device Hub. The remaining signed
recovery checks include returning during staging, first adoption on relaunch,
a delayed obsolete write, and recovery after losing the initiating Mac.
The local replacement inventory preserves enrolled operations, received
variants, and raw pending rows and relations from the original generation.
The tests cover unenrolled booking and profile edits, group rosters, a note,
same-ID collisions, account isolation, and rollback after interrupted capture.
The recovered records remain in the local inventory for later review.

The local fixes from the [December 1 code review](code-review-20261201.md)
are complete. Release 1 will be the local Mac app that practice owners can
use with real records. The owner has yet to declare Release 1. Use fake
clients in development.

The regular Mac and iPhone Release builds compiled locally again on
December 3 after the Day accessibility and sync footer changes.
The Mac verification build includes arm64 and x86_64 and targets macOS 14.
The iPhone build includes arm64 and targets iOS 17. Both bundle the same
13 Help topics, 15 illustrations, and license notices. On the iOS 27.2
Simulator, Settings → About displayed version 0.1 and build 1, copied both
values and the iOS version, and opened both dependency notices. SlotIt
showed its custom icon on the Home Screen. The signed iPhone 13 showed About
and both dependency notices, searched bundled Help for “session note,”
opened and enlarged the picture, and returned to the same section and
Calendar. A signed iPhone 13
walkthrough opened a local test workspace with 30 fake clients, 36 standing
rules and 576 historical visits. It searched for a client, jumped from
History to the selected booking, opened Week and Month, and cleared the
recorded attendance. History showed one returned session. The saved copy
kept all bookings and added exactly one correction. Year Overview showed
532 worked hours and returned to the expanded subtotal after opening an
August booking. A later signed Debug run measured the same dataset on the
iPhone 13. Local opening took 137 ms and the first Clients load took 43 ms.
Median screen-load times were 85 ms for seven Day loads, 62 ms for three
History loads, and 82 ms for three Year Overview loads. The interval ran
from the start of each load until data reached the view. Device Hub showed
the November booking, Example Client 1’s history, and 532 worked hours.
Touch-to-render timing and the iOS 17 deployment target still need checks.
The Mac currently has only iOS 27.2 installed for Simulator verification.
The only locally installed Simulator runtime is iOS 27.2.

## Mac capabilities and verification

### About SlotIt

The owner approved matching the SpentIt About window. Choose **SlotIt >
About SlotIt** to copy the version and build or read the terms and third-party
notices. The short **License and terms** page opens the complete bundled
license through **Read full Unlicense…**. The isolated Mac walkthrough
checked the short page without scrolling, the full license, and Back and
Escape. It also checked clipboard contents and both dependency notices.
The GRDB notice matched the pinned dependency’s license.
[Help backlog](manual-update-backlog.md)

### Calendar position and current time

Owner-approved and ready to try in the isolated Mac build. Open a visit from
Week, Month, Session Log or Overview to select and reveal it in Day.
**⌘[** and **⌘]** retrace appointment jumps and date jumps from Year to
Month and from Week or Month to Day. On today's date, the Day tab, **⌥1**,
**⌘1**, and **Today** place the current time about a third of the way down
the timeline. Day shows the full calendar date. Day and Week show a red dot
and dotted rule that refresh each minute. Week, Month and Year circle
today's date in red.

The fake-client walkthrough revealed a late Week repeat, a Month row for
today, a projected repeat from Session Log, and a late Overview visit.
**Today** recentered Day after manual scrolling and after visiting another
date. The Day tab and both shortcuts positioned today's timeline. A minute
change updated the clock while keeping the manual scroll position. The
walkthrough checked repeated Back and Forward from Month and from a
filtered Week, and Back to the expanded Overview visit. The date walkthrough
retraced Year → Month → Day and Week → Day in both directions after
double-click and Return. It also checked Return on a Month date with a visit,
the current-time position on returning to today's Day, and a Month
appointment round trip. The Mac build and Help link validation passed.
[Calendar contract](Phase-B-design.md#mac-calendar-sessions-and-purchase-follow-up)

### Mac navigation shortcuts

**⌥1–⌥3** open Calendar, Clients, and Overview. **⌘1–⌘4** select Day,
Week, Month, or Year. They change the period in place in Overview and
open the chosen Calendar view from Clients or other screens. The isolated
Mac walkthrough checked all seven shortcuts, Back and Forward, and Calendar
and Overview keeping their own selected dates. With **Search clients**
focused, **⌥1** and **⌥3** navigated, **⌥2** selected the existing search
without inserting a character, and **⌘2** opened Calendar in Week. An open
appointment sheet kept its own text input. The owner tested the shortcuts.

### Mac manual

The owner accepted the revised [Mac manual](../manual/mac/index.md). Its eleven
chapters include enlargeable pictures, and the [quick reference](../manual/mac/quick-reference.md)
lists shortcuts by screen. In bundled Help, the revised chapters opened from search,
Option–Left and Option–Right stepped through matches, and Results returned to
the last match selected.

The December 2 manual pass brought the repeat presets, calendar navigation,
client history, and Overview changes into five Help pages. The isolated Mac
build opened the revised pages and enlarged all eight new or updated
pictures. The Navigate picture keeps the menu’s light colors and has
transparent rounded corners. The walkthrough checked the new
repeat and blackout controls, calendar jumps, Month overflow, the History
jump, and the Overview totals.
The original Mac test workspace is back in place.
[Help backlog](manual-update-backlog.md)

The owner approved smaller picture previews in Mac Help. The isolated
build checked the tall Navigate menu and the wide Week calendar. Both
opened at the same popup size as before and returned to the article when
closed.

The isolated Mac walkthrough covered moving one repeating visit, booking from
a client’s History or an empty time in Day, and choosing another time after a
conflict. It also checked both ways to pay for a recorded visit, correcting a
used two-person receipt, both sides of a credit transfer, and the new owner’s
rate on a booked pair. A backup restored Sam’s moved visit, note and credit
into an empty calendar.

### Mac backup and restore

The owner approved the first R1 trial. In the isolated Mac app, **File >
Back Up SlotIt Data…** writes and verifies a portable JSON snapshot. **File >
Restore Backup…** previews it and recovers an empty local copy of SlotIt.
On a fresh installation, close the initial pricing settings without saving
to reach the empty calendar. For connected replacement, use the shared
restore review. Linked documents need their own backup.
[Local recovery contract](Phase-B-design.md#first-local-mac-recovery-trial)

The offline walkthrough used a fresh workspace on the same Mac. Export and
restore agreed on 16 fake clients, 26 bookings, CAD 2,110.20 in net payments,
15 sessions of credit and 149 pending edits. The recovered records, IDs and
pending intents matched the source, including moved visits, notes and transfers.
After relaunch, the December 4 card showed both notes. Avery’s and Parker’s
balances and both transfers matched, and a new note edit saved. Cancel kept the
destination empty. A copy of SlotIt with saved records refused restore. The original fake
workspace is back in the verification app.

### Automatic migration backups

The owner approved keeping three distinct, verified pre-migration backups
per SlotIt database. Failed upgrades reuse the matching copy. The isolated Mac
walkthrough retried a failed upgrade three times and found one recovery
file with no sidecars. The original review fixture’s three identical UUID
backups and three sidecars reduced to one byte-identical copy. After
clearing the test failure in the larger database, **Try again** opened
the calendar. All 26 bookings, 53 ledger operations and 149 pending edits
matched the source. Store checks cover WAL-only changes, damaged copies,
interrupted publication, concurrent retries and independent recovery from
each of the three retained states.
[Migration backup contract](ADR-001-shared-engine-persistence-and-sync.md#backup-restore-export-and-import)

### Relinking a client file

In **Edit Profile → Files**, choose **Relink…** beside the named file,
select its replacement on this Mac, then choose **Save Profile**.
The isolated Mac walkthrough checked picker cancellation, discarding the
draft, and opening the replacement from a booked Day card after relaunch.
The older profile kept its original address, single reference ID, label,
profile revision and pending edit count. Store checks cover Undo and Redo
with and without a previous local bookmark.

### Opening data from another build

The Mac app asks for an update when it finds an unfamiliar migration.
The isolated app refused a copy of SlotIt data from a newer build on launch, retry and relaunch.
Its database bytes, journal mode and backup files matched the originals.
A database after a known upgrade and a current-format database both accepted profile edits. A phone
change and cleared email survived export and restore into an empty copy of SlotIt,
along with unfamiliar top-level and nested fields. The 38 recovered profile
revisions and their pending rows matched the export source.
[Local store contract](ADR-001-shared-engine-persistence-and-sync.md#local-store)

### Overview

Owner-approved and ready to try in the isolated Mac build. Open **Overview**
or press **⌥3**. **Day** lists sessions and **Week**, **Month**, and **Year**
total the charges by client and group. Click a subtotal row to see dated
sessions with their status and amounts. Click a session in any Overview
period to select its card in the Day calendar. **Back** restores the report
and puts the session back in view.
The report shows worked and upcoming hours. **Expected total** sits below
**Hours to work**, and the note under the amounts reads **Excluding sales
tax**. The isolated Mac walkthrough checked the wording and alignment at
the default and minimum window widths. Transferring unused sessions preserves
their exact pre-tax value until Overview rounds the charge for each visit.
[Overview contract](Phase-B-design.md#mac-overview)

A booked group visit uses the current owner’s rate for its group charge.
In the isolated Mac walkthrough, Day and the expanded Week subtotal each
showed one hour at CAD 120 before and after a third member joined. Both
showed CAD 150 after ownership transferred to that member. After relaunch,
clicking the expanded visit opened Day with the booking selected. Planned
Attendees showed only the two original attendees checked. The booking
and ledger operation counts matched before and after the walkthrough.

Day and Session Log flag overlapping repeats as **Needs a new time**.
The isolated Mac walkthrough checked two 60-minute repeats at CAD 80 on
February 1, 2027. Overview showed zero hours and CAD 0 when both were
proposals, and one hour and CAD 80 when the monthly visit was already
booked. The weekly repeat on February 8 showed one hour and CAD 80.
Booking, ledger and pending-edit counts matched before and after browsing.

The Mac walkthrough used fake clients to check all four periods, the picker,
**Today**, arrow and keyboard paging, and a Year forecast beyond the Session
Log’s projection range. The expanded sessions matched the group’s $560 Week
and $680 Month subtotals and the client’s $300 Year forecast. The jump
scrolled to and selected the 4:30 booked visit on November 30 and a
December 2027 standing repeat. Back restored focus and scroll position
in the expanded Year list and on the last of nine sessions in Day Overview.
Booking, ledger, and outbox counts
matched before and after browsing. Store checks covered the calendar date
when actual attendance fell on another day, subtotal reconciliation, the
live hour split, discounted group credit, skipped and blocked repeats,
transfers, missing rates and payments, separate currencies, and visits
spanning a month boundary.

### Session notes

Owner-approved and ready to try in the isolated Mac build. Use **Add
Note…** from the Day calendar card or Session Log **Actions**. A group
visit has one shared note. The Day card has separate icons for this visit
and the previous visit, and Session Log marks saved notes beside **Status**.
The previous note follows the next visit for the same solo client or group.
[Session notes contract](Phase-B-design.md#session-notes)

The Mac walkthrough used **Notes Example**. The November 27 note appeared
in Session Log and on December 4 with its source date. December 11 showed
no previous note. **Book Visit & Save Note** on December 4 left both icons
visible. Return added lines, and a longer note scrolled within the editor.
Both notes and their tooltip text survived relaunch. A physical-pointer
hover check remains open.
With two same-day bookings visible in Day, recording **No Show** on the
10 a.m. visit removed its note preview from the 11 a.m. card. The original
note still opened on the 10 a.m. card. Clearing attendance restored the
preview with the same text and source date.
Store checks cover note edits after a move, shared group notes, a no-show
and a skipped repeat, the time a preview becomes available, stale saves,
and rollback and retry of the booking and pending sync writes.

### Quit with unsaved edits

The isolated Mac app warns on Quit for an edited session note or pricing
settings. The walkthrough checked Day and Session Log, a failed note save
followed by a successful retry, and Review with Settings behind the workspace.
A pricing edit still triggered the warning after a stale save disabled
**Save Pricing**. An unadded duration and a simultaneous profile draft were
also covered. After **Leave Without Saving**, relaunch showed the previously
saved note and price. An unchanged note sheet allowed immediate Quit.
[Draft safeguards](Phase-B-design.md#mac-profile-draft-safeguards)

### Mac app icons

The owner approved a Mac Dock readability pass for the May 2025 icon.
The Mac uses purple backgrounds and a larger wordmark with white **Slot**
and red (`#FD0512`) **It**. The default icon uses `#3B2568` behind the red
for better contrast at Dock size.
The isolated build passed, and the purple tile and larger wordmark were
visible in the Dock at the owner's current size. Xcode still produces an
icon fallback for older macOS versions. The launcher updates the bundle
timestamp before opening SlotIt so the Dock refreshes after replacement.

The owner approved the same purple artwork for the customer iPhone app.
The signed Release with the production iCloud entitlement installed in
place on the iPhone 13 with all six SQLite paths preserved. The new icon
appeared in both Default and Dark on the physical Home Screen. The purple
SlotIt Test iPhone icon identifies the separate test workspace.
[Build guide](building.md#slotit-for-mac)

### Year calendar view

The owner approved drawing each month on one canvas. With Year focused,
use Left and Right to select the adjacent day or Up and Down to move a week.
Click a date to select it. Double-click or press Return to open Month.
The date picker and **Today** bring the selected month into view.

In the isolated Mac build, the median first mouse switch from Month to
Year fell from 393 ms to 265 ms across three fresh launches of each
instrumented build. The measurement ends when the selected month draws.
The walkthrough checked all four arrow keys, both directions across New
Year, single-click, double-click, Return, blank cells, and Back. The macOS
accessibility tree exposed each date with its selected and Today states.
The **Open in Month view** accessibility action opened the chosen date.
Spoken VoiceOver output remains to be checked.

Year selects the date on the first mouse click. The median from mouse-down
to highlight draw fell from 595 ms to 146 ms in three instrumented clicks.
Double-click opened Month and Back restored the date selected before the
double-click. The walkthrough also checked wheel scrolling and selecting a
date in another visible month without moving the viewport.
[Calendar contract](Phase-B-design.md#mac-calendar-sessions-and-purchase-follow-up)

### Week and Month calendar views

The owner tried and accepted Month in the isolated Mac build. Day, Week,
and Month share the selected date. Month shows every date in a Sunday-first
grid. The date picker and **Today** stay available. The arrows and
**⌥←** / **⌥→** page through the active view. Week and Month share the
query in **Filter by client**. Double-click any date to open it in Day.

The owner approved blue one-time appointments and purple repeats with a
repeat symbol in Day, Week, and Month. The isolated Mac walkthrough checked
booked, moved, and projected repeats. An overflowing Month cell showed two
rows and the full count of six. Enlarging the window showed all six, including
earlier visits today. In the compact view, today dropped a visit as it ended,
filled its place with the next visit, and kept the total at six. Tomorrow
still showed its earliest visits. The test workspace’s booking, outbox, and
ledger counts matched before and after browsing. The original verification
workspace was restored.

The Month walkthrough used fake clients. It checked 29 dates in February
2024, 28 in February 2026, and both directions across December 2026 and
January 2027. The December 3 cell showed a clock with nine appointments.
Filtering for `Week Last Sample` showed the 13:40 appointment while the
December 2 blackout stayed visible. Searching for `taylor` found **Demo
Partners** on November 30 in both Week and Month with the date and query
preserved. Double-clicking December 3 opened that date in Day. Booking,
outbox, and ledger counts matched before and after browsing.

Week scrolls its columns together and keeps dates and blackout indicators
at the top. Timed blackouts appear among visits in start-time order with
their time range and title. The minimum-width Mac walkthrough checked
a timed block on a day with visits, a block-only day, and a client filter
with no matching visits. The all-day block still appeared in the heading.
The shorter-window walkthrough reached the ninth visit, and the scrollbar
disappeared when the results fit.
[Calendar contract](Phase-B-design.md#mac-calendar-sessions-and-purchase-follow-up)

### Reversible blackout pauses

Owner-approved. **Block Time…** previews and pauses overlapping standing
visits and dated bookings, including confirmed one-offs. Paused visits
remain visible in Calendar and contribute no expected usage or attendance
reminders. Shortening or removing the block resumes eligible visits at
their original times with their time locks. A second blackout still
applies. Saved moves, skips, cancellations, attendance and charges are
preserved.

The isolated Mac walkthrough used a fake confirmed one-off. The calendar
showed **Paused by blackout** after saving. Removing the block returned the
same 9 a.m. booking and its time lock. Starting a wider block at 10 a.m.
instead of 9 a.m. also returned the locked booking. The 52 focused Swift
checks passed, including a two-week blackout, an overlapping block, a
manual skip, and unchanged booking and ledger records. The signed iPhone
13 and Simulator both resumed the same locked one-off after blackout
removal. The Simulator also verified explicit cancellation while the
blackout stayed in place. The owner’s signed live Mac and iPhone apps were
updated in place and opened. The iPhone retained its existing workspace
databases. See the [blackout contract](Phase-B-design.md#mac-blackouts) and
[Help backlog](manual-update-backlog.md).

### Changing the repeat pattern

The owner approved the repeat presets and weekly **Custom…** for Mac
appointments and blackouts. Owner trial is open in the isolated Mac build.
Choose **Custom…** to select days and the number of weeks between active
weeks. The first date must be on a selected day.

In **Edit Appointment…**, choose **This and Future Repeats**, then change
**Repeats**. The review shows the current and new patterns, the new start,
every booked move, and any time locks that saving will clear.

The Mac walkthrough saved a Monday and Wednesday series every three weeks
starting Wednesday, December 2. The blackout review showed that booking
and the next pair of repeats on December 21 and 23. Skipping December 2
removed that blackout and kept December 21. After relaunch, the series
editor showed the saved interval and days. Cancelling a reviewed time
change kept the original booking. The Mac build and full Swift suite
passed. Store tests cover a midweek edit with a locked booking, the
Sunday week boundary across daylight saving, and recovery of Custom
rules and skips from a backup.

Older development databases have a constraint that rejects Custom
appointments. Export the data before resetting and restore into the
empty copy of SlotIt with the new schema. The verification workspace was restored
with all saved records and pending edits matching the original.
[Series editing](Phase-B-design.md#mac-calendar-sessions-and-purchase-follow-up)

### Moving a visit to a day with another standing visit

In **Edit Appointment…**, a cross-date move shows any other standing
visits a participant has on the destination date. Review the times, then
choose **Move and Keep Both Visits** or **Cancel**.

The isolated Mac trial moved a Wednesday booking to Thursday at 18:00
alongside a 09:00–10:00 standing visit. Cancelling kept Wednesday’s card
and the pending edit count. Accepting kept the booking ID, showed both
Thursday cards, cleared Wednesday and added one pending booking edit.
09:59 was refused and 10:00 reached review. Store tests saved the 10:00
move for a participant shared with a group. For both a booked source and
an unbooked repeat, moving the other visit after preview invalidated the
review and wrote no move or pending edit. The original fake workspace is
back in the verification app.
[Move acceptance case A3](Phase-B-design.md#automated-domain-and-local-store-cases)

### Overnight bookings

The owner-approved availability fix is ready to try in **New Appointment…**.
The isolated Mac app refused a Monday 23:30–Tuesday 00:30 visit for a fake
client whose Tuesday window began at 10:00. Shortening the same draft to
end at midnight saved it. A second client with windows of 23:30–midnight
and midnight–00:30 could book the full hour. The walkthrough produced two
bookings and two pending booking edits. A store test also refused a group
visit when only the second member had the Tuesday restriction, leaving zero
booking operations and pending booking edits. The original fake workspace
is back in the verification app.
[Scheduling contract](Phase-B-design.md#2-scheduling-and-commitment)

### Appointment start time entry

The owner approved using the selected date’s Practice Hours for single-digit
hours in the Mac **Start time** field, with or without minutes. Tab and
Return use the earliest matching start or ask for AM or PM when neither
fits. The isolated Mac walkthrough checked `6`, `7`, and `7:30` with hours
from 07:00 to 20:00, plus explicit suffixes and `19`. Changing the date after
Tab updated `07:30` to `19:30` on a day with split hours. Return showed the
AM or PM prompt for a gap and a day without hours. An explicit `7:30a`
saved on the day without hours. The focused parser checks passed.
[Scheduling contract](Phase-B-design.md#first-pass-scheduling-and-manual-changes) · [Help backlog](manual-update-backlog.md)

### Client search text suggestions

The owner accepted turning off macOS word completion and inline prediction
in **Search clients**. The isolated Mac walkthrough verified partial-name
filtering, arrow-key and Return selection, query replacement with **⌘F**,
and focus when opening Clients or returning from **Purchases**. F5 left the
query alone on empty and populated searches. On December 6 a 60 fps
capture caught the blank panel for one frame after the owner clicked
**Search clients**. The window trace showed a separate SlotIt-owned popup
below the field. On a fresh launch, the debugger traced AppKit's one-time
code AutoFill panel through SafariPlatformSupport. The client card was
already drawn when the popup flashed. The owner suspects the first manual
focus matters when Search did not get focus on opening. The automatic
focus check and one controlled click comparison with focus on a client row
and then already in Search did not reproduce the popup. The exact focus
sequence remains open. The diagnosis changed no app behavior.

### Client Available Sessions

The owner accepted the Available Sessions layout. Each package balance shows
its count, duration, and headcount on one line. Counts align on the right in
a column with room for at least three digits. The isolated Mac walkthrough
checked the singular and plural forms and verified that the × signs line up
for counts of 10 and 1 on Avery Demo’s card.

### Transfer Sessions dialog

The owner accepted reserving one line for the recipient preview. The
isolated Mac walkthrough verified a steady dialog height with a blank,
valid, or out-of-range quantity and after clearing the field.

### Client Purchases table

The owner accepted the **Purchases** table. It uses one line per entry with
alternating row backgrounds and no row separators.
The walkthrough checked both transfer directions and the amount em dash on
Avery Demo’s and Parker Demo’s cards. Double-clicking a purchase amount or
clicking a purchase chevron opened the matching saved breakdown.
The owner approved adding **Sessions** to **Purchase Details**. The isolated
Mac walkthrough checked that a saved two-session purchase shows **2** between
**Price per Session** and **Subtotal**, matching the table.
[Purchases and transfers](Phase-B-design.md#person-owned-session-purchases)

### Purchase corrections

The owner-approved guest coverage fix is ready to try in **Edit Purchase…**.
On a receipt saved by the earlier build, the isolated Mac app refused a
change from two people to one after a client and guest used a session.
The ledger and pending-edit counts stayed at four. Changing the price per
session from CAD 100 to CAD 90 saved. After relaunch, the receipt showed
CAD 180 for two sessions and the client had one two-person session left.
Session Log showed one two-person debit. The Review Payment store read
reported two places required and covered. The original fake workspace is
back in the verification app.

Reopening a downgrade written by the earlier build retained the two-person
terms, marked the receipt for review and kept the single debit. Store
checks cover the one-person boundary, payment applied after attendance
and replay in either order. Ambiguous guest history requires review.

The owner tried and accepted Undo and editing saved purchase terms on Mac.
**Edit Purchase…** opens from **Purchase Details**.
Corrections update the receipt, credit, and payment totals together and
preserve recorded session uses and transfers. A withdrawn purchase stays
out of **Purchases** after relaunch. The isolated Mac walkthrough verified
⌘Z and ⇧⌘Z immediately after purchase with a client search in place, receipt
and balance changes in Purchases, and a correction from 19% to 10% that
persisted after relaunch. Store checks covered used and transferred credit,
outbox rollback, and replay of a correction alongside a transfer.

The owner tried and accepted deleting a purchase with Backspace in
**Purchases** or **Delete Purchase…** in **Purchase Details**, and restoring
it with Undo. The isolated Mac walkthrough also verified Cancel, Redo, the
two-session balance change, and safeguards for used purchases and transfer
rows.
[Purchase corrections](Phase-B-design.md#person-owned-session-purchases)

### Day view

The owner accepted the Day view header. The previous and next day arrows
flank the compact macOS date picker on the left, followed by the weekday
and date heading and **Today**. The isolated Mac walkthrough verified that
selecting a date updates Day view immediately and clicking outside closes
the picker and keeps the selected date.

The owner approved **⌥←** for **Previous Day** and **⌥→** for **Next Day**.
Both are in **Navigate** and ready to try in the isolated Mac build. The
walkthrough crossed the November–December boundary in both directions and
checked that word movement still works in appointment and client search.

The owner approved removing **Scheduled** from Day view cards. The isolated
Mac walkthrough checked ordinary cards, **Time locked**, recorded attendance,
and a planned drop-in. A focused label check covered **Needs a new time** and
its overlap description.

### Client-owned pricing plans

The owner accepted saving each client’s **Price plan** at creation. New
clients start on the **Default price plan** chosen in Settings. Existing
clients who followed the default pricing plan receive their current plan as an
assignment. **Edit Profile** can change that assignment. **Buy Sessions**
quotes the current rates for the buyer’s plan and offers a one-off override.
Group payment quotes use the current owner’s plan.

Pricing Settings accepts the decimal digits it displays for prices, tax,
and discounts. The isolated Mac walkthrough renamed and reopened a plan
in Arabic (Egypt), Persian (Iran), and Canadian English. Each save kept
the plan ID, CAD 75.00 price, 5.25% tax, and 7.50% discount. To repeat the
Arabic and Persian checks, declare the test languages in the disposable
bundle’s `CFBundleLocalizations` so macOS displays the localized digits.

The isolated Mac walkthrough checked that an existing fallback client kept
its assigned plan after a default change, a manually reassigned client kept
its chosen plan, and a new client received the new default. Raising the
original plan by 20% changed both buyers’ quotes from $75 to $90. The
earlier receipt still showed $75. Store tests checked rollback and retry
when saving the existing assignments was interrupted.

In the isolated Mac build, Avery Demo’s card plan quoted $84 for two
people. A one-off plan recorded a $100 receipt in Avery’s **Purchases**.
The group editor offered a name and default session length. For an unpaid
drop-in, transferring **Drop-in Sample** to Parker Demo changed the quote
to Parker’s plan while keeping Quinn Demo as payer. The walkthrough
restored the demo group’s owner. Store tests checked a stale purchase
quote, a repeated save, and a stale drop-in quote after a card plan change.

### Group sessions remaining

The owner confirmed the booking form and Day view card show the group
owner’s unused sessions for the appointment length and roster size. In
the isolated Mac walkthrough, **Demo Partners** showed 7 sessions at 60
minutes and 0 at 73 minutes. Saving at 60 minutes kept the count at 7 on
the card and in the reopened form. The demo booking is visible on
November 30 at 09:00.

### Day view appointment start

When the Mac is in another time zone, the calendar header, appointment
editor, and blackout editor identify the calendar time zone. Dates and
start times continue to use the calendar clock. With a New York calendar
on a Vancouver Mac, Day showed 00:30 and 03:30 on March 14. The move
editor refused 02:30 in the spring gap and saved 01:15 on March 14.
The extra label disappeared after returning to a matching calendar time zone.

The owner confirmed the Day view change works as expected. Right-click
empty time and choose **New Appointment…** to prefill the editable start
time to the nearest 15 minutes. The isolated Mac walkthrough checked
10:00, 15:15 after scrolling, and the 09:00 default from **⌘N**. It also
checked Control-click, **Clients**, and the saved visit’s own menu.

### Mac client card and Session Log

**History** opens a searchable Session Log with a title such as
**History: Sam Reed**, a person-specific **Charged** column, and **Expected Charge**
for scheduled visits. The isolated Mac walkthrough checked the new title
from Sam’s card. **All Sessions** searches across the filters. The
group name opens the member list. Payment issues appear in the recorded
payer’s **Needs Attention**. Past visits come from saved records across all
dates. Standing repeats are projected while upcoming or in progress.

The owner confirmed that dragging and double-clicking column dividers work
and that hovering over clipped cells shows the full text. In the isolated
Mac build at
`/private/tmp/slotit-keyboard-verification/SlotIt.app`, **Needs Attention**
for fake client Taylor Example had 63 rows. Fitting **Group** and **Status**
from the top made the last row's long group name, full status, and note
icon visible after scrolling. Fitting **Group** after a `solo` search
shrank it, and dragging still worked after fitting. The status formatter
shows the specific reason directly. The reported **Needs Attention**
prefix did not reproduce.

Red dots lead from **Clients** to the affected client and their **History**
button. In **Needs Attention**, **Actions > Sleep Until…** defers the
selected issue until the chosen date in the calendar time zone. Shared
group attendance sleeps for everyone on the visit. **All Sessions** shows
the wake date and offers **Wake Now**.

For a group-billed drop-in, **Review Payment** can upgrade a smaller
session at the current rate difference, buy and apply a full session, or use
the smaller session and include a drop-in at no charge. The Session Log
shows **+N** beside the group name for the drop-ins who attended.
[Payment contract](Phase-B-design.md#review-payment)

From a recorded repeat, **Actions → Planned Attendees…** opens upcoming
recurring plans. Day and Session Log showed the same two upcoming guest
visits in the isolated Mac trial. Ending the plan from Session Log left
only the two regular members on the next visit after relaunch. The past
visit kept its guest and its one-session charge to a three-person package.
Only the plan stop and its pending edit were added.
[Planned attendees](Phase-B-design.md#planned-attendees)

Plan creation and initial stops have separate immutable operation IDs.
The development receiver can keep competing stop dates and an explicit
choice. The signed competing-dates trial remains open.

If restored data contains competing attendee plans, Day marks the
affected visit **Attendee plan needs review**. Store checks cover opposite
delivery orders, conflicting client profiles, unchanged neighboring visits,
and explicit resolution against all current revisions. Resolving these
conflicts is available from **Review Attendee Plan Conflict…** in Mac Day
and Session Log. General attendee-plan authoring still needs ordinary delivery.

**Save Repeating Appointment** saves the series and first dated booking
together. An elapsed first visit appears in **Needs Attention** for
attendance. Later dates follow the series until booked.

The isolated Mac walkthrough used fake clients to check filter-scoped and
all-session search, a repeat beyond the initial range, skip and restore,
same-day attendance, payer review, and navigation to a group member and back.
A saved same-day booking appeared in **Needs Attention**, and an elapsed
unbooked repeat stayed out of the log. In the attention walkthrough, all three
dots appeared, Sleep cleared them, and a second visit relit them after
relaunch while the first stayed asleep. Saving attendance through the Session
Log cleared the second visit, and **Wake Now** restored the first. The dots
and full wake date were present in the accessibility tree. Charge details
were also visible in the tree. Charge and wake-date tooltips and VoiceOver
speech still need hands-on verification.
[Session Log contract](Phase-B-design.md#personal-session-log) · [Client card contract](Phase-B-design.md#group-ownership-and-client-cards)

The Mac drop-in walkthrough saved all three choices from both **Needs
Payment** and **Overage**. It checked the return of overage credit, the
spare session from a multi-session purchase, upgrade amounts in **Purchases**,
and the attended drop-in count after payment. **Quinn Demo** has an unpaid
drop-in ready to try in the isolated Mac build.

## Verification and release

- The full shared package regression passed 787 tests on December 4.
  The name-and-phone adapter batches passed 12 cases. They exercised exact
  conflict lists on both peers, both delivery orders, dependency waits,
  interrupted choice retry, equivalent and different choices, and a lost
  acknowledgement. Same-build exports preserved an automatic merge and
  a partially resolved review, including the source revisions and the
  first choice. Both restored copies accepted another edit and synced it
  to a fresh peer.
- The [December 1 code review](code-review-20261201.md) recommends continued
  fake-client trials.
  Local replay checks cover competing attendance payments, unequal
  correction branches, and refunds on different receipts drawing on the
  same session balance. Corrections to equivalent attendance records retain
  the settled charge. Adding a purchase or an independent refund leaves an
  existing dispute open. Corrections to a visit’s actual time preserve its
  original debit. A received refund or choice that awaits funding blocks
  competing refund writes for that client. Old records with incomplete funding
  evidence and unusually large sets of overlapping claims can require review.
  The replay gate (`swift test -c release --filter replayEveryOrder`) checks
  all 1,200 delivery orders of five local refund histories. It compares session
  balances, cash, applied refund IDs, pending and disputed states, and owner
  choices after each delivery. It also checks relaunch and duplicate replay.
- At eight attended visits a day for 50 weeks, measured datasets with prepaid sessions
  used 2.59 MiB for a five-day week and 3.34 MiB for a seven-day week before
  visit notes. Day notes, correction choices, Session Log, Overview, attention,
  and workspace reads run on a background reader. A 2,802-booking Mac
  walkthrough verified attendance followed immediately by switching clients.
  With a dataset of 2,803 appointments, the Mac also switched clients while the
  reader was held, and a no-show removed the previous note from the next Day
  card despite a failed balance read.
  Day and balance views identify failed refreshes and offer retry while keeping
  the last information read successfully.
- The universal Mac Release verification build and all 234 product tests
  passed on December 2, including the opt-in representative data check.
  The current Release Store rerun passed on a test workspace with 30 fake clients,
  36 standing rules, and 576 historical visits. Warm Day and Week reads
  reached 31.93 ms and 42.53 ms at the 95th percentile. The check also
  recovered the migration snapshot and retried interrupted saves.
  Recovery checks cover original IDs, unknown fields, mixed pending
  and acknowledged edits, damaged and unsupported files, interrupted restore
  and retry, and a destination that gained saved work after preview.
  Store tests covered drop-in payment from both issue states, a stale rate quote, a duplicate save, and
  rollback between purchase and application. Sleep tests checked the
  wake at midnight in the calendar time zone and a new payment issue while attendance was asleep.
- The iPhone app builds with an iOS 17 deployment target. The sample
  workspace ran in the iOS 27.2 Simulator. Signed development checks passed
  booking and profile handoff, including a real offline booking conflict.
  The remaining signed sync and release checks are described above.
- Development data is disposable. When the owner declares Release 1,
  retain a populated database and verified export from that build, using
  fake clients. Use both to verify future upgrades and restore compatibility.
  No Release 1 fixture is due yet.
- The sync prototype is archived at `archive/slotit-sync-poc`.
  The product trial has since verified one signed replacement, passive
  delivery of a note to Mac, and a cellular-only iPhone booking upload.
  Full recovery and delivery timing checks are tracked above.
  [Sync findings and archive](PoC-findings.md)
- Release 1 needs a Developer ID-signed, notarized package and a clean
  install and replacement check. Use the tested local backup and restore.
  Before enabling iCloud sync with real client data, verify signed account
  isolation, conflict handling, delivery, rotating-zone recovery, and
  first sync from a Release 1 copy of SlotIt with saved records. Production schema
  promotion needs separate owner authorization.
  [Release acceptance](Phase-B-design.md#8-milestones-and-acceptance)

### Signed name and phone walkthrough

The December 4 check used matching signed Mac and iPhone 13 builds, a fresh
private development zone and separate local fake workspaces. SlotIt’s
simulated offline launch held the iPhone edits for the sequential handoff.
The Mac rename and iPhone phone edit merged into Cameron Example at
604-555-0101. A subsequent email edit reached both client cards and its
saved revision names the two contributors to the merge.

The next handoff kept Charlie Example and the email visible on both cards
while **Review Profile Conflict** offered 604-555-0102 and 604-555-0103.
**Skip for Now** left the review open and iPhone **History** still opened.
The iPhone saved 604-555-0102. The Mac received it through **Sync Now** and
both cards returned to ordinary editing. The verified Mac backup and
iPhone store had the same profile revisions and phone choice, with empty
profile outboxes.

### Signed transfer, spend and restore

On December 4, matching Mac and iPhone 13 development builds opened one
fresh workspace with fake data in a private development zone. On Mac, Avery Example
bought two 60-minute sessions and transferred one to Robin Example through
**Transfer Sessions**. The iPhone received the credit, saved Robin’s
December 4 8 a.m. Pacific visit and recorded **Attended**. The preview
showed that attendance would use one session. The Mac received the debit.

The Mac verified its backup and restored it as a new generation. The iPhone
opened the restored generation. Both client balances matched at one for
Avery and zero for Robin. The restored Mac Session Log showed one deducted
session. A subsequent Mac note reached the same iPhone visit.

The Mac backups before and after restore and the restored iPhone ledger
have the same operation IDs and payloads. The two-session purchase funded
one transfer, and one attendance entry used that transfer as its prepaid
receipt. The restored Mac backup and iPhone store have empty pending queues.

### Signed ordinary attendance and credit review

On December 4, a fresh signed workspace with fake data had a 9 a.m. Pacific booking
for Harper Example. The iPhone saved **No-show** with zero charge. The Mac
received it and cleared attendance. The iPhone returned the same visit
to **Booked**. The verified Mac backup contained the original booking,
the exact No-show and Clear, and empty exported outboxes.

The Mac also recorded one prepaid session and booked separate 10 a.m.
and noon visits. The iPhone recorded 10 a.m. attendance while its
development connection was simulated offline, and the Mac recorded noon.
After reconnection the iPhone chose the Mac’s noon payment in **Review
Prepaid Session**. The Mac showed **Needs Payment** for 10 a.m. and
**Attended** with the prepaid session for noon. Its verified backup kept
both original charges, the exact choice and release, and empty outboxes.

In a third pair of visits, the iPhone used Harper’s session directly at
2 p.m. while offline. The Mac transferred that session to Quinn Example
and recorded Quinn’s 4 p.m. visit. After reconnection the Mac chose the
iPhone’s direct claim. The iPhone still showed both visits attended.
The Mac showed payment due for Quinn. Its verified backup kept the exact
transfer and both raw charges with one effective debit and empty outboxes.
