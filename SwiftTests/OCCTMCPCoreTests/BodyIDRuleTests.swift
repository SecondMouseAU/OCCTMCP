// The ids a body may have (SecondMouseAU/OCCTMCP#382), held to the list the Node server is held to
// (tests/fixtures/body-ids.json, tests/unit/body-ids.test.mjs), and `mirror_or_pattern`'s two names
// for one argument (SecondMouseAU/OCCTMCP#387). An id names the body's file, so one that is a path
// put a body's file outside the scene directory.

import Foundation
import MCP
@testable import OCCTMCPCore
import OCCTSwift
import ScriptHarness
import Testing

@Suite("The ids a body may have (SecondMouseAU/OCCTMCP#382)", .serialized)
struct BodyIDRuleTests {

    // MARK: - The shared list

    struct Refused {
        let id: String
        let reason: String
    }

    /// The ids both servers accept and refuse, from `tests/fixtures/body-ids.json`.
    func list() throws -> (accepted: [String], refused: [Refused]) {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../tests/fixtures/body-ids.json")
        let root = try #require(
            try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        /// An entry is an id, or an object with `id`, or with `repeat` and `times`.
        func expand(_ entry: Any) throws -> (id: String, reason: String?) {
            if let id = entry as? String { return (id, nil) }
            let object = try #require(entry as? [String: Any], "\(entry)")
            let reason = object["reason"] as? String
            if let id = object["id"] as? String { return (id, reason) }
            let unit = try #require(object["repeat"] as? String)
            let times = try #require(object["times"] as? Int)
            return (String(repeating: unit, count: times), reason)
        }
        let accepted = try #require(root["accepted"] as? [Any]).map { try expand($0).id }
        let refused = try #require(root["refused"] as? [Any]).map { entry -> Refused in
            let (id, reason) = try expand(entry)
            return Refused(id: id, reason: try #require(reason, "no reason for \(id)"))
        }
        return (accepted, refused)
    }

    /// What an id has to be, as the refusal says it.
    static let rules =
        "An id names the body's file, so it must not be blank, start with a dot, contain \"/\", "
        + "\"\\\" or \":\", contain a control character, or be longer than 200 bytes."

    @Test("the rule refuses and accepts what the list says, for the reason it says")
    func rule() throws {
        let (accepted, refused) = try list()
        #expect(!accepted.isEmpty && !refused.isEmpty)
        for id in accepted {
            #expect(IDArguments.unusableReason(id) == nil, "\(id.prefix(20))")
        }
        for entry in refused {
            #expect(IDArguments.unusableReason(entry.id) == entry.reason, "\(entry.id.prefix(20))")
        }
    }

    // MARK: - A scene in a sandbox

    /// A directory holding the scene directory, so that what an id reaches from the scene is seen.
    struct Sandbox {
        let root: String
        let store: ManifestStore
        var scene: String { "\(root)/scene" }

        /// Two 10 mm boxes, "a" and "b", in `<root>/scene`.
        init() throws {
            root = NSTemporaryDirectory() + "occtmcp-ids-\(UUID().uuidString)"
            try FileManager.default.createDirectory(
                atPath: "\(root)/scene", withIntermediateDirectories: true)
            let a = try #require(Shape.box(width: 10, height: 10, depth: 10))
            let b = try #require(a.translated(by: SIMD3(5, 0, 0)))
            try Exporter.writeBREP(shape: a, to: URL(fileURLWithPath: "\(root)/scene/a.brep"))
            try Exporter.writeBREP(shape: b, to: URL(fileURLWithPath: "\(root)/scene/b.brep"))
            store = ManifestStore(path: "\(root)/scene/manifest.json")
            try store.write(
                ScriptManifest(
                    version: 1, timestamp: Date(), description: "body ids",
                    bodies: [
                        BodyDescriptor(id: "a", file: "a.brep"),
                        BodyDescriptor(id: "b", file: "b.brep"),
                    ]))
        }

        func remove() { try? FileManager.default.removeItem(atPath: root) }

        /// Every file of the scene by name, the manifest included.
        func contents() throws -> [String: Data] {
            var files: [String: Data] = [:]
            for name in try FileManager.default.contentsOfDirectory(atPath: scene)
            where name != "manifest.lock" {
                files[name] = try Data(contentsOf: URL(fileURLWithPath: "\(scene)/\(name)"))
            }
            return files
        }

        /// What is beside the scene directory.
        func strays() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: root).filter { $0 != "scene" }
        }

        func ids() throws -> [String] {
            try store.requireScene().bodies.compactMap(\.id)
        }
    }

    /// Each tool that takes an id for a body it makes, with the call that sends one.
    struct ToolCase: @unchecked Sendable {
        let name: String
        let tool: String
        let argument: String
        let instead: String
        let call: (String, Sandbox, SceneHistory) async -> ToolText
        /// The ids the call adds for `id`.
        let made: (String) -> [String]
    }

    static let replaceOrAdd = SilentArgumentTests.replaceOrAdd

    static let tools: [ToolCase] = [
        ToolCase(
            name: "read_brep", tool: "read_brep", argument: "bodyId",
            instead: "Give the body an id, or leave `bodyId` out.",
            call: { id, box, history in
                await IOTools.readBrep(
                    inputPath: "\(box.scene)/a.brep", bodyId: id, store: box.store,
                    history: history)
            },
            made: { [$0] }),
        ToolCase(
            name: "import_file", tool: "import_file", argument: "idPrefix",
            instead: "Give a prefix, or leave `idPrefix` out.",
            call: { id, box, history in
                await IOTools.importFile(
                    inputPath: "\(box.scene)/a.brep", idPrefix: id, store: box.store,
                    history: history)
            },
            made: { [$0] }),
        ToolCase(
            name: "transform_body", tool: "transform_body", argument: "outputBodyId",
            instead: replaceOrAdd,
            call: { id, box, history in
                var options = ConstructionTools.TransformOptions(translate: SIMD3(1, 0, 0))
                options.outputBodyId = id
                return await ConstructionTools.transformBody(
                    bodyId: "a", options: options, store: box.store, history: history)
            },
            made: { [$0] }),
        ToolCase(
            name: "heal_shape", tool: "heal_shape", argument: "outputBodyId",
            instead: replaceOrAdd,
            call: { id, box, history in
                await HealingTools.healShape(
                    bodyId: "a", outputBodyId: id, store: box.store, history: history)
            },
            made: { [$0] }),
        ToolCase(
            name: "apply_feature", tool: "apply_feature", argument: "outputBodyId",
            instead: replaceOrAdd,
            call: { id, box, history in
                await FeatureTools.applyFeature(
                    bodyId: "a", feature: InPlaceEditTests.fillet, outputBodyId: id,
                    store: box.store, history: history)
            },
            made: { [$0] }),
        ToolCase(
            name: "boolean_op", tool: "boolean_op", argument: "outputBodyId",
            instead: "Give the result an id, or leave `outputBodyId` out for "
                + "`<op>-<aBodyId>-<bBodyId>`.",
            call: { id, box, history in
                await ConstructionTools.booleanOp(
                    op: .union, aBodyId: "a", bBodyId: "b", outputBodyId: id, store: box.store,
                    history: history)
            },
            made: { [$0] }),
        ToolCase(
            name: "mirror_or_pattern", tool: "mirror_or_pattern", argument: "outputBodyId",
            instead: "Give the result an id, or leave `outputBodyId` out for `<kind>-<bodyId>`.",
            call: { id, box, history in
                var params = ConstructionTools.PatternParams()
                params.planeNormal = SIMD3(1, 0, 0)
                return await ConstructionTools.mirrorOrPattern(
                    bodyId: "a", kind: .mirror, params: params, outputBodyId: id,
                    store: box.store, history: history)
            },
            made: { [$0] }),
        ToolCase(
            name: "rename_body", tool: "rename_body", argument: "newBodyId",
            instead: "Give the body's new id.",
            call: { id, box, history in
                // Back to "a" afterwards, so that the next id starts from the same scene.
                let renamed = await SceneTools.renameBody(
                    bodyId: "a", newBodyId: id, store: box.store, history: history)
                if !renamed.isError {
                    _ = await SceneTools.renameBody(
                        bodyId: id, newBodyId: "a", store: box.store, history: history)
                }
                return renamed
            },
            made: { _ in [] }),
    ]

    @Test("every tool that takes an id refuses what the rule refuses, before anything is written")
    func refusals() async throws {
        let refused = try list().refused
        for tool in Self.tools {
            let box = try Sandbox()
            defer { box.remove() }
            let history = SceneHistory()
            let before = try box.contents()
            for entry in refused {
                let expected =
                    entry.id.isEmpty
                    ? "\(tool.tool): `\(tool.argument)` must not be empty. \(tool.instead)"
                    : "\(tool.tool): `\(tool.argument)` cannot be used as an id: \(entry.reason). "
                        + Self.rules
                let result = await tool.call(entry.id, box, history)
                #expect(result.isError, "\(tool.name) \(entry.id.prefix(20)): \(result.text)")
                #expect(result.text == expected, "\(tool.name) \(entry.id.prefix(20))")
            }
            #expect(try box.contents() == before, "\(tool.name) changed the scene")
            #expect(try box.strays().isEmpty, "\(tool.name) wrote beside the scene")
            #expect(await history.count() == 0, "\(tool.name) recorded history")
        }
    }

    @Test("every tool that takes an id takes the ids the rule accepts")
    func acceptances() async throws {
        let accepted = try list().accepted
        for tool in Self.tools {
            let box = try Sandbox()
            defer { box.remove() }
            let history = SceneHistory()
            for id in accepted {
                let result = await tool.call(id, box, history)
                #expect(!result.isError, "\(tool.name) \(id.prefix(20)): \(result.text)")
                for made in tool.made(id) {
                    #expect(try box.ids().contains(made), "\(tool.name) \(id.prefix(20))")
                }
            }
            #expect(try box.strays().isEmpty, "\(tool.name) wrote beside the scene")
        }
    }

    // MARK: - What an id could do

    @Test("an id that is a path leaves no file outside the scene, from any tool")
    func escapes() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let history = SceneHistory()
        try Data("OUTSIDE".utf8).write(to: URL(fileURLWithPath: "\(box.root)/x.brep"))
        let before = try box.contents()
        for id in ["../x", "/../../x", "a/../../x", "sub/../../x"] {
            for tool in Self.tools {
                let result = await tool.call(id, box, history)
                #expect(result.isError, "\(tool.name) \(id): \(result.text)")
                #expect(
                    result.text.contains("cannot be used as an id"),
                    "\(tool.name) \(id): \(result.text)")
            }
        }
        #expect(try box.contents() == before)
        #expect(try box.strays() == ["x.brep"], "a file appeared beside the scene")
        #expect(try String(contentsOfFile: "\(box.root)/x.brep", encoding: .utf8) == "OUTSIDE")
    }

    @Test("a BREP whose name starts with a dot is refused with the Node server's text")
    func hiddenFile() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let hidden = "\(box.scene)/.plate.brep"
        try FileManager.default.copyItem(atPath: "\(box.scene)/a.brep", toPath: hidden)
        let result = await IOTools.readBrep(
            inputPath: hidden, store: box.store, history: SceneHistory())
        #expect(result.isError)
        #expect(result.text == "Invalid body id \".plate\": it starts with a dot. \(Self.rules)")
        let named = await IOTools.readBrep(
            inputPath: hidden, bodyId: "plate", store: box.store, history: SceneHistory())
        #expect(!named.isError, "\(named.text)")
    }

    // MARK: - mirror_or_pattern's two names for one argument (#387)

    /// Calls the tool through the server, as a client does.
    func mirror(_ json: String, in box: Sandbox) async throws -> (text: String, isError: Bool) {
        let arguments = try JSONDecoder().decode([String: Value].self, from: Data(json.utf8))
        let result = await OCCTMCPPaths.withOutputDirectory(URL(fileURLWithPath: box.scene)) {
            await dispatch(callName: "mirror_or_pattern", arguments: arguments)
        }
        var text = ""
        if case .text(let t, _, _) = result.content.first { text = t }
        return (text, result.isError == true)
    }

    static let planeNormal =
        #""bodyId": "a", "kind": "mirror", "params": {"planeNormal": [1, 0, 0]}"#

    @Test("mirror_or_pattern takes outputBodyId, or the Node server's outputBodyIdPrefix")
    func eitherName() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        for (json, id) in [
            (#"{\#(Self.planeNormal), "outputBodyId": "one"}"#, "one"),
            (#"{\#(Self.planeNormal), "outputBodyIdPrefix": "two"}"#, "two"),
            (
                #"{\#(Self.planeNormal), "outputBodyId": "three", "outputBodyIdPrefix": "three"}"#,
                "three"
            ),
        ] {
            let result = try await mirror(json, in: box)
            #expect(!result.isError, "\(result.text)")
            #expect(try box.ids().contains(id), "\(json)")
        }
    }

    @Test("mirror_or_pattern refuses two names that differ, and one that is empty, writing nothing")
    func differingNames() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let before = try box.contents()
        let differ =
            "mirror_or_pattern: `outputBodyId` and `outputBodyIdPrefix` are two names for one "
            + "argument, and the two differ. Send `outputBodyId` only."
        for json in [
            #"{\#(Self.planeNormal), "outputBodyId": "one", "outputBodyIdPrefix": "two"}"#,
            #"{\#(Self.planeNormal), "outputBodyId": "", "outputBodyIdPrefix": "two"}"#,
        ] {
            let result = try await mirror(json, in: box)
            #expect(result.isError)
            #expect(result.text == differ, "\(json): \(result.text)")
        }
        let empty = try await mirror(#"{\#(Self.planeNormal), "outputBodyIdPrefix": ""}"#, in: box)
        #expect(
            empty.text
                == "mirror_or_pattern: `outputBodyId` must not be empty. Give the result an id, "
                + "or leave `outputBodyId` out for `<kind>-<bodyId>`.")
        #expect(try box.contents() == before)
    }
}
