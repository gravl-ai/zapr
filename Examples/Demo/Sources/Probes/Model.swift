/// A class with stored properties. One instance lives in `Registry` for the whole run.
/// A changed method body or a new method can be reloaded; a new stored property cannot,
/// because the old instance has no room for it.
@MainActor
final class Model {
    var count = 1
    var name = "model"

    func describe() -> String {
        "class-v1 \(name) \(count)"
    }
}

@MainActor
enum IdentityProbe {
    /// The instance made before a reload must still be a `Model` to code in other files, and a
    /// `Model` made now must be the same type.
    static func check() -> String {
        let old: AnyObject = Registry.shared.model
        let fresh = Model()
        let cast = (old as? Model) != nil
        let same = type(of: old) == type(of: fresh as AnyObject)
        return "cast=\(cast) same=\(same)"
    }
}
