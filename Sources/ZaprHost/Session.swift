import Foundation

public struct RunOptions: Sendable {
    /// Where to look for the project when `projectPath` is nil.
    public var directory: String
    /// An `.xcodeproj` or `.xcworkspace`.
    public var projectPath: String?
    public var scheme: String?
    public var configuration = "Debug"
    /// A simulator's name or UDID.
    public var device: String?
    public var derivedData: String?
    /// Run `xcodebuild` before the app starts.
    public var build = true
    /// Run `xcodegen generate` first when the directory has a `project.yml`.
    public var xcodegen = true
    /// Swap code into the running app. When false, every change relaunches the app.
    public var hotReload = true
    /// Open the Simulator app, so the device has a window.
    public var showSimulator = true
    public var appArguments: [String] = []
    public var verbose = false
    public var eventsPath: String?

    public init(directory: String) {
        self.directory = directory
    }
}

/// One run of `zapr run`: build, launch, then keep the app up to date with the sources.
///
/// A change takes the fastest path that is safe:
///
/// 1. **Hot reload.** The changed files, and the files that use a declaration that changed,
///    are compiled and loaded into the running app. The app keeps its state.
/// 2. **Relaunch.** When objects in memory do not fit the new code (a stored property was
///    added, an enum got a case), the app is linked again from the object files zapr already
///    has and started again. No `xcodebuild` runs.
/// 3. **Full build.** Only for what zapr does not compile: resources, other targets, a changed
///    project. The `b` key runs it.
public final class Session: @unchecked Sendable {
    private enum AppState {
        case stopped, launching, ready
    }

    private let options: RunOptions
    private let console: Console
    private let queue = DispatchQueue(label: "dev.zapr.session")
    private let mailbox = Mailbox()
    private let identifier = UUID().uuidString

    private var projectPath = ""
    private var scheme = ""
    private var device: SimulatorDevice!
    private var derivedData = ""
    private var app: AppProduct!
    private var linkEnvironment: LinkEnvironment!
    private var workspaces: [ModuleWorkspace] = []
    private var syncedFolders: [(module: String, folder: XcodeProject.SyncedFolder)] = []
    /// When Xcode's object files were last in step with the sources.
    private var buildDate = Date.distantPast
    /// Swift sources of the targets zapr does not reload (extensions, tests), with the module of each.
    /// Sources of targets zapr does not reload, with the modules each belongs to. A file can be
    /// here and in the app too: a model shared with a widget or a watch app, for example.
    private var otherSources: [String: [String]] = [:]
    /// Folders that Xcode syncs for targets zapr does not reload.
    private var otherSyncedFolders: [(module: String, folder: XcodeProject.SyncedFolder)] = []
    private var zaprDirectory = ""
    private var runtimeLibrary = ""
    private var installedBundle = ""

    private var connection: AppConnection!
    private var appProcess: Process?
    private var appState = AppState.stopped
    private var launchCount = 0
    private var patchCount = 0
    private var patchesSinceLaunch = 0
    /// Sources whose newest object file is not in the running app.
    private var unapplied = Set<String>()
    /// The sources among `unapplied` that were edited. The others were compiled again only
    /// because they use something that changed.
    private var unappliedEdits = Set<String>()
    /// Whether `newestBinary` was linked from the newest object files.
    private var binaryIsCurrent = true
    /// The newest binary that linked: Xcode's, or zapr's own once it has linked one.
    private var newestBinary = ""
    /// Launches whose exit zapr caused and must not react to.
    private var expectedExits = Set<Int>()
    private var lastXcodeBuildStart: Date?
    private var watcher: FileWatcher?
    private var changedPaths = Set<String>()
    private var changeTimer: DispatchWorkItem?
    private var quitting = false
    private var noticedOtherFiles = Set<String>()
    private var savedTerminal: termios?

    public init(options: RunOptions) {
        self.options = options
        self.console = Console(verbose: options.verbose, eventsPath: options.eventsPath)
    }

    // MARK: Start

    /// Runs the session. Returns only when starting fails; otherwise the process ends in `quit`.
    public func run() throws -> Never {
        try resolveProject()
        device = try Simulator.pick(options.device)
        console.step("simulator: \(device.name)")
        try Simulator.boot(device)
        if options.showSimulator {
            _ = try? Shell.run("/usr/bin/open", ["-g", "-a", "Simulator", "--args", "-CurrentDeviceUDID", device.udid])
        }

        if options.build {
            guard buildWithXcode() else { exit(1) }
        }
        try loadBuild()
        connection = try AppConnection(
            session: identifier,
            onMessage: { [mailbox, console] message in
                // With --verbose, the runtime says what it does inside the app.
                if message["t"] as? String == "log", let text = message["m"] as? String {
                    console.debug("runtime: \(text)")
                    return
                }
                mailbox.post(message)
            },
            onDisconnect: {}
        )
        catchUp()
        if !options.build { warnAboutChangesXcodeMustBuild() }
        try install()
        installSignalHandlers()
        startKeyboard()
        queue.async { [self] in
            launch()
            startWatching()
            console.step("watching \(workspaces.map { "\($0.module.name) (\($0.sources.count) files)" }.joined(separator: ", ")). Save a .swift file to reload. \(keysHelp)")
        }
        dispatchMain()
    }

    private var keysHelp: String { "r relaunches, b builds with Xcode, q quits." }

    private func resolveProject() throws {
        let directory = options.directory.resolvedPath
        if options.xcodegen, options.projectPath == nil, FileManager.default.fileExists(atPath: directory.appendingPathComponent("project.yml")) {
            let result = try Shell.tool("xcodegen", ["generate", "--use-cache"], directory: directory)
            if !result.succeeded {
                throw ZaprError("xcodegen failed:\n\(result.message)\nInstall it with `brew install xcodegen`, or pass --no-xcodegen.")
            }
        }
        if let given = options.projectPath {
            projectPath = given.hasPrefix("/") ? given : directory.appendingPathComponent(given)
        } else if let found = XcodeProject.find(in: directory) {
            projectPath = found
        } else {
            throw ZaprError("no single .xcodeproj or .xcworkspace is in \(directory). Pass --project or --workspace.")
        }
        projectPath = projectPath.resolvedPath
        scheme = options.scheme ?? projectPath.lastPathComponent.deletingPathExtension
    }

    private var xcodebuildArguments: [String] {
        var arguments = [projectPath.hasSuffix(".xcworkspace") ? "-workspace" : "-project", projectPath,
                         "-scheme", scheme, "-configuration", options.configuration,
                         "-destination", "id=\(device.udid)"]
        if let derivedData = options.derivedData { arguments += ["-derivedDataPath", derivedData.resolvedPath] }
        return arguments
    }

    /// Runs `xcodebuild build` and shows its errors. Returns whether it succeeded.
    private func buildWithXcode() -> Bool {
        console.step("building \(scheme) with xcodebuild")
        let started = now()
        let startDate = Date()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcodebuild")
        process.arguments = xcodebuildArguments + ["build"]
        process.currentDirectoryURL = URL(fileURLWithPath: projectPath.deletingLastPathComponent)
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            console.failure("could not run xcodebuild: \(error.localizedDescription)")
            return false
        }
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let lines = String(decoding: output, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let seconds = now() - started
        if process.terminationStatus == 0 {
            let compiled = lines.filter { $0.hasPrefix("SwiftCompile ") }.count
            console.success("built in \(seconds.asDuration)" + (compiled > 0 ? " (\(compiled) Swift compile steps)" : ""))
            console.event("built", ["seconds": seconds])
            lastXcodeBuildStart = startDate
            return true
        }
        var shown = Set<String>()
        var errors: [String] = []
        for (index, line) in lines.enumerated() where line.contains(" error: ") || line.hasPrefix("error: ") {
            guard shown.insert(line).inserted else { continue }
            errors += lines[index..<min(index + 3, lines.count)]
        }
        console.raw((errors.isEmpty ? Array(lines.suffix(60)) : errors).joined(separator: "\n"))
        console.failure("xcodebuild failed after \(seconds.asDuration)")
        console.event("build-failed", ["seconds": seconds])
        return false
    }

    /// Reads Xcode's build and sets up everything that depends on it.
    private func loadBuild() throws {
        guard let found = options.derivedData?.resolvedPath ?? DerivedData.locate(projectPath: projectPath) else {
            throw ZaprError("\(projectPath.lastPathComponent) has no DerivedData yet. Run `zapr run` without --no-build once.")
        }
        derivedData = found
        let description = try BuildDescription.load(derivedData: derivedData)
        let apps = description.simulatorApps()
        guard let chosen = apps.first(where: { $0.name == scheme }) ?? (apps.count == 1 ? apps.first : nil) else {
            let names = apps.map(\.name).joined(separator: ", ")
            throw ZaprError(apps.isEmpty
                ? "Xcode's last build of \(scheme) made no simulator app. Build it for a simulator first."
                : "the build made several apps (\(names)) and none is named \(scheme). Pass --scheme.")
        }
        app = chosen
        guard !app.bundleIdentifier.isEmpty else { throw ZaprError("\(app.bundlePath) has no bundle identifier") }
        linkEnvironment = try LinkEnvironment(app: app)
        // zapr keeps its files in DerivedData, in a directory of its own. ZAPR_STATE_DIR moves it.
        zaprDirectory = ProcessInfo.processInfo.environment["ZAPR_STATE_DIR"] ?? derivedData.appendingPathComponent("Zapr.noindex")
        try FileManager.default.createDirectory(atPath: zaprDirectory.appendingPathComponent("patches"), withIntermediateDirectories: true)
        for old in (try? FileManager.default.contentsOfDirectory(atPath: zaprDirectory.appendingPathComponent("patches"))) ?? [] {
            try? FileManager.default.removeItem(atPath: zaprDirectory.appendingPathComponent("patches").appendingPathComponent(old))
        }

        let modules = description.modules(linkedInto: app)
        guard !modules.isEmpty else {
            throw ZaprError("no Swift module of the build is linked into \(app.name). zapr reloads Swift code only.")
        }
        otherSources = [:]
        for module in description.modules where !modules.contains(where: { $0.name == module.name }) {
            for source in (try? String(contentsOfFile: module.fileListPath, encoding: .utf8))?.split(separator: "\n") ?? [] {
                let path = ModuleWorkspace.mapped(String(source))
                if otherSources[path]?.contains(module.name) != true { otherSources[path, default: []].append(module.name) }
            }
        }
        // Xcode's object files match the sources as of its last build. When zapr ran that build,
        // the time it started is known. Otherwise the build database tells when it ended.
        let database = derivedData.appendingPathComponent("Build/Intermediates.noindex/XCBuildData/build.db")
        let databaseDate = (try? FileManager.default.attributesOfItem(atPath: database))?[.modificationDate] as? Date
        let upToDateAsOf = lastXcodeBuildStart ?? databaseDate ?? .distantPast
        buildDate = upToDateAsOf
        workspaces = try modules.map {
            try ModuleWorkspace(module: $0, directory: zaprDirectory.appendingPathComponent("\($0.name)-\($0.architecture)"), upToDateAsOf: upToDateAsOf)
        }
        unapplied = []
        binaryIsCurrent = true
        newestBinary = app.link.outputPath

        // Xcode names a synced folder's owner by target. A workspace is known by its module.
        var folders: [(String, XcodeProject.SyncedFolder)] = []
        var otherFolders: [(String, XcodeProject.SyncedFolder)] = []
        for project in XcodeProject.projects(of: projectPath) {
            for (target, list) in XcodeProject.syncedFolders(projectPath: project) {
                let mapped = list.map {
                    XcodeProject.SyncedFolder(path: ModuleWorkspace.mapped($0.path), excluded: $0.excluded.map(ModuleWorkspace.mapped))
                }
                if let workspace = workspaces.first(where: { $0.module.targetName == target }) {
                    folders += mapped.map { (workspace.module.name, $0) }
                } else {
                    otherFolders += mapped.map { (target, $0) }
                }
            }
        }
        syncedFolders = folders
        otherSyncedFolders = otherFolders
        runtimeLibrary = try RuntimeLibrary.path(environment: linkEnvironment)
        console.debug("build plan: \(description.path)")
        console.debug("app: \(app.bundlePath) (\(app.bundleIdentifier)), code in \(app.binaryName)")
        // Dependency records are read in the background, so the first change to a declaration is quick.
        let all = workspaces
        DispatchQueue.global(qos: .utility).async { all.forEach { $0.warmUp() } }
    }

    /// Compiles what was edited since Xcode's build, before the app starts.
    private func catchUp() {
        findAddedAndDeletedFiles()
        for workspace in workspaces {
            let stale = workspace.findStaleSources()
            guard !stale.isEmpty || workspace.hasPendingWork else { continue }
            console.step("\(workspace.module.name): \(stale.count) file\(stale.count == 1 ? "" : "s") changed since the last build")
            let outcome = workspace.build()
            report(outcome, in: workspace)
            if outcome.succeeded, !outcome.compiled.isEmpty {
                binaryIsCurrent = false
            } else if !outcome.succeeded {
                console.warning("starting the app as Xcode built it. Fix the error and save to reload.")
            }
        }
    }

    /// Xcode's build plan lists the files a module had when Xcode last built. A file added to a
    /// synced folder since then, or deleted since then, is found here: in an earlier zapr session,
    /// or with no tool running at all.
    private func findAddedAndDeletedFiles() {
        for workspace in workspaces {
            // The workspace left these out when it read the build plan.
            for source in workspace.deletedSinceBuild {
                console.detail("\(source.lastPathComponent) was deleted since the last build")
            }
            let known = Set(workspace.sources)
            for (module, folder) in syncedFolders where module == workspace.module.name {
                for file in folder.swiftFiles() where !known.contains(file) {
                    // A file that was there when Xcode built, and that Xcode left out, is out of
                    // the target for a reason the project file states in some other way.
                    guard Self.changeDate(of: file) > buildDate else {
                        console.debug("\(file.lastPathComponent) is in \(folder.path.lastPathComponent) but not in Xcode's build of \(workspace.module.name): left out")
                        continue
                    }
                    workspace.add(file)
                    console.detail("\(file.lastPathComponent) is new since the last build")
                }
            }
        }
    }

    /// With `--no-build`, the app starts from Xcode's last build plus the Swift files zapr compiles.
    /// Anything else that changed since that build is not in the app, so the user is told.
    private func warnAboutChangesXcodeMustBuild() {
        guard buildDate > .distantPast else { return }
        let manager = FileManager.default
        var changed: [String] = []
        func check(_ path: String) {
            guard let date = (try? manager.attributesOfItem(atPath: path))?[.modificationDate] as? Date, date > buildDate else { return }
            changed.append(path)
        }
        // The project itself.
        let directory = projectPath.deletingLastPathComponent
        for project in XcodeProject.projects(of: projectPath) {
            check(project.appendingPathComponent("project.pbxproj"))
            check(project.appendingPathComponent("project.xcworkspace/xcshareddata/swiftpm/Package.resolved"))
        }
        check(directory.appendingPathComponent("project.yml"))
        for name in (try? manager.contentsOfDirectory(atPath: directory)) ?? [] where name.hasSuffix(".xcconfig") {
            check(directory.appendingPathComponent(name))
        }
        // Swift code of the other targets: extensions, widgets, a watch app.
        let reloadable = Set(workspaces.flatMap(\.sources))
        for source in otherSources.keys.sorted() where !reloadable.contains(source) { check(source) }
        // Resources of the app, and everything in the folders of the other targets.
        let folders = syncedFolders.map { ($0.folder, false) } + otherSyncedFolders.map { ($0.folder, true) }
        for (folder, includingSwift) in folders {
            guard let enumerator = manager.enumerator(atPath: folder.path) else { continue }
            while let relative = enumerator.nextObject() as? String {
                let name = relative.lastPathComponent
                if name.hasPrefix(".") {
                    if enumerator.fileAttributes?[.type] as? FileAttributeType == .typeDirectory { enumerator.skipDescendants() }
                    continue
                }
                let kind = name.pathExtension.lowercased()
                guard Self.resourceExtensions.contains(kind) || (includingSwift && kind == "swift") else { continue }
                guard let date = enumerator.fileAttributes?[.modificationDate] as? Date, date > buildDate else { continue }
                let path = folder.path.appendingPathComponent(relative)
                if !reloadable.contains(path) { changed.append(path) }
            }
        }
        let unique = Array(Set(changed)).sorted()
        guard !unique.isEmpty else { return }
        // A file inside an asset catalog is named by its catalog.
        var names: [String] = []
        for path in unique {
            let parts = path.split(separator: "/").map(String.init)
            let name = parts.first { $0.hasSuffix(".xcassets") } ?? path.lastPathComponent
            if !names.contains(name) { names.append(name) }
        }
        let shown = names.prefix(3).joined(separator: ", ") + (names.count > 3 ? " and \(names.count - 3) more" : "")
        console.warning("\(shown) changed since Xcode's last build. The app starts without \(names.count == 1 ? "that change" : "those changes"); press b to build with Xcode.")
        console.event("needs-build", ["files": unique.count])
        noticedOtherFiles.formUnion(unique)
    }

    /// When a file's content or its place on disk last changed. A file moved into a folder keeps
    /// its modification date, so the date its directory entry changed counts too.
    private static func changeDate(of path: String) -> Date {
        var info = stat()
        guard stat(path, &info) == 0 else { return .distantFuture }
        let modified = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
        let changed = Double(info.st_ctimespec.tv_sec) + Double(info.st_ctimespec.tv_nsec) / 1e9
        return Date(timeIntervalSince1970: max(modified, changed))
    }

    /// Installs the app, unless the simulator already has this build of it.
    private func install() throws {
        let fingerprint = Self.fingerprint(ofBundle: app.bundlePath, skipping: app.binaryName)
        let record = zaprDirectory.appendingPathComponent("installed-\(device.udid).txt")
        if let existing = Simulator.installedBundle(app.bundleIdentifier, on: device.udid),
           let recorded = try? String(contentsOfFile: record, encoding: .utf8), recorded == existing + "\n" + fingerprint {
            installedBundle = existing
            console.debug("the simulator already has this build of \(app.name)")
            return
        }
        let started = now()
        try Simulator.install(app.bundlePath, on: device.udid)
        guard let bundle = Simulator.installedBundle(app.bundleIdentifier, on: device.udid) else {
            throw ZaprError("the app was installed, but the simulator does not report where")
        }
        installedBundle = bundle
        try? (bundle + "\n" + fingerprint).write(toFile: record, atomically: true, encoding: .utf8)
        console.debug("installed in \((now() - started).asDuration)")
    }

    /// A hash of the names, sizes and dates of a bundle's files. The file that holds the app's
    /// code is left out, because zapr replaces that file by itself.
    private static func fingerprint(ofBundle bundle: String, skipping skipped: String) -> String {
        var hash: UInt64 = 1469598103934665603
        func mix(_ text: String) { for byte in text.utf8 { hash = (hash ^ UInt64(byte)) &* 1099511628211 } }
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        guard let enumerator = FileManager.default.enumerator(at: URL(fileURLWithPath: bundle), includingPropertiesForKeys: keys) else { return "" }
        var entries: [String] = []
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            let relative = String(url.path.dropFirst(bundle.count))
            if relative == "/" + skipped || relative.hasPrefix("/_CodeSignature/") { continue }
            entries.append("\(relative)|\(values.fileSize ?? 0)|\(values.contentModificationDate?.timeIntervalSince1970 ?? 0)")
        }
        for entry in entries.sorted() { mix(entry) }
        return String(hash, radix: 16)
    }

    // MARK: The app

    /// Puts the newest binary in the simulator and starts the app. Runs on the session queue.
    private func launch() {
        do {
            try placeBinary()
        } catch {
            console.failure("\(error)")
            return
        }
        appProcess?.terminationHandler = nil
        mailbox.clear()
        connection.disconnect()
        appState = .launching
        patchesSinceLaunch = 0
        unapplied = []
        unappliedEdits = []
        launchCount += 1
        let launchNumber = launchCount
        let started = now()
        var environment = [
            "DYLD_INSERT_LIBRARIES": runtimeLibrary,
            "ZAPR_PORT": String(connection.port),
            "ZAPR_SESSION": identifier,
        ]
        if options.verbose { environment["ZAPR_VERBOSE"] = "1" }
        let console = self.console
        let bundleIdentifier = app.bundleIdentifier
        do {
            appProcess = try Simulator.launch(
                bundleIdentifier,
                on: device.udid,
                arguments: options.appArguments,
                environment: environment,
                onOutput: { line in
                    if Self.isNoise(line, bundleIdentifier: bundleIdentifier) { return }
                    console.app(line)
                },
                onExit: { [weak self] in
                    self?.queue.async { self?.appExited(launchNumber) }
                }
            )
        } catch {
            console.failure("could not launch the app: \(error.localizedDescription)")
            appState = .stopped
            return
        }
        let ready = mailbox.wait(timeout: 30, cancelled: { [weak self] in self?.appProcess?.isRunning == false }) { $0["t"] as? String == "ready" }
        if ready != nil {
            appState = .ready
            console.success("\(app.name) is running (\((now() - started).asDuration))")
            console.event("ready", ["launch": launchNumber, "seconds": now() - started])
        } else if appProcess?.isRunning == true {
            // The app runs, but zapr's runtime is not in it. Changes will relaunch the app.
            appState = .stopped
            console.warning("\(app.name) started, but hot reload could not connect to it. Changes will relaunch the app.")
            console.event("ready", ["launch": launchNumber, "hotReload": false])
        } else {
            appState = .stopped
            console.failure("\(app.name) exited while it was starting")
            console.event("exited", ["launch": launchNumber])
        }
    }

    /// Lines that zapr causes and that say nothing useful.
    private static func isNoise(_ line: String, bundleIdentifier: String) -> Bool {
        if line.hasPrefix("objc["), line.contains("is implemented in both"), line.contains("zapr_patch_") { return true }
        if line.hasPrefix(bundleIdentifier + ": "), Int(line.dropFirst(bundleIdentifier.count + 2)) != nil { return true }
        return false
    }

    private func appExited(_ launchNumber: Int) {
        guard launchNumber == launchCount, !quitting else { return }
        let hadPatches = patchesSinceLaunch > 0
        appState = .stopped
        console.event("exited", ["launch": launchNumber])
        if expectedExits.remove(launchNumber) != nil { return }
        if hadPatches {
            // New code in a process that started with old code can go wrong in ways a fresh
            // start does not. Start again from a clean link.
            relaunch(reason: "the app exited after a hot reload")
        } else {
            console.warning("\(app.name) exited. \(keysHelp)")
        }
    }

    // MARK: Changes

    private func startWatching() {
        var directories = Set([projectPath.deletingLastPathComponent])
        for (_, folder) in syncedFolders { directories.insert(folder.path) }
        // Sources that live outside the project's directory, in a package next to it for example.
        var outside = Set<String>()
        for workspace in workspaces {
            for source in workspace.sources where !source.hasPrefix(derivedData + "/") {
                let directory = source.deletingLastPathComponent
                if !directories.contains(where: { directory == $0 || directory.hasPrefix($0 + "/") }) { outside.insert(directory) }
            }
        }
        if let shared = Self.commonAncestor(of: outside), shared.split(separator: "/").count >= 3 {
            directories.insert(shared) // One folder to watch, not one per source folder.
        } else {
            directories.formUnion(outside)
        }
        // Keep the outermost directories only.
        let roots = directories.filter { candidate in
            !directories.contains { $0 != candidate && candidate.hasPrefix($0 + "/") }
        }
        console.debug("watching \(roots.sorted().joined(separator: ", "))")
        watcher = FileWatcher(directories: roots.sorted()) { [weak self] paths in
            self?.queue.async { self?.filesChanged(paths) }
        }
        watcher?.start()
    }

    private static func commonAncestor(of directories: Set<String>) -> String? {
        guard var parts = directories.first?.split(separator: "/").map(String.init) else { return nil }
        for directory in directories {
            let other = directory.split(separator: "/").map(String.init)
            var shared = 0
            while shared < parts.count, shared < other.count, parts[shared] == other[shared] { shared += 1 }
            parts = Array(parts.prefix(shared))
        }
        return "/" + parts.joined(separator: "/")
    }

    private func filesChanged(_ paths: [String]) {
        for path in paths where isInteresting(path) { changedPaths.insert(path) }
        guard !changedPaths.isEmpty else { return }
        // Editors and coding agents often write several files in a row. Wait for a short pause,
        // so they are compiled together.
        changeTimer?.cancel()
        let timer = DispatchWorkItem { [weak self] in self?.processChanges() }
        changeTimer = timer
        queue.asyncAfter(deadline: .now() + 0.08, execute: timer)
    }

    private func isInteresting(_ path: String) -> Bool {
        if path.hasPrefix(derivedData + "/") { return false }
        // With a source map, the copy is what zapr compiles. The original tree is someone else's.
        if let map = ModuleWorkspace.sourceMap, path.hasPrefix(map.from + "/"), !path.hasPrefix(map.to + "/") { return false }
        let name = path.lastPathComponent
        if name.hasPrefix(".") || name.hasSuffix("~") || name.hasSuffix(".tmp") { return false }
        for ignored in ["/.git/", "/.build/", "/node_modules/", "/DerivedData/", "/xcuserdata/", "/.swiftpm/"] where path.contains(ignored) {
            return false
        }
        return true
    }

    private func processChanges() {
        let paths = changedPaths
        changedPaths = []
        let manager = FileManager.default
        var touched = false
        var others: [String] = []
        for path in paths.sorted() {
            let exists = manager.fileExists(atPath: path)
            if let workspace = workspaces.first(where: { $0.contains(path) }) {
                if exists {
                    if workspace.noteChanged(path) {
                        touched = true
                        unappliedEdits.insert(path)
                        if let others = otherSources[path], noticedOtherFiles.insert(path).inserted {
                            console.detail("\(path.lastPathComponent) is also part of \(others.sorted().joined(separator: ", ")). The app gets the change now; b builds the rest.")
                        }
                    }
                } else {
                    workspace.remove(path)
                    touched = true
                    console.detail("removed \(path.lastPathComponent)")
                }
            } else if path.pathExtension == "swift" {
                if let modules = otherSources[path] {
                    if noticedOtherFiles.insert(path).inserted {
                        console.warning("\(path.lastPathComponent) belongs to \(modules.sorted().joined(separator: ", ")), which is not part of the app's own code. Press b to build it with Xcode.")
                        console.event("needs-build", ["file": path])
                    }
                    continue
                }
                guard exists, let workspace = workspaceForNewFile(path) else { continue }
                workspace.add(path)
                touched = true
                unappliedEdits.insert(path)
                console.detail("new file \(path.lastPathComponent)")
            } else if exists, Self.resourceExtensions.contains(path.pathExtension.lowercased()) {
                others.append(path)
            }
        }
        for path in others where noticedOtherFiles.insert(path).inserted {
            console.warning("\(path.lastPathComponent) changed. zapr reloads Swift code; press b to build the rest with Xcode.")
            console.event("needs-build", ["file": path])
        }
        if touched { applyChanges() }
    }

    private static let resourceExtensions: Set<String> = [
        "xcassets", "png", "jpg", "jpeg", "pdf", "svg", "json", "plist", "strings", "xcstrings", "stringsdict",
        "storyboard", "xib", "metal", "ttf", "otf", "pbxproj", "yml", "xcconfig", "entitlements", "m", "mm", "c", "cpp", "h",
    ]

    /// The module a new `.swift` file belongs to: the one whose synchronized folder holds it.
    private func workspaceForNewFile(_ path: String) -> ModuleWorkspace? {
        let matches = syncedFolders.filter { $0.folder.includes(path) }
        guard let best = matches.max(by: { $0.folder.path.count < $1.folder.path.count }) else {
            if noticedOtherFiles.insert(path).inserted {
                if let other = otherSyncedFolders.first(where: { $0.folder.includes(path) }) {
                    console.warning("\(path.lastPathComponent) is new in \(other.module), which is not part of the app's own code. Press b to build it with Xcode.")
                } else {
                    console.warning("\(path.lastPathComponent) is new and in no folder that Xcode syncs. Add it to the target, then press b.")
                }
                console.event("needs-build", ["file": path])
            }
            return nil
        }
        return workspaces.first { $0.module.name == best.module }
    }

    /// Compiles what changed and gets it into the app.
    private func applyChanges() {
        let started = now()
        var compiled: [String] = []
        var failed = false
        for workspace in workspaces where workspace.hasPendingWork {
            let outcome = workspace.build()
            report(outcome, in: workspace)
            compiled += outcome.compiled
            if !outcome.succeeded { failed = true }
        }
        if !compiled.isEmpty {
            unapplied.formUnion(compiled)
            binaryIsCurrent = false
        }
        if failed {
            console.event("compile-failed")
            return
        }
        guard !unapplied.isEmpty else { return }
        let compileSeconds = now() - started
        console.debug("compiled \(names(unapplied)) in \(compileSeconds.asDuration)")
        console.event("compiled", ["files": unapplied.count, "seconds": compileSeconds])
        if options.hotReload, appState == .ready {
            patch(compileSeconds: compileSeconds, started: started)
        } else {
            relaunch(reason: appState == .ready ? "hot reload is off" : "the app is not connected")
        }
    }

    private func report(_ outcome: BuildOutcome, in workspace: ModuleWorkspace) {
        if !outcome.succeeded {
            console.raw(outcome.diagnostics.joined(separator: "\n"))
            console.failure("\(workspace.module.name) did not compile (\(outcome.seconds.asDuration)). The app keeps running the last good code.")
            return
        }
        if options.verbose, !outcome.diagnostics.isEmpty { console.raw(outcome.diagnostics.joined(separator: "\n")) }
        for (source, reason) in outcome.because.sorted(by: { $0.key < $1.key }).prefix(8) {
            console.detail("\(source.lastPathComponent) recompiled: it uses \(reason)")
        }
        if outcome.because.count > 8 { console.detail("and \(outcome.because.count - 8) more files that use what changed") }
    }

    private func names(_ sources: some Collection<String>) -> String {
        let sorted = sources.map(\.lastPathComponent).sorted()
        return sorted.count <= 3 ? sorted.joined(separator: ", ") : "\(sorted.prefix(2).joined(separator: ", ")) and \(sorted.count - 2) more files"
    }

    /// Loads the unapplied object files into the running app.
    private func patch(compileSeconds: Double, started: Double) {
        let sources = unapplied.sorted()
        var objects: [String] = []
        // A file that was not edited has the same initializers for its global and static
        // variables as before, so those variables keep their values: a singleton in it stays
        // the same object. An edited file gets its variables initialized again, so that a
        // changed constant shows.
        var keepingGlobals = Set<String>()
        for workspace in workspaces {
            let current = workspace.objects()
            for source in sources {
                guard let object = current[source] else { continue }
                objects.append(object)
                if !unappliedEdits.contains(source) { keepingGlobals.insert(object) }
            }
        }
        guard !objects.isEmpty else {
            // Only deletions: nothing to load, but the binary must be linked again some time.
            unapplied = []
            return
        }
        patchCount += 1
        let dylib = zaprDirectory.appendingPathComponent("patches/zapr_patch_\(ProcessInfo.processInfo.processIdentifier)_\(patchCount).dylib")
        let linkStarted = now()
        do {
            let scratch = zaprDirectory.appendingPathComponent("patches/objects-\(patchCount)")
            try FileManager.default.createDirectory(atPath: scratch, withIntermediateDirectories: true)
            let skipped = try Linker.linkPatch(objects: objects, keepingGlobals: keepingGlobals, output: dylib, environment: linkEnvironment, scratch: scratch)
            if skipped > 0 { console.debug("\(skipped) references to type metadata keep the patch's own copy") }
        } catch {
            console.debug("\(error)")
            relaunch(reason: "the new code could not be linked into a patch")
            return
        }
        let linkSeconds = now() - linkStarted
        mailbox.clear()
        let sent = connection.send(["t": "patch", "id": patchCount, "dylib": dylib, "files": sources.map(\.lastPathComponent)])
        let number = patchCount
        let reply = sent ? mailbox.wait(timeout: 20, cancelled: { [weak self] in self?.appProcess?.isRunning == false }) {
            $0["t"] as? String == "result" && $0["id"] as? Int == number
        } : nil
        guard let reply else {
            relaunch(reason: appProcess?.isRunning == true ? "the app did not answer" : "the app exited while new code was loading")
            return
        }
        if reply["ok"] as? Bool == true {
            let total = now() - started
            unapplied = []
            unappliedEdits = []
            patchesSinceLaunch += 1
            let functions = reply["functions"] as? Int ?? 0
            let appSeconds = ((reply["loadMs"] as? Double ?? 0) + (reply["applyMs"] as? Double ?? 0)) / 1000
            console.success("reloaded \(names(sources)) in \(total.asDuration)")
            console.detail("compile \(compileSeconds.asDuration), link \(linkSeconds.asDuration), swap \(appSeconds.asDuration); \(functions) function\(functions == 1 ? "" : "s") replaced")
            if let observerError = reply["observerError"] as? String {
                console.warning("the app's reload observer threw: \(observerError)")
            }
            console.event("patched", [
                "files": sources.map(\.lastPathComponent), "seconds": total, "compileSeconds": compileSeconds,
                "linkSeconds": linkSeconds, "appSeconds": appSeconds, "functions": functions,
                "classes": reply["classes"] as? Int ?? 0,
            ])
            return
        }
        let reasons = reply["reasons"] as? [String] ?? []
        let kind = reply["kind"] as? String ?? ""
        switch kind {
        case "layout":
            relaunch(reason: reasons.joined(separator: "; "))
        case "load":
            console.debug(reasons.joined(separator: "\n"))
            relaunch(reason: "the app could not load the new code")
        default:
            relaunch(reason: reasons.first ?? "the new code could not be swapped in")
        }
    }

    /// Links the app again if its binary is out of date, and starts it again.
    private func relaunch(reason full: String) {
        // A change to a much-used type can give a long list of reasons. Show the first few.
        let parts = full.components(separatedBy: "; ")
        let reason = parts.count > 3 ? parts.prefix(3).joined(separator: "; ") + "; and \(parts.count - 3) more" : full
        console.step("relaunching: \(reason)")
        console.event("relaunching", ["reason": reason])
        let started = now()
        do {
            let linkSeconds = try relinkIfNeeded()
            if let linkSeconds { console.detail("linked \(app.binaryName) in \(linkSeconds.asDuration)") }
        } catch {
            console.failure("\(error)")
            console.warning("press b to build with Xcode")
            console.event("relink-failed")
            return
        }
        launch()
        console.event("relaunched", ["reason": reason, "seconds": now() - started])
    }

    private var relinkedBinary: String { zaprDirectory.appendingPathComponent(app.binaryName) }

    /// Returns how long the link took, or nil when the binary was already up to date.
    private func relinkIfNeeded() throws -> Double? {
        guard !binaryIsCurrent else { return nil }
        let started = now()
        var replacements: [String: String] = [:]
        var removed = Set<String>()
        var added: [String] = []
        for workspace in workspaces {
            let current = workspace.objects()
            let known = Set(workspace.originalSources)
            for source in known {
                guard let original = workspace.originalObject(for: source) else { continue }
                if let object = current[source] {
                    if object != original { replacements[original] = object }
                } else {
                    removed.insert(original)
                }
            }
            added += workspace.sources.filter { !known.contains($0) }.compactMap { current[$0] }
        }
        try Linker.relink(app: app, replacements: replacements, removed: removed, added: added.sorted(), output: relinkedBinary, directory: zaprDirectory)
        binaryIsCurrent = true
        newestBinary = relinkedBinary
        return now() - started
    }

    /// Copies the newest binary into the installed app. The rest of the bundle stays as it is,
    /// so nothing is installed again.
    private func placeBinary() throws {
        // With a compile error outstanding, the object files do not fit together. Keep the
        // last binary that linked.
        if !binaryIsCurrent, !workspaces.contains(where: \.hasPendingWork) {
            _ = try relinkIfNeeded()
        }
        let manager = FileManager.default
        let target = installedBundle.appendingPathComponent(app.binaryName)
        let staging = target + ".zapr"
        try? manager.removeItem(atPath: staging)
        try manager.copyItem(atPath: newestBinary, toPath: staging) // a clone on APFS: no bytes are copied
        _ = try manager.replaceItemAt(URL(fileURLWithPath: target), withItemAt: URL(fileURLWithPath: staging))
    }

    // MARK: Keys and signals

    private func fullBuild() {
        expectedExits.insert(launchCount)
        Simulator.terminate(app.bundleIdentifier, on: device.udid)
        appState = .stopped
        guard buildWithXcode() else {
            console.warning("the app was stopped. Fix the error and press b.")
            return
        }
        do {
            noticedOtherFiles = []
            try loadBuild()
            catchUp()
            try install()
            watcher?.stop()
            launch()
            startWatching()
        } catch {
            console.failure("\(error)")
        }
    }

    private func startKeyboard() {
        guard isatty(STDIN_FILENO) != 0 else { return }
        var original = termios()
        guard tcgetattr(STDIN_FILENO, &original) == 0 else { return }
        savedTerminal = original
        var raw = original
        raw.c_lflag &= ~tcflag_t(ICANON | ECHO)
        tcsetattr(STDIN_FILENO, TCSANOW, &raw)
        let thread = Thread { [weak self] in
            var byte: UInt8 = 0
            while read(STDIN_FILENO, &byte, 1) == 1 {
                let key = Character(UnicodeScalar(byte))
                guard let self else { return }
                self.queue.async {
                    switch key {
                    case "r", "i": self.relaunch(reason: "r pressed")
                    case "b": self.fullBuild()
                    case "q": self.quit(0)
                    default: break
                    }
                }
            }
        }
        thread.name = "dev.zapr.keys"
        thread.start()
    }

    private var signalSources: [DispatchSourceSignal] = []

    private func installSignalHandlers() {
        for number in [SIGINT, SIGTERM, SIGHUP] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: DispatchQueue.global())
            source.setEventHandler { [weak self] in self?.quit(130) }
            source.resume()
            signalSources.append(source)
        }
    }

    private func quit(_ code: Int32) -> Never {
        quitting = true
        if var saved = savedTerminal { tcsetattr(STDIN_FILENO, TCSANOW, &saved) }
        watcher?.stop()
        if let app, let device { Simulator.terminate(app.bundleIdentifier, on: device.udid) }
        console.event("quit")
        exit(code)
    }
}
