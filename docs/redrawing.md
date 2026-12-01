# Redrawing the screen

After a reload, new code runs the next time it is called. A screen that is already on display
was built by the old code, so the app must build it again to show the change.

zapr does not guess how your app builds its screens. It posts a notification on the main thread
after every reload, and the app decides what to redraw.

## The notification

| Name | When |
| --- | --- |
| `ZaprDidPatch` | After every reload, on the main thread |
| `INJECTION_BUNDLE_NOTIFICATION` | At the same moment, for apps set up for InjectionIII or InjectionNext |

A relaunch posts nothing: the app starts again and builds every screen with the new code.

## UIKit

Observe the notification in a debug build and build the visible screen again:

```swift
#if DEBUG
import UIKit

@MainActor
enum Reloader {
    static func start() {
        NotificationCenter.default.addObserver(
            forName: Notification.Name("ZaprDidPatch"),
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { rebuildVisibleScreen() }
        }
    }

    private static func rebuildVisibleScreen() {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let root = scenes.flatMap(\.windows).first { $0.isKeyWindow }?.rootViewController
        guard let navigation = root as? UINavigationController,
              let old = navigation.topViewController
        else { return }
        // Put a new instance of the screen in the place of the old one.
        var stack = navigation.viewControllers
        stack[stack.count - 1] = makeScreen(like: old)
        navigation.setViewControllers(stack, animated: false)
    }
}
#endif
```

Call `Reloader.start()` once, when the app starts. `makeScreen(like:)` stands for whatever your
app uses to make a screen: a router, a factory, or `type(of: old).init()` when screens have an
initializer with no arguments.

### The short way, and its two traps

The demo app takes a shorter way: it sets the screen's `view` to `nil`, so that UIKit runs
`loadView` and `viewDidLoad` again on the same view controller. See
[Reloader.swift](../Examples/Demo/Sources/App/Reloader.swift). It needs no factory, and it has
two traps:

- **Code in `init` does not run again.** A title set in `init` keeps its old text.
- **Stored properties keep what they hold.** A stack view kept in a `let` gets its arranged
  subviews added a second time. A flag such as "already shown" stops the content from being
  built at all, and the screen stays blank.

A screen that builds everything inside `viewDidLoad`, and keeps no such state, is safe. Making a
new instance has neither trap, so use that where the app can make a screen from a route or a
factory.

## SwiftUI

Change a piece of observed state in the handler, so that the views that read it compute their
`body` again:

```swift
#if DEBUG
import SwiftUI

@MainActor
final class ReloadCounter: ObservableObject {
    static let shared = ReloadCounter()
    @Published var count = 0

    private init() {
        NotificationCenter.default.addObserver(
            forName: Notification.Name("ZaprDidPatch"),
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { ReloadCounter.shared.count += 1 }
        }
    }
}
#endif
```

Read it at the root of the app, and give the root an identity that changes with it:

```swift
struct RootView: View {
    #if DEBUG
    @ObservedObject private var reloads = ReloadCounter.shared
    #endif

    var body: some View {
        content
            #if DEBUG
            .id(reloads.count)
            #endif
    }
}
```

`.id` makes SwiftUI build the views under it again, so their `@State` starts over. Leave it out
to keep that state: reading `reloads.count` in `body` is then enough for the views to compute
their `body` again with the new code.

## Apps set up for InjectionIII or InjectionNext

zapr also posts `INJECTION_BUNDLE_NOTIFICATION`, the notification those tools post. An app that
already redraws on it, with its own code or with the
[Inject](https://github.com/krzysztofzablocki/Inject) package, works with zapr unchanged.

Two hot reloaders must not replace the same functions. So while zapr runs an app, the app's
call that loads the InjectionNext or InjectionIII bundle does nothing, and zapr says so once in
the log. The linker flag `-Xlinker -interposable` that those tools need is not needed by zapr.
It does no harm if you keep it.

## What a redraw does not reach

- **Closures that already exist keep their body.** Building the screen again makes its closures
  again, which is one more reason to redraw.
- **A function that is running finishes with its old body.** This includes an `async` function
  that is suspended at an `await` when the reload happens.

[Limits and troubleshooting](./troubleshooting.md) has the full list.
