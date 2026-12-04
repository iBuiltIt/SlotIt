import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeSoloPrepaidAttendanceSyncWireTests {
    @Test func aNormalFirstPaidResultKeepsExactBytesAndWaitsForAnAcknowledgedBooking() throws {
        let fixture = try Fixture()
        let visit = try fixture.author.book(clientID: fixture.clientID, at: Self.time(540))
        let booking = try #require(try fixture.author.pendingBookingSyncOperations(for: fixture.binding).first)
        let id = UUID()
        try fixture.author.recordAttendance(.init(.attended), appointmentID: visit.id, id: id)
        let raw = try fixture.raw(id, in: fixture.author)
        let body = try #require(String(data: raw.payload, encoding: .utf8))
        let optionalField = String(body.dropLast()) + ",\"futureAttendanceDetail\":{\"version\":2}}"
        let receipt = try fixture.envelope(id, Data(optionalField.utf8), booking: booking)
        let record = try PracticeSoloPrepaidAttendanceSyncWire.decode(receipt)
        #expect(record.ledger.payload == Data(optionalField.utf8))
        #expect(record.ledger.entry == raw.entry)
        #expect(record.decision.packagePayment == .prepaid(fixture.purchaseID))
        #expect(record.decision.quarterUnits == 4)
        #expect(record.decision.legacyQuarterUnits == 0)

        func withOptionalField(_ value: String) -> PracticeSyncStoredOperation {
            let wrapper = String(receipt.operation.payloadJSON.dropLast()) + ",\"futureReceiptDetail\":\"" + value + "\"}"
            let operation = PracticeSyncOperation(id: id, recordType: receipt.operation.recordType, payloadJSON: wrapper)
            return .init(operation: operation, address: receipt.address, isBaseline: false)
        }
        let composed = withOptionalField("caf\u{00E9}")
        let decomposed = withOptionalField("cafe\u{0301}")
        #expect(composed.operation.payloadJSON == decomposed.operation.payloadJSON)
        #expect(composed != decomposed)
        #expect(try PracticeSoloPrepaidAttendanceSyncWire.decode(decomposed).ledger.payload == record.ledger.payload)

        let peer = try fixture.openPeer()
        #expect(try !fixture.hasDependencies(receipt, in: fixture.author))
        #expect(try !fixture.hasDependencies(receipt, in: peer))
        try fixture.author.applyReceivedPracticeSyncOperations([booking], for: fixture.binding)
        try peer.applyReceivedPracticeSyncOperations([booking], for: fixture.binding)
        #expect(try fixture.hasDependencies(receipt, in: fixture.author))
        #expect(try fixture.hasDependencies(receipt, in: peer))
        #expect(try peer.attendanceReview(appointmentID: visit.id).decision == nil)
        #expect(try fixture.author.previewPendingLedgerSyncOperations(for: fixture.binding).first?.operation.recordType
                == PracticeLedgerSyncWire.recordType)
        #expect(try fixture.author.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true,
                                                                includesSoloAttendanceChoices: true).isEmpty)
    }

    @Test func wrongBindingOrDigestCannotUseTheBaselinedPurchase() throws {
        let fixture = try Fixture()
        let visit = try fixture.author.book(clientID: fixture.clientID, at: Self.time(540))
        let booking = try #require(try fixture.author.pendingBookingSyncOperations(for: fixture.binding).first)
        try fixture.author.applyReceivedPracticeSyncOperations([booking], for: fixture.binding)
        let id = UUID()
        try fixture.author.recordAttendance(.init(.attended), appointmentID: visit.id, id: id)
        let raw = try fixture.raw(id, in: fixture.author)
        let receipt = try fixture.envelope(id, raw.payload, booking: booking)
        let decoded = try PracticeSoloPrepaidAttendanceSyncWire.decode(receipt)
        func variant(bookingDigest: String, purchaseDigest: String) throws -> PracticeSyncStoredOperation {
            let payload = PracticeSoloPrepaidAttendanceSyncWire.Payload(bookingCreateID: decoded.proof.bookingCreateID,
                bookingCreateDigest: bookingDigest, purchaseID: decoded.proof.purchaseID,
                purchaseDigest: purchaseDigest, ledgerPayload: decoded.proof.ledgerPayload)
            let operation = PracticeSyncOperation(id: id, recordType: receipt.operation.recordType,
                payloadJSON: String(decoding: try JSONEncoder().encode(payload), as: UTF8.self))
            return .init(operation: operation, address: receipt.address, isBaseline: false)
        }
        let incorrect = String(repeating: "0", count: 64)
        #expect(try !fixture.hasDependencies(variant(bookingDigest: incorrect, purchaseDigest: decoded.proof.purchaseDigest),
                                             in: fixture.author))
        #expect(try !fixture.hasDependencies(variant(bookingDigest: decoded.proof.bookingCreateDigest, purchaseDigest: incorrect),
                                             in: fixture.author))
        #expect(throws: PracticeSyncImportError.unsupportedPayload) {
            try PracticeSoloPrepaidAttendanceSyncWire.decode(variant(bookingDigest: "invalid", purchaseDigest: incorrect))
        }
        let legacy = PracticeLedgerSyncWire.envelope(raw, for: fixture.binding)
        #expect(throws: PracticeSyncImportError.unsupportedStream(PracticeLedgerSyncWire.recordType)) {
            try PracticeSoloPrepaidAttendanceSyncWire.decode(legacy)
        }
        let oldGeneration = PracticeSyncGeneration(number: 2, zone: fixture.binding.generation.zone, baseline: fixture.baseline)
        let other = PracticeSyncBinding(account: fixture.binding.account, practiceID: fixture.binding.practiceID,
                                        generation: oldGeneration)
        #expect(throws: PracticeSyncError.headChanged) { try fixture.hasDependencies(receipt, in: fixture.author, binding: other) }

        let peer = try fixture.openPeer()
        try peer.applyReceivedPracticeSyncOperations([booking], for: fixture.binding)
        _ = try peer.move(appointmentID: visit.id, to: Self.time(660))
        #expect(try !fixture.hasDependencies(receipt, in: peer))

        try fixture.author.db.write { db in
            try db.execute(sql: "UPDATE practice_sync_state SET direct_prepaid_baseline_membership = NULL WHERE id = 1")
        }
        #expect(try !fixture.hasDependencies(receipt, in: fixture.author))
    }

    @Test func dependencyProofDoesNotSelectBetweenTwoExactFirstClaims() throws {
        let fixture = try Fixture()
        let secondAuthor = try fixture.openPeer()
        let firstVisit = try fixture.author.book(clientID: fixture.clientID, at: Self.time(540))
        let secondVisit = try fixture.author.book(clientID: fixture.clientID, at: Self.time(660))
        let bookings = try fixture.author.pendingBookingSyncOperations(for: fixture.binding)
        let creates = Dictionary(uniqueKeysWithValues: try bookings.map { (try PracticeBookingSyncWire.booking($0).appointmentID, $0) })
        for store in [fixture.author, secondAuthor] {
            try store.applyReceivedPracticeSyncOperations(bookings, for: fixture.binding)
        }
        let first = UUID(), second = UUID()
        try fixture.author.recordAttendance(.init(.attended), appointmentID: firstVisit.id, id: first)
        try secondAuthor.recordAttendance(.init(.attended), appointmentID: secondVisit.id, id: second)
        let firstClaim = try fixture.envelope(first, fixture.raw(first, in: fixture.author).payload,
                                              booking: #require(creates[firstVisit.id]))
        let secondClaim = try fixture.envelope(second, fixture.raw(second, in: secondAuthor).payload,
                                               booking: #require(creates[secondVisit.id]))
        for (store, recorded, unreceived) in [(fixture.author, firstVisit, secondVisit), (secondAuthor, secondVisit, firstVisit)] {
            let before = try store.ledgerHistory()
            #expect(try fixture.hasDependencies(firstClaim, in: store))
            #expect(try fixture.hasDependencies(secondClaim, in: store))
            #expect(try store.ledgerHistory() == before)
            #expect(try store.attendanceReview(appointmentID: recorded.id).decision?.packagePayment == .prepaid(fixture.purchaseID))
            #expect(try store.attendanceReview(appointmentID: unreceived.id).decision == nil)
            #expect(try store.soloPackageBalances()[fixture.clientID]?[fixture.package] == 0)
        }
    }

    struct Fixture {
        let author: PracticeStore
        let clientID: UUID
        let binding: PracticeSyncBinding
        let baseline: PracticeSyncBaseline
        let purchaseID: UUID
        let package = GroupPackage(duration: 60, people: 1)

        init(sessions: Int = 1) throws {
            let seed = try PracticeStore(inMemoryWith: .gmt, now: PracticeSoloPrepaidAttendanceSyncWireTests.clock)
            let client = try seed.addClient(name: "Robin Example")
            clientID = client.id
            let plan = SessionPricing.Plan(name: "Example Rates", prices: [.init(duration: 60, people: 1, cents: 8_800)])
            try seed.saveSessionPricing(.init(durations: [60], plans: [plan]), expectedRevisionID: nil)
            let quote = try #require(try seed.packagePurchaseOffer(for: .personal(client.id))
                .quote(package, sessions: sessions, date: "2026-11-29", planID: plan.id))
            purchaseID = UUID()
            try seed.recordPackagePurchase(quote, for: .personal(client.id), id: purchaseID)
            let source = try seed.captureInitialSyncSource()
            baseline = source.baseline
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test", environment: .development,
                                              userRecordName: "FakePaidAttendanceOwner")
            binding = PracticeSyncBinding(account: account, practiceID: source.practiceID,
                generation: .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: source.baseline))
            author = try PracticeStore(inMemoryWith: .gmt, now: PracticeSoloPrepaidAttendanceSyncWireTests.clock)
            try author.importInitialSyncDownload(.init(binding: binding, baseline: baseline, laterOperations: []))
        }

        func openPeer(at file: URL? = nil) throws -> PracticeStore {
            let peer = try file.map { try PracticeStore(url: $0, initialTimeZone: .gmt, now: PracticeSoloPrepaidAttendanceSyncWireTests.clock) }
                ?? PracticeStore(inMemoryWith: .gmt, now: PracticeSoloPrepaidAttendanceSyncWireTests.clock)
            try peer.importInitialSyncDownload(.init(binding: binding, baseline: baseline, laterOperations: []))
            return peer
        }

        func raw(_ id: UUID, in store: PracticeStore) throws -> PracticeLedgerSyncWire.Record {
            try store.db.read { db in try #require(try PracticeLedgerSyncWire.stored(id, in: db)) }
        }

        func envelope(_ id: UUID, _ payload: Data, booking: PracticeSyncStoredOperation) throws -> PracticeSyncStoredOperation {
            try PracticeSoloPrepaidAttendanceSyncWire.envelope(id: id, ledgerPayload: payload, bookingCreate: booking,
                                                               purchase: raw(purchaseID, in: author), for: binding)
        }

        func hasDependencies(_ receipt: PracticeSyncStoredOperation, in store: PracticeStore,
                             binding other: PracticeSyncBinding? = nil) throws -> Bool {
            try store.db.read { db in
                try PracticeSoloPrepaidAttendanceSyncWire.hasExactDependencies(receipt, for: other ?? binding, in: store, db: db)
            }
        }
    }

    static func clock() -> Date { Date(timeIntervalSince1970: 1_798_560_000) }
    static func time(_ minute: Int) throws -> AppointmentTime {
        try .init(civilDate: "2026-12-03", minuteOfDay: minute, zone: .gmt, duration: 60)
    }
}
