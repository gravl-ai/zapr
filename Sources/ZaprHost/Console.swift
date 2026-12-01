import Foundation

/// What the tool prints, and the machine-readable copy of it for scripts and tests.
final class Console: @unchecked Sendable {
    private let lock = NSLock()
    private let colors: Bool
    private let events: FileHandle?
    let verbose: Bool

    init(verbose: Bool, eventsPath: String?) {
        self.verbose = verbose
        self.colors = isatty(STDOUT_FILENO) != 0 && ProcessInfo.processInfo.environment["NO_COLOR"] == nil
        if let eventsPath {
            FileManager.default.createFile(atPath: eventsPath, contents: nil)
            events = FileHandle(forWritingAtPath: eventsPath)
        } else {
            events = nil
        }
    }

    private func paint(_ text: String, _ code: String) -> String {
        colors ? "\u{1b}[\(code)m\(text)\u{1b}[0m" : text
    }

    private func write(_ text: String) {
        lock.lock()
        FileHandle.standardOutput.write(Data((text + "\n").utf8))
        lock.unlock()
    }

    /// A step of the tool's own work.
    func step(_ text: String) {
        write(paint("zapr", "35;1") + " " + text)
    }

    func detail(_ text: String) {
        write(paint("     " + text, "2"))
    }

    func success(_ text: String) {
        write(paint("zapr", "35;1") + " " + paint(text, "32"))
    }

    func warning(_ text: String) {
        write(paint("zapr", "35;1") + " " + paint(text, "33"))
    }

    func failure(_ text: String) {
        write(paint("zapr", "35;1") + " " + paint(text, "31"))
    }

    func debug(_ text: @autoclosure () -> String) {
        if verbose { detail(text()) }
    }

    /// A line the app wrote.
    func app(_ line: String) {
        write(line)
    }

    /// Text from another tool, such as compiler errors, shown as it is.
    func raw(_ text: String) {
        write(text)
    }

    /// Writes one JSON line to the events file, for scripts that follow a session.
    func event(_ name: String, _ fields: [String: Any] = [:]) {
        guard let events else { return }
        var object = fields
        object["event"] = name
        guard var data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
        data.append(0x0a)
        lock.lock()
        events.write(data)
        lock.unlock()
    }
}

/// Messages from the app, kept until the session asks for them.
final class Mailbox: @unchecked Sendable {
    private var messages: [[String: Any]] = []
    private let condition = NSCondition()

    func post(_ message: [String: Any]) {
        condition.lock()
        messages.append(message)
        condition.broadcast()
        condition.unlock()
    }

    func clear() {
        condition.lock()
        messages.removeAll()
        condition.unlock()
    }

    /// Waits for a message that `matches` and removes it. Returns nil when `timeout` seconds
    /// pass first, or when `cancelled` becomes true.
    func wait(timeout: Double, cancelled: () -> Bool = { false }, matching matches: ([String: Any]) -> Bool) -> [String: Any]? {
        let deadline = Date().addingTimeInterval(timeout)
        condition.lock()
        defer { condition.unlock() }
        while true {
            if let index = messages.firstIndex(where: matches) { return messages.remove(at: index) }
            if cancelled() || Date() >= deadline { return nil }
            condition.wait(until: min(deadline, Date().addingTimeInterval(0.1)))
        }
    }
}
