// A call that fails or is refused leaves no body file and no `compare_versions` snapshot behind
// (SecondMouseAU/OCCTMCP#374). A call that succeeds records the scene it replaced, once.

import Foundation
import OCCTSwift
import ScriptHarness
import Testing
import simd

@testable import OCCTMCPCore

/// The tools that write the manifest.
enum SceneWriter: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case transformNew = "transform_body to a new body"
    case transformInPlace = "transform_body in place"
    case healNew = "heal_shape to a new body"
    case healInPlace = "heal_shape in place"
    case featureNew = "apply_feature to a new body"
    case featureInPlace = "apply_feature in place"
    case align = "align_bodies with apply"
    case mirror = "mirror_or_pattern"
    case boolean = "boolean_op"
    case booleanRemoving = "boolean_op with removeInputs"
    case remove = "remove_body"
    case clear = "clear_scene"
    case rename = "rename_body"
    case appearance = "set_appearance"
    case zones = "segment_mesh_zones with registerZones"

    var testDescription: String { rawValue }

    /// The id of the new body, for the writers that add one.
    static let output = "out"

    /// Writers that replace the source's file before the manifest is written.
    var writesInPlace: Bool {
        switch self {
        case .transformInPlace, .healInPlace, .featureInPlace, .align: true
        default: false
        }
    }

    func run(
        _ a: String, _ b: String, store: ManifestStore, history: SceneHistory
    ) async -> ToolText {
        switch self {
        case .transformNew, .transformInPlace:
            var options = ConstructionTools.TransformOptions(translate: SIMD3(0, 0, 1))
            if self == .transformNew { options.outputBodyId = Self.output }
            return await ConstructionTools.transformBody(
                bodyId: a, options: options, store: store, history: history)
        case .healNew, .healInPlace:
            return await HealingTools.healShape(
                bodyId: a, outputBodyId: self == .healNew ? Self.output : nil, store: store,
                history: history)
        case .featureNew, .featureInPlace:
            return await FeatureTools.applyFeature(
                bodyId: a, feature: InPlaceEditTests.fillet,
                outputBodyId: self == .featureNew ? Self.output : nil, store: store,
                history: history)
        case .align:
            return await AlignTools.alignBodies(
                bodyId: a, referenceBodyId: b, apply: true, store: store, history: history)
        case .mirror:
            var params = ConstructionTools.PatternParams()
            params.planeNormal = SIMD3(1, 0, 0)
            return await ConstructionTools.mirrorOrPattern(
                bodyId: a, kind: .mirror, params: params, outputBodyId: Self.output, store: store,
                history: history)
        case .boolean, .booleanRemoving:
            return await ConstructionTools.booleanOp(
                op: .union, aBodyId: a, bBodyId: b, outputBodyId: Self.output,
                removeInputs: self == .booleanRemoving, store: store, history: history)
        case .remove:
            return await SceneTools.removeBody(bodyId: a, store: store, history: history)
        case .clear:
            return await SceneTools.clearScene(keepHistory: true, store: store, history: history)
        case .rename:
            return await SceneTools.renameBody(
                bodyId: a, newBodyId: Self.output, store: store, history: history)
        case .appearance:
            return await SceneTools.setAppearance(
                bodyId: a, update: .init(roughness: 0.25), store: store, history: history)
        case .zones:
            // This tool takes no history: it records into the scene directory's own.
            return await MeshZoneTools.segmentMeshZones(
                bodyId: a, minRegionTriangles: 1, registerZones: true, registerCap: 2,
                render: false, registry: ZoneRegistry(), store: store)
        }
    }
}

private struct Veto: Error {}

@Suite("Failed and refused calls leave nothing behind")
struct FailedCallLeftoverTests {

    /// Two overlapping boxes with files of their own.
    ///
    /// The history registry is process wide, so the ids are new for each test.
    private func scene() throws -> (store: ManifestStore, a: String, b: String) {
        let box = try #require(Shape.box(width: 10, height: 20, depth: 30))
        let moved = try #require(box.translated(by: SIMD3(5, 0, 0)))
        let a = TopologyToolHarness.freshId("a")
        let b = TopologyToolHarness.freshId("b")
        let dir = try TopologyToolHarness.makeScene([(a, box), (b, moved)])
        return (ManifestStore(path: dir.appendingPathComponent("manifest.json").path), a, b)
    }

    private func directory(_ store: ManifestStore) -> String {
        (store.path as NSString).deletingLastPathComponent
    }

    private func remove(_ store: ManifestStore) {
        try? FileManager.default.removeItem(atPath: directory(store))
    }

    /// The scene directory's files, apart from the lock and the zone table that a call keeps.
    private func files(_ store: ManifestStore) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: directory(store)))
            .subtracting(["manifest.lock", "zones.json", "zones.lock"])
    }

    /// Run `writer`, and return its answer with the history it recorded into.
    private func run(
        _ writer: SceneWriter, _ a: String, _ b: String, store: ManifestStore
    ) async -> (result: ToolText, history: SceneHistory) {
        await OCCTMCPPaths.withOutputDirectory(URL(fileURLWithPath: directory(store))) {
            let history = writer == .zones ? SceneHistory.shared : SceneHistory()
            return (await writer.run(a, b, store: store, history: history), history)
        }
    }

    @Test(
        "a manifest write that fails leaves no new file and no snapshot",
        arguments: SceneWriter.allCases)
    func failedWrite(writer: SceneWriter) async throws {
        let (store, a, b) = try scene()
        defer { remove(store) }
        let before = try files(store)
        let manifest = try Data(contentsOf: URL(fileURLWithPath: store.path))

        let veto: ManifestWriteObserver = { _, _ in throw Veto() }
        let (result, history) = await OCCTMCPContext.$manifestWriteObserver.withValue(veto) {
            await run(writer, a, b, store: store)
        }

        #expect(result.isError, "\(result.text)")
        #expect(await history.count() == 0)
        #expect(try files(store) == before)
        #expect(try Data(contentsOf: URL(fileURLWithPath: store.path)) == manifest)
    }

    @Test(
        "a call that succeeds records the scene it replaced, once",
        arguments: SceneWriter.allCases)
    func succeeded(writer: SceneWriter) async throws {
        let (store, a, b) = try scene()
        defer { remove(store) }
        let prior = try store.requireScene()

        let (result, history) = await run(writer, a, b, store: store)

        #expect(!result.isError, "\(result.text)")
        #expect(await history.count() == 1)
        let recorded = try #require(await history.snapshot(since: 1))
        #expect(recorded.bodies.map(\.id) == prior.bodies.map(\.id))
        #expect(recorded.bodies.map(\.file) == prior.bodies.map(\.file))
        #expect(recorded.bodies.map(\.roughness) == prior.bodies.map(\.roughness))
    }

    @Test("a refused scene edit records no snapshot")
    func refused() async throws {
        let (store, a, b) = try scene()
        defer { remove(store) }
        let history = SceneHistory()
        let cases: [(label: String, result: ToolText)] = [
            (
                "remove_body",
                await SceneTools.removeBody(bodyId: "nope", store: store, history: history)
            ),
            (
                "rename_body, unknown",
                await SceneTools.renameBody(
                    bodyId: "nope", newBodyId: "c", store: store, history: history)
            ),
            (
                "rename_body, taken",
                await SceneTools.renameBody(
                    bodyId: a, newBodyId: b, store: store, history: history)
            ),
            (
                "set_appearance",
                await SceneTools.setAppearance(
                    bodyId: "nope", update: .init(opacity: 0.5), store: store, history: history)
            ),
        ]
        try #require(cases.count == 4)
        for c in cases {
            #expect(c.result.isError, "\(c.label): \(c.result.text)")
        }
        #expect(await history.count() == 0)
    }

    @Test("a refused mirror_or_pattern leaves no lineage under the id it did not take")
    func refusedPatternKeepsLineage() async throws {
        let (store, a, b) = try scene()
        defer { remove(store) }
        let output = TopologyToolHarness.freshId("mirrored")
        var params = ConstructionTools.PatternParams()
        params.planeNormal = SIMD3(1, 0, 0)
        let veto: ManifestWriteObserver = { _, _ in throw Veto() }

        let result = await OCCTMCPContext.$manifestWriteObserver.withValue(veto) {
            await ConstructionTools.mirrorOrPattern(
                bodyId: a, kind: .mirror, params: params, outputBodyId: output, store: store,
                history: SceneHistory())
        }

        #expect(result.isError, "\(result.text)")
        #expect(await HistoryRegistry.shared.graph(for: output) == nil)
    }
}
