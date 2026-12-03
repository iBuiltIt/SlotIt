import SlotItDomain
import SlotItStore
import SwiftUI

struct BookingOverlapActionReview: View {
    struct Request: Identifiable {
        enum Intent {
            case move, cancel
        }

        let id = UUID()
        let booking: OverlappingBookingReview.Booking
        let review: OverlappingBookingReview
        let intent: Intent
    }

    let store: PracticeStore
    let reader: PracticeReader
    let action: Request
    let writesEnabled: () -> Bool
    let didResolve: () -> Void
    let didBecomeStale: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @FocusState private var reasonFocused: Bool
    @State private var reason = ""
    @State private var date: Date
    @State private var preview: OverlappingBookingMovePreview?
    @State private var selectedTime: AppointmentTime?
    @State private var acceptingSameDay = false
    @State private var checking = false
    @State private var stale = false
    @State private var saving = false
    @State private var message: String?

    init(store: PracticeStore, reader: PracticeReader, action: Request, writesEnabled: @escaping () -> Bool = { true },
         didResolve: @escaping () -> Void, didBecomeStale: @escaping () -> Void) {
        self.store = store
        self.reader = reader
        self.action = action
        self.writesEnabled = writesEnabled
        self.didResolve = didResolve
        self.didBecomeStale = didBecomeStale
        _date = State(initialValue: action.booking.state.time?.start ?? .now)
    }

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = store.timeZone
        return calendar
    }

    private var destination: AppointmentTime? {
        guard let original = action.booking.state.time else { return nil }
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        guard let hour = parts.hour, let minute = parts.minute else { return nil }
        return try? AppointmentTime(day: date, minuteOfDay: hour * 60 + minute, zone: calendar.timeZone,
                                    duration: original.duration)
    }

    private var canSave: Bool {
        guard writesEnabled(), !stale, !saving, !checking else { return false }
        switch action.intent {
        case .cancel:
            return !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .move:
            guard let preview, destination == selectedTime else { return false }
            return preview.otherVisits.isEmpty || acceptingSameDay
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                if !writesEnabled() {
                    Text("Edits are paused while SlotIt checks this practice.")
                        .accessibilityIdentifier("booking-overlap.writes-paused")
                }
                Section {
                    Text(action.booking.displayName).font(.headline)
                    if let time = action.booking.state.time {
                        LabeledContent("Booked time", value: conflictTimeLabel(time, locale: locale))
                    }
                    if action.booking.state.phase == .confirmed { Text("Time locked").foregroundStyle(.secondary) }
                }
                switch action.intent {
                case .move:
                    moveFields
                case .cancel:
                    Section {
                        TextField("Reason", text: $reason, axis: .vertical)
                            .focused($reasonFocused)
                            .accessibilityIdentifier("cancel-overlap-reason")
                        Text("Cancelling frees this visit’s time. Any other overlaps still need review.")
                            .foregroundStyle(.secondary)
                    }
                    .disabled(stale || !writesEnabled())
                }
                if let message { Text(message).foregroundStyle(.secondary) }
            }
            .formStyle(.grouped)
            .navigationTitle(action.intent == .move ? "Move Visit" : "Cancel Visit")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(stale ? "Close" : "Back") { dismiss() }.keyboardShortcut(.cancelAction)
                        .disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(action.intent == .move ? "Save Move" : "Cancel Visit",
                           role: action.intent == .cancel ? .destructive : nil, action: save)
                        .disabled(!canSave)
                        .accessibilityIdentifier("save-overlap-resolution")
                }
            }
        }
        .conflictSheetSize()
        .interactiveDismissDisabled(saving)
        .onChange(of: destination) { _, _ in
            preview = nil
            selectedTime = nil
            acceptingSameDay = false
            if !stale { message = nil }
        }
        .onChange(of: writesEnabled()) {
            if !writesEnabled() { reasonFocused = false }
        }
    }

    @ViewBuilder
    private var moveFields: some View {
        Section("New Time") {
            DatePicker("Date and time", selection: $date, displayedComponents: [.date, .hourAndMinute])
                .environment(\.calendar, calendar)
                .environment(\.timeZone, calendar.timeZone)
                .accessibilityIdentifier("change-overlapping-visit-time")
            Button("Review New Time") { Task { await reviewMove() } }
                .disabled(checking || destination == nil || destination == action.booking.state.time)
            if checking { ProgressView("Checking the new time") }
        }
        .disabled(stale || saving || !writesEnabled())
        if let preview, destination == selectedTime {
            Section("Move Review") {
                LabeledContent("Move to", value: conflictTimeLabel(preview.appointment.time, locale: locale))
                if !preview.otherVisits.isEmpty {
                    Text("There are other standing visits on this date.")
                    ForEach(preview.otherVisits) { visit in
                        LabeledContent(visit.name, value: conflictTimeLabel(visit.time, locale: locale))
                    }
                    Toggle("Keep those visits too", isOn: $acceptingSameDay)
                }
            }
            .disabled(stale || saving || !writesEnabled())
        }
    }

    private func reviewMove() async {
        guard writesEnabled(), !checking, !stale, let destination else { return }
        checking = true
        defer { checking = false }
        let selection = action
        do {
            let current = try await reader.read { reader in
                try reader.previewOverlappingBookingMove(appointmentID: selection.booking.id, to: destination,
                                                          in: selection.review)
            }
            guard !Task.isCancelled, destination == self.destination else { return }
            preview = current
            selectedTime = destination
            acceptingSameDay = false
            message = nil
        } catch {
            guard !Task.isCancelled, destination == self.destination else { return }
            fail(error)
        }
    }

    private func save() {
        guard canSave else { return }
        saving = true
        do {
            switch action.intent {
            case .cancel:
                try store.resolveOverlappingBookingCancellation(appointmentID: action.booking.id, reason: reason,
                                                                  in: action.review)
            case .move:
                guard let preview else {
                    saving = false
                    return
                }
                _ = try store.resolveOverlappingBookingMove(preview, acceptingSameDayVisits: acceptingSameDay)
            }
            didResolve()
            dismiss()
        } catch {
            saving = false
            fail(error)
        }
    }

    private func fail(_ error: Error) {
        if conflictReviewIsStale(error) {
            stale = true
            message = "The overlapping visits changed. Close this sheet and review the latest holds."
            didBecomeStale()
        } else {
            message = conflictReviewError(error)
        }
        preview = nil
        selectedTime = nil
    }
}
