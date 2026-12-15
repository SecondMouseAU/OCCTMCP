// A failed transform_body, boolean_op or mirror_or_pattern must come back as an error result
// (isError true), not as a success whose text happens to describe the failure (#218). A manifest
// write that fails after the geometry was produced is a failure too: it must not be swallowed.

import Foundation
@testable import OCCTMCPCore
import OCCTSwift
import ScriptHarness
import Testing

@Suite("Construction tools report failures as errors", .serialized)
struct ConstructionToolsErrorPathTests {

    /// A scene holding two real 10 mm boxes "a" and "b", plus "ghost", which has no BREP file.
    func freshScene() throws -> ManifestStore {
        let dir = NSTemporaryDirectory() + "occtmcp-construct-err-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let a = try #require(Shape.box(width: 10, height: 10, depth: 10))
        let b = try #require(a.translated(by: SIMD3(5, 0, 0)))
        try Exporter.writeBREP(shape: a, to: URL(fileURLWithPath: "\(dir)/a.brep"))
        try Exporter.writeBREP(shape: b, to: URL(fileURLWithPath: "\(dir)/b.brep"))
        let store = ManifestStore(path: "\(dir)/manifest.json")
        try store.write(
            ScriptManifest(
                version: 1, timestamp: Date(), description: "construction errors",
                bodies: [
                    BodyDescriptor(id: "a", file: "a.brep", color: [1, 0, 0, 1]),
                    BodyDescriptor(id: "b", file: "b.brep", color: [0, 1, 0, 1]),
                    BodyDescriptor(id: "ghost", file: "ghost.brep", color: [0, 0, 1, 1]),
                ]))
        return store
    }

    func dirOf(_ store: ManifestStore) -> String {
        (store.path as NSString).deletingLastPathComponent
    }

    func bytes(_ store: ManifestStore) throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: store.path))
    }

    /// Mark manifest.json immutable: it stays readable, but the atomic replace in
    /// `ManifestStore.write` fails, which injects a failed manifest write.
    func lockManifest(_ store: ManifestStore) throws {
        try FileManager.default.setAttributes(
            [.immutable: true], ofItemAtPath: store.path)
    }

    func cleanup(_ store: ManifestStore) {
        try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: store.path)
        try? FileManager.default.removeItem(atPath: dirOf(store))
    }

    // ── transform_body ──────────────────────────────────────────────────────

    @Test("transform_body: no scene is an error")
    func transformNoScene() async {
        let store = ManifestStore(path: NSTemporaryDirectory() + "occtmcp-none-\(UUID())/m.json")
        let result = await ConstructionTools.transformBody(
            bodyId: "a", options: .init(scale: 2), store: store, history: SceneHistory())
        #expect(result.text.contains("No scene loaded"))
        #expect(result.isError)
    }

    @Test("transform_body: unknown body is an error and the manifest is untouched")
    func transformUnknownBody() async throws {
        let store = try freshScene()
        defer { cleanup(store) }
        let before = try bytes(store)
        let result = await ConstructionTools.transformBody(
            bodyId: "nope", options: .init(scale: 2), store: store, history: SceneHistory())
        #expect(result.text.contains("Body not found: nope"))
        #expect(result.isError)
        #expect(try bytes(store) == before)
    }

    @Test("transform_body: a body with no BREP file is an error")
    func transformMissingFile() async throws {
        let store = try freshScene()
        defer { cleanup(store) }
        let before = try bytes(store)
        let result = await ConstructionTools.transformBody(
            bodyId: "ghost", options: .init(scale: 2), store: store, history: SceneHistory())
        #expect(result.text.contains("BREP file missing"))
        #expect(result.isError)
        #expect(try bytes(store) == before)
    }

    @Test("transform_body: an existing output id is an error")
    func transformOutputExists() async throws {
        let store = try freshScene()
        defer { cleanup(store) }
        let before = try bytes(store)
        let result = await ConstructionTools.transformBody(
            bodyId: "a", options: .init(scale: 2, inPlace: false, outputBodyId: "b"),
            store: store, history: SceneHistory())
        #expect(result.text.contains("already exists"))
        #expect(result.isError)
        #expect(try bytes(store) == before)
    }

    @Test(
        "transform_body: inPlace false with no outputBodyId is refused and writes nothing",
        arguments: [nil, ""] as [String?])
    func transformNotInPlaceWithoutOutputID(outputBodyId: String?) async throws {
        let store = try freshScene()
        defer { cleanup(store) }
        let before = try bytes(store)
        let files = try FileManager.default.contentsOfDirectory(atPath: dirOf(store)).sorted()
        var options = ConstructionTools.TransformOptions(translate: SIMD3(1, 0, 0))
        options.inPlace = false
        options.outputBodyId = outputBodyId
        let result = await ConstructionTools.transformBody(
            bodyId: "a", options: options, store: store, history: SceneHistory())
        #expect(result.text.contains("`outputBodyId` is required"))
        #expect(result.isError)
        #expect(try bytes(store) == before)
        let after = try FileManager.default.contentsOfDirectory(atPath: dirOf(store)).sorted()
        #expect(after == files)
    }

    @Test(
        "transform_body: inPlace true with an outputBodyId is refused and writes nothing",
        arguments: ["c", "a"])
    func transformInPlaceWithOutputID(outputBodyId: String) async throws {
        let store = try freshScene()
        defer { cleanup(store) }
        let before = try contents(of: store)
        let result = await ConstructionTools.transformBody(
            bodyId: "a",
            options: .init(
                translate: SIMD3(1, 0, 0), inPlace: true, outputBodyId: outputBodyId),
            store: store, history: SceneHistory())
        #expect(result.isError, "\(result.text)")
        #expect(result.text.contains("do not go together"), "\(result.text)")
        #expect(result.text.contains("leave `outputBodyId` out"), "\(result.text)")
        #expect(result.text.contains("leave `inPlace` out"), "\(result.text)")
        #expect(try contents(of: store) == before)
    }

    @Test("transform_body: a failed manifest write is an error")
    func transformManifestWriteFails() async throws {
        let store = try freshScene()
        defer { cleanup(store) }
        try lockManifest(store)
        let before = try bytes(store)
        let result = await ConstructionTools.transformBody(
            bodyId: "a", options: .init(scale: 2), store: store, history: SceneHistory())
        #expect(result.text.contains("Failed to write manifest"))
        #expect(result.isError)
        #expect(try bytes(store) == before)
    }

    @Test("transform_body to a new body: a failed manifest write is an error")
    func transformNewBodyManifestWriteFails() async throws {
        let store = try freshScene()
        defer { cleanup(store) }
        try lockManifest(store)
        let result = await ConstructionTools.transformBody(
            bodyId: "a", options: .init(scale: 2, inPlace: false, outputBodyId: "a2"),
            store: store, history: SceneHistory())
        #expect(result.text.contains("Failed to write manifest"))
        #expect(result.isError)
    }

    // ── transform_body: scale (SecondMouseAU/OCCTMCP#314) ───────────────────

    /// A scene of "box", a 10 x 20 x 30 box whose x runs 95 to 105 (so a reflection through the
    /// origin moves it), "cyl", a cylinder of radius 10 and height 20 standing on z = 0, and
    /// "ball", a sphere of radius 10 at the origin.
    ///
    /// The three answer the kernel's scale differently, which is why each is here: for a factor
    /// of 0 the cylinder gives nil and the box and the sphere an invalid shape, and for 1e200 the
    /// box and the cylinder give nil and the sphere an invalid shape.
    func scaleScene() throws -> ManifestStore {
        let dir = NSTemporaryDirectory() + "occtmcp-scale-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let centred = try #require(Shape.box(width: 10, height: 20, depth: 30))
        let box = try #require(centred.translated(by: SIMD3(100, 0, 0)))
        let cyl = try #require(Shape.cylinder(radius: 10, height: 20))
        let ball = try #require(Shape.sphere(radius: 10))
        try Exporter.writeBREP(shape: box, to: URL(fileURLWithPath: "\(dir)/box.brep"))
        try Exporter.writeBREP(shape: cyl, to: URL(fileURLWithPath: "\(dir)/cyl.brep"))
        try Exporter.writeBREP(shape: ball, to: URL(fileURLWithPath: "\(dir)/ball.brep"))
        let store = ManifestStore(path: "\(dir)/manifest.json")
        try store.write(
            ScriptManifest(
                version: 1, timestamp: Date(), description: "scale",
                bodies: [
                    BodyDescriptor(id: "box", file: "box.brep", color: [1, 0, 0, 1]),
                    BodyDescriptor(id: "cyl", file: "cyl.brep", color: [0, 1, 0, 1]),
                    BodyDescriptor(id: "ball", file: "ball.brep", color: [0, 0, 1, 1]),
                ]))
        return store
    }

    /// Every file in the scene directory by name, so a refused call is shown to have written
    /// nothing and changed nothing.
    func contents(of store: ManifestStore) throws -> [String: Data] {
        let dir = dirOf(store)
        var files: [String: Data] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: dir) {
            files[name] = try Data(contentsOf: URL(fileURLWithPath: "\(dir)/\(name)"))
        }
        return files
    }

    /// The shape in the file that `bodyId` names in the manifest.
    func shape(of bodyId: String, in store: ManifestStore) throws -> Shape {
        let file = try #require(try store.requireScene().body(withId: bodyId)?.file)
        return try Shape.loadBREP(fromPath: "\(dirOf(store))/\(file)")
    }

    @Test("transform_body: a scale of 0 names `scale` and says why, whatever the kernel answers")
    func transformScaleZero() async throws {
        for body in ["box", "cyl", "ball"] {
            for scale in [0.0, -0.0] {
                for output in [nil, "out"] as [String?] {
                    let store = try scaleScene()
                    defer { cleanup(store) }
                    let before = try contents(of: store)
                    let result = await ConstructionTools.transformBody(
                        bodyId: body,
                        options: .init(scale: scale, inPlace: output == nil, outputBodyId: output),
                        store: store, history: SceneHistory())
                    let label = "\(body) scale \(scale) output \(output ?? "in place")"
                    #expect(result.isError, "\(label): \(result.text)")
                    #expect(
                        result.text.contains("`scale` must not be 0"), "\(label): \(result.text)")
                    #expect(!result.text.contains("Scale failed"), "\(label): \(result.text)")
                    #expect(!result.text.contains("Failed to write"), "\(label): \(result.text)")
                    #expect(try contents(of: store) == before, "\(label)")
                }
            }
        }
    }

    @Test("transform_body: a scale that is not finite names `scale`")
    func transformScaleNotFinite() async throws {
        for body in ["box", "cyl", "ball"] {
            for scale in [Double.nan, .infinity, -.infinity] {
                let store = try scaleScene()
                defer { cleanup(store) }
                let before = try contents(of: store)
                let result = await ConstructionTools.transformBody(
                    bodyId: body, options: .init(scale: scale), store: store,
                    history: SceneHistory())
                let label = "\(body) scale \(scale)"
                #expect(result.isError, "\(label): \(result.text)")
                #expect(
                    result.text.contains("`scale` must be a finite number (got \(scale))"),
                    "\(label): \(result.text)")
                #expect(try contents(of: store) == before, "\(label)")
            }
        }
    }

    @Test("transform_body: a negative scale scales by its magnitude and reflects the body")
    func transformScaleNegative() async throws {
        let store = try scaleScene()
        defer { cleanup(store) }

        // The box spans x 95 to 105, y -10 to 10, z -15 to 15. Reflected and doubled it spans
        // x -210 to -190, y -20 to 20, z -30 to 30. A scale of -2 that only scaled would leave it
        // at x 190 to 210, and one that only reflected would leave its size alone.
        let box = await ConstructionTools.transformBody(
            bodyId: "box", options: .init(scale: -2, inPlace: false, outputBodyId: "flipped"),
            store: store, history: SceneHistory())
        #expect(!box.isError, "\(box.text)")
        let flipped = try shape(of: "flipped", in: store)
        let bounds = try #require(flipped.bounds)
        let tolerance = 1e-3
        #expect(abs(bounds.min.x - -210) < tolerance && abs(bounds.max.x - -190) < tolerance)
        #expect(abs(bounds.min.y - -20) < tolerance && abs(bounds.max.y - 20) < tolerance)
        #expect(abs(bounds.min.z - -30) < tolerance && abs(bounds.max.z - 30) < tolerance)
        #expect(flipped.isValid)
        let volume = try #require(flipped.volume)
        #expect(abs(volume - 48000) < 1e-3, "volume \(volume), not 8 times 6000")

        // The cylinder stands on z = 0, so the reflection puts it under the plane.
        let cyl = await ConstructionTools.transformBody(
            bodyId: "cyl", options: .init(scale: -1, inPlace: false, outputBodyId: "under"),
            store: store, history: SceneHistory())
        #expect(!cyl.isError, "\(cyl.text)")
        let under = try shape(of: "under", in: store)
        let underBounds = try #require(under.bounds)
        #expect(abs(underBounds.min.z - -20) < tolerance && abs(underBounds.max.z) < tolerance)
        #expect(under.isValid)
    }

    @Test("transform_body: a scale of 2 doubles the extents of a box")
    func transformScaleTwo() async throws {
        let store = try scaleScene()
        defer { cleanup(store) }
        let result = await ConstructionTools.transformBody(
            bodyId: "box", options: .init(scale: 2), store: store, history: SceneHistory())
        #expect(!result.isError, "\(result.text)")
        let bounds = try #require(try shape(of: "box", in: store).bounds)
        let extents = bounds.max - bounds.min
        #expect(abs(extents.x - 20) < 1e-3, "\(extents)")
        #expect(abs(extents.y - 40) < 1e-3, "\(extents)")
        #expect(abs(extents.z - 60) < 1e-3, "\(extents)")
    }

    @Test("transform_body: a scale that leaves an invalid shape is an error that names `scale`")
    func transformScaleLeavesInvalidShape() async throws {
        // Pins what OCCTSwift 4.0.0 (kernel 8.0.2) returns, which an upstream change may move:
        // 1e-15 leaves an invalid shape for all three bodies, and 1e200 leaves one for the
        // sphere only (the box and the cylinder give nil). The box also survives 1e-9 and the
        // cylinder does not, so no one cut-off in `scale` separates them.
        let cases: [(body: String, scale: Double, text: String)] = [
            ("box", 1e-15, "Scaling by 1e-15"), ("cyl", 1e-15, "Scaling by 1e-15"),
            ("ball", 1e-15, "Scaling by 1e-15"), ("ball", 1e200, "Scaling by 1e+200"),
        ]
        for (body, scale, text) in cases {
            let store = try scaleScene()
            defer { cleanup(store) }
            let before = try contents(of: store)
            let result = await ConstructionTools.transformBody(
                bodyId: body, options: .init(scale: scale), store: store, history: SceneHistory())
            #expect(result.isError, "\(body) \(scale): \(result.text)")
            #expect(result.text.contains(text), "\(body) \(scale): \(result.text)")
            #expect(result.text.contains("`scale`"), "\(body) \(scale): \(result.text)")
            #expect(try contents(of: store) == before, "\(body) \(scale)")
        }
    }

    @Test("transform_body: a body that was already invalid is not blamed on `scale`")
    func transformScaleOfInvalidBody() async throws {
        let store = try scaleScene()
        defer { cleanup(store) }
        // `Shape.scaled(by: 0)` of a box hands back a non-nil invalid shape (OCCTSwift 4.0.0, an
        // upstream change may move it), which is a body `execute_script` or an import can leave
        // in a scene.
        let box = try shape(of: "box", in: store)
        let broken = try #require(box.scaled(by: 0))
        #expect(!broken.isValid)
        try Exporter.writeBREP(
            shape: broken, to: URL(fileURLWithPath: "\(dirOf(store))/broken.brep"),
            allowInvalid: true)
        let manifest = try store.requireScene()
        try store.write(
            manifest.replacing(
                bodies: manifest.bodies + [
                    BodyDescriptor(id: "broken", file: "broken.brep", color: [0, 0, 1, 1])
                ]))
        let before = try contents(of: store)

        let result = await ConstructionTools.transformBody(
            bodyId: "broken", options: .init(scale: 2), store: store, history: SceneHistory())
        #expect(result.isError, "\(result.text)")
        #expect(result.text.contains("Failed to write BREP"), "\(result.text)")
        #expect(!result.text.contains("Scaling by"), "\(result.text)")
        #expect(try contents(of: store) == before)
    }

    @Test("transform_body: a scale the kernel returns no shape for keeps its own message")
    func transformScaleKernelRefuses() async throws {
        // Measured against OCCTSwift 4.0.0: `Shape.scaled(by: 1e150)` of a box is nil.
        let store = try scaleScene()
        defer { cleanup(store) }
        let before = try contents(of: store)
        let result = await ConstructionTools.transformBody(
            bodyId: "box", options: .init(scale: 1e150), store: store, history: SceneHistory())
        #expect(result.isError, "\(result.text)")
        #expect(result.text.contains("Scale failed"), "\(result.text)")
        #expect(result.text.contains("`scale` of 1e+150"), "\(result.text)")
        #expect(try contents(of: store) == before)
    }

    // ── boolean_op ──────────────────────────────────────────────────────────

    @Test("boolean_op: no scene is an error")
    func booleanNoScene() async {
        let store = ManifestStore(path: NSTemporaryDirectory() + "occtmcp-none-\(UUID())/m.json")
        let result = await ConstructionTools.booleanOp(
            op: .union, aBodyId: "a", bBodyId: "b", store: store, history: SceneHistory())
        #expect(result.text.contains("No scene loaded"))
        #expect(result.isError)
    }

    @Test("boolean_op: an unknown operand is an error, for either side")
    func booleanUnknownOperand() async throws {
        let store = try freshScene()
        defer { cleanup(store) }
        let before = try bytes(store)
        let sides = [("nope", "b"), ("a", "nope")]
        #expect(sides.count == 2)
        for (aId, bId) in sides {
            let result = await ConstructionTools.booleanOp(
                op: .union, aBodyId: aId, bBodyId: bId, store: store, history: SceneHistory())
            #expect(result.text.contains("Body not found: nope"), "\(aId),\(bId)")
            #expect(result.isError, "\(aId),\(bId)")
        }
        #expect(try bytes(store) == before)
    }

    @Test("boolean_op: an existing output id is an error")
    func booleanOutputExists() async throws {
        let store = try freshScene()
        defer { cleanup(store) }
        let before = try bytes(store)
        let result = await ConstructionTools.booleanOp(
            op: .union, aBodyId: "a", bBodyId: "b", outputBodyId: "ghost",
            store: store, history: SceneHistory())
        #expect(result.text.contains("already exists"))
        #expect(result.isError)
        #expect(try bytes(store) == before)
    }

    @Test(
        "boolean_op: a kept input's id is refused before anything is written",
        arguments: ["a", "b"])
    func booleanKeptInputID(outputBodyId: String) async throws {
        let store = try freshScene()
        defer { cleanup(store) }
        let before = try contents(of: store)
        let result = await ConstructionTools.booleanOp(
            op: .union, aBodyId: "a", bBodyId: "b", outputBodyId: outputBodyId,
            store: store, history: SceneHistory())
        let refusal =
            "Output body id \"\(outputBodyId)\" already exists. Pass a different outputBodyId."
        #expect(result.text == refusal)
        #expect(result.isError)
        #expect(try contents(of: store) == before)
    }

    @Test("boolean_op: removeInputs does not free the id of a body that is not an input")
    func booleanOtherBodyID() async throws {
        let store = try freshScene()
        defer { cleanup(store) }
        let before = try contents(of: store)
        let result = await ConstructionTools.booleanOp(
            op: .union, aBodyId: "a", bBodyId: "b", outputBodyId: "ghost", removeInputs: true,
            store: store, history: SceneHistory())
        #expect(result.text.contains("Output body id \"ghost\" already exists."))
        #expect(result.isError)
        #expect(try contents(of: store) == before)
    }

    @Test(
        "boolean_op: a failed manifest write is an error and leaves no file",
        arguments: [false, true])
    func booleanManifestWriteFails(removeInputs: Bool) async throws {
        let store = try freshScene()
        defer { cleanup(store) }
        try lockManifest(store)
        let before = try contents(of: store)
        let result = await ConstructionTools.booleanOp(
            op: .union, aBodyId: "a", bBodyId: "b", outputBodyId: "merged",
            removeInputs: removeInputs, store: store, history: SceneHistory())
        #expect(result.text.contains("Failed to write manifest"))
        #expect(result.isError)
        #expect(try contents(of: store) == before)
    }

    @Test(
        "boolean_op: a scene changed while it ran is an error and leaves no file",
        arguments: [
            ("b", "Body not found: b"),
            ("merged", "A body with id \"merged\" already exists."),
        ])
    func booleanSceneChangedBeforeWrite(changed: String, refusal: String) async throws {
        let store = try freshScene()
        defer { cleanup(store) }
        let dir = dirOf(store)
        let before = Set(try FileManager.default.contentsOfDirectory(atPath: dir))
        // Another writer holds the manifest lock until boolean_op has written its BREP, then takes
        // the input away, or takes the output's id.
        let events = EventLog()
        Thread.detachNewThread {
            _ = try? store.update { current in
                let current = try current.requiringScene()
                events.add("locked")
                let deadline = Date().addingTimeInterval(20)
                while Date() < deadline {
                    let names = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
                    if names.contains(where: { $0.hasPrefix("union-") }) {
                        events.add("wrote")
                        break
                    }
                    usleep(2_000)
                }
                let bodies =
                    changed == "b"
                    ? current.bodies.filter { $0.id != "b" }
                    : current.bodies + [BodyDescriptor(id: changed, file: "a.brep")]
                return current.replacing(bodies: bodies)
            }
        }
        let lockDeadline = Date().addingTimeInterval(20)
        while !events.all.contains("locked"), Date() < lockDeadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        try #require(events.all.contains("locked"), "the other writer never took the lock")

        let result = await ConstructionTools.booleanOp(
            op: .union, aBodyId: "a", bBodyId: "b", outputBodyId: "merged",
            store: store, history: SceneHistory())
        // The refusal is the one made at the write, after the BREP existed.
        #expect(events.all.contains("wrote"))
        #expect(result.text == refusal)
        #expect(result.isError)
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: dir)) == before)
    }

    // ── mirror_or_pattern ───────────────────────────────────────────────────

    @Test("mirror_or_pattern: no scene is an error")
    func patternNoScene() async {
        let store = ManifestStore(path: NSTemporaryDirectory() + "occtmcp-none-\(UUID())/m.json")
        let result = await ConstructionTools.mirrorOrPattern(
            bodyId: "a", kind: .mirror, params: .init(), store: store, history: SceneHistory())
        #expect(result.text.contains("No scene loaded"))
        #expect(result.isError)
    }

    @Test("mirror_or_pattern: unknown body, missing BREP file and existing output id are errors")
    func patternInputErrors() async throws {
        let store = try freshScene()
        defer { cleanup(store) }
        let before = try bytes(store)
        let cases: [(body: String, out: String?, text: String)] = [
            ("nope", nil, "Body not found: nope"),
            ("ghost", nil, "BREP file missing"),
            ("a", "b", "already exists"),
        ]
        #expect(cases.count == 3)
        for c in cases {
            let result = await ConstructionTools.mirrorOrPattern(
                bodyId: c.body, kind: .mirror, params: .init(), outputBodyId: c.out,
                store: store, history: SceneHistory())
            #expect(result.text.contains(c.text), "\(c.body)")
            #expect(result.isError, "\(c.body)")
        }
        #expect(try bytes(store) == before)
    }

    @Test("mirror_or_pattern: each kind with its required parameters missing is an error")
    func patternMissingParams() async throws {
        let store = try freshScene()
        defer { cleanup(store) }
        let before = try bytes(store)
        let cases: [(kind: ConstructionTools.PatternKind, text: String)] = [
            (.mirror, "mirror requires"),
            (.linear, "linear requires"),
            (.circular, "circular requires"),
        ]
        #expect(cases.count == 3)
        for c in cases {
            let result = await ConstructionTools.mirrorOrPattern(
                bodyId: "a", kind: c.kind, params: .init(), store: store, history: SceneHistory())
            #expect(result.text.contains(c.text), "\(c.kind)")
            #expect(result.isError, "\(c.kind)")
        }
        #expect(try bytes(store) == before)
    }

    @Test("mirror_or_pattern: a failed manifest write is an error")
    func patternManifestWriteFails() async throws {
        let store = try freshScene()
        defer { cleanup(store) }
        try lockManifest(store)
        let before = try bytes(store)
        var params = ConstructionTools.PatternParams()
        params.planeNormal = SIMD3(1, 0, 0)
        params.planeOrigin = SIMD3(30, 0, 0)
        let result = await ConstructionTools.mirrorOrPattern(
            bodyId: "a", kind: .mirror, params: params, outputBodyId: "mirrored",
            store: store, history: SceneHistory())
        #expect(result.text.contains("Failed to write manifest"))
        #expect(result.isError)
        #expect(try bytes(store) == before)
    }
}
