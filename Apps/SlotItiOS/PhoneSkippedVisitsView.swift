import SlotItDomain
import SlotItStore
import SwiftUI

struct PhoneSkippedVisitsView: View {
    let practice: PhonePractice
    let date: Date
    let onSave: (PhoneStandingChange) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var state = LoadState.loading
    @State private var review: PhoneSkippedVisit?
    @State private var reload = 0

    private enum LoadState {
        case loading
        case loaded([PhoneSkippedVisit])
        case failed
    }

    var body: some View {
        NavigationStack {
            List {
                switch state {
                case .loading:
                    ProgressView("Loading skipped repeats…")
                case .loaded(let rows) where rows.isEmpty:
                    ContentUnavailableView("No Skipped Repeats to Restore", systemImage: "calendar.badge.minus")
                        .accessibilityIdentifier("standing.skipped.empty")
                case .loaded(let rows):
                    ForEach(rows) { row in
                        Button { review = row } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(row.visit.slot.displayName).font(.headline)
                                Text(PhoneStandingFormatting.dateTime(row.time)).foregroundStyle(.secondary)
                            }
                            .accessibilityElement(children: .combine)
                        }
                        .accessibilityIdentifier("standing.skipped.\(row.id.uuidString)")
                    }
                case .failed:
                    Section {
                        Text("Couldn’t load skipped repeats.").accessibilityIdentifier("standing.skipped.error")
                        Button("Try Again") { reload += 1 }
                    }
                }
            }
            .navigationTitle("Skipped Repeats")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("standing.skipped.done")
                }
            }
        }
        .task(id: reload) { await load() }
        .sheet(item: $review, onDismiss: { reload += 1 }) { row in
            PhoneStandingSkipReview(practice: practice, action: .restore(row.visit, revisionIDs: row.heads), onSave: onSave)
        }
    }

    private func load() async {
        state = .loading
        let date = date
        do {
            let loaded = try await practice.reader.read { try PhoneSkippedVisit.read(on: date, from: $0) }
            if !Task.isCancelled { state = .loaded(loaded) }
        } catch {
            if !Task.isCancelled { state = .failed }
        }
    }
}

struct PhoneSkippedVisit: Identifiable, Sendable {
    let visit: StandingVisit
    let time: AppointmentTime
    let heads: Set<UUID>

    var id: UUID { visit.id }

    static func read(on date: Date, from store: PracticeStore) throws -> [Self] {
        let snapshot = try store.workspaceSnapshot()
        let skips = Dictionary(uniqueKeysWithValues: snapshot.bookings.filter(\.canRestoreStandingProposal).map { ($0.id, $0) })
        let candidates = snapshot.standingSlots.compactMap { slot in
            slot.deletedOn == nil ? slot.visit(on: date) : nil
        }
        // A revised slot can keep a skip's occurrence ID on its new date.
        // Leave an ambiguous series out of the restore choices.
        let byID = Dictionary(grouping: candidates, by: \.id)
        return byID.values.compactMap { visits -> Self? in
            guard visits.count == 1, let visit = visits.first, let time = visit.time,
                  let skip = skips[visit.id], !skip.headIDs.isEmpty,
                  visit.slot.isActive(on: visit.civilDate), visit.slot.group?.id == skip.group?.id,
                  snapshot.groupAttendanceReviews[visit.id]?.blocksBookingEdit != true else { return nil }
            return Self(visit: visit, time: time, heads: skip.headIDs)
        }.sorted { ($0.time.start, $0.id.uuidString) < ($1.time.start, $1.id.uuidString) }
    }
}
