// Ids that are canonically equal are one id (SecondMouseAU/OCCTMCP#392), held to the list the Node
// server is held to (tests/fixtures/body-ids.json `canonical`, tests/unit/body-ids.test.mjs). Swift
// compares strings by canonical equivalence, so `café` as one code point and as `e` plus a combining
// accent are one id here without any code that says so. These tests pin that for every place a tool
// compares an id or a file name, so a comparison that is later made by bytes (a `utf8` array, an
// `NSString` literal compare) fails here and not on a user's volume.

import Foundation
import MCP
@testable import OCCTMCPCore
import OCCTSwift
import ScriptHarness
import Testing

@Suite("Ids that are canonically equal are one id (SecondMouseAU/OCCTMCP#392)", .serialized)
struct CanonicalIDTests {

    /// The pairs of the shared list, `same` and `different`.
    func pairs(_ key: String) throws -> [(String, String)] {
        let root = try BodyIDRuleTests.fixtureRoot()
        let canonical = try #require(root["canonical"] as? [String: Any])
        return try #require(canonical[key] as? [[String]]).map { ($0[0], $0[1]) }
    }

    /// Every pair of spellings of one id, in both orders: the id in the scene, then the id sent.
    func sameSpellings() throws -> [(inScene: String, sent: String)] {
        try pairs("same").flatMap { [(inScene: $0.0, sent: $0.1), (inScene: $0.1, sent: $0.0)] }
    }

    /// A pair as its code points, so a failure says which spellings it was.
    func label(_ first: String, _ second: String) -> String {
        "\(first.unicodeScalars.map(\.value)) then \(second.unicodeScalars.map(\.value))"
    }

    @Test("an argument sent under both of its names agrees when the two are one id")
    func oneSpellingAgrees() throws {
        for (a, b) in try pairs("same") {
            let agreed = try IDArguments.oneSpelling(
                a, b, argument: "outputBodyId", olderArgument: "outputBodyIdPrefix")
            #expect(agreed == a, "\(label(a, b))")
        }
        for (a, b) in try pairs("different") {
            #expect(throws: (any Error).self, "\(label(a, b))") {
                try IDArguments.oneSpelling(
                    a, b, argument: "outputBodyId", olderArgument: "outputBodyIdPrefix")
            }
        }
    }

    @Test("a file name is lowercased a code point at a time, so a capital sigma ending a word is σ")
    func lowercaseHasNoFinalSigma() {
        // The Node server's fileKey does the same, where toLowerCase() of the whole name gives ς.
        #expect("\u{391}\u{3A3}-1.brep".lowercased() == "\u{3B1}\u{3C3}-1.brep")
    }

    @Test("the list is what Swift's own comparison says")
    func listAgreesWithSwift() throws {
        let same = try pairs("same")
        let different = try pairs("different")
        #expect(same.count >= 5 && different.count >= 5)
        for (a, b) in same {
            #expect(a == b, "\(label(a, b))")
            #expect(a.lowercased() == b.lowercased())
            #expect(Array(a.utf8) != Array(b.utf8), "a pair of one spelling proves nothing")
        }
        for (a, b) in different {
            #expect(a != b, "\(label(a, b))")
        }
    }

    /// A scene of `ids`, each a box in a file of its own, and a BREP to read beside it.
    func scene(_ ids: [String]) throws -> BodyIDRuleTests.Sandbox {
        try BodyIDRuleTests.Sandbox(bodyIds: ids, source: "plate.brep")
    }

    /// Each tool that takes an id for a body it makes, and what it says to an id the scene has.
    struct TakenCase: @unchecked Sendable {
        let name: String
        let call: (String, BodyIDRuleTests.Sandbox, SceneHistory) async -> ToolText
        let reply: (String) -> String
    }

    static let taken: [TakenCase] = [
        TakenCase(
            name: "transform_body",
            call: { id, box, history in
                var options = ConstructionTools.TransformOptions(translate: SIMD3(1, 0, 0))
                options.outputBodyId = id
                return await ConstructionTools.transformBody(
                    bodyId: "src", options: options, store: box.store, history: history)
            },
            reply: { "Output body id \"\($0)\" already exists." }),
        TakenCase(
            name: "heal_shape",
            call: { id, box, history in
                await HealingTools.healShape(
                    bodyId: "src", outputBodyId: id, store: box.store, history: history)
            },
            reply: { "Output body id \"\($0)\" already exists." }),
        TakenCase(
            name: "apply_feature",
            call: { id, box, history in
                await FeatureTools.applyFeature(
                    bodyId: "src", feature: InPlaceEditTests.fillet, outputBodyId: id,
                    store: box.store, history: history)
            },
            reply: { "Output body id \"\($0)\" already exists." }),
        TakenCase(
            name: "boolean_op",
            call: { id, box, history in
                await ConstructionTools.booleanOp(
                    op: .union, aBodyId: "src", bBodyId: "other", outputBodyId: id,
                    store: box.store, history: history)
            },
            reply: { "Output body id \"\($0)\" already exists. Pass a different outputBodyId." }),
        TakenCase(
            name: "mirror_or_pattern",
            call: { id, box, history in
                var params = ConstructionTools.PatternParams()
                params.planeNormal = SIMD3(1, 0, 0)
                return await ConstructionTools.mirrorOrPattern(
                    bodyId: "src", kind: .mirror, params: params, outputBodyId: id,
                    store: box.store, history: history)
            },
            reply: { "Output body id \"\($0)\" already exists." }),
        TakenCase(
            name: "rename_body",
            call: { id, box, history in
                await SceneTools.renameBody(
                    bodyId: "src", newBodyId: id, store: box.store, history: history)
            },
            reply: { "Cannot rename: a body with id \"\($0)\" already exists." }),
        TakenCase(
            name: "read_brep",
            call: { id, box, history in
                await IOTools.readBrep(
                    inputPath: "\(box.root)/sources/plate.brep", bodyId: id, store: box.store,
                    history: history)
            },
            reply: { "Body id \"\($0)\" already exists. Pass a different bodyId." }),
    ]

    @Test("every tool that takes an id refuses an id the scene has in the other spelling")
    func takenInTheOtherSpelling() async throws {
        let spellings = try sameSpellings()
        #expect(!spellings.isEmpty)
        for tool in Self.taken {
            for (inScene, sent) in spellings {
                let box = try scene(["src", "other", inScene])
                defer { box.remove() }
                let before = try box.contents()
                let result = await tool.call(sent, box, SceneHistory())
                #expect(
                    result.isError,
                    "\(tool.name) \(label(inScene, sent)): \(result.text)")
                #expect(result.text == tool.reply(sent), "\(tool.name)")
                #expect(try box.contents() == before, "\(tool.name) changed the scene")
            }
        }
    }

    @Test("a body is found by the other spelling of its id, and its id is not rewritten")
    func foundInTheOtherSpelling() async throws {
        for (inScene, sent) in try sameSpellings() {
            let box = try scene(["src", inScene])
            defer { box.remove() }
            var options = ConstructionTools.TransformOptions(translate: SIMD3(1, 0, 0))
            options.outputBodyId = "made"
            let result = await ConstructionTools.transformBody(
                bodyId: sent, options: options, store: box.store, history: SceneHistory())
            #expect(!result.isError, "\(result.text)")
            let ids = try box.ids()
            #expect(ids == ["src", inScene, "made"])
            #expect(
                Array(ids[1].utf8) == Array(inScene.utf8), "the manifest keeps the spelling it had")
        }
    }

    @Test("heal_shape and apply_feature with the other spelling of the source's id edit in place")
    func inPlaceInTheOtherSpelling() async throws {
        for (inScene, sent) in try sameSpellings() {
            let box = try scene(["src", inScene])
            defer { box.remove() }
            let healed = await HealingTools.healShape(
                bodyId: inScene, outputBodyId: sent, store: box.store, history: SceneHistory())
            #expect(!healed.isError, "\(healed.text)")
            let applied = await FeatureTools.applyFeature(
                bodyId: inScene, feature: InPlaceEditTests.fillet, outputBodyId: sent,
                store: box.store, history: SceneHistory())
            #expect(!applied.isError, "\(applied.text)")
            #expect(try box.ids() == ["src", inScene], "a body was added")
        }
    }

    @Test("a body renamed from one spelling to another, to a new id, keeps the id as sent")
    func renamedInTheOtherSpelling() async throws {
        for (inScene, sent) in try sameSpellings() {
            let box = try scene(["src", inScene])
            defer { box.remove() }
            let history = SceneHistory()
            let same = await SceneTools.renameBody(
                bodyId: sent, newBodyId: sent, store: box.store, history: history)
            #expect(same.text == "Cannot rename: a body with id \"\(sent)\" already exists.")
            let plain = await SceneTools.renameBody(
                bodyId: sent, newBodyId: "plain", store: box.store, history: history)
            #expect(!plain.isError, "\(plain.text)")
            let back = await SceneTools.renameBody(
                bodyId: "plain", newBodyId: sent, store: box.store, history: history)
            #expect(!back.isError, "\(back.text)")
            let ids = try box.ids()
            #expect(Array(ids[1].utf8) == Array(sent.utf8))
        }
    }

    @Test("SceneBodies.add takes the other spelling for a taken id, by id and by file name")
    func sceneBodiesInTheOtherSpelling() async throws {
        let shape = try #require(Shape.box(width: 10, height: 10, depth: 10))
        for (inScene, sent) in try sameSpellings() {
            // By id.
            let byId = try scene(["src", inScene])
            defer { byId.remove() }
            await #expect(throws: ManifestError.self) {
                try await SceneBodies.add(
                    shape: shape, bodyId: sent, store: byId.store, history: SceneHistory())
            }
            // By the file a body already has: an id is a file's name, in any case.
            let byFile = try BodyIDRuleTests.Sandbox(
                bodyIds: ["other"], files: ["\(inScene).BREP"])
            defer { byFile.remove() }
            let id = try await SceneBodies.add(
                shape: shape, idPrefix: sent, store: byFile.store, history: SceneHistory())
            #expect(id == "\(sent)_1", "\(label(inScene, sent))")
        }
    }

    @Test("a write to the other spelling of a body's file name that is not there is refused")
    func claimInTheOtherSpelling() throws {
        let directory = NSTemporaryDirectory() + "occtmcp-names-\(UUID().uuidString)"
        try FileManager.default.createDirectory(
            atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        for (inScene, sent) in try sameSpellings() {
            let manifest = ScriptManifest(
                version: 1, timestamp: Date(), description: nil,
                bodies: [BodyDescriptor(id: "x", file: "\(inScene).brep")])
            let claim = SceneFiles.claim(
                on: "\(directory)/\(sent).BREP", in: manifest, outputDir: directory)
            guard case .body? = claim else {
                Issue.record("\(label(inScene, sent)): \(String(describing: claim))")
                continue
            }
        }
    }

    @Test("a file a body reads is kept when it is dropped under the other spelling of its name")
    func deleteInTheOtherSpelling() throws {
        for (inScene, sent) in try sameSpellings() {
            let box = try scene(["src"])
            defer { box.remove() }
            let file = "\(box.scene)/\(inScene).brep"
            try Data("KEPT".utf8).write(to: URL(fileURLWithPath: file))
            let manifest = ScriptManifest(
                version: 1, timestamp: Date(), description: nil,
                bodies: [BodyDescriptor(id: "x", file: "\(inScene).brep")])
            _ = box.store.deleteUnnamed(["\(sent).brep"], in: manifest)
            #expect(
                FileManager.default.fileExists(atPath: file),
                "\(label(inScene, sent))")
        }
    }

    @Test("get_scene lists a file as named however the volume spells its name")
    func listingInTheOtherSpelling() async throws {
        for (inScene, sent) in try sameSpellings() {
            let box = try scene(["src"])
            defer { box.remove() }
            try Data("BODY".utf8).write(to: URL(fileURLWithPath: "\(box.scene)/\(sent).brep"))
            try box.store.write(
                ScriptManifest(
                    version: 1, timestamp: Date(), description: nil,
                    bodies: [
                        BodyDescriptor(id: "src", file: "body-0.brep"),
                        BodyDescriptor(id: "x", file: "\(inScene).brep"),
                    ]))
            let text = await CoreTools.getScene(store: box.store).text
            #expect(
                !text.contains("Not named by the manifest"),
                "\(label(inScene, sent)): \(text.suffix(200))")
        }
    }
}
