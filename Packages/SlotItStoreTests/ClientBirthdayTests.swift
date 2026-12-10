import Foundation
import SlotItDomain
import Testing

@Test func birthdayMatchesTheMonthAndDayOnly() {
    #expect(ClientBirthday.occurs("1992-04-06", on: "2026-04-06"))
    #expect(!ClientBirthday.occurs("1992-04-06", on: "2026-04-07"))
    #expect(!ClientBirthday.occurs("1992-04-06", on: "2026-05-06"))
    #expect(!ClientBirthday.occurs("not-a-date", on: "2026-04-06"))
    #expect(!ClientBirthday.occurs("1992-04-06", on: "April 6"))
}

@Test func february29IsObservedOnMarch1WhenTheYearHasNoFebruary29() {
    #expect(ClientBirthday.occurs("1988-02-29", on: "2028-02-29"))
    #expect(ClientBirthday.occurs("1988-02-29", on: "2000-02-29"))
    #expect(!ClientBirthday.occurs("1988-02-29", on: "2028-03-01"))
    #expect(!ClientBirthday.occurs("1988-02-29", on: "2000-03-01"))
    #expect(ClientBirthday.occurs("1988-02-29", on: "2026-03-01"))
    #expect(ClientBirthday.occurs("1988-02-29", on: "1900-03-01"))
    #expect(!ClientBirthday.occurs("1988-02-29", on: "2026-02-28"))
    #expect(!ClientBirthday.occurs("1988-02-29", on: "1900-02-28"))
}

@Test func birthdayListKeepsActiveClientsInTheFilter() {
    let jordan = candidate("Jordan", birthday: "1992-04-06")
    let sam = candidate("Sam", birthday: "1980-04-06")
    let archived = candidate("Alex", birthday: "1975-04-06", inactiveFrom: "2026-01-01")
    let later = candidate("Riley", birthday: "1990-04-06", activeFrom: "2026-05-01")
    let conflict = ClientBirthday.Candidate(
        client: Client(id: UUID(), name: "Casey", hasProfileConflict: true), birthday: "1984-04-06")
    let people = ClientBirthday.matching(on: "2026-04-06", candidates: [sam, archived, jordan, later, conflict])

    #expect(people.map(\.name) == ["Jordan", "Sam"])
    #expect(ClientBirthday.matching(on: "2026-04-06", candidates: [jordan, sam], included: [jordan.client.id]).map(\.name) == ["Jordan"])
    #expect(ClientBirthday.matching(on: "2026-04-07", candidates: [jordan]).isEmpty)
}

@Test func birthdayOnAVisitIsSeparateFromSomeoneWithNoSession() {
    let jordan = ClientBirthday(clientID: UUID(), name: "Jordan")
    let sam = ClientBirthday(clientID: UUID(), name: "Sam")
    let alex = ClientBirthday(clientID: UUID(), name: "Alex")
    let visit = UUID()
    let placed = ClientBirthday.Placement.place([jordan, sam, alex], on: [
        .init(id: visit, participantIDs: [jordan.clientID]),
        .init(id: nil, participantIDs: [sam.clientID]),
    ])

    #expect(placed.phrase(for: visit) == "Jordan’s birthday")
    #expect(placed.phrase(for: UUID()) == nil)
    #expect(placed.unscheduled.map(\.name) == ["Alex"])
    #expect(ClientBirthday.phrase(for: [jordan, sam]) == "Jordan and Sam’s birthdays")
    #expect(ClientBirthday.phrase(for: [jordan, sam, alex]) == "Jordan, Sam, and Alex’s birthdays")
}

@Test func namedDropInCountsAsOnTheVisit() {
    let jordan = UUID()
    let guest = PlannedDropIn(person: .guest)
    let named = PlannedDropIn(person: .client(jordan))
    let ids = ClientBirthday.sessionIDs([UUID()], dropIns: [guest, named])
    #expect(ids.contains(jordan))
    #expect(ids.count == 2)
}

private func candidate(_ name: String, birthday: String, activeFrom: String? = nil, inactiveFrom: String? = nil) -> ClientBirthday.Candidate {
    ClientBirthday.Candidate(client: Client(id: UUID(), name: name, activeFrom: activeFrom, inactiveFrom: inactiveFrom),
                             birthday: birthday)
}
