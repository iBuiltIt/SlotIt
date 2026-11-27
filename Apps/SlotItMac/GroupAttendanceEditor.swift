import SwiftUI
import SlotItDomain
import SlotItStore

struct GroupAttendanceEditor: View {
    enum Mode {
        case attendance
        case addDropIn
        case applyPrepaidSession
    }

    let practice: CalendarPractice
    let session: GroupAttendanceSession
    let mode: Mode

    @Environment(\.dismiss) private var dismiss
    @State private var attendees: Set<UUID>
    @State private var guestCount: Int
    @State private var checkedScheduledGuests: Set<UUID>
    @State private var showsDropIns: Bool
    @State private var clientSearch = ""
    @State private var useSmallerPackage: Bool?
    @FocusState private var searchFocused: Bool
    @State private var clearing = false
    @State private var ownSessions: Set<UUID> = []
    @State private var applyingPersonalSessionFor: UUID?
    @State private var preview: GroupAttendancePreview?
    @State private var notice: String?
    @State private var error: String?
    @State private var requestID = UUID()

    init(practice: CalendarPractice, session: GroupAttendanceSession, mode: Mode) {
        self.practice = practice
        self.session = session
        self.mode = mode
        let expectedRegulars = session.roster.members.filter { !session.plannedAway.contains(.client($0.id)) }
        _attendees = State(initialValue: session.review?.decision?.attendeeIDs ?? Set(expectedRegulars.map(\.id)))
        let savedGuests = session.review?.decision?.guestCount ?? 0
        let scheduledGuests = session.scheduledDropIns.filter { $0.person == .guest }.prefix(savedGuests)
        _checkedScheduledGuests = State(initialValue: Set(scheduledGuests.map(\.id)))
        _guestCount = State(initialValue: savedGuests - scheduledGuests.count)
        _showsDropIns = State(initialValue: mode == .addDropIn)
    }

    private var isCorrection: Bool { session.review?.blocksBookingEdit == true }
    private var applyingPrepaidSession: Bool { mode == .applyPrepaidSession }
    private var selection: Set<UUID>? { clearing ? nil : attendees }
    private var memberIDs: Set<UUID> { Set(session.roster.members.map(\.id)) }
    private var scheduledClientIDs: Set<UUID> {
        Set(session.scheduledDropIns.compactMap { dropIn in
            if case .client(let id) = dropIn.person { return id }
            return nil
        })
    }
    private var dropInIDs: Set<UUID> { attendees.subtracting(memberIDs.union(scheduledClientIDs)) }
    private var attendingGuestCount: Int { guestCount + checkedScheduledGuests.count }
    private var sameAttendees: Bool {
        session.review?.decision?.attendeeIDs == attendees && (session.review?.decision?.guestCount ?? 0) == attendingGuestCount
    }
    private var canSave: Bool {
        guard let preview else { return false }
        if applyingPersonalSessionFor != nil { return preview.appliesAvailablePersonalSession }
        if applyingPrepaidSession { return preview.selectedPackage != nil }
        return preview.operation.decision?.attendeeIDs == selection &&
            (preview.operation.decision?.guestCount ?? 0) == (clearing ? 0 : attendingGuestCount)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text(session.appointment.displayName).foregroundStyle(.secondary)
            let time = session.appointment.time
            let format = Date.FormatStyle(calendar: practice.calendar, timeZone: time.zone)
            Text("\(time.start.formatted(format.month(.abbreviated).day().hour().minute())) · \(time.duration) minutes")
                .foregroundStyle(.secondary)
            if let clientID = applyingPersonalSessionFor {
                LabeledContent("Attendee", value: name(for: clientID))
            } else if applyingPrepaidSession {
                let names = attendees.map(name(for:)).sorted()
                let guests = attendingGuestCount > 0 ? [guestLabel(attendingGuestCount)] : []
                LabeledContent("Attended", value: (names + guests).joined(separator: ", "))
            } else {
                if session.review?.needsReview == true {
                    Text("Attendance needs review. Check who attended before saving.")
                        .foregroundStyle(.secondary)
                }
                attendeeControls
                if !clearing {
                    dropInControls
                }
                if isCorrection {
                    Toggle("Clear recorded attendance", isOn: $clearing).toggleStyle(.checkbox)
                }
            }
            Divider()
            if let smaller = preview?.smallerPackage, !clearing, applyingPersonalSessionFor == nil {
                Toggle("Use 1 session from \(smaller.label) and record overage", isOn: smallerPackageSelection)
                    .toggleStyle(.checkbox)
            }
            if let preview {
                if let clientID = applyingPersonalSessionFor {
                    Text(preview.appliesAvailablePersonalSession
                         ? "Use 1 personal session for \(name(for: clientID))."
                         : "\(name(for: clientID)) has no eligible personal sessions for this visit.")
                        .font(.callout.weight(.medium))
                } else {
                    Text(effectText(preview)).font(.callout.weight(.medium))
                    personalPaymentRows(preview)
                }
            }
            if let notice {
                Text(notice).font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button(applyingPersonalSessionFor == nil ? "Cancel" : "Back", role: .cancel) {
                    if applyingPersonalSessionFor != nil { applyingPersonalSessionFor = nil; reload() }
                    else { dismiss() }
                }.keyboardShortcut(.cancelAction)
                Button(applyingPersonalSessionFor != nil ? "Apply Personal Session" :
                        (applyingPrepaidSession ? "Apply Prepaid Session" : "Save Attendance"), action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
        }
        .padding(22)
        .frame(width: 460)
        .task {
            reload()
            if mode == .addDropIn { searchFocused = true }
        }
        .onChange(of: attendees) { refreshSelection() }
        .onChange(of: attendingGuestCount) { refreshSelection() }
        .onChange(of: useSmallerPackage) { reload() }
        .onChange(of: clearing) { reload() }
        .onChange(of: ownSessions) { reload() }
        .saveError($error)
    }

    private var title: String {
        if applyingPersonalSessionFor != nil { return "Apply Personal Session" }
        if applyingPrepaidSession { return "Apply Prepaid Session" }
        if mode == .addDropIn { return "Add Drop-in" }
        return isCorrection ? "Edit Attendance" : "Record Attendance"
    }

    @ViewBuilder
    private func personalPaymentRows(_ preview: GroupAttendancePreview) -> some View {
        if let payments = preview.operation.decision?.attendeePayments, !payments.isEmpty {
            ForEach(payments.keys.sorted { name(for: $0) < name(for: $1) }, id: \.self) { id in
                if let payment = payments[id] {
                    HStack {
                        let detail = switch payment {
                        case .noCharge: "No Charge"
                        case .needsPayment: "Needs Payment"
                        case .prepaid: session.review?.decision?.attendeePayments[id] == payment
                            ? "Personal session used" : "Use 1 personal session"
                        }
                        Text("\(name(for: id)) · \(detail)")
                            .foregroundStyle(payment == .needsPayment ? Color.orange : Color.secondary)
                        Spacer()
                        if payment == .needsPayment, !applyingPrepaidSession, sameAttendees,
                           session.review?.needsReview == false,
                           session.review?.decision?.attendeePayments[id] == .needsPayment {
                            Button("Apply Personal Session…") {
                                applyingPersonalSessionFor = id
                                reload()
                            }
                            .accessibilityLabel("Apply Personal Session for \(name(for: id))")
                        }
                    }
                    .font(.callout)
                }
            }
        }
    }

    private func guestLabel(_ count: Int) -> String { count == 1 ? "Guest" : "\(count) guests" }

    private func name(for id: UUID) -> String {
        practice.clients.first { $0.id == id }?.name ??
            session.roster.members.first { $0.id == id }?.name ?? "Client"
    }

    private var smallerPackageSelection: Binding<Bool> {
        Binding {
            if let useSmallerPackage { return useSmallerPackage }
            if sameAttendees, case .open = session.review?.decision?.overage { return true }
            return false
        } set: {
            useSmallerPackage = $0
        }
    }

    private var attendeeControls: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(session.roster.members) { member in
                    let name = practice.clients.first { $0.id == member.id }?.name ?? member.name
                    VStack(alignment: .leading, spacing: 2) {
                        Toggle(attendanceLabel(name, for: .client(member.id)), isOn: selection(for: member.id))
                            .toggleStyle(.checkbox)
                        if let detail = practice.clientSidebarDetails[member.id] {
                            Text(detail).font(.caption).foregroundStyle(.secondary).padding(.leading, 20)
                        }
                    }
                }
                ForEach(session.scheduledDropIns) { dropIn in
                    switch dropIn.person {
                    case .client(let id):
                        Toggle(attendanceLabel("\(name(for: id)) (drop-in)", for: dropIn.attendeeID),
                               isOn: selection(for: id)).toggleStyle(.checkbox)
                    case .guest:
                        Toggle(attendanceLabel("Guest (drop-in)", for: dropIn.attendeeID), isOn: Binding(
                            get: { checkedScheduledGuests.contains(dropIn.id) },
                            set: { present in
                                if present { checkedScheduledGuests.insert(dropIn.id) }
                                else { checkedScheduledGuests.remove(dropIn.id) }
                            }
                        )).toggleStyle(.checkbox)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: min(175, CGFloat(session.roster.members.count +
                                        session.scheduledDropIns.count) * 42))
        .disabled(clearing)
    }

    private func attendanceLabel(_ name: String, for id: PlannedAttendeeID) -> String {
        session.plannedAway.contains(id) ? "\(name) · Planned away" : name
    }

    private var dropInControls: some View {
        let details = practice.clientSidebarDetails
        let query = clientSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        let available = practice.clients.filter {
            !memberIDs.contains($0.id) && !dropInIDs.contains($0.id) && !scheduledClientIDs.contains($0.id) &&
                (query.isEmpty || $0.name.localizedStandardContains(query) ||
                    details[$0.id]?.localizedStandardContains(query) == true)
        }
        return VStack(alignment: .leading, spacing: 8) {
            ForEach(practice.clients.filter { dropInIDs.contains($0.id) }) { client in
                HStack {
                    Text(client.name).fontWeight(.medium)
                    if let detail = details[client.id] {
                        Text(detail).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if session.review?.decision?.attendeeIDs.contains(client.id) != true,
                       !practice.noChargeClientIDs.contains(client.id) {
                        Toggle("Use Own Sessions", isOn: Binding(
                            get: { ownSessions.contains(client.id) },
                            set: { enabled in
                                if enabled { ownSessions.insert(client.id) } else { ownSessions.remove(client.id) }
                            }
                        )).toggleStyle(.checkbox)
                        .accessibilityLabel("Use Own Sessions for \(client.name)")
                    }
                    Button("Remove") { attendees.remove(client.id) }
                        .accessibilityLabel("Remove drop-in \(client.name)")
                }
            }
            if guestCount > 0 {
                HStack {
                    Text(guestLabel(guestCount))
                    Spacer()
                    Button("Remove Guest") { guestCount -= 1 }
                }
            }
            if showsDropIns {
                HStack {
                    TextField("Search clients", text: $clientSearch)
                        .focused($searchFocused)
                    Button("Add Guest") { guestCount += 1 }.disabled(attendingGuestCount >= 1_000_000)
                }
                if available.isEmpty {
                    Text(query.isEmpty ? "No clients to add" : "No matching clients").foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(available) { client in
                                Button {
                                    attendees.insert(client.id)
                                    clientSearch = ""
                                } label: {
                                    HStack {
                                        Text(client.name)
                                        if let detail = details[client.id] {
                                            Text(detail).font(.caption).foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        Image(systemName: "plus").accessibilityHidden(true)
                                    }
                                    .padding(.vertical, 3)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Add drop-in \(client.name)\(details[client.id].map { ", \($0)" } ?? "")")
                            }
                        }
                        .padding(5)
                    }
                    .frame(height: min(112, CGFloat(available.count) * 28))
                }
            } else {
                Button("Add Drop-in…") {
                    showsDropIns = true
                    searchFocused = true
                }
            }
        }
    }

    private func selection(for memberID: UUID) -> Binding<Bool> {
        Binding(get: { attendees.contains(memberID) }, set: { present in
            if present { attendees.insert(memberID) } else { attendees.remove(memberID) }
        })
    }

    private func effectText(_ preview: GroupAttendancePreview) -> String {
        if applyingPrepaidSession && preview.selectedPackage == nil {
            return "No eligible prepaid sessions are available. Record a qualifying purchase in Packages first."
        }
        let returning = preview.previousPackage.map { package in
            session.review?.hasPackageConflict == true
                ? "Release this visit’s claim on \(package.label)"
                : "Return 1 session to \(package.label)"
        }
        guard let decision = preview.operation.decision else {
            return returning.map { "\($0)." } ?? "Clear the recorded attendance."
        }
        let previousID = session.review?.decision?.purchaseID
        if let next = preview.selectedPackage {
            let overage = switch decision.overage {
            case .open(let covered): " \(decision.billedHeadcount) host-paid · \(covered) covered · \(decision.billedHeadcount - covered) extra."
            case .waived: " Overage waived."
            case nil: ""
            }
            if decision.purchaseID == previousID && session.review?.hasPackageConflict != true {
                return "Keep the session already used from \(next.label).\(overage)"
            }
            if let returning, decision.purchaseID != previousID {
                return "\(returning) and use 1 session from \(next.label).\(overage)"
            }
            return "Use 1 session from \(next.label).\(overage)"
        }
        if let returning {
            let suffix = decision.needsPayment ? " Mark the visit Needs Payment." : ""
            return "\(returning).\(suffix)"
        }
        return decision.needsPayment
            ? "Needs Payment. No eligible prepaid session will be used."
            : decision.headcount == 0 ? "No one attended. No sessions will be used." : (session.appointment.group == nil ? "No host sessions will be used." : "No group sessions will be used.")
    }

    private func refreshSelection() {
        useSmallerPackage = nil
        reload()
    }

    private func reload() {
        do {
            if let clientID = applyingPersonalSessionFor {
                preview = try practice.store.previewGroupPersonalSession(for: clientID, in: session)
            } else if applyingPrepaidSession {
                preview = try practice.store.previewGroupPrepaidSession(in: session)
            } else {
                preview = try practice.store.previewGroupAttendance(selection, guestCount: clearing ? 0 : attendingGuestCount,
                                                        useSmallerPackage: clearing ? nil : useSmallerPackage,
                                                        additionalOwnSessions: clearing ? [] : ownSessions.intersection(attendees), in: session)
            }
            notice = nil
        } catch {
            preview = nil
            notice = saveMessage(error)
        }
    }

    private func save() {
        guard let preview, canSave else { return }
        do {
            switch try practice.saveGroupAttendance(preview, in: session, id: requestID) {
            case .recorded:
                dismiss()
            case .review(let updated):
                self.preview = updated
                notice = applyingPrepaidSession && updated.selectedPackage == nil
                    ? nil : "The available sessions changed. Review the updated charge before saving."
            }
        } catch AttendanceError.outcomeChanged {
            self.preview = nil
            notice = "Attendance or the booking changed. Reopen the visit to check the latest details."
        } catch {
            self.error = saveMessage(error)
        }
    }
}
