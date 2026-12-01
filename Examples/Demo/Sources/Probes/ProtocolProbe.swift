protocol Shape {
    var sides: Int { get }
    func label() -> String
}

extension Shape {
    func label() -> String { "shape-v1 sides=\(sides)" }
}

struct Circle: Shape {
    var sides: Int { 0 }
}

struct Square: Shape {
    var sides: Int { 4 }
    func label() -> String { "square-v1" }
}

@MainActor
enum ProtocolProbe {
    static func describe() -> String {
        let fresh: [any Shape] = [Circle(), Square()]
        let old = Registry.shared.shape
        return (fresh.map { $0.label() } + ["held:" + old.label()]).joined(separator: ",")
    }
}
