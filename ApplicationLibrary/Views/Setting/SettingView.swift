import Library
import SwiftUI

#if os(macOS)
private struct SettingsNavigationPathKey: EnvironmentKey {
    static let defaultValue: Binding<NavigationPath>? = nil
}

public extension EnvironmentValues {
    var settingsNavigationPath: Binding<NavigationPath>? {
        get { self[SettingsNavigationPathKey.self] }
        set { self[SettingsNavigationPathKey.self] = newValue }
    }
}
#endif

#if os(macOS)
public enum SettingsPage: Hashable {
    case app
    case core, packetTunnel, onDemandRules, serverSplitRouting, sponsors
}
#endif

public struct SettingView: View {
    @AppStorage("accessKey") private var accessKey: String = ""

    @EnvironmentObject private var environments: ExtensionEnvironments
    @Environment(\.selection) private var selection

    @State private var isReloadingConfigs = false
    @StateObject private var viewModel = SettingViewModel()

    private enum Tabs: CaseIterable, Identifiable {
        var id: Self { self }

        case app
        case core
        case packetTunnel
        case onDemandRules
        case serverSplitRouting

        #if os(macOS)
        case sponsors
        #endif

        #if os(macOS)
        var page: SettingsPage {
            switch self {
            case .app:
                return .app
            case .core:
                return .core
            case .packetTunnel:
                return .packetTunnel
            case .onDemandRules:
                return .onDemandRules
            case .serverSplitRouting:
                return .serverSplitRouting
            case .sponsors:
                return .sponsors
            }
        }
        #endif

        var label: some View {
            Label(title, systemImage: iconImage)
        }

        var title: String {
            switch self {
            case .app:
                return String(localized: "App")
            case .core:
                return String(localized: "Core")
            case .packetTunnel:
                return String(localized: "Packet Tunnel")
            case .onDemandRules:
                return String(localized: "On Demand Rules")
            case .serverSplitRouting:
                return String(localized: "Server Split Routing")
            #if os(macOS)
            case .sponsors:
                return String(localized: "Sponsors")
            #endif
            }
        }

        private var iconImage: String {
            switch self {
            case .app:
                return "app.badge.fill"
            case .core:
                return "shippingbox.fill"
            case .packetTunnel:
                return "aspectratio.fill"
            case .onDemandRules:
                return "filemenu.and.selection"
            case .serverSplitRouting:
                return "arrow.triangle.branch"
            #if os(macOS)
            case .sponsors:
                return "heart.fill"
            #endif
            }
        }

        @MainActor
        var contentView: some View {
            Group {
                switch self {
                case .app:
                    AppView()
                case .core:
                    CoreView()
                case .packetTunnel:
                    PacketTunnelView()
                case .onDemandRules:
                    OnDemandRulesView()
                case .serverSplitRouting:
                    ServerSplitRoutingView()
                #if os(macOS)
                case .sponsors:
                    SponsorsView()
                #endif
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            #if os(iOS)
            .background(Color(uiColor: .systemGroupedBackground))
            #endif
        }

        @MainActor
        var navigationLink: some View {
            #if os(macOS)
            FormNavigationLink(value: page) {
                label
            }
            #else
            FormNavigationLink {
                contentView
            } label: {
                label
            }
            #endif
        }
    }

    #if os(macOS)
    @MainActor
    private static func destinationView(for page: SettingsPage) -> some View {
        Group {
            switch page {
            case .app:
                AppView()
            case .core:
                CoreView()
            case .packetTunnel:
                PacketTunnelView()
            case .onDemandRules:
                OnDemandRulesView()
            case .serverSplitRouting:
                ServerSplitRoutingView()
            case .sponsors:
                SponsorsView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }
    #endif

    public init() {}

    public var body: some View {
        FormView {
            Section(header: Text("Access Key")) {
                accessKeyTextField
            }

            #if !os(macOS)
            Section {
                Button {
                    Task {
                        await reloadConfigsAndOpenDashboard()
                    }
                } label: {
                    HStack {
                        Label("Обновить конфиги", systemImage: "arrow.clockwise")

                        Spacer()

                        if isReloadingConfigs {
                            ProgressView()
                        }
                    }
                }
                .disabled(isReloadingConfigs || accessKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            #endif

            #if os(macOS)
            Tabs.app.navigationLink
            #endif

            #if os(macOS)
            let tabs: [Tabs] = [.core, .packetTunnel, .onDemandRules, .serverSplitRouting, .sponsors]
            #else
            let tabs: [Tabs] = [.core, .packetTunnel, .onDemandRules, .serverSplitRouting]
            #endif

            ForEach(tabs) { it in
                it.navigationLink
            }
        }
        #if os(macOS)
        .formNavigationDestination(for: SettingsPage.self) { page in
            Self.destinationView(for: page)
        }
        #endif
    }

    @ViewBuilder
    private var accessKeyTextField: some View {
        #if os(tvOS)
        TextField("Enter your access key", text: $accessKey)
            .textInputAutocapitalization(.never)
            .disableAutocorrection(true)
        #else
        TextField("Enter your access key", text: $accessKey)
            .textFieldStyle(RoundedBorderTextFieldStyle())
            .textInputAutocapitalization(.never)
            .disableAutocorrection(true)
        #endif
    }

    #if !os(macOS)
    private func reloadConfigsAndOpenDashboard() async {
        guard !isReloadingConfigs else {
            return
        }

        isReloadingConfigs = true
        defer {
            isReloadingConfigs = false
        }

        await ProfileManager.reload(accessKey: accessKey)
        await environments.reload()

        await MainActor.run {
            environments.profileUpdate.send()
            selection.wrappedValue = .dashboard
        }
    }
    #endif
}
