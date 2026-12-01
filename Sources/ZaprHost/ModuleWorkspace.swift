import Foundation

/// The result of bringing a module's object files up to date.
public struct BuildOutcome: Sendable {
    public var succeeded = true
    /// The sources that were compiled, in the order they were compiled.
    public var compiled: [String] = []
    /// For a source that was compiled though it was not edited: the declaration that made it necessary.
    public var because: [String: String] = [:]
    /// Compiler errors, or warnings when the build succeeded.
    public var diagnostics: [String] = []
    public var seconds: Double = 0
}

/// One Swift module: its sources, and the newest object file for each of them.
///
/// Xcode's own object files are never touched. An object file that zapr compiles goes into
/// zapr's directory and stands in for Xcode's from then on. So the files Xcode built stay the
/// starting point, and zapr adds what changed since.
public final class ModuleWorkspace: @unchecked Sendable {
    public let module: SwiftModule
    public let directory: String
    public private(set) var sources: [String]

    private struct Output {
        var object: String
        var swiftDependencies: String?
    }

    /// What a source looked like when its current object file was compiled.
    private struct Stamp {
        var size: Int
        var modified: Date
        var hash: UInt64
    }

    private let original: [String: Output]
    private let upToDateAsOf: Date
    private var built: [String: Output] = [:]
    private var stamps: [String: Stamp] = [:]
    private var pending = Set<String>()
    /// Declarations that changed in a build that then failed. Their users still need compiling.
    private var carriedKeys: [UInt64: DependencyKey] = [:]
    private var template: FrontendTemplate?
    private var dependencies: [String: FileDependencies] = [:]
    private let lock = NSLock()
    private var fileListIsCurrent = false
    private var usedNames = Set<String>()

    public var fileListPath: String { directory.appendingPathComponent("sources.txt") }
    private var objectsDirectory: String { directory.appendingPathComponent("objects") }
    private var scratchDirectory: String { directory.appendingPathComponent("scratch") }

    /// Sources of Xcode's build that are no longer on disk.
    public private(set) var deletedSinceBuild: [String] = []

    /// - Parameter upToDateAsOf: A time at which Xcode's object files were known to match the
    ///   sources: when its last build started. A file that was only touched since it was
    ///   compiled (same text, newer date) is not compiled again by Xcode, so its object file
    ///   can be older than the source and still be current.
    public init(module: SwiftModule, directory: String, upToDateAsOf: Date = .distantPast) throws {
        self.module = module
        self.directory = directory
        self.upToDateAsOf = upToDateAsOf
        let map = try OutputFileMap(path: module.outputFileMapPath)
        var original: [String: Output] = [:]
        for (source, entry) in map.entries {
            original[Self.mapped(source)] = Output(object: entry.object, swiftDependencies: entry.swiftDependencies)
            usedNames.insert(entry.object.lastPathComponent.deletingPathExtension)
        }
        self.original = original
        let listed = try String(contentsOfFile: module.fileListPath, encoding: .utf8)
            .split(separator: "\n").map(String.init).filter { !$0.isEmpty }.map(Self.mapped)
        let manager = FileManager.default
        var sources: [String] = []
        for source in listed {
            if manager.fileExists(atPath: source) {
                sources.append(source)
                continue
            }
            deletedSinceBuild.append(source)
            if let old = original[source]?.swiftDependencies, let deleted = try? FileDependencies(contentsOf: old) {
                // Whatever used its declarations must be compiled again.
                for (hash, entry) in deleted.provides { carriedKeys[hash] = entry.key }
            }
        }
        self.sources = sources
        try? manager.removeItem(atPath: directory)
        try manager.createDirectory(atPath: objectsDirectory, withIntermediateDirectories: true)
        try manager.createDirectory(atPath: scratchDirectory, withIntermediateDirectories: true)
    }

    /// `ZAPR_SOURCE_MAP=/old/prefix=/new/prefix` makes zapr read the sources from a copy of the
    /// source tree. It exists to try zapr on a project without editing the project's own files.
    static let sourceMap: (from: String, to: String)? = {
        guard let value = ProcessInfo.processInfo.environment["ZAPR_SOURCE_MAP"] else { return nil }
        let parts = value.split(separator: "=", maxSplits: 1).map(String.init)
        return parts.count == 2 ? (parts[0], parts[1]) : nil
    }()

    static func mapped(_ source: String) -> String {
        guard let map = sourceMap, source.hasPrefix(map.from) else { return source }
        return map.to + source.dropFirst(map.from.count)
    }

    // MARK: Sources

    public func contains(_ source: String) -> Bool {
        sources.contains(source)
    }

    /// The object file that is current for each source that has one.
    public func objects() -> [String: String] {
        var result: [String: String] = [:]
        for source in sources {
            if let output = built[source] ?? original[source] { result[source] = output.object }
        }
        return result
    }

    /// The object file Xcode made for `source`, whether or not zapr has since replaced it.
    public func originalObject(for source: String) -> String? {
        original[source]?.object
    }

    /// The sources that Xcode's build knew, including those deleted since.
    public var originalSources: [String] { Array(original.keys) }

    /// Notes that `source` was saved. Returns false when its text is what was last compiled.
    @discardableResult
    public func noteChanged(_ source: String) -> Bool {
        guard sources.contains(source) else { return false }
        if pending.contains(source) { return true }
        guard let current = Self.stat(source) else { return false }
        if let stamp = stamps[source] {
            if stamp.size == current.size, stamp.modified == current.modified { return false }
            guard let hash = Self.hash(source) else { return false }
            if hash == stamp.hash {
                stamps[source] = Stamp(size: current.size, modified: current.modified, hash: hash)
                return false
            }
        } else if let object = original[source]?.object, let objectDate = Self.stat(object)?.modified,
                  current.modified <= max(objectDate, upToDateAsOf) {
            return false // Not edited since Xcode compiled it.
        }
        pending.insert(source)
        return true
    }

    /// Adds a new file to the module.
    public func add(_ source: String) {
        guard !sources.contains(source) else { return }
        sources.append(source)
        pending.insert(source)
        fileListIsCurrent = false
    }

    /// Removes a deleted file from the module.
    public func remove(_ source: String) {
        guard let index = sources.firstIndex(of: source) else { return }
        for (hash, entry) in loadDependencies(of: source).provides { carriedKeys[hash] = entry.key }
        sources.remove(at: index)
        pending.remove(source)
        built[source] = nil
        stamps[source] = nil
        lock.lock()
        dependencies[source] = nil
        lock.unlock()
        fileListIsCurrent = false
    }

    /// Finds every source that changed since its object file was made. Used when a session
    /// starts, to catch up with edits made since Xcode's build.
    public func findStaleSources() -> [String] {
        for source in sources { noteChanged(source) }
        return pending.sorted()
    }

    public var hasPendingWork: Bool { !pending.isEmpty || !carriedKeys.isEmpty }

    // MARK: Building

    /// Compiles what changed, then every file that uses a declaration that changed, until
    /// nothing more is reached.
    public func build() -> BuildOutcome {
        let started = now()
        var outcome = compilePending()
        outcome.seconds = now() - started
        return outcome
    }

    private func compilePending() -> BuildOutcome {
        var outcome = BuildOutcome()
        do {
            try prepare()
        } catch {
            outcome.succeeded = false
            outcome.diagnostics.append("\(error)")
            return outcome
        }
        var done = Set<String>()
        var wave = pending.filter { sources.contains($0) }
        var changedKeys = carriedKeys
        var refreshedTemplate = false
        while true {
            if !changedKeys.isEmpty {
                for (source, key) in findUsers(of: changedKeys, excluding: done.union(wave)) {
                    wave.insert(source)
                    outcome.because[source] = key.description
                }
            }
            if wave.isEmpty { break }
            // The compiler pairs the nth output with the nth primary file in the order of its
            // input list, so the units must be in that order too.
            let position = Dictionary(sources.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
            let units = wave.sorted { (position[$0] ?? .max, $0) < (position[$1] ?? .max, $1) }.map { unit(for: $0) }
            guard let template else { break }
            var results = Compiler.compileAll(units, template: template, fileList: fileListPath)
            if !refreshedTemplate, results.contains(where: { !$0.outcome.succeeded && Self.isModuleResolutionFailure($0.outcome.diagnostics) }) {
                // A new `import`: the list of modules the command names is out of date.
                refreshedTemplate = true
                self.template = nil
                do {
                    try prepare()
                    if let fresh = self.template { results = Compiler.compileAll(units, template: fresh, fileList: fileListPath) }
                } catch {
                    outcome.diagnostics.append("\(error)")
                }
            }
            var newKeys: [UInt64: DependencyKey] = [:]
            var failed = false
            for (group, result) in results {
                if !result.diagnostics.isEmpty { outcome.diagnostics.append(result.diagnostics) }
                guard result.succeeded else {
                    failed = true
                    for unit in group { pending.insert(unit.source) }
                    continue
                }
                for unit in group {
                    let before = loadDependencies(of: unit.source)
                    commit(unit)
                    let after = loadDependencies(of: unit.source)
                    for (hash, key) in FileDependencies.changedKeys(old: before, new: after) { newKeys[hash] = key }
                    pending.remove(unit.source)
                    done.insert(unit.source)
                    outcome.compiled.append(unit.source)
                }
            }
            if failed {
                // Keep what is known so far. The next build finishes the job.
                for (hash, key) in changedKeys { carriedKeys[hash] = key }
                for (hash, key) in newKeys { carriedKeys[hash] = key }
                outcome.succeeded = false
                return outcome
            }
            wave = []
            changedKeys = newKeys
        }
        carriedKeys = [:]
        return outcome
    }

    /// Does ahead of time what the first change would wait for: asks the driver for the compile
    /// command, and reads the dependency records of every source. Safe to call from another
    /// thread while the session starts the app.
    public func warmUp() {
        try? prepare()
        let all = sources
        DispatchQueue.concurrentPerform(iterations: all.count) { index in
            _ = loadDependencies(of: all[index])
        }
    }

    private let prepareLock = NSLock()

    private func prepare() throws {
        prepareLock.lock()
        defer { prepareLock.unlock() }
        if !fileListIsCurrent {
            try (sources.joined(separator: "\n") + "\n").write(toFile: fileListPath, atomically: true, encoding: .utf8)
            fileListIsCurrent = true
        }
        if template == nil {
            template = try FrontendTemplate.make(module: module, sources: sources + originalSources, fileList: fileListPath, directory: directory)
        }
    }

    private static func isModuleResolutionFailure(_ diagnostics: String) -> Bool {
        ["no such module", "module map", "missing required module", "unable to load", "explicit module"].contains { diagnostics.contains($0) }
    }

    private func outputName(for source: String) -> String {
        if let existing = built[source] ?? original[source] {
            return existing.object.lastPathComponent.deletingPathExtension
        }
        var name = source.lastPathComponent.deletingPathExtension
        if usedNames.contains(name) {
            name += "-" + String(DependencyKey(kind: 0, context: "", name: source).stableHash, radix: 16)
        }
        usedNames.insert(name)
        return name
    }

    private func unit(for source: String) -> CompileUnit {
        let name = outputName(for: source)
        return CompileUnit(
            source: source,
            object: scratchDirectory.appendingPathComponent(name + ".o"),
            swiftDependencies: scratchDirectory.appendingPathComponent(name + ".swiftdeps")
        )
    }

    /// Moves a unit's outputs out of the scratch directory and makes them the current ones.
    private func commit(_ unit: CompileUnit) {
        let manager = FileManager.default
        let name = unit.object.lastPathComponent.deletingPathExtension
        let object = objectsDirectory.appendingPathComponent(name + ".o")
        let swiftDependencies = objectsDirectory.appendingPathComponent(name + ".swiftdeps")
        try? manager.removeItem(atPath: object)
        try? manager.removeItem(atPath: swiftDependencies)
        try? manager.moveItem(atPath: unit.object, toPath: object)
        try? manager.moveItem(atPath: unit.swiftDependencies, toPath: swiftDependencies)
        built[unit.source] = Output(object: object, swiftDependencies: swiftDependencies)
        if let current = Self.stat(unit.source), let hash = Self.hash(unit.source) {
            stamps[unit.source] = Stamp(size: current.size, modified: current.modified, hash: hash)
        }
        lock.lock()
        dependencies[unit.source] = nil
        lock.unlock()
    }

    private func loadDependencies(of source: String) -> FileDependencies {
        lock.lock()
        if let cached = dependencies[source] {
            lock.unlock()
            return cached
        }
        let path = (built[source] ?? original[source])?.swiftDependencies
        lock.unlock()
        let loaded = path.flatMap { try? FileDependencies(contentsOf: $0) } ?? FileDependencies()
        lock.lock()
        dependencies[source] = loaded
        lock.unlock()
        return loaded
    }

    private func findUsers(of keys: [UInt64: DependencyKey], excluding: Set<String>) -> [(String, DependencyKey)] {
        let candidates = sources.filter { !excluding.contains($0) }
        var found: [(String, DependencyKey)] = []
        let foundLock = NSLock()
        DispatchQueue.concurrentPerform(iterations: candidates.count) { index in
            guard let key = loadDependencies(of: candidates[index]).uses(anyOf: keys) else { return }
            foundLock.lock()
            found.append((candidates[index], key))
            foundLock.unlock()
        }
        return found.sorted { $0.0 < $1.0 }
    }

    private static func stat(_ path: String) -> (size: Int, modified: Date)? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attributes[.size] as? Int, let modified = attributes[.modificationDate] as? Date
        else { return nil }
        return (size, modified)
    }

    private static func hash(_ path: String) -> UInt64? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) else { return nil }
        var hash: UInt64 = 1469598103934665603
        data.withUnsafeBytes { buffer in
            for byte in buffer { hash = (hash ^ UInt64(byte)) &* 1099511628211 }
        }
        return hash
    }
}
