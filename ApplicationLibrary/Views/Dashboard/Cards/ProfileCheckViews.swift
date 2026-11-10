import Library
import SwiftUI

/// Заголовок шторки выбора профиля: кнопка «Проверить» и сводка «Работают: X из Y».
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

        var body: some View {
            HStack(spacing: 10) {
                Button {
                    Task { await checker.check(profiles: profileList, extensionProfile: extensionProfile) }
                } label: {
                    Text("Проверить")
                }
                .disabled(checker.checking || profileList.isEmpty)

                if checker.checking {
                    ProgressView().controlSize(.small)
                    Text("Проверка...")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if !checker.results.isEmpty, !checker.checking {
                    Text("Работают: \(checker.successCount) из \(checker.results.count)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
    }
}

/// Строка статуса проверки под профилем.
struct ProfileCheckStatusLine: View {
    @EnvironmentObject private var environments: ExtensionEnvironments
    let profileID: Int64

    var body: some View {
        Inner(checker: environments.profileChecker, profileID: profileID)
    }

    private struct Inner: View {
        @ObservedObject var checker: ProfileChecker
        let profileID: Int64

        var body: some View {
            if let status = checker.results[profileID] {
                HStack(alignment: .top, spacing: 6) {
                    switch status {
                    case .checking:
                        ProgressView().controlSize(.mini)
                        Text("Проверяется").foregroundStyle(.secondary)
                    case let .success(message):
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        Text(message).foregroundStyle(.secondary)
                    case let .failed(message):
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
                        Text(message).foregroundStyle(.red)
                    }
                }
                .font(.caption)
                .lineLimit(3)
            }
        }
    }
}
