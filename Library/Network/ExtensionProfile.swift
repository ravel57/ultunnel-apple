import Foundation
import Libbox
import NetworkExtension
import os
#if os(iOS)
    import FileProvider
#endif

private let logger = Logger(category: "ExtensionProfile")

@MainActor
public class ExtensionProfile: ObservableObject {
    public static let controlKind = "ru.ravel57.ultunnel.ios.widget.ServiceToggle"
    #if os(tvOS)
        private static let providerId = "ru.ravel57.ultunnel.tvos.ultunnel-tunnel"
    #elseif os(iOS)
        private static let providerId = "ru.ravel57.ultunnel.ios.ultunnel-tunnel"
    #else
        private static let providerId = "ru.ravel57.ultunnel.ios.ultunnel-tunnel"
    #endif

    private static func configureProviderIdentifier(_ proto: NETunnelProviderProtocol) {
        proto.providerBundleIdentifier = providerId
        print("🆕 providerBundleIdentifier configured:", providerId)
    }

    private let manager: NEVPNManager?
    private var connection: NEVPNConnection?
    private nonisolated(unsafe) var observer: Any?
    private let isMock: Bool

    @Published public var status: NEVPNStatus
    @Published public var connectedDate: Date?

    public init(_ manager: NEVPNManager) {
        self.manager = manager
        connection = manager.connection
        status = manager.connection.status
        connectedDate = manager.connection.connectedDate
        isMock = false
    }

    private init(mockStatus: NEVPNStatus, mockConnectedDate: Date?) {
        manager = nil
        connection = nil
        status = mockStatus
        connectedDate = mockConnectedDate
        isMock = true
    }

    private static var _mock: ExtensionProfile?
    private static var isLoadingOrInstalling = false

    public static var mock: ExtensionProfile {
        if _mock == nil {
            _mock = ExtensionProfile(mockStatus: .connected, mockConnectedDate: Date().addingTimeInterval(-3600))
        }
        return _mock!
    }

    public func register() {
        guard !isMock, let manager else { return }
        observer = NotificationCenter.default.addObserver(
            forName: NSNotification.Name.NEVPNStatusDidChange,
            object: manager.connection,
            queue: nil
        ) { [weak self] notification in
            guard let connection = notification.object as? NEVPNConnection else {
                return
            }
            Task { @MainActor in
                guard let self else {
                    return
                }
                self.connection = connection
                self.status = connection.status
                self.connectedDate = connection.connectedDate
                print("🔄 VPN status changed:", connection.status.rawValue)
                print("🔄 VPN connectedDate:", String(describing: connection.connectedDate))

                if connection.status == .disconnected || connection.status == .invalid {
                    self.printTunnelExtensionLog()

                    if #available(iOS 16.0, macOS 13.0, tvOS 17.0, *) {
                        await self.fetchLastDisconnectError()
                    }
                }

                #if os(iOS)
                    if #available(iOS 16.0, *) {
                        if connection.status == .connected || connection.status == .disconnected {
                            Self.signalFileProviderChanges()
                        }
                    }
                #endif
            }
        }
    }

    #if os(iOS)
    @available(iOS 16.0, *)
    private static func signalFileProviderChanges() {
        Task.detached {
            guard let domain = try? await NSFileProviderManager.domains()
                .first(where: { $0.identifier.rawValue == AppConfiguration.fileProviderDomainID }),
                let manager = NSFileProviderManager(for: domain)
            else {
                return
            }

            try? await manager.signalEnumerator(for: .workingSet)
        }
    }
    #endif

    deinit {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private static func makeDefaultOnDemandRules() -> [NEOnDemandRule] {
        let rule = NEOnDemandRuleConnect()
        rule.interfaceTypeMatch = .any
        rule.probeURL = URL(string: "http://captive.apple.com")
        return [rule]
    }

    private func setOnDemandRules(useDefaultRules: Bool) async {
        guard let manager else { return }

        if useDefaultRules {
            manager.onDemandRules = Self.makeDefaultOnDemandRules()
        } else {
            let rules = await SharedPreferences.onDemandRules.get()
            manager.onDemandRules = rules.isEmpty ? Self.makeDefaultOnDemandRules() : rules.map { $0.toNERule() }
        }
    }

    public func updateOnDemand(enabled: Bool, useDefaultRules: Bool) async throws {
        guard let manager else { return }

        manager.isOnDemandEnabled = enabled
        if !enabled {
                if let proto = manager.protocolConfiguration as? NETunnelProviderProtocol {
                    var config = proto.providerConfiguration ?? [:]
                    if config.removeValue(forKey: "wasOnDemandEnabled") != nil {
                        proto.providerConfiguration = config
                    }
                }
        }
        await setOnDemandRules(useDefaultRules: useDefaultRules)
        try await manager.saveToPreferences()
    }

    @available(iOS 16.0, macOS 13.0, tvOS 17.0, *)
    public func fetchLastDisconnectError() async {
        guard let connection else {
            print("❌ fetchLastDisconnectError: connection is nil")
            return
        }

        do {
            try await connection.fetchLastDisconnectError()
            print("✅ fetchLastDisconnectError completed without thrown error")
        } catch {
            let nsError = error as NSError
            print("❌ fetchLastDisconnectError:", error)
            print("❌ localized:", error.localizedDescription)
            print("❌ nsError domain:", nsError.domain)
            print("❌ nsError code:", nsError.code)
            print("❌ nsError userInfo:", nsError.userInfo)
        }
    }

    func dumpManagers() async {
        do {
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            print("VPN managers:", managers.count)

            for (i, m) in managers.enumerated() {
                let p = m.protocolConfiguration as? NETunnelProviderProtocol
                print(
                    i,
                    "enabled=\(m.isEnabled)",
                    "desc=\(m.localizedDescription ?? "nil")",
                    "providerId=\(p?.providerBundleIdentifier ?? "nil")",
                    "server=\(p?.serverAddress ?? "nil")"
                )
            }
        } catch {
            print("loadAllFromPreferences error:", error)
        }
    }

    func printTunnelExtensionLog() {
        let urls: [URL] = [
            FilePath.sharedDirectory.appendingPathComponent("tunnel-extension.log"),
            FileManager.default
                .containerURL(forSecurityApplicationGroupIdentifier: FilePath.groupName)?
                .appendingPathComponent("tunnel-extension.log")
        ].compactMap { $0 }

        for url in urls {
            print("📄 checking tunnel-extension.log path:", url.path)

            if FileManager.default.fileExists(atPath: url.path) {
                let text = (try? String(contentsOf: url, encoding: .utf8)) ?? "cannot read"
                print("📄 tunnel-extension.log at \(url.path):\n\(text)")
            } else {
                print("❌ tunnel-extension.log does not exist at:", url.path)
            }
        }
    }

    public func start(configOverride: String? = nil) async throws {
        print("🚀 ExtensionProfile.start() called")
        if isMock {
            print("🚀 Mock VPN start")
            status = .connecting
            try await Task.sleep(nanoseconds: 500_000_000)
            status = .connected
            connectedDate = Date()
            return
        }

        guard let manager else {
            print("❌ ExtensionProfile.start(): manager is nil")
            return
        }
        let currentStatus = manager.connection.status

        if currentStatus == .connecting || currentStatus == .connected || currentStatus == .reasserting {
            print("⚠️ VPN already starting/connected, skip duplicate start:", currentStatus.rawValue)
            return
        }
        print("🚀 VPN manager exists")
        print("🚀 VPN status before start:", manager.connection.status.rawValue)

        try await fetchProfile()

        var needsSave = false

        if manager.isEnabled == false {
            manager.isEnabled = true
            needsSave = true
        }

        let alwaysOn = await SharedPreferences.alwaysOn.get()
        let onDemandEnabled = await SharedPreferences.onDemandEnabled.get()

        if alwaysOn || onDemandEnabled {
            manager.isOnDemandEnabled = true
            await setOnDemandRules(useDefaultRules: alwaysOn)
            needsSave = true
        }
        if let proto = manager.protocolConfiguration as? NETunnelProviderProtocol {
            var config = proto.providerConfiguration ?? [:]
            if config.removeValue(forKey: "wasOnDemandEnabled") != nil {
                proto.providerConfiguration = config
                needsSave = true
            }
        }

        #if !os(tvOS)
        if let protocolConfiguration = manager.protocolConfiguration {
            protocolConfiguration.includeAllNetworks = false

            if #available(iOS 16.4, macOS 13.3, *) {
                protocolConfiguration.excludeCellularServices = false
            }

            needsSave = true
        }
        #endif

        if needsSave {
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
        }

        #if os(iOS)
            await SharedPreferences.markManualRecoveryAction()
        #endif
        let options = try await prepareStartOptions(configOverride: configOverride)
        print("🚀 Prepared start options:", options.keys.sorted())
        if let proto = manager.protocolConfiguration as? NETunnelProviderProtocol {
            print("🧩 START providerBundleIdentifier:", proto.providerBundleIdentifier ?? "nil")
            print("🧩 START serverAddress:", proto.serverAddress ?? "nil")
            print("🧩 START localizedDescription:", manager.localizedDescription ?? "nil")
            print("🧩 START isEnabled:", manager.isEnabled)
            print("🧩 START isOnDemandEnabled:", manager.isOnDemandEnabled)
        }

        print("🚀 Calling startVPNTunnel")

        do {
            try manager.connection.startVPNTunnel(options: options)
            print("✅ startVPNTunnel called successfully")
        } catch {
            print("❌ startVPNTunnel failed:", error.localizedDescription)
            printTunnelExtensionLog()
            throw error
        }
    }

    public func reloadService() async throws {
        if isMock { return }

        #if os(iOS)
            await SharedPreferences.markManualRecoveryAction()
        #endif

        let options = try await prepareStartOptions()
        let data = try ExtensionStartOptions.encode(options)

        guard let session = connection as? NETunnelProviderSession else {
            throw NSError(domain: "ExtensionStartOptions", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "Tunnel session unavailable"
            ])
        }

        let response = try await withCheckedThrowingContinuation { continuation in
            do {
                try session.sendProviderMessage(data) { response in
                    continuation.resume(returning: response)
                }
            } catch {
                continuation.resume(throwing: error)
            }
        }

        if let response, !response.isEmpty {
            let message = String(data: response, encoding: .utf8) ?? "Unknown error"
            throw NSError(domain: "ExtensionStartOptions", code: -1, userInfo: [
                NSLocalizedDescriptionKey: message
            ])
        }
    }

    private func prepareStartOptions(configOverride: String? = nil) async throws -> [String: NSObject] {
        var options: [String: NSObject] = [
            "manualStart": NSNumber(value: true)
        ]

        let configContent: String
        if let configOverride {
            configContent = configOverride
        } else {
            var profileID = await SharedPreferences.selectedProfileID.get()
            if await SharedPreferences.autoBestServer.get() {
                let ranking = await SharedPreferences.profileRanking.get()
                if !ranking.isEmpty, let allProfiles = try? await ProfileManager.list(), !allProfiles.isEmpty {
                    let byName = Dictionary(uniqueKeysWithValues: allProfiles.map { ($0.name, $0) })
                    if let best = ranking.compactMap({ byName[$0] }).first, let bestID = best.id {
                        profileID = bestID
                        await SharedPreferences.selectedProfileID.set(bestID)
                    }
                }
            }
            print("🚀 selectedProfileID:", profileID)

            guard let profile = try await ProfileManager.get(profileID) else {
                print("❌ Missing selected profile:", profileID)
                throw NSError(domain: "ExtensionProfile", code: -1, userInfo: [
                    NSLocalizedDescriptionKey: "Missing selected profile"
                ])
            }

            print("🚀 Selected profile:", profile.name, profile.path)
            configContent = try await profile.readAsync()
        }
        print("🚀 Config content length:", configContent.count)
        options["configContent"] = NSString(string: configContent)
        #if os(iOS)
            options["profileID"] = NSNumber(value: await SharedPreferences.selectedProfileID.get())
            options["autoRecoveryEnabled"] = NSNumber(value: await SharedPreferences.autoRecoveryEnabled.get())
            options["autoBestServer"] = NSNumber(value: await SharedPreferences.autoBestServer.get())
            options["autoRecoveryManualToken"] = NSString(string: await SharedPreferences.autoRecoveryManualToken.get())
            options["configCheckMode"] = NSNumber(value: configOverride != nil)
        #endif


        #if !os(macOS)
            options["ignoreMemoryLimit"] = await NSNumber(value: SharedPreferences.ignoreMemoryLimit.get())
        #endif

        options["systemProxyEnabled"] = await NSNumber(value: SharedPreferences.systemProxyEnabled.get())
        options["excludeDefaultRoute"] = NSNumber(value: false)
        options["autoRouteUseSubRangesByDefault"] = await NSNumber(value: SharedPreferences.autoRouteUseSubRangesByDefault.get())
        options["excludeAPNsRoute"] = NSNumber(value: false)

        #if !os(tvOS)
        options["includeAllNetworks"] = NSNumber(value: false)
        #endif

        #if os(tvOS)
            options["commandServerPort"] = NSNumber(value: 7990)
            options["commandServerSecret"] = NSString(string: "")
        #elseif os(iOS)
            options["commandServerPort"] = NSNumber(value: 0)
            options["commandServerSecret"] = NSString(string: "")
        #endif

        return options
    }

    public func fetchProfile() async throws {
        let profileID = await SharedPreferences.selectedProfileID.get()

        if let profile = try await ProfileManager.get(profileID), profile.type == .icloud {
            _ = try await profile.readAsync()
        }
    }

    public func stop() async throws {
        print("🧨 ExtensionProfile.stop() called")
        Thread.callStackSymbols.forEach { print("🧨", $0) }

        if isMock {
            status = .disconnecting
            try await Task.sleep(nanoseconds: 300_000_000)
            status = .disconnected
            connectedDate = nil
            return
        }

        guard let manager else { return }
        #if os(iOS)
            await SharedPreferences.markManualRecoveryAction()
        #endif

        if manager.isOnDemandEnabled {
            if let proto = manager.protocolConfiguration as? NETunnelProviderProtocol {
                var config = proto.providerConfiguration ?? [:]
                config["wasOnDemandEnabled"] = true
                proto.providerConfiguration = config
            }
            manager.isOnDemandEnabled = false
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
        }

        do {
            try await Task.detached(priority: .userInitiated) {
                try LibboxNewStandaloneCommandClient()!.serviceClose()
            }.value
        } catch {
            logger.debug("serviceClose error: \(error.localizedDescription)")
        }

        manager.connection.stopVPNTunnel()
    }

    public func restart() async throws {
        try await stop()

        var waitSeconds = 0

        while status != .disconnected {
            try await Task.sleep(nanoseconds: NSEC_PER_SEC)
            waitSeconds += 1

            if waitSeconds >= 5 {
                throw NSError(
                    domain: "ExtensionProfile",
                    code: 0,
                    userInfo: [
                        NSLocalizedDescriptionKey: String(localized: "Restart service timeout")
                    ]
                )
            }
        }

        try await start()
    }


    private static func debugEmbeddedExtensions() {
        print("📦 APP bundleIdentifier:", Bundle.main.bundleIdentifier ?? "nil")

        guard let pluginsURL = Bundle.main.builtInPlugInsURL else {
            print("❌ Bundle.main.builtInPlugInsURL is nil")
                return
            }

            print("📦 PlugIns URL:", pluginsURL.path)

            let items = (try? FileManager.default.contentsOfDirectory(
                at: pluginsURL,
                includingPropertiesForKeys: nil
            )) ?? []

            print("📦 PlugIns count:", items.count)

            for item in items {
            print("📦 PlugIn:", item.lastPathComponent)

            let infoURL = item.appendingPathComponent("Info.plist")
            if let dict = NSDictionary(contentsOf: infoURL) {
                print("📦 CFBundleIdentifier:", dict["CFBundleIdentifier"] ?? "nil")
                print("📦 CFBundleExecutable:", dict["CFBundleExecutable"] ?? "nil")

                if let extensionDict = dict["NSExtension"] as? [String: Any] {
                    print("📦 NSExtensionPointIdentifier:", extensionDict["NSExtensionPointIdentifier"] ?? "nil")
                    print("📦 NSExtensionPrincipalClass:", extensionDict["NSExtensionPrincipalClass"] ?? "nil")
                } else {
                    print("📦 NSExtension: nil")
                }
            } else {
                print("❌ Cannot read Info.plist:", infoURL.path)
            }
        }
    }


    public static func load() async throws -> ExtensionProfile? {
        debugEmbeddedExtensions()
        
        if isLoadingOrInstalling {
            return nil
        }

        isLoadingOrInstalling = true
        defer {
            isLoadingOrInstalling = false
        }

        let managers = try await NETunnelProviderManager.loadAllFromPreferences()

        if let existing = managers.first(where: { manager in
            guard let proto = manager.protocolConfiguration as? NETunnelProviderProtocol else {
                return false
            }

            return proto.providerBundleIdentifier == providerId && proto.serverAddress == "ultunnel"
        }) {
            print("✅ Reusing existing VPN manager")
            print("✅ enabled:", existing.isEnabled)

            if !existing.isEnabled {
                existing.isEnabled = true
                try await existing.saveToPreferences()
                try await existing.loadFromPreferences()
            }

            return ExtensionProfile(existing)
        }

        print("🆕 Creating VPN manager")

        let manager = NETunnelProviderManager()
        manager.localizedDescription = "SFT"

        let proto = NETunnelProviderProtocol()
        Self.configureProviderIdentifier(proto)
        proto.serverAddress = "ultunnel"
        proto.disconnectOnSleep = false

        manager.protocolConfiguration = proto
        manager.isEnabled = true
        manager.isOnDemandEnabled = false

        try await manager.saveToPreferences()
        try await manager.loadFromPreferences()

        return ExtensionProfile(manager)
    }

    public static func install() async throws {
        if isLoadingOrInstalling {
            return
        }

        isLoadingOrInstalling = true
        defer {
            isLoadingOrInstalling = false
        }

        let managers = try await NETunnelProviderManager.loadAllFromPreferences()

        for manager in managers {
            try await manager.removeFromPreferences()
        }

        let manager = NETunnelProviderManager()
        manager.localizedDescription = Variant.applicationName

        let tunnelProtocol = NETunnelProviderProtocol()
        Self.configureProviderIdentifier(tunnelProtocol)
        tunnelProtocol.serverAddress = "ultunnel"

        manager.protocolConfiguration = tunnelProtocol
        manager.isEnabled = true

        try await manager.saveToPreferences()
        try await manager.loadFromPreferences()
        let savedProto = manager.protocolConfiguration as? NETunnelProviderProtocol
        print("✅ install provider after load:", savedProto?.providerBundleIdentifier ?? "nil")
        print("✅ install server after load:", savedProto?.serverAddress ?? "nil")
    }
}
