import Foundation
import Libbox
import os

private let logger = Logger(category: "ServerSplitRoutingCollector")

/// Работает внутри расширения: подписывается на соединения sing-box и передаёт увиденные домены
/// в `ServerSplitRoutingService`. Не зависит от того, открыто ли приложение.
final class ServerSplitRoutingCollector {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "ultunnel.split-routing.collector", qos: .utility)
    private var client: LibboxCommandClient?
    private var epoch: UInt64 = 0

    /// Подключается, только если включены раздельная маршрутизация и отправка статистики.
    func start() async {
        let enabled = await SharedPreferences.serverSplitRoutingEnabled.get()
        let sendStats = await SharedPreferences.serverSplitRoutingSendStats.get()
        if enabled, sendStats {
            await ServerSplitRoutingService.startReporting()
        } else {
            await ServerSplitRoutingService.stopReporting()
        }
        let (token, old): (UInt64, LibboxCommandClient?) = lock.withLock {
            epoch &+= 1
            let old = client
            client = nil
            return (epoch, old)
        }
        queue.async { [weak self] in
            try? old?.disconnect()
            guard enabled, sendStats, let self else { return }
            let options = LibboxCommandClientOptions()
            options.addCommand(LibboxCommandConnections)
            options.statusInterval = 5 * Int64(NSEC_PER_SEC)
            guard let client = LibboxNewCommandClient(Handler(token, self), options) else { return }
            do {
                try client.connect()
                let keep = self.lock.withLock { () -> Bool in
                    guard self.epoch == token else { return false }
                    self.client = client
                    return true
                }
                if !keep { try? client.disconnect() }
                logger.info("collector connected")
            } catch {
                logger.error("collector connect failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func stop() {
        let old: LibboxCommandClient? = lock.withLock {
            epoch &+= 1
            let old = client
            client = nil
            return old
        }
        queue.async { try? old?.disconnect() }
        Task { await ServerSplitRoutingService.stopReporting() }
    }

    private func isCurrent(_ token: UInt64) -> Bool {
        lock.withLock { epoch == token }
    }

    private func receive(_ events: LibboxConnectionEvents, token: UInt64) {
        guard isCurrent(token), let iterator = events.iterator() else { return }
        var domains: [String] = []
        while iterator.hasNext() {
            guard let event = iterator.next() else { break }
            if Int64(event.type) == LibboxConnectionEventNew, let domain = event.connection?.domain, !domain.isEmpty {
                domains.append(domain)
            }
        }
        if !domains.isEmpty {
            ServerSplitRoutingService.recordVisits(domains)
        }
    }

    private final class Handler: NSObject, LibboxCommandClientHandlerProtocol {
        let token: UInt64
        weak var owner: ServerSplitRoutingCollector?
        init(_ token: UInt64, _ owner: ServerSplitRoutingCollector) { self.token = token; self.owner = owner }
        func connected() {}
        func disconnected(_: String?) {}
        func write(_ events: LibboxConnectionEvents?) { if let events { owner?.receive(events, token: token) } }
        func clearLogs() {}
        func setDefaultLogLevel(_: Int32) {}
        func writeLogs(_: LibboxLogIteratorProtocol?) {}
        func writeGroups(_: LibboxOutboundGroupIteratorProtocol?) {}
        func writeOutbounds(_: LibboxOutboundGroupItemIteratorProtocol?) {}
        func writeStatus(_: LibboxStatusMessage?) {}
        func initializeClashMode(_: LibboxStringIteratorProtocol?, currentMode _: String?) {}
        func updateClashMode(_: String?) {}
    }
}
