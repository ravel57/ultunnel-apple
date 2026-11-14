#if os(iOS)
import Foundation
import Libbox

/// Local IPC only; keeps baselines for open user connections, not browsing history.
final class IOSRecoveryActivity {
    struct Snapshot { let recent: Bool; let version: UInt64 }
    private let lock = NSLock()
    private var epoch: UInt64 = 0
    private var running = false
    private var ready = false
    private var version: UInt64 = 0
    private var lastTraffic: TimeInterval = -1
    private var lastConnect: TimeInterval = -100
    private var downloads: [String: Int64] = [:]
    private var client: LibboxCommandClient?
    private let queue = DispatchQueue(label: "ultunnel.recovery.connections", qos: .utility)

    func ensureConnected(force: Bool = false) {
        let attempt: (UInt64, LibboxCommandClient?)? = lock.withLock {
            let now = ProcessInfo.processInfo.systemUptime
            guard !force || running else { return nil }
            guard force || !running || (!ready && now - lastConnect >= 60) else { return nil }
            epoch &+= 1
            running = true
            ready = false
            downloads.removeAll()
            lastTraffic = -1
            lastConnect = now
            let old = client
            client = nil
            return (epoch, old)
        }
        guard let (token, old) = attempt else { return }
        queue.async { [weak self] in
            try? old?.disconnect()
            guard let self, self.isCurrent(token) else { return }
            let options = LibboxCommandClientOptions()
            options.addCommand(LibboxCommandConnections)
            options.statusInterval = 5 * Int64(NSEC_PER_SEC)
            guard let client = LibboxNewCommandClient(Handler(self, token), options) else { return }
            do {
                try client.connect()
                let keep = self.lock.withLock { () -> Bool in
                    guard self.running, self.epoch == token else { return false }
                    self.client = client
                    return true
                }
                if !keep { try? client.disconnect() }
            } catch { self.invalidate(token) }
        }
    }

    func stop() {
        let old: LibboxCommandClient? = lock.withLock {
            running = false
            ready = false
            epoch &+= 1
            version &+= 1
            downloads.removeAll()
            lastTraffic = -1
            let old = client
            client = nil
            return old
        }
        queue.async { try? old?.disconnect() }
    }

    func snapshot() -> Snapshot? {
        lock.withLock {
            guard running, ready else { return nil }
            return Snapshot(recent: lastTraffic >= 0 && ProcessInfo.processInfo.systemUptime - lastTraffic <= 10,
                            version: version)
        }
    }

    func activityVersion() -> UInt64 { lock.withLock { version } }
    private func isCurrent(_ token: UInt64) -> Bool { lock.withLock { running && epoch == token } }
    private func invalidate(_ token: UInt64) {
        lock.withLock {
            guard running, epoch == token else { return }
            ready = false
            downloads.removeAll()
            lastTraffic = -1
        }
    }

    private func userConnection(_ connection: LibboxConnection) -> Bool {
        // Direct/DNS traffic can remain healthy while the VPN server is unreachable.
        !["direct", "block", "dns"].contains(connection.outboundType) &&
            connection.inbound != IOSRecoveryConfig.healthTag &&
            !connection.inbound.hasPrefix("check-in-")
    }

    private func progress() {
        lastTraffic = ProcessInfo.processInfo.systemUptime
        version &+= 1
    }

    private func receive(_ events: LibboxConnectionEvents, token: UInt64) {
        lock.withLock {
            guard running, epoch == token else { return }
            if events.reset {
                downloads.removeAll()
                lastTraffic = -1
                ready = true
            }
            guard let iterator = events.iterator() else { return }
            while iterator.hasNext() {
                guard let event = iterator.next() else { break }
                switch Int64(event.type) {
                case LibboxConnectionEventNew:
                    guard let connection = event.connection, connection.closedAt == 0,
                          userConnection(connection) else { continue }
                    let previous = downloads.updateValue(connection.downlinkTotal, forKey: event.id_) ?? 0
                    if !events.reset, connection.downlinkTotal > previous { progress() }
                case LibboxConnectionEventUpdate:
                    guard let previous = downloads[event.id_] else { continue }
                    downloads[event.id_] = previous &+ max(0, event.downlinkDelta)
                    if event.downlinkDelta > 0 { progress() }
                case LibboxConnectionEventClosed:
                    guard let previous = downloads.removeValue(forKey: event.id_) else { continue }
                    if let connection = event.connection, userConnection(connection), connection.downlinkTotal > previous {
                        progress()
                    }
                default: break
                }
            }
        }
    }

    private final class Handler: NSObject, LibboxCommandClientHandlerProtocol {
        weak var owner: IOSRecoveryActivity?
        let token: UInt64
        init(_ owner: IOSRecoveryActivity, _ token: UInt64) { self.owner = owner; self.token = token }
        func connected() {}
        func disconnected(_: String?) { owner?.invalidate(token) }
        func write(_ events: LibboxConnectionEvents?) { if let events { owner?.receive(events, token: token) } }
        func clearLogs() {}
        func setDefaultLogLevel(_: Int32) {}
        func writeLogs(_: LibboxLogIteratorProtocol?) {}
        func writeGroups(_: LibboxOutboundGroupIteratorProtocol?) {}
        func writeOutbounds(_: LibboxOutboundGroupItemIteratorProtocol?) {}
        func writeStatus(_: LibboxStatusMessage?) {}
        func initializeClashMode(_: LibboxStringIteratorProtocol?, currentMode _: String?) {}
        func updateClashMode(_: String?) {}
    }
}

enum IOSRecoveryConfig {
    static let healthTag = "ultunnel-recovery-health"
    struct Prepared { let content: String; let port: Int32 }

    static func parse(_ content: String) throws -> [String: Any] {
        guard let data = content.data(using: .utf8),
              let config = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw NSError(domain: "AutoRecovery", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid profile JSON"]) }
        return config
    }

    static func encode(_ config: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: config), as: UTF8.self)
    }

    static func availablePort(from start: Int32 = 29000) throws -> Int32 {
        var port: Int32 = 0
        var error: NSError?
        LibboxAvailablePort(start, &port, &error)
        if let error { throw error }
        return port
    }

    static func validate(_ content: String) throws {
        var error: NSError?
        LibboxCheckConfig(content, &error)
        if let error { throw error }
    }

    static func prepare(_ content: String) throws -> Prepared {
        var config = ProfileManager.normalizedMobileConfig(try parse(content))
        let outbounds = config["outbounds"] as? [[String: Any]] ?? []
        let endpoints = config["endpoints"] as? [[String: Any]] ?? []
        let nodes = outbounds + endpoints
        var route = config["route"] as? [String: Any] ?? [:]
        let final = route["final"] as? String
        guard let primary = nodes.first(where: { $0["tag"] as? String == final && final != nil && !["direct", "block", "dns"].contains($0["type"] as? String ?? "") })
                ?? nodes.first(where: { $0["tag"] as? String == "proxy" })
                ?? nodes.first(where: { !["direct", "block", "dns"].contains($0["type"] as? String ?? "") }),
              let tag = primary["tag"] as? String, !tag.isEmpty
        else { throw NSError(domain: "AutoRecovery", code: 2, userInfo: [NSLocalizedDescriptionKey: "Missing proxy tag"]) }
        var inbounds = config["inbounds"] as? [[String: Any]] ?? []
        guard !inbounds.contains(where: { $0["tag"] as? String == healthTag }) else {
            throw NSError(domain: "AutoRecovery", code: 3)
        }
        let port = try availablePort()
        inbounds.append(["type": "mixed", "tag": healthTag, "listen": "127.0.0.1", "listen_port": Int(port)])
        route["rules"] = [["inbound": [healthTag], "action": "route", "outbound": tag]] + (route["rules"] as? [[String: Any]] ?? [])
        config["inbounds"] = inbounds
        config["route"] = route
        return Prepared(content: try encode(config), port: port)
    }

    static func merge(_ active: String, _ candidate: String) throws -> String {
        var config = try parse(active)
        let check = try parse(candidate)
        for key in ["inbounds", "outbounds", "endpoints"] {
            let existing = config[key] as? [[String: Any]] ?? []
            let tags = Set(existing.compactMap { $0["tag"] as? String })
            let added = (check[key] as? [[String: Any]] ?? []).filter {
                !(key == "outbounds" && $0["tag"] as? String == "direct" && $0["type"] as? String == "direct")
            }
            guard added.allSatisfy({ !tags.contains($0["tag"] as? String ?? "") }) else {
                throw NSError(domain: "AutoRecovery", code: 4, userInfo: [NSLocalizedDescriptionKey: "Recovery tag collision"])
            }
            config[key] = existing + added
        }
        var route = config["route"] as? [String: Any] ?? [:]
        let checkRoute = check["route"] as? [String: Any] ?? [:]
        route["rules"] = (checkRoute["rules"] as? [[String: Any]] ?? []) + (route["rules"] as? [[String: Any]] ?? [])
        config["route"] = route
        return try encode(config)
    }
}
#endif
