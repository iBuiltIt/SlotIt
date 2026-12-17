import SlotItDomain
import SlotItStore
import SwiftUI

struct PhoneGroupOverages: View {
    let practice: PhonePractice
    let group: ClientGroup
    let dataRevision: Int
    let adjustments: [GroupOverageAdjustment]
    let didSave: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.phoneConnectedHistoryCanWrite) private var canWrite
    @State private var resolution = GroupOverageResolution.applyPrepaidSession
    @State private var selected: Set<UUID> = []
    @State private var refresh = 0
    @State private var preview: GroupOveragePreview?
    @State private var loaded: Request?
    @State private var failed = false
    @State private var message: String?

    private struct Request: Equatable {
        let resolution: GroupOverageResolution
        let selection: Set<UUID>
        let revision: Int
        let refresh: Int
    }

    private var request: Request {
        Request(resolution: resolution, selection: selected, revision: dataRevision, refresh: refresh)
    }

    private var dateFormat: Date.FormatStyle {
        Date.FormatStyle(calendar: practice.calendar, timeZone: practice.calendar.timeZone).month(.abbreviated).day().year()
    }

    var body: some View {
        let current = request
        NavigationStack {
            List {
                if failed {
                    Section {
                        Text("Couldn’t load the latest overages.")
                        Button("Try Again") { refresh += 1 }
                    }
                } else if let preview {
                    if !preview.visits.isEmpty {
                        review(preview)
                    } else if adjustments.isEmpty {
                        Text("No overages to review.")
                    }
                } else {
                    ProgressView("Loading overages")
                }
                if !adjustments.isEmpty {
                    Section("Past Adjustments") {
                        ForEach(adjustments) { adjustment in
                            VStack(alignment: .leading, spacing: 5) {
                                Text(adjustment.visitTime.start.formatted(dateFormat.hour().minute())).font(.headline)
                                let charged = phonePurchasePackageLabel(adjustment.chargedPackage)
                                if let replacement = adjustment.replacement {
                                    Text("Returned 1 session (\(charged)) and used 1 (\(phonePurchasePackageLabel(replacement))).")
                                } else {
                                    Text("Overage waived. Kept the original charge (\(charged)).")
                                }
                                Text("Recorded \(adjustment.recordedAt.formatted(dateFormat))")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
            }
            .navigationTitle(preview?.visits.isEmpty == true ? "Overage History" : "Review Overage")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            }
            .task(id: current) { await load(current) }
            .alert("Review Overage", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(message ?? "") }
        }
    }

    @ViewBuilder
    private func review(_ preview: GroupOveragePreview) -> some View {
        Section(group.roster.name) {
            Picker("Action", selection: $resolution) {
                Text("Apply Prepaid Sessions").tag(GroupOverageResolution.applyPrepaidSession)
                Text("Waive Overage").tag(GroupOverageResolution.waive)
            }
        }
        Section("Choose Visits") {
            ForEach(preview.visits) { visit in
                let checked = selected.contains(visit.id)
                Button {
                    if checked { selected.remove(visit.id) } else { selected.insert(visit.id) }
                } label: {
                    Label {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(visit.time.start.formatted(dateFormat.hour().minute())).font(.headline)
                            Text("\(visit.time.duration) min · \(visit.headcount) to cover · \(visit.chargedPackage.people) covered")
                            if let payer = visit.payerName { Text("Paid by \(payer)") }
                            if visit.needsReview {
                                Text("Review this visit in Calendar first.")
                            } else if loaded == request && selected.contains(visit.id) && resolution == .applyPrepaidSession {
                                if let replacement = visit.replacement {
                                    let source = visit.replacementOwnerName.map { "\($0)’s " } ?? "a "
                                    Text("Return the original session and use \(source)session for \(replacement.people) people.")
                                } else {
                                    Text("No matching session is available for this visit.")
                                }
                            }
                        }
                        .font(.subheadline)
                    } icon: {
                        Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(.tint)
                    }
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .accessibilityAddTraits(checked ? .isSelected : [])
                .disabled(visit.needsReview)
                .accessibilityIdentifier("overage-visit-\(visit.id.uuidString)")
            }
        }
        let count = preview.resolvedIDs.count
        if loaded == request && count > 0 {
            if !preview.balancesAfter.isEmpty {
                Section("Sessions After Saving") {
                    let packages = preview.balancesAfter.keys.sorted { ($0.duration, $0.people) < ($1.duration, $1.people) }
                    ForEach(packages, id: \.self) { package in
                        LabeledContent(phonePurchasePackageLabel(package), value: preview.balancesAfter[package, default: 0].formatted())
                    }
                }
            }
            Section {
                if resolution == .waive {
                    Text("Keep the original session charge for each selected visit.")
                } else if count < preview.selectedIDs.count {
                    Text("Only visits with a matching session will be settled.")
                }
                Button(resolution == .waive
                       ? (count == 1 ? "Waive 1 Overage" : "Waive \(count) Overages")
                       : (count == 1 ? "Settle 1 Visit" : "Settle \(count) Visits")) { save(preview) }
                    .accessibilityIdentifier("save-group-overages")
                    .disabled(canWrite?() == false)
            }
        }
    }

    private func load(_ current: Request) async {
        let id = group.id
        do {
            let result = try await practice.reader.read { store in
                try store.previewGroupOverages(groupID: id, resolution: current.resolution, selecting: current.selection)
            }
            guard !Task.isCancelled, request == current else { return }
            preview = result
            selected = result.selectedIDs
            loaded = current
            failed = false
        } catch {
            guard !Task.isCancelled, request == current else { return }
            loaded = nil
            failed = true
        }
    }

    private func save(_ reviewed: GroupOveragePreview) {
        guard loaded == request, canWrite?() != false else { return }
        do {
            try practice.store.saveGroupOverages(reviewed)
            didSave()
            dismiss()
        } catch AttendanceError.outcomeChanged {
            refresh += 1
            message = "Attendance or available sessions changed. Review the updated visits before saving."
        } catch {
            message = "Couldn’t save these adjustments. Try again."
        }
    }
}
