import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeBookingAttendanceWitnessTests {
    @Test func queuedWitnessMoveAndDescendantKeepTheirOriginalEnvelopes() throws {
        let fixture = try Fixture()
        let source = try fixture.peer()
        let witness = UUID()
        try source.recordAttendance(.init(.attended), appointmentID: fixture.visit.id, id: witness)
        let moved = try source.move(appointmentID: fixture.visit.id, to: fixture.time(660))
        try source.confirm(appointmentID: fixture.visit.id)
        let unrelated = try source.move(appointmentID: fixture.unrelated.id, to: fixture.time(900))
        let move = try fixture.pendingEntry(.move, visit: fixture.visit, in: source)
        let descendant = try fixture.pendingEntry(.confirm, visit: fixture.visit, in: source)
        let otherMove = try fixture.pendingEntry(.move, visit: fixture.unrelated, in: source)
        #expect(try PracticeBookingSyncWire.booking(move).observedOutcomeHeads == [witness])
        #expect(try PracticeBookingSyncWire.booking(descendant).predecessors == [move.operation.id])
        #expect(try PracticeBookingSyncWire.booking(otherMove).observedOutcomeHeads == [])
        #expect(try source.pendingBookingSyncOperations(for: fixture.binding) == [otherMove])
        #expect(try source.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true) == [otherMove])
        #expect(try source.appointments().contains(moved))
        #expect(try source.appointments().contains(unrelated))
        #expect(try !source.prepareBackupExport().data.isEmpty)
        for entry in [move, descendant] {
            #expect(try source.db.read { try PracticeBookingSync.pendingEntry(entry.operation.id, in: $0) } == entry)
            #expect(try source.db.read { try PracticeBookingSync.variants(for: entry.operation.id, in: $0) } == [entry])
        }
    }

    @Test func localLedgerRowsAndUntrackedBaselineRowsCannotAuthorizeOrdinarySend() throws {
        let fixture = try Fixture()
        let attendanceDevice = try fixture.peer()
        let local = try fixture.peer()
        let id = UUID()
        try attendanceDevice.recordAttendance(.init(.attended), appointmentID: fixture.visit.id, id: id)
        let outcome = try #require(try attendanceDevice.ledgerHistory().first { $0.id == id })
        try local.replayLedgerEntries([outcome])
        #expect(try local.pendingLedgerSyncOperations(for: fixture.binding).isEmpty)
        _ = try local.move(appointmentID: fixture.visit.id, to: fixture.time(660))
        #expect(try local.pendingBookingSyncOperations(for: fixture.binding).isEmpty)
        #expect(try PracticeBookingSyncWire.booking(fixture.pendingEntry(.move, visit: fixture.visit, in: local))
            .observedOutcomeHeads == [id])

        let captured = try attendanceDevice.captureInitialSyncSource()
        let newer = PracticeSyncBinding(account: fixture.binding.account, practiceID: fixture.binding.practiceID,
            generation: .init(number: 2, zone: .init(ownerName: fixture.binding.account.userRecordName), baseline: captured.baseline))
        let baselinePeer = try fixture.peer(binding: newer, baseline: captured.baseline)
        _ = try baselinePeer.move(appointmentID: fixture.visit.id, to: fixture.time(660))
        #expect(try baselinePeer.pendingBookingSyncOperations(for: newer).isEmpty)
        #expect(try !baselinePeer.prepareBackupExport().data.isEmpty)
    }

    @Test(arguments: [false, true])
    func bothReplayPathsStageTheOriginalReceiptUntilExactLedgerEvidenceArrives(bookingOnly: Bool) throws {
        let fixture = try Fixture()
        let source = try fixture.peer()
        let database = fixture.directory.appending(path: "peer.sqlite")
        let peer = try fixture.peer(at: database)
        let id = UUID()
        try source.recordAttendance(.init(.attended), appointmentID: fixture.visit.id, id: id)
        let moved = try source.move(appointmentID: fixture.visit.id, to: fixture.time(660))
        try source.confirm(appointmentID: fixture.visit.id)
        let unrelated = try source.move(appointmentID: fixture.unrelated.id, to: fixture.time(900))
        let move = try fixture.pendingEntry(.move, visit: fixture.visit, in: source)
        let descendant = try fixture.pendingEntry(.confirm, visit: fixture.visit, in: source)
        let otherMove = try fixture.pendingEntry(.move, visit: fixture.unrelated, in: source)
        let ledger = try #require(try source.pendingLedgerSyncOperations(for: fixture.binding).first)
        let raw = String(move.operation.payloadJSON.dropLast()) + #", "futureOptional": 1.000000000000000000001}"#
        let exactMove = PracticeSyncStoredOperation(
            operation: .init(id: move.operation.id, recordType: move.operation.recordType, payloadJSON: raw),
            address: move.address, isBaseline: false)

        func receive(_ entries: [PracticeSyncStoredOperation], in store: PracticeStore) throws {
            if bookingOnly { try store.applyReceivedBookingSyncOperations(entries, for: fixture.binding) }
            else { try store.applyReceivedPracticeSyncOperations(entries, for: fixture.binding) }
        }
        try receive([descendant, otherMove], in: peer)
        #expect(try peer.appointments().contains(fixture.visit))
        #expect(try peer.appointments().contains(unrelated))
        #expect(try !peer.prepareBackupExport().data.isEmpty)
        try receive([exactMove, exactMove], in: peer)
        #expect(try peer.bookingHistory(appointmentID: fixture.visit.id).map(\.kind) == [.create])
        #expect(try !peer.prepareBackupExport().data.isEmpty)
        #expect(try peer.db.read { try PracticeBookingSync.variants(for: move.operation.id, in: $0) } == [exactMove])
        #expect(try peer.db.read { try PracticeBookingSync.variants(for: descendant.operation.id, in: $0) } == [descendant])

        let reopened = try PracticeStore(url: database, initialTimeZone: .gmt, now: Fixture.now)
        #expect(try reopened.appointments().contains(fixture.visit))
        try reopened.applyReceivedLegacyLedgerSyncOperations([ledger], for: fixture.binding)
        #expect(try reopened.appointments().contains(moved))
        #expect(try reopened.bookingHistory(appointmentID: fixture.visit.id).contains {
            $0.id == move.operation.id && $0.observedOutcomeHeads == [id]
        })
        #expect(try reopened.bookingHistory(appointmentID: fixture.visit.id).contains { $0.id == descendant.operation.id })
        #expect(try reopened.db.read { try PracticeBookingSync.variants(for: move.operation.id, in: $0) } == [exactMove])
        #expect(try reopened.pendingBookingSyncOperations(for: fixture.binding).isEmpty)
        #expect(try !reopened.prepareBackupExport().data.isEmpty)
        try receive([descendant, exactMove, otherMove], in: reopened)
        #expect(try reopened.bookingHistory(appointmentID: fixture.visit.id).count == 3)
    }

    @Test func existingExactOutcomeSatisfiesOnlyAnIncomingEnvelopeForTheAcceptedGeneration() throws {
        let fixture = try Fixture()
        let source = try fixture.peer()
        let id = UUID()
        try source.recordAttendance(.init(.attended), appointmentID: fixture.visit.id, id: id)
        let captured = try source.captureInitialSyncSource()
        let successor = PracticeSyncBinding(account: fixture.binding.account, practiceID: fixture.binding.practiceID,
            generation: .init(number: 2, zone: .init(ownerName: fixture.binding.account.userRecordName), baseline: captured.baseline))
        let peer = try fixture.peer(binding: successor, baseline: captured.baseline)
        let moved = try source.move(appointmentID: fixture.visit.id, to: fixture.time(660))
        let stale = try fixture.pendingEntry(.move, visit: fixture.visit, in: source)
        #expect(throws: PracticeSyncError.headChanged) {
            try peer.applyReceivedPracticeSyncOperations([stale], for: successor)
        }
        #expect(try peer.db.read { try PracticeBookingSync.variants(for: stale.operation.id, in: $0) }.isEmpty)
        let exact = try PracticeBookingSyncWire.entry(for: PracticeBookingSyncWire.booking(stale), binding: successor)
        try peer.applyReceivedPracticeSyncOperations([exact], for: successor)
        #expect(try peer.appointments().contains(moved))
        #expect(try peer.db.read { try PracticeBookingSync.variants(for: exact.operation.id, in: $0) } == [exact])
        #expect(try !peer.prepareBackupExport().data.isEmpty)
    }

    @Test func wrongVisitAndWrongFactCannotSatisfyAnIncomingWitness() throws {
        let fixture = try Fixture()
        let peer = try fixture.peer()
        let wrongVisit = UUID()
        try peer.recordAttendance(.init(.attended), appointmentID: fixture.sameClientVisit.id, id: wrongVisit)
        let wrongFact = try #require(try peer.ledgerHistory(for: fixture.visit.client.id).first {
            if case .purchase = $0.fact { return true }
            return false
        }).id
        let root = try #require(try peer.bookingHistory(appointmentID: fixture.visit.id).first)
        for id in [wrongVisit, wrongFact] {
            let move = BookingOperation(appointmentID: fixture.visit.id, clientID: fixture.visit.client.id,
                kind: .move, time: try fixture.time(660), predecessors: [root.id], recordedAt: Fixture.now(),
                observedOutcomeHeads: [id])
            let entry = try PracticeBookingSyncWire.entry(for: move, binding: fixture.binding)
            try peer.applyReceivedPracticeSyncOperations([entry], for: fixture.binding)
            #expect(try peer.db.read { try PracticeBookingSync.variants(for: move.id, in: $0) } == [entry])
        }
        try peer.applyReceivedPracticeSyncOperations([], for: fixture.binding)
        #expect(try peer.bookingHistory(appointmentID: fixture.visit.id) == [root])
        #expect(try !peer.prepareBackupExport().data.isEmpty)
    }
}

private final class Fixture {
    static func now() -> Date { Date(timeIntervalSince1970: 1_798_560_000) }
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let visit: Appointment
    let sameClientVisit: Appointment
    let unrelated: Appointment
    let baseline: PracticeSyncBaseline
    let binding: PracticeSyncBinding

    init() throws {
        let seed = try PracticeStore(inMemoryWith: .gmt, now: Self.now)
        let first = try seed.addClient(name: "Avery Example")
        let second = try seed.addClient(name: "Robin Example")
        visit = try seed.book(clientID: first.id, at: Self.time("2026-12-03", 540))
        sameClientVisit = try seed.book(clientID: first.id, at: Self.time("2026-12-04", 540))
        unrelated = try seed.book(clientID: second.id, at: Self.time("2026-12-03", 720))
        try seed.recordPurchase(.init(date: "2026-12-01", sessions: 2, amount: 15000), clientID: first.id)
        let initial = try seed.captureInitialSyncSource()
        baseline = initial.baseline
        let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Fake", environment: .development,
                                          userRecordName: "FakeMoveWitnessOwner")
        binding = .init(account: account, practiceID: initial.practiceID,
                        generation: .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: baseline))
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    static func time(_ date: String, _ minute: Int) throws -> AppointmentTime {
        try AppointmentTime(civilDate: date, minuteOfDay: minute, zone: .gmt, duration: 60)
    }

    func time(_ minute: Int) throws -> AppointmentTime { try Self.time("2026-12-10", minute) }

    func peer(at url: URL? = nil, binding selected: PracticeSyncBinding? = nil,
              baseline verified: PracticeSyncBaseline? = nil) throws -> PracticeStore {
        let store = try url.map { try PracticeStore(url: $0, initialTimeZone: .gmt, now: Self.now) } ??
            PracticeStore(inMemoryWith: .gmt, now: Self.now)
        try store.importInitialSyncDownload(.init(binding: selected ?? binding, baseline: verified ?? baseline, laterOperations: []))
        return store
    }

    func pendingEntry(_ kind: BookingOperation.Kind, visit: Appointment, in store: PracticeStore) throws -> PracticeSyncStoredOperation {
        let change = try #require(try store.bookingHistory(appointmentID: visit.id).first { $0.kind == kind })
        return try #require(try store.db.read { try PracticeBookingSync.pendingEntry(change.id, in: $0) })
    }
}
