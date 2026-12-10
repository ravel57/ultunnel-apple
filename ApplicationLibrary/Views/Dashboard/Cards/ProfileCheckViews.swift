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

        var body: some View {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) {
                    Button("Пинг") { checker.start(profiles: profileList, extensionProfile: extensionProfile, full: false) }
                        .disabled(checker.checking || profileList.isEmpty)
                    Button("Пинг и скорость") { checker.start(profiles: profileList, extensionProfile: extensionProfile, full: true) }
                        .disabled(checker.checking || profileList.isEmpty)
                    Spacer()
                    if checker.checking {
                        ProgressView().controlSize(.small)
                        Button("Стоп") { checker.cancel() }
                    }
                }
                if !checker.results.isEmpty {
                    Text("Работают: \(checker.successCount) из \(checker.results.count)")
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
                        Text("Подготовка…")
                    }
                }
                if let item = checker.measurements[profileName] {
                    if item.failed {
                        Text(item.error ?? "Сервер недоступен").foregroundStyle(.red)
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
            if let ping = item.pingMs { parts.append("\(ping) мс") }
            if let speed = item.downloadMbps { parts.append(String(format: "↓ %.1f Мбит/с", speed)) }
            if let speed = item.uploadMbps { parts.append(String(format: "↑ %.1f Мбит/с", speed)) }
            return parts.joined(separator: " · ")
        }
    }
}
