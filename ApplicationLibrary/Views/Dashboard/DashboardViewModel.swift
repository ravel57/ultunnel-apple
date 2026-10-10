import Foundation
import Libbox
import Library
import NetworkExtension
import os
import SwiftUI

#if os(macOS)
    import AppKit
#endif

private let logger = Logger(category: "DashboardViewModel")

public enum ProfileConfigCheckStatus: Equatable, Sendable {
    case checking
    case success(String)
    case failed(String)
}

@MainActor
public final class DashboardViewModel: BaseViewModel {
    @Published public var profileList: [ProfilePreview] = []
    @Published public var selectedProfileID: Int64 = 0
    @Published public var systemProxyAvailable = false
    @Published public var systemProxyEnabled = false

    @Published public var checkingProfiles = false
    @Published public var profileCheckResults: [Int64: ProfileConfigCheckStatus] = [:]

    #if os(macOS)
        @Published public var systemExtensionInstalled = true
    #endif

    private weak var environments: ExtensionEnvironments?

    public func setEnvironments(_ environments: ExtensionEnvironments) {
        self.environments = environments
    }

    override public init() {
        super.init()
        isLoading = true
    }

    public func reload() async {
        #if os(macOS)
            if Variant.useSystemExtension {
                let installed = await SystemExtension.isInstalled()
                systemExtensionInstalled = installed
                guard installed else {
                    isLoading = false
                    return
                }
            }
        #endif

        defer { isLoading = false }

        if Variant.screenshotMode {
            profileList = [
                ProfilePreview(Profile(id: 0, name: "profile local", type: .local, path: "")),
                ProfilePreview(Profile(id: 1, name: "profile remote", type: .remote, path: "", lastUpdated: Date(timeIntervalSince1970: 0))),
            ]
            systemProxyAvailable = true
            systemProxyEnabled = true
            selectedProfileID = 0
        } else {
            do {
                profileList = try await ProfileManager.list().map { ProfilePreview($0) }
                guard !profileList.isEmpty else {
                    environments?.emptyProfiles = true
                    return
                }

                selectedProfileID = await SharedPreferences.selectedProfileID.get()
                if !profileList.contains(where: { $0.id == selectedProfileID }) {
                    selectedProfileID = profileList[0].id
                    await SharedPreferences.selectedProfileID.set(selectedProfileID)
                }
            } catch {
                alert = AlertState(action: "load profile list", error: error)
                return
            }
        }
        environments?.emptyProfiles = profileList.isEmpty
    }

    public func reloadSystemProxy() async {
        do {
            let status = try LibboxNewStandaloneCommandClient()!.getSystemProxyStatus()
            systemProxyAvailable = status.available
            systemProxyEnabled = status.enabled
        } catch {
            logger.debug("reloadSystemProxy: \(error)")
        }
    }

    public func updateSelectedProfile() async {
        selectedProfileID = await SharedPreferences.selectedProfileID.get()
    }

    public func checkAllProfiles(profile extensionProfile: ExtensionProfile) async {
        guard !checkingProfiles else { return }
        checkingProfiles = true
        profileCheckResults = [:]
        let profilesToCheck = profileList
        let originalSelectedProfileID = await SharedPreferences.selectedProfileID.get()
        let shouldRestoreConnection = shouldRestoreTunnelAfterCheck(extensionProfile.status)

        for profile in profilesToCheck {
            profileCheckResults[profile.id] = .checking

            do {
                let ip = try await checkProfileThroughIpInfo(
                    profileID: profile.id,
                    extensionProfile: extensionProfile
                )

                profileCheckResults[profile.id] = .success("Работает, IP: \(ip)")
            } catch {
                let nsError = error as NSError
                profileCheckResults[profile.id] = .failed(nsError.localizedDescription)
            }

            try? await stopTunnelIfNeeded(extensionProfile)
        }
        await SharedPreferences.selectedProfileID.set(originalSelectedProfileID)
        selectedProfileID = originalSelectedProfileID

        if shouldRestoreConnection {
            do {
                try await extensionProfile.start()
                try await waitForTunnelStatus(
                    extensionProfile,
                    timeout: 30,
                    actionName: "восстановления VPN"
                ) { status in
                    status.isConnected
                }
            } catch {
                let nsError = error as NSError
                alert = AlertState(
                    title: String(localized: "VPN restore failed"),
                    message: nsError.localizedDescription
                )
            }
        } else {
            try? await stopTunnelIfNeeded(extensionProfile)
        }
        checkingProfiles = false
    }

    private func checkProfileThroughIpInfo(
    profileID: Int64,
    extensionProfile: ExtensionProfile
    ) async throws -> String {
        try await stopTunnelIfNeeded(extensionProfile)

        await SharedPreferences.selectedProfileID.set(profileID)
        selectedProfileID = profileID

        try await Task.sleep(nanoseconds: 300_000_000)

        try await extensionProfile.start()

        try await waitForTunnelStatus(
            extensionProfile,
            timeout: 30,
            actionName: "подключения VPN"
        ) { status in
            status.isConnected
        }

        // Даем sing-box внутри туннеля чуть-чуть времени поднять маршрутизацию/DNS.
        try await Task.sleep(nanoseconds: 1_500_000_000)

        return try await requestIpInfoIP()
    }

    private func requestIpInfoIP() async throws -> String {
        guard let url = URL(string: "https://ipinfo.io/ip") else {
            throw profileCheckError("Некорректный URL ipinfo.io/ip")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 12
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue("Ultunnel/ConfigCheck", forHTTPHeaderField: "User-Agent")

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 12
        configuration.timeoutIntervalForResource = 12
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData

        let session = URLSession(configuration: configuration)
        defer {
            session.finishTasksAndInvalidate()
        }

        do {
            let (data, response) = try await session.data(for: request)

            guard let httpResponse = response as? HTTPURLResponse else {
                throw profileCheckError("ipinfo.io/ip вернул неизвестный ответ")
            }

            guard (200...299).contains(httpResponse.statusCode) else {
                throw profileCheckError("ipinfo.io/ip вернул HTTP \(httpResponse.statusCode)")
            }

            guard let ip = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !ip.isEmpty
            else {
                throw profileCheckError("ipinfo.io/ip вернул пустой IP")
            }

            return ip
        } catch {
            let nsError = error as NSError

            if nsError.domain == "ProfileConfigCheck" {
                throw nsError
            }

            throw profileCheckError("Не удалось получить IP через конфиг: \(nsError.localizedDescription)")
        }
    }

    private func stopTunnelIfNeeded(_ extensionProfile: ExtensionProfile) async throws {
        if isTunnelStopped(extensionProfile.status) {
            return
        }

        try await extensionProfile.stop()

        try await waitForTunnelStatus(
            extensionProfile,
            timeout: 12,
            actionName: "остановки VPN"
        ) { status in
            self.isTunnelStopped(status)
        }
    }

    private func waitForTunnelStatus(
    _ extensionProfile: ExtensionProfile,
    timeout: TimeInterval,
    actionName: String,
    condition: @escaping (NEVPNStatus) -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)

        while Date() < deadline {
            if condition(extensionProfile.status) {
                return
            }

            try await Task.sleep(nanoseconds: 250_000_000)
        }

        throw profileCheckError("Таймаут \(actionName). Текущий статус: \(vpnStatusText(extensionProfile.status))")
    }

    private func shouldRestoreTunnelAfterCheck(_ status: NEVPNStatus) -> Bool {
        switch status {
        case .connected, .connecting, .reasserting:
            return true

        default:
            return false
        }
    }

    private func isTunnelStopped(_ status: NEVPNStatus) -> Bool {
        switch status {
        case .disconnected, .invalid:
            return true

        default:
            return false
        }
    }

    private func vpnStatusText(_ status: NEVPNStatus) -> String {
        switch status {
        case .invalid:
            return "invalid"

        case .disconnected:
            return "disconnected"

        case .connecting:
            return "connecting"

        case .connected:
            return "connected"

        case .reasserting:
            return "reasserting"

        case .disconnecting:
            return "disconnecting"

        @unknown default:
            return "unknown"
        }
    }

    private func profileCheckError(_ message: String) -> NSError {
        NSError(
            domain: "ProfileConfigCheck",
            code: -1,
            userInfo: [
                NSLocalizedDescriptionKey: message
            ]
        )
    }

}

@available(iOS 16.0, macOS 13.0, tvOS 17.0, *)
extension ExtensionProfile {
    public nonisolated func checkLastDisconnectError() async -> AlertState? {
        #if os(tvOS)
        return nil
        #else
        do {
            await fetchLastDisconnectError()
            return nil
        } catch {
            let nsError = error as NSError
            #if os(macOS)
                if nsError.domain == "Library.FullDiskAccessPermissionRequired" {
                    return AlertState(
                        title: String(localized: "Full Disk Access permission is required"),
                        message: String(localized: "Please grant the permission for **SFMExtension**, then we can continue."),
                        primaryButton: .default(String(localized: "Authorize"), action: Self.openFDASettings),
                        secondaryButton: .cancel()
                    )
                }
            #endif
            return AlertState(action: "fetch last disconnect error", error: nsError)
        }
        #endif
    }

    #if os(macOS)
        private static func openFDASettings() {
            if NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!) {
                return
            }
            if #available(macOS 13, *) {
                NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/System Settings.app"))
            } else {
                NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/System Preferences.app"))
            }
        }
    #endif
}
