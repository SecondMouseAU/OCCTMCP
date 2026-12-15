// A tool that writes to a path its caller named must not write onto a body's file without the
// checks an in-place edit makes (SecondMouseAU/OCCTMCP#377): graph_compact and graph_dedup replace
// the file as such an edit does, and export_scene does not write over it at all. Every such tool
// writes to a file of its own beside the path and moves it into place at the end, under
// manifest.lock only for that (SecondMouseAU/OCCTMCP#384).

import Foundation
import OCCTSwift
import ScriptHarness
import Testing

@testable import OCCTMCPCore

/// The tools that write a BREP where the caller says.
enum GraphWriter: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case compact = "graph_compact"
    case dedup = "graph_dedup"

    var testDescription: String { rawValue }

    func run(
        _ input: String, to output: String, store: ManifestStore,
        history: SceneHistory = SceneHistory()
    ) async -> ToolText {
        switch self {
        case .compact:
            return await AnalysisTools.graphCompact(
                brepPath: input, outputPath: output, store: store, history: history)
        case .dedup:
            return await AnalysisTools.graphDedup(
                brepPath: input, outputPath: output, store: store, history: history)
        }
    }
}

@Suite("A write onto a body's file", .serialized)
struct BodyFileWriteTests {

    struct Fixture: Sendable {
        let store: ManifestStore

        var directory: String { (store.path as NSString).deletingLastPathComponent }
        func path(_ name: String) -> String { "\(directory)/\(name)" }
        func bytes(_ name: String) throws -> Data {
            try Data(contentsOf: URL(fileURLWithPath: path(name)))
        }
        func staged() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: directory)
                .filter { $0.hasSuffix(".partial") }
        }
        /// The files a call has written to one side and not yet moved into place.
        func stagedFiles() throws -> [String] {
            try staged().flatMap {
                try FileManager.default.contentsOfDirectory(atPath: "\(directory)/\($0)")
            }
        }
        /// The manifest is replaced whole on a write, so a write gives it another inode.
        func manifestIdentity() throws -> UInt64 {
            let attributes = try FileManager.default.attributesOfItem(atPath: store.path)
            return try #require(attributes[.systemFileNumber] as? UInt64)
        }
        func remove() { try? FileManager.default.removeItem(atPath: directory) }
    }

    /// Bodies `a` and `b`, a box each.
    private func fixture(format: String = "brep") throws -> Fixture {
        let dir = NSTemporaryDirectory() + "occtmcp-bodywrite-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        for (name, size) in [("a", 10.0), ("b", 20.0)] {
            let box = try #require(Shape.box(width: size, height: size, depth: size))
            try Exporter.writeBREP(shape: box, to: URL(fileURLWithPath: "\(dir)/\(name).brep"))
        }
        let store = ManifestStore(path: "\(dir)/manifest.json")
        try store.write(
            ScriptManifest(
                description: "body writes",
                bodies: [
                    BodyDescriptor(id: "a", file: "a.brep", format: format),
                    BodyDescriptor(id: "b", file: "b.brep"),
                ]))
        return Fixture(store: store)
    }

    /// Another body's shape, as another writer would put it in a file.
    private func writeTheirs(_ path: String) throws {
        let theirs = try #require(Shape.box(width: 3, height: 5, depth: 7))
        try Exporter.writeBREP(shape: theirs, to: URL(fileURLWithPath: path))
    }

    private func volume(_ path: String) throws -> Double {
        try #require(try Shape.loadBREP(fromPath: path).volume)
    }

    /// Run `tool` with its input read from a pipe, so that it is mid-run while `change` is made.
    private func duringRun(
        _ tool: GraphWriter, output: String, _ fixture: Fixture, change: () throws -> Void
    ) async throws -> ToolText {
        let input = try fixture.bytes("b.brep")
        let pipe = fixture.path("input.brep")
        try #require(mkfifo(pipe, 0o644) == 0)
        defer { unlink(pipe) }
        let call = Task(executorPreference: SingleThreadExecutor()) {
            await tool.run(pipe, to: output, store: fixture.store)
        }
        // Opening for writing succeeds only once the tool has the pipe open.
        var writer: Int32 = -1
        let deadline = Date().addingTimeInterval(20)
        while writer < 0, Date() < deadline {
            writer = open(pipe, O_WRONLY | O_NONBLOCK)
            if writer < 0 { try await Task.sleep(for: .milliseconds(10)) }
        }
        try #require(writer >= 0, "the tool never opened its input")
        try change()
        _ = fcntl(writer, F_SETFL, 0)
        try FileHandle(fileDescriptor: writer, closeOnDealloc: true).write(contentsOf: input)
        return await call.value
    }

    private func rewriteManifest(_ fixture: Fixture, _ bodies: [BodyDescriptor]) throws {
        try fixture.store.write(ScriptManifest(description: "theirs", bodies: bodies))
    }

    // MARK: - graph_compact and graph_dedup

    @Test(
        "replacing a body's file writes the manifest and keeps the scene before it",
        arguments: GraphWriter.allCases)
    func replacesAsAnEdit(tool: GraphWriter) async throws {
        let fixture = try fixture()
        defer { fixture.remove() }
        let history = SceneHistory()
        let identity = try fixture.manifestIdentity()
        let kept = fixture.path("a.kept")
        try FileManager.default.linkItem(atPath: fixture.path("a.brep"), toPath: kept)
        let before = try fixture.bytes("a.brep")

        let result = await tool.run(
            fixture.path("b.brep"), to: fixture.path("a.brep"), store: fixture.store,
            history: history)

        #expect(!result.isError, "\(result.text)")
        #expect(abs(try volume(fixture.path("a.brep")) - 8000) < 1e-6)
        #expect(try fixture.bytes("a.kept") == before, "the old file was written into")
        #expect(try fixture.manifestIdentity() != identity, "nothing tells a viewer to reload")
        #expect(await history.count() == 1)
        #expect(try fixture.staged().isEmpty)
    }

    @Test(
        "a body's file that another writer changed during the run is left as they wrote it",
        arguments: GraphWriter.allCases)
    func changedDuringTheRun(tool: GraphWriter) async throws {
        let fixture = try fixture()
        defer { fixture.remove() }
        let identity = try fixture.manifestIdentity()

        let result = try await duringRun(tool, output: fixture.path("a.brep"), fixture) {
            try writeTheirs(fixture.path("a.brep"))
        }

        #expect(result.isError)
        #expect(
            result.text
                == "\(tool.rawValue) failed: Body \"a\" changed while the tool ran. "
                + "Nothing was written: run it again.")
        #expect(abs(try volume(fixture.path("a.brep")) - 105) < 1e-6)
        #expect(try fixture.manifestIdentity() == identity)
        #expect(try fixture.staged().isEmpty)
    }

    @Test(
        "the file of a body removed during the run is not written",
        arguments: GraphWriter.allCases)
    func removedDuringTheRun(tool: GraphWriter) async throws {
        let fixture = try fixture()
        defer { fixture.remove() }
        let before = try fixture.bytes("a.brep")

        let result = try await duringRun(tool, output: fixture.path("a.brep"), fixture) {
            try rewriteManifest(fixture, [BodyDescriptor(id: "b", file: "b.brep")])
        }

        #expect(result.text == "\(tool.rawValue) failed: Body not found: a", "\(result.text)")
        #expect(try fixture.bytes("a.brep") == before)
        #expect(try fixture.staged().isEmpty)
    }

    @Test(
        "a file that became a body's during the run is not written over",
        arguments: GraphWriter.allCases)
    func claimedDuringTheRun(tool: GraphWriter) async throws {
        let fixture = try fixture()
        defer { fixture.remove() }
        let made = fixture.path("made.brep")

        let result = try await duringRun(tool, output: made, fixture) {
            try writeTheirs(made)
            try rewriteManifest(fixture, [BodyDescriptor(id: "made", file: "made.brep")])
        }

        #expect(result.isError)
        #expect(
            result.text.contains("became the file of body \"made\" while the tool ran."),
            "\(result.text)")
        #expect(abs(try volume(made) - 105) < 1e-6)
        #expect(try fixture.staged().isEmpty)
    }

    @Test(
        "replacing a body's file waits for another server's manifest.lock",
        arguments: GraphWriter.allCases)
    func waitsForTheManifestLock(tool: GraphWriter) async throws {
        let fixture = try fixture()
        defer { fixture.remove() }
        let before = try fixture.bytes("a.brep")
        let descriptor = open(fixture.store.lockPath, O_RDWR | O_CREAT, 0o644)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        try #require(flock(descriptor, LOCK_EX) == 0)

        // Its wait for the lock blocks a thread, so it gets one of its own.
        let call = Task(executorPreference: SingleThreadExecutor()) {
            await tool.run(fixture.path("b.brep"), to: fixture.path("a.brep"), store: fixture.store)
        }
        // A staged result, or (without the fix) a file already written over.
        let deadline = Date().addingTimeInterval(20)
        while try fixture.staged().isEmpty, (try? fixture.bytes("a.brep")) == before,
            Date() < deadline
        {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(try fixture.bytes("a.brep") == before, "written while the lock was held")
        try writeTheirs(fixture.path("a.brep"))
        try #require(flock(descriptor, LOCK_UN) == 0)
        let result = await call.value

        #expect(result.text.contains("changed while the tool ran"), "\(result.text)")
        #expect(abs(try volume(fixture.path("a.brep")) - 105) < 1e-6)
    }

    @Test("a body that is not BREP keeps its file", arguments: GraphWriter.allCases)
    func meshBody(tool: GraphWriter) async throws {
        let fixture = try fixture(format: "stl")
        defer { fixture.remove() }
        let before = try fixture.bytes("a.brep")

        let result = await tool.run(
            fixture.path("b.brep"), to: fixture.path("a.brep"), store: fixture.store)

        #expect(result.isError)
        #expect(result.text.contains("has format \"stl\""), "\(result.text)")
        #expect(try fixture.bytes("a.brep") == before)
    }

    @Test("a body file that is not there is not made", arguments: GraphWriter.allCases)
    func missingBodyFile(tool: GraphWriter) async throws {
        let fixture = try fixture()
        defer { fixture.remove() }
        try FileManager.default.removeItem(atPath: fixture.path("a.brep"))

        let result = await tool.run(
            fixture.path("b.brep"), to: fixture.path("a.brep"), store: fixture.store)

        #expect(result.isError)
        #expect(result.text.contains("Failed to read BREP at "), "\(result.text)")
        #expect(!FileManager.default.fileExists(atPath: fixture.path("a.brep")))
    }

    @Test(
        "a symlink to a body's file, or another case of its name, is that file",
        arguments: GraphWriter.allCases)
    func otherNames(tool: GraphWriter) async throws {
        let fixture = try fixture()
        defer { fixture.remove() }
        let link = fixture.path("link.brep")
        try FileManager.default.createSymbolicLink(
            atPath: link, withDestinationPath: fixture.path("a.brep"))
        var names = [link]
        // On a volume that tells names apart by case, A.brep is another file.
        if FileManager.default.fileExists(atPath: fixture.path("A.brep")) {
            names.append(fixture.path("A.brep"))
        }
        for name in names {
            let identity = try fixture.manifestIdentity()
            let result = await tool.run(fixture.path("b.brep"), to: name, store: fixture.store)
            #expect(!result.isError, "\(name): \(result.text)")
            #expect(try fixture.manifestIdentity() != identity, "\(name) was not taken for a.brep")
        }
        #expect(
            try FileManager.default.destinationOfSymbolicLink(atPath: link)
                == fixture.path("a.brep"))
    }

    @Test("another file in the scene leaves the manifest alone", arguments: GraphWriter.allCases)
    func otherFile(tool: GraphWriter) async throws {
        let fixture = try fixture()
        defer { fixture.remove() }
        let history = SceneHistory()
        let identity = try fixture.manifestIdentity()

        let result = await tool.run(
            fixture.path("b.brep"), to: fixture.path("made.brep"), store: fixture.store,
            history: history)

        #expect(!result.isError, "\(result.text)")
        #expect(abs(try volume(fixture.path("made.brep")) - 8000) < 1e-6)
        #expect(try fixture.manifestIdentity() == identity)
        #expect(await history.count() == 0)
    }

    @Test(
        "while the manifest cannot be parsed, nothing in the scene is written",
        arguments: GraphWriter.allCases)
    func malformedManifest(tool: GraphWriter) async throws {
        let fixture = try fixture()
        defer { fixture.remove() }
        try Data("{ half".utf8).write(to: URL(fileURLWithPath: fixture.store.path))
        let before = try fixture.bytes("a.brep")
        let outside = NSTemporaryDirectory() + "occtmcp-outside-\(UUID().uuidString).brep"
        defer { try? FileManager.default.removeItem(atPath: outside) }

        let inside = await tool.run(
            fixture.path("b.brep"), to: fixture.path("a.brep"), store: fixture.store)
        let elsewhere = await tool.run(fixture.path("b.brep"), to: outside, store: fixture.store)

        #expect(inside.isError)
        #expect(inside.text.contains("could not be parsed"), "\(inside.text)")
        #expect(try fixture.bytes("a.brep") == before)
        #expect(!elsewhere.isError, "\(elsewhere.text)")
        #expect(FileManager.default.fileExists(atPath: outside))
    }

    private struct Veto: Error {}

    @Test(
        "a manifest write that fails after the body's file was replaced says so",
        arguments: GraphWriter.allCases)
    func manifestWriteFails(tool: GraphWriter) async throws {
        let fixture = try fixture()
        defer { fixture.remove() }
        let veto: ManifestWriteObserver = { _, _ in throw Veto() }

        let result = await OCCTMCPContext.$manifestWriteObserver.withValue(veto) {
            await tool.run(fixture.path("b.brep"), to: fixture.path("a.brep"), store: fixture.store)
        }

        #expect(result.isError)
        #expect(result.text.hasPrefix("Failed to write manifest: "), "\(result.text)")
        #expect(result.text.contains("body file for 'a' was already rewritten"), "\(result.text)")
        #expect(abs(try volume(fixture.path("a.brep")) - 8000) < 1e-6)
    }

    // MARK: - export_scene

    private static func refusal(_ id: String) -> String {
        "export_scene: outputPath is the file of body \"\(id)\". A tool never writes over a file of "
            + "the scene: give another outputPath. Nothing was written."
    }

    @Test(
        "export_scene does not write over a body's file",
        arguments: ["brep", "step", "stl"])
    func exportOntoABody(spelling: String) async throws {
        let format = try #require(IOTools.ExportFormat(rawValue: spelling))
        let fixture = try fixture()
        defer { fixture.remove() }
        let before = try fixture.bytes("a.brep")

        for ids in [["a"], ["b"], nil] {
            let result = await IOTools.exportScene(
                format: format, outputPath: fixture.path("a.brep"), bodyIds: ids,
                store: fixture.store)
            #expect(result.isError)
            #expect(result.text == Self.refusal("a"), "\(result.text)")
        }
        #expect(try fixture.bytes("a.brep") == before)
    }

    @Test("export_scene takes another name of a body's file for that file")
    func exportThroughAnotherName() async throws {
        let fixture = try fixture()
        defer { fixture.remove() }
        let before = try fixture.bytes("a.brep")
        let symlink = fixture.path("sym.brep")
        try FileManager.default.createSymbolicLink(
            atPath: symlink, withDestinationPath: fixture.path("a.brep"))
        let hardLink = fixture.path("hard.brep")
        try FileManager.default.linkItem(atPath: fixture.path("a.brep"), toPath: hardLink)
        var names = [symlink, hardLink]
        if FileManager.default.fileExists(atPath: fixture.path("A.brep")) {
            names.append(fixture.path("A.brep"))
        }

        for name in names {
            let result = await IOTools.exportScene(
                format: .brep, outputPath: name, bodyIds: ["b"], store: fixture.store)
            #expect(result.text == Self.refusal("a"), "\(name): \(result.text)")
        }
        #expect(try fixture.bytes("a.brep") == before)
    }

    @Test("export_scene looks again under manifest.lock before it moves the export into the scene")
    func exportWaitsForTheManifestLock() async throws {
        let fixture = try fixture()
        defer { fixture.remove() }
        let made = fixture.path("made.brep")
        // The manifest another writer leaves behind, with a body on the export's path.
        let theirs = try self.fixture()
        defer { theirs.remove() }
        try rewriteManifest(theirs, [BodyDescriptor(id: "made", file: "made.brep")])
        let descriptor = open(fixture.store.lockPath, O_RDWR | O_CREAT, 0o644)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        try #require(flock(descriptor, LOCK_EX) == 0)

        // Its wait for the lock blocks a thread, so it gets one of its own.
        let call = Task(executorPreference: SingleThreadExecutor()) {
            await IOTools.exportScene(format: .brep, outputPath: made, store: fixture.store)
        }
        // The export is written to a file of its own, without the lock, and waits to be moved in.
        let deadline = Date().addingTimeInterval(20)
        while try fixture.stagedFiles().isEmpty, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(!FileManager.default.fileExists(atPath: made), "written while the lock was held")
        #expect(try !fixture.stagedFiles().isEmpty, "the export was not written before the lock")
        try writeTheirs(made)
        try theirs.bytes("manifest.json")
            .write(to: URL(fileURLWithPath: fixture.store.path), options: .atomic)
        try #require(flock(descriptor, LOCK_UN) == 0)
        let result = await call.value

        #expect(result.isError)
        #expect(
            result.text
                == "\(made) became the file of body \"made\" while the tool ran. "
                + "Nothing was written: run it again.",
            "\(result.text)")
        #expect(abs(try volume(made) - 105) < 1e-6)
        #expect(try fixture.staged().isEmpty)
    }

    @Test("export_scene refuses every file the scene keeps, by name, link and case")
    func exportOntoTheSidecars() async throws {
        let fixture = try fixture()
        defer { fixture.remove() }
        let names = Array(SceneFiles.sidecars).sorted()
        for name in names where name != "manifest.json" {
            try Data("KEPT \(name)".utf8).write(to: URL(fileURLWithPath: fixture.path(name)))
        }
        let manifestBefore = try fixture.bytes("manifest.json")
        var spellings: [(String, String)] = []
        for name in names {
            spellings.append((name, fixture.path(name)))
            let link = fixture.path("via-\(name).step")
            try FileManager.default.createSymbolicLink(
                atPath: link, withDestinationPath: fixture.path(name))
            spellings.append(("link to \(name)", link))
        }
        let hard = NSTemporaryDirectory() + "occtmcp-hard-\(UUID().uuidString).step"
        defer { try? FileManager.default.removeItem(atPath: hard) }
        try FileManager.default.linkItem(atPath: fixture.path("annotations.json"), toPath: hard)
        spellings.append(("hard link to annotations.json", hard))

        for (label, path) in spellings {
            let result = await IOTools.exportScene(
                format: .step, outputPath: path, store: fixture.store)
            #expect(result.isError, "\(label)")
            #expect(result.text.contains("Nothing was written"), "\(label): \(result.text)")
        }
        #expect(try fixture.bytes("manifest.json") == manifestBefore)
        for name in names where name != "manifest.json" {
            #expect(try fixture.bytes(name) == Data("KEPT \(name)".utf8), "\(name) was written")
        }
        #expect(try fixture.staged().isEmpty)
    }

    @Test(
        "export_scene makes the directory of a path that is not there, and leaves nothing beside it"
    )
    func exportIntoANewDirectory() async throws {
        let fixture = try fixture()
        defer { fixture.remove() }
        let outside = NSTemporaryDirectory() + "occtmcp-new-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: outside) }

        let result = await IOTools.exportScene(
            format: .step, outputPath: "\(outside)/deeper/out.step", store: fixture.store)

        #expect(!result.isError, "\(result.text)")
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: "\(outside)/deeper") == ["out.step"]
        )
    }

    @Test("export_scene still writes another file in the scene")
    func exportElsewhere() async throws {
        let fixture = try fixture()
        defer { fixture.remove() }

        let result = await IOTools.exportScene(
            format: .step, outputPath: fixture.path("out.step"), store: fixture.store)

        #expect(!result.isError, "\(result.text)")
        #expect(try fixture.bytes("out.step").count > 0)
    }
}
