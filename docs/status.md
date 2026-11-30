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
payer’s **Needs Attention**. **Purchases** is the account button’s new label.

The isolated Mac walkthrough used fake clients to check filter-scoped and
all-session search, a repeat beyond the initial range, skip and restore,
same-day attendance, payer review, and navigation to a group member and back.
The paid row’s charge details were visible in the accessibility tree.
Pointer hover and VoiceOver speech remain to be checked.
[Session Log contract](Phase-B-design.md#personal-session-log) · [Client card contract](Phase-B-design.md#group-ownership-and-client-cards)

## Verification and release

- The isolated Mac build, 142 product tests, and 42 prototype tests passed
  on November 29. The Session Log store check covered person-specific debits,
  payment due after an owner transfer, planned guests and drop-ins, and
  read-only projection.
- Current development data is disposable. Keep using fake clients and
  separate development environments. The allowance to reset development
  data ends when the owner declares SlotIt released.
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
