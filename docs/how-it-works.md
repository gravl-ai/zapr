# How zapr works

zapr has two parts. The **tool** (`zapr`, a Mac program) compiles and links. The **runtime**
(a small library inside the app) swaps the result into the running app. This document follows
one change from the save to the screen, then explains the decisions behind each step.

```
  save ─► tool: compile the file ─► tool: which other files does this reach? ─► compile those
                                                                                     │
       ┌─────────────────────────────────────────────────────────────────────────────┘
       ▼
  tool: link the new object files into a patch ─► runtime: load it, check the layouts
                                                        │
                        same layouts ◄──────────────────┴──────────────────► a layout changed
                              │                                                    │
            runtime: old functions jump to new ones            tool: link the whole app again,
            (hot reload: the app keeps its state)              put the binary in place, relaunch
```

The source for each part:

| Part | File |
| --- | --- |
| Reads Xcode's build plan | `Sources/ZaprHost/BuildDescription.swift` |
| Compile command, compile | `Sources/ZaprHost/Compiler.swift` |
| Which files to compile | `Sources/ZaprHost/ModuleWorkspace.swift`, `SwiftDeps.swift` |
| Links patches and the app | `Sources/ZaprHost/Linker.swift`, `ObjectRewriter.swift` |
| The session: watch, decide, relaunch | `Sources/ZaprHost/Session.swift` |
| The runtime inside the app | `Sources/ZaprHost/Resources/zapr_runtime.m` |

## 1. Learning how the app is built

zapr must compile a file exactly as Xcode does: same flags, same module map, same search paths.

Xcode writes the plan of each build to
`DerivedData/<project>/Build/Intermediates.noindex/XCBuildData/<hash>.xcbuilddata`. The plan
holds the command line of every step, whether the build ran in Xcode or with `xcodebuild`, and
whether or not a step had to run. zapr reads two files of it:

- `manifest.json` has the link commands as plain JSON.
- `task-store.msgpack` has the Swift driver commands. Its layout is private to Xcode, so zapr
  does not decode it. It looks for arrays of strings that start with `builtin-SwiftDriver`.
  A command line is such an array.

**Why not the build log?** A log holds only the steps that ran in that one build, `xcodebuild`
keeps no log at all, and the text format changes. Tools that read logs fail with "could not
find the compile command" when the file was not compiled in the last build, or when it is new.

The driver command is for a whole module. To get the command for one file, zapr runs the Swift
driver with Xcode's own arguments and `-driver-print-jobs`. The driver then prints the
`swift-frontend` commands it would run and runs none. zapr takes one and removes the parts that
name a file and its outputs. What is left compiles any file of the module.

## 2. Compiling, and finding what else to compile

A change in one file can make other files wrong. If `func load(id: Int)` becomes
`func load(id: Int, force: Bool)`, every file that calls it must be compiled again.

The compiler writes a record next to each object file, `<File>.swiftdeps`. It lists what the
file declares, each with a hash, and every name the file uses. The Swift driver uses these
records for incremental builds. zapr reads them the same way:

1. Compile the saved file.
2. Compare its new record with its old one. A change inside a function body changes no hash.
   Then no other file is reached, and this is the common case.
3. If declarations changed, find the files whose records use them, and compile those.
4. Do the same for the files just compiled, until nothing new is reached.

So a changed signature or a new method takes one save, with no build in Xcode. zapr says which
files it compiled and why:

```
     CartScreens.swift recompiled: it uses type MyApp.CartController
```

Xcode's object files are never touched. An object file zapr compiles goes to
`DerivedData/<project>/Zapr.noindex` and stands in for Xcode's from then on.

**Why not run the Swift driver's own incremental mode?** For this app size the driver takes
several seconds before it compiles anything, and it wants to own the build's state. One
compiler process for the saved file takes about half a second.

## 3. Linking a patch

The new object files are linked into a small dylib, the patch. Symbols the patch does not
define (every function and type of the app that the new code uses) are left for the dynamic
linker to find in the app when the patch loads.

Before the link, zapr rewrites the object files. This is the subject of section 6.

## 4. Loading the patch and checking it

`zapr run` starts the app with `DYLD_INSERT_LIBRARIES` set to the runtime library, so the app
needs no change. The runtime's source is inside the `zapr` binary and is compiled for your
simulator SDK the first time. The runtime connects to the tool on a loopback port, and gets a
message with the path of each patch.

The runtime loads the patch with `dlopen`, then checks every type the patch declares against
the same type in the app, using the reflection data the compiler emits:

- stored properties of classes and structs: names, order and types;
- cases of enums;
- the superclass of a class, and the size of its vtable;
- requirements of protocols.

Objects in memory were laid out by the old code. If a layout changed, new code would read them
wrongly. So the runtime refuses the patch and tells the tool what changed:

```
zapr relaunching: stored properties of CartController changed (added `retryCount`)
```

Nothing in the app has been changed at that point.

## 5. Swapping the code

For each function in the patch that the app also has, the runtime makes the old function jump
to the new one. It replaces the old function's first instruction with a branch.

arm64's branch instruction reaches 128 MB, and the patch may load anywhere. So the branch goes
to an "island" that the runtime puts near the old function: two instructions that jump to a
64-bit address kept beside them. When the same function is reloaded again, only that address
changes.

In a large app, the free memory nearest to a function can be more than 128 MB away: the app's
own code fills the space around it. Then the runtime writes a longer jump into the old function
itself, which reaches 4 GB: `adrp`, `ldr` and `br` (12 bytes) load the new address from an
island's slot and jump to it. A function with only 8 bytes to spare gets `adrp` and `br` to an
island that starts a page. The runtime replaces those bytes only when no thread can be inside
them: they are on one page, none of them is a call that a thread could return to, and no branch
in the function leads into them. When no way works for a function, the runtime changes nothing
and zapr relaunches the app.

Code pages are read-only and other threads may be running them. The runtime never makes a page
writable in place. It copies the page, changes the copy, and maps the copy over the original in
one step (`vm_remap`). The iOS Simulator allows this. A device does not, which is why zapr
works in the simulator only.

**Why not rebind symbols, as InjectionIII does?** Rebinding changes the table that calls go
through. It needs the app to be linked with `-interposable`, and it reaches only calls that go
through that table. A direct call to a `private` function does not. A closure that already
holds the address of a function does not. Vtables and witness tables need separate fixes. A
branch at the top of the old function catches every caller, however it got the address.

Some functions are left alone on purpose, because their name does not say what they expect:

- **Closures and local functions.** The third closure of a function is another closure once
  the function is edited, and what a closure captures is not in its name. One that exists keeps
  its old body. New ones are made by new code.
- **Continuations of `async` functions and of coroutines.** They belong to calls that are
  already running the old body.

For `async` functions the runtime also updates the record that tells callers how much memory
the function's first frame needs, when the new function needs more.

## 6. One identity for each type

A file that declares a type carries the type's metadata. So a recompiled file brings a second
copy of that metadata into the app. Swift compares metadata addresses in casts. With two
copies, this fails after a reload:

```swift
let cell = tableView.dequeueReusableCell(withIdentifier: "row", for: indexPath) as! RowCell
// "Could not cast value of type 'RowCell' to 'RowCell'"
```

zapr keeps the app's first copy as the one identity of the type, in three ways.

**Code that takes the address of metadata.** The compiler writes the address of the file's own
copy into the code:

```
adrp x8, RowCell_metadata@PAGE
add  x8, x8, RowCell_metadata@PAGEOFF
```

`ObjectRewriter` changes each such pair in the object file into a load from a slot:

```
adrp x8, slot@PAGE
ldr  x8, [x8, slot@PAGEOFF]
```

When the patch loads, the runtime fills each slot with the address of the metadata the app
already uses, or, for a type that is new, the patch's own. The same is done for references
between two files of one patch.

**Metadata accessors.** Generic types, and anything that asks the Swift runtime for a type by
name, go through the type's accessor function. The runtime makes the patch's accessor jump to
the app's.

**Classes.** The class the app already has gets the patch's Objective-C methods (which is how
UIKit calls `viewDidLoad`), and new overrides are written into its vtable and into the vtables
of its subclasses.

The result: a class, struct or enum is one type before and after a reload, for objects made
before it and after it.

## 7. Static variables

Every read of a `static let` or a global goes through an accessor that runs the initializer the
first time. A recompiled file has new accessors and new storage.

- For a file you **edited**, the app switches to the new accessors. The variables are
  initialized again, so a changed constant shows. A singleton declared in that file is created
  again.
- For a file compiled again only because it **uses** something that changed, the patch's
  accessors jump to the ones in use. The variables keep their values, and a singleton stays the
  same object.

## 8. Relaunching without Xcode

When a patch is refused, zapr runs the app's own link command from the build plan, with its
newer object files in place of Xcode's. It signs the result, copies it over the binary inside
the installed app (a clone on APFS, so no bytes are copied), and starts the app. Nothing is
installed again and `xcodebuild` does not run.

Most of what an incremental `xcodebuild` spends is not compiling: it loads the project,
resolves packages, plans thousands of steps, checks each one, runs script phases, and signs
and validates every bundle. zapr does the three steps that a Swift change needs.

## 9. Starting without a build

`zapr run --no-build` skips `xcodebuild`. Xcode's object files match the sources as they were
when Xcode last built, so zapr first catches up with what happened since:

- A source file that is newer than that build is compiled again.
- A `.swift` file that is in a synced folder and not in the build plan is new. A file that is in
  the plan and not on disk was deleted. No file event reports either one, because they happened
  before zapr started, so zapr compares the folders with the plan.
- The app's link command then runs with the new object files, as in a relaunch.

zapr compiles the app's Swift code and nothing else. So it also looks for other files that are
newer than the build (an asset, the project file, code of another target) and names them, with
the advice to press `b`.

## 10. When something goes wrong

- **A compile error.** The app keeps the last good code. The files that failed are compiled
  again on the next save.
- **The patch does not load, or the app does not answer.** zapr relaunches from a clean link.
- **The app exits after a reload.** zapr relaunches it from a clean link.
- **Something zapr does not compile changed** (a resource, the project, another target). zapr
  says which file, and `b` runs a full build.
