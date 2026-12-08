#if DEBUG || SLOTIT_CUSTOMER_SYNC
import Foundation
import SlotItDomain
import SlotItStore
import SwiftUI

#if DEBUG
struct MacPrepaidReviewTrial: Sendable {
    let workspaceID: UUID
    let scenario: PracticePrepaidReviewVerification.Scenario

    static let current = selected(arguments: ProcessInfo.processInfo.arguments, bundleIdentifier: Bundle.main.bundleIdentifier)
    static var isRequested: Bool {
        PracticePrepaidReviewVerification.Scenario.isRequested(in: ProcessInfo.processInfo.arguments)
    }

    static func selected(arguments: [String], bundleIdentifier: String?) -> Self? {
        guard bundleIdentifier == "dev.slotit.KeyboardVerification", !arguments.contains("--development-sync"),
              let selection = PracticePrepaidReviewVerification.Scenario.selection(in: arguments)
        else { return nil }
        return Self(workspaceID: selection.workspaceID, scenario: selection.scenario)
    }

    func storeURL(in support: URL = .applicationSupportDirectory) throws -> URL {
        try PracticePrepaidReviewVerification.storeURL(for: workspaceID, in: support)
    }

    func open(in support: URL = .applicationSupportDirectory, now: @escaping @Sendable () -> Date = Date.init) throws
        -> (store: PracticeStore, url: URL) {
        let url = try storeURL(in: support)
        return (try PracticePrepaidReviewVerification.open(at: url, workspaceID: workspaceID, scenario: scenario, now: now), url)
    }
}
#endif

struct MacPrepaidSessionReview: View {
    struct Comparison: Equatable, Sendable {
        struct Visit: Identifiable, Equatable, Sendable {
            let id: UUID
            let name: String
            let time: AppointmentTime
            let actualTime: AppointmentTime?

            static func label(for time: AppointmentTime, locale: Locale) -> String {
                let date = Date.FormatStyle(locale: locale, timeZone: time.zone)
                    .weekday(.wide).month(.wide).day().hour().minute().timeZone(.specificName(.short))
                let clock = Date.FormatStyle(locale: locale, timeZone: time.zone).hour().minute().timeZone(.specificName(.short))
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = time.zone
                let end = time.end.formatted(calendar.isDate(time.start, inSameDayAs: time.end) ? clock : date)
                return "\(time.start.formatted(date)) – \(end)"
            }
        }

        let boundReview: PracticePrepaidSessionReview
        let visits: [Visit]
        let paymentExplanation: String
    }

    static func reviewAccess(for attendance: SoloAttendanceTrialAccess?) -> PrepaidSessionReviewAccess? {
        let connected = attendance.flatMap(PrepaidSessionReviewAccess.connected)
        #if DEBUG
        return connected ?? MacPrepaidReviewTrial.current.map { .local(workspaceID: $0.workspaceID, scenario: $0.scenario) }
        #else
        return connected
        #endif
    }

    nonisolated static func comparison(for visitID: UUID, access: PrepaidSessionReviewAccess,
                           in store: PracticeStore) throws -> Comparison? {
        guard let booking = try store.bookingStates().first(where: { $0.id == visitID }),
              let candidate = PrepaidSessionReviewAccess.Candidate(booking), let review = try access.review(candidate, in: store)
        else { return nil }
        let names = Dictionary(uniqueKeysWithValues: try store.clients().map { ($0.id, $0.name) })
        let visits = review.claims.compactMap { claim in
            names[claim.clientID].map {
                Comparison.Visit(id: claim.visitID, name: $0, time: claim.decision.scheduled, actualTime: claim.decision.actual)
            }
        }.sorted { $0.time.start < $1.time.start }
        guard visits.count == 2 else { return nil }
        return Comparison(boundReview: review, visits: visits,
                          paymentExplanation: paymentExplanation(for: review, names: names, in: store))
    }

    nonisolated private static func paymentExplanation(for review: PracticePrepaidSessionReview,
                                           names: [UUID: String], in store: PracticeStore) -> String {
        switch review {
        case .direct:
            return "Both visits used the same session from one purchase."
        case .transfer(let bound):
            let review = bound.review
            if review.claims.contains(where: { $0.evidence.transferID == review.purchaseID }) {
                return "The same session was used for one visit and transferred to pay for the other."
            }
            let purchase = (try? store.packagePurchaseVersion(id: review.purchaseID))?.purchase
            if let buyer = purchase.flatMap({ names[$0.groupID] }) {
                return "A session \(buyer) paid for was transferred to both clients."
            }
            return "The same paid session was transferred to both clients."
        case .reuse:
            return "One session from a group package was returned to the balance and used again for both visits."
        }
    }

    let visitID: UUID
    let access: PrepaidSessionReviewAccess
    let store: PracticeStore
    let reader: PracticeReader
    let ledgerRevision: Int
    let planningRevision: Int
    let onSaved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var scenePhase
    @State private var comparison: Comparison?
    @State private var selected: UUID?
    @State private var checking = true
    @State private var message: String?
    @State private var loadID = UUID()
    @State private var saveID = UUID()

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Which visit should this payment cover?").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    if let message { Text(message).foregroundStyle(.secondary) }
                    if checking {
                        ProgressView("Checking both visits…")
                    } else if let comparison {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(verbatim: comparison.paymentExplanation)
                            Text("Both visits stay attended. The other visit will need payment.")
                        }
                        ForEach(comparison.visits) { visit in option(visit) }
                    } else {
                        Text("There’s no choice available for these visits.")
                        Button("Check Again") { reload() }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
            Divider()
            HStack {
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save Choice", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(selected == nil || comparison == nil || checking || !access.isAvailable())
                    .accessibilityIdentifier("save-prepaid-session-choice")
            }
            .padding()
        }
        .frame(minWidth: 500, minHeight: 360)
        .privacySensitive()
        .task(id: loadID) { await load() }
        .onChange(of: [ledgerRevision, planningRevision]) { reload() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { reload() }
        }
    }

    private func option(_ visit: Comparison.Visit) -> some View {
        Button {
            if selected != visit.id { saveID = UUID() }
            selected = visit.id
            message = nil
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: selected == visit.id ? "largecircle.fill.circle" : "circle").accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(visit.name).font(.headline)
                    Text(Comparison.Visit.label(for: visit.time, locale: locale))
                    if let actual = visit.actualTime, actual != visit.time {
                        let label = Comparison.Visit.label(for: actual, locale: locale)
                        Text("Actual visit · \(label)").foregroundStyle(.secondary)
                    }
                    Text(paymentPreview(for: visit.id)).foregroundStyle(.secondary)
                    if let effect = comparison?.boundReview.transferEffect(keeping: visit.id) {
                        Text(effect).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected == visit.id ? .isSelected : [])
    }

    private func paymentPreview(for id: UUID) -> String {
        guard let selected else { return "Attended" }
        return selected == id ? "Attended · Keeps the prepaid session" : "Attended · Needs separate payment"
    }

    private func reload(message: String? = nil) {
        checking = true
        self.message = message
        loadID = UUID()
    }

    private func load() async {
        let requested = loadID
        do {
            let value = try await reader.read { [visitID, access] store in
                try Self.comparison(for: visitID, access: access, in: store)
            }
            guard !Task.isCancelled, loadID == requested else { return }
            if comparison != value {
                selected = nil
                saveID = UUID()
            }
            comparison = value
            checking = false
        } catch {
            guard !Task.isCancelled, loadID == requested else { return }
            comparison = nil
            selected = nil
            saveID = UUID()
            checking = false
            message = "Couldn’t check the latest records for both visits."
        }
    }

    private func save() {
        guard access.isAvailable(), !checking, let comparison, let selected else { return }
        do {
            try access.save(comparison.boundReview, selected, saveID, store)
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
