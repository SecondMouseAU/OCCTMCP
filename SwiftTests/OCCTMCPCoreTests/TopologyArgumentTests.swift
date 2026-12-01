// TopologyArgumentTests (SecondMouseAU/OCCTMCP#313): query_topology and select_topology used to
// answer a `filter` that is not an object, and a `limit` that is not a whole number, as if the
// argument had not been sent, so an agent that mistyped one read a full answer as the filtered
// one. Each is now an error that names the argument. Every case runs the tool through
// `dispatch` with arguments decoded from JSON text, which is how a client's request arrives.

import Foundation
import MCP
import OCCTSwift
import Testing

@testable import OCCTMCPCore

@Suite("topology tools reject a filter or limit of the wrong type (SecondMouseAU/OCCTMCP#313)", .serialized)
struct TopologyArgumentTests {

    typealias Harness = TopologyToolHarness

    /// The tool, the entity word it takes, and the key its answer lists the entities under.
    struct Tool: Sendable, CustomTestStringConvertible {
        let name: String
        let entityKey: String
        let rowsKey: String
        var testDescription: String { name }

        static let query = Tool(name: "query_topology", entityKey: "entity", rowsKey: "results")
        static let select = Tool(name: "select_topology", entityKey: "kind", rowsKey: "selections")
        static let both = [query, select]
    }

    func call(_ tool: Tool, _ members: String, in dir: URL) async throws -> Harness.Reply {
        let extra = members.isEmpty ? "" : ", \(members)"
        return try await Harness.call(
            tool.name, #"{"bodyId": "cyl", "\#(tool.entityKey)": "face"\#(extra)}"#, in: dir)
    }

    func scene() throws -> URL {
        try Harness.makeScene(id: "cyl", try Harness.cylinder())
    }

    // MARK: - filter

    /// One value of each JSON type that is not an object.
    static let notObjects = [#""planar""#, "5", "1.5", "true", "[]", #"["surfaceType"]"#]

    @Test("a filter that is not an object is an error naming `filter`", arguments: Tool.both, notObjects)
    func filterThatIsNotAnObject(_ tool: Tool, _ value: String) async throws {
        let dir = try scene()
        defer { try? FileManager.default.removeItem(at: dir) }
        let reply = try await call(tool, #""filter": \#(value)"#, in: dir)
        #expect(reply.isError, "accepted filter \(value): \(reply.text)")
        #expect(reply.text.hasPrefix("\(tool.name): "), "\(reply.text)")
        #expect(reply.text.contains("`filter` must be an object"), "\(reply.text)")
    }

    // MARK: - limit

    /// A `limit` that is not a whole number of at least 1, with what the error says it must be.
    static let badLimits: [(value: String, says: String)] = [
        (#""1""#, "`limit` must be an integer"),
        ("1.5", "`limit` must be an integer"),
        ("true", "`limit` must be an integer"),
        ("[1]", "`limit` must be an integer"),
        (#"{"n": 1}"#, "`limit` must be an integer"),
        ("0", "`limit` must be at least 1"),
        ("-1", "`limit` must be at least 1"),
        ("-9223372036854775808", "`limit` must be at least 1"),
    ]

    @Test("a limit that is not a whole number of at least 1 is an error naming `limit`", arguments: Tool.both)
    func limitThatIsNotAPositiveInteger(_ tool: Tool) async throws {
        let dir = try scene()
        defer { try? FileManager.default.removeItem(at: dir) }
        for bad in Self.badLimits {
            let reply = try await call(tool, #""limit": \#(bad.value)"#, in: dir)
            #expect(reply.isError, "accepted limit \(bad.value): \(reply.text)")
            #expect(reply.text.hasPrefix("\(tool.name): "), "\(reply.text)")
            #expect(reply.text.contains(bad.says), "limit \(bad.value): \(reply.text)")
        }
    }

    @Test("a bad filter is named before a bad limit, and each alone is named", arguments: Tool.both)
    func filterIsReportedBeforeLimit(_ tool: Tool) async throws {
        let dir = try scene()
        defer { try? FileManager.default.removeItem(at: dir) }
        let both = try await call(tool, #""filter": "planar", "limit": "1""#, in: dir)
        #expect(both.isError && both.text.contains("`filter` must be an object"), "\(both.text)")
        let limit = try await call(tool, #""filter": {}, "limit": "1""#, in: dir)
        #expect(limit.isError && limit.text.contains("`limit` must be an integer"), "\(limit.text)")
    }

    // MARK: - a list is read first

    @Test("a list given with a bad filter or limit is the conflict, not the type error")
    func theListConflictComesFirst() async throws {
        let dir = try scene()
        defer { try? FileManager.default.removeItem(at: dir) }
        let conflict = "cannot be combined with `filter` or `limit`"
        let calls = [
            #""index": 0, "filter": "planar""#, #""indices": [0], "filter": 5"#,
            #""index": 0, "limit": "1""#, #""indices": [0, 1], "limit": 1.5"#,
            #""indices": [0], "limit": 0"#, #""index": 1, "limit": -1"#,
            #""indices": [], "filter": "planar", "limit": "x""#,
        ]
        for members in calls {
            let reply = try await call(.query, members, in: dir)
            #expect(reply.isError, "accepted \(members): \(reply.text)")
            #expect(reply.text.contains(conflict), "\(members): \(reply.text)")
            #expect(!reply.text.contains("must be"), "\(members): \(reply.text)")
        }
        // The same filter and limit without the list are the type errors.
        let alone = try await call(.query, #""filter": "planar""#, in: dir)
        #expect(alone.text.contains("`filter` must be an object"), "\(alone.text)")
        // Control: a list on its own is read.
        let plain = try await call(.query, #""indices": [0, 1]"#, in: dir)
        #expect(try plain.rows("results").count == 2, "\(plain.text)")
    }

    // MARK: - what is unchanged

    @Test("limit 1 and an absent, null or empty filter behave as before", arguments: Tool.both)
    func validArgumentsStillWork(_ tool: Tool) async throws {
        let dir = try scene()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Positive controls: the unfiltered answer is the body's three faces, which is the
        // answer a rejected argument must not be mistaken for.
        let plain = try await call(tool, "", in: dir)
        #expect(try plain.rows(tool.rowsKey).count == 3, "\(plain.text)")
        for members in [#""filter": null"#, #""filter": {}"#, #""limit": null"#] {
            let same = try await call(tool, members, in: dir)
            #expect(try same.rows(tool.rowsKey).count == 3, "\(members): \(same.text)")
        }

        let one = try await call(tool, #""limit": 1"#, in: dir)
        let object = try one.object()
        #expect((object[tool.rowsKey] as? [Any])?.count == 1, "\(one.text)")
        #expect(object["truncated"] as? Bool == true, "\(one.text)")
        #expect(object["total"] as? Int == 3, "\(one.text)")

        // The largest limit is a limit, not an error: nothing is cut.
        let widest = try await call(tool, #""limit": 9223372036854775807"#, in: dir)
        let wide = try widest.object()
        #expect((wide[tool.rowsKey] as? [Any])?.count == 3, "\(widest.text)")
        #expect(wide["truncated"] as? Bool == false, "\(widest.text)")
    }

    @Test("both descriptions say a bad filter or limit is an error", arguments: Tool.both)
    func descriptionsSaySo(_ tool: Tool) throws {
        let listed = try #require(catalogTools().first { $0.name == tool.name }, "\(tool.name)")
        let text = try #require(listed.description, "\(tool.name) has no description")
        #expect(
            text.contains(
                "A `filter` that is not an object, and a `limit` that is not a whole number of at least 1, are errors naming the argument, never ignored."
            ), "\(tool.name)")
    }

    @Test("a filter that names a surface type still narrows the answer", arguments: Tool.both)
    func aFilterObjectStillFilters(_ tool: Tool) async throws {
        let dir = try scene()
        defer { try? FileManager.default.removeItem(at: dir) }
        let planes = try await call(tool, #""filter": {"surfaceType": "plane"}"#, in: dir)
        #expect(try planes.rows(tool.rowsKey).count == 2, "the two caps: \(planes.text)")
    }
}
