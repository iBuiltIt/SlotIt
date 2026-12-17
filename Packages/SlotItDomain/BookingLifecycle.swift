import Foundation

public enum BookingError: Error, Equatable {
    case selectionExceedsSevenDays
    case appointmentChanged
    case unresolvedConflict
    case invalidOperation
    case sameDayVisitNeedsReview
    case standingRevisionDate
    case standingRevisionUnchanged
    case standingRevisionMissingDate
    case cancellationReasonRequired
    case confirmedVisitLocked
    case visitHasRecordedOutcome
    case repeatConversionAlreadyStarted
}

public struct BookingOperation: Identifiable, Equatable, Sendable {
    public enum Kind: String, Sendable {
        case create, move, confirm, unconfirm, cancel, skipProposal, skipMissingTime, restoreProposal, withdraw, reinstate, resolve, resolveCancellation

        public var isConfirmationChange: Bool { self == .confirm || self == .unconfirm }

        package func supportsAttendanceWitness(sharedClear: Bool) -> Bool {
            self == .move || (self == .cancel && sharedClear)
        }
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
    public let group: GroupRoster?
    public let observedOutcomeHeads: Set<UUID>?
    public let observesSharedAttendanceClear: Bool

    public init(id: UUID = UUID(), appointmentID: UUID, clientID: UUID, kind: Kind, time: AppointmentTime,
                predecessors: Set<UUID> = [], standingSlotID: UUID? = nil, occurrenceDate: String? = nil,
                reason: String? = nil, chosenOperationID: UUID? = nil, recordedAt: Date, group: GroupRoster? = nil,
                observedOutcomeHeads: Set<UUID>? = nil, observesSharedAttendanceClear: Bool = false) {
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
        self.group = group
        self.observedOutcomeHeads = observedOutcomeHeads
        self.observesSharedAttendanceClear = observesSharedAttendanceClear
    }

    public var isCancelled: Bool { kind == .cancel || kind == .skipProposal || kind == .skipMissingTime || kind == .resolveCancellation }

    public var isStandingSkip: Bool {
        kind == .skipMissingTime || kind == .skipProposal || (kind == .cancel && standingSlotID != nil && predecessors.isEmpty)
    }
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
    public let confirmationIDs: Set<UUID>
    public let heldTimes: [AppointmentTime]
    public let overlappingBookingIDs: Set<UUID>
    public let canRestoreStandingProposal: Bool
    public let skippedMissingTime: Bool

    public var group: GroupRoster? { heads.first?.group }

    public var participantIDs: [UUID] { group?.members.map(\.id) ?? [clientID] }

    public var headIDs: Set<UUID> { Set(heads.map(\.id)) }
    public var occupiedTimes: [AppointmentTime] {
        time.map { [$0] } ?? heldTimes
    }

    public var canEdit: Bool {
        phase == .scheduled || phase == .confirmed
    }
}

public enum BookingSchedule {
    public static func displacedBookings(by selected: Appointment, among bookings: [BookingState]) throws
        -> [(state: BookingState, target: AppointmentTime)] {
        let occupied = bookings.filter { $0.id != selected.id }.flatMap { booking in
            booking.occupiedTimes.map { (booking, $0) }
        }.sorted {
            if $0.1.start != $1.1.start { return $0.1.start < $1.1.start }
            return $0.0.id.uuidString < $1.0.id.uuidString
        }
        let requested = selected.time
        var end = requested.end
        var result: [(BookingState, AppointmentTime)] = []
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = requested.zone
        for (booking, current) in occupied {
            if current.end <= requested.start { continue }
            if current.start >= end { break }
            if booking.phase == .confirmed { throw BookingError.confirmedVisitLocked }
            guard booking.phase == .scheduled, booking.overlappingBookingIDs.isEmpty else {
                throw BookingError.unresolvedConflict
            }
            let clock = calendar.dateComponents([.hour, .minute], from: end)
            let minute = (clock.hour ?? 0) * 60 + (clock.minute ?? 0)
            let target = try AppointmentTime(civilDate: requested.civilDate, minuteOfDay: minute,
                                             zone: requested.zone, duration: current.duration)
            guard current.civilDate == requested.civilDate, target.start == end,
                  let day = calendar.dateInterval(of: .day, for: requested.start), target.end <= day.end
            else { throw ScheduleError.invalidTime }
            result.append((booking, target))
            end = target.end
        }
        return result
    }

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
                         time: booking.time, heads: booking.heads, confirmationIDs: booking.confirmationIDs,
                         heldTimes: booking.heldTimes, overlappingBookingIDs: overlaps[booking.id, default: []],
                         canRestoreStandingProposal: booking.canRestoreStandingProposal, skippedMissingTime: booking.skippedMissingTime)
        }.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    private static func appliedOperations(_ operations: [BookingOperation]) -> [BookingOperation] {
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

        return applied
    }

    package static func withdrawalHeads(in history: [BookingOperation]) -> Set<UUID> {
        let changes = appliedOperations(history).filter { !$0.kind.isConfirmationChange }
        let superseded = Set(changes.flatMap(\.predecessors))
        return Set(changes.filter { $0.kind == .withdraw && !superseded.contains($0.id) }.map(\.id))
    }

    package static func selectedCancellation(_ head: BookingOperation, in history: [UUID: BookingOperation]) -> BookingOperation? {
        guard head.isCancelled else { return nil }
        var operation = head
        var visited: Set<UUID> = []
        while operation.kind == .resolveCancellation {
            guard visited.insert(operation.id).inserted, let chosen = operation.chosenOperationID,
                  operation.predecessors.contains(chosen), let prior = history[chosen],
                  prior.appointmentID == head.appointmentID, prior.isCancelled else { return nil }
            operation = prior
        }
        return operation
    }

    private static func projectBooking(_ operations: [BookingOperation]) -> BookingState? {
        let applied = appliedOperations(operations)
        let changes = applied.filter { !$0.kind.isConfirmationChange }
        let superseded = Set(changes.flatMap(\.predecessors))
        // A restored proposal or withdrawn booking suppresses its predecessor without occupying time.
        let latest = changes.filter { $0.kind != .restoreProposal && !superseded.contains($0.id) }
        guard latest.contains(where: { $0.kind != .withdraw }) else { return nil }
        // Withdrawing a booking can conflict with a concurrent move or a cancellation that suppresses its proposal.
        let heads = latest.sorted { $0.id.uuidString < $1.id.uuidString }
        guard let first = heads.first else { return nil }

        let phase: BookingState.Phase
        let time: AppointmentTime?
        let canRestoreStandingProposal: Bool
        var skippedMissingTime = false
        var holds: [AppointmentTime] = []
        var confirmationIDs: Set<UUID> = []
        if heads.allSatisfy(\.isCancelled) {
            phase = .cancelled
            time = nil
            let byID = Dictionary(uniqueKeysWithValues: changes.map { ($0.id, $0) })
            skippedMissingTime = selectedCancellation(first, in: byID)?.kind == .skipMissingTime
            canRestoreStandingProposal = heads.allSatisfy { selectedCancellation($0, in: byID)?.isStandingSkip == true }
        } else if heads.allSatisfy({ !$0.isCancelled && $0.kind != .withdraw && $0.time == first.time && $0.group == first.group }) {
            let byID = Dictionary(uniqueKeysWithValues: changes.map { ($0.id, $0) })
            var confirmationTargets = Set(heads.map(\.id))
            var choices = heads.compactMap(\.chosenOperationID)
            while let chosen = choices.popLast() {
                if confirmationTargets.insert(chosen).inserted, let previous = byID[chosen]?.chosenOperationID {
                    choices.append(previous)
                }
            }
            let withdrawn = Set(applied.filter { $0.kind == .unconfirm }.flatMap(\.predecessors))
            confirmationIDs = Set(applied.filter {
                $0.kind == .confirm && $0.time == first.time && !withdrawn.contains($0.id) &&
                    !$0.predecessors.isDisjoint(with: confirmationTargets)
            }.map(\.id))
            phase = confirmationIDs.isEmpty ? .scheduled : .confirmed
            time = first.time
            canRestoreStandingProposal = false
        } else {
            phase = .conflict
            time = nil
            canRestoreStandingProposal = false
            let byID = Dictionary(uniqueKeysWithValues: changes.map { ($0.id, $0) })
            for head in heads where !holds.contains(head.time) {
                // A skipped gap has a civil date but no interval to hold.
                if selectedCancellation(head, in: byID)?.kind != .skipMissingTime { holds.append(head.time) }
            }
        }
        return BookingState(id: first.appointmentID, clientID: first.clientID, phase: phase, time: time,
                            heads: heads, confirmationIDs: confirmationIDs, heldTimes: holds,
                            overlappingBookingIDs: [], canRestoreStandingProposal: canRestoreStandingProposal,
                            skippedMissingTime: skippedMissingTime)
    }
}
