import SwiftUI
import SlotItDomain
import SlotItStore

struct GroupPackagesView: View {
    let practice: CalendarPractice
    let group: ClientGroup?
    let memberID: UUID
    let archived: Bool
    var personal = false

    @State private var history: [GroupPurchaseRecord]?
    @State private var balances: [GroupPackage: Int]?
    @State private var request: GroupPurchaseRequest?
    @State private var showsHistory = false
    @State private var overageCount = 0
    @State private var overageHistory: [GroupOverageAdjustment] = []
    @State private var showsOverages = false
    @State private var error: String?

    var body: some View {
        Group {
            if !personal || !archived || balances?.isEmpty == false {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(personal ? "Personal Packages" : "Packages")
                            .font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
                        Spacer()
                        if group != nil {
                            Button("Group Purchase History") {
                                reloadHistory()
                                showsHistory = history != nil
                            }
                        }
                        if !archived {
                            Button(personal ? "Buy Personal Sessions…" : "Buy Sessions…", action: openPurchase)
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
                    if overageCount > 0 || !overageHistory.isEmpty {
                        HStack {
                            if overageCount > 0 {
                                Text(overageCount == 1 ? "1 visit with overage" : "\(overageCount) visits with overage")
                                Spacer()
                            }
                            Button(overageCount > 0 ? "Review Overage…" : "Overage History…") { showsOverages = true }
                        }
                    }
                }
            }
        }
        .task(id: group?.id ?? memberID) { reloadHistory() }
        .onChange(of: practice.packageBalanceRevision) { reloadHistory() }
        .sheet(item: $request) { request in
            GroupPurchaseEditor(practice: practice, memberID: memberID, offer: request.offer, personal: personal, onSave: reloadHistory)
        }
        .sheet(isPresented: $showsHistory) {
            if let group {
                GroupPurchaseHistoryView(groupName: group.roster.name, history: history ?? [], timeZone: practice.store.timeZone)
            }
        }
        .sheet(isPresented: $showsOverages) {
            if let group {
                GroupOverageReviewView(practice: practice, group: group, history: overageHistory)
            }
        }
        .saveError($error)
    }

    private func openPurchase() {
        do {
            request = GroupPurchaseRequest(offer: try practice.store.groupPurchaseOffer(for: memberID, personal: personal))
        } catch {
            self.error = "SlotIt couldn’t load pricing. Try opening the form again."
        }
    }

    private func reloadHistory() {
        do {
            let current = try group.map { try practice.store.groupPackages(groupID: $0.id) }
                ?? practice.store.soloPackages(clientID: memberID)
            history = current.history
            balances = current.balances
            let overages = try group.map { try practice.store.groupOverageSummary(groupID: $0.id) }
            overageCount = overages?.openCount ?? 0
            overageHistory = overages?.history ?? []
        } catch {
            self.error = "SlotIt couldn’t load the package balances. Try again."
        }
    }
}

private struct GroupOverageReviewView: View {
    let practice: CalendarPractice
    let group: ClientGroup
    let history: [GroupOverageAdjustment]

    @Environment(\.dismiss) private var dismiss
    @State private var resolution = GroupOverageResolution.applyPrepaidSession
    @State private var selection: Set<UUID>?
    @State private var preview: GroupOveragePreview?
    @State private var notice: String?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(preview?.visits.isEmpty == true ? "Overage History" : "Review Overage")
                .font(.headline).accessibilityAddTraits(.isHeader)
            Text(group.roster.name).foregroundStyle(.secondary)
            if preview?.visits.isEmpty == false {
                Picker("Action", selection: $resolution) {
                    Text("Apply Prepaid Sessions").tag(GroupOverageResolution.applyPrepaidSession)
                    Text("Waive Overage").tag(GroupOverageResolution.waive)
                }
                .pickerStyle(.segmented)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(preview?.visits ?? []) { visit in
                        visitRow(visit)
                        Divider()
                    }
                    if !history.isEmpty {
                        Text("Past Adjustments").fontWeight(.semibold).accessibilityAddTraits(.isHeader)
                        ForEach(history) { adjustment in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(adjustment.summary)
                                Text("Recorded \(adjustment.recordedAt.formatted(dateFormat))")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
                .padding(5)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let preview, !preview.resolvedIDs.isEmpty {
                if resolution == .waive {
                    Text("Close the selected overages and keep the sessions already used.").foregroundStyle(.secondary)
                } else {
                    ForEach(preview.balancesAfter.keys.sorted { ($0.duration, $0.people) < ($1.duration, $1.people) }, id: \.self) { package in
                        let count = preview.balancesAfter[package, default: 0]
                        PackageDetailRow(label: package.label,
                                         value: count == 1 ? "1 session left after save" : "\(count) sessions left after save")
                    }
                }
            }
            if let notice { Text(notice).foregroundStyle(.secondary) }
            HStack {
                Spacer()
                Button(preview?.visits.isEmpty == true ? "Done" : "Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if let count = preview?.resolvedIDs.count, count > 0 {
                    Button(resolution == .waive
                           ? (count == 1 ? "Waive 1 Overage" : "Waive \(count) Overages")
                           : (count == 1 ? "Settle 1 Visit" : "Settle \(count) Visits"), action: save)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(22)
        .frame(width: 530, height: 475)
        .task { reload() }
        .onChange(of: resolution) { reload() }
        .saveError($error)
    }

    private var dateFormat: Date.FormatStyle {
        Date.FormatStyle(calendar: practice.calendar, timeZone: practice.store.timeZone)
            .month(.abbreviated).day().year()
    }

    private func visitRow(_ visit: GroupOverageVisit) -> some View {
        let format = dateFormat.hour().minute()
        let covered = visit.chargedPackage.people
        return VStack(alignment: .leading, spacing: 4) {
            Toggle(visit.time.start.formatted(format), isOn: Binding(
                get: { preview?.selectedIDs.contains(visit.id) == true },
                set: { checked in
                    var ids = preview?.selectedIDs ?? []
                    if checked { ids.insert(visit.id) } else { ids.remove(visit.id) }
                    selection = ids
                    reload()
                }
            ))
            .toggleStyle(.checkbox)
            .disabled(visit.needsReview)
            Text("\(visit.time.duration) min · \(visit.headcount) group-paid · \(covered) covered · \(visit.headcount - covered) extra")
                .foregroundStyle(.secondary)
            if visit.needsReview {
                Text("Review attendance on the calendar before settling this visit.").foregroundStyle(.secondary)
            } else if let replacement = visit.replacement {
                Text("Return 1 session from \(visit.chargedPackage.label) and use 1 from \(replacement.label).")
            } else if resolution == .applyPrepaidSession, preview?.selectedIDs.contains(visit.id) == true {
                Text("No eligible session available for this visit.").foregroundStyle(.secondary)
            }
        }
    }

    private func reload() {
        do {
            preview = try practice.store.previewGroupOverages(groupID: group.id, resolution: resolution, selecting: selection)
            notice = nil
        } catch {
            preview = nil
            notice = "SlotIt couldn’t load the overages. Reopen Packages to try again."
        }
    }

    private func save() {
        guard let preview else { return }
        do {
            try practice.saveGroupOverages(preview)
            dismiss()
        } catch AttendanceError.outcomeChanged {
            selection = preview.selectedIDs
            reload()
            if self.preview != nil {
                notice = "Attendance or available sessions changed. Review the updated adjustments before saving."
            }
        } catch {
            self.error = "SlotIt couldn’t save the adjustments. Try again."
        }
    }
}

extension GroupOverageAdjustment {
    var summary: String {
        let format = Date.FormatStyle(timeZone: visitTime.zone).month(.abbreviated).day().year().hour().minute()
        let date = visitTime.start.formatted(format)
        if let replacement {
            return "\(date) · Returned 1 session from \(chargedPackage.label) and used 1 from \(replacement.label)."
        }
        return "\(date) · Overage waived. Kept the session from \(chargedPackage.label)."
    }
}

private struct GroupPurchaseRequest: Identifiable {
    let id = UUID()
    let offer: GroupPurchaseOffer
}

struct GroupPurchaseEditor: View {
    private enum Target {
        case member(UUID, personal: Bool)
        case account(PackagePurchaseAccount)
    }

    let practice: CalendarPractice
    private let target: Target
    private let onSave: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var offer: GroupPurchaseOffer
    @State private var date = Date.now
    @State private var duration: Int?
    @State private var planID: UUID?
    @State private var people: Int
    @State private var sessions = "1"
    @State private var requestID = UUID()
    @State private var priceChanged = false
    @State private var error: String?

    init(practice: CalendarPractice, memberID: UUID, offer: GroupPurchaseOffer, personal: Bool, onSave: @escaping () -> Void) {
        self.init(practice: practice, target: .member(memberID, personal: personal), offer: offer, onSave: onSave)
    }

    init(practice: CalendarPractice, account: PackagePurchaseAccount, offer: GroupPurchaseOffer,
         package: GroupPackage, onSave: @escaping () -> Void) {
        self.init(practice: practice, target: .account(account), offer: offer, package: package, onSave: onSave)
    }

    private init(practice: CalendarPractice, target: Target, offer: GroupPurchaseOffer,
                 package: GroupPackage? = nil, onSave: @escaping () -> Void) {
        self.practice = practice
        self.target = target
        self.onSave = onSave
        _offer = State(initialValue: offer)
        _duration = State(initialValue: package?.duration ?? offer.defaultDuration)
        _planID = State(initialValue: offer.plan?.id)
        _people = State(initialValue: package?.people ?? offer.defaultPeople)
    }

    private var title: String {
        switch target {
        case .member(_, let personal): personal ? "Buy Personal Sessions" : "Buy Sessions"
        case .account(.personal): "Buy Personal Sessions"
        case .account(.group): "Buy Sessions"
        }
    }

    private var durationOptions: [Int] {
        Set(offer.pricing.durations + [duration].compactMap { $0 }).sorted()
    }

    private var plan: SessionPricing.Plan? {
        if offer.group != nil { return offer.plan }
        return offer.pricing.plans.first { $0.id == planID }
    }

    private var peopleOptions: [Int] {
        let priced = plan?.prices.filter { $0.duration == duration }.map(\.people) ?? []
        return Set(priced + [people, offer.defaultPeople]).sorted()
    }

    private var sessionCount: Int? {
        guard let count = Int(sessions.trimmingCharacters(in: .whitespaces)),
              GroupPackagePurchase.sessionCounts.contains(count) else { return nil }
        return count
    }

    private var quote: GroupPackagePurchase? {
        guard let sessionCount, let duration, let plan else { return nil }
        let package = GroupPackage(duration: duration, people: people)
        return offer.quote(package, sessions: sessionCount, date: AppointmentTime.dayKey(date, in: practice.calendar),
                           planID: plan.id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            Text(offer.name).foregroundStyle(.secondary)
            Form {
                DatePicker("Purchase date", selection: $date, displayedComponents: .date)
                if offer.group == nil && !offer.pricing.plans.isEmpty {
                    Picker("Pricing plan", selection: $planID) {
                        if plan == nil { Text("Choose a plan").tag(nil as UUID?) }
                        ForEach(offer.pricing.plans) { plan in Text(plan.name).tag(Optional(plan.id)) }
                    }
                } else {
                    LabeledContent("Pricing plan", value: plan?.name ?? "Unavailable")
                }
                Picker("Duration", selection: $duration) {
                    if duration == nil { Text("Choose a duration").tag(nil as Int?) }
                    ForEach(durationOptions, id: \.self) { minutes in Text("\(minutes) minutes").tag(Optional(minutes)) }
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
            } else if plan == nil {
                Text(offer.group == nil ? "Choose a pricing plan. Add plans in Settings."
                     : "Choose an available pricing plan in Edit Group.")
                    .foregroundStyle(.secondary)
            } else if duration == nil {
                Text("Choose a duration. Add session lengths in Settings.")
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
            let result = switch target {
            case .member(let memberID, let personal):
                try practice.store.recordGroupPurchase(quote, for: memberID, id: requestID, personal: personal)
            case .account(let account):
                try practice.store.recordPackagePurchase(quote, for: account, id: requestID)
            }
            switch result {
            case .recorded:
                practice.refreshPackageBalances()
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
    @Environment(\.locale) private var locale
    @State private var expanded: Set<UUID> = []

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
                            purchaseRow(record)
                            Divider()
                        }
                    }
                    .padding(5)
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

    private func purchaseRow(_ record: GroupPurchaseRecord) -> some View {
        let purchase = record.purchase
        let date = dateText(purchase.date)
        let isExpanded = expanded.contains(record.id)
        return HStack(alignment: .top, spacing: 10) {
            Button {
                if isExpanded { expanded.remove(record.id) } else { expanded.insert(record.id) }
            } label: {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .frame(width: 14)
            }
            .controlSize(.small)
            .accessibilityLabel(isExpanded ? "Hide purchase details for \(date)" : "Show purchase details for \(date)")
            VStack(alignment: .leading, spacing: 3) {
                PackageDetailRow(label: date, value: currencyAmount(purchase.charge, in: purchase.currency, locale: locale))
                    .fontWeight(.medium)
                let count = purchase.sessions == 1 ? "1 session" : "\(purchase.sessions.formatted()) sessions"
                Text("\(count) · \(purchase.package.label)")
                    .foregroundStyle(.secondary)
                if isExpanded {
                    VStack(alignment: .leading, spacing: 8) {
                        LabeledContent("Pricing plan", value: purchase.planName)
                        PackagePurchaseAmounts(purchase: purchase)
                    }
                    .padding(.top, 6)
                }
            }
        }
    }

    private func dateText(_ key: String) -> String {
        guard let time = try? AppointmentTime(civilDate: key, minuteOfDay: 720, zone: timeZone, duration: 1)
        else { return key }
        return time.start.formatted(Date.FormatStyle(timeZone: timeZone).month(.abbreviated).day().year())
    }
}

struct PackagePurchaseAmounts: View {
    let purchase: GroupPackagePurchase
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(spacing: 6) {
            PackageDetailRow(label: "Price per Session", value: packageMoney(purchase.sessionPrice))
            PackageDetailRow(label: "Subtotal", value: packageMoney(purchase.subtotal))
            PackageDetailRow(label: "Discount", value: packageMoney(purchase.discount))
            Divider()
            PackageDetailRow(label: "Charge", value: packageMoney(purchase.charge)).fontWeight(.semibold)
            PackageDetailRow(label: "\(purchase.taxIncludedInPrice ? "Included Tax" : "Sales Tax") (\(taxRate))",
                             value: packageMoney(purchase.includedTax))
            PackageDetailRow(label: "Before Tax", value: packageMoney(purchase.beforeTax))
        }
        .monospacedDigit()
        .accessibilityElement(children: .contain)
    }

    private var taxRate: String {
        (Decimal(purchase.taxBasisPoints) / 10_000).formatted(.percent.precision(.fractionLength(0...2)))
    }

    private func packageMoney(_ minorUnits: Int) -> String {
        currencyAmount(minorUnits, in: purchase.currency, locale: locale)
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
