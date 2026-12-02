// QueryTopologyVertexTests (SecondMouseAU/OCCTMCP#316): a vertex row of query_topology was
// `{id, index}` and nothing else, so an agent could not read where a vertex is. It now carries
// `position`, [x, y, z] in the coordinates of a face row's `center` and an edge row's endpoints.
// Every case runs the tool through `dispatch` with arguments decoded from JSON text.

import Foundation
import MCP
import OCCTSwift
import Testing

@testable import OCCTMCPCore

@Suite("query_topology vertex rows carry position (SecondMouseAU/OCCTMCP#316)", .serialized)
struct QueryTopologyVertexTests {

    typealias Harness = TopologyToolHarness

    func scene() throws -> URL {
        try Harness.makeScene([("cyl", try Harness.cylinder()), ("box", try Harness.box())])
    }

    func position(_ row: [String: Any]) throws -> SIMD3<Double> {
        let values = try #require(row["position"] as? [Double], "no `position` in \(row)")
        try #require(values.count == 3, "\(values)")
        return SIMD3(values[0], values[1], values[2])
    }

    func near(_ a: SIMD3<Double>, _ b: SIMD3<Double>, _ tolerance: Double = 1e-6) -> Bool {
        abs(a.x - b.x) <= tolerance && abs(a.y - b.y) <= tolerance && abs(a.z - b.z) <= tolerance
    }

    // MARK: - the issue's criteria

    @Test("the cylinder's two vertex rows carry the seam's end points")
    func cylinderVertices() async throws {
        let dir = try scene()
        defer { try? FileManager.default.removeItem(at: dir) }
        let rows = try await Harness.query("cyl", "vertex", in: dir).rows("results")
        try #require(rows.count == 2, "\(rows)")
        let positions = try rows.map { try position($0) }
        let seam = [SIMD3<Double>(10, 0, 0), SIMD3<Double>(10, 0, 20)]
        for end in seam {
            #expect(positions.contains { near($0, end) }, "no vertex at \(end): \(positions)")
        }
        // The two rows are the two ends, not one end twice.
        #expect(!near(positions[0], positions[1]), "\(positions)")
    }

    @Test("a vertex read by index returns the same row, position included")
    func readByIndex() async throws {
        let dir = try scene()
        defer { try? FileManager.default.removeItem(at: dir) }
        let full = try await Harness.query("cyl", "vertex", in: dir).rows("results")
        try #require(full.count == 2)
        for i in 0..<2 {
            let one = try await Harness.query("cyl", "vertex", #""index": \#(i)"#, in: dir)
                .rows("results")
            try #require(one.count == 1, "index \(i): \(one)")
            #expect(NSDictionary(dictionary: one[0]).isEqual(to: full[i]), "index \(i)")
            #expect(near(try position(one[0]), try position(full[i])), "index \(i)")
        }
        let both = try await Harness.query("cyl", "vertex", #""indices": [1, 0]"#, in: dir)
            .rows("results")
        #expect(both.count == 2)
        #expect(near(try position(both[0]), try position(full[1])))
        #expect(near(try position(both[1]), try position(full[0])))
    }

    @Test("the description lists position among the vertex fields")
    func descriptionNamesPosition() throws {
        let listed = try #require(catalogTools().first { $0.name == "query_topology" })
        let text = try #require(listed.description)
        #expect(
            text.contains(IntrospectionTools.vertexFieldsSentence),
            "the description lacks the vertex sentence")
        #expect(IntrospectionTools.vertexFieldsSentence.contains("`position`"))
        #expect(IntrospectionTools.vertexFieldsSentence.contains("[x, y, z]"))
        #expect(IntrospectionTools.vertexFieldsSentence.contains("`center`"))
    }

    // MARK: - second constructions of the same positions

    @Test("every vertex row is the point Shape.vertices() has at its index")
    func positionsAreTheShapesVertices() async throws {
        let dir = try scene()
        defer { try? FileManager.default.removeItem(at: dir) }
        for (id, shape) in [("cyl", try Harness.cylinder()), ("box", try Harness.box())] {
            let expected = shape.vertices()
            let rows = try await Harness.query(id, "vertex", in: dir).rows("results")
            try #require(rows.count == expected.count && !rows.isEmpty, "\(id): \(rows.count)")
            for (i, row) in rows.enumerated() {
                #expect(row["index"] as? Int == i)
                #expect(near(try position(row), expected[i]), "\(id) vertex \(i)")
            }
        }
    }

    @Test("the vertices are the end points of the edges, and the box's are its eight corners")
    func positionsAgreeWithEdgesAndBounds() async throws {
        let dir = try scene()
        defer { try? FileManager.default.removeItem(at: dir) }
        let box = try Harness.box()
        let bounds = try #require(box.bounds)

        let vertices = try await Harness.query("box", "vertex", in: dir).rows("results")
            .map { try position($0) }
        try #require(vertices.count == 8, "\(vertices)")
        // Each is a corner of the bounding box: every coordinate is its minimum or maximum.
        for v in vertices {
            for (value, low, high) in [
                (v.x, bounds.min.x, bounds.max.x), (v.y, bounds.min.y, bounds.max.y),
                (v.z, bounds.min.z, bounds.max.z),
            ] {
                #expect(abs(value - low) < 1e-6 || abs(value - high) < 1e-6, "\(v)")
            }
        }
        // The eight are distinct.
        for (i, a) in vertices.enumerated() {
            for b in vertices[(i + 1)...] { #expect(!near(a, b), "\(a) twice") }
        }

        // Each edge's two end points are vertices, in the same coordinates.
        for id in ["box", "cyl"] {
            let all = try await Harness.query(id, "vertex", in: dir).rows("results")
                .map { try position($0) }
            let edges = try await Harness.query(id, "edge", in: dir).rows("results")
            try #require(!edges.isEmpty)
            for edge in edges {
                let ends = try #require(edge["endpoints"] as? [[Double]], "\(edge)")
                for end in ends {
                    let point = SIMD3(end[0], end[1], end[2])
                    #expect(all.contains { near($0, point) }, "\(id): \(point) is no vertex")
                }
            }
        }
    }

    @Test("a vertex position is in the coordinates of a face row's center")
    func sameCoordinatesAsFaceCenter() async throws {
        let dir = try scene()
        defer { try? FileManager.default.removeItem(at: dir) }
        let vertices = try await Harness.query("cyl", "vertex", in: dir).rows("results")
            .map { try position($0) }
        let faces = try await Harness.query("cyl", "face", in: dir).rows("results")
        // The caps sit at the heights of the seam's two ends, and their centres are on the axis.
        let centers = try faces.compactMap { row -> SIMD3<Double>? in
            guard let c = row["center"] as? [Double], c.count == 3 else { return nil }
            return SIMD3(c[0], c[1], c[2])
        }
        let capHeights = Set(centers.filter { abs($0.x) < 1e-6 && abs($0.y) < 1e-6 }.map { Int($0.z.rounded()) })
        #expect(capHeights == [0, 20], "\(centers)")
        #expect(Set(vertices.map { Int($0.z.rounded()) }) == capHeights, "\(vertices)")
    }

    // MARK: - what is unchanged

    @Test("a vertex row is id, index and position, and only a vertex row has a position")
    func fieldsOfEachKind() async throws {
        let dir = try scene()
        defer { try? FileManager.default.removeItem(at: dir) }
        let vertices = try await Harness.query("box", "vertex", in: dir).rows("results")
        try #require(vertices.count == 8)
        for row in vertices {
            #expect(Set(row.keys) == ["id", "index", "position"], "\(row)")
        }
        let faces = try await Harness.query("box", "face", in: dir).rows("results")
        let edges = try await Harness.query("box", "edge", in: dir).rows("results")
        try #require(faces.count == 6 && edges.count == 12)
        #expect(faces.allSatisfy { $0["position"] == nil }, "a face has no position")
        #expect(edges.allSatisfy { $0["position"] == nil }, "an edge has no position")
    }

    @Test("a negative zero is written as zero, as a face row's center is")
    func negativeZeroIsNormalised() {
        let row = IntrospectionTools.position(of: SIMD3(-0.0, 0.0, -0.0))
        #expect(row == [0, 0, 0])
        #expect(row.allSatisfy { $0.sign == .plus }, "\(row)")
        #expect(IntrospectionTools.position(of: SIMD3(1.5, -2.5, 3)) == [1.5, -2.5, 3])
    }
}
