// How a tool replaces a body's file (SecondMouseAU/OCCTMCP#362), or removes the body it was made
// from (SecondMouseAU/OCCTMCP#371). Calls in this process that edit one file take turns
// (`BodyFileTurn`), so the second starts from what the first wrote. A replaced file's result is
// staged beside it and renamed over it (`BodyFileEdit`), so no reader sees part of it. Another
// process on the same scene (a second server, the Node server) cannot be made to wait for a turn:
// the rename or removal is made under `manifest.lock`, and only while the file still holds what the
// result was made from.

import Foundation
import ScriptHarness

/// One call's turn at editing a file.
///
/// Calls in this process that name the same file go one at a time, in the order they ask. A turn is
/// not re-entrant: asking for the same file again before `end()` waits for itself.
struct BodyFileTurn: Sendable {
    private let key: String?

    /// Waits for the turn at the file that body `bodyId` names.
    ///
    /// A body that cannot be resolved has no file to wait for: the turn is had at once, and the tool
    /// goes on to say why.
    static func take(bodyId: String, store: ManifestStore) async -> BodyFileTurn {
        await take(bodyIds: [bodyId], store: store).first ?? BodyFileTurn(key: nil)
    }

    /// Waits for the turns at the files that the bodies `bodyIds` name.
    ///
    /// The one way to hold more than one turn: each file is taken once, and in the order of the
    /// keys, so two calls that want the same files never wait for each other. A body that cannot
    /// be resolved has no file to wait for.
    static func take(bodyIds: [String], store: ManifestStore) async -> [BodyFileTurn] {
        var keys = fileKeys(of: bodyIds, store: store)
        while true {
            var turns: [BodyFileTurn] = []
            for key in keys {
                await Queue.shared.enter(key)
                turns.append(BodyFileTurn(key: key))
            }
            // The call waited for may have given a body another file under the same id, as a
            // `boolean_op` that takes an input's id does. A turn at the old one holds nobody back.
            let now = fileKeys(of: bodyIds, store: store)
            if now == keys { return turns }
            for turn in turns { turn.end() }
            keys = now
        }
    }

    /// The keys of the files the bodies name now, each once, in order.
    private static func fileKeys(of bodyIds: [String], store: ManifestStore) -> [String] {
        let manifest = try? store.requireScene()
        let outputDir = (store.path as NSString).deletingLastPathComponent
        let files = bodyIds.compactMap { manifest?.body(withId: $0)?.file }
        return Set(files.map { fileKey("\(outputDir)/\($0)") }).sorted()
    }

    /// Waits for the turn at the file at `path`.
    static func take(path: String) async -> BodyFileTurn {
        let key = fileKey(path)
        await Queue.shared.enter(key)
        return BodyFileTurn(key: key)
    }

    private static func fileKey(_ path: String) -> String {
        // Lowercased because the scene may sit on a case-insensitive volume.
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path.lowercased()
    }

    /// Hands the turn to the call that has waited longest.
    ///
    /// Call it once.
    func end() {
        if let key { Queue.shared.leave(key) }
    }

    /// `@unchecked Sendable` is safe here: `waiting` is only touched under `lock`.
    private final class Queue: @unchecked Sendable {
        static let shared = Queue()

        private let lock = NSLock()
        /// The files being edited, each with the calls waiting for it.
        private var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]

        func enter(_ key: String) async {
            await withCheckedContinuation { continuation in
                lock.lock()
                if waiting[key] == nil {
                    waiting[key] = []
                    lock.unlock()
                    continuation.resume()
                } else {
                    waiting[key, default: []].append(continuation)
                    lock.unlock()
                }
            }
        }

        func leave(_ key: String) {
            lock.lock()
            var queue = waiting[key] ?? []
            let next = queue.isEmpty ? nil : queue.removeFirst()
            waiting[key] = next == nil ? nil : queue
            lock.unlock()
            next?.resume()
        }
    }
}

/// A change that depends on a body's file: what the file held, and where a replacement is staged.
struct BodyFileEdit {
    let bodyId: String
    /// The body's file as the manifest names it.
    let file: String
    /// Where the result is written before it replaces the file.
    let staged: String
    /// The path replaced: the body's file, followed if it is a symlink.
    private let target: String
    private let madeFrom: Data

    /// Notes what the file holds now.
    ///
    /// Make it before the file is read for its shape, so that a change between the two is caught.
    init(bodyId: String, file: String, outputDir: String) throws {
        self.bodyId = bodyId
        self.file = file
        target = URL(fileURLWithPath: "\(outputDir)/\(file)").resolvingSymlinksInPath().path
        madeFrom = try Data(contentsOf: URL(fileURLWithPath: target))
        staged = Self.stagingPath(beside: target)
    }

    /// Throws unless `current` has the body, on the same file, holding what it held.
    ///
    /// Call it inside `ManifestStore.update`, so that no writer that takes `manifest.lock` can
    /// change the file between the check and what is done on the strength of it.
    func requireUnchanged(in current: ScriptManifest) throws {
        guard let body = current.body(withId: bodyId) else {
            throw ManifestError.bodyNotFound(bodyId)
        }
        guard body.file == file,
            (try? Data(contentsOf: URL(fileURLWithPath: target))) == madeFrom
        else {
            throw BodyFileError.changed(bodyId: bodyId)
        }
    }

    /// Renames the staged result over the body's file.
    ///
    /// Call it inside `ManifestStore.update`. Nothing is written, and it throws, when
    /// `requireUnchanged(in:)` does.
    ///
    /// - Returns: the fingerprint of the file as this edit left it, for `HistoryRegistry.commit`.
    func publish(into current: ScriptManifest) throws -> HistoryRegistry.FileFingerprint {
        try requireUnchanged(in: current)
        guard let fingerprint = HistoryRegistry.fingerprint(atPath: staged) else {
            throw BodyFileError.notReplaced(path: target, reason: "the staged result is gone")
        }
        try Self.rename(staged, over: target)
        return fingerprint
    }

    /// Removes the staged result, if it is still there.
    func discard() {
        try? FileManager.default.removeItem(atPath: staged)
    }

    /// Has `write` make a file beside `path`, then renames it over `path`.
    ///
    /// For a file that is not tied to a scene body, so the file is only never seen partly written.
    /// `publish` is given the rename, and may refuse it.
    static func replaceFile(
        atPath path: String, _ write: (_ staged: String) throws -> Void,
        publish: (_ rename: () throws -> Void) throws -> Void
    ) throws {
        let target = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        let staged = stagingPath(beside: target)
        defer { try? FileManager.default.removeItem(atPath: staged) }
        try write(staged)
        try publish { try rename(staged, over: target) }
    }

    /// `path` with its symlinks followed and, where the volume ignores case, spelled as stored.
    static func storedPath(_ path: String) -> String {
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        if let stored = try? url.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath {
            return stored
        }
        // Nothing is there yet: go by the directory it would be in.
        let parent = url.deletingLastPathComponent()
        let values = try? parent.resourceValues(forKeys: [.canonicalPathKey])
        return "\(values?.canonicalPath ?? parent.path)/\(url.lastPathComponent)"
    }

    /// Whether `path`, with its symlinks followed, is inside `directory`.
    static func isPath(_ path: String, inside directory: String) -> Bool {
        storedPath(path).hasPrefix(storedPath(directory) + "/")
    }

    private static func stagingPath(beside path: String) -> String {
        "\((path as NSString).deletingLastPathComponent)/.\(UUID().uuidString).partial"
    }

    /// Renames `staged` over `path`.
    static func rename(_ staged: String, over path: String) throws {
        guard Foundation.rename(staged, path) == 0 else {
            throw BodyFileError.notReplaced(path: path, reason: String(cString: strerror(errno)))
        }
    }
}

extension ScriptManifest {
    /// The bodies whose file a write to `path` would land on, however `path` names it.
    ///
    /// With `hardLinks`, also those whose file is another name of the one at `path`, which a write
    /// into the file changes and a rename over it does not.
    func bodies(writtenBy path: String, outputDir: String, hardLinks: Bool = false)
        -> [BodyDescriptor]
    {
        let written = BodyFileEdit.storedPath(path)
        let inode = hardLinks ? SceneFiles.inode(path) : nil
        return bodies.filter {
            SceneFiles.names($0.file, outputDir: outputDir, written: written, inode: inode)
        }
    }
}

/// Why a tool did not replace a file.
///
/// Nothing was written.
enum BodyFileError: LocalizedError, CustomStringConvertible {
    /// A body's file is not what an edit of it was made from.
    case changed(bodyId: String)
    /// The staged result could not take the file's place.
    case notReplaced(path: String, reason: String)
    /// A body's file, which an edit starts from, could not be read.
    case unreadable(path: String, reason: String)
    /// The path is the file of a body that no edit can name.
    case noId(path: String)
    /// The path was none of the scene's files when the call began, and is one now.
    ///
    /// `what` says which, as `SceneFiles.Claim.phrase` does.
    case claimed(path: String, what: String)
    /// The path a caller gave is a file of the scene, which no tool writes over (#384).
    case sceneFile(tool: String, argument: String, what: String)
    /// A file that was made beside the path could not take the path's place.
    case notWritten(path: String, reason: String)

    var description: String {
        switch self {
        case .changed(let bodyId):
            return "Body \"\(bodyId)\" changed while the tool ran. "
                + "Nothing was written: run it again."
        case .notReplaced(let path, let reason):
            return "Failed to write BREP at \(path): \(reason)"
        case .unreadable(let path, let reason):
            return "Failed to read BREP at \(path): \(reason)"
        case .noId(let path):
            return "\(path) is the file of a body with no id, so it was not written. "
                + "Give another path."
        case .claimed(let path, let what):
            return "\(path) became \(what) while the tool ran. "
                + "Nothing was written: run it again."
        case .sceneFile(let tool, let argument, let what):
            return "\(tool): \(argument) is \(what). A tool never writes over a file of the "
                + "scene: give another \(argument). Nothing was written."
        case .notWritten(let path, let reason):
            return "Failed to write \(path): \(reason)"
        }
    }

    var errorDescription: String? { description }
}
