#if !os(tvOS)
import Library
import SwiftUI

/// Список посещённых доменов с выбором режима: по умолчанию / VPN / мимо / блок.
struct ControlDomainsView: View {
    @AppStorage("accessKey") private var accessKey: String = ""
    @State private var items: [ControlVisitedDomain] = []
    @State private var total = 0
    @State private var query = ""
    @State private var filter = Filter.all
    @State private var isLoading = false
    @State private var alert: AlertState?
    @EnvironmentObject private var environments: ExtensionEnvironments
    @State private var restartTask: Task<Void, Never>?

    /// Фильтр списка по режиму домена. «Авто» — без собственного правила.
    private enum Filter: Int, CaseIterable, Identifiable {
        var id: Self { self }

        case all, auto, proxy, direct, block

        var title: LocalizedStringKey {
            switch self {
            case .all: return "All"
            case .auto: return "Auto"
            case .proxy: return "VPN"
            case .direct: return "Bypass"
            case .block: return "Block"
            }
        }

        /// Параметры `mode` и `ruled` для `GET /visits`.
        var query: (mode: ControlRoutingMode?, ruled: Bool?) {
            switch self {
            case .all: return (nil, nil)
            case .auto: return (nil, false)
            case .proxy: return (.proxy, true)
            case .direct: return (.direct, true)
            case .block: return (.block, true)
            }
        }
    }

    private enum Choice: CaseIterable, Hashable {
        case auto, proxy, direct, block

        var title: LocalizedStringKey {
            switch self {
            case .auto: return "Auto"
            case .proxy: return "VPN"
            case .direct: return "Bypass"
            case .block: return "Block"
            }
        }

        init(_ domain: ControlVisitedDomain) {
            guard domain.hasRule else {
                self = .auto
                return
            }
            switch domain.mode {
            case .proxy: self = .proxy
            case .direct: self = .direct
            case .block: self = .block
            }
        }

        var mode: ControlRoutingMode? {
            switch self {
            case .auto: return nil
            case .proxy: return .proxy
            case .direct: return .direct
            case .block: return .block
            }
        }
    }

    var body: some View {
        FormView {
            Picker("Filter", selection: $filter) {
                ForEach(Filter.allCases) { filter in
                    Text(filter.title).tag(filter)
                }
            }
            if items.isEmpty, !isLoading {
                Text("No domains yet. Turn on statistics sending and browse for a while.")
                    .foregroundStyle(.secondary)
            }
            domainRows
            if items.count < total {
                FormButton {
                    Task { await load(append: true) }
                } label: {
                    HStack {
                        Text("Load More")
                        if isLoading { Spacer(); ProgressView() }
                    }
                }
            }
        }
        .navigationTitle("Domain Routing")
        .searchable(text: $query, prompt: Text("Search domains"))
        .task(id: "\(query)|\(filter.rawValue)") {
            if !query.isEmpty {
                try? await Task.sleep(nanoseconds: 400_000_000)
                if Task.isCancelled { return }
            }
            await load(append: false)
        }
        .refreshable { await load(append: false) }
        .alert($alert)
        #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    @ViewBuilder
    private var domainRows: some View {
        #if os(macOS)
        if filter == .all {
            let grouped = Dictionary(grouping: items, by: Choice.init)
            ForEach(Choice.allCases, id: \.self) { choice in
                if let domains = grouped[choice] {
                    Section {
                        ForEach(domains) { item in
                            row(item)
                        }
                    } header: {
                        Text(choice.title)
                    }
                }
            }
        } else {
            ForEach(items) { item in
                row(item)
            }
        }
        #else
        ForEach(items) { item in
            row(item)
        }
        #endif
    }

    private func row(_ item: ControlVisitedDomain) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(item.domain)
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)
            Text("\(item.hits) hits")
                .font(.caption)
                .foregroundStyle(.secondary)
            Picker("", selection: Binding(
                get: { Choice(item) },
                set: { choice in Task { await change(item, to: choice) } }
            )) {
                ForEach(Choice.allCases, id: \.self) { choice in
                    Text(choice.title).tag(choice)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
        .padding(.vertical, 4)
    }

    @MainActor
    private func load(append: Bool, minimumCount: Int = 0) async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let limit = max(200, minimumCount)
            let page = try await ServerSplitRoutingService.listVisits(
                accessKey: accessKey, find: query, mode: filter.query.mode, ruled: filter.query.ruled, offset: append ? items.count : 0, limit: limit
            )
            total = page.total
            items = append ? items + page.items : page.items
        } catch {
            alert = AlertState(action: "load domains", error: error)
        }
    }

    /// Правила подмешиваются в конфиг при старте туннеля, поэтому после изменения туннель перезапускается
    /// (с задержкой, чтобы несколько нажатий подряд дали один перезапуск).
    @MainActor
    private func scheduleRestart() {
        restartTask?.cancel()
        restartTask = Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if Task.isCancelled { return }
            if let profile = environments.extensionProfile, profile.status.isConnected {
                try? await profile.restart()
            }
        }
    }

    @MainActor
    private func change(_ item: ControlVisitedDomain, to choice: Choice) async {
        do {
            try await ServerSplitRoutingService.setRule(accessKey: accessKey, for: item, mode: choice.mode)
            // Новая версия правил попадёт в кэш и вступит в силу при следующем запуске VPN.
            await ServerSplitRoutingService.refresh(accessKey: accessKey)
            scheduleRestart()
        } catch {
            alert = AlertState(action: "update rule", error: error)
        }
        await load(append: false, minimumCount: items.count)
    }
}
#endif
