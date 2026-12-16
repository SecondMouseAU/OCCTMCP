// What remove_body and clear_scene leave in zones.json, provenance.json and annotations.json
// (SecondMouseAU/OCCTMCP#393, #395). The rule is held to the file the Node server is held to
// (tests/fixtures/removed-body-sidecars.json, tests/unit/removed-body-sidecars.test.mjs): the records
// of what is gone go, under each file's lock, and a file that cannot be read is left as it is.

import Foundation
@testable import OCCTMCPCore
import ScriptHarness
import Testing

/// The sidecars that a removed body leaves records in.
enum RemovedBodySidecar: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case provenance, zones, annotations

    var testDescription: String { rawValue }
}

@Suite(
    "remove_body and clear_scene drop what a body leaves in the sidecars",
    .serialized)
struct RemovedBodySidecarTests {

    // MARK: - The shared rule

    /// `tests/fixtures/removed-body-sidecars.json`.
    static func rule() throws -> [String: Any] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../tests/fixtures/removed-body-sidecars.json")
        return try #require(
            try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    /// What the rule says a sidecar holds in `state`, `nil` for a file that is gone.
    static func expected(
        _ state: String, _ sidecar: RemovedBodySidecar, in rule: [String: Any]
    ) throws -> Any? {
        let sidecars = try #require(rule[state] as? [String: Any])
        let value = try #require(sidecars[sidecar.rawValue], "\(state) has no \(sidecar)")
        return value is NSNull ? nil : value
    }

    /// A document that is JSON and that the decoders refuse, from the rule's `unreadable` list.
    struct Unreadable: Sendable, CustomTestStringConvertible {
        let sidecar: RemovedBodySidecar
        let what: String
        let content: Data
        var testDescription: String { "\(sidecar): \(what)" }
    }

    /// The rule's `unreadable` list, read when the tests are listed: empty if the file is missing,
    /// which `theUnreadableListIsThere` reports.
    static let unreadableDocuments: [Unreadable] = {
        guard let rule = try? rule(), let list = rule["unreadable"] as? [[String: Any]] else {
            return []
        }
        return list.compactMap { entry in
            guard let name = entry["sidecar"] as? String,
                let sidecar = RemovedBodySidecar(rawValue: name),
                let what = entry["what"] as? String, let document = entry["document"],
                let content = try? JSONSerialization.data(withJSONObject: document)
            else { return nil }
            return Unreadable(sidecar: sidecar, what: what, content: content)
        }
    }()

    @Test("the rule lists the documents that cannot be read")
    func theUnreadableListIsThere() throws {
        let list = try #require(try Self.rule()["unreadable"] as? [[String: Any]])
        #expect(Self.unreadableDocuments.count == list.count)
        #expect(Set(Self.unreadableDocuments.map(\.sidecar)) == Set(RemovedBodySidecar.allCases))
    }

    /// Whether `text` says what the rule's `messages` say for `sidecar`, with any reason.
    static func refuses(_ text: String, _ sidecar: RemovedBodySidecar, at path: String) throws
        -> Bool
    {
        let messages = try #require(try rule()["messages"] as? [String: String])
        let template = try #require(messages[sidecar.rawValue]).replacingOccurrences(
            of: "{path}", with: path)
        let parts = template.components(separatedBy: "{reason}")
        guard parts.count == 2, let head = text.range(of: parts[0]) else { return false }
        return text.range(of: parts[1], range: head.upperBound..<text.endIndex) != nil
    }

    // MARK: - Fixtures

    struct Fixture: Sendable {
        let store: ManifestStore
        var directory: String { (store.path as NSString).deletingLastPathComponent }
        func path(_ sidecar: RemovedBodySidecar) -> String {
            "\(directory)/\(sidecar.rawValue).json"
        }
        func lock(_ sidecar: RemovedBodySidecar) -> String {
            "\(directory)/\(sidecar.rawValue).lock"
        }
        func remove() { try? FileManager.default.removeItem(atPath: directory) }
    }

    /// A scene of the rule's bodies, with its `before` sidecars, written compact, as another server
    /// might: the tools write them indented, so a file they rewrite is not these bytes.
    static func scene(sidecars: [RemovedBodySidecar] = RemovedBodySidecar.allCases) throws
        -> Fixture
    {
        let rule = try rule()
        let dir = NSTemporaryDirectory() + "occtmcp-removed-sidecars-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let bodies = try #require(rule["bodies"] as? [String])
        for id in bodies {
            try Data(id.utf8).write(to: URL(fileURLWithPath: "\(dir)/\(id).brep"))
        }
        let store = ManifestStore(path: "\(dir)/manifest.json")
        try store.write(
            ScriptManifest(
                version: 1, timestamp: Date(), description: "removed body sidecars",
                bodies: bodies.map { BodyDescriptor(id: $0, file: "\($0).brep") }))
        let fixture = Fixture(store: store)
        for sidecar in sidecars {
            let before = try #require(try expected("before", sidecar, in: rule))
            try JSONSerialization.data(withJSONObject: before)
                .write(to: URL(fileURLWithPath: fixture.path(sidecar)))
        }
        return fixture
    }

    func bytes(_ path: String) throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: path))
    }

    /// Whether the sidecar holds what the rule says it holds in `state`.
    func expectSidecar(
        _ sidecar: RemovedBodySidecar, _ fixture: Fixture, is state: String, _ rule: [String: Any]
    ) throws {
        let want = try Self.expected(state, sidecar, in: rule)
        guard let want else {
            #expect(
                !FileManager.default.fileExists(atPath: fixture.path(sidecar)),
                "\(sidecar).json is still there")
            return
        }
        let got = try JSONSerialization.jsonObject(with: bytes(fixture.path(sidecar)))
        #expect(
            (got as AnyObject).isEqual(want), "\(sidecar).json is not what \(state) says: \(got)")
    }

    func ids(_ fixture: Fixture) throws -> [String] {
        try fixture.store.requireScene().bodies.compactMap(\.id)
    }

    // MARK: - remove_body

    @Test("remove_body drops the body's records, and only those, from the three sidecars")
    func removeBodyDropsItsRecords() async throws {
        let rule = try Self.rule()
        let fixture = try Self.scene()
        defer { fixture.remove() }

        let result = await SceneTools.removeBody(
            bodyId: "beta", store: fixture.store, history: SceneHistory(), zones: ZoneRegistry())

        #expect(!result.isError, "\(result.text)")
        #expect(result.text == "Removed body \"beta\" (file: beta.brep). Remaining: 2.")
        #expect(try ids(fixture) == ["alpha", "gamma"])
        for sidecar in RemovedBodySidecar.allCases {
            try expectSidecar(sidecar, fixture, is: "afterRemovingBeta", rule)
        }
    }

    @Test("list_zones stops listing the zones of a removed body, and of a cleared scene")
    func listZonesFollowsTheScene() async throws {
        let fixture = try Self.scene()
        defer { fixture.remove() }
        let registry = ZoneRegistry()
        func listed() async throws -> [String] {
            let result = await RegistryIntrospectionTools.listZones(
                registry: registry, store: fixture.store)
            #expect(!result.isError, "\(result.text)")
            let report = try #require(
                try JSONSerialization.jsonObject(with: Data(result.text.utf8)) as? [String: Any])
            return try #require(report["zones"] as? [[String: Any]]).compactMap {
                $0["zoneId"] as? String
            }
        }
        #expect(
            try await listed() == ["zone:alpha#0", "zone:beta#0", "zone:beta#1", "zone:gamma#0"])

        _ = await SceneTools.removeBody(
            bodyId: "beta", store: fixture.store, history: SceneHistory(), zones: registry)
        #expect(try await listed() == ["zone:alpha#0", "zone:gamma#0"])

        _ = await SceneTools.clearScene(
            store: fixture.store, history: SceneHistory(), zones: registry)
        #expect(try await listed().isEmpty)
    }

    @Test("remove_body writes no sidecar where a body has no record")
    func removeBodyWithoutARecord() async throws {
        let fixture = try Self.scene()
        defer { fixture.remove() }
        try fixture.store.update { current in
            let current = try current.requiringScene()
            return current.replacing(
                bodies: current.bodies + [BodyDescriptor(id: "delta", file: "delta.brep")])
        }
        let before = try RemovedBodySidecar.allCases.map { try bytes(fixture.path($0)) }

        let result = await SceneTools.removeBody(
            bodyId: "delta", store: fixture.store, history: SceneHistory(), zones: ZoneRegistry())

        #expect(!result.isError, "\(result.text)")
        #expect(try RemovedBodySidecar.allCases.map { try bytes(fixture.path($0)) } == before)
    }

    @Test("remove_body and clear_scene make no sidecar and no lock file where there is none")
    func noSidecarsMade() async throws {
        let fixture = try Self.scene(sidecars: [])
        defer { fixture.remove() }
        func made() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: fixture.directory).filter {
                $0.hasPrefix("zones.") || $0.hasPrefix("provenance.")
                    || $0.hasPrefix("annotations.")
            }
        }

        _ = await SceneTools.removeBody(
            bodyId: "beta", store: fixture.store, history: SceneHistory(), zones: ZoneRegistry())
        let afterRemoving = try made()
        #expect(afterRemoving.isEmpty, "\(afterRemoving)")
        _ = await SceneTools.clearScene(
            store: fixture.store, history: SceneHistory(), zones: ZoneRegistry())
        let afterClearing = try made()
        #expect(afterClearing.isEmpty, "\(afterClearing)")
    }

    @Test(
        "a sidecar that cannot be read is left as it is and named, and the other two are cleaned",
        arguments: RemovedBodySidecar.allCases, ["{ half", "", "[]", "7"])
    func unreadableSidecarIsLeftAlone(sidecar: RemovedBodySidecar, content: String) async throws {
        let rule = try Self.rule()
        let fixture = try Self.scene()
        defer { fixture.remove() }
        try Data(content.utf8).write(to: URL(fileURLWithPath: fixture.path(sidecar)))

        let removed = await SceneTools.removeBody(
            bodyId: "beta", store: fixture.store, history: SceneHistory(), zones: ZoneRegistry())

        #expect(!removed.isError, "\(removed.text)")
        #expect(try ids(fixture) == ["alpha", "gamma"], "the body is removed all the same")
        #expect(
            removed.text.hasPrefix(
                "Removed body \"beta\" (file: beta.brep). Remaining: 2. Warning: failed to update \(sidecar).json: "
            ), "\(removed.text)")
        #expect(
            try Self.refuses(removed.text, sidecar, at: fixture.path(sidecar)), "\(removed.text)")
        #expect(try bytes(fixture.path(sidecar)) == Data(content.utf8), "the file changed")
        for other in RemovedBodySidecar.allCases where other != sidecar {
            try expectSidecar(other, fixture, is: "afterRemovingBeta", rule)
        }
    }

    @Test(
        "remove_body leaves JSON that the decoders refuse as it is, and the Node server does too",
        arguments: unreadableDocuments)
    func undecodableSidecarIsLeftAlone(document: Unreadable) async throws {
        let rule = try Self.rule()
        let fixture = try Self.scene()
        defer { fixture.remove() }
        try document.content.write(to: URL(fileURLWithPath: fixture.path(document.sidecar)))

        let removed = await SceneTools.removeBody(
            bodyId: "beta", store: fixture.store, history: SceneHistory(), zones: ZoneRegistry())

        #expect(!removed.isError, "\(removed.text)")
        #expect(try ids(fixture) == ["alpha", "gamma"], "the body is removed all the same")
        #expect(
            removed.text.contains(" Warning: failed to update \(document.sidecar).json: "),
            "\(removed.text)")
        #expect(
            try Self.refuses(removed.text, document.sidecar, at: fixture.path(document.sidecar)),
            "\(removed.text)")
        #expect(
            try bytes(fixture.path(document.sidecar)) == document.content, "the file changed")
        for other in RemovedBodySidecar.allCases where other != document.sidecar {
            try expectSidecar(other, fixture, is: "afterRemovingBeta", rule)
        }
    }

    @Test(
        "a change waits for the sidecar's lock, and is made to the file as it is then",
        arguments: RemovedBodySidecar.allCases)
    func waitsForTheLock(sidecar: RemovedBodySidecar) async throws {
        let fixture = try Self.scene()
        defer { fixture.remove() }
        let before = try bytes(fixture.path(sidecar))

        let call = try await SidecarLockTests().holdingLock(fixture.lock(sidecar)) {
            // Its wait for the lock blocks a thread, so it gets one of its own.
            let call = Task(executorPreference: SingleThreadExecutor()) {
                await SceneTools.removeBody(
                    bodyId: "beta", store: fixture.store, history: SceneHistory(),
                    zones: ZoneRegistry())
            }
            try await Task.sleep(for: .milliseconds(500))
            #expect(try bytes(fixture.path(sidecar)) == before, "changed while the lock was held")
            // What the other writer adds before it lets go.
            var theirs = try #require(
                try JSONSerialization.jsonObject(with: before) as? [String: Any])
            switch sidecar {
            case .provenance:
                theirs["theirs"] = theirs["beta"]
            case .zones:
                var zones = try #require(theirs["zones"] as? [[String: Any]])
                var zone = zones[0]
                zone["zoneId"] = "zone:theirs#0"
                zone["bodyId"] = "theirs"
                zones.append(zone)
                theirs["zones"] = zones
            case .annotations:
                var dimensions = try #require(theirs["dimensions"] as? [[String: Any]])
                dimensions.append(
                    ["id": "dim_theirs", "kind": "linear", "anchors": ["from": "sel:theirs#body"]])
                theirs["dimensions"] = dimensions
            }
            try JSONSerialization.data(withJSONObject: theirs)
                .write(to: URL(fileURLWithPath: fixture.path(sidecar)), options: .atomic)
            return call
        }

        let result = await call.value
        #expect(!result.isError, "\(result.text)")
        #expect(!result.text.contains("Warning"), "\(result.text)")
        let after = try #require(
            try JSONSerialization.jsonObject(with: bytes(fixture.path(sidecar))) as? [String: Any])
        switch sidecar {
        case .provenance:
            #expect(after["theirs"] != nil && after["beta"] == nil, "\(after.keys.sorted())")
        case .zones:
            let owners = try #require(after["zones"] as? [[String: Any]]).compactMap {
                $0["bodyId"] as? String
            }
            #expect(owners == ["alpha", "gamma", "theirs"], "\(owners)")
        case .annotations:
            let names = try #require(after["dimensions"] as? [[String: Any]]).compactMap {
                $0["id"] as? String
            }
            #expect(names == ["dim_alpha", "dim_gamma", "dim_angle", "dim_theirs"], "\(names)")
        }
    }

    // MARK: - clear_scene

    @Test(
        "clear_scene deletes provenance.json, empties the zones and the dimensions, keeps the primitives",
        arguments: [false, true])
    func clearSceneDropsEveryRecord(keepHistory: Bool) async throws {
        let rule = try Self.rule()
        let fixture = try Self.scene()
        defer { fixture.remove() }

        let result = await SceneTools.clearScene(
            keepHistory: keepHistory, store: fixture.store, history: SceneHistory(),
            zones: ZoneRegistry())

        #expect(!result.isError, "\(result.text)")
        #expect(
            result.text == "Cleared 3 bodies from scene." + (keepHistory ? "" : " History reset."))
        #expect(try ids(fixture).isEmpty)
        for sidecar in RemovedBodySidecar.allCases {
            try expectSidecar(sidecar, fixture, is: "afterClearing", rule)
        }
    }

    @Test(
        "clear_scene leaves a sidecar that cannot be read as it is and names it",
        arguments: RemovedBodySidecar.allCases)
    func clearSceneLeavesAnUnreadableSidecar(sidecar: RemovedBodySidecar) async throws {
        let rule = try Self.rule()
        let fixture = try Self.scene()
        defer { fixture.remove() }
        try Data("{ half".utf8).write(to: URL(fileURLWithPath: fixture.path(sidecar)))

        let result = await SceneTools.clearScene(
            store: fixture.store, history: SceneHistory(), zones: ZoneRegistry())

        #expect(!result.isError, "\(result.text)")
        #expect(try ids(fixture).isEmpty)
        #expect(
            result.text.hasPrefix(
                "Cleared 3 bodies from scene. History reset. Warning: failed to clear \(sidecar).json: "
            ), "\(result.text)")
        #expect(
            try Self.refuses(result.text, sidecar, at: fixture.path(sidecar)), "\(result.text)")
        #expect(try bytes(fixture.path(sidecar)) == Data("{ half".utf8))
        for other in RemovedBodySidecar.allCases where other != sidecar {
            try expectSidecar(other, fixture, is: "afterClearing", rule)
        }
    }

    @Test(
        "clear_scene leaves JSON that the decoders refuse as it is, and the Node server does too",
        arguments: unreadableDocuments)
    func clearSceneLeavesAnUndecodableSidecar(document: Unreadable) async throws {
        let fixture = try Self.scene()
        defer { fixture.remove() }
        try document.content.write(to: URL(fileURLWithPath: fixture.path(document.sidecar)))

        let result = await SceneTools.clearScene(
            store: fixture.store, history: SceneHistory(), zones: ZoneRegistry())

        #expect(!result.isError, "\(result.text)")
        #expect(try ids(fixture).isEmpty)
        #expect(
            result.text.contains(" Warning: failed to clear \(document.sidecar).json: "),
            "\(result.text)")
        #expect(
            try Self.refuses(result.text, document.sidecar, at: fixture.path(document.sidecar)),
            "\(result.text)")
        #expect(
            try bytes(fixture.path(document.sidecar)) == document.content, "the file changed")
    }

    // MARK: - Which anchor names which body

    @Test("an anchor names a body as the shared list says")
    func anchorsNameBodies() throws {
        let rule = try Self.rule()
        let anchors = try #require(rule["anchors"] as? [[String: Any]])
        #expect(!anchors.isEmpty)
        for entry in anchors {
            let anchor = try #require(entry["anchor"] as? String)
            let bodyId = try #require(entry["bodyId"] as? String)
            let names = try #require(entry["names"] as? Bool)
            #expect(
                SceneSidecars.anchor(anchor, names: bodyId) == names,
                "\(anchor) \(names ? "names" : "does not name") \(bodyId)")
        }
    }

    // MARK: - segment_mesh_zones, a source that has gone

    @Test(
        "the zones of a source that has gone are dropped, and a failure to drop them is a warning")
    func zonesOfAGoneSource() async throws {
        let fixture = try Self.scene(sidecars: [.zones])
        defer { fixture.remove() }
        let store = ZonesStore(outputDir: fixture.directory, lockTimeout: 0.2)
        let before = try bytes(fixture.path(.zones))
        let gone = ManifestError.bodyNotFound("beta")
        func reply() async -> ToolText {
            await MeshZoneTools.registrationFailed(
                gone, bodyId: "beta", registry: ZoneRegistry(), store: store)
        }

        // Another writer holds the lock: the zones stay, and the reply says so.
        let held = try await SidecarLockTests().holdingLock(fixture.lock(.zones)) {
            await reply()
        }
        #expect(held.isError)
        #expect(
            held.text.hasPrefix(
                "Body not found: beta. No zone bodies were registered."
                    + " Warning: the zones of \"beta\" were not removed from zones.json: "),
            "\(held.text)")
        #expect(held.text.contains("Timed out waiting for the zones lock"), "\(held.text)")
        #expect(try bytes(fixture.path(.zones)) == before)

        // A file that cannot be read is left as it is, and named.
        try Data("{ half".utf8).write(to: URL(fileURLWithPath: fixture.path(.zones)))
        let unreadable = await reply()
        #expect(
            unreadable.text.hasPrefix(
                "Body not found: beta. No zone bodies were registered."
                    + " Warning: the zones of \"beta\" were not removed from zones.json: "),
            "\(unreadable.text)")
        #expect(
            try Self.refuses(unreadable.text, .zones, at: fixture.path(.zones)),
            "\(unreadable.text)")
        #expect(try bytes(fixture.path(.zones)) == Data("{ half".utf8))

        // Otherwise they go, and the reply says nothing of them.
        try before.write(to: URL(fileURLWithPath: fixture.path(.zones)))
        let dropped = await reply()
        #expect(dropped.isError)
        #expect(dropped.text == "Body not found: beta. No zone bodies were registered.")
        let owners = try store.load().zones.map(\.bodyId)
        #expect(owners == ["alpha", "gamma"], "\(owners)")
    }

    @Test("a registration that failed for another reason leaves the zones alone")
    func zonesOfASourceThatIsStillThere() async throws {
        let fixture = try Self.scene(sidecars: [.zones])
        defer { fixture.remove() }
        let before = try bytes(fixture.path(.zones))

        let reply = await MeshZoneTools.registrationFailed(
            ManifestError.noScene, bodyId: "beta", registry: ZoneRegistry(),
            store: ZonesStore(outputDir: fixture.directory))

        #expect(reply.isError)
        #expect(
            reply.text
                == "No scene loaded. Run execute_script first. No zone bodies were registered.",
            "\(reply.text)")
        #expect(try bytes(fixture.path(.zones)) == before)
    }
}
