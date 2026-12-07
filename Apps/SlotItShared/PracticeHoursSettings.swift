import SwiftUI
import SlotItDomain
import SlotItStore

struct PracticeHoursSettings: View {
    let store: PracticeStore
    let reader: PracticeReader
    var revision = 0
    var canWrite: () -> Bool = { true }
    let didSave: @MainActor () -> Void

    @Environment(\.calendar) private var calendar
    @Environment(\.dismiss) private var dismiss
    @State private var hours: PracticeHours?
    @State private var loadFailed = false

    var body: some View {
        NavigationStack {
            Form {
                if let hours {
                    Section {
                        ForEach(0..<7) { offset in
                            let weekday = (calendar.firstWeekday - 1 + offset) % 7 + 1
                            let name = calendar.weekdaySymbols[weekday - 1]
                            NavigationLink {
                                PracticeHoursDayEditor(store: store, reader: reader, weekday: weekday, name: name,
                                                       canWrite: canWrite) {
                                    didSave()
                                    await loadHours()
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(name)
                                    Text(summary(hours.windows(on: weekday)))
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .accessibilityIdentifier("practice-hours.day.\(weekday)")
                        }
                    } footer: {
                        Text("These hours set the default Day view in \(store.timeZone.localizedName(for: .generic, locale: .current) ?? store.timeZone.identifier). You can still book visits at other times.")
                            .textCase(nil)
                    }
                } else if loadFailed {
                    Text("Couldn’t load practice hours.")
                    Button("Try Again") { Task { await loadHours() } }
                } else {
                    ProgressView("Loading practice hours…")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Practice Hours")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .task(id: revision) { await loadHours() }
    }

    private func loadHours() async {
        do {
            let current = try await reader.read { try $0.practiceHours() }
            guard !Task.isCancelled else { return }
            hours = current
            loadFailed = false
        } catch {
            guard !Task.isCancelled else { return }
            loadFailed = true
        }
    }

    private func summary(_ windows: [Range<Int>]) -> String {
        guard !windows.isEmpty else { return "No default hours" }
        return windows.map { "\(PracticeHoursClock.label($0.lowerBound))–\(PracticeHoursClock.label($0.upperBound))" }
            .joined(separator: ", ")
    }
}

private struct PracticeHoursDayEditor: View {
    struct Window: Identifiable {
        let id = UUID()
        var start: Int
        var end: Int
    }

    let store: PracticeStore
    let reader: PracticeReader
    let weekday: Int
    let name: String
    let canWrite: () -> Bool
    let didSave: @MainActor () async -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var saved: PracticeStore.PracticeHoursDay?
    @State private var windows: [Window] = []
    @State private var message: String?
    @State private var needsReload = false
    @State private var saving = false

    var body: some View {
        Form {
            if let message { Text(message).foregroundStyle(.secondary) }
            if let saved, !needsReload, !saved.needsReview {
                if windows.isEmpty { Text("No default hours") }
                ForEach($windows) { $window in
                    Section {
                        picker("Start", minute: $window.start, isEnd: false)
                            .accessibilityIdentifier("practice-hours.start")
                        picker("End", minute: $window.end, isEnd: true)
                            .accessibilityIdentifier("practice-hours.end")
                        Button("Remove Time Range", role: .destructive) {
                            windows.removeAll { $0.id == window.id }
                        }
                    }
                }
                Button("Add Time Range", systemImage: "plus") { addWindow() }
                if saved.windows != PracticeHours().windows(on: weekday) || !unchanged {
                    Button("Use Default Hours") { setWindows(PracticeHours().windows(on: weekday)) }
                }
            } else if saved == nil || needsReload {
                if message == nil { ProgressView("Loading practice hours…") }
                else { Button("Reload Saved Hours") { Task { await load() } } }
            }
        }
        .formStyle(.grouped)
        .disabled(saving)
        .navigationTitle(name)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { Task { await save() } }
                    .accessibilityIdentifier("practice-hours.save")
                    .disabled(saved == nil || saved?.needsReview == true || needsReload || saving || unchanged || !canWrite())
            }
        }
        .task { if saved == nil { await load() } }
    }

    private var unchanged: Bool {
        guard let saved, let ranges = ranges() else { return false }
        return saved.windows == ranges
    }

    private func ranges() -> [Range<Int>]? {
        guard windows.allSatisfy({ $0.start < $0.end }) else { return nil }
        let proposed = windows.map { $0.start..<$0.end }
        return try? PracticeHours(overrides: [weekday: proposed]).windows(on: weekday)
    }

    private func picker(_ label: LocalizedStringKey, minute: Binding<Int>, isEnd: Bool) -> some View {
        DatePicker(label, selection: Binding(
            get: { PracticeHoursClock.pickerDate(minute.wrappedValue) },
            set: { date in
                let parts = PracticeHoursClock.calendar.dateComponents([.hour, .minute], from: date)
                let value = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
                minute.wrappedValue = isEnd && value == 0 ? 1440 : value
            }
        ), displayedComponents: .hourAndMinute)
        .environment(\.calendar, PracticeHoursClock.calendar)
        .environment(\.timeZone, PracticeHoursClock.calendar.timeZone)
    }

    private func addWindow() {
        if windows.isEmpty {
            setWindows(PracticeHours().windows(on: weekday))
        } else {
            let end = windows.map(\.end).max() ?? 1320
            if end < 1440 {
                let start = min(end + 60, 1439)
                windows.append(Window(start: start, end: min(start + 60, 1440)))
            } else {
                windows.append(Window(start: 0, end: 60))
            }
        }
    }

    private func setWindows(_ ranges: [Range<Int>]) {
        windows = ranges.map { Window(start: $0.lowerBound, end: $0.upperBound) }
    }

    private func load() async {
        do {
            let current = try await reader.read { try $0.practiceHoursDay(weekday: weekday) }
            guard !Task.isCancelled else { return }
            saved = current
            setWindows(current.windows)
            needsReload = false
            message = current.needsReview ? "Review competing edits in Review Sync Issues, then reopen Practice Hours." : nil
        } catch {
            guard !Task.isCancelled else { return }
            message = "Couldn’t load practice hours."
            needsReload = true
        }
    }

    private func save() async {
        guard let saved, canWrite(), !saving else { return }
        guard let ranges = ranges() else {
            message = "Each time range needs an end after its start. Time ranges can’t overlap."
            return
        }
        saving = true
        defer { saving = false }
        do {
            try store.setPracticeHours(weekday: weekday, windows: ranges, expectedRevisions: saved.revisions)
            await didSave()
            dismiss()
        } catch PracticeSyncError.headChanged {
            needsReload = true
            message = "These hours changed while you were editing. Reload the saved hours to continue."
        } catch {
            message = "Couldn’t save practice hours. Try again."
        }
    }
}

private enum PracticeHoursClock {
    static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar
    }

    static func pickerDate(_ minute: Int) -> Date {
        // A native time picker displays the device clock. Use a fixed local date
        // to edit wall-clock minutes independently of the practice time zone.
        let day = DateComponents(year: 2001, month: 2, day: minute == 1440 ? 13 : 12,
                                 hour: minute % 1440 / 60, minute: minute % 60)
        return calendar.date(from: day) ?? Date(timeIntervalSinceReferenceDate: 0)
    }

    static func label(_ minute: Int) -> String {
        if minute == 1440 { return "Midnight" }
        let date = Date(timeIntervalSinceReferenceDate: TimeInterval(minute * 60))
        return date.formatted(Date.FormatStyle(timeZone: .gmt).hour().minute())
    }
}
