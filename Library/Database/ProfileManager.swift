import Foundation
import GRDB

public enum ProfileManager {

    public nonisolated static func create(_ profile: Profile) async throws {
        profile.order = try await nextOrder()
        try await Database.sharedWriter.write { db in
            try profile.insert(db, onConflict: .fail)
        }
    }

    public nonisolated static func get(_ profileID: Int64) async throws -> Profile? {
        try await Database.sharedWriter.read { db in
            try Profile.fetchOne(db, id: profileID)
        }
    }

    public nonisolated static func get(by profileName: String) async throws -> Profile? {
        try await Database.sharedWriter.read { db in
            try Profile.filter(Column("name") == profileName).fetchOne(db)
        }
    }

    public nonisolated static func delete(_ profile: Profile) async throws {
        _ = try await Database.sharedWriter.write { db in
            try profile.delete(db)
        }
    }

    public nonisolated static func delete(by id: Int64) async throws {
        _ = try await Database.sharedWriter.write { db in
            try Profile.deleteOne(db, id: id)
        }
    }

    public nonisolated static func delete(_ profileList: [Profile]) async throws -> Int {
        let keys: [[String: DatabaseValueConvertible?]] = profileList.compactMap { p in
            guard let id = p.id else { return nil }
            return ["id": id]
        }
        return try await Database.sharedWriter.write { db in
            try Profile.deleteAll(db, keys: keys)
        }
    }

    public nonisolated static func delete(by id: [Int64]) async throws -> Int {
        try await Database.sharedWriter.write { db in
            try Profile.deleteAll(db, ids: id)
        }
    }

    public nonisolated static func update(_ profile: Profile) async throws {
        _ = try await Database.sharedWriter.write { db in
            try profile.updateChanges(db)
        }
    }

    public nonisolated static func update(_ profileList: [Profile]) async throws {
        try await Database.sharedWriter.write { db in
            for profile in profileList {
                try profile.updateChanges(db)
            }
        }
    }

    public nonisolated static func list() async throws -> [Profile] {
        try await Database.sharedWriter.read { db in
            try Profile.all().order(Column("order").asc).fetchAll(db)
        }
    }

    public nonisolated static func listRemote() async throws -> [Profile] {
        try await Database.sharedWriter.read { db in
            try Profile
                .filter(Column("type") == ProfileType.remote.rawValue)
                .order(Column("order").asc)
                .fetchAll(db)
        }
    }

    public nonisolated static func listAutoUpdateEnabled() async throws -> [Profile] {
        try await Database.sharedWriter.read { db in
            try Profile
                .filter(Column("autoUpdate") == true)
                .order(Column("order").asc)
                .fetchAll(db)
        }
    }

    public nonisolated static func nextID() async throws -> Int64 {
        try await Database.sharedWriter.read { db in
            let table = Profile.databaseTableName
            let maxID = try Int64.fetchOne(db, sql: "SELECT MAX(id) FROM \(table)")
            return (maxID ?? 0) + 1
        }
    }

    public nonisolated static func nextOrder() async throws -> UInt32 {
        try await Database.sharedWriter.read { db in
            try UInt32(Profile.fetchCount(db))
        }
    }

    public nonisolated static func createProfileFile(profile: Profile, jsonData: String) async throws {
        let configDirectory = FilePath.sharedDirectory.appendingPathComponent("configs", isDirectory: true)
        try FileManager.default.createDirectory(at: configDirectory, withIntermediateDirectories: true)
        print("✅ Директория configs создана в App Group: \(configDirectory.path)")

        // Определяем путь: используем то, что уже лежит в profile.path (это важно!)
        let configFilePath: URL
        if !profile.path.isEmpty {
            configFilePath = URL(fileURLWithPath: profile.path)
        } else {
            let id: Int64
            if let existingID = profile.id {
                id = existingID
            } else {
                id = try await nextID()
            }
            configFilePath = configDirectory.appendingPathComponent("\(id).json")
            profile.path = configFilePath.path

        }

        // Нормализуем JSON (если пришла JSON-строка в кавычках) и вычищаем null-поля
        let normalized = try normalizeConfigJSON(jsonData)

        try normalized.write(to: configFilePath, atomically: true, encoding: .utf8)
        print("✅ Файл успешно записан в App Group: \(configFilePath.path)")

        try FileManager.default.setAttributes(
            [
                .posixPermissions: 0o644,
                .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication
            ],
            ofItemAtPath: configFilePath.path
        )
        print("✅ Разрешения изменены на 644 (чтение/запись для всех)")

        guard FileManager.default.isReadableFile(atPath: configFilePath.path) else {
            throw NSError(domain: "ProfileManager", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Config file is not readable: \(configFilePath.path)"
            ])
        }
        print("✅ Файл доступен для чтения.")

        try await create(profile)
        print("✅ Профиль успешно сохранен в базе данных")
    }

    public static func reload(accessKey: String) async {
        do {
            let urlString = "https://admin.ultunnel.ru/api/v1/get-users-proxy-servers-singbox?secretKey=\(accessKey)&platform=ios"
            guard let fetchedData = try await fetchData(from: urlString), !fetchedData.isEmpty else {
                print("⚠ Нет новых конфигураций.")
                return
            }

            // Чистим БД
            let existing = try await list()
            for p in existing {
                // Можно и не удалять файлы, но так не копится мусор.
                if !p.path.isEmpty {
                    try? FileManager.default.removeItem(atPath: p.path)
                }
                try await delete(p)
            }

            // Чистим папку configs полностью (на всякий случай)
            let configDirectory = FilePath.sharedDirectory.appendingPathComponent("configs", isDirectory: true)
            if FileManager.default.fileExists(atPath: configDirectory.path) {
                try? FileManager.default.removeItem(at: configDirectory)
            }
            try FileManager.default.createDirectory(at: configDirectory, withIntermediateDirectories: true)

            for config in fetchedData {
                let fileID = try await nextID()
                let configFile = configDirectory.appendingPathComponent("\(fileID).json")

                let profile = Profile(
                    id: fileID,
                    name: config.name,
                    order: try await nextOrder(),
                    type: .local,
                    path: configFile.path
                )

                try await createProfileFile(profile: profile, jsonData: config.content)
            }
        } catch {
            print("❌ Ошибка при обновлении профилей: \(error.localizedDescription)")
        }
    }

    public struct ConfigFileFromServer {
        public let content: String
        public let name: String

        public init(content: String, name: String) {
            self.content = content
            self.name = name
        }
    }

    private static func fetchData(from urlString: String) async throws -> [ConfigFileFromServer]? {
        guard let url = URL(string: urlString) else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"

        let (responseData, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }

        guard let jsonObject = try? JSONSerialization.jsonObject(with: responseData, options: []) as? [[String: Any]] else {
            throw URLError(.cannotParseResponse)
        }

        var parsedConfigs: [ConfigFileFromServer] = []

        for jsonDict in jsonObject {
            guard let configsArray = jsonDict["configs"] as? [String] else { continue }

            for jsonString in configsArray {
                guard
                    let data = jsonString.data(using: .utf8),
                    let dict = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any]
                else {
                    continue
                }

                let outbounds = dict["outbounds"] as? [[String: Any]]
                let outboundType = outbounds?.first?["type"] as? String ?? "null"

                let cleanedAny = stripNulls(dict)
                guard let cleanedDict = cleanedAny as? [String: Any] else { continue }

                let cleanedJson = dictionaryToJSONString(cleanedDict) ?? "{}"
                let serverName = jsonDict["server"] as? String ?? "unknown"

                let config = ConfigFileFromServer(
                    content: cleanedJson,
                    name: "\(serverName)-\(outboundType)"
                )

                parsedConfigs.append(config)
            }
        }

        return parsedConfigs
    }

    private static func dictionaryToJSONString(_ dictionary: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(dictionary) else { return nil }
        guard let jsonData = try? JSONSerialization.data(
            withJSONObject: dictionary,
            options: [.prettyPrinted, .sortedKeys]
        ) else {
            return nil
        }
        return String(data: jsonData, encoding: .utf8)
    }

    private static func normalizeConfigJSON(_ input: String) throws -> String {
        var s = input.trimmingCharacters(in: .whitespacesAndNewlines)

        // Если это JSON string (начинается с "), пытаемся декодировать в обычную строку.
        if s.hasPrefix("\""), let data = s.data(using: .utf8) {
            if let decoded = try? JSONDecoder().decode(String.self, from: data) {
                s = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        guard let data = s.data(using: .utf8) else { return s }

        // fragmentsAllowed чтобы не падать, если вдруг что-то нестандартное.
        let obj = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        let cleaned = stripNulls(obj)

        if JSONSerialization.isValidJSONObject(cleaned),
           let outData = try? JSONSerialization.data(withJSONObject: cleaned, options: [.prettyPrinted, .sortedKeys]),
           let out = String(data: outData, encoding: .utf8) {
            return out
        }

        return s
    }

    private static func stripNulls(_ value: Any) -> Any {
        if value is NSNull { return [:] }

        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            out.reserveCapacity(dict.count)

            for (k, v) in dict {
                if v is NSNull { continue }
                out[k] = stripNulls(v)
            }

            return out
        }

        if let array = value as? [Any] {
            var out: [Any] = []
            out.reserveCapacity(array.count)

            for v in array {
                if v is NSNull { continue }
                out.append(stripNulls(v))
            }

            return out
        }

        return value
    }



    public nonisolated static func uniqueName(_ baseName: String) async throws -> String {
        let profiles = try await list()
        let existingNames: Set<String> = Set(profiles.map { $0.name })
        if !existingNames.contains(baseName) {
            return baseName
        }
        var counter = 1
        while true {
            let candidate = "\(baseName) (\(counter))"
            if !existingNames.contains(candidate) {
                return candidate
            }
            counter += 1
        }
    }
}
