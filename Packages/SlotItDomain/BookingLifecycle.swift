import Foundation

public enum BookingError: Error, Equatable {
    case selectionExceedsSevenDays
    case appointmentChanged
    case unresolvedConflict
    case invalidOperation
    case sameDayVisitNeedsReview
    case cancellationReasonRequired
}

public struct BookingOperation: Identifiable, Equatable, Sendable {
    public enum Kind: String, Sendable {
        case create, move, confirm, cancel, reinstate, resolve, resolveCancellation
    }

    public let id: UUID
    public let appointmentID: UUID
    public let clientID: UUID
    public let kind: Kind
    public let time: AppointmentTime
    public let predecessors: Set<UUID>
    public let standingSlotID: UUID?
    public let occurrenceDate: String?
    public let reason: String?
    public let chosenOperationID: UUID?
    public let recordedAt: Date

    public init(id: UUID = UUID(), appointmentID: UUID, clientID: UUID, kind: Kind, time: AppointmentTime,
                predecessors: Set<UUID> = [], standingSlotID: UUID? = nil, occurrenceDate: String? = nil,
                reason: String? = nil, chosenOperationID: UUID? = nil, recordedAt: Date) {
        self.id = id
        self.appointmentID = appointmentID
        self.clientID = clientID
        self.kind = kind
        self.time = time
        self.predecessors = predecessors
        self.standingSlotID = standingSlotID
        self.occurrenceDate = occurrenceDate
        self.reason = reason
        self.chosenOperationID = chosenOperationID
        self.recordedAt = recordedAt
    }

    public var isCancelled: Bool { kind == .cancel || kind == .resolveCancellation }
}

public struct BookingState: Identifiable, Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case scheduled, confirmed, cancelled, conflict
    }

    public let id: UUID
    public let clientID: UUID
    public let phase: Phase
    public let time: AppointmentTime?
    public let heads: [BookingOperation]
    public let heldTimes: [AppointmentTime]
    public let overlappingBookingIDs: Set<UUID>

    public var headIDs: Set<UUID> { Set(heads.map(\.id)) }
    public var occupiedTimes: [AppointmentTime] {
        time.map { [$0] } ?? heldTimes
    }

    public var canEdit: Bool {
        phase == .scheduled || phase == .confirmed
    }
}

public enum BookingSchedule {
    public static func project(_ operations: [BookingOperation]) -> [BookingState] {
        let groups = Dictionary(grouping: operations, by: \.appointmentID)
        let bookings = groups.values.compactMap(projectBooking)
        let intervals = bookings.flatMap { booking in
            booking.occupiedTimes.map { (id: booking.id, start: $0.start, end: $0.end) }
        }.sorted { $0.start < $1.start }
        var active: [(id: UUID, end: Date)] = []
        var overlaps: [UUID: Set<UUID>] = [:]
        for interval in intervals {
            active.removeAll { $0.end <= interval.start }
            for other in active where other.id != interval.id {
                overlaps[interval.id, default: []].insert(other.id)
                overlaps[other.id, default: []].insert(interval.id)
            }
            active.append((interval.id, interval.end))
        }
        return bookings.map { booking in
            BookingState(id: booking.id, clientID: booking.clientID, phase: booking.phase,
                         time: booking.time, heads: booking.heads, heldTimes: booking.heldTimes,
                         overlappingBookingIDs: overlaps[booking.id, default: []])
        }.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    private static func projectBooking(_ operations: [BookingOperation]) -> BookingState? {
        // A child delivered before its ancestors stays in history until its causal chain arrives.
        var available: Set<UUID> = []
        var pending = operations.sorted { $0.id.uuidString < $1.id.uuidString }
        var applied: [BookingOperation] = []
        while !pending.isEmpty {
            let ready = pending.filter { $0.predecessors.isSubset(of: available) }
            guard !ready.isEmpty else { break }
            let readyIDs = Set(ready.map(\.id))
            applied.append(contentsOf: ready)
            available.formUnion(readyIDs)
            pending.removeAll { readyIDs.contains($0.id) }
        }

        let changes = applied.filter { $0.kind != .confirm }
        let superseded = Set(changes.flatMap(\.predecessors))
        let heads = changes.filter { !superseded.contains($0.id) }.sorted { $0.id.uuidString < $1.id.uuidString }
        guard let first = heads.first else { return nil }

        let phase: BookingState.Phase
        let time: AppointmentTime?
        var holds: [AppointmentTime] = []
        if heads.allSatisfy(\.isCancelled) {
            phase = .cancelled
            time = nil
        } else if heads.allSatisfy({ !$0.isCancelled && $0.time == first.time }) {
            let byID = Dictionary(uniqueKeysWithValues: changes.map { ($0.id, $0) })
            var confirmationTargets = Set(heads.map(\.id))
            var choices = heads.compactMap(\.chosenOperationID)
            while let chosen = choices.popLast() {
                if confirmationTargets.insert(chosen).inserted, let previous = byID[chosen]?.chosenOperationID {
                    choices.append(previous)
                }
            }
            let confirmed = applied.contains { $0.kind == .confirm && $0.time == first.time &&
                !$0.predecessors.isDisjoint(with: confirmationTargets) }
            phase = confirmed ? .confirmed : .scheduled
            time = first.time
        } else {
            phase = .conflict
            time = nil
            for head in heads where !holds.contains(head.time) { holds.append(head.time) }
        }
        return BookingState(id: first.appointmentID, clientID: first.clientID, phase: phase, time: time,
                            heads: heads, heldTimes: holds, overlappingBookingIDs: [])
    }
}
