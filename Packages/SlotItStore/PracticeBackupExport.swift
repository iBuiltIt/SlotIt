import Foundation

public struct PracticeBackupExport: Sendable {
    public let summary: PracticeBackupSummary
    public let data: Data
    let contentHash: String
    let practiceID: UUID
}
