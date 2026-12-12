// ExecuteScriptBuild: from a call's code to a built program of its own (SecondMouseAU/OCCTMCP#347).
// Every server on the machine shares one script workspace, with one main.swift and one product, and
// the MCP SDK runs each request in its own task. So the write of main.swift, the build and a copy of
// what it built happen under a lock on the workspace, held against this process and every other,
// and the call runs its copy after the lock is released: a script that never ends holds up no one.

import Foundation

extension ExecuteScriptTool {

    /// The file in the workspace whose `flock` every build holds.
    ///
    /// Servers that share a workspace agree on it, so it does not change.
    static let workspaceLockName = ".occtmcp-build.lock"

    /// The name of the product the workspace's package builds.
    static let productName = "Script"

    /// Where each run's own copy of its program is made.
    static var runsDirectory: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("occtmcp-run", isDirectory: true)
    }

    /// A directory for one run's copy, named for this process so a later one can tell if it is
    /// still wanted.
    static func newRunDirectory() -> URL {
        runsDirectory.appendingPathComponent(
            "\(getpid())-\(UUID().uuidString)", isDirectory: true)
    }

    /// Removes the copies of servers that ended while their scripts ran.
    ///
    /// A call removes its own copy when its script ends, so only a process that is gone leaves one.
    static func removeAbandonedRuns() {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: runsDirectory.path)) ?? [] {
            guard let owner = pid_t(name.prefix { $0 != "-" }), owner > 0,
                kill(owner, 0) != 0, errno == ESRCH
            else { continue }
            try? fm.removeItem(at: runsDirectory.appendingPathComponent(name))
        }
    }

    /// Builds `code` in the shared `workspace` and copies the program into `directory`.
    ///
    /// Waits for as long as another call, in this process or another, is building there, and gives
    /// up with a `CancellationError` when the task is cancelled. A result with a non-zero exit code
    /// is the build's own failure, and nothing was copied. `copy` is `copyProgram`; a test gives its
    /// own to see that the copy is made while the lock is held.
    static func buildScript(
        code: String, into directory: URL, swift: String, workspace: URL,
        copy: @Sendable (_ products: URL, _ directory: URL) throws -> Void = {
            try copyProgram(from: $0, into: $1)
        }
    ) async throws -> RunResult {
        try await withWorkspaceLock(at: workspace) {
            do {
                try ensureWorkspace(at: workspace)
                try writeUserScript(code: code, at: workspace)
            } catch {
                throw WorkspaceSetupError(underlying: error)
            }
            let arguments = ["build", "-c", "release", "--package-path", workspace.path]
            let build = try await runProcess(
                executable: swift, args: arguments, currentDirectory: workspace)
            if build.exitCode != 0 { return build }
            let located = try await runProcess(
                executable: swift, args: arguments + ["--show-bin-path"],
                currentDirectory: workspace)
            if located.exitCode != 0 { return located }
            let products = located.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            do {
                try copy(URL(fileURLWithPath: products), directory)
            } catch {
                throw WorkspaceSetupError(underlying: error)
            }
            return build
        }
    }

    /// Copies the built program, with any resource bundle or library beside it, into `directory`.
    ///
    /// A copy, never a link: the next build may write over the product in place. On APFS a copy
    /// takes no time or space until one side changes.
    static func copyProgram(from products: URL, into directory: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try fm.copyItem(
            at: products.appendingPathComponent(productName).resolvingSymlinksInPath(),
            to: directory.appendingPathComponent(productName))
        let beside: Set<String> = ["bundle", "dylib", "framework"]
        for name in try fm.contentsOfDirectory(atPath: products.path)
        where beside.contains((name as NSString).pathExtension) {
            try fm.copyItem(
                at: products.appendingPathComponent(name),
                to: directory.appendingPathComponent(name))
        }
    }

    /// Runs `body` holding the workspace's lock, which no other call or process holds meanwhile.
    ///
    /// The wait suspends the task between tries and never blocks its thread. The lock is released
    /// when the file is closed, which the system also does for a process that dies.
    static func withWorkspaceLock<T>(
        at workspace: URL, _ body: () async throws -> T
    ) async throws -> T {
        let descriptor: Int32
        do {
            try FileManager.default.createDirectory(
                at: workspace, withIntermediateDirectories: true)
            descriptor = open(
                workspace.appendingPathComponent(workspaceLockName).path,
                O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } catch {
            throw WorkspaceSetupError(underlying: error)
        }
        defer { close(descriptor) }
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            guard code == EWOULDBLOCK || code == EINTR else {
                throw WorkspaceSetupError(
                    underlying: POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO))
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        return try await body()
    }
}
