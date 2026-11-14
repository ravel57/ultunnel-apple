import Libbox
import Library
import SwiftUI

/// Фильтр по направлению соединения: через VPN, мимо или заблокировано.
public enum ConnectionRouteFilter: Int, CaseIterable, Identifiable {
    public var id: Self { self }

    case all
    case proxy
    case direct
    case block

    public var name: String {
        switch self {
        case .all: return NSLocalizedString("All", comment: "")
        case .proxy: return NSLocalizedString("VPN", comment: "")
        case .direct: return NSLocalizedString("Bypass", comment: "")
        case .block: return NSLocalizedString("Block", comment: "")
        }
    }

    func matches(_ connection: Connection) -> Bool {
        switch self {
        case .all: return true
        case .proxy: return connection.route == .proxy
        case .direct: return connection.route == .direct
        case .block: return connection.route == .block
        }
    }
}

extension Connection {
    enum Route { case proxy, direct, block }

    var route: Route {
        if outboundType == "block" || outbound == "block" || rule.contains("reject") {
            return .block
        }
        return outboundType == "direct" ? .direct : .proxy
    }
}

@MainActor
public class ConnectionListViewModel: BaseViewModel {
    @Published public var connections: [Connection] = [] {
        didSet {
            updateFilteredConnections()
        }
    }

    @Published public var searchText = "" {
        didSet {
            updateFilteredConnections()
        }
    }

    @Published public var routeFilter: ConnectionRouteFilter = .all {
        didSet {
            updateFilteredConnections()
        }
    }

    @Published public var isSearching = false

    public func toggleSearch() {
        isSearching.toggle()
        if !isSearching {
            searchText = ""
        }
    }

    @Published public var filteredConnections: [Connection] = []
    @Published public var connectionStateFilter: ConnectionStateFilter {
        didSet {
            saveStateFilterTask?.cancel()
            saveStateFilterTask = Task {
                await SharedPreferences.connectionStateFilter.set(connectionStateFilter.rawValue)
            }
        }
    }

    @Published public var connectionSort: ConnectionSort {
        didSet {
            saveSortTask?.cancel()
            saveSortTask = Task {
                await SharedPreferences.connectionSort.set(connectionSort.rawValue)
            }
        }
    }

    private var connectTask: Task<Void, Never>?
    private var saveStateFilterTask: Task<Void, Never>?
    private var saveSortTask: Task<Void, Never>?

    override public init() {
        connectionStateFilter = .active
        connectionSort = .byDate
        super.init()
        isLoading = true
    }

    public func connect() {
        if Variant.screenshotMode {
            isLoading = false
            return
        }

        connectTask?.cancel()
        connectTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.loadPreferences()
            if Task.isCancelled { return }
            self.connectTask = nil
        }
    }

    private func loadPreferences() async {
        let filter = await ConnectionStateFilter(rawValue: SharedPreferences.connectionStateFilter.get()) ?? .active
        let sort = await ConnectionSort(rawValue: SharedPreferences.connectionSort.get()) ?? .byDate
        connectionStateFilter = filter
        connectionSort = sort
    }

    public func disconnect() {
        connectTask?.cancel()
        connectTask = nil
        saveStateFilterTask?.cancel()
        saveStateFilterTask = nil
        saveSortTask?.cancel()
        saveSortTask = nil
    }

    public func closeAllConnections() {
        do {
            try LibboxNewStandaloneCommandClient()!.closeConnections()
        } catch {
            alert = AlertState(action: "close all connections", error: error)
        }
    }

    private func updateFilteredConnections() {
        var result = connections
        if routeFilter != .all {
            result = result.filter { routeFilter.matches($0) }
        }
        if !searchText.isEmpty {
            result = result.filter { $0.performSearch(searchText) }
        }
        filteredConnections = result
    }

    public func setConnections(_ goConnections: [LibboxConnection]?) {
        guard let goConnections else { return }
        connections = convertConnections(goConnections)
        isLoading = false
    }

    private func convertConnections(_ goConnections: [LibboxConnection]) -> [Connection] {
        var connections = [Connection]()
        for goConnection in goConnections {
            if goConnection.outboundType == "dns" {
                continue
            }
            var closedAt: Date?
            if goConnection.closedAt > 0 {
                closedAt = Date(timeIntervalSince1970: Double(goConnection.closedAt) / 1000)
            }
            connections.append(Connection(
                id: goConnection.id_,
                inbound: goConnection.inbound,
                inboundType: goConnection.inboundType,
                ipVersion: goConnection.ipVersion,
                network: goConnection.network,
                source: goConnection.source,
                destination: goConnection.destination,
                domain: goConnection.domain,
                displayDestination: goConnection.displayDestination(),
                protocolName: goConnection.protocol,
                user: goConnection.user,
                fromOutbound: goConnection.fromOutbound,
                createdAt: Date(timeIntervalSince1970: Double(goConnection.createdAt) / 1000),
                closedAt: closedAt,
                upload: goConnection.uplink,
                download: goConnection.downlink,
                uploadTotal: goConnection.uplinkTotal,
                downloadTotal: goConnection.downlinkTotal,
                rule: goConnection.rule,
                outbound: goConnection.outbound,
                outboundType: goConnection.outboundType,
                chain: goConnection.chain()!.toArray()
            ))
        }
        return connections
    }
}
