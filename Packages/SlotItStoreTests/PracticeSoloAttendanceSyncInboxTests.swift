import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeSoloAttendanceSyncInboxTests {
    @Test(arguments: [AttendanceKind.attended, .noShow])
    func aFirstOutcomeWaitsAcrossReopenAndRetainsTheOriginalLedgerBytes(kind: AttendanceKind) throws {
        let fixture = try Fixture(noCharge: kind == .attended)
        let (visit, create) = try fixture.book()
        let entry = try fixture.record(kind, for: visit)
        var original = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)) as? [String: Any])
        original["fixtureField"] = "preserved"
        let bytes = try JSONSerialization.data(withJSONObject: original, options: [.sortedKeys])
        let receipt = try fixture.receipt(entry, create: create, ledgerBytes: bytes)

        do {
            let peer = try fixture.reopenPeer()
            try peer.applyReceivedFirstSoloAttendanceSyncOperations([receipt, receipt], for: fixture.binding)
            #expect(try peer.ledgerHistory().allSatisfy { $0.id != entry.id })
            #expect(try peer.appointments().isEmpty)
            #expect(try peer.db.read { try PracticeBookingSync.variants(for: entry.id, in: $0) } == [receipt])
        }

        let peer = try fixture.reopenPeer()
        let balances = try peer.sessionBalances()
        try fixture.deliver(create, to: peer)
        #expect(try peer.ledgerHistory().allSatisfy { $0.id != entry.id })
        try peer.applyReceivedFirstSoloAttendanceSyncOperations([], for: fixture.binding)
        try peer.applyReceivedFirstSoloAttendanceSyncOperations([receipt], for: fixture.binding)

        #expect(try peer.attendanceReview(appointmentID: visit.id).decision?.kind == kind)
        #expect(try peer.sessionBalances() == balances)
        #expect(try peer.ledgerHistory().filter { $0.id == entry.id } == [entry])
        #expect(try peer.db.read { try PracticeLedgerSyncWire.stored(entry.id, in: $0)?.payload } == bytes)
        #expect(try peer.db.read { try PracticeBookingSync.variants(for: entry.id, in: $0) } == [receipt])
        #expect(try peer.previewPendingLedgerSyncOperations(for: fixture.binding).isEmpty)
        #expect(try peer.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true).isEmpty)
    }

    enum DeliveryOrder: CaseIterable {
        case attendanceFirst, remoteMoveFirst, localMoveFirst
    }

    @Test(arguments: DeliveryOrder.allCases)
    func aProvenConcurrentMoveAndTheFirstOutcomeRemainVisible(order: DeliveryOrder) throws {
        let fixture = try Fixture()
        let (visit, create) = try fixture.book()
        let peer = try fixture.makePeer()
        try fixture.deliver(create, to: peer)
        let mover = order == .localMoveFirst ? peer : try fixture.makePeer()
        if order != .localMoveFirst { try fixture.deliver(create, to: mover) }
        let moved = try mover.move(appointmentID: visit.id, to: Fixture.time("2026-12-10"))
        let move = try #require(try mover.pendingBookingSyncOperations(for: fixture.binding).first)
        #expect(try PracticeBookingSyncWire.booking(move).observedOutcomeHeads == [])
        let outcome = try fixture.record(.noShow, for: visit)
        let receipt = try fixture.receipt(outcome, create: create)
        let before = try peer.sessionBalances()

        if order == .remoteMoveFirst { try fixture.deliver(move, to: peer) }
        try peer.applyReceivedFirstSoloAttendanceSyncOperations([receipt], for: fixture.binding)
        if order == .attendanceFirst { try fixture.deliver(move, to: peer) }

        let review = try #require(try peer.attendanceMoveReview(appointmentID: visit.id))
        #expect(review.bookingTime == moved.time)
        #expect(review.recordedAttendance.scheduled == visit.time)
        #expect(review.recordedAttendance.kind == .noShow)
        #expect(review.outcomeHeads == [outcome.id])
        #expect(review.competingMoveIDs == [move.operation.id])
        #expect(try peer.appointments() == [moved])
        #expect(try peer.sessionBalances() == before)
        #expect(throws: AttendanceError.outcomeNeedsReview) {
            try peer.recordAttendance(.init(.attended), appointmentID: visit.id)
        }
    }

    @Test func theFirstOutcomeReleasesAnEarlierReceivedMoveThatSawIt() throws {
        let fixture = try Fixture()
        let (visit, create) = try fixture.book()
        let peer = try fixture.makePeer()
        try fixture.deliver(create, to: peer)
        try fixture.source.acknowledgeVerifiedPracticeSyncOperations([create], for: fixture.binding, includesSessionNotes: false)

        let entry = try fixture.record(.noShow, for: visit, scoped: true)
        let receipt = try fixture.receipt(entry, create: create)
        let moved = try fixture.source.move(appointmentID: visit.id, to: Fixture.time("2026-12-10"))
        let move = try #require(try fixture.source.bookingHistory(appointmentID: visit.id).first { $0.kind == .move })
        let moveReceipt = try #require(try fixture.source.db.read { try PracticeBookingSync.pendingEntry(move.id, in: $0) })
        #expect(move.observedOutcomeHeads == [entry.id])
        #expect(try fixture.source.pendingBookingSyncOperations(for: fixture.binding).isEmpty)

        try fixture.deliver(moveReceipt, to: peer)
        #expect(try peer.appointments() == [visit])
        #expect(try peer.ledgerHistory().allSatisfy { $0.id != entry.id })
        #expect(try !peer.prepareBackupExport().data.isEmpty)

        try peer.applyReceivedFirstSoloAttendanceSyncOperations([receipt], for: fixture.binding)
        #expect(try peer.appointments() == [moved])
        #expect(try peer.ledgerHistory().contains(entry))
        #expect(try peer.attendanceMoveReview(appointmentID: visit.id) == nil)
        #expect(try peer.db.read { try PracticeBookingSync.variants(for: move.id, in: $0) } == [moveReceipt])
        #expect(try !peer.prepareBackupExport().data.isEmpty)
    }

    @Test func anUnconfirmedLocalCreateOrAMaterializedBookingAloneDoesNotCountAsOrdinaryProof() throws {
        let fixture = try Fixture()
        let (visit, create) = try fixture.book()
        let entry = fixture.entry(for: visit, createID: create.operation.id)
        let receipt = try fixture.receipt(entry, create: create)

        let source = fixture.source
        try source.applyReceivedFirstSoloAttendanceSyncOperations([receipt], for: fixture.binding)
        #expect(try source.ledgerHistory().allSatisfy { $0.id != entry.id })
        try source.acknowledgeVerifiedPracticeSyncOperations([create], for: fixture.binding, includesSessionNotes: false)
        try source.applyReceivedFirstSoloAttendanceSyncOperations([], for: fixture.binding)
        #expect(try source.ledgerHistory().contains(entry))

        let peer = try fixture.makePeer()
        try peer.replayBookingOperations([PracticeBookingSyncWire.booking(create)])
        try peer.applyReceivedFirstSoloAttendanceSyncOperations([receipt], for: fixture.binding)
        #expect(try peer.ledgerHistory().allSatisfy { $0.id != entry.id })
        try fixture.deliver(create, to: peer)
        try peer.applyReceivedFirstSoloAttendanceSyncOperations([], for: fixture.binding)
        #expect(try peer.ledgerHistory().contains(entry))
    }

    enum WrongProof: CaseIterable {
        case bytes, time, client, visit
    }

    @Test(arguments: WrongProof.allCases)
    func ordinaryProofMustMatchItsExactBytesAndVisit(wrong: WrongProof) throws {
        let fixture = try Fixture()
        let (visit, create) = try fixture.book()
        let proof = wrong == .bytes ? Fixture.variant(of: create) : create
        let peer = try fixture.makePeer()
        try fixture.deliver(proof, to: peer)
        let otherTime = try Fixture.time("2026-12-10")
        let entry = fixture.entry(for: visit, createID: create.operation.id,
                                  appointmentID: wrong == .visit ? UUID() : visit.id,
                                  clientID: wrong == .client ? UUID() : visit.client.id,
                                  scheduled: wrong == .time ? otherTime : visit.time)
        let receipt = try fixture.receipt(entry, create: create)
        #expect(throws: PracticeSyncImportError.unsupportedPayload) {
            try peer.applyReceivedFirstSoloAttendanceSyncOperations([receipt], for: fixture.binding)
        }
        #expect(try peer.ledgerHistory().allSatisfy { $0.id != entry.id })
        #expect(try peer.db.read { try PracticeBookingSync.variants(for: entry.id, in: $0) }.isEmpty)
    }

    @Test func anOutOfOrderMoveAndClientDependencyWaitForTheExactRoot() throws {
        let fixture = try Fixture()
        let peer = try fixture.makePeer()
        let newClient = try fixture.source.addClient(name: "Morgan Example")
        let profile = try #require(try fixture.source.pendingProfileSyncOperations(for: fixture.binding).first)
        try fixture.source.acknowledgeProfileSyncOperations([profile.address], for: fixture.binding)
        let (visit, create) = try fixture.book(client: newClient)
        let entry = fixture.entry(for: visit, createID: create.operation.id)
        let receipt = try fixture.receipt(entry, create: create)
        let moved = try fixture.source.move(appointmentID: visit.id, to: Fixture.time("2026-12-10"))
        let move = try #require(try fixture.source.pendingBookingSyncOperations(for: fixture.binding)
            .first { $0.operation.id != create.operation.id })
        try peer.applyReceivedFirstSoloAttendanceSyncOperations([receipt], for: fixture.binding)
        try fixture.deliver(move, to: peer)
        try fixture.deliver(create, to: peer)
        try peer.applyReceivedFirstSoloAttendanceSyncOperations([], for: fixture.binding)
        #expect(try peer.ledgerHistory().allSatisfy { $0.id != entry.id })

        try fixture.deliver(profile, to: peer)
        try peer.applyReceivedFirstSoloAttendanceSyncOperations([], for: fixture.binding)
        #expect(try peer.appointments() == [moved])
        #expect(try peer.attendanceMoveReview(appointmentID: visit.id)?.outcomeHeads == [entry.id])
    }

    @Test(arguments: [false, true])
    func aLegacyOrUnprovenDirectMoveKeepsTheReceiptStaged(legacy: Bool) throws {
        let fixture = try Fixture()
        let (visit, create) = try fixture.book()
        let peer = try fixture.makePeer()
        try fixture.deliver(create, to: peer)
        let move = BookingOperation(appointmentID: visit.id, clientID: visit.client.id, kind: .move,
            time: try Fixture.time("2026-12-10"), predecessors: [create.operation.id], recordedAt: Fixture.clock(),
            observedOutcomeHeads: legacy ? nil : [])
        if legacy {
            try fixture.deliver(PracticeBookingSyncWire.entry(for: move, binding: fixture.binding), to: peer)
        } else {
            try peer.replayBookingOperations([move])
        }
        let entry = fixture.entry(for: visit, createID: create.operation.id)
        let receipt = try fixture.receipt(entry, create: create)
        try peer.applyReceivedFirstSoloAttendanceSyncOperations([receipt], for: fixture.binding)
        #expect(try peer.ledgerHistory().allSatisfy { $0.id != entry.id })
        #expect(try peer.db.read { try PracticeBookingSync.variants(for: entry.id, in: $0) } == [receipt])
        if !legacy {
            try fixture.deliver(PracticeBookingSyncWire.entry(for: move, binding: fixture.binding), to: peer)
            try peer.applyReceivedFirstSoloAttendanceSyncOperations([], for: fixture.binding)
            #expect(try peer.attendanceMoveReview(appointmentID: visit.id)?.outcomeHeads == [entry.id])
        }
    }

    @Test func divergenceBeforeProjectionAndAPaidRivalPreserveEveryReceiptAndCharge() throws {
        let fixture = try Fixture()
        let (visit, create) = try fixture.book()
        let peer = try fixture.makePeer()
        try fixture.deliver(create, to: peer)
        let entry = fixture.entry(for: visit, createID: create.operation.id)
        let receipt = try fixture.receipt(entry, create: create)
        let variant = Fixture.variant(of: receipt)
        try peer.applyReceivedFirstSoloAttendanceSyncOperations([receipt, variant], for: fixture.binding)
        #expect(try peer.db.read { try PracticeBookingSync.variants(for: entry.id, in: $0) }.count == 2)
        #expect(try peer.db.read { try PracticeBookingSync.isQuarantined(entry.id, in: $0) })
        #expect(try peer.ledgerHistory().allSatisfy { $0.id != entry.id })

        let paidPeer = try fixture.makePeer()
        try fixture.deliver(create, to: paidPeer)
        try paidPeer.recordAttendance(.init(.attended), appointmentID: visit.id)
        let paid = try paidPeer.ledgerHistory()
        let balance = try paidPeer.sessionBalance(for: visit.client.id)
        #expect(balance.usedQuarterUnits == 4)
        try paidPeer.applyReceivedFirstSoloAttendanceSyncOperations([receipt], for: fixture.binding)
        #expect(try paidPeer.ledgerHistory() == paid)
        #expect(try paidPeer.sessionBalance(for: visit.client.id) == balance)
        #expect(try paidPeer.db.read { try PracticeBookingSync.variants(for: entry.id, in: $0) } == [receipt])
    }

    @Test func paidCorrectionForeignAndLegacyInputsStayOutsideTheClosedRoute() throws {
        let fixture = try Fixture()
        let (visit, create) = try fixture.book()
        let peer = try fixture.makePeer()
        try fixture.deliver(create, to: peer)
        let entry = fixture.entry(for: visit, createID: create.operation.id)
        let valid = try fixture.receipt(entry, create: create)

        let paid = fixture.entry(for: visit, createID: create.operation.id, kind: .attended)
        let paidWire = try fixture.receipt(paid, create: create)
        let correction = LedgerEntry(clientID: visit.client.id, recordedAt: Fixture.clock(),
            fact: .outcome(.init(appointmentID: visit.id, decision: nil, predecessors: [entry.id], note: "Fake correction")))
        let correctionWire = try fixture.receipt(correction, create: create)
        for unsupported in [paidWire, correctionWire] {
            #expect(throws: PracticeSyncImportError.unsupportedPayload) {
                try peer.applyReceivedFirstSoloAttendanceSyncOperations([valid, unsupported], for: fixture.binding)
            }
        }
        #expect(throws: PracticeSyncError.headChanged) {
            try peer.applyReceivedFirstSoloAttendanceSyncOperations([valid], for: fixture.nextBinding)
        }
        let foreign = PracticeSyncStoredOperation(operation: valid.operation,
            address: fixture.nextBinding.address(for: entry.id), isBaseline: false)
        #expect(throws: PracticeSyncError.headChanged) {
            try peer.applyReceivedFirstSoloAttendanceSyncOperations([foreign], for: fixture.binding)
        }
        #expect(throws: PracticeSyncImportError.unsupportedStream(PracticeSoloAttendanceSyncWire.recordType)) {
            try peer.applyReceivedLegacyLedgerSyncOperations([valid], for: fixture.binding)
        }
        #expect(throws: PracticeSyncImportError.unsupportedStream(PracticeSoloAttendanceSyncWire.recordType)) {
            try peer.applyReceivedPracticeSyncOperations([valid], for: fixture.binding)
        }
        #expect(try peer.ledgerHistory().allSatisfy { $0.id != entry.id })
        #expect(try peer.db.read { try PracticeBookingSync.variants(for: entry.id, in: $0) }.isEmpty)
    }

    @Test func aFailedLedgerInsertRollsBackItsReceiptAndAllowsAnExactRetry() throws {
        let fixture = try Fixture()
        let (visit, create) = try fixture.book()
        let peer = try fixture.makePeer()
        try fixture.deliver(create, to: peer)
        let entry = fixture.entry(for: visit, createID: create.operation.id)
        let receipt = try fixture.receipt(entry, create: create)
        try peer.db.write { try $0.execute(sql: """
            CREATE TRIGGER interrupt_first_attendance BEFORE INSERT ON ledger_op
            BEGIN SELECT RAISE(ABORT, 'fake interruption'); END
            """) }
        #expect(throws: DatabaseError.self) {
            try peer.applyReceivedFirstSoloAttendanceSyncOperations([receipt], for: fixture.binding)
        }
        #expect(try peer.ledgerHistory().allSatisfy { $0.id != entry.id })
        #expect(try peer.db.read { try PracticeBookingSync.variants(for: entry.id, in: $0) }.isEmpty)
        try peer.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_first_attendance") }
        try peer.applyReceivedFirstSoloAttendanceSyncOperations([receipt], for: fixture.binding)
        #expect(try peer.ledgerHistory().contains(entry))
    }

    private final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let client: Client
        let binding: PracticeSyncBinding
        let nextBinding: PracticeSyncBinding
        let baseline: PracticeSyncBaseline
        let source: PracticeStore

        init(noCharge: Bool = false) throws {
            let seed = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            client = try seed.addClientProfile(name: "Taylor Example", details: .init(noCharge: noCharge ? true : nil)).client
            try seed.recordPurchase(.init(date: "2026-12-01", sessions: 2, amount: 15000), clientID: client.id)
            let captured = try seed.captureInitialSyncSource()
            baseline = captured.baseline
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Fake", environment: .development,
                                              userRecordName: "FakeAttendanceOwner")
            binding = PracticeSyncBinding(account: account, practiceID: captured.practiceID,
                generation: .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: baseline))
            nextBinding = PracticeSyncBinding(account: account, practiceID: captured.practiceID,
                generation: .init(number: 2, zone: .init(ownerName: account.userRecordName), baseline: baseline))
            source = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            try source.importInitialSyncDownload(.init(binding: binding, baseline: baseline, laterOperations: []))
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        static func clock() -> Date { Date(timeIntervalSince1970: 1_798_560_000) }

        static func time(_ date: String) throws -> AppointmentTime {
            try AppointmentTime(civilDate: date, minuteOfDay: 540, zone: .gmt, duration: 60)
        }

        func makePeer() throws -> PracticeStore {
            let peer = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            try peer.importInitialSyncDownload(.init(binding: binding, baseline: baseline, laterOperations: []))
            return peer
        }

        func reopenPeer() throws -> PracticeStore {
            let file = directory.appending(path: "Peer.sqlite")
            let exists = FileManager.default.fileExists(atPath: file.path)
            let peer = try PracticeStore(url: file, initialTimeZone: .gmt, now: Self.clock)
            if !exists { try peer.importInitialSyncDownload(.init(binding: binding, baseline: baseline, laterOperations: [])) }
            return peer
        }

        func book(client otherClient: Client? = nil) throws -> (Appointment, PracticeSyncStoredOperation) {
            let visit = try source.book(clientID: (otherClient ?? client).id, at: Self.time("2026-12-03"))
            let receipt = try #require(try source.pendingBookingSyncOperations(for: binding).first)
            return (visit, receipt)
        }

        func deliver(_ receipt: PracticeSyncStoredOperation, to peer: PracticeStore) throws {
            try peer.applyReceivedPracticeSyncOperations([receipt], for: binding)
        }

        func record(_ kind: AttendanceKind, for visit: Appointment, scoped: Bool = false) throws -> LedgerEntry {
            let id = UUID()
            try source.recordAttendance(.init(kind), appointmentID: visit.id, soloAttendanceTrialBinding: scoped ? binding : nil, id: id)
            return try #require(try source.ledgerHistory().first { $0.id == id })
        }

        func entry(for visit: Appointment, createID: UUID, appointmentID: UUID? = nil, clientID: UUID? = nil,
                   scheduled: AppointmentTime? = nil, kind: AttendanceKind = .noShow) -> LedgerEntry {
            let decision = AttendanceDecision(input: .init(kind), scheduled: scheduled ?? visit.time, regularValue: 0,
                                              guestValue: 0, guestUsage: .none, policyRevision: nil)
            let outcome = OutcomeOperation(appointmentID: appointmentID ?? visit.id, decision: decision,
                                           observedBookingHeads: [createID])
            return LedgerEntry(clientID: clientID ?? visit.client.id, recordedAt: Self.clock(), fact: .outcome(outcome))
        }

        func receipt(_ entry: LedgerEntry, create: PracticeSyncStoredOperation, ledgerBytes: Data? = nil)
            throws -> PracticeSyncStoredOperation {
            let bytes = try ledgerBytes ?? JSONEncoder().encode(entry)
            let proof = PracticeSoloAttendanceSyncWire.Payload(bookingCreateID: create.operation.id,
                bookingCreateDigest: PracticeSoloAttendanceSyncWire.bookingCreateDigest(create),
                ledgerPayload: String(decoding: bytes, as: UTF8.self))
            let operation = PracticeSyncOperation(id: entry.id, recordType: PracticeSoloAttendanceSyncWire.recordType,
                payloadJSON: String(decoding: try JSONEncoder().encode(proof), as: UTF8.self))
            return .init(operation: operation, address: binding.address(for: entry.id), isBaseline: false)
        }

        static func variant(of receipt: PracticeSyncStoredOperation) -> PracticeSyncStoredOperation {
            .init(operation: .init(id: receipt.operation.id, recordType: receipt.operation.recordType,
                                   payloadJSON: receipt.operation.payloadJSON + "\n"),
                  address: receipt.address, isBaseline: receipt.isBaseline)
        }
    }
}
