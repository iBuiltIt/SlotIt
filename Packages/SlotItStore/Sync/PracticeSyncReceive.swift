import Foundation
import GRDB

extension PracticeStore {
    /// The recurring end-date trial includes first stops and their reviewed choices.
    public func pendingPracticeSyncOperations(for binding: PracticeSyncBinding, includesClientProfiles: Bool,
                                              includesDatedAbsences: Bool = false, includesDatedBlackouts: Bool = false,
                                              includesSessionNotes: Bool = false, includesSessionAttention: Bool = false,
                                              includesRecurringStopChoices: Bool = false)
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
            let blackouts = includesDatedBlackouts ? try PracticeBlackoutSync.pending(for: binding, zone: timeZone, in: db) : []
            let notes = includesSessionNotes ? try PracticeSessionNoteSyncOutbox.pendingIncludingResolutions(for: binding, in: db) : []
            let attention = includesSessionAttention
                ? try PracticeSessionAttentionSyncOutbox.pending(for: binding, ordinaryDelivery: true, in: self, db: db) : []
            let recurringStops = includesRecurringStopChoices
                ? try PracticeRecurringFirstStopDelivery.pending(for: binding, zone: timeZone, in: db) : []
            let recurringChoices = includesRecurringStopChoices
                ? try PracticeRecurringStopChoiceDelivery.pending(for: binding, zone: timeZone, in: db) : []
            return profiles + bookings + absences + blackouts + notes + attention + recurringStops + recurringChoices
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

    public func acknowledgeVerifiedPracticeSyncOperations(_ confirmed: [PracticeSyncStoredOperation],
                                                           for binding: PracticeSyncBinding, includesDatedAbsences: Bool = false,
                                                           includesDatedBlackouts: Bool = false,
                                                           includesSessionNotes: Bool, includesSessionAttention: Bool = false,
                                                           includesRecurringStopChoices: Bool = false) throws {
        try db.write { db in
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            for entry in confirmed { try PracticeBookingSync.requireAddress(entry, for: binding) }
            let bookings = confirmed.filter { $0.operation.recordType == PracticeBookingSyncWire.recordType }
            try PracticeBookingSync.acknowledge(bookings.map(\.address), for: binding, in: db)
            let profiles = confirmed.filter { $0.operation.recordType == PracticeProfileSyncWire.recordType }
            try PracticeProfileSyncOutbox.acknowledge(profiles.map(\.address), for: binding, in: db)
            if includesDatedAbsences {
                let absences = confirmed.filter { $0.operation.recordType == PracticeClientAbsenceSyncWire.recordType }
                try PracticeClientAbsenceSync.acknowledgeExact(absences, for: binding, zone: timeZone, in: db)
            }
            if includesDatedBlackouts {
                let blackouts = confirmed.filter { $0.operation.recordType == PracticeBlackoutSyncWire.recordType }
                if !blackouts.isEmpty { try PracticeBlackoutSync.acknowledgeExact(blackouts, for: binding, zone: timeZone, in: db) }
            }
            if includesSessionNotes {
                let notes = confirmed.filter { PracticeSessionNoteReplayRevision.recordTypes.contains($0.operation.recordType) }
                if !notes.isEmpty { try PracticeSessionNoteSyncOutbox.acknowledgeExact(notes, for: binding, in: db) }
            }
            if includesSessionAttention {
                let attention = confirmed.filter { $0.operation.recordType == PracticeSessionAttentionSyncWire.recordType }
                if !attention.isEmpty {
                    try PracticeSessionAttentionSyncOutbox.acknowledgeExact(attention, for: binding, in: self, db: db)
                }
            }
            if includesRecurringStopChoices {
                let stops = confirmed.filter { $0.operation.recordType == PracticeRecurringAttendeeWire.stopType }
                if !stops.isEmpty {
                    try PracticeRecurringFirstStopDelivery.acknowledge(stops, for: binding, zone: timeZone, in: db)
                }
                let choices = confirmed.filter { $0.operation.recordType == PracticeRecurringStopChoices.recordType }
                if !choices.isEmpty {
                    try PracticeRecurringStopChoiceDelivery.acknowledge(choices, for: binding, zone: timeZone, in: db)
                }
            }
        }
    }

    /// Applies a complete ordinary fetch under its accepted binding. A booking
    /// whose client root is missing or quarantined stays in the exact receipt
    /// journal until that dependency is ready. Unsupported streams retain
    /// exact replay evidence without applying any of the rejected batch.
    public func applyReceivedPracticeSyncOperations(_ operations: [PracticeSyncStoredOperation],
                                                    for binding: PracticeSyncBinding) throws {
        let rejected: PracticeSyncImportError? = try db.write { db in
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
                return .unsupportedStream(stream)
            } catch PracticeSyncImportError.unsupportedPayload {
                try PracticeBookingSyncEngineState.recordMalformedReplay(operations, for: binding, in: db)
                return .unsupportedPayload
            }
        }
        if let rejected { throw rejected }
    }

    func applyReceivedPracticeSyncOperations(_ operations: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding,
                                             in db: Database) throws {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        var profiles: [PracticeSyncStoredOperation] = []
        var bookings: [PracticeSyncStoredOperation] = []
        var absences: [PracticeSyncStoredOperation] = []
        var blackouts: [PracticeSyncStoredOperation] = []
        var notes: [PracticeSyncStoredOperation] = []
        var attention: [PracticeSyncStoredOperation] = []
        var recurringAttendees: [PracticeSyncStoredOperation] = []
        for entry in operations {
            try PracticeBookingSync.requireAddress(entry, for: binding)
            switch entry.operation.recordType {
            case PracticeProfileSyncWire.recordType: profiles.append(entry)
            case PracticeBookingSyncWire.recordType: bookings.append(entry)
            case PracticeClientAbsenceSyncWire.recordType: absences.append(entry)
            case PracticeBlackoutSyncWire.recordType: blackouts.append(entry)
            case PracticeSessionNoteSyncWire.recordType, PracticeSessionNoteResolutionRecords.recordType: notes.append(entry)
            case PracticeSessionAttentionSyncWire.recordType: attention.append(entry)
            case PracticeRecurringAttendeeWire.planType, PracticeRecurringAttendeeWire.stopType,
                 PracticeRecurringStopChoices.recordType:
                recurringAttendees.append(entry)
            default: throw PracticeSyncImportError.unsupportedStream(entry.operation.recordType)
            }
        }

        for entry in operations { try requireMaterializedStreamEvidence(for: entry, binding: binding, in: db) }
        // The profile receiver journals all profiles before projecting them.
        // Stage the other streams first so same-ID conflicts cannot project a winner.
        let (_, confirmed) = try rememberReceivedBookingSyncOperations(bookings, for: binding, in: db)
        try PracticeClientAbsenceSync.remember(absences, for: binding, zone: timeZone, in: db)
        try PracticeBlackoutSync.remember(blackouts, for: binding, zone: timeZone, in: db)
        try PracticeSessionNoteSyncInbox.remember(notes, for: binding, in: db)
        try PracticeSessionAttentionSyncInbox.remember(attention, for: binding, zone: timeZone, in: db)
        try PracticeRecurringAttendeeReplay.remember(recurringAttendees, for: binding, zone: timeZone, in: db)
        try applyReceivedProfileSyncOperations(profiles, for: binding, in: db)
        let staged = try PracticeBookingSync.stagedOperations(for: binding, in: db)
        if !staged.isEmpty { try replayBookingOperations(staged, deferringUnreadyClients: true, in: db) }
        try PracticeRecurringAttendeeReplay.applyReady(for: binding, zone: timeZone, in: db)
        try PracticeClientAbsenceSync.applyReady(for: binding, zone: timeZone, in: db)
        try PracticeBlackoutSync.applyReady(for: binding, zone: timeZone, in: db)
        try PracticeSessionNoteSyncInbox.applyReady(for: binding, in: db)
        try PracticeSessionAttentionSyncInbox.applyReady(for: binding, in: self, db: db)
        try PracticeBookingSync.acknowledge(confirmed, for: binding, in: db)
    }

    private func requireMaterializedStreamEvidence(for entry: PracticeSyncStoredOperation, binding: PracticeSyncBinding,
                                                   in db: Database) throws {
        let id = entry.operation.id
        var types = try String.fetchAll(db, sql: """
            SELECT ? WHERE EXISTS(SELECT 1 FROM appointment_op WHERE id = ?)
            UNION ALL
            SELECT ? WHERE EXISTS(SELECT 1 FROM client_profile_op WHERE id = ?)
            UNION ALL
            SELECT ? WHERE EXISTS(SELECT 1 FROM session_attention_op WHERE id = ?)
            UNION ALL
            SELECT ? WHERE EXISTS(SELECT 1 FROM trainer_block_op WHERE id = ?)
            UNION ALL
            SELECT ? WHERE EXISTS(SELECT 1 FROM scheduled_drop_in WHERE id = ?)
            UNION ALL
            SELECT ? WHERE EXISTS(SELECT 1 FROM scheduled_drop_in_stop WHERE id = ?)
            UNION ALL
            SELECT ? WHERE EXISTS(SELECT 1 FROM scheduled_drop_in_stop_choice WHERE id = ?)
            """, arguments: [PracticeBookingSyncWire.recordType, id, PracticeProfileSyncWire.recordType, id,
                              PracticeSessionAttentionSyncWire.recordType, id, PracticeBlackoutSyncWire.recordType, id,
                              PracticeRecurringAttendeeWire.planType, id, PracticeRecurringAttendeeWire.stopType, id,
                              PracticeRecurringStopChoices.recordType, id])
        if let stored = try ClientScheduleRecords.storedOperation(id, in: db) {
            let absence = PracticeClientAbsenceSyncWire(clientID: stored.clientID, change: stored.change)
            types.append(absence == nil ? PracticeWeeklyScheduleSyncRevision.availabilityType : PracticeClientAbsenceSyncWire.recordType)
        }
        if let noteType = try PracticeSessionNoteSyncInbox.materializedRecordType(for: id, in: db) {
            types.append(noteType)
        }
        let noteTypes = PracticeSessionNoteReplayRevision.recordTypes
        let incomingTypes = noteTypes.contains(entry.operation.recordType) ? noteTypes : [entry.operation.recordType]
        let otherTypes = Set(types).subtracting(incomingTypes)
        guard !otherTypes.isEmpty else { return }
        let variants = try PracticeBookingSync.variants(for: id, in: db)
        for variant in variants { try PracticeBookingSync.requireAddress(variant, for: binding, allowBaseline: true) }
        let recordedTypes = Set(variants.map(\.operation.recordType))
        for missing in otherTypes.subtracting(recordedTypes) {
            // Portable history or local enrollment can retain the exact ordinary payload
            // independently of the journal. Normalized rows alone cannot attest to those bytes.
            if noteTypes.contains(missing), try PracticeSessionNoteSyncInbox.reservePortableEvidence(for: id,
                recordType: missing, binding: binding, in: db) { continue }
            if try PracticeRecurringAttendeeReplay.reserveMaterializedEvidence(for: id, recordType: missing,
                binding: binding, in: db) { continue }
            throw PracticeSyncError.operationIdentityCollision
        }
    }
}
