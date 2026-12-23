// What boolean_op with removeInputs and the promotion of an execute_script run leave in zones.json,
// provenance.json and annotations.json (SecondMouseAU/OCCTMCP#399). The rule is held to the file the
// Node server is held to for boolean_op (tests/fixtures/removed-body-sidecars.json,
// tests/unit/removed-body-sidecars.test.mjs); the Node server runs a script in place and has no
// promotion, so the script half is this server's alone.

import Foundation
@testable import OCCTMCPCore
import OCCTSwift
import ScriptHarness
import Testing
import simd

@Suite("boolean_op and a script's promotion drop what the bodies they remove leave", .serialized)
struct BooleanAndScriptSidecarTests {

    /// The records a sidecar still holds, as the rule's `kept` lists them.
    struct Kept: Equatable, CustomStringConvertible {
        var provenance: [String]?
        var zones: [String]
        var dimensions: [String]
        var primitives: [String]

        var description: String {
            "provenance \(provenance.map { "\($0)" } ?? "deleted"), zones \(zones), "
                + "dimensions \(dimensions), primitives \(primitives)"
        }

        /// The rule's `kept` entry, with each list sorted.
        init(rule entry: [String: Any]) {
            let lists = { (key: String) -> [String]? in
                (entry[key] as? [String])?.sorted()
            }
            provenance = lists("provenance")
            zones = lists("zones") ?? []
            dimensions = lists("dimensions") ?? []
            primitives = lists("primitives") ?? []
        }

        /// What the sidecars of `directory` hold, but for the one that `unreadable` names, which
        /// is left out: it holds nothing that can be listed.
        init(reading directory: String, unreadable: RemovedBodySidecar? = nil) throws {
            func document(_ sidecar: RemovedBodySidecar) throws -> [String: Any]? {
                let path = "\(directory)/\(sidecar.rawValue).json"
                guard sidecar != unreadable, FileManager.default.fileExists(atPath: path) else {
                    return nil
                }
                return try JSONSerialization.jsonObject(
                    with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String: Any]
            }
            provenance = try document(.provenance).map { $0.keys.sorted() }
            zones = try (document(.zones)?["zones"] as? [[String: Any]] ?? [])
                .compactMap { $0["zoneId"] as? String }.sorted()
            let annotations = try document(.annotations)
            dimensions = (annotations?["dimensions"] as? [[String: Any]] ?? [])
                .compactMap { $0["id"] as? String }.sorted()
            primitives = (annotations?["primitives"] as? [[String: Any]] ?? [])
                .compactMap { $0["id"] as? String }.sorted()
        }

        /// `self`, with what `sidecar` holds taken from `other`: for comparing the sidecars that
        /// could be read.
        func with(_ sidecar: RemovedBodySidecar, from other: Kept) -> Kept {
            var copy = self
            switch sidecar {
            case .provenance: copy.provenance = other.provenance
            case .zones: copy.zones = other.zones
            case .annotations:
                copy.dimensions = other.dimensions
                copy.primitives = other.primitives
            }
            return copy
        }
    }

    /// The rule's entries of `key`, each with its `what`.
    static func cases(_ key: String) -> [[String: Any]] {
        ((try? RemovedBodySidecarTests.rule())?[key] as? [[String: Any]]) ?? []
    }

    @Test("the rule lists the cases")
    func theCasesAreThere() {
        #expect(Self.cases("removingInputs").count == 3)
        #expect(Self.cases("replacing").count == 2)
    }

    // MARK: - boolean_op

    /// A scene of the rule's bodies as boxes (alpha and beta overlap, gamma is apart), with the rule's
    /// `before` sidecars.
    private func scene() throws -> RemovedBodySidecarTests.Fixture {
        let box = try #require(Shape.box(width: 10, height: 10, depth: 10))
        let shapes: [(id: String, shape: Shape)] = [
            ("alpha", box),
            ("beta", try #require(box.translated(by: SIMD3(5, 0, 0)))),
            ("gamma", try #require(box.translated(by: SIMD3(100, 0, 0)))),
        ]
        let dir = try TopologyToolHarness.makeScene(shapes)
        let fixture = RemovedBodySidecarTests.Fixture(
            store: ManifestStore(path: dir.appendingPathComponent("manifest.json").path))
        let rule = try RemovedBodySidecarTests.rule()
        for sidecar in RemovedBodySidecar.allCases {
            let before = try #require(
                try RemovedBodySidecarTests.expected("before", sidecar, in: rule))
            try JSONSerialization.data(withJSONObject: before)
                .write(to: URL(fileURLWithPath: fixture.path(sidecar)))
        }
        return fixture
    }

    private func union(
        _ fixture: RemovedBodySidecarTests.Fixture, into outputBodyId: String?,
        removeInputs: Bool
    ) async -> ToolText {
        await ConstructionTools.booleanOp(
            op: .union, aBodyId: "alpha", bBodyId: "beta", outputBodyId: outputBodyId,
            removeInputs: removeInputs, store: fixture.store, history: SceneHistory(),
            zones: ZoneRegistry())
    }

    @Test(
        "boolean_op with removeInputs drops what the removed inputs left, and not what the result's id keeps",
        arguments: cases("removingInputs").indices)
    func removedInputsLeaveNothing(index: Int) async throws {
        let entry = Self.cases("removingInputs")[index]
        let outputBodyId = try #require(entry["outputBodyId"] as? String)
        let kept = Kept(rule: try #require(entry["kept"] as? [String: Any]))
        let fixture = try scene()
        defer { fixture.remove() }

        let result = await union(fixture, into: outputBodyId, removeInputs: true)

        #expect(!result.isError, "\(result.text)")
        #expect(result.text.contains("; inputs removed."), "\(result.text)")
        #expect(!result.text.contains("Warning"), "\(result.text)")
        #expect(
            try fixture.store.requireScene().bodies.compactMap(\.id) == ["gamma", outputBodyId])
        #expect(try Kept(reading: fixture.directory) == kept, "\(entry["what"] ?? "")")
    }

    @Test(
        "boolean_op leaves every record when the inputs stay",
        arguments: [false, true])
    func keptInputsLeaveEverything(namingTheResult: Bool) async throws {
        let fixture = try scene()
        defer { fixture.remove() }
        let before = try RemovedBodySidecar.allCases.map {
            try Data(contentsOf: URL(fileURLWithPath: fixture.path($0)))
        }

        let result = await union(
            fixture, into: namingTheResult ? "delta" : nil, removeInputs: false)

        #expect(!result.isError, "\(result.text)")
        let ids = try fixture.store.requireScene().bodies.compactMap(\.id)
        #expect(ids == ["alpha", "beta", "gamma", namingTheResult ? "delta" : "union-alpha-beta"])
        #expect(
            try RemovedBodySidecar.allCases.map {
                try Data(contentsOf: URL(fileURLWithPath: fixture.path($0)))
            } == before, "a sidecar was rewritten")
    }

    @Test("boolean_op that fails leaves every record, whether it fails before or at the write")
    func failedCallsLeaveEverything() async throws {
        let fixture = try scene()
        defer {
            try? FileManager.default.setAttributes(
                [.immutable: false], ofItemAtPath: fixture.store.path)
            fixture.remove()
        }
        let before = try RemovedBodySidecar.allCases.map {
            try Data(contentsOf: URL(fileURLWithPath: fixture.path($0)))
        }
        func unchanged(_ what: String) throws {
            #expect(
                try RemovedBodySidecar.allCases.map {
                    try Data(contentsOf: URL(fileURLWithPath: fixture.path($0)))
                } == before, "\(what) rewrote a sidecar")
            #expect(
                try fixture.store.requireScene().bodies.compactMap(\.id) == [
                    "alpha", "beta", "gamma",
                ])
        }

        // An input that is not in the scene.
        let missing = await ConstructionTools.booleanOp(
            op: .union, aBodyId: "alpha", bBodyId: "nobody", outputBodyId: "delta",
            removeInputs: true, store: fixture.store, history: SceneHistory(),
            zones: ZoneRegistry())
        #expect(missing.isError, "\(missing.text)")
        try unchanged("a missing input")

        // A result id that is taken by a body that stays.
        let taken = await union(fixture, into: "gamma", removeInputs: true)
        #expect(taken.isError, "\(taken.text)")
        try unchanged("a taken id")

        // The manifest stays readable, but the atomic replace of it fails.
        try FileManager.default.setAttributes(
            [.immutable: true], ofItemAtPath: fixture.store.path)
        let unwritten = await union(fixture, into: "delta", removeInputs: true)
        #expect(unwritten.isError, "\(unwritten.text)")
        try FileManager.default.setAttributes(
            [.immutable: false], ofItemAtPath: fixture.store.path)
        try unchanged("a manifest that could not be written")
        let breps = try FileManager.default.contentsOfDirectory(atPath: fixture.directory)
            .filter { $0.hasSuffix(".brep") }
        #expect(breps.sorted() == ["alpha.brep", "beta.brep", "gamma.brep"], "\(breps)")
    }

    @Test(
        "boolean_op leaves a sidecar that cannot be read as it is and names it, and cleans the other two",
        arguments: RemovedBodySidecar.allCases)
    func unreadableSidecarIsLeftAlone(sidecar: RemovedBodySidecar) async throws {
        let entry = Self.cases("removingInputs")[0]
        let kept = Kept(rule: try #require(entry["kept"] as? [String: Any]))
        let fixture = try scene()
        defer { fixture.remove() }
        try Data("{ half".utf8).write(to: URL(fileURLWithPath: fixture.path(sidecar)))

        let result = await union(fixture, into: "delta", removeInputs: true)

        #expect(!result.isError, "\(result.text)")
        #expect(
            try fixture.store.requireScene().bodies.compactMap(\.id) == ["gamma", "delta"],
            "the inputs are removed all the same")
        #expect(
            result.text.contains("; inputs removed. Warning: failed to update \(sidecar).json: "),
            "\(result.text)")
        #expect(
            try RemovedBodySidecarTests.refuses(result.text, sidecar, at: fixture.path(sidecar)),
            "\(result.text)")
        #expect(
            try Data(contentsOf: URL(fileURLWithPath: fixture.path(sidecar)))
                == Data("{ half".utf8),
            "the file changed")
        // The other two are as the rule says.
        let now = try Kept(reading: fixture.directory, unreadable: sidecar)
        #expect(now.with(sidecar, from: kept) == kept, "\(now)")
    }

    @Test("boolean_op makes no sidecar and no lock file where there is none")
    func noSidecarsMade() async throws {
        let fixture = try scene()
        defer { fixture.remove() }
        for sidecar in RemovedBodySidecar.allCases {
            try FileManager.default.removeItem(atPath: fixture.path(sidecar))
        }

        let result = await union(fixture, into: "delta", removeInputs: true)

        #expect(!result.isError, "\(result.text)")
        #expect(!result.text.contains("Warning"), "\(result.text)")
        let made = try FileManager.default.contentsOfDirectory(atPath: fixture.directory)
            .filter {
                $0.contains("zones.") || $0.contains("provenance.") || $0.contains("annotations.")
            }
        #expect(made.isEmpty, "\(made)")
    }

    @Test(
        "boolean_op waits for the sidecar's lock, and changes the file as it is then",
        arguments: RemovedBodySidecar.allCases)
    func waitsForTheLock(sidecar: RemovedBodySidecar) async throws {
        let fixture = try scene()
        defer { fixture.remove() }
        let before = try Data(contentsOf: URL(fileURLWithPath: fixture.path(sidecar)))

        let call = try await SidecarLockTests().holdingLock(fixture.lock(sidecar)) {
            // Its wait for the lock blocks a thread, so it gets one of its own.
            let call = Task(executorPreference: SingleThreadExecutor()) {
                await ConstructionTools.booleanOp(
                    op: .union, aBodyId: "alpha", bBodyId: "beta", outputBodyId: "delta",
                    removeInputs: true, store: fixture.store, history: SceneHistory(),
                    zones: ZoneRegistry())
            }
            try await Task.sleep(for: .milliseconds(500))
            #expect(
                try Data(contentsOf: URL(fileURLWithPath: fixture.path(sidecar))) == before,
                "changed while the lock was held")
            return call
        }

        let result = await call.value
        #expect(!result.isError && !result.text.contains("Warning"), "\(result.text)")
        let kept = Kept(
            rule: try #require(Self.cases("removingInputs")[0]["kept"] as? [String: Any]))
        #expect(try Kept(reading: fixture.directory) == kept)
    }

    // MARK: - The promotion of a script's run

    /// A scene of the rule's bodies, in the way `ExecuteScriptStageTests` makes one, with the rule's
    /// `before` sidecars (written over the stub it leaves).
    private func promotedScene(_ stage: ExecuteScriptStageTests) throws
        -> ExecuteScriptStageTests.Scene
    {
        let scene = try stage.makeScene(bodies: ["alpha", "beta", "gamma"])
        let rule = try RemovedBodySidecarTests.rule()
        for sidecar in RemovedBodySidecar.allCases {
            let before = try #require(
                try RemovedBodySidecarTests.expected("before", sidecar, in: rule))
            try JSONSerialization.data(withJSONObject: before)
                .write(to: scene.dir.appendingPathComponent("\(sidecar.rawValue).json"))
        }
        return scene
    }

    @Test("provenance.json goes whole when the new scene has the same bodies, and the rest stays")
    func sameBodiesLoseTheirProvenance() async throws {
        let stage = ExecuteScriptStageTests()
        let scene = try promotedScene(stage)
        defer { stage.cleanUp(scene) }
        let before = try Kept(reading: scene.dir.path)

        let result = await stage.run(scene) { dir in
            try stage.emit(["alpha", "beta", "gamma"], to: dir)
            return 0
        }

        #expect(!result.isError, "\(result.text)")
        // The records under beta and gamma are of bodies the script has made again.
        var kept = before
        kept.provenance = nil
        #expect(try Kept(reading: scene.dir.path) == kept)
    }

    @Test("a body another call adds after the swap keeps its records, provenance included")
    func bodyAddedAfterTheSwapKeepsItsRecords() async throws {
        let stage = ExecuteScriptStageTests()
        let scene = try promotedScene(stage)
        defer { stage.cleanUp(scene) }
        let store = ManifestStore(path: scene.dir.appendingPathComponent("manifest.json").path)
        let lock = scene.dir.appendingPathComponent("provenance.lock").path

        let call = try await SidecarLockTests().holdingLock(lock) {
            // Its wait for the lock blocks a thread, so it gets one of its own.
            let call = Task(executorPreference: SingleThreadExecutor()) {
                await stage.run(scene) { dir in
                    try stage.emit(["delta"], to: dir)
                    return 0
                }
            }
            // The swap is made, and the promotion waits for provenance.lock.
            for _ in 0..<1000 {
                if (try? store.read())?.bodies.compactMap(\.id) == ["delta"] { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            let promoted = try store.requireScene()
            #expect(promoted.bodies.compactMap(\.id) == ["delta"])
            // Another call adds a body under an id the old scene had.
            try store.write(
                promoted.replacing(
                    bodies: promoted.bodies + [BodyDescriptor(id: "gamma", file: "late.brep")]))
            return call
        }

        let result = await call.value
        #expect(!result.isError, "\(result.text)")
        let kept = Kept(rule: [
            "provenance": ["gamma"], "zones": ["zone:gamma#0"], "dimensions": ["dim_gamma"],
            "primitives": ["wp_sketch", "pts"],
        ])
        #expect(try Kept(reading: scene.dir.path) == kept)
    }

    @Test(
        "a script's promotion deletes provenance.json and drops what the bodies the new scene lacks left",
        arguments: cases("replacing").indices)
    func promotionDropsWhatTheGoneBodiesLeft(index: Int) async throws {
        let entry = Self.cases("replacing")[index]
        let newBodies = try #require(entry["newBodies"] as? [String])
        let kept = Kept(rule: try #require(entry["kept"] as? [String: Any]))
        let stage = ExecuteScriptStageTests()
        let scene = try promotedScene(stage)
        defer { stage.cleanUp(scene) }

        let result = await stage.run(scene) { dir in
            try stage.emit(newBodies, to: dir)
            return 0
        }

        #expect(!result.isError, "\(result.text)")
        #expect(!result.text.contains("Warning"), "\(result.text)")
        #expect(!result.text.contains("Failed to"), "\(result.text)")
        #expect(try stage.manifest(scene).bodies.compactMap(\.id) == newBodies)
        #expect(try Kept(reading: scene.dir.path) == kept, "\(entry["what"] ?? "")")
    }

    @Test("a script's run that fails or writes no manifest leaves every record")
    func failedRunsLeaveEverything() async throws {
        let stage = ExecuteScriptStageTests()
        let scene = try promotedScene(stage)
        defer { stage.cleanUp(scene) }
        let before = try Kept(reading: scene.dir.path)

        let failed = await stage.run(scene) { dir in
            try stage.emit(["delta"], to: dir)
            return 1
        }
        #expect(failed.isError)
        #expect(try Kept(reading: scene.dir.path) == before, "a failed run changed the sidecars")

        let silent = await stage.run(scene) { _ in 0 }
        #expect(!silent.isError, "\(silent.text)")
        #expect(try Kept(reading: scene.dir.path) == before, "a run with no manifest changed them")
    }

    @Test(
        "a script's promotion leaves a sidecar that cannot be read as it is, says so, and cleans the rest",
        arguments: [RemovedBodySidecar.zones, .annotations])
    func unreadableSidecarSurvivesThePromotion(sidecar: RemovedBodySidecar) async throws {
        let entry = Self.cases("replacing")[0]
        let kept = Kept(rule: try #require(entry["kept"] as? [String: Any]))
        let stage = ExecuteScriptStageTests()
        let scene = try promotedScene(stage)
        defer { stage.cleanUp(scene) }
        let file = scene.dir.appendingPathComponent("\(sidecar.rawValue).json")
        try Data("{ half".utf8).write(to: file)

        let result = await stage.run(scene) { dir in
            try stage.emit(["alpha", "delta"], to: dir)
            return 0
        }

        #expect(!result.isError, "\(result.text)")
        // Listed under "Warnings:", worded as the provenance warning is.
        #expect(
            result.text.contains("Warnings:\n")
                && result.text.contains("\nFailed to update \(sidecar).json: "),
            "\(result.text)")
        #expect(!result.text.contains("Warning: failed"), "\(result.text)")
        #expect(
            try RemovedBodySidecarTests.refuses(
                result.text, sidecar, at: file.path), "\(result.text)")
        #expect(try Data(contentsOf: file) == Data("{ half".utf8), "the unreadable file changed")
        let now = try Kept(reading: scene.dir.path, unreadable: sidecar)
        #expect(now.with(sidecar, from: kept) == kept, "\(now)")
    }

    @Test("a script's promotion makes no sidecar and no lock file where there is none")
    func promotionMakesNoSidecars() async throws {
        let stage = ExecuteScriptStageTests()
        let scene = try stage.makeScene(bodies: ["old"])
        defer { stage.cleanUp(scene) }
        try? FileManager.default.removeItem(
            at: scene.dir.appendingPathComponent("annotations.json"))

        let result = await stage.run(scene) { dir in
            try stage.emit(["new"], to: dir)
            return 0
        }

        #expect(!result.isError, "\(result.text)")
        let made = scene.files.filter {
            $0.hasPrefix("zones.") || $0.hasPrefix("provenance.") || $0.hasPrefix("annotations.")
        }
        #expect(made.isEmpty, "\(made)")
    }
}
