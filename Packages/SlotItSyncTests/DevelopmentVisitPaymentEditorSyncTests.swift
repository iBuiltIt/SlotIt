import Foundation
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentVisitPaymentEditorSyncTests {
    private typealias Fixture = DevelopmentProfileCloudFixture

    @Test(arguments: [false, true])
    func eitherPeerCanKeepTheOtherUnpaidGroupPayer(chooseOnFirst: Bool) async throws {
        let fixture = try await Fixture(withThirdClient: true, maximumPeople: 3)
        let first = fixture.first, second = fixture.second
        let host = fixture.clientID, left = fixture.recipientID, right = try #require(fixture.thirdClientID)
        let extra = try first.store.addClientProfile(name: "Sidney Example")
        let selfPayer = extra.client.id
        let group = try first.store.createClientGroup(memberIDs: [host, left, right], defaults: .init(duration: 60))
        let personalReceipt = try buy(Fixture.package, on: first.store, account: .personal(selfPayer), fixture: fixture)
        let setup = try await fixture.upload(first)
        #expect(Set(setup.map(\.operation.id)) == [extra.revisionID, group.revisionID])
        try await fixture.fetch(setup.map(\.operation.id), on: second)
        let visit = try await book(group, withReceipt: personalReceipt, for: selfPayer, in: fixture)
        let attendees = Set([host, left, right, selfPayer])
        let recorded = try first.store.groupAttendanceSession(for: visit)
        let initial = try first.store.previewGroupAttendance(attendees, additionalOwnSessions: [selfPayer], in: recorded)
        let independent: [UUID: GroupAttendeePayment] = [selfPayer: .prepaid(personalReceipt)]
        let baseline = GroupAttendanceDecision(attendeeIDs: attendees, purchaseID: nil, attendeePayments: independent, payerID: host)
        #expect(initial.operation.decision == baseline && baseline.needsPayment)
        let initialID = UUID()
        _ = try first.store.saveGroupAttendance(initial, in: recorded, id: initialID)
        #expect(try await fixture.upload(first).map(\.operation.id) == [initialID])
        try await fixture.fetch([initialID], on: second)

        var submissions: [PracticeSyncStoredOperation] = []
        let leftID = UUID(), rightID = UUID()
        for (peer, payer, id) in [(first, left, leftID), (second, right, rightID)] {
            let line = try #require(try peer.store.reviewVisitPayment(for: visit).first(where: \.isHost))
            #expect(line.account == .personal(host) && line.status == .needsPayment && !line.requiresPayer)
            #expect(Set(line.alternatePayers.map(\.id)) == [left, right])
            let session = try #require(line.payerChangeSession)
            let preview = try peer.store.previewGroupPayerChange(to: payer, in: session)
            let expected = GroupAttendanceDecision(attendeeIDs: attendees, purchaseID: nil, attendeePayments: independent, payerID: payer)
            #expect(preview.operation == GroupAttendanceOperation(appointmentID: visit.id, roster: group.roster,
                scheduled: visit.time, bookingHeads: recorded.bookingHeads, predecessors: [initialID], decision: expected, reassignedPayer: true))
            _ = try peer.store.saveGroupAttendance(preview, in: session, id: id)
            let pending = try await fixture.pending(peer)
            #expect(pending.map(\.operation.id) == [id])
            #expect(try attendance(try #require(pending.first)) == preview.operation)
            let backup = try fixture.restoreLocal(from: peer.store, expectedRemainingSessions: 3)
            #expect(try backup.prepareBackupExport().summary.pending == 1)
            #expect(try backup.groupAttendanceReviews()[visit.id]?.decision == expected)
            #expect(try await fixture.upload(peer) == pending)
            submissions.append(contentsOf: pending)
        }
        try await fixture.fetch([rightID, rightID], on: first)
        try await fixture.fetch([leftID, leftID], on: second)
        let rivals: Set<UUID> = [leftID, rightID]
        let review = try #require(try first.store.groupAttendanceReviews()[visit.id])
        #expect(try second.store.groupAttendanceReviews()[visit.id] == review)
        #expect(review.needsReview && review.requiresPaymentChoice && review.headIDs == rivals && review.decision == baseline)
        #expect(review.recordedChoices.map(\.id).sorted() == rivals.sorted())
        for (id, payer) in [(leftID, left), (rightID, right)] {
            let choice = try #require(review.recordedChoices.first { $0.id == id })
            #expect(choice.isPayerChoice && choice.decision?.payerID == payer && choice.decision?.purchaseID == nil)
            #expect(choice.decision?.attendeePayments == independent)
        }
        try await fixture.checkCaughtUp()
        let open = try fixture.restoreLocal(from: second.store, expectedRemainingSessions: 3)
        #expect(try open.groupAttendanceReviews()[visit.id] == review)

        let chooser = chooseOnFirst ? first : second, receiver = chooseOnFirst ? second : first
        let selected = chooseOnFirst ? rightID : leftID
        let payer = chooseOnFirst ? right : left
        let session = try chooser.store.groupAttendanceSession(for: visit)
        let choice = try chooser.store.previewGroupAttendanceChoice(selected, in: session)
        #expect(choice.operation.predecessors == rivals && choice.operation.decision?.payerID == payer)
        #expect(choice.operation.decision?.attendeePayments == independent && choice.operation.decision?.needsPayment == true)
        let choiceID = UUID()
        _ = try chooser.store.saveGroupAttendance(choice, in: session, id: choiceID)
        let pending = try await fixture.pending(chooser)
        #expect(pending.map(\.operation.id) == [choiceID])
        #expect(try attendance(try #require(pending.first)) == choice.operation)
        let saved = try fixture.restoreLocal(from: chooser.store, expectedRemainingSessions: 3)
        #expect(try saved.prepareBackupExport().summary.pending == 1)
        #expect(try await fixture.upload(chooser) == pending)
        try await fixture.fetch([choiceID, choiceID], on: receiver)
        for store in [first.store, second.store, saved] {
            let final = try #require(try store.groupAttendanceReviews()[visit.id])
            #expect(final.headIDs == [choiceID] && !final.needsReview && final.decision == choice.operation.decision)
            try checkDebits(on: store, visit: visit, host: payer, hostReceipt: nil, independent: selfPayer, personalReceipt: personalReceipt)
        }
        for peer in [first, second] { try fixture.checkRetained(submissions + pending, on: peer) }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: saved, expectedRemainingSessions: 3)
        let account = PackagePurchaseAccount.groupBuyer(groupID: group.id, clientID: payer)
        let hostReceipt = try buy(.init(duration: 60, people: 3), on: restored.second.store, account: account, fixture: restored)
        #expect(try await restored.upload(restored.second).map(\.operation.id) == [hostReceipt])
        try await restored.fetch([hostReceipt], on: restored.first)
        let line = try #require(try restored.second.store.reviewVisitPayment(for: visit).first(where: \.isHost))
        guard case .shared(let restoredSession, let application)? = line.settlement else { throw AttendanceError.invalidEntry }
        #expect(application.operation.decision?.purchaseID == hostReceipt && application.operation.predecessors == [choiceID])
        let applicationID = UUID()
        _ = try restored.second.store.saveGroupAttendance(application, in: restoredSession, id: applicationID)
        let sent = try await restored.upload(restored.second)
        #expect(sent.map(\.operation.id) == [applicationID])
        #expect(try attendance(try #require(sent.first)) == application.operation)
        try await restored.fetch([applicationID], on: restored.first)
        for peer in [restored.first, restored.second] {
            try checkDebits(on: peer.store, visit: visit, host: payer, hostReceipt: hostReceipt,
                            independent: selfPayer, personalReceipt: personalReceipt)
            #expect(try peer.store.soloPackages(clientID: payer).balances[.init(duration: 60, people: 3)] == 1)
        }
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true], [false, true])
    func eitherPeerCanKeepTheOtherNamedOrAnonymousNoCharge(keepNamed: Bool, initiallyUnpaid: Bool) async throws {
        let fixture = try await Fixture(withThirdClient: true, maximumPeople: 4)
        let first = fixture.first, second = fixture.second
        let host = fixture.clientID, member = fixture.recipientID, named = try #require(fixture.thirdClientID)
        let extra = try first.store.addClientProfile(name: "Sidney Example")
        let selfPayer = extra.client.id
        let group = try first.store.createClientGroup(memberIDs: [host, member], defaults: .init(duration: 60))
        let hostPackage = GroupPackage(duration: 60, people: 3)
        let hostReceipt = try buy(hostPackage, on: first.store, account: .groupBuyer(groupID: group.id, clientID: host), fixture: fixture)
        let personalReceipt = try buy(Fixture.package, on: first.store, account: .personal(selfPayer), fixture: fixture)
        let setup = try await fixture.upload(first)
        #expect(Set(setup.map(\.operation.id)) == [extra.revisionID, group.revisionID, hostReceipt])
        try await fixture.fetch(setup.map(\.operation.id), on: second)
        let visit = try await book(group, withReceipt: personalReceipt, for: selfPayer, in: fixture)
        let attendees = Set([host, member, named, selfPayer])
        let recorded = try first.store.groupAttendanceSession(for: visit)
        let initial = try first.store.previewGroupAttendance(attendees, guestCount: 1, useSmallerPackage: initiallyUnpaid ? nil : true,
            additionalOwnSessions: [selfPayer], in: recorded)
        let independent: [UUID: GroupAttendeePayment] = [selfPayer: .prepaid(personalReceipt)]
        let originalDebit = initiallyUnpaid ? nil : hostReceipt
        let baseline = GroupAttendanceDecision(attendeeIDs: attendees, purchaseID: originalDebit, guestCount: 1,
            overage: initiallyUnpaid ? nil : .open(coveredPeople: 3), attendeePayments: independent, payerID: host)
        #expect(initial.operation.decision == baseline)
        let initialID = UUID()
        _ = try first.store.saveGroupAttendance(initial, in: recorded, id: initialID)
        #expect(try await fixture.upload(first).map(\.operation.id) == [initialID])
        try await fixture.fetch([initialID], on: second)

        let namedID = UUID(), anonymousID = UUID()
        let namedDecision = GroupAttendanceDecision(attendeeIDs: attendees, purchaseID: hostReceipt, guestCount: 1,
            attendeePayments: [selfPayer: .prepaid(personalReceipt), named: .noCharge], payerID: host)
        let anonymousDecision = GroupAttendanceDecision(attendeeIDs: attendees, purchaseID: hostReceipt, guestCount: 1,
            attendeePayments: independent, payerID: host, noChargeGuestCount: 1)
        var submissions: [PracticeSyncStoredOperation] = []
        for (peer, id, clients, guests, decision) in [(first, namedID, Set([named]), 0, namedDecision),
                                                      (second, anonymousID, Set<UUID>(), 1, anonymousDecision)] {
            let line = try #require(try peer.store.reviewVisitPayment(for: visit).first(where: \.isHost))
            #expect(line.status == (initiallyUnpaid ? .needsPayment : .overage))
            let payment = try #require(line.dropInPayment)
            #expect(payment.dropIns.map(\.id) == [named] && payment.billableGuests == 1 && payment.complimentaryPlaces == 1)
            try peer.store.saveDropInPayment(.noCharge(clients: clients, guests: guests), from: payment, id: id)
            let pending = try await fixture.pending(peer)
            #expect(pending.map(\.operation.id) == [id])
            let proof = try attendance(try #require(pending.first))
            #expect(proof == GroupAttendanceOperation(appointmentID: visit.id, roster: group.roster,
                scheduled: visit.time, bookingHeads: recorded.bookingHeads, predecessors: [initialID], decision: decision,
                dropInPaymentResolution: .noCharge))
            let backup = try fixture.restoreLocal(from: peer.store, expectedRemainingSessions: 4)
            #expect(try backup.prepareBackupExport().summary.pending == 1)
            #expect(try backup.groupAttendanceReviews()[visit.id]?.decision == decision)
            #expect(try await fixture.upload(peer) == pending)
            submissions.append(contentsOf: pending)
        }
        try await fixture.fetch([anonymousID, anonymousID], on: first)
        try await fixture.fetch([namedID, namedID], on: second)
        let rivals: Set<UUID> = [namedID, anonymousID]
        let review = try #require(try first.store.groupAttendanceReviews()[visit.id])
        #expect(try second.store.groupAttendanceReviews()[visit.id] == review)
        #expect(review.headIDs == rivals && review.decision == baseline && review.needsReview && review.requiresPaymentChoice)
        #expect(review.recordedChoices.map(\.id).sorted() == rivals.sorted())
        for (id, decision) in [(namedID, namedDecision), (anonymousID, anonymousDecision)] {
            let choice = try #require(review.recordedChoices.first { $0.id == id })
            #expect(choice.decision == decision && choice.dropInPaymentResolution == .noCharge)
            #expect(choice.reservesPrepaidSession == initiallyUnpaid)
        }
        for peer in [first, second] {
            try checkDebits(on: peer.store, visit: visit, host: host, hostReceipt: originalDebit,
                            independent: selfPayer, personalReceipt: personalReceipt)
            #expect(try peer.store.soloPackages(clientID: host).balances[hostPackage] == 1)
        }
        try await fixture.checkCaughtUp()
        let open = try fixture.restoreLocal(from: first.store, expectedRemainingSessions: 4)
        #expect(try open.groupAttendanceReviews()[visit.id] == review)

        let chooser = keepNamed ? second : first, receiver = keepNamed ? first : second
        let selected = keepNamed ? namedID : anonymousID
        let expected = keepNamed ? namedDecision : anonymousDecision
        let session = try chooser.store.groupAttendanceSession(for: visit)
        let selection = try chooser.store.previewGroupAttendanceChoice(selected, in: session)
        #expect(selection.operation.predecessors == rivals && selection.operation.decision == expected)
        #expect(selection.operation.keptDropInPaymentID == selected)
        let choiceID = UUID()
        _ = try chooser.store.saveGroupAttendance(selection, in: session, id: choiceID)
        let pending = try await fixture.pending(chooser)
        #expect(pending.map(\.operation.id) == [choiceID])
        #expect(try attendance(try #require(pending.first)) == selection.operation)
        let saved = try fixture.restoreLocal(from: chooser.store, expectedRemainingSessions: 4)
        #expect(try saved.prepareBackupExport().summary.pending == 1)
        #expect(try await fixture.upload(chooser) == pending)
        try await fixture.fetch([choiceID, choiceID], on: receiver)
        for store in [first.store, second.store, saved] {
            let final = try #require(try store.groupAttendanceReviews()[visit.id])
            #expect(final.headIDs == [choiceID] && !final.needsReview && final.decision == expected)
            try checkDebits(on: store, visit: visit, host: host, hostReceipt: hostReceipt,
                            independent: selfPayer, personalReceipt: personalReceipt)
        }
        for peer in [first, second] { try fixture.checkRetained(submissions + pending, on: peer) }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: saved, expectedRemainingSessions: 4)
        let live = try restored.second.store.groupAttendanceSession(for: visit)
        let next = try restored.second.store.previewGroupAttendance(attendees.subtracting([member]), guestCount: 2, in: live)
        #expect(next.operation.predecessors == [choiceID])
        #expect(next.operation.decision?.attendeePayments == expected.attendeePayments)
        #expect(next.operation.decision?.noChargeGuestCount == expected.noChargeGuestCount)
        #expect(next.operation.decision?.guestCount == 2 && next.operation.decision?.purchaseID == hostReceipt)
        let nextID = UUID()
        _ = try restored.second.store.saveGroupAttendance(next, in: live, id: nextID)
        let sent = try await restored.upload(restored.second)
        #expect(sent.map(\.operation.id) == [nextID])
        #expect(try attendance(try #require(sent.first)) == next.operation)
        try await restored.fetch([nextID], on: restored.first)
        for peer in [restored.first, restored.second] {
            #expect(try peer.store.groupAttendanceReviews()[visit.id]?.decision == next.operation.decision)
            try checkDebits(on: peer.store, visit: visit, host: host, hostReceipt: hostReceipt,
                            independent: selfPayer, personalReceipt: personalReceipt)
            #expect(try peer.store.soloPackages(clientID: host).balances[hostPackage] == 1)
        }
        try await restored.checkCaughtUp()
    }

    enum ApplicationReview: CaseIterable, Sendable {
        case noCharge, unpaidApplications, overageApplications, separatePaidRoots, separateUnpaidRoots
    }

    @Test(arguments: ApplicationReview.allCases, [false, true])
    func eitherPeerCanKeepTheOtherApplicationOrNoCharge(payment: ApplicationReview, keepApplication: Bool) async throws {
        let twoApplications = payment == .unpaidApplications || payment == .overageApplications
        let separateRoots = payment == .separatePaidRoots || payment == .separateUnpaidRoots
        let paidBase = payment == .overageApplications || payment == .separatePaidRoots
        let fixture = try await Fixture(withThirdClient: true, maximumPeople: 3)
        let applying = fixture.first, second = fixture.second
        let host = fixture.clientID, member = fixture.recipientID, selfPayer = try #require(fixture.thirdClientID)
        let group = try applying.store.createClientGroup(memberIDs: [host, member], defaults: .init(duration: 60))
        let base = GroupPackage(duration: 60, people: 2), full = GroupPackage(duration: 60, people: 3)
        let account = PackagePurchaseAccount.groupBuyer(groupID: group.id, clientID: host)
        let smallerReceipt = try buy(base, on: applying.store, account: account, fixture: fixture)
        let separateReceipt = try buy(Fixture.package, on: applying.store, account: .personal(selfPayer), fixture: fixture)
        let setup = try await fixture.upload(applying)
        #expect(Set(setup.map(\.operation.id)) == [group.revisionID, smallerReceipt, separateReceipt])
        try await fixture.fetch(setup.map(\.operation.id), on: second)
        let time = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: 540, zone: .gmt, duration: 60)
        let visit = try applying.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time)
        let booking = try await fixture.upload(applying)
        let book = try PracticeBookingSyncWire.booking(try #require(booking.first))
        #expect(booking.count == 1 && book.appointmentID == visit.id && book.group == group.roster)
        try await fixture.fetch([book.id], on: second)
        let attendees: Set<UUID> = [host, member, selfPayer]
        let originalSession = try applying.store.groupAttendanceSession(for: visit)
        let separate: [UUID: GroupAttendeePayment] = [selfPayer: .prepaid(separateReceipt)]
        let first = try applying.store.previewGroupAttendance(attendees, guestCount: 1, useSmallerPackage: paidBase ? true : nil,
                                                               additionalOwnSessions: [selfPayer], in: originalSession)
        let baseline = GroupAttendanceDecision(attendeeIDs: attendees, purchaseID: paidBase ? smallerReceipt : nil,
            guestCount: 1, overage: paidBase ? .open(coveredPeople: 2) : nil, attendeePayments: separate, payerID: host)
        #expect(first.operation.decision == baseline && baseline.needsPayment == !paidBase)
        let origin = UUID()
        _ = try applying.store.saveGroupAttendance(first, in: originalSession, id: origin)
        let firstRoot = try await fixture.upload(applying)
        #expect(firstRoot.map(\.operation.id) == [origin])
        #expect(try attendance(#require(firstRoot.first)) == first.operation)
        let otherOrigin: UUID
        var exactRoots = firstRoot
        if separateRoots {
            let peerSession = try second.store.groupAttendanceSession(for: visit)
            let peerPreview = try second.store.previewGroupAttendance(attendees, guestCount: 1,
                useSmallerPackage: paidBase ? true : nil, additionalOwnSessions: [selfPayer], in: peerSession)
            #expect(peerPreview.operation == first.operation)
            otherOrigin = UUID()
            _ = try second.store.saveGroupAttendance(peerPreview, in: peerSession, id: otherOrigin)
            let secondRoot = try await fixture.upload(second)
            #expect(secondRoot.map(\.operation.id) == [otherOrigin])
            #expect(try attendance(#require(secondRoot.first)) == first.operation)
            exactRoots.append(contentsOf: secondRoot)
        } else {
            otherOrigin = origin
            try await fixture.fetch([origin], on: second)
        }
        let fullReceipt = try buy(full, on: applying.store, account: account, fixture: fixture)
        #expect(try await fixture.upload(applying).map(\.operation.id) == [fullReceipt])
        let otherReceipt: UUID
        if twoApplications {
            otherReceipt = try buy(full, on: second.store, account: account, fixture: fixture, date: "2026-11-30")
            #expect(try await fixture.upload(second).map(\.operation.id) == [otherReceipt])
        } else {
            otherReceipt = smallerReceipt
            try await fixture.fetch([fullReceipt], on: second)
        }

        let applied = GroupAttendanceDecision(attendeeIDs: attendees, purchaseID: fullReceipt, guestCount: 1,
            attendeePayments: separate, payerID: host)
        let other = GroupAttendanceDecision(attendeeIDs: attendees, purchaseID: otherReceipt, guestCount: 1,
            attendeePayments: separate, payerID: host, noChargeGuestCount: twoApplications ? 0 : 1)
        func apply(_ peer: Fixture.Peer, expected: GroupAttendanceDecision) async throws -> UUID {
            let line = try #require(try peer.store.reviewVisitPayment(for: visit).first(where: \.isHost))
            switch line.settlement {
            case .overage(let overage)? where paidBase:
                try peer.store.saveGroupOverages(overage)
                let pending = try await fixture.pending(peer)
                return try #require(pending.first).operation.id
            case .shared(let session, let preview)? where !paidBase:
                #expect(line.status == .needsPayment && preview.operation.decision == expected)
                let id = UUID()
                _ = try peer.store.saveGroupAttendance(preview, in: session, id: id)
                return id
            default:
                throw AttendanceError.invalidEntry
            }
        }
        let applyID = try await apply(applying, expected: applied)
        let otherID: UUID
        if twoApplications {
            otherID = try await apply(second, expected: other)
        } else {
            let otherLine = try #require(try second.store.reviewVisitPayment(for: visit).first(where: \.isHost))
            let dropIn = try #require(otherLine.dropInPayment)
            #expect(otherLine.status == (paidBase ? .overage : .needsPayment) && dropIn.complimentaryPlaces == 1)
            otherID = UUID()
            try second.store.saveDropInPayment(.noCharge(clients: [], guests: 1), from: dropIn, id: otherID)
        }
        let otherResolution: DropInPaymentResolution? = twoApplications ? nil : .noCharge
        var competing = [PracticeSyncStoredOperation]()
        for (peer, id, decision, resolution) in [(applying, applyID, applied, nil), (second, otherID, other, otherResolution)] {
            let pending = try await fixture.pending(peer)
            #expect(pending.map(\.operation.id) == [id])
            let operation = try attendance(try #require(pending.first))
            #expect(operation == GroupAttendanceOperation(appointmentID: visit.id, roster: group.roster,
                scheduled: time, bookingHeads: [book.id], predecessors: [id == applyID ? origin : otherOrigin], decision: decision,
                overageResolution: (paidBase && (id == applyID || twoApplications)) ? .applyPrepaidSession : nil,
                dropInPaymentResolution: resolution))
            let copy = try fixture.restoreLocal(from: peer.store, expectedRemainingSessions: 6)
            #expect(try copy.prepareBackupExport().summary.pending == 1)
            #expect(try copy.groupAttendanceReviews()[visit.id]?.decision == decision)
            #expect(try await fixture.upload(peer) == pending)
            competing.append(contentsOf: pending)
        }
        if twoApplications {
            try await fixture.fetch([otherID], on: applying)
            #expect(try applying.store.groupAttendanceReviews()[visit.id]?.headIDs == [applyID])
            #expect(try applying.store.ledgerHistory().allSatisfy { $0.id != otherID })
            try await fixture.fetch([otherReceipt], on: applying)
            try await fixture.fetch([fullReceipt], on: second)
        }
        if separateRoots {
            // Exercise each dependency order before checking the same final fork.
            try await fixture.fetch([otherID], on: applying)
            #expect(try applying.store.ledgerHistory().allSatisfy { $0.id != otherID })
            try await fixture.fetch([otherOrigin], on: applying)
            try await fixture.fetch([origin], on: second)
        }
        try await fixture.fetch([otherID, otherID], on: applying)
        try await fixture.fetch([applyID, applyID], on: second)
        let heads: Set<UUID> = [applyID, otherID]
        let openReview = try #require(try applying.store.groupAttendanceReviews()[visit.id])
        #expect(try second.store.groupAttendanceReviews()[visit.id] == openReview)
        #expect(openReview.headIDs == heads && openReview.decision == baseline && openReview.requiresPaymentChoice)
        #expect(Set(openReview.recordedChoices.map(\.id)) == heads)
        for (id, exact) in [(applyID, applied), (otherID, other)] {
            let option = try #require(openReview.recordedChoices.first { $0.id == id })
            #expect(option.reservesPrepaidSession == (!paidBase || twoApplications || id == applyID))
            #expect(option.decision == exact)
            #expect(option.appliesPrepaidSession == (!paidBase && (twoApplications || id == applyID)))
            #expect(option.overageResolution == ((paidBase && (twoApplications || id == applyID)) ? .applyPrepaidSession : nil))
            if twoApplications {
                #expect(option.appliedReceipt?.date == (id == applyID ? "2026-12-01" : "2026-11-30"))
            }
        }
        for peer in [applying, second] {
            try checkDebits(on: peer.store, visit: visit, host: host, hostReceipt: paidBase ? smallerReceipt : nil,
                            independent: selfPayer, personalReceipt: separateReceipt)
            #expect(try peer.store.soloPackages(clientID: host).balances[base] == (payment == .unpaidApplications ? 2 : 1))
            #expect(try peer.store.soloPackages(clientID: host).balances[full] == (twoApplications ? 2 : 1))
        }
        let open = try fixture.restoreLocal(from: applying.store, expectedRemainingSessions: (twoApplications && paidBase) ? 6 : (twoApplications ? 7 : 5))
        #expect(try open.groupAttendanceReviews()[visit.id] == openReview)
        try await fixture.checkCaughtUp()

        let chooser = keepApplication ? second : applying, receiver = keepApplication ? applying : second
        let keptID = keepApplication ? applyID : otherID
        let kept = keepApplication ? applied : other
        let settledRemaining: Decimal = twoApplications ? 8 : 6
        let reviewSession = try chooser.store.groupAttendanceSession(for: visit)
        let choice = try chooser.store.previewGroupAttendanceChoice(keptID, in: reviewSession)
        #expect(choice.operation.predecessors == heads && choice.operation.keptDropInPaymentID == keptID && choice.operation.decision == kept)
        let resolution = UUID()
        _ = try chooser.store.saveGroupAttendance(choice, in: reviewSession, id: resolution)
        let pending = try await fixture.pending(chooser)
        #expect(pending.map(\.operation.id) == [resolution])
        #expect(try attendance(try #require(pending.first)) == choice.operation)
        let recovered = try fixture.restoreLocal(from: chooser.store, expectedRemainingSessions: settledRemaining)
        #expect(try recovered.prepareBackupExport().summary.pending == 1)
        #expect(try await fixture.upload(chooser) == pending)
        try await fixture.fetch([resolution, resolution], on: receiver)
        for store in [applying.store, second.store, recovered] {
            let review = try #require(try store.groupAttendanceReviews()[visit.id])
            #expect(review.headIDs == [resolution] && review.decision == kept && !review.needsReview)
            try checkDebits(on: store, visit: visit, host: host, hostReceipt: kept.purchaseID,
                            independent: selfPayer, personalReceipt: separateReceipt)
            #expect(try store.soloPackages(clientID: host).balances[base] == (twoApplications || keepApplication ? 2 : 1))
            #expect(try store.soloPackages(clientID: host).balances[full] == (twoApplications ? 3 : (keepApplication ? 1 : 2)))
        }
        for peer in [applying, second] { try fixture.checkRetained(exactRoots + competing + pending, on: peer) }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: recovered, expectedRemainingSessions: settledRemaining)
        let followupSession = try restored.second.store.groupAttendanceSession(for: visit)
        let next = try restored.second.store.previewGroupAttendance(attendees.subtracting([member]), guestCount: 2, in: followupSession)
        #expect(next.operation.predecessors == [resolution] && next.operation.decision?.purchaseID == kept.purchaseID)
        #expect(next.operation.decision?.attendeePayments == separate && next.operation.decision?.noChargeGuestCount == kept.noChargeGuestCount)
        let nextID = UUID()
        _ = try restored.second.store.saveGroupAttendance(next, in: followupSession, id: nextID)
        let sent = try await restored.upload(restored.second)
        #expect(sent.map(\.operation.id) == [nextID])
        #expect(try attendance(try #require(sent.first)) == next.operation)
        try await restored.fetch([nextID], on: restored.first)
        try checkDebits(on: restored.first.store, visit: visit, host: host, hostReceipt: kept.purchaseID,
                        independent: selfPayer, personalReceipt: separateReceipt)
        try await restored.checkCaughtUp()
    }

    private func book(_ group: ClientGroup, withReceipt personalReceipt: UUID, for attendee: UUID,
                      in fixture: Fixture) async throws -> Appointment {
        let time = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: 540, zone: .gmt, duration: 60)
        let visit = try fixture.first.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time)
        let sent = try await fixture.upload(fixture.first)
        let booking = try #require(sent.first { $0.operation.recordType == PracticeBookingSyncWire.groupRecordType })
        let book = try PracticeBookingSyncWire.booking(booking)
        #expect(book.id == booking.operation.id && book.appointmentID == visit.id && book.kind == .create && book.predecessors.isEmpty)
        #expect(book.group == group.roster && book.time == time)
        let setup = sent.filter { $0.operation.id != booking.operation.id }
        #expect(setup.map(\.operation.id) == [personalReceipt])
        #expect(setup.map(\.operation.recordType) == [PracticeLedgerSyncWire.personalPurchaseRecordType])
        let payment = try PracticeLedgerSyncWire.decode(try #require(setup.first)).entry
        let exact = try #require(try fixture.first.store.packagePurchaseVersion(id: personalReceipt).purchase)
        #expect(payment.clientID == attendee && payment.fact == .groupPurchase(exact))
        try await fixture.fetch(sent.map(\.operation.id), on: fixture.second)
        return visit
    }

    private func buy(_ package: GroupPackage, on store: PracticeStore, account: PackagePurchaseAccount, fixture: Fixture,
                     date: String = "2026-12-01") throws -> UUID {
        let offer = try store.packagePurchaseOffer(for: account)
        let quote = try #require(offer.quote(package, sessions: 2, date: date, planID: fixture.originalPlan.id))
        let id = UUID()
        #expect(try store.recordPackagePurchase(quote, for: account, id: id) == .recorded)
        return id
    }

    private func attendance(_ entry: PracticeSyncStoredOperation) throws -> GroupAttendanceOperation {
        #expect(entry.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType)
        guard case .groupAttendance(let result) = try PracticeLedgerSyncWire.decode(entry).entry.fact else {
            throw AttendanceError.invalidEntry
        }
        return result
    }

    private func checkDebits(on store: PracticeStore, visit: Appointment, host: UUID, hostReceipt: UUID?,
                             independent: UUID, personalReceipt: UUID) throws {
        let hostRows = try store.sessionLog(for: host, includingCharges: true).filter { $0.id == .payment(visit.id, isGroupPayer: true) }
        let personalRows = try store.sessionLog(for: independent, includingCharges: true).filter { $0.id == .payment(visit.id, isGroupPayer: false) }
        #expect(hostRows.count == 1 && personalRows.count == 1)
        guard case .sessionCharge(_, _, let hostPayment, _)? = hostRows.first?.activity,
              case .sessionCharge(_, _, .prepaid(let chargedPersonal), _)? = personalRows.first?.activity
        else { throw AttendanceError.invalidEntry }
        #expect(hostPayment == (hostReceipt.map { .prepaid($0) } ?? .needsPayment) && chargedPersonal == personalReceipt)
        #expect(try store.soloPackages(clientID: independent).balances[Fixture.package] == 1)
    }
}
