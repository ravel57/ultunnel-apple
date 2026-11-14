import Foundation

/// Режим домена: что делать с его трафиком.
public enum ControlRoutingMode: String, Codable, CaseIterable {
    case proxy = "PROXY"
    case direct = "DIRECT"
    case block = "BLOCK"
}

/// Домен из истории посещений вместе с действующим режимом (`GET /visits`).
public struct ControlVisitedDomain: Decodable, Identifiable, Equatable {
    public let domain: String
    public let hits: Int64
    public let mode: ControlRoutingMode
    /// `OWN`, `SHARED` или `DEFAULT`.
    public let ruleSource: String
    /// `true`, если у пользователя есть собственное правило на этот домен.
    public let hasRule: Bool
    public let ruleId: Int64?
    public let rulePattern: String?
    public let ruleMatchType: String?

    public var id: String { domain }
}

public struct ControlVisitedDomainPage: Decodable {
    public let total: Int
    public let offset: Int
    public let limit: Int
    public let items: [ControlVisitedDomain]
}

public extension ServerSplitRoutingService {
    /// Страница собранных доменов пользователя.
    static func listVisits(accessKey: String, find: String? = nil, mode: ControlRoutingMode? = nil, ruled: Bool? = nil, offset: Int = 0, limit: Int = 200) async throws -> ControlVisitedDomainPage {
        var query = [
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "offset", value: String(offset)),
        ]
        if let find, !find.isEmpty {
            query.append(URLQueryItem(name: "find", value: find))
        }
        if let mode {
            query.append(URLQueryItem(name: "mode", value: mode.rawValue))
        }
        if let ruled {
            query.append(URLQueryItem(name: "ruled", value: ruled ? "true" : "false"))
        }
        let onlyMine = await SharedPreferences.serverSplitRoutingOnlyMyDomains.get()
        guard let request = makeRequest("/visits", accessKey: accessKey.trimmingCharacters(in: .whitespacesAndNewlines), onlyMine: onlyMine, query: query, base: ControlEndpoints.domainsAPI) else {
            throw URLError(.badURL)
        }
        return try JSONDecoder().decode(ControlVisitedDomainPage.self, from: try await send(request))
    }

    /// Задаёт режим домена. `mode == nil` удаляет собственное правило (домен возвращается под режим по умолчанию).
    static func setRule(accessKey: String, for domain: ControlVisitedDomain, mode: ControlRoutingMode?) async throws {
        let pattern: String
        let matchType: String
        if domain.hasRule, let existing = domain.rulePattern, let existingType = domain.ruleMatchType {
            pattern = existing
            matchType = existingType
        } else if mode == nil {
            return // своего правила нет, сбрасывать нечего
        } else {
            pattern = domain.domain
            matchType = "DOMAIN"
        }
        let body: [String: Any] = [
            "patterns": [pattern],
            "mode": mode?.rawValue ?? NSNull(),
            "matchType": matchType,
        ]
        let onlyMine = await SharedPreferences.serverSplitRoutingOnlyMyDomains.get()
        guard let data = try? JSONSerialization.data(withJSONObject: body),
              let request = makeRequest("/rules", method: "POST", accessKey: accessKey.trimmingCharacters(in: .whitespacesAndNewlines), onlyMine: onlyMine, body: data, base: ControlEndpoints.domainsAPI)
        else {
            throw URLError(.badURL)
        }
        _ = try await send(request)
    }
}
