import SwiftUI
import SlotItDomain
import SlotItStore

struct VisitPaymentReview: View {
    let practice: CalendarPractice
    let appointment: Appointment

    @Environment(\.dismiss) private var dismiss
    @State private var lines: [VisitPaymentLine] = []
    @State private var purchase: PurchaseRequest?
    @State private var waiver: VisitPaymentLine?
    @State private var loading = true
    @State private var loadFailed = false
    @State private var notice: String?
    @State private var error: String?
    @State private var requestID = UUID()

    private struct PurchaseRequest: Identifiable {
        let line: VisitPaymentLine
        let offer: GroupPurchaseOffer
        var id: VisitPaymentLine.ID { line.id }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Review Payment").font(.headline).accessibilityAddTraits(.isHeader)
            let format = Date.FormatStyle(calendar: practice.calendar, timeZone: appointment.time.zone)
            Text(appointment.displayName).lineLimit(2)
            Text("\(appointment.time.start.formatted(format.weekday(.abbreviated).month(.abbreviated).day().hour().minute())) · \(appointment.time.duration) minutes")
                .foregroundStyle(.secondary)
            if loading {
                ProgressView("Checking payment…")
            } else if loadFailed {
                Button("Try Again") { load() }
            } else if lines.isEmpty {
                Text("There’s no payment to apply to this visit.").foregroundStyle(.secondary)
            } else {
                ViewThatFits(in: .vertical) {
                    paymentLines
                    ScrollView { paymentLines }
                }
                .frame(maxHeight: 325)
            }
            if let notice {
                Text(notice).font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(22)
        .frame(width: 510)
        .task { load() }
        .sheet(item: $purchase) { request in
            GroupPurchaseEditor(practice: practice, account: request.line.account, offer: request.offer,
                                package: request.line.required) {
                load(message: "Purchase recorded. Review the available credit for this visit.")
            }
        }
        .alert("Waive Overage?", isPresented: Binding(get: { waiver != nil }, set: { if !$0 { waiver = nil } }),
               presenting: waiver) { line in
            Button("Cancel", role: .cancel) {}
            Button("Waive Overage") { if let preview = line.waiver { settle(.overage(preview)) } }
        } message: { line in
            if let used = line.used { Text("Keep the session already used from \(used.label).") }
        }
        .saveError($error)
    }

    private var paymentLines: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(lines) { line in
                if line.id != lines.first?.id { Divider() }
                paymentRow(line)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func paymentRow(_ line: VisitPaymentLine) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(line.name).font(.subheadline.weight(.semibold))
            if case .personal(let id) = line.account, let details = practice.clientSidebarDetails[id] {
                Text(details).font(.caption).foregroundStyle(.secondary)
            }
            Text(accountDescription(line)).font(.callout).foregroundStyle(.secondary)
            Text(creditDescription(line)).fixedSize(horizontal: false, vertical: true)
            if line.settlement != nil || line.status == .needsPayment || line.status == .overage {
                HStack {
                    if let settlement = line.settlement {
                        Button("Apply Prepaid Session") { settle(settlement) }
                            .accessibilityLabel("Apply Prepaid Session for \(line.name)")
                    } else {
                        Button("Record Purchase…") { openPurchase(for: line) }
                            .accessibilityLabel("Record Purchase for \(line.name)")
                    }
                    if line.waiver != nil {
                        Button("Waive Overage…") { waiver = line }
                    }
                }
            }
        }
    }

    private func accountDescription(_ line: VisitPaymentLine) -> String {
        let title: String
        switch line.account {
        case .group, .groupBuyer: title = "Group visit"
        case .personal: title = line.isHost ? "Host balance" : "Personal balance"
        }
        guard line.status != .noCharge else { return title }
        let count = line.required.people
        return "\(title) · \(count) \(count == 1 ? "person" : "people") billed"
    }

    private func creditDescription(_ line: VisitPaymentLine) -> String {
        let available = line.available.map { package in
            line.availableOwnerName.map { "\($0)’s \(package.label) package" } ?? package.label
        }
        switch line.status {
        case .noCharge:
            return "No charge."
        case .waived:
            return line.used.map { "Overage waived. Used 1 session from \($0.label)." } ?? "Overage waived."
        case .covered:
            return line.used.map { "Used 1 session from \($0.label)." } ?? "Payment applied."
        case .needsPayment:
            return available.map { "Available to apply · 1 session from \($0)." }
                ?? "No eligible prepaid sessions."
        case .overage:
            guard let used = line.used else { return "Overage needs review." }
            if let available {
                return "Return 1 session to \(used.label) and use 1 from \(available)."
            }
            return "Used 1 session from \(used.label). No eligible prepaid sessions cover the full visit."
        }
    }

    private func openPurchase(for line: VisitPaymentLine) {
        do {
            purchase = PurchaseRequest(line: line, offer: try practice.store.packagePurchaseOffer(for: line.account))
        } catch {
            self.error = "SlotIt couldn’t open pricing for \(line.name). Try again."
        }
    }

    private func load(message: String? = nil) {
        do {
            lines = try practice.store.reviewVisitPayment(for: appointment)
            notice = message
            loadFailed = false
        } catch {
            lines = []
            notice = saveMessage(error)
            loadFailed = true
        }
        loading = false
    }

    private func settle(_ settlement: VisitPaymentLine.Settlement) {
        do {
            switch settlement {
            case .solo(let preview):
                try practice.correctAttendance(preview, id: requestID)
            case .shared(let session, let preview):
                if case .review = try practice.saveGroupAttendance(preview, in: session, id: requestID) {
                    load(message: "The available sessions changed. Review the updated payment.")
                    return
                }
            case .overage(let preview):
                try practice.saveGroupOverages(preview)
            }
            requestID = UUID()
            load()
        } catch AttendanceError.outcomeChanged {
            load(message: "The visit or its sessions changed. Review the updated payment.")
        } catch BookingError.appointmentChanged {
            load(message: "The visit changed. Review the updated payment.")
        } catch {
            self.error = saveMessage(error)
        }
    }
}
