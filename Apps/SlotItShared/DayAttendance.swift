import SlotItDomain
import SlotItStore
import SwiftUI

struct DayAttendanceVisit {
    let target: PlannedAttendeesTarget
    let time: AppointmentTime
    let recordedCount: Int?
    let reviewsRoster: Bool

    var id: UUID { target.id }

    var clientID: UUID {
        switch target {
        case .booking(let visit): visit.client.id
        case .proposal(let visit): visit.slot.client.id
        }
    }

    var name: String {
        switch target {
        case .booking(let visit): visit.displayName
        case .proposal(let visit): visit.slot.displayName
        }
    }
}

struct DayVisitBalances: Sendable {
    let sessions: [UUID: SessionBalance]
    let packages: [UUID: [GroupPackage: Int]]

    func remainingQuarterUnits(clientID: UUID?, group: GroupRoster?, ownerID: UUID?, duration: Int?,
                               people: Int? = nil) -> Int? {
        let headcount = max(1, people ?? group?.members.count ?? 1)
        if let group {
            guard let ownerID, let duration, (1...1440).contains(duration) else { return nil }
            return 4 * GroupPackage.remainingSessions(duration: duration, headcount: headcount,
                                                      balances: packages[ownerID, default: [:]])
        }
        guard let clientID else { return nil }
        let legacy = sessions[clientID].flatMap { $0.purchased > 0 ? $0.remainingQuarterUnits : nil }
        guard let duration, let balances = packages[clientID] else { return headcount <= 1 ? legacy : 0 }
        let eligible = balances.filter { $0.key.duration == duration && $0.key.people >= headcount }
        let packaged = 4 * eligible.values.reduce(0, +)
        guard headcount <= 1 else { return packaged }
        guard !eligible.isEmpty else { return legacy }
        return packaged + max(0, legacy ?? 0)
    }
}

private func dayMatchingCreditLabel(_ credit: DayAttendanceCredit) -> String {
    let quantity = (Double(credit.quarterUnits) / 4).formatted()
    let sessions = credit.quarterUnits == 4 ? "session" : "sessions"
    let people = credit.headcount == 1 ? "1 person" : "\(credit.headcount) people"
    return "\(quantity) matching \(sessions) available for \(people)"
}

@MainActor @Observable
final class DayAttendanceState {
    enum Saved {
        case solo(Appointment, AttendanceDecision?)
        case group(GroupAttendanceSession, GroupAttendanceReview)
    }

    private enum Preview {
        case solo(AttendanceInput, AttendanceImpact?)
        case correction(AttendanceCorrectionPreview)
        case group(GroupAttendancePreview)
    }

    struct Person: Identifiable {
        let id: PlannedAttendeeID
        let name: String
        var clientID: UUID?
        var groupOwner = false
        var dropIn = false
        var away = false
    }

    private(set) var opened: DayAttendanceVisit?
    private(set) var message: String?
    private(set) var savedCount: (id: UUID, count: Int)?
    private var session: GroupAttendanceSession?
    private var legacy: AttendanceReview?
    private var legacyPresent = false
    private var draft: GroupAttendanceDraft?
    private var dropInPayers: Set<UUID> = []
    private var preview: Preview?
    private var requestID = UUID()
    private var profiles: [ClientProfile] = []
    private var ownerID: UUID?
    private var tracksPayments = false
    private var waitingForNoShow = false
    private var matchingCreditByClient: [UUID: DayAttendanceCredit] = [:]

    func close() {
        opened = nil
        resetEditor()
    }

    private func resetEditor() {
        session = nil
        legacy = nil
        draft = nil
        dropInPayers = []
        preview = nil
        message = nil
        profiles = []
        ownerID = nil
        tracksPayments = false
        waitingForNoShow = false
        matchingCreditByClient = [:]
    }

    func toggle(_ visit: DayAttendanceVisit, store: PracticeStore, now: Date, allowsAttendance: Bool = true) {
        if opened?.id == visit.id { close() }
        else { open(visit, store: store, now: now, allowsAttendance: allowsAttendance) }
    }

    private func open(_ visit: DayAttendanceVisit, store: PracticeStore, now: Date, allowsAttendance: Bool = true) {
        resetEditor()
        opened = visit
        guard allowsAttendance, AttendanceKind.attended.canRecord(for: visit.time, at: now) else { return }
        do {
            try load(visit, store: store)
            recheck(store: store)
        } catch {
            message = Self.errorMessage(error)
        }
    }

    private func load(_ visit: DayAttendanceVisit, store: PracticeStore) throws {
        switch visit.target {
        case .booking(let appointment):
            if appointment.group == nil {
                let review = try store.attendanceReview(appointmentID: appointment.id)
                guard !review.hasLedgerConflict, !review.hasPendingOutcome, !review.hasActiveCancellation
                else { throw AttendanceError.outcomeNeedsReview }
                if let decision = review.decision {
                    legacy = review
                    legacyPresent = decision.kind == .attended
                    return
                }
            }
            session = try store.groupAttendanceSession(for: appointment)
        case .proposal(let standing):
            session = try store.groupAttendanceSession(for: standing)
        }
        guard let session, session.review?.needsReview != true, !session.requiresClearingOverlappingBooking
        else { throw AttendanceError.outcomeNeedsReview }
        draft = GroupAttendanceDraft(session: session)
        for dropIn in session.scheduledDropIns {
            guard case .client(let id) = dropIn.person else { continue }
            if let saved = session.review?.decision, saved.attendeeIDs.contains(id) {
                if let payment = saved.attendeePayments[id], payment != .noCharge { dropInPayers.insert(id) }
            } else if dropIn.usesOwnSessions {
                dropInPayers.insert(id)
            }
        }
        if let saved = session.review?.decision {
            let regulars = Set(session.roster.members.map(\.id))
            for (id, payment) in saved.attendeePayments where !regulars.contains(id) && payment != .noCharge {
                dropInPayers.insert(id)
            }
        }
    }

    private func loadDetails(store: PracticeStore) throws {
        profiles = try store.clientProfiles()
        tracksPayments = try store.tracksPayments()
        if legacy != nil || showsPlainSolo { loadSoloCredit(store: store) }
        if let group = session?.appointment.group {
            ownerID = try store.clientGroups().first { $0.id == group.id }?.ownerID ??
                store.disbandedClientGroups().first { $0.id == group.id }?.ownerID
        }
    }

    private func loadSoloCredit(store: PracticeStore) {
        guard let opened else { return }
        matchingCreditByClient = [:]
        matchingCreditByClient[opened.clientID] = try? store.matchingDaySoloCredit(
            clientID: opened.clientID, time: opened.time, visitID: opened.id)
    }

    func preparePanel(store: PracticeStore, now: Date) {
        guard let opened else { return }
        if session == nil && legacy == nil && message == nil && AttendanceKind.attended.canRecord(for: opened.time, at: now) {
            open(opened, store: store, now: now)
        }
        guard session != nil || legacy != nil else { return }
        do { try loadDetails(store: store) }
        catch { message = Self.errorMessage(error) }
    }

    func refreshEligibility(store: PracticeStore) {
        if waitingForNoShow { recheck(store: store) }
    }

    func press(_ visit: DayAttendanceVisit, store: PracticeStore, now: Date, acceptsEveryone: Bool = false,
               onSave: (Saved) -> Void) {
        guard canPress(visit, now: now) else { return }
        if acceptsEveryone {
            guard visit.recordedCount == nil, savedCount?.id != visit.id else { return }
            open(visit, store: store, now: now)
            if let preview, session?.review?.decision == nil {
                commit(preview, visit: visit, store: store, onSave: onSave)
            }
            close()
            return
        }
        if opened?.id == visit.id {
            if let preview { commit(preview, visit: visit, store: store, onSave: onSave) }
            return
        }
        let recorded = visit.recordedCount != nil || savedCount?.id == visit.id
        if recorded || visit.reviewsRoster {
            open(visit, store: store, now: now)
            return
        }

        // Check the live roster before using the expected attendees from a closed card.
        open(visit, store: store, now: now)
        guard let session, session.review?.decision == nil,
              session.scheduledDropIns.isEmpty, session.plannedAway.isEmpty, let preview else { return }
        commit(preview, visit: visit, store: store, onSave: onSave)
    }

    func icon(for visit: DayAttendanceVisit) -> String {
        if opened?.id == visit.id, let preview {
            if case .solo(let input, _) = preview, input.kind == .noShow { return "minus.circle.fill" }
            if case .group(let value) = preview, value.operation.decision?.headcount == 0 { return "minus.circle.fill" }
            if case .correction(let value) = preview, value.replacement?.kind == .noShow { return "minus.circle.fill" }
            return "checkmark.circle.fill"
        }
        if let count = count(for: visit) { return count > 0 ? "checkmark.circle" : "minus.circle" }
        return "circle"
    }

    func label(for visit: DayAttendanceVisit) -> String {
        if opened?.id == visit.id, preview != nil {
            return headcount == 0 ? "Record no-show" : "Save attendance"
        }
        if let count = count(for: visit) {
            return count > 0 ? "Edit attendance, \(AttendanceIndicator.label(for: count))" : "Edit attendance, no-show"
        }
        if opened?.id == visit.id { return "Save attendance" }
        return visit.reviewsRoster ? "Review attendance" : "Mark attended"
    }

    func canPress(_ visit: DayAttendanceVisit, now: Date) -> Bool {
        guard AttendanceKind.attended.canRecord(for: visit.time, at: now) else { return false }
        guard opened?.id == visit.id else { return true }
        return preview != nil && (headcount > 0 || AttendanceKind.noShow.canRecord(for: visit.time, at: now))
    }

    private func count(for visit: DayAttendanceVisit) -> Int? {
        if savedCount?.id == visit.id { return savedCount?.count }
        return visit.recordedCount
    }

    func displayedCount(for visit: DayAttendanceVisit) -> Int? {
        guard opened?.id != visit.id || preview == nil else { return nil }
        return count(for: visit)
    }

    func refreshed() { savedCount = nil }

    var headcount: Int { legacy != nil ? (legacyPresent ? 1 : 0) : (draft?.attendees.count ?? 0) + (draft?.guestCount ?? 0) }
    var canAddDropIn: Bool { session != nil }
    var canAddGuest: Bool { (draft?.guestCount ?? 0) < GroupAttendanceDraft.maximumGuests }
    var additionalGuestCount: Int { draft?.additionalGuests ?? 0 }

    var people: [Person] {
        if let session, let draft {
            let regulars = session.roster.members.sorted {
                if ($0.id == ownerID) != ($1.id == ownerID) { return $0.id == ownerID }
                return $0.name < $1.name
            }.map { member in
                Person(id: .client(member.id), name: member.name, clientID: member.id,
                       groupOwner: member.id == ownerID, away: session.plannedAway.contains(.client(member.id)))
            }
            let scheduled = session.scheduledDropIns.map { dropIn in
                switch dropIn.person {
                case .client(let id):
                    Person(id: .client(id), name: name(id), clientID: id, dropIn: true,
                           away: session.plannedAway.contains(.client(id)))
                case .guest:
                    Person(id: .guest(dropIn.id), name: "Guest", dropIn: true,
                           away: session.plannedAway.contains(dropIn.attendeeID))
                }
            }
            let known = Set((regulars + scheduled).compactMap(\.clientID))
            let added = draft.attendees.union(session.review?.decision?.attendeeIDs ?? []).subtracting(known)
                .map { id in Person(id: .client(id), name: name(id), clientID: id, dropIn: true) }
                .sorted { $0.name < $1.name }
            return regulars + scheduled + added
        }
        if legacy != nil, case .booking(let appointment) = opened?.target {
            return [Person(id: .client(appointment.client.id), name: appointment.client.name, clientID: appointment.client.id)]
        }
        return []
    }

    var dropInCandidates: [Client] {
        let existing = Set(people.compactMap(\.clientID))
        return profiles.map(\.client).filter { !existing.contains($0.id) && !$0.hasProfileConflict }.sorted { $0.name < $1.name }
    }

    #if os(iOS)
    var attendeeCatalog: PhoneAttendeeCatalog { PhoneAttendeeCatalog(profiles: profiles) }
    #endif

    func name(_ id: UUID) -> String {
        profiles.first { $0.client.id == id }?.client.name ?? "Client"
    }

    func present(_ person: Person) -> Bool {
        if legacy != nil { return legacyPresent }
        switch person.id {
        case .client(let id): return draft?.attendees.contains(id) == true
        case .guest(let id): return draft?.scheduledGuests.contains(id) == true
        }
    }

    func setPresent(_ present: Bool, for person: Person, store: PracticeStore) {
        if legacy != nil { legacyPresent = present }
        else {
            switch person.id {
            case .client(let id): draft?.setAttending(id, attending: present)
            case .guest(let id): draft?.setScheduledGuest(id, attending: present)
            }
        }
        recheck(store: store)
    }

    func matchingCredit(for person: Person) -> DayAttendanceCredit? {
        guard tracksPayments, let id = person.clientID else { return nil }
        if (legacy != nil || showsPlainSolo), !present(person) { return nil }
        return matchingCreditByClient[id]
    }

    private var showsPlainSolo: Bool {
        guard let session, let draft else { return false }
        return GroupAttendanceDraft.isPlainSolo(draft, session: session)
    }

    func canChargeSelf(_ person: Person) -> Bool {
        guard let session, tracksPayments, session.review?.decision?.wasRecordedWithPaymentsOff != true,
              let id = person.clientID, present(person) else { return false }
        if let previous = session.review?.decision, previous.attendeeIDs.contains(id) {
            if previous.attendeePayments[id] == .noCharge { return false }
        } else if profiles.first(where: { $0.client.id == id })?.details.noCharge == true { return false }
        if person.dropIn { return true }
        return session.appointment.group != nil && (session.review?.decision?.payerID ?? ownerID) != id
    }

    func selfPays(_ person: Person) -> Bool {
        guard let id = person.clientID else { return false }
        return person.dropIn ? dropInPayers.contains(id) : draft?.personalMembers.contains(id) == true
    }

    func setSelfPays(_ paying: Bool, person: Person, store: PracticeStore) {
        guard let id = person.clientID else { return }
        if person.dropIn {
            if paying { dropInPayers.insert(id) } else { dropInPayers.remove(id) }
            draft?.smallerPackage = nil
        } else { draft?.setPersonalMember(id, paying: paying) }
        recheck(store: store)
    }

    func addDropIn(_ id: UUID?, store: PracticeStore) {
        if let id { draft?.setAttending(id, attending: true) }
        else { draft?.addGuest() }
        recheck(store: store)
    }

    func removeGuest(store: PracticeStore) {
        draft?.removeGuest()
        recheck(store: store)
    }

    var smallerPackage: GroupPackage? {
        if case .group(let preview) = preview { return preview.smallerPackage }
        return nil
    }

    var usesSmallerPackage: Bool {
        guard let session, let draft else { return false }
        return draft.showsSmallerPackage(for: session)
    }

    func setUsesSmallerPackage(_ value: Bool, store: PracticeStore) {
        draft?.smallerPackage = value
        recheck(store: store)
    }

    private func recheck(store: PracticeStore) {
        preview = nil
        requestID = UUID()
        message = nil
        waitingForNoShow = false
        guard let opened else { return }
        do {
            if let legacy, case .booking(let visit) = opened.target {
                let kind: AttendanceKind = legacyPresent ? .attended : .noShow
                guard kind != legacy.decision?.kind else { return }
                guard let correction = try store.previewAttendanceCorrections(for: visit, replacements: [AttendanceInput(kind)]).first,
                      correction.outcomeHeads == legacy.headIDs else { throw AttendanceError.outcomeChanged }
                preview = .correction(correction)
            } else if let session, let draft {
                if showsPlainSolo {
                    let input = AttendanceInput(draft.attendees.isEmpty ? .noShow : .attended)
                    let impact: AttendanceImpact?
                    switch opened.target {
                    case .booking(let visit): impact = try store.previewAttendance(input, appointmentID: visit.id)
                    case .proposal: impact = nil
                    }
                    preview = .solo(input, impact)
                    if tracksPayments { loadSoloCredit(store: store) }
                } else {
                    matchingCreditByClient = [:]
                    let selection = draft.selection(for: session)
                    let result = try store.previewDayGroupAttendance(selection.attendees, guestCount: selection.guests,
                        useSmallerPackage: selection.smallerPackage, selfChargingMembers: selection.personalMembers,
                        selfChargingDropIns: selection.attendees.map { dropInPayers.intersection($0) }, in: session)
                    matchingCreditByClient = result.matchingCredit
                    if result.preview.operation.decision != session.review?.decision { preview = .group(result.preview) }
                }
            }
        } catch {
            waitingForNoShow = error as? AttendanceError == .noShowBeforeStart
            message = Self.errorMessage(error)
        }
    }

    private func commit(_ preview: Preview, visit: DayAttendanceVisit, store: PracticeStore, onSave: (Saved) -> Void) {
        guard opened?.target == visit.target else {
            message = "The visit changed. Close the panel and open it again."
            return
        }
        do {
            let result: Saved
            switch preview {
            case .solo(let input, let impact):
                switch visit.target {
                case .booking(let appointment):
                    guard let session, let decision = impact?.proposed else { throw AttendanceError.outcomeChanged }
                    try store.recordAttendance(input, appointmentID: visit.id, expectedBookingHeads: session.bookingHeads,
                                               expectedDecision: decision, id: requestID)
                    result = .solo(appointment, decision)
                case .proposal(let standing):
                    let saved = try store.saveStandingAttendance(input, for: standing, id: requestID)
                    result = .solo(saved.appointment, saved.decision)
                }
            case .correction(let correction):
                guard case .booking(let appointment) = visit.target else { throw AttendanceError.outcomeChanged }
                try store.correctAttendance(appointmentID: visit.id, expectedHeads: correction.outcomeHeads,
                    replacement: correction.replacement, note: "Corrected attendance from Day",
                    expectedBookingHeads: correction.bookingHeads, expectedImpact: correction.impact, id: requestID)
                result = .solo(appointment, correction.impact.proposed)
            case .group(let group):
                guard let session else { throw AttendanceError.outcomeChanged }
                switch try store.saveGroupAttendance(group, in: session, id: requestID) {
                case .recorded(let review): result = .group(session, review)
                case .review:
                    recheck(store: store)
                    if self.preview != nil { message = "The session charge changed. Check the counts and save again." }
                    return
                }
            }
            savedCount = (visit.id, headcount)
            close()
            onSave(result)
        } catch {
            if error as? AttendanceError == .outcomeChanged || error as? AttendanceError == .outcomeNeedsReview {
                self.preview = nil
            }
            message = Self.errorMessage(error)
        }
    }

    static func errorMessage(_ error: Error) -> String {
        if let conflict = error as? PracticeRevisionConflict { return conflict.localizedDescription }
        if error is BookingError { return "The visit changed. Close the panel and open it again." }
        switch error as? AttendanceError {
        case .noShowBeforeStart: return "You can record a no-show once the visit starts."
        case .outcomeChanged: return "The visit or attendance changed. Close the panel and open it again."
        case .outcomeNeedsReview, .attendeesNeedReview: return "Open the visit’s actions to review attendance."
        case .billingTermsNeedReview: return "Review billing before recording attendance."
        case .appointmentNotEligible: return "Attendance is unavailable for this visit."
        default:
            if error as? ClientGroupError == .chooseGroupOwner { return "Choose a payer in the group’s settings." }
            return "Couldn’t save attendance. Check the visit and try again."
        }
    }
}

private func dayAttendancePackage(_ package: GroupPackage) -> String {
    if package.people == 1 { return "\(package.duration)-minute solo session" }
    return "\(package.duration)-minute session for \(package.people)"
}

struct DayAttendanceCircle: View {
    let visit: DayAttendanceVisit
    let state: DayAttendanceState
    let now: Date
    var marksEveryone = false
    let action: () -> Void

    var body: some View {
        let label = marksEveryone && state.displayedCount(for: visit) == nil ? "Mark attended" : state.label(for: visit)
        let symbol = marksEveryone && state.icon(for: visit) == "ellipsis.circle" ? "circle" : state.icon(for: visit)
        Button(action: action) {
            HStack(spacing: 3) {
                if let count = state.displayedCount(for: visit), count > 1 {
                    Text(count.formatted()).font(.caption2.monospacedDigit())
                }
                Image(systemName: symbol).font(.system(size: 19))
            }
                #if os(iOS)
                .frame(minWidth: 44, minHeight: 44)
                #else
                .frame(minWidth: 27, minHeight: 25)
                #endif
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("\(label) for \(visit.name)")
        .accessibilityIdentifier("day.attendance.\(visit.id.uuidString)")
        .disabled(!state.canPress(visit, now: now))
        #if os(macOS)
        .help(label)
        #endif
    }
}

struct DayAttendancePanel: View {
    let visit: DayAttendanceVisit
    let state: DayAttendanceState
    let store: PracticeStore
    let now: Date
    var openClient: ((UUID) -> Void)?
    var editVisit: (() -> Void)?
    var plannedAttendees: (() -> Void)?
    var correctRoster: (() -> Void)?
    var editNote: (() -> Void)?
    var allowsAttendance = true
    #if os(macOS)
    var macPractice: CalendarPractice?
    #endif
    @State private var showsAttendeePicker = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if canShowAttendance {
                ForEach(state.people) { person in
                    attendee(person)
                }
                if state.additionalGuestCount > 0 {
                    HStack {
                        Text(state.additionalGuestCount == 1 ? "1 guest" : "\(state.additionalGuestCount) guests")
                        Spacer()
                        Button("Remove Guest") { state.removeGuest(store: store) }.buttonStyle(.borderless)
                    }
                }
                attendanceDetails
            }
            visitActions
            #if os(macOS)
            if showsAttendeePicker, canShowAttendance, state.canAddDropIn, let macPractice {
                DropInPicker(practice: macPractice, clients: state.dropInCandidates, allowsGuest: state.canAddGuest,
                             select: addAttendee)
                .frame(maxWidth: 320)
            }
            #endif
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: canShowAttendance) {
            if canShowAttendance { state.preparePanel(store: store, now: now) }
        }
        .onChange(of: AttendanceKind.noShow.canRecord(for: visit.time, at: now)) { _, canRecord in
            if canRecord, canShowAttendance { state.refreshEligibility(store: store) }
        }
        #if os(iOS)
        .sheet(isPresented: $showsAttendeePicker) {
            if canShowAttendance && state.canAddDropIn {
                PhoneDropInPicker(catalog: state.attendeeCatalog, candidates: state.dropInCandidates,
                                  title: "Attendees", allowsGuest: state.canAddGuest, onChoose: addAttendee)
            }
        }
        #endif
    }

    private var canShowAttendance: Bool {
        allowsAttendance && AttendanceKind.attended.canRecord(for: visit.time, at: now)
    }

    private func addAttendee(_ person: DropInPerson) {
        guard canShowAttendance, state.canAddDropIn else { return }
        switch person {
        case .client(let id): state.addDropIn(id, store: store)
        case .guest: state.addDropIn(nil, store: store)
        }
    }

    private func attendee(_ person: DayAttendanceState.Person) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Toggle(isOn: Binding(get: { state.present(person) }, set: { state.setPresent($0, for: person, store: store) })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(person.name).fixedSize(horizontal: false, vertical: true)
                    if person.groupOwner { Text("Group owner").font(.caption).foregroundStyle(.secondary) }
                    if person.dropIn { Text("Drop-in").font(.caption).foregroundStyle(.secondary) }
                    if person.away { Text("Planned away").font(.caption).foregroundStyle(.secondary) }
                }
            }
            .toggleStyle(DayAttendanceCheckbox(fillsWidth: false))
            .accessibilityIdentifier(person.clientID.map { "day.attending.\($0.uuidString)" } ?? "day.attending.guest")
            if let id = person.clientID {
                if state.canChargeSelf(person) {
                    payerButton(for: person, id: id)
                } else if let matching = state.matchingCredit(for: person) {
                    payerMark("$", matching: matching)
                        .accessibilityLabel(dayMatchingCreditLabel(matching))
                }
            }
            #if os(iOS)
            Spacer(minLength: 0)
            #endif
            if let id = person.clientID, let openClient {
                Button("View") { openClient(id) }
                    .buttonStyle(.borderless)
                    #if os(iOS)
                    .frame(minWidth: 44, minHeight: 44)
                    #endif
                    .accessibilityLabel("View \(person.name)")
            }
        }
    }

    private func payerButton(for person: DayAttendanceState.Person, id: UUID) -> some View {
        let selfPays = state.selfPays(person)
        let matching = state.matchingCredit(for: person)
        let label = "Charge Self for \(person.name)"
        return Button {
            state.setSelfPays(!selfPays, person: person, store: store)
        } label: {
            payerMark(selfPays ? "$" : "$!", matching: matching)
                .foregroundStyle(Color.accentColor)
                #if os(iOS)
                .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                #endif
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(matching.map { "\(label), \(dayMatchingCreditLabel($0))" } ?? label)
        .accessibilityValue(selfPays ? "Uses own sessions" : "Uses visit payer")
        .accessibilityIdentifier("day.charge-self.\(id.uuidString)")
        #if os(macOS)
        .help(selfPays ? "Use the visit payer for \(person.name)" : "Charge \(person.name) separately")
        #endif
    }

    private func payerMark(_ mark: String, matching: DayAttendanceCredit?) -> Text {
        let icon = Text(mark).fontWeight(.semibold)
        guard let matching else { return icon }
        let quantity = (Double(matching.quarterUnits) / 4).formatted()
        let count = Text("\(quantity)×\(matching.headcount.formatted())")
            .monospacedDigit().foregroundStyle(Color.secondary)
        return Text("\(icon) · \(count)")
    }

    @ViewBuilder private var attendanceDetails: some View {
        if let smaller = state.smallerPackage {
            Toggle("Use 1 \(dayAttendancePackage(smaller)) and record overage", isOn: Binding(get: { state.usesSmallerPackage },
                set: { state.setUsesSmallerPackage($0, store: store) }))
                #if os(macOS)
                .toggleStyle(.checkbox)
                #else
                .toggleStyle(DayAttendanceCheckbox())
                #endif
        }
        if let message = state.message {
            Text(message).font(.callout).foregroundStyle(.secondary)
        }
    }

    private var visitActions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { actions }
            VStack(alignment: .leading, spacing: 8) { actions }
        }
        .buttonStyle(.borderless)
    }

    @ViewBuilder private var actions: some View {
        if let editVisit { Button("Edit Visit…", action: editVisit) }
        if canShowAttendance && state.canAddDropIn {
            Button("Attendees") { showsAttendeePicker.toggle() }
                #if os(macOS)
                .accessibilityHint(showsAttendeePicker ? "Closes the attendee picker" : "Opens the attendee picker")
                #else
                .accessibilityIdentifier("day.attendees")
                #endif
        } else if let correctRoster {
            Button("Attendees") { correctRoster() }
                #if os(iOS)
                .accessibilityIdentifier("day.attendees")
                #endif
        } else if let plannedAttendees {
            Button("Attendees…", action: plannedAttendees)
                #if os(iOS)
                .accessibilityIdentifier("day.attendees")
                #endif
        }
        if let editNote { Button("Visit Note…", action: editNote) }
    }
}

private struct DayAttendanceCheckbox: ToggleStyle {
    var fillsWidth = true

    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: configuration.isOn ? "checkmark.square.fill" : "square")
                    .foregroundStyle(configuration.isOn ? Color.accentColor : Color.secondary)
                    .accessibilityHidden(true)
                configuration.label
                if fillsWidth { Spacer(minLength: 0) }
            }
            #if os(iOS)
            .frame(minHeight: 44)
            #endif
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(.isToggle)
        .accessibilityValue(configuration.isOn ? "Checked" : "Unchecked")
    }
}
