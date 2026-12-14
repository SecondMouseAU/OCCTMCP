// A failed apply_feature must come back as an error result (isError true), and a manifest write
// that fails after the geometry was produced must not be swallowed (#218).

import Foundation
import MCP
@testable import OCCTMCPCore
import OCCTSwift
import ScriptHarness
import Testing

@Suite("apply_feature reports failures as errors", .serialized)
struct FeatureToolsErrorPathTests {

    /// A scene holding a real 40 mm box "a", a second body "b", and "ghost", which has no BREP.
    func freshScene() throws -> ManifestStore {
        let dir = NSTemporaryDirectory() + "occtmcp-feature-err-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let box = try #require(Shape.box(width: 40, height: 40, depth: 40))
        try Exporter.writeBREP(shape: box, to: URL(fileURLWithPath: "\(dir)/a.brep"))
        try Exporter.writeBREP(shape: box, to: URL(fileURLWithPath: "\(dir)/b.brep"))
        let store = ManifestStore(path: "\(dir)/manifest.json")
        try store.write(
            ScriptManifest(
                version: 1, timestamp: Date(), description: "feature errors",
                bodies: [
                    BodyDescriptor(id: "a", file: "a.brep", color: [1, 0, 0, 1]),
                    BodyDescriptor(id: "b", file: "b.brep", color: [0, 1, 0, 1]),
                    BodyDescriptor(id: "ghost", file: "ghost.brep", color: [0, 0, 1, 1]),
                ]))
        return store
    }

    func dirOf(_ store: ManifestStore) -> String {
        (store.path as NSString).deletingLastPathComponent
    }

    func bytes(_ store: ManifestStore) throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: store.path))
    }

    /// Mark manifest.json immutable: it stays readable but the atomic replace in
    /// `ManifestStore.write` fails, which injects a failed manifest write.
    func lockManifest(_ store: ManifestStore) throws {
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: store.path)
    }

    func cleanup(_ store: ManifestStore) {
        try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: store.path)
        try? FileManager.default.removeItem(atPath: dirOf(store))
    }

    func hole(at x: Double, _ y: Double) -> Value {
        .object([
            "id": .string("h1"),
            "kind": .string("hole"),
            "axis_point": .array([.double(x), .double(y), .double(0)]),
            "axis_direction": .array([.double(0), .double(0), .double(1)]),
            "diameter": .double(4),
        ])
    }

    @Test("apply_feature: no scene is an error")
    func noScene() async {
        let store = ManifestStore(path: NSTemporaryDirectory() + "occtmcp-none-\(UUID())/m.json")
        let result = await FeatureTools.applyFeature(
            bodyId: "a", feature: hole(at: 5, 5), store: store, history: SceneHistory())
        #expect(result.text.contains("No scene loaded"))
        #expect(result.isError)
    }

    @Test("apply_feature: unknown body, missing BREP file and existing output id are errors")
    func inputErrors() async throws {
        let store = try freshScene()
        defer { cleanup(store) }
        let before = try bytes(store)
        let cases: [(body: String, out: String?, text: String)] = [
            ("nope", nil, "Body not found: nope"),
            ("ghost", nil, "BREP file missing"),
            ("a", "b", "already exists"),
        ]
        #expect(cases.count == 3)
        for c in cases {
            let result = await FeatureTools.applyFeature(
                bodyId: c.body, feature: hole(at: 5, 5), outputBodyId: c.out,
                store: store, history: SceneHistory())
            #expect(result.text.contains(c.text), "\(c.body)")
            #expect(result.isError, "\(c.body)")
        }
        #expect(try bytes(store) == before)
    }

    @Test("apply_feature: a failed manifest write is an error, in place and to a new body")
    func manifestWriteFails() async throws {
        let store = try freshScene()
        defer { cleanup(store) }
        try lockManifest(store)
        let before = try bytes(store)
        let outputs: [String?] = [nil, "drilled"]
        #expect(outputs.count == 2)
        for out in outputs {
            let result = await FeatureTools.applyFeature(
                bodyId: "a", feature: hole(at: 5, 5), outputBodyId: out,
                store: store, history: SceneHistory())
            #expect(result.text.contains("Failed to write manifest"), "\(String(describing: out))")
            #expect(result.isError, "\(String(describing: out))")
        }
        #expect(try bytes(store) == before)
    }

    /// The files in the scene directory with their bytes, so a test can show nothing was written.
    func sceneFiles(_ store: ManifestStore) throws -> [String: Data] {
        var files: [String: Data] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: dirOf(store)) {
            files[name] = try Data(contentsOf: URL(fileURLWithPath: "\(dirOf(store))/\(name)"))
        }
        return files
    }

    @Test(
        "apply_feature: what cannot be applied is an error that writes nothing, with or without id",
        arguments: [
            (
                #"{"kind": "drill", "diameter": 4}"#,
                "Unknown feature kind \"drill\". `feature.kind` takes one of \"hole\""
            ),
            (
                #"{"kind": "fillet", "radius": 100}"#,
                "apply_feature did not apply the fillet"
            ),
            (
                #"{"kind": "boolean", "op": "subtract", "left": "@input", "right": "b"}"#,
                "right id 'b' not found"
            ),
            (
                #"{"kind": "boolean", "op": "xor", "left": "@input", "right": "@input"}"#,
                "boolean(op:xor)"
            ),
        ])
    func refusedFeature(json: String, message: String) async throws {
        let store = try freshScene()
        defer { cleanup(store) }
        let before = try sceneFiles(store)
        let history = SceneHistory()
        let bare = try JSONDecoder().decode(Value.self, from: Data(json.utf8))
        var named = try #require(bare.objectValue)
        named["id"] = .string("f1")
        var nulled = named
        nulled["id"] = .null
        for feature in [bare, .object(named), .object(nulled)] {
            for out in [nil, "made"] as [String?] {
                let result = await FeatureTools.applyFeature(
                    bodyId: "a", feature: feature, outputBodyId: out,
                    store: store, history: history)
                #expect(result.isError)
                #expect(result.text.contains(message), "\(result.text)")
            }
        }
        #expect(try sceneFiles(store) == before)
        #expect(await history.count() == 0)
    }

    @Test("apply_feature: a feature with no kind is an error that lists the kinds")
    func missingKind() async throws {
        let store = try freshScene()
        defer { cleanup(store) }
        let before = try sceneFiles(store)
        for feature in [Value.object([:]), .object(["kind": .int(3)])] {
            let result = await FeatureTools.applyFeature(
                bodyId: "a", feature: feature, store: store, history: SceneHistory())
            #expect(result.isError)
            #expect(result.text.contains("`feature.kind` is required: one of \"hole\""))
        }
        #expect(try sceneFiles(store) == before)
    }

    @Test("apply_feature: a feature sent without an id is applied and reported")
    func appliedWithoutID() async throws {
        let store = try freshScene()
        defer { cleanup(store) }
        let before = try sceneFiles(store)
        var fields = try #require(hole(at: 5, 5).objectValue)
        fields["id"] = nil
        let result = await FeatureTools.applyFeature(
            bodyId: "a", feature: .object(fields), store: store, history: SceneHistory())
        #expect(!result.isError, "\(result.text)")
        #expect(result.text.contains("@feature"))
        #expect(try sceneFiles(store)["a.brep"] != before["a.brep"])
    }

    @Test("apply_feature: every listed kind is one the reconstructor knows")
    func listedKindsAreKnown() throws {
        #expect(FeatureTools.featureKinds.count == 7)
        for kind in FeatureTools.featureKinds {
            let json = #"{"features": [{"id": "x", "kind": "\#(kind)"}]}"#
            // A known kind asks for its fields, so decoding this throws; an unknown one does not.
            #expect(throws: DecodingError.self, "\(kind)") {
                try FeatureReconstructor.buildJSON(Data(json.utf8))
            }
        }
    }

    /// For each kind whose arrays the kernel indexes, a feature it can apply to the box.
    static let arrayFeatures: [String: String] = [
        "hole": #"{"kind": "hole", "axis_point": [5, 5, 0], "axis_direction": [0, 0, 1], "#
            + #""diameter": 4}"#,
        "extrude": #"{"kind": "extrude", "profile_points_2d": [[0, 0], [5, 0], [5, 5]], "#
            + #""plane_origin": [0, 0, 0], "plane_normal": [0, 0, 1], "length": 50}"#,
        "revolve": #"{"kind": "revolve", "profile_points_2d": [[30, 0], [35, 0], [35, 5]], "#
            + #""axis_origin": [0, 0, 0], "axis_direction": [0, 0, 1]}"#,
    ]

    func arrayFeature(_ kind: String) throws -> [String: Value] {
        let json = try #require(Self.arrayFeatures[kind])
        return try #require(JSONDecoder().decode(Value.self, from: Data(json.utf8)).objectValue)
    }

    // Without the check, the short ones end the test process (SecondMouseAU/OCCTSwift#3593).
    @Test(
        "apply_feature: an array of the wrong length or type is an error that names it",
        arguments: [
            ("hole", "axis_point", "[0, 0]", "axis_point` must be an array of three numbers, got"),
            ("hole", "axis_point", "[]", "axis_point` must be"),
            ("hole", "axis_point", "[0, 0, 0, 0]", "axis_point` must be an array of three"),
            ("hole", "axis_direction", "[1]", "axis_direction` must be"),
            ("extrude", "plane_origin", "[0, 0]", "plane_origin` must be"),
            ("extrude", "plane_normal", "\"z\"", "plane_normal` must be"),
            ("extrude", "profile_points_2d", "[[0, 0], [5], [5, 5]]", "profile_points_2d[1]` must"),
            ("extrude", "profile_points_2d", "[[0, 0], null]", "profile_points_2d[1]` must"),
            ("extrude", "profile_points_2d", "[[0, 0, 9]]", "profile_points_2d[0]` must"),
            ("extrude", "profile_points_2d", "7", "profile_points_2d` must be an array of"),
            ("revolve", "axis_origin", "[]", "axis_origin` must be"),
            ("revolve", "axis_direction", "[0, 0]", "axis_direction` must be"),
            ("revolve", "profile_points_2d", "[[]]", "profile_points_2d[0]` must"),
        ])
    func badArray(kind: String, key: String, json: String, message: String) async throws {
        let store = try freshScene()
        defer { cleanup(store) }
        let before = try sceneFiles(store)
        let history = SceneHistory()
        var fields = try arrayFeature(kind)
        fields[key] = try JSONDecoder().decode(Value.self, from: Data(json.utf8))
        let result = await FeatureTools.applyFeature(
            bodyId: "a", feature: .object(fields), store: store, history: history)
        #expect(result.isError)
        #expect(result.text.contains("apply_feature: `feature.\(message)"), "\(result.text)")
        #expect(try sceneFiles(store) == before)
        #expect(await history.count() == 0)
    }

    @Test(
        "apply_feature: arrays of the right length still apply",
        arguments: ["hole", "extrude", "revolve"])
    func goodArrays(kind: String) async throws {
        let store = try freshScene()
        defer { cleanup(store) }
        let before = try sceneFiles(store)
        let result = await FeatureTools.applyFeature(
            bodyId: "a", feature: .object(try arrayFeature(kind)), store: store,
            history: SceneHistory())
        #expect(!result.isError, "\(result.text)")
        #expect(try sceneFiles(store)["a.brep"] != before["a.brep"])
    }

    @Test("apply_feature: an array the kind does not read is not checked")
    func unreadArray() async throws {
        let store = try freshScene()
        defer { cleanup(store) }
        let fillet = Value.object([
            "kind": .string("fillet"), "radius": .double(2), "axis_point": .array([]),
        ])
        let result = await FeatureTools.applyFeature(
            bodyId: "a", feature: fillet, store: store, history: SceneHistory())
        #expect(!result.isError, "\(result.text)")
    }

    @Test("apply_feature: a thread takes its designation as thread_spec")
    func threadFields() async throws {
        let store = try freshScene()
        defer { cleanup(store) }
        let thread = Value.object([
            "kind": .string("thread"), "hole_ref": .string("h1"),
            "thread_spec": .string("M5x0.8"),
        ])
        let result = await FeatureTools.applyFeature(
            bodyId: "a", feature: thread, store: store, history: SceneHistory())
        #expect(!result.isError, "\(result.text)")
        #expect(result.text.contains("M5x0.8"))
    }
}
