import Foundation

/// The tools and search paths of the app's own link step, reused for zapr's links.
struct LinkEnvironment {
    var clang: String
    var triple: String
    var sdk: String
    var searchPaths: [String]

    init(app: AppProduct) throws {
        let arguments = app.link.arguments
        guard let triple = BuildDescription.value(after: "-target", in: arguments),
              let sdk = BuildDescription.value(after: "-isysroot", in: arguments)
        else { throw ZaprError("the link command of \(app.name) has no -target or -isysroot") }
        self.clang = arguments[0]
        self.triple = triple
        self.sdk = sdk
        var paths: [String] = []
        var seen = Set<String>()
        for argument in arguments where argument.hasPrefix("-L") || argument.hasPrefix("-F") {
            guard argument.count > 2, seen.insert(argument).inserted else { continue }
            // A relative path is relative to the directory the link ran in.
            let path = String(argument.dropFirst(2))
            paths.append(path.hasPrefix("/") ? argument : String(argument.prefix(2)) + app.link.workingDirectory.appendingPathComponent(path))
        }
        self.searchPaths = paths
    }
}

enum Linker {
    /// Links recompiled object files into a dylib that the running app can load.
    ///
    /// Symbols the objects do not define are left for the dynamic linker to find in the app
    /// when the patch loads. That is every function and type of the app that the new code uses.
    ///
    /// - Parameters:
    ///   - keepingGlobals: Objects that were compiled again only because they use something
    ///     that changed. Their global and static variables keep the values they have in the app.
    ///   - scratch: A directory for the rewritten copies of the object files.
    /// - Returns: How many references to type metadata could not be pointed at the app's types.
    @discardableResult
    static func linkPatch(objects: [String], keepingGlobals: Set<String> = [], output: String, environment: LinkEnvironment, scratch: String) throws -> Int {
        var inputs: [String] = []
        var slots: [String] = []
        var skipped = 0
        let rewrite = ProcessInfo.processInfo.environment["ZAPR_NO_REWRITE"] == nil
        let contents = objects.map { FileManager.default.contents(atPath: $0) }
        var keptGlobals: [String] = []
        for (index, object) in objects.enumerated() where keepingGlobals.contains(object) {
            if let data = contents[index] { keptGlobals += ObjectRewriter.globalAccessors(in: data) }
        }
        var patchTypes = Set<String>()
        for case let data? in contents { patchTypes.formUnion(ObjectRewriter.metadataDefinitions(in: data)) }
        for (index, object) in objects.enumerated() {
            guard rewrite, let data = contents[index], let result = ObjectRewriter.rewrite(data, patchTypes: patchTypes) else {
                inputs.append(object)
                continue
            }
            let copy = scratch.appendingPathComponent("\(index)-" + object.lastPathComponent)
            try result.object.write(to: URL(fileURLWithPath: copy))
            inputs.append(copy)
            slots += result.slots
            skipped += result.skipped
        }
        slots = Array(Set(slots)).sorted() // two objects may use the same type
        if !slots.isEmpty || !keptGlobals.isEmpty {
            let assembly = scratch.appendingPathComponent("zapr_slots.s")
            try ObjectRewriter.slotsAssembly(for: slots, keptGlobals: keptGlobals.sorted()).write(toFile: assembly, atomically: true, encoding: .utf8)
            inputs.append(assembly)
        }
        var arguments = ["-target", environment.triple, "-isysroot", environment.sdk, "-dynamiclib", "-o", output]
        arguments += inputs
        arguments += environment.searchPaths
        arguments += [
            "-L/usr/lib/swift",
            "-undefined", "dynamic_lookup",
            "-Xlinker", "-no_fixup_chains",
            "-install_name", output,
        ]
        let result = try Shell.run(environment.clang, arguments)
        guard result.succeeded else { throw ZaprError("could not link the patch:\n\(result.message)") }
        return skipped
    }

    /// Runs the app's own link step again with newer object files, and signs the result.
    ///
    /// - Parameters:
    ///   - replacements: For an object file of Xcode's build, the file to link in its place.
    ///   - removed: Object files of Xcode's build that are no longer part of the app.
    ///   - added: Object files for sources that are new.
    static func relink(
        app: AppProduct,
        replacements: [String: String],
        removed: Set<String>,
        added: [String],
        output: String,
        directory: String
    ) throws {
        var arguments = app.link.arguments
        var index = 1
        var listNumber = 0
        var addedPending = added
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "-filelist", index + 1 < arguments.count {
                let parts = arguments[index + 1].split(separator: ",", maxSplits: 1).map(String.init)
                let text = try String(contentsOfFile: parts[0], encoding: .utf8)
                var lines = text.split(separator: "\n").map(String.init)
                    .filter { !removed.contains($0) }
                    .map { replacements[$0] ?? $0 }
                lines += addedPending
                addedPending = []
                let list = directory.appendingPathComponent("link-\(listNumber).txt")
                listNumber += 1
                try (lines.joined(separator: "\n") + "\n").write(toFile: list, atomically: true, encoding: .utf8)
                arguments[index + 1] = parts.count > 1 ? list + "," + parts[1] : list
                index += 2
            } else if argument == "-o", index + 1 < arguments.count {
                arguments[index + 1] = output
                index += 2
            } else if argument == "-Xlinker", index + 3 < arguments.count,
                      ["-dependency_info", "-object_path_lto"].contains(arguments[index + 1]) {
                // Side outputs of Xcode's link. They would overwrite Xcode's files.
                arguments.removeSubrange(index..<index + 4)
            } else {
                index += 1
            }
        }
        let result = try Shell.run(arguments[0], Array(arguments.dropFirst()), directory: app.link.workingDirectory, environment: linkEnvironment(app))
        guard result.succeeded else { throw ZaprError("could not link \(app.name):\n\(result.message)") }
        try sign(output, app: app)
    }

    private static func linkEnvironment(_ app: AppProduct) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        for (key, value) in app.link.environment { environment[key] = value }
        return environment
    }

    /// Signs a binary the way Xcode signs a simulator build: ad hoc.
    static func sign(_ path: String, app: AppProduct) throws {
        var arguments = ["--force", "--sign", "-", "--timestamp=none"]
        if !path.hasSuffix(".dylib") {
            // The executable carries the entitlements. Xcode keeps them next to the ones it
            // embeds for the simulator: `<App>.app-Simulated.xcent` and `<App>.app.xcent`.
            let embedded = app.link.arguments.first { $0.hasSuffix("-Simulated.xcent") }
            if let entitlements = embedded.map({ String($0.dropLast("-Simulated.xcent".count)) + ".xcent" }),
               FileManager.default.fileExists(atPath: entitlements) {
                arguments += ["--entitlements", entitlements, "--generate-entitlement-der"]
            }
        }
        arguments.append(path)
        let result = try Shell.run("/usr/bin/codesign", arguments)
        guard result.succeeded else { throw ZaprError("could not sign \(path.lastPathComponent):\n\(result.message)") }
    }
}
