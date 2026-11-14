import Foundation
import Libbox
import NetworkExtension
import Network

public enum ProfileConfigCheckStatus: Equatable, Sendable {
    case checking
    case success(String)
    case failed(String)
}

/// Параллельная проверка всех профилей за один проход.
///
/// Из всех профилей собирается один общий конфиг sing-box: у каждого профиля свой локальный
/// `mixed`-вход на 127.0.0.1 и route-правило «вход → основной outbound профиля». Конфиг один раз
/// запускается в расширении, после чего все запросы к ipinfo.io идут одновременно через свои порты.
@MainActor
public final class ProfileChecker: ObservableObject {
    public static let requestTimeout: TimeInterval = 10
    private static let firstPort: Int32 = 20000
    private static let readyTimeout: TimeInterval = 15
    private static let stopTimeout: TimeInterval = 10

    @Published public private(set) var checking = false
    @Published public private(set) var results: [Int64: ProfileConfigCheckStatus] = [:]

    public init() {}

    public var successCount: Int {
        results.values.filter { if case .success = $0 { return true } else { return false } }.count
    }

    public var failedCount: Int {
        results.values.filter { if case .failed = $0 { return true } else { return false } }.count
    }

    public func check(profiles: [ProfilePreview], extensionProfile: ExtensionProfile?) async {
        guard !checking else { return }
        checking = true
        defer { checking = false }

        results = Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, .checking) })

        // 1. Сборка общего конфига; профили с ошибкой сразу помечаются как неработающие.
        var entries: [Entry] = []
        var nextPort = Self.firstPort
        for profile in profiles {
            do {
                let content = try await profile.origin.readAsync()
                let port = try Self.availablePort(from: nextPort)
                nextPort = port + 1
                let entry = Entry(id: profile.id, port: port, config: ProfileManager.normalizedMobileConfig(try Self.parse(content)))
                try Self.validate(Self.buildCombinedConfig([entry]))
                entries.append(entry)
            } catch {
                results[profile.id] = .failed(error.localizedDescription)
            }
        }
        guard !entries.isEmpty else { return }

        let combined: String
        do {
            combined = try Self.buildCombinedConfig(entries)
            try Self.validate(combined)
        } catch {
            for entry in entries {
                results[entry.id] = .failed(error.localizedDescription)
            }
            return
        }

        guard let extensionProfile else {
            for entry in entries {
                results[entry.id] = .failed("VPN-расширение недоступно")
            }
            return
        }

        // 2. Остановить пользовательский VPN (если был включён) и запустить общий конфиг один раз.
        let restoreVPN = Self.isActive(extensionProfile.status)
        do {
            try await Self.stopAndWait(extensionProfile)
            try await extensionProfile.start(configOverride: combined)
            try await Self.waitForPort(entries[0].port, open: true, timeout: Self.readyTimeout)
        } catch {
            for entry in entries {
                results[entry.id] = .failed(error.localizedDescription)
            }
            await finish(extensionProfile, entries: entries, restoreVPN: restoreVPN)
            return
        }

        // 3. Все запросы идут одновременно, у каждого свой дедлайн.
        await withTaskGroup(of: (Int64, ProfileConfigCheckStatus).self) { group in
            for entry in entries {
                group.addTask {
                    let status: ProfileConfigCheckStatus
                    do {
                        let ip = try await Self.requestIP(proxyPort: entry.port)
                        status = .success("Работает, IP: \(ip)")
                    } catch {
                        status = .failed(error.localizedDescription)
                    }
                    return (entry.id, status)
                }
            }
            for await (id, status) in group {
                results[id] = status
            }
        }

        // 4. Остановка и восстановление VPN.
        await finish(extensionProfile, entries: entries, restoreVPN: restoreVPN)
    }

    private func finish(_ extensionProfile: ExtensionProfile, entries: [Entry], restoreVPN: Bool) async {
        try? await Self.stopAndWait(extensionProfile)
        if let port = entries.first?.port {
            try? await Self.waitForPort(port, open: false, timeout: Self.stopTimeout)
        }
        if restoreVPN {
            try? await extensionProfile.start()
        }
    }

    // MARK: - Config

    private struct Entry {
        let id: Int64
        let port: Int32
        let config: [String: Any]
    }

    private nonisolated static func parse(_ content: String) throws -> [String: Any] {
        guard let data = content.data(using: .utf8),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            throw checkError("Корневой элемент конфига должен быть JSON-объектом")
        }
        return object
    }

    private static func availablePort(from start: Int32) throws -> Int32 {
        var port: Int32 = 0
        var error: NSError?
        LibboxAvailablePort(start, &port, &error)
        if let error { throw error }
        return port
    }

    private static func validate(_ content: String) throws {
        var error: NSError?
        LibboxCheckConfig(content, &error)
        if let error {
            let clean = error.localizedDescription.replacingOccurrences(of: "\u{1b}\\[[0-?]*[ -/]*[@-~]", with: "", options: .regularExpression)
            throw checkError(clean)
        }
    }

    private nonisolated static func buildCombinedConfig(_ entries: [Entry]) throws -> String {
        var inbounds: [[String: Any]] = []
        var outbounds: [[String: Any]] = [["type": "direct", "tag": "direct"]]
        var endpoints: [[String: Any]] = []
        var rules: [[String: Any]] = []

        for entry in entries {
            let prefix = "p\(entry.id)-"
            let route = entry.config["route"] as? [String: Any]
            let rawOutbounds = entry.config["outbounds"] as? [[String: Any]] ?? []
            let rawEndpoints = entry.config["endpoints"] as? [[String: Any]] ?? []
            var nodes: [String: [String: Any]] = [:]
            for (section, items) in [("outbound", rawOutbounds), ("endpoint", rawEndpoints)] {
                for (index, value) in items.enumerated() {
                    var item = value
                    let tag = item["tag"] as? String ?? "\(section)-\(index)"
                    guard nodes[tag] == nil else { throw checkError("Повторяется тег \(tag)") }
                    item["tag"] = tag
                    nodes[tag] = item
                }
            }
            let main = nodes["proxy"] != nil ? "proxy" : (route?["final"] as? String).flatMap { tag in
                guard let node = nodes[tag], !["direct", "block", "dns"].contains(node["type"] as? String ?? "") else { return nil as String? }
                return tag
            }
                ?? rawEndpoints.first.map { $0["tag"] as? String ?? "endpoint-0" }
                ?? rawOutbounds.enumerated().first(where: { !["direct", "block", "dns"].contains($0.element["type"] as? String ?? "") })
                    .map { $0.element["tag"] as? String ?? "outbound-\($0.offset)" }

            guard let main else { throw checkError("В профиле нет основного outbound/endpoint") }
            var active = Set<String>()
            var visited = Set<String>()
            var ordered: [String] = []
            func visit(_ tag: String) throws {
                if active.contains(tag) { throw checkError("Циклическая зависимость \(tag)") }
                if visited.contains(tag) { return }
                guard let item = nodes[tag] else { throw checkError("Не найдена зависимость \(tag)") }
                active.insert(tag)
                for key in ["detour", "default"] {
                    if let dependency = item[key] as? String, !dependency.isEmpty { try visit(dependency) }
                }
                for dependency in item["outbounds"] as? [String] ?? [] { try visit(dependency) }
                active.remove(tag)
                visited.insert(tag)
                ordered.append(tag)
            }
            try visit(main)
            let endpointTags = Set(rawEndpoints.enumerated().map { $0.element["tag"] as? String ?? "endpoint-\($0.offset)" })
            var srcOutbounds: [[String: Any]] = []
            var srcEndpoints: [[String: Any]] = []
            for tag in ordered {
                guard var item = nodes[tag] else { continue }
                item.removeValue(forKey: "domain_resolver")
                item["tag"] = prefix + tag
                for key in ["detour", "default"] {
                    if let dependency = item[key] as? String, !dependency.isEmpty { item[key] = prefix + dependency }
                }
                if let dependencies = item["outbounds"] as? [String] { item["outbounds"] = dependencies.map { prefix + $0 } }
                if endpointTags.contains(tag) {
                    if item["type"] as? String == "wireguard" {
                        let peers = item["peers"] as? [[String: Any]] ?? []
                        guard !peers.isEmpty, peers.allSatisfy({ !($0["address"] as? String ?? "").isEmpty && ($0["port"] as? Int ?? 0) > 0 })
                        else { throw checkError("Нет адреса или порта peer WireGuard/AmneziaWG. Обновите конфиги") }
                        item["system"] = false
                        item["listen_port"] = 0
                        item.removeValue(forKey: "name")
                    }
                    srcEndpoints.append(item)
                } else { srcOutbounds.append(item) }
            }

            let inboundTag = "check-in-\(entry.id)"
            inbounds.append([
                "type": "mixed",
                "tag": inboundTag,
                "listen": "127.0.0.1",
                "listen_port": Int(entry.port),
            ])
            outbounds += srcOutbounds
            endpoints += srcEndpoints
            rules.append(["inbound": [inboundTag], "action": "route", "outbound": prefix + main])
        }

        var config: [String: Any] = [
            "log": ["level": "error"],
            "dns": ["strategy": "ipv4_only", "servers": [["type": "udp", "server": "1.1.1.1", "tag": "local"]]],
            "inbounds": inbounds,
            "outbounds": outbounds,
            "route": [
                "rules": rules,
                "final": "direct",
                "default_domain_resolver": ["server": "local", "strategy": "ipv4_only"],
            ] as [String: Any],
        ]
        if !endpoints.isEmpty { config["endpoints"] = endpoints }

        let data = try JSONSerialization.data(withJSONObject: config)
        return String(decoding: data, as: UTF8.self)
    }

    // Reuse the same dependency/tag/WireGuard preparation inside the iOS extension.
    nonisolated static func recoveryCandidate(id: Int64, content: String, port: Int32) throws -> String {
        let config = ProfileManager.normalizedMobileConfig(try parse(content))
        return try buildCombinedConfig([Entry(id: id, port: port, config: config)])
    }

    nonisolated static func recoveryCandidates(_ candidates: [(id: Int64, content: String, port: Int32)]) throws -> String {
        try buildCombinedConfig(candidates.map {
            Entry(id: $0.id, port: $0.port, config: ProfileManager.normalizedMobileConfig(try parse($0.content)))
        })
    }

    // MARK: - Tunnel control

    private static func isActive(_ status: NEVPNStatus) -> Bool {
        switch status {
        case .connected, .connecting, .reasserting: return true
        default: return false
        }
    }

    private static func isStopped(_ status: NEVPNStatus) -> Bool {
        status == .disconnected || status == .invalid
    }

    private static func stopAndWait(_ extensionProfile: ExtensionProfile) async throws {
        if isStopped(extensionProfile.status) { return }
        try await extensionProfile.stop()
        let deadline = Date().addingTimeInterval(stopTimeout)
        while Date() < deadline {
            if isStopped(extensionProfile.status) { return }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        throw checkError("Таймаут остановки VPN")
    }

    private static func waitForPort(_ port: Int32, open: Bool, timeout: TimeInterval) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let isOpen = await Task.detached { canConnect(port: port) }.value
            if isOpen == open { return }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        throw checkError(open ? "Сервис проверки не запустился за \(Int(timeout)) с" : "Порт \(port) не закрылся")
    }

    private nonisolated static func canConnect(port: Int32) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port)).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }

    // MARK: - Request

    private nonisolated static func requestIP(proxyPort: Int32) async throws -> String {
        var errors: [String] = []
        for url in ["https://ipinfo.io/ip", "https://api.ipify.org"] {
            do { return try await requestIP(proxyPort: proxyPort, url: url) }
            catch {
                if Task.isCancelled { throw CancellationError() }
                errors.append("\(url): \(error.localizedDescription)")
            }
        }
        throw checkError(errors.joined(separator: "; "))
    }

    private nonisolated static func requestIP(proxyPort: Int32, url: String) async throws -> String {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.waitsForConnectivity = false
        configuration.connectionProxyDictionary = [
            "HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": Int(proxyPort),
            "HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": Int(proxyPort),
        ]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: URL(string: url)!)
        request.setValue("Ultunnel/ConfigCheck", forHTTPHeaderField: "User-Agent")

        // Общий дедлайн: по истечении соединение рвётся.
        let timeoutNs = UInt64(requestTimeout * 1_000_000_000)
        return try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse, (200 ... 299).contains(http.statusCode) else {
                    throw checkError("ipinfo.io вернул HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
                }
                let ip = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                guard IPv4Address(ip) != nil || IPv6Address(ip) != nil else { throw checkError("Ответ не содержит IP-адрес") }
                return ip
            }
            group.addTask {
                try await Task.sleep(nanoseconds: timeoutNs)
                session.invalidateAndCancel()
                throw checkError("Нет ответа за 10 с")
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw checkError("Нет ответа за 10 с") }
            return first
        }
    }

    private nonisolated static func checkError(_ message: String) -> NSError {
        NSError(domain: "ProfileConfigCheck", code: -1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
