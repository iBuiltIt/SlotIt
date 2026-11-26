import SwiftUI
import SlotItDomain
import SlotItStore

struct GroupAttendanceEditor: View {
    enum Mode {
        case attendance
        case applyPrepaidSession
    }

    let practice: CalendarPractice
    let session: GroupAttendanceSession
    let mode: Mode

    @Environment(\.dismiss) private var dismiss
    @State private var attendees: Set<UUID>
    @State private var clearing = false
    @State private var preview: GroupAttendancePreview?
    @State private var notice: String?
    @State private var error: String?
    @State private var requestID = UUID()

    init(practice: CalendarPractice, session: GroupAttendanceSession, mode: Mode) {
        self.practice = practice
        self.session = session
        self.mode = mode
        _attendees = State(initialValue: session.review?.decision?.attendeeIDs ??
                           Set(session.appointment.group?.members.map(\.id) ?? []))
    }

    private var isCorrection: Bool { session.review?.blocksBookingEdit == true }
    private var applyingPrepaidSession: Bool { mode == .applyPrepaidSession }
    private var selection: Set<UUID>? { clearing ? nil : attendees }
    private var canSave: Bool {
        guard let preview else { return false }
        if applyingPrepaidSession { return preview.selectedPackage != nil }
        return preview.operation.decision?.attendeeIDs == selection
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(applyingPrepaidSession ? "Apply Prepaid Session" : (isCorrection ? "Edit Attendance" : "Record Attendance"))
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text(session.appointment.displayName).foregroundStyle(.secondary)
            let time = session.appointment.time
            let format = Date.FormatStyle(calendar: practice.calendar, timeZone: time.zone)
            Text("\(time.start.formatted(format.month(.abbreviated).day().hour().minute())) · \(time.duration) minutes")
                .foregroundStyle(.secondary)
            if applyingPrepaidSession {
                let names = session.appointment.group?.members.filter { attendees.contains($0.id) }.map(\.name) ?? []
                LabeledContent("Attended", value: names.joined(separator: ", "))
            } else {
                if session.review?.needsReview == true {
                    Text("Attendance needs review. Check who attended before saving.")
                        .foregroundStyle(.secondary)
                }
                attendeeControls
                if isCorrection {
                    Toggle("Clear recorded attendance", isOn: $clearing).toggleStyle(.checkbox)
                }
            }
            Divider()
            if let preview {
                Text(effectText(preview))
                    .font(.callout.weight(.medium))
            }
            if let notice {
                Text(notice).font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(applyingPrepaidSession ? "Apply Prepaid Session" : "Save Attendance", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
        }
        .padding(22)
        .frame(width: 430)
        .task { reload() }
        .onChange(of: attendees) { reload() }
        .onChange(of: clearing) { reload() }
        .saveError($error)
    }

    private var attendeeControls: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(session.appointment.group?.members ?? []) { member in
                    let name = practice.clients.first { $0.id == member.id }?.name ?? member.name
                    VStack(alignment: .leading, spacing: 2) {
                        Toggle(name, isOn: selection(for: member.id)).toggleStyle(.checkbox)
                        if let detail = practice.clientSidebarDetails[member.id] {
                            Text(detail).font(.caption).foregroundStyle(.secondary).padding(.leading, 20)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: min(175, CGFloat(session.appointment.group?.members.count ?? 0) * 42))
        .disabled(clearing)
    }

    private func selection(for memberID: UUID) -> Binding<Bool> {
        Binding(get: { attendees.contains(memberID) }, set: { present in
            if present { attendees.insert(memberID) } else { attendees.remove(memberID) }
        })
    }

    private func effectText(_ preview: GroupAttendancePreview) -> String {
        if applyingPrepaidSession && preview.selectedPackage == nil {
            return "No eligible prepaid sessions are available. Record a qualifying purchase in Packages first."
        }
        let returning = preview.previousPackage.map { package in
            session.review?.hasPackageConflict == true
                ? "Release this visit’s claim on \(package.label)"
                : "Return 1 session to \(package.label)"
        }
        guard let decision = preview.operation.decision else {
            return returning.map { "\($0)." } ?? "Clear the recorded attendance."
        }
        let previousID = session.review?.decision?.purchaseID
        if let next = preview.selectedPackage {
            if decision.purchaseID == previousID && session.review?.hasPackageConflict != true {
                return "Keep the session already used from \(next.label)."
            }
            if let returning, decision.purchaseID != previousID {
                return "\(returning) and use 1 session from \(next.label)."
            }
            return "Use 1 session from \(next.label)."
        }
        if let returning {
            let suffix = decision.needsPayment ? " Mark the visit Needs Payment." : ""
            return "\(returning).\(suffix)"
        }
        return decision.needsPayment
            ? "Needs Payment. No eligible prepaid session will be used."
            : "No one attended. No sessions will be used."
    }

    private func reload() {
        do {
            preview = try applyingPrepaidSession
                ? practice.store.previewGroupPrepaidSession(in: session)
                : practice.store.previewGroupAttendance(selection, in: session)
            notice = nil
        } catch {
            preview = nil
            notice = saveMessage(error)
        }
    }

    private func save() {
        guard let preview, canSave else { return }
        do {
            switch try practice.saveGroupAttendance(preview, in: session, id: requestID) {
            case .recorded:
                dismiss()
            case .review(let updated):
                self.preview = updated
                notice = applyingPrepaidSession && updated.selectedPackage == nil
                    ? nil : "The available sessions changed. Review the updated charge before saving."
            }
        } catch AttendanceError.outcomeChanged {
            self.preview = nil
            notice = "Attendance or the booking changed. Reopen the visit to check the latest details."
        } catch {
            self.error = saveMessage(error)
        }
    }
}
