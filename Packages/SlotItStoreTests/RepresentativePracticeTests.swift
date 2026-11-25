import Foundation
import GRDB
import SlotItDomain
import SlotItStore
import Testing

@Test(.enabled(if: ProcessInfo.processInfo.environment["SLOTIT_VERIFY_PRACTICE"] == "1"))
func verifyRepresentativePractice() throws {
    let fixture = try RepresentativePractice()
    let issueDate = "2026-11-25"
    let forecastWeek = try fixture.days(startingAt: "2026-11-23")
    let vacancyDays = try ["2026-11-25", "2026-12-02", "2026-12-09", "2026-12-16"].map { try fixture.time($0, 720).start }
    var store = try fixture.open()
    let setupStart = ContinuousClock.now
    let clients = try (0..<30).map { index in
        try store.addClientProfile(name: "Example Client \(index + 1)", details: ClientDetails(notes: "Fake verification record")).client
    }
    let calendarDays = try fixture.days(startingAt: "2026-08-03")
    var slots = try clients.enumerated().map { index, client in
        try store.addStandingSlot(clientID: client.id, startingAt: AppointmentTime(
            day: calendarDays[index / 6], minuteOfDay: 480 + 90 * (index % 6),
            zone: fixture.zone, duration: index == 14 || index == 17 ? 90 : 60 + 15 * (index % 3)
        ))
    }
    for offset in 0..<3 {
        slots.append(try store.addStandingSlot(clientID: clients[offset].id, startingAt: AppointmentTime(
            day: calendarDays[3], minuteOfDay: 1020 + 60 * offset, zone: fixture.zone, duration: 60
        )))
        slots.append(try store.addStandingSlot(clientID: clients[offset + 6].id, startingAt: AppointmentTime(
            day: calendarDays[0], minuteOfDay: 1020 + 60 * offset, zone: fixture.zone, duration: 60
        )))
    }

    var history: [[Appointment]] = []
    for week in 0..<16 {
        let days = calendarDays.map { fixture.calendar.date(byAdding: .day, value: 7 * week, to: $0)! }
        let selection = days.flatMap { day in slots.compactMap { $0.visit(on: day) } }
        #expect(selection.count == 36)
        history.append(try store.bookStandingVisits(selection))
    }
    print("PRACTICE booked 16 weeks in \(fixture.milliseconds(setupStart.duration(to: .now))) ms")

    // Reproduce the prior schema at realistic size, then recover its actual migration snapshot.
    let legacy = try DatabaseQueue(path: fixture.database.path)
    try legacy.write { db in
        try db.execute(sql: """
            DROP TABLE ledger_outbox;
            DROP TABLE ledger_op;
            DELETE FROM grdb_migrations WHERE identifier = 'attendance-and-prepaid-ledger';
            UPDATE client_profile_op SET name = 'Updated Example Client' WHERE client_id = ?;
            """, arguments: [clients[0].id])
    }
    store = try fixture.open()
    #expect(try store.clients().count == 30)
    #expect(try store.clientProfile(id: clients[0].id).client.name == "Updated Example Client")
    #expect(Set(try store.appointments().map(\.id)) == Set(history.flatMap { $0 }.map(\.id)))
    #expect(try store.ledgerHistory().isEmpty)
    let backup = try #require(FileManager.default.contentsOfDirectory(at: fixture.directory, includingPropertiesForKeys: nil)
        .first { $0.pathExtension == "sqlite" && $0.lastPathComponent.contains(".before-attendance-and-prepaid-ledger.") })
    let recovery = fixture.directory.appending(path: "recovered-migration.sqlite")
    try FileManager.default.copyItem(at: backup, to: recovery)
    try fixture.verifyIntegrity(at: recovery)
    let recovered = try fixture.open(at: recovery)
    #expect(try recovered.clients() == store.clients())
    #expect(try recovered.appointments() == store.appointments())
    #expect(try fixture.counts(at: recovery) == fixture.counts())
    #expect(try recovered.bookingHistory(appointmentID: history[0][0].id).first?.occurrenceDate == history[0][0].time.civilDate)

    try store.setPracticeBilling(PracticeBilling(visitRate: 8_000, guest: GuestTerms(price: 2_000, usage: .quarter)))
    var purchases: [UUID] = []
    for (index, client) in clients.enumerated() {
        let purchase = try store.recordPurchase(SessionPurchase(date: "2026-08-01", sessions: 36, amount: 250_000,
                                                                listedRate: 8_000), clientID: client.id)
        purchases.append(purchase)
        if index % 5 == 0 {
            try store.setClientBilling(ClientBilling(visitRate: 9_000), clientID: client.id)
        }
    }
    try store.setVisitGuest(VisitGuest(attending: true), appointmentID: history[0][0].id)
    for (week, appointments) in history.enumerated() {
        let cancelled = appointments[35]
        try store.cancelBookingRecordingOutcome(appointmentID: cancelled.id, reason: "Fake client away",
                                               outcome: AttendanceInput(.onTimeCancellation))
        try store.reconcileAttendance(Dictionary(uniqueKeysWithValues: appointments.dropLast().enumerated().map { offset, booking in
            (booking.id, AttendanceInput((week + offset) % 13 == 12 ? .noShow : .attended))
        }))
    }
    #expect(try store.attendanceReview(appointmentID: history[0][0].id).decision?.quarterUnits == 5)
    #expect(try store.attendanceReview(appointmentID: history[0][0].id).decision?.value == 11_000)
    let balance = try store.sessionBalance(for: clients[0].id)
    #expect(balance.purchased == 36 && balance.usedQuarterUnits > 0 && balance.remainingQuarterUnits > 0)
    #expect(try store.dailyValue(on: "2026-08-01").paymentsCollected == 7_500_000)
    #expect(try store.dailyValue(on: "2026-08-03").recorded == 76_000)

    try store.saveClientAbsence(clientID: clients[14].id, firstDate: issueDate, lastDate: "2026-12-16")
    try store.setWeeklyAvailability(WeeklyAvailability(weekday: 4, window: 660..<1050, preference: 660..<750),
                                    for: clients[17].id)
    let weekStart = try #require(forecastWeek.first)
    let weekEnd = try #require(forecastWeek.last)
    let historicalDay = try fixture.time("2026-11-18", 720).start
    let beforeReads = try fixture.counts()
    let suggested = try store.previewVacancyMoves(on: vacancyDays, movingSlotID: slots[17].id)
    #expect(suggested.map(\.destination.minuteOfDay) == [660, 660, 660, 660])
    try fixture.measure("calendar day") { () throws in
        let date = "2026-11-18"
        let appointments = try store.appointments().filter { $0.time.civilDate == date }
        let proposed = try store.projectedStandingVisits(on: historicalDay)
        #expect(appointments.count == 6 && proposed.isEmpty)
    }
    let individualDays = try forecastWeek.map { try store.projectedStandingVisits(on: $0) }
    #expect(try store.projectedStandingVisits(on: forecastWeek.reversed()) == Array(individualDays.reversed()))
    try fixture.measure("calendar week") { () throws in
        let dates = Set(forecastWeek.map(fixture.dateKey))
        _ = try store.appointments().filter { dates.contains($0.time.civilDate) }
        let proposals = try store.projectedStandingVisits(on: forecastWeek).flatMap { $0 }
        #expect(proposals.count == 35)
    }
    try fixture.measure("week booking preview", repetitions: 12) { () throws in
        let preview = try store.previewStandingBookings(firstDate: weekStart, lastDate: weekEnd)
        #expect(preview.filter { $0.issue == nil }.count == 35)
    }
    try fixture.measure("four vacancy suggestions") { () throws in
        #expect(try store.previewVacancyMoves(on: vacancyDays, movingSlotID: slots[17].id) == suggested)
    }
    try fixture.measure("historical daily value") { () throws in
        #expect(try store.dailyValue(on: "2026-08-03").recorded == 76_000)
    }
    try fixture.measure("client balance") { () throws in
        #expect(try store.sessionBalance(for: clients[0].id) == balance)
    }
    #expect(try fixture.counts() == beforeReads)

    // Interrupt after the first write in a two-visit transaction.
    let two = [suggested[0], suggested[2]]
    let injection = try DatabaseQueue(path: fixture.database.path)
    try injection.write { db in
        try db.execute(sql: """
            CREATE TRIGGER verify_interruption BEFORE INSERT ON appointment_outbox
            WHEN (SELECT civil_date FROM appointment_op WHERE id = NEW.op_id) = '2026-12-09'
            BEGIN SELECT RAISE(ABORT, 'test interruption'); END
            """)
    }
    #expect(throws: DatabaseError.self) { try store.acceptVacancyMoves(two, movingSlotID: slots[17].id) }
    store = try fixture.open()
    #expect(try fixture.counts() == beforeReads)
    #expect(try store.previewVacancyMoves(on: vacancyDays, movingSlotID: slots[17].id) == suggested)
    try injection.write { try $0.execute(sql: "DROP TRIGGER verify_interruption") }
    let accepted = try store.acceptVacancyMoves(two, movingSlotID: slots[17].id)
    #expect(try store.acceptVacancyMoves(two, movingSlotID: slots[17].id) == accepted)
    #expect(accepted.map(\.id) == two.map(\.original.id))
    store = try fixture.open()
    #expect(try store.previewVacancyMoves(on: vacancyDays, movingSlotID: slots[17].id).map(\.original.id) ==
        [suggested[1].original.id, suggested[3].original.id])

    for index in [1, 3] {
        let usual = try store.projectedStandingVisits(on: vacancyDays[index])
        #expect(usual.first { $0.slot.id == slots[17].id }?.time?.minuteOfDay == 930)
    }
    let afterAbsence = try store.projectedStandingVisits(on: fixture.time("2026-12-23", 720).start)
    #expect(afterAbsence.first { $0.slot.id == slots[14].id }?.time?.minuteOfDay == 660)
    #expect(afterAbsence.first { $0.slot.id == slots[17].id }?.time?.minuteOfDay == 930)
    #expect(try store.appointments().first { $0.id == accepted[1].id }?.time.minuteOfDay == 660)

    let refundDate = "2026-11-23"
    let refundID = UUID()
    let beforeRefund = try fixture.counts()
    let balanceBeforeRefund = try store.sessionBalance(for: clients[1].id)
    try injection.write { db in
        try db.execute(sql: """
            CREATE TRIGGER verify_interrupted_refund BEFORE INSERT ON ledger_outbox
            BEGIN SELECT RAISE(ABORT, 'test interruption'); END
            """)
    }
    #expect(throws: DatabaseError.self) {
        try store.refundPurchase(purchases[1], on: refundDate, sessions: 2, amount: 14_000, id: refundID)
    }
    store = try fixture.open()
    #expect(try fixture.counts() == beforeRefund)
    #expect(try store.sessionBalance(for: clients[1].id) == balanceBeforeRefund)
    #expect(try store.dailyValue(on: refundDate).paymentsCollected == 0)
    try injection.write { try $0.execute(sql: "DROP TRIGGER verify_interrupted_refund") }
    try store.refundPurchase(purchases[1], on: refundDate, sessions: 2, amount: 14_000, id: refundID)
    try store.refundPurchase(purchases[1], on: refundDate, sessions: 2, amount: 14_000, id: refundID)
    #expect(try store.sessionBalance(for: clients[1].id).remainingQuarterUnits ==
        balanceBeforeRefund.remainingQuarterUnits - 8)
    #expect(try store.dailyValue(on: refundDate).paymentsCollected == -14_000)

    print("PRACTICE recovered migration and retried both interrupted saves")
    let peerURL = try fixture.copy(from: fixture.database, as: "offline-peer")
    let peer = try fixture.open(at: peerURL)
    let booking = accepted[0]
    let newTime = try fixture.time(issueDate, 960, duration: 90)
    try store.move(appointmentID: booking.id, to: newTime)
    try peer.cancel(appointmentID: booking.id, reason: "Fake cancellation")
    let move = try #require(try store.bookingHistory(appointmentID: booking.id).first { $0.kind == .move })
    let cancel = try #require(try peer.bookingHistory(appointmentID: booking.id).first { $0.kind == .cancel })
    try store.replayBookingOperations([cancel, cancel])
    try peer.replayBookingOperations([move])
    let conflict = try #require(try store.bookingStates().first { $0.id == booking.id })
    #expect(conflict == (try peer.bookingStates().first { $0.id == booking.id }))
    #expect(Set(conflict.heldTimes.map(\.minuteOfDay)) == [660, 960])
    for held in conflict.heldTimes {
        #expect(throws: ScheduleError.overlap(client: booking.client.name)) {
            try store.book(clientID: clients[0].id, at: held)
        }
    }

    let historical = history[0][0]
    let recorded = try store.attendanceReview(appointmentID: historical.id)
    try store.correctAttendance(appointmentID: historical.id, expectedHeads: recorded.headIDs, replacement: nil,
                                note: "Fake duplicate attendance")
    try peer.correctAttendance(appointmentID: historical.id, expectedHeads: recorded.headIDs,
                                replacement: AttendanceInput(.noShow), note: "Fake missed visit correction")
    let local = try fixture.correction(in: store, for: historical.id)
    let remote = try fixture.correction(in: peer, for: historical.id)
    try store.replayLedgerEntries([remote, remote])
    try peer.replayLedgerEntries([local])
    let disputed = try store.attendanceReview(appointmentID: historical.id)
    #expect(disputed == (try peer.attendanceReview(appointmentID: historical.id)))
    #expect(disputed.hasLedgerConflict)
    #expect(try store.sessionBalance(for: clients[0].id) == balance)
    try store.resolveBookingConflict(appointmentID: booking.id, expectedHeads: conflict.headIDs, choosing: move.id)
    #expect(try store.attendanceReview(appointmentID: historical.id) == disputed)
    try store.resolveAttendance(appointmentID: historical.id, expectedHeads: disputed.headIDs, choosing: local.id)
    let finalBalance = try store.sessionBalance(for: clients[0].id)
    #expect(finalBalance.remainingQuarterUnits == balance.remainingQuarterUnits + 5)
    #expect(try store.appointments().first { $0.id == booking.id }?.time == newTime)

    let ledgerResolution = try #require(try store.ledgerHistory().first {
        if case .outcome(let operation) = $0.fact { return operation.chosenOperationID == local.id }
        return false
    })
    let scheduleResolution = try #require(try store.bookingHistory(appointmentID: booking.id).first { $0.kind == .resolve })
    try peer.replayLedgerEntries([ledgerResolution])
    #expect(try peer.sessionBalance(for: clients[0].id) == finalBalance)
    #expect(try peer.bookingStates().first { $0.id == booking.id } == conflict)
    try peer.replayBookingOperations([scheduleResolution])
    #expect(try peer.bookingStates() == store.bookingStates())
    #expect(try peer.attendanceReview(appointmentID: historical.id) == store.attendanceReview(appointmentID: historical.id))

    print("PRACTICE resolved competing schedule and ledger edits")
    let matureCopy = try fixture.copy(from: fixture.database, as: "recovered-current")
    let mature = try fixture.open(at: matureCopy)
    #expect(try mature.clients() == store.clients())
    #expect(try mature.bookingStates() == store.bookingStates())
    #expect(try mature.ledgerHistory() == store.ledgerHistory())
    #expect(try mature.dailyValue(on: "2026-08-03") == store.dailyValue(on: "2026-08-03"))
    #expect(try mature.sessionBalance(for: clients[0].id) == finalBalance)
    #expect(try fixture.counts(at: matureCopy) == fixture.counts())
    let counts = try fixture.counts()
    let bytes = try #require(FileManager.default.attributesOfItem(atPath: matureCopy.path)[.size] as? Int)
    print("PRACTICE 30 clients / 36 standing slots / 576 historical visits / \(bytes) bytes restored")
    print("PRACTICE booking ops/outbox \(counts[0])/\(counts[1]), ledger ops/outbox \(counts[2])/\(counts[3])")
}

private struct RepresentativePractice {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let zone = TimeZone(identifier: "America/Vancouver")!
    let calendar: Calendar
    let asOf: Date
    let cleanup: Cleanup

    var database: URL { directory.appending(path: "Practice.sqlite") }

    init() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        self.calendar = calendar
        asOf = try AppointmentTime(civilDate: "2026-11-23", minuteOfDay: 420, zone: zone, duration: 1).start
        cleanup = Cleanup(directory)
    }

    func open(at url: URL? = nil) throws -> PracticeStore {
        try PracticeStore(url: url ?? database, initialTimeZone: zone, now: { asOf })
    }

    func time(_ date: String, _ minute: Int, duration: Int = 1) throws -> AppointmentTime {
        try AppointmentTime(civilDate: date, minuteOfDay: minute, zone: zone, duration: duration)
    }

    func days(startingAt monday: String) throws -> [Date] {
        let first = try time(monday, 720).start
        return (0..<7).map { calendar.date(byAdding: .day, value: $0, to: first)! }
    }

    func dateKey(_ day: Date) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: day)
        return String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
    }

    func counts(at url: URL? = nil) throws -> [Int] {
        let queue = try DatabaseQueue(path: (url ?? database).path)
        return try queue.read { db in
            try ["appointment_op", "appointment_outbox", "ledger_op", "ledger_outbox"].map {
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \($0)") ?? 0
            }
        }
    }

    func correction(in store: PracticeStore, for id: UUID) throws -> LedgerEntry {
        try #require(store.ledgerHistory().first {
            if case .outcome(let operation) = $0.fact {
                return operation.appointmentID == id && !operation.predecessors.isEmpty
            }
            return false
        })
    }

    func verifyIntegrity(at url: URL) throws {
        var configuration = Configuration()
        configuration.readonly = true
        let queue = try DatabaseQueue(path: url.path, configuration: configuration)
        let result = try queue.read { try String.fetchOne($0, sql: "PRAGMA integrity_check") }
        try #require(result == "ok")
    }

    func copy(from sourceURL: URL, as name: String) throws -> URL {
        var configuration = Configuration()
        configuration.readonly = true
        let source = try DatabaseQueue(path: sourceURL.path, configuration: configuration)
        try verifyIntegrity(at: sourceURL)
        let url = directory.appending(path: name + ".sqlite")
        let target = try DatabaseQueue(path: url.path)
        try source.backup(to: target)
        let mode = try target.inDatabase { try String.fetchOne($0, sql: "PRAGMA journal_mode = DELETE") }
        try #require(mode == "delete")
        try verifyIntegrity(at: url)
        return url
    }

    func milliseconds(_ duration: Duration) -> Double {
        let (seconds, attoseconds) = duration.components
        return Double(seconds) * 1_000 + Double(attoseconds) / 1e15
    }

    func measure(_ name: String, repetitions: Int = 30, _ operation: () throws -> Void) rethrows {
        try operation()
        let times = try (0..<repetitions).map { _ in
            let start = ContinuousClock.now
            try operation()
            return milliseconds(start.duration(to: .now))
        }.sorted()
        let median = times[times.count / 2]
        let p95 = times[Int(ceil(0.95 * Double(times.count))) - 1]
        print("PRACTICE \(name): n=\(repetitions) median=\(String(format: "%.2f", median)) ms p95=\(String(format: "%.2f", p95)) ms")
    }

    final class Cleanup {
        let directory: URL
        init(_ directory: URL) { self.directory = directory }
        deinit { try? FileManager.default.removeItem(at: directory) }
    }
}
