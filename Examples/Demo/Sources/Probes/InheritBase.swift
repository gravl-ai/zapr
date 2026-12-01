/// A class that is not `final`: `sound()` and `legs()` are called through the vtable.
@MainActor
class Animal {
    func sound() -> String { "animal-v1" }

    func legs() -> Int { 4 }
}
