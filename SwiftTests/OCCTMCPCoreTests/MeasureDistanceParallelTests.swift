// MeasureDistanceParallelTests (SecondMouseAU/OCCTMCP#297): `measure_distance` answered
// `isParallel: false` for every pair, because the field was a literal. It is now computed for
// two planar faces (normals parallel or antiparallel within `parallelToleranceRadians`) and
// absent for anything else, where parallelism is not defined.

import Foundation
@testable import OCCTMCPCore
import OCCTSwift
import ScriptHarness
import Testing
import simd

@Suite("measure_distance isParallel (SecondMouseAU/OCCTMCP#297)")
struct MeasureDistanceParallelTests {

    enum Failure: Error { case noFace(String) }

    func scene(_ bodies: [(id: String, shape: Shape)]) throws -> ManifestStore {
        let dir = NSTemporaryDirectory() + "occtmcp-parallel-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let descriptors = bodies.map {
            BodyDescriptor(id: $0.id, file: "\($0.id).brep", color: [1, 1, 1, 1])
        }
        let store = ManifestStore(path: "\(dir)/manifest.json")
        try store.write(
            ScriptManifest(version: 1, timestamp: Date(), description: "t", bodies: descriptors))
        for b in bodies {
            try Exporter.writeBREP(shape: b.shape, to: URL(fileURLWithPath: "\(dir)/\(b.id).brep"))
        }
        return store
    }

    /// The `face[N]` label of the face of `shape` whose normal points along `direction`.
    ///
    /// The fixture is checked, not trusted: a face that does not point that way within 1e-6
    /// is a failure, so a test cannot go on measuring two faces it did not mean.
    func faceLabel(_ shape: Shape, facing direction: SIMD3<Double>) throws -> String {
        let want = direction / simd_length(direction)
        let faces = shape.faces()
        let scored = faces.compactMap { face -> (index: Int, dot: Double)? in
            guard let n = face.normal else { return nil }
            return (face.index, simd_dot(n / simd_length(n), want))
        }
        let best = try #require(scored.max { $0.dot < $1.dot })
        guard best.dot > 1 - 1e-6 else {
            throw Failure.noFace("no face of \(faces.count) points along \(direction)")
        }
        return "face[\(best.index)]"
    }

    func report(_ result: ToolText) throws -> [String: Any] {
        #expect(!result.isError, "\(result.text)")
        return try #require(
            try JSONSerialization.jsonObject(with: Data(result.text.utf8)) as? [String: Any])
    }

    func measure(
        _ store: ManifestStore, from: String, to: String, fromBody: String, toBody: String? = nil,
        computeContacts: Bool
    ) async throws -> [String: Any] {
        try report(
            await IntrospectionTools.measureDistance(
                fromBodyId: fromBody, toBodyId: toBody, from: from, to: to,
                computeContacts: computeContacts, store: store))
    }

    /// Whether the report names `isParallel` at all, and its value when it does.
    func parallel(_ r: [String: Any]) -> (present: Bool, value: Bool?) {
        (r.keys.contains("isParallel"), r["isParallel"] as? Bool)
    }

    // MARK: - computed for two planar faces

    @Test(
        "the issue's repro: faces with normals (0,0,-1) and (0,0,1) 67.5 apart are parallel",
        arguments: [false, true])
    func issueRepro(computeContacts: Bool) async throws {
        let slab = try #require(Shape.box(width: 40, height: 30, depth: 67.5))
        let store = try scene([("slab", slab)])
        let bottom = try faceLabel(slab, facing: SIMD3(0, 0, -1))
        let top = try faceLabel(slab, facing: SIMD3(0, 0, 1))
        let r = try await measure(
            store, from: bottom, to: top, fromBody: "slab", computeContacts: computeContacts)
        #expect(abs(try #require(r["minDistance"] as? Double) - 67.5) < 1e-6)
        #expect(parallel(r).value == true, "\(r)")
    }

    @Test("faces with the same normal on two bodies are parallel", arguments: [false, true])
    func sameDirection(computeContacts: Bool) async throws {
        let low = try #require(Shape.box(width: 40, height: 30, depth: 10))
        let high = try #require(low.translated(by: SIMD3(0, 0, 30)))
        let store = try scene([("low", low), ("high", high)])
        let r = try await measure(
            store, from: try faceLabel(low, facing: SIMD3(0, 0, 1)),
            to: try faceLabel(high, facing: SIMD3(0, 0, 1)), fromBody: "low", toBody: "high",
            computeContacts: computeContacts)
        #expect(abs(try #require(r["minDistance"] as? Double) - 30) < 1e-6)
        #expect(parallel(r).value == true, "\(r)")
    }

    @Test("coplanar faces count as parallel", arguments: [false, true])
    func coplanar(computeContacts: Bool) async throws {
        let left = try #require(Shape.box(width: 40, height: 30, depth: 10))
        let right = try #require(left.translated(by: SIMD3(60, 0, 0)))
        let store = try scene([("left", left), ("right", right)])
        let r = try await measure(
            store, from: try faceLabel(left, facing: SIMD3(0, 0, 1)),
            to: try faceLabel(right, facing: SIMD3(0, 0, 1)), fromBody: "left", toBody: "right",
            computeContacts: computeContacts)
        #expect(abs(try #require(r["minDistance"] as? Double) - 20) < 1e-6)
        #expect(parallel(r).value == true, "\(r)")
    }

    @Test("faces on perpendicular planes are not parallel", arguments: [false, true])
    func perpendicular(computeContacts: Bool) async throws {
        let box = try #require(Shape.box(width: 40, height: 30, depth: 10))
        let store = try scene([("box", box)])
        let r = try await measure(
            store, from: try faceLabel(box, facing: SIMD3(0, 0, 1)),
            to: try faceLabel(box, facing: SIMD3(1, 0, 0)), fromBody: "box",
            computeContacts: computeContacts)
        let answer = parallel(r)
        #expect(answer.present, "two planar faces get a verdict, not an absent key: \(r)")
        #expect(answer.value == false, "\(r)")
    }

    @Test("a face tilted five degrees is not parallel", arguments: [false, true])
    func slanted(computeContacts: Bool) async throws {
        let (store, flat, tilted) = try tiltedPair(radians: 5 * .pi / 180)
        let r = try await measure(
            store, from: flat, to: tilted, fromBody: "flat", toBody: "tilted",
            computeContacts: computeContacts)
        #expect(parallel(r).value == false, "\(r)")
    }

    // MARK: - the tolerance boundary

    /// A flat box and a copy tilted by `radians` about X, 30 above it, with the labels of their
    /// top faces; the angle between those two faces' normals is `radians`.
    func tiltedPair(radians: Double) throws -> (ManifestStore, String, String) {
        let flat = try #require(Shape.box(width: 40, height: 30, depth: 10))
        let tilted = try #require(
            flat.rotated(axis: SIMD3(1, 0, 0), angle: radians)?.translated(by: SIMD3(0, 0, 30)))
        let store = try scene([("flat", flat), ("tilted", tilted)])
        let flatTop = try faceLabel(flat, facing: SIMD3(0, 0, 1))
        let tiltedTop = try faceLabel(tilted, facing: SIMD3(0, -sin(radians), cos(radians)))
        let flatFace = try #require(flat.faces().first { "face[\($0.index)]" == flatTop })
        let tiltedFace = try #require(tilted.faces().first { "face[\($0.index)]" == tiltedTop })
        let angle = try #require(flatFace.angle(to: tiltedFace))
        #expect(abs(angle - radians) < 1e-9, "the fixture is tilted by \(angle), not \(radians)")
        return (store, flatTop, tiltedTop)
    }

    /// A pair whose normals are `radians` off parallel, or off antiparallel when `flipped`.
    func nearParallel(radians: Double, flipped: Bool, computeContacts: Bool) async throws -> Bool? {
        let (store, flatTop, tiltedTop) = try tiltedPair(radians: radians)
        var from = flatTop
        if flipped {
            let flat = try #require(Shape.box(width: 40, height: 30, depth: 10))
            from = try faceLabel(flat, facing: SIMD3(0, 0, -1))
        }
        let r = try await measure(
            store, from: from, to: tiltedTop, fromBody: "flat", toBody: "tilted",
            computeContacts: computeContacts)
        let answer = parallel(r)
        #expect(answer.present, "\(r)")
        return answer.value
    }

    /// The tolerance the tool description and the reference state. It is written out here, not
    /// read from `IntrospectionTools`, so a change to the code's constant moves the verdicts
    /// below and fails them.
    static let documentedTolerance = 1e-4

    /// A tilt a hair inside or outside the tolerance, off parallel or off antiparallel.
    struct Boundary: Sendable, CustomTestStringConvertible {
        let scale: Double
        let expected: Bool
        let flipped: Bool

        var testDescription: String {
            "\(scale) x tolerance off \(flipped ? "antiparallel" : "parallel")"
        }

        static let all = [
            Boundary(scale: 0.999, expected: true, flipped: false),
            Boundary(scale: 1.001, expected: false, flipped: false),
            Boundary(scale: 0.999, expected: true, flipped: true),
            Boundary(scale: 1.001, expected: false, flipped: true),
        ]
    }

    @Test("just inside the tolerance is parallel, just outside is not", arguments: Boundary.all, [false, true])
    func boundary(_ edge: Boundary, computeContacts: Bool) async throws {
        let radians = Self.documentedTolerance * edge.scale
        let answer = try await nearParallel(
            radians: radians, flipped: edge.flipped, computeContacts: computeContacts)
        #expect(answer == edge.expected, "\(radians) rad off: expected \(edge.expected)")
    }

    @Test("a tilt to either side of parallel is judged by its size, not its sign")
    func boundaryNegativeTilt() async throws {
        let tol = Self.documentedTolerance
        for (scale, expected) in [(0.999, true), (1.001, false)] {
            let flat = try #require(Shape.box(width: 40, height: 30, depth: 10))
            let tilted = try #require(
                flat.rotated(axis: SIMD3(1, 0, 0), angle: -tol * scale)?.translated(
                    by: SIMD3(0, 0, 30)))
            let store = try scene([("flat", flat), ("tilted", tilted)])
            let r = try await measure(
                store, from: try faceLabel(flat, facing: SIMD3(0, 0, 1)),
                to: try faceLabel(tilted, facing: SIMD3(0, sin(tol * scale), cos(tol * scale))),
                fromBody: "flat", toBody: "tilted", computeContacts: false)
            #expect(parallel(r).value == expected, "-\(tol * scale) rad: \(r)")
        }
    }

    // MARK: - absent where parallelism is not defined

    /// A 10 radius, 20 tall cylinder and a box beside it, with the labels of the cylinder's
    /// curved side and of the box's top face.
    func curvedScene() throws -> (store: ManifestStore, side: String, plane: String) {
        let cylinder = try #require(Shape.cylinder(radius: 10, height: 20))
        let box = try #require(
            Shape.box(width: 40, height: 30, depth: 10)?.translated(by: SIMD3(60, 0, 0)))
        let side = try #require(
            cylinder.faces().first { String(describing: $0.surfaceType) == "cylinder" })
        let store = try scene([("cyl", cylinder), ("box", box)])
        return (store, "face[\(side.index)]", try faceLabel(box, facing: SIMD3(0, 0, 1)))
    }

    @Test("a curved face on either end leaves the key out", arguments: [false, true])
    func curvedFace(computeContacts: Bool) async throws {
        let (store, side, plane) = try curvedScene()
        let curvedFirst = try await measure(
            store, from: side, to: plane, fromBody: "cyl", toBody: "box",
            computeContacts: computeContacts)
        let curvedSecond = try await measure(
            store, from: plane, to: side, fromBody: "box", toBody: "cyl",
            computeContacts: computeContacts)
        for r in [curvedFirst, curvedSecond] {
            #expect(r["minDistance"] is Double, "the measurement itself still comes back: \(r)")
            #expect(!parallel(r).present, "a curved face has no one normal: \(r)")
        }
    }

    @Test("two curved faces leave the key out", arguments: [false, true])
    func twoCurvedFaces(computeContacts: Bool) async throws {
        let cylinder = try #require(Shape.cylinder(radius: 10, height: 20))
        let other = try #require(cylinder.translated(by: SIMD3(50, 0, 0)))
        let store = try scene([("one", cylinder), ("two", other)])
        let side = try #require(
            cylinder.faces().first { String(describing: $0.surfaceType) == "cylinder" })
        let r = try await measure(
            store, from: "face[\(side.index)]", to: "face[\(side.index)]", fromBody: "one",
            toBody: "two", computeContacts: computeContacts)
        #expect(abs(try #require(r["minDistance"] as? Double) - 30) < 1e-6)
        #expect(!parallel(r).present, "\(r)")
    }

    @Test("a body that is itself one planar face is measured as a face", arguments: [false, true])
    func bodyIsOneFace(computeContacts: Bool) async throws {
        let box = try #require(Shape.box(width: 40, height: 30, depth: 10))
        let moved = try #require(box.translated(by: SIMD3(0, 0, 30)))
        func sheet(_ solid: Shape, facing direction: SIMD3<Double>) throws -> Shape {
            let label = try faceLabel(solid, facing: direction)
            let face = try #require(solid.faces().first { "face[\($0.index)]" == label })
            return try #require(Shape.fromFace(face))
        }
        let store = try scene([
            ("lowTop", try sheet(box, facing: SIMD3(0, 0, 1))),
            ("highTop", try sheet(moved, facing: SIMD3(0, 0, 1))),
            ("lowSide", try sheet(box, facing: SIMD3(1, 0, 0))),
        ])
        let parallelPair = try report(
            await IntrospectionTools.measureDistance(
                fromBodyId: "lowTop", toBodyId: "highTop", computeContacts: computeContacts,
                store: store))
        let perpendicularPair = try report(
            await IntrospectionTools.measureDistance(
                fromBodyId: "lowTop", toBodyId: "lowSide", computeContacts: computeContacts,
                store: store))
        #expect(abs(try #require(parallelPair["minDistance"] as? Double) - 30) < 1e-6)
        #expect(parallel(parallelPair).value == true, "\(parallelPair)")
        #expect(parallel(perpendicularPair).value == false, "\(perpendicularPair)")
    }

    @Test("whole bodies, edges and a face against an edge leave the key out")
    func notFacePairs() async throws {
        let a = try #require(Shape.box(width: 10, height: 10, depth: 10))
        let b = try #require(a.translated(by: SIMD3(30, 0, 0)))
        let store = try scene([("a", a), ("b", b)])
        for computeContacts in [false, true] {
            let bodies = try report(
                await IntrospectionTools.measureDistance(
                    fromBodyId: "a", toBodyId: "b", computeContacts: computeContacts, store: store))
            let edges = try await measure(
                store, from: "edge[0]", to: "edge[3]", fromBody: "a", computeContacts: computeContacts)
            let faceEdge = try await measure(
                store, from: try faceLabel(a, facing: SIMD3(0, 0, 1)), to: "edge[3]",
                fromBody: "a", computeContacts: computeContacts)
            let faceBody = try report(
                await IntrospectionTools.measureDistance(
                    fromBodyId: "a", toBodyId: "b", from: try faceLabel(a, facing: SIMD3(1, 0, 0)),
                    computeContacts: computeContacts, store: store))
            for (label, r) in [
                ("bodies", bodies), ("edges", edges), ("face and edge", faceEdge),
                ("face and body", faceBody),
            ] {
                #expect(r["minDistance"] is Double, "\(label): \(r)")
                #expect(!parallel(r).present, "\(label): \(r)")
            }
        }
    }

    @Test("a face against a vertex, by selectionId, leaves the key out")
    func faceAndVertex() async throws {
        let box = try #require(Shape.box(width: 10, height: 20, depth: 30))
        let store = try scene([("vbox", box)])
        let registry = SelectionRegistry()
        let faces = try await selections("face", body: "vbox", store: store, registry: registry)
        let vertices = try await selections("vertex", body: "vbox", store: store, registry: registry)
        let r = try report(
            await IntrospectionTools.measureDistance(
                from: faces[0], to: vertices[0], store: store, registry: registry))
        #expect(r["minDistance"] is Double, "\(r)")
        #expect(!parallel(r).present, "\(r)")
    }

    // MARK: - selectionIds resolve to the same faces

    func selections(
        _ kind: String, body: String, store: ManifestStore, registry: SelectionRegistry
    ) async throws -> [String] {
        let result = await SelectionTools.selectTopology(
            bodyId: body, kind: kind, filter: .init(), store: store, registry: registry)
        let obj = try #require(
            try JSONSerialization.jsonObject(with: Data(result.text.utf8)) as? [String: Any])
        let rows = try #require(obj["selections"] as? [[String: Any]])
        #expect(!rows.isEmpty, "no \(kind) selections on \(body)")
        return rows.compactMap { $0["selectionId"] as? String }
    }

    @Test("two opposite faces named by selectionId are parallel, and a perpendicular pair is not")
    func selectionIds() async throws {
        let box = try #require(Shape.box(width: 10, height: 20, depth: 30))
        let store = try scene([("sbox", box)])
        let registry = SelectionRegistry()
        let ids = try await selections("face", body: "sbox", store: store, registry: registry)
        #expect(ids.count == 6)
        var verdicts: [Bool?] = []
        var distances: [Double] = []
        for i in ids.indices {
            for j in ids.indices where i < j {
                let r = try report(
                    await IntrospectionTools.measureDistance(
                        from: ids[i], to: ids[j], store: store, registry: registry))
                verdicts.append(parallel(r).value)
                distances.append(try #require(r["minDistance"] as? Double))
            }
        }
        // A box's faces make 15 pairs: three opposite (parallel) and twelve adjacent.
        #expect(verdicts.count == 15)
        #expect(verdicts.filter { $0 == true }.count == 3, "\(verdicts)")
        #expect(verdicts.filter { $0 == false }.count == 12, "\(verdicts)")
        let apart = Set(zip(verdicts, distances).filter { $0.0 == true }.map { $0.1.rounded() })
        #expect(apart == [10, 20, 30], "\(apart)")
    }
}
