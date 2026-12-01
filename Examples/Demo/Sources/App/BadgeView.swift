import SwiftUI

struct BadgeView: View {
    let count: Int

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "bolt.fill")
            Text(SwiftUIProbe.label(count: count))
        }
        .font(.headline)
        .padding(12)
        .background(.yellow.opacity(0.25), in: RoundedRectangle(cornerRadius: 12))
    }
}

@MainActor
enum SwiftUIProbe {
    static func label(count: Int) -> String { "badge-v1 count=\(count)" }
}
