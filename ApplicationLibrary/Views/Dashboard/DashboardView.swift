import Libbox
import Library
import SwiftUI
import Foundation

@MainActor
public struct DashboardView: View {
    @EnvironmentObject private var environments: ExtensionEnvironments
    @StateObject private var coordinator = DashboardViewModel()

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
                    if !coordinator.systemExtensionInstalled {
                        FormView {
                            InstallSystemExtensionButton {
                                await coordinator.reload()
                            }
                        }
                    } else {
                        DashboardView0(coordinator: coordinator)
                    }
                }
                .onAppear {
                    Task { await coordinator.reload() }
                }
            } else {
                DashboardView0(coordinator: coordinator)
            }
            #else
            // Важно: refreshable должен висеть на ScrollView/List
            ScrollView {
                DashboardView0(coordinator: coordinator)
            }
            .refreshable {
                await reloadForSwipe()
            }
            #endif
        }
        #if os(macOS)
        .onChangeCompat(of: controlActiveState) { newValue in
            if newValue != .inactive {
                if Variant.useSystemExtension, !coordinator.isLoading {
                    Task { await coordinator.reload() }
                }
            }
        }
        #endif
    }

    struct DashboardView0: View {
        let coordinator: DashboardViewModel
        @EnvironmentObject private var environments: ExtensionEnvironments

        var body: some View {
            if ApplicationLibrary.inPreview {
                ActiveDashboardView(coordinator: coordinator)
            } else if environments.extensionProfileLoading {
                ProgressView()
            } else if let profile = environments.extensionProfile {
                ActiveDashboardView(coordinator: coordinator).environmentObject(profile)
            } else {
                FormView {
                    InstallProfileButton {
                        await environments.reload()
                    }
                }
            }
        }
    }

    #if !os(macOS)
    private nonisolated func reloadForSwipe() async {
        // 1) подтянуть профили/конфиги с сервера
        await ProfileManager.reload(accessKey: accessKey)
        // 2) обновить ExtensionEnvironments, чтобы UI реально перерисовался
        await environments.reload()
        // 3) если у вас есть ручной триггер обновления подписчиков (опционально)
        await MainActor.run {
            environments.profileUpdate.send()
        }
    }
    #endif
    private func importRemoteProfileSheet(for request: ImportRemoteProfileRequest) -> some View {
        NavigationSheet(title: "Import Profile", onDismiss: {
            environments.profileUpdate.send()
        }, content: {
            NewProfileView(.init(name: request.name, url: request.url))
                .environmentObject(environments)
        })
    }

    @ViewBuilder
    private var content: some View {
        #if os(macOS)
            if Variant.useSystemExtension, !coordinator.systemExtensionInstalled {
                FormView {
                    InstallSystemExtensionButton {
                        await coordinator.reload()
                    }
                }
            } else {
                mainContent
            }
        #else
            mainContent
        #endif
    }

    @ViewBuilder
    private var mainContent: some View {
        if environments.extensionProfileLoading {
            ProgressView()
        } else if let profile = environments.extensionProfile {
            activeDashboardView
                .environmentObject(profile)
                .onChangeCompat(of: profile.status) { status in
                    #if os(macOS)
                        if Variant.useSystemExtension, status == .connected {
                            UserServiceEndpointPublisher.shared.refreshEndpointRegistration()
                            UserServiceEndpointPublisher.shared.checkExtensionRequirements()
                        }
                    #endif
                }
        } else {
            FormView {
                InstallProfileButton {
                    await environments.reload()
                }
            }
        }
    }

    private var activeDashboardView: some View {
        ActiveDashboardView(coordinator: coordinator)
    }
}
