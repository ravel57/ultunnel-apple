import BinaryCodable
import Foundation
import GRDB
import os

private let logger = Logger(category: "SharedPreferences")

extension SharedPreferences {
    public class Preference<T: Codable> {
        let name: String
        private let defaultValue: T

        init(_ name: String, defaultValue: T) {
            self.name = name
            self.defaultValue = defaultValue
        }

        public nonisolated func get() async -> T {
            do {
                return try await SharedPreferences.read(name) ?? defaultValue
            } catch {
                logger.error("read preferences error: \(error)")
                return defaultValue
            }
        }

        public func getBlocking() -> T {
            runBlocking { [self] in
                await get()
            }
        }

        public nonisolated func set(_ newValue: T?) async {
            do {
                try await SharedPreferences.write(name, newValue)
            } catch {
                logger.error("write preferences error: \(error)")
            }
        }
    }

    private nonisolated static func read<T: Codable>(_ name: String) async throws -> T? {
        guard let item = try await (Database.sharedWriter.read { db in
            try Item.fetchOne(db, id: name)
        })
        else {
            return nil
        }
        return try decodePreferenceValue(item.data, as: T.self)
    }

    private nonisolated static func decodePreferenceValue<T: Codable>(_ data: Data, as _: T.Type) throws -> T? {
        if T.self == String.self {
            return String(data: data, encoding: .utf8) as? T
        }
        // write() encodes Optional<T>, including its presence marker. Transactions
        // must use the same codec as Preference.get(), not decode a bare T.
        return try BinaryDecoder().decode(T?.self, from: data)
    }

    private nonisolated static func write(_ name: String, _ value: (some Codable)?) async throws {
        if value == nil {
            _ = try await Database.sharedWriter.write { db in
                try Item.deleteOne(db, id: name)
            }
        } else {
            let data: Data
            if let stringValue = value as? String {
                data = stringValue.data(using: .utf8)!
            } else {
                data = try BinaryEncoder().encode(value)
            }
            try await Database.sharedWriter.write { db in
                try Item(name: name, data: data).save(db)
            }
        }
    }

    nonisolated static func batchDelete(_ names: [String]) async throws {
        try await Database.sharedWriter.write { db in
            for name in names {
                try Item.deleteOne(db, id: name)
            }
        }
    }
}

private class Item: Record, Identifiable {
    var id: String {
        name
    }

    var name: String
    var data: Data

    init(name: String, data: Data) {
        self.name = name
        self.data = data
        super.init()
    }

    override class var databaseTableName: String {
        "preferences"
    }

    enum Columns: String, ColumnExpression {
        case name, data
    }

    required init(row: Row) throws {
        name = row[Columns.name]
        data = row[Columns.data]
        try super.init(row: row)
    }

    override func encode(to container: inout PersistenceContainer) throws {
        container[Columns.name] = name
        container[Columns.data] = data
    }
}

#if os(iOS)
extension SharedPreferences {
    // One shared-DB transaction prevents a late recovery result overwriting a manual action.
    nonisolated static func setRecoveredProfile(_ id: Int64, replacing expected: Int64,
        manualToken: String, requireEnabled: Bool = true, allowed: @escaping () -> Bool) async throws -> Bool {
        try await Database.sharedWriter.write { db in
            guard allowed() else { return false }
            let selected = try Item.fetchOne(db, id: selectedProfileID.name)
                .flatMap { try decodePreferenceValue($0.data, as: Int64.self) } ?? -1
            let token = try Item.fetchOne(db, id: autoRecoveryManualToken.name)
                .flatMap { try decodePreferenceValue($0.data, as: String.self) } ?? ""
            let enabled = try Item.fetchOne(db, id: autoRecoveryEnabled.name)
                .flatMap { try decodePreferenceValue($0.data, as: Bool.self) } ?? true
            guard selected == expected, token == manualToken, (!requireEnabled || enabled),
                  try Profile.fetchOne(db, id: id) != nil else { return false }
            try Item(name: selectedProfileID.name, data: BinaryEncoder().encode(Optional(id))).save(db)
            return true
        }
    }
}
#endif
