#if os(iOS)
import Foundation
import Libbox
import Network

/// Owned by the packet tunnel, so recovery works while the application UI is suspended.
final class IOSConnectionRecovery {
    struct Ticket { let generation: UInt64; let network: UInt64; let traffic: UInt64 }
    private struct Runtime {
        let profileID: Int64
        let raw: String
        let content: String
        let port: Int32
        let manualToken: String
    }
    private weak var owner: ExtensionProvider?
    private let lock = NSLock()
    private let activity = IOSRecoveryActivity()
    private var task: Task<Void, Never>?
    private var running = false
    private var sleeping = false
    private var generation: UInt64 = 0
    private var networkVersion: UInt64 = 0
    private var networkKey: String?
    private var networkChangedAt: TimeInterval = 0
    private var runtime: Runtime?
    private var diagnosticState = ""

    init(_ owner: ExtensionProvider) { self.owner = owner }

    func networkChanged(_ path: Network.NWPath) {
        let physical = path.availableInterfaces.filter {
            [.wifi, .cellular, .wiredEthernet].contains($0.type)
        }.map { $0.name }.sorted()
        let key = path.status == .satisfied && !physical.isEmpty ? physical.joined(separator: "|") : nil
        lock.withLock {
            if key != networkKey {
                networkKey = key
                networkVersion &+= 1
                networkChangedAt = ProcessInfo.processInfo.systemUptime
            }
        }
    }

    func start(profileID: Int64, raw: String, content: String, port: Int32, manualToken: String) {
        stop()
        let token = lock.withLock { () -> UInt64 in
            running = true
            sleeping = false
            runtime = Runtime(profileID: profileID, raw: raw, content: content, port: port, manualToken: manualToken)
            networkChangedAt = ProcessInfo.processInfo.systemUptime
            return generation
        }
        report("started-\(token)", "monitor started for profile \(profileID)")
        launch(token)
    }

    func stop() {
        let previous = lock.withLock { () -> Task<Void, Never>? in
            running = false
            generation &+= 1
            let previous = task
            task = nil
            return previous
        }
        previous?.cancel()
        activity.stop()
    }

    func pause() async {
        let previous = lock.withLock { () -> Task<Void, Never>? in
            sleeping = true
            let previous = task
            task = nil
            return previous
        }
        previous?.cancel()
        // Let an interrupted search restore its committed runtime before pausing the core.
        await previous?.value
        activity.stop()
    }

    func wake() {
        let token: UInt64? = lock.withLock {
            guard running, sleeping else { return nil }
            sleeping = false
            networkChangedAt = ProcessInfo.processInfo.systemUptime
            return generation
        }
        if let token { launch(token) }
    }

    private func launch(_ token: UInt64) {
        let next = Task { [weak self] in
            guard let self else { return }
            await self.run(token)
        }
        lock.withLock {
            if running, !sleeping, generation == token { task = next }
            else { next.cancel() }
        }
    }

    private func sameRun(_ token: UInt64) -> Bool {
        lock.withLock { running && !sleeping && generation == token }
    }

    private func mayRestore(_ token: UInt64) -> Bool {
        lock.withLock { running && generation == token }
    }

    private func validRuntime(_ ticket: Ticket) -> Bool {
        lock.withLock {
            running && !sleeping && generation == ticket.generation && networkKey != nil &&
                networkVersion == ticket.network
        }
    }

    private func valid(_ ticket: Ticket) -> Bool {
        validRuntime(ticket) && activity.activityVersion() == ticket.traffic && activity.snapshot()?.recent != true
    }

    private func report(_ state: String, _ message: String) {
        let changed = lock.withLock { () -> Bool in
            guard diagnosticState != state else { return false }
            diagnosticState = state
            return true
        }
        if changed { owner?.writeMessage("(auto-recovery) \(message)") }
    }

    private func selected(_ current: Runtime) async -> Bool {
        let id = await SharedPreferences.selectedProfileID.get()
        let token = await SharedPreferences.autoRecoveryManualToken.get()
        let enabled = await SharedPreferences.autoRecoveryEnabled.get()
        return enabled && id == current.profileID && token == current.manualToken
    }

    private func run(_ token: UInt64) async {
        defer { if sameRun(token) { activity.stop() } }
        var failures = 0
        var nextCheck: TimeInterval = 0
        var retry: TimeInterval = 60
        var telemetryMissingSince: TimeInterval?
        while !Task.isCancelled, sameRun(token) {
            do { try await Task.sleep(nanoseconds: UInt64(failures > 0 ? 2 : 5) * NSEC_PER_SEC) }
            catch { return }
            guard sameRun(token), let current = lock.withLock({ runtime }) else { return }
            guard await selected(current) else {
                report("manual-action", "monitor stopped: selection, setting or manual action changed")
                return
            }
            let state = lock.withLock { (networkKey, networkVersion, networkChangedAt) }
            guard state.0 != nil else {
                activity.stop()
                telemetryMissingSince = nil
                failures = 0
                report("no-network", "waiting: no satisfied physical network path")
                continue
            }
            activity.ensureConnected()
            let now = ProcessInfo.processInfo.systemUptime
            let observed = activity.snapshot()
            if observed == nil {
                if telemetryMissingSince == nil { telemetryMissingSince = now }
                if now - (telemetryMissingSince ?? now) < 30 {
                    report("waiting-telemetry", "waiting for connection counters (up to 30 seconds)")
                    failures = 0
                    continue
                }
                report("telemetry-fallback", "connection counters unavailable; using HTTPS fallback")
            } else {
                telemetryMissingSince = nil
            }
            if observed?.recent == true {
                failures = 0
                retry = 60
                nextCheck = now + 5
                report("traffic", "recent received data confirms connectivity")
                continue
            }
            guard now - state.2 >= 15, now >= nextCheck else { continue }
            let ticket = Ticket(generation: token, network: state.1, traffic: observed?.version ?? activity.activityVersion())
            let healthy = await Self.probe(current.port) { self.valid(ticket) }
            guard sameRun(token) else { return }
            guard valid(ticket), await selected(current) else {
                failures = 0
                continue
            }
            if healthy {
                failures = 0
                retry = 60
                nextCheck = ProcessInfo.processInfo.systemUptime + 5
                report("https-ok", "HTTPS check succeeded")
                continue
            }
            failures += 1
            report("failed-\(failures)", "HTTPS check failed (\(failures)/2)")
            guard failures >= 2 else { continue }
            report("searching", "searching saved profiles")
            let recovered = await recover(current, ticket: ticket)
            report(recovered ? "switched" : "not-found", recovered ? "working profile selected" : "no replacement selected; retry deferred")
            failures = 0
            nextCheck = ProcessInfo.processInfo.systemUptime + (recovered ? 60 : retry)
            retry = recovered ? 60 : min(retry * 2, 300)
        }
    }

    struct StartupSelection: Sendable {
        let profileID: Int64
        let raw: String
    }

    /// Probes saved profiles over HTTPS in rating order before connecting.
    /// Returns the highest-ranked working profile, or `nil` if none respond.
    func findStartupProfile(allowed: @escaping () -> Bool) async -> StartupSelection? {
        guard let owner, allowed() else { return nil }
        do {
            var profiles = try await ProfileManager.list()
            let ranking = await SharedPreferences.profileRanking.get()
            if !ranking.isEmpty {
                let rankIndex = Dictionary(uniqueKeysWithValues: ranking.enumerated().map { ($0.element, $0.offset) })
                profiles.sort { lhs, rhs in
                    (rankIndex[lhs.name] ?? Int.max) < (rankIndex[rhs.name] ?? Int.max)
                }
            }
            guard !profiles.isEmpty else { return nil }
            let deadline = ProcessInfo.processInfo.systemUptime + 60
            for start in stride(from: 0, to: profiles.count, by: 9) {
                guard !Task.isCancelled, allowed(), ProcessInfo.processInfo.systemUptime < deadline else { return nil }
                let slice = profiles[start ..< min(start + 9, profiles.count)]
                var batch: [(id: Int64, raw: String, port: Int32)] = []
                var nextPort: Int32 = 30000
                for profile in slice {
                    guard !Task.isCancelled, allowed() else { return nil }
                    guard let id = profile.id else { continue }
                    do {
                        let raw = try await profile.readAsync()
                        let config = try IOSRecoveryConfig.parse(raw)
                        guard (config["inbounds"] as? [[String: Any]] ?? []).contains(where: { $0["type"] as? String == "tun" }) else {
                            continue
                        }
                        let port = try IOSRecoveryConfig.availablePort(from: nextPort)
                        nextPort = port + 1
                        let check = try ProfileChecker.recoveryCandidate(id: id, content: raw, port: port)
                        try IOSRecoveryConfig.validate(check)
                        batch.append((id: id, raw: raw, port: port))
                    } catch {
                        owner.writeMessage("(auto-best) profile \(id) skipped: \(error.localizedDescription)")
                    }
                }
                guard !batch.isEmpty else { continue }
                let combined = try ProfileChecker.recoveryCandidates(batch.map { (id: $0.id, content: $0.raw, port: $0.port) })
                try IOSRecoveryConfig.validate(combined)
                try owner.installRecoveryRuntime(combined, allowed: allowed)
                let firstID = batch[0].id
                let workingIDs = await withTaskGroup(of: Int64?.self) { group -> Set<Int64> in
                    for candidate in batch {
                        group.addTask {
                            let healthy = await Self.probe(candidate.port, timeout: 5, allowed: allowed)
                            return healthy ? candidate.id : nil
                        }
                    }
                    var passed = Set<Int64>()
                    for await id in group {
                        if let id {
                            passed.insert(id)
                            if id == firstID {
                                group.cancelAll()
                                break
                            }
                        }
                    }
                    return passed
                }
                if let winner = batch.first(where: { workingIDs.contains($0.id) }) {
                    return StartupSelection(profileID: winner.id, raw: winner.raw)
                }
            }
        } catch {
            owner.writeMessage("(auto-best) startup check failed: \(error.localizedDescription)")
        }
        return nil
    }

    private struct Candidate: Sendable {
        let id: Int64
        let name: String
        let raw: String
        let port: Int32
        let speedtestBaseURL: String?
        let subscriptionURL: String?
        let sni: String?
    }

    private func recover(_ original: Runtime, ticket: Ticket) async -> Bool {
        guard let owner, valid(ticket), await selected(original) else { return false }
        var changed = false
        var committed = false
        var verifyingReplacement = false
        defer {
            if changed, sameRun(ticket.generation) {
                activity.ensureConnected(force: !verifyingReplacement)
            }
        }
        do {
            var profiles = try await ProfileManager.list().filter { $0.id != original.profileID }
            if await SharedPreferences.autoBestServer.get() {
                let ranking = await SharedPreferences.profileRanking.get()
                if !ranking.isEmpty {
                    let rankIndex = Dictionary(uniqueKeysWithValues: ranking.enumerated().map { ($0.element, $0.offset) })
                    profiles.sort { lhs, rhs in
                        (rankIndex[lhs.name] ?? Int.max) < (rankIndex[rhs.name] ?? Int.max)
                    }
                }
            }
            var candidates: [Candidate] = []
            var nextPort: Int32 = 30000
            for profile in profiles {
                guard !Task.isCancelled, valid(ticket), await selected(original) else { return false }
                guard let id = profile.id else { continue }
                do {
                    let raw = try await profile.readAsync()
                    let config = try IOSRecoveryConfig.parse(raw)
                    guard (config["inbounds"] as? [[String: Any]] ?? []).contains(where: { $0["type"] as? String == "tun" }) else {
                        owner.writeMessage("(auto-recovery) profile \(id) skipped: no TUN inbound")
                        continue
                    }
                    // Ports must be distinct before the combined runtime starts listening.
                    let port = try IOSRecoveryConfig.availablePort(from: nextPort)
                    nextPort = port + 1
                    let check = try ProfileChecker.recoveryCandidate(id: id, content: raw, port: port)
                    try IOSRecoveryConfig.validate(check)
                    candidates.append(Candidate(id: id, name: profile.name, raw: raw, port: port,
                                                speedtestBaseURL: profile.speedtestBaseURL,
                                                subscriptionURL: profile.subscriptionURL ?? profile.remoteURL,
                                                sni: IperfSessionEndpoint.sni(in: config)))
                } catch {
                    owner.writeMessage("(auto-recovery) profile \(id) skipped: \(error.localizedDescription)")
                }
            }
            guard !candidates.isEmpty else {
                report("no-candidates", "no eligible saved profiles are available")
                return false
            }
            let checks = try ProfileChecker.recoveryCandidates(candidates.map { (id: $0.id, content: $0.raw, port: $0.port) })
            let merged = try IOSRecoveryConfig.merge(original.content, checks)
            try IOSRecoveryConfig.validate(merged)
            guard valid(ticket), await selected(original) else { return false }
            owner.writeMessage("(auto-recovery) checking \(candidates.count) profiles in parallel")
            changed = true
            // One reload, one inbound per candidate; the existing TUN remains in the config.
            try owner.installRecoveryRuntime(merged) { self.valid(ticket) }
            activity.ensureConnected(force: true)
            let panelSnis = IperfSessionEndpoint.siblingSnis(candidates.map { ($0.name, $0.sni) })
            let deadline = ProcessInfo.processInfo.systemUptime + 60
            let winner = await withTaskGroup(of: Candidate?.self) { group -> Candidate? in
                for candidate in candidates {
                    group.addTask {
                        let healthy = await Self.probe(candidate.port, timeout: 5) { self.valid(ticket) }
                        guard !Task.isCancelled, self.valid(ticket) else { return nil }
                        if healthy { return candidate }
                        owner.writeMessage("(auto-recovery) profile \(candidate.id): candidate HTTPS check failed")
                        return nil
                    }
                }
                defer { group.cancelAll() }
                for await result in group {
                    guard !Task.isCancelled, self.valid(ticket), ProcessInfo.processInfo.systemUptime < deadline else { return nil }
                    if let result {
                        let sni = result.sni ?? panelSnis[IperfSessionEndpoint.serverKey(result.name)]
                        if await recoverySpeedOK(result, sni: sni), self.valid(ticket) { return result }
                    }
                }
                return nil
            }
            if let winner, valid(ticket), await selected(original) {
                owner.writeMessage("(auto-recovery) profile \(winner.id) passed HTTPS and bandwidth checks")
                let replacement = try IOSRecoveryConfig.prepare(winner.raw)
                try IOSRecoveryConfig.validate(replacement.content)
                try owner.installRecoveryRuntime(replacement.content) { self.valid(ticket) }
                verifyingReplacement = true
                // Incoming traffic now belongs to the NEW profile, not the old ticket.
                activity.stop()
                if await Self.probe(replacement.port, timeout: 5, allowed: { self.validRuntime(ticket) }),
                   validRuntime(ticket), await selected(original) {
                    committed = try await owner.commitRecoveryProfile(winner.id, previousID: original.profileID,
                        rawContent: winner.raw, manualToken: original.manualToken, allowed: { self.validRuntime(ticket) })
                    if committed {
                        lock.withLock {
                            guard generation == ticket.generation else { return }
                            runtime = Runtime(profileID: winner.id, raw: winner.raw, content: replacement.content,
                                              port: replacement.port, manualToken: original.manualToken)
                        }
                        owner.writeMessage("(auto-recovery) selected working profile \(winner.id)")
                        await EventNotifier.notifyServerSwitched(to: winner.name)
                    } else {
                        let selectedID = await SharedPreferences.selectedProfileID.get()
                        let sameManualAction = await SharedPreferences.autoRecoveryManualToken.get() == original.manualToken
                        let enabled = await SharedPreferences.autoRecoveryEnabled.get()
                        owner.writeMessage("(auto-recovery) commit declined: selected=\(selectedID), expected=\(original.profileID), sameManualAction=\(sameManualAction), enabled=\(enabled), networkValid=\(validRuntime(ticket))")
                    }
                } else {
                    owner.writeMessage("(auto-recovery) profile \(winner.id): full runtime verification failed or search interrupted")
                }
            } else {
                owner.writeMessage("(auto-recovery) parallel checks finished without a valid winner")
            }
        } catch is CancellationError {
            owner.writeMessage("(auto-recovery) search cancelled")
        } catch {
            owner.writeMessage("(auto-recovery) search postponed: \(error.localizedDescription)")
        }
        if changed, !committed, mayRestore(ticket.generation) {
            do {
                // Restore on a lost network too, but never overwrite a manual reload or stop.
                try owner.installRecoveryRuntime(original.content) { self.mayRestore(ticket.generation) }
            } catch {
                owner.writeMessage("(auto-recovery) original runtime restore failed: \(error.localizedDescription)")
            }
        }
        return committed
    }

    private func recoverySpeedOK(_ candidate: Candidate, sni: String?) async -> Bool {
        let cancellation = MeasurementCancellation()
        do {
            let speed = try await withTaskCancellationHandler {
                let url = try IperfSessionEndpoint.resolve(baseURL: candidate.speedtestBaseURL,
                                                           subscriptionURL: candidate.subscriptionURL, sni: sni)
                let opened = try await IperfSessionAPI.open(port: candidate.port, url: url, cancellation: cancellation)
                return try await Task.detached {
                    try IperfClient.run(port: candidate.port, host: opened.session.host, targetPort: opened.session.port,
                                        expiresAt: opened.expiresAt, reverse: true, cancellation: cancellation,
                                        duration: 5, streamCount: 1) { _ in }
                }.value
            } onCancel: {
                cancellation.cancel()
            }
            owner?.writeMessage("(auto-recovery) profile \(candidate.id): download \(speed) Mbit/s")
            return speed >= 1.0
        } catch {
            if !Task.isCancelled {
                owner?.writeMessage("(auto-recovery) profile \(candidate.id): bandwidth check failed")
            }
            return false
        }
    }

    private static func probe(_ port: Int32, timeout: TimeInterval = 2, allowed: @escaping () -> Bool) async -> Bool {
        guard !Task.isCancelled, allowed() else { return false }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        if #available(iOS 17.0, *) {
            // A successful direct request must never certify a failed VPN profile.
            guard let endpointPort = NWEndpoint.Port(rawValue: UInt16(exactly: port) ?? 0),
                  endpointPort.rawValue > 0 else { return false }
            var proxy = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: endpointPort))
            proxy.allowFailover = false
            configuration.proxyConfigurations = [proxy]
        } else {
            configuration.connectionProxyDictionary = [
                "HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": Int(port),
                "HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": Int(port),
            ]
        }
        let session = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        for address in ["https://www.gstatic.com/generate_204", "https://cp.cloudflare.com/generate_204"] {
            guard !Task.isCancelled, allowed() else { return false }
            do {
                let (_, response) = try await session.data(from: URL(string: address)!)
                if (response as? HTTPURLResponse)?.statusCode == 204 { return true }
            } catch { if Task.isCancelled { return false } }
        }
        return false
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse,
                        newRequest _: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
#endif
