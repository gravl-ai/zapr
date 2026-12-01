import Foundation

/// The tool's end of the connection to zapr's runtime inside the app.
///
/// The tool listens on a loopback port, and the runtime connects when the app starts. Each
/// message is one line of JSON.
///
/// Any program on this Mac can connect to a loopback port. So a connection counts as the app
/// only after its first message, which must carry the name of this session. The tool gives
/// that name to the app it starts and to nothing else.
final class AppConnection: @unchecked Sendable {
    let port: UInt16
    private let listener: Int32
    private var client: Int32 = -1
    /// Connections that have not said the session's name yet.
    private var strangers: Set<Int32> = []
    private let session: String
    private let lock = NSLock()
    private let onMessage: @Sendable ([String: Any]) -> Void
    private let onDisconnect: @Sendable () -> Void

    init(session: String, onMessage: @escaping @Sendable ([String: Any]) -> Void, onDisconnect: @escaping @Sendable () -> Void) throws {
        self.session = session
        self.onMessage = onMessage
        self.onDisconnect = onDisconnect
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw ZaprError("could not open a socket") }
        var yes: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(descriptor, 4) == 0 else { throw ZaprError("could not listen on a local port") }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        listener = descriptor
        port = UInt16(bigEndian: actual.sin_port)
        let thread = Thread { [self] in acceptLoop() }
        thread.name = "dev.zapr.accept"
        thread.start()
    }

    var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return client >= 0
    }

    /// Drops the current client. Its "disconnected" callback is not delivered.
    func disconnect() {
        lock.lock()
        let old = client
        client = -1
        lock.unlock()
        if old >= 0 { close(old) }
    }

    @discardableResult
    func send(_ message: [String: Any]) -> Bool {
        guard var data = try? JSONSerialization.data(withJSONObject: message) else { return false }
        data.append(0x0a)
        lock.lock()
        let descriptor = client
        lock.unlock()
        guard descriptor >= 0 else { return false }
        return data.withUnsafeBytes { buffer -> Bool in
            var sent = 0
            while sent < buffer.count {
                let count = Darwin.send(descriptor, buffer.baseAddress! + sent, buffer.count - sent, 0)
                if count <= 0 { return false }
                sent += count
            }
            return true
        }
    }

    private func acceptLoop() {
        while true {
            let descriptor = accept(listener, nil, nil)
            guard descriptor >= 0 else {
                if errno == EINTR { continue }
                return
            }
            var yes: Int32 = 1
            setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(descriptor, IPPROTO_TCP, TCP_NODELAY, &yes, socklen_t(MemoryLayout<Int32>.size))
            lock.lock()
            strangers.insert(descriptor)
            lock.unlock()
            let thread = Thread { [self] in readLoop(descriptor) }
            thread.name = "dev.zapr.read"
            thread.start()
        }
    }

    private func readLoop(_ descriptor: Int32) {
        let reader = LineReader { [self] line in receive(line, from: descriptor) }
        var chunk = [UInt8](repeating: 0, count: 65536)
        var received = 0
        while true {
            let count = recv(descriptor, &chunk, chunk.count, 0)
            if count <= 0 { break }
            received += count
            // The app's first message is a few hundred bytes. A stranger gets no more room.
            if received > Self.strangerLimit, isStranger(descriptor) { break }
            reader.append(Data(chunk[0..<count]))
        }
        lock.lock()
        let wasCurrent = client == descriptor
        if wasCurrent { client = -1 }
        let wasStranger = strangers.remove(descriptor) != nil
        lock.unlock()
        // A connection that a newer launch replaced was closed when that happened.
        if wasCurrent || wasStranger { close(descriptor) }
        if wasCurrent { onDisconnect() }
    }

    private static let strangerLimit = 65536

    private func isStranger(_ descriptor: Int32) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return strangers.contains(descriptor)
    }

    private func receive(_ line: String, from descriptor: Int32) {
        guard let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { return }
        if isStranger(descriptor) {
            guard Self.isHello(json, session: session) else {
                // The read loop sees the end of the connection and closes it.
                shutdown(descriptor, SHUT_RDWR)
                return
            }
            // A new launch of the app replaces the connection of the launch before it.
            lock.lock()
            strangers.remove(descriptor)
            let old = client
            client = descriptor
            lock.unlock()
            if old >= 0 { close(old) }
        }
        lock.lock()
        let isCurrent = client == descriptor
        lock.unlock()
        if isCurrent { onMessage(json) }
    }

    /// Whether `message` is the first message of the app that this session started.
    static func isHello(_ message: [String: Any], session: String) -> Bool {
        message["t"] as? String == "hello" && !session.isEmpty && message["session"] as? String == session
    }
}
