import SwiftUI

@MainActor
public struct NavigationButtonsView: View {
    public let showGroupsButton: Bool
    public let showConnectionsButton: Bool
    public let groupsCount: Int
    public let connectionsCount: Int
    public let onGroupsTap: () -> Void
    public let onConnectionsTap: () -> Void

    public init(
        showGroupsButton: Bool,
        showConnectionsButton: Bool,
        groupsCount: Int,
        connectionsCount: Int,
        onGroupsTap: @escaping () -> Void,
        onConnectionsTap: @escaping () -> Void
    ) {
        self.showGroupsButton = showGroupsButton
        self.showConnectionsButton = showConnectionsButton
        self.groupsCount = groupsCount
        self.connectionsCount = connectionsCount
        self.onGroupsTap = onGroupsTap
        self.onConnectionsTap = onConnectionsTap
    }

    public var body: some View {
        #if os(tvOS)
            tvOSBody
        #else
            iOSBody
        #endif
    }

    #if os(tvOS)
        private var tvOSBody: some View {
            Group {
                if showConnectionsButton {
                    Button {
                        onConnectionsTap()
                    } label: {
                        Image(systemName: "list.bullet.rectangle.portrait.fill")
                    }
                }
                if showGroupsButton {
                    Button {
                        onGroupsTap()
                    } label: {
                        Image(systemName: "rectangle.3.group.fill")
                    }
                }
            }
        }
    #else
        private var iOSBody: some View {
            HStack(spacing: 10) {
                if showConnectionsButton {
                    Button {
                        onConnectionsTap()
                    } label: {
                        HStack(spacing: 4) {
                            Text(verbatim: "\(connectionsCount)")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                                .fixedSize()
                            Image(systemName: "list.bullet.rectangle.portrait.fill")
                                .foregroundStyle(.primary)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Connections")
                }
                if showGroupsButton {
                    Button {
                        onGroupsTap()
                    } label: {
                        HStack(spacing: 4) {
                            Text(verbatim: "\(groupsCount)")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                                .fixedSize()
                            Image(systemName: "rectangle.3.group.fill")
                                .foregroundStyle(.primary)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Groups")
                }
            }
        }
    #endif
}
