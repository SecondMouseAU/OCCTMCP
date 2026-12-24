// A dimension on a point that pick_surface_point was given an id for (SecondMouseAU/OCCTMCP#399). The
// id names no body, so add_dimension writes the body into the dimension's `anchorBodies`, and the dimension
// then goes and is renamed with the body. What the cleanup does with the field is held to the shared
// fixture by the sidecar suites; this suite holds how the field gets there.

import Foundation
@testable import OCCTMCPCore
import ScriptHarness
import Testing

@Suite("a dimension on a named picked point says which body the point is on", .serialized)
struct DimensionAnchorBodyTests {

    /// A registry with a point of each kind: named and on `beta`, unnamed and on `beta`, and a
    /// vertex of `gamma`.
    private func registry() async -> SelectionRegistry {
        let registry = SelectionRegistry()
        await registry.recordPointSnapshot(
            selectionId: "corner", snapshot: AnchorSnapshot(center: [0, 4, 1]), bodyId: "beta")
        await registry.recordPointSnapshot(
            selectionId: "pick:beta#1a2b3c4d", snapshot: AnchorSnapshot(center: [0, 0, 10]),
            bodyId: "beta")
        await registry.record(
            anchor: try! #require(TopologyAnchor.parse("sel:gamma#vertex[0]")),
            snapshot: AnchorSnapshot(center: [0, 0, 1]))
        return registry
    }

    private func dimension(_ id: String, in fixture: RemovedBodySidecarTests.Fixture) throws
        -> DimensionAnnotation?
    {
        try AnnotationsStore(outputDir: fixture.directory).load().dimensions.first { $0.id == id }
    }

    private func add(
        _ id: String, from: String, to: String, in fixture: RemovedBodySidecarTests.Fixture,
        registry: SelectionRegistry
    ) async throws -> DimensionAnnotation {
        let result = await AnnotationsTools.addDimension(
            kind: .linear, anchors: ["from": from, "to": to], id: id, store: fixture.store,
            registry: registry)
        #expect(!result.isError, "\(result.text)")
        return try #require(try dimension(id, in: fixture))
    }

    @Test("add_dimension writes the body of a named point, and of no other anchor")
    func writesTheBodyOfANamedPoint() async throws {
        let fixture = try RemovedBodySidecarTests.scene()
        defer { fixture.remove() }
        let registry = await registry()

        let named = try await add(
            "named", from: "sel:gamma#vertex[0]", to: "corner", in: fixture, registry: registry)
        #expect(named.anchorBodies == ["to": "beta"])

        // A point without an id of its own names its body, and so does a selection.
        let unnamed = try await add(
            "unnamed", from: "sel:gamma#vertex[0]", to: "pick:beta#1a2b3c4d", in: fixture,
            registry: registry)
        #expect(unnamed.anchorBodies == nil)
    }

    @Test("a dimension without the field is written without it")
    func absentWhenThereIsNone() throws {
        let plain = DimensionAnnotation(id: "d", kind: "linear", anchors: ["from": "sel:a#body"])
        let written = try #require(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(plain)) as? [String: Any])
        #expect(written["anchorBodies"] == nil)
        let named = DimensionAnnotation(
            id: "d", kind: "linear", anchors: ["from": "corner"], anchorBodies: ["from": "a"])
        let read = try JSONDecoder().decode(
            DimensionAnnotation.self, from: JSONEncoder().encode(named))
        #expect(read.anchorBodies == ["from": "a"])
    }

    @Test("an anchor of a role the dimension does not use gives it no body")
    func onlyTheRolesUsed() async throws {
        let fixture = try RemovedBodySidecarTests.scene()
        defer { fixture.remove() }
        let registry = await registry()

        let result = await AnnotationsTools.addDimension(
            kind: .linear,
            anchors: ["from": "sel:gamma#vertex[0]", "to": "pick:beta#1a2b3c4d", "apex": "corner"],
            id: "extra", store: fixture.store, registry: registry)

        #expect(!result.isError, "\(result.text)")
        #expect(try #require(try dimension("extra", in: fixture)).anchorBodies == nil)
    }

    @Test("remove_body drops a dimension added on a named point of the body")
    func removedWithItsBody() async throws {
        let fixture = try RemovedBodySidecarTests.scene()
        defer { fixture.remove() }
        let registry = await registry()
        _ = try await add(
            "named", from: "sel:gamma#vertex[0]", to: "corner", in: fixture, registry: registry)

        let result = await SceneTools.removeBody(
            bodyId: "beta", store: fixture.store, history: SceneHistory(), zones: ZoneRegistry())

        #expect(!result.isError, "\(result.text)")
        #expect(try dimension("named", in: fixture) == nil)
    }

    @Test("rename_body renames the body of a named point, in the file and for a later dimension")
    func renamedWithItsBody() async throws {
        let fixture = try RemovedBodySidecarTests.scene()
        defer { fixture.remove() }
        let registry = await registry()
        _ = try await add(
            "before", from: "sel:gamma#vertex[0]", to: "corner", in: fixture, registry: registry)

        let result = await SceneTools.renameBody(
            bodyId: "beta", newBodyId: "delta", store: fixture.store, history: SceneHistory(),
            zones: ZoneRegistry(), selections: registry)
        #expect(!result.isError, "\(result.text)")

        #expect(try #require(try dimension("before", in: fixture)).anchorBodies == ["to": "delta"])
        // The point is on the renamed body, so a dimension added now says the new id too.
        let after = try await add(
            "after", from: "sel:gamma#vertex[0]", to: "corner", in: fixture, registry: registry)
        #expect(after.anchorBodies == ["to": "delta"])
        // A point picked on another body is not touched.
        await registry.recordPointSnapshot(
            selectionId: "other", snapshot: AnchorSnapshot(center: [1, 1, 1]), bodyId: "gamma")
        await registry.renamePointBody(from: "delta", to: "epsilon")
        #expect(await registry.pointBody(for: "other") == "gamma")
        #expect(await registry.pointBody(for: "corner") == "epsilon")
    }

    @Test("an id recorded again as a selection, or cleared, is no longer a point of a body")
    func forgottenWhenTheIdIsReused() async throws {
        let registry = await registry()
        #expect(await registry.pointBody(for: "corner") == "beta")
        #expect(await registry.pointBody(for: "sel:gamma#vertex[0]") == nil)

        // A point picked again under the id, without a body, has none.
        await registry.recordPointSnapshot(
            selectionId: "corner", snapshot: AnchorSnapshot(center: [0, 0, 0]))
        #expect(await registry.pointBody(for: "corner") == nil)

        // An id that reads as a selection of one body, given to a point picked on another, is a
        // point until a selection is recorded under it.
        await registry.recordPointSnapshot(
            selectionId: "sel:gamma#vertex[1]", snapshot: AnchorSnapshot(center: [0, 0, 0]),
            bodyId: "beta")
        #expect(await registry.pointBody(for: "sel:gamma#vertex[1]") == "beta")
        await registry.record(
            anchor: try #require(TopologyAnchor.parse("sel:gamma#vertex[1]")),
            snapshot: AnchorSnapshot(center: [0, 0, 0]))
        #expect(await registry.pointBody(for: "sel:gamma#vertex[1]") == nil)

        await registry.recordPointSnapshot(
            selectionId: "again", snapshot: AnchorSnapshot(center: [0, 0, 0]), bodyId: "beta")
        await registry.clear()
        #expect(await registry.pointBody(for: "again") == nil)
    }

    @Test("a clear keeps a dimension only when each anchor is on a body of the scene, by its role")
    func whollyOnByRole() {
        let anchors = ["from": "sel:gamma#vertex[0]", "to": "corner"]
        let named = DimensionAnnotation(
            id: "d", kind: "linear", anchors: anchors, anchorBodies: ["to": "beta"])
        #expect(named.isWhollyOn(["beta", "gamma"]))
        #expect(!named.isWhollyOn(["gamma"]))
        // An entry for a role the dimension has no anchor for says nothing of `corner`.
        let stray = DimensionAnnotation(
            id: "d", kind: "linear", anchors: anchors, anchorBodies: ["apex": "beta"])
        #expect(!stray.isWhollyOn(["beta", "gamma"]))
        #expect(!stray.isOn("beta"))
        #expect(stray.renamed(from: "beta", to: "delta") == nil)
        #expect(!DimensionAnnotation(id: "d", kind: "linear", anchors: [:]).isWhollyOn(["beta"]))
    }

    @Test("add_dimension writes the body for an angular and a radial dimension too")
    func everyKind() async throws {
        let fixture = try RemovedBodySidecarTests.scene()
        defer { fixture.remove() }
        let registry = await registry()
        var rim = AnchorSnapshot(center: [5, 0, 0])
        rim.circleCenter = [0, 0, 0]
        await registry.recordPointSnapshot(selectionId: "rim", snapshot: rim, bodyId: "alpha")

        let angular = await AnnotationsTools.addDimension(
            kind: .angular,
            anchors: [
                "armA": "sel:gamma#vertex[0]", "apex": "corner", "armB": "pick:beta#1a2b3c4d",
            ],
            id: "angle", store: fixture.store, registry: registry)
        #expect(!angular.isError, "\(angular.text)")
        #expect(try #require(try dimension("angle", in: fixture)).anchorBodies == ["apex": "beta"])

        let radial = await AnnotationsTools.addDimension(
            kind: .radial, anchors: ["circularEdge": "rim"], id: "radius", store: fixture.store,
            registry: registry)
        #expect(!radial.isError, "\(radial.text)")
        let radius = try #require(try dimension("radius", in: fixture))
        #expect(radius.anchorBodies == ["circularEdge": "alpha"])
    }

    @Test("a point picked without an id, on a body renamed since, is on the body as it is now")
    func anUnnamedPointOfARenamedBody() async throws {
        let fixture = try RemovedBodySidecarTests.scene()
        defer { fixture.remove() }
        let registry = await registry()
        let renamed = await SceneTools.renameBody(
            bodyId: "beta", newBodyId: "delta", store: fixture.store, history: SceneHistory(),
            zones: ZoneRegistry(), selections: registry)
        #expect(!renamed.isError, "\(renamed.text)")

        // The point's id still says `beta`, as a selection of a renamed body does.
        let late = try await add(
            "late", from: "sel:gamma#vertex[0]", to: "pick:beta#1a2b3c4d", in: fixture,
            registry: registry)

        #expect(late.anchorBodies == ["to": "delta"])
        #expect(late.isOn("delta") && !late.isOn("beta"))
        // So a body that takes the old id later has nothing to do with it.
        #expect(late.renamed(from: "beta", to: "epsilon") == nil)
        let again = try #require(late.renamed(from: "delta", to: "epsilon"))
        #expect(again.anchors == late.anchors)
        #expect(again.anchorBodies == ["to": "epsilon"])
        // An id that names the body its entry names is kept all the same: the entry is what moves.
        let both = DimensionAnnotation(
            id: "d", kind: "linear", anchors: ["to": "pick:beta#1a2b3c4d"],
            anchorBodies: ["to": "beta"])
        let moved = try #require(both.renamed(from: "beta", to: "delta"))
        #expect(moved.anchors == both.anchors)
        #expect(moved.anchorBodies == ["to": "delta"])
    }

    @Test("a point named as a selection of another body is on the body it was picked on")
    func aNameThatReadsAsAnotherBody() async throws {
        let fixture = try RemovedBodySidecarTests.scene()
        defer { fixture.remove() }
        let registry = await registry()
        await registry.recordPointSnapshot(
            selectionId: "pick:alpha#mine", snapshot: AnchorSnapshot(center: [3, 3, 3]),
            bodyId: "beta")

        let both = try await add(
            "both", from: "sel:gamma#vertex[0]", to: "pick:alpha#mine", in: fixture,
            registry: registry)

        #expect(both.anchorBodies == ["to": "beta"])
        #expect(!both.isOn("alpha") && both.isOn("beta") && both.isOn("gamma"))
        #expect(both.renamed(from: "alpha", to: "delta") == nil)
    }
}
