import Foundation
import Libbox
import NetworkExtension
#if os(iOS)
    import WidgetKit
#endif
#if os(macOS)
    import CoreLocation
#endif

open class ExtensionProvider: NEPacketTunnelProvider {
    public var username: String?
    private var commandServer: LibboxCommandServer?
    private var platformInterface: ExtensionPlatformInterface?

    private var stderrTailTask: Task<Void, Never>?

//    private func dnsSelfTest() {
//        DispatchQueue.global().async {
//            var hints = addrinfo(
//                ai_flags: 0,
//                ai_family: AF_UNSPEC,
//                ai_socktype: SOCK_STREAM,
//                ai_protocol: 0,
//                ai_addrlen: 0,
//                ai_addr: nil,
//                ai_canonname: nil,
//                ai_next: nil
//            )
//
//            var res: UnsafeMutablePointer<addrinfo>?
//            let rc = getaddrinfo("example.com", "443", &hints, &res)
//            if rc == 0 {
//                self.writeMessage("[dns-test] example.com resolved OK")
//                freeaddrinfo(res)
//            } else {
//                self.writeMessage("[dns-test] example.com resolve FAIL: \(String(cString: gai_strerror(rc)))")
//            }
//        }
//    }


    private func startStderrTail(_ groupURL: URL) {
        let logURL = groupURL.appendingPathComponent("stderr.log")
        stderrTailTask?.cancel()
        stderrTailTask = Task.detached { [weak self] in
            guard let self else { return }
            // ждём пока файл появится
            for _ in 0..<50 {
                if FileManager.default.fileExists(atPath: logURL.path) { break }
                try? await Task.sleep(nanoseconds: 100 * NSEC_PER_MSEC)
            }
            guard let fh = try? FileHandle(forReadingFrom: logURL) else { return }
            // читаем "с конца"
            do {
                let end = try fh.seekToEnd()
                var offset = end
                while !Task.isCancelled {
                    // если появились новые данные — читаем
                    let newEnd = try fh.seekToEnd()
                    if newEnd > offset {
                        try fh.seek(toOffset: offset)
                        let data = try fh.read(upToCount: Int(newEnd - offset)) ?? Data()
                        offset = newEnd
                        if let text = String(data: data, encoding: .utf8), !text.isEmpty {
                            for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
                                self.writeMessage("[stderr] \(line)")
                            }
                        }
                    }
                    try? await Task.sleep(nanoseconds: 200 * NSEC_PER_MSEC)
                }
            } catch {
                self.writeMessage("[stderr-tail] error: \(error)")
            }
            try? fh.close()
        }
    }


    private func writeMarker(_ filename: String, _ message: String) {
        guard let groupURL = FileManager.default
        .containerURL(forSecurityApplicationGroupIdentifier: "group.ru.ravel57.ultunnel.ios")
        else { return }
        let url = groupURL.appendingPathComponent(filename)
        let line = "\(Date()) \(message)\n"
        try? line.data(using: .utf8)?.write(to: url, options: .atomic)
    }

    override open func startTunnel(
        options: [String : NSObject]?,
        completionHandler: @escaping (Error?) -> Void
    ) {
        writeMarker("ext_entered.txt", "ENTER startTunnel")

        Task {
            do {
                try await startTunnelImpl(options: options)
                writeMarker("ext_ok.txt", "OK")
                completionHandler(nil)
            } catch {
                writeMarker("ext_error.txt", "ERROR: \(error)")
                completionHandler(error)
            }
        }
    }

//    override open func startTunnel(options _: [String: NSObject]?) async throws {
    private func startTunnelImpl(options: [String: NSObject]?) async throws {
        guard let groupURL = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: "group.ru.ravel57.ultunnel.ios")
        else {
            throw ExtensionStartupError("(packet-tunnel) error: AppGroup not found")
        }
        let sockURL = groupURL.appendingPathComponent("command.sock")
        try? FileManager.default.removeItem(at: sockURL)

        let options = LibboxSetupOptions()
        options.basePath = groupURL.path
        options.workingPath = groupURL.path
        options.tempPath = groupURL.path
        options.logMaxLines = 3000

        var setupError: NSError?
        LibboxSetup(options, &setupError)
        if let setupError {
            throw ExtensionStartupError("(packet-tunnel) error: setup service: \(setupError.localizedDescription)")
        }

        var stderrError: NSError?
        LibboxRedirectStderr(groupURL.appendingPathComponent("stderr.log").path, &stderrError)
        if let stderrError {
            throw ExtensionStartupError("(packet-tunnel) redirect stderr error: \(stderrError.localizedDescription)")
        }
        startStderrTail(groupURL)

        await LibboxSetMemoryLimit(!SharedPreferences.ignoreMemoryLimit.get())

        if platformInterface == nil {
            platformInterface = ExtensionPlatformInterface(self)
        }
        var error: NSError?
        commandServer = LibboxNewCommandServer(platformInterface, platformInterface, &error)
        if let error {
            throw ExtensionStartupError("(packet-tunnel): create command server error: \(error.localizedDescription)")
        }
        do {
            NSLog("🟢 ABOUT TO START COMMAND SERVER")
            try commandServer?.start()
            NSLog("🟢 COMMAND SERVER STARTED")
        } catch {
            NSLog("FAILED TO START COMMAND SERVER")
            throw ExtensionStartupError("(packet-tunnel): start command server error: \(error.localizedDescription)")
        }
        writeMessage("(packet-tunnel): Here I stand")
        try await startService()
//        dnsSelfTest()
        #if os(iOS)
            if #available(iOS 18.0, *) {
                ControlCenter.shared.reloadControls(ofKind: ExtensionProfile.controlKind)
            }
        #endif
    }

    func writeMessage(_ message: String) {
        if let commandServer {
            commandServer.writeMessage(2, message: message)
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

    private func startService() async throws {
        let profile: Profile?
        do {
            profile = try await ProfileManager.get(Int64(SharedPreferences.selectedProfileID.get()))
        } catch {
            throw ExtensionStartupError("(packet-tunnel) error: read selected profile: \(error.localizedDescription)")
        }
        guard let profile else {
            throw ExtensionStartupError("(packet-tunnel) error: missing selected profile")
        }
        let configContentRaw: String
        do {
            configContentRaw = try profile.read()
        } catch {
            throw ExtensionStartupError("(packet-tunnel) error: read config file \(profile.path): \(error.localizedDescription)")
        }
        let trimmed = configContentRaw.drop(while: { $0.isWhitespace || $0 == "\n" || $0 == "\t" || $0 == "\r" })
        let configContent: String = {
            guard trimmed.first == "\"" else { return configContentRaw }
            guard
                let data = configContentRaw.data(using: .utf8),
                let decoded = try? JSONSerialization.jsonObject(with: data, options: []) as? String
            else { return configContentRaw }
            return decoded
        }()
        let rootObj: Any
        do {
            rootObj = try JSONSerialization.jsonObject(with: Data(configContent.utf8), options: [])
        } catch {
            throw ExtensionStartupError("(packet-tunnel) error: invalid config JSON: \(error.localizedDescription)")
        }
        guard var root = rootObj as? [String: Any] else {
            throw ExtensionStartupError("(packet-tunnel) error: config root is not object")
        }

        // 3) normalize tun inbound: inet4_address/inet6_address -> address (array)
        if var inbounds = root["inbounds"] as? [[String: Any]] {
            for i in inbounds.indices {
                guard (inbounds[i]["type"] as? String) == "tun" else { continue }

                // собрать address как массив строк
                var address: [String] = []

                // если уже есть "address"
                if let a = inbounds[i]["address"] as? [String] {
                    address.append(contentsOf: a)
                } else if let a = inbounds[i]["address"] as? String {
                    address.append(a)
                }

                // старые поля (могут быть String или [String])
                if let v4 = inbounds[i]["inet4_address"] as? String {
                    address.append(v4)
                } else if let v4 = inbounds[i]["inet4_address"] as? [String] {
                    address.append(contentsOf: v4)
                }

                if let v6 = inbounds[i]["inet6_address"] as? String {
                    address.append(v6)
                } else if let v6 = inbounds[i]["inet6_address"] as? [String] {
                    address.append(contentsOf: v6)
                }

                // применить
                if !address.isEmpty {
                    // удалить дубли, но сохранить порядок
                    var seen = Set<String>()
                    let uniq = address.filter { seen.insert($0).inserted }
                    inbounds[i]["address"] = uniq
                }

                inbounds[i].removeValue(forKey: "inet4_address")
                inbounds[i].removeValue(forKey: "inet6_address")
            }
            root["inbounds"] = inbounds
        }

        // 4) serialize обратно
        let normalizedData: Data
        do {
            normalizedData = try JSONSerialization.data(withJSONObject: root, options: [])
        } catch {
            throw ExtensionStartupError("(packet-tunnel) error: failed to serialize normalized config: \(error.localizedDescription)")
        }
        guard let normalizedJSON = String(data: normalizedData, encoding: .utf8) else {
            throw ExtensionStartupError("(packet-tunnel) error: failed to encode normalized config")
        }

        // 5) start
        let options = LibboxOverrideOptions()
        do {
            try commandServer?.startOrReloadService(normalizedJSON, options: options)
        } catch {
            throw ExtensionStartupError("(packet-tunnel) error: start service: \(error.localizedDescription)")
        }
    }

    #if os(macOS)

        private var locationManager: CLLocationManager?
        private var locationDelegate: stubLocationDelegate?

        class stubLocationDelegate: NSObject, CLLocationManagerDelegate {
            func locationManagerDidChangeAuthorization(_: CLLocationManager) {}

            func locationManager(_: CLLocationManager, didUpdateLocations _: [CLLocation]) {}

            func locationManager(_: CLLocationManager, didFailWithError _: Error) {}
        }

    #endif

    func stopService() {
        do {
            try commandServer?.closeService()
        } catch {
            writeMessage("(packet-tunnel) error: stop service: \(error.localizedDescription)")
        }
        if let platformInterface {
            platformInterface.reset()
        }
    }

    func reloadService() async throws {
        writeMessage("(packet-tunnel) reloading service")
        reasserting = true
        defer {
            reasserting = false
        }
        try await startService()
//        dnsSelfTest()
    }

    override open func stopTunnel(with reason: NEProviderStopReason) async {
        writeMessage("(packet-tunnel) stopping, reason: \(reason)")
        stopService()
        if let server = commandServer {
            try? await Task.sleep(nanoseconds: 100 * NSEC_PER_MSEC)
            server.close()
            commandServer = nil
        }
        #if os(macOS)
            if reason == .userInitiated {
                await SharedPreferences.startedByUser.set(reason == .userInitiated)
            }
        #endif
        #if os(iOS)
            if #available(iOS 18.0, *) {
                ControlCenter.shared.reloadControls(ofKind: ExtensionProfile.controlKind)
            }
        #endif
    }

    override open func handleAppMessage(_ messageData: Data) async -> Data? {
        messageData
    }

    override open func sleep() async {
        if let commandServer {
            commandServer.pause()
        }
    }

    override open func wake() {
        if let commandServer {
            commandServer.wake()
        }
    }
}
