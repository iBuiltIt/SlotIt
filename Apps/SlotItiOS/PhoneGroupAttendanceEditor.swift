import SlotItDomain
import SlotItStore
import SwiftUI

struct PhoneGroupAttendanceEditor: View {
    @Environment(\.tracksPayments) private var tracksPayments
    let practice: PhonePractice
    let target: PlannedAttendeesTarget
    var startWithDropIn = false
    var onReviewRoster: (() -> Void)?
    var allowsClearingAttendance = true
    var writesEnabled: () -> Bool = { true }
    let didSave: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var context: Context?
    @State private var draft: GroupAttendanceDraft?
    @State private var reviewed: Reviewed?
    @State private var setupRetry = 0
    @State private var reviewRefresh = 0
    @State private var issue: Issue?
    @State private var notice: String?
    @State private var showingPicker = false
    @State private var saving = false

    private struct Context: Sendable {
        let session: GroupAttendanceSession
        let catalog: PhoneAttendeeCatalog
        let ownerID: UUID?

        var isCorrection: Bool { session.review?.blocksBookingEdit == true }

        func client(_ id: UUID) -> Client {
            let bookedName = session.roster.members.first { $0.id == id }?.name
            return catalog.profiles.first { $0.client.id == id }?.client ??
                Client(id: id, name: bookedName ?? "Client")
        }
    }

    private struct Request: Equatable {
        let selection: GroupAttendanceDraft.Selection
        let refresh: Int
    }

    private struct Reviewed {
        let request: Request
        let preview: GroupAttendancePreview
        let operationID: UUID
    }

    private struct Issue {
        let message: String
        var requiresReopening = false
        var canReviewRoster = false
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if showsHeadingAboveForm {
                    Text(title)
                        .font(.title2.bold())
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding([.horizontal, .top])
                        .accessibilityAddTraits(.isHeader)
                }
                attendanceForm
            }
            .navigationTitle(showsHeadingAboveForm ? "" : title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
                }
                if !reviewingPayment {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(context?.session.requiresClearingOverlappingBooking == true ? "Clear Attendance" : "Save") { save() }
                            .keyboardShortcut("s", modifiers: .command)
                            .disabled(!canSave)
                            .accessibilityIdentifier("save-group-attendance")
                    }
                }
            }
        }
        .interactiveDismissDisabled(saving)
        .task(id: setupRetry) { await load() }
        .task(id: request) { await review(request) }
        .task(id: context?.session.appointment.time.start) {
            guard let time = context?.session.appointment.time else { return }
            let delay = time.start.timeIntervalSince(practice.now)
            guard delay > 0 else { return }
            do {
                try await Task.sleep(for: .seconds(delay))
                if AttendanceKind.noShow.canRecord(for: time, at: practice.now) { reviewRefresh += 1 }
            } catch {}
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active && canChange && context != nil { reviewRefresh += 1 }
        }
        .sheet(isPresented: $showingPicker) {
            if let context, let draft {
                PhoneDropInPicker(catalog: context.catalog, candidates: candidates(context, draft: draft),
                                  title: "Add Drop-in", onChoose: addDropIn)
            }
        }
    }

    private var showsHeadingAboveForm: Bool {
        dynamicTypeSize.isAccessibilitySize || context?.session.requiresClearingOverlappingBooking == true
    }

    private var title: String {
        if reviewingPayment { return "Review Payment" }
        if context?.session.requiresClearingOverlappingBooking == true { return "Clear Attendance" }
        return context?.isCorrection == true ? "Edit Attendance" : "Record Attendance"
    }

    private var reviewingPayment: Bool {
        context?.session.review?.requiresPaymentChoice == true
    }

    private var attendanceForm: some View {
        Form {
            visitSection
            if let context, let draft {
                recordedChoices(context)
                if !reviewingPayment {
                    if allowsClearingAttendance && context.isCorrection && !context.session.requiresClearingOverlappingBooking {
                        correctionSection
                    }
                    if !draft.clearing {
                        regularsSection(context, draft: draft)
                        dropInsSection(context, draft: draft)
                    }
                    paymentSections(context, draft: draft)
                }
            } else if issue == nil {
                ProgressView("Opening attendance")
            }
            if let issue { issueSection(issue) }
        }
    }

    private var visitSection: some View {
        let display: (String, AppointmentTime?) = switch target {
        case .booking(let appointment): (appointment.displayName, appointment.time)
        case .proposal(let visit): (visit.slot.displayName, visit.time)
        }
        return Section {
            Text(display.0).font(.headline)
            if let time = display.1 {
                let style = Date.FormatStyle(calendar: practice.calendar, timeZone: time.zone)
                Text(time.start.formatted(style.weekday(.wide).month().day().hour().minute()))
                    .foregroundStyle(.secondary)
            }
            if context?.session.requiresClearingOverlappingBooking == true {
                Text("Clear attendance before moving or canceling this overlapping visit.").foregroundStyle(.secondary)
            } else if reviewingPayment {
                Text("Choose the payment to keep for this visit.").foregroundStyle(.secondary)
            } else if context?.session.review?.needsReview == true {
                Text("Attendance needs review. Check who came before saving.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var correctionSection: some View {
        Section {
            Toggle("Clear recorded attendance", isOn: draftBinding(\.clearing))
                .accessibilityIdentifier("clear-group-attendance")
        }
        .disabled(!canChange)
    }

    @ViewBuilder
    private func recordedChoices(_ context: Context) -> some View {
        if let choices = context.session.review?.recordedChoices, !choices.isEmpty {
            Section("Recorded Choices") {
                ForEach(choices) { choice in
                    Button(recordedChoiceTitle(choice, context: context)) { save(choice: choice) }
                }
                if let note = groupPaymentChoiceNote(choices) {
                    Text(note)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(!canChange)
        }
    }

    private func recordedChoiceTitle(_ choice: GroupAttendanceReview.RecordedChoice, context: Context) -> String {
        if let title = groupPaymentChoiceTitle(choice, among: context.session.review?.recordedChoices ?? [],
                                               clientName: { context.client($0).name }) { return title }
        guard let decision = choice.decision else { return "Clear attendance and return the session" }
        var people = decision.attendeeIDs.map { context.client($0).name }.sorted()
        if let guests = decision.guestCount {
            people.append(guests == 1 ? "1 guest" : "\(guests) guests")
        }
        return "Keep attendance for \(people.formatted(.list(type: .and)))"
    }

    private func regularsSection(_ context: Context, draft: GroupAttendanceDraft) -> some View {
        let identities = phoneGroupIdentities(context.catalog.profiles)
        let session = context.session
        let saved = session.review?.decision
        let payer = saved?.payerID ?? currentPreview?.operation.decision?.payerID ?? context.ownerID
        return Section("Regular Attendees") {
            ForEach(session.roster.members) { member in
                let client = context.client(member.id)
                let noCharge = hasNoCharge(client.id, in: context)
                VStack(alignment: .leading, spacing: 6) {
                    Toggle(isOn: attending(client.id)) {
                        attendeeLabel(client.name, detail: identities[client.id],
                                      plannedAway: session.plannedAway.contains(.client(client.id)))
                    }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("group-attending-\(client.id.uuidString)")
                    if showsBilling(session), draft.attendees.contains(client.id) {
                        if noCharge {
                            payerLabel("No Charge")
                        } else if session.appointment.group != nil, !context.catalog.isNoCharge(client.id),
                                  payer != client.id || draft.personalMembers.contains(client.id) {
                            Toggle("Charge Self", isOn: flag(draft.personalMembers.contains(client.id)) { enabled in
                                change { $0.setPersonalMember(client.id, paying: enabled) }
                            })
                            .frame(minHeight: 44)
                            .accessibilityLabel("Charge Self for \(client.name)")
                        }
                    }
                }
            }
        }
        .disabled(!canChange)
    }

    private func dropInsSection(_ context: Context, draft: GroupAttendanceDraft) -> some View {
        let identities = phoneGroupIdentities(context.catalog.profiles)
        let session = context.session
        return Section("Drop-ins") {
            ForEach(session.scheduledDropIns) { planned in
                let plannedAway = session.plannedAway.contains(planned.attendeeID)
                switch planned.person {
                case .client(let id):
                    let client = context.client(id)
                    VStack(alignment: .leading, spacing: 6) {
                        Toggle(isOn: attending(id)) {
                            attendeeLabel(client.name, detail: identities[id], plannedAway: plannedAway)
                        }
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("group-attending-\(id.uuidString)")
                        if showsBilling(session), draft.attendees.contains(id) {
                            if hasNoCharge(id, in: context) { payerLabel("No Charge") }
                            else if planned.usesOwnSessions { payerLabel("Charge Self") }
                        }
                    }
                case .guest:
                    Toggle(isOn: flag(draft.scheduledGuests.contains(planned.id)) { present in
                        change { $0.setScheduledGuest(planned.id, attending: present) }
                    }) {
                        attendeeLabel("Guest", detail: nil, plannedAway: plannedAway)
                    }
                    .disabled(!draft.scheduledGuests.contains(planned.id) &&
                              draft.guestCount >= GroupAttendanceDraft.maximumGuests)
                }
            }
            ForEach(addedClients(context, draft: draft)) { client in
                VStack(alignment: .leading, spacing: 6) {
                    PhoneGroupPersonLabel(client: client, detail: identities[client.id])
                    if showsBilling(session), hasNoCharge(client.id, in: context) {
                        payerLabel("No Charge")
                    } else if showsBilling(session), session.review?.decision?.attendeeIDs.contains(client.id) != true {
                        Toggle("Charge Self", isOn: flag(draft.personalDropIns.contains(client.id)) { enabled in
                            change { $0.setPersonalDropIn(client.id, paying: enabled) }
                        })
                        .frame(minHeight: 44)
                        .accessibilityLabel("Charge Self for \(client.name)")
                    }
                    Button("Remove Drop-in", role: .destructive) { change { $0.setAttending(client.id, attending: false) } }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove drop-in \(client.name)")
                }
            }
            if draft.additionalGuests > 0 {
                LabeledContent(draft.additionalGuests == 1 ? "1 guest" : "\(draft.additionalGuests) guests") {
                    Button("Remove Guest", role: .destructive) { change { $0.removeGuest() } }
                        .buttonStyle(.borderless)
                }
            }
            Button { showingPicker = true } label: {
                Label {
                    Text("Add Drop-in").fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "person.badge.plus")
                }
            }
            .accessibilityIdentifier("add-attendance-drop-in")
        }
        .disabled(!canChange)
    }

    private func showsBilling(_ session: GroupAttendanceSession) -> Bool {
        let prior = session.review?.decision
        return prior?.wasRecordedWithPaymentsOff != true && (tracksPayments || prior?.hasRecordedBilling == true)
    }

    @ViewBuilder
    private func paymentSections(_ context: Context, draft: GroupAttendanceDraft) -> some View {
        if GroupAttendanceDraft.isPlainSolo(draft, session: context.session) {
            Section {
                Text("Add a drop-in, or close this editor and use Record Attendance for the solo visit.")
                    .foregroundStyle(.secondary)
            }
        } else if let preview = currentPreview, showsBilling(context.session) {
            if let smaller = preview.smallerPackage, !draft.clearing {
                Section {
                    Toggle("Use \(phoneGroupPackageLabel(smaller)) and record overage",
                           isOn: flag(draft.showsSmallerPackage(for: context.session)) { enabled in
                               change { $0.smallerPackage = enabled }
                           })
                        .accessibilityIdentifier("group-attendance-overage")
                }
                .disabled(!canChange)
            }
            PhoneGroupAttendanceChargePreview(session: context.session, preview: preview) { id in
                context.client(id).name
            }
        } else if currentPreview == nil, issue == nil {
            Section { ProgressView("Checking attendance") }
        }
        if let notice {
            Section { Text(notice).foregroundStyle(.orange) }
        }
    }

    private func issueSection(_ issue: Issue) -> some View {
        Section {
            Text(issue.message).foregroundStyle(.red)
            if issue.canReviewRoster, let onReviewRoster {
                Button("Review Attendee Plan", action: onReviewRoster)
            } else if !issue.requiresReopening && reviewed == nil {
                Button("Try Again") {
                    if context == nil { setupRetry += 1 }
                    else { reviewRefresh += 1 }
                }
            }
        }
    }

    private func attendeeLabel(_ name: String, detail: String?, plannedAway: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(name)
            if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
            if plannedAway { payerLabel("Planned away") }
        }
    }

    private func payerLabel(_ label: String) -> some View {
        Text(label).font(.caption).foregroundStyle(.secondary)
    }

    private func hasNoCharge(_ id: UUID, in context: Context) -> Bool {
        if let decision = context.session.review?.decision, decision.attendeeIDs.contains(id) {
            return decision.attendeePayments[id] == .noCharge
        }
        return context.catalog.isNoCharge(id)
    }

    private func excludedIDs(_ session: GroupAttendanceSession) -> Set<UUID> {
        Set(session.roster.members.map(\.id)).union(session.scheduledDropIns.compactMap { planned in
            guard case .client(let id) = planned.person else { return nil }
            return id
        })
    }

    private func addedClients(_ context: Context, draft: GroupAttendanceDraft) -> [Client] {
        draft.attendees.subtracting(excludedIDs(context.session)).map(context.client)
            .sorted { ($0.name, $0.id.uuidString) < ($1.name, $1.id.uuidString) }
    }

    private func candidates(_ context: Context, draft: GroupAttendanceDraft) -> [Client] {
        let excluded = excludedIDs(context.session).union(draft.attendees)
        return context.catalog.profiles.map(\.client).filter { !excluded.contains($0.id) && !$0.hasProfileConflict }
    }

    private func change(_ edit: (inout GroupAttendanceDraft) -> Void) {
        guard canChange, var updated = draft else { return }
        edit(&updated)
        guard updated != draft else { return }
        issue = nil
        notice = nil
        draft = updated
    }

    private func flag(_ value: Bool, set: @MainActor @escaping @Sendable (Bool) -> Void) -> Binding<Bool> {
        Binding(get: { value }, set: set)
    }

    private func draftBinding(_ keyPath: WritableKeyPath<GroupAttendanceDraft, Bool>) -> Binding<Bool> {
        Binding(get: { draft?[keyPath: keyPath] ?? false }, set: { enabled in
            change { $0[keyPath: keyPath] = enabled }
        })
    }

    private func attending(_ id: UUID) -> Binding<Bool> {
        Binding(get: { draft?.attendees.contains(id) == true }, set: { present in
            change { $0.setAttending(id, attending: present) }
        })
    }

    private func addDropIn(_ person: DropInPerson) {
        if person == .guest, let draft, draft.guestCount >= GroupAttendanceDraft.maximumGuests {
            issue = Issue(message: "Remove a guest before adding another.")
            return
        }
        change { draft in
            switch person {
            case .guest: draft.addGuest()
            case .client(let id): draft.setAttending(id, attending: true)
            }
        }
    }

    private var canChange: Bool { writesEnabled() && !saving && issue?.requiresReopening != true }

    private var request: Request? {
        guard !reviewingPayment, let context, let draft,
              !GroupAttendanceDraft.isPlainSolo(draft, session: context.session) else { return nil }
        return Request(selection: draft.selection(for: context.session), refresh: reviewRefresh)
    }

    private var currentPreview: GroupAttendancePreview? {
        guard issue?.requiresReopening != true, let reviewed, reviewed.request == request else { return nil }
        return reviewed.preview
    }

    private var canSave: Bool { canChange && currentPreview != nil }

    private func load() async {
        issue = nil
        let target = target
        do {
            let initial = try await practice.reader.read { store in
                let session = switch target {
                case .booking(let appointment): try store.groupAttendanceSession(for: appointment)
                case .proposal(let visit): try store.groupAttendanceSession(for: visit)
                }
                let catalog = PhoneAttendeeCatalog(profiles: try store.clientProfiles())
                var owner: UUID?
                if let group = session.appointment.group {
                    let current = try store.clientGroups().first { $0.id == group.id }
                    let saved = try current ?? store.disbandedClientGroups().first { $0.id == group.id }
                    owner = saved?.ownerID
                }
                return Context(session: session, catalog: catalog, ownerID: owner)
            }
            guard !Task.isCancelled else { return }
            context = initial
            draft = GroupAttendanceDraft(session: initial.session)
            if startWithDropIn && !initial.session.requiresClearingOverlappingBooking { showingPicker = true }
        } catch {
            guard !Task.isCancelled else { return }
            issue = message(for: error, fallback: "Couldn’t open attendance. Try again.")
        }
    }

    private func review(_ request: Request?) async {
        guard !Task.isCancelled, canChange, let request, request == self.request, let context else { return }
        issue = nil
        notice = nil
        reviewed = nil
        let selection = request.selection
        let session = context.session
        do {
            let preview = try await practice.reader.read { store in
                try store.previewGroupAttendance(selection.attendees, guestCount: selection.guests,
                    useSmallerPackage: selection.smallerPackage, additionalOwnSessions: selection.personalDropIns,
                    selfChargingMembers: selection.personalMembers, in: session)
            }
            guard !Task.isCancelled, request == self.request else { return }
            reviewed = Reviewed(request: request, preview: preview, operationID: UUID())
        } catch {
            guard !Task.isCancelled, request == self.request else { return }
            issue = message(for: error, fallback: "Couldn’t check sessions. Try again.")
        }
    }

    private func save(choice: GroupAttendanceReview.RecordedChoice? = nil) {
        guard canChange, let context else { return }
        saving = true
        issue = nil
        notice = nil
        do {
            let preview: GroupAttendancePreview
            let operationID: UUID
            if let choice {
                preview = try practice.store.previewGroupAttendanceChoice(choice.id, in: context.session)
                operationID = UUID()
            } else {
                guard let reviewed, reviewed.request == request else { saving = false; return }
                preview = reviewed.preview
                operationID = reviewed.operationID
            }
            switch try practice.store.saveGroupAttendance(preview, in: context.session, id: operationID) {
            case .recorded:
                didSave()
                dismiss()
            case .review(let updated):
                guard choice == nil, let reviewed else { throw AttendanceError.outcomeChanged }
                self.reviewed = Reviewed(request: reviewed.request, preview: updated, operationID: UUID())
                notice = "The attendance details changed. Review them before saving."
                saving = false
            }
        } catch {
            issue = message(for: error, fallback: "Couldn’t save attendance. Try Save again.")
            saving = false
        }
    }

    private func message(for error: Error, fallback: String) -> Issue {
        if let conflict = error as? PracticeRevisionConflict {
            if case .attendees = conflict {
                return Issue(message: "Resolve the conflicting attendee plans before recording attendance.",
                             requiresReopening: true, canReviewRoster: true)
            }
            return Issue(message: conflict.localizedDescription, requiresReopening: true)
        }
        if error is BookingError {
            return Issue(message: "The visit changed. Open attendance again.", requiresReopening: true)
        }
        if (error as? ClientGroupError) == .chooseGroupOwner {
            return Issue(message: "Choose a payer in the group’s settings to charge the group for this visit.")
        }
        switch error as? AttendanceError {
        case .appointmentNotEligible:
            return Issue(message: "You can record attendance from 15 minutes before the start once scheduling conflicts are resolved.", requiresReopening: true)
        case .noShowBeforeStart:
            return Issue(message: "You can record a no-show once the visit starts.")
        case .outcomeChanged:
            return Issue(message: "The visit or attendance changed. Close this editor and open attendance again.", requiresReopening: true)
        case .outcomeNeedsReview:
            return Issue(message: "This visit has another outcome to review before you can record attendance.", requiresReopening: true)
        case .attendeesNeedReview:
            return Issue(message: "Review the attendee plan before recording attendance.", requiresReopening: true, canReviewRoster: true)
        case .billingTermsNeedReview:
            return Issue(message: "Review the billing settings before recording attendance.", requiresReopening: true)
        default:
            return Issue(message: fallback)
        }
    }
}
