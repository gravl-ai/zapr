import Foundation

/// Methods that are called by Objective-C selector, the way UIKit calls `viewDidLoad`.
@MainActor
final class Bridge: NSObject {
    static let shared = Bridge()

    @objc func greet() -> String { "objc-v1" }
}

@MainActor
enum ObjCProbe {
    static func describe() -> String {
        let held = Bridge.shared
        var parts: [String] = []
        for name in ["greet", "extra"] {
            let selector = NSSelectorFromString(name)
            if held.responds(to: selector), let value = held.perform(selector)?.takeUnretainedValue() as? String {
                parts.append("\(name)=\(value)")
            } else {
                parts.append("\(name)=none")
            }
        }
        return parts.joined(separator: " ")
    }
}
