// `boolean_op` with `removeInputs` deletes its inputs' files, so an edit that lands while it runs
// must not go with them (SecondMouseAU/OCCTMCP#371): an edit in this process takes its turn, and
// one by another writer of the scene refuses the call. The result's name and colour are the first
// input's when the result is written, as the Node server's are.

import Foundation
import OCCTSwift
import ScriptHarness
import Testing
import simd

@testable import OCCTMCPCore

@Suite("boolean_op and edits of its inputs", .serialized)
struct BooleanInputEditTests {

    /// Two overlapping 10 mm boxes "a" and "b", each with a file of its own.
    ///
    /// The history registry is process wide, so the ids are new for each test.
    private func scene() throws -> (store: ManifestStore, a: String, b: String) {
        let box = try #require(Shape.box(width: 10, height: 10, depth: 10))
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

    private func files(_ store: ManifestStore) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: directory(store)))
    }

    private func union(
        _ a: String, _ b: String, output: String, removeInputs: Bool = true, store: ManifestStore
    ) async -> ToolText {
        await ConstructionTools.booleanOp(
            op: .union, aBodyId: a, bBodyId: b, outputBodyId: output, removeInputs: removeInputs,
            store: store, history: SceneHistory())
    }

    private func move(_ id: String, _ store: ManifestStore) async -> ToolText {
        await ConstructionTools.transformBody(
            bodyId: id, options: .init(translate: SIMD3(0, 1000, 0)), store: store,
            history: SceneHistory())
    }

    private func bounds(
        _ id: String, _ store: ManifestStore
    ) throws -> (min: SIMD3<Double>, max: SIMD3<Double>) {
        let body = try #require(try store.requireScene().body(withId: id))
        let shape = try Shape.loadBREP(fromPath: "\(directory(store))/\(body.file)")
        let bounds = try #require(shape.bounds)
        return (bounds.min, bounds.max)
    }

    /// The highest y of the body `id`.
    private func top(_ id: String, _ store: ManifestStore) throws -> Double {
        try bounds(id, store).max.y
    }

    /// The extent of the body `id` in x.
    private func bottomX(_ id: String, _ store: ManifestStore) throws -> Double {
        try bounds(id, store).min.x
    }

    private func topX(_ id: String, _ store: ManifestStore) throws -> Double {
        try bounds(id, store).max.x
    }

    // MARK: - Calls in this process

    @Test("an edit of an input that starts first is in the result", arguments: ["a", "b"])
    func editBeforeBoolean(edited: String) async throws {
        let (store, a, b) = try scene()
        defer { remove(store) }
        let target = edited == "a" ? a : b
        let results = try await InPlaceEditTests().overlapped(
            { await move(target, store) },
            { await union(a, b, output: "out", store: store) })
        #expect(results.allSatisfy { !$0.isError }, "\(results.map(\.text))")
        // Each box spans -5 ... 5 in y, so the moved one reaches 1005.
        #expect(abs(try top("out", store) - 1005) < 1, "the edit was lost")
    }

    @Test("an edit of an input that starts during boolean_op is refused", arguments: ["a", "b"])
    func editDuringBoolean(edited: String) async throws {
        let (store, a, b) = try scene()
        defer { remove(store) }
        let target = edited == "a" ? a : b
        let results = try await InPlaceEditTests().overlapped(
            { await union(a, b, output: "out", store: store) },
            { await move(target, store) })
        #expect(!results[0].isError, "\(results[0].text)")
        #expect(results[1].isError, "the edit reported success and is not in the result")
        #expect(results[1].text == "Body not found: \(target)")
        #expect(abs(try top("out", store) - 5) < 1)
    }

    @Test("an edit that starts during a boolean_op that takes its input's id edits the result")
    func editOfTheTakenId() async throws {
        let (store, a, b) = try scene()
        defer { remove(store) }
        let results = try await InPlaceEditTests().overlapped(
            { await union(a, b, output: a, store: store) },
            { await move(a, store) })
        #expect(results.allSatisfy { !$0.isError }, "\(results.map(\.text))")
        #expect(abs(try top(a, store) - 1005) < 1, "the edit was lost")
        #expect(abs(try bottomX(a, store) + 5) < 1, "the union was lost")
        #expect(abs(try topX(a, store) - 10) < 1, "the union was lost")
    }

    @Test("a turn waited for is at the file the body names when it is had")
    func turnFollowsTheBody() async throws {
        let (store, a, _) = try scene()
        defer { remove(store) }
        let dir = directory(store)
        try FileManager.default.copyItem(atPath: "\(dir)/\(a).brep", toPath: "\(dir)/new.brep")

        let first = await BodyFileTurn.take(path: "\(dir)/\(a).brep")
        let waiting = Task { await BodyFileTurn.take(bodyId: a, store: store) }
        try await Task.sleep(for: .milliseconds(200))
        // What the call ahead does: the body keeps its id and gets another file.
        try store.update { current in
            let current = try current.requiringScene()
            return current.replacing(
                bodies: current.bodies.map {
                    $0.id == a ? BodyDescriptor(id: a, file: "new.brep") : $0
                })
        }
        first.end()
        let held = await waiting.value

        let had = TurnFlag()
        let other = Task {
            let turn = await BodyFileTurn.take(path: "\(dir)/new.brep")
            await had.set()
            turn.end()
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(await !had.value, "the new file is not held")

        // The old one has been let go.
        let hadOld = TurnFlag()
        let old = Task {
            let turn = await BodyFileTurn.take(path: "\(dir)/\(a).brep")
            await hadOld.set()
            turn.end()
        }
        let deadline = Date().addingTimeInterval(10)
        while await !hadOld.value, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await hadOld.value, "the old file is still held")

        // In this order, so that a turn wrongly held is let go and the test ends.
        held.end()
        await other.value
        await old.value
    }

    @Test("a turn at two files is taken in the order of the files, not of the call")
    func turnsAreOrdered() async throws {
        let (store, a, b) = try scene()
        defer { remove(store) }
        let first = await BodyFileTurn.take(path: "\(directory(store))/\(a).brep")
        // Named b then a: it must wait for a without holding b.
        let both = Task { await BodyFileTurn.take(bodyIds: [b, a], store: store) }
        try await Task.sleep(for: .milliseconds(200))

        let had = TurnFlag()
        let other = Task {
            let turn = await BodyFileTurn.take(path: "\(directory(store))/\(b).brep")
            await had.set()
            turn.end()
        }
        let deadline = Date().addingTimeInterval(10)
        while await !had.value, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await had.value, "the second file was held while the first was waited for")

        // In this order, so that a turn wrongly held is let go and the test ends.
        first.end()
        for turn in await both.value { turn.end() }
        await other.value
    }

    @Test("two bodies of one file are one turn")
    func turnAtOneFileOnce() async throws {
        let (store, a, _) = try scene()
        defer { remove(store) }
        try store.update { current in
            let current = try current.requiringScene()
            return current.replacing(
                bodies: current.bodies + [BodyDescriptor(id: "twin", file: "\(a).brep")])
        }
        let turns = await BodyFileTurn.take(bodyIds: [a, "twin", "missing"], store: store)
        #expect(turns.count == 1)
        for turn in turns { turn.end() }
    }

    private actor TurnFlag {
        private(set) var value = false
        func set() { value = true }
    }

    // MARK: - Another writer

    /// Runs a union while another writer holds `manifest.lock`, and lets `change` alter the scene
    /// once the union has written its file and is waiting to write the manifest.
    private func unionWhileLocked(
        _ a: String, _ b: String, removeInputs: Bool, store: ManifestStore,
        change: () throws -> Void
    ) async throws -> ToolText {
        let descriptor = open(store.lockPath, O_RDWR | O_CREAT, 0o644)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        try #require(flock(descriptor, LOCK_EX) == 0)

        // Its wait for the lock blocks a thread, so it gets one of its own.
        let call = Task(executorPreference: SingleThreadExecutor()) {
            await union(a, b, output: "out", removeInputs: removeInputs, store: store)
        }
        let deadline = Date().addingTimeInterval(20)
        while try !files(store).contains(where: { $0.hasPrefix("union-") }), Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(100))
        try change()
        try #require(flock(descriptor, LOCK_UN) == 0)
        return await call.value
    }

    /// Writes the manifest directly, as the writer that holds the lock.
    private func writeManifest(_ bodies: [BodyDescriptor], _ store: ManifestStore) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(ScriptManifest(description: "theirs", bodies: bodies))
            .write(to: URL(fileURLWithPath: store.path), options: .atomic)
    }

    @Test(
        "an input another writer changed during the run refuses a boolean_op that removes it",
        arguments: ["a", "b"], ["file rewritten", "moved to another file"])
    func inputChangedByAnotherWriter(edited: String, change: String) async throws {
        let (store, a, b) = try scene()
        defer { remove(store) }
        let target = edited == "a" ? a : b
        let theirs = try #require(Shape.box(width: 3, height: 5, depth: 7))
        let targetPath = "\(directory(store))/\(target).brep"

        let result = try await unionWhileLocked(a, b, removeInputs: true, store: store) {
            if change == "file rewritten" {
                try Exporter.writeBREP(shape: theirs, to: URL(fileURLWithPath: targetPath))
            } else {
                try Exporter.writeBREP(
                    shape: theirs,
                    to: URL(fileURLWithPath: "\(directory(store))/theirs.brep"))
                try writeManifest(
                    [a, b].map {
                        BodyDescriptor(id: $0, file: $0 == target ? "theirs.brep" : "\($0).brep")
                    }, store)
            }
        }

        #expect(result.isError)
        #expect(
            result.text
                == "Body \"\(target)\" changed while the tool ran. "
                + "Nothing was written: run it again.")
        let bodies = try store.requireScene().bodies
        #expect(bodies.compactMap(\.id) == [a, b])
        for body in bodies {
            #expect(try files(store).contains(body.file), "\(body.file) is gone")
        }
        #expect(try !files(store).contains(where: { $0.hasPrefix("union-") }))
    }

    @Test(
        "the result takes the first input's name and colour as they are when it is written",
        arguments: [false, true])
    func appearanceAtWriteTime(removeInputs: Bool) async throws {
        let (store, a, b) = try scene()
        defer { remove(store) }

        let result = try await unionWhileLocked(a, b, removeInputs: removeInputs, store: store) {
            try writeManifest(
                [
                    BodyDescriptor(
                        id: a, file: "\(a).brep", name: "renamed", color: [0, 0, 1, 1],
                        roughness: 0.25, metallic: 0.75),
                    BodyDescriptor(id: b, file: "\(b).brep"),
                ], store)
        }

        #expect(!result.isError, "\(result.text)")
        let made = try #require(try store.requireScene().body(withId: "out"))
        #expect(made.name == "union renamed")
        #expect(made.color == [0, 0, 1, 1])
        #expect(made.roughness == 0.25)
        #expect(made.metallic == 0.75)
    }
}
