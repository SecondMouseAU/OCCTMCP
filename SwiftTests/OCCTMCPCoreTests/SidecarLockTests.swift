// zones.json and provenance.json (SecondMouseAU/OCCTMCP#383): every change is read, made and
// written under zones.lock or provenance.lock, so overlapping calls each take effect, and a file
// that cannot be read is reported and left as it is.

import Foundation
import OCCTSwift
import ScriptHarness
import Testing
import simd

@testable import OCCTMCPCore

/// The calls that change zones.json.
enum ZoneWriter: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case record = "ZoneRegistry.recordBatch"
    case clear = "ZoneRegistry.clear"
    case clearZones = "clear_zones"
    case segment = "segment_mesh_zones"

    var testDescription: String { rawValue }
}

/// The calls that change provenance.json.
enum ProvenanceWriter: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case upsert = "ProvenanceStore.upsert"
    case remove = "ProvenanceStore.remove"
    case clear = "ProvenanceStore.clear"

    var testDescription: String { rawValue }
}

@Suite("zones.json and provenance.json are changed under their locks", .serialized)
struct SidecarLockTests {

    // MARK: - Fixtures

    struct Fixture: Sendable {
        let store: ManifestStore
        let zones: ZonesStore

        var directory: String { (store.path as NSString).deletingLastPathComponent }
        var provenancePath: String { "\(directory)/provenance.json" }
        var provenanceLockPath: String { "\(directory)/provenance.lock" }
        func remove() { try? FileManager.default.removeItem(atPath: directory) }
    }

    static func record(_ bodyId: String, _ index: Int) -> ZoneRecord {
        ZoneRecord(
            zoneId: "zone:\(bodyId)#\(index)", bodyId: bodyId, index: index,
            triangleIndices: [0, 1, 2], areaMm2: 42,
            fit: ZoneFit(
                kind: "plane", params: [0, 0, 1, 0], residualRmsMm: 0.01, residualMaxMm: 0.02,
                inlierRatio: 1),
            params: SegmentParamsUsed(
                maxDihedralDegrees: 20, mergeRelativeTolerance: 0.004, maxMergeAngleDegrees: 50,
                minRegionTriangles: 8, maxZones: 64, deflection: 0.5),
            meshSignature: MeshSignature(
                triangleCount: 100, bboxMin: [0, 0, 0], bboxMax: [10, 10, 10]),
            slippage: ZoneSlippage(
                kind: "cylinder", axisPoint: [0, 0, 0], axisDirection: [0, 0, 1],
                pitchPerRadianMm: nil, confidence: 0.9, erosionSkipped: true)
        )
    }

    static func provenance(_ source: String) -> ProvenanceRecord {
        ProvenanceRecord(
            sourceBodyId: source,
            transform: .mirror(planeOrigin: .zero, planeNormal: SIMD3<Double>(1, 0, 0)))
    }

    /// A scene of the 10 x 20 x 30 box "box" and the plain body "m", whose zones.json holds one
    /// zone of the body "seed" and whose provenance.json holds a record for "seed".
    private func fixture() async throws -> Fixture {
        let box = try #require(Shape.box(width: 10, height: 20, depth: 30))
        let dir = try TopologyToolHarness.makeScene([("box", box), ("m", box)])
        let store = ManifestStore(path: dir.appendingPathComponent("manifest.json").path)
        let zones = ZonesStore(outputDir: dir.path)
        try zones.write(ZonesSidecar(zones: [Self.record("seed", 0)]))
        try await ProvenanceStore().upsert(
            bodyId: "seed", record: Self.provenance("origin"), outputDir: dir.path)
        return Fixture(store: store, zones: zones)
    }

    private func bytes(_ path: String) throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: path))
    }

    /// Another writer's hold on the lock at `path`, until `body` returns.
    private func holdingLock<T>(_ path: String, _ body: () async throws -> T) async throws -> T {
        let descriptor = open(path, O_RDWR | O_CREAT, 0o644)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        try #require(flock(descriptor, LOCK_EX) == 0)
        return try await body()
    }

    private func runZoneWriter(_ writer: ZoneWriter, _ fixture: Fixture) async -> ToolText {
        let registry = ZoneRegistry()
        switch writer {
        case .record:
            do {
                try await registry.recordBatch([Self.record("made", 0)], store: fixture.zones)
                return .init("recorded")
            } catch {
                return .zonesFailure(error)
            }
        case .clear:
            do {
                try await registry.clear(bodyId: "seed", store: fixture.zones)
                return .init("cleared")
            } catch {
                return .zonesFailure(error)
            }
        case .clearZones:
            return await RegistryIntrospectionTools.clearZones(
                bodyId: "seed", registry: registry, store: fixture.store)
        case .segment:
            return await MeshZoneTools.segmentMeshZones(
                bodyId: "box", minRegionTriangles: 1, render: false, registry: registry,
                store: fixture.store)
        }
    }

    /// Whether the sidecar holds what `writer` does.
    private func holdsChange(of writer: ZoneWriter, _ sidecar: ZonesSidecar) -> Bool {
        let bodies = Set(sidecar.zones.map(\.bodyId))
        switch writer {
        case .record: return bodies.contains("made")
        case .clear, .clearZones: return !bodies.contains("seed")
        case .segment: return bodies.contains("box")
        }
    }

    private func runProvenanceWriter(
        _ writer: ProvenanceWriter, _ fixture: Fixture
    ) async throws {
        let store = ProvenanceStore()
        switch writer {
        case .upsert:
            try await store.upsert(
                bodyId: "made", record: Self.provenance("src"), outputDir: fixture.directory)
        case .remove:
            try await store.remove(bodyId: "seed", outputDir: fixture.directory)
        case .clear:
            try await store.clear(outputDir: fixture.directory)
        }
    }

    // MARK: - Overlapping changes: zones.json

    @Test(
        "a zones change waits for another writer's lock, and is made to the file as it is then",
        arguments: ZoneWriter.allCases)
    func zonesWaitForTheLock(writer: ZoneWriter) async throws {
        let fixture = try await fixture()
        defer { fixture.remove() }
        let before = try bytes(fixture.zones.path)

        let call = try await holdingLock(fixture.zones.lockPath) {
            // Its wait for the lock blocks a thread, so it gets one of its own.
            let call = Task(executorPreference: SingleThreadExecutor()) {
                await runZoneWriter(writer, fixture)
            }
            // A segmentation computes before it comes to the lock, so it gets longer to be waiting
            // there when the other writer's change lands: otherwise it could read that change
            // without the lock and pass.
            try await Task.sleep(for: writer == .segment ? .seconds(4) : .milliseconds(500))
            #expect(try bytes(fixture.zones.path) == before, "written while the lock was held")
            // What the other writer adds before it lets go.
            var theirs = try fixture.zones.load()
            theirs.zones.append(Self.record("theirs", 0))
            try JSONEncoder().encode(theirs)
                .write(to: URL(fileURLWithPath: fixture.zones.path), options: .atomic)
            return call
        }

        let result = await call.value
        #expect(!result.isError, "\(result.text)")
        let after = try fixture.zones.load()
        #expect(after.zones.contains { $0.bodyId == "theirs" }, "their change was lost")
        #expect(holdsChange(of: writer, after), "the call's change was lost")
    }

    @Test("two registries recording at once, as two servers do, keep every body's zones")
    func overlappingRegistries() async throws {
        let fixture = try await fixture()
        defer { fixture.remove() }
        let zones = fixture.zones
        let failures = await withTaskGroup(of: String?.self) { group in
            for index in 0..<40 {
                group.addTask {
                    do {
                        try await ZoneRegistry().recordBatch(
                            [Self.record("body\(index)", 0)], store: zones)
                        return nil
                    } catch {
                        return "\(error)"
                    }
                }
            }
            return await group.compactMap { $0 }.reduce(into: [String]()) { $0.append($1) }
        }
        #expect(failures.isEmpty, "\(failures)")
        let bodies = Set(try fixture.zones.load().zones.map(\.bodyId))
        #expect(bodies == Set((0..<40).map { "body\($0)" }).union(["seed"]))
    }

    @Test("a registry that has not read the file keeps what another registry recorded")
    func staleRegistryKeepsTheOthersZones() async throws {
        let fixture = try await fixture()
        defer { fixture.remove() }
        let first = ZoneRegistry()
        try await first.loadSidecarIfNeeded(store: fixture.zones)
        // Another server records after the first one read the file.
        try await ZoneRegistry().recordBatch([Self.record("theirs", 0)], store: fixture.zones)

        try await first.recordBatch([Self.record("mine", 0)], store: fixture.zones)

        #expect(
            Set(try fixture.zones.load().zones.map(\.bodyId)) == ["seed", "theirs", "mine"])
        #expect(await first.all().count == 3, "the cache was not brought up to the file")
    }

    // MARK: - Overlapping changes: provenance.json

    @Test(
        "a provenance change waits for another writer's lock, and is made to the file as it is then",
        arguments: ProvenanceWriter.allCases)
    func provenanceWaitsForTheLock(writer: ProvenanceWriter) async throws {
        let fixture = try await fixture()
        defer { fixture.remove() }
        let before = try bytes(fixture.provenancePath)

        let call = try await holdingLock(fixture.provenanceLockPath) {
            let call = Task(executorPreference: SingleThreadExecutor()) {
                try await runProvenanceWriter(writer, fixture)
            }
            try await Task.sleep(for: .milliseconds(500))
            #expect(try bytes(fixture.provenancePath) == before, "changed while the lock was held")
            // What the other writer adds before it lets go.
            var theirs = try JSONDecoder().decode(
                [String: ProvenanceRecord].self, from: before)
            theirs["theirs"] = Self.provenance("other")
            try JSONEncoder().encode(theirs)
                .write(to: URL(fileURLWithPath: fixture.provenancePath), options: .atomic)
            return call
        }

        try await call.value
        let exists = FileManager.default.fileExists(atPath: fixture.provenancePath)
        switch writer {
        case .upsert:
            let after = try await ProvenanceStore().load(outputDir: fixture.directory)
            #expect(after["theirs"] != nil, "their change was lost")
            #expect(after["made"] != nil, "the call's change was lost")
        case .remove:
            let after = try await ProvenanceStore().load(outputDir: fixture.directory)
            #expect(after["theirs"] != nil, "their change was lost")
            #expect(after["seed"] == nil, "the call's change was lost")
        case .clear:
            #expect(!exists, "clear left the file")
        }
    }

    @Test("two provenance stores changing at once, as two servers do, keep every record")
    func overlappingStores() async throws {
        let fixture = try await fixture()
        defer { fixture.remove() }
        let directory = fixture.directory
        let failures = await withTaskGroup(of: String?.self) { group in
            for index in 0..<40 {
                group.addTask {
                    do {
                        try await ProvenanceStore().upsert(
                            bodyId: "body\(index)", record: Self.provenance("src\(index)"),
                            outputDir: directory)
                        return nil
                    } catch {
                        return "\(error)"
                    }
                }
            }
            return await group.compactMap { $0 }.reduce(into: [String]()) { $0.append($1) }
        }
        #expect(failures.isEmpty, "\(failures)")
        let records = try await ProvenanceStore().load(outputDir: directory)
        #expect(Set(records.keys) == Set((0..<40).map { "body\($0)" }).union(["seed"]))
    }

    @Test("a lock held past the timeout is an error, and nothing is written")
    func lockTimeout() async throws {
        let fixture = try await fixture()
        defer { fixture.remove() }
        let zonesBefore = try bytes(fixture.zones.path)
        let provenanceBefore = try bytes(fixture.provenancePath)
        let impatientZones = ZonesStore(path: fixture.zones.path, lockTimeout: 0.1)
        let impatientProvenance = ProvenanceStore(lockTimeout: 0.1)

        try await holdingLock(impatientZones.lockPath) {
            _ = #expect(
                throws: SidecarError.lockTimeout(sidecar: "zones", path: impatientZones.lockPath)
            ) {
                try impatientZones.update { $0.zones = [] }
            }
        }
        try await holdingLock(fixture.provenanceLockPath) {
            await #expect(
                throws: SidecarError.lockTimeout(
                    sidecar: "provenance", path: fixture.provenanceLockPath)
            ) {
                try await impatientProvenance.upsert(
                    bodyId: "x", record: Self.provenance("y"), outputDir: fixture.directory)
            }
        }
        #expect(try bytes(fixture.zones.path) == zonesBefore)
        #expect(try bytes(fixture.provenancePath) == provenanceBefore)
    }

    // MARK: - A file that cannot be read: zones.json

    @Test(
        "a zones.json that cannot be read is reported and left as it is",
        arguments: ZoneWriter.allCases, ["{ half", "{}", ""])
    func unreadableZonesAreLeftAlone(writer: ZoneWriter, content: String) async throws {
        let fixture = try await fixture()
        defer { fixture.remove() }
        try Data(content.utf8).write(to: URL(fileURLWithPath: fixture.zones.path))

        let result = await runZoneWriter(writer, fixture)

        #expect(result.isError, "\(result.text)")
        #expect(
            result.text.hasPrefix(
                "The zones file \(fixture.zones.path) exists but could not be read ("),
            "\(result.text)")
        #expect(
            result.text.hasSuffix("It was not modified. Fix or delete the file to go on."),
            "\(result.text)")
        #expect(try bytes(fixture.zones.path) == Data(content.utf8))
        // Nothing the refused call made: no zone bodies, no new files.
        #expect(try fixture.store.requireScene().bodies.compactMap(\.id).sorted() == ["box", "m"])
    }

    @Test("write, update and recordBatch refuse a zones.json they could not read, and keep the cache")
    func registryKeepsItsCacheAndRetries() async throws {
        let fixture = try await fixture()
        defer { fixture.remove() }
        let good = try bytes(fixture.zones.path)
        try Data("{ half".utf8).write(to: URL(fileURLWithPath: fixture.zones.path))
        let registry = ZoneRegistry()

        await #expect(throws: SidecarError.self) {
            try await registry.loadSidecarIfNeeded(store: fixture.zones)
        }
        await #expect(throws: SidecarError.self) {
            try await registry.recordBatch([Self.record("made", 0)], store: fixture.zones)
        }
        await #expect(throws: SidecarError.self) {
            try fixture.zones.write(ZonesSidecar())
        }
        #expect(await registry.all().isEmpty, "a refused call changed the cache")
        #expect(try bytes(fixture.zones.path) == Data("{ half".utf8))
        // `read` is for hosts: it answers empty and does not touch the file.
        #expect(fixture.zones.read().zones.isEmpty)

        // The file is mended: the next call reads it, which the refused one did not mark as read.
        try good.write(to: URL(fileURLWithPath: fixture.zones.path))
        try await registry.loadSidecarIfNeeded(store: fixture.zones)
        #expect(await registry.zone("zone:seed#0") != nil)
    }

    @Test(
        "a zones.json that may not be opened is not taken for an absent one",
        .enabled(if: getuid() != 0, "root reads any file"))
    func forbiddenIsNotAbsent() async throws {
        let fixture = try await fixture()
        let path = fixture.zones.path
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
            fixture.remove()
        }
        let before = try bytes(path)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)

        let result = await runZoneWriter(.record, fixture)

        #expect(result.isError, "\(result.text)")
        #expect(result.text.contains("could not be read"), "\(result.text)")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        #expect(try bytes(path) == before)
    }

    // MARK: - A file that cannot be read: provenance.json

    @Test(
        "a provenance.json that cannot be read is reported and left as it is",
        arguments: ProvenanceWriter.allCases, ["{ half", "[]", ""])
    func unreadableProvenanceIsLeftAlone(writer: ProvenanceWriter, content: String) async throws {
        let fixture = try await fixture()
        defer { fixture.remove() }
        try Data(content.utf8).write(to: URL(fileURLWithPath: fixture.provenancePath))

        let thrown = await #expect(throws: SidecarError.self) {
            try await runProvenanceWriter(writer, fixture)
        }
        let message = try #require(thrown).localizedDescription
        #expect(
            message.hasPrefix(
                "The provenance file \(fixture.provenancePath) exists but could not be read ("),
            "\(message)")
        #expect(
            message.hasSuffix("It was not modified. Fix or delete the file to go on."),
            "\(message)")
        #expect(try bytes(fixture.provenancePath) == Data(content.utf8))
        // `read` is for hosts: it answers empty and does not touch the file.
        #expect(await ProvenanceStore().read(outputDir: fixture.directory).isEmpty)
        await #expect(throws: SidecarError.self) {
            try await ProvenanceStore().load(outputDir: fixture.directory)
        }
    }

    @Test(
        "remove_body, clear_scene and mirror_or_pattern finish and say provenance.json could not be read",
        arguments: ["remove_body", "clear_scene", "mirror_or_pattern"])
    func scenesToolsWarn(tool: String) async throws {
        let fixture = try await fixture()
        defer { fixture.remove() }
        try Data("{ half".utf8).write(to: URL(fileURLWithPath: fixture.provenancePath))
        let history = SceneHistory()

        let result: ToolText
        switch tool {
        case "remove_body":
            result = await SceneTools.removeBody(
                bodyId: "m", store: fixture.store, history: history)
        case "clear_scene":
            result = await SceneTools.clearScene(store: fixture.store, history: history)
        default:
            var params = ConstructionTools.PatternParams()
            params.planeNormal = SIMD3(1, 0, 0)
            result = await ConstructionTools.mirrorOrPattern(
                bodyId: "m", kind: .mirror, params: params, outputBodyId: "m-mirror",
                store: fixture.store, history: history)
        }

        // The scene change is made, as it is when provenance.json cannot be written (#236).
        #expect(!result.isError, "\(result.text)")
        #expect(result.text.contains("Warning: failed to"), "\(result.text)")
        #expect(result.text.contains("provenance.json"), "\(result.text)")
        #expect(result.text.contains("could not be read"), "\(result.text)")
        #expect(try bytes(fixture.provenancePath) == Data("{ half".utf8))
        let ids = try fixture.store.requireScene().bodies.compactMap(\.id).sorted()
        switch tool {
        case "remove_body": #expect(ids == ["box"])
        case "clear_scene": #expect(ids.isEmpty)
        default: #expect(ids == ["box", "m", "m-mirror"])
        }
    }

    // MARK: - Tools that only read

    private func unreadableZones(_ fixture: Fixture) throws {
        try Data("{ half".utf8).write(to: URL(fileURLWithPath: fixture.zones.path))
    }

    @Test("list_zones refuses a zones.json that cannot be read")
    func listZonesRefuses() async throws {
        let fixture = try await fixture()
        defer { fixture.remove() }
        try unreadableZones(fixture)

        let result = await RegistryIntrospectionTools.listZones(
            registry: ZoneRegistry(), store: fixture.store)

        #expect(result.isError, "\(result.text)")
        #expect(result.text.contains("could not be read"), "\(result.text)")
        #expect(try bytes(fixture.zones.path) == Data("{ half".utf8))
    }

    @MainActor
    @Test("a sweep or a fit of a zone refuses a zones.json that cannot be read, and one of the body does not need it")
    func zoneScopedToolsRefuse() async throws {
        let fixture = try await fixture()
        defer { fixture.remove() }
        try unreadableZones(fixture)

        let sweep = await ZoneSweepTool.zoneContinuitySweep(
            bodyId: "box", zoneId: "zone:box#0", render: false, registry: ZoneRegistry(),
            store: fixture.store)
        let fit = await FitPrimitivesTools.fitPrimitives(
            bodyId: "box", zoneId: "zone:box#0", render: false, registry: ZoneRegistry(),
            store: fixture.store)
        for result in [sweep, fit] {
            #expect(result.isError, "\(result.text)")
            #expect(result.text.contains("could not be read"), "\(result.text)")
        }

        let wholeSweep = await ZoneSweepTool.zoneContinuitySweep(
            bodyId: "box", render: false, registry: ZoneRegistry(), store: fixture.store)
        let wholeFit = await FitPrimitivesTools.fitPrimitives(
            bodyId: "box", render: false, registry: ZoneRegistry(), store: fixture.store)
        for result in [wholeSweep, wholeFit] {
            #expect(!result.isError, "\(result.text)")
        }
        #expect(try bytes(fixture.zones.path) == Data("{ half".utf8))
    }

    @MainActor
    @Test("detect_mesh_features still answers, and says it left out containingZones")
    func detectMeshFeaturesWarns() async throws {
        let fixture = try await fixture()
        defer { fixture.remove() }
        try unreadableZones(fixture)

        let result = await MeshFeatureTools.detectMeshFeatures(
            bodyId: "box", render: false, registry: ZoneRegistry(), store: fixture.store)

        #expect(!result.isError, "\(result.text)")
        #expect(result.text.contains("containingZones omitted: The zones file"), "\(result.text)")
        #expect(result.text.contains("\"ringCount\""), "\(result.text)")
        #expect(try bytes(fixture.zones.path) == Data("{ half".utf8))
    }

    @Test("find_correspondences still answers, and says provenance.json was not consulted")
    func findCorrespondencesWarns() async throws {
        let fixture = try await fixture()
        defer { fixture.remove() }
        try Data("{ half".utf8).write(to: URL(fileURLWithPath: fixture.provenancePath))

        let result = await CorrespondenceTools.findCorrespondences(
            sourceSelectionIds: ["sel:box#face[0]"], targetBodyId: "m", transform: nil,
            store: fixture.store, registry: SelectionRegistry())

        #expect(!result.isError, "\(result.text)")
        #expect(result.text.contains("Provenance not consulted: The provenance file"), "\(result.text)")
        #expect(try bytes(fixture.provenancePath) == Data("{ half".utf8))
    }

    @Test("find_correspondences with a readable provenance.json has no such warning")
    func findCorrespondencesWithAGoodFile() async throws {
        let fixture = try await fixture()
        defer { fixture.remove() }

        let result = await CorrespondenceTools.findCorrespondences(
            sourceSelectionIds: ["sel:box#face[0]"], targetBodyId: "m", transform: nil,
            store: fixture.store, registry: SelectionRegistry())

        #expect(!result.isError, "\(result.text)")
        #expect(!result.text.contains("Provenance not consulted"), "\(result.text)")
    }

    // MARK: - A good file

    @Test("a good zones.json round-trips, and another registry reads it")
    func zonesRoundTrip() async throws {
        let fixture = try await fixture()
        defer { fixture.remove() }
        let registry = ZoneRegistry()
        try await registry.recordBatch(
            [Self.record("a", 0), Self.record("a", 1)], store: fixture.zones)
        try await registry.recordBatch([Self.record("a", 0)], store: fixture.zones)

        let reloaded = ZoneRegistry()
        try await reloaded.loadSidecarIfNeeded(store: fixture.zones)

        #expect(await reloaded.all().map(\.zoneId) == ["zone:a#0", "zone:seed#0"])
        let zone = try #require(await reloaded.zone("zone:a#0"))
        #expect(zone.triangleIndices == [0, 1, 2])
        #expect(zone.slippage?.kind == "cylinder")
        #expect(zone.slippage?.erosionSkipped == true)
        #expect(try await reloaded.clear(bodyId: "a", store: fixture.zones) == 1)
        #expect(try fixture.zones.load().zones.map(\.zoneId) == ["zone:seed#0"])
        #expect(try await reloaded.clear(bodyId: nil, store: fixture.zones) == 1)
        #expect(try fixture.zones.load().zones.isEmpty)
    }

    @Test("a good provenance.json round-trips")
    func provenanceRoundTrip() async throws {
        let fixture = try await fixture()
        defer { fixture.remove() }
        let store = ProvenanceStore()
        try await store.upsert(
            bodyId: "a", record: Self.provenance("src"), outputDir: fixture.directory)
        try await store.upsert(
            bodyId: "a", record: Self.provenance("again"), outputDir: fixture.directory)

        let records = try await store.load(outputDir: fixture.directory)

        #expect(Set(records.keys) == ["seed", "a"])
        #expect(records["a"]?.sourceBodyId == "again")
        #expect(await store.read(outputDir: fixture.directory).count == 2)
        try await store.remove(bodyId: "a", outputDir: fixture.directory)
        #expect(try await store.load(outputDir: fixture.directory).keys.sorted() == ["seed"])
        try await store.clear(outputDir: fixture.directory)
        #expect(!FileManager.default.fileExists(atPath: fixture.provenancePath))
        #expect(try await store.load(outputDir: fixture.directory).isEmpty)
    }

    // MARK: - What a change leaves in the directory

    @Test("a change that changes nothing writes nothing, and removing from no sidecar takes no lock")
    func nothingToChange() async throws {
        let dir = try TopologyToolHarness.makeScene(
            [("box", try #require(Shape.box(width: 10, height: 20, depth: 30)))])
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ManifestStore(path: dir.appendingPathComponent("manifest.json").path)

        let cleared = await RegistryIntrospectionTools.clearZones(
            registry: ZoneRegistry(), store: store)
        try await ProvenanceStore().remove(bodyId: "box", outputDir: dir.path)
        try await ProvenanceStore().clear(outputDir: dir.path)

        #expect(!cleared.isError, "\(cleared.text)")
        let files = Set(try FileManager.default.contentsOfDirectory(atPath: dir.path))
        #expect(!files.contains("zones.json"), "\(files)")
        #expect(!files.contains("provenance.json"), "\(files)")
        #expect(!files.contains("provenance.lock"), "\(files)")
    }

    @Test("get_scene leaves the lock files out of its listing")
    func listingLeavesTheLocksOut() async throws {
        let fixture = try await fixture()
        defer { fixture.remove() }
        try await ZoneRegistry().recordBatch([Self.record("a", 0)], store: fixture.zones)
        #expect(FileManager.default.fileExists(atPath: fixture.zones.lockPath))
        #expect(FileManager.default.fileExists(atPath: fixture.provenanceLockPath))

        let listing = await CoreTools.getScene(store: fixture.store).text

        #expect(listing.contains("zones.json"), "\(listing)")
        #expect(listing.contains("provenance.json"), "\(listing)")
        #expect(!listing.contains("zones.lock"), "\(listing)")
        #expect(!listing.contains("provenance.lock"), "\(listing)")
    }
}
