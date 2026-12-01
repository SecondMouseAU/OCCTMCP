// TopologyMatchedTests (SecondMouseAU/OCCTMCP#315): query_topology and select_topology said how
// many entities the body has (`total`) and whether `limit` cut the answer (`truncated`), but not
// how many matched the filter, so an agent could not size the rest of a truncated match without
// fetching it. Both now answer `matched`, the count of entities that passed the filter before
// `limit` applied. Every case runs the tool through `dispatch` with JSON-text arguments.

import Foundation
import MCP
import OCCTSwift
import Testing

@testable import OCCTMCPCore

@Suite("query_topology and select_topology answer matched (SecondMouseAU/OCCTMCP#315)", .serialized)
struct TopologyMatchedTests {

    typealias Harness = TopologyToolHarness

    /// The tool, how it names the entity argument, and the key its answer lists the entities under.
    struct Tool: Sendable, CustomTestStringConvertible {
        let name: String
        let entityKey: String
        let rowsKey: String
        var testDescription: String { name }

        static let query = Tool(name: "query_topology", entityKey: "entity", rowsKey: "results")
        static let select = Tool(name: "select_topology", entityKey: "kind", rowsKey: "selections")
        static let both = [query, select]
    }

    struct Answer {
        let rows: Int
        let total: Int
        let matched: Int
        let truncated: Bool
        let object: [String: Any]
    }

    func scene() throws -> URL {
        try Harness.makeScene([("cyl", try Harness.cylinder()), ("box", try Harness.box())])
    }

    func ask(
        _ tool: Tool, _ body: String, _ entity: String, _ members: String = "", in dir: URL
    ) async throws -> Answer {
        let extra = members.isEmpty ? "" : ", \(members)"
        let reply = try await Harness.call(
            tool.name, #"{"bodyId": "\#(body)", "\#(tool.entityKey)": "\#(entity)"\#(extra)}"#,
            in: dir)
        let object = try reply.object()
        return Answer(
            rows: try #require((object[tool.rowsKey] as? [Any])?.count, "\(reply.text)"),
            total: try #require(object["total"] as? Int, "\(reply.text)"),
            matched: try #require(object["matched"] as? Int, "no `matched` in \(reply.text)"),
            truncated: try #require(object["truncated"] as? Bool, "\(reply.text)"),
            object: object)
    }

    // MARK: - the issue's criteria

    @Test("a filter that keeps 2 of 3 faces, with limit 1: total 3, matched 2, one row, truncated", arguments: Tool.both)
    func matchedIsTheMatchBeforeTheLimit(_ tool: Tool) async throws {
        let dir = try scene()
        defer { try? FileManager.default.removeItem(at: dir) }
        let answer = try await ask(
            tool, "cyl", "face", #""filter": {"surfaceType": "plane"}, "limit": 1"#, in: dir)
        #expect(answer.total == 3)
        #expect(answer.matched == 2, "the two caps are planes: \(answer.object)")
        #expect(answer.rows == 1)
        #expect(answer.truncated)

        // The full match is what `matched` said: raising the limit returns exactly that many.
        let all = try await ask(
            tool, "cyl", "face", #""filter": {"surfaceType": "plane"}"#, in: dir)
        #expect(all.rows == answer.matched && all.matched == answer.matched && !all.truncated)
    }

    @Test("with no filter matched equals total, for every kind of entity", arguments: Tool.both, ["cyl", "box"])
    func noFilterMatchesEverything(_ tool: Tool, _ body: String) async throws {
        let dir = try scene()
        defer { try? FileManager.default.removeItem(at: dir) }
        let counts = ["cyl": (face: 3, edge: 3, vertex: 2), "box": (face: 6, edge: 12, vertex: 8)]
        let expected = try #require(counts[body])
        for (entity, count) in [
            ("face", expected.face), ("edge", expected.edge), ("vertex", expected.vertex),
        ] {
            let answer = try await ask(tool, body, entity, in: dir)
            #expect(answer.total == count, "\(body) \(entity)")
            #expect(answer.matched == answer.total, "\(body) \(entity): \(answer.object)")
        }
    }

    @Test("a filter that keeps nothing matches 0 and is not truncated", arguments: Tool.both)
    func nothingMatched(_ tool: Tool) async throws {
        let dir = try scene()
        defer { try? FileManager.default.removeItem(at: dir) }
        let answer = try await ask(
            tool, "box", "face", #""filter": {"minArea": 100000}, "limit": 1"#, in: dir)
        #expect(answer.matched == 0 && answer.rows == 0 && answer.total == 6 && !answer.truncated)
    }

    // MARK: - what matched means

    /// A call: the entity, the filter as JSON (if any) and the limit (if any).
    struct Call: Sendable, CustomTestStringConvertible {
        let entity: String
        let filter: String?
        let limit: Int?

        init(_ entity: String, filter: String? = nil, limit: Int? = nil) {
            self.entity = entity
            self.filter = filter
            self.limit = limit
        }

        var members: String {
            var parts: [String] = []
            if let filter { parts.append(#""filter": \#(filter)"#) }
            if let limit { parts.append(#""limit": \#(limit)"#) }
            return parts.joined(separator: ", ")
        }

        var withoutLimit: Call { Call(entity, filter: filter) }
        var testDescription: String { "\(entity) \(members)" }
    }

    /// Filters and limits that split the box's faces and edges into different sizes.
    static let calls: [Call] = [
        Call("face"), Call("face", limit: 1), Call("face", limit: 6), Call("face", limit: 100),
        Call("face", filter: #"{"minArea": 250}"#),
        Call("face", filter: #"{"minArea": 250}"#, limit: 1),
        Call("face", filter: #"{"minArea": 250}"#, limit: 4),
        Call("face", filter: #"{"minArea": 250}"#, limit: 5),
        Call("face", filter: #"{"normalDirection": [0, 0, 1]}"#, limit: 1),
        Call("face", filter: #"{"surfaceType": "cylinder"}"#, limit: 3),
        Call("edge", limit: 5), Call("edge", filter: #"{"minLength": 15}"#),
        Call("edge", filter: #"{"minLength": 15}"#, limit: 3),
        Call("edge", filter: #"{"maxLength": 15}"#, limit: 4),
        Call("edge", filter: #"{"curveType": "circle"}"#, limit: 2),
        Call("vertex", limit: 3), Call("vertex", filter: #"{"minArea": 1}"#, limit: 8),
    ]

    @Test("matched never exceeds total, truncated says matched is more than the rows, and a limit does not change it", arguments: Tool.both)
    func matchedInvariants(_ tool: Tool) async throws {
        let dir = try scene()
        defer { try? FileManager.default.removeItem(at: dir) }
        var sawTruncated = false
        var sawWhole = false
        for call in Self.calls {
            let answer = try await ask(tool, "box", call.entity, call.members, in: dir)
            let label = call.testDescription
            #expect(answer.rows <= answer.matched && answer.matched <= answer.total, "\(label)")
            #expect(answer.truncated == (answer.matched > answer.rows), "\(label)")

            // The same call with the limit removed lists exactly `matched` entities.
            let whole = try await ask(
                tool, "box", call.entity, call.withoutLimit.members, in: dir)
            #expect(whole.rows == answer.matched, "\(label): listed \(whole.rows)")
            #expect(whole.matched == answer.matched, "\(label)")
            sawTruncated = sawTruncated || answer.truncated
            sawWhole = sawWhole || (!answer.truncated && answer.matched < answer.total)
        }
        // The loop is not vacuous: some calls were cut by their limit, and some filtered
        // without being cut.
        #expect(sawTruncated && sawWhole)
    }

    // MARK: - select_topology's other kinds

    @Test("select_topology of a body matches the one body")
    func bodyKind() async throws {
        let dir = try scene()
        defer { try? FileManager.default.removeItem(at: dir) }
        let answer = try await ask(.select, "box", "body", in: dir)
        #expect(answer.total == 1 && answer.matched == 1 && answer.rows == 1 && !answer.truncated)
    }

    // MARK: - index and indices

    @Test("a read by index matches the rows it lists, and total still counts the body")
    func readByIndex() async throws {
        let dir = try scene()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cases: [(members: String, rows: Int)] = [
            (#""index": 3"#, 1), (#""indices": [4, 1, 5]"#, 3), (#""indices": [2, 2, 2, 2]"#, 4),
            (#""indices": []"#, 0),
        ]
        for c in cases {
            let answer = try await ask(.query, "box", "face", c.members, in: dir)
            #expect(answer.rows == c.rows && answer.matched == c.rows, "\(c.members)")
            #expect(answer.total == 6 && !answer.truncated, "\(c.members)")
        }
    }

    // MARK: - the descriptions

    @Test("both descriptions define matched, and neither says there is no match count", arguments: Tool.both)
    func descriptionsDefineMatched(_ tool: Tool) throws {
        let listed = try #require(catalogTools().first { $0.name == tool.name }, "\(tool.name)")
        let text = try #require(listed.description, "\(tool.name) has no description")
        #expect(text.contains(SelectionTools.Filter.matchedSentence), "\(tool.name)")
        #expect(!text.contains("There is no separate match count"), "\(tool.name)")
    }

    @Test("the sentence says what matched counts, before limit, and how it relates to total")
    func theSentence() {
        let sentence = SelectionTools.Filter.matchedSentence
        #expect(sentence.contains("`matched` is the number of entities that passed the filter"))
        #expect(sentence.contains("counted before `limit` applies"))
        #expect(sentence.contains("equals `total`"))
        #expect(sentence.contains("when `truncated` is true"))
    }

    @Test("query_topology's description says what matched is for a read by index")
    func indexSentence() throws {
        let listed = try #require(catalogTools().first { $0.name == "query_topology" })
        let text = try #require(listed.description)
        #expect(text.contains("`matched` is the number of rows listed"))
    }
}
