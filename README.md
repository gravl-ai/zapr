<img src="https://cdn.jsdelivr.net/npm/@gravl/zapr/assets/icon.svg" width="64" height="64" alt="">

# zapr

Fast refresh for Swift apps in the iOS Simulator. Save a file, and the running app has the new
code in about a second, with its state kept.

**[Quickstart](https://github.com/gravl-ai/zapr/blob/main/docs/quickstart.md)** · **[How it works](https://github.com/gravl-ai/zapr/blob/main/docs/how-it-works.md)** · **[Contributing](https://github.com/gravl-ai/zapr/blob/main/CONTRIBUTING.md)** · **[npm](https://www.npmjs.com/package/@gravl/zapr)**

- **Nothing to add to the app.** No package, no linker flag and no change to the project. zapr
  puts its runtime into the app when it starts it.
- **It reads Xcode's build plan, not a build log.** zapr knows the exact compile command of
  every file, also of one that Xcode did not compile in its last build, and of a new one.
- **A changed signature takes one save.** zapr reads the compiler's dependency records, and
  compiles the files that use what changed.
- **A type stays one type.** `as?` casts and `is` checks work across a reload, for objects made
  before it and after it.
- **A change it cannot swap in is a relaunch, not a build.** For a new stored property or enum
  case, zapr links the app by itself and starts it again in a few seconds.
- **It refuses before it breaks.** The runtime checks the memory layout of every type in a
  patch, and changes nothing in the app when one differs.

## Quickstart

zapr needs a Mac with Apple silicon and Xcode 16 or later.

```sh
npm install -g @gravl/zapr
```

Then, in the directory that holds your `.xcodeproj` or `.xcworkspace`:

```sh
zapr run
```

zapr builds the app once with `xcodebuild`, starts it in the simulator and watches your
sources. From then on, every save goes into the running app:

```
zapr simulator: iPhone 17 Pro
zapr building MyApp with xcodebuild
zapr built in 68.40s
zapr MyApp is running (1.63s)
zapr watching MyApp (1500 files). Save a .swift file to reload. r relaunches, b builds with Xcode, q quits.

zapr reloaded HomeViewController.swift in 0.86s
     compile 0.64s, link 0.20s, swap 23ms; 180 functions replaced

     CartScreens.swift recompiled: it uses type MyApp.CartController
zapr relaunching: stored properties of CartController changed (added `retryCount`)
     linked MyApp.debug.dylib in 1.82s
zapr MyApp is running (2.43s)
```

`zapr doctor` checks that zapr can work with your project and prints what it found. The
[quickstart](https://github.com/gravl-ai/zapr/blob/main/docs/quickstart.md) takes each step in turn, with the other ways to install:
as a development dependency of one project, or from source without Node.

## Redraw the screen after a reload

New code runs the next time it is called. A screen that is already on display was built by the
old code, so the app builds it again when zapr says that a reload happened:

```swift
#if DEBUG
NotificationCenter.default.addObserver(forName: Notification.Name("ZaprDidPatch"), object: nil, queue: .main) { _ in
    // Build the visible screen again.
}
#endif
```

zapr posts the notification on the main thread after every reload. It needs no import: the
name is a plain string. See [Redrawing the screen](https://github.com/gravl-ai/zapr/blob/main/docs/redrawing.md) for working UIKit and
SwiftUI code, and for the two traps of running `viewDidLoad` a second time.

## Hot reload, relaunch, or a build

zapr picks the fastest answer that is safe, after it has compiled the change:

| Change | Result |
| --- | --- |
| The body of a function, method, initializer, getter or `didSet` | Hot reload |
| A new function, method or computed property | Hot reload |
| A changed signature | Hot reload. The files that call it are compiled again too. |
| A new file, or a deleted one | Hot reload |
| A new stored property, enum case or protocol requirement | Relaunch, in a few seconds |
| A compile error | Nothing changes. The app keeps the last good code. |
| An asset, the project file, a package, an app extension | zapr tells you. `b` builds with Xcode. |

A relaunch links the app from the object files zapr already has. It does not run `xcodebuild`
and does not install the app again. See [What each change does](https://github.com/gravl-ai/zapr/blob/main/docs/changes.md) for every
case, and for what a reload keeps: objects, type identity, and the static variables of files
you did not edit.

## Start without a build

```sh
zapr run --no-build
```

This skips `xcodebuild`. zapr takes Xcode's last build, compiles the Swift files you edited,
added or deleted since, links and starts the app. When something else changed since that build
(an asset, the project file, code of another target), zapr names it. See
[Starting without a build](https://github.com/gravl-ai/zapr/blob/main/docs/changes.md#starting-without-a-build).

## Coming from InjectionIII or InjectionNext

zapr also posts `INJECTION_BUNDLE_NOTIFICATION`, the notification those tools post. An app that
already redraws on it, with its own code or with the
[Inject](https://github.com/krzysztofzablocki/Inject) package, works with zapr unchanged. The
`-interposable` linker flag is not needed, and does no harm if you keep it. See
[Apps set up for InjectionIII or InjectionNext](https://github.com/gravl-ai/zapr/blob/main/docs/redrawing.md#apps-set-up-for-injectioniii-or-injectionnext).

## How fast

Measured on an Apple M5 with Xcode 26.5, on a large app: more than 1,500 Swift files in one
module.

| Change | What zapr does | Time |
| --- | --- | --- |
| A function body | Hot reload | 0.9 s (2 s for the first one of a session) |
| A new stored property in a screen | Compiles 2 files, links, relaunches | 1.8 s to link, then the app's own start-up |
| A new method in a base class that most screens inherit | Compiles the several hundred files that use the class, links, relaunches | About 20 s to compile, 1.3 s to link |

One incremental `xcodebuild` of the same project took about 70 s when it was measured for
comparison. On the small demo app in this repository, a reload takes 0.3 s to 0.6 s.

## How it works

1. zapr reads the exact compiler and linker commands of your app from the build plan that Xcode
   keeps in DerivedData.
2. On a save, it compiles the changed file with the Swift compiler directly, and reads the
   compiler's dependency record to find which other files the change reaches.
3. It links the new object files into a small dylib, and the runtime inside the app loads it.
4. The runtime checks that no type changed its memory layout. If one did, it refuses, and zapr
   relaunches the app.
5. Otherwise it makes each old function jump to its new version. Every caller is covered:
   private functions, closures that already exist, vtables, protocol witness tables and
   Objective-C method tables.

[How it works](https://github.com/gravl-ai/zapr/blob/main/docs/how-it-works.md) explains each step, and why it is done that way.

## Limits

zapr works in the iOS Simulator on Apple silicon, on the Swift code of the app itself. Swift
packages, app extensions and resources need a build with Xcode, and zapr says so when one
changes. A closure that already exists keeps its old body, and a function that is running
finishes with it. See [Limits and troubleshooting](https://github.com/gravl-ai/zapr/blob/main/docs/troubleshooting.md).

## Docs

- **Start:** [Quickstart](https://github.com/gravl-ai/zapr/blob/main/docs/quickstart.md) · [Redrawing the screen](https://github.com/gravl-ai/zapr/blob/main/docs/redrawing.md)
- **Reference:** [What each change does](https://github.com/gravl-ai/zapr/blob/main/docs/changes.md) · [CLI](https://github.com/gravl-ai/zapr/blob/main/docs/cli.md) · [Limits and troubleshooting](https://github.com/gravl-ai/zapr/blob/main/docs/troubleshooting.md)
- **Design:** [How it works](https://github.com/gravl-ai/zapr/blob/main/docs/how-it-works.md)

## In this repo

| Path | What it is |
| --- | --- |
| [`Sources/zapr`](https://github.com/gravl-ai/zapr/tree/main/Sources/zapr) | The command line: `zapr run` and `zapr doctor` |
| [`Sources/ZaprHost`](https://github.com/gravl-ai/zapr/tree/main/Sources/ZaprHost) | The tool: reads the build plan, compiles, links, runs the session |
| [`Sources/ZaprHost/Resources/zapr_runtime.m`](https://github.com/gravl-ai/zapr/blob/main/Sources/ZaprHost/Resources/zapr_runtime.m) | The runtime that zapr puts into the app |
| [`Examples/Demo`](https://github.com/gravl-ai/zapr/tree/main/Examples/Demo) | A small app with one probe for each kind of change |
| [`Tests/`](https://github.com/gravl-ai/zapr/tree/main/Tests) | Unit tests, and end-to-end tests that drive the demo app in a simulator |
| [`docs/`](https://github.com/gravl-ai/zapr/tree/main/docs) | The documentation |

[CONTRIBUTING.md](https://github.com/gravl-ai/zapr/blob/main/CONTRIBUTING.md) says how to run the tests and open a pull request.

## License

[Apache-2.0](https://github.com/gravl-ai/zapr/blob/main/LICENSE)
