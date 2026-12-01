import XCTest
@testable import ZaprHost

final class AppConnectionTests: XCTestCase {
    private final class Inbox: @unchecked Sendable {
        private let lock = NSLock()
        private var messages: [[String: Any]] = []

        func post(_ message: [String: Any]) {
            lock.lock()
            messages.append(message)
            lock.unlock()
        }

        var kinds: [String] {
            lock.lock()
            defer { lock.unlock() }
            return messages.compactMap { $0["t"] as? String }
        }
    }

    /// Connects to the tool's port as a program on this Mac would.
    private func connect(to port: UInt16) throws -> Int32 {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard result == 0 else { throw ZaprError("could not connect to port \(port)") }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        return descriptor
    }

    private func send(_ text: String, on descriptor: Int32) {
        let bytes = Array((text + "\n").utf8)
        _ = Darwin.send(descriptor, bytes, bytes.count, 0)
    }

    private func wait(for condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(5)
        while Date() < end {
            if condition() { return true }
            usleep(10_000)
        }
        return condition()
    }

    func testAConnectionWithoutTheSessionNameIsClosed() throws {
        let inbox = Inbox()
        let connection = try AppConnection(session: "the-session", onMessage: { inbox.post($0) }, onDisconnect: {})

        let stranger = try connect(to: connection.port)
        defer { close(stranger) }
        send(#"{"t":"hello","session":"a-guess"}"#, on: stranger)
        send(#"{"t":"ready"}"#, on: stranger)
        // The tool closes it: the read returns the end of the connection, not a timeout.
        var byte: UInt8 = 0
        XCTAssertEqual(recv(stranger, &byte, 1, 0), 0)
        XCTAssertFalse(connection.isConnected)
        XCTAssertEqual(inbox.kinds, [])
    }

    func testAMessageBeforeTheHelloIsRefused() throws {
        let inbox = Inbox()
        let connection = try AppConnection(session: "the-session", onMessage: { inbox.post($0) }, onDisconnect: {})

        let stranger = try connect(to: connection.port)
        defer { close(stranger) }
        send(#"{"t":"ready"}"#, on: stranger)
        var byte: UInt8 = 0
        XCTAssertEqual(recv(stranger, &byte, 1, 0), 0)
        XCTAssertEqual(inbox.kinds, [])
    }

    func testTheAppIsAcceptedAndAStrangerDoesNotTakeItsPlace() throws {
        let inbox = Inbox()
        let connection = try AppConnection(session: "the-session", onMessage: { inbox.post($0) }, onDisconnect: {})

        let app = try connect(to: connection.port)
        defer { close(app) }
        send(#"{"t":"hello","session":"the-session"}"#, on: app)
        send(#"{"t":"ready"}"#, on: app)
        XCTAssertTrue(wait { inbox.kinds == ["hello", "ready"] })
        XCTAssertTrue(connection.isConnected)

        let stranger = try connect(to: connection.port)
        defer { close(stranger) }
        send(#"{"t":"result","id":1}"#, on: stranger)
        var byte: UInt8 = 0
        XCTAssertEqual(recv(stranger, &byte, 1, 0), 0)

        // The app is still the one the tool talks to.
        XCTAssertTrue(connection.send(["t": "patch"]))
        var buffer = [UInt8](repeating: 0, count: 64)
        let count = recv(app, &buffer, buffer.count, 0)
        XCTAssertEqual(String(decoding: buffer.prefix(max(count, 0)), as: UTF8.self), "{\"t\":\"patch\"}\n")
        XCTAssertEqual(inbox.kinds, ["hello", "ready"])
    }

    func testAnEmptySessionNameAcceptsNobody() {
        XCTAssertFalse(AppConnection.isHello(["t": "hello", "session": ""], session: ""))
        XCTAssertTrue(AppConnection.isHello(["t": "hello", "session": "s"], session: "s"))
        XCTAssertFalse(AppConnection.isHello(["t": "ready", "session": "s"], session: "s"))
    }
}
