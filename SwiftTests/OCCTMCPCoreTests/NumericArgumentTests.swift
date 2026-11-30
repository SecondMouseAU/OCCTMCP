// NumericArgumentTests (SecondMouseAU/OCCTMCP#296): a whole number reaches a tool as `Value.int`,
// and `Value.doubleValue` is nil for it, so `filter: {"minArea": 50000}` used to drop the bound
// and return every face. Every case here builds its arguments from JSON text, which is how an
// MCP client's request reaches `dispatch`, and runs the real tool through it.

import Foundation
import MCP
import OCCTSwift
import ScriptHarness
import Testing

@testable import OCCTMCPCore

@Suite("Numeric tool arguments accept an integer (SecondMouseAU/OCCTMCP#296)", .serialized)
struct NumericArgumentTests {

    // MARK: - Harness

    /// A fresh body id, so the process-wide history and selection registries never see a repeat.
    func freshId(_ prefix: String) -> String {
        "\(prefix)-\(UUID().uuidString.prefix(8))"
    }

    /// A scene directory holding each shape as a BREP body, with the manifest that lists them.
    func makeScene(_ bodies: [(id: String, shape: Shape)]) throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("occtmcp-numarg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for body in bodies {
            try Exporter.writeBREP(
                shape: body.shape, to: dir.appendingPathComponent("\(body.id).brep"))
        }
        try ManifestStore(path: dir.appendingPathComponent("manifest.json").path).write(
            ScriptManifest(
                version: 1, timestamp: Date(), description: "numeric arguments",
                bodies: bodies.map {
                    BodyDescriptor(id: $0.id, file: "\($0.id).brep", color: [1, 1, 1, 1])
                }))
        return dir
    }

    /// A 10 x 20 x 30 box: face areas 200, 300 and 600 (two of each), edge lengths 10, 20 and 30
    /// (four of each).
    func makeBoxScene(id: String) throws -> URL {
        let box = try #require(Shape.box(width: 10, height: 20, depth: 30))
        return try makeScene([(id, box)])
    }

    /// The arguments as an MCP client's JSON text decodes them.
    func arguments(_ json: String) throws -> [String: Value] {
        try JSONDecoder().decode([String: Value].self, from: Data(json.utf8))
    }

    struct Reply {
        let text: String
        let isError: Bool

        func object() throws -> [String: Any] {
            try #require(!isError, "\(text)")
            return try #require(
                try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                "not a JSON object: \(text)")
        }
    }

    func call(_ tool: String, _ json: String, in dir: URL) async throws -> Reply {
        let args = try arguments(json)
        let result = await OCCTMCPPaths.withOutputDirectory(dir) {
            await dispatch(callName: tool, arguments: args)
        }
        var text = ""
        if case .text(let t, _, _) = result.content.first { text = t }
        return Reply(text: text, isError: result.isError == true)
    }

    func queryFaces(_ id: String, filter: String, in dir: URL) async throws -> [String: Any] {
        try await call(
            "query_topology", #"{"bodyId": "\#(id)", "entity": "face", "filter": \#(filter)}"#,
            in: dir
        ).object()
    }

    func selectCount(
        _ id: String, kind: String, filter: String, in dir: URL
    ) async throws -> Int {
        let object = try await call(
            "select_topology", #"{"bodyId": "\#(id)", "kind": "\#(kind)", "filter": \#(filter)}"#,
            in: dir
        ).object()
        return try #require(object["selections"] as? [Any]).count
    }

    // MARK: - query_topology

    struct AreaCase: Sendable, CustomTestStringConvertible {
        let filter: String
        let expected: Int
        var testDescription: String { "\(filter) keeps \(expected) of 6" }
    }

    /// The box's faces are 200, 200, 300, 300, 600 and 600, so each bound below keeps a different
    /// count, and a bound that is dropped keeps all six.
    static let areaCases: [AreaCase] = [
        AreaCase(filter: #"{"minArea": 250}"#, expected: 4),
        AreaCase(filter: #"{"maxArea": 250}"#, expected: 2),
        AreaCase(filter: #"{"minArea": 250, "maxArea": 400}"#, expected: 2),
        AreaCase(filter: #"{"minArea": 300}"#, expected: 4),
        AreaCase(filter: #"{"minArea": 601}"#, expected: 0),
        AreaCase(filter: #"{"maxArea": 199}"#, expected: 0),
        // A decimal still filters, and so does a whole number written with a decimal point.
        AreaCase(filter: #"{"minArea": 250.5}"#, expected: 4),
        AreaCase(filter: #"{"minArea": 250.0}"#, expected: 4),
        AreaCase(filter: #"{"maxArea": 250.0}"#, expected: 2),
        // The ends of the integer range: still a bound, never a trap or a dropped bound.
        AreaCase(filter: #"{"minArea": 9223372036854775807}"#, expected: 0),
        AreaCase(filter: #"{"maxArea": -9223372036854775808}"#, expected: 0),
        AreaCase(filter: #"{"minArea": -9223372036854775808}"#, expected: 6),
        AreaCase(filter: #"{"maxArea": 9223372036854775807}"#, expected: 6),
        // Zero and null: zero is a bound, null is no bound.
        AreaCase(filter: #"{"maxArea": 0}"#, expected: 0),
        AreaCase(filter: #"{"minArea": null, "maxArea": null}"#, expected: 6),
        AreaCase(filter: #"{}"#, expected: 6),
    ]

    @Test("query_topology: an integer, a decimal and a whole-number double bound all filter", arguments: areaCases)
    func queryAreaBounds(_ c: AreaCase) async throws {
        let id = freshId("qa")
        let dir = try makeBoxScene(id: id)
        defer { try? FileManager.default.removeItem(at: dir) }
        let object = try await queryFaces(id, filter: c.filter, in: dir)
        let results = try #require(object["results"] as? [[String: Any]])
        #expect(results.count == c.expected)
        #expect(object["total"] as? Int == 6)
    }

    @Test("query_topology: the faces an integer minArea keeps are the large ones")
    func queryIntegerMinAreaKeepsTheRightFaces() async throws {
        let id = freshId("qm")
        let dir = try makeBoxScene(id: id)
        defer { try? FileManager.default.removeItem(at: dir) }
        let object = try await queryFaces(id, filter: #"{"minArea": 250}"#, in: dir)
        let results = try #require(object["results"] as? [[String: Any]])
        #expect(results.count == 4)
        let areas = results.compactMap { $0["area"] as? Double }.sorted()
        #expect(areas.count == 4)
        #expect(areas.allSatisfy { $0 >= 250 }, "kept \(areas)")
    }

    /// One value of each JSON type that is not a number.
    static let notNumbers = [#""250""#, "true", "[250]", #"{"value": 250}"#]

    @Test("query_topology: a bound that is not a number is an error naming the field", arguments: ["minArea", "maxArea"], notNumbers)
    func queryRejectsNonNumberBound(_ name: String, _ value: String) async throws {
        let id = freshId("qr")
        let dir = try makeBoxScene(id: id)
        defer { try? FileManager.default.removeItem(at: dir) }
        let reply = try await call(
            "query_topology",
            #"{"bodyId": "\#(id)", "entity": "face", "filter": {"\#(name)": \#(value)}}"#, in: dir)
        #expect(reply.isError, "accepted \(value): \(reply.text)")
        #expect(reply.text.contains("`filter.\(name)` must be a number"), "\(reply.text)")
        #expect(reply.text.hasPrefix("query_topology: "), "\(reply.text)")
    }

    @Test("query_topology: total counts the entities scanned, results the ones that matched")
    func queryTotalIsTheScannedCount() async throws {
        let id = freshId("qt")
        let dir = try makeBoxScene(id: id)
        defer { try? FileManager.default.removeItem(at: dir) }

        let unfiltered = try await queryFaces(id, filter: "{}", in: dir)
        #expect((unfiltered["results"] as? [Any])?.count == 6)
        #expect(unfiltered["total"] as? Int == 6)

        let filtered = try await queryFaces(id, filter: #"{"minArea": 250}"#, in: dir)
        #expect((filtered["results"] as? [Any])?.count == 4)
        #expect(filtered["total"] as? Int == 6, "total must stay the body's face count")
        #expect(filtered["truncated"] as? Bool == false)

        let limited = try await call(
            "query_topology",
            #"{"bodyId": "\#(id)", "entity": "face", "filter": {"minArea": 250}, "limit": 1}"#,
            in: dir
        ).object()
        #expect((limited["results"] as? [Any])?.count == 1)
        #expect(limited["total"] as? Int == 6)
        #expect(limited["truncated"] as? Bool == true, "4 faces match and the limit is 1")
    }

    // MARK: - select_topology

    @Test("select_topology: an integer minArea and maxArea filter faces", arguments: areaCases.filter { $0.expected != 6 })
    func selectAreaBounds(_ c: AreaCase) async throws {
        let id = freshId("sa")
        let dir = try makeBoxScene(id: id)
        defer { try? FileManager.default.removeItem(at: dir) }
        let count = try await selectCount(id, kind: "face", filter: c.filter, in: dir)
        #expect(count == c.expected)
    }

    @Test("select_topology: an integer minLength and maxLength filter edges")
    func selectLengthBounds() async throws {
        let id = freshId("sl")
        let dir = try makeBoxScene(id: id)
        defer { try? FileManager.default.removeItem(at: dir) }
        // Twelve edges: four each of 10, 20 and 30.
        #expect(try await selectCount(id, kind: "edge", filter: "{}", in: dir) == 12)
        #expect(
            try await selectCount(id, kind: "edge", filter: #"{"minLength": 15}"#, in: dir) == 8)
        #expect(
            try await selectCount(id, kind: "edge", filter: #"{"maxLength": 15}"#, in: dir) == 4)
        #expect(
            try await selectCount(
                id, kind: "edge", filter: #"{"minLength": 15, "maxLength": 25}"#, in: dir) == 4)
        #expect(
            try await selectCount(id, kind: "edge", filter: #"{"minLength": 15.5}"#, in: dir) == 8)
        #expect(
            try await selectCount(id, kind: "edge", filter: #"{"maxLength": 15.0}"#, in: dir) == 4)
        #expect(
            try await selectCount(
                id, kind: "edge", filter: #"{"minLength": 9223372036854775807}"#, in: dir) == 0)
    }

    @Test("select_topology: an integer normalTolerance widens the match past the default")
    func selectNormalTolerance() async throws {
        let id = freshId("sn")
        let dir = try makeBoxScene(id: id)
        defer { try? FileManager.default.removeItem(at: dir) }
        let direction = #""normalDirection": [0, 0, 1]"#
        // The tolerance is on |cos - 1|, default 0.01: only the +z face is that close.
        #expect(
            try await selectCount(id, kind: "face", filter: "{\(direction)}", in: dir) == 1)
        // With 2 every face is within it, the four sides at |cos - 1| = 1 by a wide margin.
        let wide = try await selectCount(
            id, kind: "face", filter: "{\(direction), \"normalTolerance\": 2}", in: dir)
        #expect(wide >= 5, "an integer normalTolerance of 2 kept \(wide) of 6 faces")
        let wideDecimal = try await selectCount(
            id, kind: "face", filter: "{\(direction), \"normalTolerance\": 2.5}", in: dir)
        #expect(wideDecimal == wide)
    }

    struct BoundCase: Sendable, CustomTestStringConvertible {
        let kind: String
        let name: String
        var testDescription: String { "\(kind) \(name)" }
    }

    static let boundCases: [BoundCase] = [
        BoundCase(kind: "face", name: "minArea"),
        BoundCase(kind: "face", name: "maxArea"),
        BoundCase(kind: "face", name: "normalTolerance"),
        BoundCase(kind: "edge", name: "minLength"),
        BoundCase(kind: "edge", name: "maxLength"),
    ]

    @Test("select_topology: a bound that is not a number is an error naming the field", arguments: boundCases, notNumbers)
    func selectRejectsNonNumberBound(_ c: BoundCase, _ value: String) async throws {
        let id = freshId("sr")
        let dir = try makeBoxScene(id: id)
        defer { try? FileManager.default.removeItem(at: dir) }
        let reply = try await call(
            "select_topology",
            #"{"bodyId": "\#(id)", "kind": "\#(c.kind)", "filter": {"\#(c.name)": \#(value)}}"#,
            in: dir)
        #expect(reply.isError, "accepted \(value): \(reply.text)")
        #expect(reply.text.contains("`filter.\(c.name)` must be a number"), "\(reply.text)")
        #expect(reply.text.hasPrefix("select_topology: "), "\(reply.text)")
    }

    @Test("select_topology: total counts the entities scanned, selections the ones that matched")
    func selectTotalIsTheScannedCount() async throws {
        let id = freshId("st")
        let dir = try makeBoxScene(id: id)
        defer { try? FileManager.default.removeItem(at: dir) }
        let object = try await call(
            "select_topology",
            #"{"bodyId": "\#(id)", "kind": "face", "filter": {"minArea": 250}}"#, in: dir
        ).object()
        #expect((object["selections"] as? [Any])?.count == 4)
        #expect(object["total"] as? Int == 6, "total must stay the body's face count")
        #expect(object["truncated"] as? Bool == false)
    }

    // MARK: - The same read in the other tools

    @Test("check_thickness: an integer minAcceptable reports the regions under it")
    func checkThicknessMinAcceptable() async throws {
        let id = freshId("ct")
        let dir = try makeBoxScene(id: id)
        defer { try? FileManager.default.removeItem(at: dir) }
        func thinRegions(_ extra: String) async throws -> [Any] {
            let object = try await call(
                "check_thickness",
                #"{"bodyId": "\#(id)", "samplingDensity": "coarse"\#(extra)}"#, in: dir
            ).object()
            return try #require(object["thinRegions"] as? [Any])
        }
        // The box is 10 thick at its thinnest, so 15 flags regions and 5 flags none.
        #expect(try await thinRegions(#", "minAcceptable": 5"#).isEmpty)
        #expect(try await thinRegions(#", "minAcceptable": 15"#).isEmpty == false)
        #expect(try await thinRegions(#", "minAcceptable": 15.5"#).isEmpty == false)

        let reply = try await call(
            "check_thickness", #"{"bodyId": "\#(id)", "minAcceptable": "15"}"#, in: dir)
        #expect(reply.isError, "\(reply.text)")
        #expect(reply.text.contains("`minAcceptable` must be a number"), "\(reply.text)")
    }

    @Test("set_appearance: an integer color, opacity, roughness and metallic are applied")
    func setAppearanceIntegers() async throws {
        let id = freshId("ap")
        let dir = try makeBoxScene(id: id)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ManifestStore(path: dir.appendingPathComponent("manifest.json").path)

        // An all-integer color used to arrive as an empty array and fail "got length 0".
        let color = try await call(
            "set_appearance", #"{"bodyId": "\#(id)", "color": [1, 0, 0, 1]}"#, in: dir)
        #expect(!color.isError, "\(color.text)")
        #expect(try store.requireScene().body(withId: id)?.color == [1, 0, 0, 1])

        // Each of these used to be dropped, and with nothing else given the call said that no
        // appearance field was provided.
        let opacity = try await call(
            "set_appearance", #"{"bodyId": "\#(id)", "opacity": 0}"#, in: dir)
        #expect(!opacity.isError, "\(opacity.text)")
        #expect(try store.requireScene().body(withId: id)?.color == [1, 0, 0, 0])

        let finish = try await call(
            "set_appearance", #"{"bodyId": "\#(id)", "roughness": 1, "metallic": 1}"#, in: dir)
        #expect(!finish.isError, "\(finish.text)")
        let body = try #require(try store.requireScene().body(withId: id))
        #expect(body.roughness == 1)
        #expect(body.metallic == 1)

        for name in ["opacity", "roughness", "metallic"] {
            let reply = try await call(
                "set_appearance", #"{"bodyId": "\#(id)", "\#(name)": "0.5"}"#, in: dir)
            #expect(reply.isError, "\(name): \(reply.text)")
            #expect(reply.text.contains("`\(name)` must be a number"), "\(reply.text)")
        }
    }

    /// The extents of a body's file, sorted, so the order of the axes does not matter.
    func extents(ofBodyFile file: String, in dir: URL) throws -> [Double] {
        let shape = try Shape.loadBREP(fromPath: dir.appendingPathComponent(file).path)
        let bounds = try #require(shape.bounds)
        return [
            bounds.max.x - bounds.min.x, bounds.max.y - bounds.min.y, bounds.max.z - bounds.min.z,
        ].sorted()
    }

    @Test("transform_body: an integer scale and rotateAxisAngle are applied")
    func transformBodyIntegers() async throws {
        let id = freshId("tb")
        let dir = try makeBoxScene(id: id)
        defer { try? FileManager.default.removeItem(at: dir) }
        let before = try extents(ofBodyFile: "\(id).brep", in: dir)
        #expect(before.count == 3 && abs(before[0] - 10) < 1e-6 && abs(before[2] - 30) < 1e-6)

        let scaled = try await call(
            "transform_body", #"{"bodyId": "\#(id)", "scale": 2}"#, in: dir)
        #expect(!scaled.isError, "\(scaled.text)")
        let after = try extents(ofBodyFile: "\(id).brep", in: dir)
        #expect(zip(before, after).allSatisfy { abs($1 - 2 * $0) < 1e-6 }, "\(before) -> \(after)")

        // 3 radians about z: the box's x and y extents change, which a dropped angle would not do.
        let rotated = try await call(
            "transform_body", #"{"bodyId": "\#(id)", "rotateAxisAngle": [0, 0, 1, 3]}"#, in: dir)
        #expect(!rotated.isError, "\(rotated.text)")
        let turned = try extents(ofBodyFile: "\(id).brep", in: dir)
        #expect(
            zip(after, turned).contains { abs($0 - $1) > 1 }, "rotation had no effect: \(turned)")

        let reply = try await call(
            "transform_body", #"{"bodyId": "\#(id)", "scale": "2"}"#, in: dir)
        #expect(reply.isError, "\(reply.text)")
        #expect(reply.text.contains("`scale` must be a number"), "\(reply.text)")
    }

    func triangleCount(_ reply: Reply) throws -> Int {
        try #require(try reply.object()["triangleCount"] as? Int)
    }

    @Test("generate_mesh: an integer linearDeflection and angularDeflection are applied")
    func generateMeshIntegers() async throws {
        let id = freshId("gm")
        let sphere = try #require(Shape.sphere(radius: 10))
        let dir = try makeScene([(id, sphere)])
        defer { try? FileManager.default.removeItem(at: dir) }

        let defaults = try triangleCount(
            try await call("generate_mesh", #"{"bodyId": "\#(id)"}"#, in: dir))
        let integers = try triangleCount(
            try await call(
                "generate_mesh",
                #"{"bodyId": "\#(id)", "linearDeflection": 5, "angularDeflection": 3}"#, in: dir))
        let decimals = try triangleCount(
            try await call(
                "generate_mesh",
                #"{"bodyId": "\#(id)", "linearDeflection": 5.5, "angularDeflection": 3.5}"#,
                in: dir))
        #expect(integers < defaults, "integers gave \(integers) triangles, the defaults \(defaults)")
        #expect(decimals < defaults)

        for name in ["linearDeflection", "angularDeflection"] {
            let reply = try await call(
                "generate_mesh", #"{"bodyId": "\#(id)", "\#(name)": "5"}"#, in: dir)
            #expect(reply.isError, "\(name): \(reply.text)")
            #expect(reply.text.contains("`\(name)` must be a number"), "\(reply.text)")
        }
    }

    @Test("simplify_mesh: an integer deflection, targetReduction and maxHausdorffDistance are applied")
    func simplifyMeshIntegers() async throws {
        let id = freshId("sm")
        let sphere = try #require(Shape.sphere(radius: 10))
        let dir = try makeScene([(id, sphere)])
        defer { try? FileManager.default.removeItem(at: dir) }
        let out = dir.appendingPathComponent("out.stl").path

        func before(_ extra: String) async throws -> Int {
            let reply = try await call(
                "simplify_mesh",
                #"{"bodyId": "\#(id)", "outputPath": "\#(out)", "targetReduction": 0.5\#(extra)}"#,
                in: dir)
            return try #require(try reply.object()["beforeTriangleCount"] as? Int)
        }
        let defaults = try await before("")
        let integers = try await before(#", "linearDeflection": 5, "angularDeflection": 3"#)
        #expect(integers < defaults, "integers gave \(integers) triangles, the defaults \(defaults)")

        // A reduction written as an integer was dropped, so the call said to pass one of the two.
        let whole = try await call(
            "simplify_mesh",
            #"{"bodyId": "\#(id)", "outputPath": "\#(out)", "targetReduction": 0}"#, in: dir)
        #expect(
            !whole.text.contains("Pass exactly one of targetTriangleCount or targetReduction"),
            "\(whole.text)")

        for name in ["targetReduction", "maxHausdorffDistance", "linearDeflection", "angularDeflection"] {
            let reply = try await call(
                "simplify_mesh",
                #"{"bodyId": "\#(id)", "outputPath": "\#(out)", "targetReduction": 0.5, "\#(name)": "1"}"#,
                in: dir)
            #expect(reply.isError, "\(name): \(reply.text)")
            #expect(reply.text.contains("`\(name)` must be a number"), "\(reply.text)")
        }
    }

    @Test("mirror_or_pattern: an integer totalAngle is applied, and a string is an error")
    func circularPatternTotalAngle() async throws {
        let id = freshId("cp")
        let box = try #require(Shape.box(width: 10, height: 10, depth: 10))
        let moved = try #require(box.translated(by: SIMD3(30, 0, 0)))
        let dir = try makeScene([(id, moved)])
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ManifestStore(path: dir.appendingPathComponent("manifest.json").path)

        func pattern(_ outId: String, _ angle: String) async throws -> [Double] {
            let reply = try await call(
                "mirror_or_pattern",
                #"{"bodyId": "\#(id)", "kind": "circular", "outputBodyId": "\#(outId)", "params": {"axisOrigin": [0, 0, 0], "axisDirection": [0, 0, 1], "totalCount": 3\#(angle)}}"#,
                in: dir)
            #expect(!reply.isError, "\(reply.text)")
            let file = try #require(try store.requireScene().body(withId: outId)?.file)
            return try extents(ofBodyFile: file, in: dir)
        }
        let defaults = try await pattern("by-default", "")
        let integer = try await pattern("by-integer", #", "totalAngle": 90"#)
        let decimal = try await pattern("by-decimal", #", "totalAngle": 90.5"#)
        #expect(
            zip(defaults, integer).contains { abs($0 - $1) > 1 },
            "the angle changed nothing: \(defaults) and \(integer)")
        #expect(zip(integer, decimal).allSatisfy { abs($0 - $1) < 2 }, "\(integer) and \(decimal)")

        let reply = try await call(
            "mirror_or_pattern",
            #"{"bodyId": "\#(id)", "kind": "circular", "params": {"axisOrigin": [0, 0, 0], "axisDirection": [0, 0, 1], "totalCount": 3, "totalAngle": "90"}}"#,
            in: dir)
        #expect(reply.isError, "\(reply.text)")
        #expect(reply.text.contains("`params.totalAngle` must be a number"), "\(reply.text)")
    }

    @Test("set_assembly_metadata: an integer weight is written, and a string is an error")
    func assemblyWeight() async throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("occtmcp-numarg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let box = try #require(Shape.box(width: 10, height: 10, depth: 10))
        let doc = try #require(Document.create())
        _ = doc.addShape(box)
        let step = dir.appendingPathComponent("in.step")
        try doc.writeSTEP(to: step, progress: nil)
        let out = dir.appendingPathComponent("out.xbf").path

        let written = try await call(
            "set_assembly_metadata",
            #"{"inputPath": "\#(step.path)", "outputPath": "\#(out)", "metadata": {"weight": 5}}"#,
            in: dir)
        #expect(!written.isError, "\(written.text)")
        #expect(written.text.contains("weight"), "the weight was not applied: \(written.text)")

        let reply = try await call(
            "set_assembly_metadata",
            #"{"inputPath": "\#(step.path)", "outputPath": "\#(out)", "metadata": {"weight": "5"}}"#,
            in: dir)
        #expect(reply.isError, "\(reply.text)")
        #expect(reply.text.contains("`metadata.weight` must be a number"), "\(reply.text)")
    }

    // MARK: - The wire

    @Test("a client's integer minArea filters on the connected server")
    func integerBoundOverTheTransport() async throws {
        let id = freshId("wr")
        let dir = try makeBoxScene(id: id)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()
        let server = await makeOCCTMCPServer(outputDirectory: dir)
        try await server.start(transport: serverTransport)
        let client = Client(name: "numeric-arguments", version: "1")
        _ = try await client.connect(transport: clientTransport)

        let (content, isError) = try await client.callTool(
            name: "query_topology",
            arguments: [
                "bodyId": .string(id), "entity": .string("face"),
                "filter": .object(["minArea": .int(250)]),
            ])
        guard case .text(let text, _, _)? = content.first else {
            Issue.record("no text content: \(content)")
            return
        }
        #expect(isError != true, "\(text)")
        let object = try #require(
            try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect((object["results"] as? [Any])?.count == 4)
    }

    @Test("a number written as 250.0 reads the same as 250 and as 250.5 does")
    func everyNumberFormReadsAsANumber() throws {
        let decoded = try arguments(#"{"integer": 250, "whole": 250.0, "decimal": 250.5}"#)
        #expect(decoded["integer"]?.numberValue == 250)
        #expect(decoded["whole"]?.numberValue == 250)
        #expect(decoded["decimal"]?.numberValue == 250.5)
    }
}
