import Foundation
import SlotItDomain
import SlotItStore
import Testing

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

    let correctionMenus = try await reader.read { try $0.attendanceCorrectionMenus(for: [first.id, second.id]) }
    let original = try writer.previewAttendanceCorrections(for: first, replacements: [nil])
    #expect(correctionMenus[first.id]?.map(\.impact) == original.map(\.impact))
    #expect(correctionMenus[first.id]?.map(\.outcomeHeads) == original.map(\.outcomeHeads))
    #expect(correctionMenus[second.id] == nil)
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
    let menus = try await reader.read { try $0.attendanceCorrectionMenus(for: [first.id]) }
    #expect(menus[first.id]?.contains { $0.replacement?.kind == .attended } == true)
    let history = try await reader.read { try $0.sessionVisits(for: client.id, projecting: []) }
    #expect(history.first { $0.id == first.id }?.outcome == .noShow)
    let period = DateInterval(start: first.time.start, end: next.time.end)
    let report = try await reader.read { try $0.practiceOverview(in: period) }
    #expect(report.visits.first { $0.id == first.id }?.status == .missed)
    let attention = try await reader.read { try $0.sessionAttentionSummary() }
    #expect(!attention.clientIDs.contains(client.id))
}
