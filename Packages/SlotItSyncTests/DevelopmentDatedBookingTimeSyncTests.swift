import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentDatedBookingTimeSyncTests {
    private enum RivalEdit: CaseIterable { case laterMove, cancellation }

    @Test(arguments: [(false, false), (false, true), (true, false), (true, true)], RivalEdit.allCases)
    private func datedBookingMovesAndCancellationsRetainTheirCivilValuesAcrossRecovery(
        scenario: (groupBooking: Bool, chooseOnFirst: Bool), rival: RivalEdit
    ) async throws {
        let (groupBooking, chooseOnFirst) = scenario
        let zone = try #require(TimeZone(identifier: "America/New_York"))
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: groupBooking ? 2 : 1, timeZone: zone)
        let first = fixture.first
        let second = fixture.second
        let chooser = chooseOnFirst ? first : second
        let other = chooseOnFirst ? second : first
        let pricing = try first.store.sessionPricing()
        _ = try first.store.editSessionPricing(.init(durations: [45, 60, 75], maximumPeople: groupBooking ? 2 : 1,
            plans: pricing.settings.plans), expectedRevisionID: pricing.revisionID)
        let group = try groupBooking ? first.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
            defaults: .init(duration: 60, name: "Example booking partners")) : nil
        let setup = try await fixture.upload(first)
        try await fixture.fetch(setup.map(\.operation.id), on: second)
        #expect(first.store.timeZone == zone && second.store.timeZone == zone)

        let initialTime = try AppointmentTime(civilDate: "2027-01-12", minuteOfDay: 555, zone: zone, duration: 45)
        let visit: Appointment
        if let group {
            visit = try first.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: initialTime)
        } else {
            visit = try first.store.book(clientID: fixture.clientID, at: initialTime)
        }
        let pendingBook = try await fixture.pending(first)
        #expect(pendingBook.count == 1)
        let created = try checkBooking(#require(pendingBook.first), kind: .create, time: initialTime, visit: visit, parents: [])
        let recoveredBook = try fixture.restoreLocal(from: first.store)
        let createIDs = try await recoveredBook.db.read { try UUID.fetchAll($0, sql: "SELECT op_id FROM appointment_outbox") }
        #expect(createIDs == [created.id])
        #expect(recoveredBook.timeZone == zone)
        #expect(try recoveredBook.appointments() == [visit])
        #expect(try recoveredBook.bookingHistory(appointmentID: visit.id) == [created])
        #expect(try await fixture.upload(first) == pendingBook)
        try await fixture.fetch([created.id], on: second)
        #expect(try second.store.appointments() == [visit])

        let winter = try AppointmentTime(civilDate: "2027-02-09", minuteOfDay: 785, zone: zone, duration: 60)
        let summer = try AppointmentTime(civilDate: "2027-07-13", minuteOfDay: 910, zone: zone, duration: 75)
        #expect(zone.secondsFromGMT(for: winter.start) != zone.secondsFromGMT(for: summer.start))
        let independentID: UUID
        if let group {
            independentID = try chooser.store.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID,
                defaults: .init(duration: 75, name: "Example group rename")).revisionID
        } else {
            independentID = try fixture.edit(chooser) { $0.notes = "Independent fake booking note" }
        }

        let secondTime = rival == .cancellation ? initialTime : summer
        let reason = "Fake client cancelled the visit"
        let moves = rival == .cancellation ? [(first, winter)] : [(first, winter), (second, summer)]
        for (author, time) in moves {
            let preview = try author.store.previewBookingMove(appointmentID: visit.id, to: time)
            #expect(preview.changes.map(\.originalTime) == [initialTime])
            let moved = try author.store.saveBookingMove(preview)
            #expect(moved.map(\.id) == [visit.id] && moved.map(\.time) == [time])
        }
        if rival == .cancellation {
            try second.store.cancelUnrecordedBooking(visit, expectedRevisionIDs: [created.id], reason: reason)
        }
        let firstBatch = try await fixture.pending(first)
        let secondBatch = try await fixture.pending(second)
        let firstMove = try checkBooking(#require(firstBatch.first { PracticeBookingSyncWire.recordTypes.contains($0.operation.recordType) }),
            kind: .move, time: winter, visit: visit, parents: [created.id])
        let secondEdit = try checkBooking(#require(secondBatch.first { PracticeBookingSyncWire.recordTypes.contains($0.operation.recordType) }),
            kind: rival == .cancellation ? .cancel : .move, time: secondTime, visit: visit, parents: [created.id])
        #expect(firstMove.observedOutcomeHeads == (groupBooking ? nil : []))
        if rival == .cancellation {
            #expect(secondEdit.reason == reason)
        } else {
            #expect(secondEdit.observedOutcomeHeads == (groupBooking ? nil : []))
        }
        #expect(Set((firstBatch + secondBatch).map(\.operation.id)) == [firstMove.id, secondEdit.id, independentID])
        for (author, edit) in [(first, firstMove), (second, secondEdit)] {
            let local = try fixture.restoreLocal(from: author.store)
            let pending = try await local.db.read { try UUID.fetchAll($0, sql: "SELECT op_id FROM appointment_outbox") }
            #expect(pending == [edit.id])
            #expect(local.timeZone == zone)
            #expect(try local.bookingHistory(appointmentID: visit.id).contains(edit))
            #expect(try local.appointments().map(\.time) == (edit.isCancelled ? [] : [edit.time]))
        }
        #expect(try await fixture.upload(first) == firstBatch)
        #expect(try await fixture.upload(second) == secondBatch)
        try await fixture.fetch(secondBatch.map(\.operation.id), on: first)
        try await fixture.fetch(firstBatch.map(\.operation.id), on: second)
        let competing: Set<UUID> = [firstMove.id, secondEdit.id]
        for peer in [first, second] {
            let review = try #require(try peer.store.bookingStates().first)
            #expect(review.id == visit.id && review.phase == .conflict && review.headIDs == competing)
            #expect(review.heldTimes.count == 2 && review.heldTimes.contains(winter) && review.heldTimes.contains(secondTime))
            #expect(review.heads.allSatisfy { $0.group == visit.group })
        }
        let open = try fixture.restoreLocal(from: chooser.store)
        #expect(try open.bookingStates().first?.headIDs == competing)
        #expect(try open.bookingStates().first?.heldTimes.count == 2)

        let picked = chooseOnFirst ? secondEdit : firstMove
        try chooser.store.resolveBookingConflict(appointmentID: visit.id, expectedHeads: competing, choosing: picked.id)
        let pendingChoice = try await fixture.pending(chooser)
        let choice = try checkBooking(#require(pendingChoice.first), kind: picked.isCancelled ? .resolveCancellation : .resolve,
                                      time: picked.time, visit: visit, parents: competing)
        #expect(pendingChoice.count == 1 && choice.chosenOperationID == picked.id)
        #expect(choice.reason == picked.reason)
        let choiceCopy = try fixture.restoreLocal(from: chooser.store)
        let choiceIDs = try await choiceCopy.db.read { try UUID.fetchAll($0, sql: "SELECT op_id FROM appointment_outbox") }
        #expect(choiceIDs == [choice.id])
        #expect(try choiceCopy.bookingStates().first?.headIDs == [choice.id])
        #expect(try choiceCopy.appointments().map(\.time) == (picked.isCancelled ? [] : [picked.time]))
        #expect(try await fixture.upload(chooser) == pendingChoice)
        try await fixture.fetch([choice.id], on: other)
        let exactHistory: Set<UUID> = [created.id, firstMove.id, secondEdit.id, choice.id]
        for peer in [chooser, other] {
            try checkIndependentEdit(on: peer.store, groupBooking: groupBooking, clientID: fixture.clientID)
            #expect(Set(try peer.store.bookingHistory(appointmentID: visit.id).map(\.id)) == exactHistory)
            #expect(try peer.store.bookingStates().first?.headIDs == [choice.id])
            #expect(try peer.store.bookingStates().first?.phase == (picked.isCancelled ? .cancelled : .scheduled))
            #expect(try peer.store.bookingStates().first?.heldTimes.isEmpty == true)
            #expect(try peer.store.bookingStates().first?.group == visit.group)
        }
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: choiceCopy)
        let appointment: Appointment
        if picked.isCancelled {
            if let group {
                let current = try #require(try recovered.second.store.clientGroups().first { $0.id == group.id })
                appointment = try recovered.second.store.book(groupID: current.id, expectedRevisionID: current.revisionID, at: picked.time)
            } else {
                appointment = try recovered.second.store.book(clientID: fixture.clientID, at: picked.time)
            }
            let update = try await recovered.upload(recovered.second)
            let replacement = try checkBooking(#require(update.first), kind: .create, time: picked.time, visit: appointment, parents: [])
            #expect(update.count == 1 && appointment.id != visit.id)
            try await recovered.fetch([replacement.id], on: recovered.first)
            #expect(try recovered.first.store.bookingStates().first { $0.id == visit.id }?.phase == .cancelled)
        } else {
            appointment = try #require(try recovered.second.store.appointments().first)
            try recovered.second.store.setBookingConfirmation(true, for: appointment, expectedRevisionIDs: [choice.id])
            let update = try await recovered.upload(recovered.second)
            let confirmed = try checkBooking(#require(update.first), kind: .confirm, time: picked.time, visit: visit, parents: [choice.id])
            #expect(update.count == 1)
            try await recovered.fetch([confirmed.id], on: recovered.first)
            #expect(try recovered.first.store.bookingStates().first?.confirmationIDs == [confirmed.id])
        }
        #expect(recovered.first.store.timeZone == zone)
        #expect(try recovered.first.store.appointments() == [appointment])
        try checkIndependentEdit(on: recovered.first.store, groupBooking: groupBooking, clientID: fixture.clientID)
        try await recovered.checkCaughtUp()
    }

    private func checkBooking(_ entry: PracticeSyncStoredOperation, kind: BookingOperation.Kind, time: AppointmentTime,
                              visit: Appointment, parents: Set<UUID>) throws -> BookingOperation {
        let operation = try PracticeBookingSyncWire.booking(entry)
        let payload = try #require(try JSONSerialization.jsonObject(with: Data(entry.operation.payloadJSON.utf8)) as? [String: Any])
        #expect(entry.operation.recordType == (visit.group == nil ? PracticeBookingSyncWire.recordType : PracticeBookingSyncWire.groupRecordType))
        #expect(payload["civilDate"] as? String == time.civilDate)
        #expect(payload["minuteOfDay"] as? Int == time.minuteOfDay)
        #expect(payload["timeZone"] as? String == time.zone.identifier)
        #expect(payload["duration"] as? Int == time.duration)
        #expect(operation.kind == kind && operation.appointmentID == visit.id && operation.clientID == visit.client.id)
        #expect(operation.time == time && operation.group == visit.group && operation.predecessors == parents)
        #expect(operation.standingSlotID == nil && operation.occurrenceDate == nil)
        return operation
    }

    private func checkIndependentEdit(on store: PracticeStore, groupBooking: Bool, clientID: UUID) throws {
        if groupBooking {
            #expect(try store.clientGroups().first?.defaults.name == "Example group rename")
            #expect(try store.clientGroups().first?.defaults.duration == 75)
        } else {
            #expect(try store.clientProfile(id: clientID).details.notes == "Independent fake booking note")
        }
    }
}
