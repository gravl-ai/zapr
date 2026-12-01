/// `CrossFileB` calls into this file. A changed signature here means `CrossFileB.swift` must be
/// recompiled too, though nobody saved it.
enum CrossFileA {
    static func compute(_ x: Int) -> Int {
        x * 2
    }
}
