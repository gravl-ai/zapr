# CLI reference

```
zapr run [options] [-- <arguments for the app>]
zapr doctor [options]
zapr --help
zapr --version
```

Run zapr in the directory that holds your `.xcodeproj` or `.xcworkspace`, or name the project
with `--project` or `--workspace`.

## `zapr run`

Builds the app once with `xcodebuild`, installs it in a simulator, starts it and watches the
sources. It runs until you quit it. The app's output is printed in the same terminal, and
arguments after `--` go to the app.

| Option | What it does |
| --- | --- |
| `--project <path>` | The `.xcodeproj`. Default: the one in the current directory. |
| `--workspace <path>` | The `.xcworkspace`. |
| `--scheme <name>` | Default: the project's name. |
| `--configuration <name>` | Default: `Debug`. |
| `--device <name\|udid>` | Default: the booted iPhone, or else the newest one. |
| `--derived-data <path>` | A DerivedData directory of your own. Default: Xcode's. |
| `--no-build` | Skip `xcodebuild` at the start and use the last build. |
| `--no-xcodegen` | Do not run `xcodegen generate` when there is a `project.yml`. |
| `--no-hot-reload` | Relaunch the app on every change. |
| `--headless` | Do not open the Simulator app. |
| `--events <file>` | Also write what happens as JSON lines to `<file>`. |
| `--verbose` | Show more of what zapr does. |

### Keys

| Key | What it does |
| --- | --- |
| `r` | Relaunch the app |
| `b` | Build with Xcode, then install and start the app again |
| `q` | Quit, and stop the app. Ctrl-C does the same. |

### XcodeGen

When the project's directory has a `project.yml`, zapr runs `xcodegen generate` before it
builds, so the project matches the file. `--no-xcodegen` turns that off.

## `zapr doctor`

Checks that zapr can work with a project and prints what it found: the Mac, Xcode, the project,
the build plan, the app and its reloadable modules, the folders where new files are picked up,
and the simulator. It takes the same options as `zapr run` and exits with 1 when a check fails.

Run it first when zapr does not behave as you expect, and after an Xcode update.

## Events

`--events <file>` appends one JSON object per line to `<file>`, for scripts and editor
integrations that follow a session. Every object has an `event` field.

| `event` | Other fields | When |
| --- | --- | --- |
| `built` | `seconds` | `xcodebuild` finished |
| `build-failed` | `seconds` | `xcodebuild` failed |
| `ready` | `launch`, `seconds` | The app is running and connected |
| `compiled` | `files`, `seconds` | A change was compiled |
| `compile-failed` | | A change did not compile. The app keeps the last good code. |
| `patched` | `files`, `seconds`, `compileSeconds`, `linkSeconds`, `appSeconds`, `functions`, `classes` | A hot reload is in the app |
| `relaunching` | `reason` | A change needs a relaunch |
| `relaunched` | `reason`, `seconds` | The app runs again after a relaunch |
| `relink-failed` | | The link for a relaunch failed |
| `needs-build` | `file` or `files` | Something changed that only Xcode can build |
| `exited` | `launch` | The app exited |
| `quit` | | zapr is quitting |

A hot reload looks like this:

```json
{"appSeconds":0.023,"classes":1,"compileSeconds":0.64,"event":"patched","files":["HomeViewController.swift"],"functions":180,"linkSeconds":0.2,"seconds":0.86}
```

## Files zapr writes

| Path | What it holds |
| --- | --- |
| `<DerivedData>/<project>/Zapr.noindex` | The object files and patches of the current session. Xcode's own files are never changed. |
| `~/Library/Caches/dev.zapr/runtime` | The runtime library, compiled once for each simulator SDK |

Both are safe to delete while zapr is not running.

## The connection to the app

zapr listens on a port of `127.0.0.1` that the system picks, and the runtime inside the app
connects to it. Nothing listens on the network. A connection counts as the app only when its
first message carries the name of the session, which zapr gives to the app it starts.

The runtime does nothing in an app that zapr did not start, and nothing outside the iOS
Simulator.
