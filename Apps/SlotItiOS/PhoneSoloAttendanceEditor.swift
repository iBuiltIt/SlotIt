import SlotItDomain
import SlotItStore
import SwiftUI

struct PhoneSoloAttendanceEditor: View {
    @Environment(\.tracksPayments) private var tracksPayments
    let practice: PhonePractice
    let appointment: Appointment
    var trialAccess: SoloAttendanceTrialAccess? = nil
    var allowsOrdinaryNoShow = false
    var allowsClearingAttendance = true
    var presentationTitle: String? = nil
    var writesEnabled: () -> Bool = { true }
    let didSave: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicType
    @State private var session: Session?
    @State private var choice: Outcome?
    @State private var chargeMissedVisit = false
    @State private var preview: AttendanceImpact?
    @State private var previewChoice: PreviewRequest?
    @State private var operationID = UUID()
    @State private var setupRetry = 0
    @State private var stale = false
    @State private var saving = false
    @State private var error: String?
    @State private var showingSaveError = false
    @State private var hasBillingConflict = false
    @State private var showingBillingReview = false

    enum Outcome: String, Hashable {
        case attended = "Attended"
        case noShow = "No-show"
        case clear = "Clear attendance"
    }

    private struct Session: Sendable {
        let bookingHeads: Set<UUID>
        let review: AttendanceReview
        let allowsNoShowCharge: Bool
        let trialChoices: [Outcome]?

        func choices(allowsClearingAttendance: Bool) -> [Outcome] {
            if let trialChoices { return trialChoices }
            if review.hasActiveCancellation { return [.clear] }
            return switch review.decision?.kind {
            case nil: [.attended, .noShow]
            case .attended: allowsClearingAttendance ? [.clear] : [.noShow]
            case .noShow: allowsClearingAttendance ? [.attended, .clear] : [.attended]
            default: []
            }
        }
    }

    private struct PreviewRequest: Hashable {
        let choice: Outcome?
        let chargeMissedVisit: Bool

        var input: AttendanceInput? {
            switch choice {
            case .attended: AttendanceInput(.attended)
            case .noShow: AttendanceInput(.noShow, chargeMissedVisit: chargeMissedVisit)
            case .clear, nil: nil
            }
        }
    }

    private var request: PreviewRequest {
        PreviewRequest(choice: choice, chargeMissedVisit: choice == .noShow && chargeMissedVisit)
    }

    private var accessIsAvailable: Bool { trialAccess?.isAvailable() ?? true }
    private var title: String {
        if session?.review.hasActiveCancellation == true { return "Review Cancellation Outcome" }
        if let presentationTitle { return presentationTitle }
        return session?.review.decision == nil ? "Record Attendance" : "Edit Attendance"
    }
    private var wrapsTrialTitle: Bool { trialAccess != nil && dynamicType.isAccessibilitySize }

    private struct Setup: Equatable {
        let retry: Int
        let accessIsAvailable: Bool
    }

    private var choices: [Outcome] {
        session?.choices(allowsClearingAttendance: allowsClearingAttendance)
            .filter { $0 != .noShow || AttendanceKind.noShow.canRecord(for: appointment.time, at: practice.now) } ?? []
    }

    var body: some View {
        NavigationStack {
            Form {
                if wrapsTrialTitle {
                    Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                }
                if accessIsAvailable {
                    attendanceForm
                } else {
                    Text("Attendance is unavailable. Return to the calendar and try again.")
                }
            }
            .navigationTitle(wrapsTrialTitle ? "" : title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .keyboardShortcut("s", modifiers: .command)
                        .disabled(!accessIsAvailable || saving || stale || previewChoice != request || preview == nil)
                        .accessibilityIdentifier("save-attendance")
                }
            }
        }
        .interactiveDismissDisabled(saving)
        .task(id: Setup(retry: setupRetry, accessIsAvailable: accessIsAvailable)) { await prepare() }
        .task(id: appointment.time.start) {
            let delay = appointment.time.start.timeIntervalSince(practice.now)
            guard delay > 0 else { return }
            do {
                try await Task.sleep(for: .seconds(delay))
                if AttendanceKind.noShow.canRecord(for: appointment.time, at: practice.now) { setupRetry += 1 }
            } catch {}
        }
        .task(id: request) { await loadPreview(request) }
        .onChange(of: accessIsAvailable) { _, available in
            guard !available else { return }
            session = nil
            choice = nil
            preview = nil
            previewChoice = nil
            error = nil
            showingSaveError = false
            showingBillingReview = false
        }
        .sheet(isPresented: $showingBillingReview, onDismiss: reloadAfterBilling) {
            BillingPolicyConflictReview(store: practice.store, reader: practice.reader, client: appointment.client, visit: appointment,
                                        writesEnabled: { writesEnabled() && accessIsAvailable }, onResolved: didSave)
        }
        .alert("Couldn’t save attendance", isPresented: $showingSaveError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    @ViewBuilder
    private var attendanceForm: some View {
        Section {
            Text(appointment.displayName).font(.headline)
            Text(appointment.time.start.formatted(
                Date.FormatStyle(calendar: practice.calendar, timeZone: practice.calendar.timeZone)
                    .weekday(.wide).month().day().year().hour().minute()
            ))
            .foregroundStyle(.secondary)
        }
        if let session, !choices.isEmpty {
            outcomeSection(session)
        } else if error == nil {
            ProgressView("Opening attendance")
        }
        if let error {
            Section {
                Text(error).foregroundStyle(.red)
                if hasBillingConflict {
                    Button("Review Billing Conflict…") { showingBillingReview = true }
                } else if session == nil && !stale {
                    Button("Try Again") { setupRetry += 1 }
                } else if preview == nil && !stale {
                    Button("Try Again") { Task { await loadPreview(request) } }
                }
            }
        }
    }

    private func outcomeSection(_ session: Session) -> some View {
        Section {
            if wrapsTrialTitle {
                outcomePicker(session).pickerStyle(.inline)
            } else {
                outcomePicker(session)
            }
            if choice == .noShow && session.allowsNoShowCharge {
                Toggle("Charge for the missed visit", isOn: $chargeMissedVisit)
            }
            if let preview, previewChoice == request {
                if tracksPayments || preview.balanceChangeInQuarterUnits != 0 {
                    Label(effect(of: preview), systemImage: "checkmark.circle")
                        .accessibilityIdentifier("attendance-effect")
                }
            } else if choice != nil && error == nil {
                ProgressView(tracksPayments ? "Checking sessions" : "Checking attendance")
            }
        } footer: {
            if let previous = session.review.decision {
                if previous.kind.isCancellation {
                    Text("Cancellation recorded")
                } else {
                    Text(previous.kind == .attended ? "Recorded as attended" : "Recorded as no-show")
                }
            }
        }
    }

    private func outcomePicker(_ session: Session) -> some View {
        Picker("Outcome", selection: $choice) {
            Text("Choose an outcome").tag(nil as Outcome?)
            ForEach(choices, id: \.self) { outcome in
                Text(session.review.hasActiveCancellation ? "Clear cancellation outcome" :
                    (trialAccess?.includesFirstSoloPrepaidAttendance == false && outcome == .attended ? "Attended (No Charge)" : outcome.rawValue))
                    .tag(Optional(outcome))
            }
        }
        .accessibilityIdentifier("attendance.outcome")
    }

    private func prepare() async {
        guard accessIsAvailable else { return }
        error = nil
        hasBillingConflict = false
        let appointment = appointment
        let binding = trialAccess?.binding
        let includesPaid = trialAccess?.includesFirstSoloPrepaidAttendance == true
        let allowsOrdinaryNoShow = allowsOrdinaryNoShow
        do {
            try trialAccess?.verify()
            let initial = try await practice.reader.read { store in
                guard appointment.group == nil,
                      let booking = try store.bookingStates().first(where: { $0.id == appointment.id }),
                      booking.time == appointment.time, booking.canEdit, booking.overlappingBookingIDs.isEmpty
                else { throw AttendanceError.appointmentNotEligible }
                let review = try store.attendanceReview(appointmentID: appointment.id)
                guard !review.hasLedgerConflict, !review.hasPendingOutcome
                else { throw AttendanceError.outcomeNeedsReview }
                if let binding {
                    let choices = SoloAttendanceTrialAccess.recordChoices(for: appointment.id, in: store, binding: binding,
                        includesFirstSoloPrepaidAttendance: includesPaid, allowsOrdinaryNoShow: allowsOrdinaryNoShow)
                    guard review.headIDs.isEmpty, !choices.isEmpty else { throw AttendanceError.appointmentNotEligible }
                    let allowsCharge = allowsOrdinaryNoShow && (try? store.practiceBilling().permitsCharge(for: .noShow)) == true
                    return Session(bookingHeads: booking.headIDs, review: review, allowsNoShowCharge: allowsCharge,
                                   trialChoices: choices.map { $0 == .attended ? .attended : .noShow })
                }
                if review.decision == nil {
                    let roster = try store.groupAttendanceSession(for: appointment)
                    guard roster.review?.blocksBookingEdit != true,
                          roster.scheduledDropIns.isEmpty, roster.plannedAway.isEmpty
                    else { throw AttendanceError.attendeesNeedReview }
                }
                let allowsCharge = try store.tracksPayments() && store.practiceBilling().permitsCharge(for: .noShow)
                return Session(bookingHeads: booking.headIDs, review: review, allowsNoShowCharge: allowsCharge,
                               trialChoices: nil)
            }
            guard !Task.isCancelled, accessIsAvailable else { return }
            session = initial
            if trialAccess != nil { stale = false }
        } catch {
            guard !Task.isCancelled, accessIsAvailable else { return }
            stale = requiresReopening(error)
            presentError(error)
        }
    }

    private func loadPreview(_ request: PreviewRequest) async {
        guard accessIsAvailable, let session, request.choice != nil else {
            preview = nil
            previewChoice = nil
            return
        }
        guard !stale else { return }
        error = nil
        hasBillingConflict = false
        preview = nil
        previewChoice = nil
        operationID = UUID()
        let appointmentID = appointment.id
        let binding = trialAccess?.binding
        let includesPaid = trialAccess?.includesFirstSoloPrepaidAttendance == true
        let allowsOrdinaryNoShow = allowsOrdinaryNoShow
        do {
            let change = try await practice.reader.read { store in
                if session.review.decision != nil {
                    return try store.previewAttendanceCorrection(appointmentID: appointmentID,
                        expectedHeads: session.review.headIDs, replacement: request.input)
                }
                guard let input = request.input else { throw AttendanceError.invalidEntry }
                return try store.previewAttendance(input, appointmentID: appointmentID, soloAttendanceTrialBinding: binding,
                    includesFirstSoloPrepaidAttendance: includesPaid, allowsOrdinaryNoShow: allowsOrdinaryNoShow)
            }
            guard !Task.isCancelled, accessIsAvailable, request == self.request else { return }
            preview = change
            previewChoice = request
        } catch {
            guard !Task.isCancelled, accessIsAvailable, request == self.request else { return }
            presentError(error)
            stale = requiresReopening(error)
        }
    }

    private func effect(of impact: AttendanceImpact) -> String {
        if impact.proposed?.packagePayment == .needsPayment { return "Payment will be due." }
        let change = impact.balanceChangeInQuarterUnits
        if change == 0 { return "Session balance stays the same." }
        let count = phoneSessionCount(abs(change))
        let units = abs(change) == 4 ? "\(count) session" : "\(count) sessions"
        return change > 0 ? "Returns \(units)." : "Uses \(units)."
    }

    private func save() {
        let request = request
        guard accessIsAvailable, let session, let preview, previewChoice == request, !saving, !stale else { return }
        saving = true
        do {
            try trialAccess?.verify()
            if session.review.decision != nil {
                let note = if session.review.hasActiveCancellation {
                    "Cleared the cancellation outcome"
                } else {
                    request.choice == .clear ? "Cleared attendance" : "Changed attendance to attended"
                }
                try practice.store.correctAttendance(appointmentID: appointment.id, expectedHeads: session.review.headIDs,
                    replacement: request.input, note: note, expectedBookingHeads: session.bookingHeads,
                    expectedImpact: preview, id: operationID)
            } else if let input = request.input, let decision = preview.proposed {
                try practice.store.recordAttendance(input, appointmentID: appointment.id,
                    expectedBookingHeads: session.bookingHeads, expectedDecision: decision,
                    soloAttendanceTrialBinding: trialAccess?.binding,
                    includesFirstSoloPrepaidAttendance: trialAccess?.includesFirstSoloPrepaidAttendance == true,
                    allowsOrdinaryNoShow: allowsOrdinaryNoShow, id: operationID)
            } else {
                throw AttendanceError.invalidEntry
            }
            didSave()
            dismiss()
        } catch {
            saving = false
            stale = requiresReopening(error)
            presentError(error)
            showingSaveError = !hasBillingConflict
        }
    }

    private func presentError(_ error: Error) {
        let store = practice.store
        hasBillingConflict = error as? AttendanceError == .billingTermsNeedReview &&
            ((try? store.billingPolicyFieldReviews().isEmpty) == false ||
             (try? store.billingPolicyFieldReviews(clientID: appointment.client.id).isEmpty) == false)
        self.error = attendanceMessage(error)
    }

    private func reloadAfterBilling() {
        choice = nil
        preview = nil
        previewChoice = nil
        setupRetry += 1
    }

    private func requiresReopening(_ error: Error) -> Bool {
        if error is BookingError || error is PracticeRevisionConflict { return true }
        switch error as? AttendanceError {
        case .appointmentNotEligible, .outcomeChanged, .outcomeNeedsReview, .attendeesNeedReview: return true
        default: return false
        }
    }

    private func attendanceMessage(_ error: Error) -> String {
        if let conflict = error as? PracticeRevisionConflict { return conflict.localizedDescription }
        if error is BookingError { return "The visit changed. Open attendance again from the calendar." }
        if error is PracticeSyncError { return "Attendance is unavailable. Open it again from the calendar." }
        switch error as? AttendanceError {
        case .appointmentNotEligible: return "You can record attendance from 15 minutes before the start once scheduling conflicts are resolved."
        case .noShowBeforeStart: return "You can record a no-show once the visit starts."
        case .outcomeChanged: return "Attendance or available sessions changed. Open attendance again to review them."
        case .outcomeNeedsReview: return "Review the existing attendance or cancellation outcome on your Mac."
        case .attendeesNeedReview: return "Review the planned attendees on your Mac before recording attendance."
        case .billingTermsNeedReview: return "Review the billing settings before recording attendance."
        default: return "Try again."
        }
    }
}
