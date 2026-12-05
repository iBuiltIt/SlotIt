import Foundation

public struct PersonalTransferSettlement: Equatable, Codable, Sendable {
    public struct Claim: Equatable, Codable, Sendable {
        // The original receipt ID identifies a direct charge on that receipt.
        public let transferID: UUID
        public let visitID: UUID
        public let bookingHeads: Set<UUID>
        public let attendanceID: UUID
        private let earlierTransfers: [UUID]?

        package init(transferID: UUID, visitID: UUID, bookingHeads: Set<UUID>, attendanceID: UUID,
                     earlierTransfers: [UUID] = []) {
            self.transferID = transferID
            self.visitID = visitID
            self.bookingHeads = bookingHeads
            self.attendanceID = attendanceID
            self.earlierTransfers = earlierTransfers.isEmpty ? nil : earlierTransfers
        }

        package func transferPath(from purchaseID: UUID) -> [UUID] {
            transferID == purchaseID ? [] : (earlierTransfers ?? []) + [transferID]
        }

        fileprivate func hasValidPath(from purchaseID: UUID) -> Bool {
            earlierTransfers.map { !$0.isEmpty && transferID != purchaseID } ?? true
        }
    }

    public let purchaseID: UUID
    public let kept: Claim
    public let released: Claim
    public let releaseID: UUID
    private let comparedChoices: Set<UUID>?

    package init(purchaseID: UUID, kept: Claim, released: Claim, id: UUID, comparedChoices: Set<UUID> = []) {
        self.purchaseID = purchaseID
        self.kept = kept
        self.released = released
        releaseID = Self.releaseID(for: id)
        self.comparedChoices = comparedChoices.isEmpty ? nil : comparedChoices
    }

    package var fundingEntries: Set<UUID> {
        Set(kept.transferPath(from: purchaseID) + released.transferPath(from: purchaseID))
            .union([purchaseID, kept.attendanceID, released.attendanceID])
    }

    package var hasDistinctFunding: Bool {
        let paths = [kept.transferPath(from: purchaseID), released.transferPath(from: purchaseID)]
        return kept.transferID != released.transferID &&
            kept.hasValidPath(from: purchaseID) && released.hasValidPath(from: purchaseID) &&
            Set([purchaseID, kept.attendanceID, released.attendanceID]).count == 3 &&
            paths.allSatisfy { Set($0).count == $0.count &&
                Set($0).isDisjoint(with: [purchaseID, kept.attendanceID, released.attendanceID]) }
    }

    package var predecessors: Set<UUID> { comparedChoices ?? [] }

    package func isSameContest(as other: Self) -> Bool {
        purchaseID == other.purchaseID &&
            ((kept == other.kept && released == other.released) || (kept == other.released && released == other.kept))
    }

    package static func currentChoices(_ entries: [LedgerEntry]) -> [(entry: LedgerEntry, choice: Self)] {
        let choices: [(entry: LedgerEntry, choice: Self)] = entries.compactMap { entry in
            guard case .settlePersonalTransfer(let choice) = entry.fact else { return nil }
            return (entry, choice)
        }
        let superseded = Set(choices.flatMap(\.choice.predecessors))
        return choices.filter { !superseded.contains($0.entry.id) }
    }

    package func matches(id: UUID, clientID: UUID?, in entries: [UUID: LedgerEntry]) -> Bool {
        guard kept.visitID != released.visitID, !kept.bookingHeads.isEmpty, !released.bookingHeads.isEmpty,
              hasDistinctFunding, !fundingEntries.contains(id), !fundingEntries.contains(releaseID),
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
        let isDirect = claim.transferID == purchaseID
        let clientID: UUID
        if isDirect {
            guard let receipt = entries[purchaseID], receipt.paymentApplicationID == nil, purchase.package.people == 1,
                  receipt.clientID == purchase.groupID else { return nil }
            clientID = purchase.groupID
        } else {
            var source = purchaseID
            var owner = purchase.groupID
            for id in claim.transferPath(from: purchaseID) {
                guard let transfer = entries[id], case .packageCreditMove(let move) = transfer.fact,
                      move.isValid, move.sourceID == owner, move.sourceGroupID == nil, move.package == purchase.package,
                      move.allocations == [source: 1], transfer.clientID == move.recipientID else { return nil }
                source = id
                owner = move.recipientID
            }
            clientID = owner
        }
        guard let outcome = entries[claim.attendanceID], outcome.clientID == clientID,
              case .outcome(let operation) = outcome.fact, operation.appointmentID == claim.visitID,
              operation.observedBookingHeads == nil || operation.observedBookingHeads == claim.bookingHeads,
              let decision = operation.decision, decision.kind == .attended, decision.noCharge != true,
              decision.packagePayment == .prepaid(claim.transferID), decision.scheduled.duration == purchase.package.duration,
              let people = decision.requiredPeople, (1...2).contains(people), people <= purchase.package.people
        else { return nil }
        if isDirect {
            guard operation.observedBookingHeads == claim.bookingHeads, operation.predecessors.isEmpty,
                  operation.chosenOperationID == nil, operation.note == nil,
                  decision.guestUsage == .none && decision.guestValue == 0
            else { return nil }
        }
        return (clientID, decision)
    }
}
