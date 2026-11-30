# Project status

Updated 2026-11-29.

## Current Mac work

The local Mac app supports client cards, dated and repeating bookings,
attendance, and prepaid balances. Work on the Mac until the owner confirms
that it meets the practice’s needs.

### Mac client card and Session Log

Built and ready for the owner to try. **History** opens one searchable
Session Log with a person-specific **Charged** column and **Expected Charge**
for scheduled visits. **All Sessions** searches across the filters. The
group name opens the member list. Payment issues appear in the recorded
payer’s **Needs Attention**. Past visits come from saved records across all
dates. Standing repeats are projected while upcoming or in progress.
**Purchases** is the account button’s new label.

Red dots lead from **Clients** to the affected client and their **History**
button. In **Needs Attention**, **Actions > Sleep Until…** defers the
selected issue until the chosen date in the practice’s time zone. Shared
group attendance sleeps for everyone on the visit. **All Sessions** shows
the wake date and offers **Wake Now**.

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
were also visible in the tree. Pointer hover and VoiceOver speech remain to
be checked.
[Session Log contract](Phase-B-design.md#personal-session-log) · [Client card contract](Phase-B-design.md#group-ownership-and-client-cards)

## Verification and release

- The isolated Mac build, 145 product tests, and 42 prototype tests passed
  on November 29. Store tests covered the shared group wake date at practice
  midnight, stale Sleep actions, interrupted saves and retry, and an awake
  payment issue after sleeping attendance.
- Development data is disposable. Reset incompatible local databases and
  use fake clients in separate development environments. Upgrade migrations
  for existing databases begin when the owner declares SlotIt released.
- iPhone design, development, and signed product sync are deferred until
  Mac acceptance. The signed prototype verified delivery in both
  directions to already-running apps after Mac foregrounding or iPhone
  Wi-Fi return. Background Mac and cellular-only iPhone delivery remain
  open. [Prototype evidence](PoC-findings.md)
- Before real-client use, complete signed account isolation, conflict,
  delivery, and rotating-zone recovery checks, including a verified export
  and restore drill. Production schema promotion needs separate owner
  authorization. Licensing and distribution are open.
  [Release acceptance](Phase-B-design.md#8-milestones-and-acceptance)
