# Project status

Updated 2026-11-24.

SlotIt is Apple-only. The existing Mac calendar supports dated and standing
weekly appointments. The iPhone sync proof of concept remains separate.

## Next slice

The [backend progress checklist](backend-development-plan.md#progress-checklist)
marks client records and practice hours complete. Booking lifecycle and
schedule conflicts are the next batch.

Use the owner's [Mac UI design handoff](backend-development-plan.md#mac-ui-design-handoff)
once the backend scenarios and performance measurements are ready.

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

- The Mac commits one standing visit at a time. Settle exceptions,
  confirmation, and any broader scheduling actions with their slices. Settle what a prepaid unit means, when a missed
  visit charges, and how corrections work before implementing those ledger
  behaviors. Confirm the detailed iPhone workflow and daily-use scope with
  the owner when those slices are discussed. [Open choices and suggested defaults](Phase-B-design.md#7-owner-decisions)
- Put a dated edit through signed Mac and iPhone builds in the dedicated
  development environment. Check account isolation, retries, conflicts, and
  rotating-zone restore before calling that sync milestone ready. Measure
  background and cellular delivery against the owner's eventual freshness
  requirement. [Product acceptance](Phase-B-design.md#8-milestones-and-acceptance)
- Complete the applicable signed checks and recovery drill before real-client
  use. Production schema promotion requires separate owner authorization.
  Licensing and distribution are still open. [Release and real-data checks](Phase-B-design.md#8-milestones-and-acceptance)
