import ApplicationLibrary
import Libbox
import Library
import NetworkExtension
import SwiftUI

struct MainView: View {
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var environments: ExtensionEnvironments

    @AppStorage(AppAppearance.storageKey) private var appearance = AppAppearance.system
    @AppStorage("accessKey") private var accessKey: String = ""
    @State private var selection = NavigationPage.dashboard
    @State private var importProfile: LibboxProfileContent?
    @State private var importRemoteProfile: LibboxImportRemoteProfile?
    @State private var alert: AlertState?
    @State private var showGroups = false
    @State private var showConnections = false
    @State private var buttonState = ButtonVisibilityState()
    @State private var didAttemptLaunchConnect = false

//    private let profileEditor: (Binding<String>, Bool) -> AnyView = { text, isEditable in
//        AnyView(ProfileEditorWrapperView(text: text, isEditable: isEditable))
//    }

    private var shouldShowBottomAccessory: Bool {
        guard !environments.extensionProfileLoading else {
            return false
        }
        guard !environments.emptyProfiles else {
            return false
        }
        guard environments.extensionProfile != nil else {
            return false
        }
        return true
    }

    @ViewBuilder
    private var tabViewContent: some View {
        tabView(showsBottomAccessory: shouldShowBottomAccessory)
    }

    var body: some View {
        mainBody.preferredColorScheme(Variant.screenshotMode ? .dark : appearance.colorScheme)
    }

    private var baseTabView: some View {
        tabView(showsBottomAccessory: false)
    }

    private var legacyTabView: some View {
        tabView(showsBottomAccessory: shouldShowBottomAccessory)
    }

    private func tabView(showsBottomAccessory: Bool) -> some View {
        TabView(selection: $selection) {
            ForEach(NavigationPage.allCases, id: \.self) { page in
                NavigationStackCompat {
                    tabContent(for: page, showsBottomAccessory: showsBottomAccessory)
                }
                .tag(page)
                .tabItem { page.label }
            }
        }
    }

    @ViewBuilder
    private func tabContent(for page: NavigationPage, showsBottomAccessory: Bool) -> some View {
        if showsBottomAccessory && page != .settings {
            let content = page.contentView
                .navigationTitle(page.title)
                .tabViewBottomAccessoryCompat {
                    bottomAccessoryContent
                }
//            if page == .logs {
//                tabBarBackgroundIfAvailable(
//                    content
//                        .navigationBarTitleDisplayMode(.inline)
//                )
//            } else {
                tabBarBackgroundIfAvailable(content)
//            }
        } else {
            let content = page.contentView
                .navigationTitle(page.title)
//            if page == .logs {
//                content
//                    .navigationBarTitleDisplayMode(.inline)
//            } else {
                content
//            }
        }
    }

    private func tabBarBackgroundIfAvailable(_ content: some View) -> some View {
        content
    }

    private var bottomAccessoryContent: some View {
        ZStack(alignment: .bottom) {
            StartStopButton(showsRuntimeDuration: false)
                .buttonStyle(VPNButtonStyle())

            HStack(alignment: .bottom) {
                if let profile = environments.extensionProfile, profile.status.isConnectedStrict {
                    RuntimeDurationText(profile: profile)
                }
                Spacer(minLength: 0)
                NavigationButtonsView(
                    showGroupsButton: buttonState.showGroupsButton,
                    showConnectionsButton: buttonState.showConnectionsButton,
                    groupsCount: buttonState.groupsCount,
                    connectionsCount: buttonState.connectionsCount,
                    onGroupsTap: { showGroups = true },
                    onConnectionsTap: { showConnections = true }
                )
            }
        }
        .frame(maxWidth: .infinity)
        .tint(.primary)
    }

    private struct VPNButtonStyle: ButtonStyle {
        @Environment(\.isEnabled) private var isEnabled

        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .font(.system(size: 28, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 80, height: 80)
                .background(Color.accentColor.opacity(configuration.isPressed ? 0.36 : 0.22), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                .opacity(isEnabled ? 1 : 0.45)
        }
    }

    private var mainBody: some View {
        Group {
            let content = tabViewContent
            content
                .onAppear {
                    updateButtonVisibility()
                }
                .onReceive(environments.commandClient.$groups) { _ in
                    Task { @MainActor in updateButtonVisibility() }
                }
                .onReceive(environments.commandClient.$connections) { _ in
                    Task { @MainActor in updateButtonVisibility() }
                }
                .onReceive(environments.commandClient.$hasAnyConnection) { _ in
                    Task { @MainActor in updateButtonVisibility() }
                }
                .onReceive(NotificationCenter.default.publisher(for: .NEVPNStatusDidChange)) { _ in
                    Task { @MainActor in updateButtonVisibility() }
                }
                .onReceive(environments.$extensionProfile) { _ in
                    Task { @MainActor in
                        updateButtonVisibility()
                        await attemptConnectOnLaunchIfNeeded()
                    }
                }
                .onReceive(environments.$emptyProfiles) { _ in
                    Task { @MainActor in
                        updateButtonVisibility()
                        await attemptConnectOnLaunchIfNeeded()
                    }
                }
                .sheet(isPresented: $showGroups) {
                    GroupsSheetContent()
                }
                .sheet(isPresented: $showConnections) {
                    ConnectionsSheetContent()
                }
        }
        .onAppear {
            if accessKey.isEmpty {
                selection = .settings
            }
            environments.postReload()
            Task {
                await refreshSubscriptionIfNeeded()
            }
        }
        .alert($alert)
        .globalChecks()
        .onChangeCompat(of: scenePhase) { newValue in
            if newValue == .active {
                environments.postReload()
                Task {
                    await refreshSubscriptionIfNeeded()
                }
            }
        }
        .environment(\.selection, $selection)
        .environment(\.importProfile, $importProfile)
        .environment(\.importRemoteProfile, $importRemoteProfile)
        .handlesExternalEvents(preferring: [], allowing: ["*"])
        .onOpenURL(perform: openURL)
    }

    private func updateButtonVisibility() {
        buttonState.update(
            profile: environments.extensionProfile,
            commandClient: environments.commandClient
        )
    }

    @MainActor
    private func attemptConnectOnLaunchIfNeeded() async {
        guard !didAttemptLaunchConnect,
              !environments.extensionProfileLoading,
              !environments.emptyProfiles,
              let profile = environments.extensionProfile
        else {
            return
        }
        didAttemptLaunchConnect = true
        guard await SharedPreferences.connectOnLaunch.get(),
              profile.status == .disconnected
        else {
            return
        }
        do {
            try await profile.start()
        } catch {
            alert = AlertState(action: "start service", error: error)
        }
    }

    private func refreshSubscriptionIfNeeded() async {
        let trimmed = accessKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if await ProfileManager.refreshSubscriptionIfNeeded(accessKey: trimmed) {
            await MainActor.run {
                environments.postReload()
                environments.profileUpdate.send()
            }
        }
    }

    private struct RuntimeDurationText: View {
        @ObservedObject var profile: ExtensionProfile
        @State private var currentTime = Date()
        private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

        var body: some View {
            Group {
                if let duration = runtimeDuration {
                    Text(duration)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .onReceive(timer) { _ in
                guard !Variant.screenshotMode else { return }
                currentTime = Date()
            }
        }

        private var runtimeDuration: String? {
            guard let connectedDate = profile.connectedDate else { return nil }
            let interval: TimeInterval = Variant.screenshotMode ? 3600 : currentTime.timeIntervalSince(connectedDate)
            guard interval >= 0 else { return nil }
            let hours = Int(interval) / 3600
            let minutes = Int(interval) / 60 % 60
            let seconds = Int(interval) % 60
            if hours > 0 {
                return String(format: "%d:%02d:%02d", hours, minutes, seconds)
            }
            return String(format: "%d:%02d", minutes, seconds)
        }
    }

    private func openURL(url: URL) {
        if url.host == "import-remote-profile" {
            var error: NSError?
            importRemoteProfile = LibboxParseRemoteProfileImportLink(url.absoluteString, &error)
            if let error {
                alert = AlertState(action: "parse remote profile import link", error: error)
            }
        } else if url.pathExtension == "bpf" {
            do {
                importProfile = try url.withSecurityScopedAccess {
                    try .from(Data(contentsOf: url))
                }
            } catch {
                alert = AlertState(action: "import profile from URL", error: error)
            }
        } else {
            alert = AlertState(errorMessage: String(localized: "Handled unknown URL \(url.absoluteString)"))
        }
    }
}
