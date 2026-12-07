import Foundation
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentStandingAttentionSyncTests {
    @Test(arguments: [false, true])
    func groupOverageAndIndividualPaymentRemindersSyncIndependently(wakeOverage: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(withThirdClient: true, maximumPeople: 3)
        let first = fixture.first
        let second = fixture.second
        let payer = fixture.clientID
        let dropIn = try #require(fixture.thirdClientID)
        let members = [payer, fixture.recipientID]
        let group = try first.store.createClientGroup(memberIDs: members, defaults: .init(duration: 60, name: "Example pair"))
        let root = try await fixture.upload(first)
        try await fixture.fetch(root.map(\.operation.id), on: second)

        let account = PackagePurchaseAccount.groupBuyer(groupID: group.id, clientID: payer)
        let quote = try #require(try first.store.packagePurchaseOffer(for: account)
            .quote(.init(duration: 60, people: 2), sessions: 2, date: "2026-12-01", planID: fixture.originalPlan.id))
        let fundingID = UUID()
        #expect(try first.store.recordPackagePurchase(quote, for: account, id: fundingID) == .recorded)
        let time = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: 540, zone: .gmt, duration: 60)
        let visit = try first.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time)
        let setup = try await fixture.upload(first)
        try await fixture.fetch(setup.map(\.operation.id), on: second)
        let session = try first.store.groupAttendanceSession(for: visit)
        let outcome = try first.store.previewGroupAttendance(Set(members + [dropIn]), guestCount: 1, useSmallerPackage: true,
            additionalOwnSessions: [dropIn], in: session)
        #expect(outcome.operation.decision?.purchaseID == fundingID)
        #expect(outcome.operation.decision?.overage == .open(coveredPeople: 2))
        #expect(outcome.operation.decision?.attendeePayments == [dropIn: .needsPayment])
        let attendanceID = UUID()
        _ = try first.store.saveGroupAttendance(outcome, in: session, id: attendanceID)
        #expect(try await fixture.upload(first).map(\.operation.id) == [attendanceID])
        try await fixture.fetch([attendanceID], on: second)

        let asOf = Date(timeIntervalSince1970: 1_796_300_000)
        let overageDate = try AppointmentTime(civilDate: "2026-12-05", minuteOfDay: 540, zone: .gmt, duration: 60)
        let paymentDate = try AppointmentTime(civilDate: "2026-12-06", minuteOfDay: 540, zone: .gmt, duration: 60)
        let (hostVisit, overage) = try attention(on: first.store, client: payer, visit: visit.id, day: time.start, asOf: asOf, kind: .overage)
        let (guestVisit, payment) = try attention(on: second.store, client: dropIn, visit: visit.id, day: time.start, asOf: asOf, kind: .needsPayment)
        try first.store.setSessionAttention(overage, for: payer, on: hostVisit, sleepUntil: overageDate.start)
        try second.store.setSessionAttention(payment, for: dropIn, on: guestVisit, sleepUntil: paymentDate.start)
        let pendingOverage = try await fixture.pending(first)
        let pendingPayment = try await fixture.pending(second)
        let overageEntry = try #require(pendingOverage.first)
        let paymentEntry = try #require(pendingPayment.first)
        let hostWire = try PracticeSessionAttentionSyncWire.decode(overageEntry, zone: .gmt)
        let guestWire = try PracticeSessionAttentionSyncWire.decode(paymentEntry, zone: .gmt)
        let hostKey = try hostWire.key
        let guestKey = try guestWire.key
        #expect(pendingOverage.count == 1 && hostKey == overage.key && hostWire.wakeDate == overageDate.civilDate)
        #expect(pendingPayment.count == 1 && guestKey == payment.key && guestWire.wakeDate == paymentDate.civilDate)
        #expect(hostWire.parents.isEmpty && guestWire.parents.isEmpty)
        let hostCopy = try fixture.restoreLocal(from: first.store, expectedRemainingSessions: 3)
        let guestCopy = try fixture.restoreLocal(from: second.store, expectedRemainingSessions: 3)
        #expect(try attention(on: hostCopy, client: payer, visit: visit.id, day: time.start, asOf: asOf, kind: .overage).1.revisionID == overageEntry.operation.id)
        #expect(try attention(on: guestCopy, client: dropIn, visit: visit.id, day: time.start, asOf: asOf, kind: .needsPayment).1.revisionID == paymentEntry.operation.id)
        #expect(try await fixture.upload(first) == pendingOverage)
        #expect(try await fixture.upload(second) == pendingPayment)
        let exchanges = [(paymentEntry.operation.id, first), (overageEntry.operation.id, second)]
        for (id, peer) in wakeOverage ? exchanges : Array(exchanges.reversed()) {
            try await fixture.fetch([id], on: peer)
        }
        for peer in [first, second] {
            #expect(try attention(on: peer.store, client: payer, visit: visit.id, day: time.start, asOf: asOf, kind: .overage).1.isSleeping(at: asOf))
            #expect(try attention(on: peer.store, client: dropIn, visit: visit.id, day: time.start, asOf: asOf, kind: .needsPayment).1.isSleeping(at: asOf))
            #expect(try peer.store.sessionAttentionConflicts().isEmpty)
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: first.store, expectedRemainingSessions: 3)
        let selected = wakeOverage ? (payer, SessionAttention.Kind.overage, overageEntry.operation.id)
            : (dropIn, SessionAttention.Kind.needsPayment, paymentEntry.operation.id)
        let remaining = wakeOverage ? (dropIn, SessionAttention.Kind.needsPayment, paymentEntry.operation.id)
            : (payer, SessionAttention.Kind.overage, overageEntry.operation.id)
        let (restoredVisit, restoredIssue) = try attention(on: restored.second.store, client: selected.0, visit: visit.id,
            day: time.start, asOf: asOf, kind: selected.1)
        try restored.second.store.setSessionAttention(restoredIssue, for: selected.0, on: restoredVisit, sleepUntil: nil)
        let wake = try await restored.pending(restored.second)
        let wakeEntry = try #require(wake.first)
        let wire = try PracticeSessionAttentionSyncWire.decode(wakeEntry, zone: .gmt)
        let wakeKey = try wire.key
        #expect(wake.count == 1 && wakeKey == restoredIssue.key && wire.parents == [selected.2] && wire.wakeDate == nil)
        let wakeCopy = try fixture.restoreLocal(from: restored.second.store, expectedRemainingSessions: 3)
        #expect(try attention(on: wakeCopy, client: selected.0, visit: visit.id, day: time.start, asOf: asOf, kind: selected.1).1.revisionID == wakeEntry.operation.id)
        #expect(try await restored.upload(restored.second) == wake)
        try await restored.fetch([wakeEntry.operation.id], on: restored.first)
        for peer in [restored.first, restored.second] {
            let (_, woken) = try attention(on: peer.store, client: selected.0, visit: visit.id, day: time.start, asOf: asOf, kind: selected.1)
            let (_, sleeping) = try attention(on: peer.store, client: remaining.0, visit: visit.id, day: time.start, asOf: asOf, kind: remaining.1)
            #expect(woken.revisionID == wakeEntry.operation.id && woken.sleepUntil == nil)
            #expect(sleeping.revisionID == remaining.2 && sleeping.isSleeping(at: asOf))
            #expect(try peer.store.groupAttendanceReviews()[visit.id]?.headIDs == [attendanceID])
        }
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true], [SessionAttention.Kind.needsAttendance, .attendanceReview])
    func eitherDeviceCanKeepTheOtherReminderDate(chooseOnFirst: Bool, kind: SessionAttention.Kind) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let author = fixture.first
        let peer = fixture.second
        let time = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: 540, zone: .gmt, duration: 60)
        let early = try AppointmentTime(civilDate: "2026-12-05", minuteOfDay: 540, zone: .gmt, duration: 60)
        let late = try AppointmentTime(civilDate: "2026-12-06", minuteOfDay: 540, zone: .gmt, duration: 60)
        let asOf = Date(timeIntervalSince1970: 1_796_300_000)
        let booking = try author.store.book(clientID: fixture.clientID, at: time)
        let created = try await fixture.upload(author)
        try await fixture.fetch(created.map(\.operation.id), on: peer)
        let outcomeHeads: Set<UUID>
        if kind == .attendanceReview {
            let bookingHead = try #require(created.first?.operation.id)
            let attended = UUID(), didNotAttend = UUID()
            for (device, input, id) in [(author, AttendanceInput(.attended), attended), (peer, AttendanceInput(.noShow), didNotAttend)] {
                let preview = try device.store.previewAttendance(input, appointmentID: booking.id)
                try device.store.recordAttendance(input, appointmentID: booking.id, expectedBookingHeads: [bookingHead],
                                                  expectedDecision: preview.proposed, id: id)
                #expect(try await fixture.upload(device).map(\.operation.id) == [id])
            }
            try await fixture.fetch([attended], on: peer)
            try await fixture.fetch([didNotAttend], on: author)
            outcomeHeads = [attended, didNotAttend]
            for device in [author, peer] {
                let attendance = try device.store.attendanceReview(appointmentID: booking.id)
                #expect(attendance.hasLedgerConflict && attendance.headIDs == outcomeHeads)
            }
        } else {
            outcomeHeads = []
        }

        let (leftVisit, leftIssue) = try attention(on: author.store, client: fixture.clientID, visit: booking.id,
                                                  day: time.start, asOf: asOf, kind: kind)
        let (rightVisit, rightIssue) = try attention(on: peer.store, client: fixture.clientID, visit: booking.id,
                                                    day: time.start, asOf: asOf, kind: kind)
        try author.store.setSessionAttention(leftIssue, for: fixture.clientID, on: leftVisit, sleepUntil: early.start)
        try peer.store.setSessionAttention(rightIssue, for: fixture.clientID, on: rightVisit, sleepUntil: late.start)
        let left = try await fixture.upload(author)
        let right = try await fixture.upload(peer)
        let leftID = try #require(left.first?.operation.id)
        let rightID = try #require(right.first?.operation.id)
        try await fixture.fetch([leftID], on: peer)
        try await fixture.fetch([rightID], on: author)
        let reviews = try author.store.sessionAttentionConflicts()
        #expect(try peer.store.sessionAttentionConflicts() == reviews)
        let review = try #require(reviews.first)
        #expect(reviews.count == 1)
        #expect(review.visitID == booking.id)
        #expect(review.kind == kind)
        #expect(Set(review.options.map(\.id)) == [leftID, rightID])
        #expect(Set(review.options.compactMap(\.wakeDate)) == [early.civilDate, late.civilDate])

        let chooser = chooseOnFirst ? author : peer
        let other = chooseOnFirst ? peer : author
        let selected = chooseOnFirst ? rightID : leftID
        let wakeDay = chooseOnFirst ? late : early
        let open = try await fixture.restore(from: chooser.store)
        #expect(try open.first.store.sessionAttentionConflicts() == [review])
        #expect(try open.second.store.sessionAttentionConflicts() == [review])
        let restoredChoice = try open.second.store.resolveSessionAttentionConflict(review, keeping: selected)
        #expect(try await open.upload(open.second).map(\.operation.id) == [restoredChoice])
        try await open.fetch([restoredChoice], on: open.first)
        #expect(try open.first.store.sessionAttentionConflicts().isEmpty)
        try await open.checkCaughtUp()

        let decision = try chooser.store.resolveSessionAttentionConflict(review, keeping: selected)
        #expect(throws: SessionAttentionError.issueChanged) {
            try chooser.store.resolveSessionAttentionConflict(review, keeping: selected)
        }
        let pending = try await fixture.pending(chooser)
        #expect(pending.map(\.operation.id) == [decision])
        let envelope = try #require(pending.first)
        let choice = try PracticeSessionAttentionSyncWire.decode(envelope, zone: .gmt)
        #expect(choice.parents == [leftID, rightID])
        #expect(choice.predecessorID == selected)
        #expect(choice.wakeDate == wakeDay.civilDate)
        let copy = try fixture.restoreLocal(from: chooser.store)
        let (_, savedIssue) = try attention(on: copy, client: fixture.clientID, visit: booking.id,
                                           day: time.start, asOf: asOf, kind: kind)
        #expect(savedIssue.revisionID == decision)
        #expect(savedIssue.isSleeping(at: asOf))
        #expect(try await fixture.upload(chooser) == pending)
        try await fixture.fetch([decision], on: other)
        #expect(try other.store.sessionAttentionConflicts().isEmpty)
        let (_, syncedIssue) = try attention(on: other.store, client: fixture.clientID, visit: booking.id,
                                            day: time.start, asOf: asOf, kind: kind)
        #expect(syncedIssue == savedIssue)
        try await fixture.checkCaughtUp()
        let restored = try await fixture.restore(from: chooser.store)
        let (restoredVisit, restoredIssue) = try attention(on: restored.second.store, client: fixture.clientID, visit: booking.id,
                                                          day: time.start, asOf: asOf, kind: kind)
        try restored.second.store.setSessionAttention(restoredIssue, for: fixture.clientID, on: restoredVisit, sleepUntil: nil)
        let further = try await restored.upload(restored.second)
        #expect(further.count == 1)
        let furtherEnvelope = try #require(further.first)
        #expect(try PracticeSessionAttentionSyncWire.decode(furtherEnvelope, zone: .gmt).predecessorID == decision)
        try await restored.fetch([furtherEnvelope.operation.id], on: restored.first)
        let (_, finalIssue) = try attention(on: restored.first.store, client: fixture.clientID, visit: booking.id,
                                           day: time.start, asOf: asOf, kind: kind)
        #expect(finalIssue.revisionID == furtherEnvelope.operation.id)
        #expect(finalIssue.sleepUntil == nil)
        for device in [restored.first, restored.second] {
            let attendance = try device.store.attendanceReview(appointmentID: booking.id)
            #expect(attendance.headIDs == outcomeHeads && attendance.hasLedgerConflict == (kind == .attendanceReview))
        }
        try await restored.checkCaughtUp()
    }

    @Test func snoozingAnUnbookedRepeatWaitsForTheSeriesAndCanBeWokenAfterRestore() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let author = fixture.first
        let peer = fixture.second
        let time = try AppointmentTime(civilDate: "2026-12-06", minuteOfDay: 540, zone: .gmt, duration: 60)
        let wakeTime = try AppointmentTime(civilDate: "2026-12-07", minuteOfDay: 540, zone: .gmt, duration: 60)
        let asOf = Date(timeIntervalSince1970: 1_796_300_000)
        let weekday = author.store.sessionCalendar.component(.weekday, from: time.start)
        try author.store.setWeeklyAvailability(WeeklyAvailability(weekday: weekday, window: 1200..<1320), for: fixture.clientID)
        let availability = try await fixture.upload(author)
        try await fixture.fetch(availability.map(\.operation.id), on: peer)
        let slot = try author.store.addStandingSlot(clientID: fixture.clientID, startingAt: time)
        let occurrence = try #require(slot.visit(on: time.start))

        let (visit, issue) = try attention(on: author.store, client: fixture.clientID, visit: occurrence.id, day: time.start, asOf: asOf)
        #expect(issue.sleepUntil == nil)
        try author.store.setSessionAttention(issue, for: fixture.clientID, on: visit, sleepUntil: wakeTime.start)
        let root = try await fixture.upload(author)
        #expect(root.map(\.operation.id) == [slot.id])
        try await fixture.fetch([slot.id], on: peer)

        let pending = try await fixture.pending(author)
        #expect(pending.count == 1)
        let snooze = try #require(pending.first)
        let wire = try PracticeSessionAttentionSyncWire.decode(snooze, zone: .gmt)
        #expect(wire.visitID == occurrence.id)
        #expect(wire.wakeDate == wakeTime.civilDate)
        #expect(wire.predecessorID == nil)
        let pendingRestored = try fixture.restoreLocal(from: author.store)
        let (_, localIssue) = try attention(on: pendingRestored, client: fixture.clientID, visit: occurrence.id, day: time.start, asOf: asOf)
        #expect(localIssue.revisionID == snooze.operation.id)
        #expect(localIssue.isSleeping(at: asOf))
        #expect(try await fixture.upload(author) == pending)
        try await fixture.fetch([snooze.operation.id], on: peer)
        let (_, syncedIssue) = try attention(on: peer.store, client: fixture.clientID, visit: occurrence.id, day: time.start, asOf: asOf)
        #expect(syncedIssue == localIssue)
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: author.store)
        let (restoredVisit, restoredIssue) = try attention(on: restored.second.store, client: fixture.clientID,
                                                          visit: occurrence.id, day: time.start, asOf: asOf)
        #expect(restoredIssue == syncedIssue)
        try restored.second.store.setSessionAttention(restoredIssue, for: fixture.clientID, on: restoredVisit, sleepUntil: nil)
        let sent = try await restored.upload(restored.second)
        #expect(sent.count == 1)
        let woke = try #require(sent.first)
        let wake = try PracticeSessionAttentionSyncWire.decode(woke, zone: .gmt)
        #expect(wake.visitID == occurrence.id)
        #expect(wake.predecessorID == snooze.operation.id)
        #expect(wake.wakeDate == nil)
        try await restored.fetch([woke.operation.id], on: restored.first)
        let (_, final) = try attention(on: restored.first.store, client: fixture.clientID, visit: occurrence.id, day: time.start, asOf: asOf)
        #expect(!final.isSleeping(at: asOf))
        #expect(final.revisionID == woke.operation.id)
        try await restored.checkCaughtUp()
    }

    private func attention(on store: PracticeStore, client: UUID, visit id: UUID, day: Date, asOf: Date,
                           kind: SessionAttention.Kind = .needsNewTime)
        throws -> (SessionVisit, SessionAttention) {
        let rows = try store.sessionVisits(for: client, projecting: [day])
        let visit = try #require(rows.first { $0.id == id })
        let issue = try #require(visit.attentionIssues(at: asOf).first { $0.kind == kind })
        return (visit, issue)
    }
}
