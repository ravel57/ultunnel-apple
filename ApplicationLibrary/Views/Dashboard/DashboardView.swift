import Libbox
import Library
import SwiftUI
import Foundation

@MainActor
public struct DashboardView: View {
    @Environment(\.openURL) private var openURL
    @Environment(\.importProfile) private var importProfile
    @Environment(\.importRemoteProfile) private var importRemoteProfile
    @EnvironmentObject private var environments: ExtensionEnvironments
    @StateObject private var coordinator = DashboardViewModel()
//    @State private var importRemoteProfileRequest: NewProfileView.ImportRequest?
    
    #if os(macOS)
        @Environment(\.controlActiveState) private var controlActiveState
    #endif
    @AppStorage("accessKey") private var accessKey: String = ""

    public init() {}

   public var body: some View {
        Group {
            #if os(macOS)
                if Variant.useSystemExtension {
                    Group {
                        if !systemExtensionInstalled {
                            FormView {
                                InstallSystemExtensionButton {
                                    await reload()
                                }
                            }
                        } else {
                            DashboardView0()
                        }
                    }.onAppear {
                        Task {
                            await reload()
                        }
                    }
                } else {
                    DashboardView0()
                }
            #else
                DashboardView0(coordinator: coordinator)
                    .refreshable {
                        await ProfileManager.reload(accessKey: accessKey)
                    }
//            DashboardView1()
//                .environmentObject(profile)
//                .refreshable {
//                    await reload()
//                }
            #endif
        }
        #if os(macOS)
            .onChangeCompat(of: controlActiveState) { newValue in
                if newValue != .inactive {
                    if Variant.useSystemExtension {
                        if !isLoading {
                            Task {
                                await reload()
                            }
                        }
                    }
                }
            }
        #endif
    }
    #if os(macOS)
        private nonisolated func reload() async {
            let systemExtensionInstalled = await SystemExtension.isInstalled()
            await MainActor.run {
                self.systemExtensionInstalled = systemExtensionInstalled
                isLoading = false
            }
        }
    #else

    #endif

//        init(from decoder: Decoder) throws {
//            let container = try decoder.container(keyedBy: CodingKeys.self)
//            server = try container.decode(String.self, forKey: .server)
//
//            let rawConfigs = try container.decode([String].self, forKey: .configs)
//            let decoder = JSONDecoder()
//            configs = try rawConfigs.map { rawConfig in
//                guard let data = rawConfig.data(using: .utf8) else {
//                    throw DecodingError.dataCorrupted(
//                        DecodingError.Context(
//                            codingPath: container.codingPath,
//                            debugDescription: "Invalid JSON string in configs"
//                        )
//                    )
//                }
//                return try decoder.decode(Config.self, from: data)
//            }
//        }
//    }

    struct Config: Codable {
        let log: Log
        let dns: DNS
        let inbounds: [Inbound]?
        let outbounds: [Outbound]?
        let route: Route
    }

    struct Log: Codable {
        let level: String
    }

    struct DNS: Codable {
        let servers: [DNSServer]
    }

    struct DNSServer: Codable {
        let tag: String
        let address: String
    }

    struct Inbound: Codable {
        let type: String
        let tag: String
    }

    struct Outbound: Codable {
        let type: String
        let tag: String?
        let server: String?
        let serverPort: Int?
        let uuid: String?
        let systemInterface: String?
        let interfaceName: String?
        let localAddress: [String]?
        let privateKey: String?
        let peers: [String]?
        let peerPublicKey: String?
        let preSharedKey: String?
        let reserved: [String]?
        let workers: String?
        let mtu: Int?
        let network: String?
        let gso: String?
        let user: String?
        let password: String?
    }

    struct Route: Codable {
        let rules: [RouteRule]
    }

    struct RouteRule: Codable {
        let port: Int?
        let inbound: String?
        let outbound: String
    }

//    private func fetchData(from urlString: String) async throws -> [ProfileManager.ConfigFileFromServer] {
//        guard let url = URL(string: urlString) else {
//            throw URLError(.badURL)
//        }
//        var request = URLRequest(url: url)
//        request.httpMethod = "GET"
//        let (responseData, response) = try await URLSession.shared.data(for: request)
//        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
//            throw URLError(.badServerResponse)
//        }
//        let decoded = try JSONDecoder().decode([ConfigWithServerName].self, from: responseData)
//        var result: [ProfileManager.ConfigFileFromServer] = []
//        result.reserveCapacity(decoded.reduce(0) { $0 + $1.configs.count })
//        for serverConfig in decoded {
//            for (idx, rawJson) in serverConfig.configs.enumerated() {
//                let normalized = Self.unwrapIfJSONString(rawJson)
//                let proto = Self.firstOutboundType(from: normalized)
//                print(normalized)
//                result.append(
//                    ProfileManager.ConfigFileFromServer(
//                        content: normalized,
//                        name: "\(serverConfig.server)-\(proto)-\(idx + 1)"
//                    )
//                )
//            }
//        }
//        return result
//    }
//
//    private static func unwrapIfJSONString(_ rawJson: String) -> String {
//        let trimmed = rawJson.drop(while: { $0.isWhitespace || $0 == "\n" || $0 == "\t" || $0 == "\r" })
//        guard trimmed.first == "\"" else { return rawJson }
//
//        guard
//            let data = rawJson.data(using: .utf8),
//            let decoded = try? JSONSerialization.jsonObject(with: data, options: []),
//            let inner = decoded as? String
//        else {
//            return rawJson
//        }
//
//        return inner
//    }
//
//    private static func firstOutboundType(from rawJson: String) -> String {
//        guard
//            let data = rawJson.data(using: .utf8),
//            let obj = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any],
//            let outbounds = obj["outbounds"] as? [[String: Any]],
//            let first = outbounds.first,
//            let type = first["type"] as? String
//        else {
//            return "null"
//        }
//        return type
//    }


    struct DashboardView0: View {
        let coordinator: DashboardViewModel

        @EnvironmentObject private var environments: ExtensionEnvironments

        var body: some View {
            if ApplicationLibrary.inPreview {
                ActiveDashboardView(coordinator: coordinator)
            } else if environments.extensionProfileLoading {
                ProgressView()
            } else if let profile = environments.extensionProfile {
                DashboardView1(coordinator: coordinator).environmentObject(profile)
            } else {
                FormView {
                    InstallProfileButton {
                        await environments.reload()
                    }
                }
            }
        }
    }

    struct DashboardView1: View {
        let coordinator: DashboardViewModel
        @Environment(\.openURL) var openURL
        @EnvironmentObject private var environments: ExtensionEnvironments
        @EnvironmentObject private var profile: ExtensionProfile
//        @State private var alert: Alert?
        @State private var notStarted = false

        var body: some View {
            ActiveDashboardView(coordinator: coordinator)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    StartStopButton()
                }
            }
//            .alertBinding($alert)
            .onChangeCompat(of: profile.status) { newValue in
                if newValue == .connected {
                    notStarted = false
                }
                if newValue == .disconnecting || newValue == .connected {
                    Task {
                        await checkServiceError()
                        if newValue == .connected {
                            await checkDeprecatedNotes()
                        }
                    }
                } else if newValue == .connecting {
                    notStarted = true
                } else if newValue == .disconnected {
                    if #available(iOS 16.0, macOS 13.0, tvOS 17.0, *) {
                        if notStarted {
                            Task {
                                await coordinator.checkLastDisconnectError(profile: profile)
                            }
                        }
                    }
                }
            }
        }

        private nonisolated func checkDeprecatedNotes() async {
            do {
                let reports = try LibboxNewStandaloneCommandClient()!.getDeprecatedNotes()
                if reports.hasNext() {
                    await MainActor.run {
                        loopShowDeprecateNotes(reports)
                    }
                }
            } catch {
                await MainActor.run {
                //alert = Alert(error)
                }
            }
        }

        @MainActor
        private func loopShowDeprecateNotes(_ reports: any LibboxDeprecatedNoteIteratorProtocol) {
            if reports.hasNext() {
                let report = reports.next()!
//                alert = Alert(
//                    title: Text("Deprecated Warning"),
//                    message: Text(report.message()),
//                    primaryButton: .default(Text("Documentation")) {
//                        openURL(URL(string: report.migrationLink)!)
//                        Task.detached {
//                            try await Task.sleep(nanoseconds: 300 * MSEC_PER_SEC)
//                            await loopShowDeprecateNotes(reports)
//                        }
//                    },
//                    secondaryButton: .cancel(Text("Ok")) {
//                        Task.detached {
//                            try await Task.sleep(nanoseconds: 300 * MSEC_PER_SEC)
//                            await loopShowDeprecateNotes(reports)
//                        }
//                    }
//                )
            }
        }

        private nonisolated func checkServiceError() async {
            var error: NSError?
//          let message = LibboxReadServiceError(&error)
            if error != nil {
                return
            }
//            await MainActor.run {
//            alert = Alert(
//            title: Text("Service Error"), message: Text(message!.value))
//            }
        }

        @available(iOS 16.0, macOS 13.0, tvOS 17.0, *)
        nonisolated func checkLastDisconnectError(profile: ExtensionProfile) async {
            let connection = profile.connection
            if let error = try? await connection.fetchLastDisconnectError() {
//                let nsError = error as NSError

//                #if os(macOS)
//                if nsError.domain == "Library.FullDiskAccessPermissionRequired" {
//                    await MainActor.run {
//                        alert = AlertState(
//                            title: String(localized: "Full Disk Access permission is required"),
//                            message: String(localized: "Please grant the permission for **SFMExtension**, then we can continue."),
//                            primaryButton: .default(String(localized: "Authorize"), action: openFDASettings),
//                            secondaryButton: .cancel()
//                        )
//                    }
//                    return
//                }
//                #endif

//                await MainActor.run {
//                    alert = AlertState(
//                        title: String(localized: "Service Error"),
//                        message: nsError.localizedDescription
//                    )
//                }
            }
        }


        #if os(macOS)
            @ViewBuilder private var activeDashboardView: some View {
                ActiveDashboardView(coordinator: coordinator)
            }
        #endif
    }
}
