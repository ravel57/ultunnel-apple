import Foundation

public enum IperfSessionEndpoint {
    public static func resolve(baseURL: String?, subscriptionURL: String?, sni: String? = nil) throws -> URL {
        if let baseURL, !baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return try fromBase(baseURL) }
        if let subscriptionURL, !subscriptionURL.isEmpty { return try fromSubscription(subscriptionURL) }
        if let sni, !sni.isEmpty { return try fromSni(sni) }
        throw IperfClient.error(String(localized: "No SNI found in config or sibling server profiles for speed test"))
    }

    public static func fromSni(_ sni: String) throws -> URL {
        let source = sni.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var url = URLComponents(string: source.contains("://") ? source : "https://" + source),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""), let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              ["", "/"].contains(url.percentEncodedPath), url.port.map({ (1...65535).contains($0) }) ?? true else {
            throw IperfClient.error(String(localized: "Invalid server panel SNI"))
        }
        url.percentEncodedPath = "/sub"
        guard let base = url.url else { throw IperfClient.error(String(localized: "Invalid server panel SNI")) }
        return try fromBase(base.absoluteString)
    }

    public static func serverKey(_ name: String) -> String {
        guard let dash = name.lastIndex(of: "-") else { return name.lowercased() }
        return name[..<dash].lowercased()
    }

    public static func siblingSnis(_ profiles: [(String, String?)]) -> [String: String] {
        var groups: [String: Set<String>] = [:]
        for (name, sni) in profiles {
            guard let sni, let endpoint = try? fromSni(sni), var origin = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else { continue }
            origin.percentEncodedPath = ""
            origin.scheme = origin.scheme?.lowercased()
            origin.host = origin.host?.lowercased()
            if origin.port == (origin.scheme == "https" ? 443 : 80) { origin.port = nil }
            guard let origin = origin.url?.absoluteString else { continue }
            groups[serverKey(name), default: []].insert(origin)
        }
        return groups.compactMapValues { $0.count == 1 ? $0.first : nil }
    }

    public static func sni(in config: [String: Any]) -> String? {
        let nodes = (config["endpoints"] as? [[String: Any]] ?? []) + (config["outbounds"] as? [[String: Any]] ?? [])
        func proxy(_ node: [String: Any]) -> Bool { !["direct", "block", "dns"].contains(node["type"] as? String ?? "") }
        func text(_ node: [String: Any], _ key: String) -> String? { (node[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        let final = (config["route"] as? [String: Any])?["final"] as? String
        guard var node = nodes.first(where: { text($0, "tag") == "proxy" })
            ?? nodes.first(where: { final != nil && text($0, "tag") == final && proxy($0) })
            ?? nodes.first(where: proxy) else { return nil }
        var visited: Set<String> = []
        for _ in 0..<32 {
            let tls = node["tls"] as? [String: Any]
            // ShadowTLS and Reality use SNI for camouflage, not panel discovery.
            if text(node, "type") == "shadowtls" || (tls?["reality"] as? [String: Any])?["enabled"] as? Bool == true || tls?["enabled"] as? Bool == false { return nil }
            if let tls, let sni = text(tls, "server_name") { return sni }
            guard let next = text(node, "default")
                ?? (node["outbounds"] as? [String])?.first(where: { tag in nodes.contains { text($0, "tag") == tag && proxy($0) } })
                ?? text(node, "detour"), visited.insert(next).inserted,
                let target = nodes.first(where: { text($0, "tag") == next }) else { return nil }
            node = target
        }
        return nil
    }

    public static func fromBase(_ baseURL: String) throws -> URL {
        let source = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var url = URLComponents(string: source), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil, url.port.map({ (1...65535).contains($0) }) ?? true else {
            throw IperfClient.error(String(localized: "Invalid panel URL for speed test"))
        }
        var path = url.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        url.percentEncodedPath = path + "/speedtest/iperf/session"
        guard let endpoint = url.url else { throw IperfClient.error(String(localized: "Invalid panel URL for speed test")) }
        return endpoint
    }

    public static func fromSubscription(_ source: String?) throws -> URL {
        guard let source, !source.isEmpty else {
            throw IperfClient.error(String(localized: "No source subscription URL for speed test. Refresh or import the profile from a subscription"))
        }
        guard var url = URLComponents(string: source), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else {
            throw IperfClient.error(String(localized: "Invalid subscription URL"))
        }
        var path = url.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        guard !path.isEmpty, let slash = path.lastIndex(of: "/") else {
            throw IperfClient.error(String(localized: "Invalid subscription URL"))
        }
        url.percentEncodedPath = String(path[..<slash]) + "/speedtest/iperf/session"
        url.query = nil
        url.fragment = nil
        guard let endpoint = url.url else { throw IperfClient.error(String(localized: "Invalid subscription URL")) }
        return endpoint
    }
}

/// POST creates a server; do not replay it implicitly via redirects.
final class IperfSessionHTTPDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum IperfSessionAPI {
    static func open(port: Int32, url: URL, cancellation: MeasurementCancellation) async throws -> (session: IperfSession, expiresAt: TimeInterval) {
        if cancellation.cancelled { throw CancellationError() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 8
        configuration.connectionProxyDictionary = [
            "HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": Int(port),
            "HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": Int(port),
        ]
        let session = URLSession(configuration: configuration, delegate: IperfSessionHTTPDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        for attempt in 0..<2 {
            if cancellation.cancelled { throw CancellationError() }
            let started = ProcessInfo.processInfo.systemUptime
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, response) = try await session.data(for: request)
            if cancellation.cancelled { throw CancellationError() }
            guard let response = response as? HTTPURLResponse else { throw IperfClient.error(String(localized: "Invalid iperf3 session API response")) }
            if response.statusCode == 429, attempt == 0 {
                let retry = response.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init)
                let waitSeconds = min(max(retry ?? 2, 1), 5)
                for _ in 0..<(waitSeconds * 5) {
                    if cancellation.cancelled { throw CancellationError() }
                    try await Task.sleep(nanoseconds: 200_000_000)
                }
                continue
            }
            guard response.statusCode == 200 else {
                let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                let message = body?["error"] as? String ?? "HTTP \(response.statusCode)"
                let retry = response.statusCode == 429 ? response.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init) : nil
                let retryText = retry.map { String(localized: "; retry in \($0) s") } ?? ""
                throw IperfClient.error(String(localized: "iperf3 session: \(message)") + retryText)
            }
            let result = try IperfSession.decode(data)
            let expiresAt = started + Double(result.expiresInSeconds)
            guard ProcessInfo.processInfo.systemUptime < expiresAt else { throw IperfClient.error(String(localized: "iperf3 session expired")) }
            return (result, expiresAt)
        }
        throw IperfClient.error(String(localized: "iperf3: server is busy"))
    }

}
