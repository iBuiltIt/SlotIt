import Foundation

public struct SessionAttention: Equatable, Sendable {
    public enum Kind: String, Hashable, Sendable {
        case bookingConflict, needsNewTime, blackout, attendanceReview, needsPayment, overage, needsAttendance

        package var isPersonSpecific: Bool { self == .needsPayment || self == .overage }
        public var canSleep: Bool { self != .blackout }
    }

    package struct Key: Hashable, Sendable {
        package let visitID: UUID
        package let kind: Kind
        package let subject: String
        package let context: String

        package init(visitID: UUID, kind: Kind, subject: String, context: String) {
            self.visitID = visitID
            self.kind = kind
            self.subject = subject
            self.context = context
        }
    }

    package let key: Key
    package let revisionID: UUID?
    public let sleepUntil: Date?
    public var kind: Kind { key.kind }

    package init(key: Key, revisionID: UUID?, sleepUntil: Date?) {
        self.key = key
        self.revisionID = revisionID
        self.sleepUntil = sleepUntil
    }

    public func isSleeping(at date: Date) -> Bool {
        sleepUntil.map { date < $0 } ?? false
    }
}
