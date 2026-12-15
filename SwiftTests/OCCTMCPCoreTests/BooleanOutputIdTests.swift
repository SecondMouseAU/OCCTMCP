// `boolean_op` with `removeInputs` may give its result the id of an input, as the Node server does
// (#364). The call writes the scene, and a selection made on that input then names the result, so
// `remap_selection` must still find the faces it named.

import Foundation
@testable import OCCTMCPCore
import OCCTSwift
import ScriptHarness
import Testing
import simd

@Suite("boolean_op gives its result an input's id")
struct BooleanOutputIdTests {

    /// Two 10 mm boxes, the second `offset` along x from the first.
    private func scene(_ a: String, _ b: String, offset: Double) throws -> ManifestStore {
        let box = try #require(Shape.box(width: 10, height: 10, depth: 10))
        let moved = try #require(box.translated(by: SIMD3(offset, 0, 0)))
        let dir = try TopologyToolHarness.makeScene([(a, box), (b, moved)])
        return ManifestStore(path: dir.appendingPathComponent("manifest.json").path)
    }

    private func directory(of store: ManifestStore) -> String {
        (store.path as NSString).deletingLastPathComponent
    }

    /// Each face `select_topology` lists on the body, by selectionId, as its centre.
    private func faces(
        of bodyId: String, in store: ManifestStore
    ) async throws -> [String: SIMD3<Double>] {
        let listed = await SelectionTools.selectTopology(bodyId: bodyId, kind: "face", store: store)
        let object = try #require(
            try JSONSerialization.jsonObject(with: Data(listed.text.utf8)) as? [String: Any],
            "\(listed.text)")
        let rows = try #require(object["selections"] as? [[String: Any]], "\(listed.text)")
        var faces: [String: SIMD3<Double>] = [:]
        for row in rows {
            let id = try #require(row["selectionId"] as? String)
            let anchor = try #require(row["anchor"] as? [String: Any])
            let center = try #require(anchor["center"] as? [Double])
            faces[id] = SIMD3(center[0], center[1], center[2])
        }
        return faces
    }

    @Test(
        "the result takes the id, and the inputs' files go",
        arguments: [
            (second: "b", taken: "a", volume: 1500.0),
            (second: "b", taken: "b", volume: 1500.0),
            (second: "a", taken: "a", volume: 1000.0),
        ])
    func resultTakesAnInputsID(second: String, taken: String, volume: Double) async throws {
        let store = try scene("a", "b", offset: 5)
        defer { try? FileManager.default.removeItem(atPath: directory(of: store)) }

        let result = await ConstructionTools.booleanOp(
            op: .union, aBodyId: "a", bBodyId: second, outputBodyId: taken, removeInputs: true,
            store: store, history: SceneHistory())
        #expect(!result.isError, "\(result.text)")

        let bodies = try store.requireScene().bodies
        let kept = second == "b" ? [] : ["b"]
        #expect(bodies.compactMap(\.id) == kept + [taken])
        let made = try #require(bodies.last)
        #expect(made.file.hasPrefix("union-\(taken)-"), "\(made.file)")
        let written = try Shape.loadBREP(fromPath: "\(directory(of: store))/\(made.file)")
        #expect(abs(try #require(written.volume) - volume) < 1e-3)
        let breps = try FileManager.default.contentsOfDirectory(atPath: directory(of: store))
            .filter { $0.hasSuffix(".brep") }
        #expect(breps.sorted() == bodies.map(\.file).sorted())
    }

    /// The entries `remap_selection` answers for `ids`.
    private func remapped(
        _ ids: [String], in store: ManifestStore
    ) async throws -> [[String: Any]] {
        let remap = await RemapTools.remapSelection(selectionIds: ids, store: store)
        let object = try #require(
            try JSONSerialization.jsonObject(with: Data(remap.text.utf8)) as? [String: Any],
            "\(remap.text)")
        return try #require(object["remapped"] as? [[String: Any]], "\(remap.text)")
    }

    @Test(
        "a boolean_op that fails at the write leaves the inputs' history alone",
        arguments: ["a", "b"])
    func failedWriteRecordsNoHistory(taken: String) async throws {
        let a = TopologyToolHarness.freshId("a")
        let b = TopologyToolHarness.freshId("b")
        let store = try scene(a, b, offset: 5)
        defer {
            try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: store.path)
            try? FileManager.default.removeItem(atPath: directory(of: store))
        }
        let takenId = taken == "a" ? a : b
        let selected = try await faces(of: takenId, in: store).keys.sorted()
        #expect(selected.count == 6)
        // The manifest stays readable, but the atomic replace of it fails.
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: store.path)

        let result = await ConstructionTools.booleanOp(
            op: .union, aBodyId: a, bBodyId: b, outputBodyId: takenId, removeInputs: true,
            store: store, history: SceneHistory())
        #expect(result.isError, "\(result.text)")

        let entries = try await remapped(selected, in: store)
        #expect(entries.count == 6)
        for entry in entries {
            let old = try #require(entry["originalSelectionId"] as? String)
            #expect(entry["fate"] as? String == "preserved", "\(old)")
            #expect(entry["newSelectionIds"] as? [String] == [old])
        }
    }

    @Test("an input's graph is not carried to a shape that lacks its faces")
    func graphNotCarriedWithoutFaces() async throws {
        let box = try #require(Shape.box(width: 10, height: 10, depth: 10))
        let other = try #require(box.translated(by: SIMD3(20, 0, 0)))
        let graph = try #require(BRepGraph(shape: box))
        let registry = HistoryRegistry()

        let carried = await registry.continueUnchanged(
            bodyId: "a", path: "/nowhere", input: other, output: box, graph: graph)
        #expect(!carried)
        #expect(await registry.graph(for: "a") == nil)
        // The same graph is carried to a shape that has every face of the input.
        let kept = await registry.continueUnchanged(
            bodyId: "a", path: "/nowhere", input: box, output: box, graph: graph)
        #expect(kept)
        #expect(await registry.graph(for: "a")?.instanceID == graph.instanceID)
    }

    // Overlapping boxes have history to carry a selection. Disjoint ones have none, since a union
    // leaves their faces as they were. A read of the result between the two calls builds a graph
    // of it when none was kept.
    @Test(
        "a selection on the input whose id the result takes still names its face",
        arguments: [
            (taken: "a", offset: 5.0, outer: -5.0),
            (taken: "b", offset: 5.0, outer: 10.0),
            (taken: "a", offset: 20.0, outer: -5.0),
            (taken: "b", offset: 20.0, outer: 25.0),
        ], [false, true])
    func selectionFollows(
        input: (taken: String, offset: Double, outer: Double), readFirst: Bool
    ) async throws {
        let (taken, offset, outer) = input
        // The selection and history registries are process wide, so the ids must be new.
        let a = TopologyToolHarness.freshId("a")
        let b = TopologyToolHarness.freshId("b")
        let store = try scene(a, b, offset: offset)
        defer { try? FileManager.default.removeItem(atPath: directory(of: store)) }
        let takenId = taken == "a" ? a : b

        let before = try await faces(of: takenId, in: store)
        #expect(before.count == 6)
        // The input's face that points away from the other box, which no union changes.
        let selected = try #require(before.first { $0.value == SIMD3(outer, 0, 0) }?.key)

        let result = await ConstructionTools.booleanOp(
            op: .union, aBodyId: a, bBodyId: b, outputBodyId: takenId, removeInputs: true,
            store: store, history: SceneHistory())
        #expect(!result.isError, "\(result.text)")
        if readFirst {
            let listed = try await faces(of: takenId, in: store)
            #expect(!listed.isEmpty)
        }

        let entry = try #require(try await remapped([selected], in: store).first)
        #expect(entry["fate"] as? String == "preserved", "\(entry)")
        let renamed = try #require((entry["newSelectionIds"] as? [String])?.first)
        let after = try await faces(of: takenId, in: store)
        let center = try #require(after[renamed], "\(renamed) is not a face of the result")
        #expect(simd_length(center - SIMD3(outer, 0, 0)) < 1e-6, "\(renamed) is at \(center)")
    }
}
