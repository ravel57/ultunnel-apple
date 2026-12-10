import Foundation
import Libbox
import NetworkExtension
import UserNotifications
#if os(macOS)
    import CoreWLAN
#endif

public class ExtensionPlatformInterface: NSObject, LibboxPlatformInterfaceProtocol, LibboxCommandServerHandlerProtocol {

    public func updateRouteOptions(_ options: (any LibboxTunOptionsProtocol)?) throws {

    }

    private let tunnel: ExtensionProvider
    private var networkSettings: NEPacketTunnelNetworkSettings?

    init(_ tunnel: ExtensionProvider) {
        self.tunnel = tunnel
    }

    public func openTun(_ options: LibboxTunOptionsProtocol?, ret0_: UnsafeMutablePointer<Int32>?) throws {
        try runBlocking { [self] in
            try await openTun0(options, ret0_)
        }
    }

    private func ipv6Routes(from iterator: LibboxRoutePrefixIteratorProtocol?) -> [NEIPv6Route] {
        guard let iterator else { return [] }
        var routes: [NEIPv6Route] = []
        while iterator.hasNext(), let prefix = iterator.next() {
            routes.append(NEIPv6Route(destinationAddress: prefix.address(), networkPrefixLength: NSNumber(value: prefix.prefix())))
        }
        return routes
    }

    private func openTun0(_ options: LibboxTunOptionsProtocol?, _ ret0_: UnsafeMutablePointer<Int32>?) async throws {
        guard let options else {
            throw NSError(domain: "ExtensionPlatformInterface", code: 0, userInfo: [NSLocalizedDescriptionKey: String(localized: "Nil options")])
        }
        guard let ret0_ else {
            throw NSError(domain: "ExtensionPlatformInterface", code: 0, userInfo: [NSLocalizedDescriptionKey: String(localized: "Nil return pointer")])
        }

        let prefs = tunnel.overridePreferences ?? ExtensionProvider.OverridePreferences()
        let autoRouteUseSubRangesByDefault = prefs.autoRouteUseSubRangesByDefault
        let excludeAPNs = prefs.excludeAPNsRoute
        let excludeDefaultRoute = prefs.excludeDefaultRoute
        let systemProxyEnabled = prefs.systemProxyEnabled

        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "198.18.0.2")

//        let dnsSettings = NEDNSSettings(servers: ["198.18.0.1"])
//        dnsSettings.matchDomains = [""]
//        dnsSettings.matchDomainsNoSearch = true
//        dnsSettings.searchDomains = []
//        settings.dnsSettings = dnsSettings

        let dnsSettings = NEDNSSettings(servers: ["1.1.1.1", "8.8.8.8"])
        dnsSettings.matchDomains = [""]
        dnsSettings.matchDomainsNoSearch = true
        dnsSettings.searchDomains = []
        settings.dnsSettings = dnsSettings


        var ipv4Address: [String] = []
        var ipv4Mask: [String] = []
        let ipv4AddressIterator = options.getInet4Address()!
        while ipv4AddressIterator.hasNext() {
            let ipv4Prefix = ipv4AddressIterator.next()!
            ipv4Address.append(ipv4Prefix.address())
            ipv4Mask.append(ipv4Prefix.mask())
        }
        if ipv4Address.isEmpty {
            ipv4Address = ["198.18.0.1"]
            ipv4Mask = ["255.255.255.252"]
        }

        let ipv4Settings = NEIPv4Settings(addresses: ipv4Address, subnetMasks: ipv4Mask)
        ipv4Settings.includedRoutes = [NEIPv4Route.default()]
        ipv4Settings.excludedRoutes = []
        settings.ipv4Settings = ipv4Settings

        if options.getAutoRoute() {
            settings.mtu = NSNumber(value: options.getMTU())

//            var ipv4Address: [String] = []
//            var ipv4Mask: [String] = []
//            let ipv4AddressIterator = options.getInet4Address()!
//            while ipv4AddressIterator.hasNext() {
//                let ipv4Prefix = ipv4AddressIterator.next()!
//                ipv4Address.append(ipv4Prefix.address())
//                ipv4Mask.append(ipv4Prefix.mask())
//            }

            // fallback, если вдруг пусто
//            if ipv4Address.isEmpty {
//                ipv4Address = ["198.18.0.1"]
//                ipv4Mask = ["255.255.255.252"]
//            }
//
//            let ipv4Settings = NEIPv4Settings(addresses: ipv4Address, subnetMasks: ipv4Mask)
//            ipv4Settings.includedRoutes = [NEIPv4Route.default()]
//            ipv4Settings.excludedRoutes = []
//            settings.ipv4Settings = ipv4Settings
//
//            let inet4RouteAddressIterator = options.getInet4RouteAddress()!
//            ipv4Routes = [NEIPv4Route.default()]
//            ipv4ExcludeRoutes = []
//            if inet4RouteAddressIterator.hasNext() {
//                while inet4RouteAddressIterator.hasNext() {
//                    let ipv4RoutePrefix = inet4RouteAddressIterator.next()!
//                    ipv4Routes.append(NEIPv4Route(destinationAddress: ipv4RoutePrefix.address(), subnetMask: ipv4RoutePrefix.mask()))
//                }
//            } else if autoRouteUseSubRangesByDefault {
//                ipv4Routes.append(NEIPv4Route(destinationAddress: "1.0.0.0", subnetMask: "255.0.0.0"))
//                ipv4Routes.append(NEIPv4Route(destinationAddress: "2.0.0.0", subnetMask: "254.0.0.0"))
//                ipv4Routes.append(NEIPv4Route(destinationAddress: "4.0.0.0", subnetMask: "252.0.0.0"))
//                ipv4Routes.append(NEIPv4Route(destinationAddress: "8.0.0.0", subnetMask: "248.0.0.0"))
//                ipv4Routes.append(NEIPv4Route(destinationAddress: "16.0.0.0", subnetMask: "240.0.0.0"))
//                ipv4Routes.append(NEIPv4Route(destinationAddress: "32.0.0.0", subnetMask: "224.0.0.0"))
//                ipv4Routes.append(NEIPv4Route(destinationAddress: "64.0.0.0", subnetMask: "192.0.0.0"))
//                ipv4Routes.append(NEIPv4Route(destinationAddress: "128.0.0.0", subnetMask: "128.0.0.0"))
//            } else {
//                ipv4Routes.append(NEIPv4Route.default())
//            }

//            let inet4RouteExcludeAddressIterator = options.getInet4RouteExcludeAddress()!
//            while inet4RouteExcludeAddressIterator.hasNext() {
//                let ipv4RoutePrefix = inet4RouteExcludeAddressIterator.next()!
//                ipv4ExcludeRoutes.append(NEIPv4Route(destinationAddress: ipv4RoutePrefix.address(), subnetMask: ipv4RoutePrefix.mask()))
//            }
//            if await SharedPreferences.excludeDefaultRoute.get(), !ipv4Routes.isEmpty {
//                if !ipv4ExcludeRoutes.contains(where: { it in
//                    it.destinationAddress == "0.0.0.0" && it.destinationSubnetMask == "255.255.255.254"
//                }) {
//                    ipv4ExcludeRoutes.append(NEIPv4Route(destinationAddress: "0.0.0.0", subnetMask: "255.255.255.254"))
//                }
//            }
//            if excludeAPNs, !ipv4Routes.isEmpty {
//                if !ipv4ExcludeRoutes.contains(where: { it in
//                    it.destinationAddress == "17.0.0.0" && it.destinationSubnetMask == "255.0.0.0"
//                }) {
//                    ipv4ExcludeRoutes.append(NEIPv4Route(destinationAddress: "17.0.0.0", subnetMask: "255.0.0.0"))
//                }
//            }
//            ipv4ExcludeRoutes = []
//
//            ipv4Settings.includedRoutes = ipv4Routes
//            ipv4Settings.excludedRoutes = ipv4ExcludeRoutes
//            settings.ipv4Settings = ipv4Settings

            // A profile that rejects IPv6 in sing-box still needs an OS route into the TUN.
            var ipv6Addresses: [String] = []
            var ipv6Prefixes: [NSNumber] = []
            if let addresses = options.getInet6Address() {
                while addresses.hasNext(), let address = addresses.next() {
                    ipv6Addresses.append(address.address())
                    ipv6Prefixes.append(NSNumber(value: address.prefix()))
                }
            }
            if !ipv6Addresses.isEmpty {
                let ipv6Settings = NEIPv6Settings(addresses: ipv6Addresses, networkPrefixLengths: ipv6Prefixes)
                let routes = ipv6Routes(from: options.getInet6RouteAddress())
                ipv6Settings.includedRoutes = routes.isEmpty ? [NEIPv6Route.default()] : routes
                ipv6Settings.excludedRoutes = ipv6Routes(from: options.getInet6RouteExcludeAddress())
                settings.ipv6Settings = ipv6Settings
            }
        }

//        if options.isHTTPProxyEnabled() {
//            let proxySettings = NEProxySettings()
//            let proxyServer = NEProxyServer(address: options.getHTTPProxyServer(), port: Int(options.getHTTPProxyServerPort()))
//            proxySettings.httpServer = proxyServer
//            proxySettings.httpsServer = proxyServer
//            if await SharedPreferences.systemProxyEnabled.get() {
//                proxySettings.httpEnabled = true
//                proxySettings.httpsEnabled = true
//            }
//            var bypassDomains: [String] = []
//            let bypassDomainIterator = options.getHTTPProxyBypassDomain()!
//            while bypassDomainIterator.hasNext() {
//                bypassDomains.append(bypassDomainIterator.next())
//            }
//            if excludeAPNs {
//                if !bypassDomains.contains(where: { it in
//                    it == "push.apple.com"
//                }) {
//                    bypassDomains.append("push.apple.com")
//                }
//            }
//            if !bypassDomains.isEmpty {
//                proxySettings.exceptionList = bypassDomains
//            }
//            var matchDomains: [String] = []
//            let matchDomainIterator = options.getHTTPProxyMatchDomain()!
//            while matchDomainIterator.hasNext() {
//                matchDomains.append(matchDomainIterator.next())
//            }
//            if !matchDomains.isEmpty {
//                proxySettings.matchDomains = matchDomains
//            }
//            settings.proxySettings = proxySettings
//        }

        networkSettings = settings
        try await tunnel.setTunnelNetworkSettings(settings)

        tunnel.writeMessage("DNS: \(settings.dnsSettings?.servers ?? [])")
        tunnel.writeMessage("IPv4 included: \(settings.ipv4Settings?.includedRoutes?.map { "\($0.destinationAddress)/\($0.destinationSubnetMask)" } ?? [])")
        tunnel.writeMessage("IPv4 excluded: \(settings.ipv4Settings?.excludedRoutes?.map { "\($0.destinationAddress)/\($0.destinationSubnetMask)" } ?? [])")
        tunnel.writeMessage("Proxy enabled: \(settings.proxySettings != nil)")


        if let tunFd = tunnel.packetFlow.value(forKeyPath: "socket.fileDescriptor") as? Int32 {
            ret0_.pointee = tunFd
            return
        }

        let tunFdFromLoop = LibboxGetTunnelFileDescriptor()
        if tunFdFromLoop != -1 {
            ret0_.pointee = tunFdFromLoop
        } else {
            throw NSError(domain: "ExtensionPlatformInterface", code: 0, userInfo: [NSLocalizedDescriptionKey: String(localized: "Missing file descriptor")])
        }
    }

    public func usePlatformAutoDetectControl() -> Bool {
        false
    }

    public func autoDetectControl(_: Int32) throws {}

    public func findConnectionOwner(_ ipProtocol: Int32, sourceAddress: String?, sourcePort: Int32, destinationAddress: String?, destinationPort: Int32) throws -> LibboxConnectionOwner {
        #if os(macOS)
            if Variant.useSystemExtension {
                guard let sourceAddress, let destinationAddress else {
                    throw NSError(domain: "findConnectionOwner", code: 0, userInfo: [
                        NSLocalizedDescriptionKey: "Missing source or destination address",
                    ])
                }
                let owner = try RootHelperClient.shared.findConnectionOwner(
                    ipProtocol: ipProtocol,
                    sourceAddress: sourceAddress,
                    sourcePort: sourcePort,
                    destinationAddress: destinationAddress,
                    destinationPort: destinationPort
                )
                let result = LibboxConnectionOwner()
                result.userId = owner.userId
                result.userName = owner.userName
                result.processPath = owner.processPath
                return result
            }
        #endif
        throw NSError(domain: "ExtensionPlatformInterface", code: 0, userInfo: [NSLocalizedDescriptionKey: String(localized: "Not implemented")])
    }

    public func useProcFS() -> Bool {
        false
    }

    public func writeLog(_ message: String?) {
        guard let message else {
            return
        }
        tunnel.writeMessage(message)
    }

    private var nwMonitor: NWPathMonitor?

    public func startDefaultInterfaceMonitor(_ listener: LibboxInterfaceUpdateListenerProtocol?) throws {
        guard let listener else {
            return
        }
        let monitor = NWPathMonitor()
        nwMonitor = monitor
        let semaphore = DispatchSemaphore(value: 0)
        monitor.pathUpdateHandler = { path in
            self.onUpdateDefaultInterface(listener, path)
            semaphore.signal()
            monitor.pathUpdateHandler = { path in
                self.onUpdateDefaultInterface(listener, path)
            }
        }
        monitor.start(queue: DispatchQueue.global())
        semaphore.wait()
    }

    private func onUpdateDefaultInterface(_ listener: LibboxInterfaceUpdateListenerProtocol, _ path: Network.NWPath) {
        #if os(iOS)
            tunnel.updateRecoveryNetwork(path)
        #endif

        guard path.status != .unsatisfied,
              let defaultInterface = path.availableInterfaces.first
        else {
            listener.updateDefaultInterface("", interfaceIndex: -1, isExpensive: false, isConstrained: false)
            return
        }
        listener.updateDefaultInterface(defaultInterface.name, interfaceIndex: Int32(defaultInterface.index), isExpensive: path.isExpensive, isConstrained: path.isConstrained)
    }

    public func closeDefaultInterfaceMonitor(_: LibboxInterfaceUpdateListenerProtocol?) throws {
        nwMonitor?.cancel()
        nwMonitor = nil
    }

    public func getInterfaces() throws -> LibboxNetworkInterfaceIteratorProtocol {
        guard let nwMonitor else {
            throw NSError(domain: "ExtensionPlatformInterface", code: 0, userInfo: [NSLocalizedDescriptionKey: String(localized: "NWMonitor not started")])
        }
        let path = nwMonitor.currentPath
        if path.status == .unsatisfied {
            return networkInterfaceArray([])
        }
        var interfaces: [LibboxNetworkInterface] = []
        for it in path.availableInterfaces {
            let interface = LibboxNetworkInterface()
            interface.name = it.name
            interface.index = Int32(it.index)
            switch it.type {
            case .wifi:
                interface.type = LibboxInterfaceTypeWIFI
            case .cellular:
                interface.type = LibboxInterfaceTypeCellular
            case .wiredEthernet:
                interface.type = LibboxInterfaceTypeEthernet
            default:
                interface.type = LibboxInterfaceTypeOther
            }
            interfaces.append(interface)
        }
        return networkInterfaceArray(interfaces)
    }

    class networkInterfaceArray: NSObject, LibboxNetworkInterfaceIteratorProtocol {
        private var iterator: IndexingIterator<[LibboxNetworkInterface]>
        init(_ array: [LibboxNetworkInterface]) {
            iterator = array.makeIterator()
        }

        private var nextValue: LibboxNetworkInterface?

        func hasNext() -> Bool {
            nextValue = iterator.next()
            return nextValue != nil
        }

        func next() -> LibboxNetworkInterface? {
            nextValue
        }
    }

    public func underNetworkExtension() -> Bool {
        true
    }

    public func includeAllNetworks() -> Bool {
        #if os(tvOS)
            return false
        #else
            return tunnel.overridePreferences?.includeAllNetworks ?? false
        #endif
    }

    public func clearDNSCache() {
        guard let networkSettings else {
            return
        }
        runBlocking {
            self.tunnel.reasserting = true
            defer { self.tunnel.reasserting = false }
            await withCheckedContinuation { continuation in
                self.tunnel.setTunnelNetworkSettings(nil) { _ in
                    continuation.resume()
                }
            }
            await withCheckedContinuation { continuation in
                self.tunnel.setTunnelNetworkSettings(networkSettings) { _ in
                    continuation.resume()
                }
            }
        }
    }

    public func readWIFIState() -> LibboxWIFIState? {
        #if os(iOS)
            let network = runBlocking {
                await NEHotspotNetwork.fetchCurrent()
            }
            guard let network else {
                return nil
            }
            return LibboxWIFIState(network.ssid, wifiBSSID: network.bssid)!
        #elseif os(macOS)
            if Variant.useSystemExtension {
                return UserServiceClient.shared.readWIFIState()
            }
            guard let interface = CWWiFiClient.shared().interface() else {
                return nil
            }
            guard let ssid = interface.ssid() else {
                return nil
            }
            guard let bssid = interface.bssid() else {
                return nil
            }
            return LibboxWIFIState(ssid, wifiBSSID: bssid)!
        #else
            return nil
        #endif
    }

    public func readWIFISSID() -> String? {
        #if os(iOS)
            return runBlocking {
                await NEHotspotNetwork.fetchCurrent()?.ssid
            }
        #elseif os(macOS)
            return CWWiFiClient.shared().interface()?.ssid()
        #else
            return nil
        #endif
    }

    public func serviceStop() throws {
        tunnel.stopService()
    }

    public func serviceReload() throws {
        try runBlocking { [self] in
            try await tunnel.reloadService()
        }
    }

    public func getSystemProxyStatus() throws -> LibboxSystemProxyStatus {
        let status = LibboxSystemProxyStatus()
        guard let networkSettings else {
            return status
        }
        guard let proxySettings = networkSettings.proxySettings else {
            return status
        }
        if proxySettings.httpServer == nil {
            return status
        }
        status.available = true
        status.enabled = proxySettings.httpEnabled
        return status
    }

    public func setSystemProxyEnabled(_ isEnabled: Bool) throws {
        guard let networkSettings else {
            return
        }
        guard let proxySettings = networkSettings.proxySettings else {
            return
        }
        if proxySettings.httpServer == nil {
            return
        }
        if proxySettings.httpEnabled == isEnabled {
            return
        }
        proxySettings.httpEnabled = isEnabled
        proxySettings.httpsEnabled = isEnabled
        networkSettings.proxySettings = proxySettings
        try runBlocking {
            try await self.tunnel.setTunnelNetworkSettings(networkSettings)
        }
    }

    public func writeDebugMessage(_ message: String?) {
        guard let message else {
            return
        }
        tunnel.writeMessage(message)
    }

    func reset() {
        networkSettings = nil
        nwMonitor?.cancel()
        nwMonitor = nil
    }

    public func send(_ notification: LibboxNotification?) throws {
        #if !os(tvOS)
            guard let notification else {
                return
            }
            #if os(macOS)
                if Variant.useSystemExtension {
                    try UserServiceClient.shared.sendNotification(notification)
                    return
                }
            #endif
            let center = UNUserNotificationCenter.current()
            let content = UNMutableNotificationContent()

            content.title = notification.title
            content.subtitle = notification.subtitle
            content.body = notification.body
            if !notification.openURL.isEmpty {
                content.userInfo["OPEN_URL"] = notification.openURL
                content.categoryIdentifier = "OPEN_URL"
            }
            content.interruptionLevel = .active
            let request = UNNotificationRequest(identifier: notification.identifier, content: content, trigger: nil)
            try runBlocking {
                try await center.requestAuthorization(options: [.alert])
                try await center.add(request)
            }
        #endif
    }

    public func localDNSTransport() -> (any LibboxLocalDNSTransportProtocol)? {
        nil
    }

    public func systemCertificates() -> (any LibboxStringIteratorProtocol)? {
        nil
    }

    // MARK: - libbox 1.15 additions (not supported in this client)

    private static func unsupported(_ what: String) -> NSError {
        NSError(domain: "ExtensionPlatformInterface", code: -1, userInfo: [
            NSLocalizedDescriptionKey: "\(what) is not supported",
        ])
    }

    public func cancelNotification(_ identifier: String?, typeID _: Int32) throws {
        #if !os(tvOS)
            guard let identifier else {
                return
            }
            #if os(macOS)
                if Variant.useSystemExtension {
                    return
                }
            #endif
            let center = UNUserNotificationCenter.current()
            center.removePendingNotificationRequests(withIdentifiers: [identifier])
            center.removeDeliveredNotifications(withIdentifiers: [identifier])
        #endif
    }

    public func startNeighborMonitor(_: LibboxNeighborUpdateListenerProtocol?) throws {}

    public func closeNeighborMonitor(_: LibboxNeighborUpdateListenerProtocol?) throws {}

    public func registerMyInterface(_: String?) {}

    public func usePlatformShell() -> Bool {
        false
    }

    public func checkPlatformShell() throws {
        throw Self.unsupported("Platform shell")
    }

    public func openShellSession(_: LibboxPlatformUser?, command _: String?, environ _: (any LibboxStringIteratorProtocol)?, term _: String?, rows _: Int32, cols _: Int32) throws -> any LibboxShellSessionProtocol {
        throw Self.unsupported("Platform shell")
    }

    public func lookupUser(_: String?) throws -> LibboxPlatformUser {
        throw Self.unsupported("lookupUser")
    }

    public func readSystemSSHHostKey(_ error: NSErrorPointer) -> String {
        error?.pointee = Self.unsupported("readSystemSSHHostKey")
        return ""
    }

    public func lookupSFTPServer(_ error: NSErrorPointer) -> String {
        error?.pointee = Self.unsupported("lookupSFTPServer")
        return ""
    }

    public func tailscaleHostname() -> String {
        ProcessInfo.processInfo.hostName
    }

    public func usePlatformBridge() -> Bool {
        false
    }

    public func createBridge(_: LibboxBridgeOptions?) throws -> any LibboxBridgeSessionProtocol {
        throw Self.unsupported("Platform bridge")
    }



    public func connectSSHAgent(_: UnsafeMutablePointer<Int32>?) throws {
        throw Self.unsupported("SSH agent")
    }

    public func triggerNativeCrash() throws {}
}
