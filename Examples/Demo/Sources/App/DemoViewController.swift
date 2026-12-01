import UIKit

/// Base class for the demo's screens, like an app's own base view controller. It is not `final`,
/// so `screenTitle()` and `rows()` are called through the class's vtable.
class DemoViewController: UIViewController {
    let stack = UIStackView()

    func screenTitle() -> String { "Screen" }

    func rows() -> [String] { [] }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        title = screenTitle()

        stack.axis = .vertical
        stack.spacing = Tokens.spacing
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 24),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
        ])
        for row in rows() {
            let label = UILabel()
            label.text = row
            label.numberOfLines = 0
            label.font = .preferredFont(forTextStyle: .body)
            stack.addArrangedSubview(label)
        }
    }
}
