// Manifest helpers: read / write `manifest.json` under the resolved
// output directory. Re-uses `ScriptManifest` and `BodyDescriptor` from
// ScriptHarness so the on-disk format is identical to whatever
// occtkit / ScriptContext write.

import Foundation
import ScriptHarness

public struct ManifestStore: Sendable {
    public let path: String

    /// How long `update` and `write` wait for another writer's lock before throwing.
    public let lockTimeout: TimeInterval

    public init(path: String = OCCTMCPPaths.manifestPath(), lockTimeout: TimeInterval = 30) {
        self.path = path
        self.lockTimeout = lockTimeout
    }

    /// Path of the advisory lock file, next to the manifest.
    ///
    /// It is a separate file because the atomic write replaces the manifest's inode, which would
    /// drop a lock held on the manifest itself. A relative `path` resolves against the current
    /// working directory, as `read()` and `write(_:)` do.
    public var lockPath: String {
        URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent(
            "manifest.lock"
        ).path
    }

    /// Load the manifest from disk, or nil if the file does not exist.
    ///
    /// Throws if the file exists but cannot be parsed.
    public func read() throws -> ScriptManifest? {
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: path) else {
            return nil
        }
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(ScriptManifest.self, from: data)
    }

    /// Load the manifest, throwing a `ManifestError` that tells an absent file from a malformed one.
    public func requireScene() throws -> ScriptManifest {
        do {
            if let manifest = try read() { return manifest }
        } catch {
            throw ManifestError.malformed(path: path, reason: error.localizedDescription)
        }
        throw ManifestError.noScene
    }

    /// Load the manifest, nil when the file is absent, throwing `ManifestError.malformed` when it
    /// exists but cannot be parsed.
    public func requireSceneOrAbsent() throws -> ScriptManifest? {
        do {
            return try read()
        } catch {
            throw ManifestError.malformed(path: path, reason: error.localizedDescription)
        }
    }

    /// Write the manifest to disk with an updated timestamp, under the manifest lock.
    public func write(_ manifest: ScriptManifest) throws {
        try withLock {
            _ = try commit(manifest, willWrite: nil)
        }
    }

    /// Read, transform and atomically rewrite the manifest while holding the manifest lock.
    ///
    /// `transform` receives the current manifest (nil when the file is absent) and returns the
    /// manifest to write. `willWrite` receives the exact bytes about to be written, under the
    /// lock and before the atomic rename; throwing from either closure aborts without writing.
    /// A malformed existing manifest throws `ManifestError.malformed` and is never overwritten.
    ///
    /// Not re-entrant: calling `update` or `write` on the same path from inside a closure
    /// waits for the lock and throws `ManifestError.lockTimeout`.
    ///
    /// - Returns: the manifest that was written, with its refreshed timestamp.
    @discardableResult
    public func update(
        willWrite: ((_ data: Data) throws -> Void)? = nil,
        _ transform: (_ current: ScriptManifest?) throws -> ScriptManifest
    ) throws -> ScriptManifest {
        try update(willWrite: willWrite, written: { _ in }, transform)
    }

    /// `update` for a tool's change to the scene.
    ///
    /// The manifest it replaces goes to `history` only once the write has succeeded, so a call
    /// that is refused or fails records nothing. `transform` passes `drop` the file of each body
    /// it takes out. Those are deleted after the write and before the lock is let go, so that no
    /// writer has taken one of the names meanwhile, and a file a body of the written manifest
    /// still names is kept (SecondMouseAU/OCCTMCP#375).
    ///
    /// A file that is not inside the scene directory is never deleted, and one that cannot be
    /// deleted stays. `left` says which and why, so that the tool can say so
    /// (SecondMouseAU/OCCTMCP#391).
    ///
    /// - Returns: the manifest that was written, and the files that stayed.
    @discardableResult
    func change(
        recordingIn history: SceneHistory,
        isolation: isolated (any Actor)? = #isolation,
        _ transform: (_ current: ScriptManifest?, _ drop: (String) -> Void) throws -> ScriptManifest
    ) async throws -> (manifest: ScriptManifest, left: [SceneFiles.Leftover]) {
        var replaced: ScriptManifest?
        var dropped: [String] = []
        var left: [SceneFiles.Leftover] = []
        let written = try update(
            willWrite: nil, written: { left = deleteUnnamed(dropped, in: $0) },
            { current in
                replaced = current
                return try transform(current) { dropped.append($0) }
            })
        if let replaced { await history.record(replaced) }
        return (written, left)
    }

    /// `update`, calling `written` once the manifest is written and before the lock is let go.
    ///
    /// For a write whose housekeeping has to be made while no other writer can have changed the
    /// scene: a file it removes with `deleteUnnamed` is checked against the manifest it wrote.
    func update(
        willWrite: ((_ data: Data) throws -> Void)?,
        written: (ScriptManifest) -> Void,
        _ transform: (_ current: ScriptManifest?) throws -> ScriptManifest
    ) throws -> ScriptManifest {
        try withLock {
            let current: ScriptManifest?
            do {
                current = try read()
            } catch {
                throw ManifestError.malformed(path: path, reason: error.localizedDescription)
            }
            let manifest = try commit(try transform(current), willWrite: willWrite)
            written(manifest)
            return manifest
        }
    }

    /// Deletes each of `files` that no body or graph of `manifest` reads through.
    ///
    /// By where a file really is and ignoring case, since the scene may sit on a volume that does
    /// (`SceneFiles.readLocations`): a file that a body reads through a symlink, or through a chain
    /// of them, is kept (SecondMouseAU/OCCTMCP#385), and a link that no body reads through goes and
    /// leaves what it points at. `unlink` and not a recursive remove: a body with an empty file
    /// name would name the scene directory.
    ///
    /// A file that is not inside the scene directory, or is one the scene keeps, is left alone,
    /// though a manifest names it (SecondMouseAU/OCCTMCP#391). The entry that is checked is the one
    /// that is unlinked: the directory it is in with its links followed, and its own name. A file
    /// named twice is named once.
    ///
    /// - Returns: the files that stay though no body reads through them, with why. A file that is
    ///   already gone is what was wanted, and is not one.
    @discardableResult
    func deleteUnnamed(_ files: [String], in manifest: ScriptManifest) -> [SceneFiles.Leftover] {
        let directory = (path as NSString).deletingLastPathComponent
        let read = SceneFiles.readLocations(of: manifest, outputDir: directory)
        let scene = BodyFileEdit.storedPath(directory)
        var left: [SceneFiles.Leftover] = []
        var done: Set<String> = []
        for file in files {
            guard let place = SceneFiles.entry("\(directory)/\(file)"),
                SceneFiles.isThere(place), !read.contains(SceneFiles.key(place)),
                done.insert(SceneFiles.key(place)).inserted
            else { continue }
            if let reason = SceneFiles.whyKept(place, inScene: scene) {
                left.append((file, reason))
            } else if unlink(place) != 0, errno != ENOENT {
                left.append((file, String(cString: strerror(errno))))
            }
        }
        return left
    }

    /// Runs `body` under the manifest lock with the manifest as it is, and writes nothing.
    ///
    /// For a write to another file that has to know which files the scene's bodies have.
    func locked<T>(_ body: (_ current: ScriptManifest?) throws -> T) throws -> T {
        try withLock {
            try body(try requireSceneOrAbsent())
        }
    }

    private func commit(
        _ manifest: ScriptManifest,
        willWrite: ((Data) throws -> Void)?
    ) throws -> ScriptManifest {
        let bumped = manifest.withRefreshedTimestamp()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(bumped)
        try willWrite?(data)
        try OCCTMCPContext.manifestWriteObserver?(data, OCCTMCPContext.currentTool)
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
        return bumped
    }

    private func withLock<T>(_ body: () throws -> T) throws -> T {
        try FileLock.holding(
            lockPath, timeout: lockTimeout,
            failure: { code in
                guard let code else { return ManifestError.lockTimeout(path: lockPath) }
                return ManifestError.lockFailed(path: lockPath, errno: code)
            }, body)
    }
}

/// Why a manifest could not be loaded or locked.
public enum ManifestError: Error, LocalizedError, CustomStringConvertible, Equatable {
    case noScene
    case malformed(path: String, reason: String)
    case lockTimeout(path: String)
    case lockFailed(path: String, errno: Int32)
    case bodyNotFound(String)
    case bodyIdTaken(String)

    public var description: String { errorDescription ?? "Manifest error." }

    public var errorDescription: String? {
        switch self {
        case .noScene:
            return "No scene loaded. Run execute_script first."
        case .malformed(let path, let reason):
            return "Manifest \(path) exists but could not be parsed (\(reason)). "
                + "It was not modified."
        case .lockTimeout(let path):
            return "Timed out waiting for the manifest lock \(path)."
        case .lockFailed(let path, let code):
            return "Could not lock \(path): \(String(cString: strerror(code)))."
        case .bodyNotFound(let id):
            return "Body not found: \(id)"
        case .bodyIdTaken(let id):
            return "A body with id \"\(id)\" already exists."
        }
    }
}

extension ScriptManifest {
    /// Return a copy with `bodies` replaced and `graphs` and `metadata` carried over.
    ///
    /// `description` keeps the existing value when nil. The timestamp is carried over unchanged;
    /// `ManifestStore.update` refreshes it when it writes.
    public func replacing(bodies: [BodyDescriptor], description: String? = nil) -> ScriptManifest {
        return ScriptManifest(
            version: self.version,
            timestamp: self.timestamp,
            description: description ?? self.description,
            bodies: bodies,
            graphs: self.graphs,
            metadata: self.metadata
        )
    }

    /// Return a copy in which each graph made from the body `bodyId` names `newBodyId` as its source.
    ///
    /// This is what `rename_body` does to `graphs[].sourceBodyId`, which names the body a graph was
    /// built from (SecondMouseAU/OCCTMCP#402). A graph of another body, or of none, is carried over
    /// as it is, and so are the graph's own id, file and stats.
    func withGraphs(madeFrom bodyId: String, nowMadeFrom newBodyId: String) -> ScriptManifest {
        guard let graphs, graphs.contains(where: { $0.sourceBodyId == bodyId }) else { return self }
        return ScriptManifest(
            version: version,
            timestamp: timestamp,
            description: description,
            bodies: bodies,
            graphs: graphs.map { graph in
                guard graph.sourceBodyId == bodyId else { return graph }
                return GraphDescriptor(
                    id: graph.id, file: graph.file, sourceBodyId: newBodyId, stats: graph.stats)
            },
            metadata: metadata
        )
    }

    /// Return a copy with `timestamp` reset to now.
    ///
    /// The struct is value-type and immutable so this is the natural mutation primitive.
    public func withRefreshedTimestamp() -> ScriptManifest {
        return ScriptManifest(
            version: self.version,
            timestamp: Date(),
            description: self.description,
            bodies: self.bodies,
            graphs: self.graphs,
            metadata: self.metadata
        )
    }

    /// Locate a body by its `id`.
    ///
    /// Returns nil when not found.
    public func body(withId id: String) -> BodyDescriptor? {
        return bodies.first { $0.id == id }
    }
}

extension BodyDescriptor {
    /// A new body made from this one: its colour, roughness and metallic, and its name through
    /// `name`, which is the source's own by default.
    ///
    /// Call it on the source as the manifest holds it when the new body is written, inside
    /// `ManifestStore.change`, and not on the copy read when the call began: a `rename_body` or
    /// `set_appearance` made while the call ran is then in the new body, as in the Node server
    /// (SecondMouseAU/OCCTMCP#386).
    func derived(
        id: String, file: String, format: String, name rename: (String?) -> String? = { $0 }
    ) -> BodyDescriptor {
        BodyDescriptor(
            id: id, file: file, format: format, name: rename(name), color: color,
            roughness: roughness, metallic: metallic)
    }
}

extension Optional where Wrapped == ScriptManifest {
    /// The manifest, or `ManifestError.noScene` when the file was absent.
    public func requiringScene() throws -> ScriptManifest {
        guard let manifest = self else { throw ManifestError.noScene }
        return manifest
    }
}
