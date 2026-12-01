import XCTest
@testable import ZaprHost

/// Checks zapr's reading of `.swiftdeps` files against files the real compiler writes.
final class SwiftDepsTests: XCTestCase {
    private let library = """
    struct Greeter {
        var name: String
        func greeting() -> String { "hello " + name }
    }
    func topLevel(_ x: Int) -> Int { x + 1 }
    """
    private let user = """
    func useGreeter() -> String { Greeter(name: "a").greeting() }
    """
    private let bystander = """
    func unrelated() -> Int { 3 }
    """

    private func dependencies(library: String) throws -> (library: FileDependencies, user: FileDependencies, bystander: FileDependencies) {
        let scratch = try Scratch()
        let sources = [
            try scratch.write("Library.swift", library),
            try scratch.write("User.swift", user),
            try scratch.write("Bystander.swift", bystander),
        ]
        let outputs = try scratch.compile(sources)
        return (
            try FileDependencies(contentsOf: outputs["Library.swiftdeps"]!),
            try FileDependencies(contentsOf: outputs["User.swiftdeps"]!),
            try FileDependencies(contentsOf: outputs["Bystander.swiftdeps"]!)
        )
    }

    func testReadsWhatAFileProvides() throws {
        let deps = try dependencies(library: library)
        let provided = Set(deps.library.provides.values.map(\.key.description))
        XCTAssertTrue(provided.contains("top-level Greeter"), "\(provided)")
        XCTAssertTrue(provided.contains("top-level topLevel"), "\(provided)")
        XCTAssertNotNil(deps.library.interfaceHash)
        XCTAssertFalse(deps.user.depends.isEmpty)
    }

    func testBodyChangeReachesNoOtherFile() throws {
        let before = try dependencies(library: library)
        let after = try dependencies(library: library.replacingOccurrences(of: "\"hello \" + name", with: "\"goodbye \" + name"))
        XCTAssertTrue(FileDependencies.changedKeys(old: before.library, new: after.library).isEmpty)
    }

    func testChangedTypeReachesItsUsersOnly() throws {
        let before = try dependencies(library: library)
        let after = try dependencies(library: library.replacingOccurrences(of: "var name: String", with: "var name: String\n    var age = 0"))
        let changed = FileDependencies.changedKeys(old: before.library, new: after.library)
        XCTAssertFalse(changed.isEmpty)
        XCTAssertNotNil(before.user.uses(anyOf: changed), "User.swift makes a Greeter, so it must be compiled again")
        XCTAssertNil(before.bystander.uses(anyOf: changed), "Bystander.swift does not use Greeter")
    }

    func testChangedFunctionSignatureIsSeen() throws {
        let before = try dependencies(library: library)
        let after = try dependencies(library: library.replacingOccurrences(of: "func topLevel(_ x: Int) -> Int { x + 1 }", with: "func topLevel(_ x: Int, _ y: Int = 0) -> Int { x + y }"))
        let changed = FileDependencies.changedKeys(old: before.library, new: after.library)
        XCTAssertTrue(changed.values.contains { $0.description == "top-level topLevel" }, "\(changed.values.map(\.description))")
    }

    func testRejectsOtherFiles() {
        XCTAssertThrowsError(try FileDependencies(data: Data("not a swiftdeps file".utf8)))
    }

    func testReadableTypeName() {
        XCTAssertEqual(DependencyKey.readableType("6Sample7GreeterV"), "Sample.Greeter")
        XCTAssertEqual(DependencyKey.readableType("not mangled"), "not mangled")
    }
}
