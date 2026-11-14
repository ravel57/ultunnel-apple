import Foundation
import Library

struct ConfigWithServerName: Decodable {
    let server: String
    let configs: [String]
}

/// Модель, если вам нужно хранить протокол рядом с конфигом (в памяти/списке).
struct ConfigFileFromServer {
    let content: String
    let name: String
    let proto: String
}

// MARK: - Helpers (как в ProfileManager: вытаскиваем outbounds[0].type)

extension ConfigWithServerName {

    static func firstOutboundType(from rawJson: String) -> String {
        guard let data = rawJson.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return "unknown" }
        return ProfileManager.mobileProtocolName(object)
    }

    /// Если где-то случайно сделали двойное JSON-кодирование и получили "\"{...}\"",
    /// эта функция вернёт "{...}".
    static func unwrapIfJSONString(_ rawJson: String) -> String {
        let trimmed = rawJson.drop(while: { $0.isWhitespace || $0 == "\n" || $0 == "\t" || $0 == "\r" })
        guard trimmed.first == "\"" else { return rawJson }

        guard
            let data = rawJson.data(using: .utf8),
            let decoded = try? JSONSerialization.jsonObject(with: data, options: []),
            let inner = decoded as? String
        else {
            return rawJson
        }

        return inner
    }
}
