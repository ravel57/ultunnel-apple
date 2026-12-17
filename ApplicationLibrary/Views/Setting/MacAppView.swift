import Libbox
import Library
import SwiftUI

#if os(macOS)
    import AppKit
    import ServiceManagement
#endif

public struct AppView: View {
    private struct LanguageOption: Hashable {
        let code: String?
        let name: String
    }

    private static var supportedLanguages: [LanguageOption] {
        var options = [LanguageOption(code: nil, name: String(localized: "System Default"))]
        options.append(contentsOf: configuredLanguageCodes().map { code in
            let locale = Locale(identifier: code)
            let rawName = locale.localizedString(forIdentifier: code) ?? code
            let name = rawName.prefix(1).uppercased(with: locale) + rawName.dropFirst()
            return LanguageOption(code: code, name: name)
        })
        return options
    }

    @EnvironmentObject private var environments: ExtensionEnvironments
    @State private var isLoading = true
    @State private var selectedLanguage: String?
    @State private var connectOnLaunch = false
    #if os(iOS)
        @State private var autoRecoveryEnabled = true
    #endif
    @State private var autoBestServer = false
    @State private var eventNotifications = true
    @State private var subscriptionAutoUpdate = true
    @State private var subscriptionUpdateHours = 6
    @State private var subscriptionUpdatedAt: Int64 = 0
    @State private var coreVersion = ""

    #if os(macOS)
        @State private var startAtLogin = false
        @Environment(\.showMenuBarExtra) private var showMenuBarExtra
        @Environment(\.menuBarExtraSpeedMode) private var menuBarExtraSpeedMode
        @State private var menuBarExtraInBackground = false
        @State private var rootHelperRegistrationStatus: SMAppService.Status = .notRegistered
    #endif

    @State private var alert: AlertState?

    public init() {}
    public var body: some View {
        Group {
            if isLoading {
                ProgressView().onAppear {
                    Task {
                        await loadSettings()
                    }
                }
            } else {
                FormView {
                    #if os(macOS)
                        Section("Launch") {
                            FormToggle("Start At Login", "Launch the application when the system is logged in. If enabled at the same time as `Show in Menu Bar` and `Keep Menu Bar in Background`, the application interface will not be opened automatically.", $startAtLogin) { newValue in
                                updateLoginItems(newValue)
                            }

                            FormToggle(
                                "Connect to VPN on app launch",
                                "Turn VPN on as soon as the app is opened.",
                                $connectOnLaunch
                            ) { newValue in
                                await SharedPreferences.connectOnLaunch.set(newValue)
                            }
                        }

                        Section("Connection") {
                            FormToggle(
                                "Auto-select best server",
                                "Connect to the server with the best score from the last check (ping and speed) and switch to the next one if the current server stops responding. Manually selecting a server disables auto-select.",
                                $autoBestServer
                            ) { newValue in
                                await SharedPreferences.autoBestServer.set(newValue)
                            }

                            FormToggle(
                                "System notifications",
                                "Connection drops, recovery, and automatic server switching.",
                                $eventNotifications
                            ) { newValue in
                                await SharedPreferences.eventNotifications.set(newValue)
                                if newValue {
                                    await EventNotifier.requestPermissionIfNeeded()
                                }
                            }
                        }

                        Section("Subscription") {
                            FormToggle(
                                "Update server list in background",
                                LocalizedStringKey(subscriptionSubtitle),
                                $subscriptionAutoUpdate
                            ) { newValue in
                                await SharedPreferences.subscriptionAutoUpdate.set(newValue)
                            }

                            if subscriptionAutoUpdate {
                                Picker("Update interval", selection: $subscriptionUpdateHours) {
                                    ForEach(ProfileManager.subscriptionIntervals, id: \.self) { hours in
                                        Text(formatHours(hours)).tag(hours)
                                    }
                                }
                                .onChangeCompat(of: subscriptionUpdateHours) { newValue in
                                    Task {
                                        await SharedPreferences.subscriptionUpdateHours.set(newValue)
                                    }
                                }
                            }
                        }
                    #else
                        Section {
                            Toggle("Connect to VPN on app launch", isOn: $connectOnLaunch)
                                .onChangeCompat(of: connectOnLaunch) { newValue in
                                    Task {
                                        await SharedPreferences.connectOnLaunch.set(newValue)
                                    }
                                }
                        } header: {
                            Text("Launch")
                        } footer: {
                            Text("Turn VPN on as soon as the app is opened.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }

                        #if os(iOS)
                            Section {
                                Toggle("Automatically reconnect on disconnect", isOn: $autoRecoveryEnabled)
                                    .onChangeCompat(of: autoRecoveryEnabled) { newValue in
                                        Task {
                                            await SharedPreferences.markManualRecoveryAction()
                                            await SharedPreferences.autoRecoveryEnabled.set(newValue)
                                            await restartService()
                                        }
                                    }
                            } header: {
                                Text("Connection")
                            } footer: {
                                Text("If the VPN core stops or the server stops responding, the app will reconnect automatically.")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        #endif

                        Section {
                            Toggle("Auto-select best server", isOn: $autoBestServer)
                                .onChangeCompat(of: autoBestServer) { newValue in
                                    Task {
                                        await SharedPreferences.autoBestServer.set(newValue)
                                    }
                                }
                        } footer: {
                            Text("Connect to the server with the best score from the last check (ping and speed) and switch to the next one if the current server stops responding. Manually selecting a server disables auto-select.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }

                        Section {
                            Toggle("System notifications", isOn: $eventNotifications)
                                .onChangeCompat(of: eventNotifications) { newValue in
                                    Task {
                                        await SharedPreferences.eventNotifications.set(newValue)
                                        if newValue {
                                            await EventNotifier.requestPermissionIfNeeded()
                                        }
                                    }
                                }
                        } footer: {
                            Text("Connection drops, recovery, and automatic server switching.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }

                        Section {
                            Toggle("Update server list in background", isOn: $subscriptionAutoUpdate)
                                .onChangeCompat(of: subscriptionAutoUpdate) { newValue in
                                    Task {
                                        await SharedPreferences.subscriptionAutoUpdate.set(newValue)
                                        #if os(iOS) || os(tvOS)
                                            try? UIProfileUpdateTask.configure()
                                        #endif
                                    }
                                }

                            if subscriptionAutoUpdate {
                                Picker("Update interval", selection: $subscriptionUpdateHours) {
                                    ForEach(ProfileManager.subscriptionIntervals, id: \.self) { hours in
                                        Text(formatHours(hours)).tag(hours)
                                    }
                                }
                                .onChangeCompat(of: subscriptionUpdateHours) { newValue in
                                    Task {
                                        await SharedPreferences.subscriptionUpdateHours.set(newValue)
                                        #if os(iOS) || os(tvOS)
                                            try? UIProfileUpdateTask.configure()
                                        #endif
                                    }
                                }
                            }
                        } header: {
                            Text("Subscription")
                        } footer: {
                            Text(subscriptionSubtitle)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    #endif

                    Section("About") {
                        FormTextItem("App Version", Self.appVersion)
                        FormTextItem("Core Version", coreVersion)
                        Picker("Language", selection: $selectedLanguage) {
                            ForEach(Self.supportedLanguages, id: \.code) { language in
                                Text(language.name).tag(language.code)
                            }
                        }
                        .onChangeCompat(of: selectedLanguage) { newValue in
                            updateLanguage(newValue)
                        }
                    }

                    #if os(macOS)
                        Toggle("Show in Menu Bar", isOn: showMenuBarExtra)
                            .onChangeCompat(of: showMenuBarExtra.wrappedValue) { newValue in
                                Task {
                                    await SharedPreferences.showMenuBarExtra.set(newValue)
                                    if !newValue {
                                        menuBarExtraInBackground = false
                                    }
                                }
                            }

                        if showMenuBarExtra.wrappedValue {
                            Picker("Real-time Speed", selection: menuBarExtraSpeedMode) {
                                ForEach(MenuBarExtraSpeedMode.allCases, id: \.rawValue) { mode in
                                    Text(mode.name).tag(mode.rawValue)
                                }
                            }
                            .onChangeCompat(of: menuBarExtraSpeedMode.wrappedValue) { newValue in
                                Task {
                                    await SharedPreferences.menuBarExtraSpeedMode.set(newValue)
                                }
                            }

                            Toggle("Keep Menu Bar in Background", isOn: $menuBarExtraInBackground)
                                .onChangeCompat(of: menuBarExtraInBackground) { newValue in
                                    Task {
                                        await SharedPreferences.menuBarExtraInBackground.set(newValue)
                                    }
                                }
                        }

                        if Variant.useSystemExtension {
                            Section("System Extension") {
                                FormButton {
                                    Task {
                                        await updateSystemExtension()
                                    }
                                } label: {
                                    Label("Update", systemImage: "arrow.down.doc.fill")
                                }
                                FormButton(role: .destructive) {
                                    Task {
                                        await uninstallSystemExtension()
                                    }
                                } label: {
                                    Label("Uninstall", systemImage: "trash.fill").foregroundColor(.red)
                                }
                            }

                            Section {
                                if rootHelperRegistrationStatus == .enabled {
                                    FormButton {
                                        Task {
                                            do {
                                                try HelperServiceManager.unregisterRootHelper()
                                                try await Task.sleep(for: .seconds(1))
                                                try HelperServiceManager.registerRootHelper()
                                                refreshHelperStatus()
                                            } catch {
                                                alert = AlertState(action: "update helper service", error: error)
                                            }
                                        }
                                    } label: {
                                        Label("Update", systemImage: "arrow.down.doc.fill")
                                    }
                                    FormButton(role: .destructive) {
                                        performHelperAction(actionName: "uninstall helper service") {
                                            try HelperServiceManager.unregisterRootHelper()
                                        }
                                    } label: {
                                        Label("Uninstall", systemImage: "trash.fill").foregroundColor(.red)
                                    }
                                } else if rootHelperRegistrationStatus == .requiresApproval {
                                    FormButton {
                                        openHelperSettings()
                                    } label: {
                                        Label("Enable", systemImage: "switch.2")
                                    }
                                } else {
                                    FormButton {
                                        performHelperAction(actionName: "install helper service") {
                                            try HelperServiceManager.registerRootHelper()
                                        }
                                    } label: {
                                        Label("Install", systemImage: "square.and.arrow.down.fill")
                                    }
                                }
                            } header: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("Helper Service")
                                    Text("This helper service provides process lookup for `process_name` and `process_path` routing rules, and manages the working directory.")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .textCase(nil)
                                }
                            }
                        }
                    #endif
                }
            }
        }
        .alert($alert)
        .navigationTitle("App")
        #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    private static var appVersion: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
        if let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String, !build.isEmpty, build != short {
            return "\(short) (\(build))"
        }
        return short
    }

    private var subscriptionSubtitle: String {
        if subscriptionUpdatedAt > 0 {
            let date = Date(timeIntervalSince1970: TimeInterval(subscriptionUpdatedAt))
            let formatter = RelativeDateTimeFormatter()
            formatter.unitsStyle = .short
            return String(localized: "Updated \(formatter.localizedString(for: date, relativeTo: Date()))")
        }
        return String(localized: "If the subscription server is unavailable, the saved list is used.")
    }

    private func formatHours(_ hours: Int) -> String {
        String(localized: "Every \(hours) h")
    }

    #if os(iOS)
        private func restartService() async {
            guard let profile = environments.extensionProfile, profile.status.isConnected else {
                return
            }
            do {
                try await profile.restart()
            } catch {
                alert = AlertState(action: "restart service", error: error)
            }
        }
    #endif

    private func loadSettings() async {
        selectedLanguage = Self.currentLanguage()
        connectOnLaunch = await SharedPreferences.connectOnLaunch.get()
        #if os(iOS)
            autoRecoveryEnabled = await SharedPreferences.autoRecoveryEnabled.get()
        #endif
        autoBestServer = await SharedPreferences.autoBestServer.get()
        eventNotifications = await SharedPreferences.eventNotifications.get()
        subscriptionAutoUpdate = await SharedPreferences.subscriptionAutoUpdate.get()
        subscriptionUpdateHours = await SharedPreferences.subscriptionUpdateHours.get()
        subscriptionUpdatedAt = await SharedPreferences.subscriptionUpdatedAt.get()
        coreVersion = LibboxVersion()
        #if os(macOS)
            startAtLogin = SMAppService.mainApp.status == .enabled
            menuBarExtraInBackground = await SharedPreferences.menuBarExtraInBackground.get()
            if Variant.useSystemExtension {
                refreshHelperStatus()
            }
        #endif
        isLoading = false
    }

    private static func currentLanguage() -> String? {
        guard let languages = UserDefaults.standard.array(forKey: "AppleLanguages") as? [String],
              let first = languages.first
        else {
            return nil
        }
        let current = canonicalLanguageCode(first)
        for language in supportedLanguages {
            guard let code = language.code else {
                continue
            }
            if current == code || current.hasPrefix("\(code)-") || current.hasPrefix("\(code)_") {
                return code
            }
        }
        return nil
    }

    private func updateLanguage(_ language: String?) {
        if let language {
            UserDefaults.standard.set([Self.canonicalLanguageCode(language)], forKey: "AppleLanguages")
        } else {
            UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        }
        alert = AlertState(
            title: String(localized: "Restart Required"),
            message: String(localized: "Language will be changed after restarting the app.")
        )
    }

    private static func configuredLanguageCodes() -> [String] {
        let rawCodes: [String]
        if let configured = Bundle.main.object(forInfoDictionaryKey: "CFBundleLocalizations") as? [String],
           !configured.isEmpty
        {
            rawCodes = configured
        } else if let development = Bundle.main.developmentLocalization, !development.isEmpty {
            rawCodes = [development]
        } else {
            rawCodes = []
        }

        var seen = Set<String>()
        var codes: [String] = []
        for rawCode in rawCodes {
            let trimmed = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                continue
            }
            let canonical = canonicalLanguageCode(trimmed)
            guard !canonical.isEmpty, seen.insert(canonical).inserted else {
                continue
            }
            codes.append(canonical)
        }
        return codes
    }

    private static func canonicalLanguageCode(_ code: String) -> String {
        Locale.canonicalLanguageIdentifier(from: code)
    }

    #if os(macOS)

        private func updateLoginItems(_ startAtLogin: Bool) {
            do {
                if startAtLogin {
                    if SMAppService.mainApp.status == .enabled {
                        try? SMAppService.mainApp.unregister()
                    }

                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
            } catch {
                alert = AlertState(action: "update login items", error: error)
            }
        }

        private func updateSystemExtension() async {
            do {
                if let result = try await SystemExtension.install(forceUpdate: true) {
                    switch result {
                    case .completed:
                        alert = AlertState(
                            title: String(localized: "Update"),
                            message: String(localized: "System Extension updated.")
                        )
                    case .willCompleteAfterReboot:
                        alert = AlertState(
                            title: String(localized: "Update"),
                            message: String(localized: "Reboot required.")
                        )
                    }
                }
            } catch {
                alert = AlertState(action: "update system extension", error: error)
            }
        }

        private func uninstallSystemExtension() async {
            do {
                if let result = try await SystemExtension.uninstall() {
                    switch result {
                    case .completed:
                        alert = AlertState(
                            title: String(localized: "Uninstall"),
                            message: String(localized: "System Extension removed.")
                        )
                    case .willCompleteAfterReboot:
                        alert = AlertState(
                            title: String(localized: "Uninstall"),
                            message: String(localized: "Reboot required.")
                        )
                    }
                }
            } catch {
                alert = AlertState(action: "uninstall system extension", error: error)
            }
        }

        private func performHelperAction(actionName: String, _ action: () throws -> Void) {
            do {
                try action()
                refreshHelperStatus()
            } catch {
                alert = AlertState(action: actionName, error: error)
            }
        }

        private func refreshHelperStatus() {
            rootHelperRegistrationStatus = HelperServiceManager.rootHelperStatus
        }

        private func openHelperSettings() {
            if #available(macOS 13.0, *) {
                SMAppService.openSystemSettingsLoginItems()
                return
            }
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.users?LoginItems"),
               NSWorkspace.shared.open(url)
            {
                return
            }
            NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/System Preferences.app"))
        }

    #endif
}
