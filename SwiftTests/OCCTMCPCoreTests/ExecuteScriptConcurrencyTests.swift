// Overlapping execute_script calls share one workspace, so one call must not build or run another's
// script (SecondMouseAU/OCCTMCP#347). A stand-in `swift` makes each "program" a shell script that
// is the code the call sent, and lets a test hold a build, or a run, at a chosen point. Nothing is
// compiled, and the real script workspace is not touched.

import Foundation
@testable import OCCTMCPCore
import Testing

@Suite("execute_script concurrency", .serialized)
struct ExecuteScriptConcurrencyTests {

    /// How long a test waits for something that should happen.
    ///
    /// It only bounds a hang. The whole suite starts at once, and on a CI runner a task has waited
    /// more than 20 s for a thread, so it is far above what the work takes. The shell scripts here
    /// give up after 180 s, so nothing releases itself before the test has given up on it.
    static let patience = 60.0

    /// A scratch workspace and the stand-in toolchain that "builds" in it.
    ///
    /// `build` copies main.swift to `bin/Script`, by a rename so a program already running keeps
    /// its own file, as one built by a linker does. `run` executes `bin/Script`. Code holding the
    /// word `HOLD-BUILD` makes its build wait for `build-gate` before it reads main.swift, and a
    /// program holding `HOLD-RUN` makes `swift run` wait for `run-gate` before it starts it.
    struct Workspace {
        let root: URL
        let package: URL
        let swift: URL

        init() throws {
            root = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("occtmcp-workspace-\(UUID().uuidString)")
            package = root.appendingPathComponent("package")
            swift = root.appendingPathComponent("fake-swift")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let body = """
                #!/bin/sh
                root="\(root.path)"
                verb="$1"
                show=""
                package=""
                previous=""
                for argument in "$@"; do
                    [ "$previous" = --package-path ] && package="$argument"
                    [ "$argument" = --show-bin-path ] && show=yes
                    previous="$argument"
                done
                wait_for() {
                    waited=0
                    while [ ! -e "$1" ] && [ "$waited" -lt 3600 ]; do
                        sleep 0.05
                        waited=$((waited + 1))
                    done
                }
                if [ "$verb" = build ] && [ -n "$show" ]; then
                    echo "$package/bin"
                elif [ "$verb" = build ]; then
                    if grep -q HOLD-BUILD "$package/Sources/Script/main.swift"; then
                        touch "$root/build-began"
                        wait_for "$root/build-gate"
                    fi
                    if grep -q FAIL-BUILD "$package/Sources/Script/main.swift"; then
                        echo "error: this does not compile" >&2
                        exit 1
                    fi
                    mkdir -p "$package/bin"
                    cp "$package/Sources/Script/main.swift" "$package/bin/Script.new"
                    chmod +x "$package/bin/Script.new"
                    mv "$package/bin/Script.new" "$package/bin/Script"
                else
                    if grep -q HOLD-RUN "$package/bin/Script"; then
                        touch "$root/run-began"
                        wait_for "$root/run-gate"
                    fi
                    exec "$package/bin/Script"
                fi
                """
            try body.write(to: swift, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: swift.path)
        }

        func file(_ name: String) -> URL { root.appendingPathComponent(name) }
        func exists(_ name: String) -> Bool {
            FileManager.default.fileExists(atPath: file(name).path)
        }
        func create(_ name: String) {
            FileManager.default.createFile(atPath: file(name).path, contents: Data())
        }
        var mainSwift: String {
            let url = package.appendingPathComponent("Sources/Script/main.swift")
            return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        }
        func remove() { try? FileManager.default.removeItem(at: root) }

        /// What a program that prints `mark` looks like, after `before` has run.
        func program(_ mark: String, note: String = "", before: String = "") -> String {
            "#!/bin/sh\n# \(note)\n\(before)\necho MARK=\(mark)\n"
        }

        /// One call, through the runner `execute` uses.
        func run(_ code: String) -> @Sendable () async throws -> ExecuteScriptTool.RunResult {
            let runner = ExecuteScriptTool.workspaceRunner(swift: swift.path, workspace: package)
            let stage = root.appendingPathComponent("stage-\(UUID().uuidString)")
            return { try await runner(code, stage) }
        }
    }

    /// Wait until `ready` or `seconds` have gone, and say which.
    @discardableResult
    func until(_ seconds: Double, _ ready: () -> Bool) async throws -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !ready() {
            guard Date() < deadline else { return false }
            try await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

    func output(_ result: Result<ExecuteScriptTool.RunResult, Error>?) throws -> String {
        let run = try #require(result, "the call did not return").get()
        return run.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @Test("a call made while another is building does not change what that one builds")
    func overlappingBuild() async throws {
        let workspace = try Workspace()
        defer { workspace.remove() }

        let first = Task {
            await finishing(
                within: Self.patience, workspace.run(workspace.program("A", note: "HOLD-BUILD")))
        }
        try #require(try await until(Self.patience) { workspace.exists("build-began") })
        let second = Task {
            await finishing(within: Self.patience, workspace.run(workspace.program("B")))
        }
        // Time for the second call to write its script over the first's, if nothing stops it.
        try await until(1) { workspace.mainSwift.contains("MARK=B") }
        workspace.create("build-gate")

        #expect(try output(await first.value) == "MARK=A")
        #expect(try output(await second.value) == "MARK=B")
    }

    @Test(
        "a call that lands between another's build and its run does not change what that one runs")
    func overlappingRun() async throws {
        let workspace = try Workspace()
        defer { workspace.remove() }

        let done = Flag()
        let first = Task {
            let result = await finishing(
                within: Self.patience, workspace.run(workspace.program("A", note: "HOLD-RUN")))
            done.set()
            return result
        }
        // Either `swift run` is waiting to start the program, or the call needed no `swift run`.
        try #require(try await until(Self.patience) { workspace.exists("run-began") || done.isSet })
        let second = await finishing(within: Self.patience, workspace.run(workspace.program("B")))
        workspace.create("run-gate")

        #expect(try output(await first.value) == "MARK=A")
        #expect(try output(second) == "MARK=B")
    }

    @Test("a script that is still running does not hold up the next call")
    func runningScriptBlocksNobody() async throws {
        let workspace = try Workspace()
        defer { workspace.remove() }
        // The program waits for `release`, for at most 30 s.
        let waits = """
            touch "\(workspace.file("running").path)"
            waited=0
            while [ ! -e "\(workspace.file("release").path)" ] && [ $waited -lt 3600 ]; do
                sleep 0.05
                waited=$((waited + 1))
            done
            """
        let long = Task {
            await finishing(
                within: 3 * Self.patience, workspace.run(workspace.program("LONG", before: waits)))
        }
        try #require(try await until(Self.patience) { workspace.exists("running") })

        let next = await finishing(within: Self.patience, workspace.run(workspace.program("NEXT")))
        #expect(try output(next) == "MARK=NEXT")
        #expect(!workspace.exists("release"), "the long script was still waiting")
        workspace.create("release")
        #expect(try output(await long.value) == "MARK=LONG")
    }

    @Test("each call runs a copy of its own, outside the workspace, and removes it afterwards")
    func runsItsOwnCopy() async throws {
        let workspace = try Workspace()
        defer { workspace.remove() }

        let result = await finishing(
            within: Self.patience, workspace.run("#!/bin/sh\necho \"$0\"\n"))
        let program = try output(result)

        #expect(program.hasSuffix("/Script"), "\(program)")
        #expect(!program.contains(workspace.root.lastPathComponent), "ran \(program)")
        #expect(
            !FileManager.default.fileExists(
                atPath: URL(fileURLWithPath: program).deletingLastPathComponent().path),
            "the copy was left behind")
    }

    @Test("the program is copied while the workspace is still locked")
    func copiedUnderTheLock() async throws {
        let workspace = try Workspace()
        defer { workspace.remove() }
        let lock = workspace.package.appendingPathComponent(ExecuteScriptTool.workspaceLockName)
        let held = Flag()

        let build = try await ExecuteScriptTool.buildScript(
            code: workspace.program("A"), into: workspace.file("own"),
            swift: workspace.swift.path, workspace: workspace.package
        ) { products, directory in
            // A second open of the lock file cannot take it while the build holds it.
            let descriptor = open(lock.path, O_RDWR)
            defer { close(descriptor) }
            if flock(descriptor, LOCK_EX | LOCK_NB) != 0 && errno == EWOULDBLOCK { held.set() }
            try ExecuteScriptTool.copyProgram(from: products, into: directory)
        }

        #expect(build.exitCode == 0)
        #expect(held.isSet, "the lock was free while the program was copied")
    }

    @Test("a call removes the copy a server that has ended left behind, and no live server's")
    func abandonedCopiesAreRemoved() async throws {
        let workspace = try Workspace()
        defer { workspace.remove() }
        let ended = Process()
        ended.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        let exited = ProcessExit(ended)
        try ended.run()
        _ = await exited.status()

        let runs = ExecuteScriptTool.runsDirectory
        let left = runs.appendingPathComponent("\(ended.processIdentifier)-\(UUID().uuidString)")
        let kept = runs.appendingPathComponent("\(getpid())-\(UUID().uuidString)")
        for directory in [left, kept] {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: kept) }

        let result = await finishing(within: Self.patience, workspace.run(workspace.program("A")))

        #expect(try output(result) == "MARK=A")
        #expect(
            !FileManager.default.fileExists(atPath: left.path), "the ended server's copy stayed")
        #expect(FileManager.default.fileExists(atPath: kept.path), "a live server's copy was taken")
    }

    @Test("the copy takes the resource bundles and libraries beside the program, and no more")
    func copyTakesWhatTheProgramLoads() throws {
        let workspace = try Workspace()
        defer { workspace.remove() }
        let products = workspace.file("products")
        let copy = workspace.file("copy")
        let fm = FileManager.default
        for directory in ["Pkg_Target.bundle", "Some.framework", "Script.dSYM"] {
            try fm.createDirectory(
                at: products.appendingPathComponent(directory), withIntermediateDirectories: true)
        }
        for file in [
            "Script", "libthing.dylib", "OCCTSwift.o", "Pkg_Target.bundle/default.metallib",
        ] {
            try Data(file.utf8).write(to: products.appendingPathComponent(file))
        }

        try ExecuteScriptTool.copyProgram(from: products, into: copy)

        #expect(
            try fm.contentsOfDirectory(atPath: copy.path).sorted()
                == ["Pkg_Target.bundle", "Script", "Some.framework", "libthing.dylib"])
        #expect(
            fm.fileExists(
                atPath: copy.appendingPathComponent("Pkg_Target.bundle/default.metallib").path))
    }

    @Test("a build that fails reports it and leaves the workspace free for the next call")
    func failedBuild() async throws {
        let workspace = try Workspace()
        defer { workspace.remove() }

        let failed = await finishing(
            within: Self.patience, workspace.run(workspace.program("A", note: "FAIL-BUILD")))
        let result = try #require(failed, "the call did not return").get()
        #expect(result.exitCode == 1)
        #expect(result.stderr.contains("this does not compile"), "\(result.stderr)")

        let next = await finishing(within: Self.patience, workspace.run(workspace.program("B")))
        #expect(try output(next) == "MARK=B")
    }

    @Test("a call waits for another process that holds the workspace, and can be cancelled")
    func anotherProcessHoldsTheWorkspace() async throws {
        let workspace = try Workspace()
        defer { workspace.remove() }
        try FileManager.default.createDirectory(
            at: workspace.package, withIntermediateDirectories: true)

        // Another server stands for `lockf`, which holds the lock until `release` appears.
        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: "/usr/bin/lockf")
        holder.arguments = [
            "-k", workspace.package.appendingPathComponent(".occtmcp-build.lock").path,
            "/bin/sh", "-c",
            "touch \"$0/held\"; n=0; while [ ! -e \"$0/release\" ] && [ $n -lt 3600 ]; "
                + "do sleep 0.05; n=$((n + 1)); done",
            workspace.root.path,
        ]
        let exited = ProcessExit(holder)
        try holder.run()
        defer { workspace.create("release") }
        try #require(try await until(Self.patience) { workspace.exists("held") })

        let cancelled = Task { try await workspace.run(workspace.program("C"))() }
        let waiting = Task {
            await finishing(within: Self.patience, workspace.run(workspace.program("D")))
        }
        let wrote = try await until(1) { !workspace.mainSwift.isEmpty }
        #expect(!wrote, "a script was written while another process held the workspace")

        cancelled.cancel()
        let outcome = await finishing(within: Self.patience) { await cancelled.result }
        #expect(throws: CancellationError.self) {
            _ = try #require(outcome, "a cancelled call went on waiting").get().get()
        }

        workspace.create("release")
        #expect(await exited.status() == 0)
        #expect(try output(await waiting.value) == "MARK=D")
    }

    /// A flag one task sets and another reads.
    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() {
            lock.lock()
            defer { lock.unlock() }
            value = true
        }
        var isSet: Bool {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }
}
