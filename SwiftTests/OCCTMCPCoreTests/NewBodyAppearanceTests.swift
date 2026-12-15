// A new body takes its source's name and appearance as the manifest has them when the new body is
// written, not as they were when the call began (SecondMouseAU/OCCTMCP#386): a `set_appearance`
// made while the call runs is in the new body, as it is in the Node server's. A source that has
// gone, or has another id, leaves nothing written, as it did.

import Foundation
import OCCTSwift
import ScriptHarness
import Testing
import simd

@testable import OCCTMCPCore

extension ZoneRegistry {
    /// Occupies the actor until `release` is signalled, so that calls which need it pile up.
    fileprivate func hold(
        resuming held: CheckedContinuation<Void, Never>, until release: DispatchSemaphore
    ) {
        held.resume()
        _ = release.wait(timeout: .now() + 20)
    }
}

/// The tools that make a new body from a source body.
enum BodyMaker: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case transform = "transform_body"
    case heal = "heal_shape"
    case feature = "apply_feature"
    case mirror = "mirror_or_pattern"

    var testDescription: String { rawValue }

    func run(source: String, into output: String, store: ManifestStore) async -> ToolText {
        switch self {
        case .transform:
            return await ConstructionTools.transformBody(
                bodyId: source, options: .init(translate: SIMD3(1000, 0, 0), outputBodyId: output),
                store: store, history: SceneHistory())
        case .heal:
            return await HealingTools.healShape(
                bodyId: source, outputBodyId: output, store: store, history: SceneHistory())
        case .feature:
            return await FeatureTools.applyFeature(
                bodyId: source, feature: InPlaceEditTests.fillet, outputBodyId: output,
                store: store, history: SceneHistory())
        case .mirror:
            var params = ConstructionTools.PatternParams()
            params.planeNormal = SIMD3(1, 0, 0)
            return await ConstructionTools.mirrorOrPattern(
                bodyId: source, kind: .mirror, params: params, outputBodyId: output, store: store,
                history: SceneHistory())
        }
    }

    /// The name the new body has when its source is called `name`.
    func name(ofSourceNamed name: String) -> String {
        self == .mirror ? "mirror \(name)" : name
    }
}

@Suite("A new body takes its source's name and appearance as they are when it is written", .serialized)
struct NewBodyAppearanceTests {

    static let output = "made"

    /// A scene of one box, named "original", red, with its own roughness and metallic.
    private func scene() throws -> (store: ManifestStore, source: String) {
        let source = TopologyToolHarness.freshId("src")
        let dir = NSTemporaryDirectory() + "occtmcp-appearance-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let box = try #require(Shape.box(width: 10, height: 10, depth: 10))
        try Exporter.writeBREP(shape: box, to: URL(fileURLWithPath: "\(dir)/\(source).brep"))
        let store = ManifestStore(path: "\(dir)/manifest.json")
        try store.write(
            ScriptManifest(
                description: "appearance",
                bodies: [
                    BodyDescriptor(
                        id: source, file: "\(source).brep", name: "original", color: [1, 0, 0, 1],
                        roughness: 0.1, metallic: 0.2)
                ]))
        return (store, source)
    }

    private func directory(_ store: ManifestStore) -> String {
        (store.path as NSString).deletingLastPathComponent
    }

    private func remove(_ store: ManifestStore) {
        try? FileManager.default.removeItem(atPath: directory(store))
    }

    private func files(_ store: ManifestStore) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: directory(store)))
    }

    /// The change another caller makes to the source while a call runs.
    private func restyle(_ source: String, _ store: ManifestStore) async -> ToolText {
        await SceneTools.setAppearance(
            bodyId: source,
            update: .init(color: [0, 0, 1, 1], roughness: 0.75, metallic: 0.5, name: "renamed"),
            store: store, history: SceneHistory())
    }

    @Test("without a change meanwhile, the new body has the source's name and appearance")
    func control() async throws {
        for maker in BodyMaker.allCases {
            let (store, source) = try scene()
            defer { remove(store) }

            let result = await maker.run(source: source, into: Self.output, store: store)

            #expect(!result.isError, "\(maker): \(result.text)")
            let made = try #require(try store.requireScene().body(withId: Self.output))
            #expect(made.name == maker.name(ofSourceNamed: "original"), "\(maker)")
            #expect(made.color == [1, 0, 0, 1], "\(maker)")
            #expect(made.roughness == 0.1, "\(maker)")
            #expect(made.metallic == 0.2, "\(maker)")
        }
    }

    @Test(
        "a set_appearance made while the call runs is in the new body",
        arguments: BodyMaker.allCases)
    func restyledWhileTheCallRuns(maker: BodyMaker) async throws {
        let (store, source) = try scene()
        defer { remove(store) }

        let results = try await InPlaceEditTests().overlapped(
            { await maker.run(source: source, into: Self.output, store: store) },
            { await restyle(source, store) })

        #expect(results.allSatisfy { !$0.isError }, "\(results.map(\.text))")
        let made = try #require(try store.requireScene().body(withId: Self.output))
        #expect(made.name == maker.name(ofSourceNamed: "renamed"))
        #expect(made.color == [0, 0, 1, 1])
        #expect(made.roughness == 0.75)
        #expect(made.metallic == 0.5)
        // The source is as the change left it.
        let kept = try #require(try store.requireScene().body(withId: source))
        #expect(kept.name == "renamed")
    }

    @Test(
        "a source renamed while the call runs leaves nothing written",
        arguments: BodyMaker.allCases)
    func sourceGivenAnotherId(maker: BodyMaker) async throws {
        let (store, source) = try scene()
        defer { remove(store) }
        let before = try files(store)

        let results = try await InPlaceEditTests().overlapped(
            { await maker.run(source: source, into: Self.output, store: store) },
            {
                await SceneTools.renameBody(
                    bodyId: source, newBodyId: "moved", store: store, history: SceneHistory())
            })

        #expect(!results[1].isError, "\(results[1].text)")
        #expect(results[0].isError, "\(results[0].text)")
        #expect(results[0].text == "Body not found: \(source)")
        #expect(try store.requireScene().bodies.compactMap(\.id) == ["moved"])
        let left = try files(store).subtracting(before)
        #expect(left.isEmpty, "left behind: \(left)")
    }

    @Test(
        "a source taken out of the scene while the call runs leaves nothing written",
        arguments: BodyMaker.allCases)
    func sourceRemoved(maker: BodyMaker) async throws {
        let (store, source) = try scene()
        defer { remove(store) }
        let before = try files(store)

        let results = try await InPlaceEditTests().overlapped(
            { await maker.run(source: source, into: Self.output, store: store) },
            {
                // The body leaves the manifest and its file stays, so that the call reaches its write.
                do {
                    try store.update { current in
                        let current = try current.requiringScene()
                        return current.replacing(bodies: [])
                    }
                    return .init("removed")
                } catch {
                    return .init("\(error)", isError: true)
                }
            })

        #expect(!results[1].isError, "\(results[1].text)")
        #expect(results[0].isError, "\(results[0].text)")
        #expect(results[0].text == "Body not found: \(source)")
        #expect(try store.requireScene().bodies.isEmpty)
        let left = try files(store).subtracting(before)
        #expect(left.isEmpty, "left behind: \(left)")
    }

    // MARK: - segment_mesh_zones

    /// Starts `segment_mesh_zones` with `registerZones` while its zone registry is busy, and runs
    /// `change` before it can go on.
    @MainActor
    private func segmentWhile(
        _ source: String, _ store: ManifestStore, change: () async -> Void
    ) async throws -> ToolText {
        let registry = ZoneRegistry()
        let release = DispatchSemaphore(value: 0)
        await withCheckedContinuation { held in
            _ = Task(executorPreference: SingleThreadExecutor()) {
                await registry.hold(resuming: held, until: release)
            }
        }
        defer { release.signal() }
        let call = Task {
            await MeshZoneTools.segmentMeshZones(
                bodyId: source, minRegionTriangles: 1, registerZones: true, registerCap: 2,
                render: false, registry: registry, store: store)
        }
        try await Task.sleep(for: .milliseconds(300))
        await change()
        release.signal()
        return await call.value
    }

    @MainActor
    @Test("segment_mesh_zones names the zone bodies from the source's name as it is when they are written")
    func zoneBodiesTakeTheCurrentName() async throws {
        let (store, source) = try scene()
        defer { remove(store) }

        let result = try await segmentWhile(source, store) {
            _ = await restyle(source, store)
        }

        #expect(!result.isError, "\(result.text)")
        let bodies = try store.requireScene().bodies
        let zones = bodies.filter { $0.id?.hasPrefix("\(source)_zone") == true }
        #expect(zones.compactMap(\.name).sorted() == ["renamed zone 0", "renamed zone 1"])
    }

    @MainActor
    @Test("segment_mesh_zones registers no zone bodies for a source renamed while it ran")
    func zoneBodiesOfASourceGivenAnotherId() async throws {
        let (store, source) = try scene()
        defer { remove(store) }

        let result = try await segmentWhile(source, store) {
            _ = await SceneTools.renameBody(
                bodyId: source, newBodyId: "moved", store: store, history: SceneHistory())
        }

        #expect(result.isError, "\(result.text)")
        #expect(
            result.text == "Body not found: \(source). No zone bodies were registered.",
            "\(result.text)")
        #expect(try store.requireScene().bodies.compactMap(\.id) == ["moved"])
        let zoneFiles = try files(store).filter { $0.contains("_zone") }
        #expect(zoneFiles.isEmpty, "orphaned zone files: \(zoneFiles)")
        // The zones of a body the scene no longer has are dropped again, not left pointing at it.
        let recorded = ZonesStore(outputDir: directory(store)).read().zones
        #expect(recorded.filter { $0.bodyId == source }.isEmpty, "zones left for \(source)")
    }
}
