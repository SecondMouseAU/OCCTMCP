// HeatmapTools: visual deviation diagnostics (#63).
//
//  • signed_deviation_heatmap: per-triangle SIGNED distance from one body to a
//    reference, mapped through a diverging colormap and rendered as a shaded
//    surface. OffscreenRenderer only colours the *point* pass per-vertex and has
//    no per-triangle style pass, so a true coloured SURFACE is built as one
//    flat-coloured ViewportBody per signed-distance band, the band's triangles
//    grouped and tinted with the band colour. A colorbar legend is composited
//    onto the PNG so + (proud / red) and − (shy / blue) read at a glance.
//
//    SIGN (#72): against an OPEN, thin-walled reference (a raw scan / STL skin
//    whose outer skin and inner wall are a wall-thickness apart) the nearest
//    reference triangle is not always the surface a sample corresponds to. A
//    flank sitting 4.5mm inside a 2mm wall is only 2.5mm from the INNER surface,
//    so that surface wins on proximity and, its outward normal facing the
//    cavity, renders the flank confidently +2.5 proud/red when the truth is
//    −4.5 shy/blue. Nothing ties, so no coin-flip check catches it.
//    `signMode: .robust` (the default) gates the correspondence on normal
//    agreement: a reference triangle whose outward normal opposes the sampled
//    triangle's own is the far side of a wall and is rejected before the nearest
//    survivor wins, recovering both the magnitude and the side. Where no
//    compatible surface is in reach at all, or comparably-close compatible
//    candidates still disagree, the triangle renders GREY and is counted in
//    `ambiguousTriangles`/`ambiguousFraction` (and excluded from signedMin/Max/
//    Mean) rather than guessed. A mostly-grey render means the sign channel
//    isn't meaningful for this pair, trust the magnitude, or
//    `cross_section_compare`'s overlap-robust comparison. `signMode: .nearest`
//    restores the raw nearest-triangle sign.
//
//  • overlay_render: the reference mesh drawn semi-transparent over the opaque
//    candidate solid, so you can see in 3D exactly where the reconstruction
//    departs from the source. OffscreenRenderer's transparent pass kicks in for
//    any body whose effective opacity < 1.
//
// Both reuse RenderPreviewTool's camera framing helpers.

import Foundation
import OCCTSwift
import OCCTSwiftTools
import OCCTSwiftViewport
import simd

public enum HeatmapTools {

    // MARK: - signed_deviation_heatmap

    public struct HeatmapReport: Encodable {
        public let outputPath: String
        public let width: Int
        public let height: Int
        public let bands: Int
        /// Colormap saturation bound: |signed| ≥ clamp maps to full red/blue.
        public let clamp: Double
        public let triangles: Int
        /// Signed extremes / mean over the COLOURED (sign-reliable) triangles.
        /// nil when every triangle rendered grey, there's no signed statistic to
        /// report, and 0 would read as a dead-centre model.
        public let signedMin: Double?
        public let signedMax: Double?
        public let signedMean: Double?
        /// Triangles whose sign disagreed with a comparably-close candidate on
        /// the reference surface (#72), rendered grey, excluded from the
        /// red/blue bands.
        ///
        /// A high fraction means the reference is open/thin-walled and the
        /// SIGN channel (not the magnitude) isn't trustworthy here.
        public let ambiguousTriangles: Int
        public let ambiguousFraction: Double
        /// Which correspondence rule chose each triangle's reference triangle.
        public let signMode: String
        public let mimeType: String
    }

    @MainActor
    public static func signedDeviationHeatmap(
        fromBodyId: String,
        referenceBodyId: String,
        outputPath: String,
        deflection: Double? = nil,
        bands: Int = 11,
        clamp: Double? = nil,
        signMode: DeviationTools.SignMode = .robust,
        options: RenderPreviewTool.Options = .init(),
        store: ManifestStore = ManifestStore()
    ) async -> ToolText {
        let output: CallerOutput
        do {
            output = try CallerOutput(
                path: outputPath, tool: "signed_deviation_heatmap", argument: "outputPath",
                store: store)
        } catch {
            return .manifestFailure(error)
        }
        let fromShape: Shape
        let refShape: Shape
        do {
            fromShape = try IntrospectionTools.loadShape(bodyId: fromBodyId, store: store).shape
            refShape = try IntrospectionTools.loadShape(bodyId: referenceBodyId, store: store).shape
        } catch {
            return .init("signed_deviation_heatmap: \(error)", isError: true)
        }

        guard let defl = deflection ?? DeviationTools.defaultDeflection(for: fromShape) else {
            return .init(DeviationTools.noBoundingBoxMessage(fromBodyId), isError: true)
        }
        guard defl > 0 else { return .init("deflection must be positive.", isError: true) }

        guard let mesh = CrossSectionCompareTool.mesh(fromShape, deflection: defl) else {
            return .init("Failed to tessellate '\(fromBodyId)'.", isError: true)
        }
        guard let refTris = DeviationTools.TriMesh(shape: refShape, deflection: defl) else {
            return .init("Failed to tessellate '\(referenceBodyId)'.", isError: true)
        }

        let verts = mesh.vertices
        let normals = mesh.normals
        let idx = mesh.indices
        guard idx.count >= 3 else {
            return .init("Body '\(fromBodyId)' has no triangles to colour.", isError: true)
        }
        let hasNormals = normals.count == verts.count

        // Per-triangle signed distance, sampled at the centroid. Each centroid
        // carries its own triangle's outward normal (from the winding, matching
        // the convention TriMesh.faceNormal reads on the reference side) so
        // `.robust` can reject the far side of a thin wall as its counterpart,
        // otherwise a flank that sits inside an open reference's wall corresponds
        // to the inner surface and renders confidently proud when it's shy (#72).
        let triCount = idx.count / 3
        var centroids: [SIMD3<Double>] = []
        var triNormals: [SIMD3<Double>] = []
        centroids.reserveCapacity(triCount)
        triNormals.reserveCapacity(triCount)
        for t in 0..<triCount {
            let a = verts[Int(idx[t * 3])]
            let b = verts[Int(idx[t * 3 + 1])]
            let c = verts[Int(idx[t * 3 + 2])]
            let ctr = (a + b + c) / 3
            centroids.append(SIMD3<Double>(Double(ctr.x), Double(ctr.y), Double(ctr.z)))
            let n = simd_cross(b - a, c - a)
            let len = simd_length(n)
            triNormals.append(
                len > 1e-12
                    ? SIMD3<Double>(Double(n.x), Double(n.y), Double(n.z)) / Double(len)
                    : SIMD3<Double>(0, 0, 0))
        }
        let hits = DeviationTools.signedDistances(
            of: centroids, normals: triNormals, to: refTris, signMode: signMode)

        // Aggregate stats from sign-RELIABLE triangles only (#72): an open/thin-
        // walled reference's ambiguous-sign triangles are noise on signedMin/Max/
        // Mean too, not just on the render, since a flipped sign among otherwise-
        // uniform samples skews the mean and can masquerade as the extreme. All
        // grey ⇒ nil rather than 0, which would read as a dead-centre model.
        let reliable = hits.filter { !$0.ambiguous }.map { $0.signed }
        let signedMin = reliable.min()
        let signedMax = reliable.max()
        let signedMean = reliable.isEmpty ? nil : reliable.reduce(0, +) / Double(reliable.count)
        let ambiguousCount = hits.count - reliable.count
        let ambiguousFraction = hits.isEmpty ? 0 : Double(ambiguousCount) / Double(hits.count)

        // Colormap bound: explicit clamp, else robust p95 of |signed| over the
        // reliable samples, the ones that actually get a colour. Falls back to
        // every sample's magnitude when none are reliable, so an all-grey render
        // still gets a sane legend.
        let absSorted = (reliable.isEmpty ? hits.map { $0.nearest } : reliable.map { abs($0) })
            .sorted()
        let autoClamp = DeviationTools.percentile(absSorted, 0.95)
        let bound =
            (clamp ?? autoClamp) > 1e-12 ? (clamp ?? autoClamp) : max(1e-9, absSorted.last ?? 1)

        // Bucket triangles into bands across [-bound, +bound]; sign-ambiguous
        // triangles are set aside into their own grey group instead of being
        // coloured by a sign that's a coin flip.
        let nb = max(2, bands)
        var bandTris = [[Int]](repeating: [], count: nb)
        var ambiguousTris: [Int] = []
        for t in 0..<triCount {
            guard !hits[t].ambiguous else {
                ambiguousTris.append(t)
                continue
            }
            let norm = max(-1.0, min(1.0, hits[t].signed / bound))  // -1..1
            var b = Int((norm + 1) / 2 * Double(nb))  // 0..nb
            if b >= nb { b = nb - 1 }
            if b < 0 { b = 0 }
            bandTris[b].append(t)
        }

        // Build one flat-coloured direct-mesh ViewportBody per non-empty group
        // (OCCTSwiftViewport ≥1.1.23, #76): positions/bnormals are de-interleaved
        // arrays the renderer uploads as separate GPU buffers, no stride-6 zip
        // pass, no duplicate copy. Normals are used verbatim (no NormalSmoothing),
        // which is what a heatmap wants: the per-group normals are already correct.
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
                let fn: SIMD3<Float>
                if hasNormals {
                    fn = SIMD3<Float>(0, 0, 0)  // use per-vertex below
                } else {
                    // Reuse the winding normal already computed for the query
                    // above; it's the same cross product. Zero means degenerate,
                    // where the renderer still needs *some* direction.
                    let n = triNormals[t]
                    fn =
                        simd_length(n) > 1e-12
                        ? SIMD3<Float>(Float(n.x), Float(n.y), Float(n.z))
                        : SIMD3<Float>(0, 0, 1)
                }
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
        for b in 0..<nb where !bandTris[b].isEmpty {
            let bandCenter = (Double(b) + 0.5) / Double(nb) * 2 - 1  // -1..1
            bodies.append(
                buildBody(
                    id: "\(fromBodyId)#band\(b)", tris: bandTris[b],
                    color: ChartRenderer.divergingColor(bandCenter)))
        }
        if !ambiguousTris.isEmpty {
            let grey = SIMD4<Float>(0.55, 0.55, 0.55, 1)
            bodies.append(
                buildBody(id: "\(fromBodyId)#ambiguous", tris: ambiguousTris, color: grey))
        }
        guard !bodies.isEmpty else { return .init("No coloured surface produced.", isError: true) }

        guard let renderer = RendererAccess.make() else {
            return .init(RendererAccess.failureMessage(), isError: true)
        }
        var ro = OffscreenRenderOptions(
            width: options.width, height: options.height,
            displayMode: .shaded,  // edges off, bands read cleaner
            backgroundColor: options.background.color
        )
        ro.cameraState = RenderPreviewTool.makeCameraState(options: options, bodies: bodies)

        let barLabel = ambiguousTris.isEmpty ? "signed mm" : "signed mm  (grey = sign-ambiguous)"
        do {
            try output.write { staged in
                let url = URL(fileURLWithPath: staged)
                _ = try renderer.renderToPNG(bodies: bodies, url: url, options: ro)
                // Composite the colorbar legend onto the render.
                try? ChartRenderer.overlayColorbar(
                    on: url, minValue: -bound, maxValue: bound, label: barLabel)
            }
        } catch let error as ManifestError {
            return .manifestFailure(error)
        } catch let error as BodyFileError {
            return .manifestFailure(error)
        } catch {
            return .init("Render failed: \(error.localizedDescription)", isError: true)
        }

        return IntrospectionTools.encode(
            HeatmapReport(
                outputPath: outputPath, width: options.width, height: options.height,
                bands: nb, clamp: bound, triangles: triCount,
                signedMin: signedMin, signedMax: signedMax, signedMean: signedMean,
                ambiguousTriangles: ambiguousCount, ambiguousFraction: ambiguousFraction,
                signMode: signMode.rawValue, mimeType: "image/png"
            ))
    }

    // MARK: - overlay_render

    public struct OverlayReport: Encodable {
        public let outputPath: String
        public let width: Int
        public let height: Int
        public let solidBodyId: String
        public let meshBodyId: String
        public let transparency: Double
        public let mimeType: String
    }

    @MainActor
    public static func overlayRender(
        solidBodyId: String,
        meshBodyId: String,
        outputPath: String,
        transparency: Double = 0.5,
        options: RenderPreviewTool.Options = .init(),
        store: ManifestStore = ManifestStore()
    ) async -> ToolText {
        let output: CallerOutput
        do {
            output = try CallerOutput(
                path: outputPath, tool: "overlay_render", argument: "outputPath", store: store)
        } catch {
            return .manifestFailure(error)
        }
        let solidShape: Shape
        let meshShape: Shape
        do {
            solidShape = try IntrospectionTools.loadShape(bodyId: solidBodyId, store: store).shape
            meshShape = try IntrospectionTools.loadShape(bodyId: meshBodyId, store: store).shape
        } catch {
            return .init("overlay_render: \(error)", isError: true)
        }
        let alpha = Float(max(0.05, min(0.95, transparency)))

        // Opaque candidate solid (steel-grey), translucent reference mesh (amber).
        // Routed through the mesh-scale guard (#75): the reference is typically a
        // raw scan / STL skin whose one-face-per-facet structure would hang the
        // O(edges²) B-rep edge extraction.
        let solidVBopt = RenderPreviewTool.viewportBody(
            for: solidShape, id: solidBodyId, color: SIMD4(0.66, 0.69, 0.74, 1))
        let meshVBopt = RenderPreviewTool.viewportBody(
            for: meshShape, id: meshBodyId, color: SIMD4(0.95, 0.65, 0.20, alpha))
        guard var solidVB = solidVBopt, var meshVB = meshVBopt else {
            return .init("Failed to build renderable bodies.", isError: true)
        }
        // Force the reference body translucent on whichever material path is live.
        meshVB.color.w = alpha
        if var m = meshVB.material {
            m.opacity = alpha
            meshVB.material = m
        }
        solidVB.color.w = 1

        let bodies = [solidVB, meshVB]
        guard let renderer = RendererAccess.make() else {
            return .init(RendererAccess.failureMessage(), isError: true)
        }
        var ro = OffscreenRenderOptions(
            width: options.width, height: options.height,
            displayMode: options.displayMode,
            backgroundColor: options.background.color
        )
        ro.cameraState = RenderPreviewTool.makeCameraState(options: options, bodies: bodies)

        do {
            try output.write { staged in
                _ = try renderer.renderToPNG(
                    bodies: bodies, url: URL(fileURLWithPath: staged), options: ro)
            }
        } catch let error as ManifestError {
            return .manifestFailure(error)
        } catch let error as BodyFileError {
            return .manifestFailure(error)
        } catch {
            return .init("Render failed: \(error.localizedDescription)", isError: true)
        }
        return IntrospectionTools.encode(
            OverlayReport(
                outputPath: outputPath, width: options.width, height: options.height,
                solidBodyId: solidBodyId, meshBodyId: meshBodyId,
                transparency: Double(alpha), mimeType: "image/png"
            ))
    }
}
