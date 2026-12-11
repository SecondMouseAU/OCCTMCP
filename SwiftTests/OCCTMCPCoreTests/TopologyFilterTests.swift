// TopologyFilterTests (SecondMouseAU/OCCTMCP#312): query_topology took four of the six filter
// keys select_topology takes, and answered every entity for a filter that used the other three,
// as if it had no filter. Both tools now read and apply one filter type. Every case runs the
// tool through `dispatch` with arguments decoded from JSON text, as a client's request arrives.

import Foundation
import MCP
import OCCTSwift
import Testing

@testable import OCCTMCPCore

@Suite("query_topology and select_topology share one filter (SecondMouseAU/OCCTMCP#312)", .serialized)
struct TopologyFilterTests {

    typealias Harness = TopologyToolHarness

    /// The cylinder as body `cyl`, and a 10 x 20 x 30 box as body `box`.
    func scene() throws -> URL {
        try Harness.makeScene([("cyl", try Harness.cylinder()), ("box", try Harness.box())])
    }

    func rows(
        _ entity: String, _ filter: String, body: String = "cyl", in dir: URL
    ) async throws -> [[String: Any]] {
        try await Harness.query(body, entity, #""filter": \#(filter)"#, in: dir).rows("results")
    }

    func number(_ row: [String: Any], _ key: String, _ at: Int) throws -> Double {
        let values = try #require(row[key] as? [Double], "no `\(key)` in \(row)")
        return values[at]
    }

    // MARK: - the edge keys on the cylinder (the issue's first criterion)

    @Test("minLength 30 keeps the two circles and maxLength 30 the seam only")
    func edgeLengthBounds() async throws {
        let dir = try scene()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Positive control: the cylinder has three edges, the answer a dropped bound would give.
        let all = try await rows("edge", "{}", in: dir)
        try #require(all.count == 3, "\(all)")

        let long = try await rows("edge", #"{"minLength": 30}"#, in: dir)
        #expect(long.count == 2, "\(long)")
        #expect(long.allSatisfy { $0["curveType"] as? String == "circle" }, "\(long)")

        let short = try await rows("edge", #"{"maxLength": 30}"#, in: dir)
        try #require(short.count == 1, "\(short)")
        #expect(short[0]["curveType"] as? String == "line", "\(short)")
        // The seam runs from (10, 0, 0) to (10, 0, 20).
        let ends = try #require(short[0]["endpoints"] as? [[Double]])
        try #require(ends.count == 2, "\(ends)")
        #expect(ends.allSatisfy { abs($0[0] - 10) < 1e-6 && abs($0[1]) < 1e-6 }, "\(ends)")
        #expect(Set(ends.map { Int($0[2].rounded()) }) == [0, 20], "\(ends)")
    }

    struct LengthCase: Sendable, CustomTestStringConvertible {
        let filter: String
        let expected: Int
        var testDescription: String { "\(filter) keeps \(expected)" }
    }

    /// The cylinder's edge lengths are 20 (the seam) and 62.83 (two circles). Each bound below
    /// keeps a different count, and a bound that is dropped keeps all three.
    static let lengthCases: [LengthCase] = [
        LengthCase(filter: "{}", expected: 3),
        LengthCase(filter: #"{"minLength": 100}"#, expected: 0),
        LengthCase(filter: #"{"maxLength": 1}"#, expected: 0),
        LengthCase(filter: #"{"minLength": 19.99}"#, expected: 3),
        LengthCase(filter: #"{"minLength": 20.01}"#, expected: 2),
        LengthCase(filter: #"{"minLength": 62.9}"#, expected: 0),
        LengthCase(filter: #"{"maxLength": 62.8}"#, expected: 1),
        LengthCase(filter: #"{"maxLength": 62.9}"#, expected: 3),
        LengthCase(filter: #"{"minLength": 30, "maxLength": 70}"#, expected: 2),
        LengthCase(filter: #"{"minLength": 30, "maxLength": 40}"#, expected: 0),
        // The ends of the integer range are bounds, not traps or dropped bounds.
        LengthCase(filter: #"{"minLength": 9223372036854775807}"#, expected: 0),
        LengthCase(filter: #"{"maxLength": -9223372036854775808}"#, expected: 0),
        LengthCase(filter: #"{"minLength": null, "maxLength": null}"#, expected: 3),
        // `curveType` still combines with a length bound.
        LengthCase(filter: #"{"curveType": "circle", "maxLength": 30}"#, expected: 0),
        LengthCase(filter: #"{"curveType": "line", "maxLength": 30}"#, expected: 1),
    ]

    @Test("the length bounds filter the cylinder's edges", arguments: lengthCases)
    func lengthBounds(_ c: LengthCase) async throws {
        let dir = try scene()
        defer { try? FileManager.default.removeItem(at: dir) }
        let found = try await rows("edge", c.filter, in: dir)
        #expect(found.count == c.expected, "\(c.filter): \(found)")
    }

    // MARK: - the face keys on the cylinder (the issue's second criterion)

    func caps(
        _ direction: String, tolerance: String? = nil, in dir: URL
    ) async throws -> [[String: Any]] {
        let extra = tolerance.map { #", "normalTolerance": \#($0)"# } ?? ""
        return try await rows("face", #"{"normalDirection": \#(direction)\#(extra)}"#, in: dir)
    }

    @Test("normalDirection +z keeps the top cap and -z the bottom cap")
    func normalDirectionPicksACap() async throws {
        let dir = try scene()
        defer { try? FileManager.default.removeItem(at: dir) }

        let all = try await rows("face", "{}", in: dir)
        try #require(all.count == 3, "control: the cylinder has a wall and two caps: \(all)")

        for tolerance in [nil, "0.01", "0.001"] {
            let top = try await caps("[0, 0, 1]", tolerance: tolerance, in: dir)
            try #require(top.count == 1, "+z, tolerance \(tolerance ?? "default"): \(top)")
            #expect(abs(try number(top[0], "center", 2) - 20) < 1e-6, "the top cap is at z = 20")
            #expect(abs(try number(top[0], "normal", 2) - 1) < 1e-6)

            let bottom = try await caps("[0, 0, -1]", tolerance: tolerance, in: dir)
            try #require(bottom.count == 1, "-z, tolerance \(tolerance ?? "default"): \(bottom)")
            #expect(abs(try number(bottom[0], "center", 2)) < 1e-6, "the bottom cap is at z = 0")
            #expect(abs(try number(bottom[0], "normal", 2) + 1) < 1e-6)
        }
        // The direction is normalised, so its length does not matter.
        let scaled = try await caps("[0, 0, 40]", in: dir)
        try #require(scaled.count == 1, "\(scaled)")
        #expect(abs(try number(scaled[0], "center", 2) - 20) < 1e-6)
    }

    @Test("normalTolerance is a tolerance on |cos - 1|, and is read")
    func normalToleranceIsRead() async throws {
        let dir = try scene()
        defer { try? FileManager.default.removeItem(at: dir) }

        // A direction at 45 degrees to the top cap's normal: |cos - 1| is 0.2929.
        let slanted = "[0, 1, 1]"
        let none = try await caps(slanted, in: dir)
        #expect(none.isEmpty, "the default tolerance 0.01 keeps nothing: \(none)")
        let tight = try await caps(slanted, tolerance: "0.2", in: dir)
        #expect(tight.isEmpty, "0.2 is below 0.2929: \(tight)")
        let loose = try await caps(slanted, tolerance: "0.3", in: dir)
        try #require(loose.count == 1, "0.3 is above 0.2929: \(loose)")
        #expect(abs(try number(loose[0], "center", 2) - 20) < 1e-6, "the top cap")
        // An integer tolerance reads as a tolerance, and 2 admits every face (|cos - 1| <= 2).
        let widest = try await caps(slanted, tolerance: "2", in: dir)
        #expect(widest.count == 3, "\(widest)")
    }

    @Test("a direction too small or too large to normalise as written is still a direction")
    func extremeDirections() async throws {
        let dir = try scene()
        defer { try? FileManager.default.removeItem(at: dir) }
        // The first two point along +z, so they keep the top cap. The third points between +x
        // and +z, which no face of a cylinder does, so it keeps none: a direction that failed
        // to normalise would give a NaN cosine, and a NaN cosine keeps every face.
        let cases: [(direction: String, expected: Int)] = [
            ("[0, 0, 1e-200]", 1), ("[0, 0, 1e200]", 1), ("[1e-300, 0, 1e-300]", 0),
        ]
        for c in cases {
            let found = try await caps(c.direction, in: dir)
            #expect(found.count == c.expected, "\(c.direction): \(found)")
        }
    }

    // MARK: - a key that does not apply to the entity (SecondMouseAU/OCCTMCP#326)

    /// A value each key takes, so that only the entity it is sent for can be at fault.
    static let sample: [String: String] = [
        "surfaceType": #""plane""#, "curveType": #""line""#, "minArea": "1", "maxArea": "1e9",
        "minLength": "1", "maxLength": "1e9", "normalDirection": "[0, 0, 1]",
        "normalTolerance": "0.1",
    ]

    /// The keys that apply to each entity, written out here and not read from the filter.
    static let applicable: [String: [String]] = [
        "face": ["surfaceType", "minArea", "maxArea", "normalDirection", "normalTolerance"],
        "edge": ["curveType", "minLength", "maxLength"],
        "vertex": [],
        "body": [],
    ]

    struct Refusal: Sendable, CustomTestStringConvertible {
        let tool: String
        let entity: String
        let key: String
        var testDescription: String { "\(tool) \(entity) \(key)" }
    }

    static let refusals: [Refusal] = ["query_topology", "select_topology"].flatMap { tool in
        // `body` is a kind only select_topology takes.
        let entities = ["face", "edge", "vertex"] + (tool == "select_topology" ? ["body"] : [])
        return entities.flatMap { entity in
            sample.keys.sorted().filter { !applicable[entity, default: []].contains($0) }
                .map { Refusal(tool: tool, entity: entity, key: $0) }
        }
    }

    func ask(
        _ tool: String, _ entity: String, _ members: String, in dir: URL
    ) async throws -> Harness.Reply {
        tool == "query_topology"
            ? try await Harness.query("cyl", entity, members, in: dir)
            : try await Harness.select("cyl", entity, members, in: dir)
    }

    @Test("a key that does not apply to the entity is an error naming both", arguments: refusals)
    func inapplicableKeyIsRefused(_ c: Refusal) async throws {
        let dir = try scene()
        defer { try? FileManager.default.removeItem(at: dir) }
        let value = try #require(Self.sample[c.key])
        let reply = try await ask(c.tool, c.entity, #""filter": {"\#(c.key)": \#(value)}"#, in: dir)
        let article = c.entity == "edge" ? "an" : "a"
        #expect(reply.isError, "accepted: \(reply.text)")
        #expect(
            reply.text.hasPrefix(
                "\(c.tool): `filter.\(c.key)` does not apply to \(article) \(c.entity). "),
            "\(reply.text)")
    }

    @Test(
        "the error says what the entity takes, and names every key at fault",
        arguments: ["query_topology", "select_topology"])
    func refusalText(_ tool: String) async throws {
        let dir = try scene()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cases: [(entity: String, filter: String, says: String)] = [
            (
                "face", #"{"minLength": 30}"#,
                "`filter.minLength` does not apply to a face. A face takes surfaceType, minArea,"
                    + " maxArea, normalDirection and normalTolerance."
            ),
            (
                "edge", #"{"normalTolerance": 0.2, "minArea": 1, "minLength": 1}"#,
                "`filter.minArea` and `filter.normalTolerance` do not apply to an edge. An edge"
                    + " takes curveType, minLength and maxLength."
            ),
            (
                "vertex", #"{"surfaceType": "plane", "curveType": "line", "minArea": 1}"#,
                "`filter.surfaceType`, `filter.curveType` and `filter.minArea` do not apply to a"
                    + " vertex. A vertex takes no filter key."
            ),
            // Which entity takes the key comes before what is wrong with its value.
            (
                "face", #"{"minLength": "30"}"#,
                "`filter.minLength` does not apply to a face. A face takes surfaceType, minArea,"
                    + " maxArea, normalDirection and normalTolerance."
            ),
        ]
        for c in cases {
            let reply = try await ask(tool, c.entity, #""filter": \#(c.filter)"#, in: dir)
            #expect(reply.isError)
            #expect(reply.text == "\(tool): \(c.says)", "\(reply.text)")
        }
    }

    @Test(
        "a key that is null is not sent, whatever the entity, and nor is an empty filter",
        arguments: ["query_topology", "select_topology"])
    func nullKeyIsAbsent(_ tool: String) async throws {
        let dir = try scene()
        defer { try? FileManager.default.removeItem(at: dir) }
        let rows = tool == "query_topology" ? "results" : "selections"
        let members = Self.sample.keys.sorted().map { "\"\($0)\": null" }
        let nulls = "{\(members.joined(separator: ", "))}"
        for (entity, count) in [("face", 3), ("edge", 3), ("vertex", 2)] {
            for filter in [nulls, "{}", "null"] {
                let reply = try await ask(tool, entity, #""filter": \#(filter)"#, in: dir)
                #expect(try reply.rows(rows).count == count, "\(entity) \(filter): \(reply.text)")
            }
        }
        // A null key beside one that applies leaves that one applied.
        let reply = try await ask(
            tool, "edge", #""filter": {"minLength": 30, "minArea": null}"#, in: dir)
        #expect(try reply.rows(rows).count == 2, "\(reply.text)")
    }

    @Test("an unknown entity is still reported as one when a filter comes with it")
    func unknownEntityWithAFilter() async throws {
        let dir = try scene()
        defer { try? FileManager.default.removeItem(at: dir) }
        let filter = #""filter": {"minArea": 1}"#
        for entity in ["body", "solid"] {
            let reply = try await Harness.query("cyl", entity, filter, in: dir)
            #expect(reply.isError, "\(reply.text)")
            #expect(reply.text.contains("Unknown entity '\(entity)'"), "\(reply.text)")
        }
        let reply = try await Harness.select("cyl", "solid", filter, in: dir)
        #expect(reply.isError && reply.text.contains("Unknown kind 'solid'"), "\(reply.text)")
    }

    // MARK: - the two tools answer the same entities

    /// A fingerprint of a face or an edge that both tools carry and that does not depend on the
    /// index space they number by (a selection's graph index against the enumeration index).
    func fingerprint(_ row: [String: Any], kind: String) throws -> String {
        func digits(_ values: [Double]) -> String {
            values.map { String(format: "%.5f", $0 + 0) }.joined(separator: ",")
        }
        if kind == "face" {
            let center = try #require(row["center"] as? [Double], "no center in \(row)")
            let area = try #require(row["area"] as? Double, "no area in \(row)")
            return "face \(digits(center)) \(digits([area]))"
        }
        let ends = try #require(row["endpoints"] as? [[Double]], "no endpoints in \(row)")
        return "edge \(digits(ends[0])) \(digits(ends[1]))"
    }

    static let faceFilters = [
        "{}", #"{"surfaceType": "plane"}"#, #"{"surfaceType": "cylinder"}"#,
        #"{"minArea": 300}"#, #"{"maxArea": 300}"#, #"{"minArea": 300, "maxArea": 1300}"#,
        #"{"normalDirection": [0, 0, 1]}"#, #"{"normalDirection": [1, 0, 0]}"#,
        #"{"normalDirection": [0, 0, -1], "normalTolerance": 0.001}"#,
        #"{"normalDirection": [0, 1, 1], "normalTolerance": 0.3}"#,
        #"{"normalDirection": [0, 0, 1], "normalTolerance": 2}"#,
        #"{"surfaceType": "plane", "normalDirection": [0, 0, 1]}"#,
    ]

    static let edgeFilters = [
        "{}", #"{"curveType": "line"}"#, #"{"curveType": "circle"}"#,
        #"{"minLength": 30}"#, #"{"maxLength": 30}"#, #"{"minLength": 15, "maxLength": 25}"#,
        #"{"minLength": 100}"#, #"{"minLength": 10, "maxLength": 20}"#,
        #"{"curveType": "line", "minLength": 25}"#,
    ]

    @Test("both tools answer the same faces for the same filter", arguments: ["cyl", "box"], faceFilters)
    func sameFaces(_ body: String, _ filter: String) async throws {
        let dir = try scene()
        defer { try? FileManager.default.removeItem(at: dir) }
        let queried = try await Harness.query(body, "face", #""filter": \#(filter)"#, in: dir)
            .rows("results")
        let selected = try await Harness.select(body, "face", #""filter": \#(filter)"#, in: dir)
            .rows("selections")
        let fromQuery = try queried.map { try fingerprint($0, kind: "face") }.sorted()
        let fromSelect = try selected.map {
            try fingerprint(
                try #require($0["anchor"] as? [String: Any], "no anchor in \($0)"), kind: "face")
        }.sorted()
        #expect(fromQuery == fromSelect, "\(body) \(filter)\nquery:  \(fromQuery)\nselect: \(fromSelect)")
    }

    @Test("both tools answer the same edges for the same filter", arguments: ["cyl", "box"], edgeFilters)
    func sameEdges(_ body: String, _ filter: String) async throws {
        let dir = try scene()
        defer { try? FileManager.default.removeItem(at: dir) }
        let queried = try await Harness.query(body, "edge", #""filter": \#(filter)"#, in: dir)
            .rows("results")
        let selected = try await Harness.select(body, "edge", #""filter": \#(filter)"#, in: dir)
            .rows("selections")
        let fromQuery = try queried.map { try fingerprint($0, kind: "edge") }.sorted()
        let fromSelect = try selected.map {
            try fingerprint(
                try #require($0["anchor"] as? [String: Any], "no anchor in \($0)"), kind: "edge")
        }.sorted()
        #expect(fromQuery == fromSelect, "\(body) \(filter)\nquery:  \(fromQuery)\nselect: \(fromSelect)")
    }

    @Test("the filters compared are not all the same answer, and each tool lists the whole body")
    func comparisonIsNotVacuous() async throws {
        let dir = try scene()
        defer { try? FileManager.default.removeItem(at: dir) }
        // On the box the filters split six faces and twelve edges into several different sizes.
        var faceSizes: Set<Int> = []
        for filter in Self.faceFilters {
            faceSizes.insert(try await rows("face", filter, body: "box", in: dir).count)
        }
        var edgeSizes: Set<Int> = []
        for filter in Self.edgeFilters {
            edgeSizes.insert(try await rows("edge", filter, body: "box", in: dir).count)
        }
        #expect(faceSizes.contains(6) && faceSizes.count >= 4, "face answers: \(faceSizes.sorted())")
        #expect(edgeSizes.contains(12) && edgeSizes.count >= 4, "edge answers: \(edgeSizes.sorted())")
    }

    @Test("both tools list every vertex for a filter of null keys")
    func sameVertices() async throws {
        let dir = try scene()
        defer { try? FileManager.default.removeItem(at: dir) }
        let filter = #""filter": {"minArea": null, "minLength": null, "surfaceType": null}"#
        let queried = try await Harness.query("box", "vertex", filter, in: dir).rows("results")
        let selected = try await Harness.select("box", "vertex", filter, in: dir)
            .rows("selections")
        #expect(queried.count == 8 && selected.count == 8)
    }

    // MARK: - one type, one reader

    @Test("query_topology's filter type is select_topology's")
    func oneFilterType() {
        #expect(IntrospectionTools.TopologyFilter.self == SelectionTools.Filter.self)
    }

    @Test("the reader builds the filter from all eight keys and normalises the direction")
    func readerReadsEveryKey() throws {
        let members: [String: Value] = [
            "surfaceType": "plane", "curveType": "line", "minArea": 1, "maxArea": 2.5,
            "minLength": 3, "maxLength": 4.5, "normalDirection": [0, 0, 40],
            "normalTolerance": 0.2,
        ]
        let filter = try SelectionTools.Filter.read(.object(members), entity: nil)
        #expect(
            filter
                == SelectionTools.Filter(
                    surfaceType: "plane", curveType: "line", minArea: 1, maxArea: 2.5,
                    minLength: 3, maxLength: 4.5, normalDirection: SIMD3(0, 0, 1),
                    normalTolerance: 0.2))
    }

    @Test("an absent, null or empty filter is no filter")
    func readerDefaults() throws {
        let none = SelectionTools.Filter()
        #expect(try SelectionTools.Filter.read(nil, entity: "face") == none)
        #expect(try SelectionTools.Filter.read(.null, entity: "edge") == none)
        #expect(try SelectionTools.Filter.read(.object([:]), entity: "vertex") == none)
    }

    @Test("a key that is none of the eight is an error naming it and listing the eight", arguments: ["query_topology", "select_topology"], ["face", "edge", "vertex"])
    func unknownKey(_ tool: String, _ entity: String) async throws {
        let dir = try scene()
        defer { try? FileManager.default.removeItem(at: dir) }
        // `minlength` is `minLength` in the wrong case: before this a misspelt key answered the
        // whole body, which read as the filtered answer.
        for filter in [#"{"minlength": 30}"#, #"{"minLength": 30, "bogus": 1}"#] {
            let reply =
                tool == "query_topology"
                ? try await Harness.query("cyl", entity, #""filter": \#(filter)"#, in: dir)
                : try await Harness.select("cyl", entity, #""filter": \#(filter)"#, in: dir)
            #expect(reply.isError, "accepted \(filter): \(reply.text)")
            #expect(reply.text.hasPrefix("\(tool): `filter` takes no argument named `"), "\(reply.text)")
            #expect(reply.text.contains(filter.contains("bogus") ? "`bogus`" : "`minlength`"))
            for key in SelectionTools.Filter.keys {
                #expect(reply.text.contains(key), "the error should list \(key): \(reply.text)")
            }
        }
        // Control: a key of the entity, spelt right, is accepted.
        let right = ["face": #"{"minArea": 30}"#, "edge": #"{"minLength": 30}"#, "vertex": "{}"]
        let kept = right[entity, default: "{}"]
        let fine = try await ask(tool, entity, #""filter": \#(kept)"#, in: dir)
        #expect(!fine.isError, "\(fine.text)")
    }

    @Test("the keys the reader accepts are the eight the tools document")
    func keysAreTheEight() {
        #expect(
            Set(SelectionTools.Filter.keys)
                == [
                    "surfaceType", "curveType", "minArea", "maxArea", "minLength", "maxLength",
                    "normalDirection", "normalTolerance",
                ])
        #expect(SelectionTools.Filter.keys.count == 8)
    }

    @Test("a range with its minimum above its maximum keeps nothing, and says so")
    func emptyRangeIsAnAnswer() async throws {
        let dir = try scene()
        defer { try? FileManager.default.removeItem(at: dir) }
        // Positive control: each bound alone keeps something.
        let low = try await Harness.query("box", "face", #""filter": {"minArea": 100}"#, in: dir).object()
        #expect((low["matched"] as? Int ?? 0) > 0)
        let empty = try await Harness.query(
            "box", "face", #""filter": {"minArea": 500, "maxArea": 100}"#, in: dir
        ).object()
        #expect(empty["matched"] as? Int == 0 && (empty["results"] as? [Any])?.isEmpty == true)
        let emptySelect = try await Harness.select(
            "box", "edge", #""filter": {"minLength": 25, "maxLength": 15}"#, in: dir
        ).object()
        #expect(emptySelect["matched"] as? Int == 0)
    }

    @Test("the matchers keep a face or an edge only when every key given holds")
    func matchers() {
        let filter = SelectionTools.Filter(
            surfaceType: "plane", minArea: 10, maxArea: 20, normalDirection: SIMD3(0, 0, 1))
        let up = SIMD3<Double>(0, 0, 1)
        #expect(filter.matchesFace(surfaceType: "plane", area: 15, normal: up))
        #expect(filter.matchesFace(surfaceType: "plane", area: 10, normal: up), "minArea is inclusive")
        #expect(filter.matchesFace(surfaceType: "plane", area: 20, normal: up), "maxArea is inclusive")
        #expect(!filter.matchesFace(surfaceType: "cylinder", area: 15, normal: up))
        #expect(!filter.matchesFace(surfaceType: "plane", area: 9.99, normal: up))
        #expect(!filter.matchesFace(surfaceType: "plane", area: 20.01, normal: up))
        #expect(!filter.matchesFace(surfaceType: "plane", area: 15, normal: SIMD3(0, 0, -1)))
        // A face whose normal cannot be evaluated, or is zero or not finite, does not match a
        // direction: it cannot be said to point that way. A NaN cosine used to keep it.
        #expect(!filter.matchesFace(surfaceType: "plane", area: 15, normal: nil))
        #expect(!filter.matchesFace(surfaceType: "plane", area: 15, normal: SIMD3(0, 0, 0)))
        #expect(!filter.matchesFace(surfaceType: "plane", area: 15, normal: SIMD3(.nan, 0, 1)))
        #expect(!filter.matchesFace(surfaceType: "plane", area: 15, normal: SIMD3(0, 0, .infinity)))
        // Without a direction, the normal is not looked at.
        let noDirection = SelectionTools.Filter(surfaceType: "plane")
        #expect(noDirection.matchesFace(surfaceType: "plane", area: 15, normal: nil))

        let edges = SelectionTools.Filter(curveType: "line", minLength: 5, maxLength: 9)
        #expect(edges.matchesEdge(curveType: "line", length: 5))
        #expect(edges.matchesEdge(curveType: "line", length: 9))
        #expect(!edges.matchesEdge(curveType: "circle", length: 7))
        #expect(!edges.matchesEdge(curveType: "line", length: 4.99))
        #expect(!edges.matchesEdge(curveType: "line", length: 9.01))
    }

    @Test("a measurement a key does not need is not taken")
    func unusedMeasurementsAreNotTaken() {
        var areaTaken = false
        var normalTaken = false
        var lengthTaken = false
        let none = SelectionTools.Filter(surfaceType: "plane", curveType: "line")
        // Not inside `#expect`: the macro evaluates its call's arguments to describe a failure.
        let faceKept = none.matchesFace(
            surfaceType: "plane", area: { areaTaken = true; return 1 }(),
            normal: { normalTaken = true; return nil }())
        let edgeKept = none.matchesEdge(
            curveType: "line", length: { lengthTaken = true; return 1 }())
        #expect(faceKept && edgeKept)
        #expect(!areaTaken && !normalTaken && !lengthTaken)

        // Positive control: a filter that does need them takes them.
        let bounded = SelectionTools.Filter(
            minArea: 0, minLength: 0, normalDirection: SIMD3(0, 0, 1))
        _ = bounded.matchesFace(
            surfaceType: "plane", area: { areaTaken = true; return 1 }(),
            normal: { normalTaken = true; return nil }())
        _ = bounded.matchesEdge(curveType: "line", length: { lengthTaken = true; return 1 }())
        #expect(areaTaken && normalTaken && lengthTaken)
    }

    // MARK: - a key of the wrong type

    struct BadKey: Sendable, CustomTestStringConvertible {
        let entity: String
        let filter: String
        let says: String
        var testDescription: String { "\(entity) \(filter)" }
    }

    static let badKeys: [BadKey] = [
        BadKey(entity: "face", filter: #"{"surfaceType": 5}"#, says: "`filter.surfaceType` must be a string"),
        BadKey(entity: "edge", filter: #"{"curveType": true}"#, says: "`filter.curveType` must be a string"),
        BadKey(entity: "face", filter: #"{"normalDirection": "z"}"#, says: "`filter.normalDirection` must be an array of three numbers"),
        BadKey(entity: "face", filter: #"{"normalDirection": [0, 0]}"#, says: "`filter.normalDirection` must be an array of three numbers"),
        BadKey(entity: "face", filter: #"{"normalDirection": [0, 0, 1, 0]}"#, says: "`filter.normalDirection` must be an array of three numbers"),
        BadKey(entity: "face", filter: #"{"normalDirection": [0, 0, "1"]}"#, says: "`filter.normalDirection` must be an array of three numbers"),
        BadKey(entity: "face", filter: #"{"normalDirection": [0, 0, null]}"#, says: "`filter.normalDirection` must be an array of three numbers"),
        BadKey(entity: "face", filter: #"{"normalDirection": [0, 0, 0]}"#, says: "`filter.normalDirection` must not be the zero vector"),
        BadKey(entity: "face", filter: #"{"normalDirection": [0, -0.0, 0.0]}"#, says: "`filter.normalDirection` must not be the zero vector"),
        BadKey(entity: "edge", filter: #"{"minLength": "30"}"#, says: "`filter.minLength` must be a number"),
        BadKey(entity: "edge", filter: #"{"maxLength": [30]}"#, says: "`filter.maxLength` must be a number"),
        BadKey(entity: "face", filter: #"{"normalTolerance": true}"#, says: "`filter.normalTolerance` must be a number"),
        BadKey(entity: "face", filter: #"{"normalDirection": [0, 0, 1], "normalTolerance": -0.01}"#, says: "`filter.normalTolerance` must not be negative"),
        BadKey(entity: "face", filter: #"{"normalDirection": [0, 0, 1], "normalTolerance": -9223372036854775808}"#, says: "`filter.normalTolerance` must not be negative"),
        BadKey(entity: "face", filter: #"{"normalTolerance": 0.2}"#, says: "`filter.normalTolerance` is a tolerance on `filter.normalDirection`, which was not given"),
        BadKey(entity: "face", filter: #"{"normalDirection": null, "normalTolerance": 0}"#, says: "`filter.normalTolerance` is a tolerance on `filter.normalDirection`, which was not given"),
    ]

    @Test("a key of the wrong type is an error naming it, in both tools", arguments: badKeys, ["query_topology", "select_topology"])
    func wrongTypeKeys(_ bad: BadKey, _ tool: String) async throws {
        let dir = try scene()
        defer { try? FileManager.default.removeItem(at: dir) }
        let reply =
            tool == "query_topology"
            ? try await Harness.query("cyl", bad.entity, #""filter": \#(bad.filter)"#, in: dir)
            : try await Harness.select("cyl", bad.entity, #""filter": \#(bad.filter)"#, in: dir)
        #expect(reply.isError, "accepted \(bad.filter): \(reply.text)")
        #expect(reply.text.hasPrefix("\(tool): "), "\(reply.text)")
        #expect(reply.text.contains(bad.says), "\(bad.filter): \(reply.text)")
    }

    @Test("a direction with a NaN or infinite component is an error, never a filter that keeps all")
    func nonFiniteDirection() async throws {
        let dir = try scene()
        defer { try? FileManager.default.removeItem(at: dir) }
        // JSON text cannot carry one, but a host that calls dispatch in process can. Normalised,
        // NaN makes `cos` NaN, and `NaN > tolerance` is false, so every face would be kept.
        for tool in ["query_topology", "select_topology"] {
            for component in [Double.nan, .infinity, -.infinity] {
                let arguments: [String: Value] = [
                    "bodyId": "cyl", "entity": "face", "kind": "face",
                    "filter": ["normalDirection": [0, 0, .double(component)]],
                ]
                let reply = await Harness.call(tool, arguments, in: dir)
                #expect(reply.isError, "\(tool) accepted \(component): \(reply.text)")
                #expect(
                    reply.text.contains("`filter.normalDirection` must be an array of three numbers"),
                    "\(reply.text)")
            }
        }
    }

    // MARK: - what the descriptions say

    func properties(_ name: String) throws -> (description: String, filter: String) {
        let tool = try #require(catalogTools().first { $0.name == name }, "\(name)")
        let schema = try #require(tool.inputSchema.objectValue?["properties"]?.objectValue)
        let filter = try #require(schema["filter"]?.objectValue?["description"]?.stringValue)
        return (try #require(tool.description), filter)
    }

    @Test("both tools list the keys of each entity in the filter's schema", arguments: ["query_topology", "select_topology"])
    func schemasListEveryKey(_ name: String) throws {
        let filter = try properties(name).filter
        for key in [
            "surfaceType", "minArea", "maxArea", "normalDirection", "normalTolerance",
            "curveType", "minLength", "maxLength",
        ] {
            #expect(filter.contains(key), "\(name): the filter schema lacks \(key): \(filter)")
        }
        #expect(filter.contains("face:") && filter.contains("edge:"), "\(filter)")
        #expect(filter.contains("vertex"), "it should say no key applies to a vertex: \(filter)")
    }

    @Test("both descriptions say which keys apply to which entity", arguments: ["query_topology", "select_topology"])
    func descriptionsSayWhichKeysApply(_ name: String) throws {
        let text = try properties(name).description
        #expect(text.contains(SelectionTools.Filter.keysByEntity), "\(name)")
    }

    @Test("the sentence names every key under its entity, and the tolerance as |cos - 1|")
    func theSentenceIsComplete() {
        let sentence = SelectionTools.Filter.keysByEntity
        #expect(
            sentence.contains(
                "face takes surfaceType, minArea, maxArea, normalDirection and normalTolerance;"))
        #expect(sentence.contains("edge takes curveType, minLength and maxLength;"))
        #expect(sentence.contains("vertex takes none."))
        #expect(
            sentence.contains(
                "A key for another entity is an error unless it is null, and so is a key that is"
                    + " none of these."
            ))
        #expect(sentence.contains("tolerance on |cos - 1|"))
        #expect(sentence.contains("0.01 when omitted, not an angle."))
        #expect(
            SelectionTools.Filter.defaultNormalTolerance == 0.01,
            "the sentence and the default must agree")
    }
}
