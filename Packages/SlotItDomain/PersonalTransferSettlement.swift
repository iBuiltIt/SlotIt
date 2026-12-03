import Foundation

public struct PersonalTransferSettlement: Equatable, Codable, Sendable {
    public struct Claim: Equatable, Codable, Sendable {
        public let transferID: UUID
        public let visitID: UUID
        public let bookingHeads: Set<UUID>
        public let attendanceID: UUID

        package init(transferID: UUID, visitID: UUID, bookingHeads: Set<UUID>, attendanceID: UUID) {
            self.transferID = transferID
            self.visitID = visitID
            self.bookingHeads = bookingHeads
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

    package var fundingEntries: Set<UUID> {
        [purchaseID, kept.transferID, kept.attendanceID, released.transferID, released.attendanceID]
    }

    package func matches(id: UUID, clientID: UUID?, in entries: [UUID: LedgerEntry]) -> Bool {
        guard kept.visitID != released.visitID, !kept.bookingHeads.isEmpty, !released.bookingHeads.isEmpty,
              fundingEntries.count == 5, !fundingEntries.contains(id), !fundingEntries.contains(releaseID),
              releaseID == Self.releaseID(for: id),
              let receipt = entries[purchaseID], case .groupPurchase(let purchase) = receipt.fact,
              receipt.clientID == purchase.groupID, purchase.sharedGroupID == nil, purchase.sessions == 1, purchase.hasValidTerms,
              let keep = Self.chargedVisit(kept, purchaseID: purchaseID, purchase: purchase, in: entries),
              let giveUp = Self.chargedVisit(released, purchaseID: purchaseID, purchase: purchase, in: entries),
              keep.clientID != giveUp.clientID, clientID == giveUp.clientID,
              let correction = entries[releaseID], correction.clientID == clientID,
              case .outcome(let operation) = correction.fact
        else { return false }
        return operation == releasedPayment(from: giveUp.decision, settlementID: id)
    }

    package func releasedPayment(from decision: AttendanceDecision, settlementID: UUID) -> OutcomeOperation {
        let input = AttendanceInput(decision.kind, actual: decision.actual,
                                    reportedCancellation: decision.reportedCancellation,
                                    chargeMissedVisit: decision.chargedMissedVisit)
        let unpaid = AttendanceDecision(input: input, scheduled: decision.scheduled,
            regularValue: decision.regularValue, guestValue: decision.guestValue, guestUsage: decision.guestUsage,
            policyRevision: decision.policyRevision, packagePayment: .needsPayment, requiredPeople: decision.requiredPeople)
        return OutcomeOperation(appointmentID: released.visitID, decision: unpaid, predecessors: [released.attendanceID],
                                personalTransferSettlementID: settlementID)
    }

    private static func releaseID(for id: UUID) -> UUID {
        ScheduleIdentity.version5(namespace: id, name: "release-transferred-session")
    }

    package static func chargedVisit(_ claim: Claim, purchaseID: UUID, purchase: GroupPackagePurchase,
                                     in entries: [UUID: LedgerEntry]) -> (clientID: UUID, decision: AttendanceDecision)? {
        guard let transfer = entries[claim.transferID], case .packageCreditMove(let move) = transfer.fact,
              move.isValid, move.sourceID == purchase.groupID, move.sourceGroupID == nil, move.package == purchase.package,
              move.allocations == [purchaseID: 1], transfer.clientID == move.recipientID,
              let outcome = entries[claim.attendanceID], outcome.clientID == move.recipientID,
              case .outcome(let operation) = outcome.fact, operation.appointmentID == claim.visitID,
              let decision = operation.decision, decision.kind == .attended, decision.noCharge != true,
              decision.packagePayment == .prepaid(claim.transferID), decision.scheduled.duration == purchase.package.duration,
              let people = decision.requiredPeople, (1...2).contains(people), people <= purchase.package.people
        else { return nil }
        return (move.recipientID, decision)
    }
}
