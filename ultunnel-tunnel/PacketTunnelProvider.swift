import Foundation
import NetworkExtension
import Library

public final class PacketTunnelProvider: ExtensionProvider {
    public override init() {
        NSLog("🚇 iOS PacketTunnelProvider.init called")
        Self.appendPacketTunnelLog("🚇 iOS PacketTunnelProvider.init called")
        super.init()
    }

    public override func startTunnel(options: [String: NSObject]?) async throws {
        NSLog("🚇 iOS PacketTunnelProvider.wrapper startTunnel called")
        Self.appendPacketTunnelLog(
            "🚇 iOS PacketTunnelProvider.wrapper startTunnel called; optionKeys=\(Array(options?.keys ?? [:].keys).sorted())"
        )

        try await super.startTunnel(options: options)
    }

    public override func stopTunnel(with reason: NEProviderStopReason) async {
        NSLog("🛑 iOS PacketTunnelProvider.wrapper stopTunnel reason: %d", reason.rawValue)
        Self.appendPacketTunnelLog("🛑 iOS PacketTunnelProvider.wrapper stopTunnel reason: \(reason.rawValue)")

        await super.stopTunnel(with: reason)
    }

    private static func appendPacketTunnelLog(_ message: String) {
        let directory = FilePath.sharedDirectory

        try? FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )

        let url = directory.appendingPathComponent("tunnel-extension.log")
        let line = "\(Date()) \(message)\n"

        guard let data = line.data(using: .utf8) else {
            return
        }

        if FileManager.default.fileExists(atPath: url.path),
        let handle = try? FileHandle(forWritingTo: url) {
            try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
            try? handle.close()
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }
}