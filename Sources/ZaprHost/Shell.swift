import Foundation

/// The result of a finished process.
public struct ProcessResult: Sendable {
    public var status: Int32
    public var stdout: String
    public var stderr: String

    public var succeeded: Bool { status == 0 }

    /// Standard error, or standard output when standard error is empty.
    public var message: String {
        let text = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? stdout.trimmingCharacters(in: .whitespacesAndNewlines) : text
    }
}

public struct ZaprError: Error, CustomStringConvertible {
    public var description: String

    public init(_ description: String) {
        self.description = description
    }
}

enum Shell {
    /// Runs a process to completion and returns its output.
    static func run(
        _ executable: String,
        _ arguments: [String],
        directory: String? = nil,
        environment: [String: String]? = nil
    ) throws -> ProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let directory { process.currentDirectoryURL = URL(fileURLWithPath: directory) }
        if let environment { process.environment = environment }
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw ZaprError("could not run \(executable): \(error.localizedDescription)")
        }
        // Both pipes are read while the process runs. A process that fills one pipe would
        // otherwise wait for ever.
        var outData = Data(), errData = Data()
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group) { outData = out.fileHandleForReading.readDataToEndOfFile() }
        DispatchQueue.global().async(group: group) { errData = err.fileHandleForReading.readDataToEndOfFile() }
        process.waitUntilExit()
        group.wait()
        return ProcessResult(
            status: process.terminationStatus,
            stdout: String(decoding: outData, as: UTF8.self),
            stderr: String(decoding: errData, as: UTF8.self)
        )
    }

    /// Runs a tool that is on `PATH` (through `/usr/bin/env`).
    static func tool(_ name: String, _ arguments: [String], directory: String? = nil) throws -> ProcessResult {
        try run("/usr/bin/env", [name] + arguments, directory: directory)
    }

    /// Runs a process and returns its trimmed standard output, or throws with its error text.
    static func output(_ executable: String, _ arguments: [String], directory: String? = nil) throws -> String {
        let result = try run(executable, arguments, directory: directory)
        guard result.succeeded else {
            let name = URL(fileURLWithPath: executable).lastPathComponent
            throw ZaprError("\(name) \(arguments.first ?? "") failed: \(result.message)")
        }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Splits a command line the way a POSIX shell does: spaces separate words, and
    /// backslashes and quotes keep a space inside a word.
    static func split(_ line: String) -> [String] {
        var words: [String] = []
        var current = ""
        var hasWord = false
        var quote: Character?
        var iterator = line.makeIterator()
        while let character = iterator.next() {
            if let open = quote {
                if character == open {
                    quote = nil
                } else if character == "\\", open == "\"", let next = iterator.next() {
                    if next != "\"" && next != "\\" && next != "$" && next != "`" { current.append("\\") }
                    current.append(next)
                } else {
                    current.append(character)
                }
            } else if character == "'" || character == "\"" {
                quote = character
                hasWord = true
            } else if character == "\\" {
                if let next = iterator.next() { current.append(next) }
                hasWord = true
            } else if character == " " || character == "\t" || character == "\n" {
                if hasWord || !current.isEmpty { words.append(current) }
                current = ""
                hasWord = false
            } else {
                current.append(character)
            }
        }
        if hasWord || !current.isEmpty { words.append(current) }
        return words
    }
}

/// Time in seconds since an arbitrary start, for measuring how long work takes.
func now() -> Double {
    Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
}

extension Double {
    /// "0.42s", or "12ms" under a tenth of a second.
    var asDuration: String {
        self < 0.0995 ? "\(Int((self * 1000).rounded()))ms" : String(format: "%.2fs", self)
    }
}

extension String {
    var lastPathComponent: String { (self as NSString).lastPathComponent }
    var deletingLastPathComponent: String { (self as NSString).deletingLastPathComponent }
    var deletingPathExtension: String { (self as NSString).deletingPathExtension }
    var pathExtension: String { (self as NSString).pathExtension }

    func appendingPathComponent(_ component: String) -> String {
        (self as NSString).appendingPathComponent(component)
    }

    /// The path with `.` and `..` removed and symbolic links resolved.
    var resolvedPath: String {
        URL(fileURLWithPath: self).resolvingSymlinksInPath().standardizedFileURL.path
    }
}
