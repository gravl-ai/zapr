# What each change does

zapr has three answers to a change, from fastest to slowest:

1. **Hot reload.** The new code goes into the running app. The app keeps its state.
2. **Relaunch.** zapr links the app again from the object files it has and starts it again.
   `xcodebuild` does not run, and the app is not installed again.
3. **A build with Xcode.** zapr tells you that it is needed, and the `b` key runs it.

zapr picks the fastest one that is safe. It decides after it has compiled the change, by
comparing the new code with what the app has in memory. So you never choose, and a change that
looks big is often a hot reload.

## By kind of change

| Change | Result |
| --- | --- |
| The body of a function, method, initializer, getter or `didSet` | Hot reload |
| A new function, method, computed property or `@objc` method | Hot reload |
| A changed signature | Hot reload. The files that call it are compiled again too. |
| A new file in a folder that Xcode syncs, or a deleted file | Hot reload |
| A changed `static let` or global value | Hot reload. The file's static variables are made again. |
| A file that another target compiles too (a widget, a watch app) | Hot reload in the app. zapr names the other target; `b` builds it. |
| A new, removed or retyped stored property | Relaunch |
| A new or removed enum case | Relaunch |
| A new or removed protocol requirement | Relaunch |
| A new overridable method in a class that is not `final` | Relaunch |
| A compile error | Nothing changes. The app keeps the last good code until you fix it. |
| A resource, an asset, a storyboard, the project file, Objective-C or C code | zapr tells you. Press `b`. |
| Code of a Swift package or of an app extension | Not reloaded. Press `b`. |

## Why some changes relaunch

Objects in memory were laid out by the old code. A new stored property moves the fields of
every instance, a new enum case changes how values are stored, and a new overridable method
changes the table that subclasses share. New code would read the old objects wrongly.

So the runtime checks every type of a patch against the same type in the app before it changes
anything. When one differs, it refuses, and zapr says why:

```
zapr relaunching: stored properties of CartController changed (added `retryCount`)
     linked MyApp.debug.dylib in 1.82s
zapr MyApp is running (2.43s)
```

## Changes that reach other files

A change in one file can make other files wrong. If `func load(id: Int)` becomes
`func load(id: Int, force: Bool)`, every file that calls it must be compiled again.

zapr reads the dependency record that the compiler writes for each file, the same record the
Swift driver uses for incremental builds. It compiles the files that use what changed, and says
which ones and why:

```
     CartScreens.swift recompiled: it uses type MyApp.CartController
```

A change inside a function body reaches no other file. This is the common case, and the fast
one.

## What is kept across a hot reload

- **Objects and their state.** Nothing is created again. The new code works on the objects the
  app already has.
- **Type identity.** A class, struct or enum is the same type before and after a reload. `as?`
  casts, `is` checks and dictionary keys go on working, for objects made before the reload and
  for objects made after it.
- **Static variables of files you did not edit.** When a file is compiled again only because it
  uses something that changed, its `static let` and global variables keep their values. A
  singleton in such a file stays the same object.

What is not kept: the static variables of a file you edit are made again. This is what makes a
changed constant show. It also means that a singleton declared in a file you edit is created
again.

## New and deleted files

A new `.swift` file joins the app with no build when it is in a folder that Xcode syncs with
the disk: the folders of Xcode 16, or `type: syncedFolder` in XcodeGen. `zapr doctor` lists the
folders it found for each target.

In a project that lists every file by reference, add the file to the target in Xcode and press
`b`.

A deleted file is taken out of the app's code. The files that used it are compiled again, and
they show a compile error if they still need it.

## Starting without a build

`zapr run --no-build` skips `xcodebuild` and catches up with what changed since Xcode's last
build: it compiles the files you edited, finds the files you added or deleted while zapr was
closed, and links.

zapr compiles the app's Swift code and nothing else. So at the start it also looks for other
things that are newer than the build (an asset, the project file, a package version, code of
another target) and names them, with the advice to press `b`.
