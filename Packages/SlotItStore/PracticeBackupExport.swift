import Foundation

public struct PracticeBackupExport {
    public let summary: PracticeBackupSummary
    public let data: Data
    let contentHash: String
    let practiceID: UUID
}
