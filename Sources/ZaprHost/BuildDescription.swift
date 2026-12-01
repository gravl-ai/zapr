import Foundation

/// How Xcode compiles one Swift module, as recorded by its last build.
public struct SwiftModule: Sendable {
    /// The module's name, for example `MyApp`.
    public var name: String
    /// The target triple, for example `arm64-apple-ios18.0-simulator`.
    public var triple: String
    /// The `swiftc` command line of Xcode's build, compiler path first.
    public var driverArguments: [String]
    /// The file that lists the module's sources.
    public var fileListPath: String
    /// The JSON file that maps each source to its object file and its `.swiftdeps` file.
    public var outputFileMapPath: String

    public var compilerPath: String { driverArguments[0] }

    /// The directory the compiler ran in.
    public var workingDirectory: String? {
        guard let index = driverArguments.firstIndex(of: "-working-directory"), index + 1 < driverArguments.count else { return nil }
        return driverArguments[index + 1]
    }

    public var isSimulator: Bool { triple.hasSuffix("-simulator") }

    /// The name of the Xcode target, which is not always the module's name: the target `My App`
    /// makes the module `My_App`. Xcode keeps a target's files in `<target>.build/Objects-normal`.
    public var targetName: String {
        let parts = outputFileMapPath.split(separator: "/").map(String.init)
        if let index = parts.lastIndex(where: { $0.hasPrefix("Objects-") }), index > 0, parts[index - 1].hasSuffix(".build") {
            return String(parts[index - 1].dropLast(".build".count))
        }
        return name
    }

    /// `arm64` or `x86_64`.
    public var architecture: String { String(triple.prefix { $0 != "-" }) }
}

/// One link step of Xcode's build.
public struct LinkTask: Sendable {
    public var outputPath: String
    public var arguments: [String]
    public var environment: [String: String]
    public var workingDirectory: String

    /// The object files named by the `-filelist` arguments.
    public func objectFiles() -> [String] {
        var objects: [String] = []
        for (index, argument) in arguments.enumerated() where argument == "-filelist" && index + 1 < arguments.count {
            // "-filelist path" or "-filelist path,directory".
            let path = arguments[index + 1].split(separator: ",", maxSplits: 1).first.map(String.init) ?? arguments[index + 1]
            if let text = try? String(contentsOfFile: path, encoding: .utf8) {
                objects += text.split(separator: "\n").map(String.init)
            }
        }
        return objects
    }
}

/// An app that the build produced.
public struct AppProduct: Sendable {
    /// The `.app` directory in Xcode's products.
    public var bundlePath: String
    public var name: String
    public var bundleIdentifier: String
    /// The link step that makes the file holding the app's code: `<App>.debug.dylib` in a debug
    /// build of Xcode 16 or later, or else the app's executable.
    public var link: LinkTask

    public var binaryName: String { link.outputPath.lastPathComponent }
}

/// What zapr needs from Xcode's last build of a project.
///
/// Xcode keeps each build's plan in `DerivedData/<project>/Build/Intermediates.noindex/XCBuildData`.
/// The plan holds the exact command line of every step, whether the build ran in Xcode or with
/// `xcodebuild`, and whether or not a step had to run. So zapr reads commands from there and
/// never has to find them in a build log.
public struct BuildDescription: Sendable {
    public var derivedData: String
    /// The directory of the plan that was read.
    public var path: String
    public var modules: [SwiftModule]
    public var links: [LinkTask]

    public static func load(derivedData: String) throws -> BuildDescription {
        let root = derivedData.appendingPathComponent("Build/Intermediates.noindex/XCBuildData")
        let manager = FileManager.default
        guard let names = try? manager.contentsOfDirectory(atPath: root) else {
            throw ZaprError("no Xcode build was found in \(derivedData). Build the app once first.")
        }
        // The newest plan with both files. A plan is written whole before the build starts.
        let candidates = names
            .filter { $0.hasSuffix(".xcbuilddata") }
            .map { root.appendingPathComponent($0) }
            .compactMap { path -> (String, Date)? in
                let manifest = path.appendingPathComponent("manifest.json")
                guard manager.fileExists(atPath: path.appendingPathComponent("task-store.msgpack")),
                      let date = (try? manager.attributesOfItem(atPath: manifest))?[.modificationDate] as? Date
                else { return nil }
                return (path, date)
            }
            .sorted { $0.1 > $1.1 }
        var lastError: Error = ZaprError("no Xcode build plan was found in \(root). Build the app once first.")
        for (path, _) in candidates {
            do {
                return try load(planDirectory: path, derivedData: derivedData)
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    static func load(planDirectory: String, derivedData: String) throws -> BuildDescription {
        let store = try Data(contentsOf: URL(fileURLWithPath: planDirectory.appendingPathComponent("task-store.msgpack")), options: .mappedIfSafe)
        var modules: [SwiftModule] = []
        var seen = Set<String>()
        for arguments in MessagePackScanner.stringArrays(in: store, startingWith: "builtin-SwiftDriver") {
            // "builtin-SwiftDriver", "--", "/path/to/swiftc", ...
            guard arguments.count > 4, arguments[1] == "--" else { continue }
            let driver = Array(arguments.dropFirst(2))
            guard let name = value(after: "-module-name", in: driver),
                  let triple = value(after: "-target", in: driver),
                  let map = value(after: "-output-file-map", in: driver),
                  let fileList = driver.first(where: { $0.hasPrefix("@") && $0.hasSuffix(".SwiftFileList") })
            else { continue }
            guard seen.insert(name + "|" + triple).inserted else { continue }
            modules.append(SwiftModule(
                name: name,
                triple: triple,
                driverArguments: driver,
                fileListPath: String(fileList.dropFirst()),
                outputFileMapPath: map
            ))
        }

        let manifestData = try Data(contentsOf: URL(fileURLWithPath: planDirectory.appendingPathComponent("manifest.json")), options: .mappedIfSafe)
        guard let manifest = try JSONSerialization.jsonObject(with: manifestData) as? [String: Any],
              let commands = manifest["commands"] as? [String: Any]
        else { throw ZaprError("\(planDirectory)/manifest.json is not in a format zapr knows") }
        var links: [LinkTask] = []
        for case let command as [String: Any] in commands.values {
            guard let description = command["description"] as? String, description.hasPrefix("Ld "),
                  let arguments = command["args"] as? [String], !arguments.isEmpty,
                  let output = value(after: "-o", in: arguments)
            else { continue }
            links.append(LinkTask(
                outputPath: output,
                arguments: arguments,
                environment: command["env"] as? [String: String] ?? [:],
                workingDirectory: command["working-directory"] as? String ?? "/"
            ))
        }
        guard !modules.isEmpty else {
            throw ZaprError("the Xcode build plan in \(planDirectory) has no Swift module")
        }
        return BuildDescription(derivedData: derivedData, path: planDirectory, modules: modules, links: links)
    }

    static func value(after flag: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    /// The apps the build made for a simulator, with app extensions and watch apps left out.
    public func simulatorApps() -> [AppProduct] {
        var apps: [String: AppProduct] = [:]
        for link in links {
            let directory = link.outputPath.deletingLastPathComponent
            guard directory.hasSuffix(".app"), directory.deletingLastPathComponent.lastPathComponent.hasSuffix("-iphonesimulator") else { continue }
            let name = directory.lastPathComponent.deletingPathExtension
            let file = link.outputPath.lastPathComponent
            // The debug dylib holds the code when there is one. The executable is then a stub.
            let isDebugDylib = file == name + ".debug.dylib"
            guard isDebugDylib || file == name else { continue }
            if let existing = apps[directory], existing.binaryName.hasSuffix(".debug.dylib"), !isDebugDylib { continue }
            let info = NSDictionary(contentsOfFile: directory.appendingPathComponent("Info.plist"))
            apps[directory] = AppProduct(
                bundlePath: directory,
                name: name,
                bundleIdentifier: info?["CFBundleIdentifier"] as? String ?? "",
                link: link
            )
        }
        return apps.values.sorted { $0.name < $1.name }
    }

    /// The Swift modules whose object files are linked into `app`'s code, for `app`'s architecture.
    public func modules(linkedInto app: AppProduct) -> [SwiftModule] {
        let objects = Set(app.link.objectFiles())
        let triple = Self.value(after: "-target", in: app.link.arguments)
        return modules.filter { module in
            if let triple, module.triple != triple { return false }
            guard let map = try? OutputFileMap(path: module.outputFileMapPath) else { return false }
            return map.entries.values.contains { objects.contains($0.object) }
        }
    }
}

/// The driver's output file map: for each source file, where its outputs go.
public struct OutputFileMap: Sendable {
    public struct Entry: Sendable {
        public var object: String
        public var swiftDependencies: String?
    }

    public var entries: [String: Entry] = [:]

    public init(path: String) throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ZaprError("\(path) is not an output file map")
        }
        for (source, value) in json where !source.isEmpty {
            guard let outputs = value as? [String: Any], let object = outputs["object"] as? String else { continue }
            entries[source] = Entry(object: object, swiftDependencies: outputs["swift-dependencies"] as? String)
        }
    }
}

/// Finds the string arrays that zapr needs in Xcode's `task-store.msgpack`.
///
/// The file is MessagePack, in a layout that is private to Xcode. zapr does not decode that
/// layout. It looks for arrays of strings that start with a known first word, and a command
/// line is such an array.
enum MessagePackScanner {
    static func stringArrays(in data: Data, startingWith first: String) -> [[String]] {
        let firstBytes = Array(first.utf8)
        guard firstBytes.count < 32 else { return [] }
        // A string of up to 31 bytes starts with the byte 0xa0 + its length.
        let needle = Data([0xa0 | UInt8(firstBytes.count)] + firstBytes)
        var results: [[String]] = []
        data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            let bytes = buffer.bindMemory(to: UInt8.self)
            var searchStart = 0
            while let range = data.range(of: needle, in: searchStart..<data.count) {
                let position = range.lowerBound
                searchStart = position + 1
                // The array's header comes just before its first element.
                var count: Int?
                if position >= 3, bytes[position - 3] == 0xdc {
                    count = Int(bytes[position - 2]) << 8 | Int(bytes[position - 1])
                } else if position >= 5, bytes[position - 5] == 0xdd {
                    count = Int(bytes[position - 4]) << 24 | Int(bytes[position - 3]) << 16 | Int(bytes[position - 2]) << 8 | Int(bytes[position - 1])
                } else if position >= 1, bytes[position - 1] & 0xf0 == 0x90 {
                    count = Int(bytes[position - 1] & 0x0f)
                }
                guard let count, count > 0, count < 1_000_000 else { continue }
                var cursor = position
                var strings: [String] = []
                strings.reserveCapacity(count)
                for _ in 0..<count {
                    guard let (string, next) = readString(bytes, at: cursor) else { break }
                    strings.append(string)
                    cursor = next
                }
                if strings.count == count { results.append(strings) }
            }
        }
        return results
    }

    private static func readString(_ bytes: UnsafeBufferPointer<UInt8>, at position: Int) -> (String, Int)? {
        guard position < bytes.count else { return nil }
        let tag = bytes[position]
        var length = 0
        var start = position + 1
        switch tag {
        case 0xa0...0xbf:
            length = Int(tag & 0x1f)
        case 0xd9:
            guard start < bytes.count else { return nil }
            length = Int(bytes[start])
            start += 1
        case 0xda:
            guard start + 1 < bytes.count else { return nil }
            length = Int(bytes[start]) << 8 | Int(bytes[start + 1])
            start += 2
        case 0xdb:
            guard start + 3 < bytes.count else { return nil }
            length = Int(bytes[start]) << 24 | Int(bytes[start + 1]) << 16 | Int(bytes[start + 2]) << 8 | Int(bytes[start + 3])
            start += 4
        default:
            return nil
        }
        guard start + length <= bytes.count else { return nil }
        let string = String(decoding: UnsafeBufferPointer(rebasing: bytes[start..<start + length]), as: UTF8.self)
        return (string, start + length)
    }
}

/// Finds a project's DerivedData directory.
public enum DerivedData {
    /// Xcode's directory for `projectPath` (an `.xcodeproj` or `.xcworkspace`), or nil when the
    /// project has not been built.
    public static func locate(projectPath: String) -> String? {
        let manager = FileManager.default
        var root = NSHomeDirectory().appendingPathComponent("Library/Developer/Xcode/DerivedData")
        if let custom = UserDefaults(suiteName: "com.apple.dt.Xcode")?.string(forKey: "IDECustomDerivedDataLocation"), custom.hasPrefix("/") {
            root = custom
        }
        let wanted = projectPath.resolvedPath
        let prefix = projectPath.lastPathComponent.deletingPathExtension + "-"
        guard let names = try? manager.contentsOfDirectory(atPath: root) else { return nil }
        var best: (String, Date)?
        for name in names where name.hasPrefix(prefix) {
            let directory = root.appendingPathComponent(name)
            guard let info = NSDictionary(contentsOfFile: directory.appendingPathComponent("info.plist")),
                  let workspace = info["WorkspacePath"] as? String, workspace.resolvedPath == wanted
            else { continue }
            let date = (try? manager.attributesOfItem(atPath: directory))?[.modificationDate] as? Date ?? .distantPast
            if best == nil || date > best!.1 { best = (directory, date) }
        }
        return best?.0
    }
}
