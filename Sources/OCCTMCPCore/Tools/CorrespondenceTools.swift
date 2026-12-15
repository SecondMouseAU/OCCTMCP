// CorrespondenceTools: find_correspondences. Maps selectionIds from a
// source body onto a target body that's a known transform of the source
// (typically a `mirror_or_pattern` output, but works for any pair of
// same-topology bodies under a given transform).
//
// Different contract from `remap_selection`:
//   - remap_selection: "selectionId X mutated into selectionId Y on the
//     SAME body". Returns fate per id.
//   - find_correspondences: "selectionId X on body A corresponds to
//     selectionId Y on body B under transform T". Returns target
//     selectionId per source id.
//
// pattern instances aren't OCCT-derivatives of the source: they're
// independent Shapes that share topology under a transform. There's no
// history relationship to walk; the algorithm is pure geometry: apply
// the transform to each source anchor's centroid, then find the
// nearest target sub-shape of the same kind.
//
// Tracks #24. v1 supports translate / mirror / rotate hints; compound
// hints + bbox-alignment inference + reading mirror_or_pattern manifest
// metadata are listed in the issue and queued for follow-ups.

import Foundation
import OCCTSwift
import ScriptHarness
import simd

public enum CorrespondenceTools {

    public indirect enum TransformHint: Sendable, Codable {
        case translate(offset: SIMD3<Double>)
        case mirror(planeOrigin: SIMD3<Double>, planeNormal: SIMD3<Double>)
        case rotate(axisOrigin: SIMD3<Double>, axisDirection: SIMD3<Double>, angleDeg: Double)
        case compound(steps: [TransformHint])

        private enum CodingKeys: String, CodingKey {
            case kind, offset, planeOrigin, planeNormal, axisOrigin, axisDirection, angleDeg, steps
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let kind = try c.decode(String.self, forKey: .kind)
            switch kind {
            case "translate":
                let arr = try c.decode([Double].self, forKey: .offset)
                guard arr.count == 3 else {
                    throw DecodingError.dataCorruptedError(
                        forKey: .offset, in: c,
                        debugDescription: "translate.offset must be [x, y, z]")
                }
                self = .translate(offset: SIMD3(arr[0], arr[1], arr[2]))
            case "mirror":
                let nArr = try c.decode([Double].self, forKey: .planeNormal)
                guard nArr.count == 3 else {
                    throw DecodingError.dataCorruptedError(
                        forKey: .planeNormal, in: c,
                        debugDescription: "mirror.planeNormal must be [x, y, z]")
                }
                let origin: SIMD3<Double>
                if let oArr = try c.decodeIfPresent([Double].self, forKey: .planeOrigin),
                    oArr.count == 3
                {
                    origin = SIMD3(oArr[0], oArr[1], oArr[2])
                } else {
                    origin = .zero
                }
                self = .mirror(
                    planeOrigin: origin,
                    planeNormal: SIMD3(nArr[0], nArr[1], nArr[2]))
            case "rotate":
                let oArr = try c.decode([Double].self, forKey: .axisOrigin)
                let dArr = try c.decode([Double].self, forKey: .axisDirection)
                let angle = try c.decode(Double.self, forKey: .angleDeg)
                guard oArr.count == 3, dArr.count == 3 else {
                    throw DecodingError.dataCorruptedError(
                        forKey: .axisOrigin, in: c,
                        debugDescription: "rotate.axisOrigin / axisDirection must be [x, y, z]")
                }
                self = .rotate(
                    axisOrigin: SIMD3(oArr[0], oArr[1], oArr[2]),
                    axisDirection: SIMD3(dArr[0], dArr[1], dArr[2]),
                    angleDeg: angle
                )
            case "compound":
                let steps = try c.decode([TransformHint].self, forKey: .steps)
                self = .compound(steps: steps)
            default:
                throw DecodingError.dataCorruptedError(
                    forKey: .kind, in: c,
                    debugDescription: "unknown transform kind: \(kind)")
            }
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .translate(let o):
                try c.encode("translate", forKey: .kind)
                try c.encode([o.x, o.y, o.z], forKey: .offset)
            case .mirror(let origin, let normal):
                try c.encode("mirror", forKey: .kind)
                try c.encode([origin.x, origin.y, origin.z], forKey: .planeOrigin)
                try c.encode([normal.x, normal.y, normal.z], forKey: .planeNormal)
            case .rotate(let origin, let dir, let angle):
                try c.encode("rotate", forKey: .kind)
                try c.encode([origin.x, origin.y, origin.z], forKey: .axisOrigin)
                try c.encode([dir.x, dir.y, dir.z], forKey: .axisDirection)
                try c.encode(angle, forKey: .angleDeg)
            case .compound(let steps):
                try c.encode("compound", forKey: .kind)
                try c.encode(steps, forKey: .steps)
            }
        }

        /// Apply to a single point.
        func apply(_ p: SIMD3<Double>) -> SIMD3<Double> {
            switch self {
            case .translate(let offset):
                return p + offset
            case .mirror(let origin, let normal):
                let n = simd_normalize(normal)
                let d = simd_dot(p - origin, n)
                return p - 2.0 * d * n
            case .rotate(let origin, let dir, let angleDeg):
                let axis = simd_normalize(dir)
                let theta = angleDeg * .pi / 180.0
                let c = cos(theta)
                let s = sin(theta)
                let oneMinusC = 1 - c
                let v = p - origin
                // Rodrigues rotation
                let rotated =
                    v * c
                    + simd_cross(axis, v) * s
                    + axis * simd_dot(axis, v) * oneMinusC
                return origin + rotated
            case .compound(let steps):
                return steps.reduce(p) { $1.apply($0) }
            }
        }
    }

    public struct Correspondence: Encodable {
        public let sourceSelectionId: String
        public let targetSelectionId: String?
        // distance from transformed source anchor to chosen target centroid
        public let confidenceMm: Double?
        public let fate: String  // "matched" | "lost"
    }

    public struct CorrespondencesReport: Encodable {
        public let correspondences: [Correspondence]
        /// Where the effective transform came from:
        /// `"explicit"` (caller-supplied), `"provenance"` (read from
        /// `<output_dir>/provenance.json`), `"bbox-inference"`
        /// (translation derived from bbox alignment), or
        /// `"identity-fallback"` (no hint and inference failed:
        /// returns a zero-translation default).
        public let transformSource: String
        /// Non-empty when a fallback was skipped or rejected rather than
        /// silently applied against the wrong body (#131): a stale
        /// provenance record recorded for a different source body,
        /// `sourceSelectionIds` spanning more than one body (which neither
        /// fallback can correlate against a single target), or
        /// (#155) `sourceSelectionIds` resolving to NO body at all (either
        /// a genuinely empty array, or one where every entry failed to
        /// parse as a selectionId), which is just as unable to correlate a
        /// fallback transform as the ambiguous case, and previously fell
        /// silently to `identity-fallback` with nothing here explaining why.
        public let warnings: [String]
    }

    /// Resolve correspondences from `sourceSelectionIds` onto `targetBodyId`
    /// under the given `transform`.
    ///
    /// Each source id resolves through the
    /// SelectionRegistry to its anchor; the anchor's centroid (cached in
    /// the snapshot, or recomputed from the source BREP) is transformed,
    /// then matched against the same-kind sub-shapes of the target body
    /// by minimum centroid distance. Tolerance defaults to 1% of the
    /// target body's bbox diagonal: same sizing as remap_selection's
    /// heuristic so confidence values are directly comparable.
    ///
    /// `transform` is optional. When omitted:
    ///   1. read `<output_dir>/provenance.json`: `mirror_or_pattern`
    ///      records its mirror plane there for every output body.
    ///   2. fall back to bbox-translation inference: source and
    ///      target bbox sizes match, transform is the centroid delta.
    /// Both fallbacks are best-effort. Callers that want a specific
    /// transform should pass it explicitly.
    public static func findCorrespondences(
        sourceSelectionIds: [String],
        targetBodyId: String,
        transform: TransformHint?,
        toleranceMmFraction: Double = 0.01,
        store: ManifestStore = ManifestStore(),
        registry: SelectionRegistry = .shared
    ) async -> ToolText {
        let manifest: ScriptManifest
        do { manifest = try store.requireScene() } catch { return .manifestFailure(error) }
        guard let targetBody = manifest.body(withId: targetBodyId) else {
            return .init("Target body not found: \(targetBodyId)", isError: true)
        }
        let outputDir = (store.path as NSString).deletingLastPathComponent
        let targetPath = "\(outputDir)/\(targetBody.file)"
        guard FileManager.default.fileExists(atPath: targetPath) else {
            return .init(
                "Target \(targetBody.format.uppercased()) missing or unreadable: \(targetPath)",
                isError: true)
        }
        // #91/#93: resolve through the retained lineage graph so target
        // sub-shape indices below are graph indices (correct for a later
        // remap_selection/GraphUID lookup), not raw enumeration indices.
        let targetLineage:
            (shape: Shape, graph: BRepGraph, root: BRepGraph.NodeRef, isFreshLoad: Bool)
        do {
            targetLineage = try await HistoryRegistry.shared.currentInput(
                bodyId: targetBodyId, body: targetBody, outputDir: outputDir)
        } catch {
            return .init(
                "Target \(targetBody.format.uppercased()) missing or unreadable: \(targetPath) "
                    + "(\(error.localizedDescription))",
                isError: true)
        }
        let targetShape = targetLineage.shape
        let targetGraph = targetLineage.graph

        // Resolve the effective transform: explicit hint wins; then
        // provenance.json (mirror_or_pattern's record); then bbox
        // inference. If all three fail we report transform=nil but
        // continue with identity, since the caller might just want
        // index-aligned matching on truly identical bodies.
        //
        // #131: the provenance and bbox-inference fallbacks both need to
        // know which body `sourceSelectionIds` actually anchor to, so they
        // can refuse to correlate against provenance/geometry recorded for
        // a DIFFERENT body instead of silently applying it. A selectionId's
        // bodyId is embedded in the string itself (self-describing, no
        // registry round-trip needed): that's the ground truth, since
        // `sourceSelectionIds`, not a `sourceBodyId` argument, is what the
        // caller actually passes. When they span more than one body,
        // neither fallback can pick a single source to correlate against,
        // so both are skipped in favor of the identity-fallback.
        let sourceBodyIds = Set(sourceSelectionIds.compactMap { TopologyAnchor.parse($0)?.bodyId })
        let resolvedSourceBodyId = sourceBodyIds.count == 1 ? sourceBodyIds.first : nil

        // #155: `sourceBodyIds.count == 0` is just as fallback-blocking as
        // `> 1` (there's no single source to correlate provenance/bbox
        // against either way), but used to warn about NOTHING, leaving a
        // caller no way to tell "fallbacks were attempted and failed" apart
        // from "fallbacks never had a source body to try in the first
        // place." The latter almost always means a malformed or empty
        // `sourceSelectionIds` argument, worth flagging back distinctly
        // from an unparseable-vs-genuinely-empty array.
        var warnings: [String] = []
        if transform == nil, sourceBodyIds.count > 1 {
            warnings.append(
                "sourceSelectionIds resolve to \(sourceBodyIds.count) different bodies (\(sourceBodyIds.sorted().joined(separator: ", "))); provenance and bbox-inference fallbacks need a single source body to correlate against, so both were skipped in favor of an identity transform."
            )
        } else if transform == nil, sourceBodyIds.isEmpty {
            if sourceSelectionIds.isEmpty {
                warnings.append(
                    "sourceSelectionIds is empty; nothing to correlate a fallback transform against, so provenance and bbox-inference were skipped in favor of an identity transform."
                )
            } else {
                warnings.append(
                    "sourceSelectionIds contains no parseable selectionId; provenance and bbox-inference fallbacks need at least one to correlate against, so both were skipped in favor of an identity transform."
                )
            }
        }

        func validatedProvenance(sourceBodyId: String) async -> TransformHint? {
            // A sidecar that cannot be read is not "no record": the transform it may hold is not
            // used, and the report says why (#383).
            let recorded: [String: ProvenanceRecord]
            do {
                recorded = try await ProvenanceStore.shared.load(outputDir: outputDir)
            } catch {
                warnings.append(
                    "Provenance not consulted: \(error.localizedDescription) A recorded transform "
                        + "for \"\(targetBodyId)\", if there is one, was not used.")
                return nil
            }
            guard let prov = recorded[targetBodyId] else { return nil }
            guard prov.sourceBodyId == sourceBodyId else {
                warnings.append(
                    "Ignored provenance for \"\(targetBodyId)\": recorded against source body \"\(prov.sourceBodyId)\", but sourceSelectionIds resolve to \"\(sourceBodyId)\"."
                )
                return nil
            }
            return prov.transform
        }

        let resolvedTransform: TransformHint
        let transformSource: String
        if let hint = transform {
            resolvedTransform = hint
            transformSource = "explicit"
        } else if let srcId = resolvedSourceBodyId,
            let prov = await validatedProvenance(sourceBodyId: srcId)
        {
            resolvedTransform = prov
            transformSource = "provenance"
        } else if let srcId = resolvedSourceBodyId,
            let inferred = inferTranslation(
                manifest: manifest, outputDir: outputDir,
                targetShape: targetShape, targetBodyId: targetBodyId,
                sourceBodyId: srcId
            )
        {
            resolvedTransform = inferred
            transformSource = "bbox-inference"
        } else {
            resolvedTransform = .translate(offset: .zero)
            transformSource = "identity-fallback"
        }

        // The whole match runs against a model-scale tolerance, so with no target
        // extent every correspondence below would be decided by an invented one
        // (OCCTSwift #943).
        guard let bb = targetShape.bounds else {
            return .init(DeviationTools.noBoundingBoxMessage(targetBodyId), isError: true)
        }
        let diag = simd_length(bb.max - bb.min)
        let tolerance = max(diag * toleranceMmFraction, 1e-6)

        // Pre-compute target sub-shape centroids once per kind, indexed BY
        // GRAPH INDEX (not shape.faces()/.edges()/.vertices() enumeration
        // order: the graph's own per-kind index doesn't always match
        // that order; verified false for edges/vertices, true for faces
        // only by coincidence, per TopologyIdentityTests). pickNearest's
        // winning array position IS the graph index it hands to
        // anchorMaker, so a nil hole (a graph index with no resolvable
        // shape) has to stay a hole in the array, not get compacted away.
        let targetFaceCentres: [SIMD3<Double>?] = (0..<targetGraph.faceCount).map { i in
            guard let faceShape = targetGraph.shape(nodeKind: .face, nodeIndex: i),
                let face = Face(faceShape)
            else { return nil }
            return SelectionTools.faceCenterAndNormal(face: face).0
        }
        let targetEdgeCentres: [SIMD3<Double>?] = (0..<targetGraph.edgeCount).map { i in
            guard let edgeShape = targetGraph.shape(nodeKind: .edge, nodeIndex: i),
                let edge = Edge(edgeShape)
            else { return nil }
            return SelectionTools.edgeMidpoint(edge: edge)
        }
        let targetVertexCentres: [SIMD3<Double>?] = (0..<targetGraph.vertexCount).map { i in
            targetGraph.shape(nodeKind: .vertex, nodeIndex: i).flatMap(SelectionTools.vertexPoint)
        }

        var out: [Correspondence] = []
        for sid in sourceSelectionIds {
            guard let anchor = await registry.anchor(for: sid) else {
                out.append(
                    .init(
                        sourceSelectionId: sid,
                        targetSelectionId: nil,
                        confidenceMm: nil,
                        fate: "lost"
                    ))
                continue
            }

            // Resolve source centroid: registry snapshot first (cheap),
            // BREP recompute as fallback.
            let snapshot = await registry.snapshot(for: sid)
            let sourceCentroid: SIMD3<Double>?
            if let snap = snapshot, snap.center.count == 3 {
                sourceCentroid = SIMD3(snap.center[0], snap.center[1], snap.center[2])
            } else {
                sourceCentroid = await loadSourceCentroid(
                    anchor: anchor,
                    manifest: manifest,
                    outputDir: outputDir
                )
            }
            guard let sc = sourceCentroid else {
                out.append(
                    .init(
                        sourceSelectionId: sid,
                        targetSelectionId: nil,
                        confidenceMm: nil,
                        fate: "lost"
                    ))
                continue
            }

            let transformed = resolvedTransform.apply(sc)

            switch anchor {
            case .body:
                // Whole-body picks always rebind to the target body,
                // no geometry matching needed.
                let newAnchor = TopologyAnchor.body(bodyId: targetBodyId)
                out.append(
                    .init(
                        sourceSelectionId: sid,
                        targetSelectionId: newAnchor.selectionId,
                        confidenceMm: 0,
                        fate: "matched"
                    ))

            case .face:
                let entry = pickNearest(
                    sid: sid,
                    transformed: transformed,
                    centres: targetFaceCentres,
                    tolerance: tolerance
                ) { idx in TopologyAnchor.face(bodyId: targetBodyId, index: idx) }
                if let newAnchor = entry.anchor, let snap = snapshot {
                    await registry.record(
                        anchor: withGraphUID(newAnchor, graph: targetGraph), snapshot: snap)
                }
                out.append(entry.report)

            case .edge:
                let entry = pickNearest(
                    sid: sid,
                    transformed: transformed,
                    centres: targetEdgeCentres,
                    tolerance: tolerance
                ) { idx in TopologyAnchor.edge(bodyId: targetBodyId, index: idx) }
                if let newAnchor = entry.anchor, let snap = snapshot {
                    await registry.record(
                        anchor: withGraphUID(newAnchor, graph: targetGraph), snapshot: snap)
                }
                out.append(entry.report)

            case .vertex:
                let entry = pickNearest(
                    sid: sid,
                    transformed: transformed,
                    centres: targetVertexCentres,
                    tolerance: tolerance
                ) { idx in TopologyAnchor.vertex(bodyId: targetBodyId, index: idx) }
                if let newAnchor = entry.anchor, let snap = snapshot {
                    await registry.record(
                        anchor: withGraphUID(newAnchor, graph: targetGraph), snapshot: snap)
                }
                out.append(entry.report)
            }
        }

        return IntrospectionTools.encode(
            CorrespondencesReport(
                correspondences: out,
                transformSource: transformSource,
                warnings: warnings
            ))
    }

    private struct PickResult {
        let report: Correspondence
        let anchor: TopologyAnchor?
    }

    private static func pickNearest(
        sid: String,
        transformed: SIMD3<Double>,
        centres: [SIMD3<Double>?],
        tolerance: Double,
        anchorMaker: (Int) -> TopologyAnchor
    ) -> PickResult {
        var bestIdx: Int?
        var bestDist = Double.infinity
        for (i, c) in centres.enumerated() {
            guard let c else { continue }
            let d = simd_length(c - transformed)
            if d < bestDist {
                bestDist = d
                bestIdx = i
            }
        }
        guard let bestIdx else {
            return PickResult(
                report: .init(
                    sourceSelectionId: sid, targetSelectionId: nil,
                    confidenceMm: nil, fate: "lost"),
                anchor: nil
            )
        }
        if bestDist > tolerance {
            return PickResult(
                report: .init(
                    sourceSelectionId: sid, targetSelectionId: nil,
                    confidenceMm: bestDist, fate: "lost"),
                anchor: nil
            )
        }
        let newAnchor = anchorMaker(bestIdx)
        return PickResult(
            report: .init(
                sourceSelectionId: sid, targetSelectionId: newAnchor.selectionId,
                confidenceMm: bestDist, fate: "matched"),
            anchor: newAnchor
        )
    }

    /// Attach a GraphUID (#182: a field on the anchor itself, not a
    /// separate registry side-table) to a freshly-matched target anchor,
    /// for parity with select_topology / remap_selection (#93), so a
    /// correspondence result composes cleanly into a later
    /// remap_selection call on the target body.
    ///
    /// Pure: does not touch the registry, so the caller decides whether
    /// (and with what snapshot) to actually record the result, folding
    /// the uid attach and the `record` call into the SAME
    /// snapshot-gated write, rather than this helper writing the uid on
    /// its own regardless of whether `record` ran for the same anchor
    /// (the pre-#182 version of this helper did exactly that, which
    /// could produce a uid recorded with no matching anchor/snapshot
    /// when `snapshot` was nil). A no-op for `.body` (never a graph
    /// node): returned unchanged.
    private static func withGraphUID(
        _ anchor: TopologyAnchor, graph: BRepGraph
    ) -> TopologyAnchor {
        guard let kind = anchor.nodeKind, let index = anchor.index else { return anchor }
        return anchor.withUID(graph.uid(ofNodeKind: Int(kind.rawValue), index: index))
    }

    /// Recompute the source anchor centroid from the source BREP.
    ///
    /// Only
    /// needed when the SelectionRegistry snapshot was evicted or never
    /// captured (e.g. selectionIds constructed by hand). Resolves through
    /// the HistoryRegistry-retained lineage graph (#91/#93): the index
    /// stored on `anchor` is a GRAPH index, not a shape.faces()/.edges()/
    /// .vertices() enumeration index, so it has to be looked up via
    /// `graph.shape(nodeKind:nodeIndex:)`, not raw array subscripting.
    private static func loadSourceCentroid(
        anchor: TopologyAnchor,
        manifest: ScriptManifest,
        outputDir: String
    ) async -> SIMD3<Double>? {
        let bodyId = anchor.bodyId
        guard let body = manifest.body(withId: bodyId) else { return nil }
        guard
            let lineage = try? await HistoryRegistry.shared.currentInput(
                bodyId: bodyId, body: body, outputDir: outputDir)
        else {
            return nil
        }
        let shape = lineage.shape
        let graph = lineage.graph
        switch anchor {
        case .body:
            guard let bb = shape.bounds else { return nil }
            return (bb.min + bb.max) * 0.5
        case .face(_, let idx, _):
            guard let faceShape = graph.shape(nodeKind: .face, nodeIndex: idx),
                let face = Face(faceShape)
            else { return nil }
            return SelectionTools.faceCenterAndNormal(face: face).0
        case .edge(_, let idx, _):
            guard let edgeShape = graph.shape(nodeKind: .edge, nodeIndex: idx),
                let edge = Edge(edgeShape)
            else { return nil }
            return SelectionTools.edgeMidpoint(edge: edge)
        case .vertex(_, let idx, _):
            return graph.shape(nodeKind: .vertex, nodeIndex: idx).flatMap(
                SelectionTools.vertexPoint)
        }
    }

    /// Infer a translation transform from how source and target
    /// bounding boxes align.
    ///
    /// Returns nil if the boxes have meaningfully
    /// different sizes (which would imply rotation / scale / mirror,
    /// none of which we attempt to recover from bbox alone).
    ///
    /// The provenance path handles `mirror_or_pattern` outputs cleanly;
    /// this is the catch-all for "the LLM duplicated something via
    /// `execute_script` and didn't bother to record a transform."
    ///
    /// `sourceBodyId` is the body `sourceSelectionIds` actually resolve to
    /// (#131): it used to be "any body that isn't the target," picked
    /// with no correlation to the caller's real source, which could
    /// silently compare the wrong pair when the scene has 3+ bodies.
    private static func inferTranslation(
        manifest: ScriptManifest,
        outputDir: String,
        targetShape: Shape,
        targetBodyId: String,
        sourceBodyId: String
    ) -> TransformHint? {
        guard let sourceBody = manifest.body(withId: sourceBodyId),
            let sourceShape = try? BodyLoader.loadShape(body: sourceBody, outputDir: outputDir)
        else {
            return nil
        }
        guard let s = sourceShape.bounds, let t = targetShape.bounds else { return nil }
        let sourceSize = s.max - s.min
        let targetSize = t.max - t.min
        let sizeDiag = simd_length(sourceSize)
        let sizeDelta = simd_length(sourceSize - targetSize)
        // Allow 0.1% size mismatch for tessellation / numerical noise.
        guard sizeDiag > 1e-6, sizeDelta / sizeDiag < 1e-3 else { return nil }
        let sourceCentre = (s.min + s.max) * 0.5
        let targetCentre = (t.min + t.max) * 0.5
        return .translate(offset: targetCentre - sourceCentre)
    }
}
