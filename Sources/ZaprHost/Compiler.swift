import Foundation

/// The `swift-frontend` command line that compiles one file of a module, with the file and its
/// outputs left out.
///
/// It comes from the Swift driver itself: zapr runs the driver with Xcode's own arguments and
/// `-driver-print-jobs`, which prints the commands the driver would run and runs none of them.
/// So every flag is the one Xcode would use, for any project.
public struct FrontendTemplate: Sendable {
    public var executable: String
    public var arguments: [String]
    public var workingDirectory: String

    /// Options that name one file's outputs, or that zapr has no use for. Each takes a value.
    private static let droppedWithValue: Set<String> = [
        "-primary-file", "-o", "-filelist", "-supplementary-output-file-map", "-output-filelist",
        "-emit-dependencies-path", "-emit-reference-dependencies-path", "-emit-const-values-path",
        "-serialize-diagnostics-path", "-emit-module-path", "-emit-module-doc-path",
        "-emit-module-source-info-path", "-emit-objc-header-path", "-emit-abi-descriptor-path",
        "-emit-tbd-path", "-emit-fixits-path", "-emit-loaded-module-trace-path",
        "-index-store-path", "-index-unit-output-path", "-index-unit-output-path-filelist",
        "-const-gather-protocols-file", "-primary-filelist", "-num-threads",
    ]

    /// Options with no value that zapr has no use for.
    private static let dropped: Set<String> = [
        "-frontend-parseable-output", "-index-system-modules", "-emit-dependencies",
        "-serialize-diagnostics", "-emit-const-values", "-index-ignore-clang-modules",
    ]

    /// Asks the driver for the module's compile command.
    ///
    /// - Parameters:
    ///   - fileList: A file that lists the module's sources as they are now.
    ///   - directory: Where to keep the files the command needs.
    public static func make(module: SwiftModule, sources: [String], fileList: String, directory: String) throws -> FrontendTemplate {
        var arguments = Array(module.driverArguments.dropFirst())
        arguments = arguments.map { $0.hasPrefix("@") && $0.hasSuffix(".SwiftFileList") ? "@" + fileList : $0 }
        arguments.append("-driver-print-jobs")
        let workingDirectory = module.workingDirectory ?? FileManager.default.currentDirectoryPath
        let result = try Shell.run(module.compilerPath, arguments, directory: workingDirectory)
        guard result.succeeded else {
            throw ZaprError("the Swift driver could not plan the build of \(module.name):\n\(result.message)")
        }
        guard let job = result.stdout.split(separator: "\n").first(where: { $0.contains(" -frontend ") && $0.contains(" -c ") && $0.contains(" -primary-file ") }) else {
            throw ZaprError("the Swift driver printed no compile command for \(module.name)")
        }
        let words = Shell.split(String(job))
        guard let executable = words.first else { throw ZaprError("the Swift driver printed an empty command") }
        let sourceSet = Set(sources)
        var kept: [String] = []
        var index = 1
        while index < words.count {
            let word = words[index]
            if droppedWithValue.contains(word) {
                index += 2
                continue
            }
            if dropped.contains(word) || sourceSet.contains(word) {
                index += 1
                continue
            }
            if word == "-explicit-swift-module-map-file", index + 1 < words.count {
                // The driver writes this file to a temporary directory. Keep a copy.
                let copy = directory.appendingPathComponent("module-map.json")
                try? FileManager.default.removeItem(atPath: copy)
                try FileManager.default.copyItem(atPath: words[index + 1], toPath: copy)
                kept += [word, copy]
                index += 2
                continue
            }
            kept.append(word)
            index += 1
        }
        return FrontendTemplate(executable: executable, arguments: kept, workingDirectory: workingDirectory)
    }
}

/// One file to compile and where its outputs go.
struct CompileUnit: Sendable {
    var source: String
    var object: String
    var swiftDependencies: String
}

struct CompileOutcome: Sendable {
    var succeeded: Bool
    /// The compiler's messages: errors when the compile failed, or warnings.
    var diagnostics: String
}

enum Compiler {
    /// Compiles `units` with one frontend process, each unit as a primary file.
    ///
    /// `units` must be in the order of `fileList`: the compiler takes its primary files in the
    /// order of its inputs, and gives the nth output path to the nth of them.
    static func compile(_ units: [CompileUnit], template: FrontendTemplate, fileList: String) -> CompileOutcome {
        var arguments = template.arguments
        arguments += ["-filelist", fileList]
        for unit in units { arguments += ["-primary-file", unit.source] }
        // With several primary files, the nth output belongs to the nth primary file.
        for unit in units { arguments += ["-o", unit.object] }
        for unit in units { arguments += ["-emit-reference-dependencies-path", unit.swiftDependencies] }
        do {
            let result = try Shell.run(template.executable, arguments, directory: template.workingDirectory)
            return CompileOutcome(succeeded: result.succeeded, diagnostics: result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
            return CompileOutcome(succeeded: false, diagnostics: "\(error)")
        }
    }

    /// Compiles `units` on several cores. A few files get one process each. Many files share
    /// processes, because each process reads the whole module before it compiles anything.
    ///
    /// Returns each group of files that was compiled together, with the result for the group.
    /// When one file of a group has an error, the compiler writes no output for the group.
    static func compileAll(_ units: [CompileUnit], template: FrontendTemplate, fileList: String) -> [(units: [CompileUnit], outcome: CompileOutcome)] {
        guard !units.isEmpty else { return [] }
        let cores = max(1, ProcessInfo.processInfo.activeProcessorCount)
        let batchSize = max(1, Int((Double(units.count) / Double(cores)).rounded(.up)))
        var batches: [[CompileUnit]] = []
        var start = 0
        while start < units.count {
            batches.append(Array(units[start..<min(start + batchSize, units.count)]))
            start += batchSize
        }
        var outcomes = [CompileOutcome?](repeating: nil, count: batches.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: batches.count) { index in
            let outcome = compile(batches[index], template: template, fileList: fileList)
            lock.lock()
            outcomes[index] = outcome
            lock.unlock()
        }
        return zip(batches, outcomes).map { ($0, $1 ?? CompileOutcome(succeeded: false, diagnostics: "the compiler did not run")) }
    }
}
