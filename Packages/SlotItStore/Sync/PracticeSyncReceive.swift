import Foundation
import GRDB

extension PracticeStore {
    public func pendingPracticeSyncOperations(for binding: PracticeSyncBinding, includesClientProfiles: Bool)
        throws -> [PracticeSyncStoredOperation] {
        try db.read { db in
            let state = try PracticeBookingSyncEngineState.read(for: binding, in: db)
            // Keep the pending work while the engine checks the restore head.
            guard (state?["restore_pending"] as Bool?) != true,
                  (state?["replay_block"] as Data?) == nil,
                  try !PracticeInitiatingReplacementHoldRecords.isHeld(in: db) else { return [] }
            let bookings = try PracticeBookingSync.pending(for: binding, in: db)
            return includesClientProfiles ? try PracticeProfileSyncOutbox.pending(for: binding, in: db) + bookings : bookings
        }
    }

    public func acknowledgePracticeSyncOperations(_ addresses: [PracticeSyncRecordAddress],
                                                  for binding: PracticeSyncBinding) throws {
        try db.write { db in
            try PracticeBookingSync.acknowledge(addresses, for: binding, in: db)
            try PracticeProfileSyncOutbox.acknowledge(addresses, for: binding, in: db)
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
        for entry in operations {
            try PracticeBookingSync.requireAddress(entry, for: binding)
            switch entry.operation.recordType {
            case PracticeProfileSyncWire.recordType: profiles.append(entry)
            case PracticeBookingSyncWire.recordType: bookings.append(entry)
            default: throw PracticeSyncImportError.unsupportedStream(entry.operation.recordType)
            }
        }

        // Record both streams before projecting either so a same-ID collision
        // can hold both candidates even when they carry different record types.
        let (_, confirmed) = try rememberReceivedBookingSyncOperations(bookings, for: binding, in: db)
        try applyReceivedProfileSyncOperations(profiles, for: binding, in: db)
        let staged = try PracticeBookingSync.stagedOperations(for: binding, in: db)
        if !staged.isEmpty { try replayBookingOperations(staged, deferringUnreadyClients: true, in: db) }
        try PracticeBookingSync.acknowledge(confirmed, for: binding, in: db)
    }
}
