import Foundation
import GRDB
import SlotItDomain

public enum SavedBookingEditError: Error, Equatable {
    case changed
    case recordedAttendance(UUID)
}

public struct BookingEditSnapshot: Equatable, Sendable {
    fileprivate let revisionIDs: Set<UUID>
    fileprivate let state: BookingState?
}

public struct BookingEditReceipt: Sendable {
    public var before: [UUID: BookingEditSnapshot]
    public var after: [UUID: BookingEditSnapshot]

    public init(before: [UUID: BookingEditSnapshot], after: [UUID: BookingEditSnapshot]) {
        let changed = Set(before.keys.filter { before[$0] != after[$0] })
        self.before = before.filter { changed.contains($0.key) }
        self.after = after.filter { changed.contains($0.key) }
    }
}

extension PracticeStore {
    func writeBookingEdit<Result>(_ ids: [UUID], recording: ((BookingEditReceipt) -> Void)?,
                                  _ save: (Database) throws -> Result) throws -> Result {
        try writeBookingEdit(recording: recording, bookingIDs: { _ in ids }, save)
    }

    func writeBookingEdit<Result>(recording: ((BookingEditReceipt) -> Void)?,
                                  bookingIDs: (Database) throws -> [UUID],
                                  _ save: (Database) throws -> Result) throws -> Result {
        guard let recording else { return try db.write(save) }
        let (result, receipt) = try db.write { db in
            let ids = try Set(bookingIDs(db))
            let before = try bookingEditSnapshots(ids, in: db)
            let result = try save(db)
            let after = try bookingEditSnapshots(ids, in: db)
            return (result, BookingEditReceipt(before: before, after: after))
        }
        if !receipt.before.isEmpty { recording(receipt) }
        return result
    }

    func bookingEditSnapshots(_ ids: Set<UUID>, in db: Database) throws -> [UUID: BookingEditSnapshot] {
        guard !ids.isEmpty else { return [:] }
        let standing = try PracticeStandingCommandProjection(zone: timeZone, in: db)
        return try Dictionary(uniqueKeysWithValues: ids.map { id in
            let history = try BookingRecords.operations(in: db, appointmentID: id)
            let state = BookingSchedule.project(standing.activeBookingOperations(history)).first
            return (id, BookingEditSnapshot(revisionIDs: Set(history.map(\.id)), state: state))
        })
    }

    public func restoreBookingEdit(_ target: [UUID: BookingEditSnapshot], ifCurrent expected: [UUID: BookingEditSnapshot])
        throws -> [UUID: BookingEditSnapshot] {
        try db.write { db in
            try restoreBookingEdit(target, ifCurrent: expected, slots: standingSlots(in: db), in: db)
        }
    }

    func restoreBookingEdit(_ target: [UUID: BookingEditSnapshot], ifCurrent expected: [UUID: BookingEditSnapshot],
                            slots: [StandingSlot], in db: Database) throws -> [UUID: BookingEditSnapshot] {
        let ids = Set(expected.keys)
        guard ids == Set(target.keys), try bookingEditSnapshots(ids, in: db) == expected else {
            throw SavedBookingEditError.changed
        }
        let ledger = try ledgerSnapshot(db)
        var replacing: Set<UUID> = []
        var destinations: [Appointment] = []
        for id in ids {
            let current = expected[id]?.state
            let desired = target[id]?.state
            guard current?.phase != .conflict, desired?.phase != .conflict else { throw BookingError.unresolvedConflict }
            do {
                try requireUnrecordedOutcome(id, ledger: ledger)
            } catch BookingError.visitHasRecordedOutcome {
                throw SavedBookingEditError.recordedAttendance(id)
            }
            if desired == nil, current?.heads.first?.standingSlotID == nil {
                let plan = try PlannedAttendeeRecords.current(for: id, in: db)
                guard plan.away.isEmpty, plan.dropIns.isEmpty else { throw SavedBookingEditError.changed }
            }
            if current?.time != desired?.time {
                replacing.insert(id)
                if let desired, let time = desired.time {
                    destinations.append(try historicalAppointment(desired, at: time, in: db))
                }
            } else if desired?.time != nil, current?.phase != desired?.phase,
                      try bookingStates(in: db).first(where: { $0.id == id })?.overlappingBookingIDs.isEmpty == false {
                throw BookingError.unresolvedConflict
            }
        }
        if !destinations.isEmpty {
            try validateSeriesDestinations(destinations, replacing: replacing, slots: slots, in: db)
        }
        for id in ids.sorted(by: { $0.uuidString < $1.uuidString }) {
            try restoreBookingState(target[id]?.state, over: expected[id]?.state, in: db)
        }
        return try bookingEditSnapshots(ids, in: db)
    }

    private func historicalAppointment(_ state: BookingState, at time: AppointmentTime, in db: Database) throws
        -> Appointment {
        let client = try Self.client(withID: state.clientID, in: db)
        return Appointment(id: state.id, client: client, time: time, group: state.group)
    }

    private func restoreBookingState(_ target: BookingState?, over current: BookingState?, in db: Database) throws {
        guard let target else {
            guard let current, let parent = current.heads.first else { return }
            let visit = try historicalAppointment(current, at: parent.time, in: db)
            try appendBooking(visit, kind: current.canRestoreStandingProposal ? .restoreProposal : .withdraw,
                              after: current.headIDs, inheriting: parent, in: db)
            return
        }
        guard let targetHead = target.heads.first else { throw BookingError.invalidOperation }
        let visit = try historicalAppointment(target, at: targetHead.time, in: db)
        if target.phase == .cancelled {
            let parent = current?.heads.first ?? targetHead
            let cancelledVisit = try historicalAppointment(target, at: parent.time, in: db)
            let kind: BookingOperation.Kind = target.skippedMissingTime ? .skipMissingTime : .cancel
            try appendBooking(cancelledVisit, kind: kind, after: current?.headIDs ?? [], inheriting: parent,
                              reason: targetHead.reason, in: db)
            return
        }

        if let current, current.canEdit {
            if current.time != visit.time {
                try appendBooking(visit, kind: .move, after: current.headIDs, inheriting: current.heads.first, in: db)
            }
        } else if let current {
            try appendBooking(visit, kind: .reinstate, after: current.headIDs, inheriting: current.heads.first, in: db)
        } else {
            try appendBooking(visit, kind: .create, inheriting: targetHead, in: db)
        }
        let history = try activeBookingOperations(in: db, appointmentID: visit.id)
        guard let saved = BookingSchedule.project(history).first, saved.canEdit else {
            throw BookingError.invalidOperation
        }
        let shouldConfirm = target.phase == .confirmed
        if shouldConfirm != (saved.phase == .confirmed) {
            try appendBooking(visit, kind: shouldConfirm ? .confirm : .unconfirm,
                              after: shouldConfirm ? saved.headIDs : saved.confirmationIDs,
                              inheriting: saved.heads.first, in: db)
        }
    }
}
