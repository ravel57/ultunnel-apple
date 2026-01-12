import NetworkExtension
import Library
import Libbox
import os.log
import Foundation


final class PacketTunnelProvider: NEPacketTunnelProvider {

    private var commandServer: LibboxCommandServer?

    override func startTunnel(
        options: [String : NSObject]?,
        completionHandler: @escaping (Error?) -> Void
    ) {
        print("1312123131113113123_ultunnel-tunnel")
        guard let groupURL = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: "group.ru.ravel57.ultunnel.ios")
        else {
            completionHandler(NSError(domain: "AppGroup", code: 1))
            return
        }
        let marker = groupURL.appendingPathComponent("ext_started.txt")
        try? "startTunnel \(Date())\n".write(to: marker, atomically: true, encoding: .utf8)

        // 2) Обязательно удалить старый сокет ДО старта сервера
        let sockURL = groupURL.appendingPathComponent("command.sock")
        try? FileManager.default.removeItem(at: sockURL)

        // 3) Настроить network settings (без этого PacketTunnel часто не поднимается корректно)
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "198.18.0.2")
        settings.mtu = 1500

        let ipv4 = NEIPv4Settings(addresses: ["198.18.0.1"], subnetMasks: ["255.255.255.252"])
        ipv4.includedRoutes = [NEIPv4Route.default()]
        ipv4.excludedRoutes = []
        settings.ipv4Settings = ipv4

//        let dns = NEDNSSettings(servers: ["198.18.0.1"])
//        dns.matchDomains = [""]
//        dns.matchDomainsNoSearch = true
//        dns.searchDomains = []
//        settings.dnsSettings = dns
//        settings.dnsSettings = NEDNSSettings(servers: ["1.1.1.1", "8.8.8.8"])
        let dnsSettings = NEDNSSettings(servers: ["1.1.1.1", "8.8.8.8"])
        dnsSettings.matchDomains = [""]
        dnsSettings.matchDomainsNoSearch = true
        dnsSettings.searchDomains = []
        settings.dnsSettings = dnsSettings


        setTunnelNetworkSettings(settings) { [weak self] err in
            guard let self else { return }
            if let err {
                completionHandler(err)
                return
            }

            Task {
                do {
                    let basePath = groupURL.path

                    let setup = LibboxSetupOptions()
                    setup.basePath = basePath
                    setup.workingPath = basePath
                    setup.tempPath = basePath
                    setup.commandServerListenPort = 0
                    setup.debug = true

                    var nserr: NSError?
                    guard LibboxSetup(setup, &nserr) else {
                        throw nserr ?? NSError(domain: "LibboxSetup", code: 1)
                    }

                    // 4) ВАЖНО: сохранить сильные ссылки, иначе сервер сразу “умирает”
                    let platform = ExtensionPlatformInterface(self.packetFlow)
                    self.platformInterface = platform

                    let handler = SafeHandler()

                    let server = LibboxNewCommandServer(handler, platform, &nserr)
                    if let nserr { throw nserr }
                    guard let server else { throw NSError(domain: "LibboxNewCommandServer", code: 1) }

                    self.commandServer = server
                    try server.start()

                    let stderrLog = groupURL.appendingPathComponent("stderr.log").path
                    LibboxRedirectStderr(stderrLog)
                    try await self.startOrReloadService()
                    completionHandler(nil)
                } catch {
                    completionHandler(error)
                }
            }
        }
    }

    private func appendSharedLog(_ message: String) {
        let url = FilePath.sharedDirectory.appendingPathComponent("extension.log")
        let line = "\(Date()) \(message)\n"
        guard let data = line.data(using: .utf8) else { return }

        if FileManager.default.fileExists(atPath: url.path),
        let fh = try? FileHandle(forWritingTo: url) {
            try? fh.seekToEnd()
            try? fh.write(contentsOf: data)
            try? fh.close()
        } else {
            try? data.write(to: url)
        }
    }

    override func stopTunnel(
        with reason: NEProviderStopReason,
        completionHandler: @escaping () -> Void
    ) {
        commandServer?.close()
        commandServer = nil
        os_log("🛑 stopTunnel called, reason=%d", reason.rawValue)
        completionHandler()
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        // Add code here to handle the message.
        if let handler = completionHandler {
            handler(messageData)
        }
    }

    override func sleep(completionHandler: @escaping () -> Void) {
        // Add code here to get ready to sleep.
        completionHandler()
    }

    override func wake() {
        // Add code here to wake up.
    }
}

final class SafeHandler: NSObject, LibboxCommandServerHandlerProtocol {

    func getSystemProxyStatus() throws -> LibboxSystemProxyStatus {
        return LibboxSystemProxyStatus()
    }

    func serviceReload() throws {
        // no-op
    }

    func serviceStop() throws {
        // no-op
    }

    func setSystemProxyEnabled(_ enabled: Bool) throws {
        // no-op
    }

    func writeDebugMessage(_ message: String?) {
        os_log("libbox: %{public}@", message ?? "")
    }
}
