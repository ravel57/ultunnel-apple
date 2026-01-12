import Foundation
import NetworkExtension
import Libbox

final class IOSPlatformInterface: NSObject, LibboxPlatformInterfaceProtocol {

    func autoDetectControl(_ fd: Int32) throws {}

    func clearDNSCache() {}

    func closeDefaultInterfaceMonitor(
    _ listener: (any LibboxInterfaceUpdateListenerProtocol)?
    ) throws {}

    func findConnectionOwner(
    _ ipProtocol: Int32,
    sourceAddress: String?,
    sourcePort: Int32,
    destinationAddress: String?,
    destinationPort: Int32,
    ret0_: UnsafeMutablePointer<Int32>?
    ) throws {}

    func getInterfaces() throws -> any LibboxNetworkInterfaceIteratorProtocol {
        throw NSError(domain: "IOSPlatformInterface", code: -1)
    }

    func includeAllNetworks() -> Bool { true }

    func localDNSTransport() -> (any LibboxLocalDNSTransportProtocol)? {
        nil
    }

    func openTun(
    _ options: (any LibboxTunOptionsProtocol)?,
    ret0_: UnsafeMutablePointer<Int32>?
    ) throws {}

    func packageName(byUid uid: Int32, error: NSErrorPointer) -> String {
        ""
    }

    func readWIFIState() -> LibboxWIFIState? { nil }

    func send(_ notification: LibboxNotification?) throws {}

    func startDefaultInterfaceMonitor(
    _ listener: (any LibboxInterfaceUpdateListenerProtocol)?
    ) throws {}

    func systemCertificates() -> (any LibboxStringIteratorProtocol)? {
        nil
    }

    func uid(
    byPackageName packageName: String?,
    ret0_: UnsafeMutablePointer<Int32>?
    ) throws {}

    func underNetworkExtension() -> Bool { true }

    func usePlatformAutoDetectControl() -> Bool { false }

    func useProcFS() -> Bool { false }
}
