import Foundation
import SlotItDomain

struct GroupCreditAssignmentProjection {
    var conflicts: [GroupCreditAssignmentConflict] = []
    var heldFunding: [UUID: Int] = [:]
    var excluded: Set<UUID> = []
    var released: Set<UUID> = []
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
        guard moves.values.contains(where: { $0.count == 2 }) else { return }

        let byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        var uses: [UUID: Set<UUID>] = [:]
        var decisions: [UUID: [(id: UUID, choice: GroupCreditAssignmentDecision)]] = [:]
        for entry in entries {
            for funding in GroupCreditAssignmentDecision.fundingUsed(by: entry) { uses[funding, default: []].insert(entry.id) }
            if case .resolveGroupCreditAssignment(let choice) = entry.fact, entry.clientID == nil,
               choice.matches(id: entry.id, in: byID) {
                decisions[choice.purchaseID, default: []].append((entry.id, choice))
            }
        }
        for (purchaseID, entries) in moves where entries.count == 2 {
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
            guard candidates.count == 2, Set(candidates.map { $0.1.recipientID }).count == 2,
                  candidates.reduce(0, { $0 + $1.1.sessions }) > original.sessions,
                  let groupName = candidates.first?.1.sourceName else { continue }

            let assignmentIDs = Set(candidates.map(\.0))
            let protected = assignmentIDs.filter { !uses[$0, default: []].isEmpty }
            let choices = decisions[purchaseID, default: []].filter { $0.choice.assignmentIDs == assignmentIDs }
            guard !choices.isEmpty || candidates.reduce(0, { $0 + $1.1.sessions }) > purchase.sessions else { continue }
            let ordinaryRemainders = remainderMoves[purchaseID, default: [:]]
            let availableForChoice = ordinaryRemainders.values.reduce(purchase.sessions) { max(0, $0 - $1) }
            let superseded = Set(choices.flatMap(\.choice.predecessors))
            let heads = choices.filter { !superseded.contains($0.id) }
            let selected = Set(heads.map(\.choice.keptAssignmentID))
            if selected.count == 1, let kept = selected.first, protected.isSubset(of: [kept]),
               candidates.contains(where: { $0.0 == kept && $0.1.sessions <= availableForChoice }) {
                let setAside = assignmentIDs.subtracting([kept])
                excluded.formUnion(setAside)
                released.formUnion(setAside)
                decisionHeads[purchaseID] = Set(heads.map(\.id))
                continue
            }

            if protected.isEmpty {
                excluded.formUnion(assignmentIDs)
                heldFunding[purchaseID] = availableForChoice
            } else if protected.count == 1 {
                excluded.formUnion(assignmentIDs.subtracting(protected))
            }
            let options = candidates.map { id, move in
                GroupCreditAssignmentConflict.Option(id: id, move: move,
                    canKeep: protected.isSubset(of: [id]) && move.sessions <= availableForChoice)
            }
            let observedUses = Set(protected.flatMap { uses[$0, default: []] }).union(ordinaryRemainders.keys)
            conflicts.append(.init(purchaseID: purchaseID, purchase: purchase, groupName: groupName, options: options,
                decisionIDs: Set(heads.map(\.id)), useIDs: observedUses))
        }
        conflicts.sort { $0.purchaseID.uuidString < $1.purchaseID.uuidString }
    }
}
