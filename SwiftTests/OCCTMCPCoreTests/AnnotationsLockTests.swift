// annotations.json (SecondMouseAU/OCCTMCP#376): every change is read, made and written under
// annotations.lock, so overlapping calls each take effect, and a file that cannot be read is
// reported and left as it is.

import Foundation
import OCCTSwift
import ScriptHarness
import Testing

@testable import OCCTMCPCore

extension SelectionRegistry {
    /// Occupies the actor until `release` is signalled, so that calls which need it pile up.
    fileprivate func hold(
        resuming held: CheckedContinuation<Void, Never>, until release: DispatchSemaphore
    ) {
        held.resume()
        _ = release.wait(timeout: .now() + 20)
    }
}

/// The tools that change the sidecar.
enum AnnotationWriter: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case dimension = "add_dimension"
    case primitive = "add_scene_primitive"
    case remove = "remove_scene_annotation"
    case boundingBox = "show_bounding_box"
    case diffOverlay = "diff_overlay"

    var testDescription: String { rawValue }
}

@Suite("annotations.json is changed under its lock", .serialized)
struct AnnotationsLockTests {

    struct Fixture: Sendable {
        let store: ManifestStore
        let sidecar: AnnotationsStore
        let registry: SelectionRegistry
        let history: SceneHistory

        var directory: String { (store.path as NSString).deletingLastPathComponent }
        func remove() { try? FileManager.default.removeItem(atPath: directory) }
    }

    /// A scene of two bodies with a snapshot of it from before the second, two points to measure
    /// between, and a sidecar holding the primitive "seed".
    private func fixture() async throws -> Fixture {
        let dir = NSTemporaryDirectory() + "occtmcp-annotations-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let store = ManifestStore(path: "\(dir)/manifest.json")
        let history = SceneHistory()
        let box = try #require(Shape.box(width: 10, height: 20, depth: 30))
        var bodies: [BodyDescriptor] = []
        for id in ["a", "b"] {
            try Exporter.writeBREP(shape: box, to: URL(fileURLWithPath: "\(dir)/\(id).brep"))
            bodies.append(BodyDescriptor(id: id, file: "\(id).brep"))
            try store.write(ScriptManifest(description: "annotations", bodies: bodies))
            if bodies.count == 1 { await history.snapshot(store: store) }
        }
        let registry = SelectionRegistry()
        await registry.recordPointSnapshot(
            selectionId: "pick:a", snapshot: AnchorSnapshot(center: [0, 0, 0]))
        await registry.recordPointSnapshot(
            selectionId: "pick:b", snapshot: AnchorSnapshot(center: [10, 0, 0]))
        let sidecar = AnnotationsStore(outputDir: dir)
        try sidecar.write(
            AnnotationsSidecar(primitives: [.init(id: "seed", kind: "trihedron", params: [:])]))
        return Fixture(store: store, sidecar: sidecar, registry: registry, history: history)
    }

    private func run(_ writer: AnnotationWriter, _ fixture: Fixture) async -> ToolText {
        switch writer {
        case .dimension:
            return await AnnotationsTools.addDimension(
                kind: .linear, anchors: ["from": "pick:a", "to": "pick:b"], id: "made",
                store: fixture.store, registry: fixture.registry)
        case .primitive:
            return await AnnotationsTools.addScenePrimitive(
                kind: .trihedron, params: [:], id: "made", store: fixture.store)
        case .remove:
            return await AnnotationsTools.removeSceneAnnotation(id: "seed", store: fixture.store)
        case .boundingBox:
            return await GapFillerTools.showBoundingBox(
                bodyId: "a", primitiveId: "made", store: fixture.store)
        case .diffOverlay:
            return await GapFillerTools.diffOverlay(
                since: 1, store: fixture.store, history: fixture.history)
        }
    }

    /// Whether the sidecar holds what `writer` does.
    private func holdsChange(of writer: AnnotationWriter, _ doc: AnnotationsSidecar) -> Bool {
        let ids = doc.primitives.map(\.id) + doc.dimensions.map(\.id)
        switch writer {
        case .remove: return !ids.contains("seed")
        case .diffOverlay: return ids.contains("diff_added_b")
        case .dimension, .primitive, .boundingBox: return ids.contains("made")
        }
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

    // MARK: - Overlapping changes

    @Test(
        "a change waits for another writer's lock, and is made to the file as it is then",
        arguments: AnnotationWriter.allCases)
    func waitsForTheLock(writer: AnnotationWriter) async throws {
        let fixture = try await fixture()
        defer { fixture.remove() }
        let before = try bytes(fixture.sidecar.path)

        let call = try await holdingLock(fixture.sidecar.lockPath) {
            // Its wait for the lock blocks a thread, so it gets one of its own.
            let call = Task(executorPreference: SingleThreadExecutor()) {
                await run(writer, fixture)
            }
            try await Task.sleep(for: .milliseconds(500))
            #expect(try bytes(fixture.sidecar.path) == before, "written while the lock was held")
            // What the other writer adds before it lets go.
            var theirs = try fixture.sidecar.load()
            theirs.primitives.append(.init(id: "theirs", kind: "trihedron", params: [:]))
            try JSONEncoder().encode(theirs)
                .write(to: URL(fileURLWithPath: fixture.sidecar.path), options: .atomic)
            return call
        }

        let result = await call.value
        #expect(!result.isError, "\(result.text)")
        let after = try fixture.sidecar.load()
        #expect(after.primitives.contains { $0.id == "theirs" }, "their change was lost")
        #expect(holdsChange(of: writer, after), "the call's change was lost")
    }

    @Test("add_dimension keeps what another call wrote while it resolved its anchors")
    func dimensionKeepsWhatWasWrittenMeanwhile() async throws {
        let fixture = try await fixture()
        defer { fixture.remove() }
        let release = DispatchSemaphore(value: 0)
        await withCheckedContinuation { held in
            _ = Task(executorPreference: SingleThreadExecutor()) {
                await fixture.registry.hold(resuming: held, until: release)
            }
        }
        defer { release.signal() }
        let call = Task { await run(.dimension, fixture) }
        try await Task.sleep(for: .milliseconds(200))
        let other = await AnnotationsTools.addScenePrimitive(
            kind: .trihedron, params: [:], id: "other", store: fixture.store)
        release.signal()
        let result = await call.value

        #expect(!other.isError && !result.isError, "\(other.text) \(result.text)")
        let after = try fixture.sidecar.load()
        #expect(after.primitives.map(\.id) == ["seed", "other"])
        #expect(after.dimensions.map(\.id) == ["made"])
    }

    @Test("forty overlapping calls all take effect")
    func overlappingCalls() async throws {
        let fixture = try await fixture()
        defer { fixture.remove() }
        let store = fixture.store
        let failures = await withTaskGroup(of: ToolText.self) { group in
            for index in 0..<40 {
                group.addTask {
                    await AnnotationsTools.addScenePrimitive(
                        kind: .trihedron, params: [:], id: "p\(index)", store: store)
                }
            }
            return await group.reduce(into: [String]()) {
                if $1.isError { $0.append($1.text) }
            }
        }
        #expect(failures.isEmpty, "\(failures)")
        #expect(try fixture.sidecar.load().primitives.count == 41)
    }

    @Test("a lock held past the timeout is an error, and nothing is written")
    func lockTimeout() async throws {
        let fixture = try await fixture()
        defer { fixture.remove() }
        let before = try bytes(fixture.sidecar.path)
        let impatient = AnnotationsStore(path: fixture.sidecar.path, lockTimeout: 0.1)
        try await holdingLock(impatient.lockPath) {
            _ = #expect(throws: AnnotationsError.lockTimeout(path: impatient.lockPath)) {
                try impatient.update { $0.primitives = [] }
            }
        }
        #expect(try bytes(fixture.sidecar.path) == before)
    }

    // MARK: - A file that cannot be read

    @Test(
        "a file that cannot be read is reported and left as it is",
        arguments: AnnotationWriter.allCases, ["{ half", "{}", ""])
    func unreadableIsLeftAlone(writer: AnnotationWriter, content: String) async throws {
        let fixture = try await fixture()
        defer { fixture.remove() }
        try Data(content.utf8).write(to: URL(fileURLWithPath: fixture.sidecar.path))

        let result = await run(writer, fixture)

        #expect(result.isError, "\(result.text)")
        #expect(
            result.text.hasPrefix(
                "Annotations file \(fixture.sidecar.path) exists but could not be read ("),
            "\(result.text)")
        #expect(result.text.hasSuffix("It was not modified."), "\(result.text)")
        #expect(try bytes(fixture.sidecar.path) == Data(content.utf8))
    }

    @Test("list_annotations and write report a file that cannot be read")
    func listAndWriteReport() async throws {
        let fixture = try await fixture()
        defer { fixture.remove() }
        try Data("{ half".utf8).write(to: URL(fileURLWithPath: fixture.sidecar.path))

        let listed = await RegistryIntrospectionTools.listAnnotations(store: fixture.store)

        #expect(listed.isError, "\(listed.text)")
        #expect(listed.text.contains("could not be read"), "\(listed.text)")
        #expect(throws: AnnotationsError.self) {
            try fixture.sidecar.write(AnnotationsSidecar())
        }
        #expect(try bytes(fixture.sidecar.path) == Data("{ half".utf8))
    }

    @Test(
        "a file that may not be opened is not taken for an absent one",
        .enabled(if: getuid() != 0, "root reads any file"))
    func forbiddenIsNotAbsent() async throws {
        let fixture = try await fixture()
        let path = fixture.sidecar.path
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
            fixture.remove()
        }
        let before = try bytes(path)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)

        let result = await run(.primitive, fixture)

        #expect(result.isError, "\(result.text)")
        #expect(result.text.contains("could not be read"), "\(result.text)")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        #expect(try bytes(path) == before)
    }

    @MainActor
    @Test(
        "render_preview draws the bodies and says the annotations cannot be read",
        .enabled(if: metalDeviceAvailable, "needs a Metal device"))
    func renderWarns() async throws {
        let fixture = try await fixture()
        defer { fixture.remove() }
        try Data("{ half".utf8).write(to: URL(fileURLWithPath: fixture.sidecar.path))
        let png = "\(fixture.directory)/preview.png"

        let result = await RenderPreviewTool.render(
            outputPath: png, options: .init(width: 200, height: 200), store: fixture.store)

        #expect(!result.isError, "\(result.text)")
        #expect(
            result.text.contains("Warning: no annotations drawn. Annotations file "),
            "\(result.text)")
        try expectPNG(atPath: png)
    }

    @Test("get_scene leaves the lock file out of its listing")
    func listingLeavesTheLockOut() async throws {
        let fixture = try await fixture()
        defer { fixture.remove() }
        #expect(FileManager.default.fileExists(atPath: fixture.sidecar.lockPath))

        let listing = await CoreTools.getScene(store: fixture.store).text

        #expect(listing.contains("annotations.json"), "\(listing)")
        #expect(!listing.contains("annotations.lock"), "\(listing)")
    }
}
