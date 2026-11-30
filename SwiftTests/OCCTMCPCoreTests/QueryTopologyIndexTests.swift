// QueryTopologyIndexTests (SecondMouseAU/OCCTMCP#298): query_topology reads one face, edge or
// vertex by `index`, or several by `indices`, instead of listing the whole body. Every case goes
// through the registered tool, so the argument reading in `dispatch` is under test too.

import Foundation
import MCP
@testable import OCCTMCPCore
import OCCTSwift
import ScriptHarness
import Testing

@Suite("query_topology by index (SecondMouseAU/OCCTMCP#298)", .serialized)
struct QueryTopologyIndexTests {

    typealias Row = [String: Any]

    struct Answer {
        let text: String
        let isError: Bool
        let rows: [Row]
        let total: Int?
        let truncated: Bool?
    }

    /// A scene with `box` (10 x 20 x 30), `cyl` (a cylinder) and `wire` (one edge, no face).
    func makeScene() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("occtmcp-qtindex-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let box = try #require(Shape.box(width: 10, height: 20, depth: 30))
        let cyl = try #require(Shape.cylinder(radius: 5, height: 10))
        let edge = try #require(box.edges().first)
        let wire = try #require(Shape.fromEdge(edge))
        var bodies: [BodyDescriptor] = []
        for (id, shape) in [("box", box), ("cyl", cyl), ("wire", wire)] {
            try Exporter.writeBREP(shape: shape, to: dir.appendingPathComponent("\(id).brep"))
            bodies.append(BodyDescriptor(id: id, file: "\(id).brep", color: [1, 1, 1, 1]))
        }
        try ManifestStore(path: dir.appendingPathComponent("manifest.json").path).write(
            ScriptManifest(version: 1, timestamp: Date(), description: "qtindex", bodies: bodies))
        return dir
    }

    func connect(_ dir: URL) async throws -> Client {
        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()
        let server = await makeOCCTMCPServer(outputDirectory: dir)
        try await server.start(transport: serverTransport)
        let client = Client(name: "test", version: "1")
        _ = try await client.connect(transport: clientTransport)
        return client
    }

    /// Calls `query_topology` on `bodyId` with `extra` arguments and decodes the answer.
    func query(
        _ client: Client, _ bodyId: String, _ entity: String, _ extra: [String: Value] = [:]
    ) async throws -> Answer {
        var arguments: [String: Value] = ["bodyId": .string(bodyId), "entity": .string(entity)]
        arguments.merge(extra) { _, new in new }
        let (content, isError) = try await client.callTool(
            name: "query_topology", arguments: arguments)
        var text = ""
        if case .text(let t, _, _) = content.first { text = t }
        if isError == true {
            return Answer(text: text, isError: true, rows: [], total: nil, truncated: nil)
        }
        let object = try #require(
            try JSONSerialization.jsonObject(with: Data(text.utf8)) as? Row, "not JSON: \(text)")
        return Answer(
            text: text, isError: false, rows: try #require(object["results"] as? [Row]),
            total: object["total"] as? Int, truncated: object["truncated"] as? Bool)
    }

    func same(_ a: Row, _ b: Row) -> Bool { NSDictionary(dictionary: a).isEqual(to: b) }

    // ── the answer is the full query's row ────────────────────────────────

    @Test("every face, edge and vertex read by index equals its row from the full query")
    func rowByIndexEqualsFullQueryRow() async throws {
        let dir = try makeScene()
        defer { try? FileManager.default.removeItem(at: dir) }
        let client = try await connect(dir)

        let kinds: [(body: String, entity: String, count: Int)] = [
            ("box", "face", 6), ("box", "edge", 12), ("box", "vertex", 8),
            ("cyl", "face", 3), ("cyl", "edge", 3), ("cyl", "vertex", 2),
        ]
        for kind in kinds {
            let full = try await query(client, kind.body, kind.entity)
            try #require(full.rows.count == kind.count, "\(kind): \(full.text)")
            for i in 0..<kind.count {
                let one = try await query(client, kind.body, kind.entity, ["index": .int(i)])
                try #require(one.rows.count == 1, "\(kind) index \(i): \(one.text)")
                #expect(same(one.rows[0], full.rows[i]), "\(kind) index \(i): \(one.text)")
                #expect(one.rows[0]["id"] as? String == "\(kind.entity)[\(i)]")
                #expect(one.rows[0]["index"] as? Int == i)
                #expect(one.total == kind.count, "total counts the whole body: \(kind)")
                #expect(one.truncated == false)
            }
        }

        // The rows are not vacuous: a face row carries the fields the issue wanted back.
        let face = try await query(client, "box", "face", ["index": 3])
        let row = try #require(face.rows.first)
        #expect((row["area"] as? Double ?? 0) > 0)
        #expect((row["center"] as? [Double])?.count == 3)
        #expect((row["normal"] as? [Double])?.count == 3)
        #expect(row["surfaceType"] as? String == "plane")
        let circle = try await query(client, "cyl", "edge", ["indices": [0, 1, 2]])
        #expect(Set(circle.rows.compactMap { $0["curveType"] as? String }).count == 2)
    }

    @Test("indices answers one row per entry, in the order given")
    func indicesKeepTheGivenOrder() async throws {
        let dir = try makeScene()
        defer { try? FileManager.default.removeItem(at: dir) }
        let client = try await connect(dir)

        let full = try await query(client, "box", "face")
        try #require(full.rows.count == 6)
        let order = [4, 1, 5, 0]
        let some = try await query(client, "box", "face", ["indices": .array(order.map(Value.int))])
        try #require(some.rows.count == order.count, "\(some.text)")
        for (position, i) in order.enumerated() {
            #expect(same(some.rows[position], full.rows[i]), "position \(position), face \(i)")
        }
        #expect(some.rows.compactMap { $0["index"] as? Int } == order)
        #expect(some.total == 6)
        #expect(some.truncated == false)
    }

    // ── a repeated index, and no index at all ─────────────────────────────

    @Test("a repeated index gives a repeated row, one per entry")
    func duplicatesAreKept() async throws {
        let dir = try makeScene()
        defer { try? FileManager.default.removeItem(at: dir) }
        let client = try await connect(dir)

        let answer = try await query(client, "box", "face", ["indices": [2, 2, 3]])
        #expect(answer.rows.compactMap { $0["index"] as? Int } == [2, 2, 3], "\(answer.text)")
        #expect(answer.rows.count == 3 && same(answer.rows[0], answer.rows[1]))
    }

    @Test("an empty indices array reads nothing, it is not the whole body")
    func emptyIndices() async throws {
        let dir = try makeScene()
        defer { try? FileManager.default.removeItem(at: dir) }
        let client = try await connect(dir)

        let whole = try await query(client, "box", "face")
        try #require(whole.rows.count == 6, "control: the unqualified query lists the body")
        let none = try await query(client, "box", "face", ["indices": []])
        #expect(!none.isError, "\(none.text)")
        #expect(none.rows.isEmpty, "\(none.text)")
        #expect(none.total == 6)
        #expect(none.truncated == false)
    }

    @Test("a JSON null index, indices, filter or limit is not given")
    func nullIsAbsent() async throws {
        let dir = try makeScene()
        defer { try? FileManager.default.removeItem(at: dir) }
        let client = try await connect(dir)

        let nulls = try await query(client, "box", "face", ["index": .null, "indices": .null])
        #expect(!nulls.isError, "\(nulls.text)")
        #expect(nulls.rows.count == 6, "\(nulls.text)")

        let one = try await query(
            client, "box", "face", ["index": 2, "filter": .null, "limit": .null])
        #expect(!one.isError && one.rows.count == 1, "\(one.text)")
    }

    // ── bad positions ─────────────────────────────────────────────────────

    @Test("an index past the end, negative, or above Int32.max is an error naming the range")
    func outOfRange() async throws {
        let dir = try makeScene()
        defer { try? FileManager.default.removeItem(at: dir) }
        let client = try await connect(dir)

        // 4_294_967_297 is 2^32 + 1: narrowed to 32 bits it reads as 1, a valid face.
        let wild: [Int] = [
            -1, Int.min, Int(Int32.max) + 1, 4_294_967_297, Int(UInt32.max), Int.max,
        ]
        let counts: [(entity: String, count: Int)] = [("face", 6), ("edge", 12), ("vertex", 8)]
        for kind in counts {
            let plural = kind.entity == "vertex" ? "vertices" : "\(kind.entity)s"
            let range = "valid indices are 0 to \(kind.count - 1)"
            for bad in [kind.count] + wild {
                let one = try await query(client, "box", kind.entity, ["index": .int(bad)])
                #expect(one.isError, "\(kind.entity) index \(bad) was accepted: \(one.text)")
                #expect(one.text.contains("\(kind.entity) index \(bad) is out of range"), "\(one.text)")
                #expect(one.text.contains("has \(kind.count) \(plural)"), "\(one.text)")
                #expect(one.text.contains(range), "\(one.text)")
                // One bad entry fails the call: nothing is skipped, nothing is half answered.
                let list = try await query(client, "box", kind.entity, ["indices": [0, .int(bad)]])
                #expect(list.isError && list.rows.isEmpty, "indices [0, \(bad)]: \(list.text)")
                #expect(list.text.contains("index \(bad) is out of range"), "\(list.text)")
            }
            // The last valid position is accepted, so the bound is exact.
            let last = try await query(client, "box", kind.entity, ["index": .int(kind.count - 1)])
            #expect(!last.isError && last.rows.count == 1, "\(last.text)")
        }
    }

    @Test("a body with none of the entity has no valid index to name")
    func noEntityOfTheKind() async throws {
        let dir = try makeScene()
        defer { try? FileManager.default.removeItem(at: dir) }
        let client = try await connect(dir)

        let whole = try await query(client, "wire", "face")
        try #require(whole.rows.isEmpty && whole.total == 0, "control: wire has no face")
        let one = try await query(client, "wire", "face", ["index": 0])
        #expect(one.isError)
        #expect(one.text.contains("face index 0 is out of range"), "\(one.text)")
        #expect(one.text.contains("has 0 faces, so there is no valid index"), "\(one.text)")
    }

    @Test("an index that is not an integer is an error, not skipped")
    func nonIntegerIndex() async throws {
        let dir = try makeScene()
        defer { try? FileManager.default.removeItem(at: dir) }
        let client = try await connect(dir)

        let cases: [(label: String, extra: [String: Value], expected: String)] = [
            ("fraction", ["index": 1.5], "`index` must be an integer, got 1.5"),
            ("string", ["index": "3"], "`index` must be an integer, got \"3\""),
            ("bool", ["index": true], "`index` must be an integer, got true"),
            ("array", ["index": [1]], "`index` must be an integer"),
            ("indices not an array", ["indices": 2], "`indices` must be an array of integers, got 2"),
            (
                "fraction in list", ["indices": [0, 1.5]],
                "`indices[1]` must be an integer, got 1.5"
            ),
            ("string in list", ["indices": [0, "a"]], "`indices[1]` must be an integer, got \"a\""),
            ("null in list", ["indices": [0, .null]], "`indices[1]` must be an integer, got null"),
            ("both given", ["index": 0, "indices": [1]], "pass `index` or `indices`, not both"),
        ]
        for c in cases {
            let answer = try await query(client, "box", "face", c.extra)
            #expect(answer.isError, "\(c.label) was accepted: \(answer.text)")
            #expect(answer.text.contains(c.expected), "\(c.label): \(answer.text)")
            #expect(answer.rows.isEmpty, "\(c.label)")
        }
    }

    // ── what index does not combine with ──────────────────────────────────

    @Test("index and indices cannot be combined with filter or limit")
    func conflictsWithFilterAndLimit() async throws {
        let dir = try makeScene()
        defer { try? FileManager.default.removeItem(at: dir) }
        let client = try await connect(dir)

        let conflicts: [(label: String, extra: [String: Value])] = [
            ("index and filter", ["index": 0, "filter": ["surfaceType": "plane"]]),
            ("indices and filter", ["indices": [0, 1], "filter": ["minArea": 1.5]]),
            // A JSON integer is not read as a number by the filter parser, so the filter it
            // builds is empty; the conflict is still seen in the arguments as sent.
            ("index and integer filter", ["index": 3, "filter": ["minArea": 10]]),
            ("index and limit", ["index": 0, "limit": 1]),
            // `limit` is read with `intValue`, so a limit that is not an integer is dropped by
            // the parser; the conflict is still seen in the arguments as sent.
            ("index and non-integer limit", ["index": 0, "limit": "5"]),
            ("indices and limit", ["indices": [0, 1], "limit": 5]),
            ("empty indices and limit", ["indices": [], "limit": 1]),
            ("empty indices and filter", ["indices": [], "filter": ["surfaceType": "plane"]]),
        ]
        for c in conflicts {
            let answer = try await query(client, "box", "face", c.extra)
            #expect(answer.isError, "\(c.label) was accepted: \(answer.text)")
            #expect(answer.text.contains("cannot be combined with `filter` or `limit`"), "\(c.label): \(answer.text)")
            #expect(answer.rows.isEmpty, "\(c.label)")
        }

        // Controls: an empty filter object is no filter, and each side alone still works.
        let emptyFilter = try await query(client, "box", "face", ["index": 0, "filter": [:]])
        #expect(!emptyFilter.isError && emptyFilter.rows.count == 1, "\(emptyFilter.text)")
        let filtered = try await query(client, "box", "face", ["filter": ["surfaceType": "plane"], "limit": 2])
        #expect(!filtered.isError && filtered.rows.count == 2, "\(filtered.text)")
    }

    @Test("a direct call with indices and a filter or limit is refused as well")
    func conflictsInProcess() async throws {
        let dir = try makeScene()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ManifestStore(path: dir.appendingPathComponent("manifest.json").path)

        let calls: [(label: String, filter: IntrospectionTools.TopologyFilter, limit: Int?)] = [
            ("filter", .init(surfaceType: "plane"), nil),
            ("area bound", .init(minArea: 10), nil),
            ("limit", .init(), 1),
        ]
        for c in calls {
            let result = await IntrospectionTools.queryTopology(
                bodyId: "box", entity: "face", filter: c.filter, limit: c.limit, indices: [0],
                store: store)
            #expect(result.isError, "\(c.label) was accepted: \(result.text)")
            #expect(result.text.contains("cannot be combined with `filter` or `limit`"), "\(c.label)")
        }
        // Control: the same indices alone are read.
        let alone = await IntrospectionTools.queryTopology(
            bodyId: "box", entity: "face", indices: [0], store: store)
        #expect(!alone.isError, "\(alone.text)")
    }

    @Test("face relations apply to an indexed face, and the unbounded-work guard counts its rows")
    func relationsOnIndexedFaces() async throws {
        let dir = try makeScene()
        defer { try? FileManager.default.removeItem(at: dir) }
        let client = try await connect(dir)

        let options: [String: Value] = ["includeNeighbors": true, "oppositeFaces": true]
        let full = try await query(client, "box", "face", options)
        try #require(full.rows.count == 6, "\(full.text)")
        // Positive control: the full rows really carry the relation fields.
        #expect(full.rows.allSatisfy { $0["neighbors"] != nil && $0["oppositeFace"] != nil })

        let some = try await query(
            client, "box", "face", options.merging(["indices": [5, 2]]) { _, new in new })
        try #require(some.rows.count == 2, "\(some.text)")
        #expect(same(some.rows[0], full.rows[5]) && same(some.rows[1], full.rows[2]), "\(some.text)")

        // The guard counts the rows to compute, however they were chosen: a repeated or long
        // list is bounded like a long scan, and the remedy it names is fewer indices.
        let guarded = options.merging(["maxUnlimitedFaces": 2]) { _, new in new }
        let refused = try await query(client, "box", "face", guarded)
        #expect(refused.isError && refused.text.contains("needs a `limit` or a `filter`"), "\(refused.text)")
        for list in [[0, 1, 2], [1, 1, 1]] {
            let tooMany = try await query(
                client, "box", "face",
                guarded.merging(["indices": .array(list.map(Value.int))]) { _, new in new })
            #expect(tooMany.isError, "\(list) was accepted: \(tooMany.text)")
            #expect(tooMany.text.contains("on 3 faces needs fewer `indices`"), "\(tooMany.text)")
            #expect(tooMany.text.contains("now 2"), "\(tooMany.text)")
        }
        let fits = try await query(
            client, "box", "face", guarded.merging(["indices": [1, 1]]) { _, new in new })
        try #require(!fits.isError && fits.rows.count == 2, "\(fits.text)")
        #expect(same(fits.rows[0], full.rows[1]) && same(fits.rows[1], full.rows[1]))

        // The relation options still need the entity to be a face.
        let edge = try await query(client, "box", "edge", ["index": 0, "includeNeighbors": true])
        #expect(edge.isError && edge.text.contains("apply to entity \"face\" only"), "\(edge.text)")
    }
}
