// Arguments that must not silently win (SecondMouseAU/OCCTMCP#373): an empty id for the body a tool
// is to make, and `inspect_assembly` given both `bodyId` and `inputPath`. The expected texts are
// the Node server's too (tests/unit/silent-arguments.test.mjs).

import Foundation
import MCP
@testable import OCCTMCPCore
import OCCTSwift
import ScriptHarness
import Testing

@Suite("An argument that cannot be honoured is refused (SecondMouseAU/OCCTMCP#373)", .serialized)
struct SilentArgumentTests {

    /// A scene holding two 10 mm boxes, "a" and "b".
    func scene() throws -> ManifestStore {
        let dir = NSTemporaryDirectory() + "occtmcp-silent-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let a = try #require(Shape.box(width: 10, height: 10, depth: 10))
        let b = try #require(a.translated(by: SIMD3(5, 0, 0)))
        try Exporter.writeBREP(shape: a, to: URL(fileURLWithPath: "\(dir)/a.brep"))
        try Exporter.writeBREP(shape: b, to: URL(fileURLWithPath: "\(dir)/b.brep"))
        let store = ManifestStore(path: "\(dir)/manifest.json")
        try store.write(
            ScriptManifest(
                version: 1, timestamp: Date(), description: "silent arguments",
                bodies: [
                    BodyDescriptor(id: "a", file: "a.brep"),
                    BodyDescriptor(id: "b", file: "b.brep"),
                ]))
        return store
    }

    func dirOf(_ store: ManifestStore) -> String {
        (store.path as NSString).deletingLastPathComponent
    }

    /// Every file of the scene by name, the manifest included.
    func contents(of store: ManifestStore) throws -> [String: Data] {
        let dir = dirOf(store)
        var files: [String: Data] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: dir)
        where name != "manifest.lock" {
            files[name] = try Data(contentsOf: URL(fileURLWithPath: "\(dir)/\(name)"))
        }
        return files
    }

    /// Runs `call` on a fresh scene and expects exactly `refusal`, with nothing written.
    func expectRefusal(
        _ refusal: String,
        _ call: (ManifestStore, SceneHistory) async -> ToolText
    ) async throws {
        let store = try scene()
        defer { try? FileManager.default.removeItem(atPath: dirOf(store)) }
        let history = SceneHistory()
        let before = try contents(of: store)
        let result = await call(store, history)
        #expect(result.text == refusal)
        #expect(result.isError, "\(result.text)")
        #expect(try contents(of: store) == before)
        #expect(await history.count() == 0)
    }

    static let replaceOrAdd =
        "To replace the source body, leave `outputBodyId` out. To keep it and add the result as "
        + "a new body, give it an id."

    // ── an empty id ─────────────────────────────────────────────────────────

    @Test(
        "transform_body: an empty outputBodyId is refused, whatever inPlace says",
        arguments: [nil, true] as [Bool?])
    func transformEmptyID(inPlace: Bool?) async throws {
        try await expectRefusal(
            "transform_body: `outputBodyId` must not be empty. \(Self.replaceOrAdd)"
        ) { store, history in
            var options = ConstructionTools.TransformOptions(translate: SIMD3(1, 0, 0))
            options.inPlace = inPlace
            options.outputBodyId = ""
            return await ConstructionTools.transformBody(
                bodyId: "a", options: options, store: store, history: history)
        }
    }

    @Test("heal_shape: an empty outputBodyId is refused")
    func healEmptyID() async throws {
        try await expectRefusal(
            "heal_shape: `outputBodyId` must not be empty. \(Self.replaceOrAdd)"
        ) { store, history in
            await HealingTools.healShape(
                bodyId: "a", outputBodyId: "", store: store, history: history)
        }
    }

    @Test("apply_feature: an empty outputBodyId is refused")
    func applyFeatureEmptyID() async throws {
        try await expectRefusal(
            "apply_feature: `outputBodyId` must not be empty. \(Self.replaceOrAdd)"
        ) { store, history in
            await FeatureTools.applyFeature(
                bodyId: "a", feature: .object(["kind": .string("fillet"), "radius": .int(1)]),
                outputBodyId: "", store: store, history: history)
        }
    }

    @Test("boolean_op: an empty outputBodyId is refused")
    func booleanEmptyID() async throws {
        try await expectRefusal(
            "boolean_op: `outputBodyId` must not be empty. Give the result an id, or leave "
                + "`outputBodyId` out for `<op>-<aBodyId>-<bBodyId>`."
        ) { store, history in
            await ConstructionTools.booleanOp(
                op: .union, aBodyId: "a", bBodyId: "b", outputBodyId: "", store: store,
                history: history)
        }
    }

    @Test("mirror_or_pattern: an empty outputBodyId is refused")
    func patternEmptyID() async throws {
        try await expectRefusal(
            "mirror_or_pattern: `outputBodyId` must not be empty. Give the result an id, or "
                + "leave `outputBodyId` out for `<kind>-<bodyId>`."
        ) { store, history in
            var params = ConstructionTools.PatternParams()
            params.planeNormal = SIMD3(1, 0, 0)
            return await ConstructionTools.mirrorOrPattern(
                bodyId: "a", kind: .mirror, params: params, outputBodyId: "", store: store,
                history: history)
        }
    }

    @Test("rename_body: an empty newBodyId is refused")
    func renameEmptyID() async throws {
        try await expectRefusal(
            "rename_body: `newBodyId` must not be empty. Give the body's new id."
        ) { store, history in
            await SceneTools.renameBody(
                bodyId: "a", newBodyId: "", store: store, history: history)
        }
    }

    @Test("read_brep: an empty bodyId is refused by name")
    func readBrepEmptyID() async throws {
        try await expectRefusal(
            "read_brep: `bodyId` must not be empty. Give the body an id, or leave `bodyId` out."
        ) { store, history in
            await IOTools.readBrep(
                inputPath: "\(dirOf(store))/a.brep", bodyId: "", store: store, history: history)
        }
    }

    @Test("import_file: an empty idPrefix is refused by name")
    func importEmptyPrefix() async throws {
        try await expectRefusal(
            "import_file: `idPrefix` must not be empty. Give a prefix, or leave `idPrefix` out."
        ) { store, history in
            await IOTools.importFile(
                inputPath: "\(dirOf(store))/a.brep", idPrefix: "", store: store, history: history)
        }
    }

    // ── inspect_assembly ────────────────────────────────────────────────────

    @Test(
        "inspect_assembly: bodyId with inputPath is refused, whatever they hold",
        arguments: [("a", "a.brep"), ("nope", "nowhere.step"), ("a", ""), ("", "a.brep")])
    func inspectBoth(bodyId: String, inputName: String) async throws {
        try await expectRefusal(
            "inspect_assembly: `bodyId` and `inputPath` do not go together. To inspect a scene "
                + "body's own file, leave `inputPath` out. To inspect a file on disk, leave "
                + "`bodyId` out."
        ) { store, _ in
            await AssemblyTools.inspectAssembly(
                bodyId: bodyId,
                inputPath: inputName.isEmpty ? "" : "\(dirOf(store))/\(inputName)",
                store: store)
        }
    }

    @Test("inspect_assembly: either one alone still answers, an empty one as that argument")
    func inspectOne() async throws {
        let store = try scene()
        defer { try? FileManager.default.removeItem(atPath: dirOf(store)) }

        let byBody = await AssemblyTools.inspectAssembly(bodyId: "a", store: store)
        #expect(!byBody.isError, "\(byBody.text)")
        let byPath = await AssemblyTools.inspectAssembly(
            inputPath: "\(dirOf(store))/a.brep", store: store)
        #expect(!byPath.isError, "\(byPath.text)")
        let emptyPath = await AssemblyTools.inspectAssembly(inputPath: "", store: store)
        #expect(emptyPath.text == "File not found: ")
        let emptyBody = await AssemblyTools.inspectAssembly(bodyId: "", store: store)
        #expect(emptyBody.text == "Body not found: ")
    }
}
