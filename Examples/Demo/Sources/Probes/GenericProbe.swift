struct Box<Value> {
    var value: Value

    func show() -> String { "box-v1(\(value))" }
}

final class Cache<Key: Hashable, Value> {
    private var storage: [Key: Value] = [:]

    func set(_ value: Value, for key: Key) { storage[key] = value }

    func summary() -> String { "cache-v1 count=\(storage.count)" }
}

@MainActor
enum GenericProbe {
    static let held: Cache<String, Int> = {
        let cache = Cache<String, Int>()
        cache.set(1, for: "a")
        return cache
    }()

    static func describe() -> String {
        "\(Box(value: 7).show()) \(held.summary())"
    }
}
