import Foundation

/// What zapr reads from a project file.
enum XcodeProject {
    /// A folder that Xcode keeps in sync with the disk for one target (Xcode 16's "folders";
    /// `type: syncedFolder` in XcodeGen). Every `.swift` file in it is part of the target with no
    /// change to the project, so zapr can compile a new one at once.
    struct SyncedFolder: Equatable {
        var path: String
        /// Files and folders in it that the project keeps out of the target, as full paths.
        var excluded: [String] = []

        func includes(_ file: String) -> Bool {
            guard file.hasPrefix(path + "/") else { return false }
            return !excluded.contains { file == $0 || file.hasPrefix($0 + "/") }
        }

        /// Directories that Xcode treats as one item. A `.swift` file inside is not compiled.
        private static let opaqueExtensions: Set<String> = [
            "xcassets", "bundle", "framework", "xcframework", "playground", "docc", "app", "appex",
            "xcdatamodeld", "xcdatamodel", "scnassets", "xcstickers", "xcodeproj", "xcworkspace",
        ]

        /// The `.swift` files in the folder that belong to the target.
        func swiftFiles() -> [String] {
            guard let enumerator = FileManager.default.enumerator(atPath: path) else { return [] }
            var files: [String] = []
            while let relative = enumerator.nextObject() as? String {
                let name = relative.lastPathComponent
                let full = path.appendingPathComponent(relative)
                if enumerator.fileAttributes?[.type] as? FileAttributeType == .typeDirectory {
                    if name.hasPrefix(".") || Self.opaqueExtensions.contains(name.pathExtension.lowercased()) || !includes(full + "/x") {
                        enumerator.skipDescendants()
                    }
                } else if name.pathExtension == "swift", !name.hasPrefix("."), includes(full) {
                    files.append(full)
                }
            }
            return files.sorted()
        }
    }

    /// The synced folders of each target of a project.
    static func syncedFolders(projectPath: String) -> [String: [SyncedFolder]] {
        let file = projectPath.appendingPathComponent("project.pbxproj")
        guard let data = FileManager.default.contents(atPath: file),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let objects = plist["objects"] as? [String: [String: Any]],
              let rootID = plist["rootObject"] as? String,
              let root = objects[rootID]
        else { return [:] }
        let projectDirectory = projectPath.deletingLastPathComponent
            .appendingPathComponent(root["projectDirPath"] as? String ?? "")

        var parents: [String: String] = [:]
        for (id, object) in objects {
            for child in object["children"] as? [String] ?? [] { parents[child] = id }
        }
        func resolve(_ id: String, depth: Int = 0) -> String {
            guard depth < 64, let object = objects[id] else { return projectDirectory }
            let path = object["path"] as? String ?? ""
            switch object["sourceTree"] as? String {
            case "<absolute>": return path
            case "SOURCE_ROOT": return projectDirectory.appendingPathComponent(path)
            default:
                let base = parents[id].map { resolve($0, depth: depth + 1) } ?? projectDirectory
                return path.isEmpty ? base : base.appendingPathComponent(path)
            }
        }

        var result: [String: [SyncedFolder]] = [:]
        for (targetID, object) in objects where object["isa"] as? String == "PBXNativeTarget" {
            guard let name = object["name"] as? String else { continue }
            let groups = object["fileSystemSynchronizedGroups"] as? [String] ?? []
            let folders = groups.map { group -> SyncedFolder in
                var folder = SyncedFolder(path: resolve(group).resolvedPath)
                // An exception set names the files of the folder that are not in one target.
                for exception in objects[group]?["exceptions"] as? [String] ?? [] {
                    guard let set = objects[exception], set["target"] as? String == targetID else { continue }
                    folder.excluded += (set["membershipExceptions"] as? [String] ?? []).map { folder.path.appendingPathComponent($0) }
                }
                return folder
            }
            if !folders.isEmpty { result[name] = folders }
        }
        return result
    }

    /// The project or workspace in `directory`, when there is exactly one obvious choice.
    static func find(in directory: String) -> String? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        let workspaces = names.filter { $0.hasSuffix(".xcworkspace") }.sorted()
        let projects = names.filter { $0.hasSuffix(".xcodeproj") }.sorted()
        if workspaces.count == 1 { return directory.appendingPathComponent(workspaces[0]) }
        if projects.count == 1 { return directory.appendingPathComponent(projects[0]) }
        return nil
    }

    /// The `.xcodeproj` files that belong to `path` (a project, or a workspace that lists projects).
    static func projects(of path: String) -> [String] {
        guard path.hasSuffix(".xcworkspace") else { return [path] }
        let data = path.appendingPathComponent("contents.xcworkspacedata")
        guard let text = try? String(contentsOfFile: data, encoding: .utf8) else { return [] }
        let directory = path.deletingLastPathComponent
        var projects: [String] = []
        for piece in text.components(separatedBy: "location = \"").dropFirst() {
            guard let location = piece.split(separator: "\"").first.map(String.init), location.hasSuffix(".xcodeproj") else { continue }
            let relative = location.split(separator: ":", maxSplits: 1).last.map(String.init) ?? location
            projects.append(relative.hasPrefix("/") ? relative : directory.appendingPathComponent(relative))
        }
        return projects
    }
}
