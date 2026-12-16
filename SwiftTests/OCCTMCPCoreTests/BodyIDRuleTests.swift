// The ids a body may have (SecondMouseAU/OCCTMCP#382), held to the list the Node server is held to
// (tests/fixtures/body-ids.json, tests/unit/body-ids.test.mjs), and `mirror_or_pattern`'s two names
// for one argument (SecondMouseAU/OCCTMCP#387). An id names the body's file, so one that is a path
// put a body's file outside the scene directory. The same rule holds the id a tool makes when it is
// given none (SecondMouseAU/OCCTMCP#392).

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
        let root = try Self.fixtureRoot()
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

    /// The whole of `tests/fixtures/body-ids.json`.
    static func fixtureRoot() throws -> [String: Any] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../tests/fixtures/body-ids.json")
        return try #require(
            try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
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
            try self.init(bodyIds: ["a", "b"], files: ["a.brep", "b.brep"])
        }

        /// A box for each id, in a file of its own: `body-<n>.brep` unless `files` names them.
        ///
        /// An id is no file's name here. With `source`, a file of that name is beside the scene, for a
        /// tool that reads a file.
        init(bodyIds: [String], files: [String]? = nil, source: String? = nil) throws {
            root = NSTemporaryDirectory() + "occtmcp-ids-\(UUID().uuidString)"
            try FileManager.default.createDirectory(
                atPath: "\(root)/scene", withIntermediateDirectories: true)
            let box = try #require(Shape.box(width: 10, height: 10, depth: 10))
            let named = files ?? bodyIds.indices.map { "body-\($0).brep" }
            var bodies: [BodyDescriptor] = []
            for (n, id) in bodyIds.enumerated() {
                let moved = try #require(box.translated(by: SIMD3(Double(n) * 5, 0, 0)))
                try Exporter.writeBREP(
                    shape: moved, to: URL(fileURLWithPath: "\(root)/scene/\(named[n])"))
                bodies.append(BodyDescriptor(id: id, file: named[n]))
            }
            if let source {
                try FileManager.default.createDirectory(
                    atPath: "\(root)/sources", withIntermediateDirectories: true)
                try Exporter.writeBREP(
                    shape: box, to: URL(fileURLWithPath: "\(root)/sources/\(source)"))
            }
            store = ManifestStore(path: "\(root)/scene/manifest.json")
            try store.write(
                ScriptManifest(
                    version: 1, timestamp: Date(), description: "body ids", bodies: bodies))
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

    // MARK: - An id a tool makes (#392)

    /// One entry of `derived` in the shared list.
    struct Derived {
        let tool: String
        let op: String?
        let kind: String?
        let ids: [String]
        let file: String?
        let reason: String?

        var label: String {
            "\(tool) \((ids.isEmpty ? (file ?? "") : ids.joined(separator: " + ")).prefix(24))"
        }
        /// The ids the scene has: the ones the tool makes its id from.
        var sceneIds: [String] { tool == "read_brep" ? ["a", "b"] : ids }
        /// The id the tool makes.
        var made: String {
            switch tool {
            case "boolean_op": return "\(op!)-\(ids[0])-\(ids[1])"
            case "mirror_or_pattern": return "\(kind!)-\(ids[0])"
            default: return String(file!.dropLast(".brep".count))
            }
        }
    }

    /// A string, or an object with `repeat` and `times` and maybe a `suffix`.
    static func text(of entry: Any) throws -> String {
        if let string = entry as? String { return string }
        let object = try #require(entry as? [String: Any], "\(entry)")
        let unit = try #require(object["repeat"] as? String)
        let times = try #require(object["times"] as? Int)
        return String(repeating: unit, count: times) + (object["suffix"] as? String ?? "")
    }

    func derivedList() throws -> (accepted: [Derived], refused: [Derived]) {
        let root = try Self.fixtureRoot()
        let derived = try #require(root["derived"] as? [String: Any])
        func entries(_ key: String) throws -> [Derived] {
            try #require(derived[key] as? [Any]).map { entry in
                let object = try #require(entry as? [String: Any])
                return Derived(
                    tool: try #require(object["tool"] as? String),
                    op: object["op"] as? String, kind: object["kind"] as? String,
                    ids: try (object["ids"] as? [Any] ?? []).map { try Self.text(of: $0) },
                    file: try object["file"].map { try Self.text(of: $0) },
                    reason: object["reason"] as? String)
            }
        }
        return (try entries("accepted"), try entries("refused"))
    }

    /// What a call is told when the id it made for itself cannot be used.
    func derivedMessage(_ tool: String, _ reason: String) -> String {
        switch tool {
        case "boolean_op":
            return "boolean_op: `outputBodyId` was left out, and the id made for the result "
                + "instead, `<op>-<aBodyId>-<bBodyId>`, cannot be used as an id: \(reason). "
                + "\(Self.rules) Give the result an id with `outputBodyId`. Nothing was written."
        case "mirror_or_pattern":
            return "mirror_or_pattern: `outputBodyId` was left out, and the id made for the "
                + "result instead, `<kind>-<bodyId>`, cannot be used as an id: \(reason). "
                + "\(Self.rules) Give the result an id with `outputBodyId`. Nothing was written."
        default:
            return "read_brep: `bodyId` was left out, and the id made for the body instead, the "
                + "file's name without its extension, cannot be used as an id: \(reason). "
                + "\(Self.rules) Give the body an id with `bodyId`. Nothing was written."
        }
    }

    func sandbox(for entry: Derived) throws -> Sandbox {
        try Sandbox(
            bodyIds: entry.sceneIds, source: entry.tool == "read_brep" ? entry.file : nil)
    }

    /// The call that leaves the id out.
    func call(_ entry: Derived, in box: Sandbox, _ history: SceneHistory) async throws -> ToolText {
        switch entry.tool {
        case "boolean_op":
            return await ConstructionTools.booleanOp(
                op: try #require(ConstructionTools.BooleanOp(rawValue: entry.op ?? "")),
                aBodyId: entry.ids[0], bBodyId: entry.ids[1], store: box.store, history: history)
        case "mirror_or_pattern":
            var params = ConstructionTools.PatternParams()
            params.planeNormal = SIMD3(1, 0, 0)
            params.direction = SIMD3(1, 0, 0)
            params.spacing = 20
            params.count = 2
            params.axisOrigin = SIMD3(0, 0, 0)
            params.axisDirection = SIMD3(0, 0, 1)
            params.totalCount = 3
            return await ConstructionTools.mirrorOrPattern(
                bodyId: entry.ids[0],
                kind: try #require(ConstructionTools.PatternKind(rawValue: entry.kind ?? "")),
                params: params, store: box.store, history: history)
        default:
            return await IOTools.readBrep(
                inputPath: "\(box.root)/sources/\(entry.file!)", store: box.store,
                history: history)
        }
    }

    @Test("an id a tool makes is held to the rule an id it is given is, before anything is written")
    func derivedRefusals() async throws {
        let refused = try derivedList().refused
        #expect(Set(refused.map(\.tool)) == ["boolean_op", "mirror_or_pattern", "read_brep"])
        for entry in refused {
            let box = try sandbox(for: entry)
            defer { box.remove() }
            let history = SceneHistory()
            let before = try box.contents()
            let result = try await call(entry, in: box, history)
            let reason = try #require(entry.reason)
            #expect(result.isError, "\(entry.label): \(result.text.prefix(80))")
            #expect(result.text == derivedMessage(entry.tool, reason), "\(entry.label)")
            #expect(try box.contents() == before, "\(entry.label) changed the scene")
            #expect(
                try box.strays() == (entry.tool == "read_brep" ? ["sources"] : []),
                "\(entry.label) wrote beside the scene")
            #expect(await history.count() == 0, "\(entry.label) recorded history")
        }
    }

    @Test("an id a tool makes is taken when the rule takes it")
    func derivedAcceptances() async throws {
        let accepted = try derivedList().accepted
        #expect(Set(accepted.map(\.tool)) == ["boolean_op", "mirror_or_pattern", "read_brep"])
        for entry in accepted {
            let box = try sandbox(for: entry)
            defer { box.remove() }
            let result = try await call(entry, in: box, SceneHistory())
            #expect(!result.isError, "\(entry.label): \(result.text.prefix(120))")
            #expect(try box.ids().contains(entry.made), "\(entry.label)")
        }
    }

    @Test("the arguments are checked before a body that is not there is looked for")
    func derivedBeforeTheScene() async throws {
        let box = try Sandbox(bodyIds: [])
        defer { box.remove() }
        let tooLong = String(repeating: "a", count: 120)
        let union = await ConstructionTools.booleanOp(
            op: .union, aBodyId: tooLong, bBodyId: tooLong, store: box.store,
            history: SceneHistory())
        #expect(union.text == derivedMessage("boolean_op", "it is longer than 200 bytes"))
        var params = ConstructionTools.PatternParams()
        params.planeNormal = SIMD3(1, 0, 0)
        let mirror = await ConstructionTools.mirrorOrPattern(
            bodyId: String(repeating: "a", count: 195), kind: .mirror, params: params,
            store: box.store, history: SceneHistory())
        #expect(mirror.text == derivedMessage("mirror_or_pattern", "it is longer than 200 bytes"))
    }

    @Test("an id the caller gave is not asked again: 200 bytes still makes a body")
    func givenIdIsNotDerived() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        var params = ConstructionTools.PatternParams()
        params.planeNormal = SIMD3(1, 0, 0)
        let id = String(repeating: "a", count: 200)
        let result = await ConstructionTools.mirrorOrPattern(
            bodyId: "a", kind: .mirror, params: params, outputBodyId: id, store: box.store,
            history: SceneHistory())
        #expect(!result.isError, "\(result.text)")
        #expect(try box.ids().contains(id))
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
        #expect(result.text == derivedMessage("read_brep", "it starts with a dot"))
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
