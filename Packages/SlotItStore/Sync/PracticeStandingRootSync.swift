import Foundation
import GRDB
import SlotItDomain

enum PracticeStandingRootSync {
    static let recordType = "standing-root-v1"

    private struct Root: Codable, Equatable {
        let clientID: UUID
        let groupID: UUID?
        let firstDate: String
        let startMinute: Int
        let duration: Int
        let timeZone: String
        let recurrence: StandingRecurrence
        let continuingAppointmentID: UUID?

        init(slot: StandingSlot) {
            clientID = slot.client.id
            groupID = slot.group?.id
            firstDate = slot.firstTime.civilDate
            startMinute = slot.firstTime.minuteOfDay
            duration = slot.firstTime.duration
            timeZone = slot.firstTime.zone.identifier
            recurrence = slot.recurrence
            continuingAppointmentID = slot.continuingAppointmentID
        }

        init(row: Row, zone: TimeZone) throws {
            clientID = try row.decode(forColumn: "client_id")
            groupID = try row.decode(forColumn: "group_id")
            firstDate = try row.decode(forColumn: "first_date")
            startMinute = try row.decode(forColumn: "minute_of_day")
            duration = try row.decode(forColumn: "duration")
            timeZone = zone.identifier
            let rule: String = try row.decode(forColumn: "recurrence")
            guard let recurrence = StandingRecurrence(rawValue: rule) else { throw PracticeSyncImportError.unsupportedPayload }
            self.recurrence = recurrence
            continuingAppointmentID = try row.decode(forColumn: "continuing_appointment_id")
        }

        func entry(id: UUID, binding: PracticeSyncBinding) throws -> PracticeSyncStoredOperation {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let bytes = try encoder.encode(self)
            return PracticeSyncStoredOperation(
                operation: .init(id: id, recordType: PracticeStandingRootSync.recordType, payloadJSON: String(decoding: bytes, as: UTF8.self)),
                address: binding.address(for: id), isBaseline: false)
        }

        static func decode(_ receipt: PracticeSyncStoredOperation, zone: TimeZone) throws -> Self {
            guard receipt.operation.recordType == PracticeStandingRootSync.recordType,
                  let root = try? JSONDecoder().decode(Self.self, from: Data(receipt.operation.payloadJSON.utf8)),
                  root.timeZone == zone.identifier,
                  let time = try? AppointmentTime(civilDate: root.firstDate, minuteOfDay: root.startMinute,
                                                  zone: zone, duration: root.duration),
                  root.recurrence.acceptsFirstDate(time.start, calendar: StandingSlot.weekCalendar(in: zone))
            else { throw PracticeSyncImportError.unsupportedPayload }
            return root
        }

        func isReady(forSend: Bool, in db: Database) throws -> Bool {
            guard try Bool.fetchOne(db, sql: """
                SELECT EXISTS(
                    SELECT 1 FROM client_revision client WHERE client.client_id = ?
                      AND NOT EXISTS(SELECT 1 FROM practice_sync_received WHERE op_id = client.id AND quarantined)
                      AND (NOT ? OR NOT EXISTS(SELECT 1 FROM practice_data_outbox WHERE client_op_id = client.id))
                )
                """, arguments: [clientID, forSend]) == true else { return false }
            if let continuingAppointmentID {
                guard try Bool.fetchOne(db, sql: """
                    SELECT EXISTS (
                        SELECT 1 FROM appointment_op op
                        WHERE op.appointment_id = ? AND op.kind = 'create' AND op.client_id = ?
                          AND NOT EXISTS (SELECT 1 FROM practice_sync_received WHERE op_id = op.id AND quarantined)
                          AND (NOT ? OR NOT EXISTS (SELECT 1 FROM appointment_outbox WHERE op_id = op.id))
                    )
                    """, arguments: [continuingAppointmentID, clientID, forSend]) == true else { return false }
            }
            guard let groupID else { return true }
            return try Bool.fetchOne(db, sql: """
                SELECT EXISTS (
                    SELECT 1 FROM client_group_revision_member member
                    JOIN client_group_revision revision ON revision.id = member.revision_id
                    WHERE revision.group_id = ? AND member.client_id = ?
                      AND NOT EXISTS (SELECT 1 FROM practice_sync_received WHERE op_id = revision.id AND quarantined)
                      AND NOT EXISTS (
                          SELECT 1 FROM client_group_revision_member earlier
                          WHERE earlier.revision_id = revision.id AND earlier.position < member.position
                      )
                )
                """, arguments: [groupID, clientID]) == true
        }
    }

    static func enqueue(_ slot: StandingSlot, in db: Database) throws {
        guard let data = try Data.fetchOne(db, sql: "SELECT state FROM practice_sync_state WHERE id = 1"),
              let binding = try JSONDecoder().decode(PracticeSyncInitializationState.self, from: data).acceptedBinding
        else { return }
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        guard try PracticeBookingSync.variants(for: slot.id, in: db).isEmpty else {
            throw PracticeSyncError.operationIdentityCollision
        }
        let entry = try Root(slot: slot).entry(id: slot.id, binding: binding)
        try PracticeBookingSync.remember(entry, asQuarantined: false, in: db)
    }

    static func pending(for binding: PracticeSyncBinding, zone: TimeZone, in db: Database) throws -> [PracticeSyncStoredOperation] {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        let ids = try UUID.fetchAll(db, sql: """
            SELECT standing_id FROM personal_standing_slot_outbox
            UNION SELECT standing_id FROM client_group_outbox WHERE standing_id IS NOT NULL
            """)
        return try ids.compactMap { id in
            guard try !PracticeBookingSync.isQuarantined(id, in: db),
                  let entry = try exactEntry(id, for: binding, in: db),
                  try Root.decode(entry, zone: zone).isReady(forSend: true, in: db) else { return nil }
            return entry
        }
    }

    static func acknowledgeExact(_ entries: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding, in db: Database) throws {
        for entry in entries {
            try PracticeBookingSync.requireAddress(entry, for: binding)
            let id = entry.operation.id
            guard try !PracticeBookingSync.isQuarantined(id, in: db) else { continue }
            guard let local = try exactEntry(id, for: binding, in: db) else { continue }
            guard local == entry else { throw PracticeSyncError.operationIdentityCollision }
            try db.execute(sql: "DELETE FROM personal_standing_slot_outbox WHERE standing_id = ?", arguments: [id])
            try db.execute(sql: "DELETE FROM client_group_outbox WHERE standing_id = ?", arguments: [id])
        }
    }

    static func remember(_ entries: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding, zone: TimeZone,
                         in db: Database) throws {
        for entry in entries {
            try PracticeBookingSync.requireAddress(entry, for: binding)
            _ = try Root.decode(entry, zone: zone)
            let id = entry.operation.id
            let variants = try PracticeBookingSync.variants(for: id, in: db)
            if variants.contains(entry) { continue }
            if let rival = variants.first {
                try PracticeBookingSync.quarantine(rival, and: entry, for: binding, in: db)
            } else if let stored = try storedRoot(id, zone: zone, in: db) {
                let local = try stored.entry(id: id, binding: binding)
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

    static func applyReady(for binding: PracticeSyncBinding, zone: TimeZone, in db: Database) throws {
        let bytes = try Data.fetchAll(db, sql: """
            SELECT envelope FROM practice_sync_received received
            WHERE NOT quarantined
              AND json_extract(CAST(envelope AS TEXT), '$.operation.recordType') = ?
              AND NOT EXISTS (SELECT 1 FROM standing_slot slot WHERE slot.id = received.op_id)
            ORDER BY received.op_id
            """, arguments: [recordType])
        let decoder = JSONDecoder()
        for bytes in bytes {
            let entry = try decoder.decode(PracticeSyncStoredOperation.self, from: bytes)
            try PracticeBookingSync.requireAddress(entry, for: binding)
            let root = try Root.decode(entry, zone: zone)
            guard try root.isReady(forSend: false, in: db) else { continue }
            try db.execute(sql: """
                INSERT INTO standing_slot (id, client_id, first_date, minute_of_day, duration, group_id, recurrence,
                                           continuing_appointment_id)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [entry.operation.id, root.clientID, root.firstDate, root.startMinute,
                                  root.duration, root.groupID, root.recurrence.rawValue, root.continuingAppointmentID])
        }
    }

    private static func exactEntry(_ id: UUID, for binding: PracticeSyncBinding, in db: Database) throws -> PracticeSyncStoredOperation? {
        let roots = try PracticeBookingSync.variants(for: id, in: db).filter { $0.operation.recordType == recordType }
        guard roots.count <= 1 else { throw PracticeSyncError.operationIdentityCollision }
        guard let entry = roots.first else { return nil }
        try PracticeBookingSync.requireAddress(entry, for: binding)
        return entry
    }

    private static func storedRoot(_ id: UUID, zone: TimeZone, in db: Database) throws -> Root? {
        try Row.fetchOne(db, sql: """
            SELECT * FROM standing_slot slot WHERE slot.id = ?
              AND NOT EXISTS (SELECT 1 FROM standing_slot_revision WHERE replacement_id = slot.id)
            """, arguments: [id]).map { try Root(row: $0, zone: zone) }
    }
}
