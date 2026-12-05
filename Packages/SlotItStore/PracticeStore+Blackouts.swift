import Foundation
import GRDB
import SlotItDomain

public struct BlackoutImpact: Equatable, Sendable {
    public let bookings: [Appointment]
    public let proposals: [StandingVisit]
}

public struct BlackoutPreview: Equatable, Sendable {
    public let block: TrainerBlock
    public let impact: BlackoutImpact
    fileprivate let replaced: TrainerBlock.Occurrence?
    fileprivate let following: [TrainerBlock]
    fileprivate let mergedScopes: [UUID: PracticeBlackoutCommandProjection.MergedScope]
}

public enum BlackoutError: Error, Equatable {
    case changed
    case startsBeforeSelectedDate
    case conflictingChanges
}

extension PracticeStore {
    public func blackoutSyncConflicts() throws -> [BlackoutSyncConflict] {
        try db.read { try TrainerBlockRecords.projection(in: $0, zone: timeZone).conflicts }
    }

    @discardableResult
    public func resolveBlackoutSyncConflict(_ review: BlackoutSyncConflict, keeping revisionID: UUID) throws -> UUID {
        try db.write { db in
            let projection = try TrainerBlockRecords.projection(in: db, zone: timeZone)
            guard projection.conflicts.contains(review), review.options.contains(where: { $0.id == revisionID }) else {
                throw BlackoutError.changed
            }
            let id = UUID()
            try TrainerBlockRecords.appendChoice(id, target: review.id, in: db)
            let part = try PracticeBlackoutCommandWire.Part(id: id, .withdraw(review.id))
            try PracticeBlackoutSync.enrollCommand(.init(kind: .choose, sourceID: review.id, effectiveDate: review.original.civilDate,
                parts: [part], keeping: revisionID, compared: review.comparedBranches.sorted { $0.uuidString < $1.uuidString },
                replacesChoices: review.comparedChoices.sorted { $0.uuidString < $1.uuidString }), in: db)
            return id
        }
    }

    public func previewBlackout(_ block: TrainerBlock, replacing selected: TrainerBlock.Occurrence? = nil) throws
        -> BlackoutPreview {
        try db.read { try blackoutPreview(block, replacing: selected, asOf: now(), in: $0) }
    }

    @discardableResult
    public func saveBlackout(_ preview: BlackoutPreview) throws -> TrainerBlock {
        try db.write { db in
            if let saved = try TrainerBlockRecords.active(in: db, zone: timeZone).first(where: { $0.id == preview.block.id }) {
                var original = saved
                original.details.recordedAt = preview.block.details.recordedAt
                guard original == preview.block else { throw BlackoutError.changed }
                return saved
            }
            guard try !TrainerBlockRecords.contains(id: preview.block.id, in: db) else { throw BlackoutError.changed }
            let cutoff = now()
            guard try blackoutPreview(preview.block, replacing: preview.replaced, asOf: cutoff, in: db) == preview else {
                throw BlackoutError.changed
            }
            var block = preview.block
            block.details.recordedAt = activation(of: block, replacing: preview.replaced, fallback: cutoff)
            if let selected = preview.replaced {
                var parts = [try PracticeBlackoutCommandWire.Part(id: block.id, .add(block))]
                // Retain past occurrences of a repeating rule when editing its future dates.
                if selected.block.recurrence != nil, let prefix = try retainBlackout(before: selected, in: db) {
                    parts.append(try .init(id: prefix.id, .add(prefix)))
                }
                try withdrawBlackout(selected.block, scope: preview.mergedScopes[selected.id], addingTo: &parts, in: db)
                for later in preview.following {
                    try withdrawBlackout(later, scope: preview.mergedScopes[later.id], addingTo: &parts, in: db)
                }
                try TrainerBlockRecords.add(block, enrollForSync: false, in: db)
                try PracticeBlackoutSync.enrollCommand(.init(kind: .edit, sourceID: selected.id, effectiveDate: selected.civilDate,
                    parts: parts, mergedSource: preview.mergedScopes[selected.id]?.wire), in: db)
                return block
            }
            return try TrainerBlockRecords.add(block, in: db)
        }
    }

    public func blackoutImpact(for block: TrainerBlock) throws -> BlackoutImpact {
        try db.read { try blackoutImpact(for: block, asOf: now(), in: $0) }
    }

    public func removeBlackout(_ selected: TrainerBlock.Occurrence, future: Bool = false) throws {
        try db.write { db in
            let projection = try requireCurrentBlackout(selected.block, in: db)
            let block = selected.block
            guard block.occurrence(on: selected.interval.lowerBound) == selected else { throw BlackoutError.changed }
            let scope = projection.mergedScopes[block.id]
            var parts: [PracticeBlackoutCommandWire.Part] = []
            let kind: PracticeBlackoutCommandWire.Kind
            if block.recurrence == nil {
                kind = .remove
            } else if future {
                kind = .end
                if let prefix = try retainBlackout(before: selected, in: db) {
                    parts.append(try .init(id: prefix.id, .add(prefix)))
                }
                for later in try followingBlackouts(selected, in: db) {
                    try withdrawBlackout(later, scope: projection.mergedScopes[later.id], addingTo: &parts, in: db)
                }
            } else {
                kind = .skip
                var details = block.details
                details.seriesID = block.seriesID
                details.skippedDates = (details.skippedDates + [selected.civilDate]).sorted()
                let remaining = try TrainerBlock(id: UUID(), civilDate: block.civilDate, localMinutes: block.localMinutes,
                                                  zone: timeZone, details: details)
                try TrainerBlockRecords.add(remaining, enrollForSync: false, in: db)
                parts.append(try .init(id: remaining.id, .add(remaining)))
            }
            try withdrawBlackout(block, scope: scope, addingTo: &parts, in: db)
            try PracticeBlackoutSync.enrollCommand(.init(kind: kind, sourceID: selected.id, effectiveDate: selected.civilDate,
                                                       parts: parts, mergedSource: scope?.wire), in: db)
        }
    }

    @discardableResult
    public func restoreSkippedBlackout(_ selected: TrainerBlock.Occurrence) throws -> TrainerBlock {
        try db.write { db in
            let block = selected.block
            let projection = try requireCurrentBlackout(block, in: db)
            guard block.skippedOccurrence(on: selected.interval.lowerBound) == selected else { throw BlackoutError.changed }
            var details = block.details
            details.seriesID = block.seriesID
            details.skippedDates.removeAll { $0 == selected.civilDate }
            let restored = try TrainerBlock(id: UUID(), civilDate: block.civilDate, localMinutes: block.localMinutes,
                                             zone: timeZone, details: details)
            try TrainerBlockRecords.add(restored, enrollForSync: false, in: db)
            var parts = [try PracticeBlackoutCommandWire.Part(id: restored.id, .add(restored))]
            let scope = projection.mergedScopes[block.id]
            try withdrawBlackout(block, scope: scope, addingTo: &parts, in: db)
            try PracticeBlackoutSync.enrollCommand(.init(kind: .restore, sourceID: block.id, effectiveDate: selected.civilDate,
                                                       parts: parts, mergedSource: scope?.wire), in: db)
            return restored
        }
    }

    func blackoutBookings(blocks: [TrainerBlock], in db: Database) throws -> [Appointment] {
        guard !blocks.isEmpty else { return [] }
        let ledger = try ledgerSnapshot(db)
        return try Self.currentBookings(db, states: bookingStates(in: db)).filter { booking in
            hasUnrecordedOutcome(booking.id, ledger: ledger) &&
                blocks.contains { $0.affectsBooking(at: booking.time) }
        }
    }

    func requireAvailableForAttendance(_ time: AppointmentTime, in db: Database) throws {
        let blocks = try TrainerBlockRecords.active(in: db, zone: timeZone)
        guard !blocks.contains(where: { $0.affectsBooking(at: time) }) else { throw ScheduleError.trainerBlocked }
    }

    private func blackoutPreview(_ block: TrainerBlock, replacing selected: TrainerBlock.Occurrence?,
                                 asOf cutoff: Date, in db: Database) throws -> BlackoutPreview {
        guard block.zone == timeZone else { throw ScheduleError.invalidTime }
        var candidate = block
        var following: [TrainerBlock] = []
        var merged: [UUID: PracticeBlackoutCommandProjection.MergedScope] = [:]
        if let selected {
            let projection = try requireCurrentBlackout(selected.block, in: db)
            guard selected.block.occurrence(on: selected.interval.lowerBound) == selected else { throw BlackoutError.changed }
            candidate.details.seriesID = selected.block.seriesID
            if selected.block.recurrence != nil {
                guard block.civilDate >= selected.civilDate else { throw BlackoutError.startsBeforeSelectedDate }
                following = try followingBlackouts(selected, in: db)
                let skipped = ([selected.block] + following).flatMap(\.details.skippedDates)
                candidate.details.skippedDates = Set(skipped.filter { $0 >= selected.civilDate && $0 != block.civilDate }).sorted()
            }
            let observed = Set([selected.id] + following.map(\.id))
            merged = projection.mergedScopes.filter { observed.contains($0.key) }
        }
        var dated = candidate
        dated.details.recordedAt = activation(of: candidate, replacing: selected, fallback: cutoff)
        return try BlackoutPreview(block: candidate, impact: blackoutImpact(for: dated, asOf: cutoff, in: db),
                                   replaced: selected, following: following, mergedScopes: merged)
    }

    private func activation(of block: TrainerBlock, replacing occurrence: TrainerBlock.Occurrence?, fallback: Date) -> Date? {
        guard let occurrence,
              block.civilDate == (occurrence.block.recurrence == nil ? occurrence.block.civilDate : occurrence.civilDate),
              block.localMinutes == occurrence.block.localMinutes,
              block.recurrence == occurrence.block.recurrence, block.lastDate == occurrence.block.lastDate,
              occurrence.block.details.endsBefore == nil else { return fallback }
        return occurrence.block.details.recordedAt
    }

    private func blackoutImpact(for block: TrainerBlock, asOf cutoff: Date, in db: Database) throws -> BlackoutImpact {
        let bookings = try blackoutBookings(blocks: [block], in: db)
        let schedule = StandingSchedule(slots: try standingSlots(in: db), bookings: [], trainerBlocks: [block],
                                        bookingStates: try bookingStates(in: db))
        let absences = try ClientScheduleRecords(in: db, zone: timeZone).absences.values.map(\.absence)
        let proposals = sessionProjectionDates(asOf: cutoff).flatMap { day in
            schedule.visitsNeedingNewTime(on: day, during: absences).filter {
                guard let time = $0.time, time.end > cutoff else { return false }
                return block.overlaps(time)
            }
        }.sorted {
            if $0.time?.start != $1.time?.start { return ($0.time?.start ?? .distantPast) < ($1.time?.start ?? .distantPast) }
            return $0.id.uuidString < $1.id.uuidString
        }
        return BlackoutImpact(bookings: bookings, proposals: proposals)
    }

    private func requireCurrentBlackout(_ block: TrainerBlock, in db: Database) throws -> PracticeBlackoutCommandProjection {
        let projection = try TrainerBlockRecords.projection(in: db, zone: timeZone)
        guard projection.active.contains(block) else { throw BlackoutError.changed }
        guard !projection.conflicts.contains(where: { $0.options.contains { $0.blocks.contains(block) } }) else {
            throw BlackoutError.conflictingChanges
        }
        return projection
    }

    private func retainBlackout(before selected: TrainerBlock.Occurrence, in db: Database) throws -> TrainerBlock? {
        let block = selected.block
        guard block.recurrence != nil, block.civilDate < selected.civilDate else { return nil }
        var details = block.details
        details.seriesID = block.seriesID
        details.endsBefore = selected.civilDate
        return try TrainerBlockRecords.add(try TrainerBlock(id: UUID(), civilDate: block.civilDate,
            localMinutes: block.localMinutes, zone: timeZone, details: details), enrollForSync: false, in: db)
    }

    private func withdrawBlackout(_ block: TrainerBlock, scope: PracticeBlackoutCommandProjection.MergedScope?,
                                  addingTo parts: inout [PracticeBlackoutCommandWire.Part],
                                  in db: Database) throws {
        let aliases = scope?.aliasIDs.sorted { $0.uuidString < $1.uuidString } ?? []
        for source in [block.id] + aliases {
            guard let id = try TrainerBlockRecords.withdraw(id: source, enrollForSync: false, in: db) else {
                throw BlackoutError.changed
            }
            parts.append(try .init(id: id, .withdraw(source)))
        }
    }

    private func followingBlackouts(_ selected: TrainerBlock.Occurrence, in db: Database) throws -> [TrainerBlock] {
        let projection = try TrainerBlockRecords.projection(in: db, zone: timeZone)
        let following = projection.active.filter {
            $0.id != selected.id && $0.seriesID == selected.block.seriesID && $0.civilDate >= selected.civilDate
        }
        let ids = Set(following.map(\.id))
        guard !projection.conflicts.contains(where: { review in
            review.options.contains { option in option.blocks.contains { ids.contains($0.id) } }
        }) else { throw BlackoutError.conflictingChanges }
        return following
    }
}
