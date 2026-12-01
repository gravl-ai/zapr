import XCTest
@testable import ZaprHost

final class XcodeProjectTests: XCTestCase {
    /// A project with one synced folder, `Sources`, that two targets share. The `App` target
    /// leaves one file and one folder of it out.
    private func makeProject(in scratch: Scratch) throws -> String {
        let objects: [String: [String: Any]] = [
            "ROOT": ["isa": "PBXProject", "mainGroup": "MAIN", "targets": ["APP", "WIDGET"]],
            "MAIN": ["isa": "PBXGroup", "children": ["FOLDER"], "sourceTree": "<group>"],
            "FOLDER": ["isa": "PBXFileSystemSynchronizedRootGroup", "path": "Sources", "sourceTree": "<group>", "exceptions": ["EXCEPT"]],
            "EXCEPT": ["isa": "PBXFileSystemSynchronizedBuildFileExceptionSet", "target": "APP",
                       "membershipExceptions": ["Docs/Notes.swift", "Old"]],
            "APP": ["isa": "PBXNativeTarget", "name": "App", "fileSystemSynchronizedGroups": ["FOLDER"]],
            "WIDGET": ["isa": "PBXNativeTarget", "name": "Widget", "fileSystemSynchronizedGroups": ["FOLDER"]],
        ]
        let project = scratch.path.appendingPathComponent("App.xcodeproj")
        try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: ["rootObject": "ROOT", "objects": objects], format: .xml, options: 0)
        try data.write(to: URL(fileURLWithPath: project.appendingPathComponent("project.pbxproj")))
        for file in ["A.swift", "Sub/B.swift", "Docs/Notes.swift", "Old/C.swift", "Assets.xcassets/X.swift", ".hidden/D.swift", "Sub/readme.md"] {
            let path = scratch.path.appendingPathComponent("Sources").appendingPathComponent(file)
            try FileManager.default.createDirectory(atPath: path.deletingLastPathComponent, withIntermediateDirectories: true)
            try "".write(toFile: path, atomically: true, encoding: .utf8)
        }
        return project
    }

    func testSyncedFolderListsTheSwiftFilesOfATarget() throws {
        let scratch = try Scratch()
        let folders = XcodeProject.syncedFolders(projectPath: try makeProject(in: scratch))
        let sources = scratch.path.resolvedPath.appendingPathComponent("Sources")
        func names(_ target: String) -> [String] {
            (folders[target]?.first?.swiftFiles() ?? []).map { String($0.dropFirst(sources.count + 1)) }
        }
        XCTAssertEqual(folders["App"]?.first?.path, sources)
        // Not the excluded file, the excluded folder, the asset catalog or the hidden directory.
        XCTAssertEqual(names("App"), ["A.swift", "Sub/B.swift"])
        // The exceptions are the App target's own.
        XCTAssertEqual(names("Widget"), ["A.swift", "Docs/Notes.swift", "Old/C.swift", "Sub/B.swift"])
    }

    func testSyncedFolderKnowsWhatItIncludes() {
        let folder = XcodeProject.SyncedFolder(path: "/p/Sources", excluded: ["/p/Sources/Old", "/p/Sources/Docs/Notes.swift"])
        XCTAssertTrue(folder.includes("/p/Sources/New.swift"))
        XCTAssertTrue(folder.includes("/p/Sources/Docs/Other.swift"))
        XCTAssertFalse(folder.includes("/p/Sources/Old/C.swift"))
        XCTAssertFalse(folder.includes("/p/Sources/Docs/Notes.swift"))
        XCTAssertFalse(folder.includes("/p/SourcesElsewhere/New.swift"))
    }
}
