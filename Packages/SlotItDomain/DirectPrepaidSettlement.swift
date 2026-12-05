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
    private let ordinaryDelivery: Bool?
    private let comparedChoices: Set<UUID>?

    package init(purchaseID: UUID, kept: Claim, released: Claim, id: UUID, ordinaryDelivery: Bool = false,
                 predecessors: Set<UUID> = []) {
        self.purchaseID = purchaseID
        self.kept = kept
        self.released = released
        releaseID = Self.releaseID(for: id)
        self.ordinaryDelivery = ordinaryDelivery ? true : nil
        comparedChoices = predecessors.isEmpty ? nil : predecessors
    }

    package var fundingEntries: Set<UUID> { [purchaseID, kept.attendanceID, released.attendanceID] }
    package var usesOrdinaryDelivery: Bool { ordinaryDelivery == true }
    package var predecessors: Set<UUID> { comparedChoices ?? [] }

    package func isSameContest(as other: Self) -> Bool {
        purchaseID == other.purchaseID &&
            ((kept == other.kept && released == other.released) || (kept == other.released && released == other.kept))
    }

    package func hasComparedEvidence(in entries: [UUID: LedgerEntry]) -> Bool {
        var pending = Array(predecessors)
        var visited: Set<UUID> = []
        while let next = pending.popLast() {
            guard visited.insert(next).inserted else { continue }
            guard let entry = entries[next] else { return false }
            if case .settleDirectPrepaid(let earlier) = entry.fact {
                guard entries[earlier.releaseID] != nil else { return false }
                pending.append(contentsOf: earlier.predecessors)
            }
        }
        return true
    }

    package static func releaseID(for id: UUID) -> UUID {
        ScheduleIdentity.version5(namespace: id, name: "release-direct-prepaid-session")
    }

    package func releasedPayment(from decision: AttendanceDecision, settlementID: UUID) -> OutcomeOperation {
        OutcomeOperation(appointmentID: released.visitID, decision: AttendanceDecision(releasingPrepaid: decision),
                         predecessors: [released.attendanceID], note: nil, reviewedMoveClear: nil,
                         directPrepaidSettlementID: settlementID, ordinaryDirectPrepaidRelease: ordinaryDelivery)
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
        return outcome == releasedPayment(from: original, settlementID: id) &&
            comparesExactChoices(id: id, clientID: clientID, in: entries)
    }

    private func comparesExactChoices(id: UUID, clientID: UUID, in entries: [UUID: LedgerEntry]) -> Bool {
        guard !predecessors.isEmpty else { return true }
        guard usesOrdinaryDelivery, predecessors.count > 1 else { return false }
        var pending = Array(predecessors)
        var visited: Set<UUID> = []
        var superseded: Set<UUID> = []
        var keptVisits: Set<UUID> = []
        while let next = pending.popLast() {
            guard next != id else { return false }
            guard visited.insert(next).inserted else { continue }
            guard let audit = entries[next], audit.clientID == clientID,
                  case .settleDirectPrepaid(let earlier) = audit.fact, earlier.usesOrdinaryDelivery,
                  isSameContest(as: earlier), let release = entries[earlier.releaseID], release.clientID == clientID,
                  case .outcome(let outcome) = release.fact, outcome.directPrepaidSettlementID == next
            else { return false }
            if predecessors.contains(next) { keptVisits.insert(earlier.kept.visitID) }
            superseded.formUnion(earlier.predecessors)
            pending.append(contentsOf: earlier.predecessors)
        }
        return keptVisits.count == 2 && predecessors.isDisjoint(with: superseded)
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
