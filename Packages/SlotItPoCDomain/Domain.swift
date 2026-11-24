import CryptoKit
import Foundation
import SlotItDomain

// Disposable proof-of-concept domain. No SwiftUI, CloudKit, Core Data, or GRDB.

public enum PoCConstants {
    /// Development container only. Do not promote its schema. Not the future production container.
    public static let containerIdentifier = "iCloud.dev.slotit.SlotItPoC"
    public static let zoneName = "SlotItPoC"
    public static let generationRecordName = "practice-generation"
    /// RFC 4122 namespace for generated occurrence ids. Not a registered OID.
    public static let occurrenceNamespace = UUID(uuidString: "6F1C2A40-9C3E-5B17-8D44-0E5A7C91B2D6")!
    public static let fixtureClientLabel = "Stefan"
}

public struct CivilDate: Equatable, Hashable, Sendable, Codable, Comparable {
    public var year: Int
    public var month: Int
    public var day: Int

    public init(year: Int, month: Int, day: Int) {
        self.year = year
        self.month = month
        self.day = day
    }

    public init?(iso: String) {
        let parts = iso.split(separator: "-")
        guard parts.count == 3, let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]) else {
            return nil
        }
        self.init(year: year, month: month, day: day)
    }

    public var iso: String { String(format: "%04d-%02d-%02d", year, month, day) }

    public static func < (lhs: CivilDate, rhs: CivilDate) -> Bool { lhs.iso < rhs.iso }

    public func addingDays(_ days: Int) -> CivilDate {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = 12
        let base = calendar.date(from: components)!
        let next = calendar.date(byAdding: .day, value: days, to: base)!
        let out = calendar.dateComponents([.year, .month, .day], from: next)
        return CivilDate(year: out.year!, month: out.month!, day: out.day!)
    }

    public func weekdaySundayIs1() -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = 12
        let date = calendar.date(from: components)!
        return calendar.component(.weekday, from: date)
    }
}

public enum CivilTime {
    public struct Resolved: Equatable, Sendable {
        public var instant: Date
        public var offsetSeconds: Int
    }

    /// Returns nil when the wall time does not exist, or the zone id is unknown.
    /// A repeated hour uses the zone's first occurrence. Foundation's `Calendar.date(from:)`
    /// does that for `America/New_York` on 2026-11-01; the round-trip check rejects a spring gap
    /// because 02:30 comes back as 03:30.
    public static func resolve(date: CivilDate, minutesFromMidnight: Int, timeZoneIdentifier: String) -> Resolved? {
        guard (0..<24 * 60).contains(minutesFromMidnight), let timeZone = TimeZone(identifier: timeZoneIdentifier) else {
            return nil
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var components = DateComponents()
        components.calendar = calendar
        components.timeZone = timeZone
        components.year = date.year
        components.month = date.month
        components.day = date.day
        components.hour = minutesFromMidnight / 60
        components.minute = minutesFromMidnight % 60
        components.second = 0
        guard let instant = calendar.date(from: components) else { return nil }
        let back = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: instant)
        guard back.year == date.year,
              back.month == date.month,
              back.day == date.day,
              back.hour == components.hour,
              back.minute == components.minute
        else { return nil }
        return Resolved(instant: instant, offsetSeconds: timeZone.secondsFromGMT(for: instant))
    }
}

public enum AppointmentIdentity {
    public static func patternKey(patternId: UUID, date: CivilDate) -> String {
        "pattern:\(patternId.uuidString):date:\(date.iso)"
    }

    public static func generatedID(patternId: UUID, date: CivilDate) -> UUID {
        uuidVersion5(namespace: PoCConstants.occurrenceNamespace, name: patternKey(patternId: patternId, date: date))
    }

    public static func expectedID(patternKey: String) -> UUID? {
        guard patternKey.hasPrefix("pattern:") else { return nil }
        return uuidVersion5(namespace: PoCConstants.occurrenceNamespace, name: patternKey)
    }

    public static func uuidVersion5(namespace: UUID, name: String) -> UUID {
        ScheduleIdentity.version5(namespace: namespace, name: name)
    }
}

public struct Slot: Equatable, Hashable, Sendable, Codable {
    public var civilDate: CivilDate
    public var minutesFromMidnight: Int
    public var timeZoneIdentifier: String
    public var durationMinutes: Int

    public init(civilDate: CivilDate, minutesFromMidnight: Int, timeZoneIdentifier: String, durationMinutes: Int) {
        self.civilDate = civilDate
        self.minutesFromMidnight = minutesFromMidnight
        self.timeZoneIdentifier = timeZoneIdentifier
        self.durationMinutes = durationMinutes
    }

    public var endMinutes: Int { minutesFromMidnight + durationMinutes }

    public func absoluteInterval() -> (start: Date, end: Date)? {
        guard let start = CivilTime.resolve(
            date: civilDate,
            minutesFromMidnight: minutesFromMidnight,
            timeZoneIdentifier: timeZoneIdentifier
        ) else { return nil }
        let end = start.instant.addingTimeInterval(TimeInterval(durationMinutes * 60))
        return (start.instant, end)
    }
}

public enum AppointmentOpKind: String, Equatable, Sendable, Codable {
    case create, move, cancel, confirm, resolve
}

public struct AppointmentOp: Equatable, Sendable, Codable, Identifiable {
    public var opId: UUID
    public var appointmentId: UUID
    public var kind: AppointmentOpKind
    public var idempotencyKey: String
    public var predecessorOpIds: [UUID]
    public var civilDate: CivilDate?
    public var minutesFromMidnight: Int?
    public var timeZoneIdentifier: String?
    public var durationMinutes: Int?
    public var patternId: UUID?
    public var clientId: UUID?
    public var resolvesOpIds: [UUID]
    public var clientLabel: String?
    public var note: String?
    public var authoredGeneration: Int?

    public var id: UUID { opId }

    public init(
        opId: UUID,
        appointmentId: UUID,
        kind: AppointmentOpKind,
        idempotencyKey: String,
        predecessorOpIds: [UUID] = [],
        civilDate: CivilDate? = nil,
        minutesFromMidnight: Int? = nil,
        timeZoneIdentifier: String? = nil,
        durationMinutes: Int? = nil,
        patternId: UUID? = nil,
        clientId: UUID? = nil,
        resolvesOpIds: [UUID] = [],
        clientLabel: String? = nil,
        note: String? = nil,
        authoredGeneration: Int? = nil
    ) {
        self.opId = opId
        self.appointmentId = appointmentId
        self.kind = kind
        self.idempotencyKey = idempotencyKey
        self.predecessorOpIds = predecessorOpIds
        self.civilDate = civilDate
        self.minutesFromMidnight = minutesFromMidnight
        self.timeZoneIdentifier = timeZoneIdentifier
        self.durationMinutes = durationMinutes
        self.patternId = patternId
        self.clientId = clientId
        self.resolvesOpIds = resolvesOpIds
        self.clientLabel = clientLabel
        self.note = note
        self.authoredGeneration = authoredGeneration
    }

    public var slot: Slot? {
        guard let civilDate, let minutesFromMidnight, let timeZoneIdentifier, let durationMinutes else { return nil }
        return Slot(
            civilDate: civilDate,
            minutesFromMidnight: minutesFromMidnight,
            timeZoneIdentifier: timeZoneIdentifier,
            durationMinutes: durationMinutes
        )
    }

    public static func manualCreate(
        opId: UUID = UUID(),
        appointmentId: UUID = UUID(),
        date: CivilDate,
        minutes: Int,
        zone: String,
        duration: Int,
        label: String = PoCConstants.fixtureClientLabel,
        generation: Int? = nil
    ) -> AppointmentOp {
        AppointmentOp(
            opId: opId,
            appointmentId: appointmentId,
            kind: .create,
            idempotencyKey: "manual:\(appointmentId.uuidString)",
            civilDate: date,
            minutesFromMidnight: minutes,
            timeZoneIdentifier: zone,
            durationMinutes: duration,
            clientLabel: label,
            authoredGeneration: generation
        )
    }

    /// Nil when `appointmentId` is supplied and is not the UUID version 5 of the pattern key.
    public static func makeGenerated(
        opId: UUID = UUID(),
        patternId: UUID,
        date: CivilDate,
        minutes: Int,
        zone: String,
        duration: Int,
        clientId: UUID? = nil,
        label: String = PoCConstants.fixtureClientLabel,
        appointmentId: UUID? = nil,
        generation: Int? = nil
    ) -> AppointmentOp? {
        let key = AppointmentIdentity.patternKey(patternId: patternId, date: date)
        let expected = AppointmentIdentity.uuidVersion5(namespace: PoCConstants.occurrenceNamespace, name: key)
        if let appointmentId, appointmentId != expected { return nil }
        return AppointmentOp(
            opId: opId,
            appointmentId: expected,
            kind: .create,
            idempotencyKey: key,
            civilDate: date,
            minutesFromMidnight: minutes,
            timeZoneIdentifier: zone,
            durationMinutes: duration,
            patternId: patternId,
            clientId: clientId,
            clientLabel: label,
            authoredGeneration: generation
        )
    }
}

public enum LedgerReason: String, Equatable, Sendable, Codable {
    case attended, noShow, purchase, resolve
}

public struct LedgerOp: Equatable, Sendable, Codable, Identifiable {
    public var opId: UUID
    public var idempotencyKey: String
    public var appointmentId: UUID
    public var reason: LedgerReason
    public var units: Int
    public var correctsOpId: UUID?
    public var resolvesOpIds: [UUID]
    public var chosenOpId: UUID?
    public var authoredGeneration: Int?

    public var id: UUID { opId }

    public init(
        opId: UUID,
        idempotencyKey: String,
        appointmentId: UUID,
        reason: LedgerReason,
        units: Int,
        correctsOpId: UUID? = nil,
        resolvesOpIds: [UUID] = [],
        chosenOpId: UUID? = nil,
        authoredGeneration: Int? = nil
    ) {
        self.opId = opId
        self.idempotencyKey = idempotencyKey
        self.appointmentId = appointmentId
        self.reason = reason
        self.units = units
        self.correctsOpId = correctsOpId
        self.resolvesOpIds = resolvesOpIds
        self.chosenOpId = chosenOpId
        self.authoredGeneration = authoredGeneration
    }

    public static func attendance(appointmentId: UUID, reason: LedgerReason, units: Int = 1, opId: UUID = UUID(), generation: Int? = nil) -> LedgerOp {
        LedgerOp(
            opId: opId,
            idempotencyKey: "appt:\(appointmentId.uuidString):reason:\(reason.rawValue)",
            appointmentId: appointmentId,
            reason: reason,
            units: units,
            authoredGeneration: generation
        )
    }
}

public enum SchedulePhase: Equatable, Sendable {
    case confirmed(Slot)
    case cancelled
    case conflictHold(holds: [Slot])
}

public struct AppointmentProjection: Equatable, Sendable, Identifiable {
    public var appointmentId: UUID
    public var phase: SchedulePhase
    public var maximalOpIds: [UUID]
    public var clientLabel: String?
    public var overlap: Bool
    public var id: UUID { appointmentId }

    public var isConflict: Bool {
        if case .conflictHold = phase { return true }
        return false
    }
}

public struct ScheduleReduction: Equatable, Sendable {
    public var appointments: [AppointmentProjection]
    public var quarantinedOpIds: [UUID]
}

public enum ScheduleReducer {
    public static func reduce(_ ops: [AppointmentOp]) -> ScheduleReduction {
        let illegal = ops.filter(isIllegalGenerated)
        let illegalIds = Set(illegal.map(\.opId))
        let usable = ops.filter { !illegalIds.contains($0.opId) }
        let grouped = Dictionary(grouping: usable, by: \.appointmentId)
        var rows: [AppointmentProjection] = grouped.keys.sorted { $0.uuidString < $1.uuidString }.map { id in
            project(grouped[id]!, appointmentId: id)
        }
        markOverlaps(&rows)
        return ScheduleReduction(
            appointments: rows,
            quarantinedOpIds: illegal.map(\.opId).sorted { $0.uuidString < $1.uuidString }
        )
    }

    private static func isIllegalGenerated(_ op: AppointmentOp) -> Bool {
        guard op.idempotencyKey.hasPrefix("pattern:") else { return false }
        guard let expected = AppointmentIdentity.expectedID(patternKey: op.idempotencyKey) else { return true }
        return op.appointmentId != expected
    }

    private static func project(_ ops: [AppointmentOp], appointmentId: UUID) -> AppointmentProjection {
        let byId = Dictionary(uniqueKeysWithValues: ops.map { ($0.opId, $0) })
        let maximals = maximalOps(in: ops, byId: byId)
        let effects = maximals.compactMap { op -> (UUID, ScheduleEffect)? in
            guard let effect = scheduleEffect(of: op, byId: byId) else { return nil }
            return (op.opId, effect)
        }
        let uniqueEffects = Set(effects.map(\.1))
        let phase: SchedulePhase
        if effects.isEmpty {
            phase = .conflictHold(holds: [])
        } else if uniqueEffects.count == 1, let only = uniqueEffects.first {
            switch only {
            case .slot(let slot): phase = .confirmed(slot)
            case .cancelled: phase = .cancelled
            }
        } else {
            var holds: [Slot] = []
            for (opId, effect) in effects {
                switch effect {
                case .slot(let slot):
                    holds.append(slot)
                case .cancelled:
                    guard let op = byId[opId] else { continue }
                    let pastIds = causalPast(of: op, byId: byId)
                    let pastOps = pastIds.compactMap { byId[$0] }
                    for past in maximalOps(in: pastOps, byId: byId) {
                        if case .slot(let slot) = scheduleEffect(of: past, byId: byId) {
                            holds.append(slot)
                        }
                    }
                }
            }
            holds = uniqueSlots(holds)
            phase = .conflictHold(holds: holds)
        }
        let label = ops.first(where: { $0.kind == .create })?.clientLabel ?? ops.compactMap(\.clientLabel).first
        return AppointmentProjection(
            appointmentId: appointmentId,
            phase: phase,
            maximalOpIds: maximals.map(\.opId).sorted { $0.uuidString < $1.uuidString },
            clientLabel: label,
            overlap: false
        )
    }

    private static func uniqueSlots(_ slots: [Slot]) -> [Slot] {
        var seen: [Slot] = []
        for slot in slots.sorted(by: { ($0.civilDate.iso, $0.minutesFromMidnight, $0.timeZoneIdentifier) < ($1.civilDate.iso, $1.minutesFromMidnight, $1.timeZoneIdentifier) }) {
            if !seen.contains(slot) { seen.append(slot) }
        }
        return seen
    }

    private static func markOverlaps(_ rows: inout [AppointmentProjection]) {
        func intervals(_ row: AppointmentProjection) -> [(Date, Date)] {
            let slots: [Slot]
            switch row.phase {
            case .confirmed(let slot): slots = [slot]
            case .conflictHold(let holds): slots = holds
            case .cancelled: slots = []
            }
            return slots.compactMap { slot -> (Date, Date)? in
                guard let interval = slot.absoluteInterval() else { return nil }
                return (interval.start, interval.end)
            }
        }
        for index in rows.indices {
            let mine = intervals(rows[index])
            let hit = rows.enumerated().contains { otherIndex, other in
                guard otherIndex != index else { return false }
                let theirs = intervals(other)
                return mine.contains { left in
                    theirs.contains { right in left.0 < right.1 && right.0 < left.1 }
                }
            }
            rows[index].overlap = hit
        }
    }
}

enum ScheduleEffect: Equatable, Hashable {
    case slot(Slot)
    case cancelled
}

private func causalPast(of op: AppointmentOp, byId: [UUID: AppointmentOp]) -> Set<UUID> {
    var seen = Set<UUID>()
    var stack = op.predecessorOpIds
    while let next = stack.popLast() {
        guard seen.insert(next).inserted else { continue }
        if let predecessor = byId[next] {
            stack.append(contentsOf: predecessor.predecessorOpIds)
        }
    }
    return seen
}

private func maximalOps(in ops: [AppointmentOp], byId: [UUID: AppointmentOp]) -> [AppointmentOp] {
    ops.filter { candidate in
        !ops.contains { other in
            other.opId != candidate.opId && causalPast(of: other, byId: byId).contains(candidate.opId)
        }
    }.sorted { $0.opId.uuidString < $1.opId.uuidString }
}

private func scheduleEffect(of op: AppointmentOp, byId: [UUID: AppointmentOp], visiting: Set<UUID> = []) -> ScheduleEffect? {
    if visiting.contains(op.opId) { return nil }
    var visiting = visiting
    visiting.insert(op.opId)
    switch op.kind {
    case .create, .move:
        guard let slot = op.slot else { return nil }
        return .slot(slot)
    case .cancel:
        return .cancelled
    case .resolve:
        let chosen = op.resolvesOpIds.compactMap { byId[$0] }
        let effects = chosen.compactMap { scheduleEffect(of: $0, byId: byId, visiting: visiting) }
        guard let first = effects.first, effects.allSatisfy({ $0 == first }) else { return nil }
        return first
    case .confirm:
        let past = causalPast(of: op, byId: byId).compactMap { byId[$0] }
        let tops = maximalOps(in: past, byId: byId)
        let effects = tops.compactMap { scheduleEffect(of: $0, byId: byId, visiting: visiting) }
        guard let first = effects.first, effects.allSatisfy({ $0 == first }) else { return nil }
        return first
    }
}

public enum CommitError: Error, Equatable {
    case nonexistentCivilTime
    case resolveOmitsSide(missing: [UUID])
    case resolveChoosesUnknownOp
}

public func validateAppointmentCommit(_ op: AppointmentOp, existing: [AppointmentOp]) throws {
    if op.kind == .create || op.kind == .move {
        guard let date = op.civilDate,
              let minutes = op.minutesFromMidnight,
              let zone = op.timeZoneIdentifier,
              CivilTime.resolve(date: date, minutesFromMidnight: minutes, timeZoneIdentifier: zone) != nil
        else { throw CommitError.nonexistentCivilTime }
    }
    if op.kind == .resolve {
        let reduction = ScheduleReducer.reduce(existing)
        guard let row = reduction.appointments.first(where: { $0.appointmentId == op.appointmentId }) else {
            throw CommitError.resolveOmitsSide(missing: op.resolvesOpIds)
        }
        let missing = row.maximalOpIds.filter { !op.predecessorOpIds.contains($0) }
        if !missing.isEmpty { throw CommitError.resolveOmitsSide(missing: missing) }
        let known = Set(existing.map(\.opId))
        if op.resolvesOpIds.contains(where: { !known.contains($0) }) {
            throw CommitError.resolveChoosesUnknownOp
        }
    }
}

public enum AttendanceOutcome: String, Equatable, Sendable {
    case none, attended, noShow, unresolved
}

public struct LedgerConflict: Equatable, Sendable {
    public var appointmentId: UUID
    public var opIds: [UUID]
}

public struct LedgerProjection: Equatable, Sendable {
    public var appliedOpIds: [UUID]
    public var suppressedOpIds: [UUID]
    public var conflicts: [LedgerConflict]
    public var balanceContribution: Int
    public var outcomes: [UUID: AttendanceOutcome]
}

public enum LedgerReducer {
    public static func reduce(_ ops: [LedgerOp]) -> LedgerProjection {
        let resolves = ops.filter { !$0.resolvesOpIds.isEmpty || $0.reason == .resolve }
        let entries = ops.filter { $0.resolvesOpIds.isEmpty && $0.reason != .resolve && $0.correctsOpId == nil }
        let corrections = ops.filter { $0.correctsOpId != nil && $0.resolvesOpIds.isEmpty }
        var applied: [LedgerOp] = []
        var suppressed: [UUID] = []
        var conflicts: [LedgerConflict] = []

        let byKey = Dictionary(grouping: entries, by: \.idempotencyKey)
        for key in byKey.keys.sorted() {
            let group = byKey[key]!
            let payloads = Set(group.map { Payload(reason: $0.reason, units: $0.units, appointmentId: $0.appointmentId) })
            if payloads.count == 1 {
                let ordered = group.sorted { $0.opId.uuidString < $1.opId.uuidString }
                applied.append(ordered[0])
                suppressed.append(contentsOf: ordered.dropFirst().map(\.opId))
            } else if let chosen = chosenEntry(among: group, resolves: resolves) {
                applied.append(chosen)
            } else {
                conflicts.append(LedgerConflict(appointmentId: group[0].appointmentId, opIds: group.map(\.opId).sorted { $0.uuidString < $1.uuidString }))
            }
        }

        var outcomes: [UUID: AttendanceOutcome] = [:]
        let attendanceKeys = Set(applied.filter { $0.reason == .attended || $0.reason == .noShow }.map(\.appointmentId))
        for appointmentId in attendanceKeys {
            let reasons = Set(applied.filter { $0.appointmentId == appointmentId && ($0.reason == .attended || $0.reason == .noShow) }.map(\.reason))
            if reasons.count > 1 {
                if let chosen = chosenEntry(among: entries.filter { $0.appointmentId == appointmentId && ($0.reason == .attended || $0.reason == .noShow) }, resolves: resolves) {
                    applied.removeAll { $0.appointmentId == appointmentId && ($0.reason == .attended || $0.reason == .noShow) && $0.opId != chosen.opId }
                    outcomes[appointmentId] = chosen.reason == .attended ? .attended : .noShow
                } else {
                    let conflicting = entries.filter { $0.appointmentId == appointmentId && ($0.reason == .attended || $0.reason == .noShow) }
                    applied.removeAll { $0.appointmentId == appointmentId && ($0.reason == .attended || $0.reason == .noShow) }
                    conflicts.append(LedgerConflict(appointmentId: appointmentId, opIds: conflicting.map(\.opId).sorted { $0.uuidString < $1.uuidString }))
                    outcomes[appointmentId] = .unresolved
                }
            }
        }

        let correctionsByOriginal = Dictionary(grouping: corrections, by: { $0.correctsOpId! })
        for originalId in correctionsByOriginal.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            let group = correctionsByOriginal[originalId]!
            let payloads = Set(group.map { Payload(reason: $0.reason, units: $0.units, appointmentId: $0.appointmentId) })
            if payloads.count == 1 {
                let ordered = group.sorted { $0.opId.uuidString < $1.opId.uuidString }
                applied.append(ordered[0])
                suppressed.append(contentsOf: ordered.dropFirst().map(\.opId))
            } else {
                conflicts.append(LedgerConflict(appointmentId: group[0].appointmentId, opIds: group.map(\.opId).sorted { $0.uuidString < $1.uuidString }))
            }
        }

        for op in applied where outcomes[op.appointmentId] == nil {
            if op.reason == .attended { outcomes[op.appointmentId] = .attended }
            if op.reason == .noShow { outcomes[op.appointmentId] = .noShow }
        }

        let balance = applied.reduce(0) { partial, op in
            partial + contribution(reason: op.reason, units: op.units)
        }
        return LedgerProjection(
            appliedOpIds: applied.map(\.opId).sorted { $0.uuidString < $1.uuidString },
            suppressedOpIds: suppressed.sorted { $0.uuidString < $1.uuidString },
            conflicts: conflicts.sorted { $0.appointmentId.uuidString < $1.appointmentId.uuidString },
            balanceContribution: balance,
            outcomes: outcomes
        )
    }

    private struct Payload: Hashable {
        var reason: LedgerReason
        var units: Int
        var appointmentId: UUID
    }

    private static func chosenEntry(among group: [LedgerOp], resolves: [LedgerOp]) -> LedgerOp? {
        let ids = Set(group.map(\.opId))
        for resolve in resolves {
            let covered = Set(resolve.resolvesOpIds)
            guard ids.isSubset(of: covered), let chosen = resolve.chosenOpId, ids.contains(chosen) else { continue }
            return group.first { $0.opId == chosen }
        }
        return nil
    }

    private static func contribution(reason: LedgerReason, units: Int) -> Int {
        switch reason {
        case .attended, .noShow: return -units
        case .purchase: return units
        case .resolve: return 0
        }
    }
}

public struct PracticeProjection: Equatable, Sendable {
    public var schedule: ScheduleReduction
    public var ledger: LedgerProjection

    public static func make(appointments: [AppointmentOp], ledger: [LedgerOp]) -> PracticeProjection {
        PracticeProjection(schedule: ScheduleReducer.reduce(appointments), ledger: LedgerReducer.reduce(ledger))
    }
}

public struct PatternRevision: Equatable, Sendable {
    public var revisionId: UUID
    public var patternId: UUID
    public var predecessorRevisionIds: [UUID]
    public var weekdaySundayIs1: Int
    public var minutesFromMidnight: Int
    public var durationMinutes: Int
    public var timeZoneIdentifier: String
}

public struct PatternProposal: Equatable, Sendable {
    public var patternId: UUID
    public var civilDate: CivilDate
    public var minutesFromMidnight: Int
    public var durationMinutes: Int
    public var timeZoneIdentifier: String
}

public enum RecurrenceExpander {
    public static func proposals(
        revisions: [PatternRevision],
        committedDates: Set<CivilDate>,
        from: CivilDate,
        through: CivilDate
    ) -> [PatternProposal] {
        let maximal = maximalRevisions(revisions)
        guard maximal.count == 1, let revision = maximal.first else { return [] }
        let effects = Set(maximal.map(effect))
        guard effects.count == 1 else { return [] }
        var date = from
        var results: [PatternProposal] = []
        while date <= through {
            if date.weekdaySundayIs1() == revision.weekdaySundayIs1, !committedDates.contains(date) {
                results.append(PatternProposal(
                    patternId: revision.patternId,
                    civilDate: date,
                    minutesFromMidnight: revision.minutesFromMidnight,
                    durationMinutes: revision.durationMinutes,
                    timeZoneIdentifier: revision.timeZoneIdentifier
                ))
            }
            if date == through { break }
            date = date.addingDays(1)
        }
        return results
    }

    private static func effect(_ revision: PatternRevision) -> String {
        "\(revision.weekdaySundayIs1)|\(revision.minutesFromMidnight)|\(revision.durationMinutes)|\(revision.timeZoneIdentifier)"
    }

    private static func maximalRevisions(_ revisions: [PatternRevision]) -> [PatternRevision] {
        let byId = Dictionary(uniqueKeysWithValues: revisions.map { ($0.revisionId, $0) })
        func past(_ revision: PatternRevision) -> Set<UUID> {
            var seen = Set<UUID>()
            var stack = revision.predecessorRevisionIds
            while let next = stack.popLast() {
                guard seen.insert(next).inserted else { continue }
                if let predecessor = byId[next] { stack.append(contentsOf: predecessor.predecessorRevisionIds) }
            }
            return seen
        }
        return revisions.filter { candidate in
            !revisions.contains { other in
                other.revisionId != candidate.revisionId && past(other).contains(candidate.revisionId)
            }
        }
    }
}

public func contentHash(opIds: some Sequence<UUID>) -> String {
    let canonical = opIds.map(\.uuidString).sorted().joined(separator: "\n")
    let digest = SHA256.hash(data: Data(canonical.utf8))
    return digest.map { String(format: "%02x", $0) }.joined()
}

public func generationIsComplete(contentHash expected: String, opCount: Int, fetchedOpIds: [UUID]) -> Bool {
    opCount > 0 && fetchedOpIds.count == opCount && contentHash(opIds: fetchedOpIds) == expected
}

public enum AdoptionAction: Equatable, Sendable {
    case firstLaunchSend
    case sendUnsent
    case adoptRemoteAndQuarantine(Set<UUID>)
    case waitForCompleteGeneration
    case stopAndAsk
}

public struct AdoptionInput: Equatable, Sendable {
    public var acceptedGeneration: Int?
    public var remoteGeneration: Int?
    public var remoteComplete: Bool
    public var remoteOpIds: Set<UUID>
    public var localOpIds: Set<UUID>
    public var unsentOpIds: Set<UUID>
    public var sawZoneDeletion: Bool
    public var fetchIsFullSnapshot: Bool

    public init(
        acceptedGeneration: Int?,
        remoteGeneration: Int?,
        remoteComplete: Bool,
        remoteOpIds: Set<UUID>,
        localOpIds: Set<UUID>,
        unsentOpIds: Set<UUID>,
        sawZoneDeletion: Bool,
        fetchIsFullSnapshot: Bool
    ) {
        self.acceptedGeneration = acceptedGeneration
        self.remoteGeneration = remoteGeneration
        self.remoteComplete = remoteComplete
        self.remoteOpIds = remoteOpIds
        self.localOpIds = localOpIds
        self.unsentOpIds = unsentOpIds
        self.sawZoneDeletion = sawZoneDeletion
        self.fetchIsFullSnapshot = fetchIsFullSnapshot
    }
}

public func decideAdoption(_ input: AdoptionInput) -> AdoptionAction {
    if input.fetchIsFullSnapshot, let remoteGeneration = input.remoteGeneration, input.remoteComplete {
        if let accepted = input.acceptedGeneration, remoteGeneration < accepted {
            return .stopAndAsk
        }
        if input.acceptedGeneration == nil || remoteGeneration > input.acceptedGeneration! {
            // The deletion event is intentionally unread on this branch.
            return .adoptRemoteAndQuarantine(input.localOpIds.subtracting(input.remoteOpIds))
        }
        return .sendUnsent
    }
    if !input.fetchIsFullSnapshot, input.remoteGeneration == nil {
        return input.unsentOpIds.isEmpty && input.localOpIds.isEmpty ? .firstLaunchSend : .sendUnsent
    }
    let hasAcknowledged = !input.localOpIds.subtracting(input.unsentOpIds).isEmpty
    if input.acceptedGeneration == nil && !input.sawZoneDeletion && !hasAcknowledged {
        return .firstLaunchSend
    }
    return .waitForCompleteGeneration
}

public enum ZoneNotFoundAction: Equatable, Sendable {
    case encryptedDataReset
    case dropQuarantinedPendingAndWaitForGeneration
    case createZoneFirstLaunch
    case stopAndAsk
}

public func zoneNotFoundAction(
    keychainReset: Bool,
    quarantineOrRestoreInProgress: Bool,
    hasSuccessfullyFetchedZone: Bool
) -> ZoneNotFoundAction {
    if keychainReset { return .encryptedDataReset }
    if quarantineOrRestoreInProgress { return .dropQuarantinedPendingAndWaitForGeneration }
    if !hasSuccessfullyFetchedZone { return .createZoneFirstLaunch }
    return .stopAndAsk
}

public enum SyncRecord: Equatable, Sendable, Codable {
    case appointment(AppointmentOp)
    case ledger(LedgerOp)
    case generation(generation: Int, contentHash: String, opCount: Int)

    public var opId: UUID? {
        switch self {
        case .appointment(let op): return op.opId
        case .ledger(let op): return op.opId
        case .generation: return nil
        }
    }
}
