// What inspect_assembly does for a scene bodyId (SecondMouseAU/OCCTMCP#299). Its description said a
// body id gives a single-node answer; on a STEP assembly body it returned the whole tree. The tool
// reads the body's own file and the file's extension decides: .step / .stp and .xbf give the tree,
// .brep gives one node, anything else is an error (IGES is not read, whatever the description used
// to say). The behaviour is unchanged; these tests hold the corrected description to it.

import Foundation
import OCCTSwift
import ScriptHarness
import Testing

@testable import OCCTMCPCore

@Suite("inspect_assembly on a body id (SecondMouseAU/OCCTMCP#299)", .serialized)
struct AssemblyInspectBodyTests {

    /// A scene whose bodies are one BREP, one STEP assembly of two parts, and one IGES-named file.
    func scene() throws -> ManifestStore {
        let dir = NSTemporaryDirectory() + "occtmcp-inspectbody-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let first = try #require(Shape.box(width: 10, height: 10, depth: 10))
        let second = try #require(Shape.box(width: 20, height: 5, depth: 5))
        try Exporter.writeBREP(shape: first, to: URL(fileURLWithPath: "\(dir)/plain.brep"))
        // A real assembly: two parts, placed as the components of one assembly label, so the
        // tree is deeper than one level and `depth` has something to cut.
        let doc = try #require(Document.create())
        let partA = doc.addShape(first, makeAssembly: false)
        let partB = doc.addShape(second, makeAssembly: false)
        let assembly = doc.newShapeLabel()
        try #require(partA >= 0 && partB >= 0 && assembly >= 0, "the fixture assembly was not built")
        doc.addComponent(assemblyLabelId: assembly, shapeLabelId: partA)
        doc.addComponent(assemblyLabelId: assembly, shapeLabelId: partB, translation: (20, 0, 0))
        doc.updateAssemblies()
        try doc.writeSTEP(to: URL(fileURLWithPath: "\(dir)/assy.step"), progress: nil)
        try Data("not read".utf8).write(to: URL(fileURLWithPath: "\(dir)/old.igs"))
        let store = ManifestStore(path: "\(dir)/manifest.json")
        try store.write(
            ScriptManifest(
                version: 1, timestamp: Date(), description: "inspect bodies",
                bodies: [
                    BodyDescriptor(id: "plain", file: "plain.brep", format: "brep"),
                    BodyDescriptor(id: "assy", file: "assy.step", format: "step"),
                    BodyDescriptor(id: "old", file: "old.igs", format: "iges"),
                ]))
        return store
    }

    func report(_ result: ToolText) throws -> [String: Any] {
        #expect(!result.isError, "\(result.text)")
        return try #require(
            try JSONSerialization.jsonObject(with: Data(result.text.utf8)) as? [String: Any])
    }

    @Test("a BREP body gives the single-node answer, a STEP assembly body gives the whole tree")
    func bodyIdAnswerFollowsTheFileExtension() async throws {
        let store = try scene()
        defer { try? FileManager.default.removeItem(atPath: (store.path as NSString).deletingLastPathComponent) }

        let brep = try report(await AssemblyTools.inspectAssembly(bodyId: "plain", store: store))
        #expect(brep["totalComponents"] as? Int == 1)
        let brepRoot = try #require(brep["root"] as? [String: Any])
        #expect((brepRoot["children"] as? [Any])?.isEmpty == true)

        let step = try report(await AssemblyTools.inspectAssembly(bodyId: "assy", store: store))
        let components = try #require(step["totalComponents"] as? Int)
        #expect(components > 1, "a STEP assembly body is not a single-node answer: \(components)")
        let root = try #require(step["root"] as? [String: Any])
        let children = try #require(root["children"] as? [Any])
        #expect(children.count >= 2, "the two parts of the assembly are in its tree")

        // The same file by inputPath gives the same tree: the extension decides, not the way in.
        let byPath = try report(
            await AssemblyTools.inspectAssembly(
                inputPath: "\((store.path as NSString).deletingLastPathComponent)/assy.step"))
        #expect(byPath["totalComponents"] as? Int == components)
    }

    @Test("depth cuts the tree a STEP body returns")
    func depthCutsTheTree() async throws {
        let store = try scene()
        defer { try? FileManager.default.removeItem(atPath: (store.path as NSString).deletingLastPathComponent) }

        let full = try report(await AssemblyTools.inspectAssembly(bodyId: "assy", store: store))
        let cut = try report(
            await AssemblyTools.inspectAssembly(bodyId: "assy", depth: 0, store: store))
        let fullCount = try #require(full["totalComponents"] as? Int)
        let cutCount = try #require(cut["totalComponents"] as? Int)
        #expect(cutCount < fullCount, "depth 0 reached \(cutCount) of \(fullCount) nodes")
    }

    @Test("a body or a path with any other extension, IGES included, is an error")
    func otherExtensionsAreErrors() async throws {
        let store = try scene()
        defer { try? FileManager.default.removeItem(atPath: (store.path as NSString).deletingLastPathComponent) }

        let body = await AssemblyTools.inspectAssembly(bodyId: "old", store: store)
        #expect(body.isError)
        #expect(body.text.contains("Unsupported extension 'igs'"), "\(body.text)")

        let path = "\((store.path as NSString).deletingLastPathComponent)/old.igs"
        let byPath = await AssemblyTools.inspectAssembly(inputPath: path)
        #expect(byPath.isError)
        #expect(byPath.text.contains("Unsupported extension 'igs'"), "\(byPath.text)")
    }

    @Test("the description says what a body id does, and no longer says IGES or that a body id is single-node")
    func descriptionSaysWhatABodyIdDoes() throws {
        let tool = try #require(catalogTools().first { $0.name == "inspect_assembly" })
        let description = try #require(tool.description)
        #expect(description.contains("the file's extension decides the answer either way"))
        #expect(description.contains("a bodyId reads that body's own file"))
        #expect(description.contains("a STEP assembly body gives the whole tree"))
        #expect(description.contains("pass depth to cut it"))
        #expect(description.contains("a .brep file carries no XCAF metadata and gives a single-node answer"))
        #expect(description.contains("any other extension is an error"))
        #expect(
            description.contains(
                "import_file writes BREP bodies, so to see an imported assembly's tree pass the original STEP file as inputPath"
            ))
        #expect(!description.contains("IGES"), "IGES is refused as an unsupported extension")
        #expect(
            !description.contains("degenerate single-node response"),
            "the old claim that a bodyId gives a single node is back")
    }
}
