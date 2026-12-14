// In-place edits of one body's file (SecondMouseAU/OCCTMCP#362): overlapping calls in one process
// each take effect, the file is replaced whole and never written into, and a file that another
// writer changed while a tool ran is left as that writer wrote it.

import Foundation
import MCP
import OCCTSwift
import ScriptHarness
import Testing
import simd

@testable import OCCTMCPCore

/// The tools that replace a body's file.
enum InPlaceEditor: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case transform = "transform_body"
    case heal = "heal_shape"
    case feature = "apply_feature"
    case align = "align_bodies"

    var testDescription: String { rawValue }

    func run(on bodyId: String, reference: String, store: ManifestStore) async -> ToolText {
        switch self {
        case .transform:
            return await ConstructionTools.transformBody(
                bodyId: bodyId, options: .init(translate: SIMD3(1000, 0, 0)), store: store,
                history: SceneHistory())
        case .heal:
            return await HealingTools.healShape(
                bodyId: bodyId, store: store, history: SceneHistory())
        case .feature:
            return await FeatureTools.applyFeature(
                bodyId: bodyId, feature: InPlaceEditTests.fillet, store: store,
                history: SceneHistory())
        case .align:
            return await AlignTools.alignBodies(
                bodyId: bodyId, referenceBodyId: reference, apply: true, store: store,
                history: SceneHistory())
        }
    }
}

@Suite("Overlapping in-place edits of one body", .serialized)
struct InPlaceEditTests {

    static let fillet: Value = .object([
        "kind": .string("fillet"), "radius": .double(0.5), "edge_selector": .string("all"),
    ])

    /// Pairs run per test. One pair loses a change most of the time without the fix, not every time.
    static let pairs = 8

    // MARK: - Scene

    /// Boxes in a row with a bump on the first, so that no two poses of the whole look alike.
    static func part() throws -> Shape {
        var boxes: [Shape] = []
        for i in 0..<30 {
            let box = try #require(Shape.box(width: 4, height: 6, depth: 8))
            boxes.append(try #require(box.translated(by: SIMD3(Double(i) * 10, 0, 0))))
        }
        let bump = try #require(Shape.box(width: 2, height: 2, depth: 12))
        boxes.append(try #require(bump.translated(by: SIMD3(0, 8, 3))))
        return try #require(Shape.compound(boxes))
    }

    /// A scene whose bodies each have their own file holding `shape`.
    private func scene(_ ids: [String], shape: Shape) throws -> ManifestStore {
        let dir = NSTemporaryDirectory() + "occtmcp-inplace-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        for id in ids {
            try Exporter.writeBREP(shape: shape, to: URL(fileURLWithPath: "\(dir)/\(id).brep"))
        }
        let store = ManifestStore(path: "\(dir)/manifest.json")
        try store.write(
            ScriptManifest(
                description: "in-place edits",
                bodies: ids.map { BodyDescriptor(id: $0, file: "\($0).brep") }))
        return store
    }

    private func directory(_ store: ManifestStore) -> String {
        (store.path as NSString).deletingLastPathComponent
    }

    private func path(_ id: String, _ store: ManifestStore) -> String {
        "\(directory(store))/\(id).brep"
    }

    private func bytes(_ path: String) throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: path))
    }

    private func remove(_ store: ManifestStore) {
        try? FileManager.default.removeItem(atPath: directory(store))
    }

    private func staged(_ store: ManifestStore) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory(store))
            .filter { $0.hasSuffix(".partial") }
    }

    private func shape(_ id: String, _ store: ManifestStore) throws -> Shape {
        try Shape.loadBREP(fromPath: path(id, store))
    }

    private func low(_ id: String, _ store: ManifestStore) throws -> SIMD3<Double> {
        try #require(try shape(id, store).bounds).min
    }

    /// Body ids no other test uses: the history registry is keyed by body id across the process.
    private func ids(_ count: Int) -> [String] {
        let run = UUID().uuidString.prefix(8)
        return (0..<count).map { "p\($0)-\(run)" }
    }

    /// What the other call of a pair does: moves the body 1000 along y.
    private func move(_ id: String, _ store: ManifestStore) async -> ToolText {
        await ConstructionTools.transformBody(
            bodyId: id, options: .init(translate: SIMD3(0, 1000, 0)), store: store,
            history: SceneHistory())
    }

    // MARK: - Both take effect

    @Test("two transform_body calls both move the body")
    func twoTransforms() async throws {
        let bodies = ids(Self.pairs)
        let store = try scene(bodies, shape: try Self.part())
        defer { remove(store) }
        let start = try low(bodies[0], store)
        for id in bodies {
            async let first = InPlaceEditor.transform.run(on: id, reference: "", store: store)
            async let second = move(id, store)
            let results = await [first, second]
            #expect(results.allSatisfy { !$0.isError }, "\(results.map(\.text))")
            let moved = try low(id, store) - start
            #expect(simd_distance(moved, SIMD3(1000, 1000, 0)) < 0.01, "moved by \(moved)")
        }
        #expect(try staged(store).isEmpty)
    }

    @Test(
        "an edit keeps a move that overlaps it",
        arguments: [InPlaceEditor.heal, InPlaceEditor.feature])
    func editKeepsAMove(editor: InPlaceEditor) async throws {
        let bodies = ids(Self.pairs)
        let part = try Self.part()
        let store = try scene(bodies, shape: part)
        defer { remove(store) }
        let start = try low(bodies[0], store)
        for id in bodies {
            async let first = editor.run(on: id, reference: "", store: store)
            async let second = move(id, store)
            let results = await [first, second]
            #expect(results.allSatisfy { !$0.isError }, "\(results.map(\.text))")
            let moved = try low(id, store) - start
            #expect(abs(moved.y - 1000) < 1, "the move was lost: moved by \(moved)")
            if editor == .feature {
                #expect(try shape(id, store).faces().count > part.faces().count, "no fillet")
            }
        }
    }

    @Test("align_bodies with apply and apply_feature both take effect")
    func alignAndFeature() async throws {
        let bodies = ids(Self.pairs)
        let reference = "ref-\(UUID().uuidString.prefix(8))"
        let part = try Self.part()
        let store = try scene(bodies + [reference], shape: part)
        defer { remove(store) }
        let home = try low(reference, store)
        for id in bodies {
            let away = try #require(part.translated(by: SIMD3(0, 0, 40)))
            try Exporter.writeBREP(shape: away, to: URL(fileURLWithPath: path(id, store)))
            async let first = InPlaceEditor.align.run(on: id, reference: reference, store: store)
            async let second = InPlaceEditor.feature.run(on: id, reference: "", store: store)
            let results = await [first, second]
            #expect(results.allSatisfy { !$0.isError }, "\(results.map(\.text))")
            let off = try low(id, store) - home
            #expect(simd_length(off) < 2, "the alignment was lost: off by \(off)")
            #expect(try shape(id, store).faces().count > part.faces().count, "no fillet")
        }
    }

    @Test(
        "graph_compact and graph_dedup onto a body's file keep a move that overlaps them",
        arguments: ["graph_compact", "graph_dedup"])
    func graphToolKeepsAMove(tool: String) async throws {
        let bodies = ids(Self.pairs)
        let store = try scene(bodies, shape: try Self.part())
        defer { remove(store) }
        let start = try low(bodies[0], store)
        for id in bodies {
            let file = path(id, store)
            async let first =
                tool == "graph_compact"
                ? AnalysisTools.graphCompact(brepPath: file, outputPath: file)
                : AnalysisTools.graphDedup(brepPath: file, outputPath: file)
            async let second = move(id, store)
            let results = await [first, second]
            #expect(results.allSatisfy { !$0.isError }, "\(results.map(\.text))")
            let moved = try low(id, store) - start
            #expect(abs(moved.y - 1000) < 1, "the move was lost: moved by \(moved)")
        }
    }

    // MARK: - Replaced, never written into

    /// Adds a blank line, which a rewrite drops. Healing a sound shape changes nothing else.
    private func mark(_ file: String) throws {
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: file))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("\n".utf8))
        try handle.close()
    }

    /// A second name for the file's contents shows whether the file was written into or replaced.
    private func expectReplaced(
        _ file: String, _ edit: () async -> ToolText,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let kept = file + ".kept"
        try FileManager.default.linkItem(atPath: file, toPath: kept)
        let before = try bytes(file)
        let result = await edit()
        #expect(!result.isError, "\(result.text)", sourceLocation: sourceLocation)
        #expect(
            try bytes(kept) == before, "the old file was written into",
            sourceLocation: sourceLocation)
        #expect(try bytes(file) != before, "nothing was written", sourceLocation: sourceLocation)
    }

    @Test("the body's file is replaced whole", arguments: InPlaceEditor.allCases)
    func replacedWhole(editor: InPlaceEditor) async throws {
        let bodies = ids(2)
        let part = try Self.part()
        let store = try scene(bodies, shape: part)
        defer { remove(store) }
        let away = try #require(part.translated(by: SIMD3(0, 0, 40)))
        try Exporter.writeBREP(shape: away, to: URL(fileURLWithPath: path(bodies[0], store)))
        try mark(path(bodies[0], store))
        try await expectReplaced(path(bodies[0], store)) {
            await editor.run(on: bodies[0], reference: bodies[1], store: store)
        }
        #expect(try staged(store).isEmpty)
    }

    @Test(
        "graph_compact and graph_dedup replace their output file whole",
        arguments: ["graph_compact", "graph_dedup"])
    func graphOutputReplacedWhole(tool: String) async throws {
        let store = try scene(["in", "out"], shape: try Self.part())
        defer { remove(store) }
        try Exporter.writeBREP(
            shape: try #require(Shape.box(width: 1, height: 1, depth: 1)),
            to: URL(fileURLWithPath: path("out", store)))
        try await expectReplaced(path("out", store)) {
            tool == "graph_compact"
                ? await AnalysisTools.graphCompact(
                    brepPath: path("in", store), outputPath: path("out", store))
                : await AnalysisTools.graphDedup(
                    brepPath: path("in", store), outputPath: path("out", store))
        }
        #expect(try staged(store).isEmpty)
    }

    @Test(
        "a graph tool that cannot write names output_path",
        arguments: ["graph_compact", "graph_dedup"])
    func graphWriteFailureNamesTheOutput(tool: String) async throws {
        let store = try scene(["in"], shape: try Self.part())
        defer { remove(store) }
        let out = "\(directory(store))/no-such-directory/out.brep"
        let result =
            tool == "graph_compact"
            ? await AnalysisTools.graphCompact(brepPath: path("in", store), outputPath: out)
            : await AnalysisTools.graphDedup(brepPath: path("in", store), outputPath: out)
        #expect(result.isError)
        #expect(result.text.contains("Failed to write BREP at"), "\(result.text)")
        #expect(result.text.contains("no-such-directory/out.brep"), "\(result.text)")
        #expect(!result.text.contains(".partial"), "\(result.text)")
    }

    @Test("a body file that is a symlink keeps the link and replaces what it points at")
    func symlinkedBodyFile() async throws {
        let id = ids(1)[0]
        let store = try scene([id], shape: try Self.part())
        defer { remove(store) }
        let real = "\(directory(store))/real.brep"
        try FileManager.default.moveItem(atPath: path(id, store), toPath: real)
        try FileManager.default.createSymbolicLink(
            atPath: path(id, store), withDestinationPath: real)
        let start = try low(id, store)
        let result = await move(id, store)
        #expect(!result.isError, "\(result.text)")
        #expect(
            try FileManager.default.destinationOfSymbolicLink(atPath: path(id, store)) == real)
        #expect(abs(try low(id, store).y - start.y - 1000) < 1)
    }

    // MARK: - Another writer

    /// Run `editor` while another writer holds `manifest.lock`, and let `change` alter the scene
    /// once the edit has its result and is waiting to write it.
    private func runWhileLocked(
        _ editor: InPlaceEditor, on id: String, reference: String, store: ManifestStore,
        change: () throws -> Void
    ) async throws -> ToolText {
        let file = path(id, store)
        let before = try bytes(file)
        let descriptor = open(store.lockPath, O_RDWR | O_CREAT, 0o644)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        try #require(flock(descriptor, LOCK_EX) == 0)

        // Its wait for the lock blocks a thread, so it gets one of its own.
        let call = Task(executorPreference: SingleThreadExecutor()) {
            await editor.run(on: id, reference: reference, store: store)
        }
        // A staged result, or (without the fix) a file already written over.
        let deadline = Date().addingTimeInterval(20)
        while try staged(store).isEmpty, (try? bytes(file)) == before, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(100))
        try change()
        try #require(flock(descriptor, LOCK_UN) == 0)
        return await call.value
    }

    @Test(
        "a file another writer changed during the run is left as they wrote it",
        arguments: InPlaceEditor.allCases)
    func changedByAnotherWriter(editor: InPlaceEditor) async throws {
        let bodies = ids(2)
        let store = try scene(bodies, shape: try Self.part())
        defer { remove(store) }
        let theirs = try #require(Shape.box(width: 3, height: 5, depth: 7))

        let result = try await runWhileLocked(
            editor, on: bodies[0], reference: bodies[1], store: store
        ) {
            try Exporter.writeBREP(
                shape: theirs, to: URL(fileURLWithPath: path(bodies[0], store)))
        }

        #expect(result.isError)
        #expect(
            result.text
                == "Body \"\(bodies[0])\" changed while the tool ran. Nothing was written: run it again."
        )
        #expect(try shape(bodies[0], store).faces().count == theirs.faces().count)
        #expect(try staged(store).isEmpty)

        // The next edit starts from their file, not from anything the refused one left behind.
        let next = await move(bodies[0], store)
        #expect(!next.isError, "\(next.text)")
        #expect(try shape(bodies[0], store).faces().count == theirs.faces().count)
        #expect(abs(try low(bodies[0], store).y - 997.5) < 0.01)
    }

    @Test(
        "a body removed or moved to another file during the run is not written",
        arguments: InPlaceEditor.allCases, ["removed", "moved"])
    func bodyGoneOrMoved(editor: InPlaceEditor, change: String) async throws {
        let bodies = ids(2)
        let store = try scene(bodies, shape: try Self.part())
        defer { remove(store) }
        let file = path(bodies[0], store)
        try mark(file)
        let before = try bytes(file)

        let result = try await runWhileLocked(
            editor, on: bodies[0], reference: bodies[1], store: store
        ) {
            // The other writer holds the lock, so it writes the manifest directly.
            var kept = [BodyDescriptor(id: bodies[1], file: "\(bodies[1]).brep")]
            if change == "moved" {
                kept.append(BodyDescriptor(id: bodies[0], file: "\(bodies[1]).brep"))
            }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(ScriptManifest(description: "theirs", bodies: kept))
                .write(to: URL(fileURLWithPath: store.path), options: .atomic)
        }

        #expect(result.isError)
        let expected =
            change == "removed"
            ? "Body not found: \(bodies[0])" : "changed while the tool ran"
        #expect(result.text.contains(expected), "\(result.text)")
        #expect(try bytes(file) == before)
        #expect(try staged(store).isEmpty)
    }

    // MARK: - Zone bodies

    @Test("segment_mesh_zones does not write over the file of a renamed zone body")
    func renamedZoneBodyFile() async throws {
        let id = ids(1)[0]
        let store = try scene([id], shape: try #require(Shape.box(width: 10, height: 20, depth: 30)))
        defer { remove(store) }
        func register() async -> ToolText {
            await MeshZoneTools.segmentMeshZones(
                bodyId: id, minRegionTriangles: 1, registerZones: true, registerCap: 2,
                render: false, registry: ZoneRegistry(), store: store)
        }
        let first = await register()
        #expect(!first.isError, "\(first.text)")

        let renamed = await SceneTools.renameBody(
            bodyId: "\(id)_zone0", newBodyId: "kept", store: store, history: SceneHistory())
        #expect(!renamed.isError, "\(renamed.text)")
        let kept = try #require(try store.requireScene().body(withId: "kept"))
        let file = "\(directory(store))/\(kept.file)"
        let theirs = try #require(Shape.box(width: 3, height: 5, depth: 7))
        try Exporter.writeBREP(shape: theirs, to: URL(fileURLWithPath: file))
        let before = try bytes(file)

        let second = await register()
        #expect(!second.isError, "\(second.text)")
        let bodies = try store.requireScene().bodies
        #expect(bodies.count == 4, "\(bodies.map(\.file))")
        #expect(Set(bodies.map(\.file)).count == 4, "two bodies share a file: \(bodies.map(\.file))")
        #expect(try bytes(file) == before)
    }

    // MARK: - Turns

    @Test("a turn waits for the one before it on the same file, and for no other")
    func turns() async throws {
        let dir = NSTemporaryDirectory() + "occtmcp-turns-\(UUID().uuidString)"
        let first = await BodyFileTurn.take(path: "\(dir)/a.brep")

        // A file of the same name in another case is the same file on the default macOS volume.
        let waiting = Task { await BodyFileTurn.take(path: "\(dir)/A.brep") }
        let other = await BodyFileTurn.take(path: "\(dir)/b.brep")
        other.end()

        let had = HadTurn()
        let watcher = Task {
            let second = await waiting.value
            await had.set()
            second.end()
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(await !had.value, "the second call did not wait")
        first.end()
        await watcher.value
        #expect(await had.value)
        // Nothing is left holding the file.
        await BodyFileTurn.take(path: "\(dir)/a.brep").end()
    }

    private actor HadTurn {
        private(set) var value = false
        func set() { value = true }
    }
}
