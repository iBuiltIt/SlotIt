import Foundation
import GRDB
import SlotItDomain

enum PracticePlannedAttendeeSync {
    static let recordType = "visit-attendee-revision-v1"
    static let migration = "planned-attendee-sync-context"
    static let choiceMigration = "planned-attendee-field-choice"

    struct Choice: Codable, Equatable {
        let field: PlannedAttendeeFieldConflict.Field
        let source: UUID
    }

    enum Target: Codable, Equatable {
        case booking(heads: [UUID])
        case proposal(slotID: UUID, civilDate: String)

        init(_ target: PlannedAttendeesTarget, bookingHeads: Set<UUID>) {
            switch target {
            case .booking:
                self = .booking(heads: Self.sorted(bookingHeads))
            case .proposal(let visit):
                self = .proposal(slotID: visit.slot.id, civilDate: visit.civilDate)
            }
        }

        static func sorted(_ ids: Set<UUID>) -> [UUID] {
            ids.sorted { $0.uuidString < $1.uuidString }
        }
    }

    struct Revision: Codable, Equatable {
        struct Restoration: Codable, Equatable {
            let restoredID: UUID?
        }

        let visitID: UUID
        let target: Target
        let predecessorID: UUID?
        let additionalParents: [UUID]
        let away: [PlannedAttendeeID]
        let dropIns: [PlannedDropIn]
        let removedRecurring: [UUID]
        let restoration: Restoration?
        let choice: Choice?

        var parents: Set<UUID> { Set(additionalParents).union(predecessorID.map { [$0] } ?? []) }

        static func decode(_ entry: PracticeSyncStoredOperation) throws -> Self {
            guard !entry.isBaseline, entry.operation.recordType == recordType,
                  let wire = try? JSONDecoder().decode(Self.self, from: Data(entry.operation.payloadJSON.utf8)),
                  !wire.parents.contains(entry.operation.id),
                  wire.parents.count == wire.additionalParents.count + (wire.predecessorID == nil ? 0 : 1),
                  Set(wire.away).count == wire.away.count,
                  Set(wire.dropIns.map(\.id)).count == wire.dropIns.count,
                  Set(wire.dropIns.map(\.attendeeID)).count == wire.dropIns.count,
                  Set(wire.removedRecurring).count == wire.removedRecurring.count,
                  wire.choice.map({ $0.source != entry.operation.id && !wire.parents.isEmpty && wire.restoration == nil }) != false
            else { throw PracticeSyncImportError.unsupportedPayload }
            if case .booking(let heads) = wire.target, heads.isEmpty || Set(heads).count != heads.count {
                throw PracticeSyncImportError.unsupportedPayload
            }
            return wire
        }

        func entry(id: UUID, for binding: PracticeSyncBinding) throws -> PracticeSyncStoredOperation {
            let operation = PracticeSyncOperation(id: id, recordType: recordType,
                payloadJSON: String(decoding: try PracticePlannedAttendeeSync.encoder().encode(self), as: UTF8.self))
            return .init(operation: operation, address: binding.address(for: id), isBaseline: false)
        }
    }

    static func migrate(_ db: Database) throws {
        try db.execute(sql: "ALTER TABLE planned_attendees_revision ADD COLUMN sync_target BLOB")
    }

    static func migrateChoices(_ db: Database) throws {
        try db.execute(sql: "ALTER TABLE planned_attendees_revision ADD COLUMN sync_choice BLOB")
    }

    static func storeChoice(_ choice: Choice, for id: UUID, in db: Database) throws {
        try db.execute(sql: "UPDATE planned_attendees_revision SET sync_choice = ? WHERE id = ?",
                       arguments: [try encoder().encode(choice), id])
    }

    static func storedChoice(for id: UUID, in db: Database) throws -> Choice? {
        try Data.fetchOne(db, sql: "SELECT sync_choice FROM planned_attendees_revision WHERE id = ?", arguments: [id])
            .map { try JSONDecoder().decode(Choice.self, from: $0) }
    }

    static func setTarget(_ target: Target, for id: UUID, in db: Database) throws {
        try db.execute(sql: "UPDATE planned_attendees_revision SET sync_target = ? WHERE id = ?",
                       arguments: [try encoder().encode(target), id])
        if let binding = try PracticeSoloPrepaidAttendanceSyncInbox.acceptedBinding(in: db) {
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            guard let revision = try stored(id, in: db), try PracticeBookingSync.variants(for: id, in: db).isEmpty else {
                throw PracticeSyncError.operationIdentityCollision
            }
            try PracticeBookingSync.remember(revision.entry(id: id, for: binding), asQuarantined: false, in: db)
        }
    }


    static func target(for revisionID: UUID, in db: Database) throws -> Target? {
        try Data.fetchOne(db, sql: "SELECT sync_target FROM planned_attendees_revision WHERE id = ?",
                          arguments: [revisionID]).map { try JSONDecoder().decode(Target.self, from: $0) }
    }

    static func pending(for binding: PracticeSyncBinding, in db: Database) throws -> [PracticeSyncStoredOperation] {
        let ids = try UUID.fetchAll(db, sql: "SELECT op_id FROM planned_attendees_outbox ORDER BY op_id")
        return try ids.compactMap { id in
            guard let wire = try stored(id, in: db),
                  try !PracticeBookingSync.isQuarantined(id, in: db),
                  try wire.parents.allSatisfy({ try !PracticeBookingSync.isQuarantined($0, in: db) })
            else { return nil }
            let entry = try wire.entry(id: id, for: binding)
            let variants = try PracticeBookingSync.variants(for: id, in: db)
            guard !variants.isEmpty else { return nil }
            guard variants == [entry] else { throw PracticeSyncError.operationIdentityCollision }
            return entry
        }
    }

    static func acknowledge(_ receipts: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding, in db: Database) throws {
        for entry in receipts {
            try PracticeBookingSync.requireAddress(entry, for: binding)
            let id = entry.operation.id
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM planned_attendees_outbox WHERE op_id = ?)", arguments: [id]) == true
            else { continue }
            guard let revision = try stored(id, in: db), try revision.entry(id: id, for: binding) == entry
            else { throw PracticeSyncError.operationIdentityCollision }
            if try !PracticeBookingSync.isQuarantined(id, in: db) {
                try PracticeBookingSync.remember(entry, asQuarantined: false, in: db)
                try db.execute(sql: "DELETE FROM planned_attendees_outbox WHERE op_id = ?", arguments: [id])
            }
        }
    }

    static func remember(_ receipts: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding, in db: Database) throws {
        for entry in receipts {
            try PracticeBookingSync.requireAddress(entry, for: binding)
            let id = entry.operation.id
            _ = try Revision.decode(entry)
            let variants = try PracticeBookingSync.variants(for: id, in: db)
            if variants.contains(entry) { continue }
            if let rival = variants.first {
                try PracticeBookingSync.quarantine(rival, and: entry, for: binding, in: db)
            } else if let installed = try stored(id, in: db) {
                let local = try installed.entry(id: id, for: binding)
                if local == entry {
                    try PracticeBookingSync.remember(entry, asQuarantined: false, in: db)
                } else {
                    try PracticeBookingSync.quarantine(local, and: entry, for: binding, in: db)
                }
            } else {
                guard id != binding.practiceID, try !PracticeStore.containsBaselineOperationID(id, in: db)
                else { throw PracticeSyncError.operationIdentityCollision }
                try PracticeBookingSync.remember(entry, asQuarantined: false, in: db)
            }
        }
    }

    static func applyReady(for binding: PracticeSyncBinding, in store: PracticeStore, db: Database) throws {
        let decoder = JSONDecoder()
        var waiting = try Data.fetchAll(db, sql: """
            SELECT envelope FROM practice_sync_received receipt WHERE NOT quarantined
                AND json_extract(CAST(envelope AS TEXT), '$.operation.recordType') = ?
                AND NOT EXISTS(SELECT 1 FROM planned_attendees_revision WHERE id = receipt.op_id)
            """, arguments: [recordType]).map {
                let entry = try decoder.decode(PracticeSyncStoredOperation.self, from: $0)
                try PracticeBookingSync.requireAddress(entry, for: binding)
                return (entry.operation.id, try Revision.decode(entry))
            }
        guard !waiting.isEmpty else { return }
        let slots = try store.standingSlots(in: db)
        while !waiting.isEmpty {
            var deferred: [(UUID, Revision)] = []
            for (id, wire) in waiting {
                guard try isReady(wire, slots: slots, zone: store.timeZone, in: db) else {
                    deferred.append((id, wire))
                    continue
                }
                let encoder = encoder()
                try db.execute(sql: """
                    INSERT INTO planned_attendees_revision (id, visit_id, predecessor_id, away, drop_ins, removed_recurring, sync_target)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    """, arguments: [id, wire.visitID, wire.predecessorID, try encoder.encode(wire.away),
                                      try wire.dropIns.isEmpty ? nil : encoder.encode(wire.dropIns),
                                      try wire.removedRecurring.isEmpty ? nil : encoder.encode(wire.removedRecurring),
                                      try encoder.encode(wire.target)])
                try RevisionStream.attendees.attach(Set(wire.additionalParents), to: id, in: db)
                if let choice = wire.choice {
                    try storeChoice(choice, for: id, in: db)
                    _ = try PlannedAttendeeRecords.fieldConflicts(for: wire.visitID, in: db)
                }
                if let restored = wire.restoration {
                    try db.execute(sql: "INSERT INTO planned_attendees_restoration VALUES (?, ?)",
                                   arguments: [id, restored.restoredID])
                }
            }
            if deferred.count == waiting.count { break }
            waiting = deferred
        }
    }

    private static func isReady(_ wire: Revision, slots: [StandingSlot], zone: TimeZone, in db: Database) throws -> Bool {
        switch wire.target {
        case .booking(let heads):
            for id in heads {
                if try PracticeBookingSync.isQuarantined(id, in: db) { return false }
                guard let appointment = try UUID.fetchOne(db, sql: "SELECT appointment_id FROM appointment_op WHERE id = ?",
                                                          arguments: [id]) else { return false }
                guard appointment == wire.visitID else { throw PracticeSyncImportError.unsupportedPayload }
            }
        case .proposal(let slotID, let civilDate):
            guard let slot = slots.first(where: { $0.id == slotID }), try !PracticeBookingSync.isQuarantined(slotID, in: db)
            else { return false }
            let date = try AppointmentTime(civilDate: civilDate, minuteOfDay: 720, zone: zone, duration: 1)
            guard slot.visit(on: date.start)?.id == wire.visitID else { throw PracticeSyncImportError.unsupportedPayload }
        }
        let dependencies = wire.parents.union(wire.restoration?.restoredID.map { [$0] } ?? [])
        for parent in dependencies {
            if try PracticeBookingSync.isQuarantined(parent, in: db) { return false }
            guard let visit = try UUID.fetchOne(db, sql: "SELECT visit_id FROM planned_attendees_revision WHERE id = ?",
                                                arguments: [parent]) else { return false }
            guard visit == wire.visitID else { throw PracticeSyncImportError.unsupportedPayload }
        }
        for recurringID in wire.removedRecurring {
            guard try !PracticeBookingSync.isQuarantined(recurringID, in: db),
                  try PracticeRecurringAttendeeWire.Plan.installed(recurringID, in: db) != nil else { return false }
        }
        for dropIn in wire.dropIns {
            if case .client(let id) = dropIn.person,
               try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM client_revision WHERE client_id = ?)", arguments: [id]) != true {
                return false
            }
        }
        return true
    }

    static func stored(_ id: UUID, in db: Database) throws -> Revision? {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM planned_attendees_revision WHERE id = ?", arguments: [id]),
              let target = try target(for: id, in: db)
        else { return nil }
        let parents = try UUID.fetchAll(db, sql: "SELECT parent_id FROM planned_attendees_parent WHERE revision_id = ?", arguments: [id])
        let restoration = try Row.fetchOne(db, sql: "SELECT restored_id FROM planned_attendees_restoration WHERE id = ?", arguments: [id])
        let away = try PlannedAttendeeRecords.decodeAway(row).sorted { key($0) < key($1) }
        return try Revision(visitID: row.decode(forColumn: "visit_id"), target: target,
            predecessorID: row.decode(forColumn: "predecessor_id"), additionalParents: Target.sorted(Set(parents)),
            away: away, dropIns: PlannedAttendeeRecords.decodeDropIns(row),
            removedRecurring: Target.sorted(PlannedAttendeeRecords.decodeRemovals(row)),
            restoration: restoration.map { try Revision.Restoration(restoredID: $0.decode(forColumn: "restored_id")) },
            choice: storedChoice(for: id, in: db))
    }

    private static func key(_ attendee: PlannedAttendeeID) -> String {
        switch attendee {
        case .client(let id): "client-\(id.uuidString)"
        case .guest(let id): "guest-\(id.uuidString)"
        }
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}
