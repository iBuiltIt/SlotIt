import Foundation
import GRDB
import SlotItDomain

public struct ClientFileLocation: Equatable, Sendable {
    public let url: URL
    public let bookmark: Data?

    public init(url: URL, bookmark: Data? = nil) {
        self.url = url
        self.bookmark = bookmark
    }
}

public struct ClientProfileSnapshot: Equatable, Sendable {
    public let profile: ClientProfile
    public let fileLocations: [UUID: ClientFileLocation]
    let rawDetails: Data
    let authoredRevisionID: UUID?

    init(profile: ClientProfile, fileLocations: [UUID: ClientFileLocation], rawDetails: Data, authoredRevisionID: UUID? = nil) {
        self.profile = profile
        self.fileLocations = fileLocations
        self.rawDetails = rawDetails
        self.authoredRevisionID = authoredRevisionID
    }
}

public struct StandingCalendar: Sendable {
    /// A missing clock time stays unblocked so the calendar can offer a new time.
    public let unblocked: [StandingVisit]
    public let blocked: [StandingVisit]
    public let trainerBlocks: [TrainerBlock]
    public let bookingStates: [BookingState]
    public let repeatingBookingIDs: Set<UUID>
}

public enum PracticeOpenError: Error {
    case newerPractice
}

public final class PracticeStore {
    let db: DatabaseQueue
    let databaseURL: URL?
    let projectionCache: PracticeReadCache?
    let now: () -> Date
    public internal(set) var timeZone: TimeZone

    public convenience init(url: URL, initialTimeZone: TimeZone = .current, now: @escaping () -> Date = Date.init) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let unlock = try MigrationBackups.lockDirectory(for: url)
        defer { unlock() }
        if FileManager.default.fileExists(atPath: url.path) {
            var config = Configuration()
            config.readonly = true
            // A standalone SQLite backup can have a WAL-mode header without
            // sidecars. Under the open lock a closed practice can be inspected
            // as immutable. A live practice must read its committed journal.
            let standalone = ["-wal", "-journal"].allSatisfy {
                !FileManager.default.fileExists(atPath: url.path + $0)
            }
            let path = standalone ? URL(fileURLWithPath: url.path).absoluteString + "?immutable=1" : url.path
            let reader = try DatabaseQueue(path: path, configuration: config)
            if try reader.read(Self.migrator.hasBeenSuperseded) { throw PracticeOpenError.newerPractice }
        }
        try self.init(queue: DatabaseQueue(path: url.path), url: url, initialTimeZone: initialTimeZone, now: now)
        try db.inDatabase(PracticeReplacementWriters.protect)
        #if os(iOS)
        let files = FileManager.default
        let protection: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        for suffix in ["", "-wal", "-shm", "-journal"] where files.fileExists(atPath: url.path + suffix) {
            try files.setAttributes(protection, ofItemAtPath: url.path + suffix)
        }
        #endif
    }

    init(reading url: URL, now: @escaping @Sendable () -> Date) throws {
        var config = Configuration()
        config.readonly = true
        db = try DatabaseQueue(path: url.path, configuration: config)
        databaseURL = url
        self.now = now
        projectionCache = PracticeReadCache()
        let zoneID = try db.read { db in
            guard try !Self.migrator.hasBeenSuperseded(db) else { throw PracticeOpenError.newerPractice }
            return try String.fetchOne(db, sql: "SELECT time_zone FROM practice WHERE id = 1")
        }
        guard let zoneID, let zone = TimeZone(identifier: zoneID) else { throw ScheduleError.invalidTime }
        timeZone = zone
    }

    convenience init(inMemoryWith zone: TimeZone, now: @escaping () -> Date) throws {
        try self.init(queue: DatabaseQueue(), url: nil, initialTimeZone: zone, now: now)
    }

    private init(queue: DatabaseQueue, url: URL?, initialTimeZone: TimeZone, now: @escaping () -> Date) throws {
        self.now = now
        projectionCache = nil
        db = queue
        databaseURL = url
        try db.inDatabase { db in
            if try Self.migrator.hasBeenSuperseded(db) { throw PracticeOpenError.newerPractice }
            try db.execute(sql: "PRAGMA journal_mode = WAL")
        }

        if let url {
            let pending = try queue.read { db -> String? in
                guard try db.tableExists("practice") else { return nil }
                let applied = try Self.migrator.appliedIdentifiers(db)
                return Self.migrator.migrations.first { !applied.contains($0) }
            }
            let backups = MigrationBackups(database: url, migrations: Self.migrator.migrations)
            try backups.prepare(queue, before: pending)
        }
        try Self.migrator.migrate(queue)
        let zoneID = try db.write { db in
            try db.execute(
                sql: "INSERT INTO practice VALUES (1, ?) ON CONFLICT(id) DO NOTHING",
                arguments: [initialTimeZone.identifier]
            )
            return try String.fetchOne(db, sql: "SELECT time_zone FROM practice WHERE id = 1")
        }
        guard let zoneID, let zone = TimeZone(identifier: zoneID) else { throw ScheduleError.invalidTime }
        timeZone = zone
        try db.write { db in
            guard try !PracticeBookingSync.areWritesPaused(in: db) else { return }
            do {
                try PracticeDataRecords.assignUnassignedPricePlans(to: sessionPricing(in: db).settings.defaultPlanID, in: db)
            } catch AttendanceError.billingTermsNeedReview {
                // Leave profiles available while the pricing conflict is waiting for review.
            }
        }
    }

    private static let migrator: DatabaseMigrator = {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("first-calendar") { db in
            try db.execute(sql: """
                CREATE TABLE practice (id INTEGER PRIMARY KEY CHECK (id = 1), time_zone TEXT NOT NULL);
                CREATE TABLE client_revision (
                    id TEXT PRIMARY KEY NOT NULL,
                    client_id TEXT NOT NULL UNIQUE,
                    name TEXT NOT NULL
                );
                CREATE TABLE appointment_op (
                    id TEXT PRIMARY KEY NOT NULL,
                    appointment_id TEXT NOT NULL,
                    client_id TEXT NOT NULL REFERENCES client_revision(client_id),
                    predecessor_id TEXT UNIQUE REFERENCES appointment_op(id),
                    civil_date TEXT NOT NULL,
                    minute_of_day INTEGER NOT NULL,
                    time_zone TEXT NOT NULL,
                    duration INTEGER NOT NULL,
                    created_at REAL NOT NULL
                );
                CREATE INDEX appointment_history ON appointment_op(appointment_id);
                """)
        }
        migrator.registerMigration("standing-appointments") { db in
            try db.execute(sql: """
                CREATE TABLE standing_slot (
                    id TEXT PRIMARY KEY NOT NULL,
                    client_id TEXT NOT NULL REFERENCES client_revision(client_id),
                    first_date TEXT NOT NULL,
                    minute_of_day INTEGER NOT NULL,
                    duration INTEGER NOT NULL
                );
                ALTER TABLE appointment_op ADD COLUMN standing_id TEXT REFERENCES standing_slot(id);
                ALTER TABLE appointment_op ADD COLUMN occurrence_date TEXT;
                CREATE UNIQUE INDEX standing_occurrence ON appointment_op(standing_id, occurrence_date);
                """)
        }
        migrator.registerMigration("appointment-outbox") { db in
            try db.execute(sql: """
                CREATE TABLE appointment_outbox (
                    op_id TEXT PRIMARY KEY NOT NULL REFERENCES appointment_op(id)
                );
                INSERT INTO appointment_outbox SELECT id FROM appointment_op;
                """)
        }
        migrator.registerMigration("client-schedule-records", migrate: ClientScheduleRecords.migrate)
        migrator.registerMigration("trainer-block-records", migrate: TrainerBlockRecords.migrate)
        migrator.registerMigration(PracticeDataRecords.migration, migrate: PracticeDataRecords.migrate)
        migrator.registerMigration(BookingRecords.migration, migrate: BookingRecords.migrate)
        migrator.registerMigration(LedgerRecords.migration, migrate: LedgerRecords.migrate)
        let bookmarkMigration = "client-file-bookmarks"
        migrator.registerMigration(bookmarkMigration) { db in
            try db.execute(sql: "ALTER TABLE client_file_location ADD COLUMN bookmark BLOB")
        }
        migrator.registerMigration(GroupRecords.migration, migrate: GroupRecords.migrate)
        migrator.registerMigration(GroupRecords.membershipMigration, migrate: GroupRecords.migrateMembership)
        migrator.registerMigration(GroupRecords.rosterMigration, migrate: GroupRecords.migrateRosters)
        migrator.registerMigration(GroupRecords.handoverMigration, migrate: GroupRecords.migrateScheduleHandover)
        let standingEndMigration = "standing-slot-end"
        migrator.registerMigration(standingEndMigration) { db in
            try db.execute(sql: """
                CREATE TABLE standing_slot_end (
                    id TEXT PRIMARY KEY NOT NULL,
                    standing_id TEXT NOT NULL REFERENCES standing_slot(id),
                    effective_date TEXT NOT NULL,
                    UNIQUE (standing_id, effective_date)
                );
                CREATE TABLE standing_slot_end_outbox (
                    op_id TEXT PRIMARY KEY NOT NULL REFERENCES standing_slot_end(id)
                );
                """)
        }
        migrator.registerMigration(StandingRevisions.migration, migrate: StandingRevisions.migrate)
        migrator.registerMigration(StandingDeletions.migration, migrate: StandingDeletions.migrate)
        migrator.registerMigration(ScheduledDropIns.migration, migrate: ScheduledDropIns.migrate)
        migrator.registerMigration(ScheduledDropIns.skipMigration, migrate: ScheduledDropIns.migrateSkips)
        migrator.registerMigration(PlannedAttendeeRecords.migration, migrate: PlannedAttendeeRecords.migrate)
        migrator.registerMigration(PlannedAttendeeRecords.dropInMigration, migrate: PlannedAttendeeRecords.migrateDropIns)
        migrator.registerMigration(ScheduledDropIns.editMigration, migrate: ScheduledDropIns.migrateEdits)
        migrator.registerMigration(PlannedAttendeeRecords.removalMigration, migrate: PlannedAttendeeRecords.migrateRemovals)
        migrator.registerMigration(PracticePlannedAttendeeSync.migration, migrate: PracticePlannedAttendeeSync.migrate)
        migrator.registerMigration(PracticePlannedAttendeeSync.choiceMigration, migrate: PracticePlannedAttendeeSync.migrateChoices)
        migrator.registerMigration(ScheduledDropIns.billingMigration, migrate: ScheduledDropIns.migrateBilling)
        migrator.registerMigration(ScheduledDropIns.soloMigration, foreignKeyChecks: .deferred, migrate: ScheduledDropIns.migrateSolo)
        let standingRecurrenceMigration = "standing-recurrence"
        migrator.registerMigration(standingRecurrenceMigration) { db in
            try db.execute(sql: """
                ALTER TABLE standing_slot ADD COLUMN recurrence TEXT NOT NULL DEFAULT 'weekly'
                    CHECK (recurrence IN ('daily', 'weekdays', 'weekends', 'weekly', 'everyOtherWeek',
                                          'monthlyDate', 'monthlyWeekday', 'everyThreeMonths', 'everySixMonths', 'yearly')
                           OR recurrence GLOB 'customWeekly:*');
                ALTER TABLE standing_slot_revision ADD COLUMN first_cycle_index INTEGER
                    CHECK (first_cycle_index IS NULL OR first_cycle_index >= 0);
                CREATE TABLE personal_standing_slot_outbox (
                    standing_id TEXT PRIMARY KEY NOT NULL REFERENCES standing_slot(id)
                );
                """)
        }
        migrator.registerMigration(ScheduledDropIns.historyMigration, migrate: ScheduledDropIns.migrateHistory)
        migrator.registerMigration(StandingEditOperations.migration, migrate: StandingEditOperations.migrate)
        migrator.registerMigration(PracticeStandingCommandSync.migration, migrate: PracticeStandingCommandSync.migrate)
        migrator.registerMigration(GroupRecords.ownershipMigration, migrate: GroupRecords.migrateOwnership)
        migrator.registerMigration(SessionAttentionRecords.migration, migrate: SessionAttentionRecords.migrate)
        migrator.registerMigration("trainer-block-rules", migrate: TrainerBlockRecords.migrateRules)
        migrator.registerMigration(SessionNoteRecords.migration, migrate: SessionNoteRecords.migrate)
        migrator.registerMigration("practice-backup-identity") { db in
            try db.execute(sql: """
                CREATE TABLE backup_state (
                    id INTEGER PRIMARY KEY CHECK (id = 1), practice_id TEXT NOT NULL, verified_at REAL
                )
                """)
            try db.execute(sql: "INSERT INTO backup_state VALUES (1, ?, NULL)", arguments: [UUID()])
        }
        migrator.registerMigration("profile-and-attendee-heads", migrate: RevisionStream.migrate)
        migrator.registerMigration("scheduled-drop-in-stop-identities", migrate: ScheduledDropIns.migrateStopIDs)
        migrator.registerMigration(PracticeSyncLocalStore.migration, migrate: PracticeSyncLocalStore.migrate)
        migrator.registerMigration(LocalPracticeDrafts.migration, migrate: LocalPracticeDrafts.migrate)
        migrator.registerMigration(PracticeBookingSync.migration, migrate: PracticeBookingSync.migrate)
        migrator.registerMigration(LocalPracticeRegistration.migration, migrate: LocalPracticeRegistration.migrate)
        migrator.registerMigration(PracticeProfileSyncOutbox.migration, migrate: PracticeProfileSyncOutbox.migrate)
        migrator.registerMigration(PracticeSessionNoteSyncOutbox.migration, migrate: PracticeSessionNoteSyncOutbox.migrate)
        migrator.registerMigration(PracticeSessionAttentionSyncOutbox.migration, migrate: PracticeSessionAttentionSyncOutbox.migrate)
        migrator.registerMigration(PracticeObsoletePendingInventory.migration, migrate: PracticeObsoletePendingInventory.migrate)
        migrator.registerMigration(PracticeReplacementWriters.migration, migrate: PracticeReplacementWriters.migrate)
        migrator.registerMigration(PracticeWeeklyScheduleSyncOutbox.migration, migrate: PracticeWeeklyScheduleSyncOutbox.migrate)
        migrator.registerMigration(PracticeWeeklyScheduleSyncRevision.migration, migrate: PracticeWeeklyScheduleSyncRevision.migrate)
        migrator.registerMigration(PracticeInitiatingReplacementHoldRecords.migration, migrate: PracticeInitiatingReplacementHoldRecords.migrate)
        migrator.registerMigration(PracticeLedgerSyncOutbox.migration, migrate: PracticeLedgerSyncOutbox.migrate)
        migrator.registerMigration(PracticeClientAbsenceSync.migration, migrate: PracticeClientAbsenceSync.migrate)
        migrator.registerMigration(PracticeBookingSyncEngineState.replayBlockMigration,
                                    migrate: PracticeBookingSyncEngineState.migrateReplayBlock)
        migrator.registerMigration(LocalPracticeRegistration.phoneDevelopmentMigration,
                                    migrate: LocalPracticeRegistration.migratePhoneDevelopmentSetup)
        migrator.registerMigration(PracticeBlackoutSync.migration, foreignKeyChecks: .deferred,
                                    migrate: PracticeBlackoutSync.migrate)
        migrator.registerMigration(PracticeBlackoutSync.commandMigration, migrate: PracticeBlackoutSync.migrateCommands)
        migrator.registerMigration(PracticeSessionNoteResolutionRecords.migration, migrate: PracticeSessionNoteResolutionRecords.migrate)
        migrator.registerMigration(PracticeRecurringStopChoices.migration, migrate: PracticeRecurringStopChoices.migrate)
        migrator.registerMigration(PracticeRecurringBaselineMembership.migration, migrate: PracticeRecurringBaselineMembership.migrate)
        migrator.registerMigration(PracticeRecurringAttendeeOutbox.migration, migrate: PracticeRecurringAttendeeOutbox.migrate)
        migrator.registerMigration(AttendanceMoveRecords.migration, migrate: AttendanceMoveRecords.migrate)
        migrator.registerMigration(AttendanceMoveRecords.sharedClearMigration, migrate: AttendanceMoveRecords.migrateSharedClearWitness)
        migrator.registerMigration(AttendanceMoveClearRecords.migration, migrate: AttendanceMoveClearRecords.migrate)
        migrator.registerMigration(AttendanceSequentialClearRecords.migration, migrate: AttendanceSequentialClearRecords.migrate)
        migrator.registerMigration(PracticeScopedRecurringPlanRootEvidence.migration, migrate: PracticeScopedRecurringPlanRootEvidence.migrate)
        migrator.registerMigration(PracticeSoloAttendanceTypedOutbox.migration, migrate: PracticeSoloAttendanceTypedOutbox.migrate)
        migrator.registerMigration(PracticeBookingWireEvidence.migration, migrate: PracticeBookingWireEvidence.migrate)
        migrator.registerMigration(PracticeDirectPrepaidBaselineMembership.migration,
                                   migrate: PracticeDirectPrepaidBaselineMembership.migrate)
        // Older builds cannot project this ledger fact or its paired release.
        migrator.registerMigration("direct-prepaid-settlement") { _ in }
        migrator.registerMigration(PracticeSoloPrepaidAttendanceWireEvidence.migration,
                                   migrate: PracticeSoloPrepaidAttendanceWireEvidence.migrate)
        migrator.registerMigration(PracticeSoloMixedAttendanceChoiceWireEvidence.migration,
                                   migrate: PracticeSoloMixedAttendanceChoiceWireEvidence.migrate)
        migrator.registerMigration(PracticeSessionPricingChoiceWireEvidence.migration,
                                   migrate: PracticeSessionPricingChoiceWireEvidence.migrate)
        migrator.registerMigration(PracticeSessionPricingChoiceWireEvidence.frontierMigration,
                                   migrate: PracticeSessionPricingChoiceWireEvidence.migrateFrontier)
        migrator.registerMigration(PracticeDirectPrepaidChoiceWireEvidence.migration,
                                   migrate: PracticeDirectPrepaidChoiceWireEvidence.migrate)
        migrator.registerMigration(PracticeAttendanceMoveKeepSync.migration, migrate: PracticeAttendanceMoveKeepSync.migrate)
        migrator.registerMigration(PracticeAttendanceMoveKeepWireEvidence.migration,
                                   migrate: PracticeAttendanceMoveKeepWireEvidence.migrate)
        migrator.registerMigration(PracticeSoloAttendanceClearDelivery.migration, migrate: PracticeSoloAttendanceClearDelivery.migrate)
        migrator.registerMigration(PracticeRecurringScopedPlanRootDelivery.migration, migrate: PracticeRecurringScopedPlanRootDelivery.migrate)
        migrator.registerMigration(ClientProfileConflictRecords.migration, migrate: ClientProfileConflictRecords.migrate)
        migrator.registerMigration(GroupRecords.causalMetadataMigration, foreignKeyChecks: .deferred,
                                   migrate: GroupRecords.migrateCausalMetadata)
        migrator.registerMigration(GroupRecords.disbandEffectsMigration, migrate: GroupRecords.migrateDisbandEffects)
        migrator.registerMigration(GroupRecords.rosterEvidenceMigration, migrate: GroupRecords.migrateRosterEvidence)
        migrator.registerMigration(PracticeAttentionBaselineMembership.migration, migrate: PracticeAttentionBaselineMembership.migrate)
        migrator.registerMigration(SessionAttentionRecords.reviewMigration, migrate: SessionAttentionRecords.migrateReviews)
        migrator.registerMigration(PracticePortableVisitReviews.migration, migrate: PracticePortableVisitReviews.migrate)
        migrator.registerMigration(PracticeGroupOwnerEligibilitySync.migration, migrate: PracticeGroupOwnerEligibilitySync.migrate)
        migrator.registerMigration(PracticeRecurringAttendeeChanges.stopWitnessMigration,
                                   migrate: PracticeRecurringAttendeeChanges.migrateStopWitness)
        migrator.registerMigration(PracticeRecurringAttendeeChanges.compatibleRevisionMigration,
                                   migrate: PracticeRecurringAttendeeChanges.migrateCompatibleRevisions)
        migrator.registerMigration("appointment-repeat-conversion") { db in
            try db.execute(sql: """
                ALTER TABLE standing_slot ADD COLUMN continuing_appointment_id TEXT;
                ALTER TABLE standing_slot_end ADD COLUMN kept_appointment_id TEXT;
                UPDATE standing_slot SET continuing_appointment_id = (
                    SELECT json_extract(json_extract(CAST(envelope AS TEXT), '$.operation.payloadJSON'),
                                        '$.continuingAppointmentID')
                    FROM practice_sync_received WHERE op_id = standing_slot.id AND NOT quarantined
                );
                UPDATE standing_slot_end SET kept_appointment_id = (
                    SELECT json_extract(effect.value, '$.keptAppointmentID')
                    FROM standing_sync_command, json_each(standing_sync_command.payload, '$.ends') effect
                    WHERE json_extract(effect.value, '$.id') = standing_slot_end.id
                      AND json_extract(effect.value, '$.keptAppointmentID') IS NOT NULL
                );
                """)
        }
        return migrator
    }()

    @discardableResult
    public func addClient(name: String) throws -> Client {
        try addClientProfile(name: name).client
    }

    @discardableResult
    public func addClientProfile(name: String, details: ClientDetails = ClientDetails(),
                                 fileLocations: [UUID: ClientFileLocation] = [:],
                                 completingDraft draftID: UUID? = nil) throws -> ClientProfile {
        try validateFileLocations(fileLocations, for: details)
        return try db.write { db in
            var details = details
            if details.soloPricingPlanID == nil {
                details.soloPricingPlanID = try sessionPricing(in: db).settings.defaultPlanID
            }
            let profile = try makeProfile(clientID: UUID(), name: name, details: details)
            try db.execute(sql: "INSERT INTO client_revision (id, client_id, name) VALUES (?, ?, ?)",
                           arguments: [profile.revisionID, profile.client.id, profile.client.name])
            try PracticeDataRecords.append(profile, in: db)
            try saveFileLocations(fileLocations, clientID: profile.client.id, in: db)
            try LocalPracticeDrafts.finish(draftID, kind: .clientProfile, in: db)
            return profile
        }
    }

    public func clientProfile(id: UUID) throws -> ClientProfile {
        try db.read { try PracticeDataRecords.profile(for: id, in: $0) }
    }

    /// Displays settled fields alongside the shared prior values of fields still in review.
    public func clientProfileForDisplay(id: UUID) throws -> ClientProfile {
        try db.read { try PracticeDataRecords.profileForDisplay(for: id, in: $0) }
    }

    public func clientProfiles() throws -> [ClientProfile] {
        try db.read { try clientProfiles(in: $0) }
    }

    func clientProfiles(in db: Database) throws -> [ClientProfile] {
        try Row.fetchAll(db, sql: "SELECT * FROM current_client").map(PracticeDataRecords.profile)
            .sorted { $0.client.name.localizedStandardCompare($1.client.name) == .orderedAscending }
    }

    @discardableResult
    public func updateClientProfile(clientID: UUID, expectedRevisionID: UUID, name: String,
                                    details: ClientDetails, fileLocations: [UUID: ClientFileLocation] = [:]) throws -> ClientProfile {
        let profile = try makeProfile(clientID: clientID, name: name, details: details)
        try validateFileLocations(fileLocations, for: details)
        return try db.write { db in
            let current = try PracticeDataRecords.profile(for: clientID, in: db)
            return try updateClientProfile(profile, current: current, expectedRevisionID: expectedRevisionID,
                                           fileLocations: fileLocations, in: db)
        }
    }

    public func editClientProfile(clientID: UUID, expectedRevisionID: UUID, name: String,
                                  details: ClientDetails, fileLocations: [UUID: ClientFileLocation],
                                  completingDraft draftID: UUID? = nil) throws
        -> (before: ClientProfileSnapshot, after: ClientProfileSnapshot) {
        let profile = try makeProfile(clientID: clientID, name: name, details: details)
        try validateFileLocations(fileLocations, for: details)
        return try db.write { db in
            let current = try PracticeDataRecords.profile(for: clientID, in: db)
            let before = try clientProfileSnapshot(current, in: db)
            let saved = try updateClientProfile(profile, current: current, expectedRevisionID: expectedRevisionID,
                                                fileLocations: fileLocations, in: db)
            try LocalPracticeDrafts.finish(draftID, kind: .clientProfile, in: db)
            return (before, try clientProfileSnapshot(saved, in: db))
        }
    }

    public func restoreClientProfileEdit(_ target: ClientProfileSnapshot, ifCurrent expected: ClientProfileSnapshot,
                                         originalEdit: (before: ClientProfileSnapshot, after: ClientProfileSnapshot)? = nil)
        throws -> ClientProfileSnapshot {
        let clientID = expected.profile.client.id
        guard target.profile.client.id == clientID else { throw ScheduleError.clientProfileChanged }
        return try db.write { db in
            let current = try PracticeDataRecords.profileForDisplay(for: clientID, in: db)
            let currentSnapshot = try clientProfileSnapshot(current, in: db)
            let draft: ClientProfileConflictRecords.ReversalDraft
            if let originalEdit {
                draft = try ClientProfileConflictRecords.reversalDraft(to: target, from: expected, current: currentSnapshot,
                                                                       original: originalEdit, in: db)
            } else {
                guard currentSnapshot == expected else { throw ScheduleError.clientProfileChanged }
                draft = .init(name: target.profile.client.name, details: target.profile.details, raw: target.rawDetails,
                              predecessor: nil, locations: target.fileLocations)
            }
            let profile = try makeProfile(clientID: clientID, name: draft.name, details: draft.details)
            let saved: ClientProfile
            if let parent = draft.predecessor {
                // The other heads retain an unresolved field. This operation reverses the
                // original edit on its authored branch while those exact options remain open.
                let beforeReview = try ClientProfileConflictRecords.review(for: clientID, in: db)
                let prior = try ClientProfileConflictRecords.historicalProfile(for: clientID, at: [parent], in: db)
                let newArchive = profile.details.archivePeriods?.first {
                    $0.restoredFrom == nil && !(prior.details.archivePeriods ?? []).contains($0)
                }
                let witness = try newArchive.map { try GroupOwnerArchiveWitness.capture(clientID, date: $0.archivedFrom, in: db) }
                try PracticeDataRecords.append(profile, replacing: parent, retaining: draft.raw, ownerArchiveWitness: witness,
                                               observing: parent, in: db)
                try ClientProfileConflictRecords.refresh(clientID, validating: [profile.revisionID], in: db)
                let afterReview = try ClientProfileConflictRecords.review(for: clientID, in: db)
                guard beforeReview.fieldReviews.map(\.field) == afterReview.fieldReviews.map(\.field),
                      beforeReview.fieldReviews.map(\.options) == afterReview.fieldReviews.map(\.options),
                      beforeReview.wholeProfileAlternatives.map(\.revisionID) == afterReview.wholeProfileAlternatives.map(\.revisionID)
                else { throw ScheduleError.clientProfileChanged }
                try validateResolvedProfileOwner(clientID, in: db)
                saved = afterReview.profile
            } else {
                saved = try updateClientProfile(profile, current: current, expectedRevisionID: current.revisionID,
                                                fileLocations: [:], retaining: draft.raw, in: db)
            }
            let retainedFiles = Set(saved.details.references.filter { $0.target == .desktopFile }.map(\.id))
            let savedLocations = draft.locations.filter { retainedFiles.contains($0.key) }
            try validateFileLocations(savedLocations, for: saved.details)
            try saveFileLocations(savedLocations, clientID: clientID, in: db)
            for id in currentSnapshot.fileLocations.keys where savedLocations[id] == nil {
                try deleteFileLocation(clientID: clientID, referenceID: id, in: db)
            }
            return try clientProfileSnapshot(saved, authoredRevisionID: draft.predecessor.map { _ in profile.revisionID }, in: db)
        }
    }

    private func updateClientProfile(_ profile: ClientProfile, current: ClientProfile, expectedRevisionID: UUID,
                                     fileLocations: [UUID: ClientFileLocation], retaining rawDetails: Data? = nil,
                                     in db: Database) throws -> ClientProfile {
        let clientID = profile.client.id
        if current.client == profile.client, current.details == profile.details {
            if current.revisionID == expectedRevisionID {
                try saveFileLocations(fileLocations, clientID: clientID, in: db)
            } else {
                for (id, location) in fileLocations {
                    guard try fileLocation(clientID: clientID, referenceID: id, in: db) == location
                    else { throw ScheduleError.clientProfileChanged }
                }
            }
            return current
        }
        guard current.revisionID == expectedRevisionID else { throw ScheduleError.clientProfileChanged }
        let today = AppointmentTime.dayKey(now(), in: StandingSlot.weekCalendar(in: timeZone))
        if current.client.isActive(on: today), !profile.client.isActive(on: today),
           try GroupRecords.groups(in: db).contains(where: { $0.ownerID == clientID }) {
            throw ClientGroupError.transferGroupOwnershipFirst
        }
        let priorPeriods = current.details.archivePeriods ?? []
        let newArchive = profile.details.archivePeriods?.first { $0.restoredFrom == nil && !priorPeriods.contains($0) }
        let archiveWitness = try newArchive.map { try GroupOwnerArchiveWitness.capture(clientID, date: $0.archivedFrom, in: db) }
        try PracticeDataRecords.append(profile, replacing: current.revisionID, retaining: rawDetails,
                                       ownerArchiveWitness: archiveWitness, in: db)
        try saveFileLocations(fileLocations, clientID: clientID, in: db)
        let retainedFiles = Set(profile.details.references.filter { $0.target == .desktopFile }.map(\.id))
        for reference in current.details.references where reference.target == .desktopFile && !retainedFiles.contains(reference.id) {
            try deleteFileLocation(clientID: clientID, referenceID: reference.id, in: db)
        }
        return try PracticeDataRecords.profileForDisplay(for: clientID, in: db)
    }

    private func clientProfileSnapshot(_ profile: ClientProfile, authoredRevisionID: UUID? = nil,
                                       in db: Database) throws -> ClientProfileSnapshot {
        var locations: [UUID: ClientFileLocation] = [:]
        for reference in profile.details.references where reference.target == .desktopFile {
            locations[reference.id] = try fileLocation(clientID: profile.client.id, referenceID: reference.id, in: db)
        }
        guard let raw = try Data.fetchOne(db, sql: "SELECT details FROM current_client WHERE client_id = ?",
                                          arguments: [profile.client.id])
        else { throw ScheduleError.clientUnavailable }
        return ClientProfileSnapshot(profile: profile, fileLocations: locations, rawDetails: raw, authoredRevisionID: authoredRevisionID)
    }

    public func setClientArchived(_ archived: Bool, clientID: UUID, expectedRevisionID: UUID) throws -> ClientProfile {
        try editClientArchive(archived, clientID: clientID, expectedRevisionID: expectedRevisionID).after.profile
    }

    public func editClientArchive(_ archived: Bool, clientID: UUID, expectedRevisionID: UUID) throws
        -> (before: ClientProfileSnapshot, after: ClientProfileSnapshot) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let today = AppointmentTime.dayKey(now(), in: calendar)
        return try db.write { db in
            let current = try PracticeDataRecords.profile(for: clientID, in: db)
            let before = try clientProfileSnapshot(current, in: db)
            guard current.client.isArchived(on: today) != archived else { return (before, before) }
            var details = current.details
            if archived { details.archive(from: today) }
            else { details.restore(from: today) }
            let changed = try makeProfile(clientID: clientID, name: current.client.name, details: details)
            let saved = try updateClientProfile(changed, current: current, expectedRevisionID: expectedRevisionID,
                                                fileLocations: [:], in: db)
            return (before, try clientProfileSnapshot(saved, in: db))
        }
    }

    public func clientFileLocation(clientID: UUID, referenceID: UUID) throws -> URL? {
        try clientFileLocator(clientID: clientID, referenceID: referenceID)?.url
    }

    public func clientFileLocator(clientID: UUID, referenceID: UUID) throws -> ClientFileLocation? {
        try db.read { try fileLocation(clientID: clientID, referenceID: referenceID, in: $0) }
    }

    private func fileLocation(clientID: UUID, referenceID: UUID, in db: Database) throws -> ClientFileLocation? {
        guard let row = try Row.fetchOne(db, sql: "SELECT url, bookmark FROM client_file_location WHERE client_id = ? AND reference_id = ?",
                                         arguments: [clientID, referenceID]),
              let url = URL(string: row["url"]) else { return nil }
        return ClientFileLocation(url: url, bookmark: row["bookmark"])
    }

    private func validateFileLocations(_ locations: [UUID: ClientFileLocation], for details: ClientDetails) throws {
        let fileIDs = Set(details.references.filter { $0.target == .desktopFile }.map(\.id))
        guard locations.allSatisfy({ fileIDs.contains($0.key) && $0.value.url.isFileURL && $0.value.url.path.hasPrefix("/") })
        else { throw ScheduleError.invalidReference }
    }

    private func saveFileLocations(_ locations: [UUID: ClientFileLocation], clientID: UUID, in db: Database) throws {
        for (id, location) in locations {
            try db.execute(sql: """
                INSERT INTO client_file_location (client_id, reference_id, url, bookmark) VALUES (?, ?, ?, ?)
                ON CONFLICT (client_id, reference_id) DO UPDATE SET url = excluded.url, bookmark = excluded.bookmark
                """, arguments: [clientID, id, location.url.absoluteString, location.bookmark])
        }
    }

    private func deleteFileLocation(clientID: UUID, referenceID: UUID, in db: Database) throws {
        try db.execute(sql: "DELETE FROM client_file_location WHERE client_id = ? AND reference_id = ?",
                       arguments: [clientID, referenceID])
    }

    public func setClientFileLocation(_ url: URL?, clientID: UUID, referenceID: UUID) throws {
        guard url.map({ $0.isFileURL && $0.path.hasPrefix("/") }) ?? true else { throw ScheduleError.invalidReference }
        try db.write { db in
            let profile = try PracticeDataRecords.profile(for: clientID, in: db)
            guard profile.details.references.contains(where: { $0.id == referenceID && $0.target == .desktopFile })
            else { throw ScheduleError.invalidReference }
            if let url {
                try saveFileLocations([referenceID: ClientFileLocation(url: url)], clientID: clientID, in: db)
            } else {
                try deleteFileLocation(clientID: clientID, referenceID: referenceID, in: db)
            }
        }
    }

    private func makeProfile(clientID: UUID, name: String, details: ClientDetails) throws -> ClientProfile {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw ScheduleError.missingClientName }
        try details.validate(in: timeZone)
        let client = Client(id: clientID, name: name, activeFrom: details.activeFrom, inactiveFrom: details.inactiveFrom,
                            archivePeriods: details.archivePeriods ?? [], nickname: details.nickname)
        return ClientProfile(client: client, details: details, revisionID: UUID())
    }

    public func practiceHours() throws -> PracticeHours {
        try db.read { try PracticeDataRecords.hours(in: $0) }
    }

    public struct PracticeHoursDay: Equatable, Sendable {
        public let windows: [Range<Int>]
        public let revisions: Set<UUID>
        public let needsReview: Bool
    }

    public func practiceHoursDay(weekday: Int) throws -> PracticeHoursDay {
        guard (1...7).contains(weekday) else { throw ScheduleError.invalidTime }
        return try db.read { try practiceHoursDay(weekday: weekday, in: $0) }
    }

    public func setPracticeHours(weekday: Int, windows: [Range<Int>], expectedRevisions: Set<UUID>? = nil) throws {
        let windows = try PracticeHours(overrides: [weekday: windows]).windows(on: weekday)
        try db.write { db in
            let current = try practiceHoursDay(weekday: weekday, in: db)
            if let expectedRevisions, current.revisions != expectedRevisions || current.needsReview {
                throw PracticeSyncError.headChanged
            }
            guard current.windows != windows else { return }
            try PracticeDataRecords.appendHours(weekday: weekday, windows: windows, in: db)
        }
    }

    private func practiceHoursDay(weekday: Int, in db: Database) throws -> PracticeHoursDay {
        let history = try PracticeWeeklyScheduleSyncHistory(in: db, includesAvailability: false)
        let subject = PracticeWeeklyScheduleSyncSubject.practiceHours(weekday: weekday)
        return PracticeHoursDay(windows: history.windows(for: .practiceHours, of: subject) ?? PracticeHours().windows(on: weekday),
                                revisions: history.heads(for: subject), needsReview: !history.conflicts(for: subject).isEmpty)
    }

    public func clients() throws -> [Client] {
        try db.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM current_client").map(PracticeDataRecords.client)
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }

    public func appointments(for clientID: UUID? = nil) throws -> [Appointment] {
        try db.read { try Self.currentBookings($0, for: clientID, states: bookingStates(in: $0)) }
    }

    @discardableResult
    public func addStandingSlot(clientID: UUID, startingAt time: AppointmentTime,
                                recurrence: StandingRecurrence = .weekly,
                                capture: ((StandingEditReceipt) -> Void)? = nil) throws -> StandingSlot {
        guard time.zone == timeZone else { throw ScheduleError.invalidTime }
        return try writeStandingEdit(capture) { db, capture in
            let client = try Self.client(withID: clientID, in: db)
            let slot = StandingSlot(id: UUID(), client: client, firstTime: time, recurrence: recurrence)
            let before = try standingEditBefore(seriesID: slot.id, capture: capture, in: db)
            try insertStandingSlot(slot, in: db)
            try captureStandingEdit(seriesID: slot.id, effects: [slot.id], before: before, capture: capture, in: db)
            return slot
        }
    }

    public func standingSlots(for clientID: UUID? = nil) throws -> [StandingSlot] {
        try db.read { try standingSlots(in: $0, for: clientID) }
    }

    func insertStandingSlot(_ slot: StandingSlot, in db: Database) throws {
        let time = slot.firstTime
        guard slot.recurrence.acceptsFirstDate(time.start, calendar: StandingSlot.weekCalendar(in: timeZone))
        else { throw ScheduleError.invalidTime }
        try db.execute(sql: """
            INSERT INTO standing_slot (id, client_id, first_date, minute_of_day, duration, group_id, recurrence,
                                       continuing_appointment_id)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """, arguments: [slot.id, slot.client.id, time.civilDate, time.minuteOfDay, time.duration,
                              slot.group?.id, slot.recurrence.rawValue, slot.continuingAppointmentID])
        if slot.group == nil {
            try db.execute(sql: "INSERT INTO personal_standing_slot_outbox VALUES (?)", arguments: [slot.id])
        } else {
            try db.execute(sql: "INSERT INTO client_group_outbox (standing_id) VALUES (?)", arguments: [slot.id])
        }
        try PracticeStandingRootSync.enqueue(slot, in: db)
    }

    @discardableResult
    public func saveClientAbsence(clientID: UUID, firstDate: String, lastDate: String,
                                  id: UUID = UUID()) throws -> ClientAbsenceRecord {
        let absence = try ClientAbsenceRecord(
            id: id, clientID: clientID, firstDate: firstDate, lastDate: lastDate, zone: timeZone
        )
        try appendAbsence(absence, change: .addAbsence(firstDate: firstDate, lastDate: lastDate))
        return absence
    }

    @discardableResult
    public func saveClientAbsence(clientID: UUID, civilDate: String, localMinutes: Range<Int>,
                                  id: UUID = UUID()) throws -> ClientAbsenceRecord {
        let absence = try ClientAbsenceRecord(
            id: id, clientID: clientID, civilDate: civilDate, localMinutes: localMinutes, zone: timeZone
        )
        try appendAbsence(absence, change: .addPartialDayAbsence(civilDate: civilDate, localMinutes: localMinutes))
        return absence
    }

    private func appendAbsence(_ absence: ClientAbsenceRecord, change: ClientScheduleRecords.Change) throws {
        try db.write { db in
            let clientID = absence.absence.clientID
            _ = try Self.client(withID: clientID, in: db)
            try ClientScheduleRecords.append(change, clientID: clientID, id: absence.id, in: db)
        }
    }

    public func withdrawClientAbsence(id: UUID) throws {
        try db.write { db in
            let records = try ClientScheduleRecords(in: db, zone: timeZone)
            guard let record = records.absences[id] else { return }
            try ClientScheduleRecords.append(.withdrawAbsence(id), clientID: record.absence.clientID, in: db)
        }
    }

    public func clientAbsences(for clientID: UUID) throws -> [ClientAbsenceRecord] {
        try db.read { db in
            let records = try ClientScheduleRecords(in: db, zone: timeZone)
            return records.absences.values.filter { $0.absence.clientID == clientID }.sorted {
                let lhs = $0.absence.interval
                let rhs = $1.absence.interval
                return (lhs.lowerBound, lhs.upperBound, $0.id.uuidString) < (rhs.lowerBound, rhs.upperBound, $1.id.uuidString)
            }
        }
    }

    public func setWeeklyAvailability(_ availability: WeeklyAvailability, for clientID: UUID) throws {
        try db.write { db in
            _ = try Self.client(withID: clientID, in: db)
            let records = try ClientScheduleRecords(in: db, zone: timeZone)
            guard records.availability[clientID]?[availability.weekday] != availability else { return }
            let change = ClientScheduleRecords.Change.setAvailability(
                weekday: availability.weekday, window: availability.window, preference: availability.preference
            )
            try ClientScheduleRecords.append(change, clientID: clientID, in: db)
        }
    }

    public func weeklyAvailability(for clientID: UUID) throws -> [WeeklyAvailability] {
        try db.read { db in
            let records = try ClientScheduleRecords(in: db, zone: timeZone)
            return records.availability[clientID]?.values.sorted { $0.weekday < $1.weekday } ?? []
        }
    }

    public func appointmentsNeedingAbsenceReview() throws -> [Appointment] {
        let asOf = now()
        return try db.read { db in
            let records = try ClientScheduleRecords(in: db, zone: timeZone)
            return try Self.currentBookings(db, states: bookingStates(in: db)).filter { appointment in
                appointment.time.end > asOf && records.absences.values.contains { absence in
                    appointment.participantIDs.contains { id in absence.absence.overlaps(clientID: id, time: appointment.time) }
                }
            }
        }
    }

    @discardableResult
    public func saveTrainerBlock(civilDate: String, localMinutes: Range<Int>, id: UUID = UUID()) throws -> TrainerBlock {
        let block = try TrainerBlock(id: id, civilDate: civilDate, localMinutes: localMinutes, zone: timeZone)
        return try db.write { try TrainerBlockRecords.add(block, in: $0) }
    }

    public func withdrawTrainerBlock(id: UUID) throws {
        _ = try db.write { try TrainerBlockRecords.withdraw(id: id, in: $0) }
    }

    public func trainerBlocks() throws -> [TrainerBlock] {
        try db.read { try TrainerBlockRecords.active(in: $0, zone: timeZone) }
    }

    public func appointmentsNeedingTrainerBlockReview() throws -> [Appointment] {
        return try db.read { db in
            let blocks = try TrainerBlockRecords.active(in: db, zone: timeZone)
            return try blackoutBookings(blocks: blocks, in: db)
        }
    }

    public func appointmentsNeedingClientActivityReview() throws -> [Appointment] {
        let asOf = now()
        return try db.read { db in
            try Self.currentBookings(db, states: bookingStates(in: db)).filter { appointment in
                guard appointment.time.end > asOf else { return false }
                for id in appointment.participantIDs {
                    let participant = id == appointment.client.id ? appointment.client : try Self.client(withID: id, in: db)
                    if !participant.isActive(on: appointment.time.civilDate) { return true }
                }
                return false
            }
        }
    }

    public func projectedStandingVisits(on day: Date, during absence: ClientAbsence? = nil) throws -> [StandingVisit] {
        try readStandingSchedule { schedule, absences in
            schedule.visits(on: day, during: absences + (absence.map { [$0] } ?? []))
        }
    }

    public func projectedStandingVisits(on days: [Date]) throws -> [[StandingVisit]] {
        guard !days.isEmpty else { return [] }
        return try readStandingSchedule { schedule, absences in
            days.map { schedule.visits(on: $0, during: absences) }
        }
    }

    public func standingVisitsNeedingNewTime(on day: Date) throws -> [StandingVisit] {
        try readStandingSchedule { schedule, absences in
            schedule.visitsNeedingNewTime(on: day, during: absences)
        }
    }

    /// Project all requested start dates and their blackouts from one schedule snapshot.
    public func standingCalendar(on days: [Date]) throws -> StandingCalendar {
        try db.read { db in
            let slots = try standingSlots(in: db)
            let states = try bookingStates(in: db)
            let schedule = try standingSchedule(slots: slots, states: states, in: db)
            let records = try ClientScheduleRecords(in: db, zone: timeZone)
            let visits = schedule.calendarVisits(on: days, during: records.absences.values.map(\.absence))
            return StandingCalendar(unblocked: visits.unblocked, blocked: visits.blocked,
                                    trainerBlocks: schedule.trainerBlocks, bookingStates: states,
                                    repeatingBookingIDs: Self.repeatingBookingIDs(for: states, slots: slots, at: now()))
        }
    }

    private func readStandingSchedule<T>(_ read: (StandingSchedule, [ClientAbsence]) -> T) throws -> T {
        try db.read { db in
            let schedule = try standingSchedule(slots: standingSlots(in: db), in: db)
            let records = try ClientScheduleRecords(in: db, zone: timeZone)
            return read(schedule, records.absences.values.map(\.absence))
        }
    }

    public func previewVacancyMoves(on days: [Date], for request: VacancyRequest) throws -> [VacancySuggestion] {
        try previewVacancyMoves(on: days) { _, _ in
            { schedule, day, now in schedule.vacancySuggestion(on: day, for: request, asOf: now) }
        }
    }

    public func previewVacancyMoves(on days: [Date], movingSlotID: UUID) throws -> [VacancySuggestion] {
        try previewVacancyMoves(on: days) { db, slots in
            try savedVacancyRules(movingSlotID: movingSlotID, slots: slots, in: db)
        }
    }

    private typealias VacancyRules = (StandingSchedule, Date, Date) -> VacancySuggestion?

    private func previewVacancyMoves(on days: [Date],
                                     rules: (Database, [StandingSlot]) throws -> VacancyRules) throws -> [VacancySuggestion] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let distinctDays = Set(days.map { calendar.startOfDay(for: $0) }).sorted()
        let asOf = now()
        return try db.read { db in
            let slots = try standingSlots(in: db)
            let suggest = try rules(db, slots)
            let schedule = try standingSchedule(slots: slots, in: db)
            return distinctDays.compactMap { suggest(schedule, $0, asOf) }
        }
    }

    public func acceptVacancyMoves(_ selected: [VacancySuggestion], for request: VacancyRequest) throws -> [Appointment] {
        try acceptVacancyMoves(selected, movingSlotID: request.movingSlotID) { _, _ in
            { schedule, day, now in schedule.vacancySuggestion(on: day, for: request, asOf: now) }
        }
    }

    public func acceptVacancyMoves(_ selected: [VacancySuggestion], movingSlotID: UUID) throws -> [Appointment] {
        try acceptVacancyMoves(selected, movingSlotID: movingSlotID) { db, slots in
            try savedVacancyRules(movingSlotID: movingSlotID, slots: slots, in: db)
        }
    }

    private func acceptVacancyMoves(_ selected: [VacancySuggestion], movingSlotID: UUID,
                                    rules: (Database, [StandingSlot]) throws -> VacancyRules) throws -> [Appointment] {
        guard !selected.isEmpty else { return [] }
        return try db.write { db in
            let asOf = now()
            let slots = try standingSlots(in: db)
            let suggest = try rules(db, slots)
            return try selected.map { suggestion in
                let visit = suggestion.original
                guard visit.slot.id == movingSlotID else { throw VacancyError.suggestionUnavailable }
                let states = try bookingStates(in: db)
                let current = states.first { $0.id == visit.id }
                if let current, current.phase == .scheduled, current.overlappingBookingIDs.isEmpty,
                   current.time == suggestion.destination {
                    let client = try Self.client(withID: current.clientID, in: db)
                    return Appointment(id: current.id, client: client, time: suggestion.destination)
                }
                let schedule = try standingSchedule(slots: slots, states: states, in: db)
                guard let refreshed = suggest(schedule, suggestion.destination.start, asOf),
                      refreshed.original.id == visit.id, refreshed.original.time == visit.time,
                      refreshed.vacantVisit.id == suggestion.vacantVisit.id,
                      refreshed.destination == suggestion.destination
                else { throw VacancyError.suggestionUnavailable }
                let appointment = Appointment(id: visit.id, client: refreshed.original.slot.client, time: refreshed.destination)
                try appendBooking(appointment, kind: current == nil ? .create : .move,
                                  after: current?.headIDs ?? [], occurrence: refreshed.original, in: db)
                return appointment
            }
        }
    }

    private func savedVacancyRules(movingSlotID: UUID, slots: [StandingSlot], in db: Database) throws -> VacancyRules {
        let records = try ClientScheduleRecords(in: db, zone: timeZone)
        let clientID = slots.first { $0.id == movingSlotID }?.client.id
        let availability = clientID.flatMap { records.availability[$0] } ?? [:]
        let absences = records.absences.values.map(\.absence)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return { schedule, day, now in
            guard let weekly = availability[calendar.component(.weekday, from: day)] else { return nil }
            return schedule.vacancySuggestion(on: day, movingSlotID: movingSlotID, absences: absences,
                                              availability: weekly.window, preference: weekly.preference, asOf: now)
        }
    }

    @discardableResult
    public func book(clientID: UUID, at time: AppointmentTime,
                     overridingAvailability: Bool = false, recording: ((BookingEditReceipt) -> Void)? = nil) throws -> Appointment {
        let id = UUID()
        return try writeBookingEdit([id], recording: recording) { db in
            let client = try Self.client(withID: clientID, in: db)
            return try createDatedBooking(Appointment(id: id, client: client, time: time),
                                          overridingAvailability: overridingAvailability, in: db)
        }
    }

    @discardableResult
    public func book(groupID: UUID, expectedRevisionID: UUID, at time: AppointmentTime,
                     id: UUID = UUID(), recording: ((BookingEditReceipt) -> Void)? = nil) throws -> Appointment {
        try writeBookingEdit([id], recording: recording) { db in
            let operations = try BookingRecords.operations(in: db, appointmentID: id)
            if !operations.isEmpty {
                guard let created = operations.first(where: { $0.kind == .create && $0.predecessors.isEmpty }),
                      created.standingSlotID == nil, created.group?.id == groupID, created.time == time,
                      let booking = try bookingStates(in: db).first(where: { $0.id == id }),
                      booking.canEdit, booking.time == time, booking.group == created.group,
                      booking.overlappingBookingIDs.isEmpty
                else { throw BookingError.appointmentChanged }
                let client = try Self.client(withID: booking.clientID, in: db)
                return Appointment(id: id, client: client, time: time, group: booking.group)
            }
            let group = try clientGroup(groupID, in: db)
            guard group.revisionID == expectedRevisionID else { throw ClientGroupError.groupChanged }
            try GroupRecords.requireSettledRoster(groupID, in: db)
            guard let client = group.members.first else { throw ClientGroupError.memberUnavailable }
            return try createDatedBooking(Appointment(id: id, client: client, time: time, group: group.roster), in: db)
        }
    }

    private func createDatedBooking(_ appointment: Appointment, overridingAvailability: Bool = false,
                                    in db: Database) throws -> Appointment {
        try validateDestination(appointment, overridingAvailability: overridingAvailability, in: db)
        try appendBooking(appointment, kind: .create, in: db)
        return appointment
    }

    func standingSlots(in db: Database, for clientID: UUID? = nil, includingInactive: Bool = false) throws -> [StandingSlot] {
        let active = try GroupRecords.groups(in: db)
        let historical = try GroupRecords.disbandedGroups(in: db)
        let groups = Dictionary(uniqueKeysWithValues: (active + historical).map { ($0.id, $0) })
        let work = try PracticeStandingCommandProjection(zone: timeZone, in: db)
        let holds = Dictionary(uniqueKeysWithValues: work.conflicts.map { ($0.id, $0.firstHeldDate) })
        let omitted = try work.suppressedJSON
        let aliases = includingInactive ? "{}" : try work.aliasesJSON
        let aliasOffsets = includingInactive ? "{}" : try work.aliasedEndDayOffsetsJSON
        return try Row.fetchAll(db, sql: """
            WITH suppressed(id) AS (SELECT value FROM json_each(?)),
                 aliases(alias, canonical) AS (SELECT key, value FROM json_each(?)),
                 alias_offsets(alias, days) AS (SELECT key, value FROM json_each(?)), inactive(effect_id) AS (
                SELECT operation.effect_id FROM standing_edit_operation operation
                WHERE NOT operation.enabled AND \(PracticeStandingCommandProjection.normalizedID("operation.id")) NOT IN suppressed
                  AND NOT EXISTS(SELECT 1 FROM standing_edit_operation next
                      WHERE next.predecessor_id = operation.id AND \(PracticeStandingCommandProjection.normalizedID("next.id")) NOT IN suppressed)
            )
            SELECT slot.*, client.name, client.active_from, client.inactive_from, client.details, client.has_profile_conflict,
                   COALESCE(slot.group_id, revision.group_id) AS owner_group_id, handover.effective_date,
                   edit.series_id, edit.first_cycle_index, root.first_date AS series_first_date,
                   root.recurrence AS series_recurrence,
                   COALESCE(root.continuing_appointment_id, slot.continuing_appointment_id) AS continuation_id,
                   EXISTS(SELECT 1 FROM practice_sync_received received
                          WHERE received.op_id = COALESCE(root.id, slot.id)
                            AND received.quarantined) AS root_quarantined,
                   (SELECT ending.kept_appointment_id FROM standing_slot_end ending
                    WHERE ending.standing_id = slot.id AND ending.kept_appointment_id IS NOT NULL
                      AND ending.id NOT IN inactive
                      AND \(PracticeStandingCommandProjection.normalizedID("ending.id")) NOT IN suppressed
                    ORDER BY ending.effective_date, ending.id LIMIT 1) AS kept_appointment_id,
                   (SELECT MIN(deletion.effective_date) FROM standing_series_deletion deletion
                    WHERE deletion.series_id = COALESCE(edit.series_id, slot.id)
                      AND deletion.id NOT IN inactive
                      AND \(PracticeStandingCommandProjection.normalizedID("deletion.id")) NOT IN suppressed) AS deleted_on,
                   (SELECT MIN(CASE WHEN alias_offsets.days IS NULL THEN ending.effective_date
                            ELSE date(ending.effective_date, printf('%+d days', alias_offsets.days)) END)
                    FROM standing_slot_end ending
                    LEFT JOIN alias_offsets ON alias_offsets.alias = \(PracticeStandingCommandProjection.normalizedID("ending.standing_id"))
                    WHERE (ending.standing_id = slot.id OR EXISTS (SELECT 1 FROM aliases
                        WHERE alias = \(PracticeStandingCommandProjection.normalizedID("ending.standing_id"))
                          AND canonical = \(PracticeStandingCommandProjection.normalizedID("slot.id"))))
                      AND COALESCE(ending.revision_id, ending.id)
                          NOT IN inactive
                      AND \(PracticeStandingCommandProjection.normalizedID("COALESCE(ending.revision_id, ending.id)")) NOT IN suppressed) AS ends_before
            FROM standing_slot slot
            JOIN current_client client ON client.client_id = slot.client_id
            LEFT JOIN client_group_schedule_handover handover ON handover.standing_id = slot.id
            LEFT JOIN client_group_revision revision ON revision.id = handover.revision_id
            LEFT JOIN standing_slot_revision edit ON edit.replacement_id = slot.id
            LEFT JOIN standing_slot root ON root.id = edit.series_id
            WHERE (? OR slot.id NOT IN inactive)
              AND (? IS NULL OR (slot.group_id IS NULL AND handover.standing_id IS NULL AND slot.client_id = ?) OR EXISTS (
                SELECT 1 FROM client_group_member member
                WHERE member.group_id = COALESCE(slot.group_id, revision.group_id) AND member.client_id = ?
              ))
            ORDER BY slot.first_date, slot.minute_of_day, slot.id
            """, arguments: [omitted, aliases, aliasOffsets, includingInactive, clientID, clientID, clientID]).map { row in
                let id: UUID = row["id"]
                let mergedMinute = includingInactive ? nil : work.mergedClockMinutes[id]
                let mergedDuration = includingInactive ? nil : work.mergedDurations[id]
                let time = try AppointmentTime(civilDate: row["first_date"], minuteOfDay: mergedMinute ?? row["minute_of_day"],
                                               zone: timeZone, duration: mergedDuration ?? row["duration"])
                let groupID: UUID? = row["owner_group_id"]
                let seriesID: UUID? = row["series_id"]
                let rootDate: String? = row["series_first_date"]
                let rawRecurrence: String = row["recurrence"]
                guard let recurrence = StandingRecurrence(rawValue: rawRecurrence) else { throw ScheduleError.invalidTime }
                let series = try seriesID.flatMap { id in
                    try rootDate.map { date in
                        let rawRootRecurrence: String = row["series_recurrence"]
                        guard let rootRecurrence = StandingRecurrence(rawValue: rawRootRecurrence)
                        else { throw ScheduleError.invalidTime }
                        return StandingSlot.Series(id: id, firstDate: date, recurrence: rootRecurrence,
                                                   firstCycleIndex: row["first_cycle_index"])
                    }
                }
                let hiddenAlias = !includingInactive && work.slotAliases[id] != nil
                let continuationID: UUID? = row["continuation_id"]
                let quarantinedContinuation = continuationID != nil && row["root_quarantined"] as Bool
                let suppressedDate = work.suppressedEffects.contains(id) || hiddenAlias || quarantinedContinuation
                    ? time.civilDate : nil
                let mergedEnd = includingInactive ? nil : work.mergedEndDates[id]
                let earliest = [row["ends_before"] as String?, holds[seriesID ?? id], suppressedDate, mergedEnd].compactMap { $0 }.min()
                return try StandingSlot(id: id, client: PracticeDataRecords.client(row), firstTime: time,
                                    group: groupID.flatMap { groups[$0] }, groupStartsOn: row["effective_date"],
                                    endsBefore: earliest, series: series, deletedOn: row["deleted_on"],
                                    recurrence: recurrence, continuingAppointmentID: continuationID,
                                    keptAppointmentID: hiddenAlias ? nil : row["kept_appointment_id"])
            }
    }

    static func client(withID id: UUID, in db: Database) throws -> Client {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM current_client WHERE client_id = ?",
                                         arguments: [id])
        else { throw ScheduleError.clientUnavailable }
        return try PracticeDataRecords.client(row)
    }

    static func currentBookings(_ db: Database, for clientID: UUID? = nil, states: [BookingState]? = nil) throws -> [Appointment] {
        let clients = try Row.fetchAll(db, sql: """
            SELECT * FROM current_client WHERE (? IS NULL OR client_id = ?)
            """, arguments: [clientID, clientID]).map(PracticeDataRecords.client)
        let byID = Dictionary(uniqueKeysWithValues: clients.map { ($0.id, $0) })
        let bookings = try states ?? BookingSchedule.project(BookingRecords.operations(in: db))
        return try bookings.compactMap { state in
            guard let time = state.time, clientID == nil || (state.group?.members.contains { $0.id == clientID } ?? (state.clientID == clientID)) else { return nil }
            let client = try byID[state.clientID] ?? Self.client(withID: state.clientID, in: db)
            return Appointment(id: state.id, client: client, time: time, group: state.group)
        }.sorted { ($0.time.start, $0.id.uuidString) < ($1.time.start, $1.id.uuidString) }
    }
}
