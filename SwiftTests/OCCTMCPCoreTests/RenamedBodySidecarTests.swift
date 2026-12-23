// What rename_body leaves in zones.json, provenance.json and annotations.json (SecondMouseAU/OCCTMCP#400).
// The rule is held to the file the Node server is held to (tests/fixtures/removed-body-sidecars.json,
// tests/unit/removed-body-sidecars.test.mjs): the records of the body move to its new id, under each
// file's lock, and a file that cannot be read is left as it is.

import Foundation
@testable import OCCTMCPCore
import ScriptHarness
import Testing

@Suite("rename_body moves what a body has in the sidecars", .serialized)
struct RenamedBodySidecarTests {

    /// The rule's `renaming` entry.
    static func renaming() throws -> [String: Any] {
        try #require(try RemovedBodySidecarTests.rule()["renaming"] as? [String: Any])
    }

    static func name(_ key: String, in renaming: [String: Any]) throws -> String {
        try #require(renaming[key] as? String)
    }

    /// What the rule says each sidecar holds after the rename.
    static func after(_ sidecar: RemovedBodySidecar, in renaming: [String: Any]) throws -> Any {
        let after = try #require(renaming["after"] as? [String: Any])
        return try #require(after[sidecar.rawValue])
    }

    func json(_ path: String) throws -> Any {
        try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path)))
    }

    func bytes(_ path: String) throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: path))
    }

    func ids(_ fixture: RemovedBodySidecarTests.Fixture) throws -> [String] {
        try fixture.store.requireScene().bodies.compactMap(\.id)
    }

    func rename(
        _ fixture: RemovedBodySidecarTests.Fixture, _ from: String, _ to: String,
        zones: ZoneRegistry = ZoneRegistry()
    ) async -> ToolText {
        await SceneTools.renameBody(
            bodyId: from, newBodyId: to, store: fixture.store, history: SceneHistory(),
            zones: zones)
    }

    /// Whether the sidecar holds the document the rule says it does after the rename.
    func expectRenamed(
        _ sidecar: RemovedBodySidecar, _ fixture: RemovedBodySidecarTests.Fixture,
        _ renaming: [String: Any]
    ) throws {
        let want = try Self.after(sidecar, in: renaming)
        let got = try json(fixture.path(sidecar))
        #expect(
            (got as AnyObject).isEqual(want), "\(sidecar).json is not what the rule says: \(got)")
    }

    // MARK: - The shared rule

    @Test(
        "rename_body moves the record, the zones and the anchors, and the source of what was made from it"
    )
    func renameMovesTheRecords() async throws {
        let renaming = try Self.renaming()
        let (from, to) = try (
            Self.name("bodyId", in: renaming), Self.name("newBodyId", in: renaming)
        )
        let fixture = try RemovedBodySidecarTests.scene()
        defer { fixture.remove() }

        let result = await rename(fixture, from, to)

        #expect(!result.isError, "\(result.text)")
        #expect(result.text == "Renamed \"\(from)\" → \"\(to)\".")
        #expect(try ids(fixture) == ["alpha", to, "gamma"])
        for sidecar in RemovedBodySidecar.allCases {
            try expectRenamed(sidecar, fixture, renaming)
        }
    }

    @Test(
        "what a body that is gone left under the new id is dropped, so the moved records are the body's alone"
    )
    func staleRecordsUnderTheNewIdGo() async throws {
        let renaming = try Self.renaming()
        let (from, to) = try (
            Self.name("bodyId", in: renaming), Self.name("newBodyId", in: renaming)
        )
        let stale = try #require(renaming["staleUnderTheNewId"] as? [String: Any])
        let fixture = try RemovedBodySidecarTests.scene()
        defer { fixture.remove() }
        func add(_ sidecar: RemovedBodySidecar, to key: String?, _ extra: Any) throws {
            var document = try #require(try json(fixture.path(sidecar)) as? [String: Any])
            if let key {
                document[key] = (document[key] as? [Any] ?? []) + (extra as? [Any] ?? [])
            } else {
                for (id, record) in try #require(extra as? [String: Any]) { document[id] = record }
            }
            try JSONSerialization.data(withJSONObject: document)
                .write(to: URL(fileURLWithPath: fixture.path(sidecar)))
        }
        try add(.provenance, to: nil, try #require(stale["provenance"]))
        try add(.zones, to: "zones", try #require(stale["zones"]))
        try add(.annotations, to: "dimensions", try #require(stale["dimensions"]))

        let result = await rename(fixture, from, to)

        #expect(!result.isError, "\(result.text)")
        for sidecar in RemovedBodySidecar.allCases {
            try expectRenamed(sidecar, fixture, renaming)
        }
    }

    @Test("list_zones finds the zones under the new id, and none under the old one")
    func listZonesFollowsTheRename() async throws {
        let fixture = try RemovedBodySidecarTests.scene()
        defer { fixture.remove() }
        let registry = ZoneRegistry()
        func listed(_ bodyId: String) async throws -> [String] {
            let result = await RegistryIntrospectionTools.listZones(
                bodyId: bodyId, registry: registry, store: fixture.store)
            #expect(!result.isError, "\(result.text)")
            let report = try #require(
                try JSONSerialization.jsonObject(with: Data(result.text.utf8)) as? [String: Any])
            return try #require(report["zones"] as? [[String: Any]]).compactMap {
                $0["zoneId"] as? String
            }
        }
        #expect(try await listed("beta") == ["zone:beta#0", "zone:beta#1"])

        let result = await rename(fixture, "beta", "delta", zones: registry)

        #expect(!result.isError, "\(result.text)")
        #expect(try await listed("beta").isEmpty)
        #expect(try await listed("delta") == ["zone:delta#0", "zone:delta#1"])
    }

    @Test("a body with no record is given none, and nothing is written")
    func bodyWithoutARecord() async throws {
        let fixture = try RemovedBodySidecarTests.scene()
        defer { fixture.remove() }
        try fixture.store.update { current in
            let current = try current.requiringScene()
            return current.replacing(
                bodies: current.bodies + [BodyDescriptor(id: "ghost", file: "ghost.brep")])
        }
        let before = try RemovedBodySidecar.allCases.map { try bytes(fixture.path($0)) }

        let result = await rename(fixture, "ghost", "spirit")

        #expect(!result.isError, "\(result.text)")
        #expect(result.text == "Renamed \"ghost\" → \"spirit\".")
        #expect(try ids(fixture) == ["alpha", "beta", "gamma", "spirit"])
        #expect(try RemovedBodySidecar.allCases.map { try bytes(fixture.path($0)) } == before)
    }

    @Test("rename_body makes no sidecar and no lock file where there is none")
    func noSidecarsMade() async throws {
        let fixture = try RemovedBodySidecarTests.scene(sidecars: [])
        defer { fixture.remove() }

        let result = await rename(fixture, "beta", "delta")

        #expect(!result.isError, "\(result.text)")
        let made = try FileManager.default.contentsOfDirectory(atPath: fixture.directory).filter {
            $0.hasPrefix("zones.") || $0.hasPrefix("provenance.") || $0.hasPrefix("annotations.")
        }
        #expect(made.isEmpty, "\(made)")
    }

    @Test("a rename that is refused leaves the sidecars alone")
    func refusedRenameLeavesTheSidecars() async throws {
        let fixture = try RemovedBodySidecarTests.scene()
        defer { fixture.remove() }
        let before = try RemovedBodySidecar.allCases.map { try bytes(fixture.path($0)) }

        let taken = await rename(fixture, "beta", "alpha")
        let missing = await rename(fixture, "nobody", "delta")
        let empty = await rename(fixture, "beta", "")

        #expect(taken.isError && missing.isError && empty.isError)
        #expect(taken.text == "Cannot rename: a body with id \"alpha\" already exists.")
        #expect(try ids(fixture) == ["alpha", "beta", "gamma"])
        #expect(try RemovedBodySidecar.allCases.map { try bytes(fixture.path($0)) } == before)
    }

    @Test("a zone id of another shape is kept, and its body moves")
    func zoneIdOfAnotherShape() async throws {
        let fixture = try RemovedBodySidecarTests.scene(sidecars: [.zones])
        defer { fixture.remove() }
        var document = try #require(try json(fixture.path(.zones)) as? [String: Any])
        var zones = try #require(document["zones"] as? [[String: Any]])
        zones[1]["zoneId"] = "by-hand"
        document["zones"] = zones
        try JSONSerialization.data(withJSONObject: document)
            .write(to: URL(fileURLWithPath: fixture.path(.zones)))

        let result = await rename(fixture, "beta", "delta")

        #expect(!result.isError, "\(result.text)")
        let now = try ZonesStore(outputDir: fixture.directory).load().zones.map {
            "\($0.zoneId) \($0.bodyId)"
        }
        #expect(
            now == [
                "zone:alpha#0 alpha", "by-hand delta", "zone:delta#1 delta", "zone:gamma#0 gamma",
            ], "\(now)")
    }

    @Test(
        "another spelling of the body's id is the body, in every sidecar (SecondMouseAU/OCCTMCP#392)"
    )
    func canonicalSpelling() async throws {
        // `café` as one code point is the id in the files; the call spells it as `e` and an accent.
        let nfc = "caf\u{e9}"
        let nfd = "cafe\u{301}"
        let fixture = try RemovedBodySidecarTests.scene(sidecars: [])
        defer { fixture.remove() }
        try Data(nfc.utf8).write(to: URL(fileURLWithPath: "\(fixture.directory)/\(nfc).brep"))
        try fixture.store.update { current in
            let current = try current.requiringScene()
            return current.replacing(
                bodies: current.bodies + [BodyDescriptor(id: nfc, file: "\(nfc).brep")])
        }
        let rule = try RemovedBodySidecarTests.rule()
        let before = try #require(rule["before"] as? [String: Any])
        let zonesBefore = try #require(before["zones"] as? [String: Any])
        let zoneList = try #require(zonesBefore["zones"] as? [[String: Any]])
        var zone = try #require(zoneList.first)
        zone["zoneId"] = "zone:\(nfc)#0"
        zone["bodyId"] = nfc
        let documents: [RemovedBodySidecar: Any] = [
            .provenance: [
                nfc: [
                    "sourceBodyId": "alpha",
                    "transform": ["kind": "translate", "offset": [1, 0, 0]],
                ],
                "made": [
                    "sourceBodyId": nfc, "transform": ["kind": "translate", "offset": [2, 0, 0]],
                ],
            ],
            .zones: ["version": 1, "zones": [zone]],
            .annotations: [
                "version": 1,
                "dimensions": [
                    [
                        "id": "dim_cafe", "kind": "linear",
                        "anchors": ["from": "sel:\(nfc)#body", "to": "pick:\(nfc)#1a2b3c4d"],
                    ]
                ], "primitives": [Any](),
            ],
        ]
        for (sidecar, document) in documents {
            try JSONSerialization.data(withJSONObject: document)
                .write(to: URL(fileURLWithPath: fixture.path(sidecar)))
        }

        let result = await rename(fixture, nfd, "tea")

        #expect(!result.isError, "\(result.text)")
        let provenance = try await ProvenanceStore().load(outputDir: fixture.directory)
        #expect(provenance.keys.sorted() == ["made", "tea"], "\(provenance.keys.sorted())")
        #expect(provenance["made"]?.sourceBodyId == "tea")
        let zones = try ZonesStore(outputDir: fixture.directory).load().zones
        #expect(zones.map(\.zoneId) == ["zone:tea#0"] && zones.map(\.bodyId) == ["tea"])
        let dimensions = try AnnotationsStore(outputDir: fixture.directory).load().dimensions
        #expect(dimensions.first?.anchors == ["from": "sel:tea#body", "to": "pick:tea#1a2b3c4d"])
    }

    @Test(
        "a sidecar that cannot be read is left as it is and named, and the other two are changed",
        arguments: RemovedBodySidecar.allCases, ["{ half", "", "[]", "7"])
    func unreadableSidecarIsLeftAlone(sidecar: RemovedBodySidecar, content: String) async throws {
        let renaming = try Self.renaming()
        let fixture = try RemovedBodySidecarTests.scene()
        defer { fixture.remove() }
        try Data(content.utf8).write(to: URL(fileURLWithPath: fixture.path(sidecar)))

        let result = await rename(fixture, "beta", "delta")

        #expect(!result.isError, "\(result.text)")
        #expect(
            try ids(fixture) == ["alpha", "delta", "gamma"], "the body is renamed all the same")
        #expect(
            result.text.hasPrefix(
                "Renamed \"beta\" → \"delta\". Warning: failed to update \(sidecar).json: "),
            "\(result.text)")
        #expect(
            try RemovedBodySidecarTests.refuses(
                result.text, sidecar, at: fixture.path(sidecar)), "\(result.text)")
        #expect(try bytes(fixture.path(sidecar)) == Data(content.utf8), "the file changed")
        for other in RemovedBodySidecar.allCases where other != sidecar {
            try expectRenamed(other, fixture, renaming)
        }
    }

    @Test(
        "rename_body leaves JSON that the decoders refuse as it is, and the Node server does too",
        arguments: RemovedBodySidecarTests.unreadableDocuments)
    func undecodableSidecarIsLeftAlone(
        document: RemovedBodySidecarTests.Unreadable
    ) async throws {
        let renaming = try Self.renaming()
        let fixture = try RemovedBodySidecarTests.scene()
        defer { fixture.remove() }
        try document.content.write(to: URL(fileURLWithPath: fixture.path(document.sidecar)))

        let result = await rename(fixture, "beta", "delta")

        #expect(!result.isError, "\(result.text)")
        #expect(
            try ids(fixture) == ["alpha", "delta", "gamma"], "the body is renamed all the same")
        #expect(
            result.text.contains(" Warning: failed to update \(document.sidecar).json: "),
            "\(result.text)")
        #expect(
            try RemovedBodySidecarTests.refuses(
                result.text, document.sidecar, at: fixture.path(document.sidecar)),
            "\(result.text)")
        #expect(try bytes(fixture.path(document.sidecar)) == document.content, "the file changed")
        for other in RemovedBodySidecar.allCases where other != document.sidecar {
            try expectRenamed(other, fixture, renaming)
        }
    }

    @Test(
        "a change waits for the sidecar's lock, and is made to the file as it is then",
        arguments: RemovedBodySidecar.allCases)
    func waitsForTheLock(sidecar: RemovedBodySidecar) async throws {
        let fixture = try RemovedBodySidecarTests.scene()
        defer { fixture.remove() }
        let before = try bytes(fixture.path(sidecar))

        let call = try await SidecarLockTests().holdingLock(fixture.lock(sidecar)) {
            // Its wait for the lock blocks a thread, so it gets one of its own.
            let call = Task(executorPreference: SingleThreadExecutor()) {
                await SceneTools.renameBody(
                    bodyId: "beta", newBodyId: "delta", store: fixture.store,
                    history: SceneHistory(), zones: ZoneRegistry())
            }
            try await Task.sleep(for: .milliseconds(500))
            #expect(try bytes(fixture.path(sidecar)) == before, "changed while the lock was held")
            // What the other writer adds before it lets go: a record, a zone and a dimension of beta's.
            var theirs = try #require(
                try JSONSerialization.jsonObject(with: before) as? [String: Any])
            switch sidecar {
            case .provenance:
                theirs["theirs"] = [
                    "sourceBodyId": "beta",
                    "transform": ["kind": "translate", "offset": [1, 0, 0]],
                ]
            case .zones:
                var zones = try #require(theirs["zones"] as? [[String: Any]])
                var zone = zones[0]
                zone["zoneId"] = "zone:beta#9"
                zone["bodyId"] = "beta"
                zone["index"] = 9
                zones.append(zone)
                theirs["zones"] = zones
            case .annotations:
                var dimensions = try #require(theirs["dimensions"] as? [[String: Any]])
                dimensions.append(
                    ["id": "dim_theirs", "kind": "linear", "anchors": ["from": "sel:beta#body"]])
                theirs["dimensions"] = dimensions
            }
            try JSONSerialization.data(withJSONObject: theirs)
                .write(to: URL(fileURLWithPath: fixture.path(sidecar)), options: .atomic)
            return call
        }

        let result = await call.value
        #expect(!result.isError, "\(result.text)")
        #expect(!result.text.contains("Warning"), "\(result.text)")
        let after = try #require(try json(fixture.path(sidecar)) as? [String: Any])
        switch sidecar {
        case .provenance:
            let theirs = try #require(after["theirs"] as? [String: Any])
            #expect(theirs["sourceBodyId"] as? String == "delta", "\(theirs)")
        case .zones:
            let ours = try #require(after["zones"] as? [[String: Any]]).first {
                $0["index"] as? Int == 9
            }
            #expect(
                ours?["zoneId"] as? String == "zone:delta#9"
                    && ours?["bodyId"] as? String == "delta")
        case .annotations:
            let theirs = try #require(after["dimensions"] as? [[String: Any]]).first {
                $0["id"] as? String == "dim_theirs"
            }
            #expect((theirs?["anchors"] as? [String: String]) == ["from": "sel:delta#body"])
        }
    }

    // MARK: - Which anchor becomes what

    @Test("an anchor becomes what the shared list says when its body is renamed")
    func anchorsAreRenamed() throws {
        let rule = try RemovedBodySidecarTests.rule()
        let renames = try #require(rule["anchorRenames"] as? [[String: Any]])
        #expect(!renames.isEmpty)
        for entry in renames {
            let anchor = try #require(entry["anchor"] as? String)
            let bodyId = try #require(entry["bodyId"] as? String)
            let newBodyId = try #require(entry["newBodyId"] as? String)
            let renamed = entry["renamed"] as? String
            #expect(
                SceneSidecars.anchor(anchor, renamedFrom: bodyId, to: newBodyId) == renamed,
                "\(anchor) of \(bodyId) renamed \(newBodyId) is \(renamed ?? "left alone")")
        }
    }
}
