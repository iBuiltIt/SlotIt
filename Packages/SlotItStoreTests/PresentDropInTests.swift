import Foundation
import SlotItDomain
import Testing

@Test func presentDropInsKeepPeopleWhoCameAndOmitThePlannedPersonWhoDidNot() {
    let host = UUID()
    let partner = UUID()
    let planned = UUID()
    let arrived = UUID()
    let roster = GroupRoster(id: UUID(), members: [
        .init(id: host, name: "Jack Yee"),
        .init(id: partner, name: "Karen Chen"),
    ])
    let decision = GroupAttendanceDecision(
        attendeeIDs: [host, partner, arrived],
        purchaseID: nil,
        guestCount: 1,
        attendeePayments: [
            arrived: .needsPayment,
            host: .needsPayment,
            planned: .prepaid(UUID()),
        ]
    )
    let listed = decision.presentDropIns(in: roster)
    #expect(listed.people == [PresentDropIn(clientID: arrived, needsOwnPayment: true)])
    #expect(listed.people.allSatisfy { $0.clientID != planned && $0.clientID != host && $0.clientID != partner })
    #expect(listed.guests == 1)
}

@Test func presentDropInsTreatACoveredOrComplimentaryDropInAsSettled() {
    let host = UUID()
    let covered = UUID()
    let complimentary = UUID()
    let roster = GroupRoster(id: host, members: [.init(id: host, name: "Stefan Wessels")])
    let decision = GroupAttendanceDecision(
        attendeeIDs: [host, covered, complimentary],
        purchaseID: UUID(),
        attendeePayments: [
            covered: .prepaid(UUID()),
            complimentary: .noCharge,
        ]
    )
    let listed = decision.presentDropIns(in: roster)
    #expect(listed.people == [
        PresentDropIn(clientID: covered, needsOwnPayment: false),
        PresentDropIn(clientID: complimentary, needsOwnPayment: false),
    ])
    #expect(listed.guests == 0)
}
