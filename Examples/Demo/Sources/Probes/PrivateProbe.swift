/// A private method, and a closure that was made before the change and is still held.
/// The closure's own body is old code, but the private method it calls must be the new one.
@MainActor
final class PrivateProbe {
    static let shared = PrivateProbe()

    private(set) var storedClosure: () -> String = { "unset" }

    init() {
        storedClosure = { [unowned self] in self.helper() }
    }

    func run() -> String {
        helper()
    }

    private func helper() -> String {
        "private-v1"
    }
}

@MainActor
enum ClosureProbe {
    /// A closure made on every call, so it always comes from the newest code.
    static func fresh() -> String {
        let make: () -> String = { "closure-v1" }
        return make()
    }
}
