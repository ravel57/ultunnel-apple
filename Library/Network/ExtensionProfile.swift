import Foundation
import Libbox
import NetworkExtension

public class ExtensionProfile: ObservableObject {
    public static let controlKind = "ru.ravel57.ultunnel.ios.widget.ServiceToggle"
    private static let providerId = "ru.ravel57.ultunnel.ios.ultunnel-tunnel"

    private let manager: NEVPNManager
    public private(set) var connection: NEVPNConnection
    private var observer: Any?

    @Published public var status: NEVPNStatus
    @Published public var connectedDate: Date?

    public init(_ manager: NEVPNManager) {
        self.manager = manager
        connection = manager.connection
        status = manager.connection.status
        connectedDate = manager.connection.connectedDate
    }

    public func register() {
        observer = NotificationCenter.default.addObserver(
            forName: NSNotification.Name.NEVPNStatusDidChange,
            object: manager.connection,
            queue: .main
        ) { [weak self] notification in
            guard let self else {
                return
            }
            self.connection = notification.object as! NEVPNConnection
            self.status = self.connection.status
            self.connectedDate = self.connection.connectedDate
        }
    }

    private func unregister() {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func setOnDemandRules() {
        let interfaceRule = NEOnDemandRuleConnect()
        interfaceRule.interfaceTypeMatch = .any
        let probeRule = NEOnDemandRuleConnect()
        probeRule.probeURL = URL(string: "http://captive.apple.com")
        manager.onDemandRules = [interfaceRule, probeRule]
    }

    public func updateAlwaysOn(_ newState: Bool) async throws {
        manager.isOnDemandEnabled = newState
        setOnDemandRules()
        try await manager.saveToPreferences()
    }

    @available(iOS 16.0, macOS 13.0, tvOS 17.0, *)
    public func fetchLastDisconnectError() async throws {
        try await connection.fetchLastDisconnectError()
    }


    func dumpManagers() async {
        do {
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            print("VPN managers:", managers.count)
            for (i, m) in managers.enumerated() {
                let p = m.protocolConfiguration as? NETunnelProviderProtocol
                print(i,
                    "enabled=\(m.isEnabled)",
                    "desc=\(m.localizedDescription ?? "nil")",
                    "providerId=\(p?.providerBundleIdentifier ?? "nil")",
                    "server=\(p?.serverAddress ?? "nil")")
            }
        } catch {
            print("loadAllFromPreferences error:", error)
        }
    }

    public func start() async throws {
        print("asdasdasdadadadadad")
        await dumpManagers()
        await fetchProfile()
        guard let tunnelManager = manager as? NETunnelProviderManager else {
            throw NSError(domain: "Expected NETunnelProviderManager", code: 0)
        }
        tunnelManager.isEnabled = true
        if await SharedPreferences.alwaysOn.get() {
            tunnelManager.isOnDemandEnabled = true
            setOnDemandRules()
        }
        #if !os(tvOS)
            if let protocolConfiguration = tunnelManager.protocolConfiguration {
                let includeAllNetworks = await SharedPreferences.includeAllNetworks.get()
                protocolConfiguration.includeAllNetworks = includeAllNetworks
                if #available(iOS 16.4, macOS 13.3, *) {
                    protocolConfiguration.excludeCellularServices = !includeAllNetworks
                }
            }
        #endif
        try await tunnelManager.saveToPreferences()
        try await tunnelManager.loadFromPreferences()
        NSLog("🔵 startVPNTunnel CALLED")
        do {
            try tunnelManager.connection.startVPNTunnel()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                self.dumpAppGroupFiles()
            }
        } catch {
            NSLog("❌ startVPNTunnel error: \(error.localizedDescription)")
            if #available(iOS 16.0, *) {
                try? await tunnelManager.connection.fetchLastDisconnectError()
            }
            throw error
        }
    }

    func dumpAppGroupFiles() {
        guard let groupURL = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: "group.ru.ravel57.ultunnel.ios")
        else {
            print("AppGroup not found")
            return
        }

        let files = (try? FileManager.default.contentsOfDirectory(atPath: groupURL.path)) ?? []
        print("AppGroup files:", files.sorted())
    }


    //    func ensureManager() async throws -> NETunnelProviderManager {
//        let managers = try await NETunnelProviderManager.loadAllFromPreferences()
//        if let m = managers.first { return m }
//        return NETunnelProviderManager()
//    }
//
//    func setupAndSaveVPN() async throws {
//        let manager = try await ensureManager()
//
//        let proto = NETunnelProviderProtocol()
//        proto.providerBundleIdentifier = "ru.ravel57.ultunnel.ios.ultunnel-tunnel"
//        proto.serverAddress = "ultunnel"
//        manager.protocolConfiguration = proto
//        manager.localizedDescription = "Ultunnel"
//        manager.isEnabled = true
//
//        try await manager.saveToPreferences()
//        try await manager.loadFromPreferences()
//    }

    public func fetchProfile() async {
        do {
            if let profile = try await ProfileManager.get(Int64(SharedPreferences.selectedProfileID.get())) {
                if profile.type == .icloud {
                    _ = try profile.read()
                }
            }
        } catch {}
    }

    public func stop() async throws {
        if manager.isOnDemandEnabled {
            manager.isOnDemandEnabled = false
            try await manager.saveToPreferences()
        }
        do {
            try LibboxNewStandaloneCommandClient()!.serviceClose()
        } catch {}
        manager.connection.stopVPNTunnel()
    }

    public func restart() async throws {
        try await stop()
        var waitSeconds = 0
        while await MainActor.run(body: { status }) != .disconnected {
            try await Task.sleep(nanoseconds: NSEC_PER_SEC)
            waitSeconds += 1
            if waitSeconds >= 5 {
                throw NSError(domain: "Restart service timeout", code: 0)
            }
        }
        try await start()
    }

    public static func load() async throws -> ExtensionProfile? {
        let managers = try await NETunnelProviderManager.loadAllFromPreferences()
        if let existing = managers.first(where: { m in
            guard let p = m.protocolConfiguration as? NETunnelProviderProtocol else { return false }
            return p.providerBundleIdentifier == providerId
        }) {
            return ExtensionProfile(existing)
        }
        let manager = NETunnelProviderManager()
        manager.localizedDescription = Variant.applicationName
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = providerId
        proto.serverAddress = "ultunnel"
        manager.protocolConfiguration = proto
        manager.isEnabled = true
        try await manager.saveToPreferences()
        try await manager.loadFromPreferences()
        return ExtensionProfile(manager)
    }

//    public static func load() async throws -> ExtensionProfile? {
//        let managers = try await NETunnelProviderManager.loadAllFromPreferences()
//        let manager = managers.first ?? NETunnelProviderManager()
//        manager.isEnabled = true
//        try await manager.saveToPreferences()
//        try await manager.loadFromPreferences()
//        NSLog("🔵 startVPNTunnel CALLED")
//        try manager.connection.startVPNTunnel()
//        if managers.isEmpty {
//            return nil
//        }
//        let profile = ExtensionProfile(managers[0])
//        return profile
//    }

    public static func install() async throws {
        let managers = try await NETunnelProviderManager.loadAllFromPreferences()
        for m in managers {
            try await m.removeFromPreferences()
        }
        let manager = NETunnelProviderManager()
        manager.localizedDescription = Variant.applicationName
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = providerId
        proto.serverAddress = "ultunnel"
        manager.protocolConfiguration = proto
        manager.isEnabled = true
        try await manager.saveToPreferences()
        try await manager.loadFromPreferences()
    }

}
