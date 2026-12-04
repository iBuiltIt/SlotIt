import Foundation

public struct DirectPrepaidSettlement: Equatable, Codable, Sendable {
    public struct Claim: Equatable, Codable, Sendable {
        public let visitID: UUID
        public let bookingCreateID: UUID
        public let attendanceID: UUID

        package init(visitID: UUID, bookingCreateID: UUID, attendanceID: UUID) {
            self.visitID = visitID
            self.bookingCreateID = bookingCreateID
            self.attendanceID = attendanceID
        }
    }

    public let purchaseID: UUID
    public let kept: Claim
    public let released: Claim
    public let releaseID: UUID

    package init(purchaseID: UUID, kept: Claim, released: Claim, id: UUID) {
        self.purchaseID = purchaseID
        self.kept = kept
        self.released = released
        releaseID = Self.releaseID(for: id)
    }

    package var fundingEntries: Set<UUID> { [purchaseID, kept.attendanceID, released.attendanceID] }

    package static func releaseID(for id: UUID) -> UUID {
        ScheduleIdentity.version5(namespace: id, name: "release-direct-prepaid-session")
    }

    package func releasedPayment(from decision: AttendanceDecision, settlementID: UUID) -> OutcomeOperation {
        OutcomeOperation(appointmentID: released.visitID, decision: AttendanceDecision(releasingPrepaid: decision),
                         predecessors: [released.attendanceID], note: nil, reviewedMoveClear: nil,
                         directPrepaidSettlementID: settlementID)
    }

    package func matches(id: UUID, clientID: UUID?, in entries: [UUID: LedgerEntry]) -> Bool {
        let identifiers = fundingEntries.union([id, releaseID, kept.visitID, released.visitID,
                                                kept.bookingCreateID, released.bookingCreateID])
        guard identifiers.count == 9, releaseID == Self.releaseID(for: id), let clientID,
              let receipt = entries[purchaseID], receipt.clientID == clientID,
              case .groupPurchase(let purchase) = receipt.fact,
              purchase.groupID == clientID, purchase.sharedGroupID == nil, purchase.sessions == 1,
              purchase.package.people == 1, purchase.hasValidTerms,
              Self.chargedVisit(kept, purchaseID: purchaseID, clientID: clientID, duration: purchase.package.duration,
                                in: entries) != nil,
              let original = Self.chargedVisit(released, purchaseID: purchaseID, clientID: clientID,
                                               duration: purchase.package.duration, in: entries),
              let correction = entries[releaseID], correction.clientID == clientID, case .outcome(let outcome) = correction.fact
        else { return false }
        return outcome == releasedPayment(from: original, settlementID: id)
    }

    package static func chargedVisit(_ claim: Claim, purchaseID: UUID, clientID: UUID, duration: Int,
                                     in entries: [UUID: LedgerEntry]) -> AttendanceDecision? {
        guard let entry = entries[claim.attendanceID], entry.clientID == clientID, case .outcome(let operation) = entry.fact,
              operation.appointmentID == claim.visitID, operation.observedBookingHeads == [claim.bookingCreateID],
              operation.predecessors.isEmpty, operation.chosenOperationID == nil, operation.note == nil,
              operation.refundContext == nil, operation.personalTransferSettlementID == nil,
              operation.directPrepaidSettlementID == nil, operation.reviewedMoveClear == nil,
              let decision = operation.decision, decision.kind == .attended, decision.noCharge != true,
              decision.packagePayment == .prepaid(purchaseID), decision.requiredPeople == 1,
              decision.guestUsage == .none, decision.guestValue == 0, decision.policyRevision == nil,
              !decision.chargedMissedVisit, decision.reportedCancellation == nil,
              decision.scheduled.duration == duration, decision.scheduled.end <= entry.recordedAt
        else { return nil }
        return decision
    }
}
