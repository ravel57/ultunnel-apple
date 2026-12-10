import Foundation
import Libbox
import NetworkExtension
import os.log
#if os(iOS)
    import Network
#endif

#if os(iOS)
    import WidgetKit
#endif

#if os(macOS)
    import CoreLocation
#endif

open class ExtensionProvider: NEPacketTunnelProvider {
    private static let logger = Logger(category: "ExtensionProvider")

    public private(set) var commandServer: LibboxCommandServer?
    private lazy var platformInterface = ExtensionPlatformInterface(self)
    public var tunnelOptions: [String: NSObject]?
    private var startOptionsURL: URL?
    #if os(iOS)
        private let recoveryRuntimeLock = NSLock()
        private var tunnelStopping = false
        private lazy var connectionRecovery = IOSConnectionRecovery(self)

        func updateRecoveryNetwork(_ path: Network.NWPath) {
            connectionRecovery.networkChanged(path)
        }

        func installRecoveryRuntime(_ content: String, allowed: () -> Bool) throws {
            try recoveryRuntimeLock.withLock {
                guard !tunnelStopping, allowed(), let commandServer else { throw CancellationError() }
                try commandServer.startOrReloadService(content, options: LibboxOverrideOptions())
            }
        }

        func commitRecoveryProfile(_ id: Int64, previousID: Int64, rawContent: String,
            manualToken: String, allowed: @escaping () -> Bool) async throws -> Bool {
            guard try await SharedPreferences.setRecoveredProfile(id, replacing: previousID,
                manualToken: manualToken, allowed: allowed) else { return false }
            do {
                try recoveryRuntimeLock.withLock {
                    guard !tunnelStopping, allowed(), var options = tunnelOptions else { throw CancellationError() }
                    options["profileID"] = NSNumber(value: id)
                    options["configContent"] = NSString(string: rawContent)
                    try persistStartOptions(options)
                    applyStartOptions(options)
                }
                return true
            } catch {
                _ = try? await SharedPreferences.setRecoveredProfile(previousID, replacing: id,
                    manualToken: manualToken, requireEnabled: false, allowed: { true })
                throw error
            }
        }
    #endif


    public struct OverridePreferences {
        public var includeAllNetworks: Bool = false
        public var systemProxyEnabled: Bool = true
        public var excludeDefaultRoute: Bool = false
        public var autoRouteUseSubRangesByDefault: Bool = false
        public var excludeAPNsRoute: Bool = false
    }

    public var overridePreferences: OverridePreferences?

    private func applyStartOptions(_ options: [String: NSObject]) {
        tunnelOptions = options
        overridePreferences = OverridePreferences(
            includeAllNetworks: (options["includeAllNetworks"] as? NSNumber)?.boolValue ?? false,
            systemProxyEnabled: (options["systemProxyEnabled"] as? NSNumber)?.boolValue ?? true,
            excludeDefaultRoute: (options["excludeDefaultRoute"] as? NSNumber)?.boolValue ?? false,
            autoRouteUseSubRangesByDefault: (options["autoRouteUseSubRangesByDefault"] as? NSNumber)?.boolValue ?? false,
            excludeAPNsRoute: (options["excludeAPNsRoute"] as? NSNumber)?.boolValue ?? false
        )
    }

    private func persistStartOptions(_ options: [String: NSObject]) throws {
        guard let startOptionsURL else {
            return
        }

        let data = try ExtensionStartOptions.encode(options)
        try data.write(to: startOptionsURL, options: .atomic)
    }

    private func loadPersistedStartOptions() throws -> [String: NSObject]? {
        guard let startOptionsURL, FileManager.default.fileExists(atPath: startOptionsURL.path) else {
            return nil
        }

        let data = try Data(contentsOf: startOptionsURL)
        return try ExtensionStartOptions.decode(data)
    }

    private func resolveStartOptions(_ startOptions: [String: NSObject]?) throws -> [String: NSObject] {
        if let startOptions, startOptions["configContent"] as? String != nil {
            return startOptions
        }

        let persistedOptions: [String: NSObject]?

        do {
            persistedOptions = try loadPersistedStartOptions()
        } catch {
            NSLog("❌ loadPersistedStartOptions failed: %@", error.localizedDescription)
            throw ExtensionStartupError("(packet-tunnel) error: load start options: \(error.localizedDescription)")
        }

        if let persistedOptions {
            if let startOptions {
                return persistedOptions.merging(startOptions) { _, new in new }
            }

            return persistedOptions
        }

        throw ExtensionStartupError("(packet-tunnel) error: missing start options")
    }

    #if os(iOS) || os(tvOS)
    private func applyBaseTunnelNetworkSettings() async throws {
        let tunnelSettings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "198.18.0.2")
        tunnelSettings.mtu = 1500

        let ipv4Settings = NEIPv4Settings(
            addresses: ["198.18.0.1"],
            subnetMasks: ["255.255.255.252"]
        )

        ipv4Settings.includedRoutes = [NEIPv4Route.default()]
        ipv4Settings.excludedRoutes = []

        tunnelSettings.ipv4Settings = ipv4Settings

        let dnsSettings = NEDNSSettings(servers: ["1.1.1.1", "8.8.8.8"])
        dnsSettings.matchDomains = [""]
        dnsSettings.matchDomainsNoSearch = true
        dnsSettings.searchDomains = []

        tunnelSettings.dnsSettings = dnsSettings

        try await setTunnelNetworkSettings(tunnelSettings)
    }
    #endif

    #if os(macOS)
        private var xpcListener: NSXPCListener!
        private var xpcService: CommandXPCService!
        private var locationManager: CLLocationManager?
        private var locationDelegate: stubLocationDelegate?
    #endif

    private var stderrTailTask: Task<Void, Never>?

    private func startStderrTail(_ fileURL: URL) {
        stderrTailTask?.cancel()
        stderrTailTask = Task.detached { [fileURL] in
            var offset: UInt64 = 0

            while !Task.isCancelled {
                do {
                    let handle = try FileHandle(forReadingFrom: fileURL)
                    defer {
                        try? handle.close()
                    }

                    let end = try handle.seekToEnd()
                    if end > offset {
                        try handle.seek(toOffset: offset)
                        let data = try handle.readToEnd() ?? Data()
                        offset = end

                        if let text = String(data: data, encoding: .utf8), !text.isEmpty {
                            for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
                                Self.logger.error("stderr: \(String(line), privacy: .public)")
                            }
                        }
                    }
                } catch {
                    // stderr.log may not exist during the first moments after startup.
                }

                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    override open func startTunnel(options startOptions: [String: NSObject]?) async throws {
        #if os(iOS)
            recoveryRuntimeLock.withLock { tunnelStopping = false }
        #endif

        appendSharedLog("🚇 ExtensionProvider.startTunnel entered")
        NSLog("🚇 ExtensionProvider.startTunnel entered")
        NSLog("🚇 FilePath.groupName: %@", FilePath.groupName)

        if let appGroupID = Bundle.main.object(forInfoDictionaryKey: "AppGroupIdentifier") as? String {
            NSLog("🚇 Info.plist AppGroupIdentifier: %@", appGroupID)
            appendSharedLog("🚇 Info.plist AppGroupIdentifier: \(appGroupID)")
        } else {
            NSLog("⚠️ Missing AppGroupIdentifier in extension Info.plist")
            appendSharedLog("⚠️ Missing AppGroupIdentifier in extension Info.plist")
        }

        let appGroupURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: FilePath.groupName
        )

        NSLog("🚇 AppGroup URL: %@", appGroupURL?.path ?? "nil")
        NSLog("🚇 ExtensionProvider.startTunnel called")
        NSLog("🚇 startOptions keys: %@", Array(startOptions?.keys ?? [:].keys).description)
        NSLog("🚇 FilePath.sharedDirectory: %@", FilePath.sharedDirectory.path)
        NSLog("🚇 FilePath.cacheDirectory: %@", FilePath.cacheDirectory.path)
        NSLog("🚇 FilePath.workingDirectory: %@", FilePath.workingDirectory.path)

        let basePath: String
        let workingPath: String
        let tempPath: String

        #if os(macOS)
            if Variant.useSystemExtension {
                let containerURL = FileManager.default.homeDirectoryForCurrentUser
                basePath = containerURL.path
                workingPath = containerURL.appendingPathComponent("Working").path
                tempPath = containerURL.appendingPathComponent("Temp").path
            } else {
                basePath = FilePath.sharedDirectory.relativePath
                workingPath = FilePath.workingDirectory.relativePath
                tempPath = FilePath.cacheDirectory.relativePath
            }
        #else
            basePath = FilePath.sharedDirectory.relativePath
            workingPath = FilePath.workingDirectory.relativePath
            tempPath = FilePath.cacheDirectory.relativePath
        #endif

        NSLog("🚇 basePath: %@", basePath)
        NSLog("🚇 workingPath: %@", workingPath)
        NSLog("🚇 tempPath: %@", tempPath)

        do {
            try FileManager.default.createDirectory(
                atPath: basePath,
                withIntermediateDirectories: true
            )
            try FileManager.default.createDirectory(
                atPath: workingPath,
                withIntermediateDirectories: true
            )
            try FileManager.default.createDirectory(
                atPath: tempPath,
                withIntermediateDirectories: true
            )
            NSLog("✅ Extension directories are ready")
        } catch {
            NSLog("❌ Failed to create extension directories: %@", error.localizedDescription)
            throw ExtensionStartupError("(packet-tunnel) error: create directories: \(error.localizedDescription)")
        }

        #if os(iOS) || os(tvOS)
            do {
                NSLog("🚇 Applying base tunnel network settings")
                try await applyBaseTunnelNetworkSettings()
                NSLog("✅ Base tunnel network settings applied")
            } catch {
                NSLog("❌ setTunnelNetworkSettings failed: %@", error.localizedDescription)
                throw ExtensionStartupError("(packet-tunnel) error: set tunnel network settings: \(error.localizedDescription)")
            }
        #endif

        startOptionsURL = URL(fileURLWithPath: basePath)
            .appendingPathComponent(ExtensionStartOptions.snapshotFileName)

        NSLog("🚇 startOptionsURL: %@", startOptionsURL?.path ?? "nil")

        #if os(macOS)
            if Variant.useSystemExtension {
                let socketPath = basePath + "/command.sock"
                let machServiceName = AppConfiguration.appGroupID + ".system"
                xpcService = CommandXPCService(socketPath: socketPath)
                xpcListener = NSXPCListener(machServiceName: machServiceName)
                xpcListener.delegate = xpcService
            }
        #endif

        NSLog("🚇 Resolving start options")
        let effectiveOptions = try resolveStartOptions(startOptions)

        NSLog("✅ Resolved start options keys: %@", Array(effectiveOptions.keys).description)
        NSLog("✅ configContent exists: %@", effectiveOptions["configContent"] == nil ? "false" : "true")

        guard effectiveOptions["configContent"] != nil else {
            NSLog("❌ Missing configContent in tunnel options")
            throw ExtensionStartupError("(packet-tunnel) error: missing configContent in tunnel options")
        }

        do {
            try persistStartOptions(effectiveOptions)
            NSLog("✅ Persisted start options")
        } catch {
            NSLog("❌ Persist start options failed: %@", error.localizedDescription)
            throw ExtensionStartupError("(packet-tunnel) error: persist start options: \(error.localizedDescription)")
        }

        applyStartOptions(effectiveOptions)
        NSLog("✅ Applied start options")

        let options = LibboxSetupOptions()
        options.basePath = basePath
        options.workingPath = workingPath
        options.tempPath = tempPath
        options.logMaxLines = 3000

        #if os(iOS) || os(tvOS)
            if let port = effectiveOptions["commandServerPort"] as? NSNumber {
                options.commandServerListenPort = port.int32Value
                NSLog("🚇 commandServerListenPort: %d", port.int32Value)
            }

            if let secret = effectiveOptions["commandServerSecret"] as? String {
                options.commandServerSecret = secret
                NSLog("🚇 commandServerSecret exists: %@", secret.isEmpty ? "false" : "true")
            }
        #endif

        options.crashReportSource = "NetworkExtension"
        #if !os(macOS)
            let ignoreMemoryLimit = (effectiveOptions["ignoreMemoryLimit"] as? NSNumber)?.boolValue ?? false
            NSLog("🚇 ignoreMemoryLimit: %@", ignoreMemoryLimit ? "true" : "false")
            options.oomKillerEnabled = !ignoreMemoryLimit
        #endif

        var setupError: NSError?
        NSLog("🚇 Calling LibboxSetup")
        LibboxSetup(options, &setupError)
        if let setupError {
            NSLog("❌ LibboxSetup failed: %@", setupError.localizedDescription)
            throw ExtensionStartupError("(packet-tunnel) error: setup service: \(setupError.localizedDescription)")
        }
        NSLog("✅ LibboxSetup completed")

        // LibboxSetup redirects stderr to CrashReport-<crashReportSource>.log in the working path.
        let stderrPath = URL(fileURLWithPath: workingPath, isDirectory: true)
            .appendingPathComponent("CrashReport-NetworkExtension.log")
            .path
        NSLog("🚇 Stderr redirected by LibboxSetup to: %@", stderrPath)
        startStderrTail(URL(fileURLWithPath: stderrPath))

        var error: NSError?
        NSLog("🚇 Creating Libbox command server")
        commandServer = LibboxNewCommandServer(platformInterface, platformInterface, &error)
        if let error {
            NSLog("❌ LibboxNewCommandServer failed: %@", error.localizedDescription)
            throw ExtensionStartupError("(packet-tunnel): create command server error: \(error.localizedDescription)")
        }

        guard let commandServer else {
            NSLog("❌ LibboxNewCommandServer returned nil without NSError")
            throw ExtensionStartupError("(packet-tunnel): create command server error: returned nil")
        }

        NSLog("✅ Libbox command server created")

        do {
            NSLog("🚇 Starting Libbox command server")
            try commandServer.start()
            NSLog("✅ Libbox command server started")
        } catch {
            NSLog("❌ FAILED TO START COMMAND SERVER: %@", error.localizedDescription)
            throw ExtensionStartupError("(packet-tunnel): start command server error: \(error.localizedDescription)")
        }

        #if os(macOS)
            if Variant.useSystemExtension {
                xpcListener.resume()
                Self.logger.info("set Command Server")
                xpcService.commandServer = commandServer
            }
        #endif

        writeMessage("(packet-tunnel): Here I stand")

        do {
            NSLog("🚇 Starting sing-box service")
            try await startService()
            NSLog("✅ sing-box service started")
        } catch {
            NSLog("❌ startService failed: %@", error.localizedDescription)

            #if os(macOS)
                if Variant.useSystemExtension {
                    xpcService.markServiceNotReady(error)
                }
            #endif

            throw error
        }

        #if os(macOS)
            if Variant.useSystemExtension {
                xpcService.markServiceReady()
            }
        #endif

        #if os(iOS)
            if #available(iOS 18.0, *) {
                ControlCenter.shared.reloadControls(ofKind: ExtensionProfile.controlKind)
            }
        #endif
    }

    func writeMessage(_ message: String) {
        #if os(iOS)
            if message.hasPrefix("(auto-recovery)") {
                NSLog("%@", message)
            }
        #endif
        if let commandServer {
            commandServer.writeMessage(2, message: message)
        }
    }

    private func appendSharedLog(_ message: String) {
        let url = FilePath.sharedDirectory.appendingPathComponent("extension.log")
        let line = "\(Date()) \(message)\n"

        guard let data = line.data(using: .utf8) else {
            return
        }

        if FileManager.default.fileExists(atPath: url.path),
           let fh = try? FileHandle(forWritingTo: url) {
            try? fh.seekToEnd()
            try? fh.write(contentsOf: data)
            try? fh.close()
        } else {
            try? data.write(to: url)
        }
    }

    private func startService() async throws {
        NSLog("🚇 startService called")

        guard let originalConfigContent = tunnelOptions?["configContent"] as? String else {
            NSLog("❌ startService missing configContent")
            throw ExtensionStartupError("(packet-tunnel) error: missing configContent in tunnel options")
        }

        var configContent = await ServerSplitRoutingService.apply(to: originalConfigContent)
        NSLog("🚇 configContent length: %d", configContent.count)

        let options = LibboxOverrideOptions()
        var runtimeContent = configContent
        #if os(iOS)
            connectionRecovery.stop()
            let savedEnabled = await SharedPreferences.autoRecoveryEnabled.get()
            let savedAutoBest = await SharedPreferences.autoBestServer.get()
            let savedProfileID = await SharedPreferences.selectedProfileID.get()
            let savedManualToken = await SharedPreferences.autoRecoveryManualToken.get()
            let checkMode = (tunnelOptions?["configCheckMode"] as? NSNumber)?.boolValue ?? false
            let enabled = (tunnelOptions?["autoRecoveryEnabled"] as? NSNumber)?.boolValue ?? savedEnabled
            let autoBest = (tunnelOptions?["autoBestServer"] as? NSNumber)?.boolValue ?? savedAutoBest
            var profileID = (tunnelOptions?["profileID"] as? NSNumber)?.int64Value ?? savedProfileID
            let manualToken = tunnelOptions?["autoRecoveryManualToken"] as? String ?? savedManualToken
            writeMessage("(auto-recovery) configuration: enabled=\(enabled) autoBest=\(autoBest) checkMode=\(checkMode) profile=\(profileID)")
            if autoBest, !checkMode {
                writeMessage("(auto-best) checking profiles over HTTPS in rating order")
                guard let selected = await connectionRecovery.findStartupProfile(allowed: {
                    self.recoveryRuntimeLock.withLock { !self.tunnelStopping }
                }) else {
                    throw ExtensionStartupError(String(localized: "No VPN profile passed the HTTPS check."))
                }
                profileID = selected.profileID
                configContent = await ServerSplitRoutingService.apply(to: selected.raw)
                runtimeContent = configContent
                await SharedPreferences.selectedProfileID.set(selected.profileID)
                writeMessage("(auto-best) selected working profile \(selected.profileID)")
            }
            var recoveryPort: Int32?
            if enabled, !checkMode, profileID >= 0 {
                do {
                    let prepared = try IOSRecoveryConfig.prepare(configContent)
                    runtimeContent = prepared.content
                    recoveryPort = prepared.port
                } catch { writeMessage("(auto-recovery) unavailable for profile: \(error.localizedDescription)") }
            }
        #endif

        do {
            NSLog("🚇 commandServer.startOrReloadService")
            #if os(iOS)
                try recoveryRuntimeLock.withLock {
                    guard !tunnelStopping else { throw CancellationError() }
                    try commandServer!.startOrReloadService(runtimeContent, options: options)
                }
                if let recoveryPort {
                    connectionRecovery.start(profileID: profileID, raw: configContent,
                        content: runtimeContent, port: recoveryPort, manualToken: manualToken)
                }
            #else
                try commandServer!.startOrReloadService(runtimeContent, options: options)
            #endif
            NSLog("✅ commandServer.startOrReloadService completed")
        } catch {
            NSLog("❌ startOrReloadService failed: %@", error.localizedDescription)
            throw ExtensionStartupError("(packet-tunnel) error: start service: \(error.localizedDescription)")
        }

        await splitRoutingCollector.start()

        #if os(macOS)
            if !Variant.useSystemExtension, commandServer!.needWIFIState() {
                locationManager = CLLocationManager()
                locationDelegate = stubLocationDelegate()
                locationManager!.delegate = locationDelegate
                locationManager!.requestLocation()
            }
        #endif
    }

    #if os(macOS)
        class stubLocationDelegate: NSObject, CLLocationManagerDelegate {
            func locationManagerDidChangeAuthorization(_: CLLocationManager) {}

            func locationManager(_: CLLocationManager, didUpdateLocations _: [CLLocation]) {}

            func locationManager(_: CLLocationManager, didFailWithError _: Error) {}
        }
    #endif

    private lazy var splitRoutingCollector = ServerSplitRoutingCollector()

    func stopService() {
        splitRoutingCollector.stop()
        #if os(iOS)
            connectionRecovery.stop()
        #endif
        do {
            #if os(iOS)
                try recoveryRuntimeLock.withLock {
                    tunnelStopping = true
                    try commandServer?.closeService()
                }
            #else
                try commandServer?.closeService()
            #endif
        } catch {
            writeMessage("(packet-tunnel) stop service: \(error.localizedDescription)")
        }

        platformInterface.reset()
    }

    func reloadService() async throws {
        #if os(iOS)
            connectionRecovery.stop()
        #endif

        writeMessage("(packet-tunnel) reloading service")
        reasserting = true
        defer {
            reasserting = false
        }

        try await startService()
    }

    override open func stopTunnel(with reason: NEProviderStopReason) async {
        NSLog("🛑 ExtensionProvider.stopTunnel reason: %d", reason.rawValue)
        writeMessage("(packet-tunnel) stopping, reason: \(reason)")

        stderrTailTask?.cancel()
        stderrTailTask = nil

        stopService()

        if let server = commandServer {
            try? await Task.sleep(nanoseconds: 100 * NSEC_PER_MSEC)
            server.close()
            commandServer = nil
        }

        #if os(macOS)
            if Variant.useSystemExtension {
                xpcService.markServiceNotReady(NSError(domain: "CommandXPC", code: -1, userInfo: [
                    NSLocalizedDescriptionKey: "Command server stopped",
                ]))
                xpcListener.invalidate()
                xpcListener = nil
                xpcService.commandServer = nil
                xpcService = nil
                UserServiceEndpointRegistry.shared.clear()
            }

            locationManager = nil
            locationDelegate = nil
        #endif

        #if os(iOS)
            if #available(iOS 18.0, *) {
                ControlCenter.shared.reloadControls(ofKind: ExtensionProfile.controlKind)
            }
        #endif
    }

    override open func handleAppMessage(_ messageData: Data) async -> Data? {
        #if os(iOS)
            connectionRecovery.stop()
        #endif

        do {
            let options = try ExtensionStartOptions.decode(messageData)
            applyStartOptions(options)
            try persistStartOptions(options)
            try await reloadService()
            return nil
        } catch {
            return error.localizedDescription.data(using: .utf8)
        }
    }

    override open func sleep() async {
        #if os(iOS)
            await connectionRecovery.pause()
        #endif
        if let commandServer {
            commandServer.pause()
        }
    }

    override open func wake() {
        #if os(iOS)
            connectionRecovery.wake()
        #endif
        if let commandServer {
            commandServer.wake()
        }
    }
}
