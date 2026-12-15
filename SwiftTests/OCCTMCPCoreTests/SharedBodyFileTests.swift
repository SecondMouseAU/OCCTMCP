// A file that a body of the manifest names is not deleted, and the files that are deleted go while
// `manifest.lock` is still held, so no writer can have taken one of the names meanwhile
// (SecondMouseAU/OCCTMCP#375). `remove_body`, `clear_scene` and `boolean_op` with `removeInputs`.

import Foundation
import OCCTSwift
import ScriptHarness
import Testing
import simd

@testable import OCCTMCPCore

@Suite("A body's file is not deleted from under it", .serialized)
struct SharedBodyFileTests {

    private func directory(_ store: ManifestStore) -> String {
        (store.path as NSString).deletingLastPathComponent
    }

    private func remove(_ store: ManifestStore) {
        try? FileManager.default.removeItem(atPath: directory(store))
    }

    private func exists(_ file: String, _ store: ManifestStore) -> Bool {
        FileManager.default.fileExists(atPath: "\(directory(store))/\(file)")
    }

    /// A scene of `bodies`, each with the file name given.
    ///
    /// Every name that is not yet on disk gets a box.
    private func scene(_ bodies: [(id: String, file: String)]) throws -> ManifestStore {
        let dir = NSTemporaryDirectory() + "occtmcp-shared-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let box = try #require(Shape.box(width: 10, height: 10, depth: 10))
        for body in bodies where !FileManager.default.fileExists(atPath: "\(dir)/\(body.file)") {
            try Exporter.writeBREP(shape: box, to: URL(fileURLWithPath: "\(dir)/\(body.file)"))
        }
        let store = ManifestStore(path: "\(dir)/manifest.json")
        try store.write(
            ScriptManifest(
                description: "shared files",
                bodies: bodies.map { BodyDescriptor(id: $0.id, file: $0.file) }))
        return store
    }

    private func removeBody(_ id: String, _ store: ManifestStore) async -> ToolText {
        await SceneTools.removeBody(bodyId: id, store: store, history: SceneHistory())
    }

    @Test(
        "remove_body keeps a file another body names, and deletes it with the last",
        arguments: ["a.brep", "A.brep", "./a.brep"])
    func removeKeepsASharedFile(second: String) async throws {
        let store = try scene([("a", "a.brep"), ("b", second)])
        defer { remove(store) }

        let first = await removeBody("a", store)
        #expect(!first.isError, "\(first.text)")
        #expect(exists("a.brep", store), "b names \(second), and its file is gone")

        let last = await removeBody("b", store)
        #expect(!last.isError, "\(last.text)")
        #expect(!exists("a.brep", store))
    }

    @Test("remove_body keeps the file that another body's symlink points at")
    func removeKeepsALinkTarget() async throws {
        let store = try scene([("a", "a.brep")])
        defer { remove(store) }
        try FileManager.default.createSymbolicLink(
            atPath: "\(directory(store))/link.brep", withDestinationPath: "a.brep")
        try store.update { current in
            let current = try current.requiringScene()
            return current.replacing(
                bodies: current.bodies + [BodyDescriptor(id: "b", file: "link.brep")])
        }

        let result = await removeBody("a", store)
        #expect(!result.isError, "\(result.text)")
        #expect(exists("a.brep", store), "b reads a.brep through its link")

        // The link goes with its body, and then nothing names what it pointed at. That file has
        // already been left behind, which is the safe side.
        let last = await removeBody("b", store)
        #expect(!last.isError, "\(last.text)")
        #expect(!exists("link.brep", store))
    }

    @Test("remove_body deletes a body's own link and keeps a target another body names")
    func removeDeletesALink() async throws {
        let store = try scene([("a", "a.brep")])
        defer { remove(store) }
        try FileManager.default.createSymbolicLink(
            atPath: "\(directory(store))/link.brep", withDestinationPath: "a.brep")
        try store.update { current in
            let current = try current.requiringScene()
            return current.replacing(
                bodies: current.bodies + [BodyDescriptor(id: "b", file: "link.brep")])
        }

        let result = await removeBody("b", store)
        #expect(!result.isError, "\(result.text)")
        #expect(!exists("link.brep", store))
        #expect(exists("a.brep", store))
    }

    @Test("remove_body keeps a link that another body names another way")
    func removeKeepsASharedLink() async throws {
        let store = try scene([("a", "a.brep")])
        defer { remove(store) }
        try FileManager.default.createSymbolicLink(
            atPath: "\(directory(store))/link.brep", withDestinationPath: "a.brep")
        try store.update { current in
            let current = try current.requiringScene()
            return current.replacing(
                bodies: current.bodies + [
                    BodyDescriptor(id: "b", file: "link.brep"),
                    BodyDescriptor(id: "c", file: "./LINK.brep"),
                ])
        }

        let result = await removeBody("b", store)

        #expect(!result.isError, "\(result.text)")
        #expect(exists("link.brep", store), "c names the link")
    }

    /// A scene of bodies `a` and `b`.
    ///
    /// `b`'s file is the end of a chain of `links` symlinks that leads to `a`'s file.
    private func chained(links: Int, relative: Bool) throws -> ManifestStore {
        let store = try scene([("a", "a.brep")])
        let dir = directory(store)
        var target = "a.brep"
        for hop in 1...links {
            let name = hop == links ? "b.brep" : "hop\(hop).link"
            try FileManager.default.createSymbolicLink(
                atPath: "\(dir)/\(name)",
                withDestinationPath: relative ? target : "\(dir)/\(target)")
            target = name
        }
        try store.update { current in
            let current = try current.requiringScene()
            return current.replacing(
                bodies: current.bodies + [BodyDescriptor(id: "b", file: "b.brep")])
        }
        return store
    }

    @Test(
        "remove_body keeps the file at the end of a chain of links, however long",
        arguments: [(2, true), (2, false), (3, true), (3, false)])
    func removeKeepsTheEndOfAChain(links: Int, relative: Bool) async throws {
        let store = try chained(links: links, relative: relative)
        defer { remove(store) }

        let result = await removeBody("a", store)

        #expect(!result.isError, "\(result.text)")
        #expect(exists("a.brep", store), "b reads a.brep through \(links) links")
        let shape = try Shape.loadBREP(fromPath: "\(directory(store))/b.brep")
        #expect(shape.volume != nil, "b's file no longer reads")
    }

    @Test("remove_body keeps a link on the way to another body's file")
    func removeKeepsALinkOnTheWay() async throws {
        let store = try scene([("real", "real.brep")])
        defer { remove(store) }
        let dir = directory(store)
        // b reads `a.brep` (a link) to `real.brep`; a is the body that is removed.
        try FileManager.default.createSymbolicLink(
            atPath: "\(dir)/a.brep", withDestinationPath: "real.brep")
        try FileManager.default.createSymbolicLink(
            atPath: "\(dir)/b.brep", withDestinationPath: "a.brep")
        try store.update { current in
            let current = try current.requiringScene()
            return current.replacing(
                bodies: current.bodies + [
                    BodyDescriptor(id: "a", file: "a.brep"),
                    BodyDescriptor(id: "b", file: "b.brep"),
                ])
        }

        let result = await removeBody("a", store)

        #expect(!result.isError, "\(result.text)")
        #expect(exists("a.brep", store), "the link on b's way to its file was deleted")
        #expect(exists("real.brep", store))
        #expect((try? Shape.loadBREP(fromPath: "\(dir)/b.brep"))?.volume != nil)
    }

    @Test("clear_scene deletes every link and file when no body stays")
    func clearDeletesChains() async throws {
        let store = try chained(links: 2, relative: true)
        defer { remove(store) }

        let result = await SceneTools.clearScene(store: store, history: SceneHistory())

        #expect(!result.isError, "\(result.text)")
        #expect(!exists("a.brep", store))
        #expect(!exists("b.brep", store))
        #expect(
            (try? FileManager.default.destinationOfSymbolicLink(
                atPath: "\(directory(store))/hop1.link")) != nil,
            "a link that no body named is not the scene's to delete")
    }

    @Test("remove_body of a link that no body reads through leaves the file it points at")
    func removeLinkLeavesTheTarget() async throws {
        let store = try scene([("a", "a.brep")])
        defer { remove(store) }
        let dir = directory(store)
        try FileManager.default.createSymbolicLink(
            atPath: "\(dir)/hop.link", withDestinationPath: "a.brep")
        try FileManager.default.createSymbolicLink(
            atPath: "\(dir)/b.brep", withDestinationPath: "hop.link")
        try store.update { current in
            let current = try current.requiringScene()
            return current.replacing(
                bodies: current.bodies + [BodyDescriptor(id: "b", file: "b.brep")])
        }

        let result = await removeBody("b", store)

        #expect(!result.isError, "\(result.text)")
        #expect(!exists("b.brep", store))
        #expect(exists("a.brep", store))
    }

    @Test("a graph's file that is a link keeps the file it reads")
    func graphReadsThroughALink() async throws {
        let store = try scene([("a", "a.brep")])
        defer { remove(store) }
        let dir = directory(store)
        try FileManager.default.createSymbolicLink(
            atPath: "\(dir)/graph-0.json", withDestinationPath: "a.brep")
        try store.update { current in
            let current = try current.requiringScene()
            return ScriptManifest(
                version: current.version, timestamp: current.timestamp,
                description: current.description, bodies: current.bodies,
                graphs: [GraphDescriptor(id: "g", file: "graph-0.json")],
                metadata: current.metadata)
        }

        let result = await removeBody("a", store)

        #expect(!result.isError, "\(result.text)")
        #expect(exists("a.brep", store), "the graph reads a.brep through its link")
    }

    @Test("remove_body of a body with no file name leaves the scene directory")
    func removeWithNoFileName() async throws {
        let store = try scene([("a", "a.brep")])
        defer { remove(store) }
        try store.update { current in
            let current = try current.requiringScene()
            return current.replacing(bodies: current.bodies + [BodyDescriptor(id: "b", file: "")])
        }

        let result = await removeBody("b", store)

        #expect(!result.isError, "\(result.text)")
        #expect(exists("a.brep", store))
        #expect(exists("manifest.json", store))
    }

    @Test("remove_body deletes the file the body names when it is removed")
    func removeUsesTheFileAtWriteTime() async throws {
        let store = try scene([("a", "a.brep")])
        defer { remove(store) }
        let box = try #require(Shape.box(width: 1, height: 1, depth: 1))
        try Exporter.writeBREP(
            shape: box, to: URL(fileURLWithPath: "\(directory(store))/new.brep"))
        let descriptor = open(store.lockPath, O_RDWR | O_CREAT, 0o644)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        try #require(flock(descriptor, LOCK_EX) == 0)

        let call = Task(executorPreference: SingleThreadExecutor()) { await removeBody("a", store) }
        try await Task.sleep(for: .milliseconds(300))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(
            ScriptManifest(
                description: "theirs", bodies: [BodyDescriptor(id: "a", file: "new.brep")])
        )
        .write(to: URL(fileURLWithPath: store.path), options: .atomic)
        try #require(flock(descriptor, LOCK_UN) == 0)
        let result = await call.value

        #expect(!result.isError, "\(result.text)")
        #expect(result.text.contains("new.brep"), "\(result.text)")
        #expect(!exists("new.brep", store))
        #expect(exists("a.brep", store), "a.brep is not the file of the body that was removed")
    }

    @Test("boolean_op with removeInputs keeps an input's file that a third body names")
    func booleanKeepsASharedFile() async throws {
        let store = try scene([("a", "a.brep"), ("b", "b.brep"), ("twin", "a.brep")])
        defer { remove(store) }

        let result = await ConstructionTools.booleanOp(
            op: .union, aBodyId: "a", bBodyId: "b", outputBodyId: "out", removeInputs: true,
            store: store, history: SceneHistory())

        #expect(!result.isError, "\(result.text)")
        #expect(exists("a.brep", store), "the twin's file is gone")
        #expect(!exists("b.brep", store))
    }

    // MARK: - Under the lock

    /// What a waiting writer finds: how many of `files` are still there when it gets the lock.
    private final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Int?
        func set(_ count: Int) { lock.withLock { value = count } }
        var found: Int? { lock.withLock { value } }
    }

    @Test("clear_scene deletes the files before it lets go of manifest.lock")
    func deletesUnderTheLock() async throws {
        // Enough files that deleting them takes far longer than a waiting writer takes to wake.
        let names = (0..<3000).map { "b\($0).brep" }
        let dir = NSTemporaryDirectory() + "occtmcp-shared-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let store = ManifestStore(path: "\(dir)/manifest.json")
        defer { remove(store) }
        for name in names {
            try #require(FileManager.default.createFile(atPath: "\(dir)/\(name)", contents: Data()))
        }
        try store.write(
            ScriptManifest(
                description: "many",
                bodies: names.map { BodyDescriptor(id: $0, file: $0) }))

        let count = Count()
        let lockPath = store.lockPath
        // Called under the lock, before the manifest is written: the other writer starts its wait
        // for the lock here, and gets it the moment the call lets go.
        let observer: ManifestWriteObserver = { _, _ in
            Thread.detachNewThread {
                let descriptor = open(lockPath, O_RDWR)
                defer { close(descriptor) }
                guard descriptor >= 0, flock(descriptor, LOCK_EX) == 0 else { return }
                count.set(
                    names.filter { FileManager.default.fileExists(atPath: "\(dir)/\($0)") }.count)
                flock(descriptor, LOCK_UN)
            }
            usleep(200_000)
        }
        let result = await OCCTMCPContext.$manifestWriteObserver.withValue(observer) {
            await SceneTools.clearScene(store: store, history: SceneHistory())
        }

        #expect(!result.isError, "\(result.text)")
        let deadline = Date().addingTimeInterval(30)
        while count.found == nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(count.found == 0, "a writer got the lock while files were still being deleted")
    }
}
