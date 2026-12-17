import Library
import SwiftUI

struct ProfileCheckHeader: View {
    @EnvironmentObject private var environments: ExtensionEnvironments
    let profileList: [ProfilePreview]

    var body: some View {
        Inner(checker: environments.profileChecker, profileList: profileList, extensionProfile: environments.extensionProfile)
    }

    private struct Inner: View {
        @ObservedObject var checker: ProfileChecker
        let profileList: [ProfilePreview]
        let extensionProfile: ExtensionProfile?
        @State private var showSpeedMenu = false
        @State private var selectedServers: Set<String> = []

        private struct ServerGroup: Identifiable {
            let name: String
            let profileIDs: [Int64]
            var id: String { name }
        }

        private var serverGroups: [ServerGroup] {
            var order: [String] = []
            var byServer: [String: [Int64]] = [:]
            for profile in profileList {
                let server = Self.serverName(from: profile.name)
                if byServer[server] == nil {
                    order.append(server)
                }
                byServer[server, default: []].append(profile.id)
            }
            return order.map { ServerGroup(name: $0, profileIDs: byServer[$0] ?? []) }
        }

        private static func serverName(from profileName: String) -> String {
            if let idx = profileName.lastIndex(of: "-"), idx > profileName.startIndex {
                return String(profileName[..<idx])
            }
            return profileName
        }

        var body: some View {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) {
                    Button("Ping") { checker.start(profiles: profileList, extensionProfile: extensionProfile, full: false) }
                        .disabled(checker.checking || profileList.isEmpty)
                    Button("Ping and speed") {
                        selectedServers = []
                        showSpeedMenu = true
                    }
                    .disabled(checker.checking || profileList.isEmpty)
                    .popover(isPresented: $showSpeedMenu) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Select servers to test")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Divider()
                            ScrollView {
                                VStack(alignment: .leading, spacing: 6) {
                                    ForEach(serverGroups) { group in
                                        let checked = selectedServers.contains(group.name)
                                        Button {
                                            if checked {
                                                selectedServers.remove(group.name)
                                            } else {
                                                selectedServers.insert(group.name)
                                            }
                                        } label: {
                                            HStack(spacing: 8) {
                                                Image(systemName: checked ? "checkmark.square.fill" : "square")
                                                    .foregroundStyle(checked ? Color.accentColor : Color.secondary)
                                                Text(group.name)
                                                    .foregroundStyle(.primary)
                                                    .lineLimit(1)
                                                Spacer()
                                            }
                                            .contentShape(Rectangle())
                                            .padding(.vertical, 3)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                            .frame(maxHeight: 240)
                            Divider()
                            Button {
                                let chosen = Set(
                                    serverGroups
                                        .filter { selectedServers.contains($0.name) }
                                        .flatMap(\.profileIDs)
                                )
                                showSpeedMenu = false
                                checker.start(profiles: profileList, extensionProfile: extensionProfile, full: true, selectedIDs: chosen)
                            } label: {
                                Text("Start speed test")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(selectedServers.isEmpty || checker.checking)
                        }
                        .padding(12)
                        .frame(minWidth: 240, idealWidth: 260)
                    }
                    Spacer()
                    if checker.checking {
                        ProgressView().controlSize(.small)
                        Button("Stop") { checker.cancel() }
                    }
                }
                if !checker.results.isEmpty {
                    Text("Working: \(checker.successCount) of \(checker.results.count)")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let error = checker.restorationError {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
    }
}

struct ProfileCheckStatusLine: View {
    @EnvironmentObject private var environments: ExtensionEnvironments
    let profileID: Int64
    let profileName: String

    var body: some View {
        Inner(checker: environments.profileChecker, profileID: profileID, profileName: profileName)
    }

    private struct Inner: View {
        @ObservedObject var checker: ProfileChecker
        let profileID: Int64
        let profileName: String

        var body: some View {
            VStack(alignment: .leading, spacing: 3) {
                if let phase = checker.phases[profileID] {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text(phase)
                    }
                } else if checker.checking, case .checking = checker.results[profileID] {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("Preparing…")
                    }
                }
                if let item = checker.measurements[profileName] {
                    if item.failed {
                        Text(item.error ?? String(localized: "Server unavailable")).foregroundStyle(.red)
                    } else {
                        Text(summary(item)).foregroundStyle(.secondary)
                        if let error = item.speedError {
                            Text(error).foregroundStyle(.secondary)
                        }
                    }
                } else if case let .failed(message) = checker.results[profileID] {
                    Text(message).foregroundStyle(.red)
                }
            }
            .font(.caption)
            .fixedSize(horizontal: false, vertical: true)
        }

        private func countryFlag(_ code: String) -> String? {
            let letters = Array(code.uppercased().unicodeScalars)
            guard letters.count == 2, letters.allSatisfy({ (65...90).contains($0.value) }) else { return nil }
            return String(String.UnicodeScalarView(letters.compactMap { UnicodeScalar(0x1F1E6 + $0.value - 65) }))
        }

        private func summary(_ item: ServerMeasurement) -> String {
            var parts: [String] = []
            if let country = item.country, let flag = countryFlag(country) { parts.append(flag) }
            if let ip = item.ip { parts.append(ip) }
            if let ping = item.pingMs { parts.append(String(localized: "\(ping) ms")) }
            if let speed = item.downloadMbps { parts.append(String(format: String(localized: "↓ %.1f Mbps"), speed)) }
            if let speed = item.uploadMbps { parts.append(String(format: String(localized: "↑ %.1f Mbps"), speed)) }
            return parts.joined(separator: " · ")
        }
    }
}
