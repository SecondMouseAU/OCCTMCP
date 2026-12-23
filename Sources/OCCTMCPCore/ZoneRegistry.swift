// ZoneRegistry: server-side store of segmented mesh zones, minted by
// `segment_mesh_zones` (#101) and resolved by `zone_continuity_sweep` (#102).
// Mirrors SelectionRegistry's actor-cache-plus-sidecar shape: the LLM gets
// back stable `zone:<bodyId>#<n>` ids, then refers to one from a later call
// without re-segmenting.
//
// A change is read, made and written under `zones.lock` beside the sidecar (`ZonesStore.update`),
// so overlapping calls, in this process or another, each take effect, and a sidecar that cannot be
// read is reported and left as it is (SecondMouseAU/OCCTMCP#383). A tool reads the file, not a
// copy of an earlier read, at the start of each call (`ZoneRegistry.refresh`, #393).
//
// File layout: <output_dir>/zones.json
//
// {
//   "version": 1,
//   "zones": [
//     { "zoneId": "zone:box#0", "bodyId": "box", "index": 0,
//       "triangleIndices": [0, 1, 2, ...], "areaMm2": 900.0,
//       "fit": { "kind": "plane", "params": [...], "residualRmsMm": 0.01,
//                "residualMaxMm": 0.02, "inlierRatio": 1.0 },
//       "params": { "maxDihedralDegrees": 20, "mergeRelativeTolerance": 0.004,
//                   "maxMergeAngleDegrees": 50, "minRegionTriangles": 8,
//                   "maxZones": 64, "deflection": 0.5 },
//       "meshSignature": { "triangleCount": 1234, "bboxMin": [...], "bboxMax": [...] },
//       "slippage": { "kind": "plane", "axisPoint": [...], "axisDirection": [...],
//                     "pitchPerRadianMm": null, "confidence": 0.92,
//                     "erosionSkipped": false } }
//   ]
// }
//
// `slippage` (#109, OCCTSwiftMesh#26/#31) is OPTIONAL: a sidecar written
// before this landed has no such key at all, and Swift's synthesized
// `Decodable` treats a missing key on an `Optional` property as `nil`, not a
// decode error: no version bump needed. See `ZoneSlippage`'s doc comment
// for the field semantics (axis sign arbitrariness, confidence-as-gap, the
// per-kind axis meaning). `slippage.erosionSkipped` (#114) is itself
// backward-compatible one level down: a sidecar written before #114 has
// `slippage` but no `erosionSkipped` key inside it, and `ZoneSlippage`'s own
// custom `init(from:)` decodes that as `false`.

import Foundation

public struct ZoneFit: Sendable, Codable {
    public let kind: String
    public let params: [Double]
    public let residualRmsMm: Double
    public let residualMaxMm: Double
    public let inlierRatio: Double
    public init(
        kind: String, params: [Double], residualRmsMm: Double, residualMaxMm: Double,
        inlierRatio: Double
    ) {
        self.kind = kind
        self.params = params
        self.residualRmsMm = residualRmsMm
        self.residualMaxMm = residualMaxMm
        self.inlierRatio = inlierRatio
    }
}

/// A zone's surface-kind classification + characteristic axis, by local
/// slippage analysis (Gelfand & Guibas, SGP 2004, OCCTSwiftMesh#26/#31,
/// `Mesh.slippage(forTriangles:maxSamples:)`, >=1.6.0).
///
/// Mirrors
/// `SlippageResult` field-for-field, minus `eigenRatios` (an internal
/// diagnostic array, not bounded LLM-facing output: `confidence` is the
/// summary that matters).
///
/// `axisDirection`'s SIGN is arbitrary (inherent to the underlying
/// eigenvector recovery: a flipped axis is still the same axis). Its
/// MEANING depends on `kind`: rotation/screw axis for cylinder/revolution/
/// helix; the extrude direction for extrusion; the surface NORMAL for
/// plane (never a sweep direction); `nil` for sphere (no preferred axis)
/// and freeform.
///
/// `confidence` is a spectral-gap diagnostic in `[0, 1]`, not a
/// probability: a wide gap between the slippable and non-slippable
/// eigenvalues means a confident classification, while a gap barely past
/// the detection floor means the kind boundary itself is close to
/// arbitrary: this is what makes a near-symmetric body (whose true
/// eigen-spectrum has no clean separation to begin with) read as
/// low-confidence rather than confidently wrong.
///
/// **`erosionSkipped` (#114):** `confidence` does NOT protect against the
/// other failure mode: a zone too small/thin for `MeshZoneTools`' boundary
/// erosion to engage keeps its full-region classification, computed against
/// boundary-contaminated vertex normals, and that contamination can produce
/// a plausible, ROUTABLE, WRONG kind at high confidence (measured: an exact
/// planar zone reading `helix` at confidence 0.66). `erosionSkipped: true`
/// flags exactly this case; the numbers alongside it are left untouched
/// (not zeroed, not omitted) because an eroded-but-still-correct zone is
/// common too (a small cylinder can classify correctly even when too thin
/// to erode), so a caller joining on the zone table without reading
/// `warnings` should treat `erosionSkipped: true` as "verify before
/// trusting `kind`/`confidence`," not as "kind is definitely wrong."
public struct ZoneSlippage: Sendable, Codable {
    public let kind: String
    public let axisPoint: [Double]?
    public let axisDirection: [Double]?
    public let pitchPerRadianMm: Double?
    public let confidence: Double
    /// True when the boundary-vertex erosion guard in `MeshZoneTools` could not
    /// run for this zone (too small/thin: under 24 interior triangles, or
    /// under 25% of the zone) and the classification was computed against
    /// the FULL region including boundary-contaminated vertices.
    ///
    /// Absent (not
    /// `false`) on a `zones.json` sidecar written before #114; decodes as
    /// `false` via the same missing-key convention `slippage` itself uses on
    /// pre-#109 sidecars.
    public let erosionSkipped: Bool
    public init(
        kind: String, axisPoint: [Double]?, axisDirection: [Double]?, pitchPerRadianMm: Double?,
        confidence: Double, erosionSkipped: Bool = false
    ) {
        self.kind = kind
        self.axisPoint = axisPoint
        self.axisDirection = axisDirection
        self.pitchPerRadianMm = pitchPerRadianMm
        self.confidence = confidence
        self.erosionSkipped = erosionSkipped
    }

    private enum CodingKeys: String, CodingKey {
        case kind, axisPoint, axisDirection, pitchPerRadianMm, confidence, erosionSkipped
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decode(String.self, forKey: .kind)
        axisPoint = try c.decodeIfPresent([Double].self, forKey: .axisPoint)
        axisDirection = try c.decodeIfPresent([Double].self, forKey: .axisDirection)
        pitchPerRadianMm = try c.decodeIfPresent(Double.self, forKey: .pitchPerRadianMm)
        confidence = try c.decode(Double.self, forKey: .confidence)
        erosionSkipped = try c.decodeIfPresent(Bool.self, forKey: .erosionSkipped) ?? false
    }
}

/// The segmentation parameters that produced a zone table, carried alongside
/// each zone so a later `zone_continuity_sweep` (or a curious LLM) can see
/// exactly how it was cut without re-reading the `segment_mesh_zones` call.
public struct SegmentParamsUsed: Sendable, Codable {
    public let maxDihedralDegrees: Double
    public let mergeRelativeTolerance: Double
    public let maxMergeAngleDegrees: Double
    public let minRegionTriangles: Int
    public let maxZones: Int?
    public let deflection: Double
    public init(
        maxDihedralDegrees: Double, mergeRelativeTolerance: Double, maxMergeAngleDegrees: Double,
        minRegionTriangles: Int, maxZones: Int?, deflection: Double
    ) {
        self.maxDihedralDegrees = maxDihedralDegrees
        self.mergeRelativeTolerance = mergeRelativeTolerance
        self.maxMergeAngleDegrees = maxMergeAngleDegrees
        self.minRegionTriangles = minRegionTriangles
        self.maxZones = maxZones
        self.deflection = deflection
    }
}

/// Cheap fingerprint of the body's mesh at segmentation time: triangle count
/// plus bounding box.
///
/// Not a content hash (too expensive to store/compare at
/// scan scale): a body edit that happens to preserve both is the one case
/// this misses, an accepted trade-off for a fast staleness check. Every
/// `ZoneRecord.triangleIndices` is only meaningful against a mesh built with
/// the SAME deflection this signature was captured from (see
/// `ZoneSweepTool`, which re-meshes zone-scoped sweeps at `params.deflection`
/// rather than a caller-supplied one).
public struct MeshSignature: Sendable, Codable, Equatable {
    public let triangleCount: Int
    public let bboxMin: [Double]
    public let bboxMax: [Double]
    public init(triangleCount: Int, bboxMin: [Double], bboxMax: [Double]) {
        self.triangleCount = triangleCount
        self.bboxMin = bboxMin
        self.bboxMax = bboxMax
    }

    public func matches(_ other: MeshSignature, epsilon: Double = 1e-6) -> Bool {
        guard triangleCount == other.triangleCount else { return false }
        guard bboxMin.count == 3, bboxMax.count == 3,
            other.bboxMin.count == 3, other.bboxMax.count == 3
        else { return false }
        for i in 0..<3 {
            if abs(bboxMin[i] - other.bboxMin[i]) > epsilon { return false }
            if abs(bboxMax[i] - other.bboxMax[i]) > epsilon { return false }
        }
        return true
    }
}

public struct ZoneRecord: Sendable, Codable {
    public let zoneId: String
    public let bodyId: String
    public let index: Int
    /// Indices into the body's own mesh (built with `params.deflection`)
    /// triangle list, in the SAME order `Mesh.indices` uses (`indices[i*3
    /// ..< i*3+3]` per `i` here), the `MeshRegion.triangleIndices`
    /// convention this is copied from.
    public let triangleIndices: [Int]
    public let areaMm2: Double
    public let fit: ZoneFit
    public let params: SegmentParamsUsed
    public let meshSignature: MeshSignature
    /// Optional so a `zones.json` sidecar written before #109 (no `slippage`
    /// key at all) still decodes: Swift's synthesized `Decodable` treats a
    /// missing key on an `Optional` stored property as `nil` rather than an
    /// error.
    ///
    /// `nil` also covers the same-session case where the mesh's own
    /// weld guard failed (see the `adjacentZones` comment in `MeshZoneTools`:
    /// slippage needs the identical welded-mesh correspondence).
    public let slippage: ZoneSlippage?

    public init(
        zoneId: String, bodyId: String, index: Int, triangleIndices: [Int], areaMm2: Double,
        fit: ZoneFit, params: SegmentParamsUsed, meshSignature: MeshSignature,
        slippage: ZoneSlippage? = nil
    ) {
        self.zoneId = zoneId
        self.bodyId = bodyId
        self.index = index
        self.triangleIndices = triangleIndices
        self.areaMm2 = areaMm2
        self.fit = fit
        self.params = params
        self.meshSignature = meshSignature
        self.slippage = slippage
    }

    /// The zone as it is once its body is called `newBodyId` instead of `bodyId`.
    ///
    /// Its `zoneId` follows when it is `zone:<bodyId>#<index>`, the id `segment_mesh_zones` mints;
    /// an id of another shape (a table written by hand) is kept as it is.
    func moved(from bodyId: String, to newBodyId: String) -> ZoneRecord {
        ZoneRecord(
            zoneId: zoneId == "zone:\(bodyId)#\(index)" ? "zone:\(newBodyId)#\(index)" : zoneId,
            bodyId: newBodyId, index: index, triangleIndices: triangleIndices, areaMm2: areaMm2,
            fit: fit, params: params, meshSignature: meshSignature, slippage: slippage)
    }
}

public struct ZonesSidecar: Codable, Sendable {
    public var version: Int
    public var zones: [ZoneRecord]
    public init(version: Int = 1, zones: [ZoneRecord] = []) {
        self.version = version
        self.zones = zones
    }
}

public struct ZonesStore: Sendable {
    public let path: String

    /// How long `update` and `write` wait for another writer's lock before throwing.
    public let lockTimeout: TimeInterval

    public init(outputDir: String, lockTimeout: TimeInterval = 30) {
        self.path = "\(outputDir)/zones.json"
        self.lockTimeout = lockTimeout
    }
    public init(path: String, lockTimeout: TimeInterval = 30) {
        self.path = path
        self.lockTimeout = lockTimeout
    }

    /// Path of the advisory lock file, next to the sidecar.
    public var lockPath: String {
        file.lockPath
    }

    private var file: SidecarFile<ZonesSidecar> {
        SidecarFile(name: "zones", path: path, lockTimeout: lockTimeout, empty: ZonesSidecar())
    }

    /// The sidecar, empty when the file is absent or cannot be read.
    ///
    /// Use `load()` to tell those two apart, and `update(_:)` to change it.
    public func read() -> ZonesSidecar {
        (try? load()) ?? ZonesSidecar()
    }

    /// The sidecar, empty when the file is absent.
    ///
    /// Throws `SidecarError.unreadable` when the file is there and cannot be read or decoded.
    public func load() throws -> ZonesSidecar {
        try file.load()
    }

    /// Replaces the sidecar, under the zones lock.
    ///
    /// A file that cannot be read is not replaced: it throws `SidecarError.unreadable`.
    public func write(_ sidecar: ZonesSidecar) throws {
        try file.write(sidecar)
    }

    /// Reads the sidecar, has `change` alter it and writes it back, all under the zones lock.
    ///
    /// Nothing is written when `change` leaves the sidecar as it was, or when it throws. A file
    /// that cannot be read throws `SidecarError.unreadable` and is left as it is. `change` must not
    /// write the manifest or this sidecar.
    @discardableResult
    public func update<T>(_ change: (inout ZonesSidecar) throws -> T) throws -> T {
        try file.update(change)
    }
}

/// The zone table of `<output_dir>/zones.json`, which is what survives a restart.
///
/// The actor holds the table the sidecar had when it was last read or written, and a tool brings it
/// up to the file with `refresh` as its first step, so a zone another server recorded since is
/// listed, one that a server deleted is not, and a sidecar that has become unreadable is reported
/// instead of answered from what was read before (SecondMouseAU/OCCTMCP#393). The file is read in
/// full on each call: it holds each zone's triangle indices, so a table of a scan is large, and a
/// call parses it once. Every mutation is read, made and written to the sidecar under `zones.lock`
/// (SecondMouseAU/OCCTMCP#383), so what another server wrote since is kept, and the table then holds
/// the file as written. A sidecar that exists and cannot be read is `SidecarError.unreadable`: it is
/// not replaced, the table is not changed, and the next call tries it again. This mirrors
/// SelectionRegistry's shape (actor cache + parseable ids) plus Annotations' disk-sidecar
/// persistence, one level up: SelectionRegistry never persists (a session's picks are meant to be
/// ephemeral); zones are meant to survive a restart so a later `zone_continuity_sweep` call can
/// resolve one minted in an earlier process.
public actor ZoneRegistry {
    private static let scope = DirectoryScoped<ZoneRegistry> { ZoneRegistry() }
    public static var shared: ZoneRegistry { scope.current }

    private var records: [String: ZoneRecord] = [:]

    public init() {}

    /// Bring the table up to what the sidecar for `store` holds now.
    ///
    /// Call it before reading zones: the table answers from the last read, and another server may
    /// have written the file since. A file that is not there is an empty table. Throws
    /// `SidecarError.unreadable` for a file that is there and cannot be read, and then leaves the
    /// table as it was, which the caller does not go on to read.
    public func refresh(store: ZonesStore) throws {
        adopt(try store.load().zones)
    }

    public func nextIndex(bodyId: String) -> Int {
        (records.values.filter { $0.bodyId == bodyId }.map(\.index).max() ?? -1) + 1
    }

    public func zone(_ zoneId: String) -> ZoneRecord? {
        records[zoneId]
    }

    public func zones(forBody bodyId: String) -> [ZoneRecord] {
        records.values.filter { $0.bodyId == bodyId }.sorted { $0.index < $1.index }
    }

    public func all() -> [ZoneRecord] {
        records.values.sorted { $0.zoneId < $1.zoneId }
    }

    /// Record a batch of zones (one `segment_mesh_zones` call mints several),
    /// SUPERSEDING every existing zone for each `bodyId` present in the
    /// batch, and persist once, not once per zone.
    ///
    /// A body's zone table has to reflect exactly ONE segmentation at a
    /// time. Without the supersede, re-running `segment_mesh_zones` on a
    /// body with params that yield FEWER zones than a prior run would leave
    /// the prior run's stale higher-numbered `zone:<body>#<k>` records
    /// resolvable: the underlying mesh didn't change, only the
    /// segmentation did, so `MeshSignature` still matches, and `list_zones`
    /// would show a mix of two different segmentations for that body.
    /// Superseding first (remove every record whose `bodyId` is in the
    /// batch, THEN insert the batch) guarantees a body's zones always come
    /// from a single `segment_mesh_zones` call. Other bodies' zones are
    /// untouched, including those another server wrote since this one last read the sidecar.
    ///
    /// Throws, with nothing recorded, when the sidecar cannot be read or written.
    public func recordBatch(_ recs: [ZoneRecord], store: ZonesStore) throws {
        let bodyIds = Set(recs.map(\.bodyId))
        let zones = try store.update { sidecar -> [ZoneRecord] in
            sidecar.zones.removeAll { bodyIds.contains($0.bodyId) }
            sidecar.zones.append(contentsOf: recs)
            sidecar.zones.sort { $0.zoneId < $1.zoneId }
            return sidecar.zones
        }
        adopt(zones)
    }

    /// Drop zones for `bodyId`, or every zone when `bodyId` is nil.
    ///
    /// Returns the count cleared from the sidecar. Throws, with nothing cleared, when the sidecar
    /// cannot be read or written.
    @discardableResult
    public func clear(bodyId: String?, store: ZonesStore) throws -> Int {
        try clear(bodyIds: bodyId.map { [$0] }, store: store)
    }

    /// Drop the zones of each of `bodyIds` in one change, or every zone when `bodyIds` is nil.
    ///
    /// `held` answers the ids of bodies whose zones stay whatever `bodyIds` says. It is asked
    /// under the zones lock, so a caller that drops what a removed body left can spare a body that
    /// holds the id again by then (SecondMouseAU/OCCTMCP#404). Returns the count cleared from the
    /// sidecar. Throws, with nothing cleared, when the sidecar cannot be read or written.
    @discardableResult
    public func clear(
        bodyIds: [String]?, store: ZonesStore, sparing held: @Sendable () -> [String] = { [] }
    ) throws -> Int {
        let (cleared, zones) = try store.update { sidecar -> (Int, [ZoneRecord]) in
            let before = sidecar.zones.count
            let held = held()
            sidecar.zones.removeAll { zone in
                guard !held.contains(zone.bodyId) else { return false }
                guard let bodyIds else { return true }
                return bodyIds.contains(zone.bodyId)
            }
            return (before - sidecar.zones.count, sidecar.zones)
        }
        adopt(zones)
        return cleared
    }

    /// Give the zones of `bodyId` to the body `newBodyId`, which is what `rename_body` does.
    ///
    /// Each zone takes the new `bodyId`, and its `zoneId` too when that is the one a segmentation
    /// of the body mints, `zone:<bodyId>#<index>` (`ZoneRecord.moved`). A zone already under
    /// `newBodyId` belongs to a body that is gone, since the rename is refused while the id is in
    /// use, and is dropped first: it would be given the id of one of the moved zones. The table is
    /// read, changed and written under the zones lock, so what another server wrote since is kept.
    /// `stillRenamed` is asked under that lock, and nothing moves when it answers false
    /// (SecondMouseAU/OCCTMCP#404).
    ///
    /// Returns the count of zones moved. Throws, with nothing moved, when the sidecar cannot be
    /// read or written.
    @discardableResult
    public func rename(
        bodyId: String, to newBodyId: String, store: ZonesStore,
        while stillRenamed: @Sendable () -> Bool = { true }
    ) throws -> Int {
        let (moved, zones) = try store.update { sidecar -> (Int, [ZoneRecord]) in
            guard stillRenamed() else { return (0, sidecar.zones) }
            sidecar.zones.removeAll { $0.bodyId == newBodyId }
            var moved = 0
            sidecar.zones = sidecar.zones.map { zone in
                guard zone.bodyId == bodyId else { return zone }
                moved += 1
                return zone.moved(from: bodyId, to: newBodyId)
            }
            return (moved, sidecar.zones)
        }
        adopt(zones)
        return moved
    }

    /// Make the cache hold exactly `zones`, which the sidecar now holds.
    private func adopt(_ zones: [ZoneRecord]) {
        records = [:]
        for zone in zones { records[zone.zoneId] = zone }
    }
}
