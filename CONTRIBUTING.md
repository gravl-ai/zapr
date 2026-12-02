# Contributing

zapr is one Swift package with two parts: the tool (`Sources/ZaprHost`, with the command line
in `Sources/zapr`) and the runtime that it puts into the app
(`Sources/ZaprHost/Resources/zapr_runtime.m`). [How it works](./docs/how-it-works.md) is the
design; read it before changing behavior.

## Setting up

You need a Mac with Apple silicon and Xcode 16 or later. The end-to-end tests also need
[XcodeGen](https://github.com/yonaskolb/XcodeGen), because the demo app's project is made from
`project.yml`:

```sh
brew install xcodegen
swift build
```

## Running the tests

The tests need no account and no network.

```sh
swift test                                # unit tests, a few seconds
Tests/e2e/run.py --device "iPhone 17"     # end to end, in a simulator, a few minutes
```

The unit tests cover the parts that work on files: reading Xcode's build plan and project,
the dependency records, the object-file rewriter, and the connection to the app.

The end-to-end tests start `zapr run` on [`Examples/Demo`](./Examples/Demo), edit the demo's
sources the way a developer would, and check two things after each edit: what zapr did (hot
reload or relaunch), and what the app then printed. They restore every file they edit. Useful
options:

```sh
Tests/e2e/run.py --only "enum"            # only the steps whose name contains this text
Tests/e2e/run.py --verbose                # keep zapr's log and print where it is
Tests/e2e/run.py --zapr .build/release/zapr
```

Use a simulator that you do not need for something else: the tests install and start the demo
app many times.

A test should fail when the behavior it claims breaks. A change to what zapr does with a kind
of edit gets a step in `Tests/e2e/run.py`, with a probe in `Examples/Demo/Sources/Probes` that
prints what the app sees.

## Working on the runtime

The runtime's source travels inside the `zapr` binary, and is compiled for the simulator's SDK
the first time it is needed. After you edit `zapr_runtime.m`, run `swift build`: the next
`zapr run` compiles the new runtime by itself. `--verbose` shows what the runtime does inside
the app.

The runtime changes code pages of a running process. Keep to the rule that it changes nothing
in the app until a whole patch has passed its checks.

## Pull requests

- Title it `<type>(<area>): <what it does>`, in the imperative, about 60 characters:
  `fix(runtime): keep async frame sizes when a function grows`. `type` is `feat`, `fix`,
  `perf`, `refactor`, `docs`, `test` or `chore`, with `!` when it breaks someone.
- Open the body with one line on what it does and for whom. Then say what you tested, and on
  which Xcode version.
- A bug fix names the test that fails without it.
- A change people will notice updates the docs in the same pull request.
- Run both test suites before you open it. CI runs the unit tests on every pull request; the
  end-to-end tests need a simulator, so they run on your Mac.

Do not put anything from a private app into an issue, a pull request or a test: no names,
paths, or build logs of a project that is not public. The demo app is there so that every case
can be shown with public code.

## Reporting a bug

Open an issue with what [Limits and troubleshooting](./docs/troubleshooting.md#reporting-a-problem)
lists: the output of `zapr doctor`, zapr's output from a run with `--verbose`, and the kind of
change you made. A case that also fails on the demo app is the quickest to fix.

## Releasing

Set the new version in `package.json` and in `Sources/zapr/main.swift`, and merge it into
`main`. The [publish workflow](./.github/workflows/publish.yml) sees a version that npm does not
have, runs the unit tests, publishes `@gravl/zapr`, and makes a GitHub release `v<version>` with a link to the package. A push
that keeps the version publishes nothing.

`npm publish` runs `Scripts/build-npm.sh` first, which builds one binary for Apple silicon and
Intel Macs into `bin/` and stops when the two versions differ. `npm pack` makes the same
package as a file, to try a release on your Mac before you merge it.

## License

By contributing, you agree that your contributions are licensed under the
[Apache License 2.0](./LICENSE).
