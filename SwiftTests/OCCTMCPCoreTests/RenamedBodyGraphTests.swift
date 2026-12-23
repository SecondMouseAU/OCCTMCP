// What rename_body leaves in the manifest's graphs (SecondMouseAU/OCCTMCP#402). A graph names the
// body it was built from in `sourceBodyId`, so a rename writes the new id there, in the write that
// renames the body. The rule is held to the file the Node server is held to
// (tests/fixtures/removed-body-sidecars.json `renaming.graphs`, tests/unit/removed-body-sidecars.test.mjs).

import Foundation
@testable import OCCTMCPCore
import ScriptHarness
import Testing

@Suite("rename_body gives the graphs made from the body its new id", .serialized)
struct RenamedBodyGraphTests {

    /// The rule's `renaming.graphs` list for `state`, `before` or `after`.
    static func graphs(_ state: String) throws -> [[String: Any]] {
        let graphs = try #require(
            try RenamedBodySidecarTests.renaming()["graphs"] as? [String: Any])
        return try #require(graphs[state] as? [[String: Any]])
    }

    /// The rule's scene, with `graphs` in its manifest.
    func scene(graphs: [GraphDescriptor]?, bodies: [String]? = nil) throws
        -> RemovedBodySidecarTests.Fixture
    {
        let fixture = try RemovedBodySidecarTests.scene(sidecars: [])
        let manifest = try fixture.store.requireScene()
        try fixture.store.write(
            ScriptManifest(
                version: manifest.version, timestamp: manifest.timestamp,
                description: manifest.description,
                bodies: bodies.map { $0.map { BodyDescriptor(id: $0, file: "\($0).brep") } }
                    ?? manifest.bodies,
                graphs: graphs, metadata: manifest.metadata))
        return fixture
    }

    func descriptors(_ rule: [[String: Any]]) throws -> [GraphDescriptor] {
        try rule.map {
            GraphDescriptor(
                id: try #require($0["id"] as? String), file: try #require($0["file"] as? String),
                sourceBodyId: $0["sourceBodyId"] as? String)
        }
    }

    /// The `graphs` of the manifest as it is on disk, nil when it has none.
    func written(_ fixture: RemovedBodySidecarTests.Fixture) throws -> [[String: Any]]? {
        let manifest = try #require(
            try JSONSerialization.jsonObject(
                with: Data(contentsOf: URL(fileURLWithPath: fixture.store.path))) as? [String: Any])
        return manifest["graphs"] as? [[String: Any]]
    }

    func rename(_ fixture: RemovedBodySidecarTests.Fixture, _ from: String, _ to: String) async
        -> ToolText
    {
        await SceneTools.renameBody(
            bodyId: from, newBodyId: to, store: fixture.store, history: SceneHistory(),
            zones: ZoneRegistry())
    }

    @Test("each graph made from the body says the new id, and the others are as they were")
    func graphsFollowTheRename() async throws {
        let fixture = try scene(graphs: try descriptors(try Self.graphs("before")))
        defer { fixture.remove() }

        let result = await rename(fixture, "beta", "delta")

        #expect(result.text == "Renamed \"beta\" → \"delta\".")
        let ids = try fixture.store.requireScene().bodies.compactMap(\.id)
        #expect(ids == ["alpha", "delta", "gamma"])
        let got = try #require(try written(fixture))
        #expect((got as NSArray).isEqual(try Self.graphs("after")), "\(got)")
    }

    @Test("a graph keeps its stats, and one of another body is the value it was")
    func theRestOfAGraphIsKept() async throws {
        let stats = GraphStats(faces: 6, edges: 12, vertices: 8, shells: 1, solids: 1)
        let fixture = try scene(graphs: [
            GraphDescriptor(id: "g", file: "g.json", sourceBodyId: "beta", stats: stats),
            GraphDescriptor(id: "h", file: "h.json", sourceBodyId: "alpha", stats: stats),
        ])
        defer { fixture.remove() }

        _ = await rename(fixture, "beta", "delta")

        let graphs = try #require(try fixture.store.requireScene().graphs)
        #expect(graphs.map(\.id) == ["g", "h"] && graphs.map(\.file) == ["g.json", "h.json"])
        #expect(graphs.map(\.sourceBodyId) == ["delta", "alpha"])
        #expect(graphs.map(\.stats?.faces) == [6, 6] && graphs.map(\.stats?.edges) == [12, 12])
    }

    @Test("another spelling of the body's id is the body (SecondMouseAU/OCCTMCP#392)")
    func canonicalSpelling() async throws {
        let composed = "caf\u{00E9}"
        let decomposed = "cafe\u{0301}"
        let fixture = try scene(
            graphs: [GraphDescriptor(id: "g", file: "g.json", sourceBodyId: decomposed)],
            bodies: ["alpha", composed])
        defer { fixture.remove() }

        _ = await rename(fixture, composed, "delta")

        #expect(try fixture.store.requireScene().graphs?.map(\.sourceBodyId) == ["delta"])
    }

    @Test("a rename that is refused leaves the graphs alone")
    func refusedRenameLeavesTheGraphs() async throws {
        let fixture = try scene(graphs: try descriptors(try Self.graphs("before")))
        defer { fixture.remove() }

        let taken = await rename(fixture, "beta", "alpha")
        let missing = await rename(fixture, "nobody", "delta")

        #expect(taken.isError && missing.isError)
        let got = try #require(try written(fixture))
        #expect((got as NSArray).isEqual(try Self.graphs("before")), "\(got)")
    }

    @Test("a manifest with no graphs is given none")
    func noGraphsMade() async throws {
        let fixture = try scene(graphs: nil)
        defer { fixture.remove() }

        _ = await rename(fixture, "beta", "delta")

        #expect(try written(fixture) == nil)
    }
}
