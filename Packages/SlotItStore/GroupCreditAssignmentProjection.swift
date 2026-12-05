import Foundation
import SlotItDomain

struct GroupCreditAssignmentProjection {
    var conflicts: [GroupCreditAssignmentConflict] = []
    var heldFunding: [UUID: Int] = [:]
    var excluded: Set<UUID> = []
    var released: Set<UUID> = []
    var paymentDueOutcomes: Set<UUID> = []
    var releasedPayments: [UUID: Set<UUID>] = [:]
    var pendingSharedPayments: [UUID: Set<UUID>] = [:]
    var partialTransferFunding: [UUID: UUID] = [:]
    var reuseRequiresClear: Set<UUID> = []
    struct ReuseHead {
        let appointmentID: UUID
        let proof: OutcomeOperation.GroupAssignmentReuse
        let isCleared: Bool
    }
    var reuseHeads: [UUID: [ReuseHead]] = [:]
    struct ReuseContest {
        let source: GroupAssignmentReuseSettlement.Source
        let claims: [GroupAssignmentReuseSettlement.Claim]
        let predecessorIDs: Set<UUID>
    }
    private struct ReuseTrace {
        let head: ReuseHead?
        let held: Set<UUID>
        let returnedUnitIsHeld: Bool
        var released: Set<UUID> = []
        var review: ReuseContest?
    }
    var reuseContests: [ReuseContest] = []
    var paymentDueReusedOutcomes: Set<UUID> = []
    var heldSoloPayments: Set<UUID> = []
    var decisionHeads: [UUID: Set<UUID>] = [:]

    init(entries: [LedgerEntry], purchases: [UUID: GroupPurchaseRecord]) {
        var moves: [UUID: [LedgerEntry]] = [:]
        var remainderMoves: [UUID: [UUID: Int]] = [:]
        for entry in entries {
            if case .packageCreditMove(let move) = entry.fact, move.sourceGroupID != nil {
                for (funding, count) in move.allocations {
                    if move.assignmentDecisions[funding] == nil {
                        moves[funding, default: []].append(entry)
                    } else {
                        remainderMoves[funding, default: [:]][entry.id] = count
                    }
                }
            }
        }
        guard moves.values.contains(where: { $0.count >= 2 }) else { return }

        let byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        let uses = GroupCreditAssignmentDecision.useIndex(entries)
        var decisions: [UUID: [(id: UUID, choice: GroupCreditAssignmentDecision)]] = [:]
        for entry in entries {
            if case .resolveGroupCreditAssignment(let choice) = entry.fact, entry.clientID == nil,
               choice.matches(id: entry.id, in: byID) {
                decisions[choice.purchaseID, default: []].append((entry.id, choice))
            }
        }
        let reuseChoices = Dictionary(grouping: entries.compactMap { entry -> (UUID, GroupAssignmentReuseSettlement)? in
            guard case .settleGroupAssignmentReuse(let choice) = entry.fact,
                  choice.matches(id: entry.id, clientID: entry.clientID, in: byID) else { return nil }
            return (entry.id, choice)
        }, by: { $0.1.source })
        var rawOutcomes: [UUID: OutcomeState]?
        var groupAttendanceHeads: [UUID: UUID]?
        func releaseDetails(_ uses: GroupCreditAssignmentDecision.DownstreamUses) -> [GroupCreditAssignmentConflict.AffectedVisit]? {
            guard uses.canRelease else { return nil }
            if !uses.attendance.isEmpty, rawOutcomes == nil { rawOutcomes = LedgerProjection.outcomes(entries) }
            if !uses.sharedAttendance.isEmpty, groupAttendanceHeads == nil {
                groupAttendanceHeads = GroupCreditAssignmentDecision.uniqueGroupAttendanceHeads(entries)
            }
            var visits: [GroupCreditAssignmentConflict.AffectedVisit] = []
            for id in uses.attendance {
                guard let row = byID[id], let clientID = row.clientID, case .outcome(let operation) = row.fact,
                      let decision = operation.decision, let outcome = rawOutcomes?[operation.appointmentID],
                      !outcome.needsResolution, !outcome.hasPendingOperations else { return nil }
                if outcome.settledID == id {
                    visits.append(.init(id: operation.appointmentID, clientID: clientID, decision: decision))
                }
            }
            for (id, funding) in uses.sharedAttendance {
                guard funding.count == 1, let receipt = funding.first, let clientID = byID[receipt]?.clientID,
                      case .groupAttendance(let operation)? = byID[id]?.fact,
                      let head = groupAttendanceHeads?[operation.appointmentID] else { return nil }
                if head == id {
                    visits.append(.init(id: operation.appointmentID, clientID: clientID, scheduled: operation.scheduled))
                }
            }
            return visits.sorted { ($0.scheduled.start, $0.id.uuidString) < ($1.scheduled.start, $1.id.uuidString) }
        }
        func mixedVisits(_ scope: GroupCreditAssignmentDecision.MixedPaymentScope, requireActive: Bool)
            -> [GroupCreditAssignmentConflict.AffectedVisit]? {
            if rawOutcomes == nil { rawOutcomes = LedgerProjection.outcomes(entries) }
            var visits: [GroupCreditAssignmentConflict.AffectedVisit] = []
            for (appointmentID, id) in scope.payments {
                guard let row = byID[id], let clientID = row.clientID, case .outcome(let operation) = row.fact,
                      let decision = operation.decision, let outcome = rawOutcomes?[appointmentID],
                      !outcome.needsResolution, !outcome.hasPendingOperations,
                      !requireActive || outcome.settledID == id else { return nil }
                visits.append(.init(id: appointmentID, clientID: clientID, decision: decision))
            }
            return visits.sorted { ($0.scheduled.start, $0.id.uuidString) < ($1.scheduled.start, $1.id.uuidString) }
        }
        func contestedVisits(_ scope: GroupCreditAssignmentDecision.ContestedMixedPaymentScope, requireActive: Bool)
            -> (transfer: [GroupCreditAssignmentConflict.AffectedVisit], direct: GroupCreditAssignmentConflict.AffectedVisit)? {
            guard let visits = mixedVisits(scope.transfer, requireActive: requireActive),
                  let row = byID[scope.directPaymentID], let clientID = row.clientID,
                  case .outcome(let operation) = row.fact, let decision = operation.decision,
                  let outcome = rawOutcomes?[scope.directVisitID], !outcome.needsResolution, !outcome.hasPendingOperations,
                  !requireActive || outcome.settledID == row.id else { return nil }
            return (visits, .init(id: scope.directVisitID, clientID: clientID, decision: decision))
        }
        func compareReuse(_ candidates: [UUID: Set<UUID>], source: GroupAssignmentReuseSettlement.Source)
            -> (review: ReuseContest?, kept: GroupAssignmentReuseSettlement.Claim?, released: GroupAssignmentReuseSettlement.Claim?) {
            guard candidates.count == 2, let client = byID[source.fundingID]?.clientID else { return (nil, nil, nil) }
            let claims = candidates.compactMap { visit, payments -> GroupAssignmentReuseSettlement.Claim? in
                guard payments.count == 1, let id = payments.first, case .outcome(let operation)? = byID[id]?.fact,
                      let heads = operation.observedBookingHeads, heads.count == 1, let booking = heads.first else { return nil }
                let claim = GroupAssignmentReuseSettlement.Claim(visitID: visit, paymentID: id, bookingID: booking)
                return GroupAssignmentReuseSettlement.chargedVisit(claim, source: source, clientID: client, in: byID) == nil ? nil : claim
            }.sorted { $0.visitID.uuidString < $1.visitID.uuidString }
            guard claims.count == 2 else { return (nil, nil, nil) }
            let choices = reuseChoices[source, default: []].filter { Set($0.1.claims) == Set(claims) }
            let superseded = Set(choices.flatMap { $0.1.predecessors })
            let heads = choices.filter { !superseded.contains($0.0) }
            let kept = Set(heads.map { $0.1.kept })
            if kept.count == 1, let winner = kept.first, let loser = claims.first(where: { $0 != winner }) {
                return (nil, winner, loser)
            }
            guard claims.allSatisfy({ claim in
                guard let outcome = rawOutcomes?[claim.visitID] else { return false }
                return outcome.settledID == claim.paymentID && !outcome.hasPendingOperations && !outcome.needsResolution
            }) else { return (nil, nil, nil) }
            return (.init(source: source, claims: claims, predecessorIDs: Set(heads.map(\.0))), nil, nil)
        }

        func traceReuse(from original: UUID, funding: UUID, choiceID: UUID, payments: Set<UUID>,
                        allowsChoice: Bool = false) -> ReuseTrace {
            if rawOutcomes == nil { rawOutcomes = LedgerProjection.outcomes(entries) }
            guard case .outcome(let kept)? = byID[original]?.fact else {
                return .init(head: nil, held: payments, returnedUnitIsHeld: false)
            }
            var afterClear: [UUID: [UUID: Set<UUID>]] = [:]
            for id in payments {
                guard case .outcome(let operation)? = byID[id]?.fact, let proof = operation.groupAssignmentReuse else { continue }
                afterClear[proof.clearID, default: [:]][operation.appointmentID, default: []].insert(id)
            }
            var remaining = payments
            var appointment = kept.appointmentID
            var paymentIDs: Set<UUID> = [original]
            var precedingClear: UUID?
            var released: Set<UUID> = []
            while let current = rawOutcomes?[appointment], !current.needsResolution, !current.hasPendingOperations,
                  let currentID = current.settledID {
                if current.decision?.packagePayment == .prepaid(funding), paymentIDs.contains(currentID), let precedingClear {
                    let head = ReuseHead(appointmentID: appointment, proof: .init(choiceID: choiceID, clearID: precedingClear), isCleared: false)
                    return .init(head: head, held: remaining, returnedUnitIsHeld: false, released: released)
                }
                guard current.decision == nil,
                      let cleared = GroupCreditAssignmentDecision.paymentCleared(by: currentID, funding: funding, in: byID),
                      paymentIDs.contains(cleared.id) else { break }
                guard let next = afterClear.removeValue(forKey: currentID) else {
                    let head = ReuseHead(appointmentID: appointment, proof: .init(choiceID: choiceID, clearID: currentID), isCleared: true)
                    return .init(head: head, held: remaining, returnedUnitIsHeld: false, released: released)
                }
                let visit: (id: UUID, payments: Set<UUID>)
                if next.count == 1, let single = next.first {
                    visit = (single.key, single.value)
                } else if allowsChoice {
                    let source = GroupAssignmentReuseSettlement.Source(allocationID: choiceID, clearID: currentID, fundingID: funding)
                    let comparison = compareReuse(next, source: source)
                    guard let kept = comparison.kept, let losing = comparison.released else {
                        return .init(head: nil, held: remaining, returnedUnitIsHeld: true, released: released, review: comparison.review)
                    }
                    released.insert(losing.paymentID)
                    remaining.remove(losing.paymentID)
                    visit = (kept.visitID, [kept.paymentID])
                } else {
                    return .init(head: nil, held: remaining, returnedUnitIsHeld: true, released: released)
                }
                guard let nextOutcome = rawOutcomes?[visit.id], !nextOutcome.needsResolution, !nextOutcome.hasPendingOperations else {
                    return .init(head: nil, held: remaining, returnedUnitIsHeld: true, released: released)
                }
                precedingClear = currentID
                appointment = visit.id
                paymentIDs = visit.payments
                remaining.subtract(visit.payments)
            }
            return .init(head: nil, held: remaining, returnedUnitIsHeld: false, released: released)
        }

        func reuseChain(_ selection: GroupCreditAssignmentDecision.MixedPaymentSelection, choiceID: UUID, choiceIDs: Set<UUID>)
            -> (scope: GroupCreditAssignmentDecision.MixedPaymentScope, head: ReuseHead?)? {
            let transfer = selection.transferID
            let additional = uses[transfer, default: []].subtracting([selection.keptPaymentID, selection.releasedPaymentID])
            guard let scope = GroupCreditAssignmentDecision.mixedPaymentScope(of: selection.releasedFundingID, using: uses,
                       entries: byID, reapplying: additional),
                  additional.allSatisfy({ id in
                      guard let entry = byID[id], case .outcome(let operation) = entry.fact, let proof = operation.groupAssignmentReuse
                      else { return false }
                      return choiceIDs.contains(proof.choiceID) &&
                          GroupCreditAssignmentDecision.reuseOrigin(of: entry, in: byID) == selection.keptPaymentID
                  }) else { return nil }
            let trace = traceReuse(from: selection.keptPaymentID, funding: transfer, choiceID: choiceID, payments: additional)
            guard trace.held.isEmpty else { return nil }
            return (scope, trace.head)
        }

        func allocationBasis(_ choice: GroupCreditAssignmentDecision.MixedPaymentAllocation)
            -> GroupCreditAssignmentDecision.ContestedMixedPaymentScope? {
            let originalIDs = choice.transferPaymentIDs.union([choice.directPaymentID, choice.transferID])
            let original = GroupCreditAssignmentDecision.useIndex(originalIDs.compactMap { byID[$0] })
            return GroupCreditAssignmentDecision.contestedMixedPaymentScope(of: choice.assignedFundingID, using: original, entries: byID)
        }

        func allocationReuses(_ choice: GroupCreditAssignmentDecision.MixedPaymentAllocation, choiceID: UUID, choiceIDs: Set<UUID>)
            -> (heads: [UUID: [ReuseHead]], reserved: [UUID: Int], held: Set<UUID>, released: [UUID: UUID], reviews: [ReuseContest])? {
            let roots = choice.reuseRoots
            let additional = [
                choice.transferID: uses[choice.transferID, default: []].subtracting(choice.transferPaymentIDs),
                choice.unrelatedFundingID: uses[choice.unrelatedFundingID, default: []].subtracting([choice.transferID, choice.directPaymentID]),
            ]
            var heads: [UUID: [ReuseHead]] = [:]
            var reserved: [UUID: Int] = [:]
            var held: Set<UUID> = []
            var released: [UUID: UUID] = [:]
            var reviews: [ReuseContest] = []
            for (funding, ids) in additional {
                guard let retained = roots[funding] else {
                    if !ids.isEmpty { return nil }
                    continue
                }
                var byOrigin: [UUID: Set<UUID>] = [:]
                var unproven: Set<UUID> = []
                for id in ids {
                    guard let entry = byID[id], case .outcome(let operation) = entry.fact,
                          operation.decision?.packagePayment == .prepaid(funding) else { return nil }
                    if let proof = operation.groupAssignmentReuse, choiceIDs.contains(proof.choiceID),
                       let origin = GroupCreditAssignmentDecision.reuseOrigin(of: entry, in: byID), retained.contains(origin) {
                        byOrigin[origin, default: []].insert(id)
                    } else {
                        unproven.insert(id)
                    }
                }
                held.formUnion(unproven)
                for origin in retained {
                    let trace = traceReuse(from: origin, funding: funding, choiceID: choiceID, payments: byOrigin[origin, default: []],
                                           allowsChoice: unproven.isEmpty)
                    held.formUnion(trace.held)
                    for payment in trace.released { released[payment] = funding }
                    if let review = trace.review { reviews.append(review) }
                    if trace.returnedUnitIsHeld || (trace.head?.isCleared == true && (!trace.held.isEmpty || !unproven.isEmpty)) {
                        reserved[funding, default: 0] += 1
                    } else if let head = trace.head {
                        heads[funding, default: []].append(head)
                    }
                }
            }
            return (heads, reserved, held, released, reviews)
        }
        func isClearedReuse(_ id: UUID, funding: UUID) -> Bool {
            guard case .outcome(let operation)? = byID[id]?.fact, let proof = operation.groupAssignmentReuse else { return false }
            if rawOutcomes == nil { rawOutcomes = LedgerProjection.outcomes(entries) }
            guard let current = rawOutcomes?[operation.appointmentID], !current.needsResolution, !current.hasPendingOperations,
                  let clearID = current.settledID,
                  let payment = GroupCreditAssignmentDecision.paymentCleared(by: clearID, funding: funding, in: byID)
            else { return false }
            return payment.operation.groupAssignmentReuse == proof
        }
        for (purchaseID, entries) in moves where entries.count >= 2 {
            guard let root = byID[purchaseID], root.clientID == nil, root.paymentApplicationID == nil,
                  case .groupPurchase(let original) = root.fact, original.sharedGroupID == nil,
                  let purchase = purchases[purchaseID]?.purchase, purchase.package == original.package,
                  uses[purchaseID, default: []].allSatisfy({ id in
                      guard case .packageCreditMove(let move)? = byID[id]?.fact else { return false }
                      return move.sourceGroupID == purchase.groupID
                  }) else { continue }
            let candidates = entries.sorted(by: { $0.id.uuidString < $1.id.uuidString }).compactMap { entry in
                GroupCreditAssignmentDecision.assignment(entry, fundedBy: purchaseID, purchase: original, in: byID).map { (entry.id, $0) }
            }
            let purchaseChoices = decisions[purchaseID, default: []]
            let ordinaryRemainders = remainderMoves[purchaseID, default: [:]]
            if entries.count > 2 {
                guard candidates.count == entries.count else { continue }
                projectMultiple(purchaseID: purchaseID, purchase: purchase, original: original,
                                candidates: candidates, uses: uses, byID: byID, choices: purchaseChoices,
                                remainder: ordinaryRemainders, releaseDetails: releaseDetails)
                continue
            }
            guard candidates.count == 2, Set(candidates.map { $0.1.recipientID }).count == 2,
                  candidates.reduce(0, { $0 + $1.1.sessions }) > original.sessions,
                  let groupName = candidates.first?.1.sourceName else { continue }

            let assignmentIDs = Set(candidates.map(\.0))
            let branches = assignmentIDs.reduce(into: [UUID: GroupCreditAssignmentDecision.DownstreamUses]()) { branches, assignment in
                branches[assignment] = GroupCreditAssignmentDecision.downstream(of: assignment, using: uses, entries: byID)
            }
            let mixed = assignmentIDs.reduce(into: [UUID: GroupCreditAssignmentDecision.MixedPaymentScope]()) { scopes, assignment in
                guard let scope = GroupCreditAssignmentDecision.mixedPaymentScope(of: assignment, using: uses, entries: byID),
                      let retained = purchases[scope.retainedFundingID], !retained.needsReview,
                      retained.purchase.package == purchase.package, retained.purchase.sessions == 1 else { return }
                scopes[assignment] = scope
            }
            let lateMixed = assignmentIDs.compactMap { assignment -> GroupCreditAssignmentDecision.ContestedMixedPaymentScope? in
                guard original.sessions == 1, purchase.sessions == 1, ordinaryRemainders.isEmpty,
                      let rival = assignmentIDs.first(where: { $0 != assignment }), branches[rival]?.ids.isEmpty == true,
                      let scope = GroupCreditAssignmentDecision.contestedMixedPaymentScope(of: assignment, using: uses, entries: byID),
                      let retained = purchases[scope.transfer.retainedFundingID], !retained.needsReview,
                      retained.purchase.package == purchase.package, retained.purchase.sessions == 1 else { return nil }
                return scope
            }.first
            func branchIDs(_ assignment: UUID) -> Set<UUID> {
                branches[assignment, default: .init()].ids.union(mixed[assignment].map { Set($0.payments.values) } ?? [])
            }
            let protected = assignmentIDs.filter { branches[$0]?.ids.isEmpty == false }
            let choices = purchaseChoices.filter { $0.choice.assignmentIDs == assignmentIDs }
            guard !choices.isEmpty || candidates.reduce(0, { $0 + $1.1.sessions }) > purchase.sessions else { continue }
            let availableForChoice = ordinaryRemainders.values.reduce(purchase.sessions) { max(0, $0 - $1) }
            let superseded = Set(choices.flatMap(\.choice.predecessors))
            let heads = choices.filter { !superseded.contains($0.id) }
            let selected = Set(heads.map(\.choice.keptAssignmentID))
            if selected.count == 1, let kept = selected.first, let setAside = assignmentIDs.first(where: { $0 != kept }),
               let losing = branches[setAside], branchIDs(kept).isDisjoint(with: branchIDs(setAside)),
               candidates.contains(where: { $0.0 == kept && $0.1.sessions <= availableForChoice }) {
                let selectedPayments = Set(heads.compactMap(\.choice.mixedPayment))
                let allocated = Set(heads.compactMap(\.choice.mixedPaymentAllocation))
                if allocated.count == 1, let choice = allocated.first,
                   let scope = lateMixed ?? allocationBasis(choice), scope.matches(choice, keeping: kept),
                   original.sessions == 1, purchase.sessions == 1, ordinaryRemainders.isEmpty,
                   uses[choice.assignedFundingID] == [choice.transferID],
                   let rival = assignmentIDs.first(where: { $0 != choice.assignedFundingID }), branches[rival]?.ids.isEmpty == true,
                   let retained = purchases[choice.unrelatedFundingID], !retained.needsReview,
                   retained.purchase.package == purchase.package, retained.purchase.sessions == 1,
                   contestedVisits(scope, requireActive: false) != nil,
                   selectedPayments.allSatisfy({ $0.keptPaymentID == choice.unrelatedPaymentID }),
                   let choiceID = heads.filter({ $0.choice.mixedPaymentAllocation == choice }).map(\.id).min(by: { $0.uuidString < $1.uuidString }),
                   let reuses = allocationReuses(choice, choiceID: choiceID, choiceIDs: Set(heads.map(\.id))) {
                    excluded.insert(setAside)
                    released.insert(setAside)
                    let sources = choice.retainedTransferFunding
                    if sources.isEmpty {
                        excluded.insert(choice.transferID)
                        released.insert(choice.transferID)
                    } else if sources.count == 1, let source = sources.first {
                        partialTransferFunding[choice.transferID] = source
                    }
                    paymentDueOutcomes.formUnion(choice.releasedPayments)
                    for payment in choice.releasedPayments {
                        let funding = payment == choice.directPaymentID ? choice.unrelatedFundingID : choice.transferID
                        releasedPayments[payment, default: []].insert(funding)
                    }
                    decisionHeads[purchaseID] = Set(heads.map(\.id))
                    reuseRequiresClear.formUnion(choice.reuseRoots.keys)
                    for (funding, frontiers) in reuses.heads { reuseHeads[funding, default: []].append(contentsOf: frontiers) }
                    for (funding, count) in reuses.reserved { heldFunding[funding, default: 0] += count }
                    reuseContests.append(contentsOf: reuses.reviews)
                    for (payment, funding) in reuses.released {
                        paymentDueReusedOutcomes.insert(payment)
                        releasedPayments[payment, default: []].insert(funding)
                    }
                    if !reuses.held.isEmpty {
                        // The original allocation still governs both inputs. Only the
                        // new competing spends are held while their review is open.
                        heldSoloPayments.formUnion(reuses.held.filter { id in
                            guard let entry = byID[id], case .outcome(let operation) = entry.fact,
                                  let funding = operation.decision?.packagePayment?.purchaseID else { return true }
                            return !isClearedReuse(id, funding: funding)
                        })
                        let reviewedPayments = Set(reuses.reviews.flatMap { $0.claims.map(\.paymentID) })
                        if !reuses.held.isSubset(of: reviewedPayments) {
                            let options = candidates.map { id, move in
                                GroupCreditAssignmentConflict.Option(id: id, move: move, canKeep: false,
                                    visitsNeedingPayment: [], releasedTransferCount: 0, releasedUses: [])
                            }
                            conflicts.append(.init(purchaseID: purchaseID, purchase: purchase, groupName: groupName, options: options,
                                decisionIDs: Set(heads.map(\.id)), useIDs: scope.operationIDs.union(reuses.held),
                                availableSessions: availableForChoice))
                        }
                    }
                    continue
                }
                if allocated.isEmpty, lateMixed == nil, selectedPayments.isEmpty, releaseDetails(losing) != nil,
                   heads.contains(where: { ($0.choice.releasedUses ?? []) == losing.ids }) {
                    excluded.insert(setAside)
                    released.insert(setAside)
                    released.formUnion(losing.transfers)
                    paymentDueOutcomes.formUnion(losing.attendance)
                    let funding = losing.transfers.union([setAside])
                    for id in losing.attendance {
                        if let entry = byID[id] {
                            releasedPayments[id, default: []].formUnion(GroupCreditAssignmentDecision.fundingUsed(by: entry).intersection(funding))
                        }
                    }
                    for (id, funding) in losing.sharedAttendance { releasedPayments[id, default: []].formUnion(funding) }
                    decisionHeads[purchaseID] = Set(heads.map(\.id))
                    continue
                }
                if allocated.isEmpty, lateMixed == nil, selectedPayments.count == 1, let selection = selectedPayments.first,
                   let choiceID = heads.filter({ $0.choice.mixedPayment == selection }).map(\.id).min(by: { $0.uuidString < $1.uuidString }),
                   let chain = reuseChain(selection, choiceID: choiceID, choiceIDs: Set(heads.map(\.id))),
                   let retained = purchases[selection.retainedFundingID], !retained.needsReview,
                   retained.purchase.package == purchase.package, retained.purchase.sessions == 1,
                   chain.scope.matches(selection), mixedVisits(chain.scope, requireActive: false) != nil {
                    excluded.insert(setAside)
                    released.insert(setAside)
                    partialTransferFunding[selection.transferID] = selection.retainedFundingID
                    reuseRequiresClear.insert(selection.transferID)
                    if let head = chain.head { reuseHeads[selection.transferID, default: []].append(head) }
                    paymentDueOutcomes.insert(selection.releasedPaymentID)
                    releasedPayments[selection.releasedPaymentID, default: []].insert(selection.transferID)
                    decisionHeads[purchaseID] = Set(heads.map(\.id))
                    continue
                }
            }

            if protected.isEmpty {
                excluded.formUnion(assignmentIDs)
                heldFunding[purchaseID] = availableForChoice
            } else if protected.count == 1 {
                excluded.formUnion(assignmentIDs.subtracting(protected))
            }
            for choice in heads {
                if let selection = choice.choice.mixedPayment {
                    heldSoloPayments.formUnion(uses[selection.transferID, default: []]
                        .subtracting([selection.keptPaymentID, selection.releasedPaymentID])
                        .filter { !isClearedReuse($0, funding: selection.transferID) })
                }
            }
            let choiceIDs = Set(choices.map(\.id))
            let formerReuseSources = Set(choices.compactMap(\.choice.mixedPaymentAllocation).flatMap { $0.reuseRoots.keys })
            for funding in formerReuseSources {
                // A reuse also needs its original allocation to be in force.
                heldSoloPayments.formUnion(uses[funding, default: []].filter { id in
                    guard case .outcome(let operation)? = byID[id]?.fact, let proof = operation.groupAssignmentReuse,
                          choiceIDs.contains(proof.choiceID) else { return false }
                    return !isClearedReuse(id, funding: funding)
                })
            }
            for branch in branches.values where releaseDetails(branch) != nil {
                for (id, funding) in branch.sharedAttendance { pendingSharedPayments[id, default: []].formUnion(funding) }
            }
            let options = candidates.map { id, move in
                let other = candidates[0].0 == id ? candidates[1].0 : candidates[0].0
                let losing = branches[other, default: .init()]
                let canKeep = branchIDs(id).isDisjoint(with: branchIDs(other)) && move.sessions <= availableForChoice
                if let lateMixed {
                    guard canKeep, let visits = contestedVisits(lateMixed, requireActive: true) else {
                        return GroupCreditAssignmentConflict.Option(id: id, move: move, canKeep: false,
                            visitsNeedingPayment: [], releasedTransferCount: 0, releasedUses: [])
                    }
                    let keepingTransferAssignment = id == lateMixed.transfer.releasedFundingID
                    return GroupCreditAssignmentConflict.Option(id: id, move: move, canKeep: true,
                        visitsNeedingPayment: [], releasedTransferCount: 0, releasedUses: [],
                        mixedPaymentVisits: visits.transfer + [visits.direct], contestedMixedScope: lateMixed,
                        assignmentPaymentVisits: keepingTransferAssignment ? visits.transfer : [])
                }
                let details = canKeep ? releaseDetails(losing) : nil
                let scope = canKeep ? mixed[other] : nil
                let mixedOptions = scope.flatMap { mixedVisits($0, requireActive: true) } ?? []
                return GroupCreditAssignmentConflict.Option(id: id, move: move, canKeep: details != nil || !mixedOptions.isEmpty,
                    visitsNeedingPayment: details ?? [], releasedTransferCount: details == nil ? 0 : losing.transfers.count,
                    releasedUses: details == nil ? [] : losing.ids, mixedPaymentVisits: mixedOptions,
                    mixedScope: mixedOptions.isEmpty ? nil : scope)
            }
            let observedUses = Set(assignmentIDs.flatMap(branchIDs)).union(ordinaryRemainders.keys)
                .union(lateMixed?.operationIDs ?? [])
            conflicts.append(.init(purchaseID: purchaseID, purchase: purchase, groupName: groupName, options: options,
                decisionIDs: Set(heads.map(\.id)), useIDs: observedUses, availableSessions: availableForChoice))
        }
        conflicts.sort { $0.purchaseID.uuidString < $1.purchaseID.uuidString }
    }

    private mutating func projectMultiple(purchaseID: UUID, purchase: GroupPackagePurchase, original: GroupPackagePurchase,
                                          candidates: [(UUID, PackageCreditMove)], uses: [UUID: Set<UUID>],
                                          byID: [UUID: LedgerEntry],
                                          choices: [(id: UUID, choice: GroupCreditAssignmentDecision)], remainder: [UUID: Int],
                                          releaseDetails: (GroupCreditAssignmentDecision.DownstreamUses) ->
                                            [GroupCreditAssignmentConflict.AffectedVisit]?) {
        guard let groupName = candidates.first?.1.sourceName else { return }
        let ids = Set(candidates.map(\.0))
        let available = remainder.values.reduce(purchase.sessions) { max(0, $0 - $1) }
        let related = choices.filter { $0.choice.assignmentIDs.isSubset(of: ids) }
        let superseded = Set(related.flatMap(\.choice.predecessors))
        let heads = related.filter { !superseded.contains($0.id) }
        let exact = heads.filter { $0.choice.assignmentIDs == ids }
        let selected = Set(exact.map(\.choice.keptAssignmentIDs))
        let used = ids.filter { !uses[$0, default: []].isEmpty }

        if selected.count == 1, let kept = selected.first, used.isSubset(of: kept) {
            let keptSessions = candidates.filter { kept.contains($0.0) }.reduce(0) { $0 + $1.1.sessions }
            let parents = Set(exact.map(\.id))
            if keptSessions == original.sessions - 1, exact.allSatisfy({ $0.choice.observedUses.isEmpty }),
               projectContestedRemainder(purchaseID: purchaseID, purchase: purchase, original: original,
                   base: parents, choices: choices, remainder: remainder, uses: uses, byID: byID) {
                excluded.formUnion(ids.subtracting(kept))
                return
            }
            if keptSessions <= available {
                excluded.formUnion(ids.subtracting(kept))
                decisionHeads[purchaseID] = parents
                return
            }
        }
        if !used.isEmpty, candidates.allSatisfy({ $0.1.sessions == 1 }),
           Set(candidates.map { $0.1.recipientID }).count == candidates.count,
           let branches = GroupCreditAssignmentDecision.aggregateAssignmentBranches(ids, using: uses, entries: byID),
           projectPaidAssignments(purchaseID: purchaseID, purchase: purchase, canOpenReview: purchase.sessions == original.sessions,
                                  candidates: candidates, branches: branches, byID: byID, heads: heads,
                                  available: available, remainderIDs: Set(remainder.keys), groupName: groupName,
                                  releaseDetails: releaseDetails) {
            return
        }

        // An existing choice also governs added capacity and later uses of the
        // retained assignments. A new review needs untouched funding and the
        // receipt capacity the original requests and decision can prove.
        guard used.isEmpty, purchase.sessions == original.sessions,
              candidates.reduce(0, { $0 + $1.1.sessions }) > purchase.sessions else { return }
        excluded.formUnion(ids)
        heldFunding[purchaseID] = available
        let options = candidates.map { id, move in
            GroupCreditAssignmentConflict.Option(id: id, move: move, canKeep: move.sessions <= available,
                visitsNeedingPayment: [], releasedTransferCount: 0, releasedUses: [])
        }
        conflicts.append(.init(purchaseID: purchaseID, purchase: purchase, groupName: groupName, options: options,
            decisionIDs: Set(heads.map(\.id)), useIDs: Set(remainder.keys), availableSessions: available))
    }

    private mutating func projectContestedRemainder(
        purchaseID: UUID, purchase: GroupPackagePurchase, original: GroupPackagePurchase, base: Set<UUID>,
        choices: [(id: UUID, choice: GroupCreditAssignmentDecision)], remainder: [UUID: Int],
        uses: [UUID: Set<UUID>], byID: [UUID: LedgerEntry]
    ) -> Bool {
        let requests = remainder.keys.sorted { $0.uuidString < $1.uuidString }.compactMap { id
            -> (id: UUID, move: PackageCreditMove, witness: Set<UUID>)? in
            guard let entry = byID[id], case .packageCreditMove(let move) = entry.fact,
                  let witness = move.assignmentDecisions[purchaseID], witness.isSubset(of: base),
                  let assignment = GroupCreditAssignmentDecision.assignment(entry, fundedBy: purchaseID, purchase: original,
                                                                             in: byID, after: witness),
                  assignment.sessions == 1 else { return nil }
            return (id, assignment, witness)
        }
        guard requests.count == 2, requests[0].witness == requests[1].witness,
              requests[0].move.recipientID != requests[1].move.recipientID else { return false }
        let ids = Set(requests.map(\.id))
        let witness = requests[0].witness
        let decisions = choices.filter { $0.choice.assignmentIDs == ids && $0.choice.remainderBaseIDs == witness }
        let otherSessions = remainder.filter { !ids.contains($0.key) }.values.reduce(0, +)
        guard otherSessions <= purchase.sessions - original.sessions,
              !decisions.isEmpty || otherSessions == purchase.sessions - original.sessions else { return false }
        let superseded = Set(decisions.flatMap(\.choice.predecessors))
        let heads = decisions.filter { !superseded.contains($0.id) }
        let selected = Set(heads.map(\.choice.keptAssignmentID))
        let used = ids.filter { !uses[$0, default: []].isEmpty }
        if selected.count == 1, let kept = selected.first, used.isSubset(of: [kept]) {
            excluded.formUnion(ids.subtracting([kept]))
            decisionHeads[purchaseID] = Set(heads.map(\.id))
            return true
        }
        if used.count == 1 {
            excluded.formUnion(ids.subtracting(used))
        } else {
            excluded.formUnion(ids)
            heldFunding[purchaseID] = 1
        }
        let options = requests.map { request in
            GroupCreditAssignmentConflict.Option(id: request.id, move: request.move, canKeep: used.isSubset(of: [request.id]),
                visitsNeedingPayment: [], releasedTransferCount: 0, releasedUses: [])
        }
        conflicts.append(.init(purchaseID: purchaseID, purchase: purchase, groupName: requests[0].move.sourceName,
            options: options, decisionIDs: Set(heads.map(\.id)), useIDs: [], availableSessions: 1, remainderBaseIDs: witness))
        return true
    }

    private mutating func projectPaidAssignments(purchaseID: UUID, purchase: GroupPackagePurchase, canOpenReview: Bool,
        candidates: [(UUID, PackageCreditMove)], branches: [UUID: GroupCreditAssignmentDecision.DownstreamUses],
        byID: [UUID: LedgerEntry], heads: [(id: UUID, choice: GroupCreditAssignmentDecision)], available: Int, remainderIDs: Set<UUID>,
        groupName: String, releaseDetails: (GroupCreditAssignmentDecision.DownstreamUses) -> [GroupCreditAssignmentConflict.AffectedVisit]?
    ) -> Bool {
        let ids = Set(candidates.map(\.0))
        let exact = heads.filter { $0.choice.assignmentIDs == ids }
        let selected = Set(exact.map(\.choice.keptAssignmentIDs))
        if selected.count == 1, let kept = selected.first, kept.count <= available {
            let losing = ids.subtracting(kept)
            let rejected = losing.compactMap { branches[$0] }
            let releasedUses = Set(rejected.flatMap(\.ids))
            if exact.contains(where: { ($0.choice.releasedUses ?? []) == releasedUses }) {
                excluded.formUnion(losing)
                released.formUnion(losing)
                for branch in rejected {
                    released.formUnion(branch.transfers)
                    paymentDueOutcomes.formUnion(branch.attendance)
                    let funding = losing.union(branch.transfers)
                    for id in branch.attendance {
                        if let entry = byID[id] {
                            releasedPayments[id, default: []].formUnion(GroupCreditAssignmentDecision.fundingUsed(by: entry).intersection(funding))
                        }
                    }
                    for (id, funding) in branch.sharedAttendance { releasedPayments[id, default: []].formUnion(funding) }
                }
                decisionHeads[purchaseID] = Set(exact.map(\.id))
                return true
            }
        }
        guard canOpenReview, candidates.count > purchase.sessions else { return false }

        var consequences: [UUID: [GroupCreditAssignmentConflict.AffectedVisit]] = [:]
        for (assignment, branch) in branches { consequences[assignment] = releaseDetails(branch) }
        let canChoose = consequences.count == candidates.count
        excluded.formUnion(ids)
        heldFunding[purchaseID] = available
        for branch in branches.values {
            heldSoloPayments.formUnion(branch.attendance)
            for (id, funding) in branch.sharedAttendance { pendingSharedPayments[id, default: []].formUnion(funding) }
        }
        let options = candidates.map { id, move in
            let effects = branches[id, default: .init()]
            return GroupCreditAssignmentConflict.Option(id: id, move: move, canKeep: canChoose && move.sessions <= available,
                visitsNeedingPayment: consequences[id, default: []], releasedTransferCount: effects.transfers.count, releasedUses: effects.ids)
        }
        let observed = Set(branches.values.flatMap(\.ids)).union(remainderIDs)
        conflicts.append(.init(purchaseID: purchaseID, purchase: purchase, groupName: groupName, options: options,
            decisionIDs: Set(heads.map(\.id)), useIDs: observed, availableSessions: available))
        return true
    }

}
