// A tool that leaves a body as it was leaves that body's selections on its own faces and edges
// (SecondMouseAU/OCCTMCP#372): a boolean_op that keeps its inputs, and apply_feature or heal_shape
// into a new body. History recorded on the source's graph made `remap_selection` answer with the
// result's indices under the source's id.

import Foundation
import MCP
import OCCTSwift
import ScriptHarness
import Testing
import simd

@testable import OCCTMCPCore

@Suite("Selections on a body a tool leaves as it was")
struct KeptBodySelectionTests {

    /// Two 10 mm boxes, the second `offset` along x from the first.
    ///
    /// The selection and history registries are process wide, so the ids are new for each test.
    private func scene(offset: Double) throws -> (store: ManifestStore, a: String, b: String) {
        let box = try #require(Shape.box(width: 10, height: 10, depth: 10))
        let moved = try #require(box.translated(by: SIMD3(offset, 0, 0)))
        let a = TopologyToolHarness.freshId("a")
        let b = TopologyToolHarness.freshId("b")
        let dir = try TopologyToolHarness.makeScene([(a, box), (b, moved)])
        return (ManifestStore(path: dir.appendingPathComponent("manifest.json").path), a, b)
    }

    private func remove(_ store: ManifestStore) {
        try? FileManager.default.removeItem(
            atPath: (store.path as NSString).deletingLastPathComponent)
    }

    /// Every face and edge `select_topology` lists on the body, by selectionId.
    private func selections(of bodyId: String, in store: ManifestStore) async throws -> [String] {
        var ids: [String] = []
        for kind in ["face", "edge"] {
            let listed = await SelectionTools.selectTopology(
                bodyId: bodyId, kind: kind, store: store)
            let object = try #require(
                try JSONSerialization.jsonObject(with: Data(listed.text.utf8)) as? [String: Any],
                "\(listed.text)")
            let rows = try #require(object["selections"] as? [[String: Any]], "\(listed.text)")
            ids += try rows.map { try #require($0["selectionId"] as? String) }
        }
        // A box: six faces and twelve edges.
        try #require(ids.count == 18, "\(ids)")
        return ids
    }

    /// Asserts that `remap_selection` answers each of `ids` with itself.
    private func expectUnmoved(
        _ ids: [String], in store: ManifestStore, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let remap = await RemapTools.remapSelection(selectionIds: ids, store: store)
        let object = try #require(
            try JSONSerialization.jsonObject(with: Data(remap.text.utf8)) as? [String: Any],
            "\(remap.text)")
        let entries = try #require(object["remapped"] as? [[String: Any]], "\(remap.text)")
        #expect(entries.count == ids.count, sourceLocation: sourceLocation)
        let moved = entries.filter { entry in
            (entry["newSelectionIds"] as? [String])
                != (entry["originalSelectionId"] as? String).map { [$0] }
                || entry["fate"] as? String != "preserved"
        }
        #expect(moved.isEmpty, "\(moved)", sourceLocation: sourceLocation)
    }

    @Test(
        "after a boolean_op that keeps its inputs, their selections stay on them",
        arguments: [
            (op: "union", offset: 5.0),
            (op: "union", offset: 20.0),
            (op: "subtract", offset: 5.0),
            (op: "intersect", offset: 5.0),
            (op: "split", offset: 5.0),
        ])
    func booleanKeepingItsInputs(op: String, offset: Double) async throws {
        let (store, a, b) = try scene(offset: offset)
        defer { remove(store) }
        let onA = try await selections(of: a, in: store)
        let onB = try await selections(of: b, in: store)

        let result = await ConstructionTools.booleanOp(
            op: try #require(ConstructionTools.BooleanOp(rawValue: op)), aBodyId: a, bBodyId: b,
            outputBodyId: TopologyToolHarness.freshId("out"), store: store,
            history: SceneHistory())
        #expect(!result.isError, "\(result.text)")

        try await expectUnmoved(onA, in: store)
        try await expectUnmoved(onB, in: store)
    }

    @Test("after apply_feature into a new body, the source's selections stay on it")
    func featureIntoNewBody() async throws {
        let (store, a, b) = try scene(offset: 20)
        defer { remove(store) }
        let onA = try await selections(of: a, in: store)

        let result = await FeatureTools.applyFeature(
            bodyId: a, feature: InPlaceEditTests.fillet,
            outputBodyId: TopologyToolHarness.freshId("filleted"), store: store,
            history: SceneHistory())
        #expect(!result.isError, "\(result.text)")

        try await expectUnmoved(onA, in: store)
    }

    /// Runs the first face's wire the wrong way round in the box's BREP file.
    ///
    /// Healing replaces that face, so `heal_shape` has history to record, which it has none of for
    /// a box as written.
    private func reverseAWire(_ store: ManifestStore, _ bodyId: String) throws {
        let path = "\((store.path as NSString).deletingLastPathComponent)/\(bodyId).brep"
        var lines = try String(contentsOfFile: path, encoding: .utf8).components(separatedBy: "\n")
        let face = try #require(lines.firstIndex(of: "Fa"))
        let wires = try #require(
            lines[face...].firstIndex { $0.hasPrefix("+") && $0.hasSuffix("*") })
        lines[wires] = "-" + lines[wires].dropFirst()
        try lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
    }

    @Test(
        "after heal_shape, a kept source's selections stay on it, and a body healed in place records",
        arguments: [false, true])
    func heal(inPlace: Bool) async throws {
        let (store, a, _) = try scene(offset: 20)
        defer { remove(store) }
        try reverseAWire(store, a)
        let onA = try await selections(of: a, in: store)

        let result = await HealingTools.healShape(
            bodyId: a, outputBodyId: inPlace ? nil : TopologyToolHarness.freshId("healed"),
            store: store, history: SceneHistory())
        #expect(!result.isError, "\(result.text)")

        let records = try #require(await HistoryRegistry.shared.graph(for: a)).historyRecordCount
        if inPlace {
            // The control: healing this shape does record history.
            #expect(records > 0)
        } else {
            #expect(records == 0)
            try await expectUnmoved(onA, in: store)
        }
    }
}
