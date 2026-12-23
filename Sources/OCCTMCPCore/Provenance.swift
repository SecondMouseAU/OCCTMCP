// Provenance: `<output_dir>/provenance.json` sidecar that records how
// derived bodies were created from source bodies. Currently populated
// only by `mirror_or_pattern` so `find_correspondences` can default
// `transformHint` from the manifest when the LLM omits it.
//
// Format is a top-level object keyed by body id:
// {
//   "mirror-src": {
//     "sourceBodyId": "src",
//     "transform": { "kind": "mirror", "planeOrigin": [...], "planeNormal": [...] }
//   }
// }
//
// Sibling-not-substitute to the scene manifest. Manifest is owned by
// ScriptHarness and we don't want to fork its schema; provenance is a
// separate file that only OCCTMCP reads/writes. A change is read, made and written under
// `provenance.lock` beside it, and a file that cannot be read is reported and left as it is.

import Foundation

public struct ProvenanceRecord: Codable, Sendable {
    public let sourceBodyId: String
    public let transform: CorrespondenceTools.TransformHint

    public init(sourceBodyId: String, transform: CorrespondenceTools.TransformHint) {
        self.sourceBodyId = sourceBodyId
        self.transform = transform
    }
}

/// Actor-isolated (#157): every mutating method used to be a plain
/// read-modify-write cycle against `provenance.json` on a `Sendable`
/// struct constructed fresh per call, which serializes NOTHING; two
/// concurrent calls (e.g. `remove_body` racing a `mirror_or_pattern` call
/// writing a different body's record) could both read the same starting
/// state and silently lose whichever write happened first. Wrapping the
/// struct in an actor alone would NOT have fixed this: a fresh instance
/// per call has no shared isolation domain with any other fresh instance.
/// The fix is the same shape `SelectionRegistry`/`ZoneRegistry` already
/// use for this exact problem: one process-wide `shared` instance that
/// every call site goes through, so the read-modify-write cycle actually
/// serializes.
///
/// The actor serializes this process only. Every change is also read, made and written under
/// `provenance.lock` beside the sidecar (SecondMouseAU/OCCTMCP#383), so a call in another process
/// takes effect too, and a sidecar that exists and cannot be read is `SidecarError.unreadable`:
/// it is left as it is, never replaced by a file holding only the new record. `read` answers an
/// empty dictionary for such a file and is for hosts; the scene tools use `load`.
///
/// Unlike those two, there's no in-memory cache to keep warm across calls:
/// every call re-reads the file fresh, so the actor's only job is serializing the
/// read-modify-write cycle each mutating method performs, not caching anything. `outputDir` is a
/// PARAMETER to every method rather than baked into the instance via
/// init (mirroring `ZoneRegistry`'s `store:` parameter, not
/// `SelectionRegistry`'s no-parameter shape): a single shared actor now
/// serves every output dir a process ever touches, where the old
/// per-call `ProvenanceStore(outputDir:)` constructed a fresh instance
/// (and thus a fresh, unshared "isolation domain") for each one.
public actor ProvenanceStore {
    private static let scope = DirectoryScoped<ProvenanceStore> { ProvenanceStore() }
    public static var shared: ProvenanceStore { scope.current }

    /// How long a change waits for another writer's lock before throwing.
    private let lockTimeout: TimeInterval

    public init(lockTimeout: TimeInterval = 30) {
        self.lockTimeout = lockTimeout
    }

    private func file(outputDir: String) -> SidecarFile<[String: ProvenanceRecord]> {
        SidecarFile(
            name: "provenance", path: "\(outputDir)/provenance.json", lockTimeout: lockTimeout,
            empty: [:])
    }

    /// Path of the advisory lock file for the sidecar in `outputDir`.
    public nonisolated func lockPath(outputDir: String) -> String {
        SidecarFile<[String: ProvenanceRecord]>.lockPath(
            name: "provenance", forSidecarAt: "\(outputDir)/provenance.json")
    }

    /// Whole-file read, empty when the sidecar is absent or cannot be read.
    ///
    /// Use `load(outputDir:)` to tell those two apart.
    public func read(outputDir: String) -> [String: ProvenanceRecord] {
        (try? load(outputDir: outputDir)) ?? [:]
    }

    /// Whole-file read.
    ///
    /// Returns an empty dictionary when the sidecar doesn't exist yet; callers don't need to
    /// distinguish "no provenance recorded for this body" from "no sidecar at all". Throws
    /// `SidecarError.unreadable` when the file is there and cannot be read or decoded.
    public func load(outputDir: String) throws -> [String: ProvenanceRecord] {
        try file(outputDir: outputDir).load()
    }

    /// Merge `record` for `bodyId` into the sidecar, replacing any
    /// prior entry under the same id.
    ///
    /// Atomic write so partial state can never be observed; the lock is what makes the
    /// read-modify-write cycle around that write atomic too, across processes. Throws
    /// `SidecarError.unreadable`, and writes nothing, when the sidecar cannot be read.
    public func upsert(bodyId: String, record: ProvenanceRecord, outputDir: String) throws {
        try file(outputDir: outputDir).update { $0[bodyId] = record }
    }

    /// Drop the record for `bodyId`.
    ///
    /// No-op if not present, and when there is no sidecar. Used by the scene-mutation tools that
    /// delete bodies. Throws `SidecarError.unreadable`, and writes nothing, when the sidecar
    /// cannot be read.
    public func remove(bodyId: String, outputDir: String) throws {
        try remove(bodyIds: [bodyId], outputDir: outputDir)
    }

    /// Drop the record of each of `bodyIds`, in one change.
    ///
    /// No-op for an id with no record, and when there is no sidecar. `held` answers the ids the
    /// scene has when it is asked, which is under the lock: the record of an id a body holds again
    /// is that body's, and stays (SecondMouseAU/OCCTMCP#404). Throws `SidecarError.unreadable`, and
    /// writes nothing, when the sidecar cannot be read.
    public func remove(
        bodyIds: [String], outputDir: String, sparing held: @Sendable () -> [String] = { [] }
    ) throws {
        let file = file(outputDir: outputDir)
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        try file.update { records in
            let held = held()
            for bodyId in bodyIds where !held.contains(bodyId) {
                records.removeValue(forKey: bodyId)
            }
        }
    }

    /// Move the record of `bodyId` to `newBodyId`, which is what `rename_body` does.
    ///
    /// The record of another body whose `sourceBodyId` is `bodyId` is made from the body that now
    /// has the new id, so its source follows. A record already under `newBodyId` belongs to a body
    /// that is gone, since the rename is refused while the id is in use, and is replaced: the body
    /// has the record it had, or none. `stillRenamed` is asked under the lock, and nothing moves
    /// when it answers false: the scene no longer has the body under the new id and the old id
    /// free, so the records are no longer this rename's to move (SecondMouseAU/OCCTMCP#404). No-op
    /// when there is no sidecar. Throws `SidecarError.unreadable`, and writes nothing, when the
    /// sidecar cannot be read.
    public func rename(
        bodyId: String, to newBodyId: String, outputDir: String,
        while stillRenamed: @Sendable () -> Bool = { true }
    ) throws {
        let file = file(outputDir: outputDir)
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        try file.update { records in
            guard stillRenamed() else { return }
            let moved = records.removeValue(forKey: bodyId)
            records.removeValue(forKey: newBodyId)
            if let moved { records[newBodyId] = moved }
            for (key, record) in records where record.sourceBodyId == bodyId {
                records[key] = ProvenanceRecord(
                    sourceBodyId: newBodyId, transform: record.transform)
            }
        }
    }

    /// Wipe every record.
    ///
    /// Used by `clear_scene`, which removes every body in the scene at once: cheaper than removing
    /// each id individually, and correct since none of them survive. The file is deleted. `held`
    /// answers the ids the scene has when it is asked, which is under the lock: the record of a
    /// body the scene holds by then is that body's and stays, and the file with it
    /// (SecondMouseAU/OCCTMCP#404). A sidecar that cannot be read is not deleted: it throws
    /// `SidecarError.unreadable`.
    public func clear(outputDir: String, sparing held: @Sendable () -> [String] = { [] }) throws {
        let file = file(outputDir: outputDir)
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        try file.update(
            { records in
                let held = held()
                records = records.filter { held.contains($0.key) }
            }, removingWhen: \.isEmpty)
    }
}
