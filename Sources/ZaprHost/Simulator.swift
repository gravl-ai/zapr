import Foundation

public struct SimulatorDevice: Sendable {
    public var udid: String
    public var name: String
    public var isBooted: Bool
    /// The runtime's version as one number: 26.5 is 2605.
    public var version: Int
}

/// The few `simctl` commands zapr needs.
public enum Simulator {
    private static func simctl(_ arguments: [String]) throws -> ProcessResult {
        try Shell.run("/usr/bin/xcrun", ["simctl"] + arguments)
    }

    public static func iPhones() throws -> [SimulatorDevice] {
        let result = try simctl(["list", "devices", "available", "-j"])
        guard result.succeeded,
              let json = try JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any],
              let runtimes = json["devices"] as? [String: [[String: Any]]]
        else { throw ZaprError("could not list simulators: \(result.message)") }
        var devices: [SimulatorDevice] = []
        for (runtime, list) in runtimes where runtime.contains(".iOS-") {
            // "com.apple.CoreSimulator.SimRuntime.iOS-26-5"
            let numbers = runtime.components(separatedBy: "iOS-").last?.split(separator: "-").compactMap { Int($0) } ?? []
            let version = (numbers.first ?? 0) * 100 + (numbers.count > 1 ? numbers[1] : 0)
            for device in list {
                guard let udid = device["udid"] as? String, let name = device["name"] as? String else { continue }
                devices.append(SimulatorDevice(udid: udid, name: name, isBooted: device["state"] as? String == "Booted", version: version))
            }
        }
        return devices
    }

    /// The simulator named `wanted` (a name or a UDID), or else the booted iPhone, or else the
    /// newest iPhone.
    public static func pick(_ wanted: String?) throws -> SimulatorDevice {
        let devices = try iPhones()
        if let wanted {
            let matches = devices.filter { $0.udid == wanted || $0.name.lowercased() == wanted.lowercased() }
            guard let match = matches.max(by: { $0.version < $1.version }) else {
                let names = devices.map { "  \($0.name) (\($0.udid))" }.sorted().joined(separator: "\n")
                throw ZaprError("no simulator is named \"\(wanted)\". Available:\n\(names)")
            }
            return match
        }
        let phones = devices.filter { $0.name.hasPrefix("iPhone") }
        if let booted = phones.first(where: \.isBooted) ?? devices.first(where: \.isBooted) { return booted }
        guard let newest = phones.max(by: { ($0.version, $1.name) < ($1.version, $0.name) }) else {
            throw ZaprError("no iPhone simulator was found. Add one in Xcode > Window > Devices and Simulators.")
        }
        return newest
    }

    public static func boot(_ device: SimulatorDevice) throws {
        if !device.isBooted {
            let result = try simctl(["boot", device.udid])
            guard result.succeeded || result.stderr.contains("current state: Booted") else {
                throw ZaprError("could not boot \(device.name): \(result.message)")
            }
        }
        _ = try simctl(["bootstatus", device.udid])
    }

    public static func install(_ appPath: String, on udid: String) throws {
        let result = try simctl(["install", udid, appPath])
        guard result.succeeded else { throw ZaprError("could not install the app: \(result.message)") }
    }

    /// Where the installed app's bundle is on disk, or nil when the app is not installed.
    public static func installedBundle(_ bundleIdentifier: String, on udid: String) -> String? {
        guard let result = try? simctl(["get_app_container", udid, bundleIdentifier, "app"]), result.succeeded else { return nil }
        let path = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : path
    }

    public static func terminate(_ bundleIdentifier: String, on udid: String) {
        _ = try? simctl(["terminate", udid, bundleIdentifier])
    }

    /// Starts the app and keeps its console attached. `environment` is set in the app's process.
    ///
    /// - Parameters:
    ///   - onOutput: Called with each line the app writes.
    ///   - onExit: Called when the app's process ends.
    public static func launch(
        _ bundleIdentifier: String,
        on udid: String,
        arguments: [String],
        environment: [String: String],
        onOutput: @escaping @Sendable (String) -> Void,
        onExit: @escaping @Sendable () -> Void
    ) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["simctl", "launch", "--console-pty", "--terminate-running-process", udid, bundleIdentifier] + arguments
        var processEnvironment = ProcessInfo.processInfo.environment
        // simctl passes a variable named SIMCTL_CHILD_X to the app as X.
        for (key, value) in environment { processEnvironment["SIMCTL_CHILD_" + key] = value }
        process.environment = processEnvironment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        let reader = LineReader(onLine: onOutput)
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                reader.finish()
            } else {
                reader.append(data)
            }
        }
        process.terminationHandler = { _ in onExit() }
        try process.run()
        return process
    }
}

/// Splits a stream of bytes into lines.
final class LineReader: @unchecked Sendable {
    private var buffer = Data()
    private let lock = NSLock()
    private let onLine: @Sendable (String) -> Void

    init(onLine: @escaping @Sendable (String) -> Void) {
        self.onLine = onLine
    }

    func append(_ data: Data) {
        lock.lock()
        buffer.append(data)
        var lines: [String] = []
        while let newline = buffer.firstIndex(of: 0x0a) {
            var line = buffer[buffer.startIndex..<newline]
            if line.last == 0x0d { line = line.dropLast() }
            lines.append(String(decoding: line, as: UTF8.self))
            buffer.removeSubrange(buffer.startIndex...newline)
        }
        lock.unlock()
        lines.forEach(onLine)
    }

    func finish() {
        lock.lock()
        let rest = buffer
        buffer = Data()
        lock.unlock()
        if !rest.isEmpty { onLine(String(decoding: rest, as: UTF8.self)) }
    }
}
