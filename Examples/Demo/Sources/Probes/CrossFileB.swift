enum CrossFileB {
    static func value() -> String {
        "cross-v1 \(CrossFileA.compute(21))"
    }
}
