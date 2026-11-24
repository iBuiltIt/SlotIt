import XCTest
@testable import SlotItPoCDomain

final class Fixtures: XCTestCase {
    private let date = CivilDate(year: 2026, month: 11, day: 18)
    private let zone = "Europe/Amsterdam"
    private let duration = 90

    private func uid(_ value: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-4000-8000-%012x", value))!
    }

    private func create(id: UUID = UUID(), opId: UUID = UUID(), minutes: Int = 15 * 60) -> AppointmentOp {
        AppointmentOp.manualCreate(opId: opId, appointmentId: id, date: date, minutes: minutes, zone: zone, duration: duration)
    }

    private func move(_ appointment: UUID, opId: UUID, minutes: Int, predecessors: [UUID]) -> AppointmentOp {
        AppointmentOp(
            opId: opId,
            appointmentId: appointment,
            kind: .move,
            idempotencyKey: "move:\(opId.uuidString)",
            predecessorOpIds: predecessors,
            civilDate: date,
            minutesFromMidnight: minutes,
            timeZoneIdentifier: zone,
            durationMinutes: duration
        )
    }

    private func cancel(_ appointment: UUID, opId: UUID, predecessors: [UUID]) -> AppointmentOp {
        AppointmentOp(
            opId: opId,
            appointmentId: appointment,
            kind: .cancel,
            idempotencyKey: "cancel:\(opId.uuidString)",
            predecessorOpIds: predecessors
        )
    }

    private func only(_ ops: [AppointmentOp]) -> AppointmentProjection {
        let rows = ScheduleReducer.reduce(ops).appointments
        XCTAssertEqual(rows.count, 1)
        return rows[0]
    }

    func testF1ConcurrentMovesConflict() {
        let appointment = uid(1)
        let c = create(id: appointment, opId: uid(2))
        let m1 = move(appointment, opId: uid(3), minutes: 12 * 60, predecessors: [c.opId])
        let m2 = move(appointment, opId: uid(4), minutes: 16 * 60, predecessors: [c.opId])
        let row = only([c, m1, m2])
        guard case .conflictHold(let holds) = row.phase else {
            return XCTFail("expected conflict, got \(row.phase)")
        }
        XCTAssertEqual(Set(holds.map(\.minutesFromMidnight)), [12 * 60, 16 * 60])
        XCTAssertEqual(Set(holds.map(\.endMinutes)), [12 * 60 + 90, 16 * 60 + 90])
        XCTAssertEqual(Set(row.maximalOpIds), [m1.opId, m2.opId])
    }

    func testF1bCausalChainEndsAtSixteenHundred() {
        let appointment = uid(1)
        let c = create(id: appointment, opId: uid(2))
        let m12 = move(appointment, opId: uid(3), minutes: 12 * 60, predecessors: [c.opId])
        let m16 = move(appointment, opId: uid(4), minutes: 16 * 60, predecessors: [m12.opId])
        let row = only([c, m12, m16])
        guard case .confirmed(let slot) = row.phase else {
            return XCTFail("expected 16:00, got \(row.phase)")
        }
        XCTAssertEqual(slot.minutesFromMidnight, 16 * 60)
        XCTAssertEqual(row.maximalOpIds, [m16.opId])
        XCTAssertFalse(row.isConflict)
    }

    func testF2MoveVersusCancel() {
        let appointment = uid(1)
        let c = create(id: appointment, opId: uid(2))
        let m1 = move(appointment, opId: uid(3), minutes: 12 * 60, predecessors: [c.opId])
        let x = cancel(appointment, opId: uid(4), predecessors: [c.opId])
        let row = only([c, m1, x])
        guard case .conflictHold(let holds) = row.phase else {
            return XCTFail("expected hold, got \(row.phase)")
        }
        XCTAssertEqual(Set(holds.map(\.minutesFromMidnight)), [12 * 60, 15 * 60])
        XCTAssertEqual(row.appointmentId, appointment)
    }

    func testF2bCancelAfterSeenMove() {
        let appointment = uid(1)
        let c = create(id: appointment, opId: uid(2))
        let m1 = move(appointment, opId: uid(3), minutes: 12 * 60, predecessors: [c.opId])
        let x = cancel(appointment, opId: uid(4), predecessors: [m1.opId])
        let row = only([c, m1, x])
        XCTAssertEqual(row.phase, .cancelled)
        XCTAssertFalse(row.isConflict)
    }

    func testF3IdenticalConcurrentMoves() {
        let appointment = uid(1)
        let c = create(id: appointment, opId: uid(2))
        let m1 = move(appointment, opId: uid(3), minutes: 12 * 60, predecessors: [c.opId])
        let m2 = move(appointment, opId: uid(4), minutes: 12 * 60, predecessors: [c.opId])
        let row = only([c, m1, m2])
        guard case .confirmed(let slot) = row.phase else {
            return XCTFail("expected one slot, got \(row.phase)")
        }
        XCTAssertEqual(slot.minutesFromMidnight, 12 * 60)
        XCTAssertFalse(row.isConflict)
    }

    func testF4PatternDoesNotRewriteCommittedDate() {
        let pattern = uid(9)
        let appointment = uid(1)
        var created = create(id: appointment, opId: uid(2))
        created.patternId = pattern
        let row = only([created])
        guard case .confirmed(let slot) = row.phase else { return XCTFail() }
        XCTAssertEqual(slot.minutesFromMidnight, 15 * 60)
        let revision = PatternRevision(
            revisionId: uid(8),
            patternId: pattern,
            predecessorRevisionIds: [],
            weekdaySundayIs1: date.weekdaySundayIs1(),
            minutesFromMidnight: 12 * 60,
            durationMinutes: duration,
            timeZoneIdentifier: zone
        )
        let proposals = RecurrenceExpander.proposals(
            revisions: [revision],
            committedDates: [date],
            from: date,
            through: date.addingDays(7)
        )
        XCTAssertFalse(proposals.contains { $0.civilDate == date })
        XCTAssertEqual(proposals.map(\.civilDate), [date.addingDays(7)])
        XCTAssertEqual(proposals.first?.minutesFromMidnight, 12 * 60)
        let again = only([created])
        guard case .confirmed(let still) = again.phase else { return XCTFail() }
        XCTAssertEqual(still.minutesFromMidnight, 15 * 60)
    }

    func testF5DuplicateDebit() {
        let appointment = uid(1)
        let first = LedgerOp.attendance(appointmentId: appointment, reason: .attended, opId: uid(2))
        let second = LedgerOp.attendance(appointmentId: appointment, reason: .attended, opId: uid(3))
        let ledger = LedgerReducer.reduce([first, second])
        XCTAssertEqual(ledger.appliedOpIds.count, 1)
        XCTAssertEqual(ledger.suppressedOpIds.count, 1)
        XCTAssertEqual(ledger.balanceContribution, -1)
        XCTAssertEqual(ledger.outcomes[appointment], .attended)
    }

    func testF6AttendedVersusNoShow() {
        let appointment = uid(1)
        let attended = LedgerOp.attendance(appointmentId: appointment, reason: .attended, opId: uid(2))
        let noShow = LedgerOp.attendance(appointmentId: appointment, reason: .noShow, opId: uid(3))
        let ledger = LedgerReducer.reduce([attended, noShow])
        XCTAssertEqual(ledger.appliedOpIds, [])
        XCTAssertEqual(ledger.balanceContribution, 0)
        XCTAssertEqual(ledger.conflicts.count, 1)
        XCTAssertEqual(ledger.outcomes[appointment], .unresolved)
    }

    func testF7CivilTimeAcrossDST() {
        let before = CivilDate(year: 2026, month: 3, day: 25)
        let after = before.addingDays(7)
        XCTAssertEqual(after, CivilDate(year: 2026, month: 4, day: 1))
        let first = CivilTime.resolve(date: before, minutesFromMidnight: 15 * 60, timeZoneIdentifier: zone)
        let second = CivilTime.resolve(date: after, minutesFromMidnight: 15 * 60, timeZoneIdentifier: zone)
        XCTAssertEqual(first?.offsetSeconds, 3600)
        XCTAssertEqual(second?.offsetSeconds, 7200)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        XCTAssertEqual(utc.component(.hour, from: first!.instant), 14)
        XCTAssertEqual(utc.component(.hour, from: second!.instant), 13)
        XCTAssertNil(CivilTime.resolve(date: CivilDate(year: 2026, month: 3, day: 29), minutesFromMidnight: 2 * 60 + 30, timeZoneIdentifier: zone))
        let folded = CivilTime.resolve(date: CivilDate(year: 2026, month: 11, day: 1), minutesFromMidnight: 90, timeZoneIdentifier: "America/New_York")
        XCTAssertEqual(folded?.offsetSeconds, -4 * 3600)
        XCTAssertEqual(folded?.instant, iso("2026-11-01T05:30:00Z"))
    }

    func testF8GeneratedIdentity() {
        let pattern = UUID(uuidString: "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE")!
        let day = CivilDate(year: 2026, month: 11, day: 18)
        let first = AppointmentOp.makeGenerated(opId: uid(1), patternId: pattern, date: day, minutes: 15 * 60, zone: zone, duration: duration)
        let second = AppointmentOp.makeGenerated(opId: uid(2), patternId: pattern, date: day, minutes: 15 * 60, zone: zone, duration: duration)
        XCTAssertEqual(first?.appointmentId, second?.appointmentId)
        XCTAssertEqual(
            first?.appointmentId.uuidString,
            "1C93E1CD-3F94-5BF3-8240-C0A1CBD4C1F8"
        )
        let random = uid(99)
        XCTAssertNil(AppointmentOp.makeGenerated(patternId: pattern, date: day, minutes: 15 * 60, zone: zone, duration: duration, appointmentId: random))
        let reduction = ScheduleReducer.reduce([first!, second!])
        XCTAssertEqual(reduction.appointments.count, 1)
        XCTAssertFalse(reduction.appointments[0].isConflict)
        var smuggled = first!
        smuggled.opId = uid(3)
        smuggled.appointmentId = random
        let quarantined = ScheduleReducer.reduce([first!, smuggled])
        XCTAssertEqual(quarantined.appointments.count, 1)
        XCTAssertEqual(quarantined.quarantinedOpIds, [smuggled.opId])
        let manualA = AppointmentOp.manualCreate(opId: uid(4), appointmentId: uid(5), date: day, minutes: 15 * 60, zone: zone, duration: duration)
        let manualB = AppointmentOp.manualCreate(opId: uid(6), appointmentId: uid(7), date: day, minutes: 15 * 60, zone: zone, duration: duration)
        let manuals = ScheduleReducer.reduce([manualA, manualB])
        XCTAssertEqual(manuals.appointments.count, 2)
        XCTAssertTrue(manuals.appointments.allSatisfy(\.overlap))
    }

    func testF9ScheduleResolveDoesNotChangeAttendance() {
        let appointment = uid(1)
        let c = create(id: appointment, opId: uid(2))
        let m12 = move(appointment, opId: uid(3), minutes: 12 * 60, predecessors: [c.opId])
        let m16 = move(appointment, opId: uid(4), minutes: 16 * 60, predecessors: [c.opId])
        let attendedA = LedgerOp.attendance(appointmentId: appointment, reason: .attended, opId: uid(5))
        let attendedB = LedgerOp.attendance(appointmentId: appointment, reason: .attended, opId: uid(6))
        let before = PracticeProjection.make(appointments: [c, m12, m16], ledger: [attendedA, attendedB])
        XCTAssertTrue(before.schedule.appointments[0].isConflict)
        XCTAssertEqual(before.ledger.balanceContribution, -1)
        XCTAssertEqual(before.ledger.outcomes[appointment], .attended)
        let resolve = AppointmentOp(
            opId: uid(7),
            appointmentId: appointment,
            kind: .resolve,
            idempotencyKey: "resolve:\(uid(7).uuidString)",
            predecessorOpIds: [m12.opId, m16.opId],
            resolvesOpIds: [m16.opId]
        )
        XCTAssertNoThrow(try validateAppointmentCommit(resolve, existing: [c, m12, m16]))
        let after = PracticeProjection.make(appointments: [c, m12, m16, resolve], ledger: [attendedA, attendedB])
        guard case .confirmed(let slot) = after.schedule.appointments[0].phase else {
            return XCTFail("expected 16:00")
        }
        XCTAssertEqual(slot.minutesFromMidnight, 16 * 60)
        XCTAssertEqual(after.ledger, before.ledger)
    }

    func testF10ResolvesDoNotCrossLogs() {
        let appointment = uid(1)
        let c = create(id: appointment, opId: uid(2))
        let m12 = move(appointment, opId: uid(3), minutes: 12 * 60, predecessors: [c.opId])
        let x = cancel(appointment, opId: uid(4), predecessors: [c.opId])
        let attended = LedgerOp.attendance(appointmentId: appointment, reason: .attended, opId: uid(5))
        let noShow = LedgerOp.attendance(appointmentId: appointment, reason: .noShow, opId: uid(6))
        let open = PracticeProjection.make(appointments: [c, m12, x], ledger: [attended, noShow])
        XCTAssertTrue(open.schedule.appointments[0].isConflict)
        XCTAssertEqual(open.ledger.balanceContribution, 0)
        XCTAssertEqual(open.ledger.outcomes[appointment], .unresolved)
        let scheduleResolve = AppointmentOp(
            opId: uid(7),
            appointmentId: appointment,
            kind: .resolve,
            idempotencyKey: "resolve-schedule",
            predecessorOpIds: [m12.opId, x.opId],
            resolvesOpIds: [m12.opId]
        )
        let afterSchedule = PracticeProjection.make(appointments: [c, m12, x, scheduleResolve], ledger: [attended, noShow])
        guard case .confirmed(let slot) = afterSchedule.schedule.appointments[0].phase else { return XCTFail() }
        XCTAssertEqual(slot.minutesFromMidnight, 12 * 60)
        XCTAssertEqual(afterSchedule.ledger, open.ledger)
        let ledgerResolve = LedgerOp(
            opId: uid(8),
            idempotencyKey: "resolve-ledger",
            appointmentId: appointment,
            reason: .resolve,
            units: 0,
            resolvesOpIds: [attended.opId, noShow.opId],
            chosenOpId: attended.opId
        )
        let afterLedger = PracticeProjection.make(appointments: [c, m12, x], ledger: [attended, noShow, ledgerResolve])
        XCTAssertEqual(afterLedger.ledger.balanceContribution, -1)
        XCTAssertEqual(afterLedger.ledger.outcomes[appointment], .attended)
        XCTAssertEqual(afterLedger.schedule, open.schedule)
    }

    func testF11ReconnectWithoutDeletionEvent() {
        let s0: Set<UUID> = [uid(1), uid(2)]
        let move = uid(3)
        let attendance = uid(4)
        func input(sawDeletion: Bool, complete: Bool) -> AdoptionInput {
            AdoptionInput(
                acceptedGeneration: 1,
                remoteGeneration: complete ? 2 : nil,
                remoteComplete: complete,
                remoteOpIds: complete ? s0 : [],
                localOpIds: s0.union([move, attendance]),
                unsentOpIds: [move, attendance],
                sawZoneDeletion: sawDeletion,
                fetchIsFullSnapshot: true
            )
        }
        let missed = decideAdoption(input(sawDeletion: false, complete: true))
        let witnessed = decideAdoption(input(sawDeletion: true, complete: true))
        XCTAssertEqual(missed, witnessed)
        XCTAssertEqual(missed, .adoptRemoteAndQuarantine([move, attendance]))
        let incomplete = decideAdoption(input(sawDeletion: false, complete: false))
        XCTAssertEqual(incomplete, .waitForCompleteGeneration)
        let first = decideAdoption(AdoptionInput(
            acceptedGeneration: nil,
            remoteGeneration: nil,
            remoteComplete: false,
            remoteOpIds: [],
            localOpIds: [],
            unsentOpIds: [],
            sawZoneDeletion: false,
            fetchIsFullSnapshot: false
        ))
        XCTAssertEqual(first, .firstLaunchSend)
    }

    func testZoneNotFoundActions() {
        XCTAssertEqual(zoneNotFoundAction(keychainReset: true, quarantineOrRestoreInProgress: true, hasSuccessfullyFetchedZone: true), .encryptedDataReset)
        XCTAssertEqual(zoneNotFoundAction(keychainReset: false, quarantineOrRestoreInProgress: true, hasSuccessfullyFetchedZone: true), .dropQuarantinedPendingAndWaitForGeneration)
        XCTAssertEqual(zoneNotFoundAction(keychainReset: false, quarantineOrRestoreInProgress: false, hasSuccessfullyFetchedZone: false), .createZoneFirstLaunch)
        XCTAssertEqual(zoneNotFoundAction(keychainReset: false, quarantineOrRestoreInProgress: false, hasSuccessfullyFetchedZone: true), .stopAndAsk)
    }

    func testResolveThatOmitsASideIsRejected() {
        let appointment = uid(1)
        let c = create(id: appointment, opId: uid(2))
        let m1 = move(appointment, opId: uid(3), minutes: 12 * 60, predecessors: [c.opId])
        let m2 = move(appointment, opId: uid(4), minutes: 16 * 60, predecessors: [c.opId])
        let bad = AppointmentOp(
            opId: uid(5),
            appointmentId: appointment,
            kind: .resolve,
            idempotencyKey: "bad",
            predecessorOpIds: [m1.opId],
            resolvesOpIds: [m1.opId]
        )
        XCTAssertThrowsError(try validateAppointmentCommit(bad, existing: [c, m1, m2]))
    }

    func testTouchingIntervalsDoNotOverlap() {
        let a = AppointmentOp.manualCreate(opId: uid(1), appointmentId: uid(2), date: date, minutes: 15 * 60, zone: zone, duration: 90)
        let b = AppointmentOp.manualCreate(opId: uid(3), appointmentId: uid(4), date: date, minutes: 15 * 60 + 90, zone: zone, duration: 30)
        let rows = ScheduleReducer.reduce([a, b]).appointments
        XCTAssertEqual(rows.count, 2)
        XCTAssertFalse(rows.contains { $0.overlap })
    }

    func testSameKeyDifferentUnitsDoesNotAverage() {
        let appointment = uid(1)
        var one = LedgerOp.attendance(appointmentId: appointment, reason: .attended, units: 1, opId: uid(2))
        var two = LedgerOp.attendance(appointmentId: appointment, reason: .attended, units: 2, opId: uid(3))
        one.idempotencyKey = "same"
        two.idempotencyKey = "same"
        let ledger = LedgerReducer.reduce([one, two])
        XCTAssertEqual(ledger.balanceContribution, 0)
        XCTAssertEqual(ledger.appliedOpIds, [])
        XCTAssertEqual(ledger.conflicts.count, 1)
    }

    private func iso(_ text: String) -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)!
    }
}
