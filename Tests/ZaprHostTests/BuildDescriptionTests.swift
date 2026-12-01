import XCTest
@testable import ZaprHost

final class BuildDescriptionTests: XCTestCase {
    /// Encodes strings as MessagePack: a 16-bit array of strings of mixed sizes.
    private func array(_ strings: [String]) -> Data {
        var data = Data([0xdc, UInt8(strings.count >> 8), UInt8(strings.count & 0xff)])
        for string in strings {
            let bytes = Array(string.utf8)
            if bytes.count < 32 {
                data.append(0xa0 | UInt8(bytes.count))
            } else if bytes.count < 256 {
                data.append(contentsOf: [0xd9, UInt8(bytes.count)])
            } else {
                data.append(contentsOf: [0xda, UInt8(bytes.count >> 8), UInt8(bytes.count & 0xff)])
            }
            data.append(contentsOf: bytes)
        }
        return data
    }

    func testFindsCommandLinesInATaskStore() {
        let long = String(repeating: "x", count: 300)
        let first = ["builtin-SwiftDriver", "--", "/usr/bin/swiftc", "-module-name", "App", long]
        let second = ["builtin-SwiftDriver", "--", "/usr/bin/swiftc", "-module-name", "Widgets"]
        var store = Data([0x93, 0x01, 0x02, 0x03])
        store.append(array(first))
        store.append(Data([0xc0, 0xc3]))
        store.append(array(["Ld", "something else"]))
        store.append(array(second))
        XCTAssertEqual(MessagePackScanner.stringArrays(in: store, startingWith: "builtin-SwiftDriver"), [first, second])
    }

    func testIgnoresTheWordOutsideAnArray() {
        var store = Data([0xb3])
        store.append(Data("builtin-SwiftDriver".utf8))
        XCTAssertTrue(MessagePackScanner.stringArrays(in: store, startingWith: "builtin-SwiftDriver").isEmpty)
    }

    func testLinkTaskReadsItsFileLists() throws {
        let scratch = try Scratch()
        let list = try scratch.write("objects.LinkFileList", "/build/A.o\n/build/B.o\n")
        let task = LinkTask(outputPath: "/build/App.debug.dylib", arguments: ["clang", "-filelist", list, "-o", "/build/App.debug.dylib"], environment: [:], workingDirectory: "/")
        XCTAssertEqual(task.objectFiles(), ["/build/A.o", "/build/B.o"])
    }

    func testTargetNameComesFromTheBuildDirectory() {
        let intermediates = "/DD/Build/Intermediates.noindex/App.build/Debug-iphonesimulator"
        var module = SwiftModule(name: "My_App", triple: "arm64-apple-ios18.0-simulator", driverArguments: ["swiftc"],
                                 fileListPath: "\(intermediates)/My App.build/Objects-normal/arm64/My_App.SwiftFileList",
                                 outputFileMapPath: "\(intermediates)/My App.build/Objects-normal/arm64/My_App-OutputFileMap.json")
        XCTAssertEqual(module.targetName, "My App")
        // A path of another shape falls back to the module's name.
        module.outputFileMapPath = "/somewhere/My_App-OutputFileMap.json"
        XCTAssertEqual(module.targetName, "My_App")
    }
}
