// A change of the scene deletes only files that are inside the scene directory
// (SecondMouseAU/OCCTMCP#391). A manifest that another program, or an older server, wrote can name a
// body's file as `../x.brep`, and `remove_body` or `clear_scene` unlinked it there. Where a file is
// is decided by where the entry really is (the directory it is in, links followed), as the delete
// rule of SecondMouseAU/OCCTMCP#385 does, and not by looking for `..` in the name.
//
// A file that is left, or that cannot be deleted, is named in the answer in the words of
// tests/fixtures/scene-delete-notes.json, which the Node server's tests are held to as well
// (tests/unit/body-file-outside-scene.test.mjs).

import Foundation
import OCCTSwift
import ScriptHarness
import Testing

@testable import OCCTMCPCore

@Suite("A file outside the scene directory is not deleted (SecondMouseAU/OCCTMCP#391)", .serialized)
struct OutsideSceneDeleteTests {

    /// A scene directory inside a root of its own, so that `../x.brep` is a file a test can look for.
    struct Place {
        let root: URL
        let dir: URL
        let store: ManifestStore

        func path(_ name: String) -> String { dir.appendingPathComponent(name).path }
        func beside(_ name: String) -> String { root.appendingPathComponent(name).path }
        func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: path(name)) }
        func contents(_ path: String) -> String? {
            (try? Data(contentsOf: URL(fileURLWithPath: path))).flatMap {
                String(data: $0, encoding: .utf8)
            }
        }
        func write(_ path: String, _ text: String) throws {
            try Data(text.utf8).write(to: URL(fileURLWithPath: path))
        }
        func remove() {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: path("sub"))
            try? FileManager.default.removeItem(at: root)
        }

        /// The scene `bodies`, each `(id, file)`.
        func scene(_ bodies: [(id: String, file: String)]) throws {
            try store.write(
                ScriptManifest(
                    description: "outside",
                    bodies: bodies.map { BodyDescriptor(id: $0.id, file: $0.file) }))
        }
    }

    private func place() throws -> Place {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("occtmcp-outside-\(UUID().uuidString)")
        let dir = root.appendingPathComponent("scene")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return Place(
            root: root, dir: dir,
            store: ManifestStore(path: dir.appendingPathComponent("manifest.json").path))
    }

    private func removeBody(_ id: String, _ place: Place) async -> String {
        let result = await SceneTools.removeBody(
            bodyId: id, store: place.store, history: SceneHistory())
        #expect(!result.isError, "\(result.text)")
        return result.text
    }

    private func clear(_ place: Place) async -> String {
        let result = await SceneTools.clearScene(
            keepHistory: true, store: place.store, history: SceneHistory())
        #expect(!result.isError, "\(result.text)")
        return result.text
    }

    /// The sentence a tool gives for a file that stayed.
    private func note(_ file: String, _ reason: String, of owner: String = "a removed body")
        -> String
    {
        " Could not remove \(file.isEmpty ? "\"\"" : file), a file of \(owner): \(reason)."
    }

    // MARK: - Outside

    @Test("remove_body leaves a file beside the scene directory, and names it")
    func removeBodyLeavesIt() async throws {
        let place = try place()
        defer { place.remove() }
        try place.write(place.beside("x.brep"), "OUTSIDE")
        try place.scene([("a", "../x.brep")])

        let reply = await removeBody("a", place)

        #expect(place.contents(place.beside("x.brep")) == "OUTSIDE", "a file beside the scene went")
        #expect(try place.store.read()?.bodies.isEmpty == true, "the body is removed all the same")
        #expect(
            reply
                == "Removed body \"a\" (file: ../x.brep). Remaining: 0."
                + note("../x.brep", SceneFiles.outsideReason))
    }

    @Test("clear_scene leaves a file beside the scene directory, and deletes the files inside")
    func clearSceneLeavesIt() async throws {
        let place = try place()
        defer { place.remove() }
        try place.write(place.beside("x.brep"), "OUTSIDE")
        try place.write(place.path("b.brep"), "B")
        try place.scene([("a", "../x.brep"), ("b", "b.brep")])

        let reply = await clear(place)

        #expect(place.contents(place.beside("x.brep")) == "OUTSIDE")
        #expect(!place.exists("b.brep"))
        #expect(
            reply == "Cleared 2 bodies from scene." + note("../x.brep", SceneFiles.outsideReason))
    }

    @Test("boolean_op with removeInputs leaves a file beside the scene directory, and names it")
    func booleanLeavesIt() async throws {
        let place = try place()
        defer { place.remove() }
        let box = try #require(Shape.box(width: 10, height: 10, depth: 10))
        try Exporter.writeBREP(shape: box, to: URL(fileURLWithPath: place.beside("a.brep")))
        try Exporter.writeBREP(shape: box, to: URL(fileURLWithPath: place.path("b.brep")))
        try place.scene([("a", "../a.brep"), ("b", "b.brep")])

        let result = await ConstructionTools.booleanOp(
            op: .union, aBodyId: "a", bBodyId: "b", outputBodyId: "made", removeInputs: true,
            store: place.store, history: SceneHistory())

        #expect(!result.isError, "\(result.text)")
        #expect(
            FileManager.default.fileExists(atPath: place.beside("a.brep")),
            "a file beside the scene went")
        #expect(!place.exists("b.brep"))
        #expect(
            result.text.contains(
                note("../a.brep", SceneFiles.outsideReason, of: "a removed input")),
            "\(result.text)")
    }

    @Test("a name is told by where the entry is and not by its spelling")
    func toldByLocation() async throws {
        let place = try place()
        defer { place.remove() }
        try FileManager.default.createDirectory(
            atPath: place.path("sub"), withIntermediateDirectories: true)
        try place.write(place.path("a.brep"), "A")
        // `sub/../a.brep` is a file of the scene directory, however it is spelled.
        try place.scene([("a", "sub/../a.brep")])

        let reply = await removeBody("a", place)

        #expect(!place.exists("a.brep"))
        #expect(reply == "Removed body \"a\" (file: sub/../a.brep). Remaining: 0.")
    }

    @Test("a file behind a link to a directory outside is not deleted")
    func behindALink() async throws {
        let place = try place()
        defer { place.remove() }
        let elsewhere = place.beside("elsewhere")
        try FileManager.default.createDirectory(
            atPath: elsewhere, withIntermediateDirectories: true)
        try place.write("\(elsewhere)/a.brep", "OUTSIDE")
        try FileManager.default.createSymbolicLink(
            atPath: place.path("sub"), withDestinationPath: elsewhere)
        try place.scene([("a", "sub/a.brep")])

        let reply = await removeBody("a", place)

        #expect(place.contents("\(elsewhere)/a.brep") == "OUTSIDE")
        #expect(reply.contains(note("sub/a.brep", SceneFiles.outsideReason)), "\(reply)")
    }

    @Test("a link inside the scene to a file outside goes, and the file stays")
    func linkToOutside() async throws {
        let place = try place()
        defer { place.remove() }
        try place.write(place.beside("x.brep"), "OUTSIDE")
        try FileManager.default.createSymbolicLink(
            atPath: place.path("a.brep"), withDestinationPath: place.beside("x.brep"))
        try place.scene([("a", "a.brep")])

        let reply = await removeBody("a", place)

        #expect(
            (try? FileManager.default.destinationOfSymbolicLink(atPath: place.path("a.brep")))
                == nil, "the link is a file of the scene, and goes with its body")
        #expect(place.contents(place.beside("x.brep")) == "OUTSIDE")
        #expect(reply == "Removed body \"a\" (file: a.brep). Remaining: 0.")
    }

    @Test("an absolute path is taken as a path inside the scene directory")
    func absolutePath() async throws {
        let place = try place()
        defer { place.remove() }
        try place.write(place.beside("x.brep"), "OUTSIDE")
        try place.scene([("a", place.beside("x.brep"))])

        _ = await removeBody("a", place)

        #expect(place.contents(place.beside("x.brep")) == "OUTSIDE")
    }

    @Test(
        "a name that is the scene directory, or its parent, deletes nothing",
        arguments: ["", ".", "./", "sub/..", "..", "../"])
    func theDirectoryItself(name: String) async throws {
        let place = try place()
        defer { place.remove() }
        try FileManager.default.createDirectory(
            atPath: place.path("sub"), withIntermediateDirectories: true)
        try place.write(place.path("keep.brep"), "KEPT")
        try place.scene([("a", name)])

        let reply = await removeBody("a", place)

        #expect(place.exists("keep.brep"), "\(name.debugDescription) deleted from the scene")
        #expect(place.exists("manifest.json"))
        #expect(reply.contains(note(name, SceneFiles.outsideReason)), "\(name): \(reply)")
    }

    @Test("a file another body of the scene still names is not named as left")
    func namedByAnother() async throws {
        let place = try place()
        defer { place.remove() }
        try place.write(place.beside("x.brep"), "OUTSIDE")
        try place.scene([("a", "../x.brep"), ("b", "../x.brep")])

        let reply = await removeBody("a", place)

        #expect(place.contents(place.beside("x.brep")) == "OUTSIDE")
        #expect(reply == "Removed body \"a\" (file: ../x.brep). Remaining: 1.")
    }

    @Test("a file that is not there is not named")
    func notThere() async throws {
        let place = try place()
        defer { place.remove() }
        try place.scene([("a", "../nothing.brep")])

        let reply = await removeBody("a", place)

        #expect(reply == "Removed body \"a\" (file: ../nothing.brep). Remaining: 0.")
    }

    // MARK: - Inside

    @Test("a file in a directory of the scene is deleted")
    func inASubdirectory() async throws {
        let place = try place()
        defer { place.remove() }
        try FileManager.default.createDirectory(
            atPath: place.path("sub"), withIntermediateDirectories: true)
        try place.write(place.path("sub/a.brep"), "A")
        try place.scene([("a", "sub/a.brep")])

        let reply = await removeBody("a", place)

        #expect(!place.exists("sub/a.brep"))
        #expect(reply == "Removed body \"a\" (file: sub/a.brep). Remaining: 0.")
    }

    @Test("a file behind a link to a directory of the scene is deleted")
    func behindALinkInside() async throws {
        let place = try place()
        defer { place.remove() }
        try FileManager.default.createDirectory(
            atPath: place.path("real"), withIntermediateDirectories: true)
        try place.write(place.path("real/a.brep"), "A")
        try FileManager.default.createSymbolicLink(
            atPath: place.path("alias"), withDestinationPath: place.path("real"))
        try place.scene([("a", "alias/a.brep")])

        _ = await removeBody("a", place)

        #expect(!place.exists("real/a.brep"))
    }

    // MARK: - A file the scene keeps

    @Test(
        "a file the scene keeps is not deleted when a body names it",
        arguments: ["manifest.json", "annotations.json", "Annotations.json", "zones.lock"])
    func sidecar(name: String) async throws {
        let place = try place()
        defer { place.remove() }
        if name != "manifest.json" { try place.write(place.path(name), "KEPT") }
        try place.scene([("a", name)])

        let reply = await removeBody("a", place)

        #expect(place.exists("manifest.json"), "the manifest was deleted")
        if name != "manifest.json" {
            #expect(place.contents(place.path(name)) == "KEPT", "\(name) was deleted")
        }
        #expect(reply.contains(note(name, SceneFiles.sidecarReason)), "\(reply)")
    }

    // MARK: - A file that cannot be deleted

    @Test(
        "a file that cannot be deleted is named, and the body is removed all the same",
        .enabled(if: geteuid() != 0, "the superuser can delete from a directory it cannot write"))
    func cannotBeDeleted() async throws {
        let place = try place()
        defer { place.remove() }
        try FileManager.default.createDirectory(
            atPath: place.path("sub"), withIntermediateDirectories: true)
        try place.write(place.path("sub/a.brep"), "A")
        try place.write(place.path("b.brep"), "B")
        try place.scene([("a", "sub/a.brep"), ("b", "b.brep")])
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o555], ofItemAtPath: place.path("sub"))

        let reply = await clear(place)

        #expect(place.exists("sub/a.brep"))
        #expect(!place.exists("b.brep"), "the other files go")
        #expect(try place.store.read()?.bodies.isEmpty == true)
        #expect(reply == "Cleared 2 bodies from scene." + note("sub/a.brep", "Permission denied"))
    }

    // MARK: - The words

    struct Case: Decodable {
        struct Left: Decodable {
            let file: String
            let reason: String
        }
        let owner: String
        let left: [Left]
        let note: String
    }

    struct Notes: Decodable {
        struct Reasons: Decodable {
            let outside: String
            let sidecar: String
        }
        let reasons: Reasons
        let cases: [Case]
    }

    private func notes() throws -> Notes {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../tests/fixtures/scene-delete-notes.json")
        return try JSONDecoder().decode(Notes.self, from: Data(contentsOf: url))
    }

    @Test("the sentence about a file that stayed reads as the Node server's does")
    func words() throws {
        let notes = try notes()
        #expect(!notes.cases.isEmpty)
        for entry in notes.cases {
            let left: [SceneFiles.Leftover] = entry.left.map { (file: $0.file, reason: $0.reason) }
            #expect(SceneFiles.leftoverNote(left, of: entry.owner) == entry.note)
        }
        #expect(SceneFiles.outsideReason == notes.reasons.outside)
        #expect(SceneFiles.sidecarReason == notes.reasons.sidecar)
    }
}
