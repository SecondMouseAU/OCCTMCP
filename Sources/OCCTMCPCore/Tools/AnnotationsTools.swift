// AnnotationsTools: add_dimension, add_scene_primitive,
// remove_scene_annotation. All three persist to the
// <output_dir>/annotations.json sidecar; render_preview reads it (in
// Phase 7.4) so the LLM can see dimensions / primitives in the
// rendered preview.
//
// Dimensions are computed at write time (length / angle / radius),
// resolved against the SelectionRegistry's anchor snapshots so we
// don't have to re-load the BREP just to get a centroid. Primitives
// are recorded as-is; their geometry is interpreted by the renderer.

import Foundation
import OCCTSwift
import simd

public enum AnnotationsTools {

    /// Change the annotations sidecar, returning an error result when that fails.
    ///
    /// A swallowed failure would report success for an annotation that was never saved (#236).
    static func update(
        _ sidecar: AnnotationsStore, _ change: (inout AnnotationsSidecar) -> Void
    ) -> ToolText? {
        do {
            try sidecar.update(change)
            return nil
        } catch let error as AnnotationsError {
            return .init(error.localizedDescription, isError: true)
        } catch {
            return .init(
                "Failed to write annotations.json: \(error.localizedDescription)", isError: true)
        }
    }

    /// Put `dimension` in the sidecar, in place of any dimension with its id.
    private static func save(
        _ dimension: DimensionAnnotation, in sidecar: AnnotationsStore
    ) -> ToolText? {
        update(sidecar) { doc in
            doc.dimensions.removeAll { $0.id == dimension.id }
            doc.dimensions.append(dimension)
        }
    }

    /// The body of each of `anchors` that is a picked point whose id does not name it, by role.
    ///
    /// Nil when there is none. A point picked without an id is `pick:<bodyId>#<tag>` and needs no
    /// entry; one `pick_surface_point` was given an id for names no body, and one whose body has
    /// been renamed since names the old id, so the dimension says which body it is on
    /// (SecondMouseAU/OCCTMCP#399).
    private static func pickedBodies(
        of anchors: [String: String], in registry: SelectionRegistry
    ) async -> [String: String]? {
        var bodies: [String: String] = [:]
        for (role, selectionId) in anchors {
            guard let bodyId = await registry.pointBody(for: selectionId),
                !SceneSidecars.anchor(selectionId, names: bodyId)
            else { continue }
            bodies[role] = bodyId
        }
        return bodies.isEmpty ? nil : bodies
    }

    // MARK: - add_dimension

    public enum DimensionKind: String { case linear, angular, radial }

    public struct DimensionResult: Encodable {
        public let dimensionId: String
        public let kind: String
        public let value: Double
        public let unit: String
        public let anchorPoints: [[Double]]
    }

    public static func addDimension(
        kind: DimensionKind,
        anchors: [String: String],
        label: String? = nil,
        showDiameter: Bool = false,
        id: String? = nil,
        store: ManifestStore = ManifestStore(),
        registry: SelectionRegistry = .shared
    ) async -> ToolText {
        let outputDir = (store.path as NSString).deletingLastPathComponent
        let sidecar = AnnotationsStore(outputDir: outputDir)

        let dimId = id ?? "dim_\(UUID().uuidString.prefix(8))"

        switch kind {
        case .linear:
            guard let fromId = anchors["from"], let toId = anchors["to"] else {
                return .init(
                    "linear dimension requires anchors.from and anchors.to.", isError: true)
            }
            guard let fromSnap = await registry.snapshot(for: fromId),
                let toSnap = await registry.snapshot(for: toId)
            else {
                return .init(
                    "Could not resolve linear anchors. Re-run select_topology if this is a fresh session.",
                    isError: true
                )
            }
            let a = SIMD3(fromSnap.center[0], fromSnap.center[1], fromSnap.center[2])
            let b = SIMD3(toSnap.center[0], toSnap.center[1], toSnap.center[2])
            let value = simd_length(b - a)
            let points = [
                [Double(a.x), Double(a.y), Double(a.z)],
                [Double(b.x), Double(b.y), Double(b.z)],
            ]
            let dimension = DimensionAnnotation(
                id: dimId, kind: "linear",
                anchors: ["from": fromId, "to": toId],
                value: value, label: label, anchorPoints: points,
                anchorBodies: await pickedBodies(of: ["from": fromId, "to": toId], in: registry)
            )
            if let failure = save(dimension, in: sidecar) { return failure }
            return IntrospectionTools.encode(
                DimensionResult(
                    dimensionId: dimId, kind: "linear", value: value, unit: "mm",
                    anchorPoints: points
                ))

        case .angular:
            guard let armA = anchors["armA"], let apex = anchors["apex"], let armB = anchors["armB"]
            else {
                return .init(
                    "angular dimension requires anchors.armA, anchors.apex, anchors.armB.",
                    isError: true)
            }
            guard let snapA = await registry.snapshot(for: armA),
                let snapApex = await registry.snapshot(for: apex),
                let snapB = await registry.snapshot(for: armB)
            else {
                return .init("Could not resolve angular anchors.", isError: true)
            }
            let pA = SIMD3(snapA.center[0], snapA.center[1], snapA.center[2])
            let pV = SIMD3(snapApex.center[0], snapApex.center[1], snapApex.center[2])
            let pB = SIMD3(snapB.center[0], snapB.center[1], snapB.center[2])
            let v1 = simd_normalize(pA - pV)
            let v2 = simd_normalize(pB - pV)
            let cos = max(-1.0, min(1.0, simd_dot(v1, v2)))
            let radians = acos(cos)
            let degrees = radians * 180 / .pi
            let points = [
                [pA.x, pA.y, pA.z], [pV.x, pV.y, pV.z], [pB.x, pB.y, pB.z],
            ]
            let dimension = DimensionAnnotation(
                id: dimId, kind: "angular",
                anchors: ["armA": armA, "apex": apex, "armB": armB],
                value: degrees, label: label, anchorPoints: points,
                anchorBodies: await pickedBodies(
                    of: ["armA": armA, "apex": apex, "armB": armB], in: registry)
            )
            if let failure = save(dimension, in: sidecar) { return failure }
            return IntrospectionTools.encode(
                DimensionResult(
                    dimensionId: dimId, kind: "angular", value: degrees, unit: "deg",
                    anchorPoints: points
                ))

        case .radial:
            guard let edgeId = anchors["circularEdge"] else {
                return .init("radial dimension requires anchors.circularEdge.", isError: true)
            }
            guard let snap = await registry.snapshot(for: edgeId) else {
                return .init("Could not resolve circular edge.", isError: true)
            }
            let rim = SIMD3(snap.center[0], snap.center[1], snap.center[2])
            // v0.7: prefer the geometric centre captured by select_topology.
            // Falls back to arc-length / 2π for legacy snapshots that
            // don't have circleCenter populated.
            let radius: Double
            let centerArr: [Double]
            if let c = snap.circleCenter, c.count == 3 {
                let centre = SIMD3(c[0], c[1], c[2])
                radius = simd_length(rim - centre)
                centerArr = c
            } else if let lengthArc = snap.length {
                radius = lengthArc / (2 * .pi)
                centerArr = snap.center  // best we can do without circleCenter
            } else {
                return .init(
                    "Could not resolve circular edge: re-run select_topology after upgrading to capture circleCenter.",
                    isError: true
                )
            }
            let value = showDiameter ? radius * 2 : radius
            // anchorPoints: [centre, rim]. Renderer draws a leader
            // between them; centre alone (legacy v0.5 shape) was just
            // a marker sphere with no rim attachment.
            let points = [centerArr, [rim.x, rim.y, rim.z]]
            let dimension = DimensionAnnotation(
                id: dimId, kind: "radial",
                anchors: ["circularEdge": edgeId],
                value: value, label: label, anchorPoints: points,
                anchorBodies: await pickedBodies(of: ["circularEdge": edgeId], in: registry)
            )
            if let failure = save(dimension, in: sidecar) { return failure }
            return IntrospectionTools.encode(
                DimensionResult(
                    dimensionId: dimId, kind: showDiameter ? "diameter" : "radial",
                    value: value, unit: "mm",
                    anchorPoints: points
                ))
        }
    }

    // MARK: - add_scene_primitive

    public enum PrimitiveKind: String {
        case trihedron, workPlane, axis, pointCloud
    }

    public struct PrimitiveResult: Encodable {
        public let primitiveId: String
        public let kind: String
    }

    public static func addScenePrimitive(
        kind: PrimitiveKind,
        params: [String: AnyCodable],
        id: String? = nil,
        store: ManifestStore = ManifestStore()
    ) async -> ToolText {
        let outputDir = (store.path as NSString).deletingLastPathComponent
        let sidecar = AnnotationsStore(outputDir: outputDir)
        let primId = id ?? "prim_\(UUID().uuidString.prefix(8))"
        if let failure = update(
            sidecar,
            { doc in
                doc.primitives.removeAll { $0.id == primId }
                doc.primitives.append(.init(id: primId, kind: kind.rawValue, params: params))
            })
        {
            return failure
        }
        return IntrospectionTools.encode(
            PrimitiveResult(
                primitiveId: primId, kind: kind.rawValue
            ))
    }

    // MARK: - remove_scene_annotation

    public struct RemoveResult: Encodable {
        public let removed: Bool
        public let kind: String?
        public let id: String
    }

    public static func removeSceneAnnotation(
        id: String,
        store: ManifestStore = ManifestStore()
    ) async -> ToolText {
        let outputDir = (store.path as NSString).deletingLastPathComponent
        let sidecar = AnnotationsStore(outputDir: outputDir)
        var removedKind: String?
        if let failure = update(
            sidecar,
            { doc in
                if let dim = doc.dimensions.first(where: { $0.id == id }) {
                    doc.dimensions.removeAll { $0.id == id }
                    removedKind = dim.kind
                } else if let prim = doc.primitives.first(where: { $0.id == id }) {
                    doc.primitives.removeAll { $0.id == id }
                    removedKind = prim.kind
                }
            })
        {
            return failure
        }
        return IntrospectionTools.encode(
            RemoveResult(removed: removedKind != nil, kind: removedKind, id: id))
    }
}
