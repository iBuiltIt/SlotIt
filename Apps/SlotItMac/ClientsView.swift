import SwiftUI
import SlotItDomain
import SlotItStore

struct PurchaseDraft {
    let id = UUID()
    var date = Date.now
    var sessions = ""
    var amount = ""

    var sessionCount: Int? {
        guard let count = Int(sessions.trimmingCharacters(in: .whitespacesAndNewlines)), count > 0 else { return nil }
        return count
    }

    func amountInCents(locale: Locale) -> Int? {
        let text = amount.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = text.components(separatedBy: locale.decimalSeparator ?? ".")
        guard parts.count <= 2,
              parts.allSatisfy({ $0.allSatisfy { $0.isASCII && $0.isNumber } }),
              parts.contains(where: { !$0.isEmpty })
        else { return nil }
        let dollars = parts[0].isEmpty ? "0" : parts[0]
        let fraction = parts.count == 2 ? parts[1] : ""
        guard fraction.count <= 2 else { return nil }
        return Int(dollars + fraction.padding(toLength: 2, withPad: "0", startingAt: 0))
    }

    func purchase(timeZone: TimeZone, locale: Locale) throws -> SessionPurchase {
        guard let sessionCount, let amount = amountInCents(locale: locale) else { throw AttendanceError.invalidEntry }
        let date = try AppointmentTime(day: date, minuteOfDay: 720, zone: timeZone, duration: 1).civilDate
        return SessionPurchase(date: date, sessions: sessionCount, amount: amount)
    }
}

func sessionCountText(_ quarterUnits: Int) -> String {
    (Double(quarterUnits) / 4).formatted()
}

struct ClientProfileDraft {
    let clientID: UUID
    let revisionID: UUID
    var name: String
    var details: ClientDetails

    init(_ profile: ClientProfile) {
        clientID = profile.client.id
        revisionID = profile.revisionID
        name = profile.client.name
        details = profile.details
    }
}

struct ClientsView: View {
    let practice: CalendarPractice
    let clientID: UUID?
    let selectClient: (UUID) -> Void
    let profileDraft: (UUID) -> Binding<ClientProfileDraft?>
    let openSessionLog: (UUID) -> Void

    var body: some View {
        if practice.clients.isEmpty {
            ContentUnavailableView("No clients", systemImage: "person.2",
                                   description: Text("Add a client from the calendar to get started."))
        } else {
            HStack(spacing: 0) {
                clientList
                Divider()
                if let client = practice.clients.first(where: { $0.id == clientID }) {
                    ClientProfileView(practice: practice, client: client, draft: profileDraft(client.id),
                                      openSessionLog: { openSessionLog(client.id) })
                        .id(client.id)
                } else {
                    ContentUnavailableView("Select a client", systemImage: "person.crop.circle")
                }
            }
        }
    }

    private var clientList: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(practice.clients) { client in
                        Button { selectClient(client.id) } label: {
                            Text(client.name)
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .background(client.id == clientID ? Color.accentColor.opacity(0.16) : .clear,
                                    in: RoundedRectangle(cornerRadius: 5))
                        .accessibilityAddTraits(client.id == clientID ? .isSelected : [])
                        .id(client.id)
                    }
                }
                .padding(8)
            }
            .onAppear { if let clientID { scroll.scrollTo(clientID) } }
            .onChange(of: clientID) { _, id in if let id { scroll.scrollTo(id) } }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Clients")
        .frame(width: 204)
        .background(.quaternary.opacity(0.35))
    }
}

private struct ClientProfileView: View {
    let practice: CalendarPractice
    let client: Client
    @Binding var draft: ClientProfileDraft?
    let openSessionLog: () -> Void
    @State private var profile: ClientProfile?
    @State private var loadFailed = false
    @State private var addingSessions = false
    @State private var error: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    Text(client.name).font(.title2.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                        .lineLimit(1)
                    Spacer()
                    Button("Session Log", action: openSessionLog)
                    Button("Add Sessions…") { addingSessions = true }
                }
                balance
                Divider()
                if let profile {
                    HStack {
                        Text("Profile").font(.headline).accessibilityAddTraits(.isHeader)
                        Spacer()
                        if draft == nil {
                            Button("Edit Profile") { draft = ClientProfileDraft(profile) }
                        }
                    }
                    if let draft = Binding($draft) {
                        profileEditor(draft)
                    } else {
                        profileDetails(profile.details)
                    }
                } else if loadFailed {
                    HStack {
                        Text("Couldn’t open the profile.")
                        Button("Try Again", action: load)
                    }
                } else {
                    ProgressView("Opening profile…")
                }
            }
            .padding(22)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task { load() }
        .sheet(isPresented: $addingSessions) { AddSessionsView(practice: practice, client: client) }
        .saveError($error)
    }

    @ViewBuilder
    private var balance: some View {
        if let balance = practice.sessionBalances[client.id] {
            HStack(spacing: 12) {
                stat("Bought", value: balance.purchased.formatted())
                stat("Used", value: sessionCountText(balance.usedQuarterUnits))
                stat("Remaining", value: sessionCountText(balance.remainingQuarterUnits))
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Sessions")
        } else {
            HStack {
                Text("Balance unavailable").foregroundStyle(.secondary)
                Button("Try Again") { practice.refreshBalance(for: client.id) }
            }
        }
    }

    private func stat(_ label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(value).font(.title2.weight(.semibold)).monospacedDigit()
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(value)
    }

    private func profileDetails(_ details: ClientDetails) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 12) {
            detail("Nickname", details.nickname)
            detail("Address", details.address)
            detail("Phone", details.phone)
            detail("Email", details.email)
            detail("Notes", details.notes)
        }
    }

    private func detail(_ label: String, _ value: String?) -> some View {
        GridRow(alignment: .top) {
            Text(label).foregroundStyle(.secondary)
            Text(value ?? "—").textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func profileEditor(_ fields: Binding<ClientProfileDraft>) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Form {
                TextField("Name", text: fields.name)
                TextField("Nickname", text: text(fields.details.nickname))
                TextField("Address", text: text(fields.details.address), axis: .vertical)
                TextField("Phone", text: text(fields.details.phone))
                TextField("Email", text: text(fields.details.email))
                TextField("Notes", text: text(fields.details.notes), axis: .vertical)
            }
            HStack {
                Spacer()
                Button("Cancel") {
                    draft = nil
                    load()
                }
                Button("Save Profile") { save(fields.wrappedValue) }
                    .buttonStyle(.borderedProminent)
                    .disabled(fields.wrappedValue.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private func text(_ value: Binding<String?>) -> Binding<String> {
        Binding(get: { value.wrappedValue ?? "" }, set: { value.wrappedValue = $0.isEmpty ? nil : $0 })
    }

    private func load() {
        profile = try? practice.store.clientProfile(id: client.id)
        loadFailed = profile == nil
    }

    private func save(_ draft: ClientProfileDraft) {
        do {
            profile = try practice.saveClientProfile(draft)
            self.draft = nil
        } catch {
            self.error = saveMessage(error)
        }
    }
}

private struct AddSessionsView: View {
    let practice: CalendarPractice
    let client: Client
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @State private var draft = PurchaseDraft()
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add Sessions").font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text(client.name).foregroundStyle(.secondary)
            Form {
                DatePicker("Purchase date", selection: $draft.date, displayedComponents: .date)
                TextField("Session count", text: $draft.sessions)
                TextField("Charge (\(PracticeBilling.currency))", text: $draft.amount)
            }
            if !draft.sessions.isEmpty && draft.sessionCount == nil {
                Text("Enter a whole number of sessions.").foregroundStyle(.secondary)
            } else if !draft.amount.isEmpty && draft.amountInCents(locale: locale) == nil {
                Text("Enter a CAD amount with up to two decimal places.").foregroundStyle(.secondary)
            } else {
                Text("Charge is the total paid, including tax.").foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Record Purchase", action: recordPurchase)
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft.sessionCount == nil || draft.amountInCents(locale: locale) == nil)
            }
        }
        .padding(22)
        .frame(width: 410)
        .saveError($error)
    }

    private func recordPurchase() {
        do {
            let purchase = try draft.purchase(timeZone: practice.store.timeZone, locale: locale)
            try practice.recordPurchase(purchase, clientID: client.id, id: draft.id)
            dismiss()
        } catch AttendanceError.invalidEntry {
            error = "Check the purchase date, session count, and charge."
        } catch {
            self.error = saveMessage(error)
        }
    }
}

struct SessionLogView: View {
    let practice: CalendarPractice
    let clientID: UUID
    @State private var entries: [SessionLogEntry]?
    @State private var loadFailed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Session Log").font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                if let client = practice.clients.first(where: { $0.id == clientID }) {
                    Text(client.name).foregroundStyle(.secondary)
                }
            }
            .padding(22)
            Divider()
            if let entries {
                if entries.isEmpty {
                    ContentUnavailableView("No sessions recorded", systemImage: "list.bullet")
                } else {
                    List(entries, rowContent: row).listStyle(.inset)
                }
            } else if loadFailed {
                ContentUnavailableView {
                    Label("Couldn’t open the session log", systemImage: "list.bullet")
                } actions: {
                    Button("Try Again", action: load)
                }
            } else {
                ProgressView("Opening session log…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task { load() }
    }

    private func load() {
        entries = try? practice.store.sessionLog(for: clientID)
        loadFailed = entries == nil
    }

    private func row(_ entry: SessionLogEntry) -> some View {
        let info = activity(entry.activity)
        return HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(info.title).font(.body.weight(.medium))
                Text(info.detail).foregroundStyle(.secondary)
            }
            Spacer()
            Text(dateLabel(entry.date)).foregroundStyle(.secondary)
        }
        .padding(.vertical, 5)
        .accessibilityElement(children: .combine)
    }

    private func activity(_ activity: SessionLogEntry.Activity) -> (title: String, detail: String) {
        switch activity {
        case .purchase(let purchase):
            return ("Purchase", "\(sessionLabel(purchase.sessions * 4)) added · \(amountLabel(purchase.amount))")
        case .refund(let refund):
            return ("Refund", "\(sessionLabel(refund.sessions * 4)) returned · \(amountLabel(refund.amount))")
        case .visit(let decision):
            let time = decision.actual ?? decision.scheduled
            let start = time.start.formatted(Date.FormatStyle(calendar: practice.calendar, timeZone: time.zone).hour().minute())
            let title = switch decision.kind {
            case .attended: "Attended"
            case .noShow: "No Show"
            case .onTimeCancellation: "Cancelled in time"
            case .lateCancellation: "Late cancellation"
            case .professionalCancellation: "Cancelled by trainer"
            }
            return (title, "\(start) · \(time.duration) min · \(sessionLabel(decision.quarterUnits)) used")
        }
    }

    private func sessionLabel(_ quarterUnits: Int) -> String {
        let number = sessionCountText(quarterUnits)
        return quarterUnits == 4 ? "\(number) session" : "\(number) sessions"
    }

    private func amountLabel(_ cents: Int) -> String {
        (Decimal(cents) / 100).formatted(.currency(code: PracticeBilling.currency))
    }

    private func dateLabel(_ date: String) -> String {
        let zone = practice.store.timeZone
        let time = try? AppointmentTime(civilDate: date, minuteOfDay: 720, zone: zone, duration: 1)
        return time?.start.formatted(Date.FormatStyle(calendar: practice.calendar, timeZone: zone).year().month(.abbreviated).day()) ?? date
    }
}
