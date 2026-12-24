// What the sidecar cleanup leaves of a body that holds a freed id again by the time it runs
// (SecondMouseAU/OCCTMCP#404). The manifest's lock is let go before a sidecar's is taken, so another
// call can add a body under the id in between, with records of its own. The cleanup reads the
// manifest again under each sidecar's lock and leaves the records of an id the scene holds by then.
// The rule is held to the file the Node server is held to (tests/fixtures/removed-body-sidecars.json
// `held` and `renaming.notStillRenamed`, tests/unit/removed-body-sidecars.test.mjs).

import Foundation
@testable import OCCTMCPCore
import ScriptHarness
import Testing

@Suite("the sidecar cleanup leaves the records of a body that holds the id again", .serialized)
struct HeldIdSidecarTests {
    typealias Kept = BooleanAndScriptSidecarTests.Kept
    typealias Fixture = RemovedBodySidecarTests.Fixture

    static func notStillRenamed() -> [[String: Any]] {
        ((try? RenamedBodySidecarTests.renaming())?["notStillRenamed"] as? [[String: Any]]) ?? []
    }

    static func stillMoved() -> [[String: Any]] {
        ((try? RenamedBodySidecarTests.renaming())?["stillMoved"] as? [[String: Any]]) ?? []
    }

    /// Makes the scene hold the bodies `ids`, as another call left it before the cleanup ran.
    func setScene(_ fixture: Fixture, _ ids: [String]) throws {
        try fixture.store.write(
            ScriptManifest(
                version: 1, timestamp: Date(), description: "held ids",
                bodies: ids.map { BodyDescriptor(id: $0, file: "\($0).brep") }))
    }

    func bytes(_ fixture: Fixture) throws -> [Data] {
        try RemovedBodySidecar.allCases.map {
            try Data(contentsOf: URL(fileURLWithPath: fixture.path($0)))
        }
    }

    func json(_ fixture: Fixture, _ sidecar: RemovedBodySidecar) throws -> Any {
        try JSONSerialization.jsonObject(
            with: Data(contentsOf: URL(fileURLWithPath: fixture.path(sidecar))))
    }

    func drop(_ ids: [String]?, _ fixture: Fixture) async -> String {
        await SceneSidecars.dropRecords(
            of: ids, outputDir: fixture.directory, zones: ZoneRegistry(),
            provenance: ProvenanceStore())
    }

    func rename(_ fixture: Fixture) async -> String {
        await SceneSidecars.renameRecords(
            from: "beta", to: "delta", outputDir: fixture.directory, zones: ZoneRegistry(),
            provenance: ProvenanceStore())
    }

    // MARK: - The shared rule

    @Test("the rule has cases")
    func theCasesAreThere() {
        #expect(BooleanAndScriptSidecarTests.cases("held").count == 5)
        #expect(Self.notStillRenamed().count == 2)
        #expect(Self.stillMoved().count == 2)
    }

    @Test(
        "a drop leaves what the rule says for the scene there is by then",
        arguments: BooleanAndScriptSidecarTests.cases("held").indices)
    func heldIdsAreSpared(index: Int) async throws {
        let entry = BooleanAndScriptSidecarTests.cases("held")[index]
        let fixture = try RemovedBodySidecarTests.scene()
        defer { fixture.remove() }
        try setScene(fixture, try #require(entry["scene"] as? [String]))

        let warning = await drop(entry["dropping"] as? [String], fixture)

        #expect(warning.isEmpty, "\(warning)")
        let kept = Kept(rule: try #require(entry["kept"] as? [String: Any]))
        #expect(try Kept(reading: fixture.directory) == kept, "\(entry["what"] ?? "")")
    }

    @Test("nothing is written when every body to drop is held again")
    func nothingWrittenForHeldIds() async throws {
        let fixture = try RemovedBodySidecarTests.scene()
        defer { fixture.remove() }
        let before = try bytes(fixture)

        let warning = await drop(["beta"], fixture)

        #expect(warning.isEmpty, "\(warning)")
        #expect(try bytes(fixture) == before)
    }

    @Test("another spelling of an id the scene holds is that body (SecondMouseAU/OCCTMCP#392)")
    func canonicalSpelling() async throws {
        let fixture = try RemovedBodySidecarTests.scene()
        defer { fixture.remove() }
        try setScene(fixture, ["alpha", "b\u{00E9}ta"])
        let store = ProvenanceStore()
        try await store.upsert(
            bodyId: "be\u{0301}ta",
            record: ProvenanceRecord(
                sourceBodyId: "alpha", transform: .translate(offset: SIMD3(1, 0, 0))),
            outputDir: fixture.directory)

        _ = await drop(["be\u{0301}ta", "beta"], fixture)

        let records = try await store.load(outputDir: fixture.directory)
        #expect(records.keys.sorted() == ["alpha-mirror", "be\u{0301}ta", "gamma"])
    }

    @Test(
        "no manifest, or one that cannot be read, is a scene with no body",
        arguments: [nil, "{ half", "[]", "{\"bodies\":7}"] as [String?])
    func noSceneHoldsNoId(manifest: String?) async throws {
        let rule = try RemovedBodySidecarTests.rule()
        let fixture = try RemovedBodySidecarTests.scene()
        defer { fixture.remove() }
        try FileManager.default.removeItem(atPath: fixture.store.path)
        if let manifest {
            try Data(manifest.utf8).write(to: URL(fileURLWithPath: fixture.store.path))
        }

        let warning = await drop(["beta"], fixture)

        #expect(warning.isEmpty, "\(warning)")
        for sidecar in RemovedBodySidecar.allCases {
            let want = try #require(
                try RemovedBodySidecarTests.expected("afterRemovingBeta", sidecar, in: rule))
            #expect((try json(fixture, sidecar) as AnyObject).isEqual(want), "\(sidecar)")
        }
    }

    // MARK: - The scene is read under the sidecar's lock

    @Test(
        "a drop reads the scene once it holds the sidecar's lock, not before",
        arguments: RemovedBodySidecar.allCases)
    func dropReadsTheSceneUnderTheLock(sidecar: RemovedBodySidecar) async throws {
        let rule = try RemovedBodySidecarTests.rule()
        let fixture = try RemovedBodySidecarTests.scene()
        defer { fixture.remove() }
        try setScene(fixture, ["alpha", "gamma"])

        let call = try await SidecarLockTests().holdingLock(fixture.lock(sidecar)) {
            // Its wait for the lock blocks a thread, so it gets one of its own.
            let call = Task(executorPreference: SingleThreadExecutor()) {
                await drop(["beta"], fixture)
            }
            try await Task.sleep(for: .milliseconds(500))
            // Another call takes the freed id while the cleanup waits.
            try setScene(fixture, ["alpha", "beta", "gamma"])
            return call
        }

        #expect(await call.value.isEmpty)
        // The files before the locked one were cleaned while the id was free; it and those after
        // were not.
        let order = RemovedBodySidecar.allCases
        let locked = try #require(order.firstIndex(of: sidecar))
        for (index, other) in order.enumerated() {
            let state = index < locked ? "afterRemovingBeta" : "before"
            let want = try #require(try RemovedBodySidecarTests.expected(state, other, in: rule))
            let got = try json(fixture, other)
            #expect((got as AnyObject).isEqual(want), "\(other) is not \(state)")
        }
    }

    // MARK: - rename_body

    @Test(
        "a rename moves nothing when the scene is no longer the one it left",
        arguments: notStillRenamed().indices)
    func renameMovesNothing(index: Int) async throws {
        let entry = Self.notStillRenamed()[index]
        let fixture = try RemovedBodySidecarTests.scene()
        defer { fixture.remove() }
        try setScene(fixture, try #require(entry["scene"] as? [String]))
        let before = try bytes(fixture)

        let warning = await rename(fixture)

        #expect(warning.isEmpty, "\(warning)")
        #expect(try bytes(fixture) == before, "\(entry["what"] ?? "")")
    }

    @Test(
        "a rename moves the records all the same when the scene has not the old id",
        arguments: stillMoved().indices)
    func renameStillMoves(index: Int) async throws {
        let entry = Self.stillMoved()[index]
        let renaming = try RenamedBodySidecarTests.renaming()
        let fixture = try RemovedBodySidecarTests.scene()
        defer { fixture.remove() }
        try setScene(fixture, try #require(entry["scene"] as? [String]))

        let warning = await rename(fixture)

        #expect(warning.isEmpty, "\(warning)")
        for sidecar in RemovedBodySidecar.allCases {
            let want = try RenamedBodySidecarTests.after(sidecar, in: renaming)
            let got = try json(fixture, sidecar)
            #expect((got as AnyObject).isEqual(want), "\(sidecar): \(entry["what"] ?? "")")
        }
    }

    @Test("a rename that moves nothing still names a file it cannot read")
    func unreadableFileIsNamed() async throws {
        let fixture = try RemovedBodySidecarTests.scene()
        defer { fixture.remove() }
        try Data("{ half".utf8).write(to: URL(fileURLWithPath: fixture.path(.zones)))

        let warning = await rename(fixture)

        #expect(warning.hasPrefix(" Warning: failed to update zones.json: "), "\(warning)")
    }

    @Test(
        "a rename reads the scene once it holds the sidecar's lock, not before",
        arguments: RemovedBodySidecar.allCases)
    func renameReadsTheSceneUnderTheLock(sidecar: RemovedBodySidecar) async throws {
        let rule = try RemovedBodySidecarTests.rule()
        let renaming = try RenamedBodySidecarTests.renaming()
        let fixture = try RemovedBodySidecarTests.scene()
        defer { fixture.remove() }
        try setScene(fixture, ["alpha", "delta", "gamma"])

        let call = try await SidecarLockTests().holdingLock(fixture.lock(sidecar)) {
            let call = Task(executorPreference: SingleThreadExecutor()) {
                await rename(fixture)
            }
            try await Task.sleep(for: .milliseconds(500))
            // Another call adds a body under the old id while the rename waits.
            try setScene(fixture, ["alpha", "delta", "gamma", "beta"])
            return call
        }

        #expect(await call.value.isEmpty)
        let order = RemovedBodySidecar.allCases
        let locked = try #require(order.firstIndex(of: sidecar))
        for (index, other) in order.enumerated() {
            let want =
                index < locked
                ? try RenamedBodySidecarTests.after(other, in: renaming)
                : try #require(try RemovedBodySidecarTests.expected("before", other, in: rule))
            #expect((try json(fixture, other) as AnyObject).isEqual(want), "\(other)")
        }
    }
}
