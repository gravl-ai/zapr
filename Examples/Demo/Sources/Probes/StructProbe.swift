struct Row {
    var title: String
    var weight: Int
}

@MainActor
enum StructProbe {
    static let stored: [Row] = [Row(title: "a", weight: 1), Row(title: "b", weight: 2)]

    static func describe() -> String {
        let total = stored.reduce(0) { $0 + $1.weight }
        let held = (Registry.shared.erasedRow as? Row)?.weight ?? -1
        return "struct-v1 rows=\(stored.count) total=\(total) held=\(held)"
    }
}
