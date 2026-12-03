import SlotItDomain
import SlotItStore
import SwiftUI

struct PhoneStandingEndReview: View {
    let practice: PhonePractice
    let visit: StandingVisit
    var entireSeries = false
    let onSave: (PhoneStandingChange) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var preview: StandingDeletionPreview?
    @State private var error: String?
    @State private var reload = 0
    @State private var saving = false
    @State private var saved = false
    @State private var operationID = UUID()

    var body: some View {
        NavigationStack {
            List {
                if let preview {
                    details(preview)
                } else if error == nil {
                    ProgressView("Reviewing the schedule…")
                }
                if let error {
                    Section {
                        Text(error).accessibilityIdentifier("standing.end.error")
                        Button("Review Again") { reload += 1 }
                    }
                }
            }
            .navigationTitle(entireSeries ? "End Repeating Schedule" : "End This and Future Repeats")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("End Repeats", role: .destructive) { save() }
                        .disabled(preview?.canDelete != true || saving || saved)
                        .accessibilityIdentifier("standing.end.save")
                }
            }
            .task(id: reload) { await load() }
        }
    }

    @ViewBuilder
    private func details(_ preview: StandingDeletionPreview) -> some View {
        Section {
            Text(visit.slot.displayName).font(.headline)
            if preview.keepsEarlierRepeats {
                LabeledContent("Ends from", value: cutoffLabel(preview.effectiveDate))
                Text("Earlier repeats stay on the calendar.")
            }
            if preview.cancelledIDs.isEmpty {
                Text("No booked visits will be cancelled.")
            } else {
                Text("Booked visits listed below will be cancelled without a charge.")
            }
            if !preview.canDelete {
                Text("Review competing edits before ending this schedule.")
            }
        }
        if !preview.visits.isEmpty {
            Section("Booked Visits") {
                ForEach(preview.visits) { item in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.times.map(PhoneStandingFormatting.dateTime).joined(separator: "\n"))
                        Text(disposition(item)).foregroundStyle(.secondary)
                        if item.isConfirmed { Text("Time locked").foregroundStyle(.secondary) }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    private func disposition(_ item: StandingDeletionPreview.Visit) -> String {
        switch item.disposition {
        case .cancel: "Will be cancelled"
        case .keepAttendance: "Recorded attendance stays"
        case .needsReview: "Needs review"
        }
    }

    private var selectedDate: Date {
        (try? AppointmentTime(civilDate: visit.civilDate, minuteOfDay: 720,
                              zone: practice.store.timeZone, duration: 1).start) ?? visit.slot.firstTime.start
    }

    private func cutoffLabel(_ civilDate: String) -> String {
        guard let cutoff = try? AppointmentTime(civilDate: civilDate, minuteOfDay: 720,
                                                zone: practice.store.timeZone, duration: 1) else { return civilDate }
        var format = Date.FormatStyle(date: .abbreviated, time: .omitted)
        format.timeZone = practice.store.timeZone
        return cutoff.start.formatted(format)
    }

    private func load() async {
        preview = nil
        error = nil
        let slotID = visit.slot.id
        let date = selectedDate
        let entireSeries = entireSeries
        do {
            let next = try await practice.reader.read { store in
                if entireSeries { return try store.previewStandingDeletion(slotID: slotID) }
                return try store.previewStandingSeriesEnd(slotID: slotID, from: date)
            }
            if !Task.isCancelled { preview = next }
        } catch {
            if !Task.isCancelled { self.error = PhoneStandingFormatting.error(error) }
        }
    }

    private func save() {
        guard let preview, preview.canDelete, !saving, !saved else { return }
        saving = true
        defer { saving = false }
        do {
            var receipt: PhoneStandingChange.Receipt?
            _ = try practice.store.saveStandingDeletion(preview, id: operationID) { receipt = .standing($0) }
            saved = true
            onSave(PhoneStandingChange(title: "End Repeating Schedule", date: selectedDate, visitID: nil, receipt: receipt))
            dismiss()
        } catch {
            self.error = PhoneStandingFormatting.error(error)
            if case BookingError.appointmentChanged = error { self.preview = nil }
        }
    }
}

struct PhoneStandingSkipReview: View {
    enum Action {
        case skip(StandingVisit)
        case restore(StandingVisit, revisionIDs: Set<UUID>)

        var visit: StandingVisit {
            switch self {
            case .skip(let visit), .restore(let visit, _): visit
            }
        }

        var title: String {
            switch self {
            case .skip: "Skip This Visit"
            case .restore: "Restore This Repeat"
            }
        }
    }

    let practice: PhonePractice
    let action: Action
    let onSave: (PhoneStandingChange) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    @State private var saving = false
    @State private var saved = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(action.visit.slot.displayName).font(.headline)
                    if let time = action.visit.time { Text(PhoneStandingFormatting.dateTime(time)) }
                } footer: {
                    switch action {
                    case .skip: Text("This date will be skipped. Later repeats keep their usual schedule.")
                    case .restore: Text("The standing appointment returns on this date.")
                    }
                }
                if let error { Text(error).accessibilityIdentifier("standing.skip.error") }
            }
            .navigationTitle(action.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(action.title, action: save)
                        .disabled(saving || saved)
                        .accessibilityIdentifier("standing.skip.save")
                }
            }
        }
    }

    private func save() {
        guard !saving, !saved else { return }
        saving = true
        defer { saving = false }
        do {
            let visit = action.visit
            let date = try AppointmentTime(civilDate: visit.civilDate, minuteOfDay: 720,
                                           zone: practice.store.timeZone, duration: 1).start
            var receipt: PhoneStandingChange.Receipt?
            let selectedID: UUID?
            switch action {
            case .skip:
                try practice.store.cancelStandingVisit(slotID: visit.slot.id, on: date, reason: "Skipped this repeat",
                                                      expectedProposal: visit) { receipt = .booking($0) }
                selectedID = nil
            case .restore(_, let revisionIDs):
                try practice.store.restoreSkippedStandingVisit(visit, expectedHeads: revisionIDs) { receipt = .booking($0) }
                selectedID = visit.id
            }
            saved = true
            onSave(PhoneStandingChange(title: action.title, date: date, visitID: selectedID, receipt: receipt))
            dismiss()
        } catch {
            self.error = PhoneStandingFormatting.error(error)
        }
    }
}
