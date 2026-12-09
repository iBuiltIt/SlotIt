# Project status

Updated 2026-12-08.

## Approved work

- The Mac meets the owner's daily-use needs. Continue approved iPhone
  parity work within the [product scope](product.md). Release 1 still
  requires owner declaration. Development data is disposable.
- TestFlight is the owner's update path on both platforms. **Owner
  Verification** has 0.1 (4) for Mac and iPhone. The last confirmed installs
  are 0.1 (3). Production iCloud is approved for a private trial with fake
  records. External testing, public release, and further production schema
  promotion each need separate approval.
  [TestFlight procedure](building.md#testflight-updates)
- Use [SlotIt Test](building.md#try-the-shared-test-workspace) for signed
  checks with fake records. The existing signing team, Apple Account,
  and connected iPhone 13 are approved for routine verification. Ask
  before using a different account or device. `./iphone-test.sh` installs
  and opens SlotIt Test on the locally configured iPhone 13. Signed
  launches were checked with the usual and a disposable workspace.

## Verification that affects current work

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
  Update both connected apps and verify delivery on matching signed devices
  before relying on them.
- **Review Payment** is available once attendance is saved and payment is due.
  The local Mac walkthrough, iPhone simulator, and shared tests cover
  settling a group visit before its scheduled end. Verify this workflow on
  matching TestFlight installs of 0.1 (4).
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

## Open decisions

- Connected restore currently requires the same SlotIt data ID. Decide
  whether to allow an explicit replacement from a verified backup with a
  different ID. Decide which earlier backup versions to support and the
  export format for work preserved after replacement.
- Agree on acceptable sync delay and the supported iPhone hardware range
  when reviewing release results.
