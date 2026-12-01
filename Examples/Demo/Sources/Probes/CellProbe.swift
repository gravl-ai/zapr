/// The table view pattern: a cell class and the code that casts to it live in one file, while
/// the cells are made somewhere else (by UIKit, from the class that was registered).
@MainActor
final class Cell {
    var text = "cell"
}

@MainActor
enum CellProbe {
    static func describe() -> String {
        // `CellFactory` is in another file, so the cells it makes come from code that is never
        // reloaded together with this file.
        let dequeued: AnyObject = CellFactory.make()
        let fresh = (dequeued as? Cell) != nil
        let held = (Registry.shared.erasedCell as? Cell) != nil
        return "cell-v1 fresh=\(fresh) held=\(held)"
    }
}
