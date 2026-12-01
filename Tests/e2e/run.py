#!/usr/bin/env python3
"""End-to-end tests of zapr against the demo app in an iOS Simulator.

    swift build && Tests/e2e/run.py --device "iPhone 17"

The script starts `zapr run` on Examples/Demo, edits the demo's sources the way a developer
would, and checks two things after each edit: what zapr did (hot reload or relaunch), and what
the app then printed. The demo prints one `PROBE name=value` line per probe on launch and after
every reload. Every edited file is restored at the end.
"""
import argparse
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
DEMO = os.path.join(ROOT, "Examples", "Demo")
SOURCES = os.path.join(DEMO, "Sources")


class Failure(Exception):
    pass


class Run:
    def __init__(self, device, zapr, verbose):
        self.work = tempfile.mkdtemp(prefix="zapr-e2e-")
        self.log_path = os.path.join(self.work, "zapr.log")
        self.events_path = os.path.join(self.work, "events.jsonl")
        self.originals = {}
        self.created = []
        self.seen_events = 0
        self.seen_probe_ends = 0
        self.verbose = verbose
        self.zapr = zapr
        self.device = device
        self.process = None
        self.start()

    def start(self, *extra):
        """Starts `zapr run` on the demo. The log and the events start empty."""
        arguments = [self.zapr, "run", "--derived-data", ".derived", "--headless", "--events", self.events_path, *extra]
        if self.device:
            arguments += ["--device", self.device]
        self.seen_events = 0
        self.seen_probe_ends = 0
        self.process = subprocess.Popen(arguments, cwd=DEMO, stdout=open(self.log_path, "w"), stderr=subprocess.STDOUT,
                                        stdin=subprocess.DEVNULL)

    def quit(self):
        """Stops zapr and leaves the sources as they are."""
        if self.process.poll() is None:
            self.process.send_signal(signal.SIGINT)
            try:
                self.process.wait(timeout=10)
            except subprocess.TimeoutExpired:
                self.process.kill()

    # Files

    def path(self, name):
        for directory in ("Probes", "App"):
            candidate = os.path.join(SOURCES, directory, name)
            if os.path.exists(candidate):
                return candidate
        return os.path.join(SOURCES, "Probes", name)

    def edit(self, name, *replacements):
        path = self.path(name)
        text = open(path).read()
        self.originals.setdefault(path, text)
        for old, new in replacements:
            if old not in text:
                raise Failure(f"{name}: text to replace not found: {old!r}")
            text = text.replace(old, new)
        with open(path, "w") as file:
            file.write(text)

    def create(self, name, text):
        path = os.path.join(SOURCES, "Probes", name)
        self.created.append(path)
        with open(path, "w") as file:
            file.write(text)

    def delete(self, name):
        path = self.path(name)
        if path not in self.created:
            self.originals.setdefault(path, open(path).read())
        os.remove(path)

    def write(self, name, text):
        """Replaces a file's whole text."""
        path = self.path(name)
        self.originals.setdefault(path, open(path).read())
        with open(path, "w") as file:
            file.write(text)

    def restore(self):
        for path, text in self.originals.items():
            with open(path, "w") as file:
                file.write(text)
        for path in self.created:
            if os.path.exists(path):
                os.remove(path)

    # What zapr did

    def events(self):
        if not os.path.exists(self.events_path):
            return []
        return [json.loads(line) for line in open(self.events_path) if line.strip()]

    def wait_event(self, names, timeout=90):
        """Waits for the next event whose name is in `names` and returns it."""
        deadline = time.time() + timeout
        while time.time() < deadline:
            events = self.events()
            for index in range(self.seen_events, len(events)):
                if events[index]["event"] in names:
                    self.seen_events = index + 1
                    return events[index]
            if self.process.poll() is not None:
                raise Failure("zapr exited:\n" + self.tail())
            time.sleep(0.05)
        raise Failure(f"no {' or '.join(names)} event in {timeout}s:\n" + self.tail())

    def probes(self, timeout=30):
        """Waits for the app's next full set of probe lines and returns it."""
        deadline = time.time() + timeout
        while time.time() < deadline:
            lines = open(self.log_path, errors="replace").read().split("\n")
            ends = [index for index, line in enumerate(lines) if line.startswith("PROBE-END")]
            if len(ends) > self.seen_probe_ends:
                self.seen_probe_ends = len(ends)
                start = ends[-2] + 1 if len(ends) > 1 else 0
                values = {}
                for line in lines[start:ends[-1]]:
                    if line.startswith("PROBE "):
                        key, _, value = line[6:].partition("=")
                        values[key] = value.strip()
                return values
            time.sleep(0.05)
        raise Failure("the app printed no new probes:\n" + self.tail())

    def tail(self, count=40):
        return "\n".join(open(self.log_path, errors="replace").read().split("\n")[-count:])

    def stop(self):
        self.quit()
        self.restore()
        if not self.verbose:
            shutil.rmtree(self.work, ignore_errors=True)


def expect(values, **wanted):
    """Checks probe values. `class_` names the probe `class`, and `closure_stored` names `closure.stored`."""
    for key, value in wanted.items():
        name = key.rstrip("_").replace("_", ".")
        actual = values.get(name)
        if actual != value:
            raise Failure(f"probe {name}: expected {value!r}, got {actual!r}")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--device", help="a simulator's name or UDID (default: the booted iPhone)")
    parser.add_argument("--zapr", default=os.path.join(ROOT, ".build", "debug", "zapr"))
    parser.add_argument("--verbose", action="store_true", help="keep zapr's log and print where it is")
    parser.add_argument("--only", help="run only the steps whose name contains this text (the first step always runs)")
    options = parser.parse_args()

    run = Run(options.device, os.path.abspath(options.zapr), options.verbose)
    results = []
    state = {"launches": 1, "runs": 1}

    def step(name, action):
        if options.only and options.only not in name and results:
            return
        started = time.time()
        try:
            detail = action() or ""
            results.append((name, True, detail))
            print(f"  ok    {name}  {detail}  [{time.time() - started:.1f}s]", flush=True)
        except Failure as failure:
            results.append((name, False, str(failure)))
            print(f"  FAIL  {name}\n        " + str(failure).replace("\n", "\n        "), flush=True)

    def reloaded(**wanted):
        """Expects a hot reload, then the given probe values, in a process that kept its state."""
        event = run.wait_event(["patched", "relaunched", "compile-failed"])
        if event["event"] != "patched":
            raise Failure(f"expected a hot reload, got {event}")
        values = run.probes()
        # `state` counts the probe runs of this process. It lives in `Registry.shared`, so it also
        # shows that the singleton was not made again, even when its file was compiled again
        # because it uses something that changed.
        state["runs"] += 1
        wanted.setdefault("state", str(state["runs"]))
        expect(values, **wanted)
        return f"{event['seconds']:.2f}s, files {', '.join(event['files'])}", event, values

    def relaunched(reason_part, **wanted):
        """Expects zapr to relaunch the app by itself, for a reason that contains `reason_part`."""
        event = run.wait_event(["patched", "relaunched", "compile-failed", "relink-failed"])
        if event["event"] != "relaunched":
            raise Failure(f"expected a relaunch, got {event}")
        if reason_part not in event["reason"]:
            raise Failure(f"expected the reason to mention {reason_part!r}, got {event['reason']!r}")
        state["launches"] += 1
        state["runs"] = 1
        values = run.probes()
        expect(values, state="1", **wanted)
        return f"{event['seconds']:.2f}s: {event['reason']}"

    try:
        def launch():
            run.wait_event(["ready"], timeout=600)
            values = run.probes()
            expect(values, body="body-v1", private="private-v1", static="8", state="1", identity="cast=true same=true")
        step("launch", launch)
        if not results[0][1]:
            raise SystemExit(1)

        def body():
            run.edit("BodyProbe.swift", ("body-v1", "body-v2"))
            return reloaded(body="body-v2")[0]
        step("function body", body)

        def private_and_closures():
            run.edit("PrivateProbe.swift", ("private-v1", "private-v2"), ("closure-v1", "closure-v2"))
            # `closure.stored` was made at launch: its own body is old, the private method it calls is new.
            return reloaded(private="private-v2", closure_stored="private-v2", closure_fresh="closure-v2")[0]
        step("private method, reached from a closure that already existed", private_and_closures)

        def static_constant():
            run.edit("Tokens.swift", ("= 8", "= 12"))
            return reloaded(static="12")[0]
        step("static constant", static_constant)

        def class_body():
            run.edit("Model.swift", ("class-v1", "class-v2"))
            return reloaded(class_="class-v2 model 1", identity="cast=true same=true")[0]
        step("method of a class with a live instance; casts still pass", lambda: class_body())

        def new_method():
            run.edit("Model.swift", ('"class-v2 \\(name) \\(count)"', '"class-v3 \\(name) \\(doubled())"'),
                     ("    func describe()", "    func doubled() -> Int { count * 2 }\n\n    func describe()"))
            return reloaded(class_="class-v3 model 2", identity="cast=true same=true")[0]
        step("new method on a class", new_method)

        def objc():
            run.edit("ObjCProbe.swift", ('"objc-v1" }', '"objc-v2" }\n\n    @objc func extra() -> String { "extra-v1" }'))
            return reloaded(objc="greet=objc-v2 extra=extra-v1")[0]
        step("new @objc method, called by selector", objc)

        def override():
            run.edit("InheritProbe.swift", ('override func sound() -> String { "dog-v1" }',
                                            'override func sound() -> String { "dog-v2" }\n\n    override func legs() -> Int { 3 }'))
            return reloaded(inherit="held=dog-v2/3 fresh=dog-v2/3")[0]
        step("new override, called through the vtable of a live instance", override)

        def asynchronous():
            run.edit("AsyncProbe.swift", ('"async-v1 \\(part)"', '"async-v2 \\(part) \\(await step(10)) \\(await step(11))"'))
            return reloaded(async_="async-v2 6 20 22")[0]
        step("async function that now needs a bigger frame", asynchronous)

        def generic():
            run.edit("GenericProbe.swift", ("box-v1", "box-v2"), ("cache-v1", "cache-v2"))
            return reloaded(generic="box-v2(7) cache-v2 count=1")[0]
        step("generic struct and generic class", generic)

        def protocol():
            run.edit("ProtocolProbe.swift", ("shape-v1", "shape-v2"), ("square-v1", "square-v2"))
            return reloaded(protocol="shape-v2 sides=0,square-v2,held:shape-v2 sides=0")[0]
        step("protocol extension and a witness", protocol)

        def cell_cast():
            run.edit("CellProbe.swift", ("cell-v1", "cell-v2"))
            # Cells made by another file, before and after the reload, are still `Cell` to the reloaded file.
            return reloaded(cell="cell-v2 fresh=true held=true")[0]
        step("cast to a class of the reloaded file, on objects another file made", cell_cast)

        def value_identity():
            run.edit("StructProbe.swift", ("struct-v1", "struct-v2"))
            run.edit("EnumProbe.swift", ("enum-v1", "enum-v2"))
            return reloaded(struct="struct-v2 rows=2 total=3 held=9", enum="enum-v2 dark held=true")[0]
        step("struct and enum values made before the reload still cast", value_identity)

        def swiftui():
            run.edit("BadgeView.swift", ("badge-v1", "badge-v2"))
            return reloaded(swiftui="badge-v2 count=1")[0]
        step("file with a SwiftUI view", swiftui)

        def cross_file():
            run.edit("CrossFileA.swift", ("static func compute(_ x: Int) -> Int {\n        x * 2", "static func compute(_ x: Int, scale: Int = 3) -> Int {\n        x * scale"))
            detail, event, _ = reloaded(cross="cross-v1 63")
            if "CrossFileB.swift" not in event["files"]:
                raise Failure(f"CrossFileB.swift uses the changed function and was not recompiled: {event['files']}")
            return detail
        step("changed signature: the file that calls it is recompiled too", cross_file)

        def new_file():
            run.create("NewProbe.swift", 'enum NewProbe {\n    static func value() -> String { "new-v1" }\n}\n')
            run.edit("BodyProbe.swift", ('"body-v2"', '"body-v3 \\(NewProbe.value())"'))
            return reloaded(body="body-v3 new-v1")[0]
        step("new file, used at once", new_file)

        def bulk_edit():
            # More files than CPU cores in one change, so several files share one compiler
            # process. This is what a coding agent's edit or a `git pull` looks like.
            for directory, _, files in os.walk(SOURCES):
                for name in files:
                    if name.endswith(".swift") and name != "BodyProbe.swift":
                        path = os.path.join(directory, name)
                        text = open(path).read()
                        run.originals.setdefault(path, text)
                        with open(path, "w") as file:
                            file.write(text + "\n// touched by the bulk edit\n")
            run.edit("BodyProbe.swift", ("body-v3 ", "body-v3b "))
            # Registry.swift was edited too. An edited file gets its static variables made again,
            # so `Registry.shared` is a new object and its counter starts again.
            detail, event, _ = reloaded(body="body-v3b new-v1", cell="cell-v2 fresh=true held=true", private="private-v2",
                                        struct="struct-v2 rows=2 total=3 held=9", generic="box-v2(7) cache-v2 count=1", state="1")
            state["runs"] = 1
            if len(event["files"]) < 20:
                raise Failure(f"expected every file in one reload, got {len(event['files'])}")
            return detail.split(",")[0] + f", {len(event['files'])} files"
        step("every file at once", bulk_edit)

        def compile_error():
            run.edit("BodyProbe.swift", ("body-v3b", "body-v4"), ("NewProbe.value()", "NewProbe.missing()"))
            event = run.wait_event(["patched", "relaunched", "compile-failed"])
            if event["event"] != "compile-failed":
                raise Failure(f"expected a compile error, got {event}")
            time.sleep(0.3)
            run.edit("BodyProbe.swift", ("NewProbe.missing()", "NewProbe.value()"))
            return reloaded(body="body-v4 new-v1")[0]
        step("compile error, then the fix", compile_error)

        def deleted_file():
            run.edit("BodyProbe.swift", ('"body-v4 \\(NewProbe.value())"', '"body-v5"'))
            run.delete("NewProbe.swift")
            return reloaded(body="body-v5")[0]
        step("deleted file", deleted_file)

        def stored_property():
            run.edit("Model.swift", ('    var name = "model"', '    var name = "model"\n    var extra = 5'),
                     ("class-v3", "class-v4 \\(extra)"))
            return relaunched("stored properties of Model", class_="class-v4 5 model 2", body="body-v5", static="12")
        step("new stored property: relaunch, no xcodebuild", stored_property)

        def after_relaunch():
            run.edit("BodyProbe.swift", ("body-v5", "body-v6"))
            return reloaded(body="body-v6", class_="class-v4 5 model 2")[0]
        step("hot reload after a relaunch", after_relaunch)

        def struct_field():
            run.edit("StructProbe.swift", ("    var weight: Int", '    var weight: Int\n    var note: String = "n"'), ("struct-v2", "struct-v3"))
            return relaunched("stored properties of Row", struct="struct-v3 rows=2 total=3 held=9")
        step("new field in a struct: relaunch", struct_field)

        def enum_case():
            run.edit("EnumProbe.swift", ("    case dark", "    case dark\n    case sepia"),
                     ('case .dark: return "enum-v2 dark held=\\(held)"', 'case .dark: return "enum-v3 dark held=\\(held)"\n        case .sepia: return "sepia"'))
            return relaunched("cases of Mode", enum="enum-v3 dark held=true")
        step("new enum case: relaunch", enum_case)

        def protocol_requirement():
            run.edit("ProtocolProbe.swift", ("    func label() -> String\n}", "    func label() -> String\n    func area() -> Int\n}"),
                     ("extension Shape {", "extension Shape {\n    func area() -> Int { 7 }"),
                     ('"shape-v2 sides=\\(sides)"', '"shape-v3 sides=\\(sides) area=\\(area())"'))
            return relaunched("requirements of protocol Shape", protocol="shape-v3 sides=0 area=7,square-v2,held:shape-v3 sides=0 area=7")
        step("new protocol requirement: relaunch", protocol_requirement)

        def changes_while_closed():
            # A file added and a file deleted while zapr is not running: Xcode's build plan
            # knows neither change, and no file event tells zapr. A start without a build must
            # find both, compile what changed in the whole session, and link the app itself.
            run.quit()
            run.create("OfflineProbe.swift", 'enum OfflineProbe {\n    static func value() -> String { "offline-v1" }\n}\n')
            run.write("BodyProbe.swift", 'enum BodyProbe {\n    static func value() -> String {\n        "body-offline \\(OfflineProbe.value())"\n    }\n}\n')
            run.delete("Leftover.swift")
            started = time.time()
            run.start("--no-build")
            run.wait_event(["ready"], timeout=180)
            state["launches"] += 1
            state["runs"] = 1
            expect(run.probes(), body="body-offline offline-v1", state="1")
            log = open(run.log_path, errors="replace").read()
            for wanted in ("OfflineProbe.swift is new since the last build", "Leftover.swift was deleted since the last build"):
                if wanted not in log:
                    raise Failure(f"zapr did not say: {wanted}\n" + run.tail())
            if "xcodebuild" in log.split("is running")[0]:
                raise Failure("zapr ran xcodebuild:\n" + run.tail())
            return f"app running {time.time() - started:.1f}s after the start"
        step("files added and deleted while zapr was closed, then a start with no build", changes_while_closed)

        def after_restart():
            run.edit("OfflineProbe.swift", ("offline-v1", "offline-v2"))
            return reloaded(body="body-offline offline-v2")[0]
        step("hot reload of a file that Xcode has never built", after_restart)
    finally:
        run.stop()
        if options.verbose:
            print(f"log: {run.log_path}")

    failed = [name for name, passed, _ in results if not passed]
    print(f"\n{len(results) - len(failed)} of {len(results)} steps passed")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
