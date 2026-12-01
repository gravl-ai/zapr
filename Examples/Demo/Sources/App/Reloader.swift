import UIKit

/// What an app does when zapr swaps new code in. It needs no zapr library: zapr posts a plain
/// notification, and the app decides what to redraw.
@MainActor
enum Reloader {
    private(set) static var patches = 0

    static func start() {
        NotificationCenter.default.addObserver(
            forName: Notification.Name("ZaprDidPatch"),
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                patches += 1
                rebuildVisibleScreen()
                ProbeRunner.runAll(reason: "patch")
            }
        }
    }

    /// Rebuilds the top screen by running `loadView` and `viewDidLoad` again, so layout code and
    /// closures made in `viewDidLoad` come from the new code.
    private static func rebuildVisibleScreen() {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let root = scenes.flatMap(\.windows).first { $0.isKeyWindow }?.rootViewController
        guard let navigation = root as? UINavigationController,
              let screen = navigation.topViewController as? DemoViewController,
              screen.isViewLoaded,
              let old = screen.view
        else { return }
        let container = old.superview
        let index = container?.subviews.firstIndex(of: old)
        screen.view = nil
        guard let fresh = screen.view else { return }
        fresh.frame = old.frame
        fresh.autoresizingMask = old.autoresizingMask
        if let container { container.insertSubview(fresh, at: index ?? container.subviews.count) }
        old.removeFromSuperview()
    }
}
