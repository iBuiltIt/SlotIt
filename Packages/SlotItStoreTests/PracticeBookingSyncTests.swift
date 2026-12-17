import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeBookingSyncTests {
    @Test func ordinaryStandingMoveKeepsItsIdentityAndRequiresTheExactReceipt() throws {
        let pair = try Pair()
        let moved = try pair.mac.move(appointmentID: pair.original.id, to: pair.time(at: 720))
        let operation = try #require(pair.mac.pendingBookingSyncOperations(for: pair.binding).only)
        #expect(try PracticeBookingSyncWire.booking(operation).standingSlotID == pair.slot.id)
        #expect(try PracticeBookingSyncWire.booking(operation).occurrenceDate == pair.original.time.civilDate)

        let obsolete = try pair.otherGeneration()
        #expect(throws: PracticeSyncError.headChanged) {
            try pair.mac.acknowledgeBookingSyncOperations([obsolete.address(for: operation.operation.id)], for: pair.binding)
        }
        #expect(try pair.mac.pendingBookingSyncOperations(for: pair.binding) == [operation])
        try pair.phone.applyReceivedBookingSyncOperations([operation, operation], for: pair.binding)
        try pair.phone.applyReceivedBookingSyncOperations([operation], for: pair.binding)
        #expect(try pair.phone.appointments() == [moved])
        #expect(try pair.phone.pendingBookingSyncOperations(for: pair.binding).isEmpty)
        #expect(try pair.phone.standingSlots().map(\.id) == [pair.slot.id])

        try pair.mac.acknowledgeBookingSyncOperations([operation.address], for: pair.binding)
        #expect(try pair.mac.pendingBookingSyncOperations(for: pair.binding).isEmpty)
        #expect(try pair.mac.db.read { try PracticeBookingSync.variants(for: operation.operation.id, in: $0) } == [operation])
    }

    @Test func ordinaryFetchConfirmsAnExactLocalSaveAfterItsAcknowledgmentWasLost() throws {
        let pair = try Pair()
        let moved = try pair.mac.move(appointmentID: pair.original.id, to: pair.time(at: 720))
        let operation = try #require(pair.mac.pendingBookingSyncOperations(for: pair.binding).only)
        try pair.phone.applyReceivedBookingSyncOperations([operation], for: pair.binding)
        try pair.mac.applyReceivedBookingSyncOperations([operation, operation], for: pair.binding)
        #expect(try pair.mac.pendingBookingSyncOperations(for: pair.binding).isEmpty)
        #expect(try pair.mac.appointments() == [moved])
        #expect(try pair.phone.appointments() == [moved])
    }

    @Test func delayedParentsAndOptionalFieldsReplayWithoutCreatingAnOutboxEntry() throws {
        let pair = try Pair()
        let visit = try pair.mac.book(clientID: pair.client.id, at: pair.time(at: 780))
        let moved = try pair.mac.move(appointmentID: visit.id, to: pair.time(at: 900))
        let pending = try pair.mac.pendingBookingSyncOperations(for: pair.binding)
        let root = try #require(pending.first { try PracticeBookingSyncWire.booking($0).kind == .create })
        let child = try #require(pending.first { try PracticeBookingSyncWire.booking($0).kind == .move })
        let raw = String(child.operation.payloadJSON.dropLast()) + #", "unfamiliarOptional": 1.000000000000000000001}"#
        let wire = PracticeSyncOperation(id: child.operation.id, recordType: child.operation.recordType, payloadJSON: raw)
        let withUnknown = PracticeSyncStoredOperation(operation: wire, address: child.address, isBaseline: false)

        try pair.phone.applyReceivedBookingSyncOperations([withUnknown], for: pair.binding)
        #expect(try pair.phone.appointments() == [pair.original])
        #expect(try pair.phone.db.read { try PracticeBookingSync.variants(for: wire.id, in: $0) } == [withUnknown])
        try pair.phone.applyReceivedBookingSyncOperations([root, withUnknown], for: pair.binding)
        #expect(try pair.phone.appointments().contains(moved))
        #expect(try pair.phone.pendingBookingSyncOperations(for: pair.binding).isEmpty)
    }

    @Test func divergentWireBytesHoldBothTimesAndDoNotAcknowledgeTheLocalIntent() throws {
        let pair = try Pair()
        _ = try pair.mac.move(appointmentID: pair.original.id, to: pair.time(at: 720))
        let local = try #require(pair.mac.pendingBookingSyncOperations(for: pair.binding).only)
        let prior = try PracticeBookingSyncWire.booking(local)
        let different = BookingOperation(id: prior.id, appointmentID: prior.appointmentID, clientID: prior.clientID,
                                         kind: prior.kind, time: try pair.time(at: 840), predecessors: prior.predecessors,
                                         standingSlotID: prior.standingSlotID, occurrenceDate: prior.occurrenceDate,
                                         recordedAt: prior.recordedAt)
        let remote = try PracticeBookingSyncWire.entry(for: different, binding: pair.binding)

        try pair.mac.applyReceivedBookingSyncOperations([local, remote], for: pair.binding)
        try pair.mac.acknowledgeBookingSyncOperations([local.address], for: pair.binding)
        #expect(try pair.mac.pendingBookingSyncOperations(for: pair.binding).isEmpty)
        #expect(try pair.mac.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM appointment_outbox") } == 1)

        try pair.phone.applyReceivedBookingSyncOperations([local, remote], for: pair.binding)
        #expect(try pair.phone.appointments() == [pair.original])
        #expect(try pair.phone.bookingSyncCollisionCount(for: pair.binding) == 1)
        let saved = try pair.phone.db.read { try PracticeBookingSync.variants(for: local.operation.id, in: $0) }
        #expect(saved.count == 2)
        #expect(saved.contains(local) && saved.contains(remote))
        for time in [prior.time, different.time] {
            #expect(throws: BookingError.unresolvedConflict) {
                try pair.phone.book(clientID: pair.client.id, at: time)
            }
        }
    }

    @Test func interruptedReplayKeepsNeitherTheWireReceiptNorTheVisit() throws {
        let pair = try Pair()
        let moved = try pair.mac.move(appointmentID: pair.original.id, to: pair.time(at: 720))
        let operation = try #require(pair.mac.pendingBookingSyncOperations(for: pair.binding).only)
        try pair.phone.db.write { db in
            try db.execute(sql: """
                CREATE TRIGGER interrupt_remote_booking BEFORE INSERT ON appointment_op
                BEGIN SELECT RAISE(ABORT, 'test interrupted replay'); END
                """)
        }
        #expect(throws: DatabaseError.self) { try pair.phone.applyReceivedBookingSyncOperations([operation], for: pair.binding) }
        #expect(try pair.phone.db.read { try PracticeBookingSync.variants(for: operation.operation.id, in: $0) }.isEmpty)
        #expect(try pair.phone.appointments() == [pair.original])
        try pair.phone.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_remote_booking") }
        try pair.phone.applyReceivedBookingSyncOperations([operation], for: pair.binding)
        #expect(try pair.phone.appointments() == [moved])
    }

    @Test func interruptedLocalSaveRollsBackTheBookingAndBothOutboxRows() throws {
        let pair = try Pair()
        try pair.mac.db.write { db in
            try db.execute(sql: """
                CREATE TRIGGER interrupt_booking_intent BEFORE INSERT ON practice_sync_booking_outbox
                BEGIN SELECT RAISE(ABORT, 'test interrupted intent'); END
                """)
        }
        #expect(throws: DatabaseError.self) { try pair.mac.move(appointmentID: pair.original.id, to: pair.time(at: 720)) }
        #expect(try pair.mac.appointments() == [pair.original])
        #expect(try pair.mac.pendingBookingSyncOperations(for: pair.binding).isEmpty)
        #expect(try pair.mac.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM appointment_outbox") } == 0)
        try pair.mac.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_booking_intent") }
        _ = try pair.mac.move(appointmentID: pair.original.id, to: pair.time(at: 720))
        #expect(try pair.mac.pendingBookingSyncOperations(for: pair.binding).count == 1)
        #expect(try pair.mac.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM appointment_outbox") } == 1)
    }

    @Test func concurrentMoveAndCancelConvergeWithBothTimeHolds() throws {
        let pair = try Pair()
        let target = try pair.time(at: 720)
        _ = try pair.mac.move(appointmentID: pair.original.id, to: target)
        try pair.phone.cancel(appointmentID: pair.original.id, reason: "Client asked to cancel")
        let first = try #require(pair.mac.pendingBookingSyncOperations(for: pair.binding).only)
        let second = try #require(pair.phone.pendingBookingSyncOperations(for: pair.binding).only)
        try pair.mac.applyReceivedBookingSyncOperations([second], for: pair.binding)
        try pair.phone.applyReceivedBookingSyncOperations([first], for: pair.binding)

        let booking = try #require(pair.mac.bookingStates().only)
        #expect(try pair.phone.bookingStates() == [booking])
        #expect(booking.phase == .conflict)
        #expect(booking.heldTimes.contains(pair.original.time) && booking.heldTimes.contains(target))
        #expect(throws: ScheduleError.self) { try pair.phone.book(clientID: pair.client.id, at: target) }
    }

    @Test func bookingForALocalOnlyClientKeepsItsIntentWithoutSendingIt() throws {
        let pair = try Pair()
        let local = try pair.mac.addClient(name: "Avery Example")
        _ = try pair.mac.book(clientID: local.id, at: pair.time(at: 840))
        #expect(try pair.mac.pendingBookingSyncOperations(for: pair.binding).isEmpty)
        #expect(try pair.mac.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM practice_sync_booking_outbox") } == 1)
    }

    @Test func persistedRestoreEvidencePausesSavesAndRejectsAnOlderFence() throws {
        let pair = try Pair()
        let target = try pair.otherGeneration().generation
        let checkpoint = Data([1, 2, 3])
        try pair.phone.saveBookingSyncCheckpoint(checkpoint, for: pair.binding)
        let attempt = PracticeSyncHead.Attempt(id: UUID(), target: target, prior: pair.binding.generation)
        let account = pair.binding.account
        let head = PracticeSyncHead(account: account, practiceID: pair.binding.practiceID, phase: .staging(attempt),
                                    highestAllocatedGeneration: target.number)
        let initialFence = PracticeSyncWriteFence(binding: pair.binding)
        var restoreFence = initialFence
        #expect(try restoreFence.observe(PracticeSyncHeadRevision(head: head, changeTag: "staging"),
                                        verifiedAccount: account) == .restoring)
        try pair.phone.saveBookingSyncWriteFence(restoreFence, for: pair.binding)
        #expect(try pair.phone.bookingSyncWriteFence(for: pair.binding) == restoreFence)
        #expect(try pair.phone.bookingSyncCheckpoint(for: pair.binding) == checkpoint)
        #expect(throws: PracticeSyncError.headChanged) { try pair.phone.saveBookingSyncWriteFence(initialFence, for: pair.binding) }
        #expect(throws: DatabaseError.self) { try pair.phone.move(appointmentID: pair.original.id, to: pair.time(at: 720)) }
        #expect(try pair.phone.appointments() == [pair.original])
        let aborted = head.replacingPhase(.active(pair.binding.generation), disposition: .aborted(attempt.id))
        #expect(try restoreFence.observe(PracticeSyncHeadRevision(head: aborted, changeTag: "abort"),
                                        verifiedAccount: account) == .active)
        try pair.phone.saveBookingSyncWriteFence(restoreFence, for: pair.binding)
        _ = try pair.phone.move(appointmentID: pair.original.id, to: pair.time(at: 720))
        #expect(try pair.phone.pendingBookingSyncOperations(for: pair.binding).count == 1)
    }

    @Test func clockGapSkipAndMoveKeepOneIdentityThroughReplayAndRestore() throws {
        let zone = try #require(TimeZone(identifier: "America/Vancouver"))
        func time(_ day: String, _ minute: Int) throws -> AppointmentTime {
            try AppointmentTime(civilDate: day, minuteOfDay: minute, zone: zone, duration: 60)
        }
        let first = try time("2026-03-01", 150)
        let target = try time("2026-03-08", 210)
        let next = try time("2026-03-15", 150)
        let pair = try Pair(start: first)
        let gap = try #require(pair.slot.visit(on: target.start))
        #expect(gap.time == nil)
        #expect(try pair.mac.previewStandingBookings(intersectingDay: target.start).map(\.visit) == [gap])
        let move = try pair.phone.previewStandingVisitMove(gap, to: target)
        #expect(move.changes.first?.originalTime == nil)
        var receipt: BookingEditReceipt?
        try pair.mac.cancelStandingVisit(slotID: pair.slot.id, on: target.start, reason: "Skipped", expectedProposal: gap) {
            receipt = $0
        }
        let edit = try #require(receipt)
        let skip = try #require(pair.mac.pendingBookingSyncOperations(for: pair.binding).only)
        #expect(try PracticeBookingSyncWire.booking(skip).kind == .skipMissingTime)
        #expect(try pair.mac.projectedStandingVisits(on: target.start).isEmpty)
        let restored = try pair.mac.restoreBookingEdit(edit.before, ifCurrent: edit.after)
        #expect(try pair.mac.projectedStandingVisits(on: target.start) == [gap])
        _ = try pair.mac.restoreBookingEdit(edit.after, ifCurrent: restored)
        #expect(try pair.mac.bookingStates().first { $0.id == gap.id }?.skippedMissingTime == true)
        let moved = try #require(pair.phone.saveBookingMove(move).first)
        #expect(moved.time == target && moved.id == gap.id)
        try pair.phone.applyReceivedBookingSyncOperations([skip, skip], for: pair.binding)
        let conflict = try #require(pair.phone.bookingStates().first { $0.id == gap.id })
        #expect(conflict.phase == .conflict && conflict.heldTimes == [target])
        try pair.phone.resolveBookingConflict(appointmentID: gap.id, expectedHeads: conflict.headIDs,
                                              choosing: skip.operation.id)
        let skipped = try #require(pair.phone.bookingStates().first { $0.id == gap.id })
        #expect(skipped.skippedMissingTime && skipped.occupiedTimes.isEmpty)
        try pair.phone.restoreSkippedStandingVisit(gap, expectedHeads: skipped.headIDs)
        #expect(try pair.phone.projectedStandingVisits(on: target.start) == [gap])
        #expect(try pair.phone.projectedStandingVisits(on: next.start).first?.time == next)
    }

    @Test func clockGapMoveRechecksTheDestinationAndCanBeUndone() throws {
        let zone = try #require(TimeZone(identifier: "America/Vancouver"))
        let first = try AppointmentTime(civilDate: "2026-03-01", minuteOfDay: 150, zone: zone, duration: 45)
        let target = try AppointmentTime(civilDate: "2026-03-08", minuteOfDay: 240, zone: zone, duration: 45)
        let pair = try Pair(start: first)
        let gap = try #require(pair.slot.visit(on: target.start))
        let preview = try pair.mac.previewStandingVisitMove(gap, to: target)
        let block = try pair.mac.saveTrainerBlock(civilDate: target.civilDate, localMinutes: 240..<300)
        #expect(throws: ScheduleError.trainerBlocked) { try pair.mac.saveBookingMove(preview) }
        #expect(try pair.mac.bookingHistory(appointmentID: gap.id).isEmpty)
        try pair.mac.withdrawTrainerBlock(id: block.id)
        var receipt: BookingEditReceipt?
        let saved = try pair.mac.saveBookingMove(preview) { receipt = $0 }
        #expect(saved.map(\.time) == [target])
        let edit = try #require(receipt)
        _ = try pair.mac.restoreBookingEdit(edit.before, ifCurrent: edit.after)
        #expect(try pair.mac.projectedStandingVisits(on: target.start) == [gap])
    }

    private struct Pair {
        let mac: PracticeStore
        let phone: PracticeStore
        let binding: PracticeSyncBinding
        let client: Client
        let slot: StandingSlot
        let original: Appointment

        init(start: AppointmentTime? = nil) throws {
            let time = try start ?? Self.time(at: 600)
            let originalStore = try PracticeStore(inMemoryWith: time.zone, now: { time.start })
            let client = try originalStore.addClient(name: "Taylor Example")
            let slot = try originalStore.addStandingSlot(clientID: client.id, startingAt: time)
            let original = try originalStore.bookStandingVisit(slotID: slot.id, on: time.start)
            let source = try originalStore.captureInitialSyncSource()
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test", environment: .development,
                                              userRecordName: "FakeOwner")
            let generation = PracticeSyncGeneration(number: 1, zone: PracticeSyncZoneID(ownerName: account.userRecordName),
                                                    baseline: source.baseline)
            let binding = PracticeSyncBinding(account: account, practiceID: source.practiceID, generation: generation)
            let baseline = source.baseline.operations.map {
                PracticeSyncStoredOperation(operation: $0, address: binding.address(for: $0.id), isBaseline: true)
            }
            let contents = PracticeSyncZoneContents(manifest: PracticeSyncManifest(binding: binding), operations: baseline)
            let mac = try PracticeStore(inMemoryWith: time.zone, now: { time.start })
            let phone = try PracticeStore(inMemoryWith: time.zone, now: { time.start })
            for peer in [mac, phone] {
                try peer.importInitialSyncBaseline(contents, for: binding)
                try peer.db.write { try PracticeSyncLocalStore.acceptDownloadedBinding(binding, in: $0) }
            }
            self.mac = mac
            self.phone = phone
            self.binding = binding
            self.client = client
            self.slot = slot
            self.original = original
        }

        func otherGeneration() throws -> PracticeSyncBinding {
            let baseline = try PracticeSyncBaseline(operations: [])
            let next = PracticeSyncGeneration(number: binding.generation.number + 1,
                                              zone: PracticeSyncZoneID(ownerName: binding.account.userRecordName), baseline: baseline)
            return PracticeSyncBinding(account: binding.account, practiceID: binding.practiceID, generation: next)
        }

        private static func time(at minute: Int) throws -> AppointmentTime {
            try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: minute, zone: .gmt, duration: 60)
        }

        func time(at minute: Int) throws -> AppointmentTime { try Self.time(at: minute) }
    }
}

private extension Array {
    var only: Element? { count == 1 ? first : nil }
}
