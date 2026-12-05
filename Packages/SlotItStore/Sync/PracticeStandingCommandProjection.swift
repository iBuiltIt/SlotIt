import Foundation
import GRDB
import SlotItDomain

public struct StandingSeriesSyncConflict: Equatable, Identifiable, Sendable {
    public struct Option: Equatable, Identifiable, Sendable {
        public struct DatedChange: Equatable, Sendable {
            public let appointmentID: UUID
            public let kind: BookingOperation.Kind
            public let time: AppointmentTime
        }

        public enum Intent: Equatable, Sendable {
            case ends([String])
            case revises(firstDate: String, startMinute: Int, duration: Int, StandingRecurrence)
            case deletes(String)
            case toggles(enabled: Bool)
        }

        public let id: UUID
        public let intent: Intent
        public let datedChanges: [DatedChange]
    }

    public let id: UUID
    public let options: [Option]
    public let firstHeldDate: String
    public var candidateRevisionIDs: Set<UUID> { Set(options.map(\.id)) }
}

struct PracticeStandingCommandProjection {
    let heads: [UUID: Set<UUID>]
    let conflicts: [StandingSeriesSyncConflict]
    let suppressedEffects: Set<UUID>
    let suppressedBookingIDs: Set<UUID>
    let heldBookings: [BookingOperation]
    let mergedClockMinutes: [UUID: Int]
    let mergedEndDates: [UUID: String]
    let slotAliases: [UUID: UUID]

    var suppressedJSON: String {
        get throws {
            let ids = suppressedEffects.map { $0.uuidString.lowercased().replacingOccurrences(of: "-", with: "") }
            return String(decoding: try JSONEncoder().encode(ids), as: UTF8.self)
        }
    }

    var aliasesJSON: String {
        get throws {
            let mapped = Dictionary(uniqueKeysWithValues: slotAliases.map {
                (Self.normalizedUUID($0.key), Self.normalizedUUID($0.value))
            })
            return String(decoding: try JSONEncoder().encode(mapped), as: UTF8.self)
        }
    }

    private static func normalizedUUID(_ id: UUID) -> String {
        id.uuidString.lowercased().replacingOccurrences(of: "-", with: "")
    }

    /// Current and migrated rows can store UUIDs as either SQLite blobs or text.
    static func normalizedID(_ column: String) -> String {
        "lower(CASE typeof(\(column)) WHEN 'blob' THEN hex(\(column)) ELSE replace(\(column), '-', '') END)"
    }

    init(zone: TimeZone, in db: Database) throws {
        let rows = try Row.fetchAll(db, sql: "SELECT id, series_id, payload FROM \(PracticeStandingCommandSync.table)")
        let commands: [(UUID, PracticeStandingCommandWire)] = try rows.map { row in
            let id: UUID = try row.decode(forColumn: "id")
            let series: UUID = try row.decode(forColumn: "series_id")
            let wire = try PracticeStandingCommandWire.decode(row["payload"], id: id, zone: zone)
            guard wire.seriesID == series else { throw PracticeSyncImportError.unsupportedPayload }
            return (id, wire)
        }
        let grouped = Dictionary(grouping: commands, by: { $0.1.seriesID })
        var frontiers: [UUID: Set<UUID>] = [:]
        var reviews: [StandingSeriesSyncConflict] = []
        var suppressed: Set<UUID> = []
        var suppressedBookings: Set<UUID> = []
        var held: [BookingOperation] = []
        var slotAliases: [UUID: UUID] = [:]
        var mergedClockMinutes: [UUID: Int] = [:]
        var mergedEndDates: [UUID: String] = [:]
        let groups = try GroupDisbandProjection(in: db)

        for (series, branch) in grouped {
            let graph = Dictionary(uniqueKeysWithValues: branch)
            try Self.validateAcyclic(graph)
            let leaves = Set(graph.keys).subtracting(branch.flatMap { $0.1.parents })
            frontiers[series] = leaves

            let orderedHeads = leaves.sorted { $0.uuidString < $1.uuidString }
            var histories = orderedHeads.map { Self.applicableHistory(rootedAt: $0, in: graph) }
            let merge = try Self.compatibleReplacement(of: series, in: graph, zone: zone, db: db)
            var hasUnprovedDisband = false
            if let merge, merge.splitDate != nil, let groupID = merge.groupID,
               try GroupRecords.isDisbanded(groupID, in: db) {
                let segments: Set<UUID> = [series, merge.canonical, merge.alternate]
                let disbands = try Self.savedGroupDisbands(groupID, in: db)
                let cutoff = Self.approvedGroupSplitCutoff(disbands, segments: segments,
                    before: merge.clockFirstDate, suppressing: groups.suppressedEnds, zone: zone)
                hasUnprovedDisband = cutoff == nil
                if let cutoff {
                    for id in segments { mergedEndDates[id] = cutoff }
                } else if orderedHeads.count == 1, let head = orderedHeads.first, let choice = graph[head],
                          Set(choice.parents) == merge.commands, let selected = choice.keeping,
                          graph[selected]?.replacement?.id == merge.alternate,
                          Self.clockShiftCrossesDisband(merge, series: series, disbands: disbands,
                              suppressing: groups.suppressedEnds, zone: zone) {
                    mergedEndDates[merge.alternate] = merge.clockFirstDate
                }
            }
            let canMerge = !hasUnprovedDisband && (merge.map { Self.canProject($0, in: histories, graph: graph) } ?? false)
            if let merge, canMerge {
                histories = histories.map { history in
                    history.isDisjoint(with: merge.commands) ? history : history.union(merge.commands)
                }
                if let splitDate = merge.splitDate {
                    mergedEndDates[merge.alternate] = min(mergedEndDates[merge.alternate] ?? splitDate, splitDate)
                } else {
                    slotAliases[merge.alternate] = merge.canonical
                }
                mergedClockMinutes[merge.canonical] = merge.clockMinute
            }
            guard let first = histories.first else { throw PracticeSyncImportError.unsupportedPayload }
            let live = histories.reduce(into: Set<UUID>()) { $0.formUnion($1) }
            let losing = Set(graph.keys).subtracting(live).compactMap { graph[$0] }
            suppressed.formUnion(losing.flatMap(\.effects))
            suppressedBookings.formUnion(losing.flatMap { ($0.bookings ?? []).map(\.id) })
            guard histories.count > 1 else { continue }

            let common = histories.dropFirst().reduce(first) { $0.intersection($1) }
            let competingHistories = histories.map { $0.subtracting(common) }
            if canMerge && competingHistories.filter({ !$0.isEmpty }).count < 2 { continue }
            if try Self.equivalentEnds(competingHistories, in: graph, aliases: slotAliases) { continue }

            let disputed = Set(competingHistories.joined()).compactMap { graph[$0] }
            let dates = disputed.map { min($0.effectiveDate, $0.replacement?.firstDate ?? $0.effectiveDate) }
            guard let begin = dates.min() else { throw PracticeSyncImportError.unsupportedPayload }
            suppressed.formUnion(disputed.flatMap(\.effects))
            let disputedBookings = try Self.bookings(in: disputed)
            suppressedBookings.formUnion(disputedBookings.map(\.id))
            held.append(contentsOf: disputedBookings)
            let options = try zip(orderedHeads, competingHistories).map { id, history in
                let changes = try Self.bookings(in: history.compactMap { graph[$0] })
                return try StandingSeriesSyncConflict.Option(id: id, intent: Self.intent(from: id, in: graph),
                    datedChanges: changes.map { .init(appointmentID: $0.appointmentID, kind: $0.kind, time: $0.time) })
            }
            reviews.append(.init(id: series, options: options, firstHeldDate: begin))
        }
        heads = frontiers
        conflicts = reviews.sorted { ($0.firstHeldDate, $0.id.uuidString) < ($1.firstHeldDate, $1.id.uuidString) }
        suppressedEffects = suppressed.union(groups.suppressedEnds)
        suppressedBookingIDs = suppressedBookings.union(groups.suppressedBookings)
        heldBookings = held + groups.heldBookings
        self.mergedClockMinutes = mergedClockMinutes
        self.mergedEndDates = mergedEndDates
        self.slotAliases = slotAliases
    }

    private struct ReplacementMerge {
        let commands: Set<UUID>
        let canonical: UUID
        let alternate: UUID
        let clockMinute: Int
        let originalMinute: Int
        let clockFirstDate: String
        let splitDate: String?
        let groupID: UUID?
    }

    private static func compatibleReplacement(of series: UUID, in graph: [UUID: PracticeStandingCommandWire],
                                              zone: TimeZone, db: Database)
        throws -> ReplacementMerge? {
        let replacements = graph.compactMap { id, wire -> (UUID, PracticeStandingCommandWire, PracticeStandingCommandWire.Replacement)? in
            guard let slot = wire.replacement, slot.sourceID == series else { return nil }
            return (id, wire, slot)
        }
        let replacementIDs = Set(replacements.map(\.0))
        // A later revision can begin before both cutoffs on the original slot.
        // It does not replace the authored siblings that Undo would restore.
        let candidates = replacements.filter { _, wire, _ in
            let observed = Set(wire.parents.flatMap { applicableHistory(rootedAt: $0, in: graph) })
            return observed.intersection(replacementIDs).count < 2
        }
        guard candidates.count == 2,
              let source = try Row.fetchOne(db, sql: """
                  SELECT first_date, minute_of_day, duration, recurrence, group_id FROM standing_slot WHERE id = ?
                  """, arguments: [series]),
              (source["recurrence"] as String) == StandingRecurrence.weekly.rawValue else { return nil }
        let originalMinute: Int = source["minute_of_day"]
        let originalDuration: Int = source["duration"]
        guard let clock = candidates.first(where: { $0.2.recurrence == .weekly && $0.2.duration == originalDuration && $0.2.minute != originalMinute }),
              let independent = candidates.first(where: { _, _, slot in
                  guard slot.minute == originalMinute else { return false }
                  if slot.recurrence == .everyOtherWeek { return slot.duration == originalDuration }
                  guard slot.recurrence == .weekly, slot.duration != originalDuration else { return false }
                  // A longer visit moved earlier can use the two authored intervals
                  // together when they touch or overlap. It adds no uncovered time.
                  return slot.duration < originalDuration ||
                      (clock.2.minute < originalMinute && clock.2.minute + originalDuration >= originalMinute)
              }), Set(clock.1.parents) == Set(independent.1.parents) else { return nil }
        let left = clock.2
        let right = independent.2
        guard left.clientID == right.clientID, left.groupID == right.groupID, left.handover == nil, right.handover == nil,
              left.firstDate == left.effectiveDate, right.firstDate == right.effectiveDate,
              candidates.allSatisfy({ _, wire, slot in
                  (wire.bookings ?? []).isEmpty && wire.ends.count == 1 &&
                    wire.ends.first?.standingID == series && wire.ends.first?.effectiveDate == slot.effectiveDate
              }) else { return nil }
        let splitDate: String?
        if left.firstDate == right.firstDate {
            guard left.firstCycle == right.firstCycle else { return nil }
            splitDate = nil
        } else {
            // Every later visit fits entirely within a visit approved by the
            // earlier clock change. Keep both authored segments and addresses.
            let sourceGroupID: UUID? = source["group_id"]
            guard left.groupID == sourceGroupID, left.firstDate < right.firstDate, right.duration <= originalDuration,
                  try followsWeeklyDates([left, right], startingAt: source["first_date"], zone: zone)
            else { return nil }
            splitDate = right.firstDate
        }
        return .init(commands: [clock.0, independent.0], canonical: right.id, alternate: left.id,
                     clockMinute: left.minute, originalMinute: originalMinute, clockFirstDate: left.firstDate,
                     splitDate: splitDate, groupID: left.groupID)
    }

    private static func savedGroupDisbands(_ groupID: UUID, in db: Database) throws -> [GroupDisbandEffects] {
        let saved = try Data.fetchAll(db, sql: """
            SELECT disband_effects FROM client_group_revision WHERE group_id = ? AND disband_effects IS NOT NULL
            """, arguments: [groupID])
        let decoder = JSONDecoder()
        return try saved.map { try decoder.decode(GroupDisbandEffects.self, from: $0) }
    }

    // For a Disband approved before either revision began, an end covering the
    // start of the split also covers its later proposals. Keep saved effects exact.
    private static func approvedGroupSplitCutoff(_ disbands: [GroupDisbandEffects], segments: Set<UUID>, before firstDate: String,
                                                suppressing: Set<UUID>, zone: TimeZone) -> String? {
        let calendar = StandingSlot.weekCalendar(in: zone)
        var cutoffs: [String] = []
        for disband in disbands {
            let recordedDate = AppointmentTime.dayKey(disband.recordedAt, in: calendar)
            guard recordedDate < firstDate else { continue }
            cutoffs.append(contentsOf: disband.ends.filter {
                segments.contains($0.standingID) && !suppressing.contains($0.id) &&
                    (recordedDate...firstDate).contains($0.effectiveDate)
            }.map(\.effectiveDate))
        }
        return cutoffs.min()
    }

    // An exact choice can move a proposal beyond the recorded closure without
    // changing any booked visit. Use the closure time, not the receiver's clock.
    private static func clockShiftCrossesDisband(_ merge: ReplacementMerge, series: UUID, disbands: [GroupDisbandEffects],
                                                 suppressing: Set<UUID>, zone: TimeZone) -> Bool {
        guard let original = try? AppointmentTime(civilDate: merge.clockFirstDate, minuteOfDay: merge.originalMinute,
                                                   zone: zone, duration: 1),
              let shifted = try? AppointmentTime(civilDate: merge.clockFirstDate, minuteOfDay: merge.clockMinute,
                                                  zone: zone, duration: 1) else { return false }
        return disbands.contains { disband in
            original.start < disband.recordedAt && disband.recordedAt <= shifted.start && disband.ends.contains { end in
                end.standingID == series && end.effectiveDate > merge.clockFirstDate && !suppressing.contains(end.id)
            }
        }
    }

    private static func followsWeeklyDates(_ replacements: [PracticeStandingCommandWire.Replacement], startingAt firstDate: String,
                                           zone: TimeZone) throws -> Bool {
        let calendar = StandingSlot.weekCalendar(in: zone)
        let firstDay = try AppointmentTime(civilDate: firstDate, minuteOfDay: 720, zone: zone, duration: 1).start
        return try replacements.allSatisfy { replacement in
            let day = try AppointmentTime(civilDate: replacement.firstDate, minuteOfDay: 720, zone: zone, duration: 1).start
            guard let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: firstDay),
                                                     to: calendar.startOfDay(for: day)).day
            else { return false }
            return days >= 0 && days.isMultiple(of: 7) && replacement.firstCycle == days / 7
        }
    }

    private static func canProject(_ merge: ReplacementMerge, in histories: [Set<UUID>],
                                   graph: [UUID: PracticeStandingCommandWire]) -> Bool {
        let live = Set(histories.joined())
        guard !live.isDisjoint(with: merge.commands) else { return false }
        if merge.splitDate != nil, !merge.commands.isSubset(of: live) { return false }
        for id in live.subtracting(merge.commands) {
            guard let wire = graph[id], !wire.parents.isEmpty else { continue }
            let observed = Set(wire.parents).union(wire.parents.flatMap { applicableHistory(rootedAt: $0, in: graph) })
            if observed.intersection(merge.commands).count == 1,
               (merge.splitDate != nil || wire.kind != .end || !(wire.bookings ?? []).isEmpty) { return false }
            guard !wire.toggles.contains(where: { $0.effectID == merge.canonical || $0.effectID == merge.alternate })
            else { return false }
        }
        return true
    }

    func activeBookingOperations(_ operations: [BookingOperation]) -> [BookingOperation] {
        guard !suppressedBookingIDs.isEmpty else { return operations }
        let parentsByID = Dictionary(uniqueKeysWithValues: operations.map { ($0.id, $0.predecessors) })
        // Preserve earlier revisions needed by active edits to the dated visit.
        let active = operations.filter { !suppressedBookingIDs.contains($0.id) }
        var required = Set(active.map(\.id))
        var pending = active.flatMap(\.predecessors)
        while let next = pending.popLast() {
            if required.insert(next).inserted { pending.append(contentsOf: parentsByID[next, default: []]) }
        }
        return operations.filter { required.contains($0.id) }
    }

    private static func bookings(in records: [PracticeStandingCommandWire]) throws -> [BookingOperation] {
        try records.flatMap { $0.bookings ?? [] }.map(PracticeBookingSyncWire.booking).sorted {
            ($0.time.start, $0.id.uuidString) < ($1.time.start, $1.id.uuidString)
        }
    }

    private static func validateAcyclic(_ graph: [UUID: PracticeStandingCommandWire]) throws {
        var waiting = Set(graph.keys)
        var ready: Set<UUID> = []
        while !waiting.isEmpty {
            let next = waiting.filter { graph[$0]?.parents.allSatisfy(ready.contains) == true }
            guard !next.isEmpty else { throw PracticeSyncImportError.unsupportedPayload }
            ready.formUnion(next)
            waiting.subtract(next)
        }
    }

    private static func applicableHistory(rootedAt head: UUID, in graph: [UUID: PracticeStandingCommandWire]) -> Set<UUID> {
        var result: Set<UUID> = []
        var visited: Set<UUID> = []
        var remaining = [head]
        while let current = remaining.popLast() {
            guard visited.insert(current).inserted, let wire = graph[current] else { continue }
            if let keeping = wire.keeping {
                remaining.append(keeping)
            } else {
                result.insert(current)
                remaining.append(contentsOf: wire.parents)
            }
        }
        return result
    }

    private static func intent(from id: UUID, in graph: [UUID: PracticeStandingCommandWire]) throws -> StandingSeriesSyncConflict.Option.Intent {
        var current = id
        while let wire = graph[current] {
            switch wire.kind {
            case .end: return .ends(Array(Set(wire.ends.map(\.effectiveDate))).sorted())
            case .revise:
                if let replacement = wire.replacement {
                    return .revises(firstDate: replacement.firstDate, startMinute: replacement.minute,
                                    duration: replacement.duration, replacement.recurrence)
                }
            case .delete: return .deletes(wire.effectiveDate)
            case .toggle:
                if let toggle = wire.toggles.first { return .toggles(enabled: toggle.enabled) }
            case .choose:
                if let keeping = wire.keeping {
                    current = keeping
                    continue
                }
            }
            break
        }
        throw PracticeSyncImportError.unsupportedPayload
    }

    private static func equivalentEnds(_ histories: [Set<UUID>], in graph: [UUID: PracticeStandingCommandWire],
                                       aliases: [UUID: UUID]) throws -> Bool {
        let effects = try histories.map { ids -> EndSignature? in
            let records = ids.compactMap { graph[$0] }
            guard records.allSatisfy({ $0.kind == .end }) else { return nil }
            return try EndSignature(cutoffs: Set(records.flatMap {
                $0.ends.map { .init(standingID: aliases[$0.standingID] ?? $0.standingID, date: $0.effectiveDate) }
            }), cancellations: Set(Self.bookings(in: records).map {
                .init(appointmentID: $0.appointmentID, predecessors: $0.predecessors, reason: $0.reason)
            }))
        }
        guard let first = effects.first, let first else { return false }
        return effects.allSatisfy { $0 == first }
    }

    private struct EndSignature: Equatable {
        struct Cutoff: Hashable {
            let standingID: UUID
            let date: String
        }

        struct Cancellation: Hashable {
            let appointmentID: UUID
            let predecessors: Set<UUID>
            let reason: String?
        }

        let cutoffs: Set<Cutoff>
        let cancellations: Set<Cancellation>
    }
}

extension PracticeStore {
    public func standingSeriesSyncConflicts() throws -> [StandingSeriesSyncConflict] {
        try db.read { try PracticeStandingCommandProjection(zone: timeZone, in: $0).conflicts }
    }

    @discardableResult
    public func resolveStandingSeriesSyncConflict(_ review: StandingSeriesSyncConflict, keeping revision: UUID) throws -> UUID {
        try db.write { try PracticeStandingCommandSync.resolve(review, keeping: revision, zone: timeZone, in: $0) }
    }
}
