import Foundation
import GRDB

extension PracticeStore {
    /// The recurring end-date trial includes first stops and their reviewed choices.
    public func pendingPracticeSyncOperations(for binding: PracticeSyncBinding, includesClientProfiles: Bool,
                                              includesDatedAbsences: Bool = false, includesDatedBlackouts: Bool = false,
                                              includesSessionNotes: Bool = false, includesSessionAttention: Bool = false,
                                              includesRecurringStopChoices: Bool = false,
                                              includesSoloAttendanceChoices: Bool = false,
                                              includesFirstSoloPrepaidAttendance: Bool = false,
                                              allowsNoShowOnConcurrentStandaloneMove: Bool = false,
                                              includesSequentialNoShowClear: Bool = false,
                                              includesScopedRecurringPlanRoots: Bool = false,
                                              includesSessionPricing: Bool = false)
        throws -> [PracticeSyncStoredOperation] {
        try db.read { db in
            let state = try PracticeBookingSyncEngineState.read(for: binding, in: db)
            // Keep the pending work while the engine checks the restore head.
            guard (state?["restore_pending"] as Bool?) != true,
                  (state?["replay_block"] as Data?) == nil,
                  try !PracticeInitiatingReplacementHoldRecords.isHeld(in: db) else { return [] }
            let profiles = includesClientProfiles ? try PracticeProfileSyncOutbox.pending(for: binding, in: db) : []
            let pricing = includesSessionPricing
                ? try PracticeSessionPricingSync.pending(for: binding, in: db) : []
            let pricingChoices = includesSessionPricing
                ? try PracticeSessionPricingChoiceSync.pending(for: binding, in: db) : []
            let bookings = try PracticeBookingSync.pending(for: binding, in: db)
            let weekly = try PracticeWeeklyScheduleSyncOutbox.pending(for: binding, in: db)
            let groups = try PracticeGroupSync.pending(for: binding, in: db)
            let ownerChoices = try PracticeGroupOwnerEligibilitySync.pending(for: binding, in: db)
            let standing = try PracticeStandingRootSync.pending(for: binding, zone: timeZone, in: db)
            let standingCommands = try PracticeStandingCommandSync.pending(for: binding, zone: timeZone, in: db)
            let planned = try PracticePlannedAttendeeSync.pending(for: binding, in: db)
            let recurringPlans = try PracticeRecurringAttendeeOutbox.pendingPlans(for: binding, zone: timeZone, in: db)
            let recurringEdits = try PracticeRecurringAttendeeChanges.pending(for: binding, in: db)
            let absences = includesDatedAbsences ? try PracticeClientAbsenceSync.pending(for: binding, zone: timeZone, in: db) : []
            let blackouts = includesDatedBlackouts ? try PracticeBlackoutSync.pending(for: binding, zone: timeZone, in: db) : []
            let notes = includesSessionNotes ? try PracticeSessionNoteSyncOutbox.pendingIncludingResolutions(for: binding, in: db) : []
            let attention = includesSessionAttention
                ? try PracticeSessionAttentionSyncOutbox.pending(for: binding, ordinaryDelivery: true, in: self, db: db) : []
            let recurringStops = includesRecurringStopChoices
                ? try PracticeRecurringFirstStopDelivery.pending(for: binding, zone: timeZone, in: db) : []
            let recurringChoices = includesRecurringStopChoices
                ? try PracticeRecurringStopChoiceDelivery.pending(for: binding, zone: timeZone, in: db) : []
            let scopedRecurringPlans = includesScopedRecurringPlanRoots
                ? try PracticeRecurringScopedPlanRootDelivery.pending(for: binding, in: self, db: db) : []
            let usesSoloAttendance = includesSoloAttendanceChoices
            let usesPaidAttendance = includesFirstSoloPrepaidAttendance
            let usesMixedConflict = usesSoloAttendance && usesPaidAttendance
            let soloAttendance = usesSoloAttendance ? try PracticeSoloAttendanceTypedOutbox.pending(for: binding,
                includesMixedConflict: usesMixedConflict,
                allowsNoShowOnConcurrentStandaloneMove: allowsNoShowOnConcurrentStandaloneMove, in: self, db: db) : []
            let soloChoices = usesSoloAttendance ? try PracticeSoloAttendanceConflictSync.pendingSettlements(for: binding, in: self, db: db) : []
            let movedVisitChoices = usesSoloAttendance && allowsNoShowOnConcurrentStandaloneMove
                ? try PracticeAttendanceMoveKeepSync.pending(for: binding, in: db) : []
            let noShowClears = usesSoloAttendance && includesSequentialNoShowClear
                ? try PracticeSoloAttendanceClearDelivery.pending(for: binding, in: self, db: db) : []
            let ledgerEntries = usesPaidAttendance
                ? try PracticeLedgerSyncOutbox.pendingOrdinary(for: binding, in: self, db: db) : []
            let prepaid = usesPaidAttendance
                ? try PracticeSoloPrepaidAttendanceSyncOutbox.pending(for: binding,
                    includesMixedConflict: usesMixedConflict, in: self, db: db) : []
            let mixedChoices = usesMixedConflict
                ? try PracticeSoloMixedAttendanceChoiceDelivery.pending(for: binding, in: self, db: db) : []
            let directChoices = usesPaidAttendance
                ? try PracticeDirectPrepaidChoiceSync.pending(for: binding, in: self, db: db) : []
            let queues: [[PracticeSyncStoredOperation]] = [
                pricing, pricingChoices, profiles, bookings, absences, blackouts, notes, attention,
                scopedRecurringPlans, recurringStops, recurringChoices, groups, ownerChoices, standing,
                standingCommands, weekly, planned, recurringPlans, recurringEdits, soloAttendance,
                soloChoices, movedVisitChoices, noShowClears, ledgerEntries, prepaid, mixedChoices, directChoices,
            ]
            return queues.flatMap { $0 }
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

    /// Returns the number of changes that require a reader refresh. Exact
    /// acknowledgment can make a scoped attendance or review action available.
    @discardableResult
    public func acknowledgeVerifiedPracticeSyncOperations(_ confirmed: [PracticeSyncStoredOperation],
                                                           for binding: PracticeSyncBinding, includesDatedAbsences: Bool = false,
                                                           includesDatedBlackouts: Bool = false,
                                                           includesSessionNotes: Bool, includesSessionAttention: Bool = false,
                                                           includesRecurringStopChoices: Bool = false,
                                                           includesSoloAttendanceChoices: Bool = false,
                                                           replaysStagedSoloAttendance: Bool = false,
                                                           includesFirstSoloPrepaidAttendance: Bool = false,
                                                           allowsNoShowOnConcurrentStandaloneMove: Bool = false,
                                                           includesSequentialNoShowClear: Bool = false,
                                                           includesScopedRecurringPlanRoots: Bool = false,
                                                           includesSessionPricing: Bool = false) throws -> Int {
        try db.write { db in
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            for entry in confirmed { try PracticeBookingSync.requireAddress(entry, for: binding) }
            let bookings = confirmed.filter { PracticeBookingSyncWire.recordTypes.contains($0.operation.recordType) }
            let usesPaidAttendance = includesFirstSoloPrepaidAttendance
            let usesMixedConflict = usesPaidAttendance && includesSoloAttendanceChoices
            let usesMovedVisitChoices = includesSoloAttendanceChoices && allowsNoShowOnConcurrentStandaloneMove
            let usesNoShowClear = includesSoloAttendanceChoices && includesSequentialNoShowClear
            let usesScopedRecurringPlans = includesScopedRecurringPlanRoots
            let verifiedBookings = try PracticeBookingSync.acknowledgeExact(bookings, for: binding, in: db)
            let acknowledgedBookings: Set<UUID>
            if (replaysStagedSoloAttendance || usesPaidAttendance || usesScopedRecurringPlans),
               try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil {
                acknowledgedBookings = verifiedBookings
            } else {
                acknowledgedBookings = []
            }
            let profiles = confirmed.filter { $0.operation.recordType == PracticeProfileSyncWire.recordType }
            for receipt in profiles {
                if let local = try PracticeProfileSyncOutbox.entry(for: receipt.operation.id, in: db), local != receipt {
                    throw PracticeSyncError.operationIdentityCollision
                }
            }
            try PracticeProfileSyncOutbox.acknowledge(profiles.map(\.address), for: binding, in: db)
            let weekly = confirmed.filter { PracticeWeeklyScheduleSyncRevision.recordTypes.contains($0.operation.recordType) }
            try PracticeWeeklyScheduleSyncOutbox.acknowledgeExact(weekly, for: binding, in: db)
            let groups = confirmed.filter { $0.operation.recordType == PracticeGroupSync.recordType }
            try PracticeGroupSync.acknowledge(groups, for: binding, in: db)
            let ownerChoices = confirmed.filter { $0.operation.recordType == PracticeGroupOwnerEligibilitySync.recordType }
            try PracticeGroupOwnerEligibilitySync.acknowledgeExact(ownerChoices, for: binding, in: db)
            let standing = confirmed.filter { $0.operation.recordType == PracticeStandingRootSync.recordType }
            try PracticeStandingRootSync.acknowledgeExact(standing, for: binding, in: db)
            let standingCommands = confirmed.filter { $0.operation.recordType == PracticeStandingCommandSync.recordType }
            try PracticeStandingCommandSync.acknowledgeExact(standingCommands, for: binding, zone: timeZone, in: db)
            let plans = confirmed.filter { $0.operation.recordType == PracticeRecurringAttendeeWire.planType }
            try PracticeRecurringAttendeeOutbox.acknowledgePlans(plans, for: binding, zone: timeZone, in: db)
            let recurringEdits = confirmed.filter { PracticeRecurringAttendeeChanges.Kind(rawValue: $0.operation.recordType) != nil }
            try PracticeRecurringAttendeeChanges.acknowledge(recurringEdits, for: binding, in: db)
            let planned = confirmed.filter { $0.operation.recordType == PracticePlannedAttendeeSync.recordType }
            try PracticePlannedAttendeeSync.acknowledge(planned, for: binding, in: db)
            var pricingProjected = 0
            if includesSessionPricing {
                let pricing = confirmed.filter { $0.operation.recordType == PracticeSessionPricingSync.recordType }
                let choices = confirmed.filter { PracticeSessionPricingChoiceSync.recordTypes.contains($0.operation.recordType) }
                if !pricing.isEmpty || !choices.isEmpty {
                    if !pricing.isEmpty { try PracticeSessionPricingSync.acknowledge(pricing, for: binding, in: db) }
                    if !choices.isEmpty { try PracticeSessionPricingChoiceSync.acknowledge(choices, for: binding, in: db) }
                    pricingProjected = try applyReadySessionPricing(for: binding, in: db)
                    if pricingProjected > 0 {
                        try applyReceivedProfileSyncOperations([], for: binding, defersMissingPricingPlans: true, in: db)
                    }
                }
            }
            if includesDatedAbsences {
                let absences = confirmed.filter { $0.operation.recordType == PracticeClientAbsenceSyncWire.recordType }
                try PracticeClientAbsenceSync.acknowledgeExact(absences, for: binding, zone: timeZone, in: db)
            }
            if includesDatedBlackouts {
                let blackouts = confirmed.filter { PracticeBlackoutSyncWire.recordTypes.contains($0.operation.recordType) }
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
            if usesScopedRecurringPlans {
                let plans = confirmed.filter { $0.operation.recordType == PracticeRecurringScopedPlanRootWire.recordType }
                if !plans.isEmpty { try PracticeRecurringScopedPlanRootDelivery.acknowledge(plans, for: binding, zone: timeZone, in: db) }
            }
            let zeroAttendance = confirmed.filter { $0.operation.recordType == PracticeSoloAttendanceSyncWire.recordType }
            var acknowledgedNoShows = 0
            if includesSoloAttendanceChoices {
                if !zeroAttendance.isEmpty {
                    acknowledgedNoShows = try PracticeSoloAttendanceTypedOutbox.acknowledge(zeroAttendance, for: binding,
                        includesMixedConflict: usesMixedConflict,
                        allowsNoShowOnConcurrentStandaloneMove: allowsNoShowOnConcurrentStandaloneMove, in: self, db: db)
                }
                let choices = try confirmed.filter(PracticeSoloAttendanceConflictSync.isSettlementReceipt)
                try PracticeSoloAttendanceConflictSync.acknowledgeSettlements(choices, for: binding, in: self, db: db)
            }
            if usesMovedVisitChoices {
                let choices = confirmed.filter { $0.operation.recordType == PracticeAttendanceMoveKeepSync.recordType }
                if !choices.isEmpty { try PracticeAttendanceMoveKeepSync.acknowledge(choices, for: binding, in: db) }
            }
            if usesNoShowClear {
                let clears = confirmed.filter { $0.operation.recordType == PracticeSoloAttendanceClearSyncWire.recordType }
                if !clears.isEmpty { try PracticeSoloAttendanceClearDelivery.acknowledge(clears, for: binding, in: self, db: db) }
            }
            let noShowActionChanges = usesNoShowClear ? acknowledgedNoShows : 0
            let prepaid = confirmed.filter { $0.operation.recordType == PracticeSoloPrepaidAttendanceSyncWire.recordType }
            let ledgerEntries = usesPaidAttendance
                ? confirmed.filter { PracticeLedgerSyncWire.ordinaryRecordTypes.contains($0.operation.recordType) } : []
            var acknowledgedPaid = 0
            var ledgerProjected = 0
            if usesPaidAttendance {
                try PracticeLedgerSyncOutbox.acknowledgeOrdinary(ledgerEntries, for: binding, in: self, db: db)
                ledgerProjected = try applyReadyOrdinaryLedger(for: binding, in: db)
                if !prepaid.isEmpty {
                    acknowledgedPaid = try PracticeSoloPrepaidAttendanceSyncOutbox.acknowledge(prepaid, for: binding,
                        includesMixedConflict: usesMixedConflict, in: self, db: db)
                }
                let choices = confirmed.filter { $0.operation.recordType == PracticeDirectPrepaidChoiceSync.recordType }
                if !choices.isEmpty {
                    try PracticeDirectPrepaidChoiceSync.acknowledge(choices, for: binding, in: self, db: db)
                }
            }
            if usesMixedConflict {
                let choices = confirmed.filter { $0.operation.recordType == PracticeSoloMixedAttendanceChoiceDelivery.recordType }
                if !choices.isEmpty {
                    try PracticeSoloMixedAttendanceChoiceDelivery.acknowledge(choices, for: binding, in: self, db: db)
                }
            }
            let acknowledgedLedger = try !ledgerEntries.isEmpty && PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil
            if acknowledgedBookings.isEmpty && !acknowledgedLedger {
                var projected = pricingProjected + ledgerProjected
                if usesMixedConflict, !zeroAttendance.isEmpty || !prepaid.isEmpty {
                    projected += try PracticeSoloMixedAttendanceChoiceDelivery.applyReady(for: binding, in: self, db: db)
                }
                if usesPaidAttendance, !prepaid.isEmpty {
                    projected += try PracticeDirectPrepaidChoiceSync.applyReady(for: binding, in: self, db: db)
                }
                if usesMovedVisitChoices, !zeroAttendance.isEmpty {
                    projected += try PracticeAttendanceMoveKeepSync.applyReady(for: binding, in: self, db: db)
                }
                if usesNoShowClear, !zeroAttendance.isEmpty {
                    projected += try PracticeSoloAttendanceClearSyncInbox.applyReadyOrdinary(for: binding, in: self, db: db)
                }
                if usesPaidAttendance { projected += try applyReadyOrdinaryLedger(for: binding, in: db) }
                return projected + acknowledgedPaid + noShowActionChanges
            }
            var projected = pricingProjected + ledgerProjected
            if usesMixedConflict {
                projected += try PracticeSoloMixedAttendanceConflictSync.applyReady(for: binding, in: self, db: db)
            }
            if replaysStagedSoloAttendance {
                projected += try PracticeSoloAttendanceConflictSync.applyReady(for: binding, in: self, db: db,
                    allowsNoShowOnConcurrentStandaloneMove: includesSoloAttendanceChoices && allowsNoShowOnConcurrentStandaloneMove,
                    allowsSequentialNoShowClear: usesNoShowClear)
            }
            if usesPaidAttendance {
                projected += try PracticeSoloPrepaidAttendanceSyncInbox.applyReady(for: binding, in: self, db: db)
            }
            if usesMixedConflict {
                projected += try PracticeSoloMixedAttendanceChoiceDelivery.applyReady(for: binding, in: self, db: db)
            }
            if usesPaidAttendance {
                projected += try PracticeDirectPrepaidChoiceSync.applyReady(for: binding, in: self, db: db)
            }
            if usesMovedVisitChoices {
                projected += try PracticeAttendanceMoveKeepSync.applyReady(for: binding, in: self, db: db)
            }
            if usesNoShowClear {
                projected += try PracticeSoloAttendanceClearSyncInbox.applyReadyOrdinary(for: binding, in: self, db: db)
            }
            if usesScopedRecurringPlans {
                projected += try applyReadyScopedRecurringPlans(for: binding, in: db)
            }
            if usesPaidAttendance { projected += try applyReadyOrdinaryLedger(for: binding, in: db) }
            let bookingActionChanges = usesPaidAttendance || includesSoloAttendanceChoices || usesScopedRecurringPlans
                ? acknowledgedBookings.count : 0
            return projected + acknowledgedPaid + bookingActionChanges + noShowActionChanges
        }
    }

    /// Applies a complete ordinary fetch under its accepted binding. A booking
    /// whose client root is missing or quarantined stays in the exact receipt
    /// journal until that dependency is ready. Unsupported streams retain
    /// exact replay evidence without applying any of the rejected batch.
    public func applyReceivedPracticeSyncOperations(_ operations: [PracticeSyncStoredOperation],
                                                    for binding: PracticeSyncBinding,
                                                    includesSoloAttendanceChoices: Bool = false,
                                                    includesFirstSoloPrepaidAttendance: Bool = false,
                                                    allowsNoShowOnConcurrentStandaloneMove: Bool = false,
                                                    includesSequentialNoShowClear: Bool = false,
                                                    includesScopedRecurringPlanRoots: Bool = false,
                                                    includesSessionPricing: Bool = false) throws {
        let rejected: PracticeSyncImportError? = try db.write { db in
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            for operation in operations { try PracticeBookingSync.requireAddress(operation, for: binding) }
            do {
                try db.inSavepoint {
                    let retriesBlockedPaidReplay = try includesFirstSoloPrepaidAttendance
                        && PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) != nil
                    let retriesBlockedPricing = try includesSessionPricing
                        && PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) != nil
                    let retriesBlockedMovedAttendance = try includesSoloAttendanceChoices && allowsNoShowOnConcurrentStandaloneMove
                        && PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) != nil
                    let retriesBlockedClear = try includesSoloAttendanceChoices && includesSequentialNoShowClear
                        && PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) != nil
                    let retriesBlockedRecurringPlan = try includesScopedRecurringPlanRoots
                        && PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) != nil
                    try applyReceivedPracticeSyncOperations(operations, for: binding,
                        includesSoloAttendanceChoices: includesSoloAttendanceChoices,
                        includesFirstSoloPrepaidAttendance: includesFirstSoloPrepaidAttendance,
                        allowsNoShowOnConcurrentStandaloneMove: allowsNoShowOnConcurrentStandaloneMove,
                        includesSequentialNoShowClear: includesSequentialNoShowClear,
                        includesScopedRecurringPlanRoots: includesScopedRecurringPlanRoots,
                        includesSessionPricing: includesSessionPricing, in: db)
                    try PracticeBookingSyncEngineState.recordProcessedReplay(operations, for: binding, in: db)
                    if retriesBlockedPricing, try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil {
                        _ = try applyReadySessionPricing(for: binding, in: db)
                        try applyReceivedProfileSyncOperations([], for: binding, defersMissingPricingPlans: true, in: db)
                    }
                    if retriesBlockedRecurringPlan {
                        _ = try applyReadyScopedRecurringPlans(for: binding, in: db)
                    }
                    if retriesBlockedPaidReplay, try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil {
                        if includesSoloAttendanceChoices {
                            _ = try PracticeSoloMixedAttendanceConflictSync.applyReady(for: binding, in: self, db: db)
                        }
                        _ = try PracticeSoloPrepaidAttendanceSyncInbox.applyReady(for: binding, in: self, db: db)
                        if includesSoloAttendanceChoices {
                            _ = try PracticeSoloMixedAttendanceChoiceDelivery.applyReady(for: binding, in: self, db: db)
                        }
                        _ = try PracticeDirectPrepaidChoiceSync.applyReady(for: binding, in: self, db: db)
                        _ = try applyReadyOrdinaryLedger(for: binding, in: db)
                    }
                    if retriesBlockedMovedAttendance || retriesBlockedClear,
                       try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil {
                        _ = try PracticeSoloAttendanceConflictSync.applyReady(for: binding, in: self, db: db,
                            allowsNoShowOnConcurrentStandaloneMove: allowsNoShowOnConcurrentStandaloneMove,
                            allowsSequentialNoShowClear: includesSequentialNoShowClear)
                        if retriesBlockedMovedAttendance {
                            _ = try PracticeAttendanceMoveKeepSync.applyReady(for: binding, in: self, db: db)
                        }
                        if retriesBlockedClear {
                            _ = try PracticeSoloAttendanceClearSyncInbox.applyReadyOrdinary(for: binding, in: self, db: db)
                        }
                    }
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
                                             includesSoloAttendanceChoices: Bool = false,
                                             includesFirstSoloPrepaidAttendance: Bool = false,
                                             allowsNoShowOnConcurrentStandaloneMove: Bool = false,
                                             includesSequentialNoShowClear: Bool = false,
                                             includesScopedRecurringPlanRoots: Bool = false,
                                             includesSessionPricing: Bool = false,
                                             in db: Database) throws {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        let usesSoloAttendance = includesSoloAttendanceChoices
        let usesPaidAttendance = includesFirstSoloPrepaidAttendance
        let usesSessionPricing = includesSessionPricing
        var pricing: [PracticeSyncStoredOperation] = []
        var pricingChoices: [PracticeSyncStoredOperation] = []
        var profiles: [PracticeSyncStoredOperation] = []
        var bookings: [PracticeSyncStoredOperation] = []
        var weekly: [PracticeSyncStoredOperation] = []
        var groups: [PracticeSyncStoredOperation] = []
        var ownerChoices: [PracticeSyncStoredOperation] = []
        var standing: [PracticeSyncStoredOperation] = []
        var standingCommands: [PracticeSyncStoredOperation] = []
        var absences: [PracticeSyncStoredOperation] = []
        var blackouts: [PracticeSyncStoredOperation] = []
        var notes: [PracticeSyncStoredOperation] = []
        var attention: [PracticeSyncStoredOperation] = []
        var planned: [PracticeSyncStoredOperation] = []
        var recurringAttendees: [PracticeSyncStoredOperation] = []
        var recurringEdits: [PracticeSyncStoredOperation] = []
        var scopedRecurringPlans: [PracticeSyncStoredOperation] = []
        var soloAttendance: [PracticeSyncStoredOperation] = []
        var prepaidAttendance: [PracticeSyncStoredOperation] = []
        var ledgerEntries: [PracticeSyncStoredOperation] = []
        var mixedChoices: [PracticeSyncStoredOperation] = []
        var directChoices: [PracticeSyncStoredOperation] = []
        var movedVisitChoices: [PracticeSyncStoredOperation] = []
        var noShowClears: [PracticeSyncStoredOperation] = []
        let usesMixedConflict = usesSoloAttendance && usesPaidAttendance
        let usesMovedVisitChoices = usesSoloAttendance && allowsNoShowOnConcurrentStandaloneMove
        let usesNoShowClear = usesSoloAttendance && includesSequentialNoShowClear
        let usesScopedRecurringPlans = includesScopedRecurringPlanRoots
        for entry in operations {
            try PracticeBookingSync.requireAddress(entry, for: binding)
            switch entry.operation.recordType {
            case PracticeProfileSyncWire.recordType: profiles.append(entry)
            case PracticeSessionPricingSync.recordType where usesSessionPricing: pricing.append(entry)
            case let type where usesSessionPricing && PracticeSessionPricingChoiceSync.recordTypes.contains(type):
                pricingChoices.append(entry)
            case let type where PracticeBookingSyncWire.recordTypes.contains(type): bookings.append(entry)
            case PracticeGroupSync.recordType: groups.append(entry)
            case PracticeGroupOwnerEligibilitySync.recordType: ownerChoices.append(entry)
            case PracticeStandingRootSync.recordType: standing.append(entry)
            case PracticeStandingCommandSync.recordType: standingCommands.append(entry)
            case let type where PracticeWeeklyScheduleSyncRevision.recordTypes.contains(type): weekly.append(entry)
            case PracticeClientAbsenceSyncWire.recordType: absences.append(entry)
            case let type where PracticeBlackoutSyncWire.recordTypes.contains(type): blackouts.append(entry)
            case PracticeSessionNoteSyncWire.recordType, PracticeSessionNoteResolutionRecords.recordType: notes.append(entry)
            case PracticeSessionAttentionSyncWire.recordType: attention.append(entry)
            case PracticePlannedAttendeeSync.recordType: planned.append(entry)
            case PracticeRecurringAttendeeWire.planType, PracticeRecurringAttendeeWire.stopType,
                 PracticeRecurringStopChoices.recordType:
                recurringAttendees.append(entry)
            case let type where PracticeRecurringAttendeeChanges.Kind(rawValue: type) != nil:
                recurringEdits.append(entry)
            case PracticeRecurringScopedPlanRootWire.recordType where usesScopedRecurringPlans:
                scopedRecurringPlans.append(entry)
            case PracticeSoloAttendanceSyncWire.recordType where usesSoloAttendance:
                soloAttendance.append(entry)
            case PracticeSoloPrepaidAttendanceSyncWire.recordType where usesPaidAttendance:
                prepaidAttendance.append(entry)
            case let type where usesPaidAttendance && PracticeLedgerSyncWire.ordinaryRecordTypes.contains(type):
                if try PracticeLedgerSyncWire.isOrdinaryReceipt(entry) {
                    ledgerEntries.append(entry)
                } else if usesSoloAttendance, try PracticeSoloAttendanceConflictSync.isSettlementReceipt(entry) {
                    soloAttendance.append(entry)
                } else {
                    throw PracticeSyncImportError.unsupportedStream(entry.operation.recordType)
                }
            case PracticeSoloMixedAttendanceChoiceDelivery.recordType where usesMixedConflict:
                mixedChoices.append(entry)
            case PracticeDirectPrepaidChoiceSync.recordType where usesPaidAttendance:
                directChoices.append(entry)
            case PracticeAttendanceMoveKeepSync.recordType where usesMovedVisitChoices:
                movedVisitChoices.append(entry)
            case PracticeSoloAttendanceClearSyncWire.recordType where usesNoShowClear:
                noShowClears.append(entry)
            case PracticeLedgerSyncWire.recordType where usesSoloAttendance:
                guard try PracticeSoloAttendanceConflictSync.isSettlementReceipt(entry)
                else { throw PracticeSyncImportError.unsupportedStream(entry.operation.recordType) }
                soloAttendance.append(entry)
            default: throw PracticeSyncImportError.unsupportedStream(entry.operation.recordType)
            }
        }

        for entry in operations {
            try requireMaterializedStreamEvidence(for: entry, binding: binding,
                protectsLedger: usesSoloAttendance || usesPaidAttendance || usesSessionPricing, in: db)
        }
        // The profile receiver journals all profiles before projecting them.
        // Stage the other streams first so same-ID conflicts cannot project a winner.
        let confirmed = try rememberReceivedBookingSyncOperations(bookings, for: binding, in: db)
        try PracticeClientAbsenceSync.remember(absences, for: binding, zone: timeZone, in: db)
        try PracticeBlackoutSync.remember(blackouts, for: binding, zone: timeZone, in: db)
        try PracticeSessionNoteSyncInbox.remember(notes, for: binding, in: db)
        try PracticeSessionAttentionSyncInbox.remember(attention, for: binding, zone: timeZone, in: db)
        if !scopedRecurringPlans.isEmpty {
            let blocked = try PracticeBookingSyncEngineState.readReplayBlock(for: binding, in: db)
            try PracticeScopedRecurringPlanRootReplay.remember(scopedRecurringPlans, conflictingWith: blocked,
                for: binding, zone: timeZone, in: db)
        }
        try PracticeRecurringAttendeeReplay.remember(recurringAttendees, for: binding, zone: timeZone, in: db)
        try PracticeRecurringAttendeeChanges.remember(recurringEdits, for: binding, zone: timeZone, in: db)
        try PracticePlannedAttendeeSync.remember(planned, for: binding, in: db)
        try PracticeGroupOwnerEligibilitySync.remember(ownerChoices, for: binding, zone: timeZone, in: db)
        if usesSoloAttendance { try PracticeSoloAttendanceConflictSync.remember(soloAttendance, for: binding, in: db) }
        if !noShowClears.isEmpty { try PracticeSoloAttendanceClearSyncInbox.remember(noShowClears, for: binding, in: db) }
        if usesPaidAttendance {
            try PracticeLedgerSyncReplay.remember(ledgerEntries, for: binding, in: db)
            try PracticeSoloPrepaidAttendanceSyncInbox.remember(prepaidAttendance, for: binding, in: db)
        }
        if usesMixedConflict { try PracticeSoloMixedAttendanceChoiceDelivery.remember(mixedChoices, for: binding, in: db) }
        if usesPaidAttendance { try PracticeDirectPrepaidChoiceSync.remember(directChoices, for: binding, in: db) }
        if !movedVisitChoices.isEmpty { try PracticeAttendanceMoveKeepSync.remember(movedVisitChoices, for: binding, in: db) }
        if usesSessionPricing {
            try PracticeSessionPricingSync.remember(pricing, for: binding, in: db)
            try PracticeSessionPricingChoiceSync.remember(pricingChoices, for: binding, in: db)
            _ = try applyReadySessionPricing(for: binding, in: db)
        }
        try applyReceivedProfileSyncOperations(profiles, for: binding, defersMissingPricingPlans: true, in: db)
        try PracticeWeeklyScheduleSyncInbox.apply(weekly, for: binding, in: db)
        try PracticeGroupSync.remember(groups, for: binding, zone: timeZone, in: db)
        try PracticeStandingRootSync.remember(standing, for: binding, zone: timeZone, in: db)
        try PracticeStandingCommandSync.remember(standingCommands, for: binding, zone: timeZone, in: db)
        try PracticeStandingRootSync.applyReady(for: binding, zone: timeZone, in: db)
        try applyStagedBookingSyncOperations(for: binding, in: db)
        while true {
            let groupsApplied = try PracticeGroupSync.applyReady(for: binding, in: self, db: db)
            if groupsApplied > 0 {
                try applyReceivedProfileSyncOperations([], for: binding, defersMissingPricingPlans: true, in: db)
            }
            try PracticeStandingRootSync.applyReady(for: binding, zone: timeZone, in: db)
            let commandsApplied = try PracticeStandingCommandSync.applyReady(for: binding, in: self, db: db)
            let ownerChoicesApplied = try PracticeGroupOwnerEligibilitySync.applyReady(for: binding, zone: timeZone, in: db)
            try applyStagedBookingSyncOperations(for: binding, in: db)
            guard groupsApplied + commandsApplied + ownerChoicesApplied > 0 else { break }
        }
        if usesPaidAttendance { try applyReadyLedgerAndGroups(for: binding, in: db) }
        // The unchanged-booking proof needs the exact ordinary creation and
        // confirmation that its local pending write reached this generation.
        if usesSoloAttendance || usesPaidAttendance || usesScopedRecurringPlans {
            try PracticeBookingSync.acknowledge(confirmed, for: binding, in: db)
        }
        let addedScopedRoots = usesScopedRecurringPlans ? try applyReadyScopedRecurringPlans(for: binding, in: db) : 0
        if addedScopedRoots == 0 { try PracticeRecurringAttendeeReplay.applyReady(for: binding, zone: timeZone, in: db) }
        try PracticeRecurringAttendeeChanges.applyReady(for: binding, zone: timeZone, in: db)
        try PracticePlannedAttendeeSync.applyReady(for: binding, in: self, db: db)
        try PracticeClientAbsenceSync.applyReady(for: binding, zone: timeZone, in: db)
        try PracticeBlackoutSync.applyReady(for: binding, zone: timeZone, in: db)
        try PracticeSessionNoteSyncInbox.applyReady(for: binding, in: db)
        if usesMixedConflict {
            _ = try PracticeSoloMixedAttendanceConflictSync.applyReady(for: binding, in: self, db: db)
        }
        if usesSoloAttendance {
            try PracticeSoloAttendanceConflictSync.applyReady(for: binding, in: self, db: db,
                allowsNoShowOnConcurrentStandaloneMove: allowsNoShowOnConcurrentStandaloneMove,
                allowsSequentialNoShowClear: usesNoShowClear)
        }
        if usesPaidAttendance { _ = try PracticeSoloPrepaidAttendanceSyncInbox.applyReady(for: binding, in: self, db: db) }
        if usesMixedConflict { _ = try PracticeSoloMixedAttendanceChoiceDelivery.applyReady(for: binding, in: self, db: db) }
        if usesPaidAttendance { _ = try PracticeDirectPrepaidChoiceSync.applyReady(for: binding, in: self, db: db) }
        if usesMovedVisitChoices { _ = try PracticeAttendanceMoveKeepSync.applyReady(for: binding, in: self, db: db) }
        if usesNoShowClear { _ = try PracticeSoloAttendanceClearSyncInbox.applyReadyOrdinary(for: binding, in: self, db: db) }
        if usesPaidAttendance { try applyReadyLedgerAndGroups(for: binding, in: db) }
        try PracticeSessionAttentionSyncInbox.applyReady(for: binding, in: self, db: db)
        if !usesSoloAttendance && !usesPaidAttendance && !usesScopedRecurringPlans {
            try PracticeBookingSync.acknowledge(confirmed, for: binding, in: db)
        }
    }

    private func applyReadyOrdinaryLedger(for binding: PracticeSyncBinding, in db: Database) throws -> Int {
        var projected = 0
        while true {
            let advanced = try applyReadyLedgerOperations(for: binding, in: db)
            guard advanced > 0 else { return projected }
            projected += advanced
            // A received outcome can release a move, which can release another ledger edit.
            try applyStagedBookingSyncOperations(for: binding, in: db)
        }
    }

    private func applyReadyLedgerAndGroups(for binding: PracticeSyncBinding, in db: Database) throws {
        while try applyReadyOrdinaryLedger(for: binding, in: db) > 0 {
            guard try PracticeGroupSync.applyReady(for: binding, in: self, db: db) > 0 else { return }
            try applyReceivedProfileSyncOperations([], for: binding, defersMissingPricingPlans: true, in: db)
            _ = try PracticeGroupOwnerEligibilitySync.applyReady(for: binding, zone: timeZone, in: db)
            try applyStagedBookingSyncOperations(for: binding, in: db)
        }
    }

    private func applyReadyScopedRecurringPlans(for binding: PracticeSyncBinding, in db: Database) throws -> Int {
        guard try !PracticeBookingSync.areWritesPaused(in: db),
              try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil else { return 0 }
        let projected = try PracticeScopedRecurringPlanRootReplay.applyReady(for: binding, in: self, db: db, limitsToOneRootPerSeries: true)
        if projected > 0 { try PracticeRecurringAttendeeReplay.applyReady(for: binding, zone: timeZone, in: db) }
        return projected
    }

    private func applyReadySessionPricing(for binding: PracticeSyncBinding, in db: Database) throws -> Int {
        var total = 0
        while true {
            let revisions = try PracticeSessionPricingSync.applyReady(for: binding, in: self, db: db)
            let choices = try PracticeSessionPricingChoiceSync.applyReady(for: binding, in: self, db: db)
            guard revisions + choices > 0 else { return total }
            total += revisions + choices
        }
    }

    private func requireMaterializedStreamEvidence(for entry: PracticeSyncStoredOperation, binding: PracticeSyncBinding,
                                                   protectsLedger: Bool, in db: Database) throws {
        let id = entry.operation.id
        var types = try String.fetchAll(db, sql: """
            SELECT CASE WHEN group_roster IS NULL THEN ? ELSE ? END FROM appointment_op WHERE id = ?
            UNION ALL
            SELECT ? WHERE EXISTS(SELECT 1 FROM client_profile_op WHERE id = ?)
            UNION ALL
            SELECT ? WHERE EXISTS(SELECT 1 FROM session_attention_op WHERE id = ?)
            UNION ALL
            SELECT CASE WHEN blackout_command IS NULL THEN ? ELSE ? END FROM trainer_block_op WHERE id = ?
            UNION ALL
            SELECT ? WHERE EXISTS(SELECT 1 FROM scheduled_drop_in WHERE id = ?)
            UNION ALL
            SELECT ? WHERE EXISTS(SELECT 1 FROM scheduled_drop_in_stop WHERE id = ?)
            UNION ALL
            SELECT ? WHERE EXISTS(SELECT 1 FROM scheduled_drop_in_stop_choice WHERE id = ?)
            UNION ALL
            SELECT ? WHERE EXISTS(SELECT 1 FROM client_group_revision WHERE id = ?)
            UNION ALL
            SELECT ? WHERE EXISTS(SELECT 1 FROM standing_slot WHERE id = ?)
            UNION ALL
            SELECT ? WHERE EXISTS(SELECT 1 FROM \(PracticeStandingCommandSync.table) WHERE id = ?)
            UNION ALL
            SELECT ? WHERE EXISTS(SELECT 1 FROM planned_attendees_revision WHERE id = ?)
            """, arguments: [PracticeBookingSyncWire.recordType, PracticeBookingSyncWire.groupRecordType, id,
                              PracticeProfileSyncWire.recordType, id,
                              PracticeSessionAttentionSyncWire.recordType, id, PracticeBlackoutSyncWire.recordType,
                              PracticeBlackoutSyncWire.commandType, id,
                              PracticeRecurringAttendeeWire.planType, id, PracticeRecurringAttendeeWire.stopType, id,
                              PracticeRecurringStopChoices.recordType, id, PracticeGroupSync.recordType, id,
                              PracticeStandingRootSync.recordType, id, PracticeStandingCommandSync.recordType, id,
                              PracticePlannedAttendeeSync.recordType, id])
        if let stored = try ClientScheduleRecords.storedOperation(id, in: db) {
            let absence = PracticeClientAbsenceSyncWire(clientID: stored.clientID, change: stored.change)
            types.append(absence == nil ? PracticeWeeklyScheduleSyncRevision.availabilityType : PracticeClientAbsenceSyncWire.recordType)
        }
        for kind in PracticeRecurringAttendeeChanges.Kind.allCases {
            if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM \(kind.table) WHERE id = ?)", arguments: [id]) == true {
                types.append(kind.rawValue)
            }
        }
        if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM \(PracticeGroupOwnerEligibilitySync.table) WHERE id = ?)",
                             arguments: [id]) == true {
            types.append(PracticeGroupOwnerEligibilitySync.recordType)
        }
        if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM practice_hours_op WHERE id = ?)", arguments: [id]) == true {
            types.append(PracticeWeeklyScheduleSyncRevision.hoursType)
        }
        if let noteType = try PracticeSessionNoteSyncInbox.materializedRecordType(for: id, in: db) {
            types.append(noteType)
        }
        if try PracticeScopedRecurringPlanRootEvidence.stored(id, in: db) != nil {
            types.removeAll { $0 == PracticeRecurringAttendeeWire.planType }
            types.append(PracticeRecurringScopedPlanRootWire.recordType)
        }
        if try PracticeAttendanceMoveKeepSync.reservesOperationID(id, in: db) {
            types.append(PracticeAttendanceMoveKeepSync.recordType)
        }
        if protectsLedger, let installed = try PracticeLedgerSyncWire.stored(id, in: db) {
            let variants = try PracticeBookingSync.variants(for: id, in: db)
            let ledgerTypes = try variants.compactMap { receipt -> String? in
                try PracticeBookingSync.requireAddress(receipt, for: binding, allowBaseline: true)
                guard !receipt.isBaseline else { return nil }
                let type = receipt.operation.recordType
                let payload: Data?
                switch type {
                case PracticeSoloAttendanceSyncWire.recordType:
                    payload = try? PracticeSoloAttendanceSyncWire.decode(receipt).ledger.payload
                case PracticeSoloAttendanceClearSyncWire.recordType:
                    payload = try? PracticeSoloAttendanceClearSyncWire.decode(receipt).ledger.payload
                case PracticeSoloPrepaidAttendanceSyncWire.recordType:
                    payload = try? PracticeSoloPrepaidAttendanceSyncWire.decode(receipt).ledger.payload
                case PracticeSoloMixedAttendanceChoiceDelivery.recordType:
                    payload = try? PracticeSoloMixedAttendanceChoiceDelivery.decode(receipt).ledger.payload
                case PracticeDirectPrepaidChoiceSync.recordType:
                    payload = try? PracticeDirectPrepaidChoiceSync.decode(receipt).payload
                case PracticeSessionPricingSync.recordType:
                    payload = try? PracticeSessionPricingSync.decode(receipt).payload
                case let type where PracticeSessionPricingChoiceSync.recordTypes.contains(type):
                    payload = try? PracticeSessionPricingChoiceSync.decode(receipt).payload
                case PracticeLedgerSyncWire.recordType, PracticeLedgerSyncWire.ordinaryRecordType,
                     PracticeLedgerSyncWire.personalPurchaseRecordType, PracticeLedgerSyncWire.personalPurchaseRevisionType:
                    payload = try? PracticeLedgerSyncWire.decode(receipt).payload
                default: return nil
                }
                return payload == installed.payload ? type : nil
            }
            // A portable or older local ledger row carries no proof of a
            // current-generation ordinary identity. Do not synthesize one.
            guard !ledgerTypes.isEmpty else { throw PracticeSyncError.operationIdentityCollision }
            types.append(contentsOf: ledgerTypes)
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
