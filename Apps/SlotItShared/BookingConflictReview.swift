import SlotItDomain
import SlotItStore
import SwiftUI

struct BookingConflictReview: View {
    let store: PracticeStore
    let reader: PracticeReader
    let bookingID: UUID
    let writesEnabled: () -> Bool
    let onResolved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var scenePhase
    #if os(macOS) && DEBUG && SLOTIT_DEVELOPMENT_SYNC
    @Environment(DevelopmentSyncHost.self) private var developmentSync: DevelopmentSyncHost?
    #endif
    @State private var focus: UUID?
    @State private var relatedIDs: [UUID] = []
    @State private var snapshot: Snapshot?
    @State private var selectedID: UUID?
    @State private var request = 0
    @State private var loadFailed = false
    @State private var refreshing = false
    @State private var saving = false
    @State private var confirming = false
    @State private var message: String?
    @State private var saveError: String?
    @State private var overlapAction: BookingOverlapActionReview.Request?

    init(store: PracticeStore, reader: PracticeReader, bookingID: UUID,
         writesEnabled: @escaping () -> Bool = { true }, onResolved: @escaping () -> Void) {
        self.store = store
        self.reader = reader
        self.bookingID = bookingID
        self.writesEnabled = writesEnabled
        self.onResolved = onResolved
    }

    private enum Snapshot: Equatable, Sendable {
        case competing(CompetingEdits)
        case overlap(OverlappingBookingReview)
        case settled
    }

    private struct CompetingEdits: Equatable, Sendable {
        let booking: BookingState
        let name: String
        let priorTime: AppointmentTime?
        let choices: [Choice]
        let attendance: String?
        let overlap: OverlappingBookingReview?
    }

    private struct Choice: Equatable, Identifiable, Sendable {
        let operation: BookingOperation
        let confirmed: Bool
        let skippedMissingTime: Bool
        var id: UUID { operation.id }

        func timing(locale: Locale) -> String {
            if skippedMissingTime {
                let format = Date.FormatStyle(locale: locale, timeZone: operation.time.zone).month().day().year()
                return operation.time.start.formatted(format)
            }
            return conflictTimeLabel(operation.time, locale: locale)
        }

        var title: String {
            switch operation.kind {
            case .cancel, .resolveCancellation: "Cancel the visit"
            case .skipProposal, .skipMissingTime: "Skip this standing visit"
            case .withdraw: "Remove the booking"
            case .move: "Use this revised time"
            case .reinstate: "Restore this visit"
            default: "Keep this time"
            }
        }
    }

    #if os(iOS)
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #endif

    private var pinsActions: Bool {
        #if os(iOS)
        dynamicTypeSize.isAccessibilitySize
        #else
        false
        #endif
    }

    var body: some View {
        NavigationStack {
            reviewLayout
                .toolbar {
                    if !pinsActions {
                        ToolbarItem(placement: .cancellationAction) { doneButton }
                        if case .competing = snapshot {
                            ToolbarItem(placement: .confirmationAction) { useSelectedButton }
                        }
                    }
                }
        }
        .conflictSheetSize()
        .task(id: request) { await load() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { reload(clearNotice: false) }
        }
        .onChange(of: writesEnabled()) {
            if !writesEnabled() { confirming = false }
        }
        .sheet(item: $overlapAction) { action in
            BookingOverlapActionReview(store: store, reader: reader, action: action, writesEnabled: writesEnabled) {
                finish(related: action.review.bookings.map(\.id))
            } didBecomeStale: {
                reload(clearNotice: false)
            }
        }
        .alert("Save the selected schedule change?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Save Change", action: saveSelected)
                .disabled(!canAct)
        } message: {
            if case .competing(let edits) = snapshot, let choice = edits.choices.first(where: { $0.id == selectedID }) {
                Text("\(choice.title) for \(edits.name). \(choice.timing(locale: locale))")
            }
        }
        .alert("Couldn’t save the schedule change", isPresented: Binding(
            get: { saveError != nil }, set: { if !$0 { saveError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(saveError ?? "")
        }
    }

    private var reviewLayout: some View {
        #if os(iOS)
        VStack(spacing: 0) {
            if pinsActions { pinnedActions }
            reviewList
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(pinsActions ? .hidden : .automatic, for: .navigationBar)
        #else
        reviewList.navigationTitle("Review Booking Conflict")
        #endif
    }

    private var reviewList: some View {
        List {
            #if os(iOS)
            Text("Review Booking Conflict")
                .font(.title2.bold())
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            #endif
            if !writesEnabled() {
                Text("Edits are paused while SlotIt checks your data.")
                    .accessibilityIdentifier("booking-conflict.writes-paused")
            }
            if let message { Text(message).foregroundStyle(.secondary) }
            if loadFailed { Button("Try Again") { reload() } }
            switch snapshot {
            case .competing(let edits):
                competing(edits)
            case .overlap(let overlap):
                overlaps(overlap, permitsActions: true)
            case .settled:
                ContentUnavailableView("No booking conflict to review", systemImage: "calendar.badge.checkmark")
            case nil:
                if !loadFailed { ProgressView("Checking the schedule") }
            }
        }
    }

    private var doneButton: some View {
        Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
    }

    private var useSelectedButton: some View {
        Button("Use Selected Change") { confirming = true }
            .disabled(selectedID == nil || !canAct)
            .accessibilityIdentifier("use-booking-resolution")
    }

    #if os(iOS)
    private var pinnedActions: some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                doneButton.buttonStyle(.bordered).fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 12)
                if case .competing = snapshot {
                    useSelectedButton.buttonStyle(.borderedProminent).fixedSize(horizontal: true, vertical: false)
                }
            }
            VStack(alignment: .trailing, spacing: 8) {
                doneButton.buttonStyle(.bordered)
                if case .competing = snapshot {
                    useSelectedButton.buttonStyle(.borderedProminent)
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }
    #endif

    private var canAct: Bool { writesEnabled() && !loadFailed && !refreshing && !saving }

    @ViewBuilder
    private func competing(_ edits: CompetingEdits) -> some View {
        Section {
            if let time = edits.priorTime {
                LabeledContent("Earlier time", value: conflictTimeLabel(time, locale: locale))
            }
            if let attendance = edits.attendance {
                Text(attendance)
            }
        } header: {
            Text(edits.name)
        }
        Section {
            ForEach(edits.choices) { choice in
                Button {
                    selectedID = choice.id
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(choice.title).font(.headline)
                            Text(choice.timing(locale: locale))
                            if choice.confirmed { Text("Time locked").foregroundStyle(.secondary) }
                            if let reason = choice.operation.reason { Text(reason).foregroundStyle(.secondary) }
                            if let roster = choice.operation.group {
                                Text(ListFormatter.localizedString(byJoining: roster.members.map(\.name)))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if selectedID == choice.id { Image(systemName: "checkmark").accessibilityHidden(true) }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selectedID == choice.id ? .isSelected : [])
            }
        } header: {
            Text("Competing Changes")
        } footer: {
            Text("Choose the schedule you want to keep. Attendance and payments stay as recorded.")
        }
        .disabled(!canAct)
        Section {
            ForEach(edits.booking.heldTimes.indices, id: \.self) { index in
                Text(conflictTimeLabel(edits.booking.heldTimes[index], locale: locale))
            }
        } header: {
            Text("Times on Hold")
        } footer: {
            Text("SlotIt keeps these times unavailable while the changes are in conflict.")
        }
        if let overlap = edits.overlap {
            overlaps(overlap, permitsActions: true)
        }
    }

    private func overlaps(_ review: OverlappingBookingReview, permitsActions: Bool) -> some View {
        Section {
            ForEach(review.bookings) { booking in
                VStack(alignment: .leading, spacing: 5) {
                    Text(booking.displayName).font(.headline)
                    ForEach(booking.state.occupiedTimes.indices, id: \.self) { index in
                        Text(conflictTimeLabel(booking.state.occupiedTimes[index], locale: locale))
                    }
                    if booking.state.phase == .confirmed {
                        Text("Time locked").foregroundStyle(.secondary)
                    }
                    if booking.hasAttendance {
                        Text("Attendance already recorded or awaiting review.").foregroundStyle(.secondary)
                    }
                    if booking.state.phase == .conflict && booking.id != (focus ?? bookingID) {
                        Button("Review This Visit’s Changes") { focusOn(booking.id) }.buttonStyle(.borderless)
                    } else if permitsActions && booking.state.canEdit && !booking.hasAttendance,
                              let time = booking.state.time {
                        Menu("Resolve This Overlap") {
                            if booking.state.phase != .confirmed {
                                Button("Move Visit…") { overlapAction = .init(booking: booking, review: review, intent: .move) }
                            }
                            Button("Cancel Visit…", role: .destructive) {
                                overlapAction = .init(booking: booking, review: review, intent: .cancel)
                            }
                        }
                        .accessibilityLabel("Resolve overlap for \(booking.displayName), \(conflictTimeLabel(time, locale: locale))")
                    }
                }
                .padding(.vertical, 3)
            }
        } header: {
            Text("Overlapping Visits")
        } footer: {
            Text("Move or cancel an affected visit to free its time. Review any overlaps that remain.")
        }
        .disabled(!canAct)
    }

    private func focusOn(_ id: UUID) {
        focus = id
        selectedID = nil
        reload()
    }

    private func reload(clearNotice: Bool = true) {
        if clearNotice { message = nil }
        refreshing = true
        request += 1
    }

    private func saveSelected() {
        guard canAct, case .competing(let edits) = snapshot, let selectedID else { return }
        saving = true
        defer { saving = false }
        do {
            try store.resolveBookingConflict(appointmentID: edits.booking.id, expectedHeads: edits.booking.headIDs,
                                             choosing: selectedID)
            #if os(macOS) && DEBUG && SLOTIT_DEVELOPMENT_SYNC
            developmentSync?.localEditCommitted()
            #endif
            finish(related: edits.overlap?.bookings.map(\.id) ?? [])
        } catch {
            if conflictReviewIsStale(error) {
                message = "The schedule changed. Review the latest choices before saving."
                reload(clearNotice: false)
            } else {
                saveError = conflictReviewError(error)
            }
        }
    }

    private func finish(related: [UUID]) {
        relatedIDs = related
        selectedID = nil
        message = "Schedule change saved on this device."
        onResolved()
        reload(clearNotice: false)
    }

    private func load() async {
        let generation = request
        let wanted = focus ?? bookingID
        let candidates = [wanted] + relatedIDs.filter { $0 != wanted }
        do {
            let result = try await reader.read { store in
                try Self.read(candidates, store: store)
            }
            guard !Task.isCancelled, generation == request else { return }
            if snapshot != result {
                selectedID = nil
                confirming = false
            }
            switch result {
            case .competing(let edits): focus = edits.booking.id
            case .overlap(let overlap): focus = overlap.bookingID
            case .settled: break
            }
            snapshot = result
            loadFailed = false
            refreshing = false
        } catch {
            guard !Task.isCancelled, generation == request else { return }
            message = "Couldn’t check the latest schedule."
            loadFailed = true
            refreshing = false
        }
    }

    private nonisolated static func read(_ candidates: [UUID], store: PracticeStore) throws -> Snapshot {
        let states = try store.bookingStates()
        guard let booking = candidates.compactMap({ id in states.first { $0.id == id } })
            .first(where: { $0.phase == .conflict || !$0.overlappingBookingIDs.isEmpty })
        else { return .settled }
        let overlap = try store.reviewOverlappingBookings(around: booking.id)
        guard booking.phase == .conflict else { return overlap.map(Snapshot.overlap) ?? .settled }
        let history = try store.bookingHistory(appointmentID: booking.id)
        let byID = Dictionary(uniqueKeysWithValues: history.map { ($0.id, $0) })
        let clients = try store.clients()
        let name = booking.group?.name ?? clients.first(where: { $0.id == booking.clientID })?.name ?? "Visit"
        let choices = booking.heads.map { head in
            let branch = ancestors(of: head.id, in: byID).union([head.id])
            let projected = BookingSchedule.project(history.filter { branch.contains($0.id) || $0.kind.isConfirmationChange })
            return Choice(operation: head, confirmed: projected.first?.phase == .confirmed,
                          skippedMissingTime: projected.first?.skippedMissingTime == true)
        }.sorted {
            ($0.operation.time.start, $0.title, $0.id.uuidString) < ($1.operation.time.start, $1.title, $1.id.uuidString)
        }
        let branches = booking.heads.map { ancestors(of: $0.id, in: byID) }
        let common = branches.first.map { first in branches.dropFirst().reduce(first) { $0.intersection($1) } } ?? []
        let superseded = Set(common.compactMap { byID[$0] }.flatMap(\.predecessors))
        let previous = common.subtracting(superseded).compactMap { byID[$0]?.time }
        let priorTime = previous.first.flatMap { first in previous.allSatisfy { $0 == first } ? first : nil }
        let attendance = attendanceDescription(booking, store: store)
        return .competing(CompetingEdits(booking: booking, name: name, priorTime: priorTime,
                                         choices: choices, attendance: attendance, overlap: overlap))
    }

    private nonisolated static func ancestors(of id: UUID, in byID: [UUID: BookingOperation]) -> Set<UUID> {
        var visited: Set<UUID> = []
        var remaining = Array(byID[id]?.predecessors ?? [])
        while let next = remaining.popLast() {
            if visited.insert(next).inserted { remaining.append(contentsOf: byID[next]?.predecessors ?? []) }
        }
        return visited
    }

    private nonisolated static func attendanceDescription(_ booking: BookingState, store: PracticeStore) -> String? {
        if let group = try? store.groupAttendanceReviews()[booking.id], group.blocksBookingEdit {
            if group.needsReview { return "Attendance for this visit also needs review." }
            if let decision = group.decision {
                switch decision.headcount {
                case 0: return "The visit is recorded as a no-show."
                case 1: return "Attendance shows one person came."
                default: return "Attendance shows \(decision.headcount) people came."
                }
            }
        }
        guard booking.group == nil, let solo = try? store.attendanceReview(appointmentID: booking.id) else { return nil }
        if solo.hasLedgerConflict || solo.hasPendingOutcome { return "Attendance for this visit also needs review." }
        return solo.decision.map { decision in
            switch decision.kind {
            case .attended: "Attendance has been recorded."
            case .noShow: "The visit is recorded as a no-show."
            case .lateCancellation: "A late cancellation is recorded."
            case .onTimeCancellation, .professionalCancellation: "A cancellation is recorded."
            }
        }
    }
}

func conflictTimeLabel(_ time: AppointmentTime, locale: Locale) -> String {
    let format = Date.FormatStyle(locale: locale, timeZone: time.zone).weekday(.abbreviated).month(.abbreviated).day().year().hour().minute()
    return "\(time.start.formatted(format)) · \(time.duration) min"
}

func conflictReviewIsStale(_ error: Error) -> Bool {
    (error as? BookingError) == .appointmentChanged || (error as? ScheduleError) == .appointmentUnavailable ||
        (error as? PracticeRevisionConflict) == .headsChanged
}

func conflictReviewError(_ error: Error) -> String {
    if let conflict = error as? PracticeRevisionConflict { return conflict.localizedDescription }
    switch error as? BookingError {
    case .visitHasRecordedOutcome: return "Review the recorded attendance before changing this visit."
    case .confirmedVisitLocked: return "This visit’s time is locked. Review another visit in the overlap."
    case .unresolvedConflict: return "A booking still has competing changes. Review those changes first."
    case .sameDayVisitNeedsReview: return "Review the standing visits on the new date before saving."
    default: break
    }
    return switch error as? ScheduleError {
    case .overlap(let name): "The proposed time overlaps a visit with \(name). Choose another time or resolve that overlap."
    case .standingOverlap(let name): "The proposed time overlaps a standing visit with \(name). Choose another time."
    case .trainerBlocked: "The proposed time overlaps a blackout. Choose another time."
    case .outsideClientAvailability, .clientInactive: "Choose a time when the client is available."
    case .invalidTime: "Choose another date or time."
    default: "Try again."
    }
}

extension View {
    func conflictSheetSize() -> some View {
        #if os(macOS)
        frame(minWidth: 490, minHeight: 510)
        #else
        self
        #endif
    }
}
