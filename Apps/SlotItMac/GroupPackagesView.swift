import SwiftUI
import SlotItDomain

struct GroupPackagesView: View {
    let practice: CalendarPractice
    let group: ClientGroup
    let memberID: UUID
    let archived: Bool

    @State private var history: [GroupPurchaseRecord]?
    @State private var balances: [GroupPackage: Int]?
    @State private var request: GroupPurchaseRequest?
    @State private var showsHistory = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Packages").font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Group Purchase History") {
                    reloadHistory()
                    showsHistory = history != nil
                }
                if !archived {
                    Button("Buy Sessions…", action: openPurchase)
                }
            }
            if let balances, !balances.isEmpty {
                ForEach(balances.keys.sorted { ($0.duration, $0.people) < ($1.duration, $1.people) }, id: \.self) { package in
                    let balance = balances[package, default: 0]
                    PackageDetailRow(label: package.label,
                                     value: balance == 1 ? "1 session left" : "\(balance.formatted()) sessions left")
                }
            } else if balances != nil {
                Text("No packages purchased").foregroundStyle(.secondary)
            }
        }
        .task(id: group.id) { reloadHistory() }
        .sheet(item: $request) { request in
            GroupPurchaseEditor(practice: practice, memberID: memberID, offer: request.offer, onSave: reloadHistory)
        }
        .sheet(isPresented: $showsHistory) {
            GroupPurchaseHistoryView(groupName: group.roster.name, history: history ?? [], timeZone: practice.store.timeZone)
        }
        .saveError($error)
    }

    private func openPurchase() {
        do {
            request = GroupPurchaseRequest(offer: try practice.store.groupPurchaseOffer(for: memberID))
        } catch {
            self.error = "SlotIt couldn’t load the group’s pricing. Try opening the form again."
        }
    }

    private func reloadHistory() {
        do {
            let current = try practice.store.groupPackages(groupID: group.id)
            history = current.history
            balances = current.balances
        } catch {
            self.error = "SlotIt couldn’t load the group’s purchase history. Try again."
        }
    }
}

private struct GroupPurchaseRequest: Identifiable {
    let id = UUID()
    let offer: GroupPurchaseOffer
}

private struct GroupPurchaseEditor: View {
    let practice: CalendarPractice
    let memberID: UUID
    let onSave: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var offer: GroupPurchaseOffer
    @State private var date = Date.now
    @State private var duration: Int
    @State private var people: Int
    @State private var sessions = "1"
    @State private var requestID = UUID()
    @State private var priceChanged = false
    @State private var error: String?

    init(practice: CalendarPractice, memberID: UUID, offer: GroupPurchaseOffer, onSave: @escaping () -> Void) {
        self.practice = practice
        self.memberID = memberID
        self.onSave = onSave
        _offer = State(initialValue: offer)
        _duration = State(initialValue: offer.group.defaults.duration)
        _people = State(initialValue: offer.group.members.count)
    }

    private var durationOptions: [Int] { Set(offer.pricing.durations + [duration]).sorted() }

    private var peopleOptions: [Int] {
        let priced = offer.plan?.prices.filter { $0.duration == duration }.map(\.people) ?? []
        return Set(priced + [people, offer.group.members.count]).sorted()
    }

    private var sessionCount: Int? {
        guard let count = Int(sessions.trimmingCharacters(in: .whitespaces)),
              GroupPackagePurchase.sessionCounts.contains(count) else { return nil }
        return count
    }

    private var quote: GroupPackagePurchase? {
        guard let sessionCount else { return nil }
        let package = GroupPackage(duration: duration, people: people)
        return offer.quote(package, sessions: sessionCount, date: AppointmentTime.dayKey(date, in: practice.calendar))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Buy Sessions").font(.headline).accessibilityAddTraits(.isHeader)
            Text(offer.group.roster.name).foregroundStyle(.secondary)
            Form {
                DatePicker("Purchase date", selection: $date, displayedComponents: .date)
                LabeledContent("Pricing plan", value: offer.plan?.name ?? "Unavailable")
                Picker("Duration", selection: $duration) {
                    ForEach(durationOptions, id: \.self) { minutes in Text("\(minutes) minutes").tag(minutes) }
                }
                Picker("People per session", selection: $people) {
                    ForEach(peopleOptions, id: \.self) { count in Text(count == 1 ? "1 person" : "\(count) people").tag(count) }
                }
                TextField("Sessions", text: $sessions)
                    .monospacedDigit()
            }
            .environment(\.calendar, practice.calendar)
            .environment(\.timeZone, practice.store.timeZone)

            if priceChanged {
                Text("Pricing changed. Review the updated quote before recording.")
                    .foregroundStyle(.secondary)
            }
            if let quote {
                PackagePurchaseAmounts(purchase: quote)
            } else if offer.plan == nil {
                Text("Choose an available pricing plan in Edit Group.")
                    .foregroundStyle(.secondary)
            } else if sessionCount == nil {
                Text("Enter a whole number from 1 to 1,000,000.")
                    .foregroundStyle(.secondary)
            } else {
                Text("This combination has no price. Choose another duration or number of people, or set a price in Settings.")
                    .foregroundStyle(.secondary)
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Record Purchase", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(quote == nil)
            }
        }
        .padding(22)
        .frame(width: 460)
        .saveError($error)
    }

    private func save() {
        guard let quote else { return }
        do {
            switch try practice.store.recordGroupPurchase(quote, for: memberID, id: requestID) {
            case .recorded:
                onSave()
                dismiss()
            case .review(let latest):
                offer = latest
                priceChanged = true
            }
        } catch {
            self.error = "SlotIt couldn’t record the purchase. Try again."
        }
    }
}

private struct GroupPurchaseHistoryView: View {
    let groupName: String
    let history: [GroupPurchaseRecord]
    let timeZone: TimeZone
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Group Purchase History").font(.headline).accessibilityAddTraits(.isHeader)
            Text(groupName).foregroundStyle(.secondary)
            if history.isEmpty {
                Text("No packages purchased").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(history) { record in
                            let purchase = record.purchase
                            DisclosureGroup {
                                VStack(alignment: .leading, spacing: 8) {
                                    LabeledContent("Pricing plan", value: purchase.planName)
                                    PackagePurchaseAmounts(purchase: purchase)
                                }
                                .padding(.top, 6)
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    LabeledContent(dateText(purchase.date), value: packageMoney(purchase.charge))
                                        .fontWeight(.medium)
                                    let count = purchase.sessions == 1 ? "1 session" : "\(purchase.sessions.formatted()) sessions"
                                    Text("\(count) · \(purchase.package.label)")
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Divider()
                        }
                    }
                    .padding(.trailing, 5)
                }
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 500, height: 350)
    }

    private func dateText(_ key: String) -> String {
        guard let time = try? AppointmentTime(civilDate: key, minuteOfDay: 720, zone: timeZone, duration: 1)
        else { return key }
        return time.start.formatted(Date.FormatStyle(timeZone: timeZone).month(.abbreviated).day().year())
    }
}

private struct PackagePurchaseAmounts: View {
    let purchase: GroupPackagePurchase

    var body: some View {
        VStack(spacing: 6) {
            PackageDetailRow(label: "Price per Session", value: packageMoney(purchase.sessionPrice))
            PackageDetailRow(label: "Subtotal", value: packageMoney(purchase.subtotal))
            PackageDetailRow(label: "Discount", value: packageMoney(purchase.discount))
            Divider()
            PackageDetailRow(label: "Charge", value: packageMoney(purchase.charge)).fontWeight(.semibold)
            PackageDetailRow(label: "Included Tax (\(taxRate))", value: packageMoney(purchase.includedTax))
            PackageDetailRow(label: "Before Tax", value: packageMoney(purchase.beforeTax))
        }
        .monospacedDigit()
        .accessibilityElement(children: .contain)
    }

    private var taxRate: String {
        (Decimal(purchase.taxBasisPoints) / 10_000).formatted(.percent.precision(.fractionLength(0...2)))
    }
}

private struct PackageDetailRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
            Spacer()
            Text(value)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(value)
    }
}

extension GroupPackage {
    var label: String { people == 1 ? "\(duration) min · 1 person" : "\(duration) min · \(people) people" }
}

private func packageMoney(_ cents: Int) -> String {
    (Decimal(cents) / 100).formatted(.currency(code: PracticeBilling.currency))
}
