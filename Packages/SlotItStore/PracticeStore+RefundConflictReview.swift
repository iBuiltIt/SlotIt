import Foundation
import GRDB
import SlotItDomain

public struct RefundConflictReviewState: Equatable, Sendable {
    public struct Choice: Equatable, Identifiable, Sendable {
        public let id: UUID
        public let recordedAt: Date
        public let refund: SessionRefund
        public let receipt: SessionPurchase
    }

    public let purchaseID: UUID
    public let purchase: SessionPurchase
    public let clientName: String
    public let timeZone: TimeZone
    public let headIDs: Set<UUID>
    public let appliedIDs: Set<UUID>
    public let choices: [Choice]
    public let remainingQuarterUnits: Int
    public let needsResolution: Bool
    public let hasPendingOperations: Bool
    let funding: RefundResolution.Funding
}

extension PracticeStore {
    public func reviewRefundConflict(purchaseID: UUID) throws -> RefundConflictReviewState {
        try db.read { db in
            let snapshot = try ledgerSnapshot(db)
            guard let entry = snapshot.byID[purchaseID], let clientID = entry.clientID,
                  case .purchase(let purchase) = entry.fact else { throw AttendanceError.invalidEntry }
            return try refundConflictReview(purchaseID: purchaseID, purchase: purchase, clientID: clientID,
                                            snapshot: snapshot, in: db)
        }
    }

    public func resolveRefunds(_ review: RefundConflictReviewState, keeping refundIDs: Set<UUID>) throws {
        try saveRefundResolution(purchaseID: review.purchaseID, expectedHeads: review.headIDs,
                                 keeping: refundIDs, reviewed: review)
    }

    func refundConflictReview(purchaseID: UUID, purchase: SessionPurchase, clientID: UUID,
                              snapshot: LedgerSnapshot, in db: Database) throws -> RefundConflictReviewState {
        let state = snapshot.refunds(for: clientID)
        let appliedIDs = Set(state.applied.keys)
        let choices = state.reviewableIDs.union(appliedIDs).compactMap { id -> RefundConflictReviewState.Choice? in
            guard let entry = snapshot.byID[id], entry.clientID == clientID, case .refund(let refund) = entry.fact,
                  case .purchase(let receipt) = snapshot.byID[refund.purchaseID]?.fact else { return nil }
            return .init(id: id, recordedAt: entry.recordedAt, refund: refund, receipt: receipt)
        }.sorted { ($0.refund.date, $0.recordedAt, $0.id.uuidString) < ($1.refund.date, $1.recordedAt, $1.id.uuidString) }
        let name = try Self.client(withID: clientID, in: db).name
        return .init(purchaseID: purchaseID, purchase: purchase, clientName: name, timeZone: timeZone,
                     headIDs: state.headIDs, appliedIDs: appliedIDs, choices: choices,
                     remainingQuarterUnits: snapshot.balance(for: clientID).remainingQuarterUnits,
                     needsResolution: state.needsResolution, hasPendingOperations: state.hasPendingOperations,
                     funding: snapshot.resolutionFunding(for: clientID))
    }
}
