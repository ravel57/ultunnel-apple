import Library
import SwiftUI

struct ServerSplitRoutingView: View {
    @AppStorage("accessKey") private var accessKey: String = ""
    @EnvironmentObject private var environments: ExtensionEnvironments
    #if !os(tvOS)
        @Environment(\.openURL) private var openURL
    #endif
    @State private var isLoading = true
    @State private var enabled = true
    @State private var sendStats = false
    @State private var onlyMyDomains = false
    @State private var reportInterval = ServerSplitRoutingService.defaultReportInterval

    var body: some View {
        Group {
            if isLoading {
                ProgressView().onAppear {
                    Task {
                        await loadSettings()
                        await ServerSplitRoutingService.refresh(accessKey: accessKey)
                    }
                }
            } else {
                FormView {
                    FormToggle("Enable Split Routing", "Routing rules (direct, VPN or block) are loaded from the server and applied the next time the VPN starts.", $enabled) { newValue in
                        await SharedPreferences.serverSplitRoutingEnabled.set(newValue)
                        if newValue {
                            await ServerSplitRoutingService.refresh(accessKey: accessKey)
                        }
                    }

                    FormToggle("Send Usage Statistics", "Send the domain names you visit to the server so you can manage routing for them. Applies while the app is open.", $sendStats) { newValue in
                        await SharedPreferences.serverSplitRoutingSendStats.set(newValue)
                        await ServerSplitRoutingService.refresh(accessKey: accessKey)
                        // Сбор идёт в расширении, поэтому ему нужен перезапуск туннеля.
                        if let profile = environments.extensionProfile, profile.status.isConnected {
                            try? await profile.restart()
                        }
                    }

                    if sendStats {
                        Picker("Statistics Sending Interval", selection: $reportInterval) {
                            ForEach(ServerSplitRoutingService.reportIntervals, id: \.self) { seconds in
                                Text(Self.intervalTitle(seconds)).tag(seconds)
                            }
                        }
                        .onChange(of: reportInterval) { newValue in
                            Task { await SharedPreferences.serverSplitRoutingReportInterval.set(newValue) }
                        }
                    }

                    FormToggle("Use Only My Domains", "Use only your own rules. By default, rules that other subscribers have set are included as well.", $onlyMyDomains) { newValue in
                        await SharedPreferences.serverSplitRoutingOnlyMyDomains.set(newValue)
                        await ServerSplitRoutingService.refresh(accessKey: accessKey)
                    }

                    #if !os(tvOS)
                        FormNavigationLink {
                            ControlDomainsView()
                        } label: {
                            Label("Domain Routing", systemImage: "list.bullet")
                        }

                        FormButton {
                            openDomainList()
                        } label: {
                            Label("Open Domain List", systemImage: "safari")
                        }
                        .disabled(domainListURL == nil)
                    #endif
                }
            }
        }
        .navigationTitle("Server Split Routing")
        #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    /// Веб-страница со списком доменов, открытая сразу с ключом доступа.
    private var domainListURL: URL? {
        let key = accessKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, var components = URLComponents(string: ControlEndpoints.webPage) else {
            return nil
        }
        components.queryItems = [URLQueryItem(name: "key", value: key)]
        return components.url
    }

    #if !os(tvOS)
        private func openDomainList() {
            if let url = domainListURL {
                openURL(url)
            }
        }
    #endif

    private static func intervalTitle(_ seconds: Int) -> String {
        seconds < 3600 ? String(localized: "\(seconds / 60) min") : String(localized: "\(seconds / 3600) h")
    }

    @MainActor
    private func loadSettings() async {
        enabled = await SharedPreferences.serverSplitRoutingEnabled.get()
        sendStats = await SharedPreferences.serverSplitRoutingSendStats.get()
        onlyMyDomains = await SharedPreferences.serverSplitRoutingOnlyMyDomains.get()
        reportInterval = await SharedPreferences.serverSplitRoutingReportInterval.get()
        isLoading = false
    }
}
