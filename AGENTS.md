# SlotIt

SlotIt is an offline-capable scheduler for an independent professional with
standing appointments and prepaid sessions. It is Apple-only. The Mac is the
complete workspace and the iPhone is the companion. They use the owner's iCloud
account to sync and each works from a local copy.

## Start here

Read [current status](docs/status.md) first for approvals, blockers, and
pending checks. Before changing app behavior, inspect the code and read the
relevant acceptance checks and tests. Use the guide for the area you are
changing.

| Area | Guide |
| --- | --- |
| Product scope and workflow rules | [Product contracts](docs/product.md) |
| Shared storage, CloudKit, backups, and acceptance | [Sync and recovery](docs/sync.md) |
| Xcode, test workspaces, and distribution | [Build and test](docs/building.md) |
| Bundled Help, screenshots, and open Help work | [Help guide](docs/help.md) |

## Discuss, get Go, build, iterate

- Agree on a small change the owner can try. Say what it lets them do, how
  you'll check it, and which choices actually need their input. Wait for an
  explicit **Go** before implementing the agreed change. A Go covers the
  implementation and its routine corrections and checks. Discuss material
  scope changes before proceeding.
- For app changes, build through the normal app entry point. Get working
  software in front of the owner early, use it, and iterate. Routine app
  work needs a focused check of the result. Use a targeted design or review
  when a concrete risk warrants it or the owner asks for one.
- Keep existing SlotIt bundle identifiers fixed. Always use
  `dev.slotit.KeyboardVerification` for Mac verification builds. Before
  replacing or relaunching SlotIt, terminate any running instance with
  the same bundle identifier without warning or confirmation.
- Settle product decisions when they affect the slice. Run checks before
  relying on the behavior they cover. An unresolved release check can coexist
  with development on fake data.
- Use the [managed build paths](docs/building.md#build-storage) for routine
  builds and tests. Use the scratch command for one-off output so verification
  runs do not accumulate under `.build`.

## Keep project docs current

- [Status](docs/status.md) must always be current. Keep only what the next
  agent needs to understand the project and carry the work forward. Include
  the current focus, approval state, material blockers, open decisions, and
  verification that affects what can be relied on.
- Update status in the same change whenever a fact in it becomes stale or
  the next agent needs a new fact. This includes meaningful changes to app
  capabilities, approved scope, blockers, or verification. Replace obsolete
  facts and remove resolved items when they stop affecting current work.
- Keep durable decisions and acceptance criteria in their contracts. Keep
  verification details only when they guide a future check or decision.
  Use version history for implementation chronology. Remove superseded or
  duplicated material from the docs when it has no current use.
- Record Help work made necessary by user-visible changes in the
  [Help backlog](docs/help.md#open-help-work). Track only
  chapters, wording, and pictures. When a screen changes, review the
  pictures that show it. For a misleading picture, record the chapter,
  image filename, and what the new picture should show.

## Data and behavior to protect

- Keep recurrence, exceptions, dated bookings, confirmation, attendance, and
  ledger entries distinct. A change to a standing slot or preference must
  preserve committed bookings. Viewing a date creates no booking. Time passing
  records no attendance or charge.
- Use the shared Swift domain for business rules. Keep domain checks independent
  of SwiftUI, SQLite, and CloudKit. Commit a local edit and its pending sync
  intent atomically. Preserve conflicting edits for resolution. Prevent double
  booking after a conflict becomes visible and apply each charge at most once.
- Follow the [sync and recovery contract](docs/sync.md) for local
  GRDB storage, immutable CloudKit operations, account isolation, and rotating
  zones for restore. Verified exports are the backup path. Keep development
  records and containers separate from production. Use fake clients in tests,
  logs, and screenshots.
- Reset incompatible local development databases until the owner declares
  SlotIt released. Add upgrade migrations for existing databases after that.
- Check the affected failure paths, especially interrupted saves, retries,
  concurrent edits, account switches, and recovery when the change touches
  them. Use signed hardware evidence for sync claims. Get separate approval
  before promoting the production CloudKit schema.

## User-facing text and Help

- Use warm, plain English for UI, accessibility text, messages, and Help.
  Every line should name an action, report a meaningful outcome, or explain a
  consequence the user needs. Skip restatements of facts that still hold
  unless they affect the current choice. Use the labels people see in the
  app. Distinguish a local save, iCloud acknowledgement, and delivery to
  another device. Treat an opened mail draft as prepared. Use **Account**
  for shared settings, **Apple Account** for sign-in, and **iCloud** for sync.
- Each app bundles its own [offline Help](docs/help.md). Edit the manual and
  refresh pictures in an owner-authorized manual pass or when included in
  the agreed slice. Write the steps from the current UI and behavior code.
  Lead with the simplest route and cover useful gestures, menus, and
  keyboard actions for that platform.
- A manual pass covers writing, screenshot preparation, and Help generation.
  Open only the screens needed for screenshots in a disposable workspace
  with fake data. Run zero tests. Track product and connected workflow
  verification with the app changes they verify.

## Where information belongs

- Use relative links in repository docs.
- `SlotIt.xcodeproj` builds `Apps/SlotItMac/` and `Apps/SlotItiOS/`.
  `Packages/` holds the shared Swift domain, store, sync, and tests.
- `manual/mac/` and `manual/ios/` contain the Help sources. Each app bundles
  its own edition at build time.
