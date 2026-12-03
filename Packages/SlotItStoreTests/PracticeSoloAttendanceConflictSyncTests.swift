import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeSoloAttendanceConflictSyncTests {
    @Test(arguments: [AttendanceKind.attended, .noShow], [true, false])
    func eitherPeerCanSettleTheExactTwoRootsAndItsFirstPendingReceiptSurvives(
        choosing kind: AttendanceKind, resolvingOnMac: Bool
    ) throws {
        let fixture = try Fixture()
        let visit = fixture.visit.id
        let mac = try fixture.reopenMac(), phone = try fixture.reopenPhone()
        let result = try fixture.authorConflictingOutcomes(mac: mac, phone: phone)
        let heads = Set(result.map(\.operation.id))
        let selected = try #require(try result.first { try PracticeSoloAttendanceSyncWire.decode($0).decision.kind == kind })
        let originalBalance = try mac.sessionBalance(for: fixture.client.id)

        try mac.applyReceivedUnchangedSoloAttendanceConflictOperations([result[1], result[1]], for: fixture.binding)
        try phone.applyReceivedUnchangedSoloAttendanceConflictOperations([result[0], result[0]], for: fixture.binding)
        let coldMac = try fixture.reopenMac(), coldPhone = try fixture.reopenPhone()
        for (store, local) in [(coldMac, result[0]), (coldPhone, result[1])] {
            try fixture.expectConflict(with: result, on: store)
            #expect(try store.pendingTypedSoloAttendanceSyncOperations(for: fixture.binding) == [local])
            #expect(try store.pendingSoloAttendanceSyncOperations(for: fixture.binding).isEmpty)
            #expect(try store.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true).isEmpty)
            #expect(try store.sessionBalance(for: fixture.client.id) == originalBalance)
        }

        let author = resolvingOnMac ? coldMac : coldPhone
        let peer = resolvingOnMac ? coldPhone : coldMac
        let authorRoot = resolvingOnMac ? result[0] : result[1]
        let peerRoot = resolvingOnMac ? result[1] : result[0]
        #expect(throws: AttendanceError.outcomeChanged) {
            try author.resolveAttendance(appointmentID: visit, expectedHeads: [selected.operation.id], choosing: selected.operation.id)
        }
        try author.resolveAttendance(appointmentID: visit, expectedHeads: heads, choosing: selected.operation.id)
        try author.resolveAttendance(appointmentID: visit, expectedHeads: heads, choosing: selected.operation.id)
        let resolution = try fixture.resolution(from: author, selecting: selected.operation.id, with: heads)

        // An exact legacy-shaped extract of the immutable ledger row is not the typed receipt.
        let local = try PracticeSoloAttendanceSyncWire.decode(authorRoot)
        let legacy = PracticeLedgerSyncWire.envelope(local.ledger, for: fixture.binding)
        try author.acknowledgeExactSoloAttendanceSyncOperations([legacy], for: fixture.binding)
        #expect(throws: PracticeSyncImportError.unsupportedStream(PracticeLedgerSyncWire.recordType)) {
            try author.acknowledgeExactTypedSoloAttendanceSyncOperations([authorRoot, legacy], for: fixture.binding)
        }
        #expect(try author.pendingTypedSoloAttendanceSyncOperations(for: fixture.binding) == [authorRoot])

        try peer.applyReceivedLegacyLedgerSyncOperations([resolution, resolution], for: fixture.binding)
        #expect(try peer.pendingTypedSoloAttendanceSyncOperations(for: fixture.binding) == [peerRoot])

        for (store, local) in [(author, authorRoot), (peer, peerRoot)] {
            let typed = try PracticeSoloAttendanceSyncWire.decode(local)
            try store.recordAttendance(.init(typed.decision.kind), appointmentID: visit, id: typed.id)
            try store.applyReceivedUnchangedSoloAttendanceConflictOperations(result, for: fixture.binding)
            try store.acknowledgeExactTypedSoloAttendanceSyncOperations([local, local], for: fixture.binding)
            #expect(try store.pendingTypedSoloAttendanceSyncOperations(for: fixture.binding).isEmpty)
            let after = try store.attendanceReview(appointmentID: visit)
            #expect(after.headIDs == [resolution.operation.id])
            #expect(after.decision?.kind == kind)
            #expect(!after.hasLedgerConflict && !after.hasPendingOutcome)
            try fixture.expectOriginalEvidence(result, on: store)
            #expect(try store.sessionBalance(for: fixture.client.id) == originalBalance)
            #expect(try store.appointments() == [fixture.visit])
        }
    }

    @Test(arguments: [false, true], [false, true])
    func eitherArrivalOrderProducesTheTwoRootsOnAReceivingCopy(reverse: Bool, separately: Bool) throws {
        let fixture = try Fixture()
        let result = try fixture.authorConflictingOutcomes(mac: fixture.reopenMac(), phone: fixture.reopenPhone())
        let receipts = reverse ? Array(result.reversed()) : result
        let receive = try fixture.makePeer()
        if separately {
            try receive.applyReceivedUnchangedSoloAttendanceConflictOperations([receipts[0]], for: fixture.binding)
            #expect(try receive.attendanceReview(appointmentID: fixture.visit.id).headIDs == [receipts[0].operation.id])
            try receive.applyReceivedUnchangedSoloAttendanceConflictOperations([receipts[1]], for: fixture.binding)
        } else {
            try receive.applyReceivedUnchangedSoloAttendanceConflictOperations(receipts, for: fixture.binding)
        }
        try fixture.expectConflict(with: receipts, on: receive)
        try receive.applyReceivedUnchangedSoloAttendanceConflictOperations(receipts, for: fixture.binding)
        try fixture.expectConflict(with: receipts, on: receive)
        #expect(try receive.pendingTypedSoloAttendanceSyncOperations(for: fixture.binding).isEmpty)
    }

    @Test func exactTwoRootsWaitForTheBookingProofAndNeverFollowAMove() throws {
        let fixture = try Fixture()
        let result = try fixture.authorConflictingOutcomes(mac: fixture.reopenMac(), phone: fixture.reopenPhone())
        let clean = try fixture.makePeer(withBooking: false)
        try clean.applyReceivedUnchangedSoloAttendanceConflictOperations(result, for: fixture.binding)
        for receipt in result {
            #expect(try clean.db.read { try PracticeBookingSync.variants(for: receipt.operation.id, in: $0) } == [receipt])
            #expect(try clean.db.read { try PracticeLedgerSyncWire.stored(receipt.operation.id, in: $0) } == nil)
        }
        try clean.applyReceivedBookingSyncOperations([fixture.booking], for: fixture.binding)
        try clean.applyReceivedUnchangedSoloAttendanceConflictOperations([], for: fixture.binding)
        try fixture.expectConflict(with: result, on: clean)

        let moved = try fixture.makePeer()
        let newTime = try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 720, zone: .gmt, duration: 60)
        _ = try moved.move(appointmentID: fixture.visit.id, to: newTime)
        try moved.applyReceivedUnchangedSoloAttendanceConflictOperations(result, for: fixture.binding)
        #expect(try moved.attendanceReview(appointmentID: fixture.visit.id).headIDs.isEmpty)
        #expect(try moved.appointments().first?.time == newTime)
    }

    @Test func aNewThirdRootOrSameAddressVariantCannotBeOmittedFromReview() throws {
        let fixture = try Fixture()
        let mac = try fixture.reopenMac()
        let receipts = try fixture.authorConflictingOutcomes(mac: mac, phone: fixture.reopenPhone())
        let extra = try fixture.makePeer()
        try extra.recordAttendance(.init(.noShow), appointmentID: fixture.visit.id)
        let third = try #require(try extra.pendingTypedSoloAttendanceSyncOperations(for: fixture.binding).first)
        let noShow = receipts[0]
        let attended = receipts[1]
        let altered = PracticeSyncStoredOperation(
            operation: .init(id: attended.operation.id, recordType: attended.operation.recordType,
                             payloadJSON: attended.operation.payloadJSON + "\n"),
            address: attended.address, isBaseline: false)
        let heads = Set(receipts.map(\.operation.id))

        try mac.applyReceivedUnchangedSoloAttendanceConflictOperations([attended], for: fixture.binding)
        try fixture.expectConflict(with: receipts, on: mac)
        try mac.applyReceivedUnchangedSoloAttendanceConflictOperations([third], for: fixture.binding)
        #expect(try mac.pendingTypedSoloAttendanceSyncOperations(for: fixture.binding).isEmpty)
        #expect(try mac.db.read { try PracticeBookingSync.variants(for: third.operation.id, in: $0) } == [third])
        #expect(try mac.db.read { try PracticeLedgerSyncWire.stored(third.operation.id, in: $0) } == nil)
        #expect(throws: AttendanceError.invalidEntry) {
            try mac.resolveAttendance(appointmentID: fixture.visit.id, expectedHeads: heads, choosing: noShow.operation.id)
        }

        let observer = try fixture.makePeer()
        try observer.applyReceivedUnchangedSoloAttendanceConflictOperations(receipts, for: fixture.binding)
        try observer.applyReceivedUnchangedSoloAttendanceConflictOperations([altered], for: fixture.binding)
        try observer.db.read {
            #expect(try PracticeBookingSync.isQuarantined(attended.operation.id, in: $0))
            let variants = try PracticeBookingSync.variants(for: attended.operation.id, in: $0)
            #expect(variants.count == 2 && variants.contains(attended) && variants.contains(altered))
        }
        #expect(throws: AttendanceError.invalidEntry) {
            try observer.resolveAttendance(appointmentID: fixture.visit.id, expectedHeads: heads, choosing: noShow.operation.id)
        }
    }

    @Test func foreignBindingAndInterruptedNoShowEnrollmentCannotPartiallySave() throws {
        let fixture = try Fixture()
        let mac = try fixture.reopenMac()
        let id = UUID()
        try mac.db.write {
            try $0.execute(sql: """
                CREATE TRIGGER fail_no_show_enrollment BEFORE INSERT ON \(PracticeSoloAttendanceTypedOutbox.table)
                BEGIN SELECT RAISE(ABORT, 'Fake interrupted No Show enrollment'); END;
                """)
        }
        #expect(throws: DatabaseError.self) {
            try mac.recordAttendance(.init(.noShow), appointmentID: fixture.visit.id, id: id)
        }
        #expect(try mac.db.read { try PracticeLedgerSyncWire.stored(id, in: $0) } == nil)
        #expect(try mac.db.read { try PracticeBookingSync.variants(for: id, in: $0) }.isEmpty)
        #expect(try mac.previewPendingLedgerSyncOperations(for: fixture.binding).isEmpty)
        try mac.db.write { try $0.execute(sql: "DROP TRIGGER fail_no_show_enrollment") }

        let receipts = try fixture.authorConflictingOutcomes(mac: mac, phone: fixture.reopenPhone(), noShowID: id)
        let peer = try fixture.makePeer()
        let last = receipts[1]
        let foreign = PracticeSyncStoredOperation(operation: last.operation,
            address: fixture.foreignBinding.address(for: last.operation.id), isBaseline: false)
        #expect(throws: PracticeSyncError.headChanged) {
            try peer.applyReceivedUnchangedSoloAttendanceConflictOperations([receipts[0], foreign], for: fixture.binding)
        }
        #expect(try peer.db.read { try PracticeBookingSync.variants(for: id, in: $0) }.isEmpty)
        #expect(try peer.attendanceReview(appointmentID: fixture.visit.id).headIDs.isEmpty)
    }

    private final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let client: Client
        let visit: Appointment
        let binding: PracticeSyncBinding
        let foreignBinding: PracticeSyncBinding
        let baseline: PracticeSyncBaseline
        let booking: PracticeSyncStoredOperation

        init() throws {
            let seed = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            let host = try seed.addClientProfile(name: "Taylor Example", details: .init(noCharge: true)).client
            client = host
            try seed.recordPurchase(.init(date: "2026-12-01", sessions: 2, amount: 15_000), clientID: host.id)
            let source = try seed.captureInitialSyncSource()
            baseline = source.baseline
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Fake", environment: .development,
                                              userRecordName: "Fake Attendance Conflict")
            let binding = PracticeSyncBinding(account: account, practiceID: source.practiceID,
                generation: .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: source.baseline))
            self.binding = binding
            foreignBinding = PracticeSyncBinding(account: account, practiceID: source.practiceID,
                generation: .init(number: 2, zone: .init(ownerName: account.userRecordName), baseline: source.baseline))
            let mac = try PracticeStore(url: directory.appending(path: "Mac.sqlite"), initialTimeZone: .gmt, now: Self.clock)
            let phone = try PracticeStore(url: directory.appending(path: "Phone.sqlite"), initialTimeZone: .gmt, now: Self.clock)
            let initial = PracticeSyncDownload(binding: binding, baseline: source.baseline, laterOperations: [])
            for store in [mac, phone] { try store.importInitialSyncDownload(initial) }
            let time = try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 600, zone: .gmt, duration: 60)
            visit = try mac.book(clientID: host.id, at: time)
            let creation = try #require(try mac.pendingBookingSyncOperations(for: binding).first)
            booking = creation
            try phone.applyReceivedBookingSyncOperations([creation], for: binding)
            try mac.applyReceivedBookingSyncOperations([creation], for: binding)
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        static func clock() -> Date { Date(timeIntervalSince1970: 1_798_560_000) }

        func reopenMac() throws -> PracticeStore {
            try PracticeStore(url: directory.appending(path: "Mac.sqlite"), initialTimeZone: .gmt, now: Self.clock)
        }

        func reopenPhone() throws -> PracticeStore {
            try PracticeStore(url: directory.appending(path: "Phone.sqlite"), initialTimeZone: .gmt, now: Self.clock)
        }

        func makePeer(withBooking: Bool = true) throws -> PracticeStore {
            let peer = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            try peer.importInitialSyncDownload(.init(binding: binding, baseline: baseline, laterOperations: []))
            if withBooking { try peer.applyReceivedBookingSyncOperations([booking], for: binding) }
            return peer
        }

        func authorConflictingOutcomes(mac: PracticeStore, phone: PracticeStore, noShowID: UUID = UUID())
            throws -> [PracticeSyncStoredOperation] {
            try mac.recordAttendance(.init(.noShow), appointmentID: visit.id, id: noShowID)
            try phone.recordAttendance(.init(.attended), appointmentID: visit.id)
            let noShow = try #require(try mac.pendingTypedSoloAttendanceSyncOperations(for: binding).first)
            let attended = try #require(try phone.pendingTypedSoloAttendanceSyncOperations(for: binding).first)
            return [noShow, attended]
        }

        func expectConflict(with receipts: [PracticeSyncStoredOperation], on store: PracticeStore) throws {
            let review = try store.attendanceReview(appointmentID: visit.id)
            #expect(review.headIDs == Set(receipts.map(\.operation.id)))
            #expect(review.decision == nil && review.hasLedgerConflict && !review.hasPendingOutcome)
            try expectOriginalEvidence(receipts, on: store)
        }

        func expectOriginalEvidence(_ receipts: [PracticeSyncStoredOperation], on store: PracticeStore) throws {
            try store.db.read { db in
                for receipt in receipts {
                    let record = try PracticeSoloAttendanceSyncWire.decode(receipt)
                    #expect(try PracticeBookingSync.variants(for: record.id, in: db) == [receipt])
                    #expect(try PracticeLedgerSyncWire.stored(record.id, in: db)?.payload == record.ledger.payload)
                    #expect(record.decision.quarterUnits == 0)
                }
            }
        }

        func resolution(from store: PracticeStore, selecting selected: UUID, with heads: Set<UUID>) throws -> PracticeSyncStoredOperation {
            let matches = try store.previewPendingLedgerSyncOperations(for: binding).filter { receipt in
                guard case .outcome(let fact) = try PracticeLedgerSyncWire.decode(receipt).entry.fact else { return false }
                return fact.predecessors == heads && fact.chosenOperationID == selected
            }
            #expect(matches.count == 1)
            return try #require(matches.first)
        }
    }
}
