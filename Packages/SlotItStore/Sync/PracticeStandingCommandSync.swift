import Foundation
import GRDB
import SlotItDomain

enum PracticeStandingCommandSync {
    static let recordType = "standing-schedule-command-v1"
    static let table = "standing_sync_command"
    static let outbox = "standing_sync_command_outbox"
    static let migration = "standing-schedule-commands"

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE \(table) (
                id TEXT PRIMARY KEY NOT NULL,
                series_id TEXT NOT NULL REFERENCES standing_slot(id),
                payload TEXT NOT NULL
            );
            CREATE INDEX standing_sync_command_series ON \(table)(series_id);
            CREATE TABLE \(outbox) (
                op_id TEXT PRIMARY KEY NOT NULL REFERENCES \(table)(id)
            );
            """)
    }

    static func enrollEnd(seriesID: UUID, effects: [UUID], bookingChanges: [BookingOperation] = [],
                          zone: TimeZone, in db: Database) throws {
        guard !effects.isEmpty else { return }
        let ends = try effects.map { try end($0, in: db) }
        guard let date = ends.map(\.effectiveDate).min() else { throw PracticeSyncImportError.unsupportedPayload }
        try author(.end, seriesID: seriesID, date: date, ends: ends, bookingChanges: bookingChanges, zone: zone, in: db)
    }

    static func enrollReplacement(_ id: UUID, seriesID: UUID, bookingChanges: [BookingOperation] = [],
                                  zone: TimeZone, in db: Database) throws {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT slot.id, slot.client_id, slot.group_id, slot.first_date, slot.minute_of_day, slot.duration, slot.recurrence,
                   revision.source_id, revision.effective_date, revision.first_cycle_index,
                   handover.revision_id AS handover_id, handover.effective_date AS handover_date
            FROM standing_slot slot JOIN standing_slot_revision revision ON revision.replacement_id = slot.id
            LEFT JOIN client_group_schedule_handover handover ON handover.standing_id = slot.id
            WHERE slot.id = ? AND revision.series_id = ?
            """, arguments: [id, seriesID]),
              let recurrence = StandingRecurrence(rawValue: row["recurrence"]) else {
            throw PracticeSyncImportError.unsupportedPayload
        }
        let handover: PracticeStandingCommandWire.Replacement.Handover?
        if let handoverID: UUID = row["handover_id"] {
            handover = try .init(revisionID: handoverID, effectiveDate: row.decode(forColumn: "handover_date"))
        } else { handover = nil }
        let replacement = try PracticeStandingCommandWire.Replacement(id: id, sourceID: row.decode(forColumn: "source_id"),
            clientID: row.decode(forColumn: "client_id"), groupID: row.decode(forColumn: "group_id"),
            firstDate: row.decode(forColumn: "first_date"), minute: row.decode(forColumn: "minute_of_day"),
            duration: row.decode(forColumn: "duration"), recurrence: recurrence,
            effectiveDate: row.decode(forColumn: "effective_date"), firstCycle: row.decode(forColumn: "first_cycle_index"),
            handover: handover)
        let ends = try UUID.fetchAll(db, sql: "SELECT id FROM standing_slot_end WHERE revision_id = ? ORDER BY id", arguments: [id])
            .map { try end($0, in: db) }
        try author(.revise, seriesID: seriesID, date: replacement.effectiveDate, ends: ends, replacement: replacement,
                   bookingChanges: bookingChanges, zone: zone, in: db)
    }

    static func enrollDeletion(_ id: UUID, seriesID: UUID, date: String, bookingChanges: [BookingOperation],
                               zone: TimeZone, in db: Database) throws {
        try author(.delete, seriesID: seriesID, date: date, deletion: .init(id: id, effectiveDate: date),
                   bookingChanges: bookingChanges, zone: zone, in: db)
    }

    static func enrollToggles(_ toggles: [PracticeStandingCommandWire.Toggle], seriesID: UUID, bookingChanges: [BookingOperation],
                              zone: TimeZone, in db: Database) throws {
        guard !toggles.isEmpty else { return }
        let dates = try toggles.compactMap { try effectDate($0.effectID, in: db) }
        guard dates.count == toggles.count, let date = dates.min() else { throw PracticeSyncImportError.unsupportedPayload }
        try author(.toggle, seriesID: seriesID, date: date, toggles: toggles, bookingChanges: bookingChanges, zone: zone, in: db)
    }

    static func resolve(_ review: StandingSeriesSyncConflict, keeping revision: UUID, zone: TimeZone, in db: Database) throws -> UUID {
        let state = try PracticeStandingCommandProjection(zone: zone, in: db)
        guard state.conflicts.contains(review), review.candidateRevisionIDs.contains(revision) else { throw BookingError.appointmentChanged }
        let parents = review.candidateRevisionIDs.sorted { $0.uuidString < $1.uuidString }
        let wire = PracticeStandingCommandWire(kind: .choose, seriesID: review.id, timeZone: zone.identifier, parents: parents,
            ends: [], replacement: nil, deletion: nil, toggles: [], effectiveDate: review.firstHeldDate, keeping: revision, bookings: nil)
        return try enqueue(wire, zone: zone, in: db)
    }

    private static func author(_ kind: PracticeStandingCommandWire.Kind, seriesID: UUID, date: String,
                               ends: [PracticeStandingCommandWire.End] = [],
                               replacement: PracticeStandingCommandWire.Replacement? = nil,
                               deletion: PracticeStandingCommandWire.Deletion? = nil,
                               toggles: [PracticeStandingCommandWire.Toggle] = [],
                               bookingChanges: [BookingOperation] = [],
                               zone: TimeZone, in db: Database) throws {
        let state = try PracticeStandingCommandProjection(zone: zone, in: db)
        guard !state.conflicts.contains(where: { $0.id == seriesID }) else { throw BookingError.unresolvedConflict }
        let parents = state.heads[seriesID, default: []].sorted { $0.uuidString < $1.uuidString }
        let linked = try bookingChanges.sorted { $0.id.uuidString < $1.id.uuidString }.map(PracticeBookingSyncWire.envelope)
        let wire = PracticeStandingCommandWire(kind: kind, seriesID: seriesID, timeZone: zone.identifier, parents: parents,
                                               ends: ends, replacement: replacement, deletion: deletion, toggles: toggles,
                                               effectiveDate: date, keeping: nil, bookings: linked.isEmpty ? nil : linked)
        _ = try enqueue(wire, zone: zone, in: db)
    }

    private static func enqueue(_ wire: PracticeStandingCommandWire, zone: TimeZone, in db: Database) throws -> UUID {
        let id = UUID()
        let payload = try wire.payloadJSON()
        _ = try PracticeStandingCommandWire.decode(payload, id: id, zone: zone)
        try insert(id, seriesID: wire.seriesID, payload: payload, in: db)
        try db.execute(sql: "INSERT INTO \(outbox) VALUES (?)", arguments: [id])
        if let bytes = try Data.fetchOne(db, sql: "SELECT state FROM practice_sync_state WHERE id = 1"),
           let binding = try JSONDecoder().decode(PracticeSyncInitializationState.self, from: bytes).acceptedBinding {
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            let entry = try wire.entry(id: id, binding: binding)
            try PracticeBookingSync.remember(entry, asQuarantined: false, in: db)
        }
        return id
    }

    static func pending(for binding: PracticeSyncBinding, zone: TimeZone, in db: Database) throws -> [PracticeSyncStoredOperation] {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        let rows = try Row.fetchAll(db, sql: """
            SELECT command.id, command.payload FROM \(outbox) pending
            JOIN \(table) command ON command.id = pending.op_id ORDER BY command.id
            """)
        return try rows.compactMap { row in
            let id: UUID = try row.decode(forColumn: "id")
            guard try !PracticeBookingSync.isQuarantined(id, in: db) else { return nil }
            let payload: String = try row.decode(forColumn: "payload")
            let wire = try PracticeStandingCommandWire.decode(payload, id: id, zone: zone)
            guard try readyToSend(wire, in: db) else { return nil }
            return entry(id, payload: payload, binding: binding)
        }
    }

    static func acknowledgeExact(_ receipts: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding,
                                 zone: TimeZone, in db: Database) throws {
        for receipt in receipts {
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            let id = receipt.operation.id
            guard let payload = try String.fetchOne(db, sql: """
                SELECT command.payload FROM \(outbox) pending JOIN \(table) command ON command.id = pending.op_id
                WHERE pending.op_id = ?
                """, arguments: [id]) else { continue }
            guard entry(id, payload: payload, binding: binding) == receipt else { throw PracticeSyncError.operationIdentityCollision }
            guard try !PracticeBookingSync.isQuarantined(id, in: db) else { continue }
            let wire = try PracticeStandingCommandWire.decode(payload, id: id, zone: zone)
            try db.execute(sql: "DELETE FROM \(outbox) WHERE op_id = ?", arguments: [id])
            if let replacement = wire.replacement {
                try db.execute(sql: "DELETE FROM standing_slot_revision_outbox WHERE op_id = ?", arguments: [replacement.id])
            }
            if let deletion = wire.deletion {
                try db.execute(sql: "DELETE FROM standing_series_deletion_outbox WHERE op_id = ?", arguments: [deletion.id])
            }
            for item in wire.ends { try db.execute(sql: "DELETE FROM standing_slot_end_outbox WHERE op_id = ?", arguments: [item.id]) }
            for item in wire.toggles { try db.execute(sql: "DELETE FROM standing_edit_outbox WHERE op_id = ?", arguments: [item.id]) }
            let bookingReceipts = (wire.bookings ?? []).map {
                PracticeSyncStoredOperation(operation: $0, address: binding.address(for: $0.id), isBaseline: false)
            }
            _ = try PracticeBookingSync.acknowledgeExact(bookingReceipts, for: binding, in: db)
        }
    }

    static func remember(_ entries: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding, zone: TimeZone,
                         in db: Database) throws {
        for entry in entries {
            try PracticeBookingSync.requireAddress(entry, for: binding)
            let id = entry.operation.id
            _ = try PracticeStandingCommandWire.decode(entry.operation.payloadJSON, id: id, zone: zone)
            guard id != binding.practiceID else { throw PracticeSyncError.operationIdentityCollision }
            let variants = try PracticeBookingSync.variants(for: id, in: db)
            if variants.contains(entry) { continue }
            if let rival = variants.first {
                try PracticeBookingSync.quarantine(entry, and: rival, for: binding, in: db)
                continue
            }
            if let payload = try String.fetchOne(db, sql: "SELECT payload FROM \(table) WHERE id = ?", arguments: [id]) {
                let prior = Self.entry(id, payload: payload, binding: binding)
                if prior != entry {
                    try PracticeBookingSync.quarantine(entry, and: prior, for: binding, in: db)
                    continue
                }
            } else if try PracticeStore.containsBaselineOperationID(id, in: db) {
                throw PracticeSyncError.operationIdentityCollision
            }
            try PracticeBookingSync.remember(entry, asQuarantined: false, in: db)
        }
    }

    @discardableResult
    static func applyReady(for binding: PracticeSyncBinding, in store: PracticeStore, db: Database) throws -> Int {
        let zone = store.timeZone
        let decoder = JSONDecoder()
        var waiting = try Data.fetchAll(db, sql: """
            SELECT envelope FROM practice_sync_received received
            WHERE NOT quarantined AND json_extract(CAST(envelope AS TEXT), '$.operation.recordType') = ?
              AND NOT EXISTS(SELECT 1 FROM \(table) materialized WHERE materialized.id = received.op_id)
            ORDER BY op_id
            """, arguments: [recordType]).map { bytes in
                let entry = try decoder.decode(PracticeSyncStoredOperation.self, from: bytes)
                try PracticeBookingSync.requireAddress(entry, for: binding)
                return (entry, try PracticeStandingCommandWire.decode(entry.operation.payloadJSON, id: entry.operation.id, zone: zone))
            }
        var applied = 0
        while !waiting.isEmpty {
            var held: [(PracticeSyncStoredOperation, PracticeStandingCommandWire)] = []
            for (entry, wire) in waiting {
                guard try readyToApply(wire, zone: zone, in: db) else {
                    held.append((entry, wire))
                    continue
                }
                try apply(wire, id: entry.operation.id, payload: entry.operation.payloadJSON, for: binding, in: store, db: db)
                applied += 1
            }
            guard held.count < waiting.count else { return applied }
            waiting = held
        }
        return applied
    }

    private static func readyToSend(_ wire: PracticeStandingCommandWire, in db: Database) throws -> Bool {
        guard try !PracticeBookingSync.isQuarantined(wire.seriesID, in: db),
              try wire.parents.allSatisfy({ try !PracticeBookingSync.isQuarantined($0, in: db) }),
              try keptBookingIsReady(wire, forSend: true, in: db) else { return false }
        let slots = Set([wire.seriesID] + (wire.replacement.map { [$0.sourceID] } ?? []) + wire.ends.map(\.standingID))
        guard try slots.allSatisfy({ id in
            try Bool.fetchOne(db, sql: """
                SELECT NOT EXISTS(SELECT 1 FROM personal_standing_slot_outbox WHERE standing_id = ?)
                    AND NOT EXISTS(SELECT 1 FROM client_group_outbox WHERE standing_id = ?)
                """, arguments: [id, id]) == true
        }) else { return false }
        return try (wire.bookings ?? []).allSatisfy { try !PracticeBookingSync.isQuarantined($0.id, in: db) }
    }

    private static func readyToApply(_ wire: PracticeStandingCommandWire, zone: TimeZone, in db: Database) throws -> Bool {
        guard try isStanding(wire.seriesID, in: wire.seriesID, db: db),
              try keptBookingIsReady(wire, forSend: false, in: db) else { return false }
        for parent in wire.parents {
            guard let owner = try UUID.fetchOne(db, sql: "SELECT series_id FROM \(table) WHERE id = ?", arguments: [parent]),
                  try !PracticeBookingSync.isQuarantined(parent, in: db) else { return false }
            guard owner == wire.seriesID else { throw PracticeSyncImportError.unsupportedPayload }
        }
        if let replacement = wire.replacement {
            guard try isStanding(replacement.sourceID, in: wire.seriesID, db: db) else { return false }
            let owner = try UUID.fetchOne(db, sql: "SELECT client_id FROM standing_slot WHERE id = ?", arguments: [replacement.sourceID])
            guard owner == replacement.clientID else { throw PracticeSyncImportError.unsupportedPayload }
            if let group = replacement.groupID {
                guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM client_group WHERE id = ?)", arguments: [group]) == true
                else { return false }
            }
            if let handover = replacement.handover {
                guard try Bool.fetchOne(db, sql: """
                    SELECT EXISTS(SELECT 1 FROM client_group_schedule_handover WHERE revision_id = ? AND effective_date = ?)
                    """, arguments: [handover.revisionID, handover.effectiveDate]) == true else { return false }
            }
        }
        for end in wire.ends where end.standingID != wire.replacement?.id {
            guard try isStanding(end.standingID, in: wire.seriesID, db: db) else { return false }
        }
        for toggle in wire.toggles {
            guard let series = try effectSeries(toggle.effectID, in: db) else { return false }
            guard series == wire.seriesID else { throw PracticeSyncImportError.unsupportedPayload }
            if let predecessor = toggle.predecessorID {
                guard let effect = try UUID.fetchOne(db, sql: "SELECT effect_id FROM standing_edit_operation WHERE id = ?",
                                                    arguments: [predecessor]) else { return false }
                guard effect == toggle.effectID else { throw PracticeSyncImportError.unsupportedPayload }
            }
        }
        let bookings = try (wire.bookings ?? []).map(PracticeBookingSyncWire.booking)
        let linked = Dictionary(uniqueKeysWithValues: bookings.map { ($0.id, $0) })
        for booking in bookings {
            guard let standingID = booking.standingSlotID,
                  try isStanding(standingID, in: wire.seriesID, db: db) else { return false }
            if let roster = booking.group, try !GroupRecords.hasRecordedRoster(roster, in: db) { return false }
            for predecessor in booking.predecessors {
                if let earlier = linked[predecessor] {
                    guard earlier.appointmentID == booking.appointmentID else { throw PracticeSyncImportError.unsupportedPayload }
                    continue
                }
                guard let visit = try UUID.fetchOne(db, sql: "SELECT appointment_id FROM appointment_op WHERE id = ?",
                                                   arguments: [predecessor]),
                      try !PracticeBookingSync.isQuarantined(predecessor, in: db) else { return false }
                guard visit == booking.appointmentID else { throw PracticeSyncImportError.unsupportedPayload }
            }
        }
        return true
    }

    private static func keptBookingIsReady(_ wire: PracticeStandingCommandWire, forSend: Bool, in db: Database) throws -> Bool {
        guard let keptID = wire.ends.compactMap(\.keptAppointmentID).first else { return true }
        return try Bool.fetchOne(db, sql: """
            SELECT EXISTS (
                SELECT 1 FROM appointment_op booking JOIN standing_slot root ON root.id = ?
                WHERE booking.appointment_id = ? AND booking.kind = 'create'
                  AND (root.continuing_appointment_id = booking.appointment_id OR root.id = booking.standing_id
                       OR EXISTS (SELECT 1 FROM standing_slot_revision
                                  WHERE replacement_id = booking.standing_id AND series_id = root.id))
                  AND NOT EXISTS (SELECT 1 FROM practice_sync_received WHERE op_id = booking.id AND quarantined)
                  AND (NOT ? OR NOT EXISTS (SELECT 1 FROM appointment_outbox WHERE op_id = booking.id))
            )
            """, arguments: [wire.seriesID, keptID, forSend]) == true
    }

    private static func apply(_ wire: PracticeStandingCommandWire, id: UUID, payload: String, for binding: PracticeSyncBinding,
                              in store: PracticeStore, db: Database) throws {
        let effectIDs = wire.effects.union(wire.ends.map(\.id))
        for effect in effectIDs {
            guard try !PracticeStore.containsBaselineOperationID(effect, in: db), try PracticeBookingSync.variants(for: effect, in: db).isEmpty
            else { throw PracticeSyncError.operationIdentityCollision }
        }
        if let replacement = wire.replacement {
            try db.execute(sql: """
                INSERT INTO standing_slot (id, client_id, first_date, minute_of_day, duration, group_id, recurrence)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """, arguments: [replacement.id, replacement.clientID, replacement.firstDate, replacement.minute,
                                  replacement.duration, replacement.groupID, replacement.recurrence.rawValue])
            if let handover = replacement.handover {
                try db.execute(sql: "INSERT INTO client_group_schedule_handover VALUES (?, ?, ?)",
                               arguments: [replacement.id, handover.revisionID, handover.effectiveDate])
            }
            try db.execute(sql: """
                INSERT INTO standing_slot_revision (replacement_id, source_id, series_id, effective_date, first_cycle_index)
                VALUES (?, ?, ?, ?, ?)
                """, arguments: [replacement.id, replacement.sourceID, wire.seriesID, replacement.effectiveDate, replacement.firstCycle])
        }
        for end in wire.ends {
            try db.execute(sql: """
                INSERT INTO standing_slot_end (id, standing_id, effective_date, revision_id, kept_appointment_id)
                VALUES (?, ?, ?, ?, ?)
                """, arguments: [end.id, end.standingID, end.effectiveDate, end.revisionID, end.keptAppointmentID])
        }
        if let deletion = wire.deletion {
            try db.execute(sql: "INSERT INTO standing_series_deletion VALUES (?, ?, ?)",
                           arguments: [deletion.id, wire.seriesID, deletion.effectiveDate])
        }
        for toggle in wire.toggles {
            try db.execute(sql: "INSERT INTO standing_edit_operation VALUES (?, ?, ?, ?)",
                           arguments: [toggle.id, toggle.effectID, toggle.predecessorID, toggle.enabled])
        }
        let bookings = wire.bookings ?? []
        if !bookings.isEmpty {
            let receipts = bookings.map {
                PracticeSyncStoredOperation(operation: $0, address: binding.address(for: $0.id), isBaseline: false)
            }
            _ = try store.rememberReceivedBookingSyncOperations(receipts, for: binding, in: db)
            guard try receipts.allSatisfy({ try !PracticeBookingSync.isQuarantined($0.operation.id, in: db) }) else {
                throw PracticeSyncError.operationIdentityCollision
            }
            try store.replayBookingOperations(try bookings.map(PracticeBookingSyncWire.booking),
                deferringUnreadySyncDependencies: true, in: db)
            guard try bookings.allSatisfy({ booking in
                try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM appointment_op WHERE id = ?)", arguments: [booking.id]) == true
            }) else { throw PracticeSyncImportError.unsupportedPayload }
        }
        try insert(id, seriesID: wire.seriesID, payload: payload, in: db)
    }

    private static func end(_ id: UUID, in db: Database) throws -> PracticeStandingCommandWire.End {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM standing_slot_end WHERE id = ?",
                                         arguments: [id]) else { throw PracticeSyncImportError.unsupportedPayload }
        return try .init(id: id, standingID: row.decode(forColumn: "standing_id"),
                         effectiveDate: row.decode(forColumn: "effective_date"), revisionID: row.decode(forColumn: "revision_id"),
                         keptAppointmentID: row.decode(forColumn: "kept_appointment_id"))
    }

    private static func effectDate(_ id: UUID, in db: Database) throws -> String? {
        try String.fetchOne(db, sql: """
            SELECT effective_date FROM standing_slot_revision WHERE replacement_id = ?
            UNION ALL SELECT effective_date FROM standing_slot_end WHERE id = ?
            UNION ALL SELECT effective_date FROM standing_series_deletion WHERE id = ?
            UNION ALL SELECT first_date FROM standing_slot WHERE id = ?
            LIMIT 1
            """, arguments: [id, id, id, id])
    }

    private static func effectSeries(_ id: UUID, in db: Database) throws -> UUID? {
        try UUID.fetchOne(db, sql: """
            SELECT COALESCE(revision.series_id, slot.id)
            FROM standing_slot slot LEFT JOIN standing_slot_revision revision ON revision.replacement_id = slot.id
            WHERE slot.id = ?
            UNION ALL
            SELECT COALESCE(revision.series_id, ending.standing_id)
            FROM standing_slot_end ending LEFT JOIN standing_slot_revision revision ON revision.replacement_id = ending.standing_id
            WHERE ending.id = ?
            UNION ALL SELECT series_id FROM standing_series_deletion WHERE id = ?
            LIMIT 1
            """, arguments: [id, id, id])
    }

    private static func isStanding(_ id: UUID, in series: UUID, db: Database) throws -> Bool {
        guard let owner = try UUID.fetchOne(db, sql: """
            SELECT COALESCE(revision.series_id, slot.id) FROM standing_slot slot
            LEFT JOIN standing_slot_revision revision ON revision.replacement_id = slot.id WHERE slot.id = ?
            """, arguments: [id]), try !PracticeBookingSync.isQuarantined(id, in: db) else { return false }
        guard owner == series else { throw PracticeSyncImportError.unsupportedPayload }
        return true
    }

    private static func insert(_ id: UUID, seriesID: UUID, payload: String, in db: Database) throws {
        try db.execute(sql: "INSERT INTO \(table) VALUES (?, ?, ?)", arguments: [id, seriesID, payload])
    }

    private static func entry(_ id: UUID, payload: String, binding: PracticeSyncBinding) -> PracticeSyncStoredOperation {
        .init(operation: .init(id: id, recordType: recordType, payloadJSON: payload), address: binding.address(for: id), isBaseline: false)
    }
}
