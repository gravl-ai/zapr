import SwiftUI
import UIKit

final class HomeViewController: DemoViewController {
    private var taps = 0
    private let button = UIButton(type: .system)

    override func screenTitle() -> String { "zapr demo" }

    override func rows() -> [String] {
        [
            "Edit any file under Examples/Demo/Sources and save.",
            "Greeting: \(BodyProbe.value())",
            "Spacing token: \(Int(Tokens.spacing))",
            "Taps: \(taps)",
        ]
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        button.setTitle(buttonTitle(), for: .normal)
        button.addAction(UIAction { [weak self] _ in self?.tapped() }, for: .touchUpInside)
        stack.addArrangedSubview(button)

        let badge = UIHostingController(rootView: BadgeView(count: taps))
        addChild(badge)
        stack.addArrangedSubview(badge.view)
        badge.didMove(toParent: self)
    }

    private func buttonTitle() -> String { "Tap me" }

    private func tapped() {
        taps += 1
        print("DEMO tapped taps=\(taps)")
    }
}
