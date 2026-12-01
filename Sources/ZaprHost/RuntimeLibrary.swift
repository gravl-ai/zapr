import Foundation

/// Builds the library that `zapr run` injects into the app.
///
/// Its source is inside the `zapr` binary. It is compiled for the simulator SDK in use the
/// first time it is needed, and kept in `~/Library/Caches/dev.zapr`.
enum RuntimeLibrary {
    static var source: [UInt8] { PackageResources.zapr_runtime_m }

    static func path(environment: LinkEnvironment) throws -> String {
        var hash: UInt64 = 1469598103934665603
        func mix(_ bytes: some Sequence<UInt8>) { for byte in bytes { hash = (hash ^ UInt64(byte)) &* 1099511628211 } }
        mix(source)
        mix(environment.triple.utf8)
        mix(environment.sdk.resolvedPath.utf8)
        mix(environment.clang.utf8)
        let directory = NSHomeDirectory().appendingPathComponent("Library/Caches/dev.zapr/runtime/" + String(hash, radix: 16))
        let library = directory.appendingPathComponent("libzapr.dylib")
        if FileManager.default.fileExists(atPath: library) { return library }

        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let sourcePath = directory.appendingPathComponent("zapr_runtime.m")
        try Data(source).write(to: URL(fileURLWithPath: sourcePath))
        let building = library + ".\(ProcessInfo.processInfo.processIdentifier).tmp"
        let result = try Shell.run(environment.clang, [
            "-target", environment.triple, "-isysroot", environment.sdk,
            "-dynamiclib", "-fobjc-arc", "-fmodules", "-O1", "-g",
            "-install_name", library,
            "-o", building, sourcePath,
            "-framework", "Foundation",
        ])
        guard result.succeeded else { throw ZaprError("could not build zapr's runtime library:\n\(result.message)") }
        try? FileManager.default.removeItem(atPath: library)
        try FileManager.default.moveItem(atPath: building, toPath: library)
        return library
    }
}
