import SlotItDomain
import SlotItStore
import SwiftUI

struct AttendanceMoveTrialAccess: Sendable {
    let allowsKeepingOutcome: Bool
    let isAvailable: @MainActor @Sendable () -> Bool
}

private struct AttendanceMoveTrialAccessKey: EnvironmentKey {
    static let defaultValue: AttendanceMoveTrialAccess? = nil
}

extension EnvironmentValues {
    var attendanceMoveTrialAccess: AttendanceMoveTrialAccess? {
        get { self[AttendanceMoveTrialAccessKey.self] }
        set { self[AttendanceMoveTrialAccessKey.self] = newValue }
    }
}

struct AttendanceMoveConflictReview: View {
    let appointment: Appointment
    let store: PracticeStore
    let reader: PracticeReader
    let access: AttendanceMoveTrialAccess
    let onKept: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicType
    @Environment(\.locale) private var locale
    @State private var state = LoadState.checking
    @State private var message: String?
    @State private var attempt = 0
    @State private var saveID = UUID()

    private enum LoadState {
        case checking, noReview, failed
        case compared(AttendanceMoveReview)
    }

    var body: some View {
        let available = access.isAvailable()
        VStack(spacing: 0) {
            ScrollView {
                details(available: available)
            }
            .accessibilityIdentifier("attendance-move-details")
            actions(available: available)
                .padding()
                .background(.regularMaterial)
        }
        .conflictSheetSize()
        .environment(\.isEnabled, true)
        .privacySensitive()
        .task(id: attempt) { await load() }
        .onChange(of: available) { reload() }
    }

    private func details(available: Bool) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Review Moved Visit")
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
            if let message {
                Text(message)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("attendance-move-message")
            }
            if available {
                switch state {
                case .checking:
                    ProgressView("Checking this visit…")
                case .noReview:
                    Text("The latest records no longer need this review.")
                case .failed:
                    Text("Couldn’t check the latest visit records.")
                    Button("Try Again") { reload() }
                case .compared(let review):
                    Text(appointment.displayName).font(.headline)
                    comparison(review)
                }
            } else {
                Text("Reopen the development practice to review this visit.")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
    }

    private func comparison(_ review: AttendanceMoveReview) -> some View {
        let outcome = review.recordedAttendance
        return VStack(alignment: .leading, spacing: 16) {
            detail("New booked time", timeLabel(review.bookingTime))
            detail("Recorded outcome", outcome.kind == .noShow ? "No-show" : "Attended")
            detail("Scheduled when recorded", timeLabel(outcome.scheduled))
            if let actual = outcome.actual, actual != outcome.scheduled {
                detail("Actual visit time", timeLabel(actual))
            }
            if outcome.quarterUnits > 0 {
                let amount = (Decimal(outcome.quarterUnits) / 4).formatted(.number.locale(locale))
                detail("Recorded charge", outcome.quarterUnits == 4 ? "1 session" : "\(amount) sessions")
            }
            Text("Keeping the outcome preserves the recorded attendance and the new booked time.")
                .foregroundStyle(.secondary)
        }
    }

    private func detail(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.headline)
            Text(value)
        }
        .accessibilityElement(children: .combine)
    }

    private func timeLabel(_ time: AppointmentTime) -> String {
        let dateTime = Date.FormatStyle(locale: locale, timeZone: time.zone)
            .weekday(.wide).month(.wide).day().year().hour().minute().timeZone(.specificName(.short))
        let clock = Date.FormatStyle(locale: locale, timeZone: time.zone).hour().minute().timeZone(.specificName(.short))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = time.zone
        let endLabel = time.end.formatted(calendar.isDate(time.start, inSameDayAs: time.end) ? clock : dateTime)
        return "\(time.start.formatted(dateTime)) – \(endLabel)"
    }

    private func actions(available: Bool) -> some View {
        let compared: Bool
        if case .compared = state { compared = true } else { compared = false }
        return HStack(spacing: 12) {
            Button {
                dismiss()
            } label: {
                if dynamicType.isAccessibilitySize {
                    Image(systemName: "xmark").accessibilityLabel("Close")
                } else {
                    Text("Close")
                }
            }
            .buttonStyle(.bordered)
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier("close-attendance-move")
            if access.allowsKeepingOutcome {
                Button { keep() } label: {
                    Text(dynamicType.isAccessibilitySize ? "Keep" : "Keep Outcome")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!available || !compared)
                .accessibilityLabel("Keep Outcome")
                .accessibilityIdentifier("keep-attendance-move")
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func reload(message: String? = nil) {
        self.message = message
        state = .checking
        saveID = UUID()
        attempt += 1
    }

    private func load() async {
        guard access.isAvailable() else { return }
        let id = appointment.id
        let currentAttempt = attempt
        do {
            let review = try await reader.read { try $0.attendanceMoveReview(appointmentID: id) }
            guard !Task.isCancelled, currentAttempt == attempt, access.isAvailable() else { return }
            state = review.map(LoadState.compared) ?? .noReview
        } catch ScheduleError.appointmentUnavailable, AttendanceError.appointmentNotEligible {
            guard !Task.isCancelled, currentAttempt == attempt, access.isAvailable() else { return }
            state = .noReview
        } catch {
            guard !Task.isCancelled, currentAttempt == attempt, access.isAvailable() else { return }
            state = .failed
        }
    }

    private func keep() {
        guard access.allowsKeepingOutcome, access.isAvailable(), case .compared(let review) = state else { return }
        do {
            try store.keepRecordedAttendanceAfterMove(review, id: saveID)
            onKept()
            dismiss()
        } catch AttendanceError.outcomeChanged {
            reload(message: "The visit or outcome changed. Review the latest details before keeping it.")
        } catch ScheduleError.appointmentUnavailable, AttendanceError.appointmentNotEligible {
            reload(message: "The visit changed. Review the latest details.")
        } catch PracticeSyncError.headChanged {
            reload(message: "Practice access changed. Check the latest details before keeping the outcome.")
        } catch {
            message = "Couldn’t keep this outcome. Try again."
        }
    }

    nonisolated static func affectedVisits(_ ids: Set<UUID>, in store: PracticeStore) throws -> Set<UUID> {
        try ids.filter { id in
            do {
                return try store.attendanceMoveReview(appointmentID: id) != nil
            } catch ScheduleError.appointmentUnavailable, AttendanceError.appointmentNotEligible {
                return false
            }
        }
    }
}
