import Foundation
import GRDB
import SlotItDomain

public struct StandingEditReceipt: Sendable {
    public let seriesID: UUID
    public var bookedEdit: BookingEditReceipt?

    fileprivate let effects: [UUID]
    public let before: StandingEditState
    public let after: StandingEditState
}

public struct StandingEditState: Equatable, Sendable {
    struct Slot: Equatable, Sendable {
        let id: UUID
        let firstTime: AppointmentTime
        let recurrence: StandingRecurrence
        let groupID: UUID?
        let members: [UUID]
        let groupStartsOn: String?
        let endsBefore: String?
        let deletedOn: String?
        let series: StandingSlot.Series?
        let continuingAppointmentID: UUID?
        let keptAppointmentID: UUID?

        init(_ slot: StandingSlot) {
            id = slot.id
            firstTime = slot.firstTime
            recurrence = slot.recurrence
            groupID = slot.group?.id
            members = slot.participantIDs
            groupStartsOn = slot.groupStartsOn
            endsBefore = slot.endsBefore
            deletedOn = slot.deletedOn
            series = slot.series
            continuingAppointmentID = slot.continuingAppointmentID
            keptAppointmentID = slot.keptAppointmentID
        }
    }

    struct Booking: Equatable, Sendable {
        let times: [AppointmentTime]
        let phase: BookingState.Phase
        let clientID: UUID
        let group: GroupRoster?
    }

    let slots: [Slot]
    let otherBookings: [UUID: Booking]
    let dropIns: [ScheduledDropIn]
    let dropInSkips: [UUID: Set<UUID>]
    let dropInRevisions: [UUID: [ScheduledDropInRevision]]

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.slots == rhs.slots
    }

    func matchesDependencies(of other: Self) -> Bool {
        self == other && otherBookings == other.otherBookings && dropIns == other.dropIns &&
            dropInSkips == other.dropInSkips && dropInRevisions == other.dropInRevisions
    }
}

struct StandingEditBefore {
    let state: StandingEditState
    let bookings: [UUID: BookingEditSnapshot]
}

enum StandingEditOperations {
    static let migration = "standing-edit-reversals"

    static func migrate(_ db: Database) throws {
        // Reversing a saved effect keeps its row. A later edit may use the same cutoff.
        try db.execute(sql: """
            CREATE TABLE standing_slot_end_next (
                id TEXT PRIMARY KEY NOT NULL,
                standing_id TEXT NOT NULL REFERENCES standing_slot(id),
                effective_date TEXT NOT NULL,
                revision_id TEXT REFERENCES standing_slot_revision(replacement_id)
            );
            INSERT INTO standing_slot_end_next SELECT id, standing_id, effective_date, revision_id FROM standing_slot_end;
            CREATE TEMP TABLE standing_slot_end_pending AS SELECT op_id FROM standing_slot_end_outbox;
            DROP TABLE standing_slot_end_outbox;
            DROP TABLE standing_slot_end;
            ALTER TABLE standing_slot_end_next RENAME TO standing_slot_end;
            CREATE TABLE standing_slot_end_outbox (
                op_id TEXT PRIMARY KEY NOT NULL REFERENCES standing_slot_end(id)
            );
            INSERT INTO standing_slot_end_outbox SELECT op_id FROM standing_slot_end_pending;
            DROP TABLE standing_slot_end_pending;
            CREATE INDEX standing_slot_end_standing_date ON standing_slot_end(standing_id, effective_date);

            CREATE TABLE standing_series_deletion_next (
                id TEXT PRIMARY KEY NOT NULL,
                series_id TEXT NOT NULL REFERENCES standing_slot(id),
                effective_date TEXT NOT NULL
            );
            INSERT INTO standing_series_deletion_next SELECT id, series_id, effective_date FROM standing_series_deletion;
            CREATE TEMP TABLE standing_series_deletion_pending AS SELECT op_id FROM standing_series_deletion_outbox;
            DROP TABLE standing_series_deletion_outbox;
            DROP TABLE standing_series_deletion;
            ALTER TABLE standing_series_deletion_next RENAME TO standing_series_deletion;
            CREATE TABLE standing_series_deletion_outbox (
                op_id TEXT PRIMARY KEY NOT NULL REFERENCES standing_series_deletion(id)
            );
            INSERT INTO standing_series_deletion_outbox SELECT op_id FROM standing_series_deletion_pending;
            DROP TABLE standing_series_deletion_pending;
            CREATE INDEX standing_series_deletion_series_date ON standing_series_deletion(series_id, effective_date);

            CREATE TABLE standing_edit_operation (
                id TEXT PRIMARY KEY NOT NULL,
                effect_id TEXT NOT NULL,
                predecessor_id TEXT REFERENCES standing_edit_operation(id),
                enabled INTEGER NOT NULL CHECK (enabled IN (0, 1))
            );
            CREATE INDEX standing_edit_operation_effect ON standing_edit_operation(effect_id);
            CREATE INDEX standing_edit_operation_parent ON standing_edit_operation(predecessor_id);
            CREATE TABLE standing_edit_outbox (
                op_id TEXT PRIMARY KEY NOT NULL REFERENCES standing_edit_operation(id)
            );
            CREATE VIEW inactive_standing_effect AS
                SELECT effect_id FROM standing_edit_operation operation
                WHERE enabled = 0 AND NOT EXISTS (
                    SELECT 1 FROM standing_edit_operation next WHERE next.predecessor_id = operation.id
                );
            """)
    }
}

extension PracticeStore {
    public func restoreStandingEdit(_ receipt: StandingEditReceipt, undo: Bool) throws -> StandingEditReceipt {
        let bookedEdit = receipt.bookedEdit
        let restored = try restoreStandingEdit(receipt,
            target: undo ? receipt.before : receipt.after, ifCurrent: undo ? receipt.after : receipt.before,
            targetBookings: (undo ? bookedEdit?.before : bookedEdit?.after) ?? [:],
            ifCurrentBookings: (undo ? bookedEdit?.after : bookedEdit?.before) ?? [:])
        var result = receipt
        if undo { result.bookedEdit?.before = restored }
        else { result.bookedEdit?.after = restored }
        return result
    }

    public func restoreStandingEdit(_ receipt: StandingEditReceipt, target: StandingEditState,
                                    ifCurrent expected: StandingEditState,
                                    targetBookings: [UUID: BookingEditSnapshot],
                                    ifCurrentBookings expectedBookings: [UUID: BookingEditSnapshot])
        throws -> [UUID: BookingEditSnapshot] {
        try db.write { db in
            let bookedIDs = Set(expectedBookings.keys)
            let effects = try receipt.effects.map { try standingEffect($0, in: db) }
            guard let wasEnabled = effects.first?.enabled, effects.allSatisfy({ $0.enabled == wasEnabled })
            else { throw SavedBookingEditError.changed }
            let originalExpected = wasEnabled ? receipt.after : receipt.before
            let originalTarget = wasEnabled ? receipt.before : receipt.after
            guard expected == originalExpected, target == originalTarget,
                  try standingEditState(seriesID: receipt.seriesID, excluding: bookedIDs, in: db)
                    .matchesDependencies(of: originalExpected) else { throw SavedBookingEditError.changed }
            var toggles: [PracticeStandingCommandWire.Toggle] = []
            for (effect, state) in zip(receipt.effects, effects) {
                let id = UUID()
                try db.execute(sql: "INSERT INTO standing_edit_operation VALUES (?, ?, ?, ?)",
                               arguments: [id, effect, state.id, !wasEnabled])
                try db.execute(sql: "INSERT INTO standing_edit_outbox VALUES (?)", arguments: [id])
                toggles.append(.init(id: id, effectID: effect, predecessorID: state.id, enabled: !wasEnabled))
            }
            let priorRevisions = try Set(bookedIDs.flatMap { try BookingRecords.operations(in: db, appointmentID: $0).map(\.id) })
            let restoredBookings = bookedIDs.isEmpty ? [:] : try restoreBookingEdit(
                targetBookings, ifCurrent: expectedBookings, slots: standingSlots(in: db), in: db)
            guard try standingEditState(seriesID: receipt.seriesID, excluding: bookedIDs, in: db)
                .matchesDependencies(of: originalTarget)
            else { throw SavedBookingEditError.changed }
            let changes = try bookedIDs.flatMap { try BookingRecords.operations(in: db, appointmentID: $0) }
                .filter { !priorRevisions.contains($0.id) }
            try PracticeStandingCommandSync.enrollToggles(toggles, seriesID: receipt.seriesID, bookingChanges: changes,
                                                         zone: timeZone, in: db)
            return restoredBookings
        }
    }

    func writeStandingEdit<Result>(
        _ capture: ((StandingEditReceipt) -> Void)?,
        _ write: (Database, ((StandingEditReceipt) -> Void)?) throws -> Result
    ) throws -> Result {
        guard let capture else { return try db.write { try write($0, nil) } }
        let (result, receipt) = try db.write { db in
            var receipt: StandingEditReceipt?
            let result = try write(db) { receipt = $0 }
            return (result, receipt)
        }
        if let receipt { capture(receipt) }
        return result
    }

    func standingEditBefore(seriesID: UUID, bookings: Set<UUID> = [],
                            capture: ((StandingEditReceipt) -> Void)?, in db: Database) throws -> StandingEditBefore? {
        guard capture != nil else { return nil }
        return try StandingEditBefore(state: standingEditState(seriesID: seriesID, excluding: bookings, in: db),
                                      bookings: bookingEditSnapshots(bookings, in: db))
    }

    func captureStandingEdit(seriesID: UUID, effects: [UUID], before: StandingEditBefore?,
                             capture: ((StandingEditReceipt) -> Void)?, in db: Database) throws {
        guard let before, let capture, !effects.isEmpty else { return }
        let bookedIDs = Set(before.bookings.keys)
        let after = try standingEditState(seriesID: seriesID, excluding: bookedIDs, in: db)
        let bookedEdit = bookedIDs.isEmpty ? nil : try BookingEditReceipt(
            before: before.bookings, after: bookingEditSnapshots(bookedIDs, in: db))
        capture(StandingEditReceipt(seriesID: seriesID, bookedEdit: bookedEdit, effects: effects,
                                    before: before.state, after: after))
    }

    private func standingEditState(seriesID: UUID, excluding bookedIDs: Set<UUID>, in db: Database) throws
        -> StandingEditState {
        let segmentIDs = Set(try UUID.fetchAll(db, sql: """
            SELECT replacement_id FROM standing_slot_revision WHERE series_id = ?
            """, arguments: [seriesID])).union([seriesID])
        let slots = try standingSlots(in: db).filter { $0.seriesID == seriesID }.map(StandingEditState.Slot.init)
        let bookings = try bookingStates(in: db).reduce(into: [UUID: StandingEditState.Booking]()) { result, state in
            guard !bookedIDs.contains(state.id), !state.occupiedTimes.isEmpty,
                  state.heads.contains(where: { $0.standingSlotID.map(segmentIDs.contains) == true }) else { return }
            result[state.id] = StandingEditState.Booking(times: state.occupiedTimes, phase: state.phase,
                                                        clientID: state.clientID, group: state.group)
        }
        return try StandingEditState(slots: slots, otherBookings: bookings,
                                     dropIns: ScheduledDropIns.schedules(in: db, seriesID: seriesID),
                                     dropInSkips: ScheduledDropIns.savedSkips(in: db, seriesID: seriesID),
                                     dropInRevisions: ScheduledDropIns.revisions(in: db, seriesID: seriesID))
    }

    private func standingEffect(_ effect: UUID, in db: Database) throws -> (id: UUID?, enabled: Bool) {
        let projection = try PracticeStandingCommandProjection(zone: timeZone, in: db)
        let omitted = try projection.suppressedJSON
        let heads = try Row.fetchAll(db, sql: """
            WITH suppressed(id) AS (SELECT value FROM json_each(?))
            SELECT id, enabled FROM standing_edit_operation operation
            WHERE effect_id = ? AND \(PracticeStandingCommandProjection.normalizedID("operation.id")) NOT IN suppressed AND NOT EXISTS (
                SELECT 1 FROM standing_edit_operation next WHERE next.predecessor_id = operation.id
                  AND \(PracticeStandingCommandProjection.normalizedID("next.id")) NOT IN suppressed
            )
            """, arguments: [omitted, effect])
        guard heads.count <= 1 else { throw SavedBookingEditError.changed }
        return (heads.first?["id"], heads.first?["enabled"] ?? true)
    }
}
