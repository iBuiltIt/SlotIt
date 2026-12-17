import Foundation
import GRDB
import SlotItDomain

/// An independent read-only SQLite connection. A long report can run while the workspace saves an edit.
public actor PracticeReader {
    private let store: PracticeStore

    public init(url: URL, now: @escaping @Sendable () -> Date = Date.init) throws {
        store = try PracticeStore(reading: url, now: now)
    }

    public func read<T: Sendable>(_ query: @Sendable (PracticeStore) throws -> T) throws -> T {
        try Task.checkCancellation()
        return try query(store)
    }
}

// Only the read-only connection uses this cache. Its database queue serializes access.
// SQLite changes the connection's data_version when another connection commits.
// Read the version and projections inside the same read transaction.
final class PracticeReadCache {
    private var version: Int?
    var bookings: [BookingState]?
    var ledger: LedgerSnapshot?
    var notes: [UUID: SessionNote]?

    func refresh(in db: Database) throws {
        let current = try Int.fetchOne(db, sql: "PRAGMA data_version")
        if version != current {
            version = current
            bookings = nil
            ledger = nil
            notes = nil
        }
    }
}

public struct PracticeAttendanceSnapshot: Sendable {
    public let tracksPayments: Bool
    public let noChargeClientIDs: Set<UUID>
    public let solo: [UUID: AttendanceReview]
    public let shared: [UUID: GroupAttendanceReview]
    public let sessions: [UUID: SessionBalance]
    public let packages: [UUID: [GroupPackage: Int]]
}

public struct PracticeWorkspaceSnapshot: Sendable {
    public let hours: PracticeHours
    public let tracksPayments: Bool
    public let profiles: [ClientProfile]
    public let appointments: [Appointment]
    public let standingSlots: [StandingSlot]
    public let trainerBlocks: [TrainerBlock]
    public let groups: [ClientGroup]
    public let disbandedGroups: [ClientGroup]
    public let bookings: [BookingState]
    public let attendanceReviews: [UUID: AttendanceReview]
    public let groupAttendanceReviews: [UUID: GroupAttendanceReview]
    public let sessionBalances: [UUID: SessionBalance]
    public let soloPackageBalances: [UUID: [GroupPackage: Int]]
}

extension PracticeStore {
    public func attendanceSnapshot() throws -> PracticeAttendanceSnapshot {
        try db.read { try attendanceSnapshot(in: $0) }
    }

    /// The planned headcount and available credit must describe the same revision.
    /// Keep either part usable if the other cannot be read.
    public func dayAttendanceSnapshot() throws -> (plans: DayAttendeePlans?, attendance: PracticeAttendanceSnapshot?) {
        try db.read { db in
            (try? dayAttendeePlans(in: db), try? attendanceSnapshot(in: db))
        }
    }

    private func attendanceSnapshot(in db: Database) throws -> PracticeAttendanceSnapshot {
        let ledger = try ledgerSnapshot(db)
        let balances = try balanceSnapshot(in: db, ledger: ledger)
        return try PracticeAttendanceSnapshot(tracksPayments: ledger.tracksPayments, noChargeClientIDs: ledger.noChargeClientIDs,
            solo: attendanceReviews(for: bookingStates(in: db), snapshot: ledger), shared: ledger.groupAttendance.reviews,
            sessions: balances.sessions, packages: balances.packages)
    }

    public func workspaceSnapshot() throws -> PracticeWorkspaceSnapshot {
        try db.read { db in
            let states = try bookingStates(in: db)
            let ledger = try ledgerSnapshot(db)
            let profiles = try clientProfiles(in: db)
            return try PracticeWorkspaceSnapshot(hours: PracticeDataRecords.hours(in: db),
                tracksPayments: ledger.tracksPayments, profiles: profiles,
                appointments: Self.currentBookings(db, states: states), standingSlots: standingSlots(in: db),
                trainerBlocks: TrainerBlockRecords.active(in: db, zone: timeZone), groups: GroupRecords.groups(in: db),
                disbandedGroups: GroupRecords.disbandedGroups(in: db), bookings: states,
                attendanceReviews: attendanceReviews(for: states, snapshot: ledger),
                groupAttendanceReviews: ledger.groupAttendance.reviews,
                sessionBalances: Dictionary(uniqueKeysWithValues: profiles.map { ($0.client.id, ledger.balance(for: $0.client.id)) }),
                soloPackageBalances: soloPackageBalances(from: ledger))
        }
    }
}
