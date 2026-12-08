import SlotItDomain
import SlotItStore
import SwiftUI

struct AttendanceMoveTrialAccess: Sendable {
    let isAvailable: @MainActor @Sendable () -> Bool
    let includesScopedReview: Bool
    let keepOutcome: @MainActor @Sendable (AttendanceMoveReview, UUID) throws -> Void
    let clearOutcome: @MainActor @Sendable (AttendanceMoveReview, UUID) throws -> Void
    let settleGroupOutcome: @MainActor @Sendable (GroupAttendanceMoveReview, Bool, UUID) throws -> Void
    let settleTerminalClear: @MainActor @Sendable (TerminalAttendanceClearReview, UUID) throws -> Void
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
    let reader: PracticeReader
    let access: AttendanceMoveTrialAccess
    let dataRevision: Int
    let onKept: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicType
    @Environment(\.locale) private var locale
    @State private var state = LoadState.checking
    @State private var message: String?
    @State private var attempt = 0
    @State private var keepID = UUID()
    @State private var clearID = UUID()
    @State private var confirmingClear = false

    private enum LoadState {
        case checking, noReview, failed
        case compared(Comparison)
    }

    private enum Comparison: Sendable {
        case solo(AttendanceMoveReview, canClear: Bool)
        case group(GroupAttendanceMoveReview)
        case terminalClear(TerminalAttendanceClearReview)

        var canClear: Bool {
            switch self {
            case .solo(_, let clear): clear
            case .group(let review): !review.attendanceAlreadyCleared
            case .terminalClear: false
            }
        }

        var keepTitle: String {
            switch self {
            case .terminalClear: "Keep Attendance Cleared"
            case .group(let review) where review.attendanceAlreadyCleared: "Keep Attendance Cleared"
            default: "Keep Outcome"
            }
        }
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
        .onChange(of: dataRevision) { reload() }
        .confirmationDialog("Clear attendance?", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("Clear Attendance", role: .destructive) { save(keepingAttendance: false) }
            Button("Cancel", role: .cancel) {}
        } message: {
            if case .compared(.solo(let review, _)) = state, review.recordedAttendance.quarterUnits > 0 {
                Text("The recorded session charge returns to the original balance.")
            } else if case .compared(.group(let review)) = state {
                let decision = review.recordedDecision
                if decision.purchaseID != nil || decision.attendeePayments.values.contains(where: { $0.purchaseID != nil }) {
                    Text("The prepaid sessions return to the balances that paid for the visit.")
                }
            }
        }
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
                    switch review {
                    case .solo(let solo, _): comparison(solo)
                    case .group(let group): groupComparison(group)
                    case .terminalClear(let terminal): terminalComparison(terminal)
                    }
                }
            } else {
                Text("Reopen the development workspace to review this visit.")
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

    private func groupComparison(_ review: GroupAttendanceMoveReview) -> some View {
        let outcome = review.recordedDecision
        let count = (outcome.purchaseID == nil ? 0 : 1) + outcome.attendeePayments.values.filter { $0.purchaseID != nil }.count
        return VStack(alignment: .leading, spacing: 16) {
            detail("New booked time", timeLabel(review.bookingTime))
            detail("Scheduled when recorded", timeLabel(review.recordedTime))
            if review.attendanceAlreadyCleared {
                detail("Recorded outcome", "Attendance cleared")
            } else {
                detail("Recorded attendance", outcome.headcount == 1 ? "1 person" : "\(outcome.headcount) people")
                if count > 0 {
                    detail("Sessions charged", "\(count)")
                }
                if let quote = outcome.upgrade?.quote {
                    detail("Upgrade payment", quote.currency.amount(quote.charge)
                        .formatted(.currency(code: quote.currency.code).locale(locale)))
                } else if case .open = outcome.overage {
                    detail("Payment", "Additional payment due")
                } else if outcome.needsPayment || !outcome.attendeesNeedingPayment.isEmpty {
                    detail("Payment", "Payment due")
                }
            }
        }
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

    private func terminalComparison(_ review: TerminalAttendanceClearReview) -> some View {
        let clearedTimes = review.clears.values.map(\.reviewedBookingTime).sorted { $0.start < $1.start }
        return VStack(alignment: .leading, spacing: 16) {
            detail("New booked time", timeLabel(review.bookingTime))
            detail("Attendance cleared for", clearedTimes.map(timeLabel).formatted(.list(type: .and)))
        }
    }

    private func actions(available: Bool) -> some View {
        let compared: Bool
        let canClear: Bool
        let keepTitle: String
        if case .compared(let review) = state {
            compared = true
            canClear = review.canClear
            keepTitle = review.keepTitle
        } else {
            compared = false
            canClear = false
            keepTitle = "Keep Outcome"
        }
        let layout = dynamicType.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 8))
            : AnyLayout(HStackLayout(spacing: 12))
        return layout {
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
            if canClear {
                Button(role: .destructive) { confirmingClear = true } label: {
                    Text("Clear Attendance…")
                        .fixedSize(horizontal: false, vertical: true)
                }
                .buttonStyle(.bordered)
                .disabled(!available)
                .accessibilityIdentifier("clear-attendance-move")
            }
            Button { save(keepingAttendance: true) } label: {
                Text(keepTitle)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!available || !compared)
            .accessibilityLabel(keepTitle)
            .accessibilityIdentifier("keep-attendance-move")
        }
        .frame(maxWidth: .infinity)
    }

    private func reload(message: String? = nil) {
        self.message = message
        state = .checking
        keepID = UUID()
        clearID = UUID()
        attempt += 1
    }

    private func load() async {
        guard access.isAvailable() else { return }
        let id = appointment.id
        let currentAttempt = attempt
        let includesScopedReview = access.includesScopedReview
        do {
            let result = try await reader.read { store -> Comparison? in
                if let group = try store.groupAttendanceMoveReview(appointmentID: id) { return .group(group) }
                if let terminal = try store.terminalAttendanceClearReview(appointmentID: id), terminal.canSettle {
                    return .terminalClear(terminal)
                }
                guard let review = try store.attendanceMoveReview(appointmentID: id) else { return nil }
                let canClear = try store.canSettleAttendanceAfterMove(review)
                return canClear || includesScopedReview ? .solo(review, canClear: canClear) : nil
            }
            guard !Task.isCancelled, currentAttempt == attempt, access.isAvailable() else { return }
            state = result.map(LoadState.compared) ?? .noReview
        } catch ScheduleError.appointmentUnavailable, AttendanceError.appointmentNotEligible {
            guard !Task.isCancelled, currentAttempt == attempt, access.isAvailable() else { return }
            state = .noReview
        } catch {
            guard !Task.isCancelled, currentAttempt == attempt, access.isAvailable() else { return }
            state = .failed
        }
    }

    private func save(keepingAttendance: Bool) {
        guard access.isAvailable(), case .compared(let review) = state,
              keepingAttendance || review.canClear else { return }
        do {
            switch review {
            case .group(let group):
                try access.settleGroupOutcome(group, keepingAttendance && !group.attendanceAlreadyCleared,
                                              keepingAttendance ? keepID : clearID)
            case .solo(let solo, _):
                if keepingAttendance { try access.keepOutcome(solo, keepID) }
                else { try access.clearOutcome(solo, clearID) }
            case .terminalClear(let terminal):
                try access.settleTerminalClear(terminal, keepID)
            }
            onKept()
            dismiss()
        } catch AttendanceError.outcomeChanged {
            reload(message: "The visit or outcome changed. Review the latest details before saving.")
        } catch ScheduleError.appointmentUnavailable, AttendanceError.appointmentNotEligible {
            reload(message: "The visit changed. Review the latest details.")
        } catch PracticeSyncError.headChanged {
            reload(message: "Let this visit sync and check the latest details before saving.")
        } catch {
            message = "Couldn’t save this choice. Try again."
        }
    }

    nonisolated static func affectedVisits(_ ids: Set<UUID>, includesScopedReview: Bool,
                                          in store: PracticeStore) throws -> Set<UUID> {
        try ids.filter { id in
            do {
                if try store.groupAttendanceMoveReview(appointmentID: id) != nil { return true }
                if try store.terminalAttendanceClearReview(appointmentID: id)?.canSettle == true { return true }
                guard let review = try store.attendanceMoveReview(appointmentID: id) else { return false }
                return try includesScopedReview || store.canSettleAttendanceAfterMove(review)
            } catch ScheduleError.appointmentUnavailable, AttendanceError.appointmentNotEligible {
                return false
            }
        }
    }
}
