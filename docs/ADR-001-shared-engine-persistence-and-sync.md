# ADR-001: SlotIt shared engine, persistence, and CloudKit synchronization

The owner approved the architecture on 2026-11-08 and the production restore
protocol on 2026-11-24. Use this contract for product work. Signed development
checks are recorded in [project status](status.md). Signed product sync and
restore acceptance remains pending. [Acceptance cases](Phase-B-design.md#8-milestones-and-acceptance)

## Key decisions

1. **Sync atoms are immutable operations, not mutable rows.** `CKSyncEngine` stores the log. `ScheduleReducer` and `LedgerReducer` in the domain package derive the calendar and the balance. A later edit is a new operation. Each appointment op, client revision, and pattern revision stores the ids it had already seen. Two ops conflict only when neither is in the other's causal past and their effects disagree. A causal chain reduces to the latest effect. A larger numeric counter is not a winner, and the log has no lamport field.
2. **The local SQLite database is the system of record for reads and writes.** The UI commits locally and returns. Sync is asynchronous. The iPhone does not need the Mac to be running or even signed in at that moment.
3. **`CKSyncEngine` plus GRDB, not `NSPersistentCloudKitContainer` or SwiftData mirroring.** Automatic mirroring resolves CloudKit record conflicts inside the framework. Apple's container events report setup, import, and export, not the two competing appointment edits. SwiftData uses that same container and documents no custom merge callback. A ledger and a single-chair calendar cannot accept a silent property merge.
4. **No Rust or C core.** SlotIt is Apple-only and depends on CloudKit for sync. One Swift core serves both native apps.
5. **Committed dated appointments are independent of the recurring pattern.** A pattern revision does not rewrite existing appointment operations. The expander may only propose a date that does not already have a committed occurrence. A generated occurrence’s `AppointmentID` uses UUID version 5 over the standing series and its stable occurrence key, so two devices derive the same booking identity. Manual creates keep a random UUID.
6. **Wall-clock time is local civil time plus a time zone identifier**, not a lone UTC instant. DST must not move a 15:00 appointment to 14:00.
7. **Ledger debits are append-only and idempotent per appointment and reason.** A second debit with the same idempotency key is not applied. Conflicting reasons (attended versus no-show) apply no debit until the professional resolves them.
8. **Production restore rotates the data zone.** A fresh zone ID fences delayed writes to the previous generation. Conditional updates to `PracticeHead` govern staging, abort, cutover, and publication. Peers verify the active baseline and quarantine obsolete operations even when they missed the deletion event. See the [approved restore protocol](#approved-production-restore-2026-11-24).
9. **There is no application passphrase.** Owner decision, 2026-11-07. SQLCipher is not a dependency of the proof of concept or of the first production gate. Real client data relies on device protection (FileVault on macOS, Data Protection on iOS) and the owner's Apple ID. That does not protect an unlocked device, and it does not protect CloudKit data under standard data protection, where Apple holds the recovery keys. Sensitive CloudKit fields use `encryptedValues`. End-to-end encryption of those fields requires the user to turn on Advanced Data Protection. A passphrase that also wraps CloudKit was rejected and would need a new ADR.
10. **One SlotIt dataset per Apple Account in the first release.** This limit was approved on 2026-11-07. Production has a stable control zone and one active business-data generation. A restore can temporarily stage a second data zone for the same practice.
11. **The proof of concept is disposable and uses a different CloudKit container** from any future production container. The [PoC findings](PoC-findings.md) record which checks ran and which carry into product validation.

## Architecture

### Components and what each one does

```mermaid
flowchart LR
  subgraph apps [Native apps]
    MacUI[MacApp SwiftUI plus AppKit where required]
    PhoneUI[PhoneApp SwiftUI]
  end

  subgraph domain [SlotItDomain Swift package]
    Expander[RecurrenceExpander]
    Sched[ScheduleReducer]
    Ledger[LedgerReducer]
    Suggest[SuggestionChecker]
  end

  subgraph local [On each device]
    Store[LocalStore GRDB SQLite]
    Mat[Materialized views derived only]
  end

  subgraph sync [SyncAdapter]
    Outbox[Outbox of unsent op ids]
    Engine[CKSyncEngine]
  end

  Cloud[(CloudKit private database zone)]
  Backup[BackupCoordinator export import rotating-zone restore]

  MacUI --> Expander
  MacUI --> Sched
  MacUI --> Ledger
  PhoneUI --> Sched
  PhoneUI --> Ledger
  Expander --> Sched
  MacUI --> Store
  PhoneUI --> Store
  Store --> Sched
  Store --> Ledger
  Sched --> Mat
  Ledger --> Mat
  Store --> Outbox
  Outbox --> Engine
  Engine --> Cloud
  Cloud --> Engine
  Engine --> Store
  Backup --> Store
  Backup --> Engine
```

| Component | Process | Job | Must not |
| --- | --- | --- | --- |
| `SlotItDomain` | In-process library | Pure functions: expand a pattern, reduce operations, derive a balance, check a suggestion. Unit tests call these with values. | Import SwiftUI, AppKit, Core Data, SwiftData, CloudKit, GRDB, or read a clock except when the caller passes `now`. |
| `LocalStore` | In-process, GRDB | Transactions, migrations, the operation log, the outbox, engine state, and rebuild of materialized tables. | Decide that one of two conflicting moves "wins." |
| `SyncAdapter` | In-process, CloudKit | Map log rows to `CKRecord`s, persist `CKSyncEngine.State.Serialization`, handle account and zone events, surface quota and auth errors. | Merge schedule fields. Implement business rules. |
| `MacApp` / `PhoneApp` | App targets | UI, file panels, sync-state display, calling the domain and the store. | Reimplement recurrence or debit rules in a view. |
| `BackupCoordinator` | Called from the Mac app | Write and read a versioned snapshot. Run the approved production restore protocol. | Copy the live SQLite file into iCloud Drive. Treat CloudKit as the backup. |

There is no SlotIt server. Both apps talk to CloudKit independently.

```mermaid
sequenceDiagram
  participant UI as PhoneApp
  participant Store as LocalStore
  participant Domain as ScheduleReducer
  participant Sync as SyncAdapter
  participant CK as CloudKit private zone
  participant Mac as MacApp

  UI->>Store: commit MoveOp in a SQLite transaction
  Store->>Domain: reduce local log
  Domain-->>UI: appointment shown at new time, sync state pending
  Store->>Sync: outbox contains op id
  Sync->>CK: CKSyncEngine sendChanges
  Note over CK: Mac may be powered off
  CK-->>Mac: silent push later
  Mac->>Sync: fetchedRecordZoneChanges
  Sync->>Store: insert the same op id if absent
  Store->>Domain: reduce
  Domain-->>Mac: same appointment id, new time, pattern unchanged
```

### Domain boundary needed for sync

Keep the following domain facts distinct in storage and sync. See [product design](Phase-B-design.md) for workflow rules.

| Object | Identity | Mutability | What syncs | Conflict behavior |
| --- | --- | --- | --- | --- |
| `Client` | `ClientID` (UUID) | `ClientRevision` records. Each stores `predecessorRevisionIds`, the revision ids for that client already in the author's log. | Revisions | The verified name-and-phone slice merges independent edits and reviews disputed fields. Other profile fields still need the [complete sync policy](Phase-B-design.md#complete-slotit-sync-coverage). Deactivation preserves history. |
| `RecurringPattern` | `PatternID` stable across edits | `PatternRevision` records with the same `predecessorRevisionIds` field. | Revisions | Same causal rule. The expander reads the single maximal revision. Two concurrent maximal revisions suspend expansion for that pattern until a revision names both. A revision does not rewrite dated appointments. |
| `Exception` | `ExceptionID` | An immutable revision or withdrawal | Exception ops | An absence suppresses proposals and flags committed visits for review. It preserves booked history. |
| `DatedAppointment` | `AppointmentID` stable when moved | Not a synced row. Derived. | Nothing directly | Identity survives move, cancel, and conflict. Generated ids are deterministic. Manual ids are random. |
| `AppointmentOp` | `OpID` UUID, also the CloudKit record name | Immutable. Stores `predecessorOpIds`. | The log | Concurrent ops whose effects disagree conflict. A chain that names the previous op does not. Neither op is dropped. |
| Confirmation | Part of an op payload, or its own op kind | Immutable op | With the log | Confirm does not imply attendance. |
| Attendance | An op, not "the time has passed" | Immutable op | With the log | Does not by itself debit if a conflicting attendance op exists. |
| `LedgerEntry` | `LedgerOpID` | Immutable. Corrections are new entries pointing at the old id. | The log | Idempotency key suppresses a duplicate debit. |

Op record names are the op UUID strings. Client names are never record names. The op UUID is random. The appointment UUID is not always random.

A manual one-off appointment gets a random UUID version 4 as its `AppointmentID`. Its create op uses idempotency key `manual:<AppointmentID>`. Two manual creates are two appointments, even when the clock time matches. Overlap handling then applies. They are not collapsed.

A generated booking uses the shared domain’s `StandingVisit.id`. It
derives a UUID version 5 in namespace
`6F1C2A40-9C3E-5B17-8D44-0E5A7C91B2D6` from the UTF-8 name
`pattern:<seriesID>:<occurrence key>`. Weekly-rooted series key by the
original cycle’s civil date to preserve weekly IDs. Other cadences key by
cycle index. A move or revised rule keeps the same occurrence identity.
Validate the derived identity on receipt and quarantine a mismatch.

`RecurrenceExpander` is a pure function of the single maximal pattern revision, exceptions, working hours, and the set of dates that already have a committed occurrence. If that pattern has two concurrent maximal revisions, the expander returns no proposals for it. Both devices may run it. Two generated creates with the same key, the same derived `AppointmentID`, and the same civil time, duration, client, and pattern are one logical create even when `opId` differs. Both ops stay in the log. The projection has one appointment. If the key and the derived id match but the civil time, duration, client, or pattern differ, the result is one `conflictHold` for that `AppointmentID`, not a merged time and not a second row. A generated create with an invalid `AppointmentID` is refused locally and quarantined if received from a peer. It is not projected as a second booking.

Commit an occurrence through an explicit user action. Unaccepted proposals are computed locally. A pattern edit preserves committed appointments.

### Time

Store, on every schedule op that names a time:

- `civilDate` as `YYYY-MM-DD`
- `minutesFromMidnight` as an integer in the calendar time zone
- `timeZoneIdentifier` as an IANA id such as `Europe/Amsterdam`

Also store `createdAt` as an absolute instant for display and audit only. Do not sort conflicting edits by `createdAt`. Device clocks skew, and a later clock must not silently beat an earlier one.

The reducer derives an absolute interval only when it needs to test overlap, using the civil fields and the identifier. A DST spring-forward gap is a validation error on write: the wall time does not exist, and `commit` refuses it. There is no disambiguation field on the op. A fall-back repeated hour always uses the zone's first occurrence, which is the earlier absolute instant. For `America/New_York` on 2026-11-01, 01:30 is the first occurrence, Eastern Daylight Time, offset −04:00, not the repeated Eastern Standard Time at −05:00. A recurring rule stores weekday, wall time, duration, and the same identifier. It does not store a UTC offset.

### Client profile merge

Each editable profile field tracks changes independently in the immutable
revision history. A name composed by the editor follows its first and last
names. Contact fields, the two address lines, city and postal code can
merge independently. Equal concurrent changes settle to one value, and a
clear is a saved change. A later ordinary edit from a merged profile
observes every current revision, including revisions whose effects agree.

Different concurrent values for the same field require a choice on either
device. The choice records the field, the selected revision and the reviewed
alternatives. It settles only that field. The store checks the review again
before committing the choice and its sync intent. New competing work can
reopen the field. Equal concurrent choices settle to one value.
Different choices require review again.

References use stable IDs. A label edit can merge with a URL edit. Removing
a reference while another device changes it requires a choice. File grants
stay on their device. Start and inactive dates merge when they form a
valid range. A combination that violates that range requires a choice
between the reviewed date pairs. Competing revisions to one archive
history also require a choice. Keep the group-owner and pricing checks.
The profile display and history remain available during review. Ordinary
profile writes, scheduling and payment retain their existing conflict checks.
A saved assignment can refer to a retired plan proved by the pricing
history. The profile shows the plan as unavailable until the owner assigns
another. A plan ID the receiver has never seen waits for its pricing receipt.

A verified backup from the same build keeps the source revisions and the
field choices. Restoring rebuilds the same merged profile or open review.
Old profile histories, earlier backup versions and mixed-version sync
belong to the release compatibility checks.

### Session pricing merge

Pricing saves, Undo and Redo record the observed revisions and enroll the
new billing revision in the accepted generation as part of the local save.
Undo and Redo use the original saved edit and its observed pricing history.
A reversal applies the original fields to current pricing when the effects
remain compatible. Independent peer changes survive and an overlapping
edit keeps the checked history from overwriting the newer effect.
Independent values merge. A rate belongs to its plan ID, session length,
headcount and currency. A change that would combine a rate with the wrong
currency or invalid session dimensions requires review of those terms as one
choice. A choice between two currencies includes the differences in priced
plan membership, the saved amounts and any default assignment that depends on
the selected plans. Names of shared plans, unrelated unpriced plan changes and
independent tax edits retain their own history. A plain deletion can be
reviewed at the plan while an independent currency change survives either
decision. When one device removes a session length or lowers the maximum
headcount while the other adds or edits a rate in that dimension, the choice
covers the dimension and its affected rates. Rates that require several
disputed dimensions keep those dimensions together. Dimensions with
separate affected rates keep separate choices. The choice covers rates
observed during review, and a rate added on another branch participates in
the next merge. Independent prices, plan names and tax changes keep their
own history. Removing a plan while another device edits it requires a
choice about that plan. If the other device makes the removed plan the
default, the same choice covers its membership and the default. Independent
changes to other plans still merge. Two one-band threshold moves from the
same earlier table merge when both preserve band
order and use distinct thresholds. Crossed moves and moves to the same
threshold require a choice about the affected bands. Moving a threshold
while another device changes its saved rate keeps the old and new band in
the same choice. New thresholds in different original bands merge when no
rate edit overlaps a split it did not observe. Two different splits of the
same band require one choice about that range. When both devices add the
same threshold, differing rates for the new band have their own choice.
An overlapping rate edit stays with the split it affects. Removing a band
changes the range of the rate that replaces it. Nonadjacent removals merge
when their ranges and concurrent rate edits are independent. Adjacent
removals, or a removal and an unobserved edit to either affected rate,
require one choice about that range. A save can split and remove several
bands. When both devices start with the same table, independent original
ranges merge and identical new boundaries coalesce. Review retains the
exact effects in overlapping ranges and preserves unaffected bands and
other pricing terms. Distinct contested ranges keep separate decisions.
Saving a choice in one range preserves the original alternatives in the
others, including when another device chooses a different range offline.

A pricing choice carries the reviewed heads, the chosen field or effect,
and the source revision. Replay verifies the resulting settings against that
history. The next choice can remain open after an earlier one is saved.
Same-build backup and restore carry the original revisions, open disputes
and exact choice proof, including a locally committed choice waiting for
acknowledgement.

### Group name and session length

Group revisions retain the observed predecessors. Independent changes to
the name and default session length merge. A choice about one field keeps
the other field and its outstanding choices. Clearing a name selects the
members’ names for future display. A dated booking keeps the roster and
name it recorded. A same-build backup keeps the original group branches,
their membership history and any pending metadata choice.
Concurrent revisions with the same ordered membership keep both receipts
and converge to one roster. A backup accepts membership provenance from
either equivalent branch when that membership continues to a current head.
Two sibling additions from the same group revision can merge when they
preserve the base roster, owner and defaults, add distinct clients in
authored order, and fit the capacity of the same recorded pricing revision.
The combined group revision names both authored parents. It keeps their
individual orders and appends the two lists in parent ID order, so either
peer derives the same bookable roster and backup history.
A recorded group payer remains authoritative for payment corrections. A
new group charge for an active group can use its current owner as the
default payer only when that client is active on the visit date.

A disband revision carries the empty roster, each repeat cutoff and each
visit cancellation, including the booking heads and reviewed confirmations.
Receive waits for their dependencies and applies all effects in one
transaction. The revision also names the group’s earlier credit assignments
and the exact assignment decisions it depends on. A conflicting assignment
keeps the group open while the decision is outstanding. Equivalent decisions
cover the same assignment effect. Replay still waits for the exact receipt
the disband names. The disband revision owns delivery of its booking and
schedule effects. A backup verifies each linked effect and prerequisite
against its immutable record.

### Blackout occurrences and withdrawals

Removing a dated blackout and restoring a skipped occurrence use the same
command history as blackout edits. A restore names one skipped date and
keeps the series and its other skips. Independent skips and restores merge
when the resulting schedule still includes the selected occurrences. A
concurrent removal and edit, or a restore that competes with a cutoff
removing that date, retains both effects for review on either device.
Restoring a blackout over a committed visit brings the visit back to
blackout review with its booking history and billing unchanged.

### Weekly hours

Weekly hours revisions save the weekday’s full list of windows. Two
revisions based on the same observed schedule can merge changes to
different windows when positive overlap matches each edited interval
to exactly one original interval. Different edits to the same window
and neighboring edits that would overlap stay in the weekday review.
Each choice keeps the weekday’s independent changes. Complete moves,
splits and other edits that cannot be matched keep their authored
whole-day choices. Client availability and preferred times retain
their own reviews.

### Local store

One SQLite file per device:

- macOS and iOS path: the app's Application Support directory, not Documents, not an iCloud Drive ubiquity container.
- WAL mode. The `-wal` and `-shm` sidecars must stay beside the file. That is one reason the live file is not copied through Drive while the app is open.
- GRDB `DatabaseMigrator` runs registered migrations in order. Shipped migration identifiers are never edited. A new migration is appended.
- Before opening a SlotIt database for writing, check its applied migration identifiers, including committed WAL changes. An unrecognized identifier requires a newer app. Stop before changing the journal mode, managing migration backups, or running startup maintenance.
- A new client profile revision carries forward unfamiliar optional JSON fields from its source revision. Known fields can still be cleared. Retained references and archive periods keep their own fields when their position changes. Undo uses the revision being restored.
- The migration table is local. It is not a CloudKit record.

Local storage responsibilities for product sync:

- `appointment_op`, `ledger_op`, `client_revision`, `pattern_revision`, `exception_op` — the log. Primary key is the op UUID.
- `outbox` — op ids not yet acknowledged by CloudKit.
- `ck_system_field` — the blob from `CKRecord.encodeSystemFields` for each uploaded record, so a retry keeps the record change tag.
- `sync_engine_state` — the serialized `CKSyncEngine` state.
- `materialized_appointment`, `materialized_balance`, `conflict` — rebuilt inside the same transaction that inserts an op, by calling the domain reducers. These tables are never uploaded.

GRDB is MIT licensed (copyright notice on the current `LICENSE` in `groue/GRDB.swift`, covering 2015–2025). SQLite is public domain. GRDB 7 requires Swift 6 and, per its migration guide, iOS 13+ and macOS 10.15+. SlotIt's floor is higher because of `CKSyncEngine` (iOS 17, macOS 14). GRDB has migrations and transactions. It does not include a CloudKit transport. That absence is intentional: discussion #1569 on the GRDB repository shows community adapters, not a supported conflict policy. SlotIt will own the adapter.

There is no maintained "GRDB CloudKit" framework in this design. Do not adopt a row-mirroring library whose default is per-field last write. Point-Free's SQLiteData work, as described in the January 2026 three-way-merge pull request, is field-level merge with custom per-field policy still ahead of it. That default is the failure mode this ADR is avoiding. It is not a fifth option to build on.

### Sync adapter

Mac and iPhone use the same operation lifecycle and verified data
installation and replacement entry points. Account and generation authenticate
receipts and route retries. The CloudKit environment selects the signed
transport scope. Operation types share the same store paths across scopes.

`CKSyncEngine` (CloudKit, available iOS 17+ and macOS 14+, current class reference reviewed 2026-11-07) pushes and pulls a database the app chooses. The app still does the following:

- Create the engine at launch even if the account is missing. The engine stays idle until an account is available. It does not sync the public database.
- Persist `CKSyncEngine.State.Serialization` when the engine emits `stateUpdate`, and pass the latest blob back into the configuration on the next launch. If the blob is lost, the adapter refetches the zone. Record names are stable, so a refetch inserts ops the store already has and does not double-apply them.
- After a local commit, record the op in the outbox. In production, bind its pending save to the verified account, generation and full zone-qualified record ID. Retry against that same binding.
- Implement `nextRecordZoneChangeBatch` by building records from the store. Use the batch helper. Apple's `CKSyncEngine` reference caps a batch at 250 records and tells the engine to keep the rest pending. `CKError.Code.limitExceeded` documents a separate, changeable guideline of about 400 items and 2 MB per request, assets aside. SlotIt ops are small (well under the 1 MB CloudKit record limit documented in "Reading CloudKit Records for Core Data"). The prototype does not need assets.
- On `fetchedRecordZoneChanges`, validate the account and data-zone binding before applying records to the active projection. Insert accepted records in a local transaction and reduce. Ignore a record whose op id is already stored with the same payload.
- On `sentRecordZoneChanges`, clear only the outbox entries acknowledged for their original account, generation and record ID.
- Call `fetchChanges` and `sendChanges` when the user asks to sync now. Otherwise accept the engine's indeterminate schedule (network, battery, account). The UI must not promise that the Mac already has the edit.
- Leave these errors to the engine: `notAuthenticated`, `accountTemporarilyUnavailable`, `networkFailure`, `networkUnavailable`, `requestRateLimited`, `serviceUnavailable`, `zoneBusy`. That list is the one on the current `CKSyncEngine` page. Surface them as sync state, not as failed local saves. `zoneNotFound` is not in that list. The adapter handles it. The rule is under Zone deletion and `zoneNotFound`, below.
- Handle `serverRecordChanged` in application code. For this design it is not the schedule merge. An op is immutable, so two different edits are two record names and both arrive through the fetch path. `serverRecordChanged` on one record means a retry raced or a bug wrote two payloads under one op id. The adapter keeps both payloads in a quarantine table and does not pick a field from each. The reducer treats that quarantine as a conflict if the payloads differ, and as a successful duplicate if they match. Apple's `serverRecordChanged` documentation gives `CKRecordChangedErrorClientRecordKey`, `CKRecordChangedErrorServerRecordKey`, and `CKRecordChangedErrorAncestorRecordKey`. Any retry must save the server copy's change tag. The domain merge still happens in the reducer, not by copying properties across those three records.

Production uses a stable private control zone and fresh data-zone IDs. An ordinary sync error cannot allocate or recreate a data zone. Only the authorized setup or recovery protocol may allocate one.

Account changes (`CKSyncEngine.Event.accountChange`): the engine reports the change; the app must react. Apple's sample project (`apple/sample-cloudkit-sync-engine`) deletes local data on sign-out so the next person on the device does not see it, and refetches on sign-in. Owner decision, 2026-11-07: sign-out with an unsent edit keeps the local op until the owner taps Discard or Export. Do not follow the sample when that would delete the only copy of an unsent debit. If the outbox is empty, deleting local data on sign-out still hides the local data from the next person on the device. On `switchAccounts`, never upload the previous account's SQLite file to the new Apple ID. Quarantine the file (rename it aside) and start an empty store for the new account.

Zone deletion reasons (`CKSyncEngineZoneDeletionReason`):

| Reason | Meaning | Adapter behavior |
| --- | --- | --- |
| `deleted` | A zone was deleted, including planned retirement. | In production, pause sends for that binding and read `PracticeHead`. Preserve the projection until verified abort or adoption. On adoption quarantine obsolete operations and remove their pending saves through `CKSyncEngine.State.remove(pendingRecordZoneChanges:)`. The deletion event alone grants no authority to replace or re-upload the data. |
| `purged` | The user erased the app's iCloud data in Settings. `CKError.Code.userDeletedZone`, which Apple's encrypting-user-data page separates from a keychain reset, takes this same path. | Stop. Tell the user. Do not silently re-upload. Offer to upload the local store only after an explicit confirmation, because a purge is often done to free iCloud space. |
| `encryptedDataReset` | The user reset encrypted iCloud data during account recovery. The fetch path reports this reason. The send path reports the same event as `zoneNotFound` plus `CKErrorUserDidResetEncryptedDataKey`. | Keep the local store. It may be the only copy. Re-upload only after confirmation. Do not treat this as a user request to erase the data. |

### `zoneNotFound`

In production, pause sends for the affected binding and verify the account and `PracticeHead`. Follow a confirmed restore through abort or adoption. For a purge, unexplained missing zone or encryption-key reset, retain the local copy and require owner authorization before uploading to a fresh generation. Routine retries never recreate a missing data zone.

An empty or partial fetch never replaces the previous local data. Verify the
target generation’s manifest and complete baseline before adoption. Keep
the previous projection available and marked stale when restore evidence
has paused editing.

`CKError.Code.quotaExceeded` in the private database means the user's iCloud storage is full (Apple's `quotaExceeded` discussion). Local commits still succeed. The sync state becomes `pausedQuota`. The adapter does not spin. Export to a file still works.

`CKAccountStatus` (via `CKContainer.accountStatus`) is shown in the UI: `available`, `noAccount`, `restricted`, `couldNotDetermine`, `temporarilyUnavailable`.

Deployment floor for this stack: macOS 14 and iOS 17, set by the owner on 2026-11-07. That is also the `CKSyncEngine` availability. Lowering it removes this API.

### Reducer and conflict policy

Both devices run the same reducer on the same set of ops and must get the same projection. There is no lamport, vector clock, or device-global counter in the log. `createdAt` is not an input. A larger number cannot make one edit win.

Each `AppointmentOp` stores `predecessorOpIds`: the op ids for that same `appointmentId` that were already in the author's log when the op was created. The app writes the full set it had seen. A test may write only the immediate previous id. The causal past is the transitive closure of `predecessorOpIds` through ops of the same appointment. Op B observed op A when A's id is in B's causal past. Two distinct ops are concurrent when each is absent from the other's causal past. They conflict only when they are concurrent and their effects disagree.

The effect of a `create` or a `move` is the slot: civil date, minute, time zone identifier, and duration. The effect of a `cancel` is cancelled. Effects agree only when those values are equal. A `resolve` is valid only when its `predecessorOpIds` include every maximal op it claims to settle; `commit` rejects a resolve that does not. Its effect is the effect of the op id in `resolvesOpIds`.

The maximal ops of an appointment are those that no other op of that appointment observes. If every maximal op has the same effect, the projection is that effect and there is no conflict. A chain whose each op names the previous one has one maximal op, and that effect is the appointment. If two or more maximal ops disagree, the projection is `conflictHold`. The holds are the slots named by those maximal moves or creates, and, when a maximal op is a cancel, the slot of the maximal op in that cancel's causal past (the slot the cancelling device had already seen). Wall-clock order is not that relation: a 15:00 create that a 12:00 move already observed is not the slot being cancelled. One `AppointmentID` never becomes two confirmed rows.

A normal appointment occupies one interval. A `conflictHold` occupies its hold intervals as holds, not as extra confirmed appointments. New bookings treat a hold as busy. The professional sees one conflict with both intents. The losing intent stays in the log.

Client and pattern revisions use `predecessorRevisionIds` to track which
changes an edit observed. The [complete SlotIt sync contract](Phase-B-design.md#complete-slotit-sync-coverage)
requires field-level merging for compatible edits across all record types.
Use the shared sync lifecycle for all operations and keep domain validation
in the shared reducers. The current whole-revision pattern policy and the
remaining profile fields are migration work. A disputed pattern keeps the
affected expansion paused and preserves its committed appointments.

| Case | Ops in the log | Projection | What is forbidden |
| --- | --- | --- | --- |
| Causal reschedule | Create C. Move to 12:00 whose predecessors are `{C}`. Move to 16:00 whose predecessors are `{the 12:00 move}`. | One confirmed appointment at 16:00. No conflict. The 12:00 op remains in the log and is not maximal. | Treating the second move as a conflict because it is "later." Using any numeric counter to pick 16:00. |
| Move versus move, same slot | Two concurrent moves, identical civil date, minute, duration, and zone. Each names only the create. | One appointment at that slot. No conflict. Both ops stay stored. | Two rows for one id. |
| Move versus move, different slots | Two concurrent moves, one to 12:00 and one to 16:00. Each names only the create. | `conflictHold`. Holds on both intervals. Both moves listed. Confirmed slot nil. | Picking the later `createdAt` or a larger counter. Dropping either intent. A chain is not this row. |
| Move versus cancel, concurrent | Move to 12:00 and a cancel. Neither predecessor set contains the other. The cancel's past still contains the create at 15:00. | `conflictHold`. Holds on 12:00–13:30 and on 15:00–16:30. The appointment id remains. | Removing the appointment. Leaving one normal confirmed booking. |
| Cancel after the move was seen | Cancel whose predecessors include the move. | Cancelled. No conflict. No hold. | Leaving a permanent conflict for an ordinary follow-up cancel. |
| Client deactivated or "deleted" | A settled `ClientRevision` with `active = false`. Competing changes to activation keep the profile in review, and expansion waits. | History and committed appointments remain. Expansion stops while the profile is inactive. The appointment view shows the client as inactive. A hard delete is not synced. | Cascading away ledger rows or past appointments. Silently choosing between competing changes to activation. |
| Overlapping slots | Two different `AppointmentID`s whose confirmed intervals overlap, or whose holds overlap a confirmed interval. | Both remain. Both are flagged overlap. Neither is dropped. | Auto-cancelling the "loser." Collapsing two manual creates that happen to share a clock time. |
| Pattern change versus a committed date | A new maximal `PatternRevision`. An existing create or move for that civil date. | The dated appointment stays as its own ops describe it. The new revision applies only to dates without a committed occurrence. Two concurrent pattern revisions produce no expansions. | Rewriting stored ops because the pattern row changed. |
| Ledger, same debit twice | Two `LedgerOp`s with idempotency key `appt:<id>:reason:attended` and the same units | One debit applied. Balance moves once. The second op is stored and marked suppressed. | Subtracting twice. |
| Ledger, same key, different payload | Same key, units 1 and units 2 | No debit from that key until a `resolve` op. Conflict visible. | Averaging or summing the units. |
| Ledger, attended versus no-show | Different reasons, same appointment, no resolution | No debit. Attendance conflict visible. The appointment is not given either outcome. | Debiting "because something was marked," or debiting both. |
| Correction | New ledger op with `correctsOpId` set | Original stays. Correction is applied once. A second correction of the same original with a different payload conflicts and neither extra correction applies until resolution. | Updating the original amount in place. |

Purchases are ledger ops with their own UUID idempotency key. Two genuine purchases of ten sessions are two entries. The reducer must not collapse them. Apply an idempotency key at most once regardless of the debit quantity.

Overlap uses half-open intervals `[start, start+duration)`. Touching at an endpoint is not an overlap. The first release is one professional and one appointment at a time, so any overlap of confirmed or held time is a conflict. Suggestions are not allowed to commit themselves, so they cannot create this case. A bug or a sync race can.

Deactivation is a client revision, not a CloudKit record delete. SlotIt operation records stay immutable during normal use. The restore protocol retires an entire data zone after cutover. Tombstones and withdrawals are new ops. That avoids the orphan problem Apple documents for CloudKit relationships: relationship changes are not atomic, and a parent can arrive after, or without, its children.

### Offline behavior and sync states

The phone and the Mac each commit to their own SQLite file. Core scheduling, clients, attendance, and the ledger do not wait on the network.

The user-visible state is derived by `SyncAdapter` from account status, reachability, outbox depth, the last engine error, and the conflict count. More than one can apply; the UI shows the most serious, plus the conflict count whenever it is non-zero.

| State | When | Local edits | What the UI says, in substance |
| --- | --- | --- | --- |
| `caughtUp` | Account available, outbox empty, last fetch succeeded, no conflict | Allowed | Saved. Last synced at a timestamp. This does not mean the other device has been unlocked and has fetched. |
| `pending` | Outbox non-empty, account available, no fatal error | Allowed | Saved on this device. N changes not yet acknowledged by iCloud. |
| `syncing` | `sendChanges` or `fetchChanges` in flight | Allowed | Syncing. |
| `offlinePending` | Network unavailable or engine waiting on network, outbox may be non-empty | Allowed | Offline. Changes stay on this device until iCloud is reachable. |
| `unavailable` | `noAccount`, `restricted`, `couldNotDetermine`, `temporarilyUnavailable` | Allowed | iCloud sync is not available, with the specific reason. Your SlotIt data remains available on this device. |
| `off` | iCloud disabled for the app, or the engine idle because sync is off | Allowed | Sync is off. This device will not update the other. |
| `pausedQuota` | `quotaExceeded` | Allowed | iCloud storage is full. Free space, then sync. Export still works. |
| `failed` | An error the engine will not absorb (`serverRecordChanged` quarantine, `limitExceeded` that keeps failing, `stopAndAsk`) | Allowed | Sync stopped. Local data is intact. Show the error code, not a spinner. |
| `restorePending` | Production has positive evidence of Staging, Cutover, or a newer active generation that has not yet been adopted. | Paused until a verified abort to the same generation or verified adoption of the replacement. | Restoring. The prior projection remains visible and marked stale. |
| `needsKeychainResetConfirmation` | `zoneNotFound` with `CKErrorUserDidResetEncryptedDataKey`, or zone reason `encryptedDataReset` | Allowed locally. Nothing is uploaded. | iCloud encryption keys were reset. Your SlotIt data is still on this device. Upload again only if you confirm. |
| `conflict` | Reducer reports one or more unresolved conflicts | Allowed | N conflicts need a decision. Do not hide this behind "synced." |

Ordinary offline launch, reconnect, or timeout keeps the last accepted local copy of SlotIt editable. Pending sends wait for verification of the bound account and active generation. The iPhone works with the Mac powered off, asleep, or offline and talks directly to CloudKit when connected.

Sign-out is not a sync mode that keeps uploading. See the account rules above. A signed-out phone must not show the previous owner's client list to the next person who opens the app, and it must not throw away an unsent ledger entry without an explicit discard.

### Backup, restore, export, and import

CloudKit keeps the latest log, subject to merge and to Apple's account recovery. It does not store "your data as it was last Tuesday" once Tuesday's records have been superseded by later ops. An append-only log actually retains history better than a mutable row, but a zone purge, a bad migration, or a mistaken resolve op still needs a snapshot that is outside the zone.

`BackupCoordinator` writes a snapshot the user chooses via the Mac file exporter (Documents or an external drive). The snapshot is not the live database.

Snapshot contents:

- `format` = `slotit-snapshot`
- `formatVersion` integer
- `appSchemaVersion` integer (domain schema, not the GRDB user-version alone)
- `exportedAt` instant
- `zoneName`
- `generation` integer identifying the exported source generation. Each new production restore attempt allocates a fresh target generation and data-zone ID.
- the log tables as records
- `contentHash` over the canonical encoding of the log records, not including the generation record itself

JSON is the interchange form so a future non-Apple tool can read it without SQLite. Linked desktop files are not inside the snapshot. The export report lists their paths and says they were not copied.

#### Approved production restore (2026-11-24)

Production uses one SlotIt dataset per Apple Account, one stable private control zone, and a never-reused data-zone ID for each restore attempt.

The control zone holds a single `PracticeHead` with the SlotIt data ID, phase, generation, data-zone ID, expected baseline count and digest, highest allocated generation, and latest attempt disposition. Staging and Cutover also carry the attempt ID and the complete prior Active binding when one exists. Every transition checks the expected account, phase, attempt and bindings and compares the server change tag. A failed or ambiguous conditional update requires rereading the head. An ordinary pending write or retry retains its original account, generation and full CloudKit record ID. The older ID can address only the old zone, even if a delayed request crosses publication. Business operations remain immutable. [CloudKit record IDs](https://developer.apple.com/documentation/cloudkit/ckrecord/id/init(recordname:zoneid:)) · [CloudKit conditional saves](https://developer.apple.com/documentation/cloudkit/ckmodifyrecordsoperation/recordsavepolicy/ifserverrecordunchanged)

The target baseline comprises the original operation IDs and immutable envelopes marked as baseline records for that generation. The immutable `PracticeGeneration` manifest records the distinct op ID count and SHA-256 digest of the RFC 8785 canonical JSON array of envelopes sorted by lowercase op UUID. The digest includes unknown optional payload fields and excludes transport metadata. Ordinary edits carry the generation without the baseline marker. Verify baseline-marked records against the manifest and validate later operations separately. A valid empty baseline has an explicit manifest with the zero count and matching digest. [JSON Canonicalization Scheme](https://www.rfc-editor.org/rfc/rfc8785)

Start Over uses this same protocol with an empty baseline. A bound Mac or iPhone can initiate the erase after owner confirmation and review the exact interrupted attempt. iPhone saves its local restore journal under the same file protection as its workspace. During Staging the owner can cancel after verifying the prior zone. Once Cutover is confirmed the attempt must recover forward.

1. **Stage.** On the bound Mac, verify the snapshot, preview replacement and offer a pre-restore export. Persist the exact snapshot and a journal through local adoption. Pause ordinary sends on the initiating Mac. Conditionally claim Staging with a fresh target generation and zone. Upload baseline records with their original IDs, then save and verify the manifest once the records are acknowledged. A replacement Mac on the same account can resume with the exact snapshot or a complete staged baseline. It can write a missing manifest after verifying the staged operations against the head. For first setup or import into an empty store, claim Staging from a verified Uninitialized head or a successful absent-head lookup on an unbound install. A previously bound install with a missing head retains its data and pauses sends.
2. **Abort before cutover.** If staging stalls, an owner-authorized Mac can verify the prior zone and its baseline, then conditionally restore the exact prior Active binding from Staging. For initialization without a prior zone, return to Uninitialized. If the prior zone cannot be verified, leave recovery paused. On verified abort, peers resume editing and sending pending work for the same generation. The abandoned target is ignored and cleaned up separately. Its ID is never reused.
3. **Commit irreversible cutover.** After verifying the complete target baseline and manifest, conditionally move the same Staging head to Cutover. Abort and Cutover compete on the same head change tag. Only server confirmation of Cutover for that attempt and its exact prior binding authorizes retirement. If abort wins, the staging worker has no authority to delete the reactivated zone. After Cutover wins, abort is unavailable, even before retirement starts.
4. **Recover forward and publish.** A Mac on the original account can complete an authorized Cutover from the verified staged baseline without the initiating Mac, journal or snapshot. Verify the attempt, retire only the prior zone named in the head, confirm retirement, then conditionally publish the target as Active. Initialization skips retirement. Reread the head after an ambiguous acknowledgement and reuse the existing attempt when it still matches. If the staged baseline is missing or invalid, keep local copies and require explicit recovery from a verified snapshot under a new conditional attempt with a fresh generation and zone ID. The retired or superseded prior zone cannot be reactivated. Recovery from a different backup requires a new preview and confirmation.
5. **Adopt.** On launch and reconnect, verify the account and head before sending. Positive restore evidence pauses edits and marks the previous projection stale. For replacement, verify the Active head, manifest and complete baseline, and recheck the binding before atomically adopting the new projection, quarantining prior operations absent from the verified replacement log, and removing their pending sends. Keep same-generation outbox entries after a verified abort. Adoption is independent of deletion notification delivery. Pending work is never automatically retargeted or replayed from quarantine.

Verify this protocol through A7, A9–A11, D5, and D7 in the dedicated
development environment. Complete signed account and restore checks before
advancing the signed sync milestone. [Acceptance cases](Phase-B-design.md#8-milestones-and-acceptance)

In production, an import onto an empty copy of SlotIt uses initialization in the approved restore protocol. Import onto a copy of SlotIt with saved records requires explicit Replace. The export and import formats provide point-in-time recovery without merging cloud history into a restored snapshot.

**Automatic migration backups.** Before upgrading an existing Mac database,
keep a verified, self-contained SQLite copy beside the SlotIt database in
Application Support. Use the committed database state, including its
write-ahead log. Reuse the existing copy on a retry when its integrity and
content digest match that state. A changed state gets a fresh copy.

Keep the three most recent distinct, verified pre-migration states for each
SlotIt database. Verify a staged replacement before publishing it or
pruning older copies and their SQLite sidecars. Include verified UUID-named
copies from older builds in the same limit. The owner’s JSON exports have
their own storage and retention.

### Encryption and privacy

Three mechanisms. They are not interchangeable.

| Mechanism | What it protects | What it does not protect | MVP role |
| --- | --- | --- | --- |
| Device protection. iOS Data Protection (`FileProtectionType.completeUntilFirstUserAuthentication` on the store) and FileVault on macOS when the owner has turned it on. | The file on a powered-off or pre-first-unlock device, under Apple's data-protection classes. | An unlocked device. A backup the owner opens. Any CloudKit copy. | Always on for the store file. This is the local protection for real client data. |
| Application passphrase (SQLCipher). | Nothing in this design. The owner rejected it. | An unlocked device and the CloudKit copy, which a local passphrase would not have covered either. | Not a dependency of the proof of concept or of the first production gate. A passphrase that also wraps CloudKit needs a new ADR. |
| CloudKit private-database protection, plus `CKRecord.encryptedValues` on sensitive fields, plus optional Advanced Data Protection. | In transit and on Apple's servers, the private database is encrypted. The developer portal cannot read the private database (Apple's `privateCloudDatabase` discussion). `encryptedValues` encrypts those fields on device before upload. With Advanced Data Protection, Apple's iCloud data-security overview (published 2026-01-05) says third-party CloudKit encrypted fields and assets are end-to-end encrypted. | Without Advanced Data Protection, standard data protection keeps keys so Apple can decrypt to support account recovery. Record types, record names, and modification metadata are not the field payload; Apple's same overview says some metadata stays under standard protection even when Advanced Data Protection is on. `encryptedValues` cannot be indexes, cannot be `CKRecord.Reference`, and cannot be turned on for a field that already exists in the schema. Assets are encrypted by CloudKit separately; this design does not upload client documents. | Use `encryptedValues` for name, contact, address, notes, and ledger amounts when the production schema is first created. Do not block the app if Advanced Data Protection is off. Tell the owner that end-to-end CloudKit encryption is off until they turn it on. |

Owner decision, 2026-11-07: no application passphrase. SQLCipher is not a dependency of the proof of concept or of the first production gate. Real client data relies on device protection (FileVault on macOS, Data Protection on iOS) and the owner's Apple ID. Say plainly what that does not protect: an unlocked device, and CloudKit data under standard data protection, where Apple holds the recovery keys. Advanced Data Protection remains the user's optional switch for end-to-end encryption of CloudKit fields marked with `encryptedValues`. The passphrase-covers-iCloud option was rejected. If a later request asks for an application passphrase that also wraps CloudKit, that needs a new ADR. Even with Advanced Data Protection, `encryptedValues` keys live in iCloud Keychain; losing that keychain can make those fields undecryptable (Apple's encrypting-user-data documentation).

No analytics SDK. Logging rules are in Observability. Linked files are paths only. The app does not read or upload their bytes as part of sync.

### iOS companion boundary

The phone uses the same professional’s iCloud account. The owner approved
[Mac workflow parity for iPhone](ios-scope-and-risks.md) on 2026-12-02. The
November 7 editing limits below describe the original companion proposal.

**Syncs to the phone:** client revisions (identity, display name, contact, active flag), pattern revisions (read), exceptions, appointment ops, and ledger ops. Derive the balance locally. Not synced as usable files: desktop file bytes, report templates, logos, or the live SQLite database.

**Original editing scope:** add a dated appointment, move it, cancel it, and mark attendance. The November 7 decision allowed an attendance save to append a ledger debit. The phone derives remaining units with the same reducer as the Mac.

**Original Mac-only workflows:** purchases, refunds, rates, report templates, practice branding, working-hours configuration, invoices, and reports. The current scope guide defines the workflows to carry to iPhone. Attendance uses the same validation and idempotency rules as on Mac.

**Desktop paths:** a reference has `kind` of `desktopFile` or `url`, a label, and a target string. On iOS, `desktopFile` is rendered as a non-button row: label plus "On your Mac" plus the last path component. It is not a `UIDocument`, bookmark, or file URL the phone tries to open. `url` values with scheme `https` can open in the system browser. Anything else is shown as text. Missing Mac files are a Mac problem; the phone does not report them as missing local documents.

### Apple-only scope

The shared Swift domain keeps the rules testable independently of the Mac
and iPhone UIs. The versioned snapshot supports recovery and data exchange.
Sync uses the owner's iCloud account through CloudKit on both devices.

## Rationale

GRDB keeps the local transaction, outbox, and replay under application
control. A shared Swift domain preserves one set of rules across the two
Apple apps. Automatic Core Data or SwiftData mirroring cannot arbitrate
SlotIt’s scheduling and ledger conflicts or coordinate a deliberate Replace.
A live SQLite file in iCloud Drive would synchronize file writes without
the operation and generation boundaries needed to protect those edits.

## Data model changes

No production schema is created by this ADR. The prototype schema is disposable and lives only in a development CloudKit environment. Apply these constraints to the product schema:

- CloudKit production schemas are additive. Apple's Core Data and SwiftData sync articles both say you cannot delete record types or change existing fields after promotion. `CKSyncEngine` uses the same CloudKit schema rules. Add fields. Do not rename. Put `schemaVersion` on each op from the first production record type.
- Do not promote the prototype schema. Use a different container identifier for production.
- Unique constraints are an application concern. CloudKit will not enforce them. The reducer and the idempotency key do.
- Do not model the appointment as a CloudKit reference graph that uses cascade delete. Parent/child arrival order is not atomic.
- `encryptedValues` must be declared on first use of a field. An existing plaintext field cannot later be switched to encrypted. The production schema should encrypt sensitive fields from the start. The prototype may use plaintext in the development container and must not be loaded with real client data.
- Local GRDB migrations are not CloudKit migrations. A device on schema N must still accept an op written by schema N+1 if the new fields are optional. Unknown fields are retained in a side column (`payloadJSON`) so a forward op is not stripped when an older device round-trips it.

## Security and privacy considerations

**Assets to protect.** Client names and contact details, appointment history, attendance, and payment-like ledger amounts. For some later professions this is sensitive. The brief says not to imply clinical certification. Do not.

**Threat model.**

| Threat | Severity | Mitigation |
| --- | --- | --- |
| Bug merges two offline edits into one wrong appointment or two debits | Critical | Operation log, reducer tests, two-device gate. No mutable synced appointment row. |
| Restore merges with leftover cloud ops, an empty fetch, or a `zoneNotFound` resend and undoes the restore | Critical | In production, verify the staged baseline and commit conditional cutover before old-zone retirement. Publish the new zone only after retirement. Peers quarantine obsolete ops and never retarget pending saves. Phase B D5 and D7 are pending. |
| Sign-out or account switch uploads data from Apple Account A into Apple Account B, or deletes unsent ledger ops | High | Quarantine on `switchAccounts`. Refuse sign-out wipe while the outbox is non-empty unless the user discards explicitly. |
| Stolen unlocked device | High | OS passcode and device protection. There is no application passphrase. An unlocked device is readable. This ADR does not add a lock-screen. |
| Apple, or a legal demand to Apple, reads CloudKit under standard data protection | Medium | Private database, `encryptedValues`, in-app explanation of Advanced Data Protection. No claim of end-to-end encryption by default. |
| Developer reads data in the CloudKit dashboard | Low for the private database | Apple documents that private-database data is not shown in the developer portal. Do not put SlotIt data in the public database. Do not log names. |
| iCloud quota full, user thinks the other device has the edit | Medium | `pausedQuota` state. Local save still confirmed as local. |
| Lost `CKSyncEngine` state blob causes a bad re-upload | Medium | Refetch and insert-if-absent by op id. Never mint a new op id for an op that already has one. |
| Prompt injection or a malicious import file | Medium | Import accepts only `slotit-snapshot` at a known `formatVersion`. Unknown fields do not become executable. No template language in the prototype. |
| Linked-document contents leak through sync | Medium | Paths and URLs only. No file bytes in `CKRecord`s. |

There is no multi-tenant attacker inside the sync protocol. Both devices belong to the owner. The integrity rules exist because of races and bugs, not because a client app is untrusted in the SaaS sense. A modified malicious build of the app could still write bad ops. The reducer on the other device must reject double application of the same idempotency key anyway.

No custom cryptography. No third-party crash reporter in the prototype. No client portal, so there is no client authentication to design.

## Observability

Single user. No pager, no remote metrics service, no analytics.

- `os.Logger` subsystem `slotit.sync`, category `engine`. Log account-status changes, zone-deletion reason, outbox depth, op ids, `CKError` codes, and durations of send and fetch. Mark names, notes, phone numbers, and ledger amounts `.private`. Default redaction stays on.
- Do not log record payloads in a release build. A debug harness flag may log payloads of fake prototype data.
- Persist a small local ring of the last sync errors in SQLite so the status screen can show "last error" after relaunch. That ring is not synced.
- User-facing signals are the sync states in the table above and a conflict count.
- Alerts: the banner is the alert. There is no operator dashboard.

The domain tests do not need logs. A failing reducer test is the alert during development.

## Rollout plan

- The archived prototype used a dedicated development container with fake
  data. See the [sync findings and archive](PoC-findings.md).
- Build usable slices on the approved stack after the owner says Go. See
  [status](status.md) for the current slice.
- Use a separate production app container with a dedicated development
  environment for signed checks. Use `encryptedValues` for sensitive fields
  from first use. Run the [product acceptance cases](Phase-B-design.md#8-milestones-and-acceptance)
  before relying on the affected behavior. Schema promotion requires the
  signed checks and separate owner approval.
- For rollback, verify an export and keep operation schemas additive.
  Preserve unknown optional fields through older builds and exports. When
  damaging operations require recovery, follow the approved Replace protocol
  with the last verified good snapshot.
- Keep local scheduling available when iCloud is disabled and explain the
  resulting sync limit at setup and when it affects the current task.

## Distribution decisions

SlotIt uses the [Unlicense](../LICENSE). The Mac app’s About window bundles
SlotIt’s terms and the third-party notices. Distribute the first Mac binary
outside the Mac App Store with Developer ID signing and notarization.
The iPhone distribution channel remains open.

## References

Apple, reviewed 2026-11-07 unless noted:

- [Creating a Core Data Model for CloudKit](https://developer.apple.com/documentation/coredata/creating-a-core-data-model-for-cloudkit) — unique constraints, relationships, delete rules, production schema immutability.
- [NSPersistentCloudKitContainer](https://developer.apple.com/documentation/coredata/nspersistentcloudkitcontainer) — private-database mirror and event types.
- [NSPersistentCloudKitContainer.Event](https://developer.apple.com/documentation/coredata/nspersistentcloudkitcontainer/event) — setup, import, export; not a domain merge payload.
- [Reading CloudKit Records for Core Data](https://developer.apple.com/documentation/coredata/reading-cloudkit-records-for-core-data) — 1 MB record size and asset spillover.
- [Syncing model data across a person’s devices](https://developer.apple.com/documentation/swiftdata/syncing-model-data-across-a-persons-devices) — SwiftData uses `NSPersistentCloudKitContainer`; unique, relationship, and schema limits. Page metadata 2026-10-27.
- [SwiftData updates](https://developer.apple.com/documentation/updates/swiftdata) — June 2026 history and query additions; no conflict-policy change found.
- [CKSyncEngine](https://developer.apple.com/documentation/cloudkit/cksyncengine-5sie5) — bring-your-own store, state persistence, batches of 250, errors the engine does and does not handle, account behavior. Availability iOS 17 / macOS 14.
- [CKSyncEngineZoneDeletionReason](https://developer.apple.com/documentation/cloudkit/cksyncenginezonedeletionreason) — `deleted`, `purged`, `encryptedDataReset`.
- [CKError.Code.zoneNotFound](https://developer.apple.com/documentation/cloudkit/ckerror/code/zonenotfound) — the zone does not exist. Not in the `CKSyncEngine` automatic-retry list.
- [CKErrorUserDidResetEncryptedDataKey](https://developer.apple.com/documentation/cloudkit/ckerroruserdidresetencrypteddatakey) — `userInfo` flag on `zoneNotFound` when a keychain reset deleted the zone.
- [remove(pendingRecordZoneChanges:)](https://developer.apple.com/documentation/cloudkit/cksyncengine-5sie5/state-swift.class/remove(pendingrecordzonechanges:)) — drops queued record saves. Used so a quarantined restore log is not resent.
- [CKError.Code.serverRecordChanged](https://developer.apple.com/documentation/cloudkit/ckerror/code/serverrecordchanged) — client, server, and ancestor records.
- [WWDC23 session 10188, "Sync to iCloud with CKSyncEngine"](https://developer.apple.com/videos/play/wwdc2023/10188/) — the sample delegate recreates a missing zone and resends the record. The Phase A harness allows that on first launch. Production allocates zones only through authorized setup or recovery. Session notes that quote the `.zoneNotFound` branch: [wwdcnotes](https://wwdcnotes.com/documentation/wwdcnotes/wwdc23-10188-sync-to-icloud-with-cksyncengine).
- [CKError.Code.limitExceeded](https://developer.apple.com/documentation/cloudkit/ckerror/code/limitexceeded) — guideline of 400 items and 2 MB per request.
- [CKError.Code.quotaExceeded](https://developer.apple.com/documentation/cloudkit/ckerror/quotaexceeded) — private database quota is the user's iCloud storage.
- [privateCloudDatabase](https://developer.apple.com/documentation/cloudkit/ckcontainer/privateclouddatabase) — user-owned, not visible in the developer portal, counts against the user's quota.
- [Encrypting User Data](https://developer.apple.com/documentation/cloudkit/encrypting-user-data) and [encryptedValues](https://developer.apple.com/documentation/cloudkit/ckrecord/encryptedvalues) — on-device field encryption. The "Handle a User Keychain Reset" section: `zoneNotFound` plus `CKErrorUserDidResetEncryptedDataKey` means the encrypted cloud data is gone; delete, recreate, and upload the local cache. The same page points `userDeletedZone` at a separate, user-confirmed purge.
- [RFC 4122 section 4.3](https://www.rfc-editor.org/rfc/rfc4122#section-4.3) — UUID version 5, the generated occurrence id.
- [Enabling CloudKit in Your App](https://developer.apple.com/documentation/cloudkit/enabling-cloudkit-in-your-app) — active Apple Developer Program membership.
- [Apple Developer Program membership details](https://developer.apple.com/programs/whats-included/) — 99 USD per year; CloudKit listed as a membership capability.
- [iCloud data security overview](https://support.apple.com/en-us/102651) — published 2026-01-05. Standard protection versus Advanced Data Protection. Third-party CloudKit encrypted fields are end-to-end only with Advanced Data Protection.
- [Advanced Data Protection for iCloud](https://support.apple.com/guide/security/advanced-data-protection-for-icloud-sec973254c5f/web) — service keys and third-party encrypted fields.
- [iCloud encryption](https://support.apple.com/guide/security/icloud-encryption-sec3cac31735/web) — CloudKit service-key hierarchy.
- [Apple sample: CKSyncEngine](https://github.com/apple/sample-cloudkit-sync-engine) — reference for account-change handling. SlotIt deviates where the outbox is non-empty.
- Apple Developer Forums, DTS, June 2025, thread on SwiftData data repopulating: SwiftData does not expose CloudKit zones; purge goes through `NSPersistentCloudKitContainer`. Used as evidence of the restore escape hatch, not as a product API.

Other:

- [GRDB.swift license](https://github.com/groue/GRDB.swift/blob/master/LICENSE) — MIT.
- [GRDB DatabaseMigrator](https://github.com/groue/GRDB.swift/blob/master/GRDB/Migration/DatabaseMigrator.swift) — ordered, registered migrations. GRDB 7 requirements in `Documentation/GRDB7MigrationGuide.md`.
- [GRDB discussion #1569](https://github.com/groue/GRDB.swift/discussions/1569) — community CloudKit options; no official adapter.
- SQLCipher Community license and the Zetetic license page were reviewed on 2026-11-07. SQLCipher is not a dependency. The owner rejected an application passphrase.
- [GNU GPL FAQ](https://www.gnu.org/licenses/gpl-faq.en.html) — `#VersionThreeOrLater`, `#Tivoization`, `#TwoPartyTivoization`, `#InstInfo`, `#RemoteAttestation`.
- [GNU GPL v3](https://www.gnu.org/licenses/gpl-3.0.html) — section 6, Installation Information.
- Ars Technica, 2010-05-27, "FSF: Apple’s iTunes Store terms of service at odds with GPL" — contemporary report of the FSF's GPLv2 section 6 position. Primary FSF news URLs did not load during this review.
- Point-Free sqlite-data pull request 370 (January 2026) — evidence that a neighboring SQLite/CloudKit library was still field-level merge. Not a dependency.
- [Product brief](../SlotIt.md), especially the scheduling, ledger, recovery, and platform sections.
