enum Mode {
    case light
    case dark
}

@MainActor
enum EnumProbe {
    static let current = Mode.dark

    static func describe() -> String {
        let held = (Registry.shared.erasedMode as? Mode) == .dark
        switch current {
        case .light: return "enum-v1 light held=\(held)"
        case .dark: return "enum-v1 dark held=\(held)"
        }
    }
}
