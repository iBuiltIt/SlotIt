import SlotItDomain
import SlotItStore
import SwiftUI

struct BillingPolicyConflictReview: View {
    let store: PracticeStore
    let reader: PracticeReader
    let client: Client?
    var visit: Appointment?
    var includesPracticeDefaults = true
    var writesEnabled: () -> Bool = { true }
    var verify: () throws -> Void = {}
    let onResolved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var review: BillingPolicyFieldReview?
    @State private var scope = Scope.practice
    @State private var selected: UUID?
    @State private var loading = true
    @State private var loadID = UUID()
    @State private var message: String?

    private enum Scope: Sendable {
        case practice, client(UUID), visit(UUID)
    }

    var body: some View {
        NavigationStack {
            Form {
                if let message { Text(message).foregroundStyle(.secondary) }
                if loading {
                    ProgressView("Checking billing settings…")
                } else if let review {
                    Section(subjectName) {
                        Text(fieldLabel(review.field)).font(.headline)
                        ForEach(Array(review.alternatives.enumerated()), id: \.offset) { _, option in
                            if let id = option.revisionIDs.min(by: { $0.uuidString < $1.uuidString }) {
                                Button {
                                    selected = id
                                } label: {
                                    Label(valueLabel(option.value),
                                          systemImage: selected == id ? "largecircle.fill.circle" : "circle")
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(selected == id ? .isSelected : [])
                            }
                        }
                    }
                } else if message == nil {
                    Text("The billing settings are up to date.")
                } else {
                    Button("Try Again") { reload() }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Review Billing Conflict")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save Choice", action: save)
                        .disabled(review == nil || selected == nil || loading || !writesEnabled())
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 340)
        #endif
        .privacySensitive()
        .task(id: loadID) { await load() }
    }

    private var subjectName: String {
        switch scope {
        case .practice: "Account defaults"
        case .client: client?.name ?? "Client"
        case .visit: visit?.billingReviewTitle ?? "Visit guest"
        }
    }

    private func load() async {
        let id = client?.id
        let visitID = visit?.id
        let includesPractice = includesPracticeDefaults
        do {
            let pending = try await reader.read { store -> (BillingPolicyFieldReview?, Scope) in
                if includesPractice, let practice = try store.billingPolicyFieldReviews().first { return (practice, .practice) }
                if let id, let client = try store.billingPolicyFieldReviews(clientID: id).first { return (client, .client(id)) }
                if let visitID { return (try store.billingPolicyFieldReviews(appointmentID: visitID).first, .visit(visitID)) }
                return (nil, .practice)
            }
            guard !Task.isCancelled else { return }
            review = pending.0
            scope = pending.1
            loading = false
        } catch {
            guard !Task.isCancelled else { return }
            message = "Couldn’t check the saved billing settings."
            loading = false
        }
    }

    private func save() {
        guard writesEnabled(), let review, let selected else { return }
        do {
            try verify()
            switch scope {
            case .practice: try store.resolveBillingPolicyField(review, keeping: selected)
            case .client(let id): try store.resolveBillingPolicyField(review, keeping: selected, clientID: id)
            case .visit(let id): try store.resolveBillingPolicyField(review, keeping: selected, appointmentID: id)
            }
            onResolved()
            reload()
        } catch AttendanceError.outcomeChanged {
            reload("The billing settings changed. Review the latest choices.")
        } catch {
            reload("Couldn’t save your choice. Try again.")
        }
    }

    private func reload(_ message: String? = nil) {
        self.message = message
        review = nil
        selected = nil
        loading = true
        loadID = UUID()
    }

    private func fieldLabel(_ field: BillingPolicyField) -> String {
        switch field {
        case .visitRate: "Visit rate"
        case .guestPrice: "Guest price"
        case .guestUsage: "Sessions used by a guest"
        case .allowsLateCancellationCharge: "Charge for late cancellations"
        case .allowsNoShowCharge: "Charge for missed visits"
        case .guestAttending: "Guest attendance"
        case .tracksPayments: "Track payments"
        }
    }

    private func valueLabel(_ value: BillingPolicyValue) -> String {
        let inherited: String?
        switch scope {
        case .practice: inherited = nil
        case .client: inherited = "Use the account default"
        case .visit: inherited = "Use the saved guest terms"
        }
        switch value {
        case .amount(let cents):
            return cents.map { (Decimal($0) / 100).formatted(.currency(code: PracticeBilling.currency)) } ?? inherited ?? "No price set"
        case .usage(let usage):
            return switch usage {
            case nil: inherited ?? "No extra sessions"
            case .some(.none): "No extra sessions"
            case .some(.quarter): "Quarter session"
            case .some(.half): "Half session"
            case .some(.one): "One session"
            }
        case .permitsCharge(let allowed):
            return allowed ? "Allow a charge" : "Keep this free"
        case .guestAttending(let attending):
            return attending ? "Include the guest" : "Remove the guest"
        case .tracksPayments(let tracks):
            return tracks ? "Track payments" : "Turn off payment tracking"
        }
    }
}

struct BillingPolicyConflictButton: View {
    let store: PracticeStore
    let reader: PracticeReader
    let revision: Int
    let isAvailable: () -> Bool
    let verify: () throws -> Void
    let didSave: () -> Void

    @State private var subjects: [Subject] = []
    @State private var selected: Subject?

    private struct Subject: Identifiable {
        enum ID: Hashable { case practice, client(UUID), visit(UUID) }
        var client: Client?
        var visit: Appointment?
        var id: ID {
            if let visit { return .visit(visit.id) }
            return client.map { .client($0.id) } ?? .practice
        }
        var title: String { visit?.billingReviewTitle ?? client?.name ?? "Account defaults" }
    }

    var body: some View {
        Group {
            if !subjects.isEmpty {
                Menu("Review Billing Settings…") {
                    ForEach(subjects) { subject in
                        Button(subject.title) { selected = subject }
                    }
                }
                .disabled(!isAvailable())
            }
        }
        .task(id: revision) {
            guard let current = try? await reader.read({ try $0.billingPolicyReviewSubjects() }), !Task.isCancelled else { return }
            let practice: [Subject] = current.practice ? [.init()] : []
            subjects = practice + current.clients.map { Subject(client: $0) } + current.visits.map { Subject(visit: $0) }
        }
        .sheet(item: $selected) { subject in
            BillingPolicyConflictReview(store: store, reader: reader, client: subject.client, visit: subject.visit,
                includesPracticeDefaults: subject.id == .practice, writesEnabled: isAvailable, verify: verify, onResolved: didSave)
        }
    }
}

private extension Appointment {
    var billingReviewTitle: String {
        let date = time.start.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, timeZone: time.zone))
        return "\(displayName), \(date)"
    }
}
