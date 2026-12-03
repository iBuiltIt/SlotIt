import SlotItDomain
import SlotItStore
import SwiftUI

struct PhoneSoloAttendanceEditor: View {
    let practice: PhonePractice
    let appointment: Appointment
    let didSave: () -> Void

    @Environment(\.dismiss) private var dismiss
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

    enum Outcome: String, Hashable {
        case attended = "Attended"
        case noShow = "No-show"
        case clear = "Clear attendance"
    }

    private struct Session: Sendable {
        let bookingHeads: Set<UUID>
        let review: AttendanceReview
        let allowsNoShowCharge: Bool

        var choices: [Outcome] {
            switch review.decision?.kind {
            case nil: [.attended, .noShow]
            case .attended: [.clear]
            case .noShow: [.attended, .clear]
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

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(appointment.displayName).font(.headline)
                    Text(appointment.time.start.formatted(
                        Date.FormatStyle(calendar: practice.calendar, timeZone: practice.calendar.timeZone)
                            .weekday(.wide).month().day().year().hour().minute()
                    ))
                    .foregroundStyle(.secondary)
                }
                if let session, !session.choices.isEmpty {
                    outcomeSection(session)
                } else if error == nil {
                    ProgressView("Opening attendance")
                }
                if let error {
                    Section {
                        Text(error).foregroundStyle(.red)
                        if session == nil && !stale {
                            Button("Try Again") { setupRetry += 1 }
                        } else if preview == nil && !stale {
                            Button("Try Again") { Task { await loadPreview(request) } }
                        }
                    }
                }
            }
            .navigationTitle(session?.review.decision == nil ? "Record Attendance" : "Edit Attendance")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .keyboardShortcut("s", modifiers: .command)
                        .disabled(saving || stale || previewChoice != request || preview == nil)
                        .accessibilityIdentifier("save-attendance")
                }
            }
        }
        .interactiveDismissDisabled(saving)
        .task(id: setupRetry) { await prepare() }
        .task(id: request) { await loadPreview(request) }
        .alert("Couldn’t save attendance", isPresented: $showingSaveError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    private func outcomeSection(_ session: Session) -> some View {
        Section {
            Picker("Outcome", selection: $choice) {
                Text("Choose an outcome").tag(nil as Outcome?)
                ForEach(session.choices, id: \.self) { outcome in
                    Text(outcome.rawValue).tag(Optional(outcome))
                }
            }
            .accessibilityIdentifier("attendance.outcome")
            if choice == .noShow && session.allowsNoShowCharge {
                Toggle("Charge for the missed visit", isOn: $chargeMissedVisit)
            }
            if let preview, previewChoice == request {
                Label(effect(of: preview), systemImage: "checkmark.circle")
                    .accessibilityIdentifier("attendance-effect")
            } else if choice != nil && error == nil {
                ProgressView("Checking sessions")
            }
        } footer: {
            if let previous = session.review.decision {
                Text(previous.kind == .attended ? "Recorded as attended" : "Recorded as no-show")
            }
        }
    }

    private func prepare() async {
        error = nil
        let appointment = appointment
        do {
            let initial = try await practice.reader.read { store in
                guard appointment.group == nil,
                      let booking = try store.bookingStates().first(where: { $0.id == appointment.id }),
                      booking.time == appointment.time, booking.canEdit, booking.overlappingBookingIDs.isEmpty
                else { throw AttendanceError.appointmentNotEligible }
                let review = try store.attendanceReview(appointmentID: appointment.id)
                guard !review.hasLedgerConflict, !review.hasPendingOutcome, !review.hasActiveCancellation
                else { throw AttendanceError.outcomeNeedsReview }
                if review.decision == nil {
                    let roster = try store.groupAttendanceSession(for: appointment)
                    guard roster.review?.blocksBookingEdit != true,
                          roster.scheduledDropIns.isEmpty, roster.plannedAway.isEmpty
                    else { throw AttendanceError.attendeesNeedReview }
                }
                return Session(bookingHeads: booking.headIDs, review: review,
                               allowsNoShowCharge: try store.practiceBilling().permitsCharge(for: .noShow))
            }
            guard !Task.isCancelled else { return }
            session = initial
        } catch {
            guard !Task.isCancelled else { return }
            stale = requiresReopening(error)
            self.error = attendanceMessage(error)
        }
    }

    private func loadPreview(_ request: PreviewRequest) async {
        guard let session, request.choice != nil else {
            preview = nil
            previewChoice = nil
            return
        }
        guard !stale else { return }
        error = nil
        preview = nil
        previewChoice = nil
        operationID = UUID()
        let appointmentID = appointment.id
        do {
            let change = try await practice.reader.read { store in
                if session.review.decision != nil {
                    return try store.previewAttendanceCorrection(appointmentID: appointmentID,
                        expectedHeads: session.review.headIDs, replacement: request.input)
                }
                guard let input = request.input else { throw AttendanceError.invalidEntry }
                return try store.previewAttendance(input, appointmentID: appointmentID)
            }
            guard !Task.isCancelled, request == self.request else { return }
            preview = change
            previewChoice = request
        } catch {
            guard !Task.isCancelled, request == self.request else { return }
            self.error = attendanceMessage(error)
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
        guard let session, let preview, previewChoice == request, !saving, !stale else { return }
        saving = true
        do {
            if session.review.decision != nil {
                let note = request.choice == .clear ? "Cleared attendance" : "Changed attendance to attended"
                try practice.store.correctAttendance(appointmentID: appointment.id, expectedHeads: session.review.headIDs,
                    replacement: request.input, note: note, expectedBookingHeads: session.bookingHeads,
                    expectedImpact: preview, id: operationID)
            } else if let input = request.input, let decision = preview.proposed {
                try practice.store.recordAttendance(input, appointmentID: appointment.id,
                    expectedBookingHeads: session.bookingHeads, expectedDecision: decision, id: operationID)
            } else {
                throw AttendanceError.invalidEntry
            }
            didSave()
            dismiss()
        } catch {
            saving = false
            stale = requiresReopening(error)
            self.error = attendanceMessage(error)
            showingSaveError = true
        }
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
        switch error as? AttendanceError {
        case .appointmentNotEligible: return "Record attendance after the visit ends and any scheduling conflict is resolved."
        case .outcomeChanged: return "Attendance or available sessions changed. Open attendance again to review them."
        case .outcomeNeedsReview: return "Review the existing attendance or cancellation outcome on your Mac."
        case .attendeesNeedReview: return "Review the planned attendees on your Mac before recording attendance."
        case .billingTermsNeedReview: return "Review the billing settings before recording attendance."
        default: return "Try again."
        }
    }
}
