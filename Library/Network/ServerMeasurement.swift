import Foundation

public struct ServerMeasurement: Codable, Sendable {
    public var name: String
    public var failed = false
    public var error: String?
    public var ip: String?
    public var country: String?
    public var city: String?
    public var pingMs: Int?
    public var jitterMs: Int?
    public var connectMs: Int?
    public var downloadMbps: Double?
    public var uploadMbps: Double?
    public var speedError: String?
    public var measuredAt: Date?
    public var speedMeasuredAt: Date?

    public var speedMeasurementOrder: Int {
        if speedError != nil { return 2 }
        if downloadMbps == nil { return 1 }
        return 0
    }

    public var score: Int? {
        guard !failed, let pingMs else { return nil }
        var parts = [(1 - min(1, max(0, (Double(pingMs) - 30) / 570)), 0.4)]
        if let downloadMbps, downloadMbps.isFinite { parts.append((min(1, log1p(max(0, downloadMbps)) / log1p(300)), 0.4)) }
        if let uploadMbps, uploadMbps.isFinite { parts.append((min(1, log1p(max(0, uploadMbps)) / log1p(150)), 0.2)) }
        return Int((parts.reduce(0) { $0 + $1.0 * $1.1 } / parts.reduce(0) { $0 + $1.1 } * 100).rounded())
    }
}
