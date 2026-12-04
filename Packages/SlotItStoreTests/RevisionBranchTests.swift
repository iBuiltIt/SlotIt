import Foundation
import GRDB
import SlotItDomain
import SlotItStore
import Testing

@Test func competingRosterAndProfileHeadsConvergeInEitherArrivalOrder() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let seed = try PracticeStore(url: folder.appending(path: "seed.sqlite"), initialTimeZone: .gmt)
    let plan = SessionPricing.Plan(name: "Example", prices: [.init(duration: 60, people: 1, cents: 5000)])
    try seed.saveSessionPricing(SessionPricing(durations: [60], maximumPeople: 2, plans: [plan]), expectedRevisionID: nil)
    let a = try seed.addClientProfile(name: "Avery Example")
    let b = try seed.addClient(name: "Robin Example")
    let group = try seed.createClientGroup(memberIDs: [a.client.id, b.id], defaults: GroupDefaults(planID: plan.id, duration: 60))
    let time = try AppointmentTime(civilDate: "2026-12-01", minuteOfDay: 600, zone: .gmt, duration: 60)
    let visit = try seed.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time)
    let other = try seed.addClient(name: "Quinn Example")
    let later = try AppointmentTime(civilDate: time.civilDate, minuteOfDay: 700, zone: .gmt, duration: 60)
    let unrelated = try seed.book(clientID: other.id, at: later)
    let source = folder.appending(path: "seed.json")
    _ = try seed.exportBackup(to: source)
    let planA = UUID(), planB = UUID(), profileA = UUID(), profileB = UUID()
    let settledPlan = UUID(), settledProfile = UUID()
    let rosterHeads: Set<UUID> = [planA, planB]
    let profileHeads: Set<UUID> = [profileA, profileB]
    var previews: [GroupAttendancePreview] = []
    for reversed in [false, true] {
        let url = folder.appending(path: "peer-\(reversed).sqlite")
        let store = try PracticeStore(url: url, now: { later.end })
        try store.restoreBackup(store.previewRestore(from: source))
        let db = try DatabaseQueue(path: url.path)
        let stale = try store.groupAttendanceSession(for: visit)
        try db.write { db in
            let siblings = [(planA, a.client.id, profileA, "Avery One"), (planB, b.id, profileB, "Avery Two")]
            for (id, away, profile, name) in reversed ? siblings.reversed() : siblings {
                try db.execute(sql: "INSERT INTO planned_attendees_revision (id, visit_id, away) VALUES (?, ?, ?)",
                               arguments: [id, visit.id, try JSONEncoder().encode([PlannedAttendeeID.client(away)])])
                try db.execute(sql: """
                    INSERT INTO client_profile_op (id, client_id, predecessor_id, name, details)
                    SELECT ?, client_id, id, ?, details FROM client_profile_op WHERE id = ?
                    """, arguments: [profile, name, a.revisionID])
            }
        }
        #expect(try Set(store.plannedAttendeeHeads(for: visit.id).map(\.id)) == rosterHeads)
        #expect(try Set(store.clientProfileHeads(for: a.client.id).map(\.revisionID)) == profileHeads)
        let nameReview = try #require(store.clientProfileFieldReviews(for: a.client.id).first)
        #expect(nameReview.field == .name)
        #expect(nameReview.observedHeads == profileHeads)
        #expect(throws: PracticeRevisionConflict.attendees(visit.id)) { try store.groupAttendanceSession(for: visit) }
        #expect(throws: PracticeRevisionConflict.attendees(visit.id)) { try store.previewGroupAttendance([b.id], in: stale) }
        #expect(throws: PracticeRevisionConflict.client(a.client.id)) { try store.clientProfile(id: a.client.id) }
        #expect(throws: PracticeRevisionConflict.client(a.client.id)) {
            try store.book(clientID: a.client.id, at: try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: 600, zone: .gmt, duration: 60))
        }
        #expect(try store.dayAttendeePlans().conflicts == [visit.id])
        #expect(try store.groupAttendanceSession(for: unrelated).plannedAway.isEmpty)
        #expect(try store.sessionVisits(for: other.id, projecting: []).map(\.id) == [unrelated.id])
        #expect(try store.clients().first { $0.id == a.client.id }?.isActive(on: time.civilDate) == false)
        #expect(throws: PracticeRevisionConflict.headsChanged) {
            try store.resolvePlannedAttendees(visit.id, choosing: planB, observedHeads: [planB])
        }
        #expect(throws: PracticeRevisionConflict.headsChanged) {
            try store.resolveClientProfile(a.client.id, choosing: profileB, observedHeads: [profileB])
        }
        let backup = folder.appending(path: "unsettled-\(reversed).json")
        _ = try store.exportBackup(to: backup)
        let recovered = try PracticeStore(url: folder.appending(path: "unsettled-\(reversed).sqlite"), now: { later.end })
        try recovered.restoreBackup(recovered.previewRestore(from: backup))
        #expect(try recovered.plannedAttendeeHeads(for: visit.id) == store.plannedAttendeeHeads(for: visit.id))
        #expect(try recovered.clientProfileHeads(for: a.client.id) == store.clientProfileHeads(for: a.client.id))
        #expect(try recovered.clientProfileFieldReviews(for: a.client.id) == [nameReview])
        for _ in 0..<2 {
            try store.resolvePlannedAttendees(visit.id, choosing: planB, observedHeads: rosterHeads, id: settledPlan)
            try store.resolveClientProfileField(a.client.id, choosing: profileA, in: nameReview, id: settledProfile)
        }
        #expect(try store.clientProfile(id: a.client.id).client.name == "Avery One")
        let session = try store.groupAttendanceSession(for: visit)
        #expect(session.plannedAway == [.client(b.id)])
        previews.append(try store.previewGroupAttendance([a.client.id], in: session))
        let resolvedBackup = folder.appending(path: "resolved-\(reversed).json")
        _ = try store.exportBackup(to: resolvedBackup)
        let resolved = try PracticeStore(url: folder.appending(path: "resolved-\(reversed).sqlite"), now: { later.end })
        try resolved.restoreBackup(resolved.previewRestore(from: resolvedBackup))
        #expect(try resolved.clientProfileHeads(for: a.client.id).map(\.revisionID) == [settledProfile])
        #expect(try resolved.plannedAttendeeHeads(for: visit.id).map(\.id) == [settledPlan])
        #expect(try db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM planned_attendees_outbox WHERE op_id = ?", arguments: [settledPlan]) } == 1)
    }
    #expect(previews.count == 2 && previews[0] == previews[1])
}

@Test func equivalentProfileHeadsCoalesceAndUnknownDifferencesStayDisputed() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "practice.sqlite")
    let store = try PracticeStore(url: url)
    let original = try store.addClientProfile(name: "Avery Example")
    let db = try DatabaseQueue(path: url.path)
    let a = UUID(), b = UUID()
    let precise = "123456789012345678901234567890"
    try db.write { db in
        for (id, extras) in [(a, "{\"first\":1,\"large\":\(precise)}"), (b, "{\"large\":\(precise),\"first\":1}")] {
            try db.execute(sql: """
                INSERT INTO client_profile_op (id, client_id, predecessor_id, name, details)
                SELECT ?, client_id, id, name, CAST(json_set(CAST(details AS TEXT), '$.extras', json(?)) AS BLOB)
                FROM client_profile_op WHERE id = ?
                """, arguments: [id, extras, original.revisionID])
        }
    }
    let current = try store.clientProfile(id: original.client.id)
    #expect(try store.clientProfileHeads(for: original.client.id).count == 2)
    let changed = try store.updateClientProfile(clientID: original.client.id, expectedRevisionID: current.revisionID,
                                                name: "Avery Updated", details: current.details)
    #expect(try store.clientProfileHeads(for: original.client.id).map(\.revisionID) == [changed.revisionID])
    let c = UUID()
    try db.write { db in
        try db.execute(sql: """
            INSERT INTO client_profile_op (id, client_id, predecessor_id, name, details)
            SELECT ?, client_id, ?, name, CAST(replace(CAST(details AS TEXT), ?, ?) AS BLOB)
            FROM client_profile_op WHERE id = ?
            """, arguments: [c, b, precise, String(precise.dropLast()) + "1", changed.revisionID])
    }
    #expect(throws: PracticeRevisionConflict.client(original.client.id)) { try store.clientProfile(id: original.client.id) }
    try db.write { db in
        try db.execute(sql: """
            CREATE TRIGGER interrupt_resolution BEFORE INSERT ON practice_data_outbox
            BEGIN SELECT RAISE(ABORT, 'interrupted'); END;
            """)
    }
    let expected: Set<UUID> = [changed.revisionID, c]
    let resolution = UUID()
    #expect(throws: DatabaseError.self) {
        try store.resolveClientProfile(original.client.id, choosing: c, observedHeads: expected, id: resolution)
    }
    #expect(try Set(store.clientProfileHeads(for: original.client.id).map(\.revisionID)) == expected)
    try db.write { try $0.execute(sql: "DROP TRIGGER interrupt_resolution") }
    try store.resolveClientProfile(original.client.id, choosing: c, observedHeads: expected, id: resolution)
    #expect(try store.clientProfile(id: original.client.id).revisionID == resolution)
}
