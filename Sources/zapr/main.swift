import Foundation
import ZaprHost

let version = "0.1.0"

let usage = """
zapr \(version): fast refresh for Swift apps in the iOS Simulator

USAGE
  zapr run [options] [-- <arguments for the app>]
  zapr doctor [options]

`zapr run` builds the app once with Xcode, starts it in a simulator and watches the sources.
Save a Swift file and the running app gets the new code, with its state kept. When a change
cannot be swapped into a running app, zapr links the app again by itself and relaunches it.

OPTIONS
  --project <path>        The .xcodeproj. Default: the one in the current directory.
  --workspace <path>      The .xcworkspace.
  --scheme <name>         Default: the project's name.
  --configuration <name>  Default: Debug.
  --device <name|udid>    Default: the booted iPhone, or else the newest one.
  --derived-data <path>   A DerivedData directory of your own. Default: Xcode's.
  --no-build              Skip xcodebuild at the start and use the last build.
  --no-xcodegen           Do not run `xcodegen generate` when there is a project.yml.
  --no-hot-reload         Relaunch the app on every change.
  --headless              Do not open the Simulator app.
  --events <file>         Also write what happens as JSON lines to <file>.
  --verbose               Show more of what zapr does.
  -h, --help
  --version

KEYS, while `zapr run` runs
  r  relaunch the app        b  build with Xcode        q  quit
"""

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data(("zapr: " + message + "\n").utf8))
    exit(1)
}

var arguments = Array(CommandLine.arguments.dropFirst())
guard let command = arguments.first else {
    print(usage)
    exit(0)
}
arguments.removeFirst()

switch command {
case "-h", "--help", "help":
    print(usage)
    exit(0)
case "--version", "version":
    print(version)
    exit(0)
case "run", "doctor":
    break
default:
    fail("unknown command \"\(command)\". See `zapr --help`.")
}

var options = RunOptions(directory: FileManager.default.currentDirectoryPath)
var index = 0
func value(for flag: String) -> String {
    index += 1
    guard index < arguments.count else { fail("\(flag) needs a value") }
    return arguments[index]
}
while index < arguments.count {
    let argument = arguments[index]
    switch argument {
    case "--project", "--workspace": options.projectPath = value(for: argument)
    case "--scheme": options.scheme = value(for: argument)
    case "--configuration": options.configuration = value(for: argument)
    case "--device", "-d": options.device = value(for: argument)
    case "--derived-data": options.derivedData = value(for: argument)
    case "--events": options.eventsPath = value(for: argument)
    case "--no-build": options.build = false
    case "--no-xcodegen": options.xcodegen = false
    case "--no-hot-reload": options.hotReload = false
    case "--headless": options.showSimulator = false
    case "--verbose", "-v": options.verbose = true
    case "-h", "--help":
        print(usage)
        exit(0)
    case "--":
        options.appArguments = Array(arguments[(index + 1)...])
        index = arguments.count
    default:
        fail("unknown option \"\(argument)\". See `zapr --help`.")
    }
    index += 1
}

do {
    if command == "doctor" {
        exit(try Doctor.run(options: options) ? 0 : 1)
    }
    try Session(options: options).run()
} catch {
    fail("\(error)")
}
