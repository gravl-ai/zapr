/// Long-lived state. It is made once at launch, so objects in it exist before any reload.
/// `launchCounter` goes up by one on each reload that keeps the process alive, and starts
/// again from 1 when the app is relaunched.
@MainActor
final class Registry {
    static let shared = Registry()

    let model = Model()
    private(set) var launchCounter = 0
    private(set) var dog: Animal = Dog()
    private(set) var shape: any Shape = Circle()
    /// Values with their type erased. Code in the files that declare `Row`, `Mode` and `Cell`
    /// casts them back, and that must work when those files have been reloaded.
    let erasedRow: Any = Row(title: "held", weight: 9)
    let erasedMode: Any = Mode.dark
    let erasedCell: AnyObject = CellFactory.make()

    func bootstrap() {
        launchCounter = 0
    }

    func tick() -> Int {
        launchCounter += 1
        return launchCounter
    }
}
