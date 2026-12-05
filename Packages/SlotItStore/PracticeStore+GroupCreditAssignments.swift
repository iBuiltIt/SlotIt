import Foundation
import GRDB
import SlotItDomain

extension PracticeStore {
    public func groupCreditAssignmentConflicts() throws -> [GroupCreditAssignmentConflict] {
        try db.read { try ledgerSnapshot($0).groupCreditAssignmentConflicts }
    }

    @discardableResult
    public func resolveGroupCreditAssignment(_ review: GroupCreditAssignmentConflict, keeping assignmentID: UUID,
                                             id: UUID = UUID()) throws -> GroupCreditAssignmentDecision {
        try db.write { db in
            guard try !PracticeBookingSync.areWritesPaused(in: db),
                  try Data.fetchOne(db, sql: "SELECT replay_block FROM practice_sync_engine WHERE id = 1") == nil
            else { throw PracticeSyncError.headChanged }
            let before = try ledgerSnapshot(db)
            let choice = GroupCreditAssignmentDecision(review, keeping: assignmentID)
            let fact = LedgerEntry.Fact.resolveGroupCreditAssignment(choice)
            if let saved = before.byID[id] {
                guard saved.fact == fact, saved.clientID == nil else { throw PracticeSyncError.operationIdentityCollision }
                return choice
            }
            guard id != (try UUID.fetchOne(db, sql: "SELECT practice_id FROM backup_state WHERE id = 1")),
                  try !Self.containsBaselineOperationID(id, in: db), try PracticeBookingSync.variants(for: id, in: db).isEmpty,
                  try !choice.dependencies.contains(where: { try PracticeBookingSync.isQuarantined($0, in: db) })
            else { throw PracticeSyncError.operationIdentityCollision }
            guard before.groupCreditAssignmentConflicts.contains(review) else { throw GroupPurchaseEditError.changed }
            guard let option = review.options.first(where: { $0.id == assignmentID }), option.canKeep
            else { throw GroupPurchaseEditError.sessionsInUse }
            let entry = LedgerEntry(id: id, clientID: nil, recordedAt: now(), fact: fact)
            try validateLedgerEntry(entry, in: db)
            try validateDependencies(entry, with: before.byID)
            try LedgerRecords.append(entry, in: db)
            let after = try ledgerSnapshot(db)
            guard after.credits.applied.intersection(choice.assignmentIDs) == [assignmentID],
                  after.credits.applied.subtracting(choice.assignmentIDs) == before.credits.applied.subtracting(choice.assignmentIDs),
                  after.groupCreditAssignmentConflicts == before.groupCreditAssignmentConflicts.filter({ $0.purchaseID != review.purchaseID }),
                  after.outcomes == before.outcomes, after.groupAttendance.reviews == before.groupAttendance.reviews
            else { throw GroupPurchaseEditError.sessionsInUse }
            try GroupDisbandProjection.reconcileRosters(in: db)
            return choice
        }
    }
}
