import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeRecurringScopedPlanRootDeliveryTests {
    private typealias Fixture = PracticeRecurringPlanRootReceivePreviewTests.Fixture

    @Test(arguments: [false, true])
    func scopedSaveQueuesOnlyTheExactGuestAndKeepsTheOriginalBooking(linkedBooking: Bool) throws {
        let fixture = try Fixture()
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Author.sqlite")
        let author = try fixture.peer(at: url)
        let binding = fixture.binding
        let date = "2026-12-03"
        var booked: Appointment?
        var bookingReceipt: PracticeSyncStoredOperation?
        if linkedBooking {
            booked = try author.bookStandingVisit(slotID: fixture.slot.id, on: Fixture.time(date).start)
            let create = try #require(try author.pendingBookingSyncOperations(for: binding).first)
            let beforeAck = try author.previewScheduledDropIn(slotID: fixture.slot.id, person: .guest, startDate: date,
                                                              ending: .visits(2), id: fixture.rootID)
            #expect(throws: ScheduledDropInError.scheduleChanged) { try author.saveScopedRecurringGuest(beforeAck, for: binding) }
            try author.acknowledgeVerifiedPracticeSyncOperations([create], for: binding, includesSessionNotes: false)
            bookingReceipt = create
        }
        let plan = try author.previewScheduledDropIn(slotID: fixture.slot.id, person: .guest, startDate: date,
                                                      ending: .visits(2), id: fixture.rootID)
        try author.db.write { db in
            try db.execute(sql: """
                CREATE TRIGGER interrupt_scoped_plan BEFORE INSERT ON \(PracticeRecurringScopedPlanRootDelivery.table)
                BEGIN SELECT RAISE(ABORT, 'fake interrupted scoped plan'); END;
                """)
        }
        #expect(throws: DatabaseError.self) { try author.saveScopedRecurringGuest(plan, for: binding) }
        #expect(try author.scheduledDropInPlans(for: fixture.slot.id).isEmpty)
        #expect(try author.db.read { try PracticeBookingSync.variants(for: plan.id, in: $0).isEmpty })
        try author.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_scoped_plan") }
        try author.saveScopedRecurringGuest(plan, for: binding)

        let cold = try PracticeStore(url: url, initialTimeZone: .gmt, now: Fixture.clock)
        try cold.saveScopedRecurringGuest(plan, for: binding)
        #expect(try cold.pendingPracticeSyncOperations(for: binding, includesClientProfiles: false).isEmpty)
        let pending = try cold.pendingPracticeSyncOperations(for: binding, includesClientProfiles: false,
                                                             includesScopedRecurringPlanRoots: true)
        let receipt = try #require(pending.first)
        #expect(pending.count == 1 && receipt.operation.id == plan.id)
        #expect(receipt.operation.recordType == PracticeRecurringScopedPlanRootWire.recordType)
        try cold.db.read { db throws -> Void in
            #expect(try PracticeRecurringAttendeeOutbox.enrolled(plan.id, for: binding, in: db) == nil)
            #expect(try PracticeScopedRecurringPlanRootEvidence.stored(plan.id, in: db) == receipt.operation)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM planned_attendees_revision") == 0)
        }

        let peer = try fixture.peer()
        try peer.applyReceivedPracticeSyncOperations([receipt] + (bookingReceipt.map { [$0] } ?? []), for: binding,
                                                     includesScopedRecurringPlanRoots: true)
        #expect(try peer.scheduledDropInPlans(for: fixture.slot.id).map(\.id) == [plan.id])
        #expect(try peer.appointments() == booked.map { [$0] } ?? [])
        if let booked {
            #expect(try peer.reviewPlannedAttendees(for: .booking(booked)).dropIns.map(\.id) == [plan.id])
        }
        #expect(try cold.ledgerHistory().isEmpty && peer.ledgerHistory().isEmpty)

        let variant = PracticeSyncStoredOperation(operation: .init(id: plan.id, recordType: receipt.operation.recordType,
            payloadJSON: receipt.operation.payloadJSON + "\n"), address: receipt.address, isBaseline: false)
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try cold.db.write { try PracticeRecurringScopedPlanRootDelivery.acknowledge([receipt, variant], for: binding, zone: .gmt, in: $0) }
        }
        #expect(try cold.pendingPracticeSyncOperations(for: binding, includesClientProfiles: false,
                                                       includesScopedRecurringPlanRoots: true) == [receipt])
        try cold.acknowledgeVerifiedPracticeSyncOperations([receipt], for: binding, includesSessionNotes: false,
                                                           includesScopedRecurringPlanRoots: true)
        try cold.saveScopedRecurringGuest(plan, for: binding)
        #expect(try cold.pendingPracticeSyncOperations(for: binding, includesClientProfiles: false,
                                                       includesScopedRecurringPlanRoots: true).isEmpty)
        #expect(try cold.captureInitialSyncSource().baseline == peer.captureInitialSyncSource().baseline)
    }

    @Test func anExplicitProposalOverrideHoldsScopedAuthoringAndLeavesTheLocalSaveAvailable() throws {
        let fixture = try Fixture()
        let author = try fixture.peer()
        let time = try Fixture.time("2026-12-03")
        let occurrence = try #require(fixture.slot.visit(on: time.start))
        let roster = try author.reviewPlannedAttendees(for: .proposal(occurrence))
        _ = try author.savePlannedAttendees([], oneTimeDropIns: [.init(person: .guest)], review: roster, id: UUID())
        let plan = try author.previewScheduledDropIn(slotID: fixture.slot.id, person: .guest, startDate: time.civilDate,
                                                      ending: .visits(1), id: fixture.rootID)
        #expect(throws: ScheduledDropInError.scheduleChanged) { try author.saveScopedRecurringGuest(plan, for: fixture.binding) }
        #expect(try author.scheduledDropInPlans(for: fixture.slot.id).isEmpty)
        try author.saveScheduledDropIn(plan)
        let local = try author.db.read { try PracticeRecurringAttendeeOutbox.enrolled(plan.id, for: fixture.binding, in: $0) }
        #expect(local?.operation.recordType == PracticeRecurringAttendeeWire.planType)
        #expect(throws: ScheduledDropInError.scheduleChanged) { try author.saveScopedRecurringGuest(plan, for: fixture.binding) }
    }
}
