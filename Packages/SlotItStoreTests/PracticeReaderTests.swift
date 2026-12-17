import Foundation
import GRDB
import SlotItDomain
import SlotItStore
import Testing

@Test func dayAttendanceReadsThePlanChargeAndPaymentSettingTogether() async throws {
    let practice = LedgerPractice()
    let writer = try practice.open()
    let reader = try PracticeReader(url: practice.database)
    let pair = GroupPackage(duration: 60, people: 2)
    let plan = SessionPricing.Plan(name: "Pair", prices: [.init(duration: 60, people: 2, cents: 8_000)])
    try writer.saveSessionPricing(.init(durations: [60], maximumPeople: 2, plans: [plan]), expectedRevisionID: nil)
    let host = try writer.addClient(name: "Avery Example").id
    let free = try writer.addClientProfile(name: "Sam Example", details: .init(noCharge: true)).client.id
    let visit = try writer.book(clientID: host, at: practice.time(540, duration: 60))
    let offer = try writer.packagePurchaseOffer(for: .personal(host))
    let receipt = try #require(offer.quote(pair, sessions: 1, date: practice.date))
    _ = try writer.recordPackagePurchase(receipt, for: .personal(host))
    let guest = PlannedDropIn(person: .guest)
    try writer.savePlannedAttendees([], oneTimeDropIns: [guest],
        review: writer.reviewPlannedAttendees(for: .booking(visit)), id: UUID())
    let before = try await reader.read { try $0.dayAttendanceSnapshot() }
    #expect(before.plans?.dropIns[visit.id] == [guest])
    #expect(before.attendance?.noChargeClientIDs == [free])
    #expect(before.attendance?.tracksPayments == true)
    #expect(before.attendance?.packages[host] == [pair: 1])
    #expect(before.attendance?.shared[visit.id]?.decision == nil)

    try writer.saveAttendanceRoster(.record([host], guests: 1), in: writer.attendanceRosterSession(for: visit))
    let charged = try await reader.read { try $0.dayAttendanceSnapshot() }
    #expect(charged.attendance?.shared[visit.id]?.decision?.headcount == 2)
    #expect(charged.attendance?.packages[host] == [pair: 0])
    try writer.saveAttendanceRoster(.clear, in: writer.attendanceRosterSession(for: visit))
    try writer.setTracksPayments(false)
    let cleared = try await reader.read { try $0.dayAttendanceSnapshot() }
    #expect(cleared.attendance?.shared[visit.id]?.decision == nil)
    #expect(cleared.attendance?.tracksPayments == false)
    #expect(cleared.attendance?.packages[host] == [pair: 1])
    #expect(cleared.plans?.dropIns[visit.id] == [guest])
}

@Test func dayAttendanceKeepsReadableDetailsAndRecoversOnRetry() async throws {
    let practice = LedgerPractice()
    let writer = try practice.open()
    let reader = try PracticeReader(url: practice.database)
    let client = try writer.addClient(name: "Avery Example")
    let visit = try writer.book(clientID: client.id, at: practice.time(540))
    try writer.recordAttendance(.init(.attended), appointmentID: visit.id)
    try writer.saveSessionNote("Check the schedule", for: visit.id, expectedRevisionID: nil)
    let db = try DatabaseQueue(path: practice.database.path)
    let badID = UUID()
    try await db.write {
        try $0.execute(sql: "INSERT INTO ledger_op (id, created_at, payload) VALUES (?, 0, X'00')", arguments: [badID])
    }
    let missingAttendance = try await reader.read { try $0.dayAttendanceSnapshot() }
    #expect(missingAttendance.attendance == nil)
    #expect(missingAttendance.plans != nil)
    let notes = try await reader.read { try $0.calendarSessionNotes(for: [visit], proposals: [], includingPrevious: false) }
    #expect(notes.current[visit.id]?.text == "Check the schedule")
    try await db.write {
        try $0.execute(sql: "DELETE FROM ledger_op WHERE id = ?", arguments: [badID])
        try $0.execute(sql: "INSERT INTO planned_attendees_revision (id, visit_id, away) VALUES (?, ?, X'00')",
                       arguments: [badID, visit.id])
    }
    let missingPlan = try await reader.read { try $0.dayAttendanceSnapshot() }
    #expect(missingPlan.plans == nil)
    #expect(missingPlan.attendance?.solo[visit.id]?.decision?.kind == .attended)
    try await db.write { try $0.execute(sql: "DELETE FROM planned_attendees_revision WHERE id = ?", arguments: [badID]) }
    let retried = try await reader.read { try $0.dayAttendanceSnapshot() }
    #expect(retried.plans != nil)
    #expect(retried.attendance?.solo[visit.id]?.decision?.kind == .attended)
    #expect(retried.attendance?.sessions[client.id]?.usedQuarterUnits == 4)
}

@Test func aBackgroundWorkspaceReadSeesCommittedAttendanceAndTheSelectedClient() async throws {
    let fixture = VacancyPractice()
    let cutoff = try fixture.time("2026-12-01", at: 900).start
    let writer = try PracticeStore(url: fixture.database, initialTimeZone: .gmt, now: { cutoff })
    let reader = try PracticeReader(url: fixture.database, now: { cutoff })
    let taylor = try writer.addClient(name: "Taylor Example")
    let avery = try writer.addClient(name: "Avery Example")
    let first = try writer.book(clientID: taylor.id, at: fixture.time("2026-11-29", at: 540))
    let second = try writer.book(clientID: avery.id, at: fixture.time("2026-11-30", at: 540))
    let initial = try await reader.read { try $0.workspaceSnapshot() }
    #expect(initial.profiles == (try writer.clientProfiles()))
    #expect(initial.appointments == (try writer.appointments()))
    #expect(initial.bookings == (try writer.bookingStates()))
    #expect(initial.attendanceReviews == (try writer.attendanceReviews()))
    #expect(initial.sessionBalances == (try writer.sessionBalances()))
    #expect(initial.soloPackageBalances == (try writer.soloPackageBalances()))

    let firstLog = try await reader.read { try $0.sessionVisits(for: taylor.id, projecting: []) }
    #expect(firstLog.map(\.id) == [first.id] && firstLog.first?.outcome == nil)
    _ = try await reader.read { try $0.calendarSessionNotes(for: [first, second], proposals: []) }
    let request = UUID()
    let saved = try writer.recordAttendance(.init(.attended), for: first, id: request)
    #expect(try writer.recordAttendance(.init(.attended), for: first, id: request) == saved)
    try writer.saveSessionNote("Walk through the new schedule", for: second.id, expectedRevisionID: nil)
    let secondLog = try await reader.read { try $0.sessionVisits(for: avery.id, projecting: []) }
    #expect(secondLog.map(\.id) == [second.id] && secondLog.first?.note?.text == "Walk through the new schedule")

    let clears = try await reader.read { try $0.previewAttendanceCorrections(for: first, replacements: [nil]) }
    let clear = try #require(clears.first)
    #expect(clear.outcomeHeads == [request])
    #expect(clear.impact == (try writer.previewAttendanceCorrection(appointmentID: first.id,
        expectedHeads: [request], replacement: nil)))
    await #expect(throws: AttendanceError.outcomeChanged) {
        try await reader.read { try $0.previewAttendanceCorrections(for: second, replacements: [nil]) }
    }
    let after = try await reader.read { try $0.workspaceSnapshot() }
    #expect(after.attendanceReviews[first.id]?.decision?.kind == .attended)
    #expect(after.sessionBalances[taylor.id]?.usedQuarterUnits == 4)
    #expect(after.sessionBalances[avery.id]?.usedQuarterUnits == 0)
    #expect(after.appointments == initial.appointments)
    let updated = try await reader.read { try $0.attendanceSnapshot() }
    #expect(updated.solo == after.attendanceReviews && updated.shared == after.groupAttendanceReviews)
    #expect(updated.sessions == after.sessionBalances && updated.packages == after.soloPackageBalances)
    let moved = try writer.move(appointmentID: second.id, to: fixture.time("2026-11-30", at: 660))
    #expect(throws: BookingError.appointmentChanged) {
        try writer.recordAttendance(.init(.attended), for: second)
    }
    #expect(try writer.attendanceReview(appointmentID: second.id).decision == nil)
    let last = try await reader.read { try $0.workspaceSnapshot() }
    #expect(last.appointments.contains(moved))
    #expect(last.bookings.first { $0.id == second.id }?.time == moved.time)
    let notes = try await reader.read { try $0.calendarSessionNotes(for: [moved], proposals: []) }
    #expect(notes.current[second.id]?.text == "Walk through the new schedule")
}

@Test func aNoShowUpdatesDerivedReadsBeforeTheWorkspaceBalancesReload() async throws {
    let fixture = VacancyPractice()
    let cutoff = try fixture.time("2026-12-01", at: 900).start
    let store = try PracticeStore(url: fixture.database, initialTimeZone: .gmt, now: { cutoff })
    let reader = try PracticeReader(url: fixture.database, now: { cutoff })
    let client = try store.addClient(name: "Taylor Example")
    let first = try store.book(clientID: client.id, at: fixture.time("2026-12-01", at: 540))
    let next = try store.book(clientID: client.id, at: fixture.time("2026-12-02", at: 540))
    try store.saveSessionNote("Check next time", for: first.id, expectedRevisionID: nil)
    let initial = try await reader.read { try $0.attendanceSnapshot() }
    #expect(initial.solo[first.id] == nil)
    let before = try await reader.read { try $0.calendarSessionNotes(for: [next], proposals: []) }
    #expect(before.previous[next.id]?.text == "Check next time")

    let decision = try store.recordAttendance(.init(.noShow), for: first)
    #expect(decision.kind == .noShow)
    let notes = try await reader.read { try $0.calendarSessionNotes(for: [next], proposals: []) }
    #expect(notes.previous[next.id] == nil)
    let corrections = try await reader.read { try $0.previewAttendanceCorrections(for: first, replacements: [.init(.attended)]) }
    #expect(corrections.first?.impact.proposed?.kind == .attended)
    let history = try await reader.read { try $0.sessionVisits(for: client.id, projecting: []) }
    #expect(history.first { $0.id == first.id }?.outcome == .noShow)
    let period = DateInterval(start: first.time.start, end: next.time.end)
    let report = try await reader.read { try $0.practiceOverview(in: period) }
    #expect(report.visits.first { $0.id == first.id }?.status == .missed)
    let attention = try await reader.read { try $0.sessionAttentionSummary() }
    #expect(!attention.clientIDs.contains(client.id))
}
