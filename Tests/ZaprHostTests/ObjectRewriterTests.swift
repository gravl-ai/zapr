import XCTest
@testable import ZaprHost

/// Checks the object rewriter on object files the real compiler writes.
final class ObjectRewriterTests: XCTestCase {
    private let types = """
    final class Cell { var text = "cell" }
    struct Row { var title: String }
    enum Mode { case light, dark }
    func isCell(_ object: AnyObject) -> Bool { object is Cell }
    func row(_ value: Any) -> Row? { value as? Row }
    func mode(_ value: Any) -> Mode? { value as? Mode }
    """
    private let user = """
    func makeErased() -> [Any] { [Row(title: "a"), Mode.dark] }
    func isRow(_ value: Any) -> Bool { value is Row }
    """

    private func compiled() throws -> (scratch: Scratch, types: Data, user: Data) {
        #if !arch(arm64)
        throw XCTSkip("the rewriter works on arm64 object files")
        #else
        let scratch = try Scratch()
        let outputs = try scratch.compile([try scratch.write("Types.swift", types), try scratch.write("User.swift", user)])
        return (scratch, try Data(contentsOf: URL(fileURLWithPath: outputs["Types.o"]!)), try Data(contentsOf: URL(fileURLWithPath: outputs["User.o"]!)))
        #endif
    }

    func testFindsTheTypesAnObjectDefines() throws {
        let objects = try compiled()
        XCTAssertEqual(ObjectRewriter.metadataDefinitions(in: objects.types), ["_$s6Sample4CellCN", "_$s6Sample3RowVN", "_$s6Sample4ModeON"])
        XCTAssertTrue(ObjectRewriter.metadataDefinitions(in: objects.user).isEmpty)
    }

    func testSendsReferencesToOwnTypesThroughSlots() throws {
        let objects = try compiled()
        let result = try XCTUnwrap(ObjectRewriter.rewrite(objects.types))
        XCTAssertEqual(Set(result.slots), ["_$s6Sample4CellCMf", "_$s6Sample3RowVMf", "_$s6Sample4ModeOMf"])
        XCTAssertEqual(result.skipped, 0)
    }

    func testSendsReferencesToTypesOfThePatchThroughSlots() throws {
        let objects = try compiled()
        XCTAssertNil(ObjectRewriter.rewrite(objects.user), "with no other object in the patch, the linker finds Row in the app")
        let patchTypes = ObjectRewriter.metadataDefinitions(in: objects.types)
        let result = try XCTUnwrap(ObjectRewriter.rewrite(objects.user, patchTypes: patchTypes))
        XCTAssertEqual(Set(result.slots), ["_$s6Sample3RowVN", "_$s6Sample4ModeON"])
    }

    /// The rewritten objects and the slots must still be object files the linker takes.
    func testRewrittenObjectsLink() throws {
        let objects = try compiled()
        let patchTypes = ObjectRewriter.metadataDefinitions(in: objects.types)
        let types = try XCTUnwrap(ObjectRewriter.rewrite(objects.types, patchTypes: patchTypes))
        let user = try XCTUnwrap(ObjectRewriter.rewrite(objects.user, patchTypes: patchTypes))
        let scratch = objects.scratch
        let typesPath = scratch.path.appendingPathComponent("Types.rewritten.o"), userPath = scratch.path.appendingPathComponent("User.rewritten.o")
        try types.object.write(to: URL(fileURLWithPath: typesPath))
        try user.object.write(to: URL(fileURLWithPath: userPath))
        let slots = try scratch.write("slots.s", ObjectRewriter.slotsAssembly(for: Array(Set(types.slots + user.slots)).sorted(), keptGlobals: ["_$s6Sample4nameSSvau"]))
        let output = scratch.path.appendingPathComponent("patch.dylib")
        // What the objects use from the Swift runtime is left for load time, as in a real patch.
        let link = try Shell.run("/usr/bin/xcrun", ["clang", "-dynamiclib", "-o", output, typesPath, userPath, slots, "-undefined", "dynamic_lookup"])
        XCTAssertTrue(link.succeeded, link.message)
        let symbols = try Shell.output("/usr/bin/xcrun", ["nm", output])
        XCTAssertTrue(symbols.contains("_zapr_slot$$s6Sample3RowVN"), symbols)
        let sections = try Shell.output("/usr/bin/xcrun", ["otool", "-l", output])
        XCTAssertTrue(sections.contains("__zapr_bind") && sections.contains("__zapr_keep"))
    }

    func testFindsGlobalAccessors() throws {
        #if !arch(arm64)
        throw XCTSkip("the rewriter works on arm64 object files")
        #else
        let scratch = try Scratch()
        let outputs = try scratch.compile([try scratch.write("Globals.swift", "let name = \"n\"\nenum Tokens { static let spacing = 8 }\n")])
        let accessors = ObjectRewriter.globalAccessors(in: try Data(contentsOf: URL(fileURLWithPath: outputs["Globals.o"]!)))
        XCTAssertEqual(accessors.count, 2, "\(accessors)")
        XCTAssertTrue(accessors.allSatisfy { $0.hasSuffix("vau") })
        #endif
    }

    func testLeavesOtherDataAlone() {
        XCTAssertNil(ObjectRewriter.rewrite(Data("not an object file".utf8)))
        XCTAssertTrue(ObjectRewriter.metadataDefinitions(in: Data()).isEmpty)
    }
}
