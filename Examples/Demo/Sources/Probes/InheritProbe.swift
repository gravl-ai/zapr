@MainActor
final class Dog: Animal {
    override func sound() -> String { "dog-v1" }
}

@MainActor
enum InheritProbe {
    /// `Registry.shared.dog` was made at launch and is held as an `Animal`.
    static func describe() -> String {
        let held = Registry.shared.dog
        let fresh: Animal = Dog()
        return "held=\(held.sound())/\(held.legs()) fresh=\(fresh.sound())/\(fresh.legs())"
    }
}
