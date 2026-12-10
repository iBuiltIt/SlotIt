import SwiftUI
import SlotItDomain
import SlotItStore

struct GroupAttendanceEditor: View {
    enum Mode {
        case attendance
    }

    let practice: CalendarPractice
    let session: GroupAttendanceSession
    var heading: String? = nil
    let recordSolo: ((AttendanceKind) throws -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var attendees: Set<UUID>
    @State private var guestCount: Int
    @State private var checkedScheduledGuests: Set<UUID>
    @State private var showsDropIns = false
    @State private var useSmallerPackage: Bool?
    @State private var clearing = false
    @State private var ownSessions: Set<UUID> = []
    @State private var memberSelfCharges: Set<UUID>
    @State private var preview: GroupAttendancePreview?
    @State private var notice: String?
    @State private var error: String?
    @State private var requestID = UUID()

    init(practice: CalendarPractice, session: GroupAttendanceSession, mode: Mode,
         heading: String? = nil, recordSolo: ((AttendanceKind) throws -> Void)? = nil) {
        self.practice = practice
        self.session = session
        self.heading = heading
        self.recordSolo = recordSolo
        let expectedRegulars = session.roster.members.filter { !session.plannedAway.contains(.client($0.id)) }
        _attendees = State(initialValue: session.review?.decision?.attendeeIDs ?? Set(expectedRegulars.map(\.id)))
        let savedPayments = session.review?.decision?.attendeePayments ?? [:]
        _memberSelfCharges = State(initialValue: Set(session.roster.members.compactMap { member in
            guard let payment = savedPayments[member.id], payment != .noCharge else { return nil }
            return member.id
        }))
        let savedGuests = session.review?.decision?.guestCount ?? 0
        let scheduledGuests = session.scheduledDropIns.filter { $0.person == .guest }.prefix(savedGuests)
        _checkedScheduledGuests = State(initialValue: Set(scheduledGuests.map(\.id)))
        _guestCount = State(initialValue: savedGuests - scheduledGuests.count)
        _clearing = State(initialValue: session.requiresClearingOverlappingBooking)
    }

    private var isCorrection: Bool { session.review?.blocksBookingEdit == true }
    private var showsBilling: Bool {
        let prior = session.review?.decision
        return prior?.wasRecordedWithPaymentsOff != true && (practice.tracksPayments || prior?.hasRecordedBilling == true)
    }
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
        if let soloKind { return soloKind.canRecord(for: session.appointment.time, at: .now) }
        guard let preview else { return false }
        return preview.operation.decision?.attendeeIDs == selection &&
            (preview.operation.decision?.guestCount ?? 0) == (clearing ? 0 : attendingGuestCount)
    }

    private var soloKind: AttendanceKind? {
        guard recordSolo != nil, session.appointment.group == nil, !isCorrection,
              session.scheduledDropIns.isEmpty, session.plannedAway.isEmpty,
              attendingGuestCount == 0, dropInIDs.isEmpty else { return nil }
        return attendees.contains(session.appointment.client.id) ? .attended : .noShow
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
            if reviewingPayment {
                Text("Choose the payment to keep for this visit.").foregroundStyle(.secondary)
            } else if session.review?.needsReview == true {
                Text("Attendance needs review. Check who attended before saving.")
                    .foregroundStyle(.secondary)
            }
            ForEach(session.review?.recordedChoices ?? []) { choice in
                Button(recordedChoiceTitle(choice)) { save(choice: choice) }
            }
            if let choices = session.review?.recordedChoices, let note = groupPaymentChoiceNote(choices) {
                Text(note)
                    .foregroundStyle(.secondary)
            }
            if !reviewingPayment {
                attendanceEditor
            }
            if let notice {
                Text(notice).font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                if !reviewingPayment {
                    Button(session.requiresClearingOverlappingBooking ? "Clear Attendance" : "Save Attendance") { save() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!canSave)
                }
            }
        }
        .padding(22)
        .frame(width: 460)
        .task { if !reviewingPayment { reload() } }
        .task(id: session.appointment.time.start) {
            let delay = session.appointment.time.start.timeIntervalSinceNow
            guard delay > 0, !reviewingPayment else { return }
            do {
                try await Task.sleep(for: .seconds(delay))
                reload()
            } catch {}
        }
        .onChange(of: attendees) { refreshSelection() }
        .onChange(of: attendingGuestCount) { refreshSelection() }
        .onChange(of: useSmallerPackage) { reload() }
        .onChange(of: clearing) { reload() }
        .onChange(of: ownSessions) { reload() }
        .onChange(of: memberSelfCharges) { refreshSelection() }
        .saveError($error)
    }

    private var reviewingPayment: Bool {
        session.review?.requiresPaymentChoice == true
    }

    private var title: String {
        if reviewingPayment { return "Review Payment" }
        if session.requiresClearingOverlappingBooking { return "Clear Attendance" }
        if let heading { return heading }
        return isCorrection ? "Edit Attendance" : "Record Attendance"
    }

    @ViewBuilder
    private var attendanceEditor: some View {
        if session.requiresClearingOverlappingBooking {
            Text("Clear attendance before moving or canceling this overlapping visit.").foregroundStyle(.secondary)
        } else {
            attendeeControls
            if !clearing { dropInControls }
            if isCorrection {
                Toggle("Clear recorded attendance", isOn: $clearing).toggleStyle(.checkbox)
            }
        }
        if let soloKind {
            if soloKind == .noShow, canSave { Text("Record a no-show for this visit.").font(.callout) }
        } else if showsBilling, let preview {
            Divider()
            if let smaller = preview.smallerPackage, !clearing {
                Toggle("Use 1 session from \(smaller.label) and record overage", isOn: smallerPackageSelection)
                    .toggleStyle(.checkbox)
            }
            Text(effectText(preview)).font(.callout.weight(.medium))
            personalPaymentRows(preview)
        }
    }

    @ViewBuilder
    private func personalPaymentRows(_ preview: GroupAttendancePreview) -> some View {
        if let payments = preview.operation.decision?.attendeePayments, !payments.isEmpty {
            ForEach(payments.keys.sorted { name(for: $0) < name(for: $1) }, id: \.self) { id in
                if let payment = payments[id] {
                    let detail = switch payment {
                    case .noCharge: "No Charge"
                    case .needsPayment: "Needs Payment"
                    case .prepaid: session.review?.decision?.attendeePayments[id] == payment
                        ? "Personal session used" : "Use 1 personal session"
                    }
                    Text("\(name(for: id)) · \(detail)")
                        .foregroundStyle(payment == .needsPayment ? Color.orange : Color.secondary)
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
                        HStack {
                            Toggle(attendanceLabel(name, for: .client(member.id)), isOn: selection(for: member.id))
                                .toggleStyle(.checkbox)
                            Spacer()
                            if showsMemberSelfCharge(member.id) {
                                Toggle("Charge Self", isOn: Binding(
                                    get: { memberSelfCharges.contains(member.id) },
                                    set: { enabled in
                                        if enabled { memberSelfCharges.insert(member.id) }
                                        else { memberSelfCharges.remove(member.id) }
                                    }
                                ))
                                .toggleStyle(.checkbox)
                                .accessibilityLabel("Charge Self for \(name)")
                            }
                        }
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

    private func showsMemberSelfCharge(_ memberID: UUID) -> Bool {
        guard showsBilling, let group = session.appointment.group, attendees.contains(memberID),
              session.review?.decision?.attendeePayments[memberID] != .noCharge,
              !practice.noChargeClientIDs.contains(memberID) else { return false }
        let payer = session.review?.decision?.payerID ?? practice.groups.first { $0.id == group.id }?.ownerID
        return payer != memberID || memberSelfCharges.contains(memberID)
    }

    private func attendanceLabel(_ name: String, for id: PlannedAttendeeID) -> String {
        session.plannedAway.contains(id) ? "\(name) · Planned away" : name
    }

    private var dropInControls: some View {
        let details = practice.clientSidebarDetails
        let excluded = memberIDs.union(dropInIDs).union(scheduledClientIDs)
        let available = practice.clients.filter {
            !excluded.contains($0.id)
        }
        return VStack(alignment: .leading, spacing: 8) {
            ForEach(practice.clients.filter { dropInIDs.contains($0.id) }) { client in
                HStack {
                    Text(client.name).fontWeight(.medium)
                    if let detail = details[client.id] {
                        Text(detail).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if showsBilling, session.review?.decision?.attendeeIDs.contains(client.id) != true,
                       !practice.noChargeClientIDs.contains(client.id) {
                        Toggle("Charge Self", isOn: Binding(
                            get: { ownSessions.contains(client.id) },
                            set: { enabled in
                                if enabled { ownSessions.insert(client.id) } else { ownSessions.remove(client.id) }
                            }
                        )).toggleStyle(.checkbox)
                        .accessibilityLabel("Charge Self for \(client.name)")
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
                DropInPicker(practice: practice, clients: available, allowsGuest: attendingGuestCount < 1_000_000) { person in
                    switch person {
                    case .client(let id): attendees.insert(id)
                    case .guest: guestCount += 1
                    }
                }
            } else {
                Button("Add Drop-in…") { showsDropIns = true }
            }
        }
    }

    private func selection(for memberID: UUID) -> Binding<Bool> {
        Binding(get: { attendees.contains(memberID) }, set: { present in
            if present { attendees.insert(memberID) } else { attendees.remove(memberID) }
        })
    }

    private func effectText(_ preview: GroupAttendancePreview) -> String {
        let returning = preview.previousPackage.map { package in
            let source = preview.previousOwnerName.map { "\($0)’s \(package.label) package" } ?? package.label
            return session.review?.hasPackageConflict == true
                ? "Release this visit’s claim on \(source)"
                : "Return 1 session to \(source)"
        }
        guard let decision = preview.operation.decision else {
            return returning.map { "\($0)." } ?? "Clear the recorded attendance."
        }
        let previousID = session.review?.decision?.purchaseID
        if let next = preview.selectedPackage {
            let source = preview.selectedOwnerName.map { "\($0)’s \(next.label) package" } ?? next.label
            let overage = switch decision.overage {
            case .open(let covered): " \(decision.billedHeadcount) host-paid · \(covered) covered · \(decision.billedHeadcount - covered) extra."
            case .waived: " Overage waived."
            case nil: ""
            }
            if decision.purchaseID == previousID && session.review?.hasPackageConflict != true {
                return "Keep the session already used from \(source).\(overage)"
            }
            if let returning, decision.purchaseID != previousID {
                return "\(returning) and use 1 session from \(source).\(overage)"
            }
            return "Use 1 session from \(source).\(overage)"
        }
        if let returning {
            let suffix = decision.needsPayment ? " \(unpaidMessage(preview))" : ""
            return "\(returning).\(suffix)"
        }
        return decision.needsPayment
            ? unpaidMessage(preview)
            : decision.headcount == 0 ? "No one attended. No sessions will be used." : (session.appointment.group == nil ? "No host sessions will be used." : "No group sessions will be used.")
    }

    private func unpaidMessage(_ preview: GroupAttendancePreview) -> String {
        preview.selectedOwnerName.map { "\($0) needs payment for this visit." } ?? "Needs Payment."
    }

    private func refreshSelection() {
        useSmallerPackage = nil
        reload()
    }

    private func reload() {
        if let soloKind {
            preview = nil
            notice = soloKind.canRecord(for: session.appointment.time, at: .now)
                ? nil : "You can record a no-show once the visit starts."
            return
        }
        do {
            preview = try practice.store.previewGroupAttendance(selection, guestCount: clearing ? 0 : attendingGuestCount,
                useSmallerPackage: clearing ? nil : useSmallerPackage,
                additionalOwnSessions: clearing ? [] : ownSessions.intersection(attendees),
                selfChargingMembers: session.appointment.group == nil ? nil : (clearing ? [] : memberSelfCharges.intersection(attendees)),
                in: session)
            notice = nil
        } catch {
            preview = nil
            notice = saveMessage(error)
        }
    }

    private func recordedChoiceTitle(_ choice: GroupAttendanceReview.RecordedChoice) -> String {
        if let title = groupPaymentChoiceTitle(choice, among: session.review?.recordedChoices ?? [],
                                               clientName: { practice.dropInName(.client($0)) }) { return title }
        guard let decision = choice.decision else { return "Clear attendance and return the session" }
        var people = decision.attendeeIDs.map { practice.dropInName(.client($0)) }.sorted()
        if let guests = decision.guestCount {
            people.append(guests == 1 ? "1 guest" : "\(guests) guests")
        }
        return "Keep attendance for \(people.formatted(.list(type: .and)))"
    }

    private func save(choice: GroupAttendanceReview.RecordedChoice? = nil) {
        do {
            if let soloKind, let recordSolo {
                guard canSave else { return }
                try recordSolo(soloKind)
                dismiss()
                return
            }
            let selected: GroupAttendancePreview
            if let choice {
                selected = try practice.store.previewGroupAttendanceChoice(choice.id, in: session)
            } else {
                guard let preview, canSave else { return }
                selected = preview
            }
            switch try practice.saveGroupAttendance(selected, in: session, id: choice == nil ? requestID : UUID()) {
            case .recorded:
                dismiss()
            case .review(let updated):
                guard choice == nil else { throw AttendanceError.outcomeChanged }
                self.preview = updated
                notice = "The attendance details changed. Review them before saving."
            }
        } catch AttendanceError.attendeesNeedReview {
            notice = "Planned attendees changed. Reopen this visit to review the updated list."
        } catch AttendanceError.outcomeChanged {
            self.preview = nil
            notice = "Attendance or the booking changed. Reopen the visit to check the latest details."
        } catch {
            self.error = saveMessage(error)
        }
    }
}
