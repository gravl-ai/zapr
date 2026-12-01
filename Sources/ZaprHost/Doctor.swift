import Foundation

/// `zapr doctor`: checks that zapr can work with a project, and says what it found.
public enum Doctor {
    public static func run(options: RunOptions) throws -> Bool {
        var healthy = true
        func ok(_ text: String) { print("  ok    " + text) }
        func bad(_ text: String) {
            print("  fail  " + text)
            healthy = false
        }

        #if arch(arm64)
        ok("Apple silicon Mac")
        #else
        bad("this Mac is not Apple silicon. zapr can relaunch the app fast, but hot reload needs an arm64 simulator.")
        #endif

        if let xcode = try? Shell.output("/usr/bin/xcodebuild", ["-version"]) {
            ok(xcode.replacingOccurrences(of: "\n", with: ", "))
        } else {
            bad("xcodebuild does not run. Install Xcode and run `xcode-select -s`.")
        }

        let directory = options.directory.resolvedPath
        guard let project = options.projectPath.map({ $0.hasPrefix("/") ? $0 : directory.appendingPathComponent($0) }) ?? XcodeProject.find(in: directory) else {
            bad("no single .xcodeproj or .xcworkspace in \(directory). Pass --project.")
            return false
        }
        ok("project: \(project.lastPathComponent)")

        guard let derivedData = options.derivedData?.resolvedPath ?? DerivedData.locate(projectPath: project.resolvedPath) else {
            bad("the project has not been built. `zapr run` builds it.")
            return false
        }
        do {
            let description = try BuildDescription.load(derivedData: derivedData)
            ok("build plan: \(description.modules.count) Swift modules, \(description.links.count) link steps")
            let apps = description.simulatorApps()
            if apps.isEmpty { bad("the last build made no simulator app. Build for a simulator.") }
            for app in apps {
                let modules = description.modules(linkedInto: app)
                let files = modules.compactMap { try? String(contentsOfFile: $0.fileListPath, encoding: .utf8).split(separator: "\n").count }.reduce(0, +)
                ok("app \(app.name) (\(app.bundleIdentifier)): code in \(app.binaryName); reloadable modules: \(modules.map(\.name).joined(separator: ", ")) (\(files) files)")
            }
            for sub in XcodeProject.projects(of: project) {
                for (target, folders) in XcodeProject.syncedFolders(projectPath: sub).sorted(by: { $0.key < $1.key }) {
                    ok("\(target): new files are picked up in \(folders.map(\.path.lastPathComponent).joined(separator: ", "))")
                }
            }
        } catch {
            bad("\(error)")
        }
        if let device = try? Simulator.pick(options.device) {
            ok("simulator: \(device.name)\(device.isBooted ? " (booted)" : "")")
        } else {
            bad("no iPhone simulator. Add one in Xcode > Window > Devices and Simulators.")
        }
        return healthy
    }
}
