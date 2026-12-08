import SlotItDomain
import SlotItStore
import SwiftUI

struct SoloAttendanceTrialAccess: Sendable {
    let binding: PracticeSyncBinding
    let includesFirstSoloPrepaidAttendance: Bool
    let includesSequentialNoShowClear: Bool
    let isAvailable: @MainActor @Sendable () -> Bool
    let verify: @MainActor @Sendable () throws -> Void
    let didCommit: @MainActor @Sendable () -> Void

    enum Action: Sendable {
        case record([AttendanceKind])
        case review
        case clear(SequentialNoShowClearPreview)
    }

    static func nextRecordingChange(for times: [AppointmentTime], after now: Date) -> Date? {
        times.flatMap { [AttendanceKind.earliestCheckIn(for: $0), $0.start] }
            .filter { $0 > now }.min()
    }

    static func actions(for ids: Set<UUID>, in store: PracticeStore,
                        binding: PracticeSyncBinding, includesFirstSoloPrepaidAttendance: Bool,
                        includesSequentialNoShowClear: Bool, includesRecording: Bool) -> [UUID: Action] {
        var actions: [UUID: Action] = [:]
        for id in ids {
            guard let review = try? store.attendanceReview(appointmentID: id) else { continue }
            if includesFirstSoloPrepaidAttendance, review.hasLedgerConflict,
               (try? store.reviewSoloMixedAttendanceConflict(appointmentID: id, binding: binding)) != nil {
                actions[id] = .review
                continue
            }
            if includesSequentialNoShowClear, review.decision?.kind == .noShow,
               let preview = try? store.previewSequentialNoShowClear(appointmentID: id, for: binding) {
                actions[id] = .clear(preview)
                continue
            }
            guard (try? store.canReviewUnchangedSoloAttendance(appointmentID: id, for: binding)) == true else { continue }
            if review.hasLedgerConflict {
                actions[id] = .review
            } else if includesRecording {
                let choices = recordChoices(for: id, in: store, binding: binding,
                                            includesFirstSoloPrepaidAttendance: includesFirstSoloPrepaidAttendance)
                if !choices.isEmpty { actions[id] = .record(choices) }
            }
        }
        return actions
    }

    static func recordChoices(for id: UUID, in store: PracticeStore, binding: PracticeSyncBinding,
                              includesFirstSoloPrepaidAttendance: Bool, allowsOrdinaryNoShow: Bool = false) -> [AttendanceKind] {
        [AttendanceKind.attended, .noShow].filter {
            (try? store.previewAttendance(AttendanceInput($0), appointmentID: id,
                soloAttendanceTrialBinding: binding, includesFirstSoloPrepaidAttendance: includesFirstSoloPrepaidAttendance,
                allowsOrdinaryNoShow: allowsOrdinaryNoShow)) != nil
        }
    }
}

struct SequentialNoShowClearRequest: Sendable {
    let preview: SequentialNoShowClearPreview
    let access: SoloAttendanceTrialAccess
    private let operationID = UUID()

    init(preview: SequentialNoShowClearPreview, access: SoloAttendanceTrialAccess) {
        self.preview = preview
        self.access = access
    }

    @MainActor
    func save(in store: PracticeStore) throws {
        guard access.includesSequentialNoShowClear else { throw PracticeSyncError.headChanged }
        try access.verify()
        try store.clearSequentialNoShow(preview, for: access.binding, id: operationID)
    }
}

extension View {
    @MainActor
    func confirmSequentialNoShowClear(_ request: Binding<SequentialNoShowClearRequest?>,
                                      save: @escaping @MainActor (SequentialNoShowClearRequest) -> Void) -> some View {
        alert("Clear this attendance?", isPresented: Binding(
            get: { request.wrappedValue != nil }, set: { if !$0 { request.wrappedValue = nil } }
        ), presenting: request.wrappedValue) { item in
            Button("Cancel", role: .cancel) {}
            Button("Clear Attendance", role: .destructive) { save(item) }
                .accessibilityIdentifier("confirm-clear-trial-solo-attendance")
        } message: { _ in
            Text("The no-show will be cleared. The visit will stay booked and the session balance will stay the same.")
        }
    }
}

enum SoloAttendanceTrial: Sendable {
    case ordinary
    case connected(SoloAttendanceTrialAccess?)
    case scoped(SoloAttendanceTrialAccess?)

    var access: SoloAttendanceTrialAccess? {
        switch self {
        case .ordinary: nil
        case .connected(let access), .scoped(let access): access
        }
    }

    var isScoped: Bool {
        if case .scoped = self { true } else { false }
    }
}

private struct SoloAttendanceTrialKey: EnvironmentKey {
    static let defaultValue: SoloAttendanceTrial = .ordinary
}

extension EnvironmentValues {
    var soloAttendanceTrial: SoloAttendanceTrial {
        get { self[SoloAttendanceTrialKey.self] }
        set { self[SoloAttendanceTrialKey.self] = newValue }
    }
}

#if DEBUG || SLOTIT_CUSTOMER_SYNC
extension PracticePrepaidSessionReview {
    func transferEffect(keeping visitID: UUID) -> String? {
        guard case .transfer(let bound) = self,
              let kept = bound.review.claims.first(where: { $0.evidence.visitID == visitID })
        else { return nil }
        if bound.review.claims.allSatisfy({ $0.evidence.transferID != bound.review.purchaseID }) {
            return "Keeps this transfer and releases the other transfer."
        }
        return kept.evidence.transferID == bound.review.purchaseID ? "Releases the transfer" : "Keeps the transfer"
    }
}

struct PrepaidSessionReviewAccess: Sendable {
    typealias Review = PracticePrepaidSessionReview

    struct Candidate: Sendable {
        let visitID: UUID
        let bookingHeads: Set<UUID>

        init?(_ booking: BookingState) {
            guard booking.group == nil, booking.overlappingBookingIDs.isEmpty,
                  booking.canEdit || booking.phase == .conflict else { return nil }
            visitID = booking.id
            bookingHeads = booking.headIDs.union(booking.confirmationIDs)
        }
    }

    let review: @Sendable (UUID, Set<UUID>, PracticeStore) throws -> Review?
    let isAvailable: @MainActor @Sendable () -> Bool
    let save: @MainActor @Sendable (Review, UUID, UUID, PracticeStore) throws -> Void
    let didCommit: @MainActor @Sendable () -> Void

    func review(_ candidate: Candidate, in store: PracticeStore) throws -> Review? {
        try review(candidate.visitID, candidate.bookingHeads, store)
    }

    #if DEBUG
    static func local(workspaceID: UUID, scenario: PracticePrepaidReviewVerification.Scenario,
                      expectedBinding: PracticeSyncBinding? = nil) -> Self {
        Self(review: { visit, heads, store in
            let account = PracticePrepaidReviewVerification.account(for: workspaceID, scenario: scenario)
            guard let binding = try store.syncInitializationStore.initializationState(for: account).acceptedBinding,
                  expectedBinding == nil || expectedBinding == binding else { return nil }
            return try PracticePrepaidReviewVerification.review(for: visit, expectedBookingHeads: heads,
                workspaceID: workspaceID, scenario: scenario, binding: binding, in: store)
        }, isAvailable: { true }, save: { review, visit, id, store in
            try PracticePrepaidReviewVerification.save(review, keeping: visit, id: id,
                workspaceID: workspaceID, scenario: scenario, in: store)
        }, didCommit: {})
    }

    #endif

    static func connected(_ attendance: SoloAttendanceTrialAccess) -> Self? {
        guard attendance.includesFirstSoloPrepaidAttendance else { return nil }
        return Self(review: { visit, heads, store in
            if let reuse = try store.reviewGroupAssignmentReuseConflict(for: visit, expectedBookingHeads: heads,
                                                                         binding: attendance.binding) {
                return .reuse(reuse)
            }
            if let transfer = try store.reviewPersonalTransferConflict(for: visit, expectedBookingHeads: heads,
                                                                       binding: attendance.binding) {
                return .transfer(transfer)
            }
            if let ordinary = try store.reviewOrdinaryDirectPrepaidConflict(for: visit, expectedBookingHeads: heads,
                                                                           binding: attendance.binding) {
                return .direct(ordinary)
            }
            return try store.reviewTypedDirectPrepaidConflict(for: visit, expectedBookingHeads: heads,
                                                              binding: attendance.binding).map(Review.direct)
        }, isAvailable: attendance.isAvailable, save: { review, visit, id, store in
            try attendance.verify()
            switch review {
            case .reuse(let bound):
                guard bound.binding == attendance.binding else { throw PracticeSyncError.wrongAccount }
                _ = try store.settleGroupAssignmentReuseConflict(bound, keeping: visit, id: id)
            case .transfer(let bound):
                guard bound.binding == attendance.binding else { throw PracticeSyncError.wrongAccount }
                _ = try store.settlePersonalTransferConflict(bound, keeping: visit, id: id)
            case .direct(let bound):
                guard bound.binding == attendance.binding else { throw PracticeSyncError.wrongAccount }
                _ = try store.settleSyncableDirectPrepaidConflict(bound, keeping: visit, id: id)
            }
        }, didCommit: attendance.didCommit)
    }
}
#endif

#if (DEBUG && SLOTIT_DEVELOPMENT_SYNC) || SLOTIT_CUSTOMER_SYNC
extension DevelopmentSyncHost {
    func soloAttendanceTrial(in store: PracticeStore, foreground: @escaping @MainActor @Sendable () -> Bool) -> SoloAttendanceTrial {
        guard Self.includesSoloAttendanceChoices else { return .ordinary }
        let restricted = ProcessInfo.processInfo.arguments.contains("--sync-development-solo-attendance")
        guard let access, let binding = cachedBinding else { return restricted ? .scoped(nil) : .connected(nil) }
        let isAvailable: @MainActor @Sendable () -> Bool = { [weak self, weak store] in
            guard let self, let store, foreground(), self.access != nil, self.cachedBinding == binding else { return false }
            return self.session.canPresentLocalReview(in: store, binding: binding, access: access)
        }
        let review = SoloAttendanceTrialAccess(binding: binding, includesFirstSoloPrepaidAttendance: Self.includesFirstSoloPrepaidAttendance,
            includesSequentialNoShowClear: Self.includesSequentialNoShowClear, isAvailable: isAvailable, verify: { [weak self] in
            guard let self, isAvailable() else { throw PracticeSyncError.headChanged }
            try self.session.verifyLocalAccess(access)
        }, didCommit: { [weak self] in self?.localEditCommitted() })
        return restricted ? .scoped(review) : .connected(review)
    }
}
#endif

struct SoloAttendanceConflictReview: View {
    let store: PracticeStore
    let reader: PracticeReader
    let bookingID: UUID
    var trialAccess: SoloAttendanceTrialAccess? = nil
    var dataRevision = 0
    let onResolved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicType
    @State private var snapshot: Snapshot?
    @State private var selected: UUID?
    @State private var operationID = UUID()
    @State private var attempt = 0
    @State private var checking = false
    @State private var loadFailed = false
    @State private var outsideTrialScope = false
    @State private var saving = false
    @State private var confirming = false
    @State private var message: String?
    @State private var error: String?

    private struct Snapshot: Equatable, Sendable {
        let name: String
        let bookedTime: AppointmentTime?
        let timezone: TimeZone
        let review: AttendanceReview?
        let eligibleHeads: Set<UUID>
        let choices: [Choice]
        let exactConflict: Bool
        let isSolo: Bool
        let hasScheduleConflict: Bool
        var mixedReview: PracticeSoloMixedAttendanceReview? = nil

        var canChoose: Bool {
            exactConflict && review?.hasPendingOutcome == false && eligibleHeads == review?.headIDs &&
                Set(choices.map(\.id)) == eligibleHeads && choices.count > 1 && mixedReview?.canChoose != false
        }
    }

    private struct Choice: Equatable, Identifiable, Sendable {
        enum Funding: Equatable, Sendable {
            case receipt(GroupPackagePurchase)
            case transfer(PackageCreditMove)
        }

        let id: UUID
        let payer: String
        let operation: OutcomeOperation
        let funding: Funding?
        let recordedAt: Date
    }

    private struct Load: Equatable {
        let attempt: Int
        let dataRevision: Int
        let accessIsAvailable: Bool
    }

    private var accessIsAvailable: Bool { trialAccess?.isAvailable() ?? true }
    private var canAct: Bool { accessIsAvailable && !saving && !checking && !loadFailed && snapshot?.canChoose == true }

    private var showsHeadingInList: Bool {
        #if os(iOS)
        true
        #else
        false
        #endif
    }

    private var usesCompactActions: Bool { showsHeadingInList && dynamicType.isAccessibilitySize }

    var body: some View {
        NavigationStack {
            List {
                if showsHeadingInList {
                    Text("Review Attendance Conflict")
                        .font(.title2.bold())
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityAddTraits(.isHeader)
                        .listRowBackground(Color.clear)
                }
                if !accessIsAvailable {
                    Text("Attendance review is unavailable. Return to the calendar and try again.")
                } else {
                    if let message { Text(message).foregroundStyle(.secondary) }
                    if loadFailed { Button("Try Again") { reload() } }
                    if let snapshot {
                        current(snapshot)
                        if !snapshot.choices.isEmpty { choices(snapshot) }
                    } else if outsideTrialScope {
                        if message == nil { Text("No attendance conflict to review.") }
                    } else if !loadFailed {
                        ProgressView("Checking attendance records")
                    }
                }
            }
            .navigationTitle(showsHeadingInList ? "" : "Review Attendance Conflict")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(usesCompactActions ? "Use" : "Use Selected Outcome") { confirming = true }
                        .accessibilityLabel("Use Selected Outcome")
                        .disabled(selected == nil || !canAct)
                        .accessibilityIdentifier("use-attendance-conflict-choice")
                }
            }
        }
        .conflictSheetSize()
        .task(id: Load(attempt: attempt, dataRevision: dataRevision, accessIsAvailable: accessIsAvailable)) { await load() }
        .onChange(of: accessIsAvailable) { _, available in
            guard !available else { return }
            snapshot = nil
            selected = nil
            confirming = false
            error = nil
            message = nil
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { reload(message: message) }
        }
        .alert("Use this attendance outcome?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Save Attendance", action: save)
        } message: {
            if accessIsAvailable, let choice = snapshot?.choices.first(where: { $0.id == selected }) {
                Text("\(choice.payer) · \(outcomeLabel(choice.operation.decision)). \(chargeSummary(choice.operation.decision)) The booked time stays as scheduled.")
            }
        }
        .alert("Couldn’t resolve attendance", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    @ViewBuilder
    private func current(_ snapshot: Snapshot) -> some View {
        if !snapshot.isSolo {
            ContentUnavailableView("This visit’s attendance is unavailable in this review", systemImage: "person.crop.circle.badge.exclamationmark")
        } else {
            Section {
                if let time = snapshot.bookedTime {
                    LabeledContent("Booked time", value: conflictTimeLabel(time, locale: locale))
                }
                if snapshot.hasScheduleConflict {
                    Text("The visit’s time needs a separate schedule review.").foregroundStyle(.secondary)
                }
                if let settled = snapshot.review?.decision {
                    LabeledContent("Current outcome", value: outcomeLabel(settled))
                    Text(chargeSummary(settled)).foregroundStyle(.secondary)
                } else if snapshot.exactConflict {
                    Text("There is no settled attendance outcome for this visit.")
                }
            } header: {
                Text(snapshot.name)
            }
            if snapshot.review?.hasPendingOutcome == true {
                Section {
                    Text("Waiting for related attendance or payment records. Check again before choosing an outcome.")
                    Button("Check Again") { reload() }
                }
            } else if snapshot.mixedReview?.canChoose == false {
                Section {
                    Text("Waiting for iCloud to confirm both attendance records.")
                    Button("Check Again") { reload() }
                }
            } else if snapshot.exactConflict && !snapshot.canChoose {
                Section {
                    Text("Some attendance records are unavailable. Check again before choosing an outcome.")
                    Button("Check Again") { reload() }
                }
            } else if snapshot.review?.hasLedgerConflict == true && !snapshot.exactConflict {
                Text("Attendance is settled. The linked purchase or prepaid credit still needs review.")
            } else if !snapshot.exactConflict {
                ContentUnavailableView("No attendance conflict to review", systemImage: "checkmark.circle")
            }
        }
    }

    private func choices(_ snapshot: Snapshot) -> some View {
        Section {
            ForEach(snapshot.choices) { choice in
                choiceRow(choice, timezone: snapshot.timezone)
            }
        } header: {
            Text("Competing Outcomes")
        } footer: {
            if trialAccess == nil {
                Text("Each outcome keeps its recorded charge choice. A separate prepaid credit dispute may still need review.")
            }
        }
    }

    private func choiceRow(_ choice: Choice, timezone: TimeZone) -> some View {
        let decision = choice.operation.decision
        let format = Date.FormatStyle(locale: locale, timeZone: timezone).month(.abbreviated).day().year().hour().minute()
        return VStack(alignment: .leading, spacing: 6) {
            Button {
                if selected != choice.id { operationID = UUID() }
                selected = choice.id
            } label: {
                Label(outcomeLabel(decision), systemImage: selected == choice.id ? "checkmark.circle.fill" : "circle")
                    .font(.headline)
            }
            .accessibilityAddTraits(selected == choice.id ? .isSelected : [])
            .disabled(!canAct)
            LabeledContent("Account", value: choice.payer)
            LabeledContent("Recorded", value: choice.recordedAt.formatted(format))
            if let decision {
                LabeledContent("Scheduled for this outcome", value: conflictTimeLabel(decision.scheduled, locale: locale))
                if let actual = decision.actual {
                    LabeledContent("Actual visit", value: conflictTimeLabel(actual, locale: locale))
                }
                if let reported = decision.reportedCancellation {
                    LabeledContent("Cancellation reported", value: reported.formatted(format))
                }
            }
            Text(chargeSummary(decision))
            if let people = decision?.requiredPeople {
                Text(people == 1 ? "Covers one person" : "Covers \(people) people").foregroundStyle(.secondary)
            }
            if let funding = choice.funding {
                Text(fundingLabel(funding, timezone: timezone)).foregroundStyle(.secondary)
            } else if case .prepaid = decision?.packagePayment {
                Text("Linked receipt unavailable").foregroundStyle(.secondary)
            }
            if let note = choice.operation.note {
                Text(note).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
    }

    private func fundingLabel(_ funding: Choice.Funding, timezone: TimeZone) -> String {
        let label: String
        let day: String
        let package: GroupPackage
        switch funding {
        case .receipt(let purchase):
            label = "Linked receipt"
            day = purchase.date
            package = purchase.package
        case .transfer(let transfer):
            label = "Transferred from \(transfer.sourceName)"
            day = transfer.date
            package = transfer.package
        }
        let date = (try? AppointmentTime(civilDate: day, minuteOfDay: 720, zone: timezone, duration: 1).start
            .formatted(Date.FormatStyle(locale: locale, timeZone: timezone).month(.abbreviated).day().year())) ?? day
        let people = package.people == 1 ? "1 person" : "\(package.people) people"
        return "\(label) · \(date) · \(package.duration) min · \(people)"
    }

    private func chargeSummary(_ decision: AttendanceDecision?) -> String {
        guard let decision else { return "Clears the recorded outcome and its charge." }
        if decision.packagePayment == .needsPayment { return "Leaves payment due." }
        if case .prepaid = decision.packagePayment { return "Recorded charge of one prepaid session." }
        if decision.quarterUnits == 0 { return "No session charge." }
        let number = (Decimal(decision.quarterUnits) / 4).formatted(.number.locale(locale))
        let count = decision.quarterUnits == 4 ? "1 session" : "\(number) sessions"
        if decision.value > 0 {
            let value = BillingCurrency.canadianDollar.amount(decision.value).formatted(.currency(code: "CAD").locale(locale))
            return "Recorded charge of \(count). The recorded visit value is \(value)."
        }
        return "Recorded charge of \(count)."
    }

    private func outcomeLabel(_ decision: AttendanceDecision?) -> String {
        switch decision?.kind {
        case .attended: "Attended"
        case .noShow: "No-show"
        case .onTimeCancellation: "Cancelled on time"
        case .lateCancellation: "Cancelled late"
        case .professionalCancellation: "Cancelled by the professional"
        case nil: "Clear attendance"
        }
    }

    private func reload(message: String? = nil) {
        self.message = message
        checking = true
        attempt += 1
    }

    private func load() async {
        guard accessIsAvailable else { return }
        let id = bookingID
        let count = attempt
        let binding = trialAccess?.binding
        let includesPaid = trialAccess?.includesFirstSoloPrepaidAttendance == true
        checking = true
        do {
            let result = try await reader.read { store -> Snapshot? in
                let mixedReview: PracticeSoloMixedAttendanceReview?
                if includesPaid, let binding {
                    mixedReview = try store.reviewSoloMixedAttendanceConflict(appointmentID: id, binding: binding)
                } else {
                    mixedReview = nil
                }
                if let binding, mixedReview == nil, try !store.canReviewUnchangedSoloAttendance(appointmentID: id, for: binding) {
                    return nil
                }
                var result = try Self.read(id, store: store)
                result.mixedReview = mixedReview
                return result
            }
            guard !Task.isCancelled, count == attempt, accessIsAvailable else { return }
            if result != snapshot {
                selected = nil
                operationID = UUID()
                confirming = false
            }
            snapshot = result
            outsideTrialScope = binding != nil && result == nil
            loadFailed = false
            checking = false
        } catch {
            guard !Task.isCancelled, count == attempt, accessIsAvailable else { return }
            message = "Couldn’t check the latest attendance records."
            loadFailed = true
            checking = false
        }
    }

    private func save() {
        guard canAct, let selected, let snapshot else { return }
        saving = true
        defer { saving = false }
        do {
            try trialAccess?.verify()
            var current = try Self.read(bookingID, store: store)
            if let binding = trialAccess?.binding, snapshot.mixedReview != nil {
                current.mixedReview = try store.reviewSoloMixedAttendanceConflict(appointmentID: bookingID, binding: binding)
            }
            guard current == snapshot else { throw AttendanceError.outcomeChanged }
            if let review = current.mixedReview {
                try store.resolveSoloMixedAttendanceConflict(review, choosing: selected, id: operationID)
            } else {
                try store.resolveAttendance(appointmentID: bookingID, expectedHeads: snapshot.eligibleHeads, choosing: selected,
                                            soloAttendanceTrialBinding: trialAccess?.binding)
            }
            self.selected = nil
            onResolved()
            reload(message: "Attendance saved on this device.")
        } catch AttendanceError.outcomeChanged {
            reload(message: "Attendance or the linked receipt changed. Review the latest records before saving.")
        } catch AttendanceError.invalidEntry {
            reload(message: "This choice is no longer available. Review the latest attendance records.")
        } catch {
            self.error = conflictReviewError(error)
        }
    }

    private nonisolated static func read(_ id: UUID, store: PracticeStore) throws -> Snapshot {
        let timezone = store.timeZone
        guard let booking = try store.bookingStates().first(where: { $0.id == id }), booking.group == nil else {
            return Snapshot(name: "", bookedTime: nil, timezone: timezone, review: nil,
                            eligibleHeads: [], choices: [], exactConflict: false, isSolo: false, hasScheduleConflict: false)
        }
        let clients = try store.clients()
        let names = Dictionary(uniqueKeysWithValues: clients.map { ($0.id, $0.name) })
        let name = names[booking.clientID] ?? "Client"
        let review = try store.attendanceReview(appointmentID: id)
        guard review.hasLedgerConflict || review.hasPendingOutcome else {
            return Snapshot(name: name, bookedTime: booking.time, timezone: timezone, review: review,
                            eligibleHeads: [], choices: [], exactConflict: false, isSolo: true,
                            hasScheduleConflict: booking.phase == .conflict || !booking.overlappingBookingIDs.isEmpty)
        }
        let entries = try store.ledgerHistory(for: booking.clientID)
        let byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        let outcome = LedgerProjection.outcomes(entries)[id]
        let choices = entries.filter { review.headIDs.contains($0.id) }.compactMap { entry -> Choice? in
            guard case .outcome(let operation) = entry.fact, operation.appointmentID == id else { return nil }
            let funding = operation.decision?.packagePayment?.purchaseID.flatMap { purchaseID -> Choice.Funding? in
                if case .packageCreditMove(let transfer)? = byID[purchaseID]?.fact { return .transfer(transfer) }
                return (try? store.packagePurchaseVersion(id: purchaseID).purchase).map(Choice.Funding.receipt)
            }
            return Choice(id: entry.id, payer: entry.clientID.flatMap { names[$0] } ?? name, operation: operation,
                          funding: funding, recordedAt: entry.recordedAt)
        }.sorted {
            ($0.recordedAt, $0.id.uuidString) < ($1.recordedAt, $1.id.uuidString)
        }
        return Snapshot(name: name, bookedTime: booking.time, timezone: timezone, review: review,
                        eligibleHeads: outcome?.headIDs ?? [], choices: outcome?.needsResolution == true ? choices : [],
                        exactConflict: outcome?.needsResolution == true, isSolo: true,
                        hasScheduleConflict: booking.phase == .conflict || !booking.overlappingBookingIDs.isEmpty)
    }
}
