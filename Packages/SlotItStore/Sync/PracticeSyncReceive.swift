import Foundation
import GRDB

extension PracticeStore {
    public func pendingPracticeSyncOperations(for binding: PracticeSyncBinding, includesClientProfiles: Bool, includesDatedAbsences: Bool = false)
        throws -> [PracticeSyncStoredOperation] {
        try db.read { db in
            let state = try PracticeBookingSyncEngineState.read(for: binding, in: db)
            // Keep the pending work while the engine checks the restore head.
            guard (state?["restore_pending"] as Bool?) != true,
                  (state?["replay_block"] as Data?) == nil,
                  try !PracticeInitiatingReplacementHoldRecords.isHeld(in: db) else { return [] }
            let profiles = includesClientProfiles ? try PracticeProfileSyncOutbox.pending(for: binding, in: db) : []
            let bookings = try PracticeBookingSync.pending(for: binding, in: db)
            let absences = includesDatedAbsences ? try PracticeClientAbsenceSync.pending(for: binding, zone: timeZone, in: db) : []
            return profiles + bookings + absences
        }
    }

    public func acknowledgePracticeSyncOperations(_ addresses: [PracticeSyncRecordAddress],
                                                  for binding: PracticeSyncBinding, includesDatedAbsences: Bool = false) throws {
        try db.write { db in
            try PracticeBookingSync.acknowledge(addresses, for: binding, in: db)
            try PracticeProfileSyncOutbox.acknowledge(addresses, for: binding, in: db)
            if includesDatedAbsences {
                try PracticeClientAbsenceSync.acknowledge(addresses, for: binding, zone: timeZone, in: db)
            }
        }
    }

    /// Applies a complete ordinary fetch under its accepted binding. A booking
    /// whose client root is missing or quarantined stays in the exact receipt
    /// journal until that dependency is ready. Unsupported streams retain
    /// exact replay evidence without applying any of the rejected batch.
    public func applyReceivedPracticeSyncOperations(_ operations: [PracticeSyncStoredOperation],
                                                    for binding: PracticeSyncBinding) throws {
        let unsupportedStream: String? = try db.write { db in
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            for operation in operations { try PracticeBookingSync.requireAddress(operation, for: binding) }
            do {
                try db.inSavepoint {
                    try applyReceivedPracticeSyncOperations(operations, for: binding, in: db)
                    try PracticeBookingSyncEngineState.recordProcessedReplay(operations, for: binding, in: db)
                    return .commit
                }
                return nil
            } catch PracticeSyncImportError.unsupportedStream(let stream) {
                try PracticeBookingSyncEngineState.recordRejectedReplay(operations, stream: stream, for: binding, in: db)
                return stream
            }
        }
        if let unsupportedStream { throw PracticeSyncImportError.unsupportedStream(unsupportedStream) }
    }

    func applyReceivedPracticeSyncOperations(_ operations: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding,
                                             in db: Database) throws {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        var profiles: [PracticeSyncStoredOperation] = []
        var bookings: [PracticeSyncStoredOperation] = []
        var absences: [PracticeSyncStoredOperation] = []
        for entry in operations {
            try PracticeBookingSync.requireAddress(entry, for: binding)
            switch entry.operation.recordType {
            case PracticeProfileSyncWire.recordType: profiles.append(entry)
            case PracticeBookingSyncWire.recordType: bookings.append(entry)
            case PracticeClientAbsenceSyncWire.recordType: absences.append(entry)
            default: throw PracticeSyncImportError.unsupportedStream(entry.operation.recordType)
            }
        }

        for entry in operations { try requireMaterializedStreamEvidence(for: entry, binding: binding, in: db) }
        // The profile receiver journals all profiles before projecting them.
        // Stage the other streams first so same-ID conflicts cannot project a winner.
        let (_, confirmed) = try rememberReceivedBookingSyncOperations(bookings, for: binding, in: db)
        try PracticeClientAbsenceSync.remember(absences, for: binding, zone: timeZone, in: db)
        try applyReceivedProfileSyncOperations(profiles, for: binding, in: db)
        let staged = try PracticeBookingSync.stagedOperations(for: binding, in: db)
        if !staged.isEmpty { try replayBookingOperations(staged, deferringUnreadyClients: true, in: db) }
        try PracticeClientAbsenceSync.applyReady(for: binding, zone: timeZone, in: db)
        try PracticeBookingSync.acknowledge(confirmed, for: binding, in: db)
    }

    private func requireMaterializedStreamEvidence(for entry: PracticeSyncStoredOperation, binding: PracticeSyncBinding,
                                                   in db: Database) throws {
        let id = entry.operation.id
        var types = try String.fetchAll(db, sql: """
            SELECT ? WHERE EXISTS(SELECT 1 FROM appointment_op WHERE id = ?)
            UNION ALL
            SELECT ? WHERE EXISTS(SELECT 1 FROM client_profile_op WHERE id = ?)
            """, arguments: [PracticeBookingSyncWire.recordType, id, PracticeProfileSyncWire.recordType, id])
        if let stored = try ClientScheduleRecords.storedOperation(id, in: db) {
            let absence = PracticeClientAbsenceSyncWire(clientID: stored.clientID, change: stored.change)
            types.append(absence == nil ? PracticeWeeklyScheduleSyncRevision.availabilityType : PracticeClientAbsenceSyncWire.recordType)
        }
        let otherTypes = Set(types).subtracting([entry.operation.recordType])
        guard !otherTypes.isEmpty else { return }
        // Baseline and older local rows may have no ordinary wire evidence.
        // Refuse a cross-stream alias rather than replace or invent that evidence.
        let variants = try PracticeBookingSync.variants(for: id, in: db)
        for variant in variants { try PracticeBookingSync.requireAddress(variant, for: binding, allowBaseline: true) }
        let recordedTypes = Set(variants.map(\.operation.recordType))
        guard otherTypes.isSubset(of: recordedTypes) else { throw PracticeSyncError.operationIdentityCollision }
    }
}
