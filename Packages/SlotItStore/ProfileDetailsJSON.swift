import Foundation
import GRDB
import SlotItDomain

/// Patch only the fields this build changed. SQLite keeps the original JSON
/// for untouched values, including numbers beyond Foundation's precision.
enum ProfileDetailsJSON {
    private typealias Object = [String: NSObject]

    static func encode(_ details: ClientDetails, copying source: UUID?, in db: Database) throws -> Data {
        let encoded = try JSONEncoder().encode(details)
        guard let source else { return encoded }
        guard let raw = try Data.fetchOne(db, sql: "SELECT details FROM client_profile_op WHERE id = ?", arguments: [source])
        else { throw ScheduleError.clientProfileChanged }
        let previous = try JSONDecoder().decode(ClientDetails.self, from: raw)
        if previous == details { return raw }

        let old = try object(JSONEncoder().encode(previous))
        let new = try object(encoded)
        var changes = patch(from: old, to: new)
        var json = String(decoding: raw, as: UTF8.self)
        // Array positions can change. Carry each retained object's fields by
        // its identity and drop objects the user removed.
        for (field, identity) in [("references", "id"), ("archivePeriods", "archivedFrom")] {
            guard let items = changes[field] as? [Object] else { continue }
            changes.removeValue(forKey: field)
            let path = "$." + field
            let originals = try String.fetchAll(db, sql: "SELECT value FROM json_each(?, ?) ORDER BY key",
                                                arguments: [json, path])
            let oldItems = old[field] as? [Object] ?? []
            var retained: [String: (Object, String)] = [:]
            for (item, original) in zip(oldItems, originals) {
                if let key = item[identity] as? String { retained[key] = (item, original) }
            }
            let elements = try items.map { item in
                if let key = item[identity] as? String, let (before, original) = retained[key] {
                    return try applying(patch(from: before, to: item), to: original, in: db)
                }
                return try jsonText(item)
            }
            let array = "[" + elements.joined(separator: ",") + "]"
            json = try db.scalarJSON("SELECT json_set(?, ?, json(?))", arguments: [json, path, array])
        }
        return Data(try applying(changes, to: json, in: db).utf8)
    }

    private static func object(_ data: Data) throws -> Object {
        guard let object = try JSONSerialization.jsonObject(with: data) as? Object
        else { throw CocoaError(.coderInvalidValue) }
        return object
    }

    private static func patch(from old: Object, to new: Object) -> Object {
        var changes: Object = [:]
        for key in old.keys where new[key] == nil { changes[key] = NSNull() }
        for (key, value) in new where value != old[key] {
            if let before = old[key] as? Object, let after = value as? Object {
                changes[key] = patch(from: before, to: after) as NSDictionary
            } else {
                changes[key] = value
            }
        }
        return changes
    }

    private static func jsonText(_ object: Object) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    private static func applying(_ patch: Object, to original: String, in db: Database) throws -> String {
        guard !patch.isEmpty else { return original }
        return try db.scalarJSON("SELECT json_patch(?, ?)", arguments: [original, try jsonText(patch)])
    }
}

private extension Database {
    func scalarJSON(_ sql: String, arguments: StatementArguments) throws -> String {
        guard let json = try String.fetchOne(self, sql: sql, arguments: arguments)
        else { throw CocoaError(.coderInvalidValue) }
        return json
    }
}
