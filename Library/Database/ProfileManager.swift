import Foundation
import GRDB
import Network

public enum ProfileManager {
    public nonisolated static func normalizedMobileConfig(_ config: [String: Any]) -> [String: Any] {
        var result = config
        result["outbounds"] = (config["outbounds"] as? [[String: Any]] ?? []).map { outbound in
            var outbound = outbound
            if var transport = outbound["transport"] as? [String: Any] {
                if transport["type"] as? String == "grpc", transport["service_name"] == nil,
                   transport["path"] != nil || transport["mode"] != nil { transport["type"] = "xhttp" }
                if transport["type"] as? String != "xhttp" { transport.removeValue(forKey: "mode") }
                outbound["transport"] = transport
            }
            return outbound
        }
        return result
    }

    public nonisolated static func mobileProtocolName(_ config: [String: Any]) -> String {
        let nodes = (config["endpoints"] as? [[String: Any]] ?? []) + (config["outbounds"] as? [[String: Any]] ?? [])
        let final = (config["route"] as? [String: Any])?["final"] as? String
        guard let primary = nodes.first(where: { $0["tag"] as? String == "proxy" })
            ?? nodes.first(where: { final != nil && $0["tag"] as? String == final })
            ?? nodes.first(where: { !["direct", "block", "dns"].contains($0["type"] as? String ?? "") }) else { return "unknown" }
        let type = primary["type"] as? String ?? "unknown"
        let keys = ["jc", "jmin", "jmax", "s1", "s2", "s3", "s4", "h1", "h2", "h3", "h4", "i1", "i2", "i3", "i4", "i5",
                    "header_protection_key", "content_padding_addition", "rekey_after_time", "rekey_timeout", "reject_after_time",
                    "keepalive_timeout", "max_handshake_attempts", "random_trailers", "disable_cookies"]
        if type == "wireguard", keys.contains(where: { key in
            guard let value = primary[key], !(value is NSNull) else { return false }
            if let number = value as? NSNumber { return number.doubleValue != 0 }
            if let text = value as? String { return !text.isEmpty }
            return false
        }) { return "amnezia_wg" }
        if type == "shadowsocks", let detour = primary["detour"] as? String,
           nodes.contains(where: { $0["tag"] as? String == detour && $0["type"] as? String == "shadowtls" }) { return "shadowtls" }
        return type
    }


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
            let trimmedAccessKey = accessKey.trimmingCharacters(in: .whitespacesAndNewlines)

            guard !trimmedAccessKey.isEmpty else {
                print("⚠ Access Key пустой.")
                return
            }

            await ServerSplitRoutingService.refresh(accessKey: trimmedAccessKey)

            #if os(tvOS)
                let platform = "ios"
            #else
                let platform = "ios"
            #endif

            guard let encodedAccessKey = trimmedAccessKey.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else {
                print("❌ Не удалось закодировать Access Key.")
                return
            }

            let urlString = "https://admin.ultunnel.ru/api/v1/get-users-proxy-servers-singbox?secretKey=\(encodedAccessKey)&platform=\(platform)"

            guard let fetchedData = try await fetchData(from: urlString), !fetchedData.isEmpty else {
                print("⚠ Нет новых конфигураций.")
                return
            }

            let existing = try await list()
            // Запоминаем имя выбранного профиля: после пересоздания ID меняются.
            let previousSelectedID = await SharedPreferences.selectedProfileID.get()
            let previousSelectedName = existing.first { $0.id == previousSelectedID }?.name
            for p in existing {
                if !p.path.isEmpty {
                    try? FileManager.default.removeItem(atPath: p.path)
                }
                try await delete(p)
            }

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
                    path: configFile.path,
                    subscriptionURL: config.subscriptionUrl,
                    speedtestBaseURL: config.speedtestBaseUrl
                )

                try await createProfileFile(profile: profile, jsonData: config.content)
            }
            let profiles = try await list()

            let restored = previousSelectedName.flatMap { name in profiles.first { $0.name == name } }
            if let selected = restored ?? profiles.first, let id = selected.id {
                await SharedPreferences.selectedProfileID.set(id)
                print("✅ Selected profile ID: \(id)")
            }
            await SharedPreferences.subscriptionUpdatedAt.set(Int64(Date().timeIntervalSince1970))
            await SharedPreferences.subscriptionAccessKey.set(trimmedAccessKey)
        } catch {
            print("❌ Ошибка при обновлении профилей: \(error.localizedDescription)")
        }
    }

    public static let subscriptionIntervals: [Int] = [1, 3, 6, 12, 24]

    @discardableResult
    public static func refreshSubscriptionIfNeeded(accessKey: String? = nil) async -> Bool {
        guard await SharedPreferences.subscriptionAutoUpdate.get() else {
            return false
        }
        let key: String
        if let accessKey, !accessKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            key = accessKey.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            key = await SharedPreferences.subscriptionAccessKey.get().trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !key.isEmpty else {
            return false
        }
        let hours = max(1, min(168, await SharedPreferences.subscriptionUpdateHours.get()))
        let lastUpdated = await SharedPreferences.subscriptionUpdatedAt.get()
        let now = Int64(Date().timeIntervalSince1970)
        if lastUpdated > 0, now - lastUpdated < Int64(hours) * 3600 {
            return false
        }
        let before = lastUpdated
        await reload(accessKey: key)
        let after = await SharedPreferences.subscriptionUpdatedAt.get()
        return after > before
    }

    public struct ConfigFileFromServer {
        public let content: String
        public let name: String
        public let subscriptionUrl: String?
        public let speedtestBaseUrl: String?

        public init(content: String, name: String, subscriptionUrl: String? = nil, speedtestBaseUrl: String? = nil) {
            self.content = content
            self.name = name
            self.subscriptionUrl = subscriptionUrl
            self.speedtestBaseUrl = speedtestBaseUrl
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
            guard let configsArray = jsonDict["configs"] as? [String] else {
                continue
            }

            for jsonString in configsArray {
                guard
                    let data = jsonString.data(using: .utf8),
                    let dict = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any]
                else {
                    continue
                }

                let normalized = normalizedMobileConfig(dict)
                let outboundType = mobileProtocolName(normalized)

                let cleanedAny = stripNulls(normalized)
                guard let cleanedDict = cleanedAny as? [String: Any] else {
                    continue
                }

                let cleanedJson = dictionaryToJSONString(cleanedDict) ?? "{}"
                let serverName = jsonDict["server"] as? String ?? "unknown"

                let config = ConfigFileFromServer(
                    content: cleanedJson,
                    name: "\(serverName)-\(outboundType)",
                    subscriptionUrl: jsonDict["subscriptionUrl"] as? String,
                    speedtestBaseUrl: jsonDict["speedtestBaseUrl"] as? String
                )

                parsedConfigs.append(config)
            }
        }

        return parsedConfigs
    }

    private static func dictionaryToJSONString(_ dictionary: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(dictionary) else {
            return nil
        }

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

        if s.hasPrefix("\""), let data = s.data(using: .utf8) {
            if let decoded = try? JSONDecoder().decode(String.self, from: data) {
                s = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        guard let data = s.data(using: .utf8) else {
            return s
        }

        let obj = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        let cleaned = stripNulls((obj as? [String: Any]).map { normalizedMobileConfig($0) as Any } ?? obj)

        if JSONSerialization.isValidJSONObject(cleaned),
           let outData = try? JSONSerialization.data(withJSONObject: cleaned, options: [.prettyPrinted, .sortedKeys]),
           let out = String(data: outData, encoding: .utf8) {
            return out
        }

        return s
    }

    private static func stripNulls(_ value: Any) -> Any {
        if value is NSNull {
            return [:]
        }

        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            out.reserveCapacity(dict.count)

            for (k, v) in dict {
                if v is NSNull {
                    continue
                }

                out[k] = stripNulls(v)
            }

            return out
        }

        if let array = value as? [Any] {
            var out: [Any] = []
            out.reserveCapacity(array.count)

            for v in array {
                if v is NSNull {
                    continue
                }

                out.append(stripNulls(v))
            }

            return out
        }

        return value
    }

    public nonisolated static func checkProfileConfig(_ profileID: Int64) async throws -> String {
        guard let profile = try await get(profileID) else {
            throw configCheckError(String(localized: "Profile not found"))
        }

        let configContent = try await profile.readAsync()
        return try await checkConfigContent(configContent)
    }

    private static func checkConfigContent(_ configContent: String) async throws -> String {
        guard let data = configContent.data(using: .utf8) else {
            throw configCheckError(String(localized: "Failed to read config as UTF-8"))
        }

        let object = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])

        guard let json = object as? [String: Any] else {
            throw configCheckError(String(localized: "Config root must be a JSON object"))
        }

        guard let outbounds = json["outbounds"] as? [[String: Any]], !outbounds.isEmpty else {
            throw configCheckError(String(localized: "Config has no outbounds section"))
        }

        guard let endpoint = firstCheckableOutbound(from: outbounds) else {
            throw configCheckError(String(localized: "No outbound with server and server_port found"))
        }

        try await checkTCPConnection(
            host: endpoint.host,
            port: endpoint.port,
            timeout: 5
        )

        return "\(endpoint.type) \(endpoint.host):\(endpoint.port)"
    }

    private struct CheckableOutbound: Sendable {
        let type: String
        let host: String
        let port: UInt16
    }

    private static func firstCheckableOutbound(from outbounds: [[String: Any]]) -> CheckableOutbound? {
        let ignoredTypes: Set<String> = [
            "direct",
            "block",
            "dns",
            "selector",
            "urltest"
        ]

        for outbound in outbounds {
            let type = outbound["type"] as? String ?? "unknown"

            if ignoredTypes.contains(type) {
                continue
            }

            guard let host = outbound["server"] as? String, !host.isEmpty else {
                continue
            }

            guard
                let rawPort = outbound["server_port"] ?? outbound["serverPort"] ?? outbound["port"],
                let portInt = intValue(rawPort),
                portInt > 0,
                portInt <= 65535
            else {
                continue
            }

            return CheckableOutbound(
                type: type,
                host: host,
                port: UInt16(portInt)
            )
        }

        return nil
    }

    private static func intValue(_ value: Any) -> Int? {
        if let value = value as? Int {
            return value
        }

        if let value = value as? UInt16 {
            return Int(value)
        }

        if let value = value as? NSNumber {
            return value.intValue
        }

        if let value = value as? String {
            return Int(value)
        }

        return nil
    }

    private static func checkTCPConnection(
        host: String,
        port: UInt16,
        timeout: TimeInterval
    ) async throws {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw configCheckError(String(localized: "Invalid port: \(Int(port))"))
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let connection = NWConnection(
                host: NWEndpoint.Host(host),
                port: nwPort,
                using: .tcp
            )

            let box = ConnectionCheckBox()

            func finishSuccess() {
                box.finish {
                    connection.cancel()
                    continuation.resume()
                }
            }

            func finishFailure(_ message: String) {
                box.finish {
                    connection.cancel()
                    continuation.resume(throwing: configCheckError(message))
                }
            }

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finishSuccess()

                case .failed(let nwError):
                    finishFailure(String(localized: "Cannot connect to \(host):\(Int(port)). \(nwError.localizedDescription)"))

                case .waiting(let nwError):
                    finishFailure(String(localized: "Waiting to connect to \(host):\(Int(port)). \(nwError.localizedDescription)"))

                case .cancelled:
                    break

                default:
                    break
                }
            }

            let queue = DispatchQueue(label: "profile.config.check.\(UUID().uuidString)")
            connection.start(queue: queue)

            queue.asyncAfter(deadline: .now() + timeout) {
                finishFailure(String(localized: "Connection to \(host):\(Int(port)) timed out"))
            }
        }
    }

    private final class ConnectionCheckBox: @unchecked Sendable {
        private let lock = NSLock()
        private var completed = false

        func finish(_ action: () -> Void) {
            lock.lock()

            guard !completed else {
                lock.unlock()
                return
            }

            completed = true
            lock.unlock()

            action()
        }
    }

    private static func configCheckError(_ message: String) -> NSError {
        NSError(
            domain: "ProfileConfigCheck",
            code: -1,
            userInfo: [
                NSLocalizedDescriptionKey: message
            ]
        )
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
