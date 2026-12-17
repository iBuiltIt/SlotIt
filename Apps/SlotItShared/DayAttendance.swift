import SlotItDomain
import SlotItStore
import SwiftUI

struct VisitAttendance: Sendable {
    enum Status: String, Sendable {
        case attended = "Attended"
        case noShow = "No Show"
        case needsReview = "Attendance needs review"
        case needsPayment = "Needs Payment"
        case attendeeNeedsPayment = "Attendee needs payment"
        case overage = "Overage"
        case paymentConflict = "Payment needs review"
    }

    let status: Status
    let attendedCount: Int
    /// The saved roster when this visit has a settled group or drop-in attendance record.
    let decision: GroupAttendanceDecision?

    var hasPaymentIssue: Bool {
        status == .needsPayment || status == .attendeeNeedsPayment || status == .overage
    }

    private init(_ status: Status, attendedCount: Int = 0, decision: GroupAttendanceDecision? = nil) {
        self.status = status
        self.attendedCount = attendedCount
        self.decision = decision
    }

    func dayReview(shared: Bool, overlaps: Bool, moved: Bool, prepaidDispute: Bool,
                   tracksPayments: Bool) -> DayAttendanceReview? {
        let outcome: DayAttendanceReview.Outcome
        switch status {
        case .paymentConflict: outcome = .competingPayment
        case .needsReview:
            guard shared else { return nil } // Solo conflicts have a separate reviewer.
            outcome = .competingAttendance
        default: outcome = .recorded(shared: shared, paymentDue: hasPaymentIssue)
        }
        return .available(for: outcome, overlaps: overlaps, moved: moved,
                          prepaidDispute: prepaidDispute, tracksPayments: tracksPayments)
    }

    init?(review: AttendanceReview) {
        if review.hasLedgerConflict || review.hasPendingOutcome || review.hasActiveCancellation {
            self.init(.needsReview)
            return
        }
        guard let decision = review.decision else { return nil }
        self.init(decision: decision)
    }

    init(decision: AttendanceDecision) {
        switch decision.kind {
        case .attended: self.init(decision.packagePayment == .needsPayment ? .needsPayment : .attended, attendedCount: 1)
        case .noShow: self.init(.noShow)
        default: self.init(.needsReview)
        }
    }

    init?(groupReview: GroupAttendanceReview) {
        if groupReview.requiresPaymentChoice {
            self.init(.paymentConflict, decision: groupReview.decision)
        } else if groupReview.needsReview {
            self.init(.needsReview)
        } else if let decision = groupReview.decision {
            let status: Status = if case .open = decision.overage { .overage }
                else if decision.headcount == 0 { .noShow }
                else if decision.needsPayment { .needsPayment }
                else if !decision.attendeesNeedingPayment.isEmpty { .attendeeNeedsPayment }
                else { .attended }
            self.init(status, attendedCount: decision.headcount, decision: decision)
        } else {
            return nil
        }
    }
}

extension DayAttendanceReview {
    var title: String {
        switch self {
        case .overlappingAttendance: "Resolve Overlapping Attendance…"
        case .competingAttendance: "Review Attendance Conflict…"
        case .competingPayment, .paymentDue: "Review Payment…"
        }
    }
}

struct DayAttendanceVisit: Identifiable {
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
        if group != nil {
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
    typealias Saved = SavedAttendanceRoster

    private enum Preview {
        case booked(AttendanceRosterSession)
        case standingSolo(AttendanceInput)
        case standingGroup(GroupAttendancePreview)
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
    private(set) var booked: AttendanceRosterSession?
    private var standing: GroupAttendanceSession?
    private var draft: GroupAttendanceDraft?
    private var added = Set<UUID>()
    private(set) var needsReview = false
    private(set) var comparison: AttendanceRosterSession?
    private var preview: Preview?
    private var requestID = UUID()
    private var profiles: [ClientProfile] = []
    private var ownerID: UUID?
    private var tracksPayments = false
    private(set) var waitingForNoShow = false
    private var matchingCreditByClient: [UUID: DayAttendanceCredit] = [:]

    func close() {
        opened = nil
        resetEditor()
    }

    private func resetEditor() {
        booked = nil
        standing = nil
        draft = nil
        added = []
        needsReview = false
        comparison = nil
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
        load(visit, store: store)
    }

    var appointment: Appointment? { booked?.appointment ?? standing?.appointment }
    private var dropIns: [PlannedDropIn] { booked?.dropIns ?? standing?.scheduledDropIns ?? [] }
    private var away: Set<PlannedAttendeeID> { booked?.away ?? standing?.plannedAway ?? [] }
    private var saved: AttendanceRosterOutcome { booked?.saved ?? .unrecorded }
    private var sharedDecision: GroupAttendanceDecision? {
        if case .shared(let decision) = saved { return decision }
        return nil
    }
    var hasAttendance: Bool { saved != .unrecorded }
    var clearing: Bool { draft?.clearing == true }
    var canSave: Bool { preview != nil && comparison == nil && !needsReview }
    var hasDraft: Bool { draft != nil }

    func load(_ visit: DayAttendanceVisit, store: PracticeStore) {
        opened = visit
        do {
            switch visit.target {
            case .booking(let appointment):
                let current = try store.attendanceRosterSession(for: appointment)
                use(current, keepDraft: false, store: store)
            case .proposal(let visit):
                let session = try store.groupAttendanceSession(for: visit)
                profiles = try store.clientProfiles()
                tracksPayments = try store.tracksPayments()
                if let group = session.appointment.group {
                    ownerID = try store.clientGroups().first { $0.id == group.id }?.ownerID
                }
                standing = session
                draft = GroupAttendanceDraft(appointment: session.appointment, saved: .unrecorded,
                                             dropIns: dropIns, away: away)
                recheck(store: store)
            }
        } catch {
            message = Self.errorMessage(error)
        }
    }

    func setRecording(_ enabled: Bool, store: PracticeStore) {
        guard hasAttendance else { return }
        draft?.clearing = !enabled
        recheck(store: store)
    }

    func reviewChanges(store: PracticeStore) {
        guard let booked, let draft else { return }
        do {
            comparison = try store.attendanceRosterSession(for: booked.appointment, reviewing: draft.rosterDraft)
        } catch {
            message = Self.errorMessage(error)
        }
    }

    func use(_ current: AttendanceRosterSession, keepDraft: Bool, store: PracticeStore) {
        booked = current
        profiles = current.profiles
        tracksPayments = current.tracksPayments
        ownerID = current.ownerID
        if !keepDraft {
            added = []
            draft = GroupAttendanceDraft(appointment: current.appointment, saved: current.saved,
                                         dropIns: current.dropIns, away: current.away)
        }
        needsReview = false
        comparison = nil
        if keepDraft {
            // Save must revalidate the exact charge shown in the comparison.
            message = nil
            waitingForNoShow = false
            matchingCreditByClient = current.matchingCredit
            preview = current.proposed == current.saved ? nil : .booked(current)
        } else {
            recheck(store: store)
        }
    }

    func preparePanel(store: PracticeStore, now: Date) {
        guard let opened, draft == nil, message == nil,
              AttendanceKind.attended.canRecord(for: opened.time, at: now) else { return }
        load(opened, store: store)
    }

    func refreshEligibility(store: PracticeStore) {
        if waitingForNoShow { recheck(store: store) }
    }

    func press(_ visit: DayAttendanceVisit, store: PracticeStore, now: Date, onSave: (Saved) -> Void) {
        guard canPress(visit, now: now) else { return }
        if opened?.id == visit.id {
            guard opened?.target == visit.target else {
                message = "The visit changed. Reopen the visit to check it."
                return
            }
            save(store: store, onSave: onSave)
            return
        }
        // A card can lag behind a local save or incoming change. Check both versions.
        let review = count(for: visit) != nil || visit.reviewsRoster
        open(visit, store: store, now: now)
        guard !review, !hasAttendance, dropIns.isEmpty, away.isEmpty, canSave else { return }
        save(store: store, onSave: onSave)
    }

    func icon(for visit: DayAttendanceVisit) -> String {
        if opened?.id == visit.id, canSave {
            return headcount == 0 ? "minus.circle.fill" : "checkmark.circle.fill"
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
        return canSave && (headcount > 0 || AttendanceKind.noShow.canRecord(for: visit.time, at: now))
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

    var headcount: Int { (draft?.attendees.count ?? 0) + (draft?.guestCount ?? 0) }
    var canAddDropIn: Bool { draft != nil }
    var canAddGuest: Bool { (draft?.guestCount ?? 0) < GroupAttendanceDraft.maximumGuests }
    var additionalGuestCount: Int { draft?.additionalGuests ?? 0 }

    var people: [Person] {
        if let appointment, let draft {
            let members = appointment.group ?? .solo(appointment.client)
            let regulars = members.members.sorted {
                if ($0.id == ownerID) != ($1.id == ownerID) { return $0.id == ownerID }
                return $0.name < $1.name
            }.map { member in
                Person(id: .client(member.id), name: member.name, clientID: member.id,
                       groupOwner: member.id == ownerID, away: away.contains(.client(member.id)))
            }
            let scheduled = dropIns.map { dropIn in
                switch dropIn.person {
                case .client(let id):
                    Person(id: .client(id), name: name(id), clientID: id, dropIn: true,
                           away: away.contains(.client(id)))
                case .guest:
                    Person(id: .guest(dropIn.id), name: "Guest", dropIn: true,
                           away: away.contains(dropIn.attendeeID))
                }
            }
            let known = Set((regulars + scheduled).compactMap(\.clientID))
            let added = draft.attendees.union(sharedDecision?.attendeeIDs ?? []).union(self.added).subtracting(known)
                .map { id in Person(id: .client(id), name: name(id), clientID: id, dropIn: true) }
                .sorted { $0.name < $1.name }
            return regulars + scheduled + added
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
        switch person.id {
        case .client(let id): return draft?.attendees.contains(id) == true
        case .guest(let id): return draft?.scheduledGuests.contains(id) == true
        }
    }

    func setPresent(_ present: Bool, for person: Person, store: PracticeStore) {
        switch person.id {
        case .client(let id): draft?.setAttending(id, attending: present)
        case .guest(let id): draft?.setScheduledGuest(id, attending: present)
        }
        recheck(store: store)
    }

    func matchingCredit(for person: Person) -> DayAttendanceCredit? {
        guard tracksPayments, let id = person.clientID else { return nil }
        return matchingCreditByClient[id]
    }

    func canChargeSelf(_ person: Person) -> Bool {
        guard !clearing, tracksPayments, sharedDecision?.wasRecordedWithPaymentsOff != true,
              let id = person.clientID, present(person) else { return false }
        if let previous = sharedDecision, previous.attendeeIDs.contains(id) {
            if previous.attendeePayments[id] == .noCharge { return false }
        } else if profiles.first(where: { $0.client.id == id })?.details.noCharge == true { return false }
        if person.dropIn { return true }
        return appointment?.group != nil && (sharedDecision?.payerID ?? ownerID) != id
    }

    func selfPays(_ person: Person) -> Bool {
        guard let id = person.clientID else { return false }
        return person.dropIn ? draft?.personalDropIns.contains(id) == true : draft?.personalMembers.contains(id) == true
    }

    func setSelfPays(_ paying: Bool, person: Person, store: PracticeStore) {
        guard let id = person.clientID else { return }
        if person.dropIn {
            draft?.setPersonalDropIn(id, paying: paying)
        } else { draft?.setPersonalMember(id, paying: paying) }
        recheck(store: store)
    }

    func addDropIn(_ id: UUID?, store: PracticeStore) {
        if let id { added.insert(id); draft?.setAttending(id, attending: true) }
        else { draft?.addGuest() }
        recheck(store: store)
    }

    func removeGuest(store: PracticeStore) {
        draft?.removeGuest()
        recheck(store: store)
    }

    var smallerPackage: GroupPackage? {
        if case .standingGroup(let preview) = preview { return preview.smallerPackage }
        if case .booked(let review) = preview { return review.smallerPackage }
        return nil
    }

    var usesSmallerPackage: Bool {
        if let value = draft?.smallerPackage { return value }
        guard let decision = sharedDecision, let draft, decision.attendeeIDs == draft.attendees,
              (decision.guestCount ?? 0) == draft.guestCount else { return false }
        if case .open = decision.overage { return true }
        return false
    }

    func setUsesSmallerPackage(_ value: Bool, store: PracticeStore) {
        draft?.smallerPackage = value
        recheck(store: store)
    }

    private func recheck(store: PracticeStore) {
        preview = nil
        matchingCreditByClient = [:]
        requestID = UUID()
        message = nil
        waitingForNoShow = false
        guard let draft, !needsReview else { return }
        do {
            if !draft.clearing, headcount == 0, let appointment, store.timeUntilNoShow(for: appointment.time) > 0 {
                throw AttendanceError.noShowBeforeStart
            }
            if let booked {
                let review = try store.attendanceRosterSession(for: booked.appointment, reviewing: draft.rosterDraft,
                                                               ifCurrent: booked)
                matchingCreditByClient = review.matchingCredit
                if review.proposed != review.saved { preview = .booked(review) }
            } else if let standing {
                if GroupAttendanceDraft.isPlainSolo(draft, session: standing) {
                    let appointment = standing.appointment
                    let input = AttendanceInput(draft.attendees.isEmpty ? .noShow : .attended)
                    if input.kind == .attended {
                        matchingCreditByClient[appointment.client.id] = try store.matchingDaySoloCredit(
                            clientID: appointment.client.id, time: appointment.time, visitID: appointment.id)
                    }
                    preview = .standingSolo(input)
                } else {
                    let selection = draft.selection(for: standing)
                    let result = try store.previewDayGroupAttendance(selection.attendees, guestCount: selection.guests,
                        useSmallerPackage: selection.smallerPackage, selfChargingMembers: selection.personalMembers,
                        selfChargingDropIns: selection.personalDropIns, in: standing)
                    matchingCreditByClient = result.matchingCredit
                    preview = .standingGroup(result.preview)
                }
            }
        } catch { handle(error) }
    }

    private func handle(_ error: Error) {
        waitingForNoShow = error as? AttendanceError == .noShowBeforeStart
        if error as? AttendanceError == .outcomeChanged, booked != nil {
            needsReview = true
            preview = nil
            message = "Attendance has changed. Your changes haven’t been saved."
        } else {
            message = Self.errorMessage(error)
        }
    }

    func save(store: PracticeStore, onSave: (Saved) -> Void) {
        guard let preview, let opened, let draft, canSave else { return }
        do {
            let result: Saved
            switch preview {
            case .booked(let review):
                result = try store.saveAttendanceRoster(draft.rosterDraft, in: review)
            case .standingSolo(let input):
                guard let visit = standing?.standingVisit else { throw AttendanceError.outcomeChanged }
                let saved = try store.saveStandingAttendance(input, for: visit, id: requestID)
                result = .solo(saved.appointment, saved.decision)
            case .standingGroup(let group):
                guard let standing else { throw AttendanceError.outcomeChanged }
                switch try store.saveGroupAttendance(group, in: standing, id: requestID) {
                case .recorded(let review): result = .group(standing, review)
                case .review:
                    recheck(store: store)
                    if self.preview != nil { message = "The session charge changed. Check the counts and save again." }
                    return
                }
            }
            savedCount = (opened.id, headcount)
            close()
            onSave(result)
        } catch {
            if error as? AttendanceError == .outcomeChanged || error as? AttendanceError == .outcomeNeedsReview {
                self.preview = nil
            }
            handle(error)
        }
    }

    static func errorMessage(_ error: Error) -> String {
        if let conflict = error as? PracticeRevisionConflict { return conflict.localizedDescription }
        if error is BookingError { return "The visit changed. Reopen the visit to check it." }
        switch error as? AttendanceError {
        case .noShowBeforeStart: return "You can record a no-show once the visit starts."
        case .outcomeChanged: return "The visit or attendance changed. Reopen the visit to check it."
        case .outcomeNeedsReview, .attendeesNeedReview: return "Open the visit’s actions to review attendance."
        case .billingTermsNeedReview: return "Review billing before recording attendance."
        case .appointmentNotEligible: return "Attendance is unavailable for this visit."
        default:
            if error as? ClientGroupError == .chooseGroupOwner { return "Choose a payer in the group’s settings." }
            return "Couldn’t save attendance. Check the visit and try again."
        }
    }
}

func dayAttendancePackage(_ package: GroupPackage) -> String {
    if package.people == 1 { return "\(package.duration)-minute solo session" }
    return "\(package.duration)-minute session for \(package.people)"
}

struct DayAttendanceCircle: View {
    let visit: DayAttendanceVisit
    let state: DayAttendanceState
    let now: Date
    let action: () -> Void

    var body: some View {
        let label = state.label(for: visit)
        let symbol = state.icon(for: visit)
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

#if os(iOS)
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
    @State private var showsAttendeePicker = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let comparison = state.comparison {
                RosterComparison(state: state, store: store, current: comparison)
            } else if canShowAttendance {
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
                AttendanceOptions(state: state, store: store)
            }
            if state.comparison == nil { visitActions }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: canShowAttendance) {
            if canShowAttendance { state.preparePanel(store: store, now: now) }
        }
        .onChange(of: AttendanceKind.noShow.canRecord(for: visit.time, at: now)) { _, canRecord in
            if canRecord, canShowAttendance { state.refreshEligibility(store: store) }
        }
        .sheet(isPresented: $showsAttendeePicker) {
            if canShowAttendance && state.canAddDropIn {
                PhoneDropInPicker(catalog: state.attendeeCatalog, candidates: state.dropInCandidates,
                                  title: "Attendees", allowsGuest: state.canAddGuest, onChoose: addAttendee)
            }
        }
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
            AttendancePayer(state: state, store: store, person: person)
            Spacer(minLength: 0)
            if let id = person.clientID, let openClient {
                Button("View") { openClient(id) }
                    .buttonStyle(.borderless)
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityLabel("View \(person.name)")
            }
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
                .accessibilityIdentifier("day.attendees")
        } else if let correctRoster {
            Button("Attendees") { correctRoster() }
                .accessibilityIdentifier("day.attendees")
        } else if let plannedAttendees {
            Button("Attendees…", action: plannedAttendees)
                .accessibilityIdentifier("day.attendees")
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
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(.isToggle)
        .accessibilityValue(configuration.isOn ? "Checked" : "Unchecked")
    }
}

#endif

struct AttendancePayer: View {
    let state: DayAttendanceState
    let store: PracticeStore
    let person: DayAttendanceState.Person

    var body: some View {
        if let id = person.clientID {
            if state.canChargeSelf(person) {
                payerButton(for: person, id: id)
            } else if let matching = state.matchingCredit(for: person) {
                payerMark("$", matching: matching)
                    .accessibilityLabel(dayMatchingCreditLabel(matching))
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

}

struct AttendanceOptions: View {
    let state: DayAttendanceState
    let store: PracticeStore

    @ViewBuilder var body: some View {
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
        if state.needsReview {
            Button("Review Changes") { state.reviewChanges(store: store) }
                .buttonStyle(.borderless)
        }
    }
}
