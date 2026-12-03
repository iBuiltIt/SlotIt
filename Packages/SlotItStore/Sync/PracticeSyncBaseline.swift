import CryptoKit
import Foundation

public struct PracticeSyncOperation: Codable, Equatable, Sendable {
    public let id: UUID
    public let recordType: String
    /// The original immutable wire payload, including fields this build does not understand.
    public let payloadJSON: String

    public init(id: UUID, recordType: String, payloadJSON: String) {
        self.id = id
        self.recordType = recordType
        self.payloadJSON = payloadJSON
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.recordType.utf8.elementsEqual(rhs.recordType.utf8)
            && lhs.payloadJSON.utf8.elementsEqual(rhs.payloadJSON.utf8)
    }
}

public struct PracticeSyncBaseline: Codable, Equatable, Sendable {
    public let operations: [PracticeSyncOperation]
    public let digest: String

    public init(operations: [PracticeSyncOperation]) throws {
        guard Set(operations.map(\.id)).count == operations.count else { throw PracticeSyncError.operationIdentityCollision }
        self.operations = operations.sorted { $0.id.uuidString < $1.id.uuidString }
        self.digest = Self.digest(of: self.operations)
    }

    public init(from decoder: any Decoder) throws {
        try self.init(operations: decoder.singleValueContainer().decode([PracticeSyncOperation].self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(operations)
    }

    // RFC 8785 member order and escaping for an envelope containing string values.
    // The payload is a wire string, so escape it without normalizing or parsing its JSON.
    private static func quote(_ string: String) -> String {
        var result = "\""
        for scalar in string.unicodeScalars {
            switch scalar.value {
            case 0x08: result += "\\b"
            case 0x09: result += "\\t"
            case 0x0A: result += "\\n"
            case 0x0C: result += "\\f"
            case 0x0D: result += "\\r"
            case 0x22: result += "\\\""
            case 0x5C: result += "\\\\"
            case 0x00...0x1F: result += String(format: "\\u%04x", scalar.value)
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result + "\""
    }

    private static func digest(of operations: [PracticeSyncOperation]) -> String {
        var hash = SHA256()
        hash.update(data: Data("[".utf8))
        for (index, operation) in operations.enumerated() {
            if index > 0 { hash.update(data: Data(",".utf8)) }
            let id = quote(operation.id.uuidString.lowercased())
            let payload = quote(operation.payloadJSON)
            let type = quote(operation.recordType)
            let envelope = "{\"id\":\(id),\"payloadJSON\":\(payload),\"recordType\":\(type)}"
            hash.update(data: Data(envelope.utf8))
        }
        hash.update(data: Data("]".utf8))
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

public struct PracticeSyncManifest: Codable, Equatable, Sendable {
    public let binding: PracticeSyncBinding

    public init(binding: PracticeSyncBinding) {
        self.binding = binding
    }
}

public struct PracticeSyncStoredOperation: Codable, Equatable, Sendable {
    public let operation: PracticeSyncOperation
    public let address: PracticeSyncRecordAddress
    public let isBaseline: Bool

    public init(operation: PracticeSyncOperation, address: PracticeSyncRecordAddress, isBaseline: Bool) {
        self.operation = operation
        self.address = address
        self.isBaseline = isBaseline
    }
}

public struct PracticeSyncZoneContents: Sendable {
    public let manifest: PracticeSyncManifest?
    public let operations: [PracticeSyncStoredOperation]

    public init(manifest: PracticeSyncManifest?, operations: [PracticeSyncStoredOperation]) {
        self.manifest = manifest
        self.operations = operations
    }

    public func verifiedBaseline(for binding: PracticeSyncBinding) throws -> PracticeSyncBaseline {
        guard binding.generation.isValid, manifest?.binding == binding,
              operations.allSatisfy({ $0.address == binding.address(for: $0.operation.id) })
        else { throw PracticeSyncError.invalidBaseline }
        guard Set(operations.map(\.operation.id)).count == operations.count
        else { throw PracticeSyncError.operationIdentityCollision }
        let baseline = try PracticeSyncBaseline(operations: operations.filter(\.isBaseline).map(\.operation))
        guard baseline.operations.count == binding.generation.baselineCount,
              baseline.digest == binding.generation.baselineDigest else { throw PracticeSyncError.invalidBaseline }
        return baseline
    }
}
