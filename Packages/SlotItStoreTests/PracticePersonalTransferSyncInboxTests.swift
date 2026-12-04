import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticePersonalTransferSyncInboxTests {
    @Test func theExactTransferWaitsAcrossReopenAndDoesNotChangeThePayment() throws {
        let fixture = try Fixture(sessions: 2)
        let original = try fixture.transfer()
        let raw = try PracticePersonalTransferSyncWire.decode(original).ledger.payload
        let transfer = fixture.variant(of: original,
            payload: String(original.operation.payloadJSON.dropLast()) + ",\"fixtureField\":[1.54841308,true]}")
        let file = fixture.directory.appending(path: "Receiver.sqlite")
        let receiver = try fixture.peer(at: file)
        let binding = fixture.binding, id = transfer.operation.id
        #expect(try receiver.applyReceivedPersonalTransferSyncOperations([transfer, transfer], for: binding) == [id: .waitingForEvidence])
        #expect(throws: PracticePersonalTransferSyncReplayError.portableEvidenceRequired) { try receiver.captureInitialSyncSource() }

        let cold = try PracticeStore(url: file, initialTimeZone: .gmt, now: Fixture.clock)
        try fixture.deliver([fixture.purchase, fixture.sourceRoot], to: cold)
        #expect(try cold.applyReceivedPersonalTransferSyncOperations([], for: binding) == [id: .waitingForEvidence])
        try fixture.deliver([fixture.recipientRoot], to: cold)
        let before = try cold.db.read { try cold.ledgerSnapshot($0).payments() }
        try cold.db.write { db in
            try db.execute(sql: """
                CREATE TRIGGER interrupt_personal_transfer BEFORE INSERT ON ledger_op
                BEGIN SELECT RAISE(ABORT, 'fake interrupted transfer'); END;
                """)
        }
        #expect(throws: DatabaseError.self) { try cold.applyReceivedPersonalTransferSyncOperations([], for: binding) }
        #expect(try cold.db.read { try PracticeLedgerSyncWire.stored(id, in: $0) == nil })
        #expect(try cold.db.read { try PracticeBookingSync.variants(for: id, in: $0) } == [transfer])
        try cold.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_personal_transfer") }
        #expect(try cold.applyReceivedPersonalTransferSyncOperations([], for: binding) == [id: .applied])
        #expect(try cold.applyReceivedPersonalTransferSyncOperations([transfer], for: binding) == [id: .applied])
        #expect(try cold.soloPackages(clientID: fixture.source.id).balances[fixture.package] == 1)
        #expect(try cold.soloPackages(clientID: fixture.recipient.id).balances[fixture.package] == 1)
        #expect(try cold.db.read { try cold.ledgerSnapshot($0).payments() } == before)
        #expect(try cold.db.read { try PracticeLedgerSyncWire.stored(id, in: $0)?.payload } == raw)
        #expect(try cold.db.read { try PracticeBookingSync.variants(for: id, in: $0) } == [transfer])
        #expect(try cold.ledgerHistory().filter { $0.id == id }.count == 1)
        #expect(try cold.pendingPracticeSyncOperations(for: binding, includesClientProfiles: true,
                                                      includesFirstSoloPrepaidAttendance: true).isEmpty)
        #expect(throws: PracticePersonalTransferSyncReplayError.portableEvidenceRequired) { try cold.prepareBackupExport() }

        let wrongZone = fixture.variant(of: transfer, payload: transfer.operation.payloadJSON,
            address: fixture.foreignBinding.address(for: id))
        #expect(throws: PracticeSyncError.headChanged) {
            try cold.applyReceivedPersonalTransferSyncOperations([wrongZone], for: binding)
        }
        let rival = fixture.variant(of: transfer, payload: transfer.operation.payloadJSON + "\n")
        #expect(try cold.applyReceivedPersonalTransferSyncOperations([rival], for: binding) == [id: .quarantined])
        #expect(try Set(cold.db.read { try PracticeBookingSync.variants(for: id, in: $0) }.map(\.operation.payloadJSON)) ==
                [transfer.operation.payloadJSON, rival.operation.payloadJSON])
        #expect(try cold.db.read { try PracticeLedgerSyncWire.stored(id, in: $0)?.payload } == raw)
    }

    @Test(arguments: [false, true])
    func twoStagedClaimsOnTheLastSessionBothWaitForReview(transferFirst: Bool) throws {
        let fixture = try Fixture()
        let transfer = try fixture.transfer()
        let bookingAndClaim = try fixture.paidClaim()
        let peer = try fixture.peer()
        try fixture.deliver([fixture.sourceRoot, fixture.recipientRoot, bookingAndClaim.booking], to: peer)
        if transferFirst {
            try peer.applyReceivedPersonalTransferSyncOperations([transfer], for: fixture.binding)
            try peer.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([bookingAndClaim.claim], for: fixture.binding)
        } else {
            try peer.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([bookingAndClaim.claim], for: fixture.binding)
            try peer.applyReceivedPersonalTransferSyncOperations([transfer], for: fixture.binding)
        }
        try fixture.deliver([fixture.purchase], to: peer)
        #expect(try peer.applyReceivedPersonalTransferSyncOperations([], for: fixture.binding) == [transfer.operation.id: .needsReview])
        for receipt in [transfer, bookingAndClaim.claim] {
            #expect(try peer.db.read { try PracticeBookingSync.variants(for: receipt.operation.id, in: $0) } == [receipt])
            #expect(try peer.db.read { try PracticeLedgerSyncWire.stored(receipt.operation.id, in: $0) == nil })
        }
        #expect(try peer.soloPackages(clientID: fixture.source.id).balances[fixture.package] == 1)
        #expect(try peer.soloPackages(clientID: fixture.recipient.id).balances[fixture.package, default: 0] == 0)
        #expect(throws: PracticeBackupError.attendanceChangesHeld) { try peer.prepareBackupExport() }
    }

    @Test(arguments: [false, true])
    func aLateRivalLeavesTheAppliedAccountingAndBothOriginalReceipts(transferFirst: Bool) throws {
        let fixture = try Fixture()
        let transfer = try fixture.transfer()
        let bookingAndClaim = try fixture.paidClaim()
        let peer = try fixture.peer()
        try fixture.deliver([fixture.sourceRoot, fixture.recipientRoot, fixture.purchase, bookingAndClaim.booking], to: peer)
        if transferFirst {
            #expect(try peer.applyReceivedPersonalTransferSyncOperations([transfer], for: fixture.binding) == [transfer.operation.id: .applied])
            try peer.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([bookingAndClaim.claim], for: fixture.binding)
        } else {
            try peer.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([bookingAndClaim.claim], for: fixture.binding)
            #expect(try peer.applyReceivedPersonalTransferSyncOperations([transfer], for: fixture.binding) == [transfer.operation.id: .needsReview])
        }
        let first = transferFirst ? transfer : bookingAndClaim.claim
        let late = transferFirst ? bookingAndClaim.claim : transfer
        #expect(try peer.db.read { try PracticeLedgerSyncWire.stored(first.operation.id, in: $0) != nil })
        #expect(try peer.db.read { try PracticeLedgerSyncWire.stored(late.operation.id, in: $0) == nil })
        for receipt in [first, late] {
            #expect(try peer.db.read { try PracticeBookingSync.variants(for: receipt.operation.id, in: $0) } == [receipt])
        }
        #expect(try peer.soloPackages(clientID: fixture.source.id).balances[fixture.package, default: 0] == 0)
        #expect(try peer.soloPackages(clientID: fixture.recipient.id).balances[fixture.package, default: 0] == (transferFirst ? 1 : 0))
    }

    private final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let package: GroupPackage
        let binding: PracticeSyncBinding
        let baseline: PracticeSyncBaseline
        let source: Client
        let recipient: Client
        let sourceRoot: PracticeSyncStoredOperation
        let recipientRoot: PracticeSyncStoredOperation
        let purchase: PracticeSyncStoredOperation
        let author: PracticeStore
        let sessions: Int

        init(sessions: Int = 1) throws {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            self.sessions = sessions
            let package = GroupPackage(duration: 60, people: 1)
            self.package = package
            let seed = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            let plan = SessionPricing.Plan(name: "Example", prices: [.init(duration: 60, people: 1, cents: 8_800)])
            try seed.saveSessionPricing(.init(durations: [60], plans: [plan]), expectedRevisionID: nil)
            let source = try seed.captureInitialSyncSource()
            let baseline = source.baseline
            self.baseline = baseline
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Fake", environment: .development,
                                              userRecordName: "Fake Transfer Trial")
            let binding = PracticeSyncBinding(account: account, practiceID: source.practiceID,
                generation: .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: baseline))
            self.binding = binding
            let author = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            self.author = author
            try author.importInitialSyncDownload(.init(binding: binding, baseline: baseline, laterOperations: []))
            let sourceProfile = try author.addClientProfile(name: "Jamie Example")
            let recipientProfile = try author.addClientProfile(name: "Morgan Example")
            self.source = sourceProfile.client
            self.recipient = recipientProfile.client
            let profiles = try author.pendingProfileSyncOperations(for: binding)
            sourceRoot = try #require(profiles.first { $0.operation.id == sourceProfile.revisionID })
            recipientRoot = try #require(profiles.first { $0.operation.id == recipientProfile.revisionID })
            try author.acknowledgeVerifiedPracticeSyncOperations(profiles, for: binding, includesSessionNotes: false)
            let purchaseID = UUID()
            let offer = try author.packagePurchaseOffer(for: .personal(sourceProfile.client.id))
            let quote = try #require(offer.quote(package, sessions: sessions, date: "2026-12-01", planID: plan.id))
            #expect(try author.recordPackagePurchase(quote, for: .personal(sourceProfile.client.id), id: purchaseID) == .recorded)
            let purchase = try #require(try author.pendingPracticeSyncOperations(for: binding, includesClientProfiles: false,
                includesFirstSoloPrepaidAttendance: true).first { $0.operation.id == purchaseID })
            self.purchase = purchase
            try author.acknowledgeVerifiedPracticeSyncOperations([purchase], for: binding, includesSessionNotes: false,
                                                                 includesFirstSoloPrepaidAttendance: true)
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        static func clock() -> Date { Date(timeIntervalSince1970: 1_798_560_000) }

        var foreignBinding: PracticeSyncBinding {
            PracticeSyncBinding(account: binding.account, practiceID: binding.practiceID,
                generation: .init(number: 2, zone: .init(ownerName: binding.account.userRecordName), baseline: baseline))
        }

        func peer(at file: URL? = nil) throws -> PracticeStore {
            let store = try file.map { try PracticeStore(url: $0, initialTimeZone: .gmt, now: Self.clock) }
                ?? PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            try store.importInitialSyncDownload(.init(binding: binding, baseline: baseline, laterOperations: []))
            return store
        }

        func deliver(_ records: [PracticeSyncStoredOperation], to store: PracticeStore) throws {
            try store.applyReceivedPracticeSyncOperations(records, for: binding, includesFirstSoloPrepaidAttendance: true)
        }

        func transfer() throws -> PracticeSyncStoredOperation {
            let id = UUID()
            try author.movePackageCredit(from: .personal(source.id), to: recipient.id, package: package, sessions: 1,
                                         expectedBalance: sessions, id: id)
            let raw = try #require(try author.db.read { try PracticeLedgerSyncWire.stored(id, in: $0) })
            return try PracticePersonalTransferSyncWire.envelope(raw, purchase: PracticeLedgerSyncWire.decode(purchase),
                                                                  source: sourceRoot, recipient: recipientRoot, for: binding)
        }

        func paidClaim() throws -> (booking: PracticeSyncStoredOperation, claim: PracticeSyncStoredOperation) {
            let recorder = try peer()
            try deliver([sourceRoot, recipientRoot, purchase], to: recorder)
            let visit = try recorder.book(clientID: source.id,
                at: .init(civilDate: "2026-12-03", minuteOfDay: 540, zone: .gmt, duration: 60))
            let booking = try #require(try recorder.pendingBookingSyncOperations(for: binding).first)
            try recorder.acknowledgeVerifiedPracticeSyncOperations([booking], for: binding, includesSessionNotes: false)
            let decision = try #require(try recorder.previewAttendance(.init(.attended), appointmentID: visit.id).proposed)
            _ = try recorder.recordFirstSoloPrepaidAttendance(appointmentID: visit.id, expectedBookingCreateID: booking.operation.id,
                                                               expectedDecision: decision, binding: binding, id: UUID())
            let claim = try #require(try recorder.pendingFirstSoloPrepaidAttendance(for: binding).first)
            return (booking, claim)
        }

        func variant(of receipt: PracticeSyncStoredOperation, payload: String,
                     address: PracticeSyncRecordAddress? = nil) -> PracticeSyncStoredOperation {
            PracticeSyncStoredOperation(operation: .init(id: receipt.operation.id, recordType: receipt.operation.recordType,
                                                         payloadJSON: payload), address: address ?? receipt.address, isBaseline: false)
        }
    }
}
