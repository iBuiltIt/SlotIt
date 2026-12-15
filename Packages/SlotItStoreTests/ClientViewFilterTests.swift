import Foundation
import SlotItDomain
import SlotItStore
import Testing

@Test func clientViewFilterAppliesOnCloseAndClearsWithoutClosing() {
    var filter = ClientViewFilter()
    let avery = UUID()
    let robin = UUID()
    #expect(filter.includes([robin]))

    filter.toggleChooser()
    filter.toggle(avery)
    #expect(filter.chooserOpen)
    #expect(filter.includes([robin]))

    filter.toggleChooser()
    #expect(!filter.chooserOpen)
    #expect(filter.search.isEmpty)
    #expect(filter.includes([avery, robin]))
    #expect(!filter.includes([robin]))

    filter.toggleChooser()
    filter.toggle(robin)
    filter.search = "rob"
    filter.clear()
    #expect(filter.chooserOpen)
    #expect(filter.search == "rob")
    #expect(filter.selected.isEmpty)
    #expect(!filter.isActive)
    #expect(filter.includes([robin]))

    filter.toggle(avery)
    filter.toggle(robin)
    filter.toggleChooser()
    #expect(filter.applied == [avery, robin])
    #expect(filter.search.isEmpty)
    #expect(filter.includes([avery]))
    #expect(!filter.includes([UUID()]))
}

@Test func clientViewFilterSearchNarrowsTheListAndKeepsHiddenSelections() {
    let avery = UUID()
    let robin = UUID()
    let clients = [
        Client(id: robin, name: "Robin Example", nickname: "Rob"),
        Client(id: avery, name: "Avery Example"),
    ]
    var filter = ClientViewFilter()
    filter.toggle(robin)
    filter.search = "ave"
    #expect(filter.listed(clients).map(\.id) == [avery])
    #expect(filter.selected == [robin])
    filter.search = "   "
    #expect(filter.listed(clients).map(\.id) == [avery, robin])
}

@Test func overviewFilterKeepsAGroupVisitOnceWhenAnyMemberIsSelected() throws {
    let fixture = OverviewPractice()
    let store = try fixture.open("2026-12-01", minute: 750)
    let plan = SessionPricing.Plan(name: "Regular Example", prices: [
        .init(duration: 60, people: 1, cents: 8_800),
        .init(duration: 60, people: 2, cents: 11_000),
    ])
    try store.saveSessionPricing(SessionPricing(durations: [60], maximumPeople: 2, plans: [plan]),
                                expectedRevisionID: nil)
    let avery = try store.addClient(name: "Avery Example")
    let robin = try store.addClient(name: "Robin Example")
    let sam = try store.addClient(name: "Sam Example")
    let group = try store.createClientGroup(memberIDs: [avery.id, robin.id],
                                            defaults: .init(duration: 60, name: "Morning Partners"))
    let together = try store.book(groupID: group.id, expectedRevisionID: group.revisionID,
                                  at: fixture.time("2026-12-01", minute: 540))
    let averySolo = try store.book(clientID: avery.id, at: fixture.time("2026-12-01", minute: 720))
    let samSolo = try store.book(clientID: sam.id, at: fixture.time("2026-12-01", minute: 840))
    let report = try store.practiceOverview(in: fixture.period(.day, "2026-12-01"))
    #expect(Set(report.visits.map(\.id)) == [together.id, averySolo.id, samSolo.id])

    let averyOnly = report.limited(to: [avery.id], asOf: fixture.cutoff)
    #expect(Set(averyOnly.visits.map(\.id)) == [together.id, averySolo.id])
    #expect(averyOnly.visits.filter { $0.id == together.id }.count == 1)
    #expect(averyOnly.totals.worked == averyOnly.visits.reduce(0) { $0 + $1.totals.worked })
    #expect(averyOnly.totals.remaining == averyOnly.visits.reduce(0) { $0 + $1.totals.remaining })
    #expect(averyOnly.issueCounts[.attendance, default: 0] ==
            averyOnly.visits.filter { $0.issues.contains(.attendance) }.count)

    let everyone = report.limited(to: [], asOf: fixture.cutoff)
    #expect(everyone.visits.map(\.id) == report.visits.map(\.id))
    #expect(everyone.totals == report.totals)
}

@Test func clientViewFilterCombinesPlannedAndRecordedNamesWithoutGuests() {
    let host = UUID(), covered = UUID(), selfPaying = UUID(), extra = UUID()
    let guest = PlannedDropIn(person: .guest)
    let clients = ClientViewFilter.visitClients([host], dropIns: [
        PlannedDropIn(person: .client(covered)),
        PlannedDropIn(person: .client(selfPaying), usesOwnSessions: true),
        guest,
    ], attended: [host, selfPaying, extra])
    #expect(clients == [host, covered, selfPaying, extra])
    #expect(!ClientViewFilter.includes(clients, selected: [guest.id]))
}

@Test func overviewFilterIncludesPlannedAndRecordedDropInsOnce() throws {
    let fixture = OverviewPractice()
    let date = "2026-12-01"
    let store = try fixture.open(date, minute: 750)
    let host = try store.addClient(name: "Avery Example")
    let visitor = try store.addClient(name: "Sam Example")
    let past = try store.book(clientID: host.id, at: fixture.time(date, minute: 540))
    let future = try store.book(clientID: host.id, at: fixture.time(date, minute: 840))
    _ = try store.book(clientID: host.id, at: fixture.time(date, minute: 960))
    let session = try store.groupAttendanceSession(for: past)
    let preview = try store.previewGroupAttendance([host.id, visitor.id], in: session)
    _ = try store.saveGroupAttendance(preview, in: session)
    let review = try store.reviewPlannedAttendees(for: .booking(future))
    let named = PlannedDropIn(person: .client(visitor.id), usesOwnSessions: true)
    try store.savePlannedAttendees([], oneTimeDropIns: [named], review: review, id: UUID())

    let report = try store.practiceOverview(in: fixture.period(.day, date))
    let selected = report.limited(to: [visitor.id], asOf: fixture.cutoff)
    #expect(selected.visits.map(\.id) == [past.id, future.id])
    let both = report.limited(to: [host.id, visitor.id], asOf: fixture.cutoff)
    #expect(both.visits.count == 3)
    #expect(both.totals == report.totals)
}
