import Foundation
import Darwin

/// Shared by the async owner and blocking iperf workers.
final class MeasurementCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var cancelled: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func cancel() { lock.lock(); value = true; lock.unlock() }
}

private final class IperfCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int64 = 0
    func add(_ n: Int) { lock.lock(); value += Int64(n); lock.unlock() }
    var bytes: Int64 { lock.lock(); defer { lock.unlock() }; return value }
}

private final class IperfSocket: @unchecked Sendable {
    private(set) var fd: Int32
    let cancellation: MeasurementCancellation
    let deadline: TimeInterval
    init(port: Int32, host: String, targetPort: UInt16, cancellation: MeasurementCancellation, deadline: TimeInterval) throws {
        self.cancellation = cancellation
        self.deadline = deadline
        fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw IperfClient.error(String(localized: "Failed to open socket")) }
        var noSignal: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        do {
            guard result == 0 || errno == EINPROGRESS else { throw IperfClient.error(String(localized: "Local proxy unavailable")) }
            try wait(Int16(POLLOUT))
            var socketError: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &length)
            guard socketError == 0 else { throw IperfClient.error(String(localized: "Local proxy unavailable")) }
            let authority = host.contains(":") ? "[\(host)]:\(targetPort)" : "\(host):\(targetPort)"
            try write(Data("CONNECT \(authority) HTTP/1.1\r\nHost: \(authority)\r\n\r\n".utf8))
            var header = Data()
            while !header.suffix(4).elementsEqual([13,10,13,10]), header.count < 8192 { header.append(try read(1)) }
            let response = String(decoding: header, as: UTF8.self)
            guard response.hasPrefix("HTTP/1.1 200") || response.hasPrefix("HTTP/1.0 200") else { throw IperfClient.error(String(localized: "Failed to connect to iperf3 session")) }
        } catch { Darwin.close(fd); fd = -1; throw error }
    }
    deinit { if fd >= 0 { Darwin.close(fd) } }
    func shutdown() { Darwin.shutdown(fd, SHUT_RDWR) }
    private func wait(_ events: Int16) throws {
        while true {
            guard !cancellation.cancelled else { throw CancellationError() }
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw IperfClient.error(String(localized: "iperf3 timeout")) }
            var descriptor = pollfd(fd: fd, events: events, revents: 0)
            let result = poll(&descriptor, 1, 200)
            if result > 0 { return }
            if result < 0 && errno != EINTR { throw IperfClient.error(String(localized: "iperf3 socket error")) }
        }
    }
    func read(_ count: Int) throws -> Data {
        var data = Data(count: count)
        var offset = 0
        while offset < count {
            try wait(Int16(POLLIN))
            let size = data.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress!.advanced(by: offset), count - offset, 0) }
            if size < 0 && [EAGAIN, EINTR].contains(errno) { continue }
            guard size > 0 else { throw IperfClient.error(String(localized: "iperf3 closed connection")) }
            offset += size
        }
        return data
    }
    func readBlock(_ buffer: inout [UInt8]) throws -> Int {
        try wait(Int16(POLLIN))
        let size = Darwin.recv(fd, &buffer, buffer.count, 0)
        if size < 0 && [EAGAIN, EINTR].contains(errno) { return 0 }
        guard size > 0 else { throw IperfClient.error(String(localized: "Stream ended")) }
        return size
    }
    func write(_ data: Data) throws {
        var offset = 0
        while offset < data.count {
            try wait(Int16(POLLOUT))
            let size = data.withUnsafeBytes { Darwin.send(fd, $0.baseAddress!.advanced(by: offset), data.count - offset, 0) }
            if size < 0 && [EAGAIN, EINTR].contains(errno) { continue }
            guard size > 0 else { throw IperfClient.error(String(localized: "Failed to send iperf3 data")) }
            offset += size
        }
    }
    func writeJSON(_ object: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: object)
        var size = UInt32(data.count).bigEndian
        try write(withUnsafeBytes(of: &size) { Data($0) })
        try write(data)
    }
    func readJSON() throws -> [String: Any] {
        let size = try read(4).reduce(0) { $0 * 256 + Int($1) }
        guard size > 0 && size <= 1_048_576 else { throw IperfClient.error(String(localized: "Invalid iperf3 response")) }
        guard let object = try JSONSerialization.jsonObject(with: read(size)) as? [String: Any] else { throw IperfClient.error(String(localized: "Invalid iperf3 JSON")) }
        return object
    }
}

/// TCP measurements using a server-provided iperf3 session.
enum IperfClient {
    static func error(_ message: String) -> NSError { NSError(domain: "Iperf", code: -1, userInfo: [NSLocalizedDescriptionKey: message]) }

    static func run(port: Int32, host: String, targetPort: UInt16, expiresAt: TimeInterval, reverse: Bool, cancellation: MeasurementCancellation,
                    duration: Int = 4, streamCount: Int = 4,
                    progress: @escaping @Sendable (Double) -> Void) throws -> Double {
        let deadline = min(expiresAt, ProcessInfo.processInfo.systemUptime + 20)
        let control = try IperfSocket(port: port, host: host, targetPort: targetPort, cancellation: cancellation, deadline: deadline)
        let cookie = Data((UUID().uuidString.replacingOccurrences(of: "-", with: "") + "aaaa").utf8) + Data([0])
        try control.write(cookie)
        let stop = MeasurementCancellation()
        let workers = DispatchGroup()
        var sockets: [IperfSocket] = []
        let counters = (0..<streamCount).map { _ in IperfCounter() }
        var elapsed = 0.0
        var bytes: Int64 = 0
        var server: [String: Any] = [:]
        defer {
            stop.cancel()
            sockets.forEach { $0.shutdown() }
            workers.wait()
        }
        while true {
            let state = Int8(bitPattern: try control.read(1)[0])
            switch state {
            case 9:
                var parameters: [String: Any] = ["tcp": true, "omit": 0, "time": duration, "num": 0, "blockcount": 0,
                    "parallel": streamCount, "len": 131072, "pacing_timer": 1000, "client_version": "3.17.1"]
                if reverse { parameters["reverse"] = true }
                try control.writeJSON(parameters)
            case 10:
                for _ in 0..<streamCount {
                    let socket = try IperfSocket(port: port, host: host, targetPort: targetPort, cancellation: cancellation, deadline: deadline)
                    try socket.write(cookie)
                    sockets.append(socket)
                }
            case 2:
                guard sockets.count == streamCount else { throw error(String(localized: "iperf3: no data streams")) }
                let start = ProcessInfo.processInfo.systemUptime
                for (socket, counter) in zip(sockets, counters) {
                    workers.enter()
                    DispatchQueue.global(qos: .userInitiated).async {
                        defer { workers.leave() }
                        var buffer = [UInt8](repeating: 0x5a, count: 131072)
                        do {
                            while !cancellation.cancelled {
                                if reverse {
                                    let size = try socket.readBlock(&buffer)
                                    if !stop.cancelled { counter.add(size) }
                                } else {
                                    if stop.cancelled { break }
                                    try socket.write(Data(buffer))
                                    if !stop.cancelled { counter.add(buffer.count) }
                                }
                            }
                        } catch { /* Closed by the server or the owner. */ }
                    }
                }
                var last: Int64 = 0
                var tick = start
                while ProcessInfo.processInfo.systemUptime - start < Double(duration) {
                    Thread.sleep(forTimeInterval: 0.25)
                    guard !cancellation.cancelled else { throw CancellationError() }
                    guard ProcessInfo.processInfo.systemUptime < deadline else { throw error(String(localized: "iperf3 session expired")) }
                    let now = ProcessInfo.processInfo.systemUptime
                    let total = counters.reduce(Int64(0)) { $0 + $1.bytes }
                    progress(Double(total - last) * 8 / (now - tick) / 1e6)
                    tick = now; last = total
                }
                bytes = counters.reduce(0) { $0 + $1.bytes }
                elapsed = ProcessInfo.processInfo.systemUptime - start
                stop.cancel()
                try control.write(Data([4]))
            case 13:
                let streams: [[String: Any]] = counters.enumerated().map { index, counter in
                    ["id": index == 0 ? 1 : index + 2, "bytes": counter.bytes, "retransmits": -1,
                     "jitter": 0, "errors": 0, "omitted_errors": 0, "packets": 0, "omitted_packets": 0,
                     "start_time": 0, "end_time": elapsed]
                }
                try control.writeJSON(["cpu_util_total": 0, "cpu_util_user": 0, "cpu_util_system": 0,
                    "sender_has_retransmits": reverse ? -1 : 0, "streams": streams])
                server = try control.readJSON()
            case 14:
                try? control.write(Data([16]))
                guard elapsed > 0, bytes > 0 else { throw error(String(localized: "iperf3: no data received")) }
                if !reverse, let streams = server["streams"] as? [[String: Any]] {
                    let received = streams.reduce(0.0) { $0 + (($1["bytes"] as? NSNumber)?.doubleValue ?? 0) }
                    let seconds = streams.compactMap { ($0["end_time"] as? NSNumber)?.doubleValue }.max() ?? 0
                    if received > 0, seconds > 0 { return received * 8 / seconds / 1e6 }
                }
                return Double(bytes) * 8 / elapsed / 1e6
            case -1: throw error(String(localized: "iperf3: server is busy"))
            case -2, 11: throw error(String(localized: "iperf3: server aborted test"))
            default: break
            }
        }
    }
}

struct IperfSession: Decodable, Sendable {
    let host: String
    let port: UInt16
    let expiresInSeconds: UInt32

    static func decode(_ data: Data) throws -> IperfSession {
        let value: IperfSession
        do { value = try JSONDecoder().decode(IperfSession.self, from: data) }
        catch { throw IperfClient.error(String(localized: "Invalid iperf3 session API response")) }
        guard !value.host.isEmpty, !value.host.contains(where: { $0.isWhitespace || "/?#@[]".contains($0) }),
              value.port > 0, value.expiresInSeconds > 0 else {
            throw IperfClient.error(String(localized: "Invalid iperf3 session API response"))
        }
        return value
    }
}
