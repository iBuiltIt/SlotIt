import Foundation

package enum AttendanceMoveCausality {
    package static func competingMoves(in booking: BookingState, history: [BookingOperation],
                                       outcomes: [UUID: OutcomeOperation], outcomeHeads: Set<UUID>,
                                       decision: AttendanceDecision) -> Set<UUID> {
        guard !decision.kind.isCancellation, let scheduled = booking.time, scheduled != decision.scheduled else { return [] }
        let bookings = Dictionary(uniqueKeysWithValues: history.map { ($0.id, $0) })
        let bookingParents = bookings.mapValues(\.predecessors)
        let outcomeParents = outcomes.mapValues(\.predecessors)

        let moves = activeMoves(from: booking.headIDs, in: bookings).filter { $0.time != decision.scheduled }

        let observedBookings = outcomeHeads.compactMap { id -> (UUID, Set<UUID>)? in
            guard let outcome = outcomes[id], outcome.decision?.kind.isCancellation == false,
                  let observed = outcome.observedBookingHeads, !observed.isEmpty,
                  let ancestors = ancestry(of: observed, in: bookingParents) else { return nil }
            return (id, ancestors)
        }
        return Set(moves.compactMap { move in
            guard let observed = move.observedOutcomeHeads,
                  let ancestors = ancestry(of: observed, in: outcomeParents),
                  observedBookings.contains(where: { id, bookings in !ancestors.contains(id) && !bookings.contains(move.id) })
            else { return nil }
            return move.id
        })
    }

    package static func unreviewedMovesForClear(in booking: BookingState, history: [BookingOperation],
                                                outcomes: [UUID: OutcomeOperation], clearID: UUID,
                                                reviewedBookingHeads: Set<UUID>, alsoObservedClearIDs: Set<UUID> = []) -> Set<UUID> {
        let bookings = Dictionary(uniqueKeysWithValues: history.map { ($0.id, $0) })
        guard let reviewedAncestry = ancestry(of: reviewedBookingHeads, in: bookings.mapValues(\.predecessors)) else {
            return []
        }
        let outcomeParents = outcomes.mapValues(\.predecessors)
        let clears = alsoObservedClearIDs.union([clearID])
        return Set(activeMoves(from: booking.headIDs, in: bookings).filter { move in
            guard !reviewedAncestry.contains(move.id) else { return false }
            // A move that proves it observed this Clear is sequential. A
            // newly relevant move without that evidence requires review.
            return move.observedOutcomeHeads.flatMap { ancestry(of: $0, in: outcomeParents)?.isDisjoint(with: clears) } != false
        }.map(\.id))
    }

    package static func activeMoves(from heads: Set<UUID>, in bookings: [UUID: BookingOperation]) -> [BookingOperation] {
        // Follow the chosen branch of a booking resolution. Discarded move
        // branches do not explain the active schedule.
        var active = Array(heads)
        var visited: Set<UUID> = []
        var moves: [BookingOperation] = []
        while let id = active.popLast() {
            guard visited.insert(id).inserted, let change = bookings[id] else { continue }
            if change.kind == .move { moves.append(change) }
            if change.kind == .resolve, let chosen = change.chosenOperationID {
                active.append(chosen)
            } else {
                active.append(contentsOf: change.predecessors)
            }
        }

        return moves
    }

    package static func ancestry(of heads: Set<UUID>, in parents: [UUID: Set<UUID>]) -> Set<UUID>? {
        var remaining = Array(heads)
        var ancestors: Set<UUID> = []
        while let id = remaining.popLast() {
            guard ancestors.insert(id).inserted else { continue }
            guard let predecessors = parents[id] else { return nil }
            remaining.append(contentsOf: predecessors)
        }
        return ancestors
    }
}
