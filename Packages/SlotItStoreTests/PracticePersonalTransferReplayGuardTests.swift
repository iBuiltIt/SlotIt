import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticePersonalTransferReplayGuardTests {
    @Test func anEarlierCompetingTransferCannotDisplaceAPaidRecipientVisit() throws {
        let fixture = try Fixture()
        let purchase = try fixture.purchase()
        let original = try fixture.move(to: fixture.recipient, funding: purchase, date: "2026-11-29")
        let competing = try fixture.move(to: fixture.competitor, funding: purchase, date: "2026-11-28")
        try fixture.store.replayLedgerEntries([original])
        let time = try AppointmentTime(civilDate: "2026-11-30", minuteOfDay: 540, zone: .gmt, duration: 60)
        let visit = try fixture.store.book(clientID: fixture.recipient.id, at: time)
        try fixture.store.recordAttendance(.init(.attended), appointmentID: visit.id)
        let payment = try fixture.store.attendanceReview(appointmentID: visit.id)
        #expect(payment.decision?.packagePayment == .prepaid(original.id))

        let history = try fixture.store.ledgerHistory()
        let outbox = try fixture.outboxIDs()
        #expect(try fixture.store.assessPersonalTransferReplay(competing) == .wouldDisplaceRecordedUse)
        #expect(try fixture.store.assessPersonalTransferReplay(competing) == .wouldDisplaceRecordedUse)
        #expect(try fixture.store.attendanceReview(appointmentID: visit.id) == payment)
        #expect(try fixture.remaining(fixture.source) == 0)
        #expect(try fixture.remaining(fixture.recipient) == 0)
        #expect(try fixture.remaining(fixture.competitor) == 0)
        #expect(try fixture.store.ledgerHistory() == history)
        #expect(try fixture.outboxIDs() == outbox)
    }

    @Test func anEarlierCompetingTransferCannotDisplaceAnAppliedChildTransfer() throws {
        let fixture = try Fixture()
        let purchase = try fixture.purchase()
        let original = try fixture.move(to: fixture.recipient, funding: purchase, date: "2026-11-29")
        let competing = try fixture.move(to: fixture.competitor, funding: purchase, date: "2026-11-28")
        try fixture.store.replayLedgerEntries([original])
        let child = UUID()
        try fixture.store.movePackageCredit(from: .personal(fixture.recipient.id), to: fixture.childRecipient.id,
                                             package: fixture.package, sessions: 1, expectedBalance: 1, id: child)
        let before = try fixture.store.db.read { try fixture.store.ledgerSnapshot($0).credits.applied }
        #expect(before == [original.id, child])

        #expect(try fixture.store.assessPersonalTransferReplay(competing) == .wouldDisplaceRecordedUse)
        #expect(try fixture.store.db.read { try fixture.store.ledgerSnapshot($0).credits.applied } == before)
        #expect(try fixture.remaining(fixture.recipient) == 0)
        #expect(try fixture.remaining(fixture.childRecipient) == 1)
        #expect(try fixture.remaining(fixture.competitor) == 0)
    }

    @Test func independentCreditPassesWithoutLeakingThePreviewThroughTheReadCache() throws {
        let fixture = try Fixture()
        let purchase = try fixture.purchase()
        let anotherPurchase = try fixture.purchase()
        let original = try fixture.move(to: fixture.recipient, funding: purchase, date: "2026-11-29")
        let unrelated = try fixture.move(to: fixture.competitor, funding: anotherPurchase, date: "2026-11-28")
        let laterCompetitor = try fixture.move(to: fixture.competitor, funding: purchase, date: "2026-11-30")
        try fixture.store.replayLedgerEntries([original])
        let reader = try PracticeStore(reading: fixture.database, now: Fixture.now)
        let before = try reader.soloPackages(clientID: fixture.competitor.id).balances
        #expect(try reader.assessPersonalTransferReplay(unrelated) == .ready)
        #expect(try reader.assessPersonalTransferReplay(laterCompetitor) == .unavailableCredit)
        #expect(try reader.assessPersonalTransferReplay(original) == .alreadyApplied)
        #expect(try reader.soloPackages(clientID: fixture.competitor.id).balances == before)
        #expect(try fixture.remaining(fixture.source) == 1)
        #expect(try fixture.remaining(fixture.recipient) == 1)
        #expect(try fixture.remaining(fixture.competitor) == 0)

        try fixture.store.replayLedgerEntries([unrelated, unrelated])
        #expect(try reader.assessPersonalTransferReplay(unrelated) == .alreadyApplied)
        #expect(try reader.soloPackages(clientID: fixture.competitor.id).balances == [fixture.package: 1])
        #expect(try fixture.remaining(fixture.source) == 0)
        #expect(try fixture.remaining(fixture.recipient) == 1)
    }

    @Test func missingFundingAndScopeRemainDistinctFromAnIdentityOrOwnershipError() throws {
        let fixture = try Fixture()
        let missing = try fixture.move(to: fixture.competitor, funding: UUID(), date: "2026-11-29")
        #expect(try fixture.store.assessPersonalTransferReplay(missing) == .waitingForDependencies)
        let purchase = try fixture.purchase()
        let original = try fixture.move(to: fixture.recipient, funding: purchase, date: "2026-11-29")
        let wrongSource = try fixture.move(from: fixture.recipient, to: fixture.competitor, funding: purchase, date: "2026-11-29")
        #expect(throws: AttendanceError.invalidEntry) { try fixture.store.assessPersonalTransferReplay(wrongSource) }

        try fixture.store.replayLedgerEntries([original])
        let fromTransferredCredit = try fixture.move(from: fixture.recipient, to: fixture.childRecipient, funding: original.id,
                                                      date: "2026-11-30")
        #expect(try fixture.store.assessPersonalTransferReplay(fromTransferredCredit) == .unsupportedFunding)
        let reusedID = try fixture.move(to: fixture.competitor, funding: purchase, date: "2026-11-29", id: original.id)
        #expect(throws: AttendanceError.invalidEntry) { try fixture.store.assessPersonalTransferReplay(reusedID) }
    }

    @Test func eachAssessmentSeesEarlierAppendsInTheSameTransaction() throws {
        let fixture = try Fixture()
        let purchase = try fixture.purchase()
        let original = try fixture.move(to: fixture.recipient, funding: purchase, date: "2026-11-29")
        let competing = try fixture.move(to: fixture.competitor, funding: purchase, date: "2026-11-28")
        try fixture.store.db.write { db in
            #expect(try fixture.store.assessPersonalTransferReplay(original, in: db) == .ready)
            try LedgerRecords.append(original, pendingUpload: false, in: db)
            #expect(try fixture.store.assessPersonalTransferReplay(competing, in: db) == .wouldDisplaceRecordedUse)
        }
        #expect(try fixture.remaining(fixture.recipient) == 1)
        #expect(try fixture.remaining(fixture.competitor) == 0)
    }

    private final class Fixture {
        private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let store: PracticeStore
        let source: Client
        let recipient: Client
        let competitor: Client
        let childRecipient: Client
        let package = GroupPackage(duration: 60, people: 1)
        let plan = SessionPricing.Plan(name: "Example", prices: [.init(duration: 60, people: 1, cents: 8_800)])

        var database: URL { directory.appending(path: "Practice.sqlite") }

        init() throws {
            store = try PracticeStore(url: directory.appending(path: "Practice.sqlite"), initialTimeZone: .gmt, now: Self.now)
            source = try store.addClient(name: "Jamie Example")
            recipient = try store.addClient(name: "Morgan Example")
            competitor = try store.addClient(name: "Taylor Example")
            childRecipient = try store.addClient(name: "Robin Example")
            try store.saveSessionPricing(.init(durations: [60], plans: [plan]), expectedRevisionID: nil)
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        static func now() -> Date { Date(timeIntervalSince1970: 1_796_300_000) }

        func purchase() throws -> UUID {
            let id = UUID()
            let offer = try store.packagePurchaseOffer(for: .personal(source.id))
            let quote = try #require(offer.quote(package, sessions: 1, date: "2026-11-25", planID: plan.id))
            #expect(try store.recordPackagePurchase(quote, for: .personal(source.id), id: id) == .recorded)
            return id
        }

        func move(from sender: Client? = nil, to recipient: Client, funding: UUID, date: String, id: UUID = UUID()) throws -> LedgerEntry {
            let sender = sender ?? source
            let time = try AppointmentTime(civilDate: date, minuteOfDay: 600, zone: .gmt, duration: 60)
            let transfer = PackageCreditMove(sourceID: sender.id, sourceGroupID: nil, recipientID: recipient.id,
                                             date: date, package: package, allocations: [funding: 1],
                                             sourceName: sender.name, recipientName: recipient.name)
            return LedgerEntry(id: id, clientID: recipient.id, recordedAt: time.start, fact: .packageCreditMove(transfer))
        }

        func remaining(_ client: Client) throws -> Int {
            try store.soloPackages(clientID: client.id).balances[package, default: 0]
        }

        func outboxIDs() throws -> Set<UUID> {
            try store.db.read { try Set(UUID.fetchAll($0, sql: "SELECT op_id FROM ledger_outbox")) }
        }
    }
}
