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

    // Overlapping boxes have history to carry a selection. Disjoint ones have none, since a union
    // leaves their faces as they were.
    @Test(
        "a selection on the input whose id the result takes still names its face",
        arguments: [
            (taken: "a", offset: 5.0, outer: -5.0),
            (taken: "b", offset: 5.0, outer: 10.0),
            (taken: "a", offset: 20.0, outer: -5.0),
            (taken: "b", offset: 20.0, outer: 25.0),
        ])
    func selectionFollows(taken: String, offset: Double, outer: Double) async throws {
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

        let remap = await RemapTools.remapSelection(selectionIds: [selected], store: store)
        let object = try #require(
            try JSONSerialization.jsonObject(with: Data(remap.text.utf8)) as? [String: Any])
        let entry = try #require((object["remapped"] as? [[String: Any]])?.first)
        #expect(entry["fate"] as? String == "preserved", "\(remap.text)")
        let renamed = try #require((entry["newSelectionIds"] as? [String])?.first)
        let after = try await faces(of: takenId, in: store)
        let center = try #require(after[renamed], "\(renamed) is not a face of the result")
        #expect(simd_length(center - SIMD3(outer, 0, 0)) < 1e-6, "\(renamed) is at \(center)")
    }
}
