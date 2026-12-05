import Foundation
import GRDB
import SlotItDomain

extension PracticeStore {
    static func validateDirectPrepaidHistory(ledger: [UUID: LedgerEntry], bookings: [UUID: BookingOperation]) throws {
        var settledPurchases: [UUID: DirectPrepaidSettlement] = [:]
        for entry in ledger.values where entry.isDirectPrepaidSettlementEvidence {
            switch entry.fact {
            case .settleDirectPrepaid(let choice):
                if let earlier = settledPurchases[choice.purchaseID] {
                    guard choice.usesOrdinaryDelivery, earlier.usesOrdinaryDelivery, choice.isSameContest(as: earlier)
                    else { throw PracticeBackupError.damaged }
                }
                guard choice.matches(id: entry.id, clientID: entry.clientID, in: ledger) else { throw PracticeBackupError.damaged }
                settledPurchases[choice.purchaseID] = choice
                for claim in [choice.kept, choice.released] {
                    guard let booking = bookings[claim.bookingCreateID], booking.kind == .create,
                          booking.predecessors.isEmpty, booking.appointmentID == claim.visitID,
                          booking.clientID == entry.clientID, booking.group == nil, booking.standingSlotID == nil,
                          booking.occurrenceDate == nil, let attendance = ledger[claim.attendanceID],
                          case .outcome(let outcome) = attendance.fact, let decision = outcome.decision,
                          booking.time == decision.scheduled
                    else { throw PracticeBackupError.damaged }
                }
            case .outcome(let outcome):
                guard let id = outcome.directPrepaidSettlementID, let audit = ledger[id],
                      case .settleDirectPrepaid(let choice) = audit.fact, choice.releaseID == entry.id
                else { throw PracticeBackupError.damaged }
            default:
                break
            }
        }
    }

    /// Save the exact reviewed local choice used by the original verification workspace.
    func settleDirectPrepaidConflict(_ review: BoundDirectPrepaidConflictReview, keeping visitID: UUID,
                                    id: UUID) throws -> DirectPrepaidSettlement {
        try settleDirectPrepaidConflict(review, keeping: visitID, id: id, enrollForDelivery: false)
    }

    @discardableResult
    public func settleTypedDirectPrepaidConflict(_ review: BoundDirectPrepaidConflictReview, keeping visitID: UUID,
                                                id: UUID) throws -> DirectPrepaidSettlement {
        try settleDirectPrepaidConflict(review, keeping: visitID, id: id, enrollForDelivery: true)
    }

    @discardableResult
    public func settleSyncableDirectPrepaidConflict(_ review: BoundDirectPrepaidConflictReview, keeping visitID: UUID,
                                                    id: UUID) throws -> DirectPrepaidSettlement {
        let ordinary = review.claims.allSatisfy { $0.attendanceReceipt.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType }
        return try settleDirectPrepaidConflict(review, keeping: visitID, id: id, enrollForDelivery: !ordinary, ordinaryDelivery: ordinary)
    }

    private func settleDirectPrepaidConflict(_ review: BoundDirectPrepaidConflictReview, keeping visitID: UUID,
                                            id: UUID, enrollForDelivery: Bool, ordinaryDelivery: Bool = false) throws -> DirectPrepaidSettlement {
        try db.write { db in
            let binding = review.binding
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            guard try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil
            else { throw PracticeSyncError.headChanged }
            guard review.claims.count == 2, Set(review.claims.map(\.attendanceReceipt.operation.recordType)).count == 1,
                  ordinaryDelivery || review.comparedChoiceIDs.isEmpty,
                  !enrollForDelivery || review.claims.allSatisfy({
                      $0.attendanceReceipt.operation.recordType == PracticeSoloPrepaidAttendanceSyncWire.recordType
                  }),
                  let winner = review.claims.first(where: { $0.visitID == visitID }),
                  let loser = review.claims.first(where: { $0.visitID != visitID })
            else { throw AttendanceError.invalidEntry }

            let choice = DirectPrepaidSettlement(purchaseID: review.purchaseID, kept: winner.evidence,
                                                 released: loser.evidence, id: id, ordinaryDelivery: ordinaryDelivery,
                                                 predecessors: review.comparedChoiceIDs)
            let requiredIDs = choice.fundingEntries.union(choice.predecessors)
                .union([winner.bookingCreateID, loser.bookingCreateID, id, choice.releaseID])
            guard try !requiredIDs.contains(where: { try PracticeBookingSync.isQuarantined($0, in: db) })
            else { throw PracticeSyncError.operationIdentityCollision }

            let before = try ledgerSnapshot(db, entries: LedgerRecords.entries(in: db))
            if let prior = before.byID[id] {
                guard prior.fact == .settleDirectPrepaid(choice), prior.clientID == review.clientID,
                      choice.matches(id: id, clientID: prior.clientID, in: before.byID),
                      let purchase = try PracticeLedgerSyncWire.stored(choice.purchaseID, in: db),
                      try Self.hasDirectPrepaidPurchaseEvidence(purchase, ordinaryDelivery: ordinaryDelivery, binding: binding, in: db)
                else { throw PracticeSyncError.operationIdentityCollision }
                for claim in review.claims {
                    guard let original = try PracticeLedgerSyncWire.stored(claim.attendanceID, in: db)
                    else { throw PracticeSyncError.operationIdentityCollision }
                    if ordinaryDelivery, claim.attendanceReceipt.isBaseline {
                        let evidence = try Self.restoredOrdinaryDirectClaim(original, bookingCreateID: claim.bookingCreateID,
                            visitID: claim.visitID, clientID: review.clientID, scheduled: claim.decision.scheduled, binding: binding, in: db)
                        guard evidence?.booking == claim.bookingReceipt, evidence?.attendance == claim.attendanceReceipt
                        else { throw PracticeSyncError.operationIdentityCollision }
                    } else {
                        guard try Self.directPrepaidReceipt(for: original, purchase: purchase, bookingCreate: claim.bookingReceipt,
                                                           binding: binding, in: db) == claim.attendanceReceipt,
                              try PracticeBookingSync.variants(for: claim.bookingCreateID, in: db) == [claim.bookingReceipt]
                        else { throw PracticeSyncError.operationIdentityCollision }
                    }
                }
                if enrollForDelivery {
                    guard try PracticeDirectPrepaidChoiceSync.matchesSavedChoice(id, choice: choice, review: review, in: db)
                    else { throw PracticeSyncError.operationIdentityCollision }
                }
                return choice
            }
            let current = try ordinaryDelivery
                ? ordinaryDirectPrepaidConflict(for: visitID, binding: binding, snapshot: before, in: db)
                : directPrepaidConflict(for: visitID, binding: binding, snapshot: before, in: db)
            guard current == review else { throw AttendanceError.outcomeChanged }

            for operationID in [id, choice.releaseID] {
                guard operationID != binding.practiceID,
                      try !Self.containsBaselineOperationID(operationID, in: db),
                      try PracticeBookingSync.variants(for: operationID, in: db).isEmpty
                else { throw PracticeSyncError.operationIdentityCollision }
            }

            let time = now()
            let audit = LedgerEntry(id: id, clientID: review.clientID, recordedAt: time, fact: .settleDirectPrepaid(choice))
            let outcome = choice.releasedPayment(from: loser.decision, settlementID: id)
            let release = LedgerEntry(id: choice.releaseID, clientID: review.clientID, recordedAt: time, fact: .outcome(outcome))
            try applyDirectPrepaidSettlement(choice, audit: audit, release: release, keeping: winner,
                                              releasing: loser, before: before, in: db) {
                try LedgerRecords.append($0, in: db)
            }
            if enrollForDelivery {
                try PracticeDirectPrepaidChoiceSync.enroll(id, choice: choice, review: review, in: db)
            }
            return choice
        }
    }

    /// Local authoring and exact receive use the same conservation checks.
    func applyDirectPrepaidSettlement(_ choice: DirectPrepaidSettlement, audit: LedgerEntry, release: LedgerEntry,
                                     keeping winner: BoundDirectPrepaidConflictReview.Claim,
                                     releasing loser: BoundDirectPrepaidConflictReview.Claim,
                                     before: LedgerSnapshot, requiresAuthoredChoice: Bool = true, in db: Database,
                                     append: (LedgerEntry) throws -> Void) throws {
        var proposed = before.byID
        proposed[audit.id] = audit
        proposed[release.id] = release
        for entry in [audit, release] {
            try validateLedgerEntry(entry, in: db)
            try validateDependencies(entry, with: proposed)
            try append(entry)
        }

        let after = try ledgerSnapshot(db, entries: LedgerRecords.entries(in: db))
        let visits = Set([winner.visitID, loser.visitID])
        guard let contest = after.directPrepaidChoices.byPurchase[choice.purchaseID] else { throw AttendanceError.outcomeChanged }
        let accounted = contest.accountingChoice
        let paid = accounted.settlement.kept == winner.evidence ? winner : loser
        let unpaid = paid.visitID == winner.visitID ? loser : winner
        let outcome = accounted.settlement.releasedPayment(from: unpaid.decision, settlementID: accounted.id)
        guard !requiresAuthoredChoice || (accounted.id == audit.id && !contest.isDisputed),
              after.outcomes[paid.visitID]?.headIDs == [paid.attendanceID],
              after.outcomes[paid.visitID]?.decision == paid.decision,
              after.outcomes[unpaid.visitID]?.headIDs == contest.effectiveReleases,
              after.outcomes[unpaid.visitID]?.decision == outcome.decision,
              !after.hasPendingOutcome(paid.visitID), !after.hasPendingOutcome(unpaid.visitID),
              after.soloPackageConflicts.intersection(visits) == (contest.isDisputed ? visits : []),
              after.soloPackageClaims[choice.purchaseID] == 1,
              let purchase = after.credits.records[choice.purchaseID],
              after.remainingSoloSessions(in: purchase) == 0,
              after.credits.applied == before.credits.applied, after.credits.reserved == before.credits.reserved,
              after.outcomes.filter({ !visits.contains($0.key) }) == before.outcomes.filter({ !visits.contains($0.key) }),
              after.groupAttendance.reviews == before.groupAttendance.reviews
        else { throw AttendanceError.outcomeChanged }
    }
}

extension BoundDirectPrepaidConflictReview.Claim {
    var evidence: DirectPrepaidSettlement.Claim {
        .init(visitID: visitID, bookingCreateID: bookingCreateID, attendanceID: attendanceID)
    }
}

extension LedgerEntry {
    var isDirectPrepaidSettlementEvidence: Bool {
        switch fact {
        case .settleDirectPrepaid: true
        case .outcome(let operation): operation.directPrepaidSettlementID != nil
        default: false
        }
    }

    var usesOrdinaryDirectPrepaidDelivery: Bool {
        switch fact {
        case .settleDirectPrepaid(let choice): choice.usesOrdinaryDelivery
        case .outcome(let operation): operation.directPrepaidSettlementID != nil && operation.ordinaryDirectPrepaidRelease == true
        default: false
        }
    }
}
