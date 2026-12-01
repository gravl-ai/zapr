# Limits and troubleshooting

## Limits

- **Simulator on Apple silicon only.** zapr changes the app's code in memory, which a device
  does not allow. On an Intel Mac, zapr relaunches the app on every change.
- **Closures that already exist keep their body.** A closure made before a reload runs the body
  it was made with. What it calls is new: an old closure that calls `self.update()` runs the
  new `update()`. Closures made after the reload are new.
- **A function that is running finishes with its old body.** This includes an `async` function
  that is suspended at an `await` when the reload happens.
- **One app, its own Swift modules.** zapr reloads the Swift modules whose object files Xcode
  links straight into the app. Code in Swift packages, frameworks, app extensions and watch
  apps needs a build with Xcode (`b`).
- **New files** are picked up only in folders that Xcode syncs with the disk: the folders of
  Xcode 16, or `type: syncedFolder` in XcodeGen. In a project with file references, add the
  file to the target and press `b`.
- **Static variables of a file you edit are made again.** A singleton declared in that file is
  a new object after the reload.
- **zapr reads Xcode's build plan**, which Xcode keeps in DerivedData in a format of its own. A
  new Xcode version may change it. `zapr doctor` shows whether zapr can read your build.

## When something does not work

Start with `zapr doctor`. It checks each thing zapr needs and says which one is missing.

### zapr says "reloaded", and the screen looks the same

The new code is in the app, and the screen on display was built by the old code. The app must
build the screen again after a reload: see [Redrawing the screen](./redrawing.md). To check
that the reload itself worked, leave the screen and open it again.

### The screen is blank or shows its content twice after a reload

This comes from the app's own redraw code, when it runs `viewDidLoad` a second time on the same
view controller. What the controller keeps in stored properties is still there: a flag that
says "already shown", or a stack view that gets its subviews added again. Make a new instance
of the screen instead. [Redrawing the screen](./redrawing.md#the-short-way-and-its-two-traps)
explains both traps.

### Every change relaunches the app

zapr says why before each relaunch, for example `stored properties of Model changed`. A change
to the layout of a type always relaunches: see
[What each change does](./changes.md#why-some-changes-relaunch).

When the reason is not about a type, run with `--verbose` and look at what the runtime
reports. On an Intel Mac, and with `--no-hot-reload`, every change is a relaunch.

### "the last build made no simulator app"

The last build in DerivedData was for a device, or for "Any iOS Simulator Device". zapr needs a
build for one simulator. `zapr run` makes one; with `--no-build`, build once in Xcode with a
simulator selected.

### "the project has not been built"

zapr found no DerivedData directory for the project. Run `zapr run` without `--no-build`.

### zapr names a file and says to press `b`

The file is something zapr does not compile: a resource, an asset catalog, the project file, a
package version, or code of another target. `b` runs `xcodebuild`, installs the app and starts
it again.

### A new file is not picked up

The file's folder is not one that Xcode syncs with the disk, or the project leaves the file out
of the target. `zapr doctor` lists the folders where new files are picked up. Otherwise add the
file to the target in Xcode and press `b`.

### `xcodebuild` fails with "database is locked"

Another build of the same project is running, in Xcode or in a second terminal. Two builds
cannot share one DerivedData directory. Stop the other one, or start with `--no-build`.

### The app does not start, or exits after a reload

zapr relaunches the app from a clean link by itself. If it keeps happening, quit zapr and run
`zapr run` once without `--no-build`, so that Xcode's build and zapr's files match again.

### After an Xcode update

Run `zapr doctor`. If it cannot read the build plan, the new Xcode changed the plan's format.
Please [open an issue](https://github.com/fveiraswww/zapr/issues) with the output of
`zapr doctor` and `xcodebuild -version`.

## Reporting a problem

An issue is quickest to fix when it has:

- the output of `zapr doctor` and `zapr --version`;
- zapr's output around the problem, from a run with `--verbose`;
- the kind of change you made (for example "added a stored property to a class");
- whether the same change works on the demo app in `Examples/Demo`.

Leave out anything private: project names and paths in the output can be replaced.
