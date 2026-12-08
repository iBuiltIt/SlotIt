import Foundation
import GRDB
import SlotItDomain

extension PracticeStore {
    /// Replays accepted ledger fixtures without putting received entries in the local outbox.
    public func replayLedgerEntries(_ entries: [LedgerEntry]) throws {
        try db.write { db in
            let saved = try ledgerSnapshot(db)
            var combined = saved.byID
            var incoming: [LedgerEntry] = []
            for entry in entries {
                if let prior = combined[entry.id] {
                    guard prior == entry else { throw AttendanceError.invalidEntry }
                    continue
                }
                if case .outcome(let operation) = entry.fact,
                   operation.reviewedMoveClear != nil || operation.reviewedPaidMove != nil || operation.terminalClearChoice != nil {
                    throw AttendanceError.invalidEntry
                }
                try validateLedgerEntry(entry, in: db)
                combined[entry.id] = entry
                incoming.append(entry)
            }
            for entry in combined.values {
                if entry.usesOrdinaryDirectPrepaidDelivery {
                    switch entry.fact {
                    case .settleDirectPrepaid(let choice):
                        guard combined[choice.releaseID] != nil else { throw AttendanceError.invalidEntry }
                    case .outcome(let outcome):
                        guard let id = outcome.directPrepaidSettlementID, combined[id] != nil else { throw AttendanceError.invalidEntry }
                    default: break
                    }
                }
                try validateDependencies(entry, with: combined)
            }
            for entry in incoming {
                try LedgerRecords.append(entry, pendingUpload: false, in: db)
            }
        }
    }

    func validateLedgerEntry(_ entry: LedgerEntry, in db: Database) throws {
        guard entry.recordedAt.timeIntervalSince1970.isFinite else { throw AttendanceError.invalidEntry }
        if let applicationID = entry.paymentApplicationID {
            guard case .groupPurchase = entry.fact, applicationID != entry.id,
                  entry.id == ScheduleIdentity.version5(namespace: applicationID, name: "visit-payment-purchase")
            else { throw AttendanceError.invalidEntry }
        }
        if let clientID = entry.clientID { _ = try Self.client(withID: clientID, in: db) }
        switch entry.fact {
        case .billing(let revision):
            guard let scope = BillingScope(revision.change, clientID: entry.clientID) else { throw AttendanceError.invalidEntry }
            if let choice = revision.policySelection {
                guard scope.policyScope != nil,
                      revision.pricingSelection == nil, !revision.predecessors.isEmpty,
                      choice.comparedRevisionIDs.count > 1, choice.comparedRevisionIDs.contains(choice.selectedRevisionID),
                      !choice.comparedRevisionIDs.contains(entry.id) else { throw AttendanceError.invalidEntry }
            }
            switch revision.change {
            case .practice(let terms):
                try validateAmounts(terms.visitRate, terms.guest.price)
            case .sessionPricing(let pricing):
                try pricing.validate()
            case .client(let terms):
                try validateAmounts(terms.visitRate, terms.guest.price)
            case .visit(let appointmentID, let guest):
                try validateAmounts(guest.terms.price)
                try validateLedgerClient(entry, appointmentID: appointmentID, in: db)
            }
        case .outcome(let operation):
            try validateLedgerClient(entry, appointmentID: operation.appointmentID, in: db)
            if let reuse = operation.groupAssignmentReuse {
                guard reuse.dependencies.count == 2, !reuse.dependencies.contains(entry.id),
                      operation.decision?.kind == .attended, operation.decision?.packagePayment?.purchaseID != nil,
                      operation.chosenOperationID == nil, operation.personalTransferSettlementID == nil,
                      operation.directPrepaidSettlementID == nil, operation.reviewedMoveClear == nil,
                      operation.reviewedPaidMove == nil, operation.terminalClearChoice == nil else { throw AttendanceError.invalidEntry }
            }
            if operation.terminalClearChoice != nil {
                guard AttendanceMoveClearRecords.validTerminalChoiceShape(operation, id: entry.id)
                else { throw AttendanceError.invalidEntry }
            }
            if operation.ordinaryDirectPrepaidRelease != nil {
                guard operation.ordinaryDirectPrepaidRelease == true, operation.directPrepaidSettlementID != nil
                else { throw AttendanceError.invalidEntry }
            }
            if let heads = operation.observedBookingHeads {
                guard !heads.isEmpty, !heads.contains(entry.id), operation.decision?.kind.isCancellation == false
                else { throw AttendanceError.invalidEntry }
            }
            if let settlementID = operation.personalTransferSettlementID {
                guard settlementID != entry.id, operation.predecessors.count == 1,
                      operation.decision?.packagePayment == .needsPayment, operation.chosenOperationID == nil
                else { throw AttendanceError.invalidEntry }
            }
            if let settlementID = operation.directPrepaidSettlementID {
                guard settlementID != entry.id, operation.predecessors.count == 1,
                      operation.decision?.packagePayment == .needsPayment, operation.chosenOperationID == nil,
                      operation.personalTransferSettlementID == nil, operation.reviewedMoveClear == nil,
                      operation.observedBookingHeads == nil, operation.note == nil, operation.refundContext == nil
                else { throw AttendanceError.invalidEntry }
            }
            if let choice = operation.chosenOperationID {
                guard operation.predecessors.count > 1, operation.predecessors.contains(choice)
                else { throw AttendanceError.invalidEntry }
            } else if operation.decision == nil {
                guard !operation.predecessors.isEmpty, operation.note?.isEmpty == false
                else { throw AttendanceError.invalidEntry }
            }
            if let decision = operation.decision {
                try validateAmounts(decision.regularValue, decision.guestValue)
                guard decision.scheduled.zone == timeZone,
                      decision.packagePayment == nil || decision.kind == .attended,
                      decision.requiredPeople.map({ (1...2).contains($0) && decision.packagePayment != nil }) ?? true,
                      decision.noCharge != true || (decision.packagePayment == nil && decision.regularValue == 0 &&
                          decision.guestValue == 0 && decision.guestUsage.rawValue == 0),
                      decision.actual == nil || (decision.kind == .attended && decision.actual?.zone == timeZone),
                      decision.reportedCancellation == nil || decision.kind.isCancellation,
                      !decision.chargedMissedVisit || (decision.policyRevision != nil &&
                          (decision.kind == .noShow || decision.kind == .lateCancellation))
                else { throw AttendanceError.invalidEntry }
            }
        case .settleDirectPrepaid(let settlement):
            guard entry.clientID != nil, !settlement.fundingEntries.contains(entry.id),
                  settlement.releaseID == DirectPrepaidSettlement.releaseID(for: entry.id)
            else { throw AttendanceError.invalidEntry }
        case .settleGroupAssignmentReuse(let settlement):
            guard let clientID = entry.clientID, settlement.hasValidIDs(id: entry.id) else { throw AttendanceError.invalidEntry }
            for claim in settlement.claims {
                let operations = try BookingRecords.operations(in: db, appointmentID: claim.visitID)
                guard operations.contains(where: { $0.id == claim.bookingID && $0.kind == .create &&
                    $0.clientID == clientID && $0.group == nil && $0.standingSlotID == nil })
                else { throw AttendanceError.invalidEntry }
            }
        case .resolveGroupCreditAssignment(let decision):
            guard entry.clientID == nil, decision.hasValidIDs(id: entry.id), try groupExists(decision.groupID, in: db)
            else { throw AttendanceError.invalidEntry }
        case .settlePersonalTransfer(let settlement):
            guard entry.clientID != nil, settlement.hasDistinctFunding
            else { throw AttendanceError.invalidEntry }
            for claim in [settlement.kept, settlement.released] {
                let operations = try BookingRecords.operations(in: db, appointmentID: claim.visitID)
                let solo = Set(operations.filter { $0.group == nil }.map(\.id))
                guard !claim.bookingHeads.isEmpty, claim.bookingHeads.isSubset(of: solo) else { throw AttendanceError.invalidEntry }
            }
        case .purchase(let purchase):
            try validateLedgerDate(purchase.date)
            try validateAmounts(purchase.amount, purchase.listedRate)
            guard entry.clientID != nil, (1...1_000_000).contains(purchase.sessions)
            else { throw AttendanceError.invalidEntry }
        case .groupAttendance(let operation):
            let members = operation.roster.members.map(\.id)
            let decision = operation.decision
            let guests = decision?.guestCount ?? 0
            let timing: AttendanceKind = decision?.attendeeIDs.isEmpty == true && guests == 0 ? .noShow : .attended
            guard entry.clientID == nil, operation.scheduled.zone == timeZone,
                  timing.canRecord(for: operation.scheduled, at: entry.recordedAt), !operation.bookingHeads.isEmpty,
                  !members.isEmpty, (0...1_000_000).contains(guests),
                  decision?.purchaseID == nil || (decision?.billedHeadcount ?? 0) > 0,
                  decision != nil || !operation.predecessors.isEmpty,
                  operation.hasValidKeptDropInPaymentLink,
                  operation.overageResolution == nil || !operation.predecessors.isEmpty,
                  operation.dropInPaymentResolution == nil ||
                      (operation.overageResolution == nil && !operation.predecessors.isEmpty && operation.reassignedPayer != true),
                  operation.reassignedPayer != true || (decision?.needsPayment == true && !operation.predecessors.isEmpty)
            else { throw AttendanceError.invalidEntry }
            if let review = operation.reviewedMove {
                let bookings = Dictionary(uniqueKeysWithValues: try BookingRecords.operations(in: db,
                    appointmentID: operation.appointmentID).map { ($0.id, $0) })
                guard !operation.predecessors.isEmpty, review.attendanceSourceID != entry.id, !review.bookingHeads.contains(entry.id),
                      GroupAttendanceMoveEvidence.matches(review, recorded: operation, bookings: bookings)
                else { throw AttendanceError.invalidEntry }
            }
            if let host = operation.soloHostID {
                guard operation.roster.id == host, members == [host] else { throw AttendanceError.invalidEntry }
                _ = try Self.client(withID: host, in: db)
            } else if try !GroupRecords.hasRecordedRoster(operation.roster, in: db) {
                throw AttendanceError.invalidEntry
            }
            if let decision {
                guard Set(decision.attendeePayments.keys).isSubset(of: decision.attendeeIDs),
                      (0...guests).contains(decision.noChargeGuestCount) else {
                    throw AttendanceError.invalidEntry
                }
                if decision.wasRecordedWithPaymentsOff {
                    guard decision.billedHeadcount == 0, decision.purchaseID == nil, decision.payerID == nil,
                          decision.overage == nil, decision.upgrade == nil,
                          decision.attendeePayments.values.allSatisfy({ $0 == .noCharge })
                    else { throw AttendanceError.invalidEntry }
                }
                if let upgrade = decision.upgrade {
                    guard upgrade.isValid, operation.soloHostID == nil, decision.overage == nil, decision.purchaseID != nil,
                          upgrade.quote.groupID == (decision.payerID ?? operation.roster.id),
                          upgrade.quote.sharedGroupID == nil, upgrade.quote.package.duration == operation.scheduled.duration,
                          upgrade.quote.package.people == decision.billedHeadcount else { throw AttendanceError.invalidEntry }
                    try validateLedgerDate(upgrade.quote.date)
                }
                if let payerID = decision.payerID {
                    guard operation.soloHostID == nil,
                          try GroupRecords.hasRecordedMember(payerID, in: operation.roster.id, db: db)
                    else { throw AttendanceError.invalidEntry }
                }
                if let overage = decision.overage {
                    guard decision.purchaseID != nil, overage.coveredPeople > 0, overage.coveredPeople < decision.billedHeadcount
                    else { throw AttendanceError.invalidEntry }
                    if case .waived = overage, operation.overageResolution != .waive, operation.predecessors.isEmpty {
                        throw AttendanceError.invalidEntry
                    }
                }
                for id in decision.attendeeIDs.subtracting(members) {
                    _ = try Self.client(withID: id, in: db)
                }
            }
            let bookingOps = try BookingRecords.operations(in: db, appointmentID: operation.appointmentID)
            guard bookingOps.filter({ operation.bookingHeads.contains($0.id) }).allSatisfy(operation.matchesBooking)
            else { throw AttendanceError.invalidEntry }
        case .reviseGroupPurchase(let revision):
            guard entry.id != revision.purchaseID, !revision.predecessors.isEmpty, revision.keptRevisionID != entry.id
            else { throw AttendanceError.invalidEntry }
            if let scope = revision.keptScope {
                guard scope != .receipt, revision.keptRevisionID != nil, revision.purchase != nil else { throw AttendanceError.invalidEntry }
            }
            if let purchase = revision.purchase {
                try validateLedgerDate(purchase.date)
                guard purchase.hasValidTerms else { throw AttendanceError.invalidEntry }
            }
        case .groupPurchase(let purchase):
            try validateLedgerDate(purchase.date)
            guard purchase.hasValidTerms else { throw AttendanceError.invalidEntry }
            if let clientID = entry.clientID {
                guard purchase.groupID == clientID else { throw AttendanceError.invalidEntry }
                if let groupID = purchase.sharedGroupID {
                    guard try Bool.fetchOne(db, sql: """
                        SELECT EXISTS (
                            SELECT 1 FROM client_group_revision_member m
                            JOIN client_group_revision r ON r.id = m.revision_id
                            WHERE r.group_id = ? AND m.client_id = ?
                        )
                        """, arguments: [groupID, clientID]) == true else { throw AttendanceError.invalidEntry }
                }
                return
            }
            guard purchase.sharedGroupID == nil, try groupExists(purchase.groupID, in: db)
            else { throw AttendanceError.invalidEntry }
        case .packageCreditMove(let move):
            try validateLedgerDate(move.date)
            guard move.isValid, entry.clientID == move.recipientID, move.allocations[entry.id] == nil
            else { throw AttendanceError.invalidEntry }
            if let groupID = move.sourceGroupID {
                guard try groupExists(groupID, in: db) else { throw AttendanceError.invalidEntry }
            } else {
                _ = try Self.client(withID: move.sourceID, in: db)
            }
        case .refund(let refund):
            try validateLedgerDate(refund.date)
            try validateAmounts(refund.amount)
            guard entry.clientID != nil, (0...1_000_000).contains(refund.sessions), refund.sessions > 0 || refund.amount > 0
            else { throw AttendanceError.invalidEntry }
        case .resolveRefunds(let resolution):
            guard entry.clientID != nil, !resolution.predecessors.isEmpty else { throw AttendanceError.invalidEntry }
        }
    }

    func validateDependencies(_ entry: LedgerEntry, with entries: [UUID: LedgerEntry]) throws {
        // Package uses retain the original purchase ID. Validate stable links here and
        // check the effective dimensions and credit when projecting the ledger.
        func validateFunding(_ funding: SessionRefund.Funding, for purchaseID: UUID) throws {
            guard funding.purchases.contains(purchaseID), funding.purchases.isDisjoint(with: funding.charges)
            else { throw AttendanceError.invalidEntry }
            for id in funding.purchases {
                if let receipt = entries[id] {
                    guard receipt.clientID == entry.clientID, case .purchase = receipt.fact else { throw AttendanceError.invalidEntry }
                }
            }
            for id in funding.charges {
                if let charge = entries[id] {
                    guard charge.clientID == entry.clientID, case .outcome(let op) = charge.fact,
                          (op.decision?.legacyQuarterUnits ?? 0) > 0 else { throw AttendanceError.invalidEntry }
                }
            }
        }
        let predecessors = previousEntries(for: entry)
        for id in predecessors {
            guard id != entry.id else { throw AttendanceError.invalidEntry }
            if let prior = entries[id], !sameStream(entry, prior) { throw AttendanceError.invalidEntry }
        }
        var remaining = Array(predecessors)
        var ancestors: Set<UUID> = []
        while let id = remaining.popLast() {
            guard id != entry.id else { throw AttendanceError.invalidEntry }
            if ancestors.insert(id).inserted, let prior = entries[id] {
                remaining.append(contentsOf: previousEntries(for: prior))
            }
        }
        switch entry.fact {
        case .billing(let revision):
            if let choice = revision.policySelection {
                guard let scope = BillingScope(revision.change, clientID: entry.clientID)?.policyScope
                else { throw AttendanceError.invalidEntry }
                let history = ancestors.compactMap { entries[$0] }.filter { sameStream(entry, $0) }
                let projection = BillingPolicyProjection(history, scope: scope)
                if projection.contains(predecessors) {
                    guard projection.change(selecting: choice, at: predecessors) == revision.change
                    else { throw AttendanceError.invalidEntry }
                }
            }
        case .groupPurchase:
            if let applicationID = entry.paymentApplicationID, let application = entries[applicationID] {
                guard entry.matchesPaymentApplication(application) else { throw AttendanceError.invalidEntry }
            }
        case .reviseGroupPurchase(let revision):
            if let root = entries[revision.purchaseID] {
                guard root.clientID == entry.clientID, case .groupPurchase(let original) = root.fact,
                      revision.purchase?.hasSameAccountAndTax(as: original) != false else { throw AttendanceError.invalidEntry }
                if let selected = revision.keptRevisionID, ancestors.allSatisfy({ entries[$0] != nil }) {
                    guard let originalRecord = root.packageRecord else { throw AttendanceError.invalidEntry }
                    let history = Dictionary(uniqueKeysWithValues: ancestors.compactMap { id -> (UUID, GroupPurchaseRevision)? in
                        guard case .reviseGroupPurchase(let prior)? = entries[id]?.fact else { return nil }
                        return (id, prior)
                    })
                    let projection = LedgerProjection.packagePurchase(originalRecord, revisions: history, includeSettledOptions: true) { _, _ in true }
                    let scope = revision.keptScope ?? .receipt
                    guard !history.isEmpty, projection.version.headIDs == predecessors,
                          projection.options.contains(where: {
                              $0.id == selected && $0.scope == scope && $0.canKeep && $0.purchase == revision.purchase
                          })
                    else { throw AttendanceError.invalidEntry }
                }
            }
        case .outcome(let operation):
            if let reuse = operation.groupAssignmentReuse, reuse.dependencies.allSatisfy({ entries[$0] != nil }) {
                guard GroupCreditAssignmentDecision.matchesReuse(entry, in: entries) else { throw AttendanceError.invalidEntry }
            }
            if let settlementID = operation.personalTransferSettlementID, let settlementEntry = entries[settlementID] {
                guard case .settlePersonalTransfer(let settlement) = settlementEntry.fact, settlement.releaseID == entry.id
                else { throw AttendanceError.invalidEntry }
            }
            if let settlementID = operation.directPrepaidSettlementID {
                if let audit = entries[settlementID] {
                    guard case .settleDirectPrepaid(let settlement) = audit.fact,
                          settlement.releaseID == entry.id
                    else { throw AttendanceError.invalidEntry }
                    if !settlement.usesOrdinaryDelivery || (settlement.fundingEntries.allSatisfy({ entries[$0] != nil }) &&
                        settlement.hasComparedEvidence(in: entries)) {
                        guard settlement.matches(id: settlementID, clientID: audit.clientID, in: entries)
                        else { throw AttendanceError.invalidEntry }
                    }
                } else if operation.ordinaryDirectPrepaidRelease != true { throw AttendanceError.invalidEntry }
            }
            if let context = operation.refundContext {
                guard (operation.decision?.legacyQuarterUnits ?? 0) > 0,
                      context.purchases.isDisjoint(with: context.appliedRefunds) else { throw AttendanceError.invalidEntry }
                for id in context.purchases {
                    if let receipt = entries[id] {
                        guard receipt.clientID == entry.clientID, case .purchase = receipt.fact else { throw AttendanceError.invalidEntry }
                    }
                }
                for id in context.appliedRefunds {
                    if let refund = entries[id] {
                        guard refund.clientID == entry.clientID, case .refund = refund.fact else { throw AttendanceError.invalidEntry }
                    }
                }
            }
            if let decision = operation.decision, let id = decision.packagePayment?.purchaseID, let purchaseEntry = entries[id] {
                guard purchaseEntry.clientID == entry.clientID,
                      let purchase = purchaseEntry.packageRecord,
                      !purchase.isMovedCredit || purchase.purchase.package.duration == decision.scheduled.duration
                else { throw AttendanceError.invalidEntry }
            }
            if let decision = operation.decision, decision.chargedMissedVisit,
               let policyID = decision.policyRevision, let policy = entries[policyID] {
                guard case .billing(let revision) = policy.fact, case .practice(let terms) = revision.change,
                      terms.permitsCharge(for: decision.kind) else { throw AttendanceError.invalidEntry }
            }
            if let chosen = operation.chosenOperationID, let selected = entries[chosen] {
                guard case .outcome(let prior) = selected.fact, prior.decision == operation.decision
                else { throw AttendanceError.invalidEntry }
            }
        case .settleDirectPrepaid(let settlement):
            if settlement.usesOrdinaryDelivery,
               !settlement.fundingEntries.union([settlement.releaseID]).allSatisfy({ entries[$0] != nil }) ||
                !settlement.hasComparedEvidence(in: entries) { break }
            guard !entries.values.contains(where: { other in
                guard other.id != entry.id, case .settleDirectPrepaid(let prior) = other.fact else { return false }
                return prior.purchaseID == settlement.purchaseID &&
                    (!settlement.usesOrdinaryDelivery || !prior.usesOrdinaryDelivery || !settlement.isSameContest(as: prior))
            }), settlement.matches(id: entry.id, clientID: entry.clientID, in: entries)
            else { throw AttendanceError.invalidEntry }
        case .settlePersonalTransfer(let settlement):
            let required = settlement.fundingEntries.union([settlement.releaseID])
            if required.allSatisfy({ entries[$0] != nil }) {
                guard settlement.matches(id: entry.id, clientID: entry.clientID, in: entries) else { throw AttendanceError.invalidEntry }
            }
        case .settleGroupAssignmentReuse(let settlement):
            if settlement.dependencies.allSatisfy({ entries[$0] != nil }) {
                guard settlement.matches(id: entry.id, clientID: entry.clientID, in: entries) else { throw AttendanceError.invalidEntry }
            }
        case .resolveGroupCreditAssignment(let decision):
            if decision.dependencies.allSatisfy({ entries[$0] != nil }), decision.hasAssignmentWitnesses(in: entries) {
                guard entry.clientID == nil, decision.matches(id: entry.id, in: entries) else { throw AttendanceError.invalidEntry }
            }
        case .groupAttendance(let operation):
            if let reviewedMove = operation.reviewedMove {
                guard GroupAttendanceMoveEvidence.observesMoveChoices(operation, in: entries) else { throw AttendanceError.invalidEntry }
                if let prior = entries[reviewedMove.attendanceSourceID] {
                    guard case .groupAttendance(let recorded) = prior.fact,
                          GroupAttendanceMoveEvidence.retainsRecordedOutcome(operation, from: recorded)
                    else { throw AttendanceError.invalidEntry }
                }
            } else if operation.keptDropInPaymentID != nil {
                guard operation.hasValidKeptDropInPaymentLink else { throw AttendanceError.invalidEntry }
                let history = Dictionary(uniqueKeysWithValues: ancestors.compactMap { id -> (UUID, GroupAttendanceOperation)? in
                    guard case .groupAttendance(let prior)? = entries[id]?.fact else { return nil }
                    return (id, prior)
                })
                let observed = predecessors.compactMap { history[$0] }
                if observed.count == predecessors.count,
                   observed.allSatisfy({ $0.predecessors.allSatisfy { history[$0] != nil } }) {
                    guard operation.keepsRecordedDropInPayment(in: history, ledger: entries) else { throw AttendanceError.invalidEntry }
                }
            } else if let resolution = operation.dropInPaymentResolution {
                for id in predecessors {
                    guard let prior = entries[id] else { continue }
                    guard case .groupAttendance(let original) = prior.fact, operation.settlesDropInPayment(from: original)
                    else { throw AttendanceError.invalidEntry }
                    if original.decision?.payerID == nil, let sourceID = original.decision?.purchaseID,
                       let source = entries[sourceID] {
                        guard source.clientID == operation.decision?.payerID else { throw AttendanceError.invalidEntry }
                    }
                }
                if resolution == .purchase, let purchaseID = operation.decision?.purchaseID, let linked = entries[purchaseID] {
                    guard case .groupPurchase = linked.fact,
                          linked.paymentApplicationID == nil || linked.matchesPaymentApplication(entry)
                    else { throw AttendanceError.invalidEntry }
                }
            } else if let upgrade = operation.decision?.upgrade {
                for id in predecessors {
                    guard let prior = entries[id] else { continue }
                    guard case .groupAttendance(let original) = prior.fact, original.decision?.upgrade == upgrade
                    else { throw AttendanceError.invalidEntry }
                }
                guard !predecessors.isEmpty else { throw AttendanceError.invalidEntry }
            }
            if operation.reassignedPayer == true {
                for id in predecessors {
                    guard let prior = entries[id] else { continue }
                    guard case .groupAttendance(let original) = prior.fact, operation.reassignsUnpaidVisit(from: original)
                    else { throw AttendanceError.invalidEntry }
                }
            }
            if let id = operation.decision?.purchaseID, let entry = entries[id] {
                guard let record = entry.packageRecord else { throw AttendanceError.invalidEntry }
                let payer = operation.soloHostID ?? operation.decision?.payerID
                let matchesAccount = if entry.clientID == nil {
                    payer == nil && operation.roster.id == record.purchase.groupID
                } else if let payer {
                    payer == record.purchase.groupID
                } else {
                    permitsSharedCredit(record, group: operation.roster)
                }
                guard matchesAccount, !record.isMovedCredit || operation.matchesHostedPurchase(record)
                else { throw AttendanceError.invalidEntry }
            }
            for (clientID, payment) in operation.decision?.attendeePayments ?? [:] {
                if let id = payment.purchaseID, let entry = entries[id] {
                    guard entry.clientID == clientID, let record = entry.packageRecord,
                          !record.isMovedCredit || operation.matchesPersonalPurchase(record.purchase, clientID: clientID)
                    else { throw AttendanceError.invalidEntry }
                }
            }
            if operation.overageResolution != nil {
                for id in predecessors {
                    guard let prior = entries[id] else { continue }
                    guard case .groupAttendance(let original) = prior.fact, operation.resolvesOverage(from: original)
                    else { throw AttendanceError.invalidEntry }
                    if original.decision?.payerID == nil, let payerID = operation.decision?.payerID,
                       let source = original.decision?.purchaseID.flatMap({ entries[$0] }) {
                        guard source.clientID == payerID else { throw AttendanceError.invalidEntry }
                    }
                }
            } else if operation.reviewedMove == nil, operation.keptDropInPaymentID == nil,
                      case .waived = operation.decision?.overage {
                for id in predecessors {
                    guard let prior = entries[id] else { continue }
                    guard case .groupAttendance(let saved) = prior.fact,
                          saved.decision?.overage == operation.decision?.overage,
                          saved.decision?.purchaseID == operation.decision?.purchaseID else { throw AttendanceError.invalidEntry }
                }
            }
        case .packageCreditMove(let move):
            for (purchaseID, revisions) in move.purchaseRevisions {
                for id in revisions {
                    guard id != entry.id else { throw AttendanceError.invalidEntry }
                    if let observed = entries[id] {
                        guard case .reviseGroupPurchase(let revision) = observed.fact, revision.purchaseID == purchaseID
                        else { throw AttendanceError.invalidEntry }
                    }
                }
            }
            for (purchaseID, decisions) in move.assignmentDecisions {
                var selected: Set<Set<UUID>> = []
                for id in decisions {
                    guard id != entry.id else { throw AttendanceError.invalidEntry }
                    if let observed = entries[id] {
                        guard observed.clientID == nil, case .resolveGroupCreditAssignment(let decision) = observed.fact,
                              decision.purchaseID == purchaseID, decision.groupID == move.sourceGroupID
                        else { throw AttendanceError.invalidEntry }
                        selected.insert(decision.keptAssignmentIDs)
                    }
                }
                guard selected.count <= 1 else { throw AttendanceError.invalidEntry }
            }
            for (id, count) in move.allocations {
                guard let source = entries[id] else { continue }
                guard source.clientID == (move.sourceGroupID == nil ? move.sourceID : nil),
                      let record = source.packageRecord, record.purchase.groupID == move.sourceID,
                      !record.isMovedCredit || (record.purchase.package == move.package && count <= record.purchase.sessions)
                else { throw AttendanceError.invalidEntry }
            }
            var sources = Array(move.allocations.keys)
            var checked: Set<UUID> = []
            while let sourceID = sources.popLast() {
                guard sourceID != entry.id else { throw AttendanceError.invalidEntry }
                if checked.insert(sourceID).inserted, case .packageCreditMove(let prior) = entries[sourceID]?.fact {
                    sources.append(contentsOf: prior.allocations.keys)
                }
            }
        case .refund(let refund):
            if let releases = refund.creditReleases {
                guard refund.funding != nil, refund.sessions > 0 else { throw AttendanceError.invalidEntry }
                for id in releases {
                    if let outcome = entries[id] {
                        guard outcome.clientID == entry.clientID, case .outcome = outcome.fact else { throw AttendanceError.invalidEntry }
                    }
                }
            }
            if let funding = refund.funding {
                try validateFunding(funding, for: refund.purchaseID)
            }
            if let purchase = entries[refund.purchaseID] {
                guard purchase.clientID == entry.clientID, case .purchase(let original) = purchase.fact,
                      refund.date >= original.date, refund.sessions <= original.sessions, refund.amount <= original.amount
                else { throw AttendanceError.invalidEntry }
            }
        case .resolveRefunds(let resolution):
            if let funding = resolution.funding {
                try validateFunding(funding.credit, for: resolution.purchaseID)
                guard funding.credit.purchases.isDisjoint(with: funding.outcomes) else { throw AttendanceError.invalidEntry }
                for id in funding.outcomes {
                    if let outcome = entries[id] {
                        guard outcome.clientID == entry.clientID, case .outcome = outcome.fact else { throw AttendanceError.invalidEntry }
                    }
                }
            }
            if let purchase = entries[resolution.purchaseID] {
                guard purchase.clientID == entry.clientID, case .purchase = purchase.fact
                else { throw AttendanceError.invalidEntry }
            }
            if ancestors.allSatisfy({ entries[$0] != nil }) {
                // A debit can reveal a conflict after a later refund joined the
                // concurrent branches, or after the owner previously chose between them.
                guard resolution.predecessors.count > 1 || ancestors.contains(where: { id in
                    switch entries[id]?.fact {
                    case .resolveRefunds: return true
                    case .refund(let refund): return refund.predecessors.count > 1
                    default: return false
                    }
                }) else { throw AttendanceError.invalidEntry }
                guard resolution.keeping.isSubset(of: ancestors), resolution.keeping.allSatisfy({
                    if case .refund = entries[$0]?.fact { return true }
                    return false
                }) else { throw AttendanceError.invalidEntry }
            }
        default:
            break
        }
    }

    private func groupExists(_ id: UUID, in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM client_group WHERE id = ?)", arguments: [id]) == true
    }

    private func validateAmounts(_ amounts: Int?...) throws {
        guard amounts.compactMap({ $0 }).allSatisfy({ (0...1_000_000_000).contains($0) })
        else { throw AttendanceError.invalidEntry }
    }

    private func validateLedgerClient(_ entry: LedgerEntry, appointmentID: UUID, in db: Database) throws {
        guard let clientID = entry.clientID else { throw AttendanceError.invalidEntry }
        let local = try BookingRecords.operations(in: db, appointmentID: appointmentID)
        guard local.allSatisfy({ $0.clientID == clientID && $0.group == nil }) else { throw AttendanceError.invalidEntry }
    }

    func previousEntries(for entry: LedgerEntry) -> Set<UUID> {
        switch entry.fact {
        case .billing(let revision): revision.predecessors
        case .outcome(let outcome): outcome.predecessors
        case .groupAttendance(let outcome): outcome.predecessors
        case .reviseGroupPurchase(let revision): revision.predecessors
        case .refund(let refund): refund.predecessors
        case .resolveRefunds(let resolution): resolution.predecessors
        case .settlePersonalTransfer(let settlement): settlement.predecessors
        case .settleGroupAssignmentReuse(let settlement): settlement.predecessors
        case .resolveGroupCreditAssignment(let decision): decision.predecessors
        case .purchase, .groupPurchase, .packageCreditMove, .settleDirectPrepaid: []
        }
    }

    private func sameStream(_ entry: LedgerEntry, _ prior: LedgerEntry) -> Bool {
        if case .settlePersonalTransfer(let lhs) = entry.fact, case .settlePersonalTransfer(let rhs) = prior.fact {
            return lhs.isSameContest(as: rhs)
        }
        guard entry.clientID == prior.clientID else { return false }
        switch (entry.fact, prior.fact) {
        case (.billing(let lhs), .billing(let rhs)):
            return BillingScope(lhs.change, clientID: entry.clientID) == BillingScope(rhs.change, clientID: prior.clientID)
        case (.outcome(let lhs), .outcome(let rhs)):
            return lhs.appointmentID == rhs.appointmentID
        case (.groupAttendance(let lhs), .groupAttendance(let rhs)):
            return lhs.appointmentID == rhs.appointmentID && lhs.roster.id == rhs.roster.id && lhs.soloHostID == rhs.soloHostID
        case (.reviseGroupPurchase(let revision), .groupPurchase):
            return revision.purchaseID == prior.id
        case (.reviseGroupPurchase(let lhs), .reviseGroupPurchase(let rhs)):
            return lhs.purchaseID == rhs.purchaseID
        case (.resolveGroupCreditAssignment(let lhs), .resolveGroupCreditAssignment(let rhs)):
            return lhs.canFollow(rhs)
        case (.settleGroupAssignmentReuse(let lhs), .settleGroupAssignmentReuse(let rhs)):
            return lhs.isSameContest(as: rhs)
        case (.refund, .refund), (.refund, .resolveRefunds), (.resolveRefunds, .refund), (.resolveRefunds, .resolveRefunds):
            // All legacy receipts draw on one client's prepaid sessions.
            return true
        default:
            return false
        }
    }
}
