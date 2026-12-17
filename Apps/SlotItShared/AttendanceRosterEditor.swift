import SlotItDomain
import SlotItStore
import SwiftUI

struct AttendanceRosterEditor: View {
    let store: PracticeStore
    let visit: DayAttendanceVisit
    let didSave: (DayAttendanceState.Saved) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var state: DayAttendanceState
    @State private var search = ""
    @State private var changed = false

    init(store: PracticeStore, appointment: Appointment, didSave: @escaping () -> Void) {
        self.store = store
        visit = DayAttendanceVisit(target: .booking(appointment), time: appointment.time,
                                   recordedCount: nil, reviewsRoster: true)
        _state = State(initialValue: DayAttendanceState())
        self.didSave = { _ in didSave() }
    }

    init(store: PracticeStore, visit: DayAttendanceVisit, state: DayAttendanceState,
         didSave: @escaping (DayAttendanceState.Saved) -> Void) {
        self.store = store
        self.visit = visit
        _state = State(initialValue: state)
        self.didSave = didSave
    }

    var body: some View {
        Group {
            #if os(macOS)
            macBody
            #else
            phoneBody
            #endif
        }
        .task { if state.opened == nil { state.load(visit, store: store) } }
        .task(id: state.waitingForNoShow) {
            guard state.waitingForNoShow else { return }
            do { try await Task.sleep(for: .seconds(store.timeUntilNoShow(for: visit.time))) } catch { return }
            state.refreshEligibility(store: store)
        }
        .onChange(of: state.needsReview) { _, needsReview in changed = needsReview }
        .alert("Attendance has changed", isPresented: $changed) {
            Button("Review Changes") { state.reviewChanges(store: store) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This visit was updated while you were editing. Your changes haven’t been saved.")
        }
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(visit.name).font(.headline)
            Text(visit.time.start.formatted(Date.FormatStyle(date: .complete, time: .shortened, timeZone: visit.time.zone)))
                .foregroundStyle(.secondary)
        }
    }

    private var recording: some View {
        Toggle("Attendance recorded", isOn: Binding(get: { !state.clearing },
            set: { state.setRecording($0, store: store) }))
    }

    private var saveButton: some View {
        Button("Save") {
            state.save(store: store) { result in
                didSave(result)
                dismiss()
            }
        }.disabled(!state.canSave)
    }

    #if os(macOS)
    private var macBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Attendees").font(.headline).accessibilityAddTraits(.isHeader)
            heading
            if let comparison = state.comparison {
                ScrollView {
                    RosterComparison(state: state, store: store, current: comparison)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(height: 310)
            } else {
                if state.hasAttendance { recording.toggleStyle(.checkbox) }
                if state.hasDraft && !state.clearing {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            GroupBox("Scheduled Attendees") {
                                VStack(spacing: 6) { scheduledRows }
                            }
                            GroupBox("Other Attendees") {
                                VStack(alignment: .leading, spacing: 6) {
                                    otherRows
                                    Divider()
                                    searchField
                                    addGuest
                                    ScrollView {
                                        LazyVStack(alignment: .leading, spacing: 0) { choices }
                                    }.frame(height: 96)
                                }
                            }
                        }
                    }.frame(height: min(410, 224 + CGFloat(state.people.count) * 38))
                }
                AttendanceOptions(state: state, store: store)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                if state.comparison == nil {
                    saveButton.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(22)
        .frame(width: 480)
    }
    #else
    private var phoneBody: some View {
        NavigationStack {
            Form {
                Section { heading }
                if let comparison = state.comparison {
                    RosterComparison(state: state, store: store, current: comparison)
                } else {
                    if state.hasAttendance { recording }
                    if state.hasDraft && !state.clearing {
                        Section("Scheduled Attendees") { scheduledRows }
                        Section("Other Attendees") { otherRows }
                    }
                    AttendanceOptions(state: state, store: store)
                    if state.hasDraft && !state.clearing {
                        Section { searchField; addGuest; choices }
                    }
                }
            }
            .navigationTitle("Attendees")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                if state.comparison == nil {
                    ToolbarItem(placement: .confirmationAction) { saveButton }
                }
            }
        }
    }
    #endif

    private var scheduledRows: some View {
        ForEach(state.people.filter { !$0.dropIn }) { row($0) }
    }

    @ViewBuilder private var otherRows: some View {
        ForEach(state.people.filter(\.dropIn)) { row($0) }
        let count = state.additionalGuestCount
        if count > 0 {
            Stepper(count == 1 ? "1 guest" : "\(count) guests",
                    onIncrement: { state.addDropIn(nil, store: store) },
                    onDecrement: { state.removeGuest(store: store) })
        }
    }

    private func row(_ person: DayAttendanceState.Person) -> some View {
        let present = Binding(get: { state.present(person) },
                              set: { state.setPresent($0, for: person, store: store) })
        let name = person.away ? "\(person.name) · Planned away" : person.name
        return HStack(spacing: 8) {
            #if os(macOS)
            Text(name)
            Spacer()
            AttendancePayer(state: state, store: store, person: person)
            Toggle("Attending: \(name)", isOn: present).labelsHidden().toggleStyle(.checkbox)
            #else
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text(name).fixedSize()
                    Spacer()
                    AttendancePayer(state: state, store: store, person: person).fixedSize()
                }
                VStack(alignment: .leading) {
                    Text(name)
                    AttendancePayer(state: state, store: store, person: person)
                }
            }
            Toggle(name, isOn: present).labelsHidden()
            #endif
        }
        .frame(minHeight: 28)
    }

    private var searchField: some View { TextField("Find a client or guest", text: $search) }

    private var addGuest: some View {
        Button("Guest", systemImage: "person.badge.plus") {
            state.addDropIn(nil, store: store)
            search = ""
        }
        .disabled(!state.canAddGuest)
        #if os(macOS)
        .buttonStyle(.plain)
        #endif
    }

    @ViewBuilder private var choices: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = state.dropInCandidates.filter { query.isEmpty || $0.name.localizedStandardContains(query) }
        if matches.isEmpty && !query.isEmpty {
            Text("No matching clients").font(.caption).foregroundStyle(.secondary)
        }
        ForEach(matches) { person in
            Button {
                state.addDropIn(person.id, store: store)
                search = ""
            } label: {
                Text(person.name).frame(maxWidth: .infinity, minHeight: 24, alignment: .leading).contentShape(Rectangle())
            }
            #if os(macOS)
            .buttonStyle(.plain)
            #endif
        }
    }
}

struct RosterComparison: View {
    let state: DayAttendanceState
    let store: PracticeStore
    let current: AttendanceRosterSession

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Review Changes").font(.headline).accessibilityAddTraits(.isHeader)
            Text("Check who came and who pays. You can edit your choice before saving.")
            let summary = RosterSummary(current)
            if current.dropIns != state.booked?.dropIns || current.away != state.booked?.away {
                summaryBlock("Updated attendee plan", summary.plan)
            }
            summaryBlock("Currently saved", summary.describe(current.saved))
            if let proposed = current.proposed {
                let clearing = current.saved == .unrecorded
                    ? "Attendance is already clear." : "Clear attendance and return any session used."
                summaryBlock("Your changes", state.clearing ? clearing : summary.describe(proposed))
            }
            ViewThatFits(in: .horizontal) {
                HStack { actions }
                VStack(alignment: .leading) { actions }
            }
            .buttonStyle(.borderless)
        }
    }

    @ViewBuilder private var actions: some View {
        Button("Use Saved Version") { state.use(current, keepDraft: false, store: store) }
        if !state.clearing || current.saved != .unrecorded {
            Button("Keep My Changes") { state.use(current, keepDraft: true, store: store) }
        }
    }

    private func summaryBlock(_ title: String, _ details: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            Text(details).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct RosterSummary {
    let session: AttendanceRosterSession
    let names: [UUID: String]

    init(_ session: AttendanceRosterSession) {
        self.session = session
        names = Dictionary(uniqueKeysWithValues: session.clients.map { ($0.id, $0.name) })
    }

    private func name(_ id: UUID) -> String { names[id] ?? "Unknown client" }

    var plan: String {
        var rows = session.appointment.participantIDs.map { (PlannedAttendeeID.client($0), name($0)) }
        for guest in session.dropIns {
            switch guest.person {
            case .guest: rows.append((guest.attendeeID, "Guest"))
            case .client(let id):
                rows.append((guest.attendeeID, name(id) + (guest.usesOwnSessions ? " · Own session" : " · Visit payer")))
            }
        }
        return rows.map { id, label in session.away.contains(id) ? "\(label) · Away" : label }.joined(separator: "\n")
    }

    func describe(_ outcome: AttendanceRosterOutcome) -> String {
        let visit = session.appointment
        switch outcome {
        case .unrecorded: return "Attendance hasn’t been recorded."
        case .solo(let decision):
            let person = name(visit.client.id)
            let attendance = decision.kind == .attended ? person : "No-show"
            let charge: String
            if let payment = decision.packagePayment {
                charge = paymentText(payment.purchaseID)
            } else if decision.quarterUnits == 0 {
                charge = "No charge"
            } else {
                charge = decision.quarterUnits == 4 ? "1 session" : "\(Double(decision.quarterUnits) / 4) sessions"
            }
            return "\(attendance)\n\(person) · \(charge)"
        case .shared(let decision):
            var people = decision.attendeeIDs.map(name).sorted()
            if let count = decision.guestCount { people.append(count == 1 ? "1 guest" : "\(count) guests") }
            var lines = [people.isEmpty ? "No-show" : people.joined(separator: ", ")]
            if !decision.hasRecordedBilling { return lines[0] + "\nNo charge" }
            if decision.billedHeadcount > 0 {
                let payerID = decision.payerID ?? decision.purchaseID.flatMap { session.purchaseOwners[$0] }
                let payer = payerID.map(name) ?? visit.displayName
                lines.append("\(payer) · \(paymentText(decision.purchaseID))")
                if case .open = decision.overage { lines.append("Extra payment due") }
            }
            for (id, payment) in decision.attendeePayments.sorted(by: { name($0.key) < name($1.key) }) {
                let charge = payment == .noCharge ? "No charge" : paymentText(payment.purchaseID)
                lines.append("\(name(id)) · \(charge)")
            }
            return lines.joined(separator: "\n")
        }
    }

    private func paymentText(_ purchase: UUID?) -> String {
        guard let purchase else { return "Payment due" }
        guard let package = session.packages[purchase] else { return "1 prepaid session" }
        return dayAttendancePackage(package)
    }
}
