// execute_script writes into a stage, not the scene (#257): the child is handed a stage directory
// outside the scene, a clean run's output replaces the scene through the manifest lock, and a run
// that failed, left a failure marker, wrote nothing usable or was vetoed leaves the scene as it was.
// A fake script stands in for the SwiftPM workspace: it writes into the stage the way `ScriptContext`
// does, so none of these tests compiles anything or touches the script workspace.

import Foundation
import MCP
@testable import OCCTMCPCore
import OCCTSwift
import ScriptHarness
import Testing

@Suite("execute_script stage", .serialized)
struct ExecuteScriptStageTests {

    /// A scene directory inside its own root, so a file that escapes the scene lands where a test
    /// can look for it and `cleanUp` removes it.
    struct Scene {
        let root: URL
        let dir: URL
        let store: ManifestStore

        var manifestBytes: Data {
            (try? Data(contentsOf: URL(fileURLWithPath: store.path))) ?? Data()
        }
        var files: [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
        }
    }

    func makeScene(bodies: [String] = []) throws -> Scene {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("occtmcp-stage-\(UUID().uuidString)")
        let dir = root.appendingPathComponent("scene")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = ManifestStore(path: dir.appendingPathComponent("manifest.json").path)
        let scene = Scene(root: root, dir: dir, store: store)
        if !bodies.isEmpty {
            let box = try #require(Shape.box(width: 5, height: 5, depth: 5))
            var descriptors: [BodyDescriptor] = []
            for (index, id) in bodies.enumerated() {
                let file = "body-\(index).brep"
                try Exporter.writeBREP(shape: box, to: dir.appendingPathComponent(file))
                descriptors.append(BodyDescriptor(id: id, file: file))
            }
            try store.write(
                ScriptManifest(
                    version: 1, timestamp: Date(), description: "before", bodies: descriptors))
            // A sidecar and a stray file the script knows nothing about.
            try Data("{\"version\":1,\"dimensions\":[],\"primitives\":[]}".utf8).write(
                to: dir.appendingPathComponent("annotations.json"))
            try Data("keep me".utf8).write(to: dir.appendingPathComponent("note.txt"))
        }
        return scene
    }

    func cleanUp(_ scene: Scene) { try? FileManager.default.removeItem(at: scene.root) }

    /// What a script's `ctx.add` and `ctx.emit` leave in the stage.
    func emit(
        _ ids: [String], to stage: URL, description: String? = "after", step: Bool = true
    ) throws {
        let box = try #require(Shape.box(width: 10, height: 20, depth: 30))
        var descriptors: [BodyDescriptor] = []
        for (index, id) in ids.enumerated() {
            let file = "body-\(index).brep"
            try Exporter.writeBREP(shape: box, to: stage.appendingPathComponent(file))
            descriptors.append(BodyDescriptor(id: id, file: file, color: [1, 0, 0, 1]))
        }
        if step {
            try Data("ISO-10303-21;".utf8).write(to: stage.appendingPathComponent("output.step"))
        }
        try ManifestIO.write(
            ScriptManifest(description: description, bodies: descriptors),
            to: stage.appendingPathComponent(ManifestIO.manifestFilename))
    }

    func run(
        _ scene: Scene,
        promoter: ScriptStagePromoter? = nil,
        sceneHistory: SceneHistory = SceneHistory(),
        zones: ZoneRegistry = ZoneRegistry(),
        _ script: @escaping @Sendable (URL) throws -> Int32
    ) async -> ToolText {
        await ExecuteScriptTool.executeStaged(
            code: "// a script", description: nil, history: ScriptHistoryStore(),
            store: scene.store, sceneHistory: sceneHistory, promoter: promoter, zones: zones,
            runner: { _, stage in
                let code = try script(stage)
                return .init(stdout: "script output", stderr: "", exitCode: code)
            })
    }

    func manifest(_ scene: Scene) throws -> ScriptManifest {
        try #require(try scene.store.read())
    }

    // ── what the child is told ──────────────────────────────────────────

    @Test("the child writes to a stage outside the scene, named by OCCTSWIFT_OUTPUT_DIR")
    func childIsGivenAStage() async throws {
        let scene = try makeScene(bodies: ["old"])
        defer { cleanUp(scene) }
        let seen = StageLog()
        let before = (files: scene.files, manifest: scene.manifestBytes)
        let result = await run(scene) { stage in
            seen.record(stage)
            try emit(["new"], to: stage)
            // The script has written everything it will: the scene has not been touched.
            #expect(scene.files == before.files, "the scene directory changed while the script ran")
            #expect(scene.manifestBytes == before.manifest, "the scene manifest changed mid-run")
            return 0
        }
        #expect(!result.isError, "\(result.text)")
        let stage = try #require(seen.stage)
        #expect(!stage.path.hasPrefix(scene.dir.path), "the stage is inside the scene")
        #expect(stage.path != scene.dir.path)
        #expect(!FileManager.default.fileExists(atPath: stage.path), "the stage was not removed")

        let environment = ExecuteScriptTool.scriptEnvironment(stage: stage, base: [:])
        #expect(environment[ScriptContext.outputDirectoryEnvironmentKey] == stage.path)
        #expect(
            environment["OCCTMCP_OUTPUT_DIR"] == nil, "the scene must not be exported to the child")
        // An inherited scene variable is not turned into the stage's.
        let inherited = ExecuteScriptTool.scriptEnvironment(
            stage: stage,
            base: ["OCCTMCP_OUTPUT_DIR": scene.dir.path, "OCCTSWIFT_OUTPUT_DIR": "/elsewhere"])
        #expect(inherited["OCCTSWIFT_OUTPUT_DIR"] == stage.path)
    }

    @Test("the script is told the stage, and the build that precedes it is not")
    func runWorkspaceHandsTheStageToTheRunOnly() async throws {
        // A stand-in `swift`: a build that is handed a stage fails, and the program it builds
        // reports the stage it got.
        let scene = try makeScene()
        defer { cleanUp(scene) }
        let fake = try fakeSwift(
            in: scene.root, program: "echo \"stage=$OCCTSWIFT_OUTPUT_DIR\"",
            build: "[ -z \"$OCCTSWIFT_OUTPUT_DIR\" ] || { echo \"told the stage\" >&2; exit 3; }")
        let stage = scene.root.appendingPathComponent("a-stage")

        let result = try await ExecuteScriptTool.runWorkspace(
            code: "// the script", stage: stage, swift: fake.path,
            workspace: scene.root.appendingPathComponent("workspace"))

        #expect(result.exitCode == 0, "\(result.stderr)")
        #expect(
            result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "stage=\(stage.path)")
    }

    /// A stand-in `swift` whose build leaves a shell script as the workspace's program.
    ///
    /// `build` runs at the start of every `swift build`, and `program` is what the script does.
    private func fakeSwift(in root: URL, program: String, build: String = "") throws -> URL {
        let products = root.appendingPathComponent("products")
        try FileManager.default.createDirectory(at: products, withIntermediateDirectories: true)
        let built = products.appendingPathComponent("Script")
        try "#!/bin/sh\n\(program)\n".write(to: built, atomically: true, encoding: .utf8)
        let fake = root.appendingPathComponent("fake-swift")
        let body = """
            #!/bin/sh
            [ "$1" = build ] || exit 9
            \(build)
            for argument in "$@"; do
                [ "$argument" = --show-bin-path ] && echo "\(products.path)"
            done
            exit 0
            """
        try body.write(to: fake, atomically: true, encoding: .utf8)
        for url in [built, fake] {
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        return fake
    }

    @Test("the workspace's Scripts floor is the root package's, which carries the stage directory")
    func scriptsPinTracksPackageSwift() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let package = try String(
            contentsOf: root.appendingPathComponent("Package.swift"), encoding: .utf8)
        let line = try #require(
            package.split(separator: "\n").first { $0.contains("occtDep(\"OCCTSwiftScripts\"") })
        let pinned = try #require(
            line.split(separator: "\"").dropFirst(3).first.map(String.init), "no floor in \(line)")
        #expect(ExecuteScriptTool.scriptsPin == pinned)
        // The first release with OCCTSWIFT_OUTPUT_DIR and run-failed.json (OCCTSwiftScripts#145).
        #expect(
            atLeast(ExecuteScriptTool.scriptsPin, "1.7.1-beta.4"),
            "\(ExecuteScriptTool.scriptsPin) predates the stage directory")
    }

    @Test("a version is compared as semver: a release is above its betas, betas by number")
    func versionOrder() {
        #expect(atLeast("1.7.1", "1.7.1-beta.4"), "String.compare(.numeric) gets this one wrong")
        #expect(atLeast("1.7.1-beta.4", "1.7.1-beta.4"))
        #expect(atLeast("1.7.1-beta.10", "1.7.1-beta.4"))
        #expect(atLeast("1.8.0-beta.1", "1.7.1-beta.4"))
        #expect(!atLeast("1.7.1-beta.3", "1.7.1-beta.4"))
        #expect(!atLeast("1.7.0", "1.7.1-beta.4"))
        #expect(!atLeast("1.4.2", "1.7.1-beta.4"))
    }

    @Test(
        "the script workspace is under the home directory unless OCCTMCP_SCRIPT_WORKSPACE says otherwise"
    )
    func workspaceDirectoryOverride() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        #expect(
            ExecuteScriptTool.workspaceDirectory(environment: [:]).path
                == home.appendingPathComponent(".occtmcp-cache/workspace").path)
        #expect(
            ExecuteScriptTool.workspaceDirectory(environment: ["OCCTMCP_SCRIPT_WORKSPACE": ""]).path
                == home.appendingPathComponent(".occtmcp-cache/workspace").path,
            "an empty override is no override")
        #expect(
            ExecuteScriptTool.workspaceDirectory(
                environment: ["OCCTMCP_SCRIPT_WORKSPACE": "/var/tmp/scripts-ws"]
            ).path == "/var/tmp/scripts-ws")
    }

    // ── a clean run ─────────────────────────────────────────────────────

    @Test("a clean run replaces the scene's bodies and leaves its sidecars alone")
    func cleanRunReplacesTheScene() async throws {
        let scene = try makeScene(bodies: ["old-a", "old-b"])
        defer { cleanUp(scene) }
        let history = SceneHistory()
        let result = await run(scene, sceneHistory: history) { stage in
            try emit(["new-a"], to: stage)
            return 0
        }
        try #require(!result.isError, "\(result.text)")
        #expect(result.text.contains("Script executed successfully."))
        #expect(result.text.contains("new-a"), "the result echoes the new manifest")

        let after = try manifest(scene)
        #expect(after.bodies.compactMap(\.id) == ["new-a"])
        #expect(after.description == "after")
        let body = try #require(after.bodies.first)
        #expect(body.color == [1, 0, 0, 1])
        // The body file keeps its stem and gains the run id, so no earlier file is overwritten.
        #expect(body.file != "body-0.brep")
        #expect(body.file.hasPrefix("body-0.") && body.file.hasSuffix(".brep"), "\(body.file)")
        let shape = try Shape.loadBREP(
            fromPath: scene.dir.appendingPathComponent(body.file).path)
        #expect(abs((shape.volume ?? 0) - 6000) < 1e-6)

        // The old scene's files are gone; the sidecar and the stray file are not.
        #expect(!scene.files.contains("body-0.brep") && !scene.files.contains("body-1.brep"))
        #expect(scene.files.contains("annotations.json") && scene.files.contains("note.txt"))
        #expect(scene.files.contains("output.step"), "an unlisted artefact of the run is promoted")
        #expect(await history.count() == 1, "the prior scene is pushed onto the history")
        let previous = try #require(await history.snapshot(since: 1))
        #expect(previous.bodies.compactMap(\.id) == ["old-a", "old-b"])
    }

    @Test("a first run into an empty scene directory creates the scene")
    func firstRunCreatesTheScene() async throws {
        let scene = try makeScene()
        defer { cleanUp(scene) }
        let result = await run(scene) { stage in
            try emit(["first"], to: stage)
            return 0
        }
        try #require(!result.isError, "\(result.text)")
        #expect(try manifest(scene).bodies.compactMap(\.id) == ["first"])
    }

    @Test("a second clean run removes the first run's files rather than piling them up")
    func secondRunCleansUp() async throws {
        let scene = try makeScene()
        defer { cleanUp(scene) }
        for ids in [["one", "two"], ["three"]] {
            let result = await run(scene) { stage in
                try emit(ids, to: stage)
                return 0
            }
            try #require(!result.isError, "\(result.text)")
        }
        let brep = scene.files.filter { $0.hasSuffix(".brep") }
        #expect(brep.count == 1, "left \(brep)")
        #expect(try manifest(scene).bodies.map(\.file) == brep)
    }

    @Test("a graph and its SQLite export are promoted under one new name and replaced together")
    func graphsAreRenamedWithTheirSQLite() async throws {
        let scene = try makeScene()
        defer { cleanUp(scene) }
        let script: @Sendable (URL) throws -> Int32 = { stage in
            try emit(["body"], to: stage, step: false)
            try Data("{}".utf8).write(to: stage.appendingPathComponent("graph-0.json"))
            try Data("sqlite".utf8).write(to: stage.appendingPathComponent("graph-0.sqlite"))
            let body = try #require(
                try JSONSerialization.jsonObject(
                    with: Data(contentsOf: stage.appendingPathComponent("manifest.json")))
                    as? [String: Any])
            var edited = body
            edited["graphs"] = [["id": "graph-0", "file": "graph-0.json", "sourceBodyId": "body"]]
            try JSONSerialization.data(withJSONObject: edited).write(
                to: stage.appendingPathComponent("manifest.json"))
            return 0
        }
        for _ in 0..<2 {
            let result = await run(scene, script)
            try #require(!result.isError, "\(result.text)")
        }
        let graph = try #require(try manifest(scene).graphs?.first)
        #expect(graph.file.hasPrefix("graph-0.") && graph.file.hasSuffix(".json"), "\(graph.file)")
        let companion = (graph.file as NSString).deletingPathExtension + ".sqlite"
        #expect(
            scene.files.contains(graph.file) && scene.files.contains(companion), "\(scene.files)")
        #expect(scene.files.filter { $0.hasPrefix("graph-0.") }.count == 2, "\(scene.files)")
    }

    // ── a run that must not change the scene ────────────────────────────

    /// Run `script` against a scene with two bodies and require that nothing about the scene moved.
    func requireSceneUntouched(
        expecting needle: String? = nil, isError: Bool,
        _ script: @escaping @Sendable (URL) throws -> Int32
    ) async throws {
        let scene = try makeScene(bodies: ["old-a", "old-b"])
        defer { cleanUp(scene) }
        let history = SceneHistory()
        let before = (files: scene.files, manifest: scene.manifestBytes)
        let bodies = try scene.files.filter { $0.hasSuffix(".brep") }.map {
            try Data(contentsOf: scene.dir.appendingPathComponent($0))
        }
        let result = await run(scene, sceneHistory: history, script)
        #expect(result.isError == isError, "\(result.text)")
        if let needle { #expect(result.text.contains(needle), "\(result.text)") }
        #expect(scene.files == before.files, "the scene's files changed")
        #expect(scene.manifestBytes == before.manifest, "the scene's manifest changed")
        let after = try scene.files.filter { $0.hasSuffix(".brep") }.map {
            try Data(contentsOf: scene.dir.appendingPathComponent($0))
        }
        #expect(after == bodies, "a body file changed")
        #expect(await history.count() == 0, "a run that changed nothing pushed history")
    }

    @Test("every field of a body, a graph and the manifest survives promotion")
    func promotionKeepsEveryField() async throws {
        let scene = try makeScene()
        defer { cleanUp(scene) }
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        let metadata = ManifestMetadata(
            name: "part", revision: "B", source: "cad", tags: ["a", "b"], notes: "n")
        let result = await run(scene) { stage in
            try Data("ISO-10303-21;".utf8).write(to: stage.appendingPathComponent("b.step"))
            try Data("{}".utf8).write(to: stage.appendingPathComponent("g.json"))
            let body = BodyDescriptor(
                id: "b", file: "b.step", format: "step", name: "Named",
                color: [0.1, 0.2, 0.3, 0.4], roughness: 0.25, metallic: 0.75)
            let stats = GraphStats(faces: 6, edges: 12, vertices: 8, shells: 1, solids: 1)
            let graph = GraphDescriptor(id: "g", file: "g.json", sourceBodyId: "b", stats: stats)
            try ManifestIO.write(
                ScriptManifest(
                    version: 3, timestamp: stamp, description: "kept", bodies: [body],
                    graphs: [graph], metadata: metadata),
                to: stage.appendingPathComponent(ManifestIO.manifestFilename))
            return 0
        }
        #expect(!result.isError, "\(result.text)")

        let promoted = try manifest(scene)
        #expect(promoted.description == "kept")
        #expect(promoted.version == 3)
        #expect(promoted.timestamp > stamp, "the store stamps every write, so the viewport sees it")
        let body = try #require(promoted.bodies.first)
        #expect(promoted.bodies.count == 1)
        #expect(body.id == "b")
        #expect(body.format == "step")
        #expect(body.name == "Named")
        #expect(body.color == [0.1, 0.2, 0.3, 0.4])
        #expect(body.roughness == 0.25)
        #expect(body.metallic == 0.75)
        #expect(body.file != "b.step", "promoted under a run-unique name")
        #expect(body.file.hasSuffix(".step"))
        let graph = try #require(promoted.graphs?.first)
        #expect(graph.id == "g")
        #expect(graph.sourceBodyId == "b")
        #expect(graph.stats?.faces == 6)
        #expect(graph.stats?.edges == 12)
        #expect(graph.stats?.vertices == 8)
        #expect(graph.stats?.shells == 1)
        #expect(graph.stats?.solids == 1)
        let kept = try #require(promoted.metadata)
        #expect(kept.name == "part")
        #expect(kept.revision == "B")
        #expect(kept.source == "cad")
        #expect(kept.tags == ["a", "b"])
        #expect(kept.notes == "n")
    }

    @Test("a stage file named like a sidecar does not replace the scene's own")
    func sidecarsAreNotOverwritten() async throws {
        let scene = try makeScene(bodies: ["old"])
        defer { cleanUp(scene) }
        let annotations = scene.dir.appendingPathComponent("annotations.json")
        let kept = try Data(contentsOf: annotations)
        let result = await run(scene) { stage in
            try emit(["new"], to: stage)
            // Mixed case on purpose: on a volume that ignores case this is the scene's own file.
            try Data("overwritten".utf8).write(to: stage.appendingPathComponent("Annotations.json"))
            try Data("overwritten".utf8).write(to: stage.appendingPathComponent("zones.json"))
            try Data("overwritten".utf8).write(to: stage.appendingPathComponent("host.lock"))
            try Data("overwritten".utf8).write(
                to: stage.appendingPathComponent("annotations.lock"))
            try Data("overwritten".utf8).write(to: stage.appendingPathComponent("zones.lock"))
            try Data("overwritten".utf8).write(to: stage.appendingPathComponent("Provenance.lock"))
            return 0
        }
        #expect(!result.isError, "\(result.text)")
        #expect(try Data(contentsOf: annotations) == kept, "the scene's annotations were replaced")
        for name in ["zones.json", "host.lock", "zones.lock", "provenance.lock"] {
            let path = scene.dir.appendingPathComponent(name).path
            #expect(
                !FileManager.default.fileExists(atPath: path),
                "a \(name) the scene never had was created from the stage")
        }
        // The scene has an annotations.json, so the promotion's own cleanup of the bodies it
        // removed takes its lock, which makes the file (SecondMouseAU/OCCTMCP#399): it is that
        // lock, not the stage's.
        let lock = scene.dir.appendingPathComponent("annotations.lock")
        #expect(
            (try? Data(contentsOf: lock)) != Data("overwritten".utf8),
            "the stage's annotations.lock replaced the scene's")
        #expect(result.text.contains("Annotations.json"), "the script is told it was not heard")
        #expect(result.text.contains("host.lock"), "the script is told it was not heard")
    }

    @Test("a clean run clears the scene's provenance, and a failed run leaves it alone")
    func provenanceFollowsThePromotion() async throws {
        let scene = try makeScene(bodies: ["old"])
        defer { cleanUp(scene) }
        let record = ProvenanceRecord(
            sourceBodyId: "old", transform: .translate(offset: SIMD3(1, 0, 0)))
        try await ProvenanceStore.shared.upsert(
            bodyId: "copy", record: record, outputDir: scene.dir.path)

        let failed = await run(scene) { stage in
            try emit(["new"], to: stage)
            return 1
        }
        #expect(failed.isError)
        let afterFailure = await ProvenanceStore.shared.read(outputDir: scene.dir.path)
        #expect(afterFailure.keys.contains("copy"), "a failed run cleared the provenance")

        let clean = await run(scene) { stage in
            try emit(["new"], to: stage)
            return 0
        }
        #expect(!clean.isError, "\(clean.text)")
        let afterPromotion = await ProvenanceStore.shared.read(outputDir: scene.dir.path)
        #expect(afterPromotion.isEmpty, "the replaced scene kept the old scene's provenance")
    }

    @Test("a clean run leaves a provenance.json it cannot read as it is, and says so")
    func unreadableProvenanceSurvivesThePromotion() async throws {
        let scene = try makeScene(bodies: ["old"])
        defer { cleanUp(scene) }
        let provenance = scene.dir.appendingPathComponent("provenance.json")
        let garbage = Data("{ half".utf8)
        try garbage.write(to: provenance)

        let result = await run(scene) { stage in
            try emit(["new"], to: stage)
            return 0
        }

        #expect(!result.isError, "\(result.text)")
        #expect(result.text.contains("Failed to clear provenance.json"), "\(result.text)")
        #expect(result.text.contains("It was not modified"), "\(result.text)")
        #expect(try Data(contentsOf: provenance) == garbage, "the unreadable file was replaced")
    }

    @Test("an artefact the stage carries under a name the old manifest listed is kept")
    func artefactWithAPreviousFilesName() async throws {
        let scene = try makeScene()
        defer { cleanUp(scene) }
        try Data("previous".utf8).write(to: scene.dir.appendingPathComponent("output.step"))
        try scene.store.write(
            ScriptManifest(
                description: "before",
                bodies: [BodyDescriptor(id: "old", file: "output.step", format: "step")]))
        let result = await run(scene) { stage in
            try emit(["new"], to: stage)  // writes an unlisted output.step as well
            return 0
        }
        #expect(!result.isError, "\(result.text)")
        let kept = scene.dir.appendingPathComponent("output.step")
        #expect(try String(contentsOf: kept, encoding: .utf8) == "ISO-10303-21;")
    }

    @Test("a previous file that cannot be removed is reported, and the new scene still stands")
    func unremovablePreviousFile() async throws {
        let scene = try makeScene(bodies: ["old"])
        let stuck = scene.dir.appendingPathComponent("body-0.brep")
        // An immutable file cannot be deleted, so the swap succeeds and the housekeeping does not.
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: stuck.path)
        defer {
            try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: stuck.path)
            cleanUp(scene)
        }
        let result = await run(scene) { stage in
            try emit(["new"], to: stage)
            return 0
        }
        #expect(!result.isError, "\(result.text)")
        #expect(result.text.contains("Could not remove body-0.brep"), "\(result.text)")
        #expect(try manifest(scene).bodies.map(\.id) == ["new"])
    }

    @Test("a previous file outside the scene directory is left alone, and named (#391)")
    func previousFileOutsideTheScene() async throws {
        let scene = try makeScene(bodies: ["old"])
        defer { cleanUp(scene) }
        let outside = scene.root.appendingPathComponent("x.brep")
        try Data("OUTSIDE".utf8).write(to: outside)
        try scene.store.update { current in
            let current = try current.requiringScene()
            return current.replacing(
                bodies: current.bodies + [BodyDescriptor(id: "far", file: "../x.brep")])
        }
        let result = await run(scene) { stage in
            try emit(["new"], to: stage)
            return 0
        }
        #expect(!result.isError, "\(result.text)")
        #expect(
            try String(contentsOf: outside, encoding: .utf8) == "OUTSIDE",
            "a file beside the scene went")
        #expect(
            result.text.contains(
                "Could not remove ../x.brep, a file of the previous scene: "
                    + "it is not inside the scene directory, so it was left alone."),
            "\(result.text)")
        #expect(try manifest(scene).bodies.map(\.id) == ["new"])
    }

    // ── a file the new scene reads is not deleted (SecondMouseAU/OCCTMCP#385) ───

    @Test(
        "a body of the new scene that reads a previous file through links keeps it",
        arguments: [1, 2])
    func newBodyReadsAPreviousFile(links: Int) async throws {
        let scene = try makeScene(bodies: ["old"])
        defer { cleanUp(scene) }
        let result = await run(scene) { stage in
            try emit(["new"], to: stage, step: false)
            // The script keeps the old body's file by a link to it, as it can: `ctx` copies nothing.
            let body = stage.appendingPathComponent("body-0.brep")
            try FileManager.default.removeItem(at: body)
            var target = scene.dir.appendingPathComponent("body-0.brep").path
            for hop in 1..<links {
                let name = scene.dir.appendingPathComponent("hop\(hop).link").path
                try FileManager.default.createSymbolicLink(
                    atPath: name, withDestinationPath: target)
                target = name
            }
            try FileManager.default.createSymbolicLink(
                atPath: body.path, withDestinationPath: target)
            return 0
        }
        try #require(!result.isError, "\(result.text)")

        let after = try manifest(scene)
        let file = try #require(after.bodies.first?.file)
        let shape = try Shape.loadBREP(fromPath: scene.dir.appendingPathComponent(file).path)
        #expect(abs((shape.volume ?? 0) - 125) < 1e-6, "the new body's file does not read")
        #expect(scene.files.contains("body-0.brep"), "the file the new body reads was deleted")
    }

    /// What a writer that was waiting for `manifest.lock` finds when it gets it.
    private final class Found: @unchecked Sendable {
        private let lock = NSLock()
        private var value: (previous: Int, artefact: String?, copies: Int)?
        func set(_ found: (previous: Int, artefact: String?, copies: Int)) {
            lock.withLock { value = found }
        }
        var found: (previous: Int, artefact: String?, copies: Int)? { lock.withLock { value } }
    }

    @Test(
        "the previous scene's files go, and an artefact is replaced, before manifest.lock is let go"
    )
    func housekeepingIsUnderTheLock() async throws {
        // Enough files that deleting them takes far longer than a waiting writer takes to wake.
        let count = 3000
        let scene = try makeScene()
        defer { cleanUp(scene) }
        let names = (0..<count).map { "old\($0).brep" }
        for name in names {
            try #require(
                FileManager.default.createFile(
                    atPath: scene.dir.appendingPathComponent(name).path, contents: Data()))
        }
        try Data("PREVIOUS".utf8).write(to: scene.dir.appendingPathComponent("output.step"))
        try scene.store.write(
            ScriptManifest(
                description: "many",
                bodies: names.map { BodyDescriptor(id: $0, file: $0) }
                    + [BodyDescriptor(id: "step", file: "output.step", format: "step")]))

        let found = Found()
        let lockPath = scene.store.lockPath
        let directory = scene.dir
        // Called under the lock, before the manifest is written: the other writer starts its wait
        // for the lock here, and gets it the moment the call lets go.
        let observer: ManifestWriteObserver = { _, _ in
            Thread.detachNewThread {
                let descriptor = open(lockPath, O_RDWR)
                defer { close(descriptor) }
                guard descriptor >= 0, flock(descriptor, LOCK_EX) == 0 else { return }
                let present = names.filter {
                    FileManager.default.fileExists(
                        atPath: directory.appendingPathComponent($0).path)
                }.count
                let artefact = try? String(
                    contentsOf: directory.appendingPathComponent("output.step"), encoding: .utf8)
                let copies =
                    ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
                    .filter { $0.hasSuffix(".partial") }.count
                found.set((present, artefact, copies))
                flock(descriptor, LOCK_UN)
            }
            usleep(200_000)
        }
        let result = await OCCTMCPContext.$manifestWriteObserver.withValue(observer) {
            await run(scene) { stage in
                try emit(["new"], to: stage)  // an unlisted output.step as well
                return 0
            }
        }

        try #require(!result.isError, "\(result.text)")
        let deadline = Date().addingTimeInterval(30)
        while found.found == nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let seen = try #require(found.found, "the other writer never got the lock")
        #expect(seen.previous == 0, "a writer got the lock while \(seen.previous) files stayed")
        #expect(seen.artefact == "ISO-10303-21;", "the artefact was replaced after the lock")
        #expect(seen.copies == 0, "a copy of an artefact was still waiting beside its place")
    }

    @Test("an artefact copy that is left over from a failed promotion does not stay in the scene")
    func failedPromotionLeavesNoCopies() async throws {
        struct Veto: Error {}
        let scene = try makeScene(bodies: ["old"])
        defer { cleanUp(scene) }
        let veto: ManifestWriteObserver = { _, _ in throw Veto() }
        let result = await OCCTMCPContext.$manifestWriteObserver.withValue(veto) {
            await run(scene) { stage in
                try emit(["new"], to: stage)
                return 0
            }
        }
        #expect(result.isError, "\(result.text)")
        #expect(scene.files.filter { $0.hasSuffix(".partial") }.isEmpty, "\(scene.files)")
        #expect(!scene.files.contains("output.step"))
    }

    @Test("an existing manifest that cannot be parsed is not overwritten, and the run says so")
    func unparseableSceneManifest() async throws {
        let scene = try makeScene(bodies: ["old"])
        defer { cleanUp(scene) }
        try Data("{not json".utf8).write(to: URL(fileURLWithPath: scene.store.path))
        let before = (files: scene.files, manifest: scene.manifestBytes)
        let result = await run(scene) { stage in
            try emit(["new"], to: stage)
            return 0
        }
        #expect(result.isError)
        #expect(result.text.contains("could not be parsed"), "\(result.text)")
        #expect(scene.manifestBytes == before.manifest, "the unparseable manifest was replaced")
        #expect(scene.files == before.files, "a promoted copy was left behind: \(scene.files)")
    }

    @Test("a re-run's bodies are fileChanged to compare_versions: each run writes new file names")
    func rerunReportsFileChanged() async throws {
        let scene = try makeScene(bodies: ["part"])
        defer { cleanUp(scene) }
        let history = SceneHistory()
        let result = await run(scene, sceneHistory: history) { stage in
            try emit(["part"], to: stage)
            return 0
        }
        #expect(!result.isError, "\(result.text)")
        let prior = try #require(await history.snapshot(since: 1))
        let diff = SceneTools.diffManifests(
            prev: prior, curr: try manifest(scene), since: 1, available: 1)
        #expect(diff.fileChanged == ["part"])
        #expect(diff.unchanged.isEmpty)
    }

    @Test("the whole path: a stand-in toolchain's run writes the stage, and it is promoted")
    func workspaceRunnerPromotesWhatTheChildWrote() async throws {
        let scene = try makeScene(bodies: ["old"])
        defer { cleanUp(scene) }
        // What the child will write, prepared where the stand-in toolchain can copy it from.
        let template = scene.root.appendingPathComponent("template")
        try FileManager.default.createDirectory(at: template, withIntermediateDirectories: true)
        try emit(["from-the-child"], to: template)
        let workspace = scene.root.appendingPathComponent("workspace")
        let fake = try fakeSwift(
            in: scene.root,
            program: "cp \"\(template.path)\"/* \"$OCCTSWIFT_OUTPUT_DIR\"/\necho \"child ran\"")

        let result = await ExecuteScriptTool.executeStaged(
            code: "// the script", description: nil, history: ScriptHistoryStore(),
            store: scene.store, sceneHistory: SceneHistory(), promoter: nil,
            runner: ExecuteScriptTool.workspaceRunner(swift: fake.path, workspace: workspace))

        #expect(!result.isError, "\(result.text)")
        #expect(try manifest(scene).bodies.map(\.id) == ["from-the-child"])
        let main = workspace.appendingPathComponent("Sources/Script/main.swift")
        #expect(try String(contentsOf: main, encoding: .utf8) == "// the script")
        let package = workspace.appendingPathComponent("Package.swift")
        #expect(FileManager.default.fileExists(atPath: package.path))
    }

    @Test("a script that exits non-zero fails and leaves the scene as it was")
    func nonZeroExit() async throws {
        try await requireSceneUntouched(expecting: "The scene was left as it was.", isError: true) {
            stage in
            // It got as far as writing a manifest.
            try emit(["half"], to: stage)
            return 1
        }
    }

    @Test("a failure marker fails a run that exited zero, and its message reaches the agent")
    func failureMarker() async throws {
        try await requireSceneUntouched(
            expecting: "Reason: the profile did not close", isError: true
        ) {
            stage in
            try emit(["new"], to: stage)
            try ManifestIO.writeFailureMarker(message: "the profile did not close", in: stage)
            return 0
        }
    }

    @Test("a run that writes no manifest changes nothing and says why")
    func noManifest() async throws {
        try await requireSceneUntouched(expecting: "never called ctx.emit()", isError: false) { _ in
            0
        }
    }

    @Test("a manifest that cannot be read fails the run")
    func unreadableManifest() async throws {
        try await requireSceneUntouched(expecting: "could not be read", isError: true) { stage in
            try Data("{ not json".utf8).write(to: stage.appendingPathComponent("manifest.json"))
            return 0
        }
    }

    @Test("a manifest that lists a file the run did not write fails the run")
    func missingBodyFile() async throws {
        try await requireSceneUntouched(expecting: "which the run did not write", isError: true) {
            stage in
            try emit(["new"], to: stage)
            try ManifestIO.write(
                ScriptManifest(
                    description: "x", bodies: [BodyDescriptor(id: "ghost", file: "body-9.brep")]),
                to: stage.appendingPathComponent("manifest.json"))
            return 0
        }
    }

    @Test("a manifest naming a file outside its stage is refused, and nothing escapes")
    func escapingNamesAreRefused() async throws {
        for bad in [
            "../escape.brep", "sub/body.brep", ".hidden.brep", "manifest.json", "/etc/passwd",
        ] {
            try await requireSceneUntouched(expecting: "plain file name", isError: true) { stage in
                try emit(["new"], to: stage)
                try ManifestIO.write(
                    ScriptManifest(
                        description: "x", bodies: [BodyDescriptor(id: "bad", file: bad)]),
                    to: stage.appendingPathComponent("manifest.json"))
                return 0
            }
        }
    }

    @Test("a manifest write that is vetoed leaves the scene as it was and no copy behind")
    func vetoedManifestWrite() async throws {
        struct Veto: Error {}
        let scene = try makeScene(bodies: ["old"])
        defer { cleanUp(scene) }
        let before = (files: scene.files, manifest: scene.manifestBytes)
        let history = SceneHistory()
        let veto: ManifestWriteObserver = { _, _ in throw Veto() }
        let result = await OCCTMCPContext.$manifestWriteObserver.withValue(veto) {
            await run(scene, sceneHistory: history) { stage in
                try emit(["new"], to: stage, step: false)
                return 0
            }
        }
        #expect(result.isError, "\(result.text)")
        #expect(await history.count() == 0, "a vetoed write is not a version of the scene")
        #expect(scene.files == before.files, "a promoted copy was left behind: \(scene.files)")
        #expect(scene.manifestBytes == before.manifest)
    }

    // ── a host that promotes ────────────────────────────────────────────

    @Test(
        "a host's promoter gets the stage and the scene directory, and the scene is its to change")
    func hostPromotes() async throws {
        let scene = try makeScene(bodies: ["old"])
        defer { cleanUp(scene) }
        let calls = StageLog()
        let history = SceneHistory()
        let before = (files: scene.files, manifest: scene.manifestBytes)
        let promoter: ScriptStagePromoter = { stage, sceneDirectory in
            // The stage is still there, with what the script wrote.
            let listed = try String(
                contentsOf: stage.appendingPathComponent("manifest.json"), encoding: .utf8)
            calls.record(stage, sceneDirectory: sceneDirectory, manifest: listed)
        }
        let result = await run(scene, promoter: promoter, sceneHistory: history) { stage in
            try emit(["from-the-script"], to: stage)
            return 0
        }
        #expect(!result.isError, "\(result.text)")
        #expect(await history.count() == 1, "the scene the host replaced is recorded")
        let replaced = try #require(await history.snapshot(since: 1))
        #expect(replaced.bodies.map(\.id) == ["old"])
        #expect(calls.count == 1)
        #expect(calls.sceneDirectory == scene.dir.path)
        #expect(calls.manifest?.contains("from-the-script") == true)
        // OCCTMCP did not promote: the scene is as the (here, doing-nothing) host left it.
        #expect(scene.files == before.files && scene.manifestBytes == before.manifest)
        let stage = try #require(calls.stage)
        #expect(!FileManager.default.fileExists(atPath: stage.path), "the stage outlived the call")
    }

    @Test("a host's promoter is not asked about a run that failed")
    func hostIsNotAskedAboutAFailedRun() async throws {
        let scene = try makeScene(bodies: ["old"])
        defer { cleanUp(scene) }
        let calls = StageLog()
        let promoter: ScriptStagePromoter = { stage, directory in
            calls.record(stage, sceneDirectory: directory, manifest: nil)
        }
        let result = await run(scene, promoter: promoter) { stage in
            try emit(["x"], to: stage)
            return 2
        }
        #expect(result.isError)
        #expect(calls.count == 0)
    }

    @Test("a promoter that throws is reported, and the stage is still removed")
    func failingPromoter() async throws {
        struct Refused: Error, CustomStringConvertible {
            var description: String { "inbox is full" }
        }
        let scene = try makeScene(bodies: ["old"])
        defer { cleanUp(scene) }
        let seen = StageLog()
        let history = SceneHistory()
        let promoter: ScriptStagePromoter = { _, _ in throw Refused() }
        let result = await run(scene, promoter: promoter, sceneHistory: history) { stage in
            seen.record(stage)
            try emit(["x"], to: stage)
            return 0
        }
        #expect(result.isError)
        #expect(await history.count() == 0, "a promotion that threw is not a version of the scene")
        #expect(
            result.text.contains("promoting its output into the scene failed: inbox is full"),
            "\(result.text)")
        let stage = try #require(seen.stage)
        #expect(!FileManager.default.fileExists(atPath: stage.path))
    }

    /// Calls a host tool that runs the promoter its call can see, on a server built with `promoter`.
    ///
    /// A host tool runs inside the scope `makeOCCTMCPServer` opens for `execute_script`, so it sees
    /// what `execute_script` would use, without compiling a script. Returns the tool's reply.
    private func probePromoter(through promoter: ScriptStagePromoter?) async throws -> String {
        let probe = ExtraTool(
            tool: Tool(
                name: "probe_promoter", description: "runs the promoter this call can see",
                inputSchema: .object(["type": .string("object")])),
            handler: { _ in
                var reply = "none"
                if let seen = OCCTMCPContext.scriptStagePromoter {
                    try await seen(URL(fileURLWithPath: "/probe-stage"), "/probe-scene")
                    reply = "ran"
                }
                return .init(content: [.text(text: reply, annotations: nil, _meta: nil)])
            })
        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()
        let server = await makeOCCTMCPServer(extraTools: [probe], scriptStagePromoter: promoter)
        try await server.start(transport: serverTransport)
        let client = Client(name: "test", version: "1")
        _ = try await client.connect(transport: clientTransport)
        let (content, isError) = try await client.callTool(name: "probe_promoter", arguments: [:])
        #expect(isError != true)
        guard case .text(let text, _, _) = content.first else { return "no text" }
        return text
    }

    @Test("the promoter given to makeOCCTMCPServer is the one a call sees, and none means none")
    func promoterThroughTheServer() async throws {
        let log = StageLog()
        let promoter: ScriptStagePromoter = { stage, sceneDirectory in
            log.record(stage, sceneDirectory: sceneDirectory)
        }
        let withOne = try await probePromoter(through: promoter)
        #expect(withOne == "ran")
        #expect(log.count == 1, "the promoter handed to the factory is the one that ran")
        #expect(log.stage?.path == "/probe-stage")
        #expect(log.sceneDirectory == "/probe-scene")
        let without = try await probePromoter(through: nil)
        #expect(without == "none", "a server built without one installs none")
        #expect(log.count == 1)
    }
}

/// Whether `version` is at least `floor`, by semver.
///
/// "1.7.1" is above "1.7.1-beta.4", which is above "1.7.1-beta.3"; `String.compare(.numeric)`
/// orders a release below its own betas.
private func atLeast(_ version: String, _ floor: String) -> Bool {
    func parts(_ text: String) -> (core: [Int], pre: [String]?) {
        let halves = text.split(separator: "-", maxSplits: 1).map(String.init)
        let core = halves[0].split(separator: ".").map { Int($0) ?? 0 }
        return (core, halves.count > 1 ? halves[1].split(separator: ".").map(String.init) : nil)
    }
    let have = parts(version)
    let want = parts(floor)
    if have.core != want.core { return !have.core.lexicographicallyPrecedes(want.core) }
    switch (have.pre, want.pre) {
    case (nil, _): return true
    case (_?, nil): return false
    case (let lhs?, let rhs?):
        for (left, right) in zip(lhs, rhs) where left != right {
            if let m = Int(left), let n = Int(right) { return m > n }
            return left > right
        }
        return lhs.count >= rhs.count
    }
}

/// What a fake script or a promoter was called with.
private final class StageLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stages: [URL] = []
    private var directories: [String] = []
    private var manifests: [String] = []

    func record(_ stage: URL, sceneDirectory: String? = nil, manifest: String? = nil) {
        lock.lock()
        defer { lock.unlock() }
        stages.append(stage)
        if let sceneDirectory { directories.append(sceneDirectory) }
        if let manifest { manifests.append(manifest) }
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return stages.count
    }
    var stage: URL? {
        lock.lock()
        defer { lock.unlock() }
        return stages.last
    }
    var sceneDirectory: String? {
        lock.lock()
        defer { lock.unlock() }
        return directories.last
    }
    var manifest: String? {
        lock.lock()
        defer { lock.unlock() }
        return manifests.last
    }
}
