enum AsyncProbe {
    static func value() async -> String {
        let part = await step(3)
        return "async-v1 \(part)"
    }

    private static func step(_ n: Int) async -> Int {
        await Task.yield()
        return n * 2
    }
}
