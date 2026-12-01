import Foundation

/// Prints one `PROBE name=value` line per probe. zapr's end-to-end tests edit the probe files and
/// read these lines back from the app's console to check that the new code is the code that runs.
@MainActor
enum ProbeRunner {
    static func runAll(reason: String) {
        var lines: [(String, String)] = []
        lines.append(("body", BodyProbe.value()))
        lines.append(("private", PrivateProbe.shared.run()))
        lines.append(("closure.stored", PrivateProbe.shared.storedClosure()))
        lines.append(("closure.fresh", ClosureProbe.fresh()))
        lines.append(("static", "\(Int(Tokens.spacing))"))
        lines.append(("class", Registry.shared.model.describe()))
        lines.append(("identity", IdentityProbe.check()))
        lines.append(("cell", CellProbe.describe()))
        lines.append(("struct", StructProbe.describe()))
        lines.append(("enum", EnumProbe.describe()))
        lines.append(("cross", CrossFileB.value()))
        lines.append(("protocol", ProtocolProbe.describe()))
        lines.append(("inherit", InheritProbe.describe()))
        lines.append(("objc", ObjCProbe.describe()))
        lines.append(("generic", GenericProbe.describe()))
        lines.append(("swiftui", SwiftUIProbe.label(count: 1)))
        lines.append(("state", "\(Registry.shared.tick())"))
        for (name, value) in lines {
            print("PROBE \(name)=\(value)")
        }
        Task {
            let value = await AsyncProbe.value()
            print("PROBE async=\(value)")
            print("PROBE-END \(reason)")
        }
    }
}
