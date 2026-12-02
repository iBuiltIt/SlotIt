import Foundation
import GRDB
import SlotItDomain
import SlotItStore
import Testing

@Test func structuredProfilesSaveFileBookmarksWithTheProfileAndOutbox() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let file = ClientReference(label: "Training notes", target: .desktopFile)
    let intake = ClientReference(label: "Intake", target: .web(try #require(URL(string: "https://example.com/intake"))))
    let location = ClientFileLocation(url: URL(fileURLWithPath: "/Example/Private/Training notes.txt"), bookmark: Data([1, 2, 3]))
    let address = ClientAddress(line1: "123 Example Street", line2: "Unit 2", city: "Vancouver", postalCode: "V6B 0A1")
    let details = ClientDetails(notes: "First line\nSecond line", references: [file, intake],
                                firstName: "Terrance", lastName: "Example", postalAddress: address)
    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER fail_file_bookmark BEFORE INSERT ON client_file_location
        BEGIN SELECT RAISE(ABORT, 'test interruption'); END;
        """) }
    #expect(throws: DatabaseError.self) {
        try store.addClientProfile(name: "Terrance Example", details: details, fileLocations: [file.id: location])
    }
    #expect(try store.clients().isEmpty)
    #expect(try db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM practice_data_outbox") } == 0)
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_file_bookmark") }

    let saved = try store.addClientProfile(name: "Terrance Example", details: details, fileLocations: [file.id: location])
    let reopened = try practice.open()
    #expect(try reopened.clientProfile(id: saved.client.id).details == details)
    #expect(details.greetingName == "Terrance")
    #expect(saved.client.matchesName("ter"))
    #expect(!saved.client.matchesName("Tess"))
    #expect(try reopened.clientFileLocator(clientID: saved.client.id, referenceID: file.id) == location)
    let payload = try db.read { try Data.fetchOne($0, sql: "SELECT details FROM client_profile_op") }
    #expect(!String(decoding: try #require(payload), as: UTF8.self).contains("Private"))
}

@Test func reversingAProfileEditRestoresBookmarksAndAppendsRevisions() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let oldFile = ClientReference(label: "Training notes", target: .desktopFile)
    let newFile = ClientReference(label: "Mobility plan", target: .desktopFile)
    let oldLocation = ClientFileLocation(url: URL(fileURLWithPath: "/Example/Training.txt"), bookmark: Data([1, 2]))
    let newLocation = ClientFileLocation(url: URL(fileURLWithPath: "/Example/Mobility.txt"), bookmark: Data([3, 4]))
    let original = try store.addClientProfile(name: "Jamie Example", details: ClientDetails(references: [oldFile]),
                                              fileLocations: [oldFile.id: oldLocation])
    let id = original.client.id
    let edit = try store.editClientProfile(clientID: id, expectedRevisionID: original.revisionID,
                                           name: "Jamie Revised", details: ClientDetails(references: [newFile]),
                                           fileLocations: [newFile.id: newLocation])
    #expect(edit.before.profile == original)
    #expect(edit.before.fileLocations == [oldFile.id: oldLocation])
    #expect(edit.after.fileLocations == [newFile.id: newLocation])
    #expect(try store.clientFileLocator(clientID: id, referenceID: oldFile.id) == nil)

    let undone = try store.restoreClientProfileEdit(edit.before, ifCurrent: edit.after)
    #expect(undone.profile.client == original.client)
    #expect(undone.profile.details == original.details)
    #expect(undone.profile.revisionID != original.revisionID)
    #expect(try store.clientFileLocator(clientID: id, referenceID: oldFile.id) == oldLocation)
    #expect(try store.clientFileLocator(clientID: id, referenceID: newFile.id) == nil)

    let redone = try store.restoreClientProfileEdit(edit.after, ifCurrent: undone)
    let reopened = try practice.open()
    #expect(try reopened.clientProfile(id: id) == redone.profile)
    #expect(redone.profile.client == edit.after.profile.client)
    #expect(redone.profile.revisionID != edit.after.profile.revisionID)
    #expect(try reopened.clientFileLocator(clientID: id, referenceID: newFile.id) == newLocation)
    #expect(try reopened.clientFileLocator(clientID: id, referenceID: oldFile.id) == nil)

    let db = try DatabaseQueue(path: practice.database.path)
    try db.read { db throws -> Void in
        let outbox = try UUID.fetchAll(db, sql: "SELECT client_op_id FROM practice_data_outbox ORDER BY rowid")
        let revisions = [original.revisionID, edit.after.profile.revisionID, undone.profile.revisionID, redone.profile.revisionID]
        let predecessors = try UUID.fetchAll(db, sql: "SELECT predecessor_id FROM client_profile_op WHERE predecessor_id IS NOT NULL ORDER BY sequence")
        #expect(outbox == revisions)
        #expect(predecessors == Array(revisions.dropLast()))
    }
}

@Test func anInterruptedProfileReversalCanRetryAndAStaleReversalCannotWrite() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let file = ClientReference(label: "Training notes", target: .desktopFile)
    let location = ClientFileLocation(url: URL(fileURLWithPath: "/Example/Training.txt"), bookmark: Data([1, 2]))
    let original = try store.addClientProfile(name: "Jamie Example", details: ClientDetails(references: [file]),
                                              fileLocations: [file.id: location])
    let id = original.client.id
    let edit = try store.editClientProfile(clientID: id, expectedRevisionID: original.revisionID, name: "Jamie Edited",
                                           details: ClientDetails(soloPricingPlanID: UUID(), soloSessionLength: 90), fileLocations: [:])
    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER fail_practice_outbox BEFORE INSERT ON practice_data_outbox
        BEGIN SELECT RAISE(ABORT, 'test interruption'); END;
        """) }
    #expect(throws: DatabaseError.self) { try store.restoreClientProfileEdit(edit.before, ifCurrent: edit.after) }
    let reopened = try practice.open()
    #expect(try reopened.clientProfile(id: id) == edit.after.profile)
    #expect(try reopened.clientFileLocator(clientID: id, referenceID: file.id) == nil)
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_practice_outbox") }

    let undone = try store.restoreClientProfileEdit(edit.before, ifCurrent: edit.after)
    let newer = try reopened.updateClientProfile(clientID: id, expectedRevisionID: undone.profile.revisionID,
                                                  name: "Jamie Newer", details: original.details)
    #expect(throws: ScheduleError.clientProfileChanged) {
        try store.restoreClientProfileEdit(edit.after, ifCurrent: undone)
    }
    #expect(try store.clientProfile(id: id) == newer)
    #expect(try store.clientFileLocator(clientID: id, referenceID: file.id) == location)
    #expect(try db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM practice_data_outbox") } == 4)
}

@Test(arguments: [false, true])
func reversingALocalRelinkChecksTheBookmarkAndKeepsItOutOfTheOutbox(hasLocalBookmark: Bool) throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let file = ClientReference(label: "Training notes", target: .desktopFile)
    let details = ClientDetails(references: [file])
    let oldLocation = ClientFileLocation(url: URL(fileURLWithPath: "/Example/Original.txt"), bookmark: Data([4, 5]))
    let original = try store.addClientProfile(name: "Jamie Example", details: details,
                                              fileLocations: hasLocalBookmark ? [file.id: oldLocation] : [:])
    let id = original.client.id
    let location = ClientFileLocation(url: URL(fileURLWithPath: "/Example/Training.txt"), bookmark: Data([1, 2]))
    let edit = try store.editClientProfile(clientID: id, expectedRevisionID: original.revisionID,
                                           name: original.client.name, details: details, fileLocations: [file.id: location])
    #expect(edit.before.profile == original && edit.after.profile == original)
    #expect(edit.before.fileLocations[file.id] == (hasLocalBookmark ? oldLocation : nil))
    let reopened = try practice.open()
    #expect(try reopened.clientProfile(id: id) == original)
    #expect(try reopened.clientFileLocator(clientID: id, referenceID: file.id) == location)
    let undone = try store.restoreClientProfileEdit(edit.before, ifCurrent: edit.after)
    #expect(undone == edit.before)
    let redone = try store.restoreClientProfileEdit(edit.after, ifCurrent: undone)
    #expect(redone == edit.after)

    let other = try practice.open()
    let newURL = URL(fileURLWithPath: "/Example/Newer.txt")
    try other.setClientFileLocation(newURL, clientID: id, referenceID: file.id)
    #expect(throws: ScheduleError.clientProfileChanged) {
        try store.restoreClientProfileEdit(edit.before, ifCurrent: redone)
    }
    #expect(try store.clientFileLocator(clientID: id, referenceID: file.id) == ClientFileLocation(url: newURL))
    let db = try DatabaseQueue(path: practice.database.path)
    #expect(try db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM practice_data_outbox") } == 1)
}

@Test func archiveAndRestoreKeepBookingsPurchasesAndEarlierArchiveDates() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let profile = try store.addClientProfile(name: "Terry Example", details: ClientDetails(nickname: "T"))
    let id = profile.client.id
    let bookedDay = try practice.time(practice.dates[0], at: 720)
    let archivedDay = try practice.time(practice.dates[1], at: 720)
    let restoredDay = try practice.time(practice.dates[2], at: 720)
    let slot = try store.addStandingSlot(clientID: id, startingAt: bookedDay)
    let booked = try store.bookStandingVisit(slotID: slot.id, on: bookedDay.start)
    let past = try store.book(clientID: id, at: practice.time("2026-11-24", at: 480))
    let purchase = SessionPurchase(date: "2026-11-24", sessions: 8, amount: 56_000)
    try store.recordPurchase(purchase, clientID: id)
    try store.recordAttendance(AttendanceInput(.attended), appointmentID: past.id)
    let log = try store.sessionLog(for: id)
    #expect(Set(log.map(\.id)).contains(.visit(past.id)))
    #expect(log.contains { $0.activity == .purchase(purchase) })
    #expect(try store.projectedStandingVisits(on: archivedDay.start).count == 1)

    let archived = try store.setClientArchived(true, clientID: id, expectedRevisionID: profile.revisionID)
    #expect(archived.client.isArchived(on: archivedDay.civilDate))
    #expect(archived.client.matchesName("Ter"))
    #expect(try store.setClientArchived(true, clientID: id, expectedRevisionID: profile.revisionID) == archived)
    #expect(try store.projectedStandingVisits(on: archivedDay.start).isEmpty)
    #expect(try store.appointments(for: id).map(\.id) == [past.id, booked.id])
    #expect(try store.appointments(for: id).map(\.client.name) == ["Terry Example", "Terry Example"])
    #expect(try store.sessionLog(for: id) == log)
    #expect(throws: ScheduleError.clientProfileChanged) {
        try store.setClientArchived(false, clientID: id, expectedRevisionID: profile.revisionID)
    }

    let later = try PracticeStore(url: practice.database, now: { restoredDay.start })
    let restored = try later.setClientArchived(false, clientID: id, expectedRevisionID: archived.revisionID)
    #expect(!restored.client.isArchived(on: restoredDay.civilDate))
    #expect(try later.projectedStandingVisits(on: archivedDay.start).isEmpty)
    #expect(try later.projectedStandingVisits(on: restoredDay.start).map(\.slot.id) == [slot.id])
    #expect(try later.appointments(for: id).map(\.time) == [past.time, booked.time])
    #expect(try later.sessionLog(for: id) == log)
}

@Test func profilesPersistContactsReferencesAndDeviceLocalLocations() throws {
    let practice = VacancyPractice()
    let web = ClientReference(label: "Intake form", target: .web(try #require(URL(string: "https://example.com/intake"))))
    let file = ClientReference(label: "Training notes", target: .desktopFile)
    let location = URL(fileURLWithPath: "/Example/Private/Training notes.txt")
    let details = ClientDetails(nickname: "Jay", address: "123 Example Street", email: "jamie@example.com", phone: "555-0100",
                                notes: "Prefers Wednesdays.", activeFrom: "2026-11-25", references: [web, file],
                                birthday: "1988-02-29")
    let profile: ClientProfile
    do {
        let store = try practice.open()
        profile = try store.addClientProfile(name: "  Jamie Example ", details: details)
        try store.setClientFileLocation(location, clientID: profile.client.id, referenceID: file.id)
        #expect(throws: ScheduleError.invalidReference) {
            try store.setClientFileLocation(location, clientID: profile.client.id, referenceID: web.id)
        }
    }
    let store = try practice.open()
    let clientID = profile.client.id
    #expect(try store.clientProfile(id: clientID) == profile)
    #expect(try store.clientProfile(id: clientID).details.nickname == "Jay")
    #expect(try store.clientProfile(id: clientID).details.birthday == "1988-02-29")
    #expect(profile.client.name == "Jamie Example")
    #expect(try store.clientFileLocation(clientID: clientID, referenceID: file.id) == location)
    let db = try DatabaseQueue(path: practice.database.path)
    let payload = try db.read { try Data.fetchOne($0, sql: "SELECT details FROM client_profile_op") }
    #expect(String(decoding: try #require(payload), as: UTF8.self).contains("Training notes"))
    #expect(!String(decoding: try #require(payload), as: UTF8.self).contains("Private"))

    let other = try practice.open()
    var changed = details
    changed.references.removeLast()
    changed.birthday = nil
    let revision = try other.updateClientProfile(clientID: clientID, expectedRevisionID: profile.revisionID,
                                                 name: "Jamie Updated", details: changed)
    #expect(revision.client.id == clientID)
    #expect(try practice.open().clientProfile(id: clientID).details.birthday == nil)
    #expect(try store.clientFileLocation(clientID: clientID, referenceID: file.id) == nil)
    #expect(try store.updateClientProfile(clientID: clientID, expectedRevisionID: profile.revisionID,
                                        name: "Jamie Updated", details: changed) == revision)
    #expect(throws: ScheduleError.clientProfileChanged) {
        try store.updateClientProfile(clientID: clientID, expectedRevisionID: profile.revisionID,
                                      name: "Stale edit", details: details)
    }
    #expect(try store.clients() == [revision.client])
}

@Test func clientActivityGatesNewVisitsAndPreservesBookingsAndHistory() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let before = try practice.time(practice.dates[0], at: 720)
    let active = try practice.time(practice.dates[1], at: 720)
    let inactive = try practice.time(practice.dates[2], at: 720)
    let later = try practice.time(practice.dates[3], at: 720)
    let profile = try store.addClientProfile(name: "Jamie Example", details: ClientDetails(activeFrom: active.civilDate))
    let clientID = profile.client.id
    let slot = try store.addStandingSlot(clientID: clientID, startingAt: before)
    let secondSlot = try store.addStandingSlot(clientID: clientID, startingAt: practice.time(active.civilDate, at: 900))
    #expect(try store.projectedStandingVisits(on: before.start).isEmpty)
    #expect(Set(try store.projectedStandingVisits(on: active.start).map(\.slot.id)) == [slot.id, secondSlot.id])
    #expect(throws: ScheduleError.clientInactive) { try store.book(clientID: clientID, at: before) }
    let prior = try store.bookStandingVisit(slotID: slot.id, on: active.start)
    let committed = try store.bookStandingVisit(slotID: slot.id, on: inactive.start)

    var details = profile.details
    details.inactiveFrom = inactive.civilDate
    let revised = try store.updateClientProfile(clientID: clientID, expectedRevisionID: profile.revisionID,
                                                name: profile.client.name, details: details)
    let reopened = try practice.open()
    #expect(try reopened.projectedStandingVisits(on: inactive.start).isEmpty)
    #expect(try reopened.projectedStandingVisits(on: later.start).isEmpty)
    #expect(throws: ScheduleError.clientInactive) { try reopened.bookStandingVisit(slotID: slot.id, on: later.start) }
    #expect(throws: ScheduleError.clientInactive) { try reopened.move(appointmentID: prior.id, to: later) }
    #expect(try reopened.appointments(for: clientID).map(\.id) == [prior.id, committed.id])
    #expect(try reopened.appointments(for: clientID).map(\.time) == [active, inactive])
    #expect(try reopened.appointmentsNeedingClientActivityReview().map(\.id) == [committed.id])
    #expect(try reopened.bookStandingVisit(slotID: slot.id, on: inactive.start).id == committed.id)
    let currentSlots = try reopened.standingSlots(for: clientID)
    #expect(Set(currentSlots.map(\.id)) == [slot.id, secondSlot.id])
    #expect(currentSlots.allSatisfy { $0.client == revised.client })
}

@Test func practiceHoursApplyToFullVisitsAndLeaveCommittedTimesOccupied() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let slots = try practice.seed(in: store)
    let date = practice.dates[0]
    let afternoon = try practice.time(date, at: 900)
    let noon = try practice.time(date, at: 720)
    let committed = try store.bookStandingVisit(slotID: slots.moving.id, on: afternoon.start)
    #expect(try store.practiceHours().windows(on: 4) == [480..<1320])
    #expect(throws: ScheduleError.outsidePracticeHours) {
        try store.book(clientID: slots.vacant.client.id, at: practice.time(date, at: 479, duration: 1))
    }
    #expect(throws: ScheduleError.invalidTime) { try store.setPracticeHours(weekday: 4, windows: [480..<720, 719..<840]) }
    try store.setPracticeHours(weekday: 4, windows: [960..<1080, 480..<600, 600..<780])
    let other = try practice.open()
    #expect(try other.practiceHours().windows(on: 4) == [480..<780, 960..<1080])
    #expect(try other.practiceHours().windows(on: 5) == [480..<1320])
    #expect(try other.appointmentsNeedingPracticeHoursReview() == [committed])
    #expect(try other.standingVisitsNeedingNewTime(on: noon.start).map(\.slot.id) == [slots.vacant.id])
    #expect(try other.projectedStandingVisits(on: noon.start).isEmpty)
    #expect(throws: ScheduleError.outsidePracticeHours) { try other.bookStandingVisit(slotID: slots.vacant.id, on: noon.start) }
    #expect(throws: ScheduleError.outsidePracticeHours) {
        try other.move(appointmentID: committed.id, to: practice.time(date, at: 770, duration: 20))
    }
    let adjacent = try other.book(clientID: slots.vacant.client.id, at: practice.time(date, at: 750, duration: 30))
    #expect(throws: ScheduleError.overlap(client: slots.moving.client.name)) {
        try other.book(clientID: slots.vacant.client.id, at: practice.time(date, at: 960, duration: 15))
    }
    let moved = try other.move(appointmentID: committed.id, to: practice.time(date, at: 1020, duration: 60))
    #expect(moved.id == committed.id)
    #expect(try other.appointments() == [adjacent, moved])
    #expect(try other.appointmentsNeedingPracticeHoursReview().isEmpty)
}

@Test func hoursAndClientEditsInvalidateStaleVacancyMoves() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let slots = try practice.seed(in: store)
    try practice.saveAbsence(for: slots.vacant, in: store)
    try store.setWeeklyAvailability(WeeklyAvailability(weekday: 4, window: 720..<990), for: slots.moving.client.id)
    let day = try practice.time(practice.dates[0], at: 720).start
    let slotID = slots.moving.id
    let suggestions = try store.previewVacancyMoves(on: [day], movingSlotID: slotID)
    try #require(suggestions.count == 1)

    let other = try practice.open()
    try other.setPracticeHours(weekday: 4, windows: [480..<809, 900..<1320])
    #expect(try store.previewVacancyMoves(on: [day], movingSlotID: slotID).isEmpty)
    #expect(throws: VacancyError.suggestionUnavailable) { try store.acceptVacancyMoves(suggestions, movingSlotID: slotID) }
    try other.setPracticeHours(weekday: 4, windows: [480..<1320])
    #expect(try store.previewVacancyMoves(on: [day], movingSlotID: slotID) == suggestions)

    let profile = try other.clientProfile(id: slots.moving.client.id)
    let inactive = try other.updateClientProfile(clientID: profile.client.id, expectedRevisionID: profile.revisionID,
                                                 name: profile.client.name, details: ClientDetails(inactiveFrom: practice.dates[0]))
    #expect(try store.previewVacancyMoves(on: [day], movingSlotID: slotID).isEmpty)
    #expect(throws: VacancyError.suggestionUnavailable) { try store.acceptVacancyMoves(suggestions, movingSlotID: slotID) }
    #expect(try practice.operationCounts() == [0, 0])
    let renamed = try other.updateClientProfile(clientID: profile.client.id, expectedRevisionID: inactive.revisionID,
                                                name: "Jamie Updated", details: profile.details)
    let accepted = try store.acceptVacancyMoves(suggestions, movingSlotID: slotID)
    #expect(accepted.map(\.client) == [renamed.client])
    #expect(accepted.map(\.id) == suggestions.map(\.original.id))
    #expect(try store.acceptVacancyMoves(suggestions, movingSlotID: slotID) == accepted)
    #expect(try practice.operationCounts() == [1, 1])
}

@Test func workingIntervalsUseCivilTimeAndAdjacentDays() throws {
    let zone = try #require(TimeZone(identifier: "America/Vancouver"))
    let split = try PracticeHours(overrides: [7: [1320..<1440], 1: [0..<120]])
    let crossing = try AppointmentTime(civilDate: "2026-03-07", minuteOfDay: 1380, zone: zone, duration: 120)
    #expect(split.allows(crossing))
    let closed = try PracticeHours(overrides: [7: [1320..<1440], 1: []])
    #expect(!closed.allows(crossing))
    let spring = try PracticeHours(overrides: [1: [120..<240]])
    let shiftedOpen = try AppointmentTime(civilDate: "2026-03-08", minuteOfDay: 180, zone: zone, duration: 60)
    #expect(spring.allows(shiftedOpen))
    let splitByGap = try PracticeHours(overrides: [1: [60..<130, 150..<240]])
    let spansGap = try AppointmentTime(civilDate: "2026-03-08", minuteOfDay: 60, zone: zone, duration: 120)
    #expect(splitByGap.allows(spansGap))
}

@Test func migrationKeepsLegacyRecordsAndMakesAConsistentBackup() throws {
    let practice = VacancyPractice()
    let slots: (vacant: StandingSlot, moving: StandingSlot)
    let appointment: Appointment
    do {
        let store = try practice.open()
        slots = try practice.seed(in: store)
        appointment = try store.bookStandingVisit(slotID: slots.vacant.id, on: practice.time(practice.dates[0], at: 720).start)
        try store.setWeeklyAvailability(WeeklyAvailability(weekday: 4, window: 720..<990), for: slots.moving.client.id)
    }
    let legacyClientID = UUID()
    let legacy = try DatabaseQueue(path: practice.database.path)
    try legacy.write { db in
        try stripClientProfilesAndHoursSchema(from: db)
        try db.execute(sql: "INSERT INTO client_revision (id, client_id, name) VALUES (?, ?, ?)",
                       arguments: [UUID(), legacyClientID, "Committed in WAL"])
    }

    let upgraded = try practice.open()
    #expect(try upgraded.clientProfile(id: legacyClientID).client.name == "Committed in WAL")
    #expect(try upgraded.clientProfile(id: slots.vacant.client.id).details == ClientDetails())
    #expect(try upgraded.appointments() == [appointment])
    #expect(try upgraded.standingSlots(for: slots.moving.client.id) == [slots.moving])
    #expect(try upgraded.weeklyAvailability(for: slots.moving.client.id).count == 1)
    #expect(try upgraded.practiceHours().windows(on: 4) == [480..<1320])

    let backups = try FileManager.default.contentsOfDirectory(at: practice.directory, includingPropertiesForKeys: nil)
        .filter { $0.lastPathComponent.contains(".before-client-profiles-and-hours.") && $0.pathExtension == "sqlite" }
    try #require(backups.count == 1)
    var configuration = Configuration()
    configuration.readonly = true
    let snapshot = try DatabaseQueue(path: backups[0].path, configuration: configuration)
    try snapshot.read { db throws -> Void in
        #expect(try String.fetchOne(db, sql: "PRAGMA integrity_check") == "ok")
        #expect(try String.fetchOne(db, sql: "SELECT name FROM client_revision WHERE client_id = ?",
                                    arguments: [legacyClientID]) == "Committed in WAL")
        #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM appointment_op") == 1)
        #expect(try !db.tableExists("client_profile_op"))
    }
    #expect(try practice.open().appointments() == [appointment])
}

@Test func dataEditsRollBackWithPendingSyncWrites() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let profile = try store.addClientProfile(name: "Jamie Example")
    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { db in
        try db.execute(sql: """
            CREATE TRIGGER fail_practice_outbox BEFORE INSERT ON practice_data_outbox
            BEGIN SELECT RAISE(FAIL, 'Simulated interrupted save'); END;
            """)
    }
    #expect(throws: DatabaseError.self) { try store.addClientProfile(name: "Robin Example") }
    #expect(throws: DatabaseError.self) {
        try store.updateClientProfile(clientID: profile.client.id, expectedRevisionID: profile.revisionID,
                                      name: "Jamie Changed", details: profile.details)
    }
    #expect(throws: DatabaseError.self) { try store.setPracticeHours(weekday: 4, windows: []) }
    #expect(try store.clients() == [profile.client])
    #expect(try store.clientProfile(id: profile.client.id) == profile)
    #expect(try store.practiceHours().windows(on: 4) == [480..<1320])
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_practice_outbox") }
    try store.updateClientProfile(clientID: profile.client.id, expectedRevisionID: profile.revisionID,
                                  name: "Jamie Changed", details: profile.details)
    try store.setPracticeHours(weekday: 4, windows: [])
    try store.setPracticeHours(weekday: 4, windows: [])
    try db.read { db throws -> Void in
        #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM client_revision") == 1)
        #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM client_profile_op") == 2)
        #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM practice_hours_op") == 1)
        #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM practice_data_outbox") == 3)
    }
}
