// MeshZoneTools: `segment_mesh_zones` (#101). The MCP surface over
// OCCTSwiftMesh's `Mesh.segmented(_:)` (dihedral region-growing with
// primitive-fit merge, SecondMouseAU/OCCTSwiftMesh#16/#17): splits a body's
// mesh into surface zones (plane / cylinder / sphere / cone), each with a
// stable `zone:<bodyId>#<n>` id minted into ZoneRegistry so a later
// `zone_continuity_sweep` (#102) can resolve one without re-segmenting.
//
// Pipeline: load body -> mesh (same MeshParameters recipe as
// DeviationTools.TriMesh) -> segmented(options) -> zone table (largest-first,
// matching SegmentedMesh.regions' own order) -> mint into ZoneRegistry ->
// optional categorical render -> optional capped sub-body registration.
//
// Rendering reuses HeatmapTools' proven trick: OffscreenRenderer has no
// per-triangle SURFACE color pass, so each zone becomes its own flat-colored
// `ViewportBody.directMesh` group, composited with a legend.
//
// adjacentZones (#101 design decision): triangle-level adjacency is only
// meaningful on a WELDED mesh (OCCTSwiftMesh's own docs), but the only public
// weld entry point, `Mesh.welded(tolerance:)`, also silently DROPS degenerate
// triangles, which would shift triangle indices relative to the UNWELDED
// mesh `MeshRegion.triangleIndices` (and this tool's `triangleIndices`) are
// indexed against. Rather than risk mis-attributing adjacency under that
// shift, this tool welds independently, checks the triangle COUNT survived
// unchanged (proof no triangle was dropped, so index correspondence holds
// exactly), and reports an honest empty adjacency + warning instead of
// guessing when it didn't.
//
// slippage (#109, OCCTSwiftMesh#26/#31 `Mesh.slippage(forTriangles:
// maxSamples:)`): the SAME correspondence problem applies, since the
// classifier also needs `vertexNormals()` off a genuinely welded mesh, and
// gets the exact same fix: reuse the one `welded` mesh + triangle-count
// guard above rather than welding a second time or risking a second silent
// index shift. When the guard fails, slippage is omitted (nil) per zone
// alongside `adjacentZones`, with its own warning in the same wording
// family. `axisDirection`'s sign is arbitrary and its meaning is
// kind-dependent (surface NORMAL for plane, no axis at all for sphere);
// see `ZoneSlippage`'s doc comment in ZoneRegistry.swift.
//
// erosionSkipped (#114): the weld/adjacency guard above protects against a
// broken triangle-index correspondence, but there's a SEPARATE failure mode
// it doesn't cover: a zone too small/thin for the boundary-vertex erosion
// below to engage still gets a classification, just one computed against
// boundary-contaminated normals, and that can read as a confident, plausible,
// WRONG kind (an exact plane measured at helix@0.66 in the field report).
// Unlike the weld-guard case this isn't reported as an omission: an eroded
// zone is often still correctly classified (a small cylinder is a common
// case), so `ZoneSlippage.erosionSkipped` flags it per zone alongside the
// untouched numbers instead of hiding a possibly-correct answer.

import Foundation
import OCCTSwift
import OCCTSwiftMesh
import OCCTSwiftViewport
import ScriptHarness
import simd

public enum MeshZoneTools {

    /// Minimum interior-triangle count for the slippage boundary erosion to
    /// engage (alongside a 25%-of-the-zone relative floor at the call site):
    /// eroding a tiny zone can leave too few samples for the 6-unknown
    /// constraint system, which would trade contamination for starvation.
    static let slippageErosionFloorTriangles = 24

    public struct ZoneReport: Encodable {
        public let bodyId: String
        public let zoneCount: Int
        public let truncatedTriangleCount: Int
        public let zones: [ZoneEntry]
        public let renderPath: String?
        public let registeredBodyIds: [String]?
        public let warnings: [String]

        public struct ZoneEntry: Encodable {
            public let id: String
            public let triangleCount: Int
            public let areaMm2: Double
            public let areaFraction: Double
            public let bbox: BBox
            public let meanNormal: [Double]
            public let boundaryLoops: Int
            public let adjacentZones: [String]
            public let fit: FitEntry
            public let slippage: ZoneSlippage?
        }
        public struct BBox: Encodable {
            public let min: [Double]
            public let max: [Double]
        }
        public struct FitEntry: Encodable {
            public let kind: String
            public let params: [Double]
            public let residualRmsMm: Double
            public let residualMaxMm: Double
            public let inlierRatio: Double
        }
    }

    @MainActor
    public static func segmentMeshZones(
        bodyId: String,
        maxDihedralDegrees: Double = 20,
        mergeToleranceMm: Double? = nil,
        minRegionTriangles: Int = 8,
        maxZones: Int = 64,
        deflection: Double? = nil,
        registerZones: Bool = false,
        registerCap: Int = 32,
        render: Bool = true,
        renderPath: String? = nil,
        options: RenderPreviewTool.Options = .init(),
        registry: ZoneRegistry = .shared,
        store: ManifestStore = ManifestStore()
    ) async -> ToolText {
        // The ids the zones' bodies would have are held to the rule an id is given, before anything
        // is claimed or segmented (#392). The longest one is the last of the zones that can be made.
        let mostZones = min(max(0, registerCap), maxZones)
        if registerZones, mostZones > 0,
            let refusal = IDArguments.derivedRefusal(
                "\(bodyId)_zone\(mostZones - 1)", tool: "segment_mesh_zones",
                made: "`registerZones` makes a body for each zone, and the id made for it, "
                    + "`<bodyId>_zone<n>`,",
                instead: "Rename the body with `rename_body`, lower `registerCap`, or leave "
                    + "`registerZones` out.")
        {
            return refusal
        }
        // Never over a file of the scene (#384). It is claimed before the zones are registered.
        let renderOutput: CallerOutput?
        do {
            renderOutput = try CallerOutput.picture(
                wanted: render, path: renderPath,
                default:
                    "\((store.path as NSString).deletingLastPathComponent)/\(bodyId)_zones.png",
                tool: "segment_mesh_zones", argument: "renderPath", store: store)
        } catch {
            return .manifestFailure(error)
        }
        let loaded: (manifest: ScriptManifest, body: BodyDescriptor, shape: Shape, path: String)
        do {
            loaded = try IntrospectionTools.loadShape(bodyId: bodyId, store: store)
        } catch {
            return .init("segment_mesh_zones: \(error)", isError: true)
        }
        let shape = loaded.shape
        let outputDir = (store.path as NSString).deletingLastPathComponent
        let zonesStore = ZonesStore(outputDir: outputDir)
        // The zones are recorded in a sidecar that cannot be replaced unread (#383): say so before
        // the segmentation is run, not after.
        do {
            try await registry.refresh(store: zonesStore)
        } catch {
            return .zonesFailure(error)
        }

        guard let defl = deflection ?? DeviationTools.defaultDeflection(for: shape) else {
            return .init(DeviationTools.noBoundingBoxMessage(bodyId), isError: true)
        }
        guard defl > 0 else { return .init("deflection must be positive.", isError: true) }

        let meshParams = DeviationTools.standardMeshParameters(deflection: defl)
        guard let mesh = shape.mesh(parameters: meshParams), mesh.triangleCount > 0 else {
            return .init("Failed to tessellate '\(bodyId)'.", isError: true)
        }

        guard let bb = shape.bounds else {
            return .init(DeviationTools.noBoundingBoxMessage(bodyId), isError: true)
        }
        let bboxDiag = Double(simd_length(bb.max - bb.min))

        var segOptions = Mesh.SegmentOptions()
        segOptions.maxDihedralDegrees = Float(maxDihedralDegrees)
        if let mm = mergeToleranceMm {
            segOptions.mergeRelativeTolerance = mm / max(bboxDiag, 1e-9)
        }
        segOptions.minRegionTriangles = max(1, minRegionTriangles)
        segOptions.maxRegions = maxZones

        let segmented = mesh.segmented(segOptions)
        var warnings: [String] = []
        if segmented.fitMergeSkipped {
            warnings.append(
                "fit-gated merge pass skipped: raw region count exceeded the merge cap even after "
                    + "the coplanar pre-merge; zones are unmerged seed regions (coarse-tessellation "
                    + "confetti was not collapsed). Consider pre-decimating with simplify_mesh or raising "
                    + "minRegionTriangles."
            )
        }
        if segmented.truncatedTriangleCount > 0 {
            warnings.append(
                "\(segmented.truncatedTriangleCount) triangles were excluded from every zone "
                    + "(regions under minRegionTriangles=\(segOptions.minRegionTriangles), or the smallest "
                    + "regions past maxZones=\(maxZones))."
            )
        }
        guard !segmented.regions.isEmpty else {
            return IntrospectionTools.encode(
                ZoneReport(
                    bodyId: bodyId, zoneCount: 0,
                    truncatedTriangleCount: segmented.truncatedTriangleCount,
                    zones: [], renderPath: nil, registeredBodyIds: nil,
                    warnings: warnings + ["Segmentation produced no zones."]
                ))
        }

        let totalArea = totalMeshArea(mesh)
        let faceNormals = mesh.faceNormals()
        let verts = mesh.vertices
        let idx = mesh.indices

        let zoneIds = (0..<segmented.regions.count).map { "zone:\(bodyId)#\($0)" }

        // adjacentZones: see the file header for why this needs an
        // independent weld + a triangle-count guard rather than trusting
        // index correspondence blindly.
        let welded = mesh.welded()
        var adjacentZones = [[String]](repeating: [], count: segmented.regions.count)
        var zoneSlippage = [ZoneSlippage?](repeating: nil, count: segmented.regions.count)
        if welded.triangleCount == mesh.triangleCount {
            let adjacency = welded.triangleAdjacency()
            var triToZone = [Int: Int](minimumCapacity: mesh.triangleCount)
            for (zi, region) in segmented.regions.enumerated() {
                for t in region.triangleIndices { triToZone[t] = zi }
            }
            var adjSets = [Set<Int>](repeating: [], count: segmented.regions.count)
            for t in 0..<welded.triangleCount {
                guard let za = triToZone[t] else { continue }
                for nb in adjacency[t] {
                    guard let zb = triToZone[nb], zb != za else { continue }
                    adjSets[za].insert(zb)
                }
            }
            for zi in adjSets.indices {
                adjacentZones[zi] = adjSets[zi].sorted().map { zoneIds[$0] }
            }

            // Boundary-vertex erosion before slippage: on a CONNECTED mesh,
            // `vertexNormals()` at a zone-boundary vertex blends the
            // neighbouring zone's surface in (a box-edge vertex's normal
            // averages both faces), and those contaminated constraint rows
            // corrupt the classification, a genuine extrusion panel can
            // read as helix when its boundary ring dominates the samples.
            // A vertex is "boundary" when its incident welded triangles
            // don't all belong to this same zone (a different zone OR an
            // unassigned/dropped triangle both count: either way the normal
            // blends surface that isn't this zone's). Slippage is fed only
            // triangles whose 3 vertices are interior, unless that leaves
            // too few (`slippageErosionFloor`), in which case the FULL
            // region is used and the zone is named in a warning instead of
            // reporting a possibly-contaminated classification as clean.
            let wIdx = welded.indices
            var vertexOwner = [Int: Int]()  // welded vertex -> zone, -1 = unassigned
            var boundaryVerts = Set<UInt32>()
            for t in 0..<welded.triangleCount {
                let owner = triToZone[t] ?? -1
                for k in 0..<3 {
                    let v = wIdx[t * 3 + k]
                    if let prev = vertexOwner[Int(v)] {
                        if prev != owner { boundaryVerts.insert(v) }
                    } else {
                        vertexOwner[Int(v)] = owner
                    }
                }
            }
            var contaminatedZones: [String] = []
            for (zi, region) in segmented.regions.enumerated() {
                let interior = region.triangleIndices.filter { t in
                    let base = t * 3
                    return !boundaryVerts.contains(wIdx[base])
                        && !boundaryVerts.contains(wIdx[base + 1])
                        && !boundaryVerts.contains(wIdx[base + 2])
                }
                let floor = max(slippageErosionFloorTriangles, region.triangleIndices.count / 4)
                let eroded = interior.count >= floor
                let slipTris = eroded ? interior : region.triangleIndices
                // Same condition that names the zone in the warning below (#114):
                // erosion was genuinely SKIPPED (not just "the whole region was
                // already interior", which needs no flag at all).
                let contaminated = !eroded && interior.count < region.triangleIndices.count
                if contaminated {
                    contaminatedZones.append(
                        "\(zoneIds[zi]) (\(interior.count)/\(region.triangleIndices.count) interior)"
                    )
                }
                let slip = welded.slippage(forTriangles: slipTris, maxSamples: 2000)
                zoneSlippage[zi] = ZoneSlippage(
                    kind: slip.kind.rawValue,
                    axisPoint: slip.axisPoint.map { [$0.x, $0.y, $0.z] },
                    axisDirection: slip.axisDirection.map { [$0.x, $0.y, $0.z] },
                    pitchPerRadianMm: slip.pitch,
                    confidence: slip.confidence,
                    erosionSkipped: contaminated
                )
            }
            if !contaminatedZones.isEmpty {
                warnings.append(
                    "slippage boundary erosion skipped for \(contaminatedZones.count) zone(s) too small to erode "
                        + "(\(contaminatedZones.joined(separator: ", "))): their classifications include boundary vertices "
                        + "whose normals blend neighbouring zones' surfaces in, and may be affected."
                )
            }
        } else {
            warnings.append(
                "adjacentZones omitted: welding the mesh to compute adjacency dropped degenerate triangles, breaking triangle-index correspondence."
            )
            warnings.append(
                "slippage omitted: welding the mesh to compute it dropped degenerate triangles, breaking triangle-index correspondence."
            )
        }

        var entries: [ZoneReport.ZoneEntry] = []
        var zoneRecords: [ZoneRecord] = []
        entries.reserveCapacity(segmented.regions.count)
        zoneRecords.reserveCapacity(segmented.regions.count)

        let paramsUsed = SegmentParamsUsed(
            maxDihedralDegrees: maxDihedralDegrees,
            mergeRelativeTolerance: Double(segOptions.mergeRelativeTolerance),
            maxMergeAngleDegrees: Double(segOptions.maxMergeAngleDegrees),
            minRegionTriangles: segOptions.minRegionTriangles,
            maxZones: maxZones,
            deflection: defl
        )
        let signature = MeshSignature(
            triangleCount: mesh.triangleCount,
            bboxMin: [Double(bb.min.x), Double(bb.min.y), Double(bb.min.z)],
            bboxMax: [Double(bb.max.x), Double(bb.max.y), Double(bb.max.z)]
        )

        for (zi, region) in segmented.regions.enumerated() {
            var lo = SIMD3<Float>(
                .greatestFiniteMagnitude, .greatestFiniteMagnitude, .greatestFiniteMagnitude)
            var hi = SIMD3<Float>(
                -.greatestFiniteMagnitude, -.greatestFiniteMagnitude, -.greatestFiniteMagnitude)
            var normalSum = SIMD3<Double>(0, 0, 0)
            for t in region.triangleIndices {
                for k in 0..<3 {
                    let v = verts[Int(idx[t * 3 + k])]
                    lo = simd_min(lo, v)
                    hi = simd_max(hi, v)
                }
                let n = faceNormals[t]
                normalSum += SIMD3<Double>(Double(n.x), Double(n.y), Double(n.z))
            }
            let normalLen = simd_length(normalSum)
            let meanNormal = normalLen > 1e-12 ? normalSum / normalLen : SIMD3<Double>(0, 0, 0)

            var boundaryCount = 0
            if let sub = mesh.subMesh(triangleIndices: region.triangleIndices) {
                boundaryCount = sub.welded().boundaryLoops().count
            }

            let fit = segmented.fits[zi]
            let fitEntry = ZoneReport.FitEntry(
                kind: fit.kind.rawValue, params: fit.params,
                residualRmsMm: fit.residualRMS, residualMaxMm: fit.residualMax,
                inlierRatio: fit.inlierRatio
            )

            entries.append(
                ZoneReport.ZoneEntry(
                    id: zoneIds[zi],
                    triangleCount: region.triangleIndices.count,
                    areaMm2: region.area,
                    areaFraction: totalArea > 1e-12 ? region.area / totalArea : 0,
                    bbox: .init(
                        min: [Double(lo.x), Double(lo.y), Double(lo.z)],
                        max: [Double(hi.x), Double(hi.y), Double(hi.z)]),
                    meanNormal: [meanNormal.x, meanNormal.y, meanNormal.z],
                    boundaryLoops: boundaryCount,
                    adjacentZones: adjacentZones[zi],
                    fit: fitEntry,
                    slippage: zoneSlippage[zi]
                ))
            zoneRecords.append(
                ZoneRecord(
                    zoneId: zoneIds[zi], bodyId: bodyId, index: zi,
                    triangleIndices: region.triangleIndices, areaMm2: region.area,
                    fit: ZoneFit(
                        kind: fit.kind.rawValue, params: fit.params, residualRmsMm: fit.residualRMS,
                        residualMaxMm: fit.residualMax, inlierRatio: fit.inlierRatio),
                    params: paramsUsed, meshSignature: signature, slippage: zoneSlippage[zi]
                ))
        }

        do {
            try await registry.recordBatch(zoneRecords, store: zonesStore)
        } catch {
            return .zonesFailure(error)
        }

        // ── optional render ────────────────────────────────────────────
        var writtenRenderPath: String? = nil
        if let renderOutput {
            if segmented.regions.count > ChartRenderer.categoricalPalette.count {
                warnings.append(
                    "\(segmented.regions.count) zones exceed the \(ChartRenderer.categoricalPalette.count)-color palette; colors repeat past #\(ChartRenderer.categoricalPalette.count - 1) and are not visually distinct beyond it."
                )
            }
            if let err = renderZones(
                mesh: mesh, regions: segmented.regions, bodyId: bodyId,
                output: renderOutput, options: options
            ) {
                warnings.append("Render failed: \(err)")
            } else {
                writtenRenderPath = renderOutput.path
            }
        }

        // ── optional sub-body registration ─────────────────────────────
        var registeredBodyIds: [String]? = nil
        if registerZones {
            let cap = max(0, registerCap)
            let toRegister = Array(segmented.regions.prefix(cap))
            if segmented.regions.count > cap {
                warnings.append(
                    "registerCap=\(cap) truncated registration: \(segmented.regions.count - cap) zones were not registered as bodies."
                )
            }
            var ids: [String] = []
            let existing: ScriptManifest
            do {
                existing =
                    try store.requireSceneOrAbsent()
                    ?? ScriptManifest(description: nil, bodies: [])
            } catch {
                return .manifestFailure(error)
            }
            // A zone body's name is the source's, so it is made when the body is written (#386).
            var newBodies: [(id: String, file: String, zone: Int)] = []
            for (zi, region) in toRegister.enumerated() {
                guard let sub = mesh.subMesh(triangleIndices: region.triangleIndices) else {
                    warnings.append(
                        "zone:\(bodyId)#\(zi): subMesh extraction failed, skipped registration.")
                    continue
                }
                let outId = "\(bodyId)_zone\(zi)"
                if existing.bodies.contains(where: { $0.id == outId }) {
                    warnings.append(
                        "Body id \"\(outId)\" already exists; skipped registration for zone:\(bodyId)#\(zi)."
                    )
                    continue
                }
                let tmpSTL = NSTemporaryDirectory() + "occtmcp-zone-\(UUID().uuidString).stl"
                defer { try? FileManager.default.removeItem(atPath: tmpSTL) }
                do {
                    try MeshTools.writeMesh(mesh: sub, path: tmpSTL)
                    let zoneShape = try Shape.loadSTL(fromPath: tmpSTL)
                    // Named for this call alone: `<outId>.brep` may be another body's file (a
                    // renamed zone keeps its own), and an overlapping call writes its zones (#362).
                    let outFile = "\(outId)-\(ConstructionTools.shortUUID()).brep"
                    try Exporter.writeBREP(
                        shape: zoneShape, to: URL(fileURLWithPath: "\(outputDir)/\(outFile)"),
                        allowInvalid: true)
                    newBodies.append((id: outId, file: outFile, zone: zi))
                    ids.append(outId)
                } catch {
                    warnings.append(
                        "zone:\(bodyId)#\(zi) registration failed: \(error.localizedDescription)")
                }
            }
            if !ids.isEmpty {
                var landed: Set<String> = []
                do {
                    try await store.change(recordingIn: .shared) { current, _ in
                        let base =
                            current ?? ScriptManifest(description: nil, bodies: [])
                        // The source as it is now: a rename since the call began is in the zones'
                        // names, and a source that has gone registers none (#386).
                        guard let source = base.body(withId: bodyId) else {
                            throw ManifestError.bodyNotFound(bodyId)
                        }
                        let sourceName = source.name ?? bodyId
                        let taken = Set(base.bodies.map(\.id))
                        let fresh = newBodies.filter { !taken.contains($0.id) }.map {
                            BodyDescriptor(
                                id: $0.id, file: $0.file, name: "\(sourceName) zone \($0.zone)")
                        }
                        landed = Set(fresh.compactMap(\.id))
                        return base.replacing(bodies: base.bodies + fresh)
                    }
                    for id in ids where !landed.contains(id) {
                        warnings.append(
                            "Body id \"\(id)\" was taken by a concurrent change; its zone was not registered."
                        )
                    }
                    for body in newBodies where !landed.contains(body.id) {
                        try? FileManager.default.removeItem(atPath: "\(outputDir)/\(body.file)")
                    }
                    ids = ids.filter { landed.contains($0) }
                } catch {
                    // The zone bodies were never made visible: drop the files written for them.
                    for body in newBodies {
                        try? FileManager.default.removeItem(atPath: "\(outputDir)/\(body.file)")
                    }
                    return await registrationFailed(
                        error, bodyId: bodyId, registry: registry, store: zonesStore)
                }
            }
            registeredBodyIds = ids
        }

        return IntrospectionTools.encode(
            ZoneReport(
                bodyId: bodyId, zoneCount: entries.count,
                truncatedTriangleCount: segmented.truncatedTriangleCount,
                zones: entries, renderPath: writtenRenderPath, registeredBodyIds: registeredBodyIds,
                warnings: warnings
            ))
    }

    /// The reply for zone bodies that could not be registered, because the manifest change failed.
    ///
    /// A source that has gone (`ManifestError.bodyNotFound`) leaves its zones pointing at nothing,
    /// so they are dropped from `zones.json`, and the reply says when that failed too
    /// (SecondMouseAU/OCCTMCP#393).
    static func registrationFailed(
        _ error: Error, bodyId: String, registry: ZoneRegistry, store: ZonesStore
    ) async -> ToolText {
        var zonesWarning = ""
        if case ManifestError.bodyNotFound = error {
            zonesWarning = await dropZonesOfGoneSource(bodyId, registry: registry, store: store)
        }
        let reason = ToolText.manifestFailure(error).text
        let stop = reason.hasSuffix(".") ? "" : "."
        return .init(
            "\(reason)\(stop) No zone bodies were registered.\(zonesWarning)", isError: true)
    }

    /// Drops the zones of `bodyId`, a source that has gone, from `zones.json`.
    ///
    /// Answers the warning that ends the reply when they could not be dropped, so that a reply
    /// does not say only that no zone bodies were registered while the zones are still listed
    /// (SecondMouseAU/OCCTMCP#393), and an empty string when they are gone.
    static func dropZonesOfGoneSource(
        _ bodyId: String, registry: ZoneRegistry, store: ZonesStore
    ) async -> String {
        do {
            try await registry.clear(bodyId: bodyId, store: store)
            return ""
        } catch {
            return " Warning: the zones of \"\(bodyId)\" were not removed from zones.json: "
                + error.localizedDescription
        }
    }

    // MARK: - Rendering (band-group trick, mirrors HeatmapTools)

    @MainActor
    private static func renderZones(
        mesh: Mesh, regions: [MeshRegion], bodyId: String, output: CallerOutput,
        options: RenderPreviewTool.Options
    ) -> String? {
        let verts = mesh.vertices
        let normals = mesh.normals
        let idx = mesh.indices
        let hasNormals = normals.count == verts.count
        let faceNormals = mesh.faceNormals()

        func buildBody(id: String, tris: [Int], color: SIMD4<Float>) -> ViewportBody {
            var positions: [Float] = []
            var bnormals: [Float] = []
            var indices: [UInt32] = []
            positions.reserveCapacity(tris.count * 9)
            bnormals.reserveCapacity(tris.count * 9)
            indices.reserveCapacity(tris.count * 3)
            for t in tris {
                let ia = Int(idx[t * 3])
                let ib = Int(idx[t * 3 + 1])
                let ic = Int(idx[t * 3 + 2])
                let pa = verts[ia]
                let pb = verts[ib]
                let pc = verts[ic]
                let fn = faceNormals[t]
                for (vi, p) in [(ia, pa), (ib, pb), (ic, pc)] {
                    positions.append(p.x)
                    positions.append(p.y)
                    positions.append(p.z)
                    let nrm = hasNormals ? normals[vi] : fn
                    bnormals.append(nrm.x)
                    bnormals.append(nrm.y)
                    bnormals.append(nrm.z)
                }
                let base = UInt32(indices.count)
                indices.append(base)
                indices.append(base + 1)
                indices.append(base + 2)
            }
            return ViewportBody.directMesh(
                id: id, positions: positions, normals: bnormals, indices: indices, color: color)
        }

        var bodies: [ViewportBody] = []
        var legend: [(label: String, color: SIMD4<Float>)] = []
        for (zi, region) in regions.enumerated() where !region.triangleIndices.isEmpty {
            let color = ChartRenderer.categoricalColor(zi)
            bodies.append(
                buildBody(id: "\(bodyId)#zone\(zi)", tris: region.triangleIndices, color: color))
            legend.append((label: "zone#\(zi) (\(region.triangleIndices.count) tri)", color: color))
        }
        guard !bodies.isEmpty else { return "no zone triangles to render" }

        guard let renderer = RendererAccess.make() else {
            return RendererAccess.failureMessage()
        }
        var ro = OffscreenRenderOptions(
            width: options.width, height: options.height,
            displayMode: .shaded, backgroundColor: options.background.color
        )
        ro.cameraState = RenderPreviewTool.makeCameraState(options: options, bodies: bodies)

        do {
            try output.write { staged in
                let url = URL(fileURLWithPath: staged)
                _ = try renderer.renderToPNG(bodies: bodies, url: url, options: ro)
                try? ChartRenderer.overlayZoneLegend(on: url, entries: legend)
            }
        } catch {
            return error.localizedDescription
        }
        return nil
    }

    // MARK: - Helpers

    static func totalMeshArea(_ mesh: Mesh) -> Double {
        let verts = mesh.vertices
        let idx = mesh.indices
        var sum = 0.0
        var t = 0
        while t + 2 < idx.count {
            let a = verts[Int(idx[t])]
            let b = verts[Int(idx[t + 1])]
            let c = verts[Int(idx[t + 2])]
            sum += Double(simd_length(simd_cross(b - a, c - a)) * 0.5)
            t += 3
        }
        return sum
    }
}
