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
}

public enum BlackoutError: Error, Equatable {
    case changed
    case startsBeforeSelectedDate
}

extension PracticeStore {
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
                // Retain past occurrences of a repeating rule when editing its future dates.
                let old = selected.block
                if old.recurrence != nil {
                    try retainBlackout(before: selected, in: db)
                }
                try TrainerBlockRecords.withdraw(id: old.id, enrollForSync: false, in: db)
            }
            for later in preview.following { try TrainerBlockRecords.withdraw(id: later.id, enrollForSync: false, in: db) }
            return try TrainerBlockRecords.add(block, enrollForSync: preview.replaced == nil, in: db)
        }
    }

    public func blackoutImpact(for block: TrainerBlock) throws -> BlackoutImpact {
        try db.read { try blackoutImpact(for: block, asOf: now(), in: $0) }
    }

    public func removeBlackout(_ selected: TrainerBlock.Occurrence, future: Bool = false) throws {
        try db.write { db in
            try requireCurrentBlackout(selected.block, in: db)
            let block = selected.block
            if block.recurrence != nil {
                if future {
                    try retainBlackout(before: selected, in: db)
                    for later in try followingBlackouts(selected, in: db) {
                        try TrainerBlockRecords.withdraw(id: later.id, enrollForSync: false, in: db)
                    }
                } else {
                    var details = block.details
                    details.seriesID = block.seriesID
                    details.skippedDates = (details.skippedDates + [selected.civilDate]).sorted()
                    try TrainerBlockRecords.add(try TrainerBlock(id: UUID(), civilDate: block.civilDate,
                        localMinutes: block.localMinutes, zone: timeZone, details: details), enrollForSync: false, in: db)
                }
            }
            try TrainerBlockRecords.withdraw(id: block.id, enrollForSync: block.recurrence == nil, in: db)
        }
    }

    func blackoutBookings(blocks: [TrainerBlock], in db: Database) throws -> [Appointment] {
        guard !blocks.isEmpty else { return [] }
        let ledger = try ledgerSnapshot(db)
        return try Self.currentBookings(db).filter { booking in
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
        if let selected {
            try requireCurrentBlackout(selected.block, in: db)
            candidate.details.seriesID = selected.block.seriesID
            if selected.block.recurrence != nil {
                guard block.civilDate >= selected.civilDate else { throw BlackoutError.startsBeforeSelectedDate }
                following = try followingBlackouts(selected, in: db)
                let skipped = ([selected.block] + following).flatMap(\.details.skippedDates)
                candidate.details.skippedDates = Set(skipped.filter { $0 >= selected.civilDate && $0 != block.civilDate }).sorted()
            }
        }
        var dated = candidate
        dated.details.recordedAt = activation(of: candidate, replacing: selected, fallback: cutoff)
        return try BlackoutPreview(block: candidate, impact: blackoutImpact(for: dated, asOf: cutoff, in: db),
                                   replaced: selected, following: following)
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

    private func requireCurrentBlackout(_ block: TrainerBlock, in db: Database) throws {
        guard try TrainerBlockRecords.active(in: db, zone: timeZone).contains(block) else { throw BlackoutError.changed }
    }

    private func retainBlackout(before selected: TrainerBlock.Occurrence, in db: Database) throws {
        let block = selected.block
        guard block.civilDate < selected.civilDate else { return }
        var details = block.details
        details.seriesID = block.seriesID
        details.endsBefore = selected.civilDate
        try TrainerBlockRecords.add(try TrainerBlock(id: UUID(), civilDate: block.civilDate,
            localMinutes: block.localMinutes, zone: timeZone, details: details), enrollForSync: false, in: db)
    }

    private func followingBlackouts(_ selected: TrainerBlock.Occurrence, in db: Database) throws -> [TrainerBlock] {
        try TrainerBlockRecords.active(in: db, zone: timeZone).filter {
            $0.id != selected.id && $0.seriesID == selected.block.seriesID && $0.civilDate >= selected.civilDate
        }
    }
}
