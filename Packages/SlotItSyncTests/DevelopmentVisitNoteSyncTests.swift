import Foundation
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentVisitNoteSyncTests {
    @Test(arguments: [false, true])
    func interruptedNoteFollowsAPeerMoveButNeverACancellation(cancel: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let first = fixture.first
        let second = fixture.second
        let time = try AppointmentTime(civilDate: "2026-12-04", minuteOfDay: 540, zone: .gmt, duration: 60)
        let visit = try first.store.book(clientID: fixture.clientID, at: time)
        let booking = try await fixture.upload(first)
        try await fixture.fetch(booking.map(\.operation.id), on: second)
        let body = "Bring the practice log."
        let draft = LocalPracticeDraft(id: UUID(), kind: .sessionNote, payload: Data(body.utf8))
        try second.store.saveLocalDraft(draft)
        #expect(try await fixture.pending(second).isEmpty)
        let moved = try AppointmentTime(civilDate: "2026-12-05", minuteOfDay: 600, zone: .gmt, duration: 60)
        if cancel {
            try first.store.cancel(appointmentID: visit.id, reason: "Example cancellation")
        } else {
            _ = try first.store.move(appointmentID: visit.id, to: moved)
        }
        let changes = try await fixture.upload(first)
        try await fixture.fetch(changes.map(\.operation.id), on: second)
        let recovered = try second.store.sessionNoteDraftVisit(visitID: visit.id, slotID: nil, start: time.start,
                                                               duration: time.duration, expectedRevisionID: nil)
        #expect(try second.store.localDraft() == draft)
        if cancel {
            #expect(recovered == nil)
            try second.store.discardLocalDraft(id: draft.id)
            #expect(try second.store.appointments().isEmpty)
        } else {
            guard case .booking(let current) = recovered else {
                Issue.record("Expected the same dated booking at the new time")
                return
            }
            #expect(current.id == visit.id && current.time == moved)
            try second.store.saveSessionNote(body, for: current.id, expectedRevisionID: nil,
                                             completingDraft: draft.id, inBoundPractice: fixture.binding)
            let note = try await fixture.upload(second)
            #expect(note.count == 1)
            try await fixture.fetch(note.map(\.operation.id), on: first)
            for peer in [first, second] {
                #expect(try peer.store.appointments() == [current])
                #expect(try visibleNote(for: current, in: peer.store)?.text == body)
            }
        }
        #expect(try second.store.localDraft() == nil)
        try await fixture.checkCaughtUp()
    }

    @Test func equalOfflineEditsSettleWithOneExactDecision() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let first = fixture.first
        let second = fixture.second
        let time = try AppointmentTime(civilDate: "2026-12-04", minuteOfDay: 540, zone: .gmt, duration: 60)
        let visit = try first.store.book(clientID: fixture.clientID, at: time)
        let booking = try await fixture.upload(first)
        try await fixture.fetch(booking.map(\.operation.id), on: second)
        let body = "Identical fake visit note"
        try first.store.saveSessionNote(body, for: visit.id, expectedRevisionID: nil)
        try second.store.saveSessionNote(body, for: visit.id, expectedRevisionID: nil)
        let left = try await fixture.upload(first)
        let right = try await fixture.upload(second)
        let leftID = try #require(left.first?.operation.id)
        let rightID = try #require(right.first?.operation.id)
        #expect(leftID != rightID)
        try await fixture.fetch([rightID], on: first)
        try await fixture.fetch([leftID], on: second)

        let firstDecision = try await fixture.pending(first)
        let secondDecision = try await fixture.pending(second)
        #expect(firstDecision.count == 1)
        #expect(firstDecision == secondDecision)
        let merged = try #require(firstDecision.first)
        let proof = try PracticeSessionNoteResolutionRecords.Payload.decode(merged.operation.payloadJSON, id: merged.operation.id)
        #expect(Set(proof.parentIDs) == [leftID, rightID])
        #expect(proof.body == body)
        for peer in [first, second] {
            #expect(try peer.store.sessionNoteSyncConflictVisitIDs(for: fixture.binding).isEmpty)
            #expect(try peer.store.reviewableSessionNoteConflictVisitIDs(for: fixture.binding).isEmpty)
            #expect(try visibleNote(for: visit, in: peer.store)?.revisionID == merged.operation.id)
        }
        #expect(try await fixture.upload(first) == firstDecision)
        try await fixture.fetch([merged.operation.id], on: second)
        _ = try await fixture.upload(second)
        try await fixture.checkCaughtUp()
    }

    enum Choice: CaseIterable {
        case keepEdit, keepClear, combineOnFirst, combineOnSecond
    }

    @Test(arguments: Choice.allCases)
    func eitherDeviceCanKeepTheOtherNoteOrWriteACombinedNote(choice: Choice) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let author = fixture.first
        let peer = fixture.second
        let time = try AppointmentTime(civilDate: "2026-12-04", minuteOfDay: 540, zone: .gmt, duration: 60)
        let visit = try author.store.book(clientID: fixture.clientID, at: time)
        let booking = try await fixture.upload(author)
        try await fixture.fetch(booking.map(\.operation.id), on: peer)

        try author.store.saveSessionNote("Original fake visit note", for: visit.id, expectedRevisionID: nil)
        let pendingRoot = try await fixture.pending(author)
        #expect(pendingRoot.count == 1)
        let original = try #require(try visibleNote(for: visit, in: author.store))
        #expect(pendingRoot.map(\.operation.id) == [original.revisionID])
        let rootCopy = try fixture.restoreLocal(from: author.store)
        #expect(try visibleNote(for: visit, in: rootCopy) == original)
        #expect(try await fixture.upload(author) == pendingRoot)
        try await fixture.fetch([original.revisionID], on: peer)
        #expect(try visibleNote(for: visit, in: peer.store) == original)
        #expect(try peer.store.reviewableSessionNoteConflictVisitIDs(for: fixture.binding).isEmpty)

        try author.store.saveSessionNote("Edited on the first device", for: visit.id, expectedRevisionID: original.revisionID)
        try peer.store.saveSessionNote("", for: visit.id, expectedRevisionID: original.revisionID)
        let edit = try #require(try visibleNote(for: visit, in: author.store))
        let clear = try #require(try visibleNote(for: visit, in: peer.store))
        #expect(clear.text == nil)
        #expect(try await fixture.upload(author).map(\.operation.id) == [edit.revisionID])
        #expect(try await fixture.upload(peer).map(\.operation.id) == [clear.revisionID])
        try await fixture.fetch([edit.revisionID], on: peer)
        try await fixture.fetch([clear.revisionID], on: author)

        let heads: Set<UUID> = [edit.revisionID, clear.revisionID]
        for destination in [author, peer] {
            let review = try destination.store.reviewSessionNoteConflict(for: visit.id, binding: fixture.binding)
            guard case .choices(let choices) = review.status else {
                Issue.record("Expected the edit and clear to remain available for review")
                return
            }
            #expect(Set(choices.map(\.revisionID)) == heads)
            #expect(try destination.store.sessionNoteSyncConflictVisitIDs(for: fixture.binding) == [visit.id])
            #expect(try destination.store.reviewableSessionNoteConflictVisitIDs(for: fixture.binding) == [visit.id])
        }

        let chooseOnFirst = choice == .keepClear || choice == .combineOnFirst
        let combines = choice == .combineOnFirst || choice == .combineOnSecond
        let chooser = chooseOnFirst ? author : peer
        let other = chooseOnFirst ? peer : author
        let selected = chooseOnFirst ? clear : edit
        let combined = "First device’s observation\nA follow-up agreed on the second device."
        func decide(in store: PracticeStore, binding: PracticeSyncBinding, id: UUID = UUID()) throws -> SessionNote {
            if combines {
                return try store.resolveSessionNoteConflict(for: visit.id, writing: combined,
                    expectedHeads: heads, binding: binding, id: id)
            }
            return try store.resolveSessionNoteConflict(for: visit.id, keeping: selected.revisionID,
                expectedHeads: heads, binding: binding, id: id)
        }
        let openCopy = try fixture.restoreLocal(from: chooser.store)
        #expect(throws: SessionNoteError.changed) {
            let visible = try visibleNote(for: visit, in: openCopy)
            try openCopy.saveSessionNote("Fake edit while the note needs review", for: visit.id, expectedRevisionID: visible?.revisionID)
        }
        let restoredOpen = try await fixture.restore(from: chooser.store)
        for destination in [restoredOpen.first, restoredOpen.second] {
            let comparison = try destination.store.reviewSessionNoteConflict(for: visit.id, binding: restoredOpen.binding)
            guard case .choices(let choices) = comparison.status else {
                Issue.record("Both restored choices should still be available")
                return
            }
            #expect(Set(choices.map(\.revisionID)) == heads)
        }
        let restoredDecision = try decide(in: restoredOpen.second.store, binding: restoredOpen.binding)
        #expect(try await restoredOpen.upload(restoredOpen.second).map(\.operation.id) == [restoredDecision.revisionID])
        try await restoredOpen.fetch([restoredDecision.revisionID], on: restoredOpen.first)
        #expect(try visibleNote(for: visit, in: restoredOpen.first.store) == restoredDecision)
        try await restoredOpen.checkCaughtUp()

        let decisionID = UUID()
        let decision = try decide(in: chooser.store, binding: fixture.binding, id: decisionID)
        #expect(decision.text == (combines ? combined : selected.text))
        #expect(try chooser.store.reviewableSessionNoteConflictVisitIDs(for: fixture.binding).isEmpty)
        #expect(try decide(in: chooser.store, binding: fixture.binding, id: decisionID) == decision)
        if combines {
            #expect(throws: PracticeSyncError.operationIdentityCollision) {
                try chooser.store.resolveSessionNoteConflict(for: visit.id, writing: "Different retry text",
                    expectedHeads: heads, binding: fixture.binding, id: decisionID)
            }
        }
        let pending = try await fixture.pending(chooser)
        let envelope = try #require(pending.first)
        #expect(pending.map(\.operation.id) == [decisionID])
        #expect(envelope.operation.recordType == PracticeSessionNoteResolutionRecords.recordType)
        let proof = try PracticeSessionNoteResolutionRecords.Payload.decode(envelope.operation.payloadJSON, id: decisionID)
        #expect(Set(proof.parentIDs) == heads)
        #expect(proof.selectedHeadID == (combines ? nil : selected.revisionID))
        #expect(proof.body == (combines ? combined : selected.text))
        let restoredPending = try fixture.restoreLocal(from: chooser.store)
        #expect(try visibleNote(for: visit, in: restoredPending) == decision)

        #expect(try await fixture.upload(chooser) == pending)
        try await fixture.fetch([decisionID], on: other)
        for destination in [author, peer] {
            #expect(try visibleNote(for: visit, in: destination.store) == decision)
            #expect(try destination.store.sessionNoteSyncConflictVisitIDs(for: fixture.binding).isEmpty)
            #expect(try destination.store.reviewableSessionNoteConflictVisitIDs(for: fixture.binding).isEmpty)
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: chooser.store)
        let furtherText = "Fake follow-up after restore"
        try restored.second.store.saveSessionNote(furtherText, for: visit.id, expectedRevisionID: decisionID)
        let further = try #require(try visibleNote(for: visit, in: restored.second.store))
        #expect(try await restored.upload(restored.second).map(\.operation.id) == [further.revisionID])
        try await restored.fetch([further.revisionID], on: restored.first)
        #expect(try visibleNote(for: visit, in: restored.first.store) == further)
        #expect(further.text == furtherText)
        try await restored.checkCaughtUp()
    }

    private func visibleNote(for visit: Appointment, in store: PracticeStore) throws -> SessionNote? {
        try store.calendarSessionNotes(for: [visit], proposals: []).current[visit.id]
    }
}
