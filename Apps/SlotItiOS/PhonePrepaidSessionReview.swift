#if DEBUG
import Foundation
import SlotItDomain
import SlotItStore
import SwiftUI

struct PhonePrepaidReviewLaunch {
    let workspaceID: UUID
    let scenario: PracticePrepaidReviewVerification.Scenario

    static var isRequested: Bool {
        PracticePrepaidReviewVerification.Scenario.isRequested(in: ProcessInfo.processInfo.arguments)
    }

    static func selected(arguments: [String] = ProcessInfo.processInfo.arguments,
                         bundleIdentifier: String? = Bundle.main.bundleIdentifier) -> Self? {
        let incompatible: Set<String> = ["--development-sync", "--open-development-practice",
                                         "--development-setup-workspace", "--fake-practice",
                                         "--verification-workspace", "--local-verification-workspace"]
        guard bundleIdentifier == "dev.slotit.SlotIt.iOS", incompatible.isDisjoint(with: arguments),
              let selection = PracticePrepaidReviewVerification.Scenario.selection(in: arguments) else { return nil }
        return Self(workspaceID: selection.workspaceID, scenario: selection.scenario)
    }

    var account: PracticeSyncAccount { PracticePrepaidReviewVerification.account(for: workspaceID, scenario: scenario) }

    func storeURL(in support: URL = .applicationSupportDirectory) throws -> URL {
        try PracticePrepaidReviewVerification.storeURL(for: workspaceID, in: support)
    }
}

struct PhonePrepaidReviewScope: Equatable, Sendable {
    struct Candidate: Sendable {
        let booking: Appointment
        let bookingHeads: Set<UUID>
    }

    struct Comparison: Equatable, Sendable {
        struct Visit: Identifiable, Equatable, Sendable {
            let id: UUID
            let name: String
            let booked: AppointmentTime
            let actual: AppointmentTime?

            // Use the practice time zone from each immutable attendance claim.
            static func label(for time: AppointmentTime, locale: Locale) -> String {
                let date = Date.FormatStyle(locale: locale, timeZone: time.zone)
                    .weekday(.wide).month(.wide).day().hour().minute().timeZone(.specificName(.short))
                let clock = Date.FormatStyle(locale: locale, timeZone: time.zone)
                    .hour().minute().timeZone(.specificName(.short))
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = time.zone
                let end = time.end.formatted(calendar.isDate(time.start, inSameDayAs: time.end) ? clock : date)
                return "\(time.start.formatted(date)) – \(end)"
            }
        }

        let review: PracticePrepaidReviewVerification.Review
        let visits: [Visit]
    }

    let binding: PracticeSyncBinding
    let workspaceID: UUID
    let scenario: PracticePrepaidReviewVerification.Scenario

    func affectedVisits(_ candidates: [Candidate], in store: PracticeStore) throws -> Set<UUID> {
        try Set(candidates.compactMap { candidate in
            try review(for: candidate, in: store) == nil ? nil : candidate.booking.id
        })
    }

    func comparison(for candidate: Candidate, refreshing: Bool, in store: PracticeStore) throws -> Comparison? {
        let requested: Candidate
        if refreshing {
            guard let current = try store.bookingStates().first(where: { $0.id == candidate.booking.id }),
                  current.time == candidate.booking.time, current.clientID == candidate.booking.client.id,
                  current.canEdit, current.overlappingBookingIDs.isEmpty else { return nil }
            requested = Candidate(booking: candidate.booking, bookingHeads: current.headIDs.union(current.confirmationIDs))
        } else {
            requested = candidate
        }
        guard let bound = try review(for: requested, in: store) else { return nil }
        let names = Dictionary(uniqueKeysWithValues: try store.clients().map { ($0.id, $0.name) })
        let visits = bound.claims.compactMap { claim in
            names[claim.clientID].map {
                Comparison.Visit(id: claim.visitID, name: $0, booked: claim.decision.scheduled,
                                 actual: claim.decision.actual)
            }
        }.sorted { ($0.booked.start, $0.id.uuidString) < ($1.booked.start, $1.id.uuidString) }
        guard visits.count == 2 else { return nil }
        return Comparison(review: bound, visits: visits)
    }

    private func review(for candidate: Candidate, in store: PracticeStore) throws -> PracticePrepaidReviewVerification.Review? {
        try PracticePrepaidReviewVerification.review(for: candidate.booking.id, expectedBookingHeads: candidate.bookingHeads,
                                                     workspaceID: workspaceID, scenario: scenario, binding: binding, in: store)
    }

    func save(_ comparison: Comparison, keeping visitID: UUID, id: UUID, in store: PracticeStore) throws {
        try PracticePrepaidReviewVerification.save(comparison.review, keeping: visitID, id: id,
                                                   workspaceID: workspaceID, scenario: scenario, in: store)
    }
}

struct PhonePrepaidReviewWorkspace: View {
    @State private var workspace: Workspace?
    @State private var failed = false
    @State private var revision = 0

    private struct Workspace {
        let practice: PhonePractice
        let scope: PhonePrepaidReviewScope
        let initialVisit: PhoneCalendarJump
    }

    var body: some View {
        Group {
            if let workspace {
                PhoneCalendarView(practice: workspace.practice, pendingJump: workspace.initialVisit, dataRevision: revision) { selection in
                    DayView(practice: workspace.practice, date: selection.date, selectedVisit: selection.visitID,
                            dataRevision: revision, onLocalEdit: { revision += 1 })
                        .environment(\.phonePrepaidReviewScope, workspace.scope)
                }
            } else if failed {
                ContentUnavailableView("Couldn’t open the fake prepaid review", systemImage: "exclamationmark.circle")
            } else {
                ProgressView("Opening the fake practice…")
            }
        }
        .task {
            guard workspace == nil, !failed else { return }
            do {
                guard let launch = PhonePrepaidReviewLaunch.selected() else { throw PracticeSyncError.invalidHead }
                let (practice, scope) = try PhonePractice.openPrepaidReview(launch)
                guard let first = try practice.store.appointments().min(by: { $0.time.start < $1.time.start })
                else { throw ScheduleError.appointmentUnavailable }
                workspace = Workspace(practice: practice, scope: scope,
                                      initialVisit: PhoneCalendarJump(visitID: first.id, date: first.time.start))
            } catch { failed = true }
        }
    }
}

private struct PhonePrepaidReviewScopeKey: EnvironmentKey {
    static let defaultValue: PhonePrepaidReviewScope? = nil
}

extension EnvironmentValues {
    var phonePrepaidReviewScope: PhonePrepaidReviewScope? {
        get { self[PhonePrepaidReviewScopeKey.self] }
        set { self[PhonePrepaidReviewScopeKey.self] = newValue }
    }
}

struct PhonePrepaidSessionReview: View {
    let practice: PhonePractice
    let candidate: PhonePrepaidReviewScope.Candidate
    let scope: PhonePrepaidReviewScope
    let dataRevision: Int
    let writesEnabled: () -> Bool
    let onSaved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var scenePhase
    @State private var comparison: PhonePrepaidReviewScope.Comparison?
    @State private var choice: UUID?
    @State private var checking = true
    @State private var saving = false
    @State private var message: String?
    @State private var attempt = 0
    @State private var saveID = UUID()

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Review Prepaid Session").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    if let message { Text(message).foregroundStyle(.secondary) }
                    if checking {
                        ProgressView("Checking both visits…")
                    } else if let comparison {
                        Text("Choose which visit keeps the prepaid session. Both visits stay attended. The other visit will need payment.")
                        ForEach(comparison.visits, content: option)
                    } else {
                        Text("There’s no choice available for these visits.")
                        Button("Check Again") { reload() }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .accessibilityIdentifier("prepaid-session-choices")
            Divider()
            HStack(spacing: 12) {
                Button { dismiss() } label: {
                    if textSize.isAccessibilitySize {
                        Image(systemName: "xmark").accessibilityLabel("Close")
                    } else {
                        Text("Close")
                    }
                }
                .buttonStyle(.bordered)
                .keyboardShortcut(.cancelAction)
                .disabled(saving)
                .accessibilityIdentifier("close-prepaid-session-choice")

                Button(textSize.isAccessibilitySize ? "Save" : "Save Choice", action: save)
                    .buttonStyle(.borderedProminent)
                    .disabled(choice == nil || comparison == nil || checking || saving || !canSave)
                    .accessibilityLabel("Save Choice")
                    .accessibilityIdentifier("save-prepaid-session-choice")
            }
            .frame(maxWidth: .infinity)
            .padding()
            .background(.regularMaterial)
        }
        .privacySensitive()
        .interactiveDismissDisabled(saving)
        .task(id: attempt) { await load() }
        .onChange(of: dataRevision) { reload() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { reload() }
        }
    }

    private var canSave: Bool { scenePhase == .active && writesEnabled() }

    private func option(_ visit: PhonePrepaidReviewScope.Comparison.Visit) -> some View {
        Button {
            if choice != visit.id { saveID = UUID() }
            choice = visit.id
            message = nil
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: choice == visit.id ? "largecircle.fill.circle" : "circle").accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 6) {
                    Text(visit.name).font(.headline)
                    Text("Booked").font(.subheadline.bold())
                    Text(PhonePrepaidReviewScope.Comparison.Visit.label(for: visit.booked, locale: locale))
                    if let actual = visit.actual, actual != visit.booked {
                        Text("Actual visit").font(.subheadline.bold())
                        Text(PhonePrepaidReviewScope.Comparison.Visit.label(for: actual, locale: locale))
                    } else {
                        Text("Recorded as booked.").foregroundStyle(.secondary)
                    }
                    Text(paymentPreview(for: visit.id)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(choice == visit.id ? .isSelected : [])
        .accessibilityIdentifier("prepaid-session-choice-\(visit.id)")
    }

    private func paymentPreview(for id: UUID) -> String {
        guard let choice else { return "Attended" }
        return choice == id ? "Attended · Keeps the prepaid session" : "Attended · Needs separate payment"
    }

    private func reload(message: String? = nil) {
        checking = true
        self.message = message
        attempt += 1
    }

    private func load() async {
        let requested = attempt
        do {
            let refreshing = requested != 0
            let value = try await practice.reader.read { [scope, candidate] store in
                try scope.comparison(for: candidate, refreshing: refreshing, in: store)
            }
            guard !Task.isCancelled, attempt == requested else { return }
            if comparison != value {
                choice = nil
                saveID = UUID()
            }
            comparison = value
            checking = false
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, attempt == requested else { return }
            comparison = nil
            choice = nil
            saveID = UUID()
            checking = false
            message = "Couldn’t check the latest records for both visits."
        }
    }

    private func save() {
        guard canSave, !checking, !saving, let comparison, let choice else { return }
        saving = true
        defer { saving = false }
        do {
            try scope.save(comparison, keeping: choice, id: saveID, in: practice.store)
            onSaved()
            dismiss()
        } catch PersonalTransferSettlementError.reviewChanged, AttendanceError.outcomeChanged {
            reload(message: "The visit or payment records changed. Check the updated choices.")
        } catch PracticeSyncError.headChanged, PracticeSyncError.wrongAccount, PracticeSyncError.operationIdentityCollision {
            reload(message: "The review is paused. Check the latest records before saving.")
        } catch {
            message = "Couldn’t save the choice. Try again."
        }
    }
}
#endif
