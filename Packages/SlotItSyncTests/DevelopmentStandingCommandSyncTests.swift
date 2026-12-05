import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
@testable import SlotItSync
import Testing

@MainActor
struct DevelopmentStandingCommandSyncTests {
    @Test func noRescheduleRevisionWaitsForItsRootPreservesBookedHistoryAndRestoresItsExactPendingCommand() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let root = try fixture.first.store.addStandingSlot(clientID: fixture.clientID, startingAt: Self.time("2026-12-10"))
        let booked = try fixture.first.store.bookStandingVisit(slotID: root.id, on: Self.time("2026-12-24").start)
        _ = try await fixture.upload(fixture.first)
        let ordinary = try fixture.first.store.bookingHistory(appointmentID: booked.id)
        let selected = try #require(root.visit(on: Self.time("2026-12-17").start))
        let revisedTime = try Self.time("2026-12-17", 840)
        let review = try fixture.first.store.previewStandingRevision(from: selected, startingAt: revisedTime, recurrence: .everyOtherWeek)
        let replacementID = UUID()
        _ = try fixture.first.store.saveStandingRevision(review, id: replacementID)
        let submitted = try await fixture.pending(fixture.first)
        let record = try #require(submitted.first)
        #expect(submitted.count == 1)
        let wire = try PracticeStandingCommandWire.decode(record.operation.payloadJSON, id: record.operation.id, zone: .gmt)
        #expect(wire.kind == .revise)
        #expect(wire.seriesID == root.id)
        #expect(wire.parents.isEmpty)
        #expect(wire.replacement?.id == replacementID)
        #expect(wire.replacement?.sourceID == root.id)
        #expect(wire.replacement?.minute == revisedTime.minuteOfDay)
        #expect(wire.replacement?.firstDate == revisedTime.civilDate)
        #expect(wire.replacement?.recurrence == .everyOtherWeek)
        #expect(wire.ends.count == 1)
        #expect(wire.ends.first?.revisionID == replacementID)
        #expect(wire.ends.first?.standingID == root.id)
        #expect(wire.ends.first?.effectiveDate == "2026-12-17")
        let recoveredPending = try fixture.restoreLocal(from: fixture.first.store)
        #expect(try pendingCommandIDs(recoveredPending) == [record.operation.id])
        #expect(try readWire(record.operation.id, in: recoveredPending) == record.operation.payloadJSON)
        #expect(try recoveredPending.bookingHistory(appointmentID: booked.id) == ordinary)

        _ = try await fixture.upload(fixture.first)
        try await fixture.fetch([record.operation.id], on: fixture.second)
        #expect(try fixture.second.store.standingSlots().isEmpty)
        #expect(try fixture.second.store.bookingStates().isEmpty)
        try await fixture.fetch([root.id] + ordinary.map(\.id), on: fixture.second)
        let changed = try fixture.second.store.standingSlots()
        #expect(changed.count == 2)
        #expect(changed.first?.endsBefore == "2026-12-17")
        #expect(changed.last?.id == replacementID)
        #expect(changed.last?.recurrence == .everyOtherWeek)
        #expect(try fixture.second.store.bookingHistory(appointmentID: booked.id) == ordinary)
        #expect(try fixture.second.store.appointments() == [booked])
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: fixture.second.store)
        let replacement = try #require(changed.last)
        let next = try #require(replacement.visit(on: Self.time("2026-12-31").start))
        _ = try restored.second.store.endStandingSchedule(from: next)
        let later = try await restored.upload(restored.second)
        #expect(later.count == 1)
        try await restored.fetch(later.map(\.operation.id), on: restored.first)
        #expect(try restored.first.store.standingSlots().last?.endsBefore == "2026-12-31")
        #expect(try restored.first.store.appointments() == [booked])
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func eitherPeerCanKeepTheOtherEndDateWhileTheDivergenceHoldsNewBookings(chooseOnFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let root = try await establishStandingSlot(fixture)
        let firstDate = "2026-12-17"
        let secondDate = "2026-12-31"
        let early = try #require(root.visit(on: Self.time(firstDate).start))
        let late = try #require(root.visit(on: Self.time(secondDate).start))
        _ = try fixture.first.store.endStandingSchedule(from: early)
        _ = try fixture.second.store.endStandingSchedule(from: late)
        let first = try await fixture.upload(fixture.first)
        let second = try await fixture.upload(fixture.second)
        let left = try #require(first.first?.operation.id)
        let right = try #require(second.first?.operation.id)
        try await fixture.fetch([left], on: fixture.second)
        try await fixture.fetch([right], on: fixture.first)
        let conflict = try #require(try fixture.first.store.standingSeriesSyncConflicts().first)
        #expect(conflict.id == root.id)
        #expect(conflict.firstHeldDate == firstDate)
        #expect(conflict.candidateRevisionIDs == [left, right])
        for peer in [fixture.first, fixture.second] {
            #expect(try peer.store.standingSeriesSyncConflicts() == [conflict])
            #expect(try peer.store.standingSlots().first?.endsBefore == firstDate)
            #expect(throws: BookingError.unresolvedConflict) {
                try peer.store.book(clientID: fixture.recipientID, at: Self.time(secondDate))
            }
        }
        let open = try fixture.restoreLocal(from: fixture.first.store)
        #expect(try open.standingSeriesSyncConflicts() == [conflict])
        #expect(try open.standingSlots().first?.endsBefore == firstDate)

        let chooser = chooseOnFirst ? fixture.first : fixture.second
        let next = chooseOnFirst ? fixture.second : fixture.first
        let selected = chooseOnFirst ? right : left
        let keptDate = chooseOnFirst ? secondDate : firstDate
        let choice = try chooser.store.resolveStandingSeriesSyncConflict(conflict, keeping: selected)
        let pending = try fixture.restoreLocal(from: chooser.store)
        #expect(try pendingCommandIDs(pending) == [choice])
        #expect(try pending.standingSlots().first?.endsBefore == keptDate)
        _ = try await fixture.upload(chooser)
        try await fixture.fetch([choice], on: next)
        for peer in [chooser, next] {
            #expect(try peer.store.standingSeriesSyncConflicts().isEmpty)
            #expect(try peer.store.standingSlots().first?.endsBefore == keptDate)
        }
        try await fixture.checkCaughtUp()
    }

    @Test func equivalentConcurrentEndsKeepBothHistoryRecordsAndOneCutoff() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let root = try await establishStandingSlot(fixture)
        let endDate = "2026-12-17"
        let occurrence = try #require(root.visit(on: Self.time(endDate).start))
        _ = try fixture.first.store.endStandingSchedule(from: occurrence)
        _ = try fixture.second.store.endStandingSchedule(from: occurrence)
        let first = try await fixture.upload(fixture.first)
        let second = try await fixture.upload(fixture.second)
        let left = try #require(first.first)
        let right = try #require(second.first)
        #expect(left.operation.id != right.operation.id)
        try await fixture.fetch([left.operation.id], on: fixture.second)
        try await fixture.fetch([right.operation.id], on: fixture.first)
        for peer in [fixture.first, fixture.second] {
            #expect(try peer.store.standingSeriesSyncConflicts().isEmpty)
            #expect(try peer.store.standingSlots().first?.endsBefore == endDate)
            #expect(try await peer.store.db.read { db in
                try String.fetchAll(db, sql: "SELECT effective_date FROM standing_slot_end WHERE standing_id = ?", arguments: [root.id])
            } == [endDate, endDate])
        }
        try await fixture.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func eitherPeerCanSettleTheBookedEffectOfAnEqualEndDate(pickCancellation: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let root = try await establishStandingSlot(fixture)
        let booked = try fixture.first.store.bookStandingVisit(slotID: root.id, on: Self.time("2026-12-24").start)
        let initial = try await fixture.upload(fixture.first)
        try await fixture.fetch(initial.map(\.operation.id), on: fixture.second)

        let endDate = "2026-12-17"
        let endDay = try Self.time(endDate).start
        let occurrence = try #require(root.visit(on: endDay))
        _ = try fixture.first.store.endStandingSchedule(from: occurrence)
        let keepBooking = try await fixture.upload(fixture.first)
        let keepID = try #require(keepBooking.first?.operation.id)
        #expect(keepBooking.count == 1)
        let preview = try fixture.second.store.previewStandingSeriesEnd(slotID: root.id, from: endDay)
        #expect(preview.cancelledIDs == [booked.id])
        _ = try fixture.second.store.saveStandingDeletion(preview, id: UUID())
        let removeBooking = try await fixture.upload(fixture.second)
        let command = try #require(removeBooking.first)
        #expect(removeBooking.count == 1)
        let wire = try PracticeStandingCommandWire.decode(command.operation.payloadJSON, id: command.operation.id, zone: .gmt)
        let cancelID = try #require(wire.bookings?.first?.id)
        try await fixture.fetch([command.operation.id], on: fixture.first)
        try await fixture.fetch([keepID], on: fixture.second)

        let conflict = try #require(try fixture.first.store.standingSeriesSyncConflicts().first)
        #expect(conflict.candidateRevisionIDs == [keepID, command.operation.id])
        let keepOption = try #require(conflict.options.first(where: { $0.id == keepID }))
        let cancelOption = try #require(conflict.options.first(where: { $0.id == command.operation.id }))
        #expect(keepOption.intent == cancelOption.intent)
        #expect(keepOption.datedChanges.isEmpty)
        #expect(cancelOption.datedChanges.map(\.appointmentID) == [booked.id])
        #expect(cancelOption.datedChanges.map(\.kind) == [.cancel])
        for peer in [fixture.first, fixture.second] {
            #expect(try peer.store.standingSeriesSyncConflicts() == [conflict])
            #expect(try peer.store.appointments() == [booked])
            #expect(throws: BookingError.unresolvedConflict) {
                try peer.store.confirm(appointmentID: booked.id)
            }
            #expect(throws: BookingError.unresolvedConflict) {
                try peer.store.book(clientID: fixture.recipientID, at: booked.time)
            }
        }
        let open = try fixture.restoreLocal(from: fixture.first.store)
        #expect(try open.standingSeriesSyncConflicts() == [conflict])
        #expect(try open.appointments() == [booked])

        let chooser = pickCancellation ? fixture.first : fixture.second
        let receiver = pickCancellation ? fixture.second : fixture.first
        let choice = try chooser.store.resolveStandingSeriesSyncConflict(conflict,
            keeping: pickCancellation ? command.operation.id : keepID)
        let restored = try fixture.restoreLocal(from: chooser.store)
        #expect(try pendingCommandIDs(restored) == [choice])
        #expect(try restored.appointments() == (pickCancellation ? [] : [booked]))
        let decision = try await fixture.upload(chooser)
        #expect(decision.map(\.operation.id) == [choice])
        try await fixture.fetch([choice], on: receiver)
        for peer in [chooser, receiver] {
            #expect(try peer.store.standingSeriesSyncConflicts().isEmpty)
            #expect(try peer.store.appointments() == (pickCancellation ? [] : [booked]))
            #expect(try peer.store.bookingHistory(appointmentID: booked.id).contains(where: { $0.id == cancelID }))
            #expect(try peer.store.standingSlots().first?.endsBefore == endDate)
        }
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: restored)
        #expect(try recovered.second.store.appointments() == (pickCancellation ? [] : [booked]))
        if pickCancellation {
            let next = try recovered.second.store.book(clientID: fixture.recipientID, at: booked.time)
            let update = try await recovered.upload(recovered.second)
            #expect(update.count == 1)
            try await recovered.fetch(update.map(\.operation.id), on: recovered.first)
            #expect(try recovered.first.store.appointments() == [next])
        } else {
            try recovered.second.store.confirm(appointmentID: booked.id)
            let update = try await recovered.upload(recovered.second)
            #expect(update.count == 1)
            try await recovered.fetch(update.map(\.operation.id), on: recovered.first)
            #expect(try recovered.first.store.bookingStates().first?.phase == .confirmed)
        }
        try await recovered.checkCaughtUp()
    }

    @Test func standingChoicePreservesAnIndependentDatedEditAuthoredOnTheLosingBranch() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let root = try await establishStandingSlot(fixture)
        let booked = try fixture.first.store.bookStandingVisit(slotID: root.id, on: Self.time("2026-12-24").start)
        let initial = try await fixture.upload(fixture.first)
        try await fixture.fetch(initial.map(\.operation.id), on: fixture.second)

        let selected = try #require(root.visit(on: Self.time("2026-12-17").start))
        let firstPreview = try fixture.first.store.previewStandingRevision(from: selected,
            startingAt: Self.time("2026-12-17", 780), movingBookedVisits: true)
        _ = try fixture.first.store.saveStandingRevision(firstPreview, id: UUID())
        let left = try await fixture.upload(fixture.first)
        let leftID = try #require(left.first?.operation.id)
        let laterTime = try Self.time("2026-12-24", 900)
        _ = try fixture.first.store.move(appointmentID: booked.id, to: laterTime)
        let later = try await fixture.upload(fixture.first)
        let laterEntry = try #require(later.first)
        #expect(later.count == 1)
        #expect(PracticeBookingSyncWire.recordTypes.contains(laterEntry.operation.recordType))

        let otherTime = try Self.time("2026-12-17", 960)
        let rightPreview = try fixture.second.store.previewStandingRevision(from: selected, startingAt: otherTime)
        let replacement = UUID()
        _ = try fixture.second.store.saveStandingRevision(rightPreview, id: replacement)
        let right = try await fixture.upload(fixture.second)
        let rightID = try #require(right.first?.operation.id)
        try await fixture.fetch([rightID], on: fixture.first)
        try await fixture.fetch([laterEntry.operation.id, leftID], on: fixture.second)
        let conflict = try #require(try fixture.first.store.standingSeriesSyncConflicts().first)
        #expect(try conflict == fixture.second.store.standingSeriesSyncConflicts().first)
        #expect(conflict.candidateRevisionIDs == [leftID, rightID])
        let choice = try fixture.first.store.resolveStandingSeriesSyncConflict(conflict, keeping: rightID)
        _ = try await fixture.upload(fixture.first)
        try await fixture.fetch([choice], on: fixture.second)
        for peer in [fixture.first, fixture.second] {
            #expect(try peer.store.standingSeriesSyncConflicts().isEmpty)
            #expect(try peer.store.appointments().map(\.time) == [laterTime])
            #expect(try peer.store.bookingStates().first?.headIDs == [laterEntry.operation.id])
            #expect(try peer.store.standingSlots().last?.id == replacement)
            #expect(try peer.store.standingSlots().last?.firstTime == otherTime)
        }
        try await fixture.checkCaughtUp()
    }

    @Test func endingUndoAndRedoAndDeletingAnUnbookedSeriesAllSendExactCommands() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let root = try await establishStandingSlot(fixture)
        let endDate = "2026-12-17"
        let early = try #require(root.visit(on: Self.time(endDate).start))
        var captured: StandingEditReceipt?
        _ = try fixture.first.store.endStandingSchedule(from: early, capture: { captured = $0 })
        let edit = try #require(captured)
        let ending = try await fixture.upload(fixture.first)
        let endRecord = try #require(ending.first)
        let end = try PracticeStandingCommandWire.decode(endRecord.operation.payloadJSON, id: endRecord.operation.id, zone: .gmt)
        try await fixture.fetch([endRecord.operation.id], on: fixture.second)

        let undone = try fixture.first.store.restoreStandingEdit(edit, undo: true)
        let undoBatch = try await fixture.upload(fixture.first)
        let undoRecord = try #require(undoBatch.first)
        let undo = try PracticeStandingCommandWire.decode(undoRecord.operation.payloadJSON, id: undoRecord.operation.id, zone: .gmt)
        #expect(Set(undo.parents) == [endRecord.operation.id])
        #expect(undo.toggles.map(\.effectID) == end.ends.map(\.id))
        #expect(undo.toggles.map(\.enabled) == [false])
        try await fixture.fetch([undoRecord.operation.id], on: fixture.second)
        #expect(try fixture.second.store.standingSlots().first?.endsBefore == nil)

        _ = try fixture.first.store.restoreStandingEdit(undone, undo: false)
        let redoBatch = try await fixture.upload(fixture.first)
        let redoRecord = try #require(redoBatch.first)
        let redo = try PracticeStandingCommandWire.decode(redoRecord.operation.payloadJSON, id: redoRecord.operation.id, zone: .gmt)
        #expect(Set(redo.parents) == [undoRecord.operation.id])
        #expect(redo.toggles.map(\.enabled) == [true])
        #expect(redo.toggles.compactMap(\.predecessorID) == undo.toggles.map(\.id))
        try await fixture.fetch([redoRecord.operation.id], on: fixture.second)
        #expect(try fixture.second.store.standingSlots().first?.endsBefore == endDate)

        let deletion = try fixture.second.store.previewStandingDeletion(slotID: root.id)
        let deletionID = UUID()
        _ = try fixture.second.store.saveStandingDeletion(deletion, id: deletionID)
        let final = try await fixture.upload(fixture.second)
        let deleteRecord = try #require(final.first)
        let removed = try PracticeStandingCommandWire.decode(deleteRecord.operation.payloadJSON, id: deleteRecord.operation.id, zone: .gmt)
        #expect(removed.kind == .delete)
        #expect(removed.deletion?.id == deletionID)
        #expect(Set(removed.parents) == [redoRecord.operation.id])
        try await fixture.fetch([deleteRecord.operation.id], on: fixture.first)
        for peer in [fixture.first, fixture.second] {
            #expect(try peer.store.standingSlots().first?.deletedOn == deletion.effectiveDate)
            #expect(try pendingCommandIDs(peer.store).isEmpty)
        }
        try await fixture.checkCaughtUp()
    }

    @Test func endingARepeatedBookingSendsItsExplicitCancellationInTheSameCommand() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let root = try await establishStandingSlot(fixture)
        let booked = try fixture.first.store.bookStandingVisit(slotID: root.id, on: Self.time("2026-12-24").start)
        let created = try #require(try fixture.first.store.bookingHistory(appointmentID: booked.id).first)
        let review = try fixture.first.store.previewStandingSeriesEnd(slotID: root.id, from: Self.time("2026-12-17").start)
        #expect(review.cancelledIDs == [booked.id])
        let endID = UUID()
        _ = try fixture.first.store.saveStandingDeletion(review, id: endID)
        let pending = try await fixture.pending(fixture.first)
        #expect(pending.count == 2)
        #expect(pending.filter { PracticeBookingSyncWire.recordTypes.contains($0.operation.recordType) }.map(\.operation.id) == [created.id])
        let command = try #require(pending.first { $0.operation.recordType == PracticeStandingCommandSync.recordType })
        let wire = try PracticeStandingCommandWire.decode(command.operation.payloadJSON, id: command.operation.id, zone: .gmt)
        #expect(wire.kind == .end)
        #expect(wire.ends.map(\.id) == [endID])
        let cancelled = try PracticeBookingSyncWire.booking(try #require(wire.bookings?.first))
        #expect(wire.bookings?.count == 1)
        #expect(cancelled.kind == .cancel)
        #expect(cancelled.predecessors == [created.id])
        #expect(cancelled.appointmentID == booked.id)
        #expect(cancelled.reason == "Repeating schedule ended")
        let restored = try fixture.restoreLocal(from: fixture.first.store)
        #expect(try pendingCommandIDs(restored) == [command.operation.id])
        #expect(try restored.bookingHistory(appointmentID: booked.id).count == 2)
        #expect(try restored.bookingStates().first?.phase == .cancelled)
        #expect(try restored.standingSlots().first?.endsBefore == review.effectiveDate)

        #expect(try await fixture.upload(fixture.first) == pending)
        try await fixture.fetch([command.operation.id], on: fixture.second)
        #expect(try fixture.second.store.standingSlots().first?.endsBefore == nil)
        #expect(try fixture.second.store.bookingStates().isEmpty)
        try await fixture.second.store.db.write { db in
            try db.execute(sql: """
                CREATE TRIGGER interrupt_linked_cancellation BEFORE INSERT ON appointment_op
                WHEN NEW.kind = 'cancel' BEGIN SELECT RAISE(ABORT, 'test interruption'); END;
                """)
        }
        await #expect(throws: DatabaseError.self) { try await fixture.fetch([created.id], on: fixture.second) }
        #expect(try fixture.second.store.standingSlots().first?.endsBefore == nil)
        #expect(try fixture.second.store.bookingStates().isEmpty)
        try await fixture.second.store.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_linked_cancellation") }
        try await fixture.fetch([created.id], on: fixture.second)
        #expect(try fixture.second.store.bookingHistory(appointmentID: booked.id).count == 2)
        #expect(try fixture.second.store.bookingStates().first?.phase == .cancelled)
        #expect(try fixture.second.store.standingSlots().first?.endsBefore == review.effectiveDate)
        try await fixture.checkCaughtUp()
    }

    @Test func seriesDeletionAndUndoCarryTheBookedCancellationAndRestoredConfirmation() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let root = try await establishStandingSlot(fixture)
        let booked = try fixture.first.store.bookStandingVisit(slotID: root.id, on: Self.time("2026-12-24").start)
        try fixture.first.store.confirm(appointmentID: booked.id)
        let initial = try await fixture.upload(fixture.first)
        try await fixture.fetch(initial.map(\.operation.id), on: fixture.second)
        #expect(try fixture.second.store.bookingStates().first?.phase == .confirmed)

        let preview = try fixture.first.store.previewStandingDeletion(slotID: root.id)
        #expect(!preview.keepsEarlierRepeats)
        #expect(preview.cancelledIDs == [booked.id])
        let deletionID = UUID()
        var captured: StandingEditReceipt?
        _ = try fixture.first.store.saveStandingDeletion(preview, id: deletionID, capture: { captured = $0 })
        let saved = try #require(captured)
        let outbox = try await fixture.pending(fixture.first)
        let deletion = try #require(outbox.first)
        let removal = try PracticeStandingCommandWire.decode(deletion.operation.payloadJSON,
            id: deletion.operation.id, zone: .gmt)
        let nestedCancel = try PracticeBookingSyncWire.booking(try #require(removal.bookings?.first))
        #expect(outbox.count == 1)
        #expect(removal.kind == .delete)
        #expect(removal.deletion?.id == deletionID)
        #expect(nestedCancel.kind == .cancel)
        #expect(nestedCancel.appointmentID == booked.id)
        let recoveredDeletion = try fixture.restoreLocal(from: fixture.first.store)
        #expect(try pendingCommandIDs(recoveredDeletion) == [deletion.operation.id])
        #expect(try recoveredDeletion.bookingStates().first?.phase == .cancelled)
        _ = try await fixture.upload(fixture.first)
        try await fixture.fetch([deletion.operation.id], on: fixture.second)
        #expect(try fixture.second.store.bookingStates().first?.phase == .cancelled)
        #expect(try fixture.second.store.standingSlots().first?.deletedOn == preview.effectiveDate)

        let undone = try fixture.first.store.restoreStandingEdit(saved, undo: true)
        let undoBatch = try await fixture.pending(fixture.first)
        let undo = try #require(undoBatch.first)
        let compensation = try PracticeStandingCommandWire.decode(undo.operation.payloadJSON,
            id: undo.operation.id, zone: .gmt)
        let restoredOperations = try (compensation.bookings ?? []).map(PracticeBookingSyncWire.booking)
        let reinstated = try #require(restoredOperations.first { $0.kind == .reinstate })
        let confirmed = try #require(restoredOperations.first { $0.kind == .confirm })
        #expect(undoBatch.count == 1)
        #expect(restoredOperations.count == 2)
        #expect(reinstated.predecessors == [nestedCancel.id])
        #expect(confirmed.predecessors == [reinstated.id])
        let pendingUndo = try fixture.restoreLocal(from: fixture.first.store)
        #expect(try pendingCommandIDs(pendingUndo) == [undo.operation.id])
        #expect(try pendingUndo.bookingStates().first?.phase == .confirmed)
        let recovered = try await fixture.restore(from: pendingUndo)
        #expect(try recovered.second.store.bookingStates().first?.phase == .confirmed)
        let next = try recovered.second.store.bookStandingVisit(slotID: root.id, on: Self.time("2026-12-31").start)
        let followUp = try await recovered.upload(recovered.second)
        #expect(followUp.count == 1)
        try await recovered.fetch(followUp.map(\.operation.id), on: recovered.first)
        #expect(try recovered.first.store.appointments().map(\.id) == [booked.id, next.id])
        try await recovered.checkCaughtUp()

        _ = try await fixture.upload(fixture.first)
        try await fixture.fetch([undo.operation.id], on: fixture.second)
        #expect(try fixture.second.store.standingSlots() == [root])
        #expect(try fixture.second.store.bookingStates().first?.phase == .confirmed)
        _ = try fixture.first.store.restoreStandingEdit(undone, undo: false)
        let redoBatch = try await fixture.upload(fixture.first)
        #expect(redoBatch.count == 1)
        try await fixture.fetch(redoBatch.map(\.operation.id), on: fixture.second)
        #expect(try fixture.second.store.standingSlots().first?.deletedOn == preview.effectiveDate)
        #expect(try fixture.second.store.bookingStates().first?.phase == .cancelled)
        try await fixture.checkCaughtUp()
    }

    @Test func deletingAStandingGroupSeriesRetainsTodaysPaidVisitAndCancelsOnlyItsFutureBooking() async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let author = fixture.first
        let peer = fixture.second
        let group = try author.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID], defaults: .init(duration: 60))
        let today = try Self.time("2026-12-03", 540)
        let future = try Self.time("2026-12-10", 540)
        let slot = try author.store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: today)
        let retained = try author.store.bookStandingVisit(slotID: slot.id, on: today.start)
        try author.store.setBookingConfirmation(true, for: retained)
        let cancelled = try author.store.bookStandingVisit(slotID: slot.id, on: future.start)
        let retainedHistory = try author.store.bookingHistory(appointmentID: retained.id)
        let originalConfirmation = try #require(retainedHistory.first { $0.kind == .confirm })
        let futureHead = try #require(try author.store.bookingHistory(appointmentID: cancelled.id).first)

        let session = try author.store.groupAttendanceSession(for: retained)
        let attendance = try author.store.previewGroupAttendance([fixture.clientID], in: session)
        #expect(attendance.operation.decision?.payerID == fixture.clientID)
        #expect(attendance.operation.decision?.purchaseID == fixture.purchaseID)
        let paidID = UUID()
        _ = try author.store.saveGroupAttendance(attendance, in: session, id: paidID)
        let setup = try await fixture.upload(author)
        try await fixture.fetch(setup.map(\.operation.id).filter { $0 != paidID }, on: peer)
        let followUp = try await fixture.upload(author)
        let payment = try #require((setup + followUp).first { $0.operation.id == paidID })
        #expect(try PracticeLedgerSyncWire.decode(payment).entry.fact == .groupAttendance(attendance.operation))
        #expect(try peer.store.groupAttendanceSession(for: retained).review == nil)

        let review = try author.store.previewStandingDeletion(slotID: slot.id)
        #expect(review.effectiveDate == today.civilDate)
        #expect(review.visits.first { $0.id == retained.id }?.disposition == .keepAttendance)
        #expect(review.cancelledIDs == [cancelled.id])
        let deletionID = UUID()
        _ = try author.store.saveStandingDeletion(review, id: deletionID)
        let pending = try await fixture.pending(author)
        let entry = try #require(pending.first)
        let wire = try PracticeStandingCommandWire.decode(entry.operation.payloadJSON, id: entry.operation.id, zone: .gmt)
        let cancellation = try PracticeBookingSyncWire.booking(#require(wire.bookings?.first))
        #expect(pending.count == 1 && wire.kind == .delete && wire.deletion?.id == deletionID)
        #expect(wire.bookings?.count == 1 && cancellation.kind == .cancel && cancellation.appointmentID == cancelled.id)
        #expect(cancellation.predecessors == [futureHead.id])
        let recoveredPending = try fixture.restoreLocal(from: author.store, expectedRemainingSessions: 1)
        #expect(try pendingCommandIDs(recoveredPending) == [entry.operation.id])
        #expect(try recoveredPending.groupAttendanceSession(for: retained).review?.headIDs == [paidID])
        #expect(try recoveredPending.appointments() == [retained])

        #expect(try await fixture.upload(author) == pending)
        try await fixture.fetch([entry.operation.id], on: peer)
        #expect(try peer.store.appointments() == [retained])
        #expect(try peer.store.groupAttendanceSession(for: retained).review == nil)
        try await fixture.fetch([paidID], on: peer)
        try await fixture.fetch([paidID, entry.operation.id], on: peer)
        for endpoint in [author, peer] {
            let saved = try endpoint.store.groupAttendanceSession(for: retained).review
            #expect(saved?.headIDs == [paidID] && saved?.decision?.payerID == fixture.clientID && saved?.decision?.purchaseID == fixture.purchaseID)
            #expect(try endpoint.store.soloPackageBalances()[fixture.clientID]?[DevelopmentProfileCloudFixture.package] == 1)
            #expect(try endpoint.store.bookingHistory(appointmentID: retained.id) == retainedHistory)
            #expect(try endpoint.store.bookingStates().first { $0.id == retained.id }?.confirmationIDs == [originalConfirmation.id])
            #expect(try endpoint.store.bookingStates().first { $0.id == cancelled.id }?.headIDs == [cancellation.id])
        }
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: recoveredPending, expectedRemainingSessions: 1)
        let resumedGroup = try #require(try recovered.second.store.clientGroups().first)
        let next = try recovered.second.store.book(groupID: resumedGroup.id, expectedRevisionID: resumedGroup.revisionID,
            at: Self.time("2026-12-17", 660))
        let follow = try await recovered.upload(recovered.second)
        let booked = try PracticeBookingSyncWire.booking(#require(follow.first))
        #expect(follow.count == 1 && booked.kind == .create && booked.appointmentID == next.id)
        try await recovered.fetch([booked.id], on: recovered.first)
        #expect(try recovered.first.store.appointments() == [retained, next])
        #expect(try recovered.first.store.groupAttendanceSession(for: retained).review?.headIDs == [paidID])
        #expect(try recovered.first.store.soloPackageBalances()[fixture.clientID]?[DevelopmentProfileCloudFixture.package] == 1)
        try await recovered.checkCaughtUp()
    }

    @Test func approvedSeriesMoveCarriesItsDatedChangeAndRetainsTheVisitIdentityAfterRestore() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let root = try await establishStandingSlot(fixture)
        let booked = try fixture.first.store.bookStandingVisit(slotID: root.id, on: Self.time("2026-12-24").start)
        let created = try #require(try fixture.first.store.bookingHistory(appointmentID: booked.id).first)
        let selected = try #require(root.visit(on: Self.time("2026-12-17").start))
        let target = try Self.time("2026-12-17", 840)
        let preview = try fixture.first.store.previewStandingRevision(from: selected, startingAt: target, movingBookedVisits: true)
        #expect(preview.bookedChanges.map(\.id) == [booked.id])
        let moved = try Self.time("2026-12-24", 840)
        #expect(preview.bookedChanges.map(\.appointment.time) == [moved])
        let replacement = UUID()
        var captured: StandingEditReceipt?
        _ = try fixture.first.store.saveStandingRevision(preview, id: replacement, capture: { captured = $0 })
        let revision = try #require(captured)
        let submitted = try await fixture.pending(fixture.first)
        #expect(submitted.count == 2)
        #expect(submitted.filter { PracticeBookingSyncWire.recordTypes.contains($0.operation.recordType) }.map(\.operation.id) == [created.id])
        let command = try #require(submitted.first { $0.operation.recordType == PracticeStandingCommandSync.recordType })
        let stored = try PracticeStandingCommandWire.decode(command.operation.payloadJSON, id: command.operation.id, zone: .gmt)
        #expect(stored.kind == .revise)
        #expect(stored.replacement?.id == replacement)
        #expect(stored.bookings?.count == 1)
        let booking = try PracticeBookingSyncWire.booking(try #require(stored.bookings?.first))
        #expect(booking.kind == .move)
        #expect(booking.time == moved)
        #expect(booking.appointmentID == booked.id)
        #expect(booking.standingSlotID == root.id)
        #expect(booking.predecessors == [created.id])
        let pendingRecovery = try fixture.restoreLocal(from: fixture.first.store)
        #expect(try pendingCommandIDs(pendingRecovery) == [command.operation.id])
        #expect(try pendingRecovery.bookingStates().first?.time == moved)

        _ = try await fixture.upload(fixture.first)
        try await fixture.fetch([command.operation.id], on: fixture.second)
        #expect(try fixture.second.store.standingSlots() == [root])
        #expect(try fixture.second.store.bookingStates().isEmpty)
        try await fixture.fetch([created.id], on: fixture.second)
        #expect(try fixture.second.store.standingSlots().last?.id == replacement)
        #expect(try fixture.second.store.bookingStates().first?.time == moved)
        #expect(try fixture.second.store.bookingStates().first?.id == booked.id)
        #expect(Set(try fixture.second.store.bookingHistory(appointmentID: booked.id).map(\.id)) == [created.id, booking.id])
        try await fixture.checkCaughtUp()

        let undone = try fixture.first.store.restoreStandingEdit(revision, undo: true)
        let undoEntries = try await fixture.upload(fixture.first)
        #expect(undoEntries.count == 1)
        let undoEntry = try #require(undoEntries.first)
        let undo = try PracticeStandingCommandWire.decode(undoEntry.operation.payloadJSON, id: undoEntry.operation.id, zone: .gmt)
        let originalTime = try PracticeBookingSyncWire.booking(try #require(undo.bookings?.first))
        #expect(undo.toggles.map(\.effectID) == [replacement])
        #expect(undo.toggles.map(\.enabled) == [false])
        #expect(originalTime.kind == .move)
        #expect(originalTime.predecessors == [booking.id])
        #expect(originalTime.time == booked.time)
        try await fixture.fetch([undoEntry.operation.id], on: fixture.second)
        #expect(try fixture.second.store.standingSlots() == [root])
        #expect(try fixture.second.store.appointments() == [booked])

        _ = try fixture.first.store.restoreStandingEdit(undone, undo: false)
        let pendingRedo = try await fixture.pending(fixture.first)
        #expect(pendingRedo.count == 1)
        let redoEntry = try #require(pendingRedo.first)
        let redo = try PracticeStandingCommandWire.decode(redoEntry.operation.payloadJSON, id: redoEntry.operation.id, zone: .gmt)
        let newTime = try PracticeBookingSyncWire.booking(try #require(redo.bookings?.first))
        #expect(redo.parents == [undoEntry.operation.id])
        #expect(redo.toggles.map(\.enabled) == [true])
        #expect(newTime.kind == .move)
        #expect(newTime.predecessors == [originalTime.id])
        #expect(newTime.time == moved)
        let redoRecovery = try fixture.restoreLocal(from: fixture.first.store)
        #expect(try pendingCommandIDs(redoRecovery) == [redoEntry.operation.id])
        #expect(try redoRecovery.bookingStates().first?.time == moved)
        _ = try await fixture.upload(fixture.first)
        try await fixture.fetch([redoEntry.operation.id], on: fixture.second)
        #expect(try fixture.second.store.standingSlots().last?.id == replacement)
        #expect(try fixture.second.store.bookingStates().first?.time == moved)
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: fixture.second.store)
        let revised = try #require(try restored.second.store.standingSlots().last)
        let next = try #require(revised.visit(on: Self.time("2026-12-31").start))
        _ = try restored.second.store.endStandingSchedule(from: next)
        let sent = try await restored.upload(restored.second)
        try await restored.fetch(sent.map(\.operation.id), on: restored.first)
        #expect(try restored.first.store.standingSlots().last?.endsBefore == next.civilDate)
        #expect(try restored.first.store.bookingStates().first?.time == moved)
        try await restored.checkCaughtUp()
    }

    @Test func undoAndRedoCanReplayTheFirstVisitWhenItsStandingRootIsInactive() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        var captured: StandingEditReceipt?
        let series = try fixture.first.store.bookRepeatingAppointment(clientID: fixture.clientID,
            startingAt: Self.time("2026-12-10"), capture: { captured = $0 })
        let receipt = try #require(captured)
        let created = try await fixture.upload(fixture.first)
        try await fixture.fetch(created.map(\.operation.id), on: fixture.second)
        #expect(try fixture.second.store.appointments() == [series.firstVisit])

        let undone = try fixture.first.store.restoreStandingEdit(receipt, undo: true)
        let withdrawal = try await fixture.upload(fixture.first)
        #expect(withdrawal.count == 1)
        let undo = try #require(withdrawal.first)
        let toggle = try PracticeStandingCommandWire.decode(undo.operation.payloadJSON, id: undo.operation.id, zone: .gmt)
        #expect(toggle.toggles.map(\.effectID) == [series.slot.id])
        #expect(toggle.toggles.map(\.enabled) == [false])
        let change = try PracticeBookingSyncWire.booking(try #require(toggle.bookings?.first))
        #expect(change.kind == .withdraw)
        #expect(change.appointmentID == series.firstVisit.id)
        try await fixture.fetch([undo.operation.id], on: fixture.second)
        #expect(try fixture.second.store.standingSlots().isEmpty)
        #expect(try fixture.second.store.appointments().isEmpty)

        _ = try fixture.first.store.restoreStandingEdit(undone, undo: false)
        let redo = try await fixture.upload(fixture.first)
        #expect(redo.count == 1)
        try await fixture.fetch(redo.map(\.operation.id), on: fixture.second)
        #expect(try fixture.second.store.standingSlots() == [series.slot])
        #expect(try fixture.second.store.appointments() == [series.firstVisit])
        try await fixture.checkCaughtUp()
    }

    private func establishStandingSlot(_ fixture: DevelopmentProfileCloudFixture) async throws -> StandingSlot {
        let slot = try fixture.first.store.addStandingSlot(clientID: fixture.clientID, startingAt: Self.time("2026-12-10"))
        _ = try await fixture.upload(fixture.first)
        try await fixture.fetch([slot.id], on: fixture.second)
        return slot
    }

    private func pendingCommandIDs(_ store: PracticeStore) throws -> Set<UUID> {
        try store.db.read { try Set(UUID.fetchAll($0, sql: "SELECT op_id FROM \(PracticeStandingCommandSync.outbox)")) }
    }

    private func readWire(_ id: UUID, in store: PracticeStore) throws -> String? {
        try store.db.read {
            try String.fetchOne($0, sql: "SELECT payload FROM \(PracticeStandingCommandSync.table) WHERE id = ?", arguments: [id])
        }
    }

    private static func time(_ date: String, _ minute: Int = 600) throws -> AppointmentTime {
        try AppointmentTime(civilDate: date, minuteOfDay: minute, zone: .gmt, duration: 60)
    }
}
