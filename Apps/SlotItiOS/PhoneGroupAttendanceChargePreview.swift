import SlotItDomain
import SlotItStore
import SwiftUI

struct PhoneGroupAttendanceChargePreview: View {
    let session: GroupAttendanceSession
    let preview: GroupAttendancePreview
    let name: (UUID) -> String

    var body: some View {
        Section("Payment Review") {
            Text(groupEffect)
                .accessibilityIdentifier("group-attendance-effect")
            let changes = personalEffects
            ForEach(changes) { row in
                LabeledContent(row.name, value: row.effect)
                    .foregroundStyle(row.needsPayment ? Color.orange : Color.primary)
            }
        }
    }

    private struct PersonalEffect: Identifiable {
        let id: UUID
        let name: String
        let effect: String
        let needsPayment: Bool
    }

    private var groupEffect: String {
        let previousID = session.review?.decision?.purchaseID
        let disputed = session.review?.hasPackageConflict == true
        let returnGroup = preview.previousPackage.map { package -> String in
            let from = packageDescription(package, owner: preview.previousOwnerName)
            return disputed ? "Release this visit’s claim on \(from)" : "Return one session to \(from)"
        }
        guard let decision = preview.operation.decision else {
            if let returnGroup { return "\(returnGroup). Clear the recorded attendance." }
            return "Clear the recorded attendance."
        }
        if let selected = preview.selectedPackage {
            let from = packageDescription(selected, owner: preview.selectedOwnerName)
            let overage = switch decision.overage {
            case .open(let covered): " \(decision.billedHeadcount) billed, \(covered) covered, \(decision.billedHeadcount - covered) extra."
            case .waived: " Overage waived."
            case nil: ""
            }
            if decision.purchaseID == previousID && !disputed {
                return "Keep the session already used from \(from).\(overage)"
            }
            if let returnGroup, decision.purchaseID != previousID {
                return "\(returnGroup) and use one session from \(from).\(overage)"
            }
            return "Use one session from \(from).\(overage)"
        }
        let next: String
        if decision.headcount == 0 { next = "Record a no-show." }
        else if decision.needsPayment {
            next = preview.selectedOwnerName.map { "\($0) needs payment for this visit." } ?? "Payment is due for this visit."
        } else {
            next = session.appointment.group == nil ? "The host’s balance stays the same." : "No group session will be used."
        }
        if let returnGroup { return "\(returnGroup). \(next)" }
        return next
    }

    private var personalEffects: [PersonalEffect] {
        let previous = session.review?.decision?.attendeePayments ?? [:]
        let current = preview.operation.decision?.attendeePayments ?? [:]
        let disputed = session.review?.hasPackageConflict == true
        return Set(previous.keys).union(current.keys).compactMap { id -> PersonalEffect? in
            let old = previous[id]
            let next = current[id]
            let hadPrepaid = old?.purchaseID != nil
            let returned = disputed ? "Release the prior claim" : "Return one personal session"
            let effect: String
            switch next {
            case .needsPayment:
                effect = hadPrepaid ? "\(returned). Payment due." : "Payment due"
            case .prepaid:
                if old == next && !disputed { effect = "Keep the personal session already used" }
                else if hadPrepaid && old != next { effect = "\(returned) and use one personal session" }
                else { effect = "Use one personal session" }
            case .noCharge:
                effect = hadPrepaid ? "\(returned). No charge." : "No Charge"
            case nil:
                guard hadPrepaid else { return nil }
                effect = returned
            }
            return PersonalEffect(id: id, name: name(id), effect: effect, needsPayment: next == .needsPayment)
        }.sorted { ($0.name, $0.id.uuidString) < ($1.name, $1.id.uuidString) }
    }

    private func packageDescription(_ package: GroupPackage, owner: String?) -> String {
        let label = phoneGroupPackageLabel(package)
        return owner.map { "\($0)’s \(label) package" } ?? label
    }
}
