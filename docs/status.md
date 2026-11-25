# Project status

Updated 2026-11-24.

SlotIt is Apple-only. The existing Mac calendar supports dated and standing
weekly appointments. The iPhone sync proof of concept remains separate.

## Next slice

Follow the [backend development plan](backend-development-plan.md). The first
slice is the [four-Wednesday vacancy case](backend-development-plan.md#1-find-and-fill-a-temporary-vacancy)
and awaits **Go**. Verification runs through the Swift packages with fake
data. Six product backend tests and 26 prototype domain and store tests
passed on November 24 as the starting baseline.

Use the owner's [Mac UI design handoff](backend-development-plan.md#mac-ui-design-handoff)
once the backend scenarios and performance measurements are ready.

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
