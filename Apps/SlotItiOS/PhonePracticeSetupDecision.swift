import SlotItStore

enum PhonePracticeSetupContext: Equatable, Sendable {
    case fresh
    case local
}

enum PhonePracticeSetupCloud: Equatable, Sendable {
    /// A successful lookup for the verified account found no active practice.
    case noPractice
    case firstPublication(PracticeSyncAccount)
    case available(PracticeSyncBinding)
}

struct PhonePracticeSetupOpenRequest: Equatable, Sendable {
    enum Destination: Equatable, Sendable {
        case emptyPractice
        /// Keep the current practice intact and open the download in another local workspace.
        case preserveLocalPractice
    }

    let binding: PracticeSyncBinding
    let destination: Destination
}

enum PhonePracticeSetupDecision: Equatable, Sendable {
    case choose
    case noCloudPractice
    case confirmPublication(PracticeSyncAccount)
    case review(PhonePracticeSetupOpenRequest)

    init(cloud: PhonePracticeSetupCloud, context: PhonePracticeSetupContext) {
        switch cloud {
        case .noPractice:
            self = .noCloudPractice
        case .firstPublication(let account):
            self = context == .local ? .confirmPublication(account) : .noCloudPractice
        case .available(let binding):
            let destination: PhonePracticeSetupOpenRequest.Destination = context == .fresh ? .emptyPractice : .preserveLocalPractice
            self = .review(PhonePracticeSetupOpenRequest(binding: binding, destination: destination))
        }
    }
}

enum PhonePracticeSetupFailure: Error, Equatable, Sendable {
    case signInRequired
    case offline
    case practiceChanging
    case updateRequired

    var message: String {
        switch self {
        case .signInRequired: "Sign in to iCloud in Settings, then try again."
        case .offline: "Connect to the internet to check for your SlotIt data in iCloud."
        case .practiceChanging: "SlotIt is setting up or restoring your data in iCloud. Try again when it’s ready."
        case .updateRequired: "Update SlotIt to open your data from iCloud."
        }
    }
}
