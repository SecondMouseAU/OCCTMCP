// TopologyToolHarness: what the query_topology and select_topology test suites share. A scene of
// BREP bodies on disk, and a call through `dispatch` with the arguments as an MCP client's JSON
// text decodes them, so the argument reading under test is the real one.

import Foundation
import MCP
import OCCTSwift
import ScriptHarness
import Testing

@testable import OCCTMCPCore

enum TopologyToolHarness {

    /// A fresh body id, so the process-wide history and selection registries never see a repeat.
    static func freshId(_ prefix: String) -> String {
        "\(prefix)-\(UUID().uuidString.prefix(8))"
    }

    /// A scene directory holding each shape as a BREP body, with the manifest that lists them.
    static func makeScene(_ bodies: [(id: String, shape: Shape)]) throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("occtmcp-topology-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for body in bodies {
            try Exporter.writeBREP(
                shape: body.shape, to: dir.appendingPathComponent("\(body.id).brep"))
        }
        try ManifestStore(path: dir.appendingPathComponent("manifest.json").path).write(
            ScriptManifest(
                version: 1, timestamp: Date(), description: "topology tools",
                bodies: bodies.map {
                    BodyDescriptor(id: $0.id, file: "\($0.id).brep", color: [1, 1, 1, 1])
                }))
        return dir
    }

    /// The cylinder of `tests/fixtures/cylinder.brep`: radius 10, height 20, along Z with its
    /// base at the origin. Three faces (the wall and two caps), three edges (a circle at each
    /// cap, of length 62.8, and the seam, of length 20) and two vertices, the seam's end points.
    static func cylinder() throws -> Shape {
        try #require(Shape.cylinder(radius: 10, height: 20))
    }

    /// A 10 x 20 x 30 box: six faces, twelve edges and eight vertices.
    static func box() throws -> Shape {
        try #require(Shape.box(width: 10, height: 20, depth: 30))
    }

    /// A scene holding one body, `id`, made from `shape`.
    static func makeScene(id: String, _ shape: Shape) throws -> URL {
        try makeScene([(id, shape)])
    }

    struct Reply {
        let text: String
        let isError: Bool

        /// The answer as a JSON object, failing when the call was an error.
        func object() throws -> [String: Any] {
            try #require(!isError, "\(text)")
            return try #require(
                try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                "not a JSON object: \(text)")
        }

        /// The rows under `key` (`results` for query_topology, `selections` for select_topology).
        func rows(_ key: String) throws -> [[String: Any]] {
            try #require(try object()[key] as? [[String: Any]], "no `\(key)` array: \(text)")
        }
    }

    /// Calls `tool` through `dispatch` with `json` decoded as the arguments.
    static func call(_ tool: String, _ json: String, in dir: URL) async throws -> Reply {
        let arguments = try JSONDecoder().decode([String: Value].self, from: Data(json.utf8))
        return await call(tool, arguments, in: dir)
    }

    /// Calls `tool` through `dispatch` with `arguments` built in process, for a value JSON text
    /// cannot carry (NaN, infinity).
    static func call(_ tool: String, _ arguments: [String: Value], in dir: URL) async -> Reply {
        let result = await OCCTMCPPaths.withOutputDirectory(dir) {
            await dispatch(callName: tool, arguments: arguments)
        }
        var text = ""
        if case .text(let t, _, _) = result.content.first { text = t }
        return Reply(text: text, isError: result.isError == true)
    }

    /// `query_topology` on `bodyId` for `entity`, with the rest of the arguments as JSON members.
    static func query(
        _ bodyId: String, _ entity: String, _ members: String = "", in dir: URL
    ) async throws -> Reply {
        let extra = members.isEmpty ? "" : ", \(members)"
        return try await call(
            "query_topology", #"{"bodyId": "\#(bodyId)", "entity": "\#(entity)"\#(extra)}"#, in: dir)
    }

    /// `select_topology` on `bodyId` for `kind`, with the rest of the arguments as JSON members.
    static func select(
        _ bodyId: String, _ kind: String, _ members: String = "", in dir: URL
    ) async throws -> Reply {
        let extra = members.isEmpty ? "" : ", \(members)"
        return try await call(
            "select_topology", #"{"bodyId": "\#(bodyId)", "kind": "\#(kind)"\#(extra)}"#, in: dir)
    }
}
