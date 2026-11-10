import Foundation
import Libbox

final class TunnelCommandServerHandler: NSObject, LibboxCommandServerHandlerProtocol {

    func getSystemProxyStatus() throws -> LibboxSystemProxyStatus {
        let status = LibboxSystemProxyStatus()
        status.available = true
        status.enabled = false
        return status
    }

    func serviceReload() throws {}

    func serviceStop() throws {}

    func setSystemProxyEnabled(_ enabled: Bool) throws {}

    func writeDebugMessage(_ message: String?) {
        if let message {
            NSLog("libbox: %@", message)
        }
    }

    func connectSSHAgent(_ ret0_: UnsafeMutablePointer<Int32>?) throws {
        throw NSError(domain: "TunnelCommandServerHandler", code: -1, userInfo: [
            NSLocalizedDescriptionKey: "SSH agent is not supported",
        ])
    }

    func triggerNativeCrash() throws {}
}
