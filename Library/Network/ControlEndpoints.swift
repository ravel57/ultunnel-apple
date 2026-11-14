import Foundation

/// Все адреса control-сервера в одном месте.
public enum ControlEndpoints {
    static let base = "https://control.ultunnel.ru/control"

    /// Веб-страница со списком доменов.
    public static let webPage = base

    /// API правил (`/routing/*`).
    static let rulesAPI = base + "/api/v1"

    /// API управления доменами: список посещений (`/visits`) и правила (`/rules`).
    static let domainsAPI = base + "/api/v1"

    /// API статистики (`/visits`).
    static let statsAPI = base + "/api/v1"
}
