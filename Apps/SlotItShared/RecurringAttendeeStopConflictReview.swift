import SlotItDomain
import SlotItStore
import SwiftUI

struct RecurringAttendeeStopReviewAccess: Sendable {
    struct Resolution: Sendable {
        let planID: UUID
        let selectedHead: UUID
        let expectedHeads: Set<UUID>
        let attemptID: UUID
    }

    let isAvailable: @MainActor @Sendable () -> Bool
    let load: @MainActor @Sendable (UUID) async throws -> RecurringAttendeeStopReview
    var resolve: (@MainActor @Sendable (Resolution) throws -> Void)? = nil
}

struct RecurringAttendeeStopReviewRequest: Identifiable {
    let id: UUID
    let access: RecurringAttendeeStopReviewAccess
}

struct RecurringAttendeeStopConflictReview: View {
    let request: RecurringAttendeeStopReviewRequest
    let timeZone: TimeZone
    var revision = 0

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.locale) private var locale
    @State private var loaded: Loaded?
    @State private var selection: RecurringAttendeeStopReviewAccess.Resolution?
    @State private var feedback: String?
    @State private var retry = 0
    @State private var saving = false

    private struct LoadKey: Equatable {
        let planID: UUID
        let revision: Int
        let retry: Int
    }

    private struct Loaded {
        enum Result {
            case review(RecurringAttendeeStopReview)
            case unavailable
            case failed
        }

        let key: LoadKey
        let result: Result
    }

    private var hasAccess: Bool { scenePhase == .active && request.access.isAvailable() }

    private var loadKey: LoadKey? {
        guard hasAccess else { return nil }
        return LoadKey(planID: request.id, revision: revision, retry: retry)
    }

    private var currentResult: Loaded.Result? {
        guard let loadKey, loaded?.key == loadKey else { return nil }
        return loaded?.result
    }

    private var canSave: Bool {
        guard request.access.resolve != nil, !saving, let selection,
              case .review(let review) = currentResult, let heads = choiceHeads(in: review) else { return false }
        return selection.planID == review.planID && selection.expectedHeads == heads && heads.contains(selection.selectedHead)
    }

    private var pinsActions: Bool {
        #if os(iOS)
        dynamicTypeSize.isAccessibilitySize
        #else
        false
        #endif
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if pinsActions { pinnedActions }
                List {
                    if pinsActions {
                        Text("Review End Dates")
                            .font(.title2.bold())
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityAddTraits(.isHeader)
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    }
                    if !hasAccess {
                        Label("SlotIt data unavailable", systemImage: "lock")
                    } else {
                        results
                    }
                }
            }
            .navigationTitle(pinsActions ? "" : "Review End Dates")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(pinsActions ? .hidden : .automatic, for: .navigationBar)
            #endif
            .toolbar {
                if !pinsActions {
                    ToolbarItem(placement: .cancellationAction) { doneButton }
                    if request.access.resolve != nil {
                        ToolbarItem(placement: .confirmationAction) { saveButton }
                    }
                }
            }
        }
        .conflictSheetSize()
        .privacySensitive()
        .interactiveDismissDisabled(saving)
        .transaction {
            if !hasAccess || isRedacted { $0.disablesAnimations = true }
        }
        .onChange(of: hasAccess) { _, allowed in
            if !allowed {
                loaded = nil
                selection = nil
                feedback = nil
            }
        }
        .task(id: loadKey) { [loadKey] in
            if let loadKey { await load(loadKey) }
        }
    }

    private var isRedacted: Bool {
        if case .unavailable = currentResult { return true }
        return false
    }

    private var doneButton: some View {
        Button("Done") { dismiss() }
            .keyboardShortcut(.cancelAction)
            .disabled(saving)
    }

    private var saveButton: some View {
        Button("Save", action: save)
            .keyboardShortcut(.defaultAction)
            .accessibilityIdentifier("recurring-stop-save")
            .disabled(!canSave)
    }

    private var pinnedActions: some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                doneButton.buttonStyle(.bordered).fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 12)
                if request.access.resolve != nil {
                    saveButton.buttonStyle(.borderedProminent).fixedSize(horizontal: true, vertical: false)
                }
            }
            VStack(alignment: .trailing, spacing: 8) {
                doneButton.buttonStyle(.bordered)
                if request.access.resolve != nil { saveButton.buttonStyle(.borderedProminent) }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }

    @ViewBuilder
    private var results: some View {
        switch currentResult {
        case .review(let review):
            if review.status == .competingDates, let feedback {
                Text(feedback)
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.updatesFrequently)
            }
            reviewRows(review)
        case .unavailable:
            Label("SlotIt data unavailable", systemImage: "lock")
        case .failed:
            Text("Couldn’t load the end dates.")
            Button("Try Again") { retry += 1 }
        case nil:
            ProgressView("Checking end dates")
        }
    }

    @ViewBuilder
    private func reviewRows(_ review: RecurringAttendeeStopReview) -> some View {
        switch review.status {
        case .competingDates:
            if let heads = choiceHeads(in: review) {
                if request.access.resolve != nil {
                    Text("Choose an end date. SlotIt leaves the attendee off planned visits from that date onward.")
                } else {
                    Text("Saving an end date is unavailable.")
                }
                if let visibleDate = review.visibleStopDate, !review.candidates.contains(where: { $0.date == visibleDate }) {
                    Section("Currently Used") { Text("Ends before \(formattedDate(visibleDate))") }
                }
                Section("End Dates") {
                    ForEach(dateChoices(in: review), id: \.date) { choice in
                        let selected = review.candidates.contains { $0.id == selection?.selectedHead && $0.date == choice.date }
                        let current = choice.date == review.visibleStopDate
                        if request.access.resolve != nil {
                            Button {
                                guard !saving, !selected, case .review(let latest) = currentResult,
                                      choiceHeads(in: latest) == heads else { return }
                                selection = .init(planID: request.id, selectedHead: choice.id, expectedHeads: heads, attemptID: UUID())
                                feedback = nil
                            } label: {
                                HStack(alignment: .top, spacing: 10) {
                                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(Color.accentColor)
                                        .accessibilityHidden(true)
                                    dateLabel(choice.date, current: current)
                                }
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            .accessibilityIdentifier("recurring-stop-choice-\(choice.date)")
                            .disabled(saving)
                        } else {
                            dateLabel(choice.date, current: current)
                        }
                    }
                }
            } else {
                Text("SlotIt couldn’t read all the competing end dates.")
                Button("Try Again") { retry += 1 }
            }
        case .noStop, .installed:
            Text("This plan no longer needs an end date review.")
        case .waitingForDependencies:
            Text("SlotIt is waiting for earlier changes to this plan.")
            Button("Check Again") { retry += 1 }
        case .stopHistoryNeedsReview:
            Text("Earlier edits to this plan need review before you can choose an end date.")
        case .identityConflict:
            Text("SlotIt found different records for the same change. The end dates are unavailable for review.")
        }
    }

    private func dateLabel(_ date: String, current: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Ends before \(formattedDate(date))")
            if current { Text("Currently used").font(.caption).foregroundStyle(.secondary) }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    private func formattedDate(_ value: String) -> String {
        guard let time = try? AppointmentTime(civilDate: value, minuteOfDay: 720, zone: timeZone, duration: 1) else { return value }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return time.start.formatted(Date.FormatStyle(date: .long, time: .omitted,
                                                     locale: locale, calendar: calendar, timeZone: timeZone))
    }

    private func choiceHeads(in review: RecurringAttendeeStopReview) -> Set<UUID>? {
        guard review.status == .competingDates, review.planID == request.id else { return nil }
        let heads = Set(review.candidates.map(\.id))
        return heads.count > 1 && heads.count == review.candidates.count ? heads : nil
    }

    private func dateChoices(in review: RecurringAttendeeStopReview) -> [RecurringAttendeeStopReview.Candidate] {
        // Separate choices can have the same date. Show the effect once and carry every head in the resolution.
        Dictionary(grouping: review.candidates, by: \.date).values.compactMap { matches in
            matches.first(where: { $0.id == review.visibleHeadID }) ?? matches.min { $0.id.uuidString < $1.id.uuidString }
        }
        .sorted { $0.date < $1.date }
    }

    private func load(_ key: LoadKey) async {
        guard !Task.isCancelled, key == loadKey else { return }
        do {
            let review = try await request.access.load(key.planID)
            try Task.checkCancellation()
            guard key == loadKey else { return }
            guard key.planID == review.planID else {
                redact(key)
                return
            }
            if let selection, selection.planID != review.planID || selection.expectedHeads != choiceHeads(in: review) {
                self.selection = nil
                feedback = "The plan changed. Review the latest end dates before saving."
            }
            loaded = Loaded(key: key, result: .review(review))
        } catch {
            guard !Task.isCancelled, key == loadKey else { return }
            switch error {
            case PracticeSyncError.wrongAccount, PracticeSyncError.wrongPractice, PracticeSyncError.headChanged: redact(key)
            default: loaded = Loaded(key: key, result: .failed)
            }
        }
    }

    private func redact(_ key: LoadKey) {
        selection = nil
        feedback = nil
        loaded = Loaded(key: key, result: .unavailable)
    }

    private func save() {
        guard canSave, let key = loadKey, let selection, let resolve = request.access.resolve else { return }
        saving = true
        do {
            try resolve(selection)
            dismiss()
        } catch {
            saving = false
            switch error {
            case ScheduledDropInError.scheduleChanged, PracticeSyncError.headChanged, PracticeSyncError.operationIdentityCollision:
                self.selection = nil
                feedback = "The plan changed. Review the latest end dates before saving."
                retry += 1
            case PracticeSyncError.wrongAccount, PracticeSyncError.wrongPractice:
                redact(key)
            default:
                feedback = "Couldn’t save the end date. Try again."
            }
        }
    }
}

#if (DEBUG && SLOTIT_DEVELOPMENT_SYNC) || SLOTIT_CUSTOMER_SYNC
struct RecurringAttendeeStopInventorySheet: View {
    let access: RecurringAttendeeStopInventoryAccess
    let revision: Int

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var scenePhase
    @State private var result: Inventory?
    @State private var selection: Selection?
    @State private var retry = 0

    private struct LoadKey: Hashable {
        let revision: Int
        let retry: Int
    }

    private struct Inventory {
        let key: LoadKey
        let entries: [RecurringAttendeeStopInventoryEntry]
        let timeZone: TimeZone
        let clientNames: [UUID: String]
        let groupNames: [UUID: String]
    }

    private struct Selection: Identifiable {
        let request: RecurringAttendeeStopReviewRequest
        let timeZone: TimeZone
        var id: UUID { request.id }
    }

    @State private var failureKey: LoadKey?

    private var isAvailable: Bool { scenePhase == .active && access.review.isAvailable() }
    private var loadKey: LoadKey? { isAvailable ? LoadKey(revision: revision, retry: retry) : nil }

    var body: some View {
        NavigationStack {
            List {
                if !isAvailable {
                    Label("SlotIt data unavailable", systemImage: "lock")
                } else if let result, result.key == loadKey {
                    if result.entries.isEmpty {
                        Text("No end dates to review")
                    }
                    ForEach(result.entries) { entry in
                        Button {
                            guard result.key == loadKey else { return }
                            selection = Selection(request: .init(id: entry.id, access: access.review), timeZone: result.timeZone)
                        } label: {
                            entryLabel(entry, in: result)
                        }
                    }
                } else if let failureKey, failureKey == loadKey {
                    Text("Couldn’t load the end dates.")
                    Button("Try Again") { retry += 1 }
                } else {
                    ProgressView("Checking end dates")
                }
            }
            .navigationTitle("Recurring End Dates")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }
        }
        .conflictSheetSize()
        .privacySensitive()
        .sheet(item: $selection) { selected in
            RecurringAttendeeStopConflictReview(request: selected.request, timeZone: selected.timeZone, revision: revision)
        }
        .onChange(of: isAvailable) { _, available in
            if !available {
                result = nil
                selection = nil
            }
        }
        .task(id: loadKey) { [loadKey] in
            if let loadKey { await load(loadKey) }
        }
    }

    private func entryLabel(_ entry: RecurringAttendeeStopInventoryEntry, in result: Inventory) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(attendeeName(entry.plan, in: result))
            if let plan = entry.plan {
                let host = plan.soloHostID.flatMap { result.clientNames[$0] } ?? result.groupNames[plan.groupID]
                let start = planStart(plan.startDate, timeZone: result.timeZone)
                Text(host.map { "\($0) · Started \(start)" } ?? "Started \(start)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Text(entry.review.status == .competingDates ? "Choose an end date" : "Earlier changes need review")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    private func attendeeName(_ plan: ScheduledDropIn?, in result: Inventory) -> String {
        switch plan?.person {
        case .client(let id): result.clientNames[id] ?? "Recurring attendee"
        case .guest: "Recurring guest"
        case nil: "Recurring attendee"
        }
    }

    private func planStart(_ value: String, timeZone: TimeZone) -> String {
        guard let date = try? AppointmentTime(civilDate: value, minuteOfDay: 720, zone: timeZone, duration: 1) else { return value }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return date.start.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted,
                                                     locale: locale, calendar: calendar, timeZone: timeZone))
    }

    private func load(_ key: LoadKey) async {
        guard !Task.isCancelled, loadKey == key else { return }
        failureKey = nil
        do {
            let loaded = try await access.load()
            guard !Task.isCancelled, loadKey == key else { return }
            result = Inventory(key: key, entries: loaded.entries, timeZone: loaded.timeZone,
                               clientNames: loaded.clientNames, groupNames: loaded.groupNames)
        } catch {
            guard !Task.isCancelled, loadKey == key else { return }
            result = nil
            failureKey = key
        }
    }
}
#endif
