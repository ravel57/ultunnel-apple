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

    @Published public private(set) var measurements: [String: ServerMeasurement] = [:]
    @Published public private(set) var phases: [Int64: String] = [:]
    @Published public private(set) var restorationError: String?
    private var cancellation = MeasurementCancellation()
    private var currentProfiles: [ProfilePreview] = []
    private static let storageKey = "server_rating_results"

    public init() {
        if let data = UserDefaults.standard.data(forKey: Self.storageKey),
           let stored = try? JSONDecoder().decode([String: ServerMeasurement].self, from: data) { measurements = stored }
    }

    public func start(profiles: [ProfilePreview], extensionProfile: ExtensionProfile?, full: Bool, selectedIDs: Set<Int64>? = nil) {
        Task { await check(profiles: profiles, extensionProfile: extensionProfile, full: full, selectedIDs: selectedIDs) }
    }

    public func cancel() { cancellation.cancel() }

    public func ranked(_ profiles: [ProfilePreview]) -> [ProfilePreview] {
        guard profiles.contains(where: { measurements[$0.name]?.score != nil }) else { return profiles }
        return profiles.enumerated().sorted { lhs, rhs in
            let x = measurements[lhs.element.name], y = measurements[rhs.element.name]
            let a = x?.score, b = y?.score
            let ca = a != nil ? 0 : x?.failed == true ? 2 : 1
            let cb = b != nil ? 0 : y?.failed == true ? 2 : 1
            if ca != cb { return ca < cb }
            if a != nil, let sx = x?.speedMeasurementOrder, let sy = y?.speedMeasurementOrder, sx != sy {
                return sx < sy
            }
            if a != b { return (a ?? -1) > (b ?? -1) }
            if a != nil, x?.pingMs != y?.pingMs { return (x?.pingMs ?? 0) < (y?.pingMs ?? 0) }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    public func rank(name: String) -> Int? {
        let ranked = ranked(currentProfiles).filter { measurements[$0.name]?.score != nil }
        return ranked.firstIndex(where: { $0.name == name }).map { $0 + 1 }
    }

    public func refresh(profiles: [ProfilePreview]) {
        guard !checking else { return }
        currentProfiles = profiles
        results = Dictionary(uniqueKeysWithValues: profiles.compactMap { profile in
            guard let measurement = measurements[profile.name] else { return nil }
            return (profile.id, measurement.failed ? .failed(measurement.error ?? String(localized: "Server unavailable")) : .success(measurement.ip ?? ""))
        })
    }

    public var successCount: Int {
        results.values.filter { if case .success = $0 { return true } else { return false } }.count
    }

    public var failedCount: Int {
        results.values.filter { if case .failed = $0 { return true } else { return false } }.count
    }

    public func check(profiles: [ProfilePreview], extensionProfile: ExtensionProfile?, full: Bool = false, selectedIDs: Set<Int64>? = nil) async {
        guard !checking else { return }
        let targetProfiles = selectedIDs.map { ids in profiles.filter { ids.contains($0.id) } } ?? profiles
        guard !targetProfiles.isEmpty else { return }
        checking = true
        cancellation = MeasurementCancellation()
        restorationError = nil
        currentProfiles = profiles
        defer {
            for profile in targetProfiles {
                if case .checking = results[profile.id] {
                    if let old = measurements[profile.name] {
                        results[profile.id] = old.failed ? .failed(old.error ?? String(localized: "Server unavailable")) : .success(old.ip ?? "")
                    } else { results[profile.id] = nil }
                }
                if case let .failed(message) = results[profile.id] {
                    var item = measurements[profile.name] ?? ServerMeasurement(name: profile.name)
                    item.failed = true; item.error = message; item.measuredAt = Date()
                    measurements[profile.name] = item
                }
            }
            if let data = try? JSONEncoder().encode(measurements) { UserDefaults.standard.set(data, forKey: Self.storageKey) }
            let rankedNames = self.ranked(profiles)
                .filter { self.measurements[$0.name]?.failed != true }
                .map(\.name)
            Task {
                await SharedPreferences.profileRanking.set(rankedNames)
            }
            phases = [:]
            checking = false
        }

        if selectedIDs == nil {
            results = Dictionary(uniqueKeysWithValues: targetProfiles.map { ($0.id, .checking) })
        } else {
            for profile in targetProfiles {
                results[profile.id] = .checking
            }
        }

        // 1. Сборка общего конфига; профили с ошибкой сразу помечаются как неработающие.
        var entries: [Entry] = []
        var nextPort = Self.firstPort
        for profile in targetProfiles {
            if cancellation.cancelled { return }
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

        if cancellation.cancelled { return }
        guard let extensionProfile else {
            for entry in entries {
                results[entry.id] = .failed(String(localized: "VPN extension unavailable"))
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

        // Ping/IP in parallel; bandwidth tests run one at a time on the shared connection.
        await withTaskGroup(of: (Int64, ServerMeasurement?, String?).self) { group in
            for entry in entries {
                let name = profiles.first(where: { $0.id == entry.id })!.name
                let previous = measurements[name]
                let cancellation = cancellation
                phases[entry.id] = String(localized: "Pinging…")
                group.addTask {
                    do {
                        var item = previous ?? ServerMeasurement(name: name)
                        let ip = try await Self.requestIP(proxyPort: entry.port)
                        let ping = try await Self.measurePing(port: entry.port, cancellation: cancellation)
                        item.ip = ip; item.pingMs = ping.ping; item.jitterMs = ping.jitter; item.connectMs = ping.connect
                        item.failed = false; item.error = nil; item.measuredAt = Date()
                        if let geo = try? await Self.lookupGeo(port: entry.port), geo.ip == ip {
                            item.country = geo.country; item.city = geo.city
                        } else if previous?.ip != ip { item.country = nil; item.city = nil }
                        return (entry.id, item, nil)
                    } catch { return (entry.id, nil, cancellation.cancelled ? nil : error.localizedDescription) }
                }
            }
            for await (id, measurement, error) in group {
                phases[id] = nil
                if let measurement {
                    measurements[measurement.name] = measurement
                    results[id] = .success(measurement.ip ?? "")
                    if full { phases[id] = String(localized: "Waiting for speed test…") }
                } else if let error {
                    results[id] = .failed(error)
                    if let profile = profiles.first(where: { $0.id == id }) {
                        var item = measurements[profile.name] ?? ServerMeasurement(name: profile.name)
                        item.failed = true; item.error = error; item.measuredAt = Date()
                        measurements[profile.name] = item
                    }
                }
                // Cancellation leaves the previous measurement intact.
            }
        }
        if full {
            let namesByID = Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, $0.name) })
            var sniPairs: [(String, String?)] = entries.map { (namesByID[$0.id]!, IperfSessionEndpoint.sni(in: $0.config)) }
            if selectedIDs != nil {
                let entryIDs = Set(entries.map(\.id))
                for sibling in profiles where !entryIDs.contains(sibling.id) {
                    if let content = try? await sibling.origin.readAsync(),
                       let parsed = try? Self.parse(content) {
                        sniPairs.append((sibling.name, IperfSessionEndpoint.sni(in: parsed)))
                    }
                }
            }
            let panelSnis = IperfSessionEndpoint.siblingSnis(sniPairs)
            let queue = entries.filter { entry in
                if case .success = results[entry.id] { return true }; return false
            }.sorted { a, b in
                let an = profiles.first(where: { $0.id == a.id })!.name
                let bn = profiles.first(where: { $0.id == b.id })!.name
                return (measurements[an]?.pingMs ?? Int.max) < (measurements[bn]?.pingMs ?? Int.max)
            }
            for entry in queue {
                if cancellation.cancelled { break }
                let name = profiles.first(where: { $0.id == entry.id })!.name
                guard var item = measurements[name] else { continue }
                item.downloadMbps = nil; item.uploadMbps = nil; item.speedError = nil
                let profile = profiles.first { $0.id == entry.id }!
                for reverse in [true, false] {
                    if cancellation.cancelled { break }
                    phases[entry.id] = reverse ? String(localized: "Downloading…") : String(localized: "Uploading…")
                    let cancellation = cancellation
                    do {
                        let url = try IperfSessionEndpoint.resolve(baseURL: profile.speedtestBaseURL, subscriptionURL: profile.subscriptionURL ?? profile.remoteURL, sni: IperfSessionEndpoint.sni(in: entry.config) ?? panelSnis[IperfSessionEndpoint.serverKey(profile.name)])
                        let opened = try await IperfSessionAPI.open(port: entry.port, url: url, cancellation: cancellation)
                        let speed = try await Task.detached {
                            try IperfClient.run(port: entry.port, host: opened.session.host, targetPort: opened.session.port,
                                                expiresAt: opened.expiresAt, reverse: reverse, cancellation: cancellation) { [weak self] mbps in
                                Task { @MainActor [weak self] in
                                    self?.phases[entry.id] = String(format: String(localized: "%@ %.1f Mbps…"), reverse ? "↓" : "↑", mbps)
                                }
                            }
                        }.value
                        if reverse { item.downloadMbps = speed } else { item.uploadMbps = speed }
                    } catch {
                        if !cancellation.cancelled { item.speedError = error.localizedDescription }
                        if reverse { break }
                    }
                }
                if cancellation.cancelled, item.downloadMbps == nil {
                    phases[entry.id] = nil
                    continue
                }
                item.speedMeasuredAt = Date()
                measurements[name] = item
                phases[entry.id] = nil
            }
        }

        // 4. Остановка и восстановление VPN.
        await finish(extensionProfile, entries: entries, restoreVPN: restoreVPN)
    }

    private func finish(_ extensionProfile: ExtensionProfile, entries: [Entry], restoreVPN: Bool) async {
        do {
            try await Self.stopAndWait(extensionProfile)
            if let port = entries.first?.port { try await Self.waitForPort(port, open: false, timeout: Self.stopTimeout) }
            if restoreVPN { try await extensionProfile.start() }
        } catch { restorationError = String(localized: "Failed to restore VPN: \(error.localizedDescription)") }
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
            throw checkError(String(localized: "Config root must be a JSON object"))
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
                    guard nodes[tag] == nil else { throw checkError(String(localized: "Duplicate tag \(tag)")) }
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

            guard let main else { throw checkError(String(localized: "Profile has no main outbound/endpoint")) }
            var active = Set<String>()
            var visited = Set<String>()
            var ordered: [String] = []
            func visit(_ tag: String) throws {
                if active.contains(tag) { throw checkError(String(localized: "Cyclic dependency \(tag)")) }
                if visited.contains(tag) { return }
                guard let item = nodes[tag] else { throw checkError(String(localized: "Dependency not found \(tag)")) }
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
                        else { throw checkError(String(localized: "Missing WireGuard/AmneziaWG peer address or port. Refresh configs")) }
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
        throw checkError(String(localized: "VPN stop timed out"))
    }

    private static func waitForPort(_ port: Int32, open: Bool, timeout: TimeInterval) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let isOpen = await Task.detached { canConnect(port: port) }.value
            if isOpen == open { return }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        throw checkError(open ? String(localized: "Check service did not start in \(Int(timeout)) s") : String(localized: "Port \(Int(port)) did not close"))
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
                    throw checkError(String(localized: "ipinfo.io returned HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)"))
                }
                let ip = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                guard IPv4Address(ip) != nil || IPv6Address(ip) != nil else { throw checkError(String(localized: "Response does not contain an IP address")) }
                return ip
            }
            group.addTask {
                try await Task.sleep(nanoseconds: timeoutNs)
                session.invalidateAndCancel()
                throw checkError(String(localized: "No response in 10 s"))
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw checkError(String(localized: "No response in 10 s")) }
            return first
        }
    }

    private nonisolated static func session(port: Int32, delegate: URLSessionTaskDelegate? = nil) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 5
        configuration.connectionProxyDictionary = [
            "HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": Int(port),
            "HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": Int(port),
        ]
        return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    private nonisolated static func measurePing(port: Int32, cancellation: MeasurementCancellation) async throws -> (ping: Int, jitter: Int, connect: Int) {
        let session = session(port: port)
        defer { session.invalidateAndCancel() }
        var lastError: Error = checkError(String(localized: "No response"))
        for url in ["https://www.gstatic.com/generate_204", "https://cp.cloudflare.com/generate_204"] {
            do {
                var samples: [Int] = []
                var connect = 0
                for i in 0..<6 {
                    if cancellation.cancelled { throw CancellationError() }
                    let start = ProcessInfo.processInfo.systemUptime
                    var request = URLRequest(url: URL(string: url)!)
                    request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
                    let (_, response) = try await session.data(for: request)
                    guard let http = response as? HTTPURLResponse, (200..<400).contains(http.statusCode) else { throw checkError(String(localized: "HTTP ping error")) }
                    let ms = Int(((ProcessInfo.processInfo.systemUptime - start) * 1000).rounded())
                    if i == 0 { connect = ms } else { samples.append(ms) }
                }
                let jitter = zip(samples, samples.dropFirst()).reduce(0) { $0 + abs($1.0 - $1.1) } / 4
                return (samples.sorted()[2], jitter, connect)
            } catch { if cancellation.cancelled { throw error }; lastError = error }
        }
        throw lastError
    }

    private nonisolated static func lookupGeo(port: Int32) async throws -> (ip: String?, country: String?, city: String?) {
        let session = session(port: port)
        defer { session.invalidateAndCancel() }
        let (data, _) = try await session.data(from: URL(string: "https://ipinfo.io/json")!)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return (json?["ip"] as? String, json?["country"] as? String, json?["city"] as? String)
    }

    private nonisolated static func checkError(_ message: String) -> NSError {
        NSError(domain: "ProfileConfigCheck", code: -1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
