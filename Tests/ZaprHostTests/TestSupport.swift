import Foundation
import XCTest
@testable import ZaprHost

/// A scratch directory that is removed when the test ends.
final class Scratch {
    let path: String

    init() throws {
        path = NSTemporaryDirectory().appendingPathComponent("zapr-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(atPath: path) }

    func write(_ name: String, _ text: String) throws -> String {
        let file = path.appendingPathComponent(name)
        try text.write(toFile: file, atomically: true, encoding: .utf8)
        return file
    }

    /// Compiles the Swift files of one module the way Xcode does in a debug build: one object
    /// file and one `.swiftdeps` file per source. Returns the path of each output by file name.
    func compile(_ sources: [String], module: String = "Sample") throws -> [String: String] {
        var map: [String: [String: String]] = ["": ["swift-dependencies": path.appendingPathComponent("module.swiftdeps")]]
        var outputs: [String: String] = [:]
        for source in sources {
            let base = path.appendingPathComponent(source.lastPathComponent.deletingPathExtension)
            map[source] = ["object": base + ".o", "swift-dependencies": base + ".swiftdeps"]
            outputs[source.lastPathComponent.deletingPathExtension + ".o"] = base + ".o"
            outputs[source.lastPathComponent.deletingPathExtension + ".swiftdeps"] = base + ".swiftdeps"
        }
        let mapPath = path.appendingPathComponent("output-file-map.json")
        try JSONSerialization.data(withJSONObject: map).write(to: URL(fileURLWithPath: mapPath))
        let result = try Shell.run("/usr/bin/xcrun", [
            "swiftc", "-c", "-Onone", "-module-name", module, "-parse-as-library", "-incremental",
            "-output-file-map", mapPath, "-module-cache-path", path.appendingPathComponent("module-cache"),
        ] + sources, directory: path)
        guard result.succeeded else { throw ZaprError("swiftc failed: \(result.message)") }
        return outputs
    }
}
