import Foundation
import os

private let logger = Logger(category: "ServerSplitRouting")

/// Клиент API control.ultunnel.ru: забирает раздельную маршрутизацию и отправляет посещённые домены.
public enum ServerSplitRoutingService {
    static let baseURL = ControlEndpoints.rulesAPI
    static let statsBaseURL = ControlEndpoints.statsAPI

    /// `onlyMine` сервер не хранит, поэтому он передаётся в каждом запросе.
    static func makeRequest(_ path: String, method: String = "GET", accessKey: String, onlyMine: Bool, query: [URLQueryItem] = [], body: Data? = nil, base: String = baseURL) -> URLRequest? {
        guard var components = URLComponents(string: base + path) else {
            return nil
        }
        components.queryItems = [URLQueryItem(name: "onlyMine", value: onlyMine ? "true" : "false")] + query
        guard let url = components.url else {
            return nil
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 15
        request.setValue(accessKey, forHTTPHeaderField: "X-Secret-Key")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    static func send(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return data
    }

    // MARK: - Правила

    /// Опрашивает `/routing/version` и, если версия изменилась, скачивает `/routing/singbox` в кэш.
    /// Новые правила применяются при следующем запуске/перезапуске туннеля.
    @discardableResult
    public static func refresh(accessKey: String) async -> Bool {
        guard await SharedPreferences.serverSplitRoutingEnabled.get() else {
            return false
        }
        let key = accessKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty {
            await SharedPreferences.serverSplitRoutingAccessKey.set(key)
        }
        let onlyMine = await SharedPreferences.serverSplitRoutingOnlyMyDomains.get()
        guard !key.isEmpty,
              let versionRequest = makeRequest("/routing/version", accessKey: key, onlyMine: onlyMine)
        else {
            return false
        }
        do {
            let versionData = try await send(versionRequest)
            guard let versionJSON = try JSONSerialization.jsonObject(with: versionData) as? [String: Any],
                  let remote = (versionJSON["rulesVersion"] as? NSNumber)?.int64Value
            else {
                throw URLError(.cannotParseResponse)
            }
            let cache = await SharedPreferences.serverSplitRoutingCache.get()
            let local = await SharedPreferences.serverSplitRoutingVersion.get()
            if remote == local, cachedOnlyMine(cache) == onlyMine {
                return true
            }
            guard let rulesRequest = makeRequest("/routing/singbox", accessKey: key, onlyMine: onlyMine) else {
                return false
            }
            let rulesData = try await send(rulesRequest)
            guard let rulesJSON = try JSONSerialization.jsonObject(with: rulesData) as? [String: Any],
                  rulesJSON["rules"] is [Any]
            else {
                throw URLError(.cannotParseResponse)
            }
            let fetched = (rulesJSON["rulesVersion"] as? NSNumber)?.int64Value ?? remote
            await SharedPreferences.serverSplitRoutingCache.set(String(decoding: rulesData, as: UTF8.self))
            await SharedPreferences.serverSplitRoutingVersion.set(fetched)
            return true
        } catch {
            logger.error("refresh failed: \(error.localizedDescription)")
            return false
        }
    }

    /// С каким `onlyMine` собран кэш (эхо `onlyMyDomains` из ответа); nil, если кэша нет.
    private static func cachedOnlyMine(_ cache: String) -> Bool? {
        guard !cache.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: Data(cache.utf8)) as? [String: Any]
        else {
            return nil
        }
        return json["onlyMyDomains"] as? Bool ?? false
    }

    /// Подмешивает закэшированные правила в `route.rules` конфигурации sing-box.
    /// При любой проблеме возвращает исходную конфигурацию.
    public static func apply(to content: String) async -> String {
        guard await SharedPreferences.serverSplitRoutingEnabled.get() else {
            return content
        }
        let cache = await SharedPreferences.serverSplitRoutingCache.get()
        let onlyMyDomains = await SharedPreferences.serverSplitRoutingOnlyMyDomains.get()
        // Кэш, собранный с другим onlyMine, не применяем, пока он не обновится.
        guard cachedOnlyMine(cache) == onlyMyDomains,
              let routing = try? JSONSerialization.jsonObject(with: Data(cache.utf8)) as? [String: Any],
              let serverRules = routing["rules"] as? [[String: Any]],
              var config = try? JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any]
        else {
            return content
        }

        let nodes = (config["outbounds"] as? [[String: Any]] ?? []) + (config["endpoints"] as? [[String: Any]] ?? [])
        let tags = Set(nodes.compactMap { $0["tag"] as? String })

        var injected: [[String: Any]] = []
        for rule in serverRules {
            guard let outbound = rule["outbound"] as? String else { continue }
            var converted = rule
            converted.removeValue(forKey: "outbound")
            if outbound == "block", !tags.contains("block") {
                converted["action"] = "reject"
            } else if tags.contains(outbound) {
                converted["action"] = "route"
                converted["outbound"] = outbound
            } else {
                continue
            }
            injected.append(converted)
        }
        var route = config["route"] as? [String: Any] ?? [:]
        var rules = route["rules"] as? [[String: Any]] ?? []
        // Правила по доменам работают, только если домен известен: профили сервера
        // не включают sniff, поэтому без него трафик TUN всегда шёл бы в proxy.
        let inbounds = config["inbounds"] as? [[String: Any]] ?? []
        let hasSniff = rules.contains { $0["action"] as? String == "sniff" }
            || inbounds.contains { $0["sniff"] as? Bool == true }
        let tunTags = inbounds.filter { $0["type"] as? String == "tun" }.compactMap { $0["tag"] as? String }
        if !injected.isEmpty, !hasSniff, !tunTags.isEmpty {
            rules.insert(["inbound": tunTags, "action": "sniff"], at: 0)
        }
        // Правила сервера не должны обходить общий запрет IPv6 в штатном профиле.
        var index = 0
        while index < rules.count {
            let rule = rules[index]
            let action = rule["action"] as? String ?? ""
            let blocksIPv6 = action == "reject" && rule.count == 2 && rule["ip_version"] as? Int == 6
            guard ["sniff", "hijack-dns"].contains(action) || blocksIPv6 else { break }
            index += 1
        }
        rules.insert(contentsOf: injected, at: index)
        route["rules"] = rules
        if let final = routing["final"] as? String, tags.contains(final) {
            route["final"] = final
        }
        config["route"] = route

        guard let data = try? JSONSerialization.data(withJSONObject: config),
              let result = String(data: data, encoding: .utf8)
        else {
            return content
        }
        return result
    }

    // MARK: - Статистика

    /// Допустимые окна накопления, секунды.
    public static let reportIntervals: [Int] = [60, 300, 900, 1800, 3600]
    public static let defaultReportInterval = 300

    /// Запускает фоновый цикл: домены копятся в буфере и уходят одной пачкой раз в окно.
    public static func startReporting() async { await VisitReporter.shared.start() }

    public static func stopReporting() async { await VisitReporter.shared.stop() }

    /// Добавляет увиденные домены в буфер (по одному обращению на каждое вхождение).
    public static func recordVisits(_ domains: [String]) {
        Task { await VisitReporter.shared.record(domains) }
    }

    private actor VisitReporter {
        static let shared = VisitReporter()

        private static let tick: UInt64 = 30 * NSEC_PER_SEC
        private static let maxDomains = 5000
        private static let chunkSize = 2000

        private var pending: [String: Int] = [:]
        private var running = false
        private var dirty = false
        private var lastFlush = Date()
        private var loop: Task<Void, Never>?

        func start() async {
            // Буфер переживает перезапуск расширения.
            pending = await SharedPreferences.serverSplitRoutingPendingVisits.get()
            running = true
            lastFlush = Date()
            loop?.cancel()
            loop = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: VisitReporter.tick)
                    if Task.isCancelled { break }
                    await self?.onTick()
                }
            }
        }

        func stop() async {
            running = false
            loop?.cancel()
            loop = nil
            await persist()
        }

        func record(_ domains: [String]) {
            guard running else { return }
            for domain in domains where !domain.isEmpty {
                if pending[domain] == nil, pending.count >= Self.maxDomains { continue }
                pending[domain, default: 0] += 1
                dirty = true
            }
        }

        private func persist() async {
            guard dirty else { return }
            dirty = false
            await SharedPreferences.serverSplitRoutingPendingVisits.set(pending)
        }

        private func onTick() async {
            guard await SharedPreferences.serverSplitRoutingEnabled.get(),
                  await SharedPreferences.serverSplitRoutingSendStats.get()
            else {
                // Сбор выключен: ничего не храним.
                if !pending.isEmpty {
                    pending.removeAll()
                    dirty = true
                }
                await persist()
                return
            }
            let window = TimeInterval(max(60, await SharedPreferences.serverSplitRoutingReportInterval.get()))
            if !pending.isEmpty, Date().timeIntervalSince(lastFlush) >= window {
                await flush(window: window)
            }
            await persist()
        }

        private func flush(window: TimeInterval) async {
            var key = (await SharedPreferences.serverSplitRoutingAccessKey.get()).trimmingCharacters(in: .whitespacesAndNewlines)
            if key.isEmpty {
                key = (UserDefaults.standard.string(forKey: "accessKey") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard !key.isEmpty else {
                logger.error("visits report skipped: access key is unknown to the extension, open the app settings once")
                return
            }
            let onlyMine = await SharedPreferences.serverSplitRoutingOnlyMyDomains.get()
            let batch = pending.sorted { $0.value > $1.value }.prefix(Self.chunkSize)
            let entries = batch.map { ["domain": $0.key, "hits": $0.value] as [String: Any] }
            guard let body = try? JSONSerialization.data(withJSONObject: ["entries": entries]),
                  let request = ServerSplitRoutingService.makeRequest("/visits", method: "POST", accessKey: key, onlyMine: onlyMine, body: body, base: ServerSplitRoutingService.statsBaseURL)
            else {
                return
            }
            do {
                _ = try await ServerSplitRoutingService.send(request)
                for (domain, hits) in batch {
                    let left = (pending[domain] ?? 0) - hits
                    pending[domain] = left > 0 ? left : nil
                }
                dirty = true
                // Если остались ещё домены, следующая порция уходит на ближайшем такте.
                lastFlush = pending.isEmpty ? Date() : .distantPast
                logger.info("visits reported: \(entries.count)")
            } catch {
                // Данные остаются в буфере; повтор через минуту, но не чаще.
                lastFlush = Date().addingTimeInterval(60 - window)
                logger.error("visits report failed: \(error.localizedDescription)")
            }
        }
    }
}
