# Quickstart

From a clone to the first hot reload, one step at a time.

## What you need

- A Mac with Apple silicon.
- Xcode 16 or later. zapr is tested with Xcode 26.5 and Swift 6.3.
- An app that runs in the iOS Simulator, built in a debug configuration.

The app needs no package, no linker flag and no change to its project.

## 1. Install zapr

With npm, for every project on your Mac:

```sh
npm install -g @gravl/zapr
```

Or as a development dependency of one project, so that everyone who works on it gets the same
version. Run it with `npx zapr run`, or from a script in `package.json`:

```sh
npm install --save-dev @gravl/zapr     # or: yarn add --dev @gravl/zapr, pnpm add --save-dev @gravl/zapr
```

The package holds a prebuilt binary for Apple silicon and Intel Macs, and it has no
dependencies. It also installs on other systems, so it does not break `npm install` on a Linux
CI machine. There the `zapr` command only says that it needs macOS.

### From source, without Node

```sh
git clone https://github.com/gravl-ai/zapr
cd zapr
./Scripts/install.sh        # builds a release binary and copies it to ~/.local/bin
```

Pass a directory to install somewhere else: `./Scripts/install.sh /usr/local/bin`. The script
tells you when the directory is not on your `PATH`.

To build without installing, run `swift build -c release` and use `.build/release/zapr`.

## 2. Check your project

In the directory that holds your `.xcodeproj` or `.xcworkspace`:

```sh
zapr doctor
```

It prints one line for each thing zapr needs, and what it found. For the demo app of this
repository:

```
  ok    Apple silicon Mac
  ok    Xcode 26.5, Build version 17F42
  ok    project: ZaprDemo.xcodeproj
  ok    build plan: 1 Swift modules, 1 link steps
  ok    app ZaprDemo (dev.zapr.demo): code in ZaprDemo.debug.dylib; reloadable modules: ZaprDemo (24 files)
  ok    ZaprDemo: new files are picked up in Sources
  ok    simulator: iPhone 17 Pro (26.5) (booted)
```

A project that was never built gets `fail  the project has not been built`. That one is fine:
the next step builds it.

## 3. Run the app

```sh
zapr run
```

zapr builds the app with `xcodebuild`, installs it in the simulator, starts it and watches your
sources. The app's own output is printed in the same terminal.

```
zapr simulator: iPhone 17 Pro
zapr building MyApp with xcodebuild
zapr built in 68.40s
zapr MyApp is running (1.63s)
zapr watching MyApp (412 files). Save a .swift file to reload. r relaunches, b builds with Xcode, q quits.
```

A workspace, or a scheme whose name differs from the project's, needs a flag:
`zapr run --workspace MyApp.xcworkspace --scheme MyApp`. The [CLI reference](./cli.md) lists
every option.

## 4. Change some code

Edit the body of a function and save.

```
zapr reloaded HomeViewController.swift in 0.86s
     compile 0.64s, link 0.20s, swap 23ms; 180 functions replaced
```

The new code is in the app now, and it runs the next time something calls it. A screen that is
already on display was built by the old code, so one more step makes the change show at once.

## 5. Redraw the screen after a reload

zapr posts a notification after every reload. Add an observer in a debug build, and build the
visible screen again there:

```swift
#if DEBUG
NotificationCenter.default.addObserver(forName: Notification.Name("ZaprDidPatch"), object: nil, queue: .main) { _ in
    // Build the visible screen again.
}
#endif
```

[Redrawing the screen](./redrawing.md) has working code for UIKit and SwiftUI. An app that is
already set up for InjectionIII, InjectionNext or the Inject package needs nothing: zapr posts
their notification too.

## 6. Start faster the next time

```sh
zapr run --no-build
```

This skips `xcodebuild`. zapr takes Xcode's last build, compiles the Swift files you edited,
added or deleted since, links and starts the app. Use it when nothing but Swift code of the app
changed. If something else changed, zapr names it when it starts, and `b` builds it.

## Try it on the demo app

The repository has a small app that zapr's own tests use. Its project is made from
`project.yml`, so it needs [XcodeGen](https://github.com/yonaskolb/XcodeGen):

```sh
brew install xcodegen
cd Examples/Demo
zapr run
```

Edit any file under `Examples/Demo/Sources` and save.

## Next

- [What each change does](./changes.md): which changes hot reload and which relaunch.
- [Limits and troubleshooting](./troubleshooting.md): what zapr does not do, and what to do
  when a reload does not show.
- [How it works](./how-it-works.md): the design, step by step.
