// Tests for the signed / spatially-resolved deviation diagnostics:
// measure_deviation vector upgrade + per-section (#62), deviation_histogram
// (#62), cross_section_compare (#61), signed_deviation_heatmap / overlay_render
// (#63).
//
// Two fixtures (see helpers): concentric spheres for the 3D signed / histogram /
// render tests (the whole inner surface is a uniform 0.5 inside the outer solid,
// so signedMean is unambiguously ≈ −0.5), and coaxial cylinders for the 2D
// cross-section test (its circular profiles see only the uniformly-offset
// lateral face). In both the inner body sits INSIDE the outer, so every signed
// figure is negative — shy / under-build.

import Foundation
import Testing
import OCCTSwift
import ScriptHarness
import simd
@testable import OCCTMCPCore

@Suite("signed + spatial deviation (#61/#62/#63)")
struct SignedSpatialDeviationTests {

    func scene(_ bodies: [(id: String, shape: Shape)]) throws -> ManifestStore {
        let dir = NSTemporaryDirectory() + "occtmcp-sdev-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let descriptors = bodies.map { BodyDescriptor(id: $0.id, file: "\($0.id).brep", color: [1, 1, 1, 1]) }
        let manifest = ScriptManifest(version: 1, timestamp: Date(), description: "sdev", bodies: descriptors)
        let store = ManifestStore(path: "\(dir)/manifest.json")
        try store.write(manifest)
        for b in bodies {
            try Exporter.writeBREP(shape: b.shape, to: URL(fileURLWithPath: "\(dir)/\(b.id).brep"))
        }
        return store
    }

    func dirOf(_ store: ManifestStore) -> String { (store.path as NSString).deletingLastPathComponent }

    /// Coaxial cylinders (lateral face uniformly offset; caps near-coincident).
    /// Used by cross_section_compare, whose 2D circles see only the lateral face.
    func coaxialCylinders() throws -> ManifestStore {
        let inner = Shape.cylinder(radius: 5.0, height: 20)!
        let outer = Shape.cylinder(radius: 5.5, height: 20)!
        return try scene([("inner", inner), ("outer", outer)])
    }

    /// Concentric spheres — the ENTIRE inner surface is a uniform 0.5 inside the
    /// outer solid, so the signed mean is unambiguously ≈ −0.5 (no flat caps to
    /// dilute it). Used by the 3D signed / histogram / render tests.
    func concentricSpheres() throws -> ManifestStore {
        let inner = Shape.sphere(radius: 5.0)!
        let outer = Shape.sphere(radius: 5.5)!
        return try scene([("inner", inner), ("outer", outer)])
    }

    /// An OPEN half-cylinder shell (reference) + a solid cylinder (from). Slicing
    /// the shell perpendicular to Z yields an OPEN arc — a `MeshCrossSection`
    /// `openPath`, not a closed contour — the exact shape a raw scan / STL skin
    /// takes, and the case #66 dropped (referenceContours: 0 at every station).
    func openShellVsSolid() throws -> ManifestStore {
        let R = 5.0, H = 20.0, M = 24
        var verts: [SIMD3<Float>] = []
        var idx: [UInt32] = []
        for j in 0...M {
            let a = Double.pi * Double(j) / Double(M)     // half turn: 0…π (open)
            let x = Float(R * cos(a)), y = Float(R * sin(a))
            verts.append(SIMD3(x, y, 0))                  // bottom  (2j)
            verts.append(SIMD3(x, y, Float(H)))           // top     (2j+1)
        }
        for j in 0..<M {
            let b0 = UInt32(2 * j), t0 = UInt32(2 * j + 1)
            let b1 = UInt32(2 * (j + 1)), t1 = UInt32(2 * (j + 1) + 1)
            idx += [b0, b1, t1, b0, t1, t0]
        }
        guard let mesh = OCCTSwift.Mesh(vertices: verts, indices: idx),
              let shell = mesh.toShape() else {
            throw TestError.fixture("failed to build open half-cylinder shell")
        }
        let solid = Shape.cylinder(radius: 4.8, height: H)!   // z∈[0,H], overlaps fully
        return try scene([("from", solid), ("reference", shell)])
    }

    /// Two disconnected, near-parallel quads 0.1 apart, BOTH with outward (+z)
    /// face normals — an outer-skin-plus-inner-wall sandwich a small gap apart,
    /// the open thin-wall shape from #72. A point sitting in the gap is exactly
    /// equidistant to both patches, and the two candidate signs disagree (the
    /// upper patch reads it as shy, the lower as proud), so `signedQuery` must
    /// flag it `ambiguous` rather than pick a coin-flip winner.
    func thinWallSandwichReference() throws -> Shape {
        func quad(z: Float, xOffset: Float) -> ([SIMD3<Float>], [UInt32]) {
            let v: [SIMD3<Float>] = [
                SIMD3(-5 + xOffset, -5, z), SIMD3(5 + xOffset, -5, z),
                SIMD3(5 + xOffset, 5, z), SIMD3(-5 + xOffset, 5, z),
            ]
            return (v, [0, 1, 2, 0, 2, 3])   // CCW from +z ⇒ normal (0,0,1)
        }
        func patch(z: Float, xOffset: Float) throws -> Shape {
            let (v, i) = quad(z: z, xOffset: xOffset)
            guard let mesh = OCCTSwift.Mesh(vertices: v, indices: i), let shape = mesh.toShape() else {
                throw TestError.fixture("failed to build sandwich patch at z=\(z)")
            }
            return shape
        }
        let upper = try patch(z: 0.05, xOffset: 0)
        let lower = try patch(z: -0.05, xOffset: 0.5)   // offset so the two patches share no vertex
        guard let combined = Shape.compound([upper, lower]) else {
            throw TestError.fixture("failed to compound sandwich patches")
        }
        return combined
    }

    /// A flat 10×10 patch at height `z`, densely tessellated, facing +z (`faceUp`)
    /// or −z. Dense on purpose: a sample a few units off it then has ONLY this
    /// patch's vertices in its k-nearest neighbourhood, which is what forces the
    /// robust gate down its widened-search path — a 4-vertex quad would skip it.
    func gridPatch(z: Float, faceUp: Bool, n: Int = 12) throws -> Shape {
        var v: [SIMD3<Float>] = []
        for j in 0...n {
            for i in 0...n {
                v.append(SIMD3(-5 + 10 * Float(i) / Float(n),
                               -5 + 10 * Float(j) / Float(n), z))
            }
        }
        var idx: [UInt32] = []
        for j in 0..<n {
            for i in 0..<n {
                let a = UInt32(j * (n + 1) + i), b = a + 1
                let c = UInt32((j + 1) * (n + 1) + i), d = c + 1
                // CCW seen from +z ⇒ normal +z; reversed winding ⇒ −z.
                idx += faceUp ? [a, b, d, a, d, c] : [a, d, b, a, c, d]
            }
        }
        guard let mesh = OCCTSwift.Mesh(vertices: v, indices: idx),
              let shape = mesh.toShape() else {
            throw TestError.fixture("failed to build grid patch at z=\(z)")
        }
        return shape
    }

    /// A thin-walled OPEN reference whose two surfaces face OPPOSITE ways — the
    /// real shape of a scanned wall, and the case #72 reported. Outer skin at z=0
    /// faces +z (out of the part); inner wall at z=−2 faces −z (into the cavity
    /// below).
    func thinWallOppositeFacesReference() throws -> Shape {
        let outerSkin = try gridPatch(z: 0, faceUp: true)     // faces +z, out of the part
        let innerWall = try gridPatch(z: -2, faceUp: false)   // faces −z, into the cavity
        guard let combined = Shape.compound([outerSkin, innerWall]) else {
            throw TestError.fixture("failed to compound thin wall")
        }
        return combined
    }

    /// One HUGE flat triangle (a stand-in for a coarsely tessellated planar
    /// solid face, #116) plus a DENSE cluster of tiny triangles far off to
    /// one side. Both lie in z=0. A query point above the big triangle's
    /// interior, far from all three of ITS vertices and far from the dense
    /// cluster too, is the exact shape of the reported bug: a k-nearest-
    /// VERTEX search would have the dense cluster's many nearby vertices
    /// saturate its candidate set (if the cluster happened to be closer in
    /// vertex-space) while the true nearest SURFACE is the big triangle.
    /// Here the cluster is placed far from the query so it plays no role at
    /// all in the correct answer; this fixture exists to prove the ENGINE
    /// (TriMesh -> signedQuery, not just the standalone TriBVH unit) finds
    /// the big triangle through a real OCCT Shape/mesh round-trip, where a
    /// flat facet always re-tessellates to itself regardless of deflection.
    func bigSparseTriangleWithDistractorCluster() throws -> Shape {
        var v: [SIMD3<Float>] = [
            SIMD3(-1000, -1000, 0), SIMD3(1000, -1000, 0), SIMD3(0, 1000, 0),
        ]
        var idx: [UInt32] = [0, 1, 2]
        for i in 0..<200 {
            let cx = Float(500.0 + Double(i) * 0.01)
            let cy: Float = -900
            let base = UInt32(v.count)
            v.append(SIMD3(cx, cy, 0))
            v.append(SIMD3(cx + 0.005, cy, 0))
            v.append(SIMD3(cx, cy + 0.005, 0))
            idx += [base, base + 1, base + 2]
        }
        guard let mesh = OCCTSwift.Mesh(vertices: v, indices: idx),
              let shape = mesh.toShape() else {
            throw TestError.fixture("failed to build big-sparse-triangle fixture")
        }
        return shape
    }

    enum TestError: Error { case fixture(String) }

    // ── decode mirrors ──────────────────────────────────────────────────

    struct DevReport: Decodable {
        struct Dir: Decodable {
            let max, rms, mean, p95: Double
            let signedMean, signedMin, signedMax: Double?
            let worstPoint: [Double]; let samples: Int
            let signedSamples, ambiguousSamples: Int; let ambiguousFraction: Double
        }
        struct Section: Decodable { let offset, signedMean, rms: Double; let samples: Int }
        let fromToTo: Dir; let toToFrom: Dir; let symmetricHausdorff: Double
        let signMode: String
        let sections: [Section]?
    }

    struct HistReport: Decodable {
        struct Bucket: Decodable { let lo, hi: Double; let count: Int }
        let mean, std, median, signedMin, signedMax: Double?
        let p95, maxAbs: Double
        let withinTolerance: Double?; let buckets: [Bucket]; let samples: Int
    }

    struct CompareReport: Decodable {
        struct Section: Decodable {
            let station: Int; let offset, axisCoord, fromArea, referenceArea, areaRatio: Double
            let centroidOffset, signedMean, rms, maxAbs, shapeL2: Double
            let fromContours, referenceContours, fromOpenPaths, referenceOpenPaths: Int
            let registrationSmell, openProfile: Bool
        }
        let meanSignedAcrossSections, maxAbsSignedSection, worstAxisCoord: Double
        let referenceMode: String
        let overlap: [Double]; let warnings: [String]
        let sections: [Section]
    }

    struct HeatReport: Decodable {
        let outputPath: String; let bands, triangles: Int
        let clamp, signedMin, signedMax, signedMean: Double
    }

    // ── #62: measure_deviation vector + per-section ──────────────────────

    @Test("measure_deviation reports a negative signedMean + per-section array")
    func signedAndSections() async throws {
        let store = try concentricSpheres()
        defer { try? FileManager.default.removeItem(atPath: dirOf(store)) }

        let result = await DeviationTools.measureDeviation(
            fromBodyId: "inner", toBodyId: "outer", deflection: 0.05,
            sectionAxis: SIMD3(0, 0, 1), sectionCount: 5, store: store)
        #expect(!result.isError, "unexpected error: \(result.text)")
        let r = try JSONDecoder().decode(DevReport.self, from: Data(result.text.utf8))

        // Inner surface is inside the outer solid ⇒ systematically shy. A
        // watertight reference must yield the signed figures, never nil.
        let signedMean = try #require(r.fromToTo.signedMean)
        let signedMin = try #require(r.fromToTo.signedMin)
        // The true offset is 0.5; the tessellated inner sphere sits a little inside its own
        // surface, so the measured mean is -0.4775, the extremes -0.4978 / -0.4645 and p95 0.4924.
        // The bands are about +-0.01 around those, narrow enough to fail a 5% scale error. The
        // fixture is deterministic for a pinned OCCTSwift; re-measure after a kernel bump.
        let signedMax = try #require(r.fromToTo.signedMax)
        #expect(signedMean > -0.49 && signedMean < -0.465, "signedMean \(signedMean)")
        #expect(signedMin > -0.505 && signedMin < -0.49, "signedMin \(signedMin)")
        #expect(signedMax > -0.475 && signedMax < -0.455, "every sample is shy, so signedMax stays negative: \(signedMax)")
        #expect(signedMin <= signedMean && signedMean <= signedMax)
        #expect(r.fromToTo.p95 > 0.485 && r.fromToTo.p95 < 0.4975, "p95 \(r.fromToTo.p95)")
        #expect(r.fromToTo.samples > 100)
        #expect(r.fromToTo.signedSamples == r.fromToTo.samples)
        #expect(r.fromToTo.ambiguousSamples == 0)

        // Per-section sweep: exactly the 5 requested stations, each consistently shy by about
        // 0.5, at the centres of 5 equal bins over the sphere's 10 mm extent. `offset` is
        // measured from the body's minimum along the sweep axis (DeviationTools documents it),
        // so the centres are 1, 3, 5, 7, 9 and not a centred -4 ... 4.
        let sections = try #require(r.sections)
        #expect(sections.count == 5)
        for (i, section) in sections.enumerated() {
            #expect(section.signedMean > -0.495 && section.signedMean < -0.46,
                    "section \(i) signedMean \(section.signedMean)")
            #expect(abs(section.offset - (1.0 + 2.0 * Double(i))) < 0.2,
                    "section \(i) offset \(section.offset)")
            #expect(section.samples > 0)
            #expect(section.rms >= abs(section.signedMean) - 1e-9)
        }
    }

    @Test("measure_deviation omits sections when no axis given")
    func noSections() async throws {
        let store = try coaxialCylinders()
        defer { try? FileManager.default.removeItem(atPath: dirOf(store)) }
        let result = await DeviationTools.measureDeviation(
            fromBodyId: "inner", toBodyId: "outer", deflection: 0.1, store: store)
        #expect(!result.isError, "unexpected error: \(result.text)")
        let r = try JSONDecoder().decode(DevReport.self, from: Data(result.text.utf8))
        #expect(r.sections == nil)
        // Positive controls: the report is otherwise populated, so a nil sections array means
        // "not requested" and not "the whole report is empty". The outer cylinder is 0.5 mm
        // wider all round, so the outer-to-inner direction measures exactly that.
        #expect(r.fromToTo.samples > 0)
        #expect(r.toToFrom.samples > 0)
        #expect(abs(r.toToFrom.mean - 0.5) < 0.01, "toToFrom.mean \(r.toToFrom.mean)")
        #expect(abs(r.symmetricHausdorff - 0.5) < 0.01, "symmetricHausdorff \(r.symmetricHausdorff)")
        #expect(r.signMode == "robust")
    }

    // ── #62: deviation_histogram ─────────────────────────────────────────

    @Test("deviation_histogram: negative mean + within-tolerance + buckets")
    func histogram() async throws {
        let store = try concentricSpheres()
        defer { try? FileManager.default.removeItem(atPath: dirOf(store)) }

        let png = dirOf(store) + "/hist.png"
        let result = await DeviationHistogramTool.deviationHistogram(
            fromBodyId: "inner", referenceBodyId: "outer", deflection: 0.05,
            tolerance: 1.0, outputPath: png, store: store)
        #expect(!result.isError, "unexpected error: \(result.text)")
        let r = try JSONDecoder().decode(HistReport.self, from: Data(result.text.utf8))

        let mean = try #require(r.mean)
        let signedMin = try #require(r.signedMin)
        // Same spheres and deflection as signedAndSections: measured mean -0.4775, min -0.4978.
        #expect(mean < -0.465 && mean > -0.49, "mean \(mean)")
        #expect(signedMin < -0.49 && signedMin > -0.505, "signedMin \(signedMin)")
        #expect(r.buckets.count > 1)
        #expect(r.samples > 100)
        #expect(r.buckets.reduce(0) { $0 + $1.count } == r.samples, "every sample lands in a bucket")
        // Every |dev| ≈ 0.5 ≤ 1.0 ⇒ all within tolerance.
        let within = try #require(r.withinTolerance)
        #expect(within > 0.99)
        #expect(FileManager.default.fileExists(atPath: png))
    }

    // ── #61: cross_section_compare ───────────────────────────────────────

    @Test("cross_section_compare: area ratio + shy signedMean + matching shape")
    func crossSection() async throws {
        let store = try coaxialCylinders()
        defer { try? FileManager.default.removeItem(atPath: dirOf(store)) }

        let result = await CrossSectionCompareTool.crossSectionCompare(
            fromBodyId: "inner", referenceBodyId: "outer", axis: SIMD3(0, 0, 1),
            stations: 6, deflection: 0.05, store: store)
        #expect(!result.isError, "unexpected error: \(result.text)")
        let r = try JSONDecoder().decode(CompareReport.self, from: Data(result.text.utf8))

        let valid = r.sections.filter { $0.fromArea > 0 }
        #expect(!valid.isEmpty)
        for s in valid {
            #expect(s.areaRatio > 0.7 && s.areaRatio < 0.95)   // (5/5.5)^2 ≈ 0.826
            #expect(s.signedMean < -0.2)                        // inner shy vs outer
            #expect(s.shapeL2 < 0.1)                            // same circular shape
        }
        #expect(r.meanSignedAcrossSections < -0.2)
        // #70: default is the outer-envelope basis; stations carry a world axisCoord.
        #expect(r.referenceMode == "envelope")
        let coords = r.sections.map { $0.axisCoord }
        #expect(zip(coords, coords.dropFirst()).allSatisfy { $0 < $1 })   // increasing along Z
        // axisCoord is the WORLD z — cylinders span z∈[0,20], so it lands inside that
        // (NOT the overlap-relative `offset`). This is the #70 localisation fix.
        #expect(coords.allSatisfy { $0 > 0 && $0 < 20 })
    }

    // ── #70: outer-envelope excludes inner structure; open-profile shapeL2 ──

    @Test("outer-envelope drops inner window-return paths; shapeL2 defined for open")
    func outerEnvelope() {
        func arc(_ rx: Double, _ ry: Double, from a0: Double, to a1: Double, _ n: Int) -> [SIMD2<Double>] {
            (0...n).map { let a = a0 + (a1 - a0) * Double($0) / Double(n); return SIMD2(rx * cos(a), ry * sin(a)) }
        }
        func circle(_ r: Double, _ n: Int) -> [SIMD2<Double>] { arc(r, r, from: 0, to: 2 * .pi - (2 * .pi / Double(n)), n) }

        // Reference = outer skin r=5 PLUS an inner window-return ring r=2.
        let ref = circle(5, 160) + circle(2, 160)

        // Candidate matches the OUTER envelope: the inner ring must not pollute.
        let ok = ProfileMath.envelopeDeviation(candidate: circle(5, 160), reference: ref)
        #expect(abs(ok.signedMean) < 0.15)
        #expect(ok.rms < 0.15)
        #expect(ok.shapeL2 < 0.03)

        // A uniformly smaller candidate reads shy (≈ −1) — sign is meaningful.
        let shy = ProfileMath.envelopeDeviation(candidate: circle(4, 160), reference: ref)
        #expect(shy.signedMean < -0.8 && shy.signedMean > -1.2)

        // OPEN profiles (half arcs): shapeL2 is DEFINED (not forced 0) — same shape ≈ 0,
        // a squashed shape clearly > 0.
        let openRef = arc(5, 5, from: 0, to: .pi, 80)
        let same = ProfileMath.envelopeDeviation(candidate: arc(5, 5, from: 0, to: .pi, 80), reference: openRef)
        #expect(same.shapeL2 < 0.05)
        let squashed = ProfileMath.envelopeDeviation(candidate: arc(6, 2, from: 0, to: .pi, 80), reference: openRef)
        #expect(squashed.shapeL2 > 0.05)
    }

    // ── #123: outer-envelope rms/maxAbs must not pick up a bore/inner loop ──

    /// A tube (outer cylinder minus a coaxial bore), an axisymmetric annulus
    /// at every Z station: the shape family #123 reported the bug against (a
    /// wheel's hub bore running through its rim/hub profile). `rotationDegrees`
    /// rotates the WHOLE shape about its own axis before meshing: an
    /// axisymmetric annulus is invariant under that rotation (truly identical
    /// geometry), but it shifts the mesher's angular starting parameter, which
    /// is what actually shifts the two bodies' tessellated points out of phase
    /// with each other, the sparse-tessellation condition #123's bug needed.
    func boredTube(rotationDegrees: Double) throws -> Shape {
        let outerRadius = 7.5, boreRadius = 1.5, height = 20.0
        guard let outer = Shape.cylinder(radius: outerRadius, height: height),
              let bore = Shape.cylinder(radius: boreRadius, height: height),
              let tube = outer.subtracting(bore) else {
            throw TestError.fixture("failed to build bored tube")
        }
        guard rotationDegrees != 0 else { return tube }
        guard let rotated = tube.rotated(axis: SIMD3(0, 0, 1), angle: rotationDegrees * .pi / 180) else {
            throw TestError.fixture("failed to rotate bored tube")
        }
        return rotated
    }

    @Test("cross_section_compare: outer-envelope rms/maxAbs ignore the bore loop (#123)")
    func outerEnvelopeIgnoresBore() async throws {
        // Coarse deflection (sparse tessellation) plus a rotated-but-geometrically-
        // identical reference is exactly the condition #123 reported: before the
        // fix, rms/maxAbs read close to the bore-to-OD radius gap (~6mm here)
        // at stations where a sparse bin fell to the bore instead of the true
        // outer boundary, regardless of the (here, zero) real deviation.
        let store = try scene([
            ("from", try boredTube(rotationDegrees: 0)),
            ("reference", try boredTube(rotationDegrees: 3)),
        ])
        defer { try? FileManager.default.removeItem(atPath: dirOf(store)) }

        let result = await CrossSectionCompareTool.crossSectionCompare(
            fromBodyId: "from", referenceBodyId: "reference", axis: SIMD3(0, 0, 1),
            stations: 8, deflection: 0.4, store: store)
        #expect(!result.isError, "unexpected error: \(result.text)")
        let r = try JSONDecoder().decode(CompareReport.self, from: Data(result.text.utf8))

        let valid = r.sections.filter { $0.fromArea > 0 && $0.referenceArea > 0 }
        #expect(valid.count >= 4, "too few comparable stations to be a meaningful check")
        for s in valid {
            // The bore-to-OD gap is 6mm; the bore-to-nothing-else-in-this-fixture
            // gap has no smaller alternative, so a surviving bug reads close to
            // that. True deviation between a shape and its own rotation is ~0,
            // bound well below the bug's signature (not at true-zero) to leave
            // room for ordinary meshing/binning noise.
            #expect(s.maxAbs < 1.0, "station \(s.station): maxAbs=\(s.maxAbs), bore loop leaking into the envelope?")
            #expect(s.rms < 0.3, "station \(s.station): rms=\(s.rms), bore loop leaking into the envelope?")
        }
    }

    // ── #66: open-shell reference must not read as un-sliced ──────────────

    @Test("cross_section_compare: open reference shell still produces sections")
    func openShellReference() async throws {
        let store = try openShellVsSolid()
        defer { try? FileManager.default.removeItem(atPath: dirOf(store)) }

        let result = await CrossSectionCompareTool.crossSectionCompare(
            fromBodyId: "from", referenceBodyId: "reference", axis: SIMD3(0, 0, 1),
            stations: 8, deflection: 0.2, store: store)
        #expect(!result.isError, "unexpected error: \(result.text)")
        let r = try JSONDecoder().decode(CompareReport.self, from: Data(result.text.utf8))

        // The bodies overlap fully along Z, so the stations span a real range.
        #expect(r.overlap.count == 2)
        #expect(r.overlap[1] - r.overlap[0] > 10)

        // The reference is an OPEN shell: its sections are open arcs, not closed
        // contours. Before #66 these were dropped → referenceContours: 0 and no
        // numeric comparison. Now the open paths drive the comparison.
        let openSections = r.sections.filter { $0.referenceOpenPaths >= 1 }
        #expect(!openSections.isEmpty, "no station picked up the open reference arc")
        // At least one interior station must yield a real, open-profile comparison.
        #expect(openSections.contains { $0.referenceContours == 0 && $0.openProfile && $0.rms > 0 })
    }

    // ── #63: heatmap + overlay (render; skip if no Metal device) ──────────

    @MainActor
    @Test("signed_deviation_heatmap renders a PNG", .enabled(if: metalDeviceAvailable, "needs a Metal device"))
    func heatmap() async throws {
        let store = try concentricSpheres()
        defer { try? FileManager.default.removeItem(atPath: dirOf(store)) }
        let png = dirOf(store) + "/heat.png"
        let result = await HeatmapTools.signedDeviationHeatmap(
            fromBodyId: "inner", referenceBodyId: "outer", outputPath: png,
            deflection: 0.2, store: store)
        #expect(!result.isError, "unexpected error: \(result.text)")
        let r = try JSONDecoder().decode(HeatReport.self, from: Data(result.text.utf8))
        #expect(r.triangles > 100)
        #expect(r.bands == 11, "the default band count")
        // Every sample is about 0.5 shy (measured: min -0.498, max -0.399, mean -0.488).
        #expect(r.signedMin > -0.505 && r.signedMin < -0.48, "signedMin \(r.signedMin)")
        #expect(r.signedMax < -0.3, "no triangle is proud, got signedMax \(r.signedMax)")
        #expect(r.signedMean > -0.5 && r.signedMean < -0.46, "signedMean \(r.signedMean)")
        // The auto colormap bound is the p95 of |signed|, so it sits just under the 0.5 offset.
        #expect(r.clamp > 0.45 && r.clamp < 0.5, "clamp \(r.clamp)")
        try expectPNG(atPath: png)

        // Explicit arguments are echoed, not replaced by the defaults.
        let explicit = await HeatmapTools.signedDeviationHeatmap(
            fromBodyId: "inner", referenceBodyId: "outer", outputPath: dirOf(store) + "/heat5.png",
            deflection: 0.2, bands: 5, clamp: 0.3, store: store)
        #expect(!explicit.isError, "unexpected error: \(explicit.text)")
        let e = try JSONDecoder().decode(HeatReport.self, from: Data(explicit.text.utf8))
        #expect(e.bands == 5)
        #expect(e.clamp == 0.3)
    }

    @MainActor
    @Test("overlay_render renders a PNG", .enabled(if: metalDeviceAvailable, "needs a Metal device"))
    func overlay() async throws {
        let store = try concentricSpheres()
        defer { try? FileManager.default.removeItem(atPath: dirOf(store)) }
        let png = dirOf(store) + "/overlay.png"
        let result = await HeatmapTools.overlayRender(
            solidBodyId: "inner", meshBodyId: "outer", outputPath: png,
            transparency: 0.4, store: store)
        #expect(!result.isError, "unexpected error: \(result.text)")
        try expectPNG(atPath: png)
    }

    // ── #72: sign ambiguity against an open thin-wall reference ─────────

    @Test("signedQuery flags sign-ambiguous samples between two close near-parallel patches")
    func signAmbiguityFlagged() throws {
        let refShape = try thinWallSandwichReference()
        let refTris = try #require(DeviationTools.TriMesh(shape: refShape, deflection: 0.05))

        // Equidistant (0.05) to both patches; the upper patch's normal reads it
        // shy (−), the lower patch's reads it proud (+) — a coin-flip winner.
        let hit = try #require(DeviationTools.signedQuery(
            SIMD3(0, 0, 0), target: refTris, k: 6))
        #expect(hit.ambiguous)
        #expect(abs(abs(hit.signed) - 0.05) < 0.01)

        // Far below both patches, only the lower one is in reach ⇒ unambiguous.
        let clear = try #require(DeviationTools.signedQuery(
            SIMD3(0, 0, -5), target: refTris, k: 6))
        #expect(!clear.ambiguous)
    }

    @Test("robust sign rejects an open thin wall's far surface as the counterpart")
    func robustSignRejectsFarWall() throws {
        let refShape = try thinWallOppositeFacesReference()
        let refTris = try #require(DeviationTools.TriMesh(shape: refShape, deflection: 0.5))

        // Fixture premise: the reference really does carry two opposite-facing
        // surfaces. The whole gate rests on that winding surviving the mesh.
        let up = refTris.triangles.indices.filter { refTris.faceNormal($0).z > 0.9 }
        let down = refTris.triangles.indices.filter { refTris.faceNormal($0).z < -0.9 }
        #expect(!up.isEmpty, "fixture lost its +z outer skin")
        #expect(!down.isEmpty, "fixture lost its −z inner wall")

        // A candidate flank 4.5 SHY of the outer skin it corresponds to, its own
        // surface facing +z — the kiha40 geometry from #72, scaled.
        let p = SIMD3<Double>(0, 0, -4.5)
        let n = SIMD3<Double>(0, 0, 1)

        let naive = try #require(DeviationTools.signedQuery(
            p, target: refTris, k: 6, signMode: .nearest))
        // The bug, reproduced: the inner wall is nearer (2.5 vs 4.5) and faces the
        // cavity, so a shy flank reads PROUD — wrong side, wrong magnitude.
        #expect(abs(naive.signed - 2.5) < 0.01, "expected the #72 artifact, got \(naive.signed)")
        // And nothing ties at 15%, so the coin-flip guard never fires. A confident
        // wrong answer is exactly what cost a dispatch cycle.
        #expect(!naive.ambiguous, "the artifact is unflagged — that's what makes it dangerous")

        let robust = try #require(DeviationTools.signedQuery(
            p, normal: n, target: refTris, k: 6, signMode: .robust))
        // The fix: the inner wall's normal opposes the sample's, so it can't claim
        // the correspondence — the outer skin does, at the true 4.5 shy.
        #expect(abs(robust.signed + 4.5) < 0.01, "expected true −4.5 shy, got \(robust.signed)")
        #expect(!robust.ambiguous)

        // The gate steers the SIGN channel only. `nearest` is the closest surface
        // full stop — the inner wall, 2.5 away — in both modes, so the unsigned
        // figures built on it (max / rms / p95 / symmetricHausdorff) keep meaning
        // exactly what they meant before the gate existed.
        #expect(abs(robust.nearest - 2.5) < 0.01, "robust must not move `nearest`, got \(robust.nearest)")
        #expect(abs(naive.nearest - robust.nearest) < 1e-9, "`nearest` must not depend on signMode")
    }

    @Test("every tool on the signed engine exposes signMode, and it defaults to robust")
    func signModeIsWiredIntoTheToolSurface() throws {
        // The three tools share DeviationTools' engine, so they must share the
        // knob — and an LLM only sees the ones the schema advertises.
        for name in ["measure_deviation", "deviation_histogram", "signed_deviation_heatmap"] {
            let tool = try #require(catalogTools().first { $0.name == name },
                                    "\(name) missing from the catalog")
            let props = try #require(tool.inputSchema.objectValue?["properties"]?.objectValue)
            let signMode = try #require(props["signMode"]?.objectValue,
                                        "\(name) must expose signMode")
            let options = try #require(signMode["enum"]?.arrayValue).compactMap(\.stringValue)
            #expect(options.sorted() == ["nearest", "robust"])
        }
        // Absent or unrecognised: the mode that can't silently invert a sign.
        #expect(try parseSignMode(nil) == .robust)
        #expect(try parseSignMode(.string("robust")) == .robust)
        #expect(try parseSignMode(.string("nearest")) == .nearest)
        #expect(try parseSignMode(.string("Nearest")) == .robust)
        // A value that is not a string is refused (SecondMouseAU/OCCTMCP#346).
        #expect(throws: DrawingReadTools.ArgumentError.self) { try parseSignMode(.int(3)) }
    }

    @Test("robust sign flags ambiguous rather than guess when no counterpart exists")
    func robustSignAmbiguousWithoutCounterpart() throws {
        // Both sandwich patches face +z, so a sample whose own surface faces −z
        // has no counterpart anywhere in this reference — the miniature of a
        // reference whose winding is inverted relative to the sampled body. The
        // side is unknowable; say so rather than pick one.
        let refShape = try thinWallSandwichReference()
        let refTris = try #require(DeviationTools.TriMesh(shape: refShape, deflection: 0.05))
        let hit = try #require(DeviationTools.signedQuery(
            SIMD3(0, 0, -5), normal: SIMD3(0, 0, -1), target: refTris,
            k: 6, signMode: .robust))
        #expect(hit.ambiguous)
        // The magnitude is still the honest nearest-surface distance (lower patch
        // at z=−0.05) — only the sign channel is withheld.
        #expect(abs(hit.nearest - 4.95) < 0.01)
    }

    @Test("no trustworthy sign anywhere reports nil signed stats, not a centred zero")
    func allAmbiguousYieldsNilSignedStats() async throws {
        // Every reference face points +z while every candidate face points −z:
        // nothing corresponds to anything, the miniature of an inverted-winding
        // reference. A zeroed signedMean here would read as a perfectly centred
        // model, so the figures must come back absent instead.
        let reference = try gridPatch(z: 0, faceUp: true)
        let candidate = try gridPatch(z: -3, faceUp: false)
        let store = try scene([("from", candidate), ("reference", reference)])
        defer { try? FileManager.default.removeItem(atPath: dirOf(store)) }

        let result = await DeviationTools.measureDeviation(
            fromBodyId: "from", toBodyId: "reference", deflection: 0.5, store: store)
        #expect(!result.isError, "unexpected error: \(result.text)")
        let r = try JSONDecoder().decode(DevReport.self, from: Data(result.text.utf8))
        #expect(r.fromToTo.ambiguousFraction == 1.0)
        #expect(r.fromToTo.signedSamples == 0)
        #expect(r.fromToTo.signedMean == nil, "got \(String(describing: r.fromToTo.signedMean))")
        #expect(r.fromToTo.signedMin == nil)
        #expect(r.fromToTo.signedMax == nil)
        // The invariant the report's own field docs promise.
        #expect(r.fromToTo.signedSamples + r.fromToTo.ambiguousSamples == r.fromToTo.samples)
        // Magnitudes are unaffected — the candidate really is 3 away.
        #expect(abs(r.fromToTo.mean - 3.0) < 0.05, "got \(r.fromToTo.mean)")
    }

    @Test("measure_deviation reads a shy skin as shy against an open thin-wall reference")
    func measureDeviationSignedMeanAgainstThinWall() async throws {
        // End-to-end over the shared engine, the reported case in miniature: a
        // candidate skin that should sit ON the reference's outer skin but is 4.5
        // shy of it, parked below the wall's inner surface. Every one of its
        // samples corresponds to the outer skin, so signedMean must read ≈ −4.5.
        // Under nearest-triangle the inner wall claims all of them and it comes
        // back ≈ +2.5 — a confident proud reading of a shy part.
        let wall = try thinWallOppositeFacesReference()
        let candidate = try gridPatch(z: -4.5, faceUp: true)
        let store = try scene([("from", candidate), ("reference", wall)])
        defer { try? FileManager.default.removeItem(atPath: dirOf(store)) }

        let robust = await DeviationTools.measureDeviation(
            fromBodyId: "from", toBodyId: "reference", deflection: 0.5,
            signMode: .robust, store: store)
        #expect(!robust.isError, "unexpected error: \(robust.text)")
        let rr = try JSONDecoder().decode(DevReport.self, from: Data(robust.text.utf8))
        #expect(rr.signMode == "robust")
        let robustMean = try #require(rr.fromToTo.signedMean)
        #expect(abs(robustMean + 4.5) < 0.05, "shy skin must read ≈ −4.5 shy, got \(robustMean)")
        // Reverse direction: the wall's inner surface has no counterpart on a
        // one-sided candidate, so those samples withhold their sign instead of
        // padding the mean — roughly half the reference is inner wall.
        #expect(rr.toToFrom.ambiguousSamples > 0)
        #expect(rr.toToFrom.signedSamples + rr.toToFrom.ambiguousSamples == rr.toToFrom.samples)

        let naive = await DeviationTools.measureDeviation(
            fromBodyId: "from", toBodyId: "reference", deflection: 0.5,
            signMode: .nearest, store: store)
        let nr = try JSONDecoder().decode(DevReport.self, from: Data(naive.text.utf8))
        let naiveMean = try #require(nr.fromToTo.signedMean)
        #expect(naiveMean > 0, "expected the #72 artifact under .nearest, got \(naiveMean)")
        // The unsigned channel is the same measurement in both modes: the nearest
        // reference surface is the inner wall, 2.5 away, whichever mode ran.
        #expect(abs(rr.fromToTo.mean - nr.fromToTo.mean) < 1e-9,
                "signMode must not move the unsigned figures")
        #expect(abs(rr.fromToTo.mean - 2.5) < 0.05, "got \(rr.fromToTo.mean)")
    }

    // ── #116: exact nearest-triangle search (not a k-nearest-vertex approximation) ──

    @Test("signedQuery finds a large sparse triangle's interior through a real Shape/TriMesh round-trip")
    func signedQueryFindsLargeSparseTriangle() throws {
        let refShape = try bigSparseTriangleWithDistractorCluster()
        // A flat facet always re-tessellates to itself regardless of deflection,
        // so this preserves the fixture's exact big-triangle-plus-cluster shape.
        let refTris = try #require(DeviationTools.TriMesh(shape: refShape, deflection: 1.0))

        // Directly above the big triangle's interior: ~1000+ units from any of
        // its own 3 vertices, and ~1000+ units from the distractor cluster too.
        // Before #116 a k-nearest-VERTEX search would never gather the big
        // triangle as a candidate at all (none of its vertices are anywhere
        // near this query), so the reported `nearest` would come from whatever
        // unrelated geometry happened to have closer VERTICES, wildly
        // overstating the true distance. The true nearest surface is the big
        // triangle's own interior, exactly `50` below the query.
        let query = SIMD3<Double>(0, -300, 50)
        let hit = try #require(DeviationTools.signedQuery(query, target: refTris, k: 6, signMode: .nearest))
        #expect(abs(hit.nearest - 50) < 1e-6, "expected the exact perpendicular distance to the big triangle, got \(hit.nearest)")
    }
}
