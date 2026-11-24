# ADR-001: SlotIt shared engine, persistence, and CloudKit synchronization

| | |
| --- | --- |
| **Status** | Phase A architecture approved 2026-11-08. Production restore amendment approved by the owner 2026-11-24. Signed production sync and restore validation is pending. |
| **Author** | Architecture Designer |
| **Date** | 2026-11-07 |
| **Phase** | Phase A architecture record with an approved Phase B amendment for production restore. |
| **Source** | [SlotIt product brief](../SlotIt.md) |
| **Repository** | On 2026-11-07 the workspace contains `SlotIt.md` and no application source. This ADR does not describe an existing codebase. |

This record governs architecture. The [working agreement](../AGENTS.md) governs approval and sequencing of product work, and [project status](status.md) tracks the next slice. The approved rotating-zone amendment applies to production. The fixed-zone procedure and original work plan are retained as Phase A history. See the [workflow and acceptance reference](Phase-B-design.md) and [PoC findings](PoC-findings.md).

## Overview

SlotIt is a free, open-source scheduler for one independent professional. The first case is a personal trainer with about 30 clients, standing weekly appointments, and prepaid session packages. The same person uses a complete native macOS app and a focused native iOS companion, preferably under one iCloud account. The iPhone must work while the Mac is off. There is no SlotIt account server and no subscription.

The hard problem is not throughput. Expected load is one owner, two devices, tens of edits a day, and a few years of history (on the order of tens of thousands of appointment and ledger rows). The hard problem is integrity: a sync merge must not drop an appointment, double-book the only working hour, or debit a prepaid package twice. CloudKit sync is asynchronous. It is not a multi-device transaction, and it is not a point-in-time backup.

**Recommendation.** Use four boundaries:

1. A pure Swift domain package. Recurrence expansion, status transitions, suggestion checks, and ledger derivation live here. It does not import SwiftUI, AppKit, Core Data, SwiftData, CloudKit, or GRDB.
2. Native SwiftUI on macOS and iOS. Use AppKit only where SwiftUI still cannot do a desktop job (a menu or file-panel behavior the SwiftUI equivalent gets wrong). No portable GUI toolkit.
3. One SQLite database per device, accessed through GRDB, as the offline system of record. Do not put the live database in iCloud Drive.
4. Record-level sync of an append-only operation log through `CKSyncEngine` into the owner's CloudKit **private** database. A deterministic reducer on each device turns that log into the schedule and the balance. Conflicts are retained states, not silent column merges. Backup is a separate versioned export. Production restore stages the snapshot in a fresh data zone, commits an irreversible cutover through a stable control record, retires the old zone, and publishes the verified replacement. Peers adopt the published generation after verifying its baseline.

Core Data with `NSPersistentCloudKitContainer`, SwiftData with CloudKit, and a C or Rust shared core are rejected. The first two do not give the app a domain merge for concurrent edits, and their automatic mirror fights an explicit restore. A portable core does not remove the SwiftUI or CloudKit work, so its future-portability benefit does not pay for a second language on a solo-maintained Apple-only app.

## Background and motivation

The brief's scheduling model separates three layers that must stay separate under sync: the recurring pattern ("Stefan ordinarily has Wednesday at 3:00 p.m."), exceptions (absences and blocked time), and the dated appointment ("Stefan is scheduled for Wednesday 18 November 2026 at noon"), plus confirmation, attendance, and a ledger entry. Changing a preference or a pattern must not rewrite a committed dated appointment. Recording attendance must not depend on whether the row was generated from a pattern. The balance is derived from ledger entries, not stored as an editable number.

The original November 7 brief considered a single SQLite file the owner could copy. The approved direction uses a device-local SQLite database, record-level sync, visible conflicts, and a verified export for backup.

At the time of the original decision, the workspace held the product brief. The comparison used Apple's current documentation for `NSPersistentCloudKitContainer`, SwiftData sync, and `CKSyncEngine` (pages reviewed 2026-11-07), plus the license text of GRDB.

## Goals and non-goals

### Goals

- Name one primary architecture and say what is rejected.
- Keep domain rules testable without a UI and without iCloud.
- Define stable IDs and the sync atom (an operation, not a mutable appointment row) well enough that a prototype can implement conflict behavior. This is not a Phase B workflow spec.
- Specify conflict results for move/move, move/cancel, inactive client, overlap, pattern change versus a committed date, and ledger debits. Unresolved conflicts stay visible. The reducer must not silently overwrite, silently drop, double-book, or double-debit.
- Specify offline behavior and the sync states the user can see, including iCloud off, unavailable, full, signed out, and disconnected.
- Specify backup, restore, export, and import as a different mechanism from sync, including the failure mode where a later cloud merge undoes a restore.
- Separate device file protection from CloudKit and Advanced Data Protection. There is no application passphrase. Do not design a cipher.
- Bound the first iPhone release: what syncs, what the phone may edit, and how a Mac file path is shown.
- Keep exports usable for recovery and data exchange.
- State license facts for the recommended dependencies and the open GPL-versus-store question. Do not treat that question as decided.
- Define a disposable two-device proof of concept and the results that would reject this stack before product work.

### Non-goals

- Phase B workflows, screen layouts, suggestion ranking, invoice templates, or the charging-unit decision (one session versus minutes versus credits).
- Production UI, a design system, or mockups.
- A second sync engine, a shared CloudKit database, client logins, or a SlotIt-operated service.
- Windows or Linux clients, and any GUI toolkit chosen to make those clients easier later.
- Clinical certification, document storage, or uploading the bytes of linked files.
- Promoting a CloudKit schema to production. The proof of concept stays in a development container.

## Contradictions in the original brief

This table records the November 7 wording and its resolution at the time. The current [product brief](../SlotIt.md) incorporates the architecture decisions and the [working agreement](../AGENTS.md) sets the current workflow.

| # | Earlier text | Section 21 / later constraint | Resolution in this ADR |
| --- | --- | --- | --- |
| 1 | Section 13: a single-file SQLite dataset under Documents, opened and moved as the practice. | Do not sync a live SQLite file through iCloud Drive. Separate device-local databases and record-level sync. | Each device has its own SQLite file under Application Support. It is the offline system of record. It is not the sync payload. The file the owner copies is a versioned export, written by an explicit command. |
| 2 | Section 13: an optional password must mean encryption of the dataset at rest. | Do not treat iCloud sync as end-to-end encryption or as an application password. | Owner decision, 2026-11-07: no application passphrase and no SQLCipher dependency. Local protection is device protection (FileVault on macOS, Data Protection on iOS) and the owner's Apple ID. That does not protect an unlocked device, and it does not protect CloudKit data under standard data protection, where Apple holds the recovery keys. Cloud field encryption is Apple's `CKRecord.encryptedValues`. End-to-end protection of those fields requires the user to turn on Advanced Data Protection. A passphrase that also wraps CloudKit was rejected and needs a new ADR. |
| 3 | Sync can be read as "the other copy of the data." | CloudKit is not a point-in-time backup. A restore must not be overwritten or duplicated by cloud state. | Backup is a versioned export with a content hash. The approved production restore stages a new data zone and publishes it through `PracticeHead` after verified cutover. Peers preserve their local copy until abort or verified adoption. A keychain reset keeps the local log and requires explicit recovery. |
| 4 | "No SlotIt-operated accounts." | The same person uses an iCloud account. CloudKit needs a developer container. | There is no SlotIt account system, password database, or billing. The sync identity is the owner's Apple ID. Registering the iCloud container requires a paid Apple Developer Program membership (99 USD per year on Apple's membership page). Records in the private database count against the **user's** iCloud quota, not against a SlotIt plan. |
| 5 | Source "likely under a GPL-3.0-family license." | iOS distribution is mandatory as a product target, but the store's terms and GPLv3's conditions may conflict. | The architecture does not depend on the license. GPL-3.0-only versus GPL-3.0-or-later, and App Store versus direct distribution, stay a product-owner decision. See License notes. |
| 6 | Sections 12–13: multiple dataset files, switchable. | One iCloud private database per account. Two files must not be synced as two live databases through Drive. | One practice per Apple ID in the first release. The prototype used `SlotItPoC`. Production uses a stable private control zone and one active data generation at a time. A second practice is out of scope. |
| 7 | Section 19: deliver a full development plan, then wait. | Section 21: Phase A is this ADR; Phase B and Phase C are gated. | This document stops at architecture, conflict semantics, and the disposable proof of concept. It does not authorize product milestones or UI implementation. |
| 8 | Section 16 lists a broad MVP (reports, suggestions, ledger UI, file opening). | Do not implement the product before the sync gates pass. | Those items remain product scope for Phase B/C. They are not work items of this ADR. The iPhone still does not do full billing, report generation, or desktop-file opening in the first release. |
| 9 | Section 10: open local file paths with the OS association. | On iOS, do not present a Mac path as an openable local document. | File and URL references sync as metadata. A `desktopFile` reference on iPhone shows the label and "On your Mac," and the phone does not try to open it. `https` URLs may open in the browser. |

A further tension, not a direct contradiction: section 4 leaves "when a proposal becomes committed" open, but sync has to know which rows are facts. Default used here, until Phase B replaces it: a suggestion is computed locally and is not synced. Accepting a suggestion, or saving a manual edit, appends an operation. Only operations, pattern revisions, client revisions, and ledger entries sync. Viewing a day does not write a committed appointment.

## Key decisions

1. **Sync atoms are immutable operations, not mutable rows.** `CKSyncEngine` stores the log. `ScheduleReducer` and `LedgerReducer` in the domain package derive the calendar and the balance. A later edit is a new operation. Each appointment op, client revision, and pattern revision stores the ids it had already seen. Two ops conflict only when neither is in the other's causal past and their effects disagree. A causal chain reduces to the latest effect. A larger numeric counter is not a winner, and the log has no lamport field.
2. **The local SQLite database is the system of record for reads and writes.** The UI commits locally and returns. Sync is asynchronous. The iPhone does not need the Mac to be running or even signed in at that moment.
3. **`CKSyncEngine` plus GRDB, not `NSPersistentCloudKitContainer` or SwiftData mirroring.** Automatic mirroring resolves CloudKit record conflicts inside the framework. Apple's container events report setup, import, and export, not the two competing appointment edits. SwiftData uses that same container and documents no custom merge callback. A ledger and a single-chair calendar cannot accept a silent property merge.
4. **No Rust or C core.** SlotIt is Apple-only and depends on CloudKit for sync. One Swift core serves both native apps.
5. **Committed dated appointments are independent of the recurring pattern.** A pattern revision does not rewrite existing appointment operations. The expander may only propose a date that does not already have a committed occurrence. A generated occurrence's `AppointmentID` is the UUID version 5 of `pattern:<PatternID>:date:<YYYY-MM-DD>`, so two offline expands of the same pattern and civil date are one appointment. Manual creates keep a random UUID.
6. **Wall-clock time is local civil time plus a time zone identifier**, not a lone UTC instant. DST must not move a 15:00 appointment to 14:00.
7. **Ledger debits are append-only and idempotent per appointment and reason.** A second debit with the same idempotency key is not applied. Conflicting reasons (attended versus no-show) apply no debit until the professional resolves them.
8. **Production restore rotates the data zone.** A fresh zone ID fences delayed writes to the previous generation. Conditional updates to `PracticeHead` govern staging, abort, cutover, and publication. Peers verify the active baseline and quarantine obsolete operations even when they missed the deletion event. See the [approved restore protocol](#approved-production-restore-2026-11-24).
9. **There is no application passphrase.** Owner decision, 2026-11-07. SQLCipher is not a dependency of the proof of concept or of the first production gate. Real client data relies on device protection (FileVault on macOS, Data Protection on iOS) and the owner's Apple ID. That does not protect an unlocked device, and it does not protect CloudKit data under standard data protection, where Apple holds the recovery keys. Sensitive CloudKit fields use `encryptedValues`. End-to-end encryption of those fields requires the user to turn on Advanced Data Protection. A passphrase that also wraps CloudKit was rejected and would need a new ADR.
10. **One practice per Apple ID in the first release.** The 2026-11-07 practice limit remains in effect. Production has a stable control zone and one active business-data generation. A restore can temporarily stage a second data zone for the same practice.
11. **The proof of concept is disposable and uses a different CloudKit container** from any future production container. The [PoC findings](PoC-findings.md) record which checks ran and which carry into product validation.

## Proposed design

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

Phase B still has to specify suggestion ranking, confirmation policy, and the charging unit. Sync only needs the following objects and the rule that they are not the same record.

| Object | Identity | Mutability | What syncs | Conflict behavior |
| --- | --- | --- | --- | --- |
| `Client` | `ClientID` (UUID) | `ClientRevision` records. Each stores `predecessorRevisionIds`, the revision ids for that client already in the author's log. | Revisions | Same causal rule as appointments, on the whole revision. One maximal revision is shown. Two concurrent revisions with different payloads are both shown. No field-by-field merge. Deactivate does not hard-delete history. |
| `RecurringPattern` | `PatternID` stable across edits | `PatternRevision` records with the same `predecessorRevisionIds` field. | Revisions | Same causal rule. The expander reads the single maximal revision. Two concurrent maximal revisions suspend expansion for that pattern until a revision names both. A revision does not rewrite dated appointments. |
| `Exception` | `ExceptionID` | Immutable; a withdrawal is a new op | Exception ops | An absence hides future expansion only. It does not delete history. Phase B may reuse `predecessorRevisionIds` if exceptions need their own conflict rule. This ADR does not invent one. |
| `DatedAppointment` | `AppointmentID` stable when moved | Not a synced row. Derived. | Nothing directly | Identity survives move, cancel, and conflict. Generated ids are deterministic. Manual ids are random. |
| `AppointmentOp` | `OpID` UUID, also the CloudKit record name | Immutable. Stores `predecessorOpIds`. | The log | Concurrent ops whose effects disagree conflict. A chain that names the previous op does not. Neither op is dropped. |
| Confirmation | Part of an op payload, or its own op kind | Immutable op | With the log | Confirm does not imply attendance. |
| Attendance | An op, not "the time has passed" | Immutable op | With the log | Does not by itself debit if a conflicting attendance op exists. |
| `LedgerEntry` | `LedgerOpID` | Immutable. Corrections are new entries pointing at the old id. | The log | Idempotency key suppresses a duplicate debit. |

Op record names are the op UUID strings. Client names are never record names. The op UUID is random. The appointment UUID is not always random.

A manual one-off appointment gets a random UUID version 4 as its `AppointmentID`. Its create op uses idempotency key `manual:<AppointmentID>`. Two manual creates are two appointments, even when the clock time matches. Overlap handling then applies. They are not collapsed.

An occurrence generated from a pattern uses idempotency key `pattern:<PatternID>:date:<YYYY-MM-DD>`. Its `AppointmentID` is UUID version 5, as in RFC 4122 section 4.3, over that key. The namespace is the constant `6F1C2A40-9C3E-5B17-8D44-0E5A7C91B2D6` (a SlotIt constant, not a registered OID). The name is the UTF-8 idempotency key. The domain package may call `CryptoKit.Insecure.SHA1` for that hash. That is the hash UUID version 5 requires. It is not an encryption scheme and it is not a passphrase. `AppointmentOp.makeGenerated` returns nil unless `appointmentId` equals that UUID. A device that has not yet seen the other device's create still mints the same `AppointmentID`. "Skip if the key is already in the local log" is not the identity rule. The id is.

`RecurrenceExpander` is a pure function of the single maximal pattern revision, exceptions, working hours, and the set of dates that already have a committed occurrence. If that pattern has two concurrent maximal revisions, the expander returns no proposals for it. Both devices may run it. Two generated creates with the same key, the same derived `AppointmentID`, and the same civil time, duration, client, and pattern are one logical create even when `opId` differs. Both ops stay in the log. The projection has one appointment. If the key and the derived id match but the civil time, duration, client, or pattern differ, the result is one `conflictHold` for that `AppointmentID`, not a merged time and not a second row. A generated create whose `AppointmentID` is some other random UUID is rejected by `makeGenerated` and, if a buggy peer syncs one anyway, quarantined by the reducer. It is not projected as a second booking.

Committed means: an `AppointmentOp` of kind `create` is in the log. A suggestion the user has not accepted is not in the log and does not sync. That default is enough for the prototype. Phase B can change when the UI offers the accept action. It must not change the rule that a pattern edit is not an appointment edit.

### Time

Store, on every schedule op that names a time:

- `civilDate` as `YYYY-MM-DD`
- `minutesFromMidnight` as an integer in the practice's wall clock
- `timeZoneIdentifier` as an IANA id such as `Europe/Amsterdam`

Also store `createdAt` as an absolute instant for display and audit only. Do not sort conflicting edits by `createdAt`. Device clocks skew, and a later clock must not silently beat an earlier one.

The reducer derives an absolute interval only when it needs to test overlap, using the civil fields and the identifier. A DST spring-forward gap is a validation error on write: the wall time does not exist, and `commit` refuses it. There is no disambiguation field on the op. A fall-back repeated hour always uses the zone's first occurrence, which is the earlier absolute instant. For `America/New_York` on 2026-11-01, 01:30 is the first occurrence, Eastern Daylight Time, offset −04:00, not the repeated Eastern Standard Time at −05:00. A recurring rule stores weekday, wall time, duration, and the same identifier. It does not store a UTC offset.

### Local store

One SQLite file per device:

- macOS and iOS path: the app's Application Support directory, not Documents, not an iCloud Drive ubiquity container.
- WAL mode. The `-wal` and `-shm` sidecars must stay beside the file. That is one reason the live file is not copied through Drive while the app is open.
- GRDB `DatabaseMigrator` runs registered migrations in order. Shipped migration identifiers are never edited. A new migration is appended.
- The migration table is local. It is not a CloudKit record.

Proposed local tables for the production shape (the prototype uses a smaller subset, listed in the proof-of-concept section):

- `appointment_op`, `ledger_op`, `client_revision`, `pattern_revision`, `exception_op` — the log. Primary key is the op UUID.
- `outbox` — op ids not yet acknowledged by CloudKit.
- `ck_system_field` — the blob from `CKRecord.encodeSystemFields` for each uploaded record, so a retry keeps the record change tag.
- `sync_engine_state` — the serialized `CKSyncEngine` state.
- `materialized_appointment`, `materialized_balance`, `conflict` — rebuilt inside the same transaction that inserts an op, by calling the domain reducers. These tables are never uploaded.

GRDB is MIT licensed (copyright notice on the current `LICENSE` in `groue/GRDB.swift`, covering 2015–2025). SQLite is public domain. GRDB 7 requires Swift 6 and, per its migration guide, iOS 13+ and macOS 10.15+. SlotIt's floor is higher because of `CKSyncEngine` (iOS 17, macOS 14). GRDB has migrations and transactions. It does not include a CloudKit transport. That absence is intentional: discussion #1569 on the GRDB repository shows community adapters, not a supported conflict policy. SlotIt will own the adapter.

There is no maintained "GRDB CloudKit" framework in this design. Do not adopt a row-mirroring library whose default is per-field last write. Point-Free's SQLiteData work, as described in the January 2026 three-way-merge pull request, is field-level merge with custom per-field policy still ahead of it. That default is the failure mode this ADR is avoiding. It is not a fifth option to build on.

### Sync adapter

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

The Phase A harness used the fixed custom zone `SlotItPoC`. Production uses a stable private control zone and fresh data-zone IDs. An ordinary sync error cannot allocate or recreate a data zone. Only the authorized setup or recovery protocol may allocate one.

Account changes (`CKSyncEngine.Event.accountChange`): the engine reports the change; the app must react. Apple's sample project (`apple/sample-cloudkit-sync-engine`) deletes local data on sign-out so the next person on the device does not see it, and refetches on sign-in. Owner decision, 2026-11-07: sign-out with an unsent edit keeps the local op until the owner taps Discard or Export. Do not follow the sample when that would delete the only copy of an unsent debit. If the outbox is empty, deleting local data on sign-out still hides the practice from the next person on the device. On `switchAccounts`, never upload the previous account's SQLite file to the new Apple ID. Quarantine the file (rename it aside) and start an empty store for the new account.

Zone deletion reasons (`CKSyncEngineZoneDeletionReason`):

| Reason | Meaning | Adapter behavior |
| --- | --- | --- |
| `deleted` | A zone was deleted, including planned retirement. | In production, pause sends for that binding and read `PracticeHead`. Preserve the projection until verified abort or adoption. On adoption quarantine obsolete operations and remove their pending saves through `CKSyncEngine.State.remove(pendingRecordZoneChanges:)`. The deletion event alone grants no authority to replace or re-upload the practice. |
| `purged` | The user erased the app's iCloud data in Settings. `CKError.Code.userDeletedZone`, which Apple's encrypting-user-data page separates from a keychain reset, takes this same path. | Stop. Tell the user. Do not silently re-upload. Offer to upload the local store only after an explicit confirmation, because a purge is often done to free iCloud space. |
| `encryptedDataReset` | The user reset encrypted iCloud data during account recovery. The fetch path reports this reason. The send path reports the same event as `zoneNotFound` plus `CKErrorUserDidResetEncryptedDataKey`. | Keep the local store. It may be the only copy. Re-upload only after confirmation. Do not treat this as a user request to destroy the practice. |

### `zoneNotFound`

In production, pause sends for the affected binding and verify the account and `PracticeHead`. Follow a confirmed restore through abort or adoption. For a purge, unexplained missing zone or encryption-key reset, retain the local copy and require owner authorization before uploading to a fresh generation. Routine retries never recreate a missing data zone.

**Phase A harness behavior.** The following fixed-zone error table is retained for the prototype and its gate history.

`CKError.Code.zoneNotFound` means the zone does not exist ([Apple's page](https://developer.apple.com/documentation/cloudkit/ckerror/code/zonenotfound)). The current `CKSyncEngine` reference does not retry it. The delegate sees it on a failed save. WWDC23 session 10188's sample delegate, on `.zoneNotFound`, saves the zone and queues the same record again. That is the right reaction only when this device is creating the zone for the first time. It is the wrong reaction after another device deleted the zone to restore a snapshot: the queued record is the discarded op, and saving the zone puts it back. `CKSyncEngine.State.remove(pendingRecordZoneChanges:)` exists so the adapter can drop those pending saves ([method page](https://developer.apple.com/documentation/cloudkit/cksyncengine-5sie5/state-swift.class/remove(pendingrecordzonechanges:))).

The adapter picks one of four actions. A pure function of the error and the local flags returns the action, so a test can reject the sample's recreate-and-resend path without a device.

| Condition | Action |
| --- | --- |
| `userInfo` contains `CKErrorUserDidResetEncryptedDataKey` with a true `NSNumber`. Apple's encrypting-user-data page says this `zoneNotFound` means the encrypted zone data is permanently lost, and the recovery is to delete the zone, recreate it, and upload the local cache. | Treat as `encryptedDataReset`. Do not wipe the local log. Do not upload yet. Sync state `needsKeychainResetConfirmation`. After the user confirms, follow Apple's three steps and write a new `PracticeGeneration`. |
| This device has a non-empty restore quarantine, or a restore is in progress. The keychain key is absent. | `dropQuarantinedPendingAndWaitForGeneration`. Remove pending record-zone changes whose record names are quarantined op ids. Do not add a `saveZone` built from that log. Stay in `restorePending` until a complete generation arrives. |
| This device has never successfully fetched the zone, and there is no quarantine. | `createZoneFirstLaunch`. Add `saveZone`, then send the local log. This is the only case that follows the session sample. |
| The zone was previously fetched, there is no quarantine, and the keychain key is absent. | `stopAndAsk`, same as `purged`. Do not recreate the zone from the local log on a guess. |

An empty `fetchedRecordZoneChanges`, or a fetch with some ops and no matching `PracticeGeneration`, is not a finished snapshot. The second device keeps its previous projection on screen, marked `restorePending`, until the generation rule in the restore procedure passes. It does not show an empty calendar as the practice while the Mac is between "zone deleted" and "generation upload acknowledged."

`CKError.Code.quotaExceeded` in the private database means the user's iCloud storage is full (Apple's `quotaExceeded` discussion). Local commits still succeed. The sync state becomes `pausedQuota`. The adapter does not spin. Export to a file still works.

`CKAccountStatus` (via `CKContainer.accountStatus`) is shown in the UI: `available`, `noAccount`, `restricted`, `couldNotDetermine`, `temporarilyUnavailable`.

Deployment floor for this stack: macOS 14 and iOS 17, set by the owner on 2026-11-07. That is also the `CKSyncEngine` availability. Lowering it removes this API.

### Reducer and conflict policy

Both devices run the same reducer on the same set of ops and must get the same projection. There is no lamport, vector clock, or device-global counter in the log. `createdAt` is not an input. A larger number cannot make one edit win.

Each `AppointmentOp` stores `predecessorOpIds`: the op ids for that same `appointmentId` that were already in the author's log when the op was created. The app writes the full set it had seen. A test may write only the immediate previous id. The causal past is the transitive closure of `predecessorOpIds` through ops of the same appointment. Op B observed op A when A's id is in B's causal past. Two distinct ops are concurrent when each is absent from the other's causal past. They conflict only when they are concurrent and their effects disagree.

The effect of a `create` or a `move` is the slot: civil date, minute, time zone identifier, and duration. The effect of a `cancel` is cancelled. Effects agree only when those values are equal. A `resolve` is valid only when its `predecessorOpIds` include every maximal op it claims to settle; `commit` rejects a resolve that does not. Its effect is the effect of the op id in `resolvesOpIds`.

The maximal ops of an appointment are those that no other op of that appointment observes. If every maximal op has the same effect, the projection is that effect and there is no conflict. A chain whose each op names the previous one has one maximal op, and that effect is the appointment. If two or more maximal ops disagree, the projection is `conflictHold`. The holds are the slots named by those maximal moves or creates, and, when a maximal op is a cancel, the slot of the maximal op in that cancel's causal past (the slot the cancelling device had already seen). Wall-clock order is not that relation: a 15:00 create that a 12:00 move already observed is not the slot being cancelled. One `AppointmentID` never becomes two confirmed rows.

A normal appointment occupies one interval. A `conflictHold` occupies its hold intervals as holds, not as extra confirmed appointments. New bookings treat a hold as busy. The professional sees one conflict with both intents. The losing intent stays in the log.

Client revisions and pattern revisions use the same rule, with `predecessorRevisionIds` in place of `predecessorOpIds`, and the effect is the whole revision payload. The reducer does not merge fields. The expander uses a pattern only when it has exactly one maximal revision.

| Case | Ops in the log | Projection | What is forbidden |
| --- | --- | --- | --- |
| Causal reschedule | Create C. Move to 12:00 whose predecessors are `{C}`. Move to 16:00 whose predecessors are `{the 12:00 move}`. | One confirmed appointment at 16:00. No conflict. The 12:00 op remains in the log and is not maximal. | Treating the second move as a conflict because it is "later." Using any numeric counter to pick 16:00. |
| Move versus move, same slot | Two concurrent moves, identical civil date, minute, duration, and zone. Each names only the create. | One appointment at that slot. No conflict. Both ops stay stored. | Two rows for one id. |
| Move versus move, different slots | Two concurrent moves, one to 12:00 and one to 16:00. Each names only the create. | `conflictHold`. Holds on both intervals. Both moves listed. Confirmed slot nil. | Picking the later `createdAt` or a larger counter. Dropping either intent. A chain is not this row. |
| Move versus cancel, concurrent | Move to 12:00 and a cancel. Neither predecessor set contains the other. The cancel's past still contains the create at 15:00. | `conflictHold`. Holds on 12:00–13:30 and on 15:00–16:30. The appointment id remains. | Removing the appointment. Leaving one normal confirmed booking. |
| Cancel after the move was seen | Cancel whose predecessors include the move. | Cancelled. No conflict. No hold. | Leaving a permanent conflict for an ordinary follow-up cancel. |
| Client deactivated or "deleted" | A maximal `ClientRevision` with `active = false`. A concurrent revision with `active = true` is a client conflict instead, and expansion waits. | History and committed appointments remain. Expansion stops while the inactive revision is the only maximal one. The appointment view shows the client as inactive. A hard delete is not synced. | Cascading away ledger rows or past appointments. Merging `active` from one revision with the phone number from the other. |
| Overlapping slots | Two different `AppointmentID`s whose confirmed intervals overlap, or whose holds overlap a confirmed interval. | Both remain. Both are flagged overlap. Neither is dropped. | Auto-cancelling the "loser." Collapsing two manual creates that happen to share a clock time. |
| Pattern change versus a committed date | A new maximal `PatternRevision`. An existing create or move for that civil date. | The dated appointment stays as its own ops describe it. The new revision applies only to dates without a committed occurrence. Two concurrent pattern revisions produce no expansions. | Rewriting stored ops because the pattern row changed. |
| Ledger, same debit twice | Two `LedgerOp`s with idempotency key `appt:<id>:reason:attended` and the same units | One debit applied. Balance moves once. The second op is stored and marked suppressed. | Subtracting twice. |
| Ledger, same key, different payload | Same key, units 1 and units 2 | No debit from that key until a `resolve` op. Conflict visible. | Averaging or summing the units. |
| Ledger, attended versus no-show | Different reasons, same appointment, no resolution | No debit. Attendance conflict visible. The appointment is not given either outcome. | Debiting "because something was marked," or debiting both. |
| Correction | New ledger op with `correctsOpId` set | Original stays. Correction is applied once. A second correction of the same original with a different payload conflicts and neither extra correction applies until resolution. | Updating the original amount in place. |

Purchases are ledger ops with their own UUID idempotency key. Two genuine purchases of ten sessions are two entries. The reducer must not collapse them. The charging unit (session versus minute versus credit) is a Phase B decision. The idempotency rule does not depend on that choice: whatever unit a debit carries, the same key does not apply twice.

Overlap uses half-open intervals `[start, start+duration)`. Touching at an endpoint is not an overlap. The first release is one professional and one appointment at a time, so any overlap of confirmed or held time is a conflict. Suggestions are not allowed to commit themselves, so they cannot create this case. A bug or a sync race can.

Deactivation is a client revision, not a CloudKit record delete. Practice operation records stay immutable during normal use. The restore protocol retires an entire data zone after cutover. Tombstones and withdrawals are new ops. That avoids the orphan problem Apple documents for CloudKit relationships: relationship changes are not atomic, and a parent can arrive after, or without, its children.

### Offline behavior and sync states

The phone and the Mac each commit to their own SQLite file. Core scheduling, clients, attendance, and the ledger do not wait on the network. Opening a web URL or composing mail does, and those features are out of this ADR's prototype.

The user-visible state is derived by `SyncAdapter` from account status, reachability, outbox depth, the last engine error, and the conflict count. More than one can apply; the UI shows the most serious, plus the conflict count whenever it is non-zero.

| State | When | Local edits | What the UI says, in substance |
| --- | --- | --- | --- |
| `caughtUp` | Account available, outbox empty, last fetch succeeded, no conflict | Allowed | Saved. Last synced at a timestamp. This does not mean the other device has been unlocked and has fetched. |
| `pending` | Outbox non-empty, account available, no fatal error | Allowed | Saved on this device. N changes not yet acknowledged by iCloud. |
| `syncing` | `sendChanges` or `fetchChanges` in flight | Allowed | Syncing. |
| `offlinePending` | Network unavailable or engine waiting on network, outbox may be non-empty | Allowed | Offline. Changes stay on this device until iCloud is reachable. |
| `unavailable` | `noAccount`, `restricted`, `couldNotDetermine`, `temporarilyUnavailable` | Allowed | iCloud sync is not available, with the specific reason. The practice remains usable here. |
| `off` | iCloud disabled for the app, or the engine idle because sync is off | Allowed | Sync is off. This device will not update the other. |
| `pausedQuota` | `quotaExceeded` | Allowed | iCloud storage is full. Free space, then sync. Export still works. |
| `failed` | An error the engine will not absorb (`serverRecordChanged` quarantine, `limitExceeded` that keeps failing, `stopAndAsk`) | Allowed | Sync stopped. Local data is intact. Show the error code, not a spinner. |
| `restorePending` | Production has positive evidence of Staging, Cutover, or a newer active generation that has not yet been adopted. | Paused until a verified abort to the same generation or verified adoption of the replacement. | Restoring. The prior projection remains visible and marked stale. |
| `needsKeychainResetConfirmation` | `zoneNotFound` with `CKErrorUserDidResetEncryptedDataKey`, or zone reason `encryptedDataReset` | Allowed locally. Nothing is uploaded. | iCloud encryption keys were reset. The practice is still on this device. Upload again only if you confirm. |
| `conflict` | Reducer reports one or more unresolved conflicts | Allowed | N conflicts need a decision. Do not hide this behind "synced." |

Ordinary offline launch, reconnect, or timeout keeps the last accepted local practice editable. Pending sends wait for verification of the bound account and active generation. The iPhone works with the Mac powered off, asleep, or offline and talks directly to CloudKit when connected.

Sign-out is not a sync mode that keeps uploading. See the account rules above. A signed-out phone must not show the previous owner's client list to the next person who opens the app, and it must not throw away an unsent ledger entry without an explicit discard.

### Backup, restore, export, and import

CloudKit keeps the latest log, subject to merge and to Apple's account recovery. It does not store "the practice as it was last Tuesday" once Tuesday's records have been superseded by later ops. An append-only log actually retains history better than a mutable row, but a zone purge, a bad migration, or a mistaken resolve op still needs a snapshot that is outside the zone.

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

JSON is the interchange form so a future non-Apple tool can read it without SQLite. A SQLite snapshot of the same bytes is acceptable as an additional local safety copy under Application Support (keep the last few pre-migration copies). Linked desktop files are not inside the snapshot. The export report lists their paths and says they were not copied.

#### Approved production restore (2026-11-24)

The owner approved this amendment after independent re-review of [Phase B §6](Phase-B-design.md#6-backup-and-restore). Production uses one logical practice per Apple ID, one stable private control zone, and a never-reused data-zone ID for each attempt. The fixed-zone procedure below is Phase A history.

The control zone holds a single `PracticeHead` with the practice ID, phase, generation, data-zone ID, expected baseline count and digest, highest allocated generation, and latest attempt disposition. Staging and Cutover also carry the attempt ID and the complete prior Active binding when one exists. Every transition checks the expected account, phase, attempt and bindings and compares the server change tag. A failed or ambiguous conditional update requires rereading the head. An ordinary pending write or retry retains its original account, generation and full CloudKit record ID. The older ID can address only the old zone, even if a delayed request crosses publication. Business operations remain immutable. [CloudKit record IDs](https://developer.apple.com/documentation/cloudkit/ckrecord/id/init(recordname:zoneid:)) · [CloudKit conditional saves](https://developer.apple.com/documentation/cloudkit/ckmodifyrecordsoperation/recordsavepolicy/ifserverrecordunchanged)

The target baseline comprises the original operation IDs and immutable envelopes marked as baseline records for that generation. The `PracticeGeneration` manifest records the count and SHA-256 digest of the RFC 8785 canonical JSON array of envelopes sorted by lowercase op UUID. The digest includes unknown optional payload fields and excludes transport metadata. Ordinary edits carry the generation without the baseline marker. A valid empty baseline has an explicit manifest with the zero count and matching digest. [JSON Canonicalization Scheme](https://www.rfc-editor.org/rfc/rfc8785)

1. **Stage.** On the bound Mac, verify the snapshot, preview replacement and offer a pre-restore export. Persist the exact snapshot and a journal. Conditionally claim Staging with a fresh target generation and zone. Upload baseline records with their original IDs, then save and verify the manifest once the records are acknowledged. A replacement Mac on the same account can resume with the exact snapshot or a complete staged baseline. It can write a missing manifest after verifying the staged operations against the head. For first setup or empty-practice import, claim Staging from a verified Uninitialized head or a successful absent-head lookup on an unbound install. A previously bound install with a missing head retains its data and pauses sends.
2. **Abort before cutover.** If staging stalls, an owner-authorized Mac can verify the prior zone and its baseline, then conditionally restore the exact prior Active binding from Staging. For initialization without a prior zone, return to Uninitialized. If the prior zone cannot be verified, leave recovery paused. On verified abort, peers resume editing and sending pending work for the same generation. The abandoned target is ignored and cleaned up separately. Its ID is never reused.
3. **Commit irreversible cutover.** After verifying the complete target baseline and manifest, conditionally move the same Staging head to Cutover. Abort and Cutover compete on the same head change tag. Only server confirmation of Cutover for that attempt and its exact prior binding authorizes retirement. If abort wins, the staging worker has no authority to delete the reactivated zone. After Cutover wins, abort is unavailable, even before retirement starts.
4. **Recover forward and publish.** A Mac on the original account can complete an authorized Cutover from the verified staged baseline without the initiating Mac, journal or snapshot. Verify the attempt, retire only the prior zone named in the head, confirm retirement, then conditionally publish the target as Active. Initialization skips retirement. Reread the head after an ambiguous acknowledgement and reuse the existing attempt when it still matches. If the staged baseline is missing or invalid, keep local copies and require explicit recovery from a verified snapshot under a new conditional attempt with a fresh generation and zone ID. The retired or superseded prior zone cannot be reactivated. Recovery from a different backup requires a new preview and confirmation.
5. **Adopt.** On launch and reconnect, verify the account and head before sending. Positive restore evidence pauses edits and marks the previous projection stale. For replacement, verify the Active head, manifest and complete baseline, and recheck the binding before atomically adopting the new projection, quarantining obsolete operations, and removing their pending sends. Keep same-generation outbox entries after a verified abort. Adoption is independent of deletion notification delivery. Pending work is never automatically retargeted or replayed from quarantine.

**Validation pending.** The November 24 signed PoC demonstrated no-relaunch delivery under the observed foreground and Wi-Fi conditions. It did not exercise the rotating-zone protocol. The new acceptance cases exercise conditional abort versus cutover, lost acknowledgements and initiator, forward recovery on both sides of retirement, a delayed old-zone request, and obsolete pending work when the peer missed the deletion event. Run A7, A9–A11 and signed D5/D7 in the dedicated development environment within the approved sync and recovery work. The signed account and restore checks gate advancement of the signed sync milestone. All production integrity gates must pass before separate schema promotion approval. [Phase B acceptance plan](Phase-B-design.md#8-milestones-and-acceptance) · [November 24 device evidence](PoC-findings.md#two-device-live-sync-test-2026-11-24)

#### Historical Phase A fixed-zone restore procedure

1. Export snapshot S0 and record the hash.
2. After the export, make a synced change: move the appointment. Both devices show the move. Call this op M.
3. On the Mac, start restore of S0.
4. Pause the sync engine (`cancelOperations`, do not accept new sends).
5. Delete the CloudKit zone and wait until the delete is acknowledged (`CKSyncEngine` pending database change to delete the zone, then `deleted` in the sent database-changes event).
6. Replace the Mac's local log with S0. Clear `sync_engine_state` and the outbox. The Mac's state is `restorePending` until step 7 finishes.
7. Create the zone again and upload every op in S0 under the original record names. Last, and only after those saves are acknowledged, upload one `PracticeGeneration` record, record name `practice-generation`, fields `generation`, `contentHash`, and `opCount`. The generation is complete only when that record is present and the fetched op ids hash to `contentHash` with the same count. A zone with zero ops, or with ops and no generation record, is not complete.
8. Keep the other device in airplane mode from before step 5 until the Mac harness shows the generation save acknowledged. Then bring it online. Its fetch reports zone deletion reason `deleted`. It quarantines its log, including M, calls `remove(pendingRecordZoneChanges:)` for those record ids, and does not save the zone from that log. It stays `restorePending` and keeps the pre-restore list on screen, marked not current, until the generation rule passes. Only then does it replace the visible practice with S0.
9. Pass condition: both devices show S0's appointment time; M is gone from the practice and present only in the second device's quarantine; ledger totals match S0; op-id counts match S0. M must not reappear. A test double that delivers `zoneNotFound` to the second device while its quarantine is non-empty must return `dropQuarantinedPendingAndWaitForGeneration`, not `createZoneFirstLaunch`. Applying an empty fetch as the practice fails the gate even if the final screen looks right.
10. **Missed deletion event.** Repeat the restore while the other device is offline the whole time, so it never receives `CKDatabase.DatabaseChange.Deletion`. That device also holds obsolete unsent ops authored against the pre-restore generation (a move and an attendance). When it reconnects, the zone already exists. The fetch contains the completed `PracticeGeneration` and S0. It does not contain a deletion event. Adoption compares generations. If the fetched generation is greater than the generation this device last accepted, every local op whose id is absent from the fetched set is quarantined, including those unsent ops, and those ids are removed from the pending sends. The device does not upload them. `sawZoneDeletion` is not an input to that branch. An empty or incomplete fetch still does not replace the practice and does not send the obsolete outbox.

Failure mode this procedure exists to prevent: restore writes S0 into the local database, the other phone then treats `zoneNotFound` the way the WWDC23 sample does and pushes M back, and the appointment moves again with no user action. Also prevented: the phone coming online in the gap and adopting an empty zone as the practice. Also prevented: importing S0 as new UUID copies while the old records remain, which doubles every debit. Also prevented: a phone that missed the deletion event uploads an obsolete unsent move or attendance into the restored zone because nobody told it the zone had been deleted.

In production, an import onto an empty practice uses initialization in the approved restore protocol. Import onto a non-empty practice requires explicit Replace. The export and import formats provide point-in-time recovery without merging cloud history into a restored snapshot.

Automatic local copies: before each GRDB migration, `LocalStore` copies the SQLite file to Application Support `PreMigration/<schemaVersion>/`. Those copies are not synced. They are a recovery tool if a migration throws. They are not a substitute for the versioned export.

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

The phone is the same professional, not a client portal.

**Syncs to the phone:** client revisions (identity, display name, contact, active flag), pattern revisions (read), exceptions, appointment ops, ledger ops, and the materialized balance. Not synced as usable files: desktop file bytes, report templates, logos, or the live SQLite database.

**First phone release may edit:** add a dated appointment, move it, cancel it, and mark attendance. Owner decision, 2026-11-07: attendance can append a ledger debit. The phone may show remaining units. It uses the same reducer as the Mac, so it cannot debit by editing a balance label.

**First phone release does not edit:** purchases, refunds, rates, report templates, practice branding, or working-hours configuration beyond viewing them. It does not generate invoices or reports. Purchases, refunds, and reports stay on the Mac. Phase B still specifies the confirmation workflow. It does not take attendance off the phone. The reducer rules above are what make a phone debit safe.

**Desktop paths:** a reference has `kind` of `desktopFile` or `url`, a label, and a target string. On iOS, `desktopFile` is rendered as a non-button row: label plus "On your Mac" plus the last path component. It is not a `UIDocument`, bookmark, or file URL the phone tries to open. `url` values with scheme `https` can open in the system browser. Anything else is shown as text. Missing Mac files are a Mac problem; the phone does not report them as missing local documents.

### Apple-only scope

The shared Swift domain keeps the rules testable independently of the Mac
and iPhone UIs. The versioned snapshot supports recovery and data exchange.
Sync uses the owner's iCloud account through CloudKit on both devices.

### Decision matrix

Historical comparison from November 7. The scale runs from 1 (poor) to 5 (strong). SlotIt now has explicit Apple-only scope. The portability scores record the original comparison.

| Criterion | Core Data + `NSPersistentCloudKitContainer` | SwiftData + CloudKit | C or Rust core + native UI + explicit sync | **CKSyncEngine + GRDB + Swift domain (recommended)** |
| --- | ---: | ---: | ---: | ---: |
| Offline-first correctness | 4 | 4 | 4 | 5 |
| Data integrity (double debit, lost appointment) | 2 | 2 | 4 | 5 |
| Recurrence complexity | 3 | 3 | 3 | 5 |
| Developer ergonomics, solo maintainer | 3 | 3 | 1 | 4 |
| UI nativeness | 5 | 5 | 5 | 5 |
| Migration and backup | 2 | 2 | 3 | 4 |
| Conflict handling | 2 | 1 | 4 | 5 |
| Testability without a UI | 4 | 3 | 3 | 5 |
| Privacy and encryption | 3 | 3 | 4 | 4 |
| GPL-family dependency compatibility | 5 | 5 | 4 | 5 |
| Plausible later Windows/Linux port | 2 | 1 | 5 | 3 |
| **Sum (aid only)** | **35** | **32** | **40** | **50** |

Notes that a score would hide:

- **Core Data conflict (2).** Disqualifier if a dated appointment or a balance is one mutable mirrored row. Apple's model guide says unique constraints are not supported, relationships must be optional and have inverses, relationship saves are not atomic, and the Deny delete rule is unsupported. After the development schema is promoted, record types and fields cannot be renamed or deleted. Container events are setup, import, and export. They do not hand the app both versions of a schedule edit. Property merge of "status" from one device and "start time" from the other is a silent corrupt appointment.
- **SwiftData conflict (1).** Same mirror. Apple's SwiftData sync article (reviewed 2026-11-07) says SwiftData uses `NSPersistentCloudKitContainer`, does not enforce `unique`, requires optional relationships, and rejects the deny delete rule. The June 2026 SwiftData release notes add history observation. Observation is not a veto. Apple DTS, in a June 2025 forums thread on clearing SwiftData CloudKit data, said SwiftData does not expose the CloudKit structure and that purging a zone means dropping down to Core Data. That is the restore path this product must own, not bypass.
- **Rust/C ergonomics (1).** Disqualifier at the current scope, not a claim that Rust cannot express a reducer. The second language does not remove SwiftUI or the Swift CloudKit adapter. Calendar and time-zone behavior would risk a second implementation beside Foundation.
- **SwiftData portability (1).** This was incidental to the original comparison.
- **Recommended privacy (4).** Not 5, because CloudKit under standard data protection is not end-to-end. The owner rejected an application passphrase. Device protection does not cover an unlocked device or the CloudKit copy.

UI nativeness is 5 for every option only because every option keeps SwiftUI. That column does not distinguish them. It is here so a later reader can see the portable-GUI alternative was not smuggled in.

## API and interface changes

There is no existing API. These are the boundaries a later implementation has to keep. Names are proposals.

```swift
// SlotItDomain. No CloudKit, Core Data, SwiftData, GRDB, or SwiftUI import.

public struct AppointmentOp: Equatable, Sendable, Codable {
    public var opId: UUID
    public var appointmentId: UUID
    public var kind: AppointmentOpKind // create, move, cancel, confirm, resolve
    public var idempotencyKey: String
    /// Op ids for this appointmentId already known to the author. Not a counter.
    public var predecessorOpIds: [UUID]
    public var civilDate: CivilDate?       // nil for a cancel that does not name a new time
    public var minutesFromMidnight: Int?
    public var timeZoneIdentifier: String?
    public var durationMinutes: Int?
    public var patternId: UUID?
    public var clientId: UUID?
    public var resolvesOpIds: [UUID]

    /// Nil unless appointmentId is the UUID v5 of the pattern idempotency key.
    public static func makeGenerated(/* pattern, civil date, slot, client */) -> AppointmentOp?
}

public struct ClientRevision: Equatable, Sendable, Codable {
    public var revisionId: UUID
    public var clientId: UUID
    public var predecessorRevisionIds: [UUID]
    public var active: Bool
    // Contact fields travel with the whole revision. The reducer does not merge them.
}

public struct PatternRevision: Equatable, Sendable, Codable {
    public var revisionId: UUID
    public var patternId: UUID
    public var predecessorRevisionIds: [UUID]
}

public struct LedgerOp: Equatable, Sendable, Codable {
    public var opId: UUID
    public var idempotencyKey: String
    public var appointmentId: UUID?
    public var reason: LedgerReason // purchase, attended, lateCancel, noShow, correction
    public var units: Int
    public var correctsOpId: UUID?
}

public struct ScheduleProjection: Equatable, Sendable {
    public var appointments: [UUID: AppointmentView]
    public var conflicts: [ScheduleConflict]
}

public struct ScheduleReducer: Sendable {
    public func reduce(_ ops: [AppointmentOp]) -> ScheduleProjection
}

public struct LedgerProjection: Equatable, Sendable {
    public var appliedOpIds: Set<UUID>
    public var suppressedOpIds: Set<UUID>
    public var conflicts: [LedgerConflict]
    public func balance(for clientId: UUID, entries: [LedgerOp]) -> Int
}

public struct LedgerReducer: Sendable {
    public func reduce(_ ops: [LedgerOp]) -> LedgerProjection
}
```

`balance(for:)` is sketched as a method that only sums ops the reducer marked applied. The real type should take the applied set from `reduce` so a caller cannot sum the raw log and bypass idempotency. Phase B can reshape that signature. It must not add a `balance: Int` column that syncs. `makeGenerated` is the constructor the expander must use. There is no lamport property on these types.

The store API the apps call:

```swift
public protocol PracticeStore: Sendable {
    func commit(_ op: AppointmentOp) throws
    func commit(_ op: LedgerOp) throws
    func projection() throws -> (ScheduleProjection, LedgerProjection)
    func exportSnapshot() throws -> Snapshot
    func replaceWithSnapshotAndResetZone(_ snapshot: Snapshot) async throws
}
```

`commit` is a local SQLite transaction. It returns when the row and the outbox row are durable. It does not return when CloudKit has the row.

Sync state is an enum the UI renders, matching the table in Offline behavior. Views do not read `CKRecord` values.

## Data model changes

No production schema is created by this ADR. The prototype schema is disposable and lives only in a development CloudKit environment. Production field lists wait for Phase B, under these constraints, which already apply to whatever framework is chosen:

- CloudKit production schemas are additive. Apple's Core Data and SwiftData sync articles both say you cannot delete record types or change existing fields after promotion. `CKSyncEngine` uses the same CloudKit schema rules. Add fields. Do not rename. Put `schemaVersion` on each op from the first production record type.
- Do not promote the prototype schema. Use a different container identifier for production.
- Unique constraints are an application concern. CloudKit will not enforce them. The reducer and the idempotency key do.
- Do not model the appointment as a CloudKit reference graph that uses cascade delete. Parent/child arrival order is not atomic.
- `encryptedValues` must be declared on first use of a field. An existing plaintext field cannot later be switched to encrypted. The production schema should encrypt sensitive fields from the start. The prototype may use plaintext in the development container and must not be loaded with real client data.
- Local GRDB migrations are not CloudKit migrations. A device on schema N must still accept an op written by schema N+1 if the new fields are optional. Unknown fields are retained in a side column (`payloadJSON`) so a forward op is not stripped when an older device round-trips it.

Illustrative size, so later performance work does not pretend to be the risk: 30 clients, about 90 dated appointments a week, about 5,000 a year, on the order of 25,000 over five years, and a similar number of ledger ops. At a few kilobytes of CloudKit overhead per record, the private-database footprint stays on the order of 100 MB. That fits a normal personal iCloud quota unless the account is already full. Local SQLite stays far under that. Sync latency is "the engine's schedule," not a millisecond budget. A pull-to-refresh calls `fetchChanges`. Under good conditions a change often appears on the other device within a minute or two. That is an expectation, not an Apple SLA.

## Alternatives considered

### Rejected: shared Swift domain + SwiftUI/AppKit + Core Data / `NSPersistentCloudKitContainer`

**What it is.** The domain package stays pure. Each app uses a Core Data store mirrored to the private database by `NSPersistentCloudKitContainer`.

**Advantages.** One Apple-supported stack. Local persistence and sync share a store. Offline reads and writes work. `NSPersistentCloudKitContainer.Event` reports setup, import, and export. A developer who already knows Core Data writes less transport code.

**Disadvantages.** The mirror decides CloudKit conflicts. The documented limitations that matter here are: no unique constraints; optional relationships only; non-atomic relationship saves; no Deny delete rule; no `Undefined` or object-ID attributes; configurations cannot relate across each other; production schema is immutable once promoted (Apple, "Creating a Core Data Model for CloudKit"). `NSPersistentCloudKitContainer.Event` exposes type (setup, import, export), dates, store identifier, and an error. It does not expose the two competing domain operations. A custom `NSMergePolicy` resolves optimistic-locking conflicts between a context and the persistent store. That is a different event from "phone and Mac edited the same logical appointment while offline," which the mirror reconciles before the view context sees it.

**Risks.** Silent property merge of a mutable appointment or balance (severity: critical). Restore refills from the cloud or re-uploads local deletes unless zone purge is sequenced perfectly; Apple DTS has described that sequencing as easy to get wrong even from SwiftData, which uses this class (severity: critical). Debugging mirror failures is log-driven and poorly suited to a solo maintainer (severity: medium).

**Why rejected.** The append-only log could be stored as Core Data entities that are never updated, with the materialized schedule in a non-mirrored store. That avoids property merge only by refusing the feature people adopt Core Data sync for. What remains is an outbox with optional-relationship rules and a restore path the app still has to write by reaching under the mirror. GRDB is the smaller outbox. The domain package is the same either way.

### Rejected: shared Swift domain + SwiftUI/AppKit + SwiftData / CloudKit

**What it is.** `@Model` types, `ModelConfiguration(cloudKitDatabase:)`, automatic sync. The June 2026 SwiftData updates add `HistoryObserver`, sectioned queries, and `Codable` attributes. None of those is a conflict policy.

**Advantages.** Less persistence boilerplate than Core Data. Local migration tooling (`VersionedSchema`, `SchemaMigrationPlan`) improved through the WWDC25 migration work. Acceptable for a notes app whose merge rule is last write wins.

**Disadvantages.** Apple's sync article states the CloudKit limits directly on the macros: `unique` is not enforced; relationships must be optional; deny delete is unsupported; the schema is additive after production promotion. SwiftData picks the CloudKit container from the entitlements unless `cloudKitDatabase` is set. There is no documented equivalent of "here are the ancestor, client, and server appointment ops; return a conflict." History APIs run after the store has taken the import. DTS (June 2025) said wiping synced SwiftData data requires using `NSPersistentCloudKitContainer` to find the zone and purge it, because SwiftData does not expose that structure.

**Risks.** Same silent merge as Core Data, with fewer supported escape hatches (severity: critical). A `@Query` in the view layer will pull SwiftData types into the UI and around the domain package unless every reviewer watches it (severity: medium). Shipping SwiftData because it is newer would repeat the mistake this brief warns against.

**Why rejected.** Nothing verified in the 2025–2026 documents makes SwiftData safer for an idempotent ledger than Core Data. The newer history observers do not supply the merge this product needs.

### Rejected: portable C or Rust core, native Apple UI, explicit sync adapter

**What it is.** Business rules in Rust or C. Swift apps call them through FFI. A Swift adapter still talks to `CKSyncEngine`. SwiftUI stays.

**Advantages.** The reducer could be reused by a future Windows or Linux client. The language is not tied to Apple's persistence fashion. Unit tests of the core would not need Apple frameworks.

**Disadvantages.** The maintainer would still write and ship the SwiftUI apps and the Swift sync adapter, which are the large parts. FFI error handling, Swift 6 concurrency, and time zones become a second surface: Foundation `Calendar` and `TimeZone` on one side of the boundary and a Rust date crate on the other. Every GPL-compatible claim has to be re-checked per crate. A panic across FFI is a process crash, not a `throw`. Calendar correctness bugs would be fixed in a language the rest of the app does not use.

**Risks.** Solo-maintainer abandonment of the FFI layer (severity: high, given the brief's one-maintainer shape). Drift between a Swift prototype and a Rust core if both exist during the proof of concept (severity: high). No reduction in CloudKit schema or restore risk (severity: the same critical risks, plus more code).

**Why rejected.** SlotIt targets macOS and iOS and uses CloudKit. A shared Swift package meets that scope. Concrete cost: a second language, a bridge, CI for that bridge, and zero deletion of SwiftUI or CloudKit work.

### Rejected without a full score: live SQLite in iCloud Drive

Copying the open database, including WAL sidecars, through iCloud Drive can ship a partial file and can fork under conflicting writes. Section 21 forbids it. Export files may live in iCloud Drive because they are immutable snapshots written once, not a live store. `NSUbiquitousKeyValueStore` is capped at a small key-value budget and cannot hold the practice. A hosted database would be a SlotIt account. Both are out.

### Why the recommended option can still fail

`CKSyncEngine` does not provide integrity. It provides delivery, batching, account events, and zone-deletion reasons. The reducer provides integrity, and only if appointment state is not also stored as a mutable record "for convenience." The proof-of-concept gates exist to catch that shortcut. If the gates fail, the stack is rejected even though the documents support the choice. See the gates below.

## Security and privacy considerations

**Assets to protect.** Client names and contact details, appointment history, attendance, and payment-like ledger amounts. For some later professions this is sensitive. The brief says not to imply clinical certification. Do not.

**Threat model.**

| Threat | Severity | Mitigation |
| --- | --- | --- |
| Bug merges two offline edits into one wrong appointment or two debits | Critical | Operation log, reducer tests, two-device gate. No mutable synced appointment row. |
| Restore merges with leftover cloud ops, an empty fetch, or a `zoneNotFound` resend and undoes the restore | Critical | In production, verify the staged baseline and commit conditional cutover before old-zone retirement. Publish the new zone only after retirement. Peers quarantine obsolete ops and never retarget pending saves. Phase B D5 and D7 are pending. |
| Sign-out or account switch uploads practice A into Apple ID B, or deletes unsent ledger ops | High | Quarantine on `switchAccounts`. Refuse sign-out wipe while the outbox is non-empty unless the user discards explicitly. |
| Stolen unlocked device | High | OS passcode and device protection. There is no application passphrase. An unlocked device is readable. This ADR does not add a lock-screen. |
| Apple, or a legal demand to Apple, reads CloudKit under standard data protection | Medium | Private database, `encryptedValues`, in-app explanation of Advanced Data Protection. No claim of end-to-end encryption by default. |
| Developer reads data in the CloudKit dashboard | Low for the private database | Apple documents that private-database data is not shown in the developer portal. Do not put practice data in the public database. Do not log names. |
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
- User-facing signals are the sync states in the table above and a conflict count. The prototype harness shows them as text. Production presentation is Phase B.
- Alerts: the banner is the alert. There is no operator dashboard.

The domain tests do not need logs. A failing reducer test is the alert during development.

## Rollout plan

- Keep the completed proof of concept in its dedicated development container
  with fake data. Use its findings when building production components.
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

## Proposed proof-of-concept plan

This section preserves the Phase A plan and its original fixed-zone gates. The approved production restore protocol and its closure tests are recorded above.

The prototype proves sync semantics. It is not a calendar UI. A debug harness on each platform is allowed: a list of appointments, buttons for create, move, cancel, and debit, a text line for sync state, and a conflict list. No day view, no drag and drop, no clients editor, no reports.

**Container.** A new iCloud container used only by the prototype. Development schema only. Reset the development environment freely. Do not press Promote.

**Zone.** `SlotItPoC`.

**Minimum OS.** macOS 14 and iOS 17, the owner decision of 2026-11-07, on two physical devices, same Apple ID, for the device tests. Reducer tests run on the Mac with no account.

### Records and tables

CloudKit record type `AppointmentOp` (record name = `opId`):

| Field | Type | Notes |
| --- | --- | --- |
| `appointmentId` | String | UUID. Random for a manual create. UUID v5 of the pattern key for a generated create. The prototype's harness creates manual rows only. |
| `kind` | String | `create`, `move`, `cancel`, `resolve` |
| `idempotencyKey` | String | |
| `predecessorOpIds` | String | Comma-separated UUIDs. The ops of this appointment the author had already seen. Empty on a create. |
| `civilDate` | String | `YYYY-MM-DD`, optional for cancel |
| `minutesFromMidnight` | Int(64) | optional for cancel |
| `timeZoneIdentifier` | String | |
| `durationMinutes` | Int(64) | |
| `clientLabel` | String | Prototype only. Not a client table. Use "Stefan". |
| `resolvesOpIds` | String | Comma-separated UUIDs, empty if none |

CloudKit record type `LedgerOp` (record name = `opId`):

| Field | Type | Notes |
| --- | --- | --- |
| `idempotencyKey` | String | `appt:<appointmentId>:reason:<reason>` |
| `appointmentId` | String | |
| `reason` | String | `attended` or `noShow` in the prototype |
| `units` | Int(64) | |

CloudKit record type `PracticeGeneration` (record name fixed as `practice-generation`):

| Field | Type | Notes |
| --- | --- | --- |
| `generation` | Int(64) | Copied from the snapshot being uploaded. |
| `contentHash` | String | Hash of the op set. |
| `opCount` | Int(64) | Must match the fetched op records. |

The harness uploads this record only in the restore script. Ordinary creates do not need it. The fetcher still refuses to treat a missing generation, after a zone `deleted` event, as an empty practice.

Local GRDB tables: `appointment_op` (including `predecessor_op_ids`), `ledger_op`, `outbox`, `ck_system_field`, `sync_engine_state`, `quarantine`, `practice_generation`, plus materialized `appointment_view` and `ledger_view` rebuilt by the reducers.

### Reducer fixtures (must pass before any device work)

These run as XCTest (or Swift Testing) against `ScheduleReducer` and `LedgerReducer` with in-memory arrays. No CloudKit.

**Fixture F1, concurrent moves.** Create C for appointment A at 2026-11-18 15:00 `Europe/Amsterdam` for 90 minutes. `C.predecessorOpIds` is empty. Move M1 to 12:00 with predecessors `{C}`. Move M2 to 16:00 with predecessors `{C}` only. M1 is absent from M2's set and M2 is absent from M1's set. Expect one appointment, `conflictHold`, holds on both 12:00–13:30 and 16:00–17:30, conflict lists M1 and M2, confirmed slot nil. The result must be the same if a caller attaches any extra integer to either op. The reducer has no field that can change it.

**Fixture F1b, causal chain.** Same C. Move M12 to 12:00 with predecessors `{C}`. Move M16 to 16:00 with predecessors `{M12}` only. Expect one confirmed appointment at 16:00, no conflict, the same appointment id. M12 remains in the log and is not a hold.

**Fixture F2, concurrent move versus cancel.** C as above. M1 to 12:00 with predecessors `{C}`. Cancel X with predecessors `{C}` only. Expect `conflictHold`, both the 12:00 interval and the 15:00 interval held, appointment id A still present, no second appointment id.

**Fixture F2b, cancel that saw the move.** C, M1 to 12:00 naming C, cancel whose predecessors are `{M1}`. Expect cancelled, no conflict, no hold.

**Fixture F3, identical concurrent moves.** C, M1 to 12:00 naming C, M2 to 12:00 naming C, different op id. Expect one confirmed appointment at 12:00, no conflict.

**Fixture F4, pattern does not rewrite.** Not a full expander. Feed a committed create for 2026-11-18 15:00 whose `patternId` is P, and a separate pattern-revision value passed beside the log (the reducer function takes `committedOps` only). Assert the projection time is still 15:00. The expander test, a second pure function, is given a new revision "standing time 12:00" and the committed set {2026-11-18} and must propose 12:00 only for a later Wednesday, not for 2026-11-18.

**Fixture F5, duplicate debit.** Two ledger ops, key `appt:A:reason:attended`, units 1. Expect applied count 1, balance contribution −1, one id suppressed.

**Fixture F6, attended versus no-show.** Two keys, `attended` and `noShow`, units 1. Expect applied count 0, one ledger conflict, balance contribution 0.

**Fixture F7, DST.** This fixture must be able to fail. It is not satisfied by formatting the stored civil fields back to themselves.

- A weekly 15:00 `Europe/Amsterdam` occurrence on Wednesday 2026-03-25 and on Wednesday 2026-04-01 both format as 15:00 in that zone. 2026-03-29 is the spring-forward (02:00 CET becomes 03:00 CEST), so those two Wednesdays are on opposite sides of it. An implementation that stores 2026-03-25 15:00 as a UTC instant and adds seven days lands on 16:00 CEST on 2026-04-01 and fails.
- Writing 02:30 on 2026-03-29 `Europe/Amsterdam` is the validation error. That civil time does not exist. `commit` does not store an op.
- 2026-11-01 01:30 `America/New_York` is the first of the two occurrences that day: offset −04:00 (EDT). The overlap interval's absolute start is 05:30 UTC, not 06:30 UTC. There is no disambiguation field that could select the second occurrence.

**Fixture F8, one generated occurrence.** `AppointmentID.generated(pattern:P, date:2026-11-18)` is pure and stable across two calls. `makeGenerated` with that id, key `pattern:<P>:date:2026-11-18`, and the same civil time, duration, client, and pattern, called twice with different `opId`s, reduces to one appointment and no conflict. `makeGenerated` with that same key and a random `appointmentId` returns nil and does not enter the reducer. A reducer input that smuggles in the illegal random id is quarantined and still does not project a second confirmed row. Two manual creates with different random ids at the same clock time stay two appointments.

**Fixture F9, appointment conflict plus attendance.** Create C. Concurrent moves to 12:00 and 16:00, each naming only C. Two ledger ops with the same `appt:<id>:reason:attended` key and units 1. The schedule projection is `conflictHold`. The ledger balance contribution is −1 and the attendance outcome stays attended. A schedule `resolve` whose predecessors include both moves, choosing 16:00, leaves one confirmed appointment at 16:00. The ledger projection is unchanged: balance −1, attendance still attended, the duplicate debit still suppressed. The resolve must not delete, rewrite, or suppress a ledger op.

**Fixture F10, appointment resolve must not clear a ledger conflict.** Create C. Concurrent move to 12:00 and cancel, each naming only C. One attended ledger op and one no-show ledger op. Schedule is `conflictHold`. Ledger balance contribution is 0 and a ledger conflict is visible. A schedule resolve that chooses the move leaves that ledger conflict and balance 0. A ledger resolve that chooses attended, while the schedule conflict is still open, applies −1 and leaves the schedule `conflictHold`. Neither resolve settles the other log.

**Fixture F11, reconnect after a finished restore, no deletion event.** Pure function, no CloudKit import. Accepted generation is 1. The remote fetch is a complete generation 2 whose op set is S0. The local log contains S0 plus an unsent move and an unsent attendance authored against generation 1. `sawZoneDeletion` is false. The result quarantines the unsent move and the unsent attendance, adopts generation 2, and sends nothing. The same inputs with `sawZoneDeletion` true return the same action. A second call where generation 2 is missing or the hash does not match returns wait, sends nothing, and does not replace the practice with an empty set. A call with no accepted generation and no remote generation is first launch and may send.

If F1, F1b, F2, F5, F6, F8, F9, F10, or F11 fail, do not start the CloudKit harness. F7 must also pass before the harness, because the domain package owns the clock. An F7 failure rejects the time helper. It does not, by itself, reject `CKSyncEngine`.

### Device script

Same Apple ID. Fake label "Stefan" only.

1. **Create and sync.** Mac creates appointment A at 2026-11-18 15:00 for 90 minutes. Wait until the phone shows the same `appointmentId` and time. Pattern storage is not in the prototype; the harness shows "pattern not modified" as a static line so the tester does not confuse the row with a recurring rule.
2. **Move from the phone.** The phone has already fetched the create, so the move's `predecessorOpIds` contain that create and nothing else. Phone moves A to 12:00. The Mac app may be quit. Mac, after sync, shows 12:00, the same id, and no conflict. This is fixture F1b's shape, not fixture F1.
3. **Offline conflict.** Enable airplane mode on both after step 2. Mac moves A to 16:00. Phone cancels A. Each new op's predecessors include the create and the 12:00 move, and neither includes the other device's new op. Disable airplane mode. Both must reach the concurrent move-versus-cancel projection: one conflict, A still listed, holds on 12:00 and on 16:00, neither a silent cancel nor a silent 16:00 confirmed booking. Then resolve on the Mac with a resolve op whose predecessors include both of those ops, choosing the move. Both devices must show 16:00 confirmed and an empty conflict list.
4. **Offline double debit.** New appointment B, synced. Airplane mode. Both mark B attended. Reconnect. Balance contribution for B is −1, not −2. The suppressed op is visible in the harness.
5. **Offline contradictory debit.** New appointment C. Airplane mode. Mac marks attended, phone marks no-show. Reconnect. Balance contribution 0 and a visible ledger conflict.
6. **Interruption.** Create appointment D. Kill the sending app during `syncing` (or cut the network after the local commit and before `caughtUp`). Relaunch and sync. Exactly one D. One record name. No duplicate row.
7. **Reinstall.** Delete the phone app. Reinstall. Sign in to the same iCloud account. A previously synced appointment reappears from the zone. An op that was only in the outbox and never sent must not reappear; the script should use an appointment the harness had already shown as `caughtUp`.
8. **Sign-out with empty outbox.** Sign out of iCloud on the phone. The harness hides the practice. Sign back in. Data returns. It must not duplicate.
9. **Sign-out with a pending op.** Airplane mode, create an appointment, then attempt sign-out (or the harness's "simulate sign-out" if a real sign-out would block the test account). The harness refuses to discard until the tester taps Discard or Export. After Discard, the op is gone locally and must not appear on the Mac. This step is allowed to use a test double of the account event if signing out of the real Apple ID is too disruptive, but then step 8 must still be a real sign-out.
10. **Schema add.** Ship a second build that adds optional `note: String` on `AppointmentOp`. Old phone, new Mac: create on the new Mac with a note; the old phone still shows the appointment and does not crash; the note is absent there. New phone, old Mac: create on the old Mac; the new phone shows the appointment and an empty note. Do not delete or rename a field. Do not promote the schema.
11. **Restore.** Run the [Phase A fixed-zone restore procedure](#historical-phase-a-fixed-zone-restore-procedure), including the airplane-mode gap and the `zoneNotFound` test double. Pass condition as written there.
12. **Reconnect after restore, no deletion event.** The phone is offline with an unsent move and an unsent attendance, both authored against the pre-restore generation. The Mac finishes the restore, including the generation acknowledgement, while the phone is offline. The phone reconnects. The test delivers the completed generation and S0 and does not deliver a zone-deletion event. The phone shows S0. The unsent move and unsent attendance are in quarantine only. They are not uploaded. The balance matches S0. This is fixture F11 on a device. Passing step 11 is not enough for this step.
13. **Appointment conflict and attendance together.** Offline, one device moves an appointment and the other records attendance, or one records attended and the other records no-show while the times also conflict. After sync, resolve the appointment conflict. Attendance and the balance stay as the ledger reducer had them before that resolve. Resolve the ledger conflict on its own and the appointment conflict stays. This is fixtures F9 and F10 on a device.

### Pass/fail gates that reject the stack

The Phase A plan treated any of these outcomes as architecture rejection criteria:

1. F1, F1b, F2, or F8 cannot be implemented as a pure function with no CloudKit import. A reducer that conflicts on every second move, or that lets a numeric counter choose 16:00, fails F1b or F1. A generated occurrence that can become two `AppointmentID`s fails F8.
2. On real devices, the move/cancel script drops appointment A, yields two confirmed appointments for A, or shows another client able to take a held slot (the harness can attempt a second create at 12:00 and must be refused or flagged overlap).
3. The double-debit script applies two units for one idempotency key.
4. Restore brings the post-snapshot move back, duplicates ledger ops, or the second device merges its quarantined ops into the restored zone without a user action. The same gate fails if that device's `zoneNotFound` handler recreates the zone from the quarantined log, or if an empty or partial fetch while `restorePending` replaces the practice. The generation record is what tells the fetcher the upload is finished. Copying the WWDC23 sample's unconditional recreate-and-resend branch fails this gate even when the happy-path screen looks right.
5. Adding optional `note` breaks fetch or send on the older build.
6. Account switch or sign-in to a second Apple ID (use a second test Apple ID if available) uploads the first account's ops into the second account's zone.
7. The implementation stores the appointment as one mutable `CKRecord` whose fields are merged on conflict, instead of appending ops. That implementation fails the gate even if the demo looks right once.
8. A device that reconnects after a completed restore uploads an obsolete unsent op, or adopts the restored practice only when a zone-deletion event was delivered. Fixture F11 and device step 12.
9. Resolving an appointment conflict removes an attendance outcome, changes the balance, or clears a ledger conflict. Resolving a ledger conflict clears an appointment conflict. Fixtures F9 and F10 and device step 13.

The final proof-of-concept report, written after the gates that can be run, includes a maintainability assessment: how much custom sync code there is, whether failures are diagnosable, what can be reused in a later product, and whether the architecture is still appropriate for a solo maintainer. That assessment is part of the recommendation. It is not a tenth pass/fail gate.

A suggested time box, not a product requirement: if gates 1–4 are not demonstrated after about two focused weeks, stop and report which gate failed. Do not fill the time with UI.

The prototype’s schema, container, and harness are disposable. Use the findings to inform product implementation.

## Risks

| # | Risk | Severity | Mitigation |
| --- | --- | --- | --- |
| R1 | A later change stores mutable appointment or balance records and the reducer is bypassed | Critical | Gates 1 and 7. Code review rule: synced tables are append-only. Materialized tables have no sync mapping. |
| R2 | Restore is overwritten by cloud state, an empty fetch, a `zoneNotFound` resend, or an obsolete unsent op from a device that missed the deletion event, or it doubles the ledger | Critical | Generation comparison on reconnect, including when no deletion event arrives. `remove(pendingRecordZoneChanges:)` on the quarantine. Gates 4 and 8. `deleted` is not the only signal, and it does not mean "adopt whatever is in the zone right now." |
| R3 | Sign-out destroys the only copy of an unsent debit, or leaks data to another Apple ID | High | Outbox check. Gate 6. Quarantine file rather than merge. |
| R4 | Production schema promoted too early, with a plaintext field that cannot later be encrypted, or a wrong type that cannot be deleted | High | Separate PoC container. `encryptedValues` on sensitive fields in the first production schema. No promotion during Phase A or during the PoC. |
| R5 | `CKSyncEngine` state lost and a naive re-upload mints new ids | High | Stable op ids. Insert-if-absent. Gate 3's interruption script. |
| R6 | Solo maintainer cannot keep the adapter understandable | Medium | Time box. The adapter's job list in this ADR is the whole job. If the code grows a second merge policy, stop. |
| R7 | User believes sync is instant, edits on the second device against stale state | Medium | Sync states say "saved on this device" unless the server acknowledged the op. Conflicts are conservative (`conflictHold` blocks both slots). |
| R8 | Standard data protection is described to the user as end-to-end encryption | Medium | Copy in the eventual first-run screen must follow the three-row table in this ADR. No such claim in the prototype, because the prototype must not hold real data. |
| R9 | Real client data is read from an unlocked device, or from CloudKit under standard data protection | Medium | No application passphrase, by owner decision on 2026-11-07. Privacy copy must say device protection and the Apple ID do not cover an unlocked device, and that Apple holds CloudKit recovery keys unless the user turns on Advanced Data Protection. |
| R10 | GPL distribution choice blocks iOS App Store shipping after the app is built | Medium for delivery, not for this architecture | Owner deferred the legal choice on 2026-11-07. Source release until a license is chosen. A binary distributed before that choice is a notarized Mac app outside the Mac App Store. No iOS App Store submission until a license is chosen. This is not a legal ruling. |
| R11 | iCloud storage already full on the owner's account | Low at this data size, high if the quota is already used up | `pausedQuota`. Export works offline. Private-database bytes count against the user (Apple `quotaExceeded` and `privateCloudDatabase` docs). |
| R12 | DST or time zone bug moves standing appointments | Medium | Civil date, minutes, IANA id. Fixture F7 compares 2026-03-25 with 2026-04-01 at 15:00 `Europe/Amsterdam`, rejects 02:30 on the spring-forward day, and pins 2026-11-01 01:30 `America/New_York` to the −04:00 occurrence. Not solved by the choice of sync engine. |
| R13 | GRDB license or build changes | Low | Pin the version. Re-read `LICENSE` at the import PR. GRDB is MIT as reviewed on 2026-11-07. SQLCipher is not a dependency. |
| R14 | Apple changes `CKSyncEngine` conflict or zone behavior in a future OS | Medium | The reducer does not depend on the server merging records. Re-run the device script on each OS the project claims to support. Assumption A1 below. |

## Owner decisions

Q1–Q6 were recorded on 2026-11-07. Q7 records the approved production restore amendment.

| # | Decision | Effect on the design |
| --- | --- | --- |
| Q1 | No application passphrase. | SQLCipher is not a dependency of the proof of concept or of the first production gate. Real client data relies on device protection (FileVault on macOS, Data Protection on iOS) and the owner's Apple ID. That does not protect an unlocked device, and it does not protect CloudKit data under standard data protection, where Apple holds the recovery keys. Advanced Data Protection remains the user's optional switch for end-to-end encryption of CloudKit fields marked with `encryptedValues`. A passphrase that also wraps CloudKit was rejected. A later request for that design needs a new ADR. |
| Q2 | The first iPhone release may mark attendance, which can append a ledger debit. | Purchases, refunds, and reports stay on the Mac. The phone uses the same ledger reducer. It does not edit a balance number. |
| Q3 | One practice per Apple ID in the first release. | Production has a stable private control zone and one active data generation at a time. The prototype used `SlotItPoC`. A second practice is out of scope. |
| Q4 | Defer the legal choice. | Develop as a source release. If a binary is distributed before a license is chosen, notarize the Mac app outside the Mac App Store. Do not submit to the iOS App Store until the owner chooses a license. This is not a legal ruling. |
| Q5 | Sign-out with an unsent edit keeps the local op until the owner taps Discard or Export. | Do not follow Apple's `CKSyncEngine` sample when that sample would delete the only copy of an unsent debit. |
| Q6 | Minimum OS is macOS 14 and iOS 17. | This is the `CKSyncEngine` floor. The prototype and the first release use it. |
| Q7 | Restore amendment approved 2026-11-24. | Approves rotating data zones, verified pre-cutover abort, and irreversible cutover with forward recovery. Signed validation is pending and belongs to the signed sync and recovery work. |

Charging unit, confirmation workflow, how far ahead appointments are generated, late-cancel fees, taxes, and template syntax stay deferred to Phase B. They are not settled here. The ledger idempotency rule is settled, because sync is unsafe without it.

## Assumptions

Each one can be shown false. If it is false, the recommendation needs another look.

| # | Assumption | Falsifier |
| --- | --- | --- |
| A1 | As of the CloudKit documentation reviewed on 2026-11-07, `CKSyncEngine` is the bring-your-own-database API on iOS 17+ and macOS 14+, the app must persist engine state, the app must handle `serverRecordChanged`, and the engine itself retries the transient errors listed in that page. | Apple replaces that contract or removes the class on a version SlotIt must support. |
| A2 | SwiftData's CloudKit sync, as documented on 2026-10-27, still has no public callback that can reject a remote merge before it becomes the store's value. `HistoryObserver` (June 2026 notes) observes; it does not veto. | A later Apple API documents a custom merge that can implement `conflictHold` and idempotent debits without racing the mirror. |
| A3 | `NSPersistentCloudKitContainer` still mirrors into the private database and still lacks unique constraints, required relationships, and the Deny rule, and its events still do not include both sides of a domain conflict. | Apple's model guide adds those features, or documents a supported domain-conflict callback that can implement this ADR's table. |
| A4 | One owner, two devices, about 30 clients, tens of edits a day, a few years of history. Scale is not the constraint. | A real deployment with many writers, many sites, or shared staff. The conflict rules assume one professional's two devices, not concurrent staff. |
| A5 | The owner can use an Apple ID with iCloud, and the project can pay for the Apple Developer Program so a container exists. | No paid membership is available. CloudKit private sync then cannot be registered. The stack choice reopens. Local-only Mac use would still be possible and would fail the iPhone acceptance cases. |
| A6 | GRDB remains MIT, as its license file read on 2026-11-07. | The project relicenses to a GPL-incompatible or proprietary-only grant. Pin and re-read at the import PR. |
| A7 | Third-party CloudKit encrypted fields are end-to-end encrypted only when the user enables Advanced Data Protection, matching Apple's iCloud data-security overview dated 2026-01-05. | Apple changes that table. The in-app privacy text would be wrong until updated. |
| A8 | The same person uses both devices, usually one iCloud account. Sharing a practice with a second Apple ID is not required. | A receptionist or second trainer must edit the same practice. That needs the shared database, which this ADR does not design. |
| A9 | The Mac and iPhone can share the Swift domain and use CloudKit. | A demonstrated limitation of the shared domain or sync stack on an Apple target. |
| A10 | Physical devices and a test Apple ID are available for the prototype. Simulator CloudKit behavior is not sufficient for the gates. | No second device. Gates 2–6 cannot pass. Do not waive them. |

## License notes

These are facts for the owner, not a license decision and not legal advice.

**Recommended dependencies.**

| Piece | License as reviewed 2026-11-07 | GPL-3.0-family app |
| --- | --- | --- |
| SlotIt source, once the owner chooses | Unspecified. Brief says likely GPL-3.0-family. | Deferred. See Owner decisions, Q4. |
| GRDB | MIT. Copyright 2015–2025 Gwendal Roué in the repository `LICENSE`. | Compatible. Keep the notice. |
| SQLite, as used by GRDB | Public domain. | Compatible. |
| Apple SwiftUI, CloudKit, CryptoKit, Foundation | System frameworks, not copied into the repo as third-party source. | Not a separate grant the project redistributes. |
| `CKSyncEngine` sample ideas | Apple sample code has its own terms. Do not vendor the sample into the app. | Write the adapter. |

No GPL dependency is required by the recommended stack. The license question is about SlotIt's own license and the stores, not about GRDB forcing a license.

**GPL-3.0-only versus GPL-3.0-or-later.** "Only" locks the grant to the GPLv3 text. "Or later" lets a recipient use a later GPL version if the Free Software Foundation publishes one. The FSF's FAQ entry "Version 3 or any later version" explains why they prefer the "or later" form: a future license can be adopted without tracking down every copyright holder. That does not, by itself, make today's iOS distribution fine.

**App Store and notarization.** The constraint is real and unsettled. It is not a reason to pick a different persistence stack.

- GPLv2 section 6, as the FSF stated in 2010 regarding the App Store usage rules, forbids additional restrictions on the rights the license grants. Ars Technica's report of that statement (2010-05-27, quoting FSF licensing engineer Brett Smith) records the FSF's position that App Store usage rules were such restrictions. Apple removed VLC and GNU Go from the store in that period rather than change the store terms. The FSF news pages from 2010 did not load during this review (fetch failed on 2026-11-07); the GPL text and the contemporary FSF position as quoted by that article are the sources used here.
- GPLv3 section 6 requires Installation Information when object code is conveyed in a User Product: enough information that a modified build keeps working. The FSF FAQ entries on tivoization, two-party tivoization, remote attestation, and installation information (reviewed 2026-11-07) describe that requirement. An iPhone will not run a user-modified binary that Apple has not signed, except where regional alternative distribution applies, and that path still goes through Apple notarization. Whether that arrangement violates GPLv3 for a given app is a legal question. This ADR does not answer it.
- Apple's Developer Program License Agreement, as surfaced on Apple's terms page (page metadata seen as updated 2026-11-06), defines FOSS to include the GNU GPL. The excerpts reviewed do not contain an Apple rule of the form "GPL apps are forbidden." This review did not read the agreement in full.
- Many GPL-licensed apps have been observed on the store over the years. Presence on the store is not a statement from the FSF that the terms are compatible, and it is not a ruling.
- macOS distribution outside the Mac App Store, with the source available, does not use the iOS App Store usage rules. Notarization is a check Apple performs on Developer ID builds. It is not the same legal object as the iOS store. A paid Developer Program membership is still required for the CloudKit container (Apple, "Enabling CloudKit in Your App") and is priced at 99 USD per membership year on Apple's membership details page.

**Distribution until a license is chosen.** Owner decision, 2026-11-07: defer the legal choice. Develop as a source release. If a binary is distributed before a license is chosen, notarize the Mac app outside the Mac App Store. Do not submit to the iOS App Store until the owner chooses a license. This is not a legal ruling, and it does not encode a license into the sync design. The facts above are why the choice stays deferred. They are not a conclusion that the App Store is allowed or forbidden.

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

## Historical PR plan

This is the original sequence for reference. Use [status](status.md) for the
current slice and the [working agreement](../AGENTS.md) for approval.

### Unblocked after ADR approval: disposable proof of concept

**PR 1 — Domain reducers and conflict fixtures**

- Components: `Packages/SlotItPoCDomain` (new). No app target.
- Depends on: nothing.
- Description: `ScheduleReducer`, `LedgerReducer`, `makeGenerated`, the civil-time helper, generation adoption, and the `zoneNotFound` decision. Fixtures F1, F1b, F2, F2b, F3, F4, F5, F6, F7, F8, F9, F10, and F11. Tests run with no UI and no CloudKit import. Reject the PR if a test needs a simulator, if F1b conflicts, if F1 does not conflict, if F8 can project two appointments for one pattern key, if F9 or F10 let a schedule resolve change the ledger, or if F11 sends an unsent op when the deletion event is absent.

**PR 2 — Local GRDB log, outbox, and materialized views**

- Components: `Packages/SlotItPoCStore` (new).
- Depends on: PR 1.
- Description: SQLite tables, including `predecessor_op_ids`, migration `v1`, commit transaction that writes the op and the outbox, rebuild of views by calling the reducers. `commit` refuses a resolve whose predecessors omit a side, and refuses 02:30 on 2026-03-29 `Europe/Amsterdam`. An in-memory or temporary-file test replays F1, F1b, F2, F5, F6, and F8 through the store. No CloudKit.

**PR 3 — Additive local migration**

- Components: `SlotItPoCStore` migration `v2` (optional `note` column and `payloadJSON`).
- Depends on: PR 2.
- Description: A database created at `v1` migrates forward. Round-trip test: a row with an unknown JSON key survives a read and write. This is the local half of device script step 10.

**PR 4 — CKSyncEngine adapter and Mac debug harness**

- Components: `Packages/SlotItPoCSync`, `Apps/SlotItPoCMac` (list and buttons only), entitlements, development container.
- Depends on: PR 2.
- Description: Zone `SlotItPoC`, send and fetch, state serialization, account status, quota and network states shown as text. Immutable records only. `serverRecordChanged` quarantines. No production UI.

**PR 5 — iOS debug harness**

- Components: `Apps/SlotItPoCIOS`.
- Depends on: PR 4.
- Description: The same store and adapter. Buttons for create, move, cancel, attended, no-show. Sync state text. No file opening. Device script steps 1 and 2.

**PR 6 — Offline conflict and ledger device tests**

- Components: harness buttons if a step cannot be reached; otherwise a written test script in the PR description, executed on two devices, with results pasted in the PR.
- Depends on: PR 5.
- Description: Device script steps 3, 4, 5, 6, and 13. This PR fails if gate 2, 3, or 9 fails. No product code to "work around" a failed gate.

**PR 7 — Reinstall, sign-out, second account**

- Components: `SlotItPoCSync` account handling, harness discard/export prompt.
- Depends on: PR 6.
- Description: Device script steps 7, 8, and 9, plus gate 6 if a second Apple ID is available. Documents the deviation from Apple's sample when the outbox is non-empty.

**PR 8 — Schema-add device test**

- Components: a second test build of the harness with optional `note`.
- Depends on: PR 4. Can proceed in parallel with PR 6 once PR 4 has synced once.
- Description: Device script step 10. Development schema only.

**PR 9 — Zone-reset restore**

- Components: `BackupCoordinator` inside the Mac harness, plus the phone's reaction to zone reason `deleted`.
- Depends on: PR 6.
- Description: Device script steps 11 and 12. Snapshot JSON includes `generation` and `contentHash`. The Mac uploads `PracticeGeneration` last. The phone stays offline until that save is acknowledged, quarantines M, and removes those pending record-zone changes. Step 12 reconnects a device that missed the deletion event and still holds unsent ops; generation comparison quarantines them. A pure test feeds `zoneNotFound` with and without `CKErrorUserDidResetEncryptedDataKey`. Gates 4 and 8. Not iCloud Drive sync of the live file.

**PR 10 — PoC findings, then stop**

- Components: a short note in the repository, not a product feature. Only if the owner wants the results recorded beside the prototype.
- Depends on: PR 6 through PR 9.
- Description: Record which gates passed or failed, and a recommendation to delete or keep the prototype. Do not merge the prototype modules into a production target in this PR.

### Original proposed production sequence

**PR 11 — Production domain package.** New `SlotItDomain`, informed by the prototype but not a rename of it. Recurrence expander and the Phase B charging rule. Depends on Phase B approval and on PR 10's gate results.

**PR 12 — Production local store and migrations.** New schema and `encryptedValues` mapping. No SQLCipher. Depends on PR 11. No CloudKit promotion in this PR.

**PR 13 — Production sync adapter and new container.** Stable control zone, rotating data zones, account and quota states, and the approved restore protocol. Depends on PR 12. Validate signed restore and account behavior in development before advancing the sync milestone. Schema promotion requires separate approval.

**PR 14 — Mac client and appointment editing.** Day view and manual edits writing ops. Depends on PR 13. Reviewable against acceptance cases 1, 5, 7, and 16 from the brief, once those cases are specified in Phase B.

**PR 15 — Ledger entry on the Mac.** Purchases and attendance using `LedgerReducer` only. Depends on PR 11 and PR 13. Reviewable against the double-debit rule.

**PR 16 — iPhone companion.** Day list, move, add, cancel, and attendance that can append a ledger debit. Purchases, refunds, and reports stay on the Mac. Desktop-file rows are not buttons. Depends on PR 13 and PR 14.

**PR 17 — Backup and restore UI.** Export, Replace, pre-cutover abort, and forward recovery after Cutover. Repeat the signed restore cases through the product UI. Depends on PR 13.

**PR 18 — Privacy copy for real data.** In-app explanation of what device protection and the Apple ID do not cover (an unlocked device, and CloudKit under standard data protection), the Advanced Data Protection switch, and the GRDB license notice. No SQLCipher gate and no passphrase. Depends on PR 12.

No pull request in this plan implements suggestions, reports, mail, or a second platform. Those wait for a later plan.
