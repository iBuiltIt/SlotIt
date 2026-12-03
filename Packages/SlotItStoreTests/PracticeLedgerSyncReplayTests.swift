import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeLedgerSyncReplayTests {
    @Test func deliveryWaitsForReceiptAndPreservesTheExactOptionalPayload() throws {
        let pair = try Fixture()
        let receiptID = try pair.purchase()
        let refundID = try pair.source.refundPurchase(receiptID, on: pair.date, sessions: 1, amount: 8_000)
        let receipt = try pair.pending(receiptID)
        let refund = try pair.pending(refundID)
        let original = try pair.source.db.read { try PracticeLedgerSyncWire.stored(receiptID, in: $0) }
        #expect(original?.payload == Data(receipt.operation.payloadJSON.utf8))
        let precision = "123456789012345678901234567890.123456789012345678901"
        let raw = String(receipt.operation.payloadJSON.dropLast()) + ",\"optionalAmount\":\(precision),\"optionalText\":\"e\\u0301\"}"
        let extended = pair.envelope(receipt.operation.id, raw: raw)

        try pair.peer.applyReceivedLegacyLedgerSyncOperations([refund, refund], for: pair.binding)
        #expect(try pair.peer.ledgerHistory().isEmpty)
        #expect(try pair.variants(refundID) == [refund])
        try pair.peer.applyReceivedLegacyLedgerSyncOperations([extended, refund, extended], for: pair.binding)
        #expect(try pair.peer.sessionBalance(for: pair.client.id) == .init(purchased: 4, refunded: 1, usedQuarterUnits: 0))
        #expect(try pair.peer.previewPendingLedgerSyncOperations(for: pair.binding).isEmpty)
        #expect(try pair.variants(receiptID) == [extended])
        let saved = try pair.peer.db.read { try PracticeLedgerSyncWire.stored(receiptID, in: $0) }
        #expect(saved?.payload == Data(raw.utf8))
        #expect(saved?.entry == original?.entry)
    }

    @Test func soloOutcomeWaitsForTheOrdinaryBookingAndItsLegacyCredit() throws {
        let pair = try Fixture()
        let receipt = try pair.purchase()
        let time = try AppointmentTime(civilDate: pair.date, minuteOfDay: 540, zone: .gmt, duration: 60)
        let booking = try pair.source.book(clientID: pair.client.id, at: time)
        let outcome = UUID()
        try pair.source.recordAttendance(.init(.attended), appointmentID: booking.id, id: outcome)
        let entry = try pair.pending(outcome)
        try pair.peer.applyReceivedLegacyLedgerSyncOperations([entry], for: pair.binding)
        #expect(try pair.peer.ledgerHistory().isEmpty)

        let bookingOps = try pair.source.pendingBookingSyncOperations(for: pair.binding)
        #expect(bookingOps.count == 1)
        try pair.peer.applyReceivedPracticeSyncOperations(bookingOps, for: pair.binding)
        try pair.peer.applyReceivedLegacyLedgerSyncOperations([], for: pair.binding)
        #expect(try pair.peer.ledgerHistory().isEmpty)

        try pair.peer.applyReceivedLegacyLedgerSyncOperations([pair.pending(receipt)], for: pair.binding)
        #expect(try pair.peer.attendanceReview(appointmentID: booking.id).decision?.kind == .attended)
        #expect(try pair.peer.sessionBalance(for: pair.client.id).usedQuarterUnits == 4)
        #expect(try pair.peer.previewPendingLedgerSyncOperations(for: pair.binding).isEmpty)
    }

    @Test func refundResolutionWaitsForEveryReviewedClaim() throws {
        let pair = try Fixture()
        let receipt = try pair.purchase()
        try pair.peer.applyReceivedLegacyLedgerSyncOperations([pair.pending(receipt)], for: pair.binding)
        let kept = try pair.source.refundPurchase(receipt, on: pair.date, sessions: 3, amount: 24_000)
        let setAside = try pair.peer.refundPurchase(receipt, on: pair.date, sessions: 3, amount: 21_000)
        let pendingPeerRefunds = try pair.peer.previewPendingLedgerSyncOperations(for: pair.binding)
        let remote = try #require(pendingPeerRefunds.first { $0.operation.id == setAside })
        try pair.source.applyReceivedLegacyLedgerSyncOperations([remote], for: pair.binding)
        let review = try pair.source.refundState(purchaseID: receipt)
        #expect(review.needsResolution && review.headIDs == [kept, setAside])
        try pair.source.resolveRefunds(purchaseID: receipt, expectedHeads: review.headIDs, keeping: [kept])
        let final = try pair.source.refundState(purchaseID: receipt)
        let resolutionID = try #require(final.headIDs.first)
        let resolution = try pair.pending(resolutionID)

        try pair.peer.applyReceivedLegacyLedgerSyncOperations([resolution, resolution], for: pair.binding)
        #expect(try Set(pair.peer.refundState(purchaseID: receipt).applied.keys) == [setAside])
        #expect(try pair.variants(resolutionID) == [resolution])
        try pair.peer.applyReceivedLegacyLedgerSyncOperations([resolution, pair.pending(kept)], for: pair.binding)
        #expect(try pair.peer.refundState(purchaseID: receipt) == final)
        #expect(try pair.peer.sessionBalance(for: pair.client.id).refunded == 3)
    }

    @Test func replayRejectsTheWrongAccountGenerationOrBaselineMarkerAtomically() throws {
        let pair = try Fixture()
        let receipt = try pair.pending(pair.purchase())
        let second = try pair.pending(pair.purchase())
        let foreign = PracticeSyncAccount(containerIdentifier: pair.binding.account.containerIdentifier,
                                          environment: .development, userRecordName: "AnotherFakeAccount")
        let foreignBinding = PracticeSyncBinding(account: foreign, practiceID: pair.binding.practiceID,
                                                 generation: pair.binding.generation)
        let nextGeneration = PracticeSyncGeneration(number: 2, zone: PracticeSyncZoneID(ownerName: pair.binding.account.userRecordName),
                                                    baseline: pair.baseline)
        let nextBinding = PracticeSyncBinding(account: pair.binding.account, practiceID: pair.binding.practiceID,
                                              generation: nextGeneration)
        let wrong = [
            PracticeSyncStoredOperation(operation: second.operation, address: foreignBinding.address(for: second.operation.id), isBaseline: false),
            PracticeSyncStoredOperation(operation: second.operation, address: nextBinding.address(for: second.operation.id), isBaseline: false),
            PracticeSyncStoredOperation(operation: second.operation, address: second.address, isBaseline: true),
        ]
        for entry in wrong {
            #expect(throws: PracticeSyncError.headChanged) {
                try pair.peer.applyReceivedLegacyLedgerSyncOperations([receipt, entry], for: pair.binding)
            }
            #expect(try pair.peer.ledgerHistory().isEmpty)
            #expect(try pair.variants(receipt.operation.id).isEmpty)
        }
        #expect(throws: PracticeSyncError.headChanged) {
            try pair.peer.applyReceivedLegacyLedgerSyncOperations(wrong, for: nextBinding)
        }
    }

    @Test func divergentPayloadsStayQuarantinedAndAnAmbiguousFactCannotStage() throws {
        let pair = try Fixture()
        let receiptID = try pair.purchase()
        let first = try pair.pending(receiptID)
        let refund = try pair.pending(pair.source.refundPurchase(receiptID, on: pair.date, sessions: 1, amount: 8_000))
        let divergent = pair.envelope(receiptID, raw: String(first.operation.payloadJSON.dropLast()) + ",\"future\":1}")
        try pair.peer.applyReceivedLegacyLedgerSyncOperations([refund, divergent, first, first], for: pair.binding)
        #expect(try pair.peer.ledgerHistory().isEmpty)
        #expect(Set(try pair.variants(receiptID).map(\.operation.payloadJSON)) == [first.operation.payloadJSON, divergent.operation.payloadJSON])
        #expect(try pair.peer.db.read { try PracticeBookingSync.isQuarantined(receiptID, in: $0) })

        let ambiguousRaw = first.operation.payloadJSON.replacingOccurrences(of: "\"purchase\":", with: "\"futureFact\":{},\"purchase\":")
        let ambiguous = pair.envelope(receiptID, raw: ambiguousRaw)
        #expect(throws: PracticeSyncImportError.unsupportedPayload) {
            try pair.peer.applyReceivedLegacyLedgerSyncOperations([ambiguous], for: pair.binding)
        }
        #expect(try pair.variants(receiptID).count == 2)
    }

    @Test func aLateCycleRollsBackAndBillingRemainsStaged() throws {
        let pair = try Fixture()
        let purchase = try pair.purchase()
        try pair.peer.applyReceivedLegacyLedgerSyncOperations([pair.pending(purchase)], for: pair.binding)
        let first = UUID(), second = UUID()
        let a = try pair.make(id: first, clientID: pair.client.id, fact: .refund(.init(
            purchaseID: purchase, date: pair.date, sessions: 1, amount: 0, predecessors: [second])))
        let b = try pair.make(id: second, clientID: pair.client.id, fact: .refund(.init(
            purchaseID: purchase, date: pair.date, sessions: 1, amount: 0, predecessors: [first])))
        let billing = try pair.make(id: UUID(), clientID: nil, fact: .billing(.init(change: .sessionPricing(.init()))))
        try pair.peer.applyReceivedLegacyLedgerSyncOperations([a, billing], for: pair.binding)
        #expect(try pair.peer.ledgerHistory().map(\.id) == [purchase])
        #expect(try pair.variants(billing.operation.id) == [billing])
        #expect(throws: PracticeSyncImportError.unsupportedPayload) {
            try pair.peer.applyReceivedLegacyLedgerSyncOperations([b], for: pair.binding)
        }
        #expect(try pair.variants(first) == [a])
        #expect(try pair.variants(second).isEmpty)
        #expect(try pair.peer.sessionBalance(for: pair.client.id).refunded == 0)
    }

    private struct Fixture {
        let date = "2026-11-25"
        let client: Client
        let source: PracticeStore
        let peer: PracticeStore
        let binding: PracticeSyncBinding
        let baseline: PracticeSyncBaseline

        init() throws {
            let seed = try PracticeStore(inMemoryWith: .gmt, now: Self.now)
            client = try seed.addClient(name: "Avery Example")
            let capture = try seed.captureInitialSyncSource()
            baseline = capture.baseline
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test", environment: .development,
                                              userRecordName: "FakeLedgerAccount")
            let generation = PracticeSyncGeneration(number: 1, zone: PracticeSyncZoneID(ownerName: account.userRecordName),
                                                    baseline: capture.baseline)
            let binding = PracticeSyncBinding(account: account, practiceID: capture.practiceID, generation: generation)
            self.binding = binding
            let contents = PracticeSyncZoneContents(manifest: PracticeSyncManifest(binding: binding), operations: capture.baseline.operations.map {
                PracticeSyncStoredOperation(operation: $0, address: binding.address(for: $0.id), isBaseline: true)
            })
            let source = try PracticeStore(inMemoryWith: .gmt, now: Self.now)
            let peer = try PracticeStore(inMemoryWith: .gmt, now: Self.now)
            try source.importInitialSyncBaseline(contents, for: binding)
            try peer.importInitialSyncBaseline(contents, for: binding)
            self.source = source
            self.peer = peer
        }

        private static func now() -> Date { Date(timeIntervalSince1970: 1_796_300_000) }

        func purchase() throws -> UUID {
            try source.recordPurchase(.init(date: date, sessions: 4, amount: 32_000), clientID: client.id)
        }

        func pending(_ id: UUID) throws -> PracticeSyncStoredOperation {
            try #require(source.previewPendingLedgerSyncOperations(for: binding).first { $0.operation.id == id })
        }

        func variants(_ id: UUID) throws -> [PracticeSyncStoredOperation] {
            try peer.db.read { try PracticeBookingSync.variants(for: id, in: $0) }
        }

        func make(id: UUID, clientID: UUID?, fact: LedgerEntry.Fact) throws -> PracticeSyncStoredOperation {
            let entry = LedgerEntry(id: id, clientID: clientID, recordedAt: Self.now(), fact: fact)
            return envelope(id, raw: String(decoding: try JSONEncoder().encode(entry), as: UTF8.self))
        }

        func envelope(_ id: UUID, raw: String) -> PracticeSyncStoredOperation {
            let operation = PracticeSyncOperation(id: id, recordType: PracticeLedgerSyncWire.recordType, payloadJSON: raw)
            return PracticeSyncStoredOperation(operation: operation, address: binding.address(for: id), isBaseline: false)
        }
    }
}
