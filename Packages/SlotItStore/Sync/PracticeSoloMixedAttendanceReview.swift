import Foundation
import GRDB
import SlotItDomain

public struct PracticeSoloMixedAttendanceReview: Equatable, Sendable {
    fileprivate let binding: PracticeSyncBinding
    fileprivate let appointmentID: UUID
    fileprivate let paid: PracticeSyncStoredOperation
    fileprivate let noShow: PracticeSyncStoredOperation
    public let canChoose: Bool
}

extension PracticeStore {
    public func reviewSoloMixedAttendanceConflict(appointmentID: UUID, binding: PracticeSyncBinding)
        throws -> PracticeSoloMixedAttendanceReview? {
        try db.read { db in
            try requireSoloAttendanceTrialBinding(binding, in: db)
            let snapshot = try ledgerSnapshot(db)
            guard snapshot.heldAttendanceReviewPurchasesByVisit[appointmentID] != nil,
                  let pair = try PracticeSoloMixedAttendanceConflictSync.exactOpenPair(for: appointmentID,
                      binding: binding, snapshot: snapshot, in: self, db: db)
            else { return nil }
            let acknowledged = try PracticeSoloMixedAttendanceChoiceDelivery.hasAcknowledgedRoots(pair, in: db)
            return .init(binding: binding, appointmentID: appointmentID, paid: pair.paid.receipt, noShow: pair.noShow.receipt,
                         canChoose: acknowledged)
        }
    }

    public func resolveSoloMixedAttendanceConflict(_ review: PracticeSoloMixedAttendanceReview, choosing selectedID: UUID,
                                                   id: UUID) throws {
        let pair = try db.read { db in
            try requireSoloAttendanceTrialBinding(review.binding, in: db)
            guard review.canChoose,
                  let pair = try PracticeSoloMixedAttendanceConflictSync.installedPair(for: review.appointmentID,
                    binding: review.binding, in: self, db: db),
                  pair.paid.receipt == review.paid, pair.noShow.receipt == review.noShow
            else { throw AttendanceError.outcomeChanged }
            return pair
        }
        _ = try settleSoloMixedAttendanceConflict(pair, choosing: selectedID, for: review.binding, id: id, enrollForSync: true)
    }
}
