# SlotIt

SlotIt is an offline-capable scheduler for an independent professional with
standing appointments and prepaid sessions. It is Apple-only. The Mac is the
complete workspace and the iPhone is the companion. They use the owner's iCloud
account to sync and each works from a local copy.

## Start here

1. Read [current status](docs/status.md) and the [docs index](docs/README.md).
2. Read the relevant parts of the [product brief](SlotIt.md), decisions and
   acceptance cases. Inspect the code and tests for the area you will touch.
3. Check the owner-approved scope before changing product behavior.

## Discuss, get Go, build, iterate

- Agree on a small change the owner can try. Say what it lets them do, how
  you'll check it, and which choices actually need their input. Wait for an
  explicit **Go** before implementing the agreed change. A Go covers the
  implementation and its routine corrections and checks. Discuss material
  scope changes before proceeding.
- Build through the normal app entry point. Get working software in front of
  the owner early, use it, and iterate. Routine work needs a focused check of
  the result. Use a targeted design or review when a concrete risk warrants
  it or the owner asks for one.
- Keep existing SlotIt bundle identifiers fixed. Always use
  `dev.slotit.KeyboardVerification` for Mac verification builds. Before
  replacing or relaunching SlotIt, terminate any running instance with
  the same bundle identifier without warning or confirmation.
- Settle product decisions when they affect the slice. Keep open questions and
  unfinished checks in [status](docs/status.md) and the relevant contract.
  Run checks before relying on the behavior they cover. An unresolved release
  check can coexist with development on fake data.
- Update status and the relevant contract in the same change when a milestone,
  decision, or verification result changes. Say what ran and what remains
  unverified. Record user-visible changes in the
  [manual update backlog](docs/manual-update-backlog.md).

## Data and behavior to protect

- Keep recurrence, exceptions, dated bookings, confirmation, attendance, and
  ledger entries distinct. A change to a standing slot or preference must
  preserve committed bookings. Viewing a date creates no booking. Time passing
  records no attendance or charge.
- Use the shared Swift domain for business rules. Keep domain checks independent
  of SwiftUI, SQLite, and CloudKit. Commit a local edit and its pending sync
  intent atomically. Preserve conflicting edits for resolution. Prevent double
  booking after a conflict becomes visible and apply each charge at most once.
- Follow [ADR-001](docs/ADR-001-shared-engine-persistence-and-sync.md) for local
  GRDB storage, immutable CloudKit operations, account isolation, and rotating
  zones for restore. Verified exports are the backup path. Keep development
  records and containers separate from production. Use fake clients in tests,
  logs, and screenshots.
- Check the affected failure paths, especially interrupted saves, retries,
  concurrent edits, account switches, and recovery when the change touches
  them. Use signed hardware evidence for sync claims. Get separate approval
  before promoting the production CloudKit schema.

## User-facing text and Help

- Use warm, plain English for UI, accessibility text, messages, and Help.
  Every line should name an action, report a meaningful outcome, or explain a
  consequence the user needs. Skip restatements of facts that still hold
  unless they affect the current choice. See [user-facing language](docs/user-facing-language.md).
- The production apps bundle [offline Help](docs/help.md) from one manual
  source. Log changes as app work proceeds. Edit the manual and refresh
  pictures in an owner-authorized manual pass, or when explicitly included in
  the agreed slice. Verify the result in the bundled Help before closing its
  backlog entry.

## Where information belongs

- `SlotIt.md` holds the product brief. `docs/` holds status, decisions,
  build guidance, and acceptance evidence. Use relative links and keep
  historical notes labelled.
- `SlotIt.xcodeproj` builds the product Mac app in `Apps/SlotItMac/`.
  `Packages/` holds its shared Swift domain, store, and tests. The
  `SlotItPoC` projects and targets hold the sync prototype.
  See the [build and test guide](docs/building.md) for entry points.
- `manual/` contains the shared Help source. The Mac app bundles it at build time.
