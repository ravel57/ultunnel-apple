import Library
import SwiftUI

@MainActor
final class SettingViewModel: BaseViewModel {

    override init() {
        super.init()
        isLoading = true
    }

    nonisolated func checkTaiwanFlagAvailability() async {
        let available: Bool
        if ApplicationLibrary.inPreview {
            available = true
        } else {
            available = !DeviceCensorship.isChinaDevice()
        }
        await MainActor.run {
            isLoading = false
        }
    }
}
