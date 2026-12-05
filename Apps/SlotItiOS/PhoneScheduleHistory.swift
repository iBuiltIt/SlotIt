import Foundation
import Observation
import SlotItDomain
import SlotItStore

@Observable
@MainActor
final class PhoneScheduleHistory {
    enum Direction {
        case undo, redo
    }

    private enum Resource: Hashable {
        case booking(UUID)
        case series(UUID)
        case profile(UUID)
        case group(UUID)
        case pricing
        case purchase(UUID)
        case attendeePlan(UUID)
        case recurringAttendee(UUID)
    }

    private enum Version: Equatable {
        case booking(BookingEditSnapshot)
        case series(StandingEditState)
        case profile(ClientProfileSnapshot)
        case group(GroupEditReceipt.Revision)
        case pricing(SessionPricingSnapshot)
        case purchase(GroupPurchaseVersion)
        case attendeePlan(PlannedAttendeesHistoryState)
        case recurringAttendee(ScheduledDropInPlan)
    }

    private typealias Versions = [Resource: Version]

    private enum Reversal {
        case booking
        case series(StandingEditReceipt)
        case profile(PhoneProfileEditReceipt)
        case group(GroupEditReceipt)
        case pricing(PhonePricingEditReceipt)
        case purchase(PhonePurchaseEditReceipt)
        case attendeePlan(UUID)
        case recurringAttendee(UUID)
    }

    private struct Entry {
        let title: String
        var before: Versions
        var after: Versions
        let reversal: Reversal
    }

    private static let limit = 100
    private var undoEntries: [Entry] = []
    private var redoEntries: [Entry] = []

    var undoTitle: String? { undoEntries.last?.title }
    var redoTitle: String? { redoEntries.last?.title }

    func record(_ receipt: BookingEditReceipt, title: String) {
        record(Entry(title: title, before: Self.versions(receipt.before), after: Self.versions(receipt.after), reversal: .booking))
    }

    func record(_ receipt: StandingEditReceipt, title: String) {
        let series = Resource.series(receipt.seriesID)
        var before = Self.versions(receipt.bookedEdit?.before ?? [:])
        var after = Self.versions(receipt.bookedEdit?.after ?? [:])
        before[series] = .series(receipt.before)
        after[series] = .series(receipt.after)
        record(Entry(title: title, before: before, after: after, reversal: .series(receipt)))
    }

    func record(_ receipt: PhoneProfileEditReceipt) {
        let id = receipt.before.profile.client.id
        guard receipt.after.profile.client.id == id else { return }
        record(receipt.title, resource: .profile(id), before: .profile(receipt.before), after: .profile(receipt.after),
               reversal: .profile(receipt))
    }

    func record(_ title: String, _ receipt: GroupEditReceipt) {
        let id = receipt.before.groupID
        guard receipt.after.groupID == id else { return }
        record(title, resource: .group(id), before: .group(receipt.before), after: .group(receipt.after), reversal: .group(receipt))
    }

    func record(_ receipt: PhonePricingEditReceipt) {
        record("Edit Pricing", resource: .pricing, before: .pricing(receipt.before), after: .pricing(receipt.after), reversal: .pricing(receipt))
    }

    func record(_ receipt: PhonePurchaseEditReceipt) {
        let id = receipt.purchaseID
        record(receipt.title, resource: .purchase(id), before: .purchase(receipt.before), after: .purchase(receipt.after),
               reversal: .purchase(receipt))
    }

    func record(_ receipt: PhoneAttendeeEditReceipt) {
        switch receipt {
        case .visit(let id, let before, let after):
            record("Edit Planned Attendees", resource: .attendeePlan(id), before: .attendeePlan(before),
                   after: .attendeePlan(after), reversal: .attendeePlan(id))
        case .recurring(let id, let before, let after):
            guard before.id == id, after.id == id else { return }
            record("End Recurring Attendee", resource: .recurringAttendee(id), before: .recurringAttendee(before),
                   after: .recurringAttendee(after), reversal: .recurringAttendee(id))
        }
    }

    @discardableResult
    func perform(_ direction: Direction, in store: PracticeStore) throws -> Bool {
        guard var entry = (direction == .redo ? redoEntries : undoEntries).last else { return false }
        let destination = direction == .redo ? entry.after : entry.before
        let expected = direction == .redo ? entry.before : entry.after
        let restored: Versions
        do {
            restored = try reverse(entry.reversal, to: destination, from: expected, in: store)
        } catch {
            if case .recordedAttendance(let id) = error as? SavedBookingEditError {
                invalidate([.booking(id)])
            } else if case .attendees(let id) = error as? PracticeRevisionConflict {
                invalidate([.attendeePlan(id)])
            } else if (error as? SavedBookingEditError) == .changed || (error as? ScheduleError) == .clientProfileChanged ||
                        (error as? ClientGroupError) == .groupChanged || (error as? SessionPricingError) == .settingsChanged ||
                        (error as? PlannedAttendeesError) == .visitChanged || (error as? ScheduledDropInError) == .scheduleChanged ||
                        error is GroupPurchaseEditError {
                invalidate(Set(expected.keys))
            }
            throw error
        }

        switch direction {
        case .undo:
            undoEntries.removeLast()
            for (resource, version) in restored {
                if let index = undoEntries.lastIndex(where: { $0.after[resource] != nil }),
                   undoEntries[index].after[resource] == destination[resource] {
                    undoEntries[index].after[resource] = version
                }
            }
            entry.before = restored
            redoEntries.append(entry)
        case .redo:
            redoEntries.removeLast()
            for (resource, version) in restored {
                if let index = redoEntries.lastIndex(where: { $0.before[resource] != nil }),
                   redoEntries[index].before[resource] == destination[resource] {
                    redoEntries[index].before[resource] = version
                }
            }
            entry.after = restored
            undoEntries.append(entry)
        }
        return true
    }

    func invalidate(bookings: Set<UUID> = [], series: Set<UUID> = [], profiles: Set<UUID> = [],
                    groups: Set<UUID> = [], pricing: Bool = false, purchases: Set<UUID> = [],
                    attendeePlans: Set<UUID> = [], recurringAttendees: Set<UUID> = []) {
        var resources = Set(bookings.map(Resource.booking) + series.map(Resource.series) + profiles.map(Resource.profile) +
                            groups.map(Resource.group) + purchases.map(Resource.purchase) +
                            attendeePlans.map(Resource.attendeePlan) + recurringAttendees.map(Resource.recurringAttendee))
        if pricing { resources.insert(.pricing) }
        invalidate(resources)
    }

    private func record(_ title: String, resource: Resource, before: Version, after: Version, reversal: Reversal) {
        record(Entry(title: title, before: [resource: before], after: [resource: after], reversal: reversal))
    }

    private func record(_ entry: Entry) {
        guard !entry.before.isEmpty, entry.before != entry.after else { return }
        let changedElsewhere = Set(entry.before.compactMap { resource, version -> Resource? in
            guard let earlier = undoEntries.last(where: { $0.after[resource] != nil }), earlier.after[resource] != version
            else { return nil }
            return resource
        })
        invalidate(changedElsewhere)
        undoEntries.append(entry)
        if undoEntries.count > Self.limit { undoEntries.removeFirst() }
        redoEntries.removeAll()
    }

    private func invalidate(_ resources: Set<Resource>) {
        guard !resources.isEmpty else { return }
        undoEntries.removeAll { !resources.isDisjoint(with: $0.before.keys) }
        redoEntries.removeAll { !resources.isDisjoint(with: $0.before.keys) }
    }

    private func reverse(_ reversal: Reversal, to destination: Versions, from expected: Versions,
                         in store: PracticeStore) throws -> Versions {
        switch reversal {
        case .booking:
            return try Self.versions(store.restoreBookingEdit(Self.bookings(destination), ifCurrent: Self.bookings(expected)))
        case .series(let receipt):
            let resource = Resource.series(receipt.seriesID)
            guard case .series(let target)? = destination[resource], case .series(let current)? = expected[resource] else {
                throw SavedBookingEditError.changed
            }
            let restored = try store.restoreStandingEdit(receipt, target: target, ifCurrent: current,
                                                         targetBookings: Self.bookings(destination), ifCurrentBookings: Self.bookings(expected))
            var versions = Self.versions(restored)
            versions[resource] = .series(target)
            return versions
        case .profile(let original):
            let resource = Resource.profile(original.before.profile.client.id)
            guard case .profile(let target)? = destination[resource], case .profile(let current)? = expected[resource] else {
                throw SavedBookingEditError.changed
            }
            return [resource: .profile(try store.restoreClientProfileEdit(target, ifCurrent: current,
                                                                         originalEdit: (original.before, original.after)))]
        case .group(let original):
            let resource = Resource.group(original.before.groupID)
            guard case .group(let target)? = destination[resource], case .group(let current)? = expected[resource] else {
                throw SavedBookingEditError.changed
            }
            let restored = try store.restoreGroupEdit(target, ifCurrent: current, originalEdit: original)
            return [resource: .group(restored.revision)]
        case .pricing(let original):
            guard case .pricing(let target)? = destination[.pricing], case .pricing(let current)? = expected[.pricing] else {
                throw SavedBookingEditError.changed
            }
            return [.pricing: .pricing(try store.restoreSessionPricing(target, ifCurrent: current,
                                                                       originalEdit: (original.before, original.after)))]
        case .purchase(let original):
            let resource = Resource.purchase(original.purchaseID)
            guard case .purchase(let target)? = destination[resource], case .purchase(let current)? = expected[resource] else {
                throw SavedBookingEditError.changed
            }
            return [resource: .purchase(try store.restorePackagePurchaseEdit(id: original.purchaseID, to: target, ifCurrent: current,
                                                                            originalEdit: (original.before, original.after)))]
        case .attendeePlan(let id):
            let resource = Resource.attendeePlan(id)
            guard case .attendeePlan(let target)? = destination[resource], case .attendeePlan(let current)? = expected[resource] else {
                throw SavedBookingEditError.changed
            }
            return [resource: .attendeePlan(try store.restorePlannedAttendees(target, ifCurrent: current))]
        case .recurringAttendee(let id):
            let resource = Resource.recurringAttendee(id)
            guard case .recurringAttendee(let target)? = destination[resource],
                  case .recurringAttendee(let current)? = expected[resource] else {
                throw SavedBookingEditError.changed
            }
            return [resource: .recurringAttendee(try store.restoreScheduledDropIn(target, ifCurrent: current))]
        }
    }

    private static func versions(_ bookings: [UUID: BookingEditSnapshot]) -> Versions {
        Dictionary(uniqueKeysWithValues: bookings.map { (.booking($0.key), .booking($0.value)) })
    }

    private static func bookings(_ versions: Versions) -> [UUID: BookingEditSnapshot] {
        Dictionary(uniqueKeysWithValues: versions.compactMap { resource, version in
            guard case .booking(let id) = resource, case .booking(let snapshot) = version else { return nil }
            return (id, snapshot)
        })
    }
}
