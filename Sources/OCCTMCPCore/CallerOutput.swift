// A file that a tool writes where its caller said (SecondMouseAU/OCCTMCP#384).
//
// A caller's path can be any path, the scene's files included, so every tool that writes to one
// makes a `CallerOutput` first: it refuses a path that is a file of the scene (`SceneFiles.claim`),
// has the tool write to a file of its own beside the path, and moves that into place afterwards,
// taking `manifest.lock` only for the look and the move, and only where the path is in the scene
// directory. Nothing is written to the path while the tool runs, so the lock is never held for a long
// write, a reader never sees half of a file, and a path that becomes a body's file meanwhile is
// caught. An output of several files (a text glTF and its buffer) is moved in one file after
// another, each whole, after every path was looked at. A tool that writes a path of its own
// choosing (a new body's file) does not belong here.

import Foundation
import ScriptHarness

struct CallerOutput {
    /// The path the caller gave.
    let path: String
    /// Set when `path` is a body's file, for a tool that said it edits one.
    let body: BodyDescriptor?
    private let store: ManifestStore
    private let hardLinks: Bool

    private var outputDir: String { (store.path as NSString).deletingLastPathComponent }

    /// Claims the path that a tool is to write.
    ///
    /// Make it before the tool's work, so that a call that cannot write is answered at once. Throws
    /// when `path` is a file of the scene, and for a path in the scene directory while the manifest
    /// cannot be parsed, because then no file there is known to be safe to replace.
    ///
    /// A tool that replaces a body's file as an in-place edit does (`NamedBREPOutput`) says
    /// `editsBody`, and a path that is a body's file is answered in `body`. Such a tool renames over
    /// another name of the file, which is no matter to it; any other tool refuses a hard link as it
    /// refuses the file.
    init(
        path: String, tool: String, argument: String, editsBody: Bool = false,
        store: ManifestStore = ManifestStore()
    ) throws {
        self.path = path
        self.store = store
        hardLinks = !editsBody
        let manifest: ScriptManifest?
        do {
            manifest = try store.requireSceneOrAbsent()
        } catch {
            guard
                !BodyFileEdit.isPath(
                    path, inside: (store.path as NSString).deletingLastPathComponent)
            else { throw error }
            manifest = nil
        }
        let claim = SceneFiles.claim(
            on: path, in: manifest,
            outputDir: (store.path as NSString).deletingLastPathComponent, hardLinks: hardLinks)
        if case .body(let found)? = claim, editsBody {
            body = found
        } else if let claim {
            throw BodyFileError.sceneFile(tool: tool, argument: argument, what: claim.phrase)
        } else {
            body = nil
        }
    }

    /// The output of a picture that a tool makes only when asked: the caller's `path`, else
    /// `defaultPath`, and nil when `wanted` is false.
    ///
    /// A default path is claimed too: no tool writes over a file of the scene.
    static func picture(
        wanted: Bool, path: String?, default defaultPath: @autoclosure () -> String,
        tool: String, argument: String, store: ManifestStore
    ) throws -> CallerOutput? {
        guard wanted else { return nil }
        return try CallerOutput(
            path: path ?? defaultPath(), tool: tool, argument: argument, store: store)
    }

    /// Has `produce` write to a file of its own beside the path, then moves that into place.
    ///
    /// `produce` is given a path with the name the caller gave, so a writer that goes by the
    /// extension still does. What it writes in that directory is moved, so a writer that makes a
    /// second file named after its output (a text glTF's buffer) is covered. The path is followed if
    /// it is a symlink, so that a link stays a link. A path in the scene directory is looked at
    /// again, and the move made, under `manifest.lock`, so nothing waits for the write itself;
    /// elsewhere no lock is taken.
    ///
    /// - Parameters:
    ///   - createsDirectory: whether to make the path's directory when it is not there.
    ///   - produce: writes the file, at the path it is given.
    /// - Returns: what `produce` answered.
    /// - Throws: `BodyFileError` when the path became a file of the scene, or the file could not be
    ///   written or moved; what `produce` throws, with the caller's path where it named the staged one.
    func write<T>(createsDirectory: Bool = false, _ produce: (_ staged: String) throws -> T) throws
        -> T
    {
        let fm = FileManager.default
        let target = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let directory = target.deletingLastPathComponent()
        let area = directory.appendingPathComponent(".\(UUID().uuidString).partial")
        let name = (path as NSString).lastPathComponent
        // The directories this call makes for the path, innermost first, so that a call that fails
        // does not leave them: only an empty one is removed, and one that took the file stays.
        var made: [String] = []
        if createsDirectory {
            var missing = directory
            while !fm.fileExists(atPath: missing.path) {
                made.append(missing.path)
                missing.deleteLastPathComponent()
            }
        }
        defer {
            for directory in made {
                if rmdir(directory) != 0 { break }
            }
        }
        do {
            if createsDirectory {
                try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            try fm.createDirectory(at: area, withIntermediateDirectories: false)
        } catch {
            // The error names the directory made for the write, which the caller never saw.
            let reason =
                fm.fileExists(atPath: directory.path)
                ? error.localizedDescription.replacingOccurrences(
                    of: area.lastPathComponent, with: name)
                : "the directory \(directory.path) does not exist"
            throw BodyFileError.notWritten(path: path, reason: reason)
        }
        defer { try? fm.removeItem(at: area) }
        let staged = area.appendingPathComponent(name).path

        let result: T
        do {
            result = try produce(staged)
        } catch {
            throw Self.namingTheCaller(error, staged: staged, path: path)
        }

        let moves = ((try? fm.contentsOfDirectory(atPath: area.path)) ?? []).map {
            (
                from: area.appendingPathComponent($0).path,
                to: $0 == name ? target.path : directory.appendingPathComponent($0).path
            )
        }
        func moveIn(_ manifest: ScriptManifest?) throws {
            for move in moves {
                if let now = SceneFiles.claim(
                    on: move.to, in: manifest, outputDir: outputDir, hardLinks: hardLinks)
                {
                    throw BodyFileError.claimed(path: path, what: now.phrase)
                }
            }
            for move in moves { try BodyFileEdit.rename(move.from, over: move.to) }
        }
        if BodyFileEdit.isPath(path, inside: outputDir) {
            try store.locked { try moveIn($0) }
        } else {
            try moveIn(try? store.requireSceneOrAbsent())
        }
        return result
    }

    /// `error` with the staged file's path replaced by the caller's path.
    ///
    /// A writer's message names the file it was given, which is not the one the caller named.
    private static func namingTheCaller(_ error: Error, staged: String, path: String) -> Error {
        let message = error.localizedDescription
        guard message.contains(staged) else { return error }
        return WriterFailure(message: message.replacingOccurrences(of: staged, with: path))
    }

    /// A writer's own message, with the caller's path where it named the staged file.
    private struct WriterFailure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
}
